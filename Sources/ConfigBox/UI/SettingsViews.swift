import SwiftUI
import AppKit
import Combine

struct SwitcherSettingsView: View {
    @EnvironmentObject var store: ConfigStore
    @State private var screenRecording = Permissions.screenRecording
    private let timer = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    var body: some View {
        Form {
            Section {
                Toggle("Enable window switcher", isOn: $store.config.switcher.enabled)
                LabeledContent("Shortcut") {
                    KeyRecorder(combo: $store.config.switcher.shortcut, allowClear: false, requireModifier: true)
                }
                Text("Hold the modifier(s) and press the key to cycle windows; release the modifier to switch. Add ⇧ to go backwards. At least one modifier is required.")
                    .font(.caption).foregroundStyle(.secondary)
                LabeledContent("Stay open after releasing") {
                    HStack {
                        Slider(value: Binding(get: { Double(store.config.switcher.releaseDelayMs) },
                                              set: { store.config.switcher.releaseDelayMs = Int($0) }), in: 0...2000, step: 50)
                        TextField("", value: $store.config.switcher.releaseDelayMs, format: .number)
                            .textFieldStyle(.roundedBorder).frame(width: 60).multilineTextAlignment(.trailing)
                        Text("ms").foregroundStyle(.secondary)
                    }
                }
                Text(store.config.switcher.releaseDelayMs == 0
                     ? "0 ms: the switch happens the moment the modifier is released."
                     : "After you let go of the modifier the switcher stays open for \(store.config.switcher.releaseDelayMs) ms. In that time ⌥Tab or Tab moves forward, ⇧Tab backward, each press restarting the timer; Return switches at once, Esc cancels, and typing anything else switches and passes the key to the new window.")
                    .font(.caption).foregroundStyle(.secondary)
            } header: { Text("Activation") }

            Section("Windows") {
                Toggle("Show minimized windows", isOn: $store.config.switcher.showMinimized)
                Toggle("Show windows of hidden apps", isOn: $store.config.switcher.showHidden)
                Toggle("Only windows of the current app", isOn: $store.config.switcher.currentAppOnly)
            }

            Section {
                Toggle("Show window thumbnails", isOn: $store.config.switcher.showThumbnails)
                Toggle("Show window titles", isOn: $store.config.switcher.showTitles)
                LabeledContent("Thumbnail height") {
                    HStack {
                        Slider(value: $store.config.switcher.thumbnailHeight, in: 80...260, step: 10)
                        Text("\(Int(store.config.switcher.thumbnailHeight)) pt").monospacedDigit().frame(width: 52, alignment: .trailing)
                    }
                }
                if store.config.switcher.showThumbnails && !screenRecording {
                    HStack {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
                        Text("Thumbnails need the Screen Recording permission. App icons are shown until it is granted.")
                            .font(.caption)
                        Spacer()
                        Button("Grant…") { Permissions.requestScreenRecording(); Permissions.openScreenRecordingSettings() }
                    }
                }
            } header: { Text("Appearance") }

            Section("Keys While Open") {
                Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 4) {
                    GridRow { key("Tab / → / ↓"); Text("Next window") }
                    GridRow { key("⇧Tab / ← / ↑"); Text("Previous window") }
                    GridRow { key("Return"); Text("Switch to selected") }
                    GridRow { key("Esc"); Text("Cancel") }
                    GridRow { key("W"); Text("Close window") }
                    GridRow { key("M"); Text("Minimize window") }
                    GridRow { key("H"); Text("Hide app") }
                    GridRow { key("Q"); Text("Quit app") }
                }
                .font(.callout)
            }
        }
        .formStyle(.grouped)
        .onReceive(timer) { _ in screenRecording = Permissions.screenRecording }
    }

    private func key(_ s: String) -> some View {
        Text(s).font(.system(.callout, design: .rounded).weight(.medium))
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.08)))
    }
}

struct SettingsView: View {
    @EnvironmentObject var store: ConfigStore
    @State private var accessibility = Permissions.accessibility
    @State private var screenRecording = Permissions.screenRecording
    @State private var inputMonitoring = Permissions.inputMonitoring
    @State private var launchAtLogin = Permissions.launchAtLogin
    @State private var language = AppLanguage.current
    @State private var hideProtectionIcon = ProtectionOverrideIndicator.isEnabled
    @State private var needsControlCenterAccess = ProtectionOverrideIndicator.needsControlCenterAccess
    @State private var protectionIconBusy = false
    @State private var protectionIconError: String? = nil
    private let timer = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    var body: some View {
        Form {
            Section {
                permissionRow("Accessibility", granted: accessibility,
                              detail: "Required for key remapping, shortcuts and the window switcher.") {
                    Permissions.requestAccessibility(); Permissions.openAccessibilitySettings()
                }
                permissionRow("Screen Recording", granted: screenRecording,
                              detail: "Optional. Only used for window thumbnails in the switcher.") {
                    Permissions.requestScreenRecording(); Permissions.openScreenRecordingSettings()
                }
                permissionRow("Input Monitoring", granted: inputMonitoring,
                              detail: "Optional. Only needed to tell keyboards apart: for Simultaneous Keys rules limited to one keyboard, and for keyboard-limited Key → Actions rules once the spare keys run out.") {
                    Permissions.requestInputMonitoring()
                }
                if !accessibility || !screenRecording || !inputMonitoring {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "info.circle").foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Already enabled in System Settings but still shown as missing? The grant belongs to a previous build signature. Remove the stale entry and grant again:")
                                .font(.caption).foregroundStyle(.secondary)
                            HStack {
                                if !accessibility { Button("Reset Accessibility entry…") { Permissions.resetAndRequest(service: "Accessibility") } }
                                if !screenRecording { Button("Reset Screen Recording entry…") { Permissions.resetAndRequest(service: "ScreenCapture") } }
                                if !inputMonitoring { Button("Reset Input Monitoring entry…") { Permissions.resetAndRequest(service: "ListenEvent") } }
                            }
                        }
                    }
                }
            } header: { Text("Permissions") } footer: {
                Text("After granting Accessibility for the first time, macOS may require relaunching ConfigBox. Grants are tied to the code signature; the build script signs with a persistent identity so rebuilds keep them.").formFooter()
            }

            Section("General") {
                Picker("Language", selection: $language) {
                    Text("System default").tag(AppLanguage.system)
                    Text(verbatim: "English").tag(AppLanguage.en)
                    Text(verbatim: "日本語").tag(AppLanguage.ja)
                }
                .onChange(of: language) { _, new in AppLanguage.current = new }
                if language != AppLanguage.atLaunch {
                    HStack {
                        Text("Relaunch ConfigBox to apply the new language.").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button("Relaunch Now") { AppLanguage.relaunch() }
                    }
                }
                Toggle("Launch at login", isOn: Binding(get: { launchAtLogin }, set: { Permissions.launchAtLogin = $0; launchAtLogin = Permissions.launchAtLogin }))
                Toggle("Show menu bar icon", isOn: $store.config.general.showMenuBarIcon)
                if ProtectionOverrideIndicator.isSupported {
                    Toggle("Hide “System & App Protection Override” menu bar icon", isOn: Binding(
                        get: { hideProtectionIcon },
                        set: { newValue in
                            let ok = ProtectionOverrideIndicator.setHidden(newValue)
                            hideProtectionIcon = ProtectionOverrideIndicator.isEnabled
                            protectionIconError = ok ? nil : L("Could not update the system preference.")
                            if newValue && ProtectionOverrideIndicator.needsControlCenterAccess {
                                let granted = ProtectionOverrideIndicator.requestControlCenterAccess()
                                needsControlCenterAccess = !granted
                                if granted {
                                    protectionIconBusy = true
                                    ProtectionOverrideIndicator.hideNow { flipped in
                                        protectionIconBusy = false
                                        needsControlCenterAccess = ProtectionOverrideIndicator.needsControlCenterAccess
                                        protectionIconError = flipped ? nil : (ProtectionOverrideIndicator.lastError ?? L("Could not update Control Center’s menu bar list."))
                                    }
                                }
                            } else {
                                needsControlCenterAccess = ProtectionOverrideIndicator.needsControlCenterAccess
                            }
                        }
                    ))
                    Text("Hides the Live Activity pill and the white fallback menu bar icon shown by macOS 27.3+ for apps such as ConfigBox. Turning this on reduces that visual security indicator.")
                        .font(.caption).foregroundStyle(.secondary)
                    if hideProtectionIcon {
                        if needsControlCenterAccess {
                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
                                VStack(alignment: .leading, spacing: 6) {
                                    Text("macOS 27.3.1 requires access to Control Center’s menu bar preferences to remove the white fallback icon. Full Disk Access is not required.")
                                        .font(.caption).foregroundStyle(.secondary)
                                    Button("Allow Access…") {
                                        let granted = ProtectionOverrideIndicator.requestControlCenterAccess()
                                        needsControlCenterAccess = !granted
                                        if granted {
                                            protectionIconError = nil
                                            protectionIconBusy = true
                                            ProtectionOverrideIndicator.hideNow { ok in
                                                protectionIconBusy = false
                                                needsControlCenterAccess = ProtectionOverrideIndicator.needsControlCenterAccess
                                                if !ok { protectionIconError = ProtectionOverrideIndicator.lastError ?? L("Could not update Control Center’s menu bar list.") }
                                            }
                                        }
                                    }
                                }
                            }
                        } else {
                            HStack(spacing: 8) {
                                Button("Hide Now") {
                                    protectionIconError = nil
                                    protectionIconBusy = true
                                    ProtectionOverrideIndicator.hideNow { ok in
                                        protectionIconBusy = false
                                        needsControlCenterAccess = ProtectionOverrideIndicator.needsControlCenterAccess
                                        if !ok { protectionIconError = ProtectionOverrideIndicator.lastError ?? L("Could not update Control Center’s menu bar list.") }
                                    }
                                }
                                .disabled(protectionIconBusy)
                                if protectionIconBusy { ProgressView().controlSize(.small) }
                            }
                        }
                    }
                    if ProtectionOverrideIndicator.isLiveActivityBlocked != ProtectionOverrideIndicator.liveActivityBlockedAtLaunch {
                        Text("Log out and back in (or restart your Mac) to apply the Live Activity change.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if let error = protectionIconError ?? ProtectionOverrideIndicator.lastError {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption).foregroundStyle(.orange)
                    }
                }
                Toggle("Keyboard shortcuts & remapping", isOn: $store.config.general.keyboardEnabled)
                Toggle("Type on JIS keyboards as ANSI (US)", isOn: $store.config.general.treatJISAsANSI)
                    .disabled(!store.config.general.keyboardEnabled)
                    .help("Keys on JIS keyboards produce the characters of a US layout, e.g. Shift+2 types @. Only works while ConfigBox is running.")
                Toggle("Use F1–F12 on non-Apple keyboards as media keys", isOn: $store.config.general.mediaKeysOnOtherKeyboards)
                    .disabled(!store.config.general.keyboardEnabled)
                    .help("F1/F2 brightness, F3 Mission Control, F4 Launchpad, F7–F9 playback, F10–F12 volume, like a Mac keyboard. Hold fn (e.g. on the Mac's keyboard) or ⌘⌃⌥⇧ to send the F-key itself. Telling keyboards apart needs Input Monitoring.")
                Toggle("Trackpad gestures", isOn: $store.config.general.trackpadEnabled)
                Toggle("Mouse triggers", isOn: $store.config.general.mouseEnabled)
                if !TrackpadEngine.shared.isAvailable {
                    Label("Multitouch framework not available on this system.", systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            Section("Profiles") {
                ProfilesSection()
            }

            Section("Tools") {
                HStack {
                    Button { MainWindowController.shared.show(.eventViewer) } label: { Label("Event Viewer", systemImage: "waveform.path.ecg") }
                    Button { MainWindowController.shared.show(.hidManager) } label: { Label("HID Device Manager", systemImage: "keyboard.badge.ellipsis") }
                }
                Text("Event Viewer shows live key codes, gestures, the frontmost app and HID devices. HID Device Manager controls the system-level remapping layer.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Configuration File") {
                LabeledContent("Path") {
                    Text(store.fileURL.path).font(.caption).textSelection(.enabled).lineLimit(2)
                }
                HStack {
                    Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([store.fileURL]) }
                    Button("Reload") { store.load() }
                    Button("Reset to Sample", role: .destructive) { ConfigBackup.resetToSample(store) }
                }
                HStack {
                    Button("Save Settings…") { ConfigBackup.save(store) }
                    Button("Restore Settings…") { ConfigBackup.restore(store) }
                }
                Text("Saves all rules and settings to a file. System-level options (Language, Launch at login, and the menu bar indicator setting) are not included.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("About") {
                UpdateRow()
                Toggle("Check for updates automatically", isOn: $store.config.general.checkForUpdates)
                Text("ConfigBox combines trackpad gestures, keyboard shortcuts, key remapping and a window switcher in one dependency-free native app. The settings window is released from memory when closed; only the event tap and (if used) the multitouch listener stay resident.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear {
            if ProtectionOverrideIndicator.isSupported {
                hideProtectionIcon = ProtectionOverrideIndicator.isEnabled
                needsControlCenterAccess = ProtectionOverrideIndicator.needsControlCenterAccess
            }
        }
        .onReceive(timer) { _ in
            accessibility = Permissions.accessibility
            screenRecording = Permissions.screenRecording
            inputMonitoring = Permissions.inputMonitoring
            if ProtectionOverrideIndicator.isSupported {
                needsControlCenterAccess = ProtectionOverrideIndicator.needsControlCenterAccess
            }
        }
    }

    private func permissionRow(_ title: String, granted: Bool, detail: String, action: @escaping () -> Void) -> some View {
        HStack(alignment: .top) {
            Image(systemName: granted ? "checkmark.circle.fill" : "xmark.circle.fill")
                .foregroundStyle(granted ? Color.green : Color.red)
                .font(.title3)
            VStack(alignment: .leading, spacing: 2) {
                Text(L(title))
                Text(L(detail)).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if !granted { Button("Grant…", action: action) }
        }
    }
}

/// Profile creation, switching, renaming, duplication and deletion in Settings › Profiles.
private struct ProfilesSection: View {
    @EnvironmentObject var store: ConfigStore
    @State private var showingNewSheet = false
    @State private var newName = ""
    @State private var newSource: ConfigStore.NewProfileSource = .current
    @State private var renamingProfile: ProfileInfo? = nil
    @State private var renameText = ""
    @State private var errorMessage: String? = nil

    var body: some View {
        ForEach(store.profiles) { profile in
            HStack(spacing: 10) {
                Button {
                    run { try store.switchProfile(to: profile.id) }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: profile.id == store.activeProfileID ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(profile.id == store.activeProfileID ? Color.accentColor : Color.secondary)
                        Text(profile.name)
                            .foregroundStyle(.primary)
                        if profile.id == store.activeProfileID {
                            Text("Active")
                                .font(.caption2)
                                .padding(.horizontal, 5).padding(.vertical, 1)
                                .background(Capsule().fill(Color.accentColor.opacity(0.15)))
                                .foregroundStyle(Color.accentColor)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Spacer()
                Button("Rename…") {
                    renameText = profile.name
                    renamingProfile = profile
                }
                .buttonStyle(.borderless)
                Button("Duplicate") {
                    run { try store.duplicateProfile(profile.id) }
                }
                .buttonStyle(.borderless)
                Button(role: .destructive) {
                    confirmDelete(profile)
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .disabled(store.profiles.count <= 1)
                .help("Delete profile")
            }
        }
        HStack {
            Button {
                newName = ""
                newSource = .current
                showingNewSheet = true
            } label: {
                Label("New Profile…", systemImage: "plus")
            }
            Spacer()
        }
        .sheet(isPresented: $showingNewSheet) {
            VStack(alignment: .leading, spacing: 14) {
                Text("New Profile").font(.headline)
                TextField("Profile name", text: $newName)
                    .textFieldStyle(.roundedBorder)
                Picker("Start from", selection: $newSource) {
                    Text("Current profile").tag(ConfigStore.NewProfileSource.current)
                    Text("Sample configuration").tag(ConfigStore.NewProfileSource.sample)
                }
                .pickerStyle(.radioGroup)
                HStack {
                    Spacer()
                    Button("Cancel") { showingNewSheet = false }
                    Button("Create") {
                        if run({ try store.createProfile(name: newName, source: newSource, switchToNew: true) }) {
                            showingNewSheet = false
                        }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(20)
            .frame(width: 340)
        }
        .sheet(item: $renamingProfile) { profile in
            VStack(alignment: .leading, spacing: 14) {
                Text("Rename Profile").font(.headline)
                TextField("Profile name", text: $renameText)
                    .textFieldStyle(.roundedBorder)
                HStack {
                    Spacer()
                    Button("Cancel") { renamingProfile = nil }
                    Button("Rename") {
                        if run({ try store.renameProfile(profile.id, to: renameText) }) {
                            renamingProfile = nil
                        }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(renameText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(20)
            .frame(width: 320)
        }
        Text("Rules, triggers, key remappings, snapping, switcher, and mouse/trackpad settings are stored separately for each profile. Language, Launch at login, and the menu bar indicator setting are shared.")
            .font(.caption).foregroundStyle(.secondary)
        if let errorMessage {
            Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                .font(.caption).foregroundStyle(.orange)
        }
    }

    @discardableResult
    private func run(_ action: () throws -> Void) -> Bool {
        do {
            try action()
            errorMessage = nil
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    private func confirmDelete(_ profile: ProfileInfo) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L("Delete profile “%@”?", profile.name)
        alert.informativeText = profile.isDefault
            ? L("The profile is removed from the list. Its file (config.json) is kept on disk.")
            : L("This profile and its saved settings file will be deleted.")
        alert.addButton(withTitle: L("Delete"))
        alert.addButton(withTitle: L("Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        run { try store.deleteProfile(profile.id) }
    }
}

/// Version, update check and one-click install, in Settings › About.
private struct UpdateRow: View {
    @ObservedObject private var updater = Updater.shared

    var body: some View {
        LabeledContent("Version") {
            Text(verbatim: "\(AppVersion.short) (\(AppVersion.build ?? "?"))").textSelection(.enabled)
        }
        HStack(alignment: .firstTextBaseline) {
            status
            Spacer()
            if updater.isBusy { ProgressView().controlSize(.small) }
            if updater.available != nil {
                Button("Install and Relaunch") { updater.install() }
                    .disabled(updater.isBusy || Updater.installProblem != nil)
            }
            Button("Check Now") { updater.check() }.disabled(updater.isBusy)
        }
        if let r = updater.available {
            if !r.notes.isEmpty {
                DisclosureGroup("Release Notes") {
                    ScrollView {
                        Text(Self.markdown(r.notes)).font(.caption).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 180)
                }
            }
            HStack {
                Link("Open Release Page", destination: r.pageURL).font(.caption)
                Spacer()
                if let problem = Updater.installProblem {
                    Text(verbatim: problem).font(.caption).foregroundStyle(.orange)
                }
            }
        }
    }

    /// Text renders inline Markdown only, so "## Heading" lines become bold text.
    private static func markdown(_ notes: String) -> AttributedString {
        let text = notes.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            let t = line.drop { $0 == "#" }
            return t.count < line.count ? "**\(t.trimmingCharacters(in: .whitespaces))**" : String(line)
        }.joined(separator: "\n")
        return (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(notes)
    }

    @ViewBuilder private var status: some View {
        switch updater.state {
        case .idle:
            if let d = updater.lastChecked {
                Text("Last checked: \(d.formatted(date: .abbreviated, time: .shortened))").foregroundStyle(.secondary)
            } else {
                Text("Not checked yet").foregroundStyle(.secondary)
            }
        case .checking: Text("Checking for updates…")
        case .upToDate: Label("ConfigBox is up to date.", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case .available:
            Label(L("Version %@ is available.", updater.available?.version ?? "?"), systemImage: "arrow.down.circle.fill")
                .foregroundStyle(.blue)
        case .downloading: Text("Downloading…")
        case .installing: Text("Verifying and installing…")
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).textSelection(.enabled)
        }
    }
}
