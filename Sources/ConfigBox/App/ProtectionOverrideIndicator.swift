import AppKit
import ApplicationServices
import CoreFoundation
import Foundation
import os

/// Hides the persistent "System & App Protection Override" Live Activity pill and its white
/// fallback menu bar icon introduced in macOS 27.3.
///
/// On macOS 27.3 RC / 27.3.1+:
/// - `com.apple.liveactivitiesd` → `AppAuthorizationRecords` suppresses the blue Live Activity pill.
/// - `AXVisualSupportAgent` → `NSStatusItem VisibleCC Item-0` is kept for compatibility with 27.3 beta 3,
///   but macOS 27.3 release / 27.3.1 ignores it for the white fallback menu bar icon.
/// - `MenuBarAgent` actually decides whether that fallback icon stays visible using Control Center's
///   `trackedApplications` allowlist inside `~/Library/Group Containers/group.com.apple.controlcenter/Library/Preferences`.
///   Because `MenuBarAgent` ignores `isAllowed = false` at creation time and only obeys a transition
///   from `true` → `false` after the icon exists, we flip the entry when needed and watch for login,
///   wake, and `MenuBarAgent` / `AXVisualSupportAgent` restarts.
enum ProtectionOverrideIndicator {
    static let liveActivitiesDomain = "com.apple.liveactivitiesd"
    static let appAuthorizationRecordsKey = "AppAuthorizationRecords"
    static let agentBundleID = "com.apple.accessibility.AXVisualSupportAgent"
    static let statusItemVisibleKey = "NSStatusItem VisibleCC Item-0"

    static let controlCenterGroupName = "group.com.apple.controlcenter"
    static let trackedApplicationsKey = "trackedApplications"

    private static let enabledDefaultsKey = "hideProtectionOverrideIcon"
    private static let bookmarkDefaultsKey = "protectionOverride.controlCenterBookmark"
    private static let trackedBackupKey = "protectionOverride.originalTrackedEntry"
    private static let duplicatesBackupKey = "protectionOverride.originalDuplicateEntries"

    private static let workQueue = DispatchQueue(label: "com.hayato.configbox.protection-indicator", qos: .utility)
    private static let pendingWrites = DispatchGroup()
    private static let stateLock = OSAllocatedUnfairLock(initialState: RuntimeState())

    private struct RuntimeState {
        var session = 0
        var isRunning = false
        var isFlipping = false
        var lastAutoFlip: Date = .distantPast
        var lastFlipFailed = false
        var needsAccess = false
        var statusError: String?
    }

    private static var workspaceObservers: [NSObjectProtocol] = []
    private static var verifyTimer: Timer?
    private static let autoFlipCooldown: TimeInterval = 30
    private static let flipConfirmDelay: TimeInterval = 1.5

    // MARK: - Availability & State

    static var isSupported: Bool {
        isSupported(version: ProcessInfo.processInfo.operatingSystemVersion)
    }

    static func isSupported(version: OperatingSystemVersion) -> Bool {
        if version.majorVersion != 27 { return version.majorVersion > 27 }
        return version.minorVersion >= 3
    }

    /// Live Activity preference state captured at launch, to remind the user to log out or restart
    /// if the `AppAuthorizationRecords` setting changed during this session.
    static let liveActivityBlockedAtLaunch = isLiveActivityBlocked(using: systemBackend)

    static var isLiveActivityBlocked: Bool { isLiveActivityBlocked(using: systemBackend) }

    /// Persisted toggle state. Falls back to the legacy preference check so users who enabled the
    /// earlier implementation keep their toggle on seamlessly after updating.
    static var isEnabled: Bool {
        if let saved = UserDefaults.standard.object(forKey: enabledDefaultsKey) as? Bool {
            return saved
        }
        return isHidden(using: systemBackend)
    }

    /// Legacy check verifying both `AppAuthorizationRecords` and `NSStatusItem VisibleCC Item-0`.
    static var isHidden: Bool { isHidden(using: systemBackend) }

    static var lastError: String? { stateLock.withLock { $0.statusError } }
    static var needsControlCenterAccess: Bool { stateLock.withLock { $0.needsAccess } || !hasControlCenterAccess }

    // MARK: - Control Center Access (no Full Disk Access required)

    static var controlCenterPrefsDir: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Group Containers/\(controlCenterGroupName)/Library/Preferences", isDirectory: true)
    }

    static var controlCenterDomainPath: String {
        controlCenterPrefsDir.appendingPathComponent(controlCenterGroupName).path
    }

    private static var controlCenterPlistURL: URL {
        controlCenterPrefsDir.appendingPathComponent("\(controlCenterGroupName).plist")
    }

    /// Actually tries opening Control Center's preferences (POSIX `isReadableFile` can give false
    /// positives when TCC blocks reading a Group Container plist).
    static var hasControlCenterAccess: Bool {
        if canOpenForReading(controlCenterPlistURL.path) { return true }
        return (try? FileManager.default.contentsOfDirectory(atPath: controlCenterPrefsDir.path)) != nil
    }

    private static func canOpenForReading(_ path: String) -> Bool {
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else { return false }
        close(fd)
        return true
    }

    static func restoreBookmark() {
        guard let data = UserDefaults.standard.data(forKey: bookmarkDefaultsKey) else { return }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: .withSecurityScope,
                                 bookmarkDataIsStale: &stale) else { return }
        _ = url.startAccessingSecurityScopedResource()
        if stale, let fresh = try? url.bookmarkData(options: .withSecurityScope,
                                                    includingResourceValuesForKeys: nil, relativeTo: nil) {
            UserDefaults.standard.set(fresh, forKey: bookmarkDefaultsKey)
        }
    }

    @MainActor
    @discardableResult
    static func requestControlCenterAccess() -> Bool {
        let target = controlCenterPrefsDir.standardizedFileURL
        NSApp.activate(ignoringOtherApps: true)
        // Touching the folder first triggers macOS's "data from other apps" prompt.
        let fd = open(target.path, O_RDONLY)
        if fd >= 0 { close(fd) }

        let delegate = OnlyTargetDelegate(path: target.path)
        let panel = NSOpenPanel()
        panel.delegate = delegate
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.showsHiddenFiles = true
        panel.directoryURL = target
        panel.prompt = L("Allow")
        panel.title = L("Allow Access to Menu Bar Settings")
        panel.message = L("Click Allow to choose this “Preferences” folder. ConfigBox changes only Control Center’s menu bar entry for the Protection Override icon.")

        guard panel.runModal() == .OK,
              let picked = panel.url?.standardizedFileURL,
              picked.path == target.path else { return false }

        if let bookmark = try? picked.bookmarkData(options: .withSecurityScope,
                                                   includingResourceValuesForKeys: nil, relativeTo: nil) {
            UserDefaults.standard.set(bookmark, forKey: bookmarkDefaultsKey)
        }
        _ = picked.startAccessingSecurityScopedResource()
        let accessible = hasControlCenterAccess
        if accessible {
            stateLock.withLock { $0.needsAccess = false }
        }
        return accessible
    }

    private final class OnlyTargetDelegate: NSObject, NSOpenSavePanelDelegate {
        let path: String
        init(path: String) { self.path = path }
        func panel(_ sender: Any, shouldEnable url: URL) -> Bool {
            let p = url.standardizedFileURL.path
            return p == path || path.hasPrefix(p + "/")
        }
    }

    // MARK: - Public Controls

    /// Called once at app launch. Restores the security-scoped bookmark and starts enforcement if enabled.
    @MainActor
    static func startIfEnabled() {
        guard isSupported else { return }
        restoreBookmark()
        if isEnabled {
            _ = setHidden(true, using: systemBackend)
            startMonitoring()
            if hasControlCenterAccess {
                scheduleFlip(reason: "launch", delay: 1.5, manual: false)
            } else {
                stateLock.withLock { $0.needsAccess = true }
            }
        }
    }

    /// Enables or disables hiding. Returns `true` if the preference update succeeded.
    @MainActor
    @discardableResult
    static func setHidden(_ hidden: Bool) -> Bool {
        UserDefaults.standard.set(hidden, forKey: enabledDefaultsKey)
        stateLock.withLock {
            $0.statusError = nil
            if !hidden { $0.needsAccess = false }
        }

        let prefsOK = setHidden(hidden, using: systemBackend)
        if hidden {
            startMonitoring()
            if hasControlCenterAccess {
                scheduleFlip(reason: "enable", delay: 0.2, manual: true)
            } else {
                stateLock.withLock { $0.needsAccess = true }
            }
            return prefsOK
        } else {
            stopMonitoring()
            let restored = restoreTrackedApplications()
            return prefsOK && restored
        }
    }

    /// Immediately performs the `true → false` flip on Control Center's allowlist to dismiss the icon.
    @MainActor
    static func hideNow(completion: ((Bool) -> Void)? = nil) {
        guard isSupported, isEnabled else {
            completion?(false)
            return
        }
        stateLock.withLock { $0.statusError = nil }
        performFlip(manual: true, settleDelay: 0, completion: completion)
    }

    /// Lets any in-flight `true → false` flip finish writing `false` before ConfigBox exits.
    static func finishPendingWrites() {
        stateLock.withLock {
            $0.isRunning = false
            $0.session += 1
        }
        _ = pendingWrites.wait(timeout: .now() + 2.0)
    }

    // MARK: - Monitoring

    @MainActor
    private static func startMonitoring() {
        let alreadyRunning = stateLock.withLock { state -> Bool in
            if state.isRunning { return true }
            state.isRunning = true
            return false
        }
        guard !alreadyRunning else { return }

        let nc = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(
            nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    guard isEnabled, hasControlCenterAccess else { return }
                    resetCooldown()
                    scheduleFlip(reason: "wake", delay: 2.5, manual: false)
                }
            }
        )
        workspaceObservers.append(
            nc.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { note in
                let bid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
                MainActor.assumeIsolated {
                    guard isEnabled, hasControlCenterAccess else { return }
                    if bid == "com.apple.MenuBarAgent" || bid == agentBundleID {
                        resetCooldown()
                        scheduleFlip(reason: "agent-launch", delay: 4.0, manual: false)
                    }
                }
            }
        )

        verifyTimer?.invalidate()
        verifyTimer = Timer.scheduledTimer(withTimeInterval: 15.0, repeats: true) { _ in
            Task { @MainActor in
                checkAndHideIfVisible()
            }
        }
        verifyTimer?.tolerance = 3.0
    }

    @MainActor
    private static func stopMonitoring() {
        stateLock.withLock {
            $0.isRunning = false
            $0.session += 1
        }
        verifyTimer?.invalidate()
        verifyTimer = nil
        let nc = NSWorkspace.shared.notificationCenter
        for obs in workspaceObservers { nc.removeObserver(obs) }
        workspaceObservers.removeAll()
    }

    private static func resetCooldown() {
        stateLock.withLock { $0.lastAutoFlip = .distantPast }
    }

    @MainActor
    private static func checkAndHideIfVisible() {
        guard isEnabled, !needsControlCenterAccess, AXIsProcessTrusted() else { return }
        let busy = stateLock.withLock { $0.isFlipping }
        guard !busy else { return }

        workQueue.async {
            guard iconStateViaAX() == .visible else { return }
            let canFlip = stateLock.withLock { state -> Bool in
                guard state.isRunning, !state.isFlipping else { return false }
                return Date().timeIntervalSince(state.lastAutoFlip) >= autoFlipCooldown
            }
            guard canFlip else { return }
            Log.info("Protection override fallback icon is visible; flipping Control Center allowlist")
            DispatchQueue.main.async {
                performFlip(manual: false, settleDelay: 0, completion: nil)
            }
        }
    }

    @MainActor
    private static func scheduleFlip(reason: String, delay: TimeInterval, manual: Bool) {
        let startedSession = stateLock.withLock { $0.session }
        Log.info("Scheduling protection override icon hide (\(reason), delay=\(delay)s)")
        performFlip(manual: manual, settleDelay: delay, expectedSession: startedSession, completion: nil)
    }

    @MainActor
    private static func performFlip(
        manual: Bool,
        settleDelay: TimeInterval,
        expectedSession: Int? = nil,
        completion: ((Bool) -> Void)?
    ) {
        let session = expectedSession ?? stateLock.withLock { $0.session }
        let began = stateLock.withLock { state -> Bool in
            guard state.session == session, !state.isFlipping else { return false }
            if !manual && Date().timeIntervalSince(state.lastAutoFlip) < autoFlipCooldown { return false }
            state.isFlipping = true
            if !manual { state.lastAutoFlip = Date() }
            return true
        }
        guard began else {
            completion?(false)
            return
        }

        let domainPath = controlCenterDomainPath
        pendingWrites.enter()
        workQueue.async {
            defer {
                stateLock.withLock { $0.isFlipping = false }
                pendingWrites.leave()
            }

            if settleDelay > 0 {
                Thread.sleep(forTimeInterval: settleDelay)
            }

            guard stateLock.withLock({ $0.session == session }) else {
                // Still make sure the entry is not left allowed.
                _ = writeTrackedAllowed(false, domainPath: domainPath, target: agentBundleID)
                DispatchQueue.main.async { completion?(false) }
                return
            }

            // Flip allowed: true → wait for MenuBarAgent to notice → allowed: false.
            let step1 = writeTrackedAllowed(true, domainPath: domainPath, target: agentBundleID)
            let step2: WriteResult
            switch step1 {
            case .ok:
                Thread.sleep(forTimeInterval: flipConfirmDelay)
                step2 = writeTrackedAllowed(false, domainPath: domainPath, target: agentBundleID)
            case .failed:
                step2 = step1
            }

            if case .ok = step1, case .ok = step2 {
                stateLock.withLock {
                    $0.lastFlipFailed = false
                    $0.needsAccess = false
                    $0.statusError = nil
                }
                Log.info("Flipped Control Center trackedApplications for \(agentBundleID) (true → false)")
                DispatchQueue.main.async { completion?(true) }
                return
            }

            let failure = (step1.isOK ? step2 : step1)
            let needsAccess = failure.isAccessDenied
            let message = failure.localizedDescription
            stateLock.withLock {
                $0.lastFlipFailed = true
                $0.needsAccess = needsAccess
                $0.statusError = message
            }
            Log.error("Failed to flip Control Center trackedApplications: \(failure.debugSummary)")
            DispatchQueue.main.async { completion?(false) }
        }
    }

    // MARK: - AX Visibility Check

    private enum IconState { case visible, hidden, unavailable }

    private static func iconStateViaAX() -> IconState {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: agentBundleID).first else {
            return .unavailable
        }
        let axPID = app.processIdentifier
        let appEl = AXUIElementCreateApplication(axPID)
        AXUIElementSetMessagingTimeout(appEl, 0.2)

        var extrasRef: CFTypeRef?
        let extrasStatus = AXUIElementCopyAttributeValue(appEl, "AXExtrasMenuBar" as CFString, &extrasRef)
        if extrasStatus == .noValue { return .hidden }
        guard extrasStatus == .success, let extrasRef, CFGetTypeID(extrasRef) == AXUIElementGetTypeID() else {
            return .unavailable
        }

        var childrenRef: CFTypeRef?
        let childrenStatus = AXUIElementCopyAttributeValue(extrasRef as! AXUIElement, kAXChildrenAttribute as CFString, &childrenRef)
        guard childrenStatus == .success, let children = childrenRef as? [AXUIElement] else {
            return .unavailable
        }

        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, 0.2)
        var uncertain = false

        for child in children {
            guard let rect = axElementFrame(child), rect.width > 4, rect.height > 4 else {
                uncertain = true
                continue
            }
            var hitEl: AXUIElement?
            let err = AXUIElementCopyElementAtPosition(systemWide, Float(rect.midX), Float(rect.midY), &hitEl)
            if err == .success, let hitEl {
                var hitPID: pid_t = 0
                if AXUIElementGetPid(hitEl, &hitPID) == .success, hitPID > 0 {
                    if hitPID == axPID { return .visible }
                } else {
                    uncertain = true
                }
            } else {
                uncertain = true
            }
        }
        return uncertain ? .unavailable : .hidden
    }

    private static func axElementFrame(_ element: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posRef, let sizeRef,
              CFGetTypeID(posRef) == AXValueGetTypeID(),
              CFGetTypeID(sizeRef) == AXValueGetTypeID() else { return nil }
        var pos = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posRef as! AXValue, .cgPoint, &pos),
              AXValueGetValue(sizeRef as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: pos, size: size)
    }

    // MARK: - Control Center trackedApplications Storage

    private enum ReadError: Error {
        case unavailable(String)
        case malformed(String)
    }

    private enum WriteResult {
        case ok
        case failed(reason: String, accessDenied: Bool)

        var isOK: Bool { if case .ok = self { true } else { false } }
        var isAccessDenied: Bool { if case .failed(_, let denied) = self { denied } else { false } }
        var debugSummary: String {
            switch self {
            case .ok: "ok"
            case .failed(let reason, let denied): "\(reason) (accessDenied=\(denied))"
            }
        }
        var localizedDescription: String {
            switch self {
            case .ok: ""
            case .failed(let reason, let denied):
                denied
                    ? L("Could not read Control Center’s menu bar preferences. Click “Allow Access…” and choose the Preferences folder.")
                    : L("Could not update Control Center’s menu bar list (%@).", reason)
            }
        }
    }

    /// Reads and writes via `cfprefsd` using `_CFPreferences*WithContainer`, which avoids path
    /// ambiguities for Group Container domains and handles renamed home directories cleanly.
    private struct ContainerPreferences {
        private typealias CopyValues = @convention(c) (CFArray?, CFString, CFString, CFString, CFString) -> Unmanaged<CFDictionary>?
        private typealias SetValue = @convention(c) (CFString, CFPropertyList, CFString, CFString, CFString, CFString) -> Void
        private typealias Synchronize = @convention(c) (CFString, CFString, CFString, CFString) -> DarwinBoolean

        private let container: CFString
        private let domain: CFString
        private let copyValues: CopyValues
        private let setValue: SetValue
        private let synchronize: Synchronize

        init?(home: String = NSHomeDirectory()) {
            let folder = home + "/Library/Group Containers/" + controlCenterGroupName
            let process = UnsafeMutableRawPointer(bitPattern: -2)
            guard let copy = dlsym(process, "_CFPreferencesCopyMultipleWithContainer"),
                  let set = dlsym(process, "_CFPreferencesSetValueWithContainer"),
                  let sync = dlsym(process, "_CFPreferencesSynchronizeWithContainer") else { return nil }
            container = folder as CFString
            domain = controlCenterGroupName as CFString
            copyValues = unsafeBitCast(copy, to: CopyValues.self)
            setValue = unsafeBitCast(set, to: SetValue.self)
            synchronize = unsafeBitCast(sync, to: Synchronize.self)
        }

        func values() -> (dict: NSDictionary?, synced: Bool) {
            let synced = synchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost, container).boolValue
            let dict = copyValues(nil, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost, container)?.takeRetainedValue() as NSDictionary?
            return (dict, synced)
        }

        func write(_ data: Data, key: String) -> Bool {
            setValue(key as CFString, data as CFData, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost, container)
            _ = synchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost, container)
            return values().dict?[key] as? Data == data
        }
    }

    private static func readTrackedData(domainPath: String) throws -> (data: Data?, usedContainer: Bool) {
        // 1. Try absolute domain path via standard CFPreferences first.
        let domain = domainPath as CFString
        let synced = CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        if synced {
            if let raw = CFPreferencesCopyValue(trackedApplicationsKey as CFString, domain,
                                                kCFPreferencesCurrentUser, kCFPreferencesAnyHost) {
                guard let data = raw as? Data else {
                    throw ReadError.malformed("trackedApplications type=\(type(of: raw))")
                }
                return (data, false)
            }
            if let keys = CFPreferencesCopyKeyList(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost),
               CFArrayGetCount(keys) > 0 {
                return (nil, false)
            }
        }

        // 2. Fallback to container-scoped CFPreferences API (handles renamed homes & Group Container routing).
        if let container = ContainerPreferences() {
            let res = container.values()
            if let values = res.dict, values.count > 0 {
                guard let raw = values[trackedApplicationsKey] else { return (nil, true) }
                guard let data = raw as? Data else {
                    throw ReadError.malformed("container trackedApplications type=\(type(of: raw))")
                }
                return (data, true)
            }
            throw ReadError.unavailable("cfprefs synced=\(synced), containerSynced=\(res.synced), keys=\(res.dict?.count ?? -1)")
        }

        throw ReadError.unavailable("cfprefs synced=\(synced), no container API")
    }

    private static func writeTrackedData(_ data: Data, domainPath: String, useContainer: Bool) -> Bool {
        if useContainer, let container = ContainerPreferences() {
            return container.write(data, key: trackedApplicationsKey)
        }
        let domain = domainPath as CFString
        CFPreferencesSetValue(trackedApplicationsKey as CFString, data as CFData, domain,
                              kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        let synced = CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        let verify = CFPreferencesCopyValue(trackedApplicationsKey as CFString, domain,
                                            kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? Data
        if synced && verify == data { return true }
        // Fallback to container API if direct domain write didn't stick.
        if let container = ContainerPreferences() {
            return container.write(data, key: trackedApplicationsKey)
        }
        return false
    }

    private static func writeTrackedAllowed(_ allowed: Bool, domainPath: String, target: String) -> WriteResult {
        let read: (data: Data?, usedContainer: Bool)
        do {
            read = try readTrackedData(domainPath: domainPath)
        } catch ReadError.unavailable(let detail) {
            return .failed(reason: detail, accessDenied: true)
        } catch ReadError.malformed(let detail) {
            return .failed(reason: detail, accessDenied: false)
        } catch {
            return .failed(reason: "\(error)", accessDenied: false)
        }

        let entries: [Any]
        do {
            entries = try trackedEntries(from: read.data)
        } catch {
            return .failed(reason: "trackedApplications plist parse failed", accessDenied: false)
        }

        guard let updated = setAgentAllowed(allowed, in: entries, target: target) else {
            return .failed(reason: "entry shape mismatch", accessDenied: false)
        }
        guard let data = try? PropertyListSerialization.data(fromPropertyList: updated, format: .binary, options: 0) else {
            return .failed(reason: "plist encode failed", accessDenied: false)
        }
        saveTrackedBackup(entries: entries, target: target)
        guard writeTrackedData(data, domainPath: domainPath, useContainer: read.usedContainer) else {
            return .failed(reason: "write rejected (allowed=\(allowed), container=\(read.usedContainer))", accessDenied: false)
        }
        return .ok
    }

    private static func saveTrackedBackup(entries: [Any], target: String) {
        let defaults = UserDefaults.standard
        let pairs = trackedIndices(in: entries, target: target).map { [entries[$0], entries[$0 + 1]] }
        if defaults.object(forKey: trackedBackupKey) == nil {
            defaults.set(pairs.first ?? [], forKey: trackedBackupKey)
        }
        let saved = defaults.array(forKey: duplicatesBackupKey) ?? []
        let added = pairs.dropFirst(1 + saved.count / 2)
        if !added.isEmpty {
            defaults.set(saved + added.joined(), forKey: duplicatesBackupKey)
        }
    }

    @discardableResult
    private static func restoreTrackedApplications() -> Bool {
        let defaults = UserDefaults.standard
        guard let first = defaults.array(forKey: trackedBackupKey) else { return true }
        guard let read = try? readTrackedData(domainPath: controlCenterDomainPath),
              var entries = try? trackedEntries(from: read.data),
              first.isEmpty || first.count == 2 else { return false }

        let duplicates = defaults.array(forKey: duplicatesBackupKey) ?? []
        guard duplicates.count.isMultiple(of: 2) else { return false }

        let matches = trackedIndices(in: entries, target: agentBundleID)
        for offset in stride(from: 0, to: duplicates.count, by: 2) {
            let pair = duplicates[offset...(offset + 1)]
            let match = 1 + offset / 2
            if match < matches.count {
                entries.replaceSubrange(matches[match]..<(matches[match] + 2), with: pair)
            } else {
                entries.append(contentsOf: pair)
            }
        }
        if let index = matches.first {
            entries.replaceSubrange(index..<(index + 2), with: first)
        } else if !first.isEmpty {
            entries.insert(contentsOf: first, at: 0)
        }
        guard let data = try? PropertyListSerialization.data(fromPropertyList: entries, format: .binary, options: 0),
              writeTrackedData(data, domainPath: controlCenterDomainPath, useContainer: read.usedContainer) else { return false }
        defaults.removeObject(forKey: trackedBackupKey)
        defaults.removeObject(forKey: duplicatesBackupKey)
        return true
    }

    // MARK: - Pure trackedApplications Helpers (unit-tested)

    static func trackedEntries(from data: Data?) throws -> [Any] {
        guard let data else { return [] }
        guard let entries = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [Any],
              entries.count.isMultiple(of: 2) else {
            throw ReadError.malformed("not an even-length array")
        }
        return entries
    }

    static func isAgentAllowed(in entries: [Any], target: String) -> Bool? {
        let matches = trackedIndices(in: entries, target: target)
        guard let first = matches.first,
              let allowed = (entries[first + 1] as? [String: Any])?["isAllowed"] as? Bool,
              matches.dropFirst().allSatisfy({ (entries[$0 + 1] as? [String: Any])?["isAllowed"] as? Bool == allowed })
        else { return nil }
        return allowed
    }

    static func setAgentAllowed(_ allowed: Bool, in entries: [Any], target: String) -> [Any]? {
        var updated = entries
        let matches = trackedIndices(in: entries, target: target)
        for index in matches {
            guard var value = entries[index + 1] as? [String: Any] else { return nil }
            value["isAllowed"] = allowed
            updated[index + 1] = value
        }
        if matches.isEmpty {
            let key: [String: Any] = ["bundle": ["_0": target]]
            let value: [String: Any] = ["isAllowed": allowed, "location": key, "menuItemLocations": [key]]
            updated.insert(contentsOf: [key, value], at: 0)
        }
        return updated
    }

    private static func trackedIndices(in entries: [Any], target: String) -> [Int] {
        stride(from: 0, to: entries.count, by: 2).filter { idx in
            guard let dict = entries[idx] as? [String: Any],
                  let bundle = dict["bundle"] as? [String: Any],
                  let id = bundle["_0"] as? String else { return false }
            return id == target
        }
    }

    // MARK: - Testable Core (Live Activities & Legacy Visibility Key)

    protocol PreferencesBackend {
        func copyValue(key: String, domain: String, currentHost: Bool) -> Any?
        func setValue(_ value: Any?, key: String, domain: String, currentHost: Bool)
        func synchronize(domain: String, currentHost: Bool) -> Bool
    }

    struct SystemPreferencesBackend: PreferencesBackend {
        func copyValue(key: String, domain: String, currentHost: Bool) -> Any? {
            let host = currentHost ? kCFPreferencesCurrentHost : kCFPreferencesAnyHost
            return CFPreferencesCopyValue(key as CFString, domain as CFString, kCFPreferencesCurrentUser, host)
        }

        func setValue(_ value: Any?, key: String, domain: String, currentHost: Bool) {
            let host = currentHost ? kCFPreferencesCurrentHost : kCFPreferencesAnyHost
            CFPreferencesSetValue(key as CFString, value as CFPropertyList?, domain as CFString, kCFPreferencesCurrentUser, host)
        }

        func synchronize(domain: String, currentHost: Bool) -> Bool {
            let host = currentHost ? kCFPreferencesCurrentHost : kCFPreferencesAnyHost
            return CFPreferencesSynchronize(domain as CFString, kCFPreferencesCurrentUser, host)
        }
    }

    private static let systemBackend = SystemPreferencesBackend()

    static func isLiveActivityBlocked(using backend: PreferencesBackend) -> Bool {
        let records = backend.copyValue(key: appAuthorizationRecordsKey, domain: liveActivitiesDomain, currentHost: false) as? [String: Any]
        return isFalseValue(records?[agentBundleID])
    }

    static func isHidden(using backend: PreferencesBackend) -> Bool {
        let liveActivityBlocked = isLiveActivityBlocked(using: backend)
        let statusItemHidden = isFalseValue(backend.copyValue(key: statusItemVisibleKey, domain: agentBundleID, currentHost: true))
        return liveActivityBlocked && statusItemHidden
    }

    @discardableResult
    static func setHidden(_ hidden: Bool, using backend: PreferencesBackend) -> Bool {
        var records = (backend.copyValue(key: appAuthorizationRecordsKey, domain: liveActivitiesDomain, currentHost: false) as? [String: Any]) ?? [:]
        if hidden {
            // Store boolean false to match macOS's own entries in AppAuthorizationRecords.
            records[agentBundleID] = false
            backend.setValue(records, key: appAuthorizationRecordsKey, domain: liveActivitiesDomain, currentHost: false)
            backend.setValue(false, key: statusItemVisibleKey, domain: agentBundleID, currentHost: true)
        } else {
            records.removeValue(forKey: agentBundleID)
            backend.setValue(records, key: appAuthorizationRecordsKey, domain: liveActivitiesDomain, currentHost: false)
            backend.setValue(nil, key: statusItemVisibleKey, domain: agentBundleID, currentHost: true)
        }

        let liveSynced = backend.synchronize(domain: liveActivitiesDomain, currentHost: false)
        let agentSynced = backend.synchronize(domain: agentBundleID, currentHost: true)
        let matches = isHidden(using: backend) == hidden

        if liveSynced && agentSynced && matches {
            Log.info("Protection override preferences set to hidden=\(hidden)")
            return true
        }
        Log.error("Failed to update protection override preferences (hidden=\(hidden), liveSynced=\(liveSynced), agentSynced=\(agentSynced), matches=\(matches))")
        return false
    }

    /// Accepts both booleans (`<false/>`) and integers (`<integer>0</integer>`) because macOS writes
    /// booleans while common Terminal workarounds write integer 0.
    private static func isFalseValue(_ value: Any?) -> Bool {
        if let boolValue = value as? Bool { return !boolValue }
        if let intValue = value as? Int { return intValue == 0 }
        return false
    }
}
