import Foundation
import IOKit.hid

struct HIDMapping: Hashable {
    let src: UInt64
    let dst: UInt64
    var display: String { "\(KeyCodes.name(forHID: src)) → \(KeyCodes.name(forHID: dst))" }
}

/// Applies system-level key remaps through Apple's `hidutil`.
/// This is the same mechanism System Settings uses for modifier keys: the remap happens in the
/// HID event system, below any app, so it costs nothing at runtime and keeps working while
/// ConfigBox is not running (optionally persisted at login through a LaunchAgent).
enum HIDUtil {
    private(set) static var installedGlobal: [HIDMapping] = []
    private(set) static var installedDevices: [DeviceRef: [HIDMapping]] = [:]
    static var isActive: Bool { !installedGlobal.isEmpty || !installedDevices.isEmpty }
    static let agentLabel = "com.hayato.configbox.hidmap"
    private static var watcher: IOHIDManager?
    private static var reapplyWork: DispatchWorkItem?
    /// How long to wait after a keyboard service appears before writing its mapping. One reconnect
    /// reports a callback per HID service (the Razer Naga reports three), so they are coalesced into
    /// one write. Kept short: until the write lands the keyboard has none of its remaps.
    private static let reapplyDelay: TimeInterval = 0.25
    /// All hidutil writes run here, in order, so an older mapping can never land after a newer one.
    private static let queue = DispatchQueue(label: "com.hayato.configbox.hidutil", qos: .userInitiated)

    // MARK: Apply / clear

    private static var firstApply = true

    static func apply(global: [HIDMapping], devices: [DeviceRef: [HIDMapping]]) {
        if !firstApply && global == installedGlobal && devices == installedDevices { return }
        var cmds: [[String]] = []
        if firstApply {
            // A previous instance may have died without cleaning up (crash, SIGKILL, logout):
            // reset every keyboard we are not about to configure so stale per-device routes disappear.
            firstApply = false
            for d in HIDDevices.keyboards() {
                let ref = DeviceRef(vendorId: d.vendorId, productId: d.productId, name: d.name)
                if devices[ref] == nil { cmds.append(command(global, matching: ref)) }
            }
        }
        // Devices that previously had a specific mapping but no longer do must be reset to the global set.
        for dev in installedDevices.keys where devices[dev] == nil { cmds.append(command(global, matching: dev)) }
        cmds.append(command(global, matching: nil))
        for (dev, maps) in devices { cmds.append(command(merged(global, maps), matching: dev)) }
        installedGlobal = global
        installedDevices = devices
        let keepAtLogin = ConfigStore.shared.config.general.keepHIDMappingsAtLogin
        queue.async {
            for c in cmds { run(c) }
            if keepAtLogin { writeLaunchAgent(global: global, devices: devices) }
        }
        if !global.isEmpty || !devices.isEmpty { startWatching() }
    }

    /// UserKeyMapping is a property of the live HID service: when a keyboard re-enumerates (sleep/wake,
    /// Bluetooth or dongle reconnect, USB hub resets) the new service can start without it. This holds
    /// for the global mappings too (e.g. a Ctrl ⇄ Cmd swap on a Bluetooth keyboard that went to sleep),
    /// so watch for keyboard services appearing and re-apply everything shortly after.
    private static func startWatching() {
        guard watcher == nil else { return }
        let m = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerSetDeviceMatching(m, [kIOHIDDeviceUsagePageKey: 1, kIOHIDDeviceUsageKey: 6] as CFDictionary)
        IOHIDManagerRegisterDeviceMatchingCallback(m, { _, _, _, _ in
            HIDUtil.scheduleReapply(reason: "keyboard connected")
        }, nil)
        IOHIDManagerScheduleWithRunLoop(m, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        IOHIDManagerOpen(m, IOOptionBits(kIOHIDOptionsTypeNone))   // enumeration only; no event access needed
        watcher = m
    }

    /// Schedules one re-apply `reapplyDelay` after the first device callback. Later callbacks of the
    /// same burst leave it where it is: a keyboard that keeps enumerating (a hub resetting, a dongle
    /// flapping) used to push the re-apply out with every callback and keep its remaps off.
    /// Main thread only: the run loop callback and the work item both run there.
    private static func scheduleReapply(reason: String) {
        guard reapplyWork == nil else { return }
        let w = DispatchWorkItem {
            HIDUtil.reapplyWork = nil
            HIDUtil.reapply(reason: reason)
        }
        reapplyWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + reapplyDelay, execute: w)
    }

    /// A keyboard to write the mapping for, with the list it should hold.
    private struct Target {
        let dev: DeviceRef
        let maps: [HIDMapping]
        /// Enumerated by the HID system right now. A configured keyboard that is not connected is
        /// still listed, with `connected == false`, so a re-apply for another keyboard does not
        /// mistake it for one whose service has not come up yet.
        let connected: Bool
    }

    /// Re-installs the current mappings on every connected keyboard: its own list where it has
    /// device-specific rules, the global list otherwise. Logs keyboards whose mapping had been lost,
    /// so a reset by the system shows up in the log, then reads the mapping back from every HID
    /// service of the keyboard and tries again shortly if one did not take it or was not up yet.
    static func reapply(reason: String, retry: Bool = true) {
        guard isActive else { return }
        let targets = currentTargets()
        queue.async {
            var lost: [String] = []
            var failed: [String] = []
            var notReady: [String] = []
            var applied = 0
            for t in targets {
                let before = serviceLists(output(getCommand(t.dev)))
                if before.isEmpty {
                    // No service matched: a keyboard that is not connected has nothing to set or to
                    // have lost. A connected one whose HID service hidutil cannot see yet is re-tried.
                    if t.connected { notReady.append(t.dev.name) }
                    continue
                }
                if let note = mismatch(before, t.maps) { lost.append("\(t.dev.name) (\(note))") }
                run(command(t.maps, matching: t.dev))
                applied += 1
                if let note = mismatch(serviceLists(output(getCommand(t.dev))), t.maps) { failed.append("\(t.dev.name) (\(note))") }
            }
            Log.info("re-applied HID mappings to \(applied) connected keyboard(s) [\(reason)]"
                     + (lost.isEmpty ? "" : "; mapping had been lost on: " + lost.joined(separator: ", ")))
            if !failed.isEmpty {
                Log.error("HID mapping did not take on: " + failed.joined(separator: ", ") + (retry ? "; retrying in 2 s" : ""))
                if retry {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { reapply(reason: "retry after \(reason)", retry: false) }
                }
            } else if !notReady.isEmpty {
                guard retry else { Log.error("HID service never appeared for: " + notReady.joined(separator: ", ")); return }
                Log.info("HID service not up yet on: " + notReady.joined(separator: ", ") + "; re-applying in 0.5 s")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { reapply(reason: "retry after \(reason)", retry: false) }
            }
        }
    }

    /// Reads back what every connected keyboard's HID services hold, compared with what ConfigBox set.
    /// Calls `done` on the main thread with one line per keyboard and whether all of them match.
    static func diagnose(_ done: @escaping (_ lines: [String], _ ok: Bool) -> Void) {
        let targets = isActive ? currentTargets() : []
        queue.async {
            var lines: [String] = []
            var ok = true
            for t in targets {
                let lists = serviceLists(output(getCommand(t.dev)))
                guard !lists.isEmpty else { continue }
                let note = mismatch(lists, t.maps)
                if note != nil { ok = false }
                lines.append("\(t.dev.name): \(lists.count) service(s) hold \(lists.map { "\($0.count)" }.joined(separator: "/")), expected \(t.maps.count)"
                             + (note == nil ? " — OK" : " — WRONG"))
            }
            if targets.isEmpty { lines.append("no HID mappings configured") }
            DispatchQueue.main.async { done(lines, ok) }
        }
    }

    /// Every connected keyboard with the list it should hold (main thread: reads the installed state).
    private static func currentTargets() -> [Target] {
        let global = installedGlobal, devices = installedDevices
        var targets: [Target] = []
        var seen = Set<String>()
        for d in HIDDevices.keyboards() {
            let ref = DeviceRef(vendorId: d.vendorId, productId: d.productId, name: d.name)
            guard seen.insert(matchJSON(ref)).inserted else { continue }
            let own = devices.first { sameDevice($0.key, ref) }
            targets.append(Target(dev: own?.key ?? ref, maps: own.map { merged(global, $0.value) } ?? global, connected: true))
        }
        // Configured keyboards that are not listed (e.g. matched by a name HIDDevices filters out).
        for (dev, maps) in devices where !targets.contains(where: { sameDevice($0.dev, dev) }) {
            targets.append(Target(dev: dev, maps: merged(global, maps), connected: false))
        }
        return targets
    }

    private static func getCommand(_ dev: DeviceRef) -> [String] {
        ["property", "--matching", matchJSON(dev), "--get", "UserKeyMapping"]
    }

    /// The mapping of each HID service in `hidutil --get` output, empty ones included.
    private static func serviceLists(_ text: String) -> [[HIDMapping]] {
        text.components(separatedBy: "UserKeyMapping").dropFirst().map(parse)
    }

    /// nil when every service holds exactly `expected`, otherwise a short description such as "had 4, expected 18".
    private static func mismatch(_ lists: [[HIDMapping]], _ expected: [HIDMapping]) -> String? {
        let want = Set(expected)
        let wrong = lists.filter { Set($0) != want }
        guard !wrong.isEmpty else { return nil }
        let had = wrong.map { "\($0.count)" }.joined(separator: "/")
        return "had \(had), expected \(expected.count)" + (lists.count > 1 ? " on \(wrong.count) of \(lists.count) services" : "")
    }

    private static func sameDevice(_ a: DeviceRef, _ b: DeviceRef) -> Bool {
        a.vendorId == b.vendorId && a.productId == b.productId && (a.vendorId != 0 || a.name == b.name)
    }

    static func clear() {
        var cmds: [[String]] = []
        for dev in installedDevices.keys { cmds.append(command([], matching: dev)) }
        cmds.append(command([], matching: nil))
        installedGlobal = []
        installedDevices = [:]
        queue.sync { for c in cmds { run(c) } }
    }

    /// Clears UserKeyMapping on every keyboard, including mappings made by other tools.
    static func clearEverything() {
        installedGlobal = []
        installedDevices = [:]
        var cmds = [command([], matching: nil)]
        for d in HIDDevices.list() where d.kind == .keyboard {
            cmds.append(command([], matching: DeviceRef(vendorId: d.vendorId, productId: d.productId, name: d.name)))
        }
        queue.sync { for c in cmds { run(c) } }
    }

    // MARK: Status

    struct DeviceStatus: Identifiable {
        let device: DeviceRef?
        let mappings: [HIDMapping]
        var id: String { device.map { "\($0.vendorId):\($0.productId)" } ?? "global" }
    }

    /// Reads the mappings currently installed in the HID system (blocking; run off the main thread).
    static func currentStatus() -> [DeviceStatus] {
        let global = installedMappings(output(["property", "--get", "UserKeyMapping"]))
        var out: [DeviceStatus] = [DeviceStatus(device: nil, mappings: global)]
        var seen = Set<String>()
        for d in HIDDevices.list() where d.kind == .keyboard {
            let ref = DeviceRef(vendorId: d.vendorId, productId: d.productId, name: d.name)
            let key = "\(ref.vendorId):\(ref.productId)"
            guard !seen.contains(key) else { continue }
            seen.insert(key)
            // A keyboard's list repeats the global mappings; show only what is specific to it.
            let maps = installedMappings(output(["property", "--matching", matchJSON(ref), "--get", "UserKeyMapping"]))
            out.append(DeviceStatus(device: ref, mappings: maps.filter { !global.contains($0) }))
        }
        return out
    }

    /// `hidutil --get` prints one entry per HID service. They hold the same list apart from any
    /// per-device mappings, so report the most common non-empty one rather than concatenating them.
    private static func installedMappings(_ text: String) -> [HIDMapping] {
        let lists = text.components(separatedBy: "UserKeyMapping").dropFirst().map(parse).filter { !$0.isEmpty }
        var counts: [[HIDMapping]: Int] = [:]
        for list in lists { counts[list, default: 0] += 1 }
        return counts.max { $0.value < $1.value }?.key ?? []
    }

    private static func parse(_ text: String) -> [HIDMapping] {
        var result: [HIDMapping] = []
        let blocks = text.components(separatedBy: "{").dropFirst()
        for b in blocks {
            func num(_ key: String) -> UInt64? {
                guard let r = b.range(of: key) else { return nil }
                let rest = b[r.upperBound...]
                let digits = rest.drop { !$0.isNumber }.prefix { $0.isNumber }
                return UInt64(digits)
            }
            if let s = num("HIDKeyboardModifierMappingSrc"), let d = num("HIDKeyboardModifierMappingDst") {
                result.append(HIDMapping(src: s, dst: d))
            }
        }
        return result
    }

    // MARK: LaunchAgent persistence

    static var launchAgentURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(agentLabel).plist")
    }
    static var launchAgentInstalled: Bool { FileManager.default.fileExists(atPath: launchAgentURL.path) }

    static func writeLaunchAgent() {
        writeLaunchAgent(global: installedGlobal, devices: installedDevices)
    }

    private static func writeLaunchAgent(global: [HIDMapping], devices: [DeviceRef: [HIDMapping]]) {
        var lines = [shellLine(command(global, matching: nil))]
        for (dev, maps) in devices { lines.append(shellLine(command(merged(global, maps), matching: dev))) }
        let plist: [String: Any] = [
            "Label": agentLabel,
            "ProgramArguments": ["/bin/sh", "-c", lines.joined(separator: "; ")],
            "RunAtLoad": true,
        ]
        do {
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try FileManager.default.createDirectory(at: launchAgentURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: launchAgentURL, options: .atomic)
            launchctl(["bootstrap", "gui/\(getuid())", launchAgentURL.path])
        } catch {
            Log.error("LaunchAgent write failed: \(error)")
        }
    }

    static func removeLaunchAgent() {
        launchctl(["bootout", "gui/\(getuid())/\(agentLabel)"])
        try? FileManager.default.removeItem(at: launchAgentURL)
    }

    // MARK: Helpers

    /// A keyboard's full list: its own mappings replace global ones with the same source key
    /// (hidutil honours only one mapping per source).
    private static func merged(_ global: [HIDMapping], _ device: [HIDMapping]) -> [HIDMapping] {
        let srcs = Set(device.map(\.src))
        return global.filter { !srcs.contains($0.src) } + device
    }

    private static func matchJSON(_ d: DeviceRef) -> String {
        guard d.vendorId == 0 else { return "{\"VendorID\":\(d.vendorId),\"ProductID\":\(d.productId)}" }
        // A built-in keyboard has no IDs, and matching on 0:0 also hits every internal sensor service.
        let name = d.name.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        return "{\"Product\":\"\(name)\",\"PrimaryUsagePage\":1,\"PrimaryUsage\":6}"
    }

    private static func mappingJSON(_ maps: [HIDMapping]) -> String {
        let entries = maps.map { "{\"HIDKeyboardModifierMappingSrc\":\($0.src),\"HIDKeyboardModifierMappingDst\":\($0.dst)}" }
        return "{\"UserKeyMapping\":[\(entries.joined(separator: ","))]}"
    }

    private static func command(_ maps: [HIDMapping], matching: DeviceRef?) -> [String] {
        var args = ["property"]
        if let matching { args += ["--matching", matchJSON(matching)] }
        args += ["--set", mappingJSON(maps)]
        return args
    }

    private static func shellLine(_ args: [String]) -> String {
        "/usr/bin/hidutil " + args.map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }.joined(separator: " ")
    }

    @discardableResult
    private static func run(_ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/hidutil")
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run(); p.waitUntilExit(); return p.terminationStatus } catch { Log.error("hidutil failed: \(error)"); return -1 }
    }

    private static func output(_ args: [String]) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/hidutil")
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(data: data, encoding: .utf8) ?? ""
    }

    private static func launchctl(_ args: [String]) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
        p.waitUntilExit()
    }
}
