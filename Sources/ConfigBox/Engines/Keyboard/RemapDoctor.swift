import AppKit

/// "Re-apply Key Remaps" in the menu bar menu: logs the state of every layer key remapping depends on,
/// then puts each layer back, so a failure can be fixed without a relaunch.
enum RemapDoctor {
    static func checkAndRepair(showResult: Bool = true) {
        let router = InputRouter.shared
        let tap = router.tap
        var lines = [
            "event tap: \(tap.statusDescription)",
            "keyboard engine: \(router.keyboardEnabled ? "on" : "OFF")",
            "recording a shortcut: \(router.recording ? "YES (rules bypassed)" : "no")",
            "key device tracker: \(KeyDeviceTracker.shared.isRunning ? "running" : "not running")",
        ]
        var problems: [String] = []
        if !tap.isRunning || tap.isBroken { problems.append(L("The event tap that runs key macros was not working.")) }
        if !router.keyboardEnabled { problems.append(L("Keyboard shortcuts & remapping is turned off.")) }
        if router.recording { problems.append(L("ConfigBox was still recording a shortcut, which pauses all rules.")) }

        HIDUtil.diagnose { hid, hidOK in
            lines += hid.map { "HID " + $0 }
            if !hidOK { problems.append(L("A keyboard had lost its system-level remapping.")) }
            Log.info("remap check (\(problems.isEmpty ? "no problem found" : "\(problems.count) problem(s)")):\n    "
                     + lines.joined(separator: "\n    "))

            if router.recording { RecordingGate.reset() }
            router.repairTap()
            router.apply(config: ConfigStore.shared.config)
            HIDUtil.reapply(reason: "manual re-apply")

            guard showResult else { return }
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = L("Key remaps re-applied")
            alert.informativeText = problems.isEmpty
                ? L("No problem was found.")
                : problems.map { "• " + $0 }.joined(separator: "\n")
            alert.addButton(withTitle: L("OK"))
            alert.runModal()
        }
    }
}
