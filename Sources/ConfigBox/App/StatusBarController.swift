import AppKit

final class StatusBarController: NSObject, NSMenuDelegate {
    private var item: NSStatusItem?
    private let store = ConfigStore.shared

    func setVisible(_ visible: Bool) {
        if visible, item == nil {
            let it = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            if let url = Bundle.main.url(forResource: "MenuBarIcon", withExtension: "png"), let img = NSImage(contentsOf: url) {
                // Template image: macOS tints it for light / dark menu bars and the active state.
                if let url2 = Bundle.main.url(forResource: "MenuBarIcon@2x", withExtension: "png"), let rep = NSImageRep(contentsOf: url2) { img.addRepresentation(rep) }
                img.isTemplate = true
                img.size = NSSize(width: 20, height: 20)
                it.button?.image = img
            } else {
                it.button?.image = NSImage(systemSymbolName: "shippingbox", accessibilityDescription: "ConfigBox")
            }
            let menu = NSMenu()
            menu.delegate = self
            it.menu = menu
            item = it
        } else if !visible, let it = item {
            NSStatusBar.system.removeStatusItem(it)
            item = nil
        }
    }

    @MainActor func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let g = store.config.general
        menu.addItem(withTitle: L("Open ConfigBox…"), action: #selector(openWindow), keyEquivalent: ",").target = self
        menu.addItem(withTitle: L("Event Viewer…"), action: #selector(openEventViewer), keyEquivalent: "").target = self
        menu.addItem(withTitle: L("HID Device Manager…"), action: #selector(openHIDManager), keyEquivalent: "").target = self
        let profileMenu = NSMenu()
        for p in store.profiles {
            let item = NSMenuItem(title: p.name, action: #selector(selectProfile(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = p.id
            item.state = p.id == store.activeProfileID ? .on : .off
            profileMenu.addItem(item)
        }
        profileMenu.addItem(.separator())
        let manage = NSMenuItem(title: L("Manage Profiles…"), action: #selector(openProfilesSettings), keyEquivalent: "")
        manage.target = self
        profileMenu.addItem(manage)
        let profileItem = NSMenuItem(title: L("Profile: %@", store.activeProfile.name), action: nil, keyEquivalent: "")
        profileItem.submenu = profileMenu
        menu.addItem(profileItem)
        menu.addItem(.separator())
        add(menu, "Keyboard Shortcuts & Remapping", #selector(toggleKeyboard), g.keyboardEnabled)
        add(menu, "Trackpad Gestures", #selector(toggleTrackpad), g.trackpadEnabled)
        add(menu, "Mouse Triggers", #selector(toggleMouse), g.mouseEnabled)
        add(menu, "Window Switcher", #selector(toggleSwitcher), store.config.switcher.enabled)
        add(menu, "Window Snapping", #selector(toggleSnapping), store.config.snapping.enabled)
        menu.addItem(.separator())
        if !Permissions.accessibility {
            let i = menu.addItem(withTitle: L("⚠︎ Accessibility permission required"), action: #selector(openAccessibility), keyEquivalent: "")
            i.target = self
            menu.addItem(.separator())
        }
        menu.addItem(withTitle: L("Reload Config File"), action: #selector(reload), keyEquivalent: "").target = self
        menu.addItem(withTitle: L("Re-apply Key Remaps"), action: #selector(reapplyRemaps), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: L("About ConfigBox"), action: #selector(showAbout), keyEquivalent: "").target = self
        if let r = Updater.shared.available {
            menu.addItem(withTitle: L("Update to %@…", r.version), action: #selector(openUpdates), keyEquivalent: "").target = self
        } else {
            menu.addItem(withTitle: L("Check for Updates…"), action: #selector(checkForUpdates), keyEquivalent: "").target = self
        }
        menu.addItem(withTitle: L("Quit ConfigBox"), action: #selector(quit), keyEquivalent: "q").target = self
    }

    private func add(_ menu: NSMenu, _ title: String, _ sel: Selector, _ on: Bool) {
        let i = menu.addItem(withTitle: L(title), action: sel, keyEquivalent: "")
        i.target = self
        i.state = on ? .on : .off
    }

    @objc private func openWindow() { MainWindowController.shared.show() }
    @objc private func openEventViewer() { MainWindowController.shared.show(.eventViewer) }
    @objc private func openHIDManager() { MainWindowController.shared.show(.hidManager) }
    @MainActor @objc private func openProfilesSettings() { MainWindowController.shared.show(section: .settings) }
    @objc private func selectProfile(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        do {
            try store.switchProfile(to: id)
        } catch {
            Log.error("Profile switch failed: \(error)")
        }
    }
    @objc private func toggleSnapping() { store.config.snapping.enabled.toggle() }
    @objc private func toggleKeyboard() { store.config.general.keyboardEnabled.toggle() }
    @objc private func toggleTrackpad() { store.config.general.trackpadEnabled.toggle() }
    @objc private func toggleMouse() { store.config.general.mouseEnabled.toggle() }
    @objc private func toggleSwitcher() { store.config.switcher.enabled.toggle() }
    @objc private func openAccessibility() { Permissions.openAccessibilitySettings() }
    @objc private func reload() { store.load() }
    @objc private func reapplyRemaps() { RemapDoctor.checkAndRepair() }
    @objc func showAbout() {
        // An accessory app is not active while its status menu is used, so the panel would open behind other windows.
        NSApp.activate(ignoringOtherApps: true)
        NSApp.orderFrontStandardAboutPanel(options: [.applicationVersion: AppVersion.short, .version: AppVersion.build ?? ""])
    }
    @MainActor @objc private func openUpdates() { MainWindowController.shared.show(section: .settings) }
    @MainActor @objc private func checkForUpdates() {
        MainWindowController.shared.show(section: .settings)
        Updater.shared.check()
    }
    @objc private func quit() { NSApp.terminate(nil) }
}
