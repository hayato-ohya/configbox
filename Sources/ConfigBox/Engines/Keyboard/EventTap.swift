import Foundation
import CoreGraphics

/// Thin wrapper around a session-level CGEventTap for keyboard, mouse and scroll events.
final class EventTap {
    /// Return the event to pass it through (possibly modified), or nil to swallow it.
    typealias Handler = (CGEventType, CGEvent) -> CGEvent?

    var handler: Handler?
    private var port: CFMachPort?
    private let mask: CGEventMask

    static let defaultMask: CGEventMask =
        (1 << CGEventType.keyDown.rawValue) |
        (1 << CGEventType.keyUp.rawValue) |
        (1 << CGEventType.flagsChanged.rawValue) |
        (1 << CGEventType.leftMouseDown.rawValue) |
        (1 << CGEventType.leftMouseDragged.rawValue) |
        (1 << CGEventType.leftMouseUp.rawValue) |
        (1 << CGEventType.rightMouseDown.rawValue) |
        (1 << CGEventType.rightMouseDragged.rawValue) |
        (1 << CGEventType.rightMouseUp.rawValue) |
        (1 << CGEventType.otherMouseDown.rawValue) |
        (1 << CGEventType.otherMouseDragged.rawValue) |
        (1 << CGEventType.otherMouseUp.rawValue) |
        (1 << CGEventType.scrollWheel.rawValue)

    let location: CGEventTapLocation

    init(mask: CGEventMask = EventTap.defaultMask, location: CGEventTapLocation = .cgSessionEventTap) {
        self.mask = mask
        self.location = location
    }
    private var source: CFRunLoopSource?

    var isRunning: Bool { port != nil }

    @discardableResult
    func start() -> Bool {
        guard port == nil else { return true }
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let tap = Unmanaged<EventTap>.fromOpaque(refcon).takeUnretainedValue()
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                tap.noteDisabled(byTimeout: type == .tapDisabledByTimeout)
                tap.reenable()
                return Unmanaged.passUnretained(event)
            }
            tap.lastEventTime = CFAbsoluteTimeGetCurrent()
            guard let handler = tap.handler else { return Unmanaged.passUnretained(event) }
            if let out = handler(type, event) { return Unmanaged.passUnretained(out) }
            return nil
        }

        guard let port = CGEvent.tapCreate(tap: location,
                                           place: .headInsertEventTap,
                                           options: .defaultTap,
                                           eventsOfInterest: mask,
                                           callback: callback,
                                           userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
            Log.error("CGEventTap creation failed (Accessibility permission missing?)")
            return false
        }
        self.port = port
        source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        if mask == EventTap.defaultMask { Log.info("Event tap started") }
        return true
    }

    func stop() {
        guard let port else { return }
        CGEvent.tapEnable(tap: port, enable: false)
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        CFMachPortInvalidate(port)
        self.port = nil
        self.source = nil
    }

    func reenable() {
        if let port { CGEvent.tapEnable(tap: port, enable: true) }
    }

    // MARK: Diagnostics

    /// When the tap last received an event (0 = never).
    fileprivate(set) var lastEventTime: CFAbsoluteTime = 0
    private(set) var disabledCount = 0
    private(set) var lastDisabled: (time: Date, byTimeout: Bool)?
    private static let timeStamp: DateFormatter = { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"; return f }()

    /// The system switches a tap off when its callback is too slow (timeout) or for secure input
    /// (user input). It is turned back on right away; the log shows how often that happens.
    fileprivate func noteDisabled(byTimeout: Bool) {
        disabledCount += 1
        lastDisabled = (Date(), byTimeout)
        guard mask == EventTap.defaultMask else { return }
        Log.info("Event tap was disabled by the system (\(byTimeout ? "timeout" : "user input"), #\(disabledCount)); re-enabling")
        // Confirm on the next turn of the run loop that the re-enable took.
        DispatchQueue.main.async { [weak self] in
            guard let self, let port = self.port, !CGEvent.tapIsEnabled(tap: port) else { return }
            Log.error("Event tap is still disabled after re-enabling")
        }
    }

    /// One line for the log: whether the tap exists, is valid and enabled, and when it last saw an event.
    var statusDescription: String {
        guard let port else { return "not running" }
        let valid = CFMachPortIsValid(port)
        let enabled = CGEvent.tapIsEnabled(tap: port)
        let last = lastEventTime == 0 ? "never" : String(format: "%.1f s ago", CFAbsoluteTimeGetCurrent() - lastEventTime)
        let disabled = lastDisabled.map { " (last \($0.byTimeout ? "timeout" : "user input") \(Self.timeStamp.string(from: $0.time)))" } ?? ""
        return "\(valid ? "valid" : "INVALID"), \(enabled ? "enabled" : "DISABLED"), last event \(last), disabled \(disabledCount)×\(disabled)"
    }

    /// True when the tap exists but the system has it switched off or its port died.
    var isBroken: Bool {
        guard let port else { return false }
        return !CFMachPortIsValid(port) || !CGEvent.tapIsEnabled(tap: port)
    }

    /// Re-creates the tap from scratch (same handler), for when its port was invalidated.
    func restart() {
        stop()
        start()
    }
}
