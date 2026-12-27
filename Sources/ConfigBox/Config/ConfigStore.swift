import Foundation
import Combine
import SwiftUI

final class ConfigStore: ObservableObject {
    static let shared = ConfigStore()

    @Published var config: Config {
        didSet { if !suppressSave { scheduleSave() } }
    }
    @Published private(set) var profiles: [ProfileInfo] = []
    @Published private(set) var activeProfileID: UUID

    let baseDirectory: URL
    let profilesDirectory: URL
    let manifestURL: URL
    private(set) var fileURL: URL

    var activeProfile: ProfileInfo {
        profiles.first { $0.id == activeProfileID }
            ?? profiles.first
            ?? ProfileInfo(id: ProfileManifest.initialDefaultID, name: L("Default"), isDefault: true)
    }

    private var saveWork: DispatchWorkItem?
    /// Set while loading a config file that could not be read, so the sample shown instead does not
    /// overwrite the user's file until they actually edit something.
    private var suppressSave = false
    /// Active profile JSON as this process last read or wrote it. A file that differs was written by
    /// someone else (a hand edit, a script, another copy of the app): it is reloaded instead of being
    /// silently overwritten by the older settings held in memory.
    private var lastSynced: Data?
    private var dirWatch: DispatchSourceFileSystemObject?
    private var fileWatch: DispatchSourceFileSystemObject?
    private var externalCheck: DispatchWorkItem?
    private let applySideEffects: Bool

    private convenience init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = base.appendingPathComponent("ConfigBox", isDirectory: true)
        self.init(baseDirectory: dir, startWatching: true, applySideEffects: true)
    }

    /// Designated initializer used both by `shared` and by unit tests with a temporary folder.
    init(baseDirectory dir: URL, startWatching: Bool = false, applySideEffects: Bool = false) {
        self.baseDirectory = dir
        self.profilesDirectory = dir.appendingPathComponent("profiles", isDirectory: true)
        self.manifestURL = dir.appendingPathComponent("profiles.json")
        self.applySideEffects = applySideEffects
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let manifest = Self.loadManifest(from: manifestURL)
        self.profiles = manifest.profiles
        self.activeProfileID = manifest.activeID
        self.fileURL = Self.url(for: manifest.profiles.first { $0.id == manifest.activeID } ?? manifest.profiles[0],
                                baseDirectory: dir, profilesDirectory: profilesDirectory)
        self.config = Config()
        load()
        if startWatching { watchDirectory() }
    }

    private static func url(for profile: ProfileInfo, baseDirectory: URL, profilesDirectory: URL) -> URL {
        if profile.isDefault { return baseDirectory.appendingPathComponent("config.json") }
        return profilesDirectory.appendingPathComponent("\(profile.id.uuidString).json")
    }

    private func profileURL(for profile: ProfileInfo) -> URL {
        Self.url(for: profile, baseDirectory: baseDirectory, profilesDirectory: profilesDirectory)
    }

    private static func loadManifest(from url: URL) -> ProfileManifest {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return .defaultManifest()
        }
        do {
            let data = try Data(contentsOf: url)
            let m = try JSONDecoder().decode(ProfileManifest.self, from: data)
            guard !m.profiles.isEmpty else { return .defaultManifest() }
            let active = m.profiles.contains { $0.id == m.activeID } ? m.activeID : m.profiles[0].id
            return ProfileManifest(activeID: active, profiles: m.profiles)
        } catch {
            Log.error("profiles.json load failed: \(error); falling back to Default profile")
            return .defaultManifest()
        }
    }

    private func saveManifest() throws {
        let manifest = ProfileManifest(activeID: activeProfileID, profiles: profiles)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(manifest).write(to: manifestURL, options: .atomic)
    }

    // MARK: - Profile management

    enum NewProfileSource {
        case current
        case sample
    }

    @discardableResult
    func createProfile(name: String, source: NewProfileSource = .current, switchToNew: Bool = true) throws -> ProfileInfo {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ProfileError.emptyName }
        flushPendingSave()
        try FileManager.default.createDirectory(at: profilesDirectory, withIntermediateDirectories: true)

        let info = ProfileInfo(id: UUID(), name: trimmed, isDefault: false)
        let initialConfig: Config = (source == .current) ? config : .sample
        let data = try Self.encoded(initialConfig)
        try data.write(to: profileURL(for: info), options: .atomic)

        profiles.append(info)
        try saveManifest()
        if switchToNew {
            try switchProfile(to: info.id)
        }
        Log.info("Created profile “\(info.name)” (\(info.id.uuidString))")
        return info
    }

    @discardableResult
    func duplicateProfile(_ id: UUID) throws -> ProfileInfo {
        guard let source = profiles.first(where: { $0.id == id }) else { throw ProfileError.notFound }
        flushPendingSave()
        try FileManager.default.createDirectory(at: profilesDirectory, withIntermediateDirectories: true)

        let newName = L("%@ Copy", source.name)
        let info = ProfileInfo(id: UUID(), name: newName, isDefault: false)
        let targetURL = profileURL(for: info)
        if id == activeProfileID {
            try Self.encoded(config).write(to: targetURL, options: .atomic)
        } else {
            let sourceURL = profileURL(for: source)
            if FileManager.default.fileExists(atPath: sourceURL.path) {
                try FileManager.default.copyItem(at: sourceURL, to: targetURL)
            } else {
                try Self.encoded(.sample).write(to: targetURL, options: .atomic)
            }
        }
        profiles.append(info)
        try saveManifest()
        Log.info("Duplicated profile “\(source.name)” as “\(info.name)”")
        return info
    }

    func renameProfile(_ id: UUID, to name: String) throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ProfileError.emptyName }
        guard let idx = profiles.firstIndex(where: { $0.id == id }) else { throw ProfileError.notFound }
        profiles[idx].name = trimmed
        try saveManifest()
        Log.info("Renamed profile \(id.uuidString) to “\(trimmed)”")
    }

    func switchProfile(to id: UUID) throws {
        guard let target = profiles.first(where: { $0.id == id }) else { throw ProfileError.notFound }
        if id == activeProfileID && fileURL == profileURL(for: target) { return }
        flushPendingSave()

        let previousID = activeProfileID
        activeProfileID = id
        fileURL = profileURL(for: target)
        do {
            try saveManifest()
        } catch {
            activeProfileID = previousID
            if let prev = profiles.first(where: { $0.id == previousID }) { fileURL = profileURL(for: prev) }
            throw error
        }

        lastSynced = nil
        load()
        if dirWatch != nil { watchDirectory() }
        if applySideEffects {
            // Apply input & HID mappings immediately rather than waiting for the debounce timer.
            InputRouter.shared.apply(config: config)
            if config.general.keepHIDMappingsAtLogin { HIDUtil.writeLaunchAgent() } else { HIDUtil.removeLaunchAgent() }
        }
        Log.info("Switched to profile “\(target.name)” (\(target.id.uuidString))")
    }

    func switchToNextProfile() throws {
        guard profiles.count > 1, let idx = profiles.firstIndex(where: { $0.id == activeProfileID }) else { return }
        let next = profiles[(idx + 1) % profiles.count]
        try switchProfile(to: next.id)
    }

    func deleteProfile(_ id: UUID) throws {
        guard profiles.count > 1 else { throw ProfileError.cannotDeleteLastProfile }
        guard let target = profiles.first(where: { $0.id == id }) else { throw ProfileError.notFound }
        flushPendingSave()

        if id == activeProfileID {
            guard let fallback = profiles.first(where: { $0.id != id }) else { throw ProfileError.cannotDeleteLastProfile }
            try switchProfile(to: fallback.id)
        }

        profiles.removeAll { $0.id == id }
        try saveManifest()
        if !target.isDefault {
            try? FileManager.default.removeItem(at: profileURL(for: target))
        }
        Log.info("Deleted profile “\(target.name)” (\(target.id.uuidString))")
    }

    /// Atomic saves replace the file (the folder's entries change); editors may also write it in place.
    /// Watch both, re-opening the file watch whenever the folder changes.
    private func watchDirectory() {
        dirWatch?.cancel()
        dirWatch = watch(fileURL.deletingLastPathComponent(), [.write]) { [weak self] in self?.watchFile() }
        watchFile()
    }

    private func watchFile() {
        fileWatch?.cancel()
        fileWatch = watch(fileURL, [.write, .extend, .delete, .rename], then: nil)
    }

    private func watch(_ url: URL, _ mask: DispatchSource.FileSystemEvent, then: (() -> Void)?) -> DispatchSourceFileSystemObject? {
        let fd = open(url.path, O_EVTONLY)
        guard fd >= 0 else { return nil }
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: mask, queue: .main)
        src.setEventHandler { [weak self] in
            guard let self else { return }
            then?()
            self.externalCheck?.cancel()
            let w = DispatchWorkItem { [weak self] in self?.reloadIfChangedOnDisk() }
            self.externalCheck = w
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: w)
        }
        src.setCancelHandler { close(fd) }
        src.resume()
        return src
    }

    private func reloadIfChangedOnDisk() {
        guard let disk = try? Data(contentsOf: fileURL), let last = lastSynced, disk != last else { return }
        // An edit made here is about to be saved: saveNow keeps a copy of the outside version first.
        guard saveWork == nil else { return }
        // Half-written or mistyped: keep the settings in use rather than falling back to the sample.
        guard (try? JSONSerialization.jsonObject(with: disk)) != nil else {
            return Log.error("config.json was changed outside ConfigBox but is not valid JSON; keeping the current settings")
        }
        Log.info("config.json was changed outside ConfigBox; reloading it")
        load()
    }

    func load() {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            config = .sample
            saveNow()
            return
        }
        do {
            let data = try Data(contentsOf: fileURL)
            lastSynced = data
            LossyDecoding.reset()
            var c = try JSONDecoder().decode(Config.self, from: data)
            if !LossyDecoding.skipped.isEmpty {
                // Some entries could not be read and are gone from memory: the next save drops them from the
                // file too, so keep a copy of it as it is now.
                let backup = backupURL("partial")
                let kept = (try? FileManager.default.copyItem(at: fileURL, to: backup)) != nil
                Log.error("Config loaded without \(LossyDecoding.skipped.count) unreadable entr\(LossyDecoding.skipped.count == 1 ? "y" : "ies")"
                          + (kept ? "; the file as it was is kept at \(backup.path)" : "; a copy of the file could not be kept")
                          + ": " + LossyDecoding.skipped.joined(separator: " | "))
            }
            Self.normalize(&c)
            config = c
        } catch {
            let backup = backupURL("broken")
            do {
                try FileManager.default.copyItem(at: fileURL, to: backup)
                Log.error("Config load failed: \(error). Kept a backup at \(backup.path); showing the sample until edited.")
            } catch let copyError {
                Log.error("Config load failed: \(error). Backup failed too: \(copyError); showing the sample until edited.")
            }
            // Don't write the sample over the unreadable file; the next real edit saves normally.
            saveWork?.cancel()
            saveWork = nil
            suppressSave = true
            config = .sample
            suppressSave = false
        }
    }

    /// `config.json.<kind>-<timestamp>` next to the config file.
    private func backupURL(_ kind: String) -> URL {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        return fileURL.deletingLastPathComponent().appendingPathComponent("\(fileURL.lastPathComponent).\(kind)-\(f.string(from: Date()))")
    }

    /// Repairs entries saved by older builds (e.g. an implicit fn flag recorded with arrow keys).
    private static func normalize(_ c: inout Config) {
        for i in c.triggers.indices {
            if case .shortcut(var k) = c.triggers[i].kind, KeyCodes.impliesFn.contains(k.keyCode), k.modifiers.contains(.function) {
                k.modifiers.remove(.function)
                c.triggers[i].kind = .shortcut(k)
            }
        }
        if KeyCodes.impliesFn.contains(c.switcher.shortcut.keyCode) { c.switcher.shortcut.modifiers.remove(.function) }
        // ⇧ means "backwards" while switching, so a shortcut recorded with it could never open the switcher.
        c.switcher.shortcut.modifiers.remove(.shift)
    }

    private func scheduleSave() {
        saveWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.saveWork = nil; self?.saveNow() }
        saveWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: w)
    }

    /// Writes a debounced save immediately (used on quit so recent edits are not lost).
    func flushPendingSave() {
        guard let w = saveWork, !w.isCancelled else { return }
        w.cancel()
        saveWork = nil
        saveNow()
    }

    func saveNow() {
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try encoded()
            if let disk = try? Data(contentsOf: fileURL), let last = lastSynced, disk != last, disk != data {
                let backup = backupURL("external")
                let kept = (try? disk.write(to: backup)) != nil
                Log.error("\(fileURL.lastPathComponent) was changed outside ConfigBox and is being replaced by the settings shown in the app"
                          + (kept ? "; the outside version is kept at \(backup.path)" : ""))
            }
            try data.write(to: fileURL, options: .atomic)
            lastSynced = data
        } catch {
            Log.error("Config save failed: \(error)")
        }
    }

    func exportConfig(to url: URL) throws {
        try encoded().write(to: url, options: .atomic)
    }

    private func encoded() throws -> Data {
        try Self.encoded(config)
    }

    private static func encoded(_ cfg: Config) throws -> Data {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try enc.encode(cfg)
    }

    static let preRestoreFileName = "config.before-restore.json"

    /// Reads a saved settings file. `Config` treats every key as optional, so any JSON object would
    /// decode to an empty config and wipe the rules; a file ConfigBox wrote always has `general`.
    static func decodeBackup(at url: URL) throws -> Config {
        let data = try Data(contentsOf: url)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any], root["general"] is [String: Any] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        LossyDecoding.reset()
        let config = try JSONDecoder().decode(Config.self, from: data)
        if !LossyDecoding.skipped.isEmpty {
            Log.error("Restoring \(url.lastPathComponent) without \(LossyDecoding.skipped.count) unreadable entr\(LossyDecoding.skipped.count == 1 ? "y" : "ies"): "
                      + LossyDecoding.skipped.joined(separator: " | "))
        }
        return config
    }

    /// Replaces the settings, keeping a copy of the current ones first so the change can be undone.
    func replaceConfig(with new: Config) throws {
        try exportConfig(to: fileURL.deletingLastPathComponent().appendingPathComponent(Self.preRestoreFileName))
        var c = new
        Self.normalize(&c)
        config = c
        saveNow()
        // The LaunchAgent is otherwise only updated when its toggle or the mappings change.
        InputRouter.shared.apply(config: c)
        if c.general.keepHIDMappingsAtLogin { HIDUtil.writeLaunchAgent() } else { HIDUtil.removeLaunchAgent() }
    }

    /// Binding to one element of a config array, looked up by id on every access.
    /// Index-based bindings (`$store.config.items[i]`) crash when the element is removed while a
    /// view still holds the binding; this one keeps returning the last known value instead.
    /// Adds keyboards not seen before (connected ones and any named by a rule) to `knownKeyboards`.
    /// Writes only when something is new, so polling this does not churn saves or SwiftUI updates.
    func rememberKeyboards(_ connected: [DeviceRef]) {
        let fromRules = config.simpleModifications.compactMap(\.device) + config.complexRules.compactMap(\.device)
            + config.chordRules.compactMap(\.device) + config.keyActionRules.compactMap(\.device)
        var known = config.knownKeyboards
        for d in connected + fromRules where !known.contains(where: { $0.vendorId == d.vendorId && $0.productId == d.productId }) {
            known.append(d)
        }
        if known.count != config.knownKeyboards.count { config.knownKeyboards = known }
    }

    func binding<T: Identifiable & Equatable>(_ keyPath: WritableKeyPath<Config, [T]>, id: T.ID, fallback: T) -> Binding<T> {
        var last = fallback
        return Binding(
            get: { [weak self] in
                if let v = self?.config[keyPath: keyPath].first(where: { $0.id == id }) { last = v }
                return last
            },
            set: { [weak self] v in
                guard let self, let i = self.config[keyPath: keyPath].firstIndex(where: { $0.id == id }) else { return }
                if self.config[keyPath: keyPath][i] != v { self.config[keyPath: keyPath][i] = v }
            })
    }

    /// Reorders a subset of `triggers` (the rows currently shown in a filtered list) while leaving the
    /// positions of all other triggers untouched.
    func moveTriggers(visible: [UUID], from source: IndexSet, to destination: Int) {
        var order = visible
        order.move(fromOffsets: source, toOffset: destination)
        reorderTriggers(visibleOrder: order)
    }

    func moveTrigger(_ id: UUID, visible: [UUID], by delta: Int) {
        guard let i = visible.firstIndex(of: id) else { return }
        var order = visible
        let j = max(0, min(order.count - 1, delta == Int.min ? 0 : delta == Int.max ? order.count - 1 : i + delta))
        order.remove(at: i)
        order.insert(id, at: j)
        reorderTriggers(visibleOrder: order)
    }

    private func reorderTriggers(visibleOrder: [UUID]) {
        let set = Set(visibleOrder)
        let slots = config.triggers.indices.filter { set.contains(config.triggers[$0].id) }
        guard slots.count == visibleOrder.count else { return }
        let byID = Dictionary(uniqueKeysWithValues: config.triggers.filter { set.contains($0.id) }.map { ($0.id, $0) })
        var t = config.triggers
        for (slot, id) in zip(slots, visibleOrder) { if let item = byID[id] { t[slot] = item } }
        if t != config.triggers { config.triggers = t }
    }

    // Convenience mutators used by the UI
    func update(_ trigger: Trigger) {
        if let i = config.triggers.firstIndex(where: { $0.id == trigger.id }) { config.triggers[i] = trigger }
    }
    func remove(triggerIDs: Set<UUID>) { config.triggers.removeAll { triggerIDs.contains($0.id) } }
}
