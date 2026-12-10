#if os(macOS)
import SwiftUI
import AVFoundation
import GameController
import Carbon.HIToolbox

struct SettingsView: View {
    /// The size Settings opens at, in its own window and in the sheet
    /// ContentView presents it in. One number for both: a sheet narrower
    /// than this cut off the left side of the About page.
    static let preferredSize = CGSize(width: 660, height: 620)

    @EnvironmentObject var presetStore: PresetStore
    @EnvironmentObject var controllerService: GameControllerService
    @EnvironmentObject var mappingEngine: MappingEngine

    /// Which tab is currently visible. Replaces SwiftUI's `TabView` because
    /// `TabView`'s tab bar clips against a sheet's rounded top corners on
    /// macOS, leaving the tab pills half-cut. A plain segmented Picker sits
    /// safely inside the sheet's content area.
    @State private var selectedTab: SettingsTab

    /// Which tab the sheet opens on. The homepage About button passes
    /// .about; everywhere else defaults to General.
    init(initialTab: SettingsTab = .general) {
        _selectedTab = State(initialValue: initialTab)
        _permissionRereads = State(initialValue: PermissionRereads(onFirstAppearance: initialTab != .general))
    }

    /// Mirrors the same `@AppStorage` key used by the main app scene so
    /// flipping this toggle immediately hides or shows the menu bar icon.
    @AppStorage("InputConfig.showMenuBarIcon") private var showMenuBarIcon = true
    /// Controls the Dock icon (activation policy). Paired with the menu bar
    /// icon by a see-saw rule so at least one is always visible.
    @AppStorage("InputConfig.showDockIcon") private var showDockIcon = true
    /// Mirrors the key ContentView reads to pin the activity log under the
    /// detail pane. On until turned off (see ContentView.showDebugLog).
    @AppStorage("InputConfig.showDebugLog") private var showDebugLog = true
    @AppStorage(Switch2BluetoothService.enabledKey) private var switch2Bluetooth = false
    @AppStorage(ControllerPowerService.idleDisconnectKey) private var idleDisconnect = false
    @AppStorage(ControllerPowerService.idleMinutesKey) private var idleMinutes = ControllerPowerService.defaultMinutes
    @AppStorage(ControllerPowerService.whileRunningKey) private var idleWhileRunning = false
    @AppStorage(GameControllerService.leaveLightBarKey) private var leaveLightBar = false
    @AppStorage(MenuBarController.tintsRunningKey) private var menuBarTintsRunning = true
    @AppStorage(ControllerPowerService.autoReconnectKey) private var autoReconnect = false
    @ObservedObject private var switch2BluetoothStatus = Switch2BluetoothStatus.shared
    /// Which letters the face buttons are shown with (Controllers tab).
    @AppStorage(FaceLetters.defaultsKey) private var faceLetters = FaceLetters.automatic.rawValue
    /// Drives the system-wide "toggle most recent preset" hotkey. Same key
    /// AppState reads at launch to decide whether to register the chord.
    @AppStorage(GlobalHotKeyService.enabledDefaultsKey) private var globalHotkeyEnabled = false

    /// Bumped when the emergency stop chord changes so the Emergency stop
    /// section's chord field and warning lines re-evaluate. The section
    /// bumps it on a recording; a reset or a restore here bumps it too.
    @State private var panicSpecRevision = 0
    /// Why the last recorded emergency stop chord was refused.
    @State private var panicChordRefusal: String?
    @State private var globalChordRefusal: String? {
        didSet { if let globalChordRefusal { AccessibilityNotification.Announcement(HotKeySpec.speakingChords(in: globalChordRefusal)).post() } }
    }
    @State private var showingResetConfirm = false
    /// The preset Pause stopped, so Resume can start that one again.
    @State private var pausedPresetID: UUID?
    /// Result of Export Backup or Restore from Backup, shown as an alert.
    @State private var backupMessage: (title: String, text: String)?
    /// A backup read and checked, waiting for the person to confirm the
    /// restore: it replaces every setting, so not on the file pick alone.
    @State private var pendingRestore: [String: Any]?

    @AppStorage(FrontmostAppWatcher.enabledDefaultsKey) private var autoSwitchEnabled = false

    /// Controller poll rate in Hz. Mirrors the `pollHz` UserDefaults key
    /// that `MappingEngine.start(with:)` reads when scheduling its poll
    /// timer. Stored as Int (60/120/180/240). Changes take effect on the
    /// next preset activation.
    @AppStorage("InputConfig.pollHz") private var pollHz: Int = 120

    /// When true, the engine reads pollHzOnAC vs pollHzOnBattery
    /// depending on the Mac's current power source and re-installs the
    /// poll timer the moment that source changes. Defaults ON (also
    /// registered in AppState) so polling adapts to power out of the box.
    @AppStorage("InputConfig.autoPollHzByPower") private var autoPollByPower: Bool = true
    @AppStorage("InputConfig.pollHzOnAC") private var pollHzOnAC: Int = 120
    @AppStorage("InputConfig.pollHzOnBattery") private var pollHzOnBattery: Int = 60

    /// Live references to the reliability services so the freeze
    /// detection toggle and "last freeze" timestamp update in place.
    @ObservedObject private var crashRecovery = CrashRecoveryService.shared
    @ObservedObject private var freezeWatchdog = FreezeWatchdogService.shared
    @ObservedObject private var accessibility = AccessibilityPermissionService.shared
    /// From macOS 27.3 the permission button shows the steps sheet.
    @State private var showingAccessibilitySteps = false
    /// Screen Recording (Screen color rows). macOS posts no change
    /// notification, so it is re-read whenever the app comes forward.
    @State private var screenRecordingAllowed = ScreenRecordingPermission.hasAccess
    /// Allow was clicked: the grant counts only once the app is opened again.
    @State private var screenRecordingRequested = false
    /// Microphone and Speech Recognition (Voice phrase rows), re-read the same way.
    @State private var voiceAllowed = VoicePermission.microphoneAllowed && VoicePermission.speechAllowed
    /// Whether each permission row reads its permission again as it appears.
    /// Not the first time when Settings opens on General: the two lines above
    /// have just read it, and each read is a round trip to tccd (10 to 20 ms
    /// on a busy Mac) before the sheet's first frame. A reference, so
    /// flipping it is not a state change.
    @State private var permissionRereads: PermissionRereads
    // The live press log is observed by LivePressLogBox alone (Devices tab):
    // observed here, every press of any controller ran this whole body again,
    // whichever tab was showing.

    // App-level accessibility preferences (Settings > General > Accessibility).
    @AppStorage("InputConfig.a11y.textSize") private var a11yTextSize = 0

    private var textSizePicker: some View {
        Picker("Text size", selection: $a11yTextSize) {
            Text("Small").tag(-1)
            Text("Default").tag(0)
            Text("Large").tag(1)
            Text("Extra Large").tag(2)
            Text("Huge").tag(3)
            // Twice the default: what Larger Text asks for.
            Text("Largest").tag(4)
        }
        .labelsHidden()
        .accessibilityLabel("Text size")
    }
    @AppStorage("InputConfig.a11y.boldText") private var a11yBoldText = false
    @AppStorage("InputConfig.a11y.highContrast") private var a11yHighContrast = false
    @AppStorage(ScanTiming.key) private var scanSeconds = 20
    @AppStorage(InputSimulator.followLayoutKey) private var keysFollowLayout = false
    @AppStorage("InputConfig.a11y.reduceTransparency") private var a11yReduceTransparency = false
    @AppStorage("InputConfig.a11y.reduceMotion") private var a11yReduceMotion = false

    /// For the rows a switch reveals or hides: short, no bounce.
    private static var reveal: Animation { .snappy(duration: 0.22) }

    enum SettingsTab: String, CaseIterable, Identifiable {
        case general = "General"
        case advanced = "Advanced"
        case controllers = "Devices"
        case about = "About"

        var id: String { rawValue }
        var title: String {
            switch self {
            case .general: return String(localized: "General")
            case .advanced: return String(localized: "Advanced")
            case .controllers: return String(localized: "Devices")
            case .about: return String(localized: "About")
            }
        }
        var systemImage: String {
            switch self {
            case .general: return "gear"
            case .advanced: return "slider.horizontal.3"
            case .controllers: return "gamecontroller"
            case .about: return "info.circle"
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            // Tab selector. Pinned at the top of the sheet, tucked safely
            // below the rounded corner via padding.
            Picker("Settings section", selection: $selectedTab) {
                ForEach(SettingsTab.allCases) { tab in
                    Label { Text(tab.title) } icon: {
                        IconView(name: tab.systemImage, glyphHeight: 11)
                    }
                    .tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityLabel("Settings section")
            .padding(.horizontal, 40)
            .padding(.top, 16)
            .padding(.bottom, 12)

            Divider()

            Group {
                switch selectedTab {
                case .general: generalTab
                case .advanced: advancedTab
                case .controllers: controllersTab
                case .about: aboutTab
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        // macOS Form needs more room. With sections containing descriptions
        // and toggles, 500 px clips the labels and right column. Widening
        // keeps multi-line descriptions readable.
        // As tall as it likes, but able to shrink to a short window: a sheet
        // taller than its window is cut off at both ends, which hid the
        // section tabs above and Done below. The sections scroll instead.
        .frame(minWidth: Self.preferredSize.width, idealWidth: Self.preferredSize.width,
               minHeight: 260, idealHeight: Self.preferredSize.height)
    }

    // MARK: - General

    private var generalTab: some View {
        // Use plain VStack with section headers instead of Form so the
        // sections render left-aligned and full-width on macOS rather than
        // getting squeezed into Form's narrow two-column layout.
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                section(title: "Accessibility permission") {
                    HStack(spacing: 8) {
                        Image(systemName: accessibility.isTrusted ? "circle.fill" : "exclamationmark.triangle.fill")
                            .font(accessibility.isTrusted ? .system(size: 9) : .body)
                            .foregroundStyle(accessibility.isTrusted ? .green : .orange)
                            .accessibilityHidden(true)
                        Text(accessibility.isTrusted ? LocalizedStringKey("Accessibility access granted") : LocalizedStringKey("Accessibility access not granted"))
                            .font(.callout.weight(.medium))
                        Spacer()
                    }
                    .onAppear { accessibility.refresh() }

                    Text("Used to send the keys and clicks you map, to make the Virtual Controller, and to read the keyboard and mouse while a preset or Scan uses them. Nothing is recorded or sent anywhere.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    if !accessibility.isTrusted {
                        HStack(spacing: 8) {
                            Button("Grant Access…") {
                                if AccessibilityPermissionService.usesProtectionOverride {
                                    showingAccessibilitySteps = true
                                } else {
                                    accessibility.requestAccess()
                                }
                            }
                                .buttonStyle(.solidCompact)
                                .accessibilityStepsSheet(isPresented: $showingAccessibilitySteps)
                            // From macOS 27.3 Grant Access shows the steps;
                            // the pane alone shows a list with no InputConfig
                            // in it.
                            if !AccessibilityPermissionService.usesProtectionOverride {
                                Button("Open Accessibility Settings") { accessibility.openSystemSettings() }
                                    .buttonStyle(.solidSecondaryCompact)
                            }
                        }
                        Text(AccessibilityPermissionService.usesProtectionOverride
                             ? String(localized: "Click Grant Access and follow the steps to add InputConfig under Privacy & Security, \(accessibility.paneName).")
                             : String(localized: "Click Grant Access, then turn on InputConfig under Privacy and Security, Accessibility."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                section(title: "Screen Recording permission") {
                    HStack(spacing: 8) {
                        Image(systemName: screenRecordingAllowed ? "circle.fill" : "circle.dashed")
                            .font(.system(size: 9))
                            .foregroundStyle(screenRecordingAllowed ? .green : .secondary)
                            .accessibilityHidden(true)
                        Text(screenRecordingAllowed ? LocalizedStringKey("Screen Recording allowed") : LocalizedStringKey("Screen Recording not allowed"))
                            .font(.callout.weight(.medium))
                        Spacer()
                    }
                    .onAppear {
                        // Read when this view was made; again on a return from another tab.
                        if permissionRereads.screen { screenRecordingAllowed = ScreenRecordingPermission.hasAccess }
                        permissionRereads.screen = true
                    }
                    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                        screenRecordingAllowed = ScreenRecordingPermission.hasAccess
                    }

                    Text("Screen color and Screen text rows use it: a row that fires from the color a spot on the screen shows, or from the words an area of the screen shows. The app reads those points while such a preset runs and keeps nothing. Presets without such rows never need it.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    if !screenRecordingAllowed {
                        HStack(spacing: 8) {
                            Button("Allow Screen Recording…") {
                                // A false here means the prompt is up, not a refusal.
                                if ScreenRecordingPermission.request() { screenRecordingAllowed = true } else { screenRecordingRequested = true }
                            }
                            .buttonStyle(.solidCompact)
                            Button("Open Screen Recording Settings") { ScreenRecordingPermission.openSystemSettings() }
                                .buttonStyle(.solidSecondaryCompact)
                        }
                        if screenRecordingRequested {
                            Text("Quit and reopen InputConfig after allowing it.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }

                section(title: "Microphone and Speech Recognition") {
                    HStack(spacing: 8) {
                        Image(systemName: voiceAllowed ? "circle.fill" : "circle.dashed")
                            .font(.system(size: 9))
                            .foregroundStyle(voiceAllowed ? .green : .secondary)
                            .accessibilityHidden(true)
                        Text(voiceAllowed ? LocalizedStringKey("Microphone and Speech Recognition allowed") : LocalizedStringKey("Microphone or Speech Recognition not allowed"))
                            .font(.callout.weight(.medium))
                        Spacer()
                    }
                    .onAppear {
                        if permissionRereads.voice { voiceAllowed = VoicePermission.microphoneAllowed && VoicePermission.speechAllowed }
                        permissionRereads.voice = true
                    }
                    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                        voiceAllowed = VoicePermission.microphoneAllowed && VoicePermission.speechAllowed
                    }

                    Text("Only Voice phrase rows use them: a row that fires when you say its words. The microphone is open only while such a preset runs or its sheet is open, recognition happens on this Mac when the language allows it, and nothing is recorded or kept.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    VoiceMicrophonePicker()

                    if !voiceAllowed {
                        let allow = Button("Allow Microphone and Speech…") {
                            VoicePermission.request {
                                voiceAllowed = VoicePermission.microphoneAllowed && VoicePermission.speechAllowed
                                // A preset with voice rows that was waiting on the permission listens now.
                                if voiceAllowed { VoicePhraseService.shared.restartForLanguage() }
                            }
                        }
                        .buttonStyle(.solidCompact)
                        let microphone = Button("Open Microphone Settings") { VoicePermission.openMicrophoneSettings() }
                            .buttonStyle(.solidSecondaryCompact)
                        let speech = Button("Open Speech Recognition Settings") { VoicePermission.openSpeechSettings() }
                            .buttonStyle(.solidSecondaryCompact)
                        // One row where the three names fit whole; otherwise
                        // the two Settings buttons move under the first, and
                        // each gets its own line in the longest languages.
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 8) { allow; microphone; speech }
                            VStack(alignment: .leading, spacing: 8) {
                                allow
                                HStack(spacing: 8) { microphone; speech }
                            }
                            VStack(alignment: .leading, spacing: 8) { allow; microphone; speech }
                        }
                    }
                }

                section(title: "Siri and Shortcuts") {
                    Text("Presets can be started and stopped by voice and from the Shortcuts app. Say \"Start Easy Browse in InputConfig\", \"Stop InputConfig\", \"Pause InputConfig\" or \"Emergency stop InputConfig\" to Siri, or add the InputConfig actions to a shortcut, a Voice Control command, or a Spotlight search.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Open Shortcuts") {
                        if let url = URL(string: "shortcuts://") { NSWorkspace.shared.open(url) }
                    }
                    .buttonStyle(.solidSecondaryCompact)
                }

                section(title: "Language") {
                    // Rebuilt after Reset Settings, which clears the choice.
                    LanguagePicker()
                        .id(panicSpecRevision)
                }

                section(title: "Accent color") {
                    AccentColorPicker()
                    Text("Automatic follows System Settings. The last one picks any color.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                section(title: "Text and motion") {
                    // Label above the picker, like Menu bar icon below: beside
                    // it, the five segments grew with the text size and
                    // squeezed the label.
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Text size")
                        // Segments while they fit; a menu at the largest
                        // sizes, where the segments cut their own names.
                        ViewThatFits(in: .horizontal) {
                            textSizePicker.pickerStyle(.segmented).fixedSize()
                            textSizePicker.pickerStyle(.menu).fixedSize()
                        }
                        .frame(maxWidth: 460, alignment: .leading)
                    }
                    Text("Scales all text in the app.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    Toggle("Bold text", isOn: $a11yBoldText)
                        .toggleStyle(.switch)

                    Toggle("Higher contrast text", isOn: $a11yHighContrast)
                        .toggleStyle(.switch)
                    Text("Brightens hints and status lines. On by itself when Increase Contrast is on in System Settings.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    Toggle("Reduce transparency", isOn: $a11yReduceTransparency)
                        .toggleStyle(.switch)

                    Toggle("Reduce motion", isOn: $a11yReduceMotion)
                        .toggleStyle(.switch)
                    Text("Live data still moves.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Text("These apply to this app only.")
                        .font(.caption)
                        .foregroundStyle(.hint)
                }

                section(title: "Scan") {
                    Picker("Scan waits for", selection: $scanSeconds) {
                        Text("10 seconds").tag(10)
                        Text("20 seconds").tag(20)
                        Text("40 seconds").tag(40)
                        Text("1 minute").tag(60)
                        Text("Until canceled").tag(0)
                    }
                    .frame(maxWidth: 320)
                    Text("How long Scan waits for you to press a control. When time runs out it is said aloud. Changing it also sets how long the Mac key and mouse button scan waits.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                section(title: "Keyboard output") {
                    Toggle("Keys follow the keyboard layout", isOn: $keysFollowLayout)
                        // Key outputs are named by what they send, which this
                        // changes: open rows and key menus redraw.
                        .onChange(of: keysFollowLayout) { _, _ in
                            KeyLabelCache.forgetTypable()
                            KeyboardLayoutService.shared.objectWillChange.send()
                        }
                    Text("On a keyboard layout other than US, a row set to a letter, digit or punctuation key types that character: on French AZERTY, A types a instead of q. Leave it off for games, which read keys by where they are, so W A S D stay on the same physical keys. Shortcuts with Command or Control always follow the layout.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                section(title: "Spoken feedback voice") {
                    SpeechVoicePicker()
                }

                section(title: "Startup") {
                    LaunchAtLoginToggleView()
                }

                section(title: "Dock & menu bar") {
                    Toggle("Show Dock icon", isOn: $showDockIcon)
                        .onChange(of: showDockIcon) { _, newValue in
                            // See-saw: turning one off while the other is
                            // already off pops the other back on, so InputConfig
                            // is never left with no way to reopen it.
                            if !newValue && !showMenuBarIcon {
                                showMenuBarIcon = true
                                MenuBarController.shared.setVisible(true)
                            }
                            AppState.applyDockIconVisible(newValue)
                        }

                    Toggle("Show menu bar icon", isOn: $showMenuBarIcon)
                        .onChange(of: showMenuBarIcon) { _, newValue in
                            if !newValue && !showDockIcon {
                                showDockIcon = true
                                AppState.applyDockIconVisible(true)
                            }
                            MenuBarController.shared.setVisible(newValue)
                        }

                    Text("One of these always stays on so you can reach the app.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    // The menu bar glyph: pick the one that says what you
                    // use the app for. Turns green while a preset runs
                    // whichever you choose.
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Menu bar icon")
                        MenuBarIconPicker()
                    }
                    .padding(.top, 4)
                    // Its color while a preset runs: on by default, in the app
                    // accent unless another color is picked (green before 1.9).
                    // The rows a switch reveals fade in and the sections
                    // below slide, not jump (off under either Reduce Motion:
                    // the sheet root strips the transaction).
                    Toggle("Color the menu bar icon while a preset runs", isOn: $menuBarTintsRunning.animation(Self.reveal))
                        .onChange(of: menuBarTintsRunning) { _, _ in MenuBarController.shared.refreshMenuBarImage() }
                    if menuBarTintsRunning {
                        AccentColorPicker(choiceKey: MenuBarController.runningColorKey,
                                          customKey: MenuBarController.runningColorCustomKey) {
                            MenuBarController.shared.refreshMenuBarImage()
                        }
                        .padding(.leading, 20)
                        Text("Automatic uses the app's accent color.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.leading, 20)
                    }
                }

                section(title: "Keyboard shortcut") {
                    Toggle("Universal shortcut to toggle the most recent preset",
                           isOn: $globalHotkeyEnabled)
                        .onChange(of: globalHotkeyEnabled) { _, on in
                            if on {
                                // Registration can fail when another app owns
                                // the chord; snap the switch back so Settings
                                // never shows a hotkey that is not live. One
                                // of InputConfig's own shortcuts is named.
                                let chord = GlobalHotKeyService.spec
                                if EmergencyStopService.shared.claims(chord) {
                                    globalChordRefusal = String(localized: "The emergency stop uses \(chord.displayString). Choose another emergency stop chord first.")
                                    globalHotkeyEnabled = false
                                } else if let owner = presetStore.presets.first(where: { $0.activateHotKey == chord }) {
                                    globalChordRefusal = String(localized: "\(chord.displayString) already activates \u{201C}\(owner.shownName)\u{201D}. Give that preset another shortcut first.")
                                    globalHotkeyEnabled = false
                                } else if !GlobalHotKeyService.shared.enable() {
                                    globalChordRefusal = String(localized: "Another app already uses \(chord.displayString).")
                                    globalHotkeyEnabled = false
                                } else {
                                    globalChordRefusal = nil
                                }
                            } else {
                                GlobalHotKeyService.shared.disable()
                            }
                        }
                    Text("\(GlobalHotKeyService.shared.shortcutDescription), from any app. If another app owns it, this switches off.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let refusal = globalChordRefusal {
                        Text(refusal)
                            .accessibilityLabel(HotKeySpec.speakingChords(in: refusal))
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                section(title: "Emergency stop") {
                    EmergencyStopSettingsContent(specRevision: $panicSpecRevision,
                                                 chordRefusal: $panicChordRefusal)
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - Advanced

    /// Advanced settings split out of General so the General tab stays short:
    /// automation, reliability/diagnostics, polling, system stats, the global
    /// gaming defaults, and data management.
    private var advancedTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                section(title: "Automatic preset switching") {
                    Toggle("Switch presets when the front app changes",
                           isOn: $autoSwitchEnabled)
                    Text("A preset that lists apps or controllers in its Utilities panel turns on when one comes to the front or connects; the previous one returns when you leave or it disconnects.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                section(title: "Reliability") {
                    Toggle("Restore active preset after a crash",
                           isOn: $crashRecovery.sessionRestoreEnabled)
                    Text("InputConfig asks before starting it again, and starts it by itself after 20 seconds with no answer (1 minute with VoiceOver or Switch Control on). A second crash soon after skips this, so a bad preset can't trap you.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    Toggle("Detect freezes and save diagnostics",
                           isOn: $freezeWatchdog.enabled)
                    Text("After 15 seconds frozen, the active preset is saved, so a force quit loses nothing.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 6) {
                        Image(systemName: "clock.arrow.circlepath")
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        if let when = crashRecovery.lastFreezeAt {
                            Text("Last freeze detected: \(when.formatted(date: .abbreviated, time: .shortened))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            Text("Last freeze detected: never")
                                .font(.caption)
                                .foregroundStyle(.hint)
                        }
                        Spacer()
                        // The reports macOS writes when an app crashes or is
                        // killed. Shown once there is a reason to look.
                        if crashRecovery.didRecoverPreviousSession || crashRecovery.lastFreezeAt != nil {
                            Button {
                                CrashRecoveryService.openCrashReports()
                            } label: {
                                Label("Open Crash Reports", systemImage: "doc.text.magnifyingglass")
                            }
                            .buttonStyle(.solidSecondaryCompact)
                            .help("The folder where macOS keeps crash reports, in the Finder (or the Console app, if the folder cannot be opened)")
                        }
                    }

                    Toggle("Show the activity log", isOn: $showDebugLog)
                    Text("At the bottom of the main window. Save Report makes a file to send with a bug report: the app's actions, preset and device names, and settings. Typed text, websites and Shortcut names are counted in characters, not written out.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                section(title: "Polling rate") {
                    Toggle(isOn: $autoPollByPower.animation(Self.reveal)) {
                        Label("Auto-switch on power source",
                              systemImage: "battery.100.bolt")
                    }
                    .onChange(of: autoPollByPower) { _, _ in
                        mappingEngine.applyPollRate()
                    }

                    if autoPollByPower {
                        HStack(spacing: 8) {
                            Image(systemName: "powerplug.fill")
                                .foregroundStyle(.green)
                                .frame(width: 16)
                                .accessibilityHidden(true)
                            // Unset, the engine uses the single rate above;
                            // show that rather than a default it ignores.
                            Picker("On power adapter", selection: Binding(
                                get: { (UserDefaults.standard.object(forKey: "InputConfig.pollHzOnAC") as? Int) ?? pollHz },
                                // Applied here: picking the value the stored
                                // default already held changed nothing, so
                                // onChange never ran and the engine kept the
                                // old rate.
                                set: { pollHzOnAC = $0; mappingEngine.applyPollRate() })) {
                                Text("60 Hz").tag(60)
                                Text("120 Hz").tag(120)
                                Text("180 Hz").tag(180)
                                Text("240 Hz").tag(240)
                            }
                            .pickerStyle(.menu)
                            .onChange(of: pollHzOnAC) { _, _ in mappingEngine.applyPollRate() }
                        }
                        HStack(spacing: 8) {
                            Image(systemName: "battery.50")
                                .foregroundStyle(.orange)
                                .frame(width: 16)
                                .accessibilityHidden(true)
                            Picker("On battery", selection: $pollHzOnBattery) {
                                Text("60 Hz").tag(60)
                                Text("120 Hz").tag(120)
                                Text("180 Hz").tag(180)
                                Text("240 Hz").tag(240)
                            }
                            .pickerStyle(.menu)
                            .onChange(of: pollHzOnBattery) { _, _ in mappingEngine.applyPollRate() }
                        }
                        Text("A lower rate on battery lasts longer.")
                            .font(.caption)
                            .foregroundStyle(.hint)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Picker("Controller poll rate", selection: $pollHz) {
                            Text("60 Hz, power saver").tag(60)
                            Text("120 Hz, default").tag(120)
                            Text("180 Hz, high precision").tag(180)
                            Text("240 Hz, maximum").tag(240)
                        }
                        .pickerStyle(.menu)
                        .onChange(of: pollHz) { _, _ in
                            // Live-apply: rebuild the poll timer right now so
                            // the running preset starts honoring the new rate
                            // within one tick. No restart, no preset reload.
                            mappingEngine.applyPollRate()
                        }
                    }

                    // Live readout: shows what the engine is *actually*
                    // ticking at. If the user changes the picker, this
                    // line updates immediately because `currentPollHz`
                    // is @Published and applyPollRate() updates it.
                    if mappingEngine.isRunning {
                        HStack(spacing: 6) {
                            Image(systemName: "play.circle.fill")
                                .foregroundStyle(.green)
                                .font(.caption)
                                .accessibilityHidden(true)
                            Text("Engine running at \(mappingEngine.currentPollHz) Hz")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                            Spacer(minLength: 0)
                            Button("Pause") {
                                // Through the store too, so the sidebar and
                                // menu bar stop showing the preset as running.
                                pausedPresetID = mappingEngine.activePreset?.id
                                // The one stop: it arms the controller hold for a
                                // pointer preset, whose pointer is now dead.
                                MenuBarController.deactivate(store: presetStore, engine: mappingEngine)
                            }
                            .buttonStyle(.solidSecondaryCompact)
                            .help("Stop the active preset. Change the rate, then click Resume to start it again.")
                        }
                    } else if let pausedID = pausedPresetID,
                              let last = presetStore.presets.first(where: { $0.id == pausedID }) {
                        HStack(spacing: 6) {
                            Image(systemName: "pause.circle.fill")
                                .foregroundStyle(.orange)
                                .font(.caption)
                                .accessibilityHidden(true)
                            Text("Engine stopped. Rate will be \(MappingEngine.configuredPollHz()) Hz on next start.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer(minLength: 0)
                            Button("Resume") {
                                pausedPresetID = nil
                                // The shared start path: it refuses a preset
                                // left with nothing to run and warns when
                                // Accessibility is off.
                                MenuBarController.activate(last, store: presetStore, engine: mappingEngine)
                            }
                            .buttonStyle(.solidCompact)
                            .help("Start \(last.shownName) again with the chosen rate.")
                        }
                    }

                    if !autoPollByPower && pollHz > 120 {
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                                .font(.caption)
                                .accessibilityHidden(true)
                            Text("Uses more battery and CPU. Use 120 Hz if the app feels sluggish.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    } else if !autoPollByPower && pollHz < 120 {
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: "info.circle.fill")
                                .foregroundStyle(.blue)
                                .font(.caption)
                                .accessibilityHidden(true)
                            Text("Saves battery; rapid-fire and gyro aim may feel a touch slower.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }

                section(title: "System performance") {
                    SystemStatsPanel()
                }

                section(title: "Gaming utilities (global defaults)") {
                    GamingUtilitiesPanel()
                }

                section(title: "Data & storage") {
                    Text("Your presets and settings. Updates keep them; a built-in preset you never changed may be updated to its new layout (see What's New).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 8) {
                        Button("Reveal Data Folder") {
                            guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
                            let dataDir = appSupport.appendingPathComponent("InputConfig", isDirectory: true)
                            NSWorkspace.shared.activateFileViewerSelecting([dataDir])
                        }
                        .buttonStyle(.solidSecondaryCompact)
                        Button("Export Backup…") {
                            exportBackup()
                        }
                        .buttonStyle(.solidSecondaryCompact)
                        Button("Restore from Backup…") {
                            importBackup()
                        }
                        .buttonStyle(.solidSecondaryCompact)
                    }
                    Toggle("Hide built-in presets", isOn: $presetStore.hideBuiltInPresets)
                    Text("Takes the Built-in Presets folders out of the sidebar, its search and the menu bar. They stay in your library: turn this off to see them again. A preset moved into My Presets stays in view.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        Button("Restore Built-in Presets") {
                            let count = presetStore.restoreBuiltInPresets()
                            backupMessage = (title: String(localized: "Built-in presets"),
                                             text: count == 0 ? String(localized: "Every built-in preset is already in your library.")
                                                : count == 1 ? String(localized: "1 built-in preset was put back. Ones you kept, edited or not, were left as they are.")
                                                : String(localized: "\(count) built-in presets were put back. Ones you kept, edited or not, were left as they are."))
                        }
                        .buttonStyle(.solidSecondaryCompact)
                        Button("Check Older Presets Again") {
                            let count = LegacyRowCheck.shared.checkAgain()
                            backupMessage = (title: String(localized: "Older presets"),
                                             text: count == 0
                                                ? String(localized: "There are no presets from before 1.6 to check.")
                                                : String(localized: "Presets made before 1.6 are offered again the next time a controller that 1.6 numbers differently connects."))
                        }
                        .buttonStyle(.solidSecondaryCompact)
                        Text("Moves rows recorded on a controller before 1.6 to the controls 1.6 reads.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .alert(backupMessage?.title ?? "", isPresented: Binding(
                        get: { backupMessage != nil },
                        set: { if !$0 { backupMessage = nil } })) {
                        Button("OK", role: .cancel) {}
                    } message: {
                        Text(backupMessage?.text ?? "")
                    }
                    .alert("Restore This Backup?", isPresented: Binding(
                        get: { pendingRestore != nil },
                        set: { if !$0 { pendingRestore = nil } })) {
                        Button("Restore") {
                            guard let envelope = pendingRestore else { return }
                            pendingRestore = nil
                            restoreBackup(envelope)
                        }
                        Button("Cancel", role: .cancel) { pendingRestore = nil }
                    } message: {
                        Text("Your settings are replaced by the backup's. Presets and folders from the backup are added beside yours.")
                    }
                }

                section(title: "Reset") {
                    Text("Presets, folders, and backups stay.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Reset Settings to Default…") {
                        showingResetConfirm = true
                    }
                    .buttonStyle(.solidSecondaryCompact)
                    .confirmationDialog("Reset all settings to their defaults?",
                                        isPresented: $showingResetConfirm,
                                        titleVisibility: .visible) {
                        Button("Reset Settings", role: .destructive) {
                            AppSettingsReset.resetToDefaults()
                            AppSettingsApply.applyAll(engine: mappingEngine, store: presetStore)
                            // The default stop chord may be a preset's now:
                            // the preset lets go and the stop registers.
                            let cleared = presetStore.clearHotKeysClaimedByEmergencyStop()
                            EmergencyStopService.shared.refreshRegistration()
                            panicSpecRevision += 1
                            panicChordRefusal = nil  // its refusal was for the chord replaced
                            // Presets are otherwise untouched, so a shortcut
                            // taken back by the stop is said out loud.
                            if !cleared.isEmpty {
                                let names = ListFormatter.localizedString(byJoining: cleared)
                                DispatchQueue.main.async {
                                    backupMessage = (title: String(localized: "Settings Reset"),
                                                     text: String(localized: "No longer has a shortcut, because the emergency stop uses it again: \(names)"))
                                }
                            }
                        }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("Presets and folders are not touched.")
                    }
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// Section header + indented content. Replaces SwiftUI's `Form > Section`
    /// which produces a cramped two-column layout on macOS.
    @ViewBuilder
    /// Visually-grouped section card. Each section gets a bold header,
    /// inset content with consistent vertical rhythm, and a subtle
    /// rounded-rectangle background that delineates one section from
    /// the next. Improves readability of long tab contents (the user
    /// said the Controllers / About tabs were "not easy to see").
    private func section<Content: View>(title: LocalizedStringKey,
                                         @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
                .foregroundStyle(.primary)
                .padding(.horizontal, 14)
                .padding(.top, 14)
            VStack(alignment: .leading, spacing: 10) {
                content()
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 14)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color.secondary.opacity(0.06))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.secondary.opacity(0.12), lineWidth: 0.5)
        )
    }

    // MARK: - Backup / Restore

    /// Bundle every piece of user state into one JSON envelope on the user's
    /// chosen filesystem location. Useful for migrating between Macs and for
    /// belt-and-suspenders backups even though the sandbox container
    /// already survives App Store updates.
    private func exportBackup() {
        let panel = NSSavePanel()
        panel.message = String(localized: "Choose where to save the InputConfig backup")
        let formatter = DateFormatter()
        // Gregorian, Western digits: a file name, not a date for reading.
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd"
        panel.nameFieldStringValue = "InputConfig-Backup-\(formatter.string(from: Date())).json"
        panel.allowedContentTypes = [.json]
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            // The store's values are taken here, on the main actor; the
            // envelope is built and written off it, so a large library
            // does not stall the window.
            let snapshot = BackupService.snapshot(presetStore: presetStore)
            Task {
                let failure = await Task.detached(priority: .utility) { () -> String? in
                    let envelope = BackupService.makeEnvelope(from: snapshot)
                    do {
                        let data = try JSONSerialization.data(withJSONObject: envelope,
                                                              options: [.prettyPrinted, .sortedKeys])
                        try data.write(to: url, options: .atomic)
                        return nil
                    } catch {
                        return error.localizedDescription
                    }
                }.value
                if let failure {
                    ActivityLog.shared.error("Settings", "Backup could not be saved: \(failure)")
                    backupMessage = (String(localized: "Backup Not Saved"), failure)
                } else {
                    ActivityLog.shared.info("Settings", "Backup saved to \(url.lastPathComponent)")
                }
            }
        }
    }

    /// Pick a backup envelope and restore from it. Presets and folders
    /// already on this Mac are kept; the backup's are added beside them.
    private func importBackup() {
        let panel = NSOpenPanel()
        panel.message = String(localized: "Choose an InputConfig backup file to restore")
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            // Read and decoded on the main thread, so a cap: a far larger
            // file is not a backup and would stall the app. Not the preset
            // import's 5 MB, which a large library's own Export passes.
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            guard size <= PresetStore.maxBackupBytes else {
                backupMessage = (String(localized: "Not a Backup"),
                                 String(localized: "This file is \(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)), too large to be a backup."))
                return
            }
            guard let data = try? Data(contentsOf: url),
                  let envelope = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  envelope["presets"] != nil || envelope["userDefaults"] != nil else {
                backupMessage = (String(localized: "Not a Backup"),
                                 String(localized: "\(url.lastPathComponent) is not an InputConfig backup. To add a single preset, use Import Preset File."))
                return
            }
            // Checked and readable: asked about before anything changes.
            pendingRestore = envelope
        }
    }

    private func restoreBackup(_ envelope: [String: Any]) {
        let result = BackupService.restore(envelope, presetStore: presetStore, mappingEngine: mappingEngine)
        panicSpecRevision += 1
        panicChordRefusal = nil  // its refusal was for the chord replaced
        // On the next turn: asked for in the same transaction as the
        // confirmation's dismissal, the result alert did not show.
        Task { @MainActor in
            backupMessage = (result.title, result.message)
        }
    }

    // MARK: - Controllers

    private var controllersTab: some View {
        // Wrapped in a ScrollView with section helpers so the layout reads
        // top-down like the General tab. The previous version used
        // ContentUnavailableView which expanded to fill the whole sheet,
        // leaving a huge gap between the header and a floating empty state.
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                section(title: "Connected devices") {
                    HStack {
                        Spacer()
                        Button {
                            controllerService.refreshControllers()
                        } label: {
                            Label("Refresh", systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(.solidSecondaryCompact)
                    }
                    .padding(.bottom, -4)

                    if !hasAnyController {
                        // Compact empty state that sits flush under the
                        // header rather than centering itself in dead space.
                        emptyControllersCard
                    } else {
                        if !controllerService.connectedControllers.isEmpty {
                            controllersList
                        }
                        // Controllers macOS does not expose through the game
                        // controller framework (e.g. an 8BitDo in a non-MFi
                        // mode) are read over raw HID and were previously
                        // invisible here, which made it look like nothing was
                        // detected. List them too.
                        if !controllerService.rawHIDGamepadSlots.isEmpty {
                            rawHIDControllersList
                        }
                        // Racing wheels read through macOS racing wheel support.
                        ForEach(controllerService.racingWheelSlots.keys.sorted(), id: \.self) { slot in
                            HStack {
                                ControllerGlyph(height: 14)
                                    .foregroundStyle(.green)
                                    .accessibilityHidden(true)
                                VStack(alignment: .leading) {
                                    Text(controllerService.controllerNames[slot] ?? GameControllerService.racingWheelFallbackName).font(.body)
                                    Text("Slot #\(slot), read through macOS racing wheel support")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                            }
                            .padding(10)
                            .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                        }
                        // The Steam Controller, read by its own helper.
                        if let steamSlot = controllerService.steamControllerSlot {
                            HStack {
                                ControllerGlyph(height: 14)
                                    .foregroundStyle(.green)
                                    .accessibilityHidden(true)
                                VStack(alignment: .leading) {
                                    Text("Steam Controller").font(.body)
                                    Text("Slot #\(steamSlot), read by InputConfig's Steam Controller helper")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                            }
                            .padding(10)
                            .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }

                if !hasAnyController {
                    section(title: "How to connect") {
                        connectionTipsView
                    }
                }

                section(title: "Face button names") {
                    Picker("Face button names", selection: $faceLetters) {
                        ForEach(FaceLetters.settingsChoices) { choice in
                            Text(choice.title).tag(choice.rawValue)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .fixedSize()
                    Text("PlayStation, Switch, Stadia, GameCube, and Steam controllers show the names printed on them, unless a preset is written for another controller. This sets the letters for other pads, including the many that report themselves as Xbox pads: choose Nintendo for one with B printed on the bottom, like many 8BitDo pads. Positions puts compass names on every pad. Only the names change, never the presets.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                // Screen regions and stick zones belong to a preset, and
                // are drawn from that preset's editor. The editors that used
                // to open from here worked on the shared working set and
                // saved to nothing: every zone drawn was gone at the next
                // launch, and a binding made against it dangled for good.
                section(title: "PlayStation light bar") {
                    Text("For when no preset says otherwise: a preset can set its own in Utilities.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Toggle("Leave the light bar to macOS and other apps", isOn: $leaveLightBar)
                        .onChange(of: leaveLightBar) { _, _ in controllerService.reloadLightBarControlFromDefaults() }
                    Text(leaveLightBar
                         ? "InputConfig never sets a DualSense or DualShock 4 light bar: slot colors, preset colors, Light Bar Color outputs and the rainbow do nothing, and Steam, System Settings or another app can own the color. Rumble is unchanged."
                         : "InputConfig sets the light bar and holds its color (the controller's color in the sidebar, a preset's color, Light Bar Color outputs, the rainbow). Turn this on when another app should own the color.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                section(title: "Wireless controllers") {
                    Text("For when no preset says otherwise: a preset can set its own in Utilities.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Toggle("Disconnect a wireless controller after it sits unused", isOn: $idleDisconnect.animation(Self.reveal))
                        .onChange(of: idleDisconnect) { _, _ in ControllerPowerService.shared.settingsChanged() }
                    if idleDisconnect {
                        HStack(spacing: 8) {
                            Text("After")
                            Picker("After", selection: $idleMinutes) {
                                ForEach(ControllerPowerService.minuteChoices, id: \.self) { m in
                                    Text("\(m) minutes").tag(m)
                                }
                            }
                            .labelsHidden()
                            .fixedSize()
                            .onChange(of: idleMinutes) { _, _ in ControllerPowerService.shared.settingsChanged() }
                        }
                        .padding(.leading, 20)
                        Toggle("Also while a preset is running", isOn: $idleWhileRunning)
                            .padding(.leading, 20)
                            .onChange(of: idleWhileRunning) { _, _ in ControllerPowerService.shared.settingsChanged() }
                    }
                    Text("Unused means no button, stick, trigger or D-pad; motion does not count. A controller on a cable is never disconnected. Press its PS, Xbox or Home button to connect it again.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Toggle("Try to reconnect paired controllers when InputConfig opens, when the Mac wakes and when a preset starts", isOn: $autoReconnect)
                        .padding(.top, 4)
                    Text("Only a controller that is switched on and waiting can be reached; most controllers wake only from their own button.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                section(title: "Switch 2 controllers over Bluetooth") {
                    // A preset made for a Switch 2 controller also looks for one
                    // while it runs, with this left off.
                    Toggle("Connect Switch 2 Pro, GameCube and Joy-Con 2 controllers over Bluetooth", isOn: $switch2Bluetooth)
                        .onChange(of: switch2Bluetooth) { _, on in Switch2BluetoothService.shared.setEnabled(on) }
                    Text("macOS does not read these controllers on its own. Pair one with the Mac first (hold its sync button until the lights sweep). InputConfig looks for it while this is on, and while a preset made for a Switch 2 controller runs, and reads it like the USB-C connection, motion sensors included. Experimental: not yet checked on a controller.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let status = switch2BluetoothStatus.text {
                        Text(status)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                section(title: "Screen and stick regions") {
                    Text("Each preset has its own. Open it, choose Edit, and draw them in a device's Regions card.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// True when any controller is present through any path: a GameController
    /// framework device, the Steam virtual slot, or a raw-HID gamepad. The
    /// "Connected Controllers" section and the "How to Connect" hint key off
    /// this so a raw-HID-only controller no longer reads as "none detected".
    private var hasAnyController: Bool {
        !controllerService.connectedControllers.isEmpty
            || !controllerService.rawHIDGamepadSlots.isEmpty
            || controllerService.steamControllerSlot != nil
            || !controllerService.racingWheelSlots.isEmpty
            || controllerService.debugMarketingFakeActive
    }

    /// Cards for controllers read directly over raw HID (anything macOS does
    /// not surface through the GameController framework, such as an 8BitDo in
    /// a non-MFi mode or a wired Xbox 360 pad). They map exactly like any
    /// other controller; this list just makes them visible in Settings.
    private var rawHIDControllersList: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(controllerService.rawHIDGamepadSlots.keys.sorted(), id: \.self) { slot in
                if let gamepad = controllerService.rawHIDGamepadSlots[slot] {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            ControllerGlyph(height: 14)
                                .foregroundStyle(.green)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading) {
                                Text(gamepad.displayName)
                                    .font(.body)
                                Text("Slot #\(slot), detected over raw HID")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                        // Only a pad with a mode switch can be moved to a mode
                        // macOS reads; for most raw HID devices this is the
                        // only way they are read.
                        if gamepad.vendorID == EightBitDoDetector.vendorID {
                            Text("If it doesn't respond in a preset, switch it to a mode macOS reads; see Help for your model.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(10)
                    .background(Color.secondary.opacity(0.06),
                                in: RoundedRectangle(cornerRadius: 8))
                }
            }
        }
    }

    /// Quiet inline card replacing the old `ContentUnavailableView`. Keeps the
    /// "no controllers" message visible without claiming the entire sheet.
    private var emptyControllersCard: some View {
        HStack(spacing: 14) {
            ControllerGlyph(height: 22)
                .foregroundStyle(.secondary)
                .frame(width: 40)
            VStack(alignment: .leading, spacing: 4) {
                Text("No controllers connected")
                    .font(.body)
                Text("Plug in a USB controller or pair one over Bluetooth. It will show up here automatically.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
        }
        .padding(14)
        .background(Color.secondary.opacity(0.08),
                    in: RoundedRectangle(cornerRadius: 10))
    }

    /// Practical connection hints shown only when nothing is plugged in.
    private var connectionTipsView: some View {
        VStack(alignment: .leading, spacing: 10) {
            tipRow(icon: "cable.connector",
                   title: "USB",
                   body: "Plug the controller in with its USB cable. Wired DualSense, DualShock 4 and 8BitDo pads show up immediately. Wired Xbox One and Series pads need macOS 15 or later; on macOS 14 use Bluetooth. Wired Xbox 360 pads cannot be read.")
            tipRow(icon: "wave.3.right",
                   title: "Bluetooth",
                   body: "Hold the controller's pair button until its light flashes, then add it from System Settings → Bluetooth.")
            tipRow(icon: "checkmark.seal",
                   title: "Supported",
                   body: "DualSense / DualSense Edge, DualShock 4, Xbox One / Series / Elite, Switch Pro, Joy-Cons, Stadia, 8BitDo, Steam Controller, and any MFi or HID gamepad.")
        }
    }

    @ViewBuilder
    private func tipRow(icon: String, title: LocalizedStringKey, body: LocalizedStringKey) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(.blue)
                .frame(width: 22, alignment: .center)
                .padding(.top, 2)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.caption.weight(.semibold))
                Text(body)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private var controllersList: some View {
                // Live press log across all controllers. Press the button
                // you want to map (PS, mute, paddle, FN, etc.) and the
                // exact name Apple's framework reports appears here. Lets
                // us extend `knownButtonMap` to match whatever Sony's
                // newest firmware names the button.
                LivePressLogBox()

                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(controllerService.connectedControllers.enumerated()), id: \.offset) { index, controller in
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                ControllerGlyph(height: 14)
                                    .foregroundStyle(.blue)
                                    .accessibilityHidden(true)
                                VStack(alignment: .leading) {
                                    Text(controller.vendorName ?? String(localized: "Unknown Controller"))
                                        .font(.body)
                                    Text("Slot #\(index)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                            }

                            // Diagnostic: every button the physical input
                            // profile exposes, plus the index InputConfig
                            // assigns to it. Press any of these on the
                            // controller and use the same index in a binding.
                            DisclosureGroup("All detected buttons") {
                                let buttonNames = Array(controller.physicalInputProfile.buttons.keys).sorted()
                                if buttonNames.isEmpty {
                                    Text("No physical buttons.")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                } else {
                                    VStack(alignment: .leading, spacing: 2) {
                                        ForEach(buttonNames, id: \.self) { name in
                                            HStack(spacing: 6) {
                                                Text(name)
                                                    .font(.caption.monospaced())
                                                Spacer()
                                                Text(indexLabel(forButtonName: name, slot: index))
                                                    .font(.caption.monospaced())
                                                    .foregroundStyle(.hint)
                                            }
                                        }
                                    }
                                    .padding(.top, 4)
                                }
                            }
                            .font(.caption)
                        }
                        .padding(10)
                        .background(Color.secondary.opacity(0.06),
                                    in: RoundedRectangle(cornerRadius: 8))
                    }
                }
    }

    /// Look up the binding index assigned to the named physical button.
    /// Used by the controller diagnostic so the user can match Edge paddles /
    /// FN buttons to the indices they should type into a binding row.
    private func indexLabel(forButtonName name: String, slot: Int) -> String {
        if let known = GameControllerService.firedIndex(forElement: name, brand: controllerService.controllerDetails[slot]?.brand) {
            return String(localized: "btn \(known)")
        }
        return String(localized: "btn ?")
    }

    // MARK: - About

    /// Marketing version from the bundle's Info.plist (CFBundleShortVersionString).
    /// Falls back to "?" if the plist entry is missing.
    private var bundleShortVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
    }

    /// Build number from the bundle's Info.plist (CFBundleVersion).
    private var bundleBuildNumber: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
    }

    /// Whether the About tab's changelog popover is open.
    @State private var showChangelog = false

    private var aboutTab: some View {
        ScrollView {
            VStack(spacing: 18) {
                aboutHero
                aboutStory
                aboutSourceAndSupport
                // Above the thank-you card, so it shows without scrolling
                // when the tab opens at the default size.
                if storeShowsCareerRow() { aboutCareerRow }
                aboutCommunityRow
                aboutSiblingApp

                // Footer copyright.
                Text("Copyright \u{00A9} 2026 Ryleigh Newman. All rights reserved.")
                    .font(.caption2)
                    .foregroundStyle(.hint)
                    .padding(.top, 6)
            }
            .padding(20)
        }
    }

    /// Shared card chrome for the About rows, matching the rest of Settings.
    @ViewBuilder
    private func aboutCard<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .padding(14)
            .background(
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color.secondary.opacity(0.06))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(Color.secondary.opacity(0.12), lineWidth: 0.5)
            )
    }

    // MARK: About rows (mirrors YapToText's About page)

    /// The hero, one compact row: the icon, then the name, the version with
    /// the changelog button beside it, and the tagline.
    private var aboutHero: some View {
        HStack(alignment: .center, spacing: 14) {
            if let appIcon = NSApp.applicationIconImage {
                Image(nsImage: appIcon)
                    .resizable()
                    .frame(width: 64, height: 64)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 4) {
                // The version and the changelog button sit on the name's line.
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text("InputConfig").font(.title2.weight(.semibold))
                    Text("Version \(bundleShortVersion)")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    Button("View Changelog") { showChangelog = true }
                        .buttonStyle(.solidSecondaryCompact)
                        .accessibilityLabel("View changelog, current version \(Changelog.currentVersion)")
                        .voiceNames("View Changelog")
                        .popover(isPresented: $showChangelog, arrowEdge: .bottom) {
                            changelogPopover
                        }
                }
                Text(storeSafe(String(localized: "A free accessibility tool that maps any input device to anything on your Mac."),
                               "An accessibility tool that maps any input device to anything on your Mac."))
                    .font(.subheadline).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var changelogPopover: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("What's new").font(.headline).accessibilityAddTraits(.isHeader)
                ForEach(Changelog.entries) { entry in
                    VStack(alignment: .leading, spacing: 5) {
                        Text(entry.version).font(.subheadline.weight(.semibold)).accessibilityAddTraits(.isHeader)
                        ForEach(entry.points, id: \.self) { point in
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text("\u{2022}").foregroundStyle(.secondary).accessibilityHidden(true)
                                Text(point).font(.callout)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
            }
            .padding(16)
            .frame(width: 380, alignment: .leading)
            .background(OverlayScrollers())
        }
        // Keys scroll it, with nothing focusable inside.
        .focusable()
        .frame(maxHeight: 460)
    }

    private var aboutStory: some View {
        aboutCard {
            VStack(alignment: .leading, spacing: 10) {
                Text("Why did I build this?")
                    .accessibilityAddTraits(.isHeader)
                    .font(.headline)
                Text("I built InputConfig as an accessibility tool, simply because I needed one. My hands don't work that well, which makes a keyboard and mouse difficult, so I depend on other devices to control my Mac.")
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                Text("The mapping tools out there were either expensive, missing important features, or not really built for the people using them.")
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                Text(storeSafe(String(localized: "So I made the input mapper of my dreams: free, endlessly customizable, and happy to treat any device (a game controller, a MIDI keyboard, a spare mouse) as a first-class way to drive a Mac. I hope it's helpful for you too. If you run into any problems, or have suggestions, please let me know."),
                               "So I made the input mapper of my dreams: open, endlessly customizable, and happy to treat any device (a game controller, a MIDI keyboard, a spare mouse) as a first-class way to drive a Mac. I hope it's helpful for you too. If you run into any problems, or have suggestions, please let me know."))
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Ryleigh Newman").font(.callout.weight(.semibold))
                    Link("ryleighnewman.com", destination: URL(string: "https://ryleighnewman.com")!)
                        .font(.caption)
                }
                .padding(.top, 4)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// Open source and support, one row of two equal-height boxes laid out
    /// like the rows below them: an icon, a title with a line under it, and
    /// the action on the right.
    private var aboutSourceAndSupport: some View {
        HStack(spacing: 12) {
            Link(destination: URL(string: "https://github.com/ryleighnewman/InputConfig")!) {
                aboutBoxContent(symbol: "chevron.left.forwardslash.chevron.right", tint: Color.accentColor,
                                title: String(localized: "Open source"),
                                line: String(localized: "View the source code on GitHub")) {
                    Image(systemName: "arrow.up.forward").imageScale(.small).foregroundStyle(.hint).accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .modifier(AboutBox())

            aboutBoxContent(symbol: "heart.fill", tint: .pink,
                            title: storeSafe(String(localized: "Free forever"), "Tip jar"),
                            line: String(localized: "A tip is never expected, but would truly mean the world.")) {
                Button("Donate") {
                    TipJarWindowController.shared.show()
                }
                .buttonStyle(.solid)
                .controlSize(.small)
                // The line wraps instead: Russian "Пожертвовать" was cut
                // to "Пожертв…" when the button gave up its width.
                .fixedSize()
            }
            .modifier(AboutBox())
        }
        // Both boxes as tall as the taller one, which grows with a long
        // line (Russian, Ukrainian, French) instead of spilling out.
        .fixedSize(horizontal: false, vertical: true)
    }

    /// One box's content: the icon, the title and its line, then `trailing`.
    private func aboutBoxContent<Trailing: View>(symbol: String, tint: Color, title: String, line: String,
                                                 @ViewBuilder trailing: () -> Trailing) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .foregroundStyle(tint)
                .frame(width: 22)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.callout.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                Text(line).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            trailing()
        }
    }

    private var aboutCommunityRow: some View {
        aboutCard {
            HStack(spacing: 10) {
                Image(systemName: "person.2.fill")
                    .foregroundStyle(.orange)
                    .frame(width: 22)
                    .accessibilityHidden(true)
                Text("To everyone who suggested features, tested rough builds, and told me exactly where it hurt: this app is shaped by you. Without this community, InputConfig wouldn't exist. Thank you.\n\nA special thank you to Tanya Riseman for extensive testing and feedback, to the GitHub community for feature requests and help tracking down bugs, to everyone who has donated, and to those who have reached out to me privately. You all are awesome!")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
        }
    }

    /// The developer is looking for a long-term role: an invitation to get in
    /// touch, with a link to his LinkedIn profile. Laid out like the YapToText
    /// row below, in green so it stands apart from the blue links around it.
    private var aboutCareerRow: some View {
        HStack(spacing: 12) {
            Image(systemName: "briefcase.fill")
                .foregroundStyle(.green)
                .frame(width: 22)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Want to work together?")
                    .font(.callout.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                Text("I'm looking for a long-term job in tech. If you're at Apple or any tech company and like what I've made here, please reach out to me! I'd love to hear from you.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Link(destination: URL(string: "https://www.linkedin.com/in/ryleighnewman")!) {
                HStack(spacing: 4) {
                    Text(verbatim: "LinkedIn")
                    Image(systemName: "arrow.up.forward").imageScale(.small).accessibilityHidden(true)
                }
            }
            // A deep green that keeps white text readable in light and dark.
            .buttonStyle(SolidButton(tint: Color(red: 0.12, green: 0.51, blue: 0.27), size: .compact, label: .white))
            .fixedSize()
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(Color.green.opacity(0.10))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.green.opacity(0.30), lineWidth: 0.5)
        )
    }

    private var aboutSiblingApp: some View {
        aboutCard {
            HStack(spacing: 12) {
                Image("YapToTextIcon")
                    .resizable().scaledToFit()
                    .frame(width: 44, height: 44)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("YapToText").font(.callout.weight(.semibold))
                    Text("InputConfig is built on the same foundation as YapToText, my free on-device dictation tool.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Link(destination: URL(string: "https://apps.apple.com/us/app/yaptotext/id6786382289?mt=12")!) {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.up.forward.app").accessibilityHidden(true)
                        Text("App Store")
                    }
                    .font(.callout)
                }
            }
        }
    }
}

/// SettingsView's permission rows: whether each reads again as it appears.
private final class PermissionRereads {
    var screen: Bool
    var voice: Bool
    init(onFirstAppearance: Bool) {
        screen = onFirstAppearance
        voice = onFirstAppearance
    }
}

/// Settings, Devices: the last presses of any controller with the index each
/// one fires. Its own view so a press reruns only this box, not Settings.
private struct LivePressLogBox: View {
    @ObservedObject private var log = PhysicalPressLogStore.shared

    var body: some View {
        if !log.recent.isEmpty {
            GroupBox("Live press log") {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(log.recent.prefix(10)) { entry in
                        HStack(spacing: 6) {
                            Image(systemName: "circle.fill")
                                .font(.system(size: 6))
                                .foregroundStyle(.green)
                                .accessibilityHidden(true)
                            Text(entry.name)
                                .font(.caption.monospaced())
                            Spacer()
                            if let idx = entry.mappedIndex {
                                Text("btn \(idx)")
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.green)
                            } else {
                                Text("unmapped")
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.orange)
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.bottom, 8)
        }
    }
}

/// Reset Settings to Default. Clears the app's preference keys, so every
/// @AppStorage and every service that reads UserDefaults falls back to its
/// built-in default. Records are kept: what has been seeded and migrated,
/// the tip count, the last-seen version, the MIDI port's identity, the
/// per-preset region layouts, favorites, calibration, remembered devices,
/// and window positions.
enum AppSettingsReset {
    // macroShowsText too: an app-wide choice that Reset skipped and backups
    // left out. Its persisted name stays.
    static let prefixes = ["InputConfig.", "CursorGuard.", "suppressAccessibilityIntro", "macroShowsText"]
    private static let kept: Set<String> = [
        ContentView.lastSeenVersionKey, "InputConfig.tipCount", "InputConfig.midiSourceUniqueID",
        "InputConfig.lastExampleSeedBuild", "InputConfig.appliedDefaultGroupColors.v2",
        "InputConfig.groups.builtInFlagged", "InputConfig.trimmedAnkiNotes.v1",
        "InputConfig.shippedSectionsFilled.v1",
        // One-shot migration flags. Dropping these on a settings reset
        // re-armed the shipped-notes backfill, which replaces the bindings
        // of every shipped preset with the shipped layout on next launch.
        "InputConfig.shippedNotesFilled.v1", "InputConfig.regionsPerPreset.v1",
        "InputConfig.lastActivatedPresetId", "InputConfig.recovery.lastFreezeAt",
        "InputConfig.cursorRegions.v1", "InputConfig.stickRegions.v1", "InputConfig.touchpadRegions.v1",
        "InputConfig.TestBench",
        // The user's data, not settings: stars, calibration, and the devices
        // connected by hand. The dialog promises presets are untouched, and
        // losing every star or a tuned tap threshold reads as data loss.
        "InputConfig.favoritePresets", "InputConfig.tap.minPeak",
        "InputConfig.motion.rezeroButtons", "InputConfig.manualHIDDevices",
        "InputConfig.readInsteadOfGameController",
        "InputConfig.motion.clearedKeys",
        "InputConfig.welcomeIntroSeen", "InputConfig.tutorialFakeActive",
        // Records 1.6 keeps: the pads this Mac has seen (a group named for
        // one is pinned to it) and when 1.6 first ran.
        "InputConfig.seenControllerNames", "InputConfig.first16LaunchAt",
        "InputConfig.first17LaunchAt",
        // Records about the library: imports not yet confirmed (losing it
        // started them with no review) and a library emptied on purpose
        // (losing it brought every built-in back).
        "InputConfig.unreviewedImports", "InputConfig.libraryEmptiedOnPurpose",
        // The devices connected by hand before 1.7 (read bit by bit, as
        // their presets expect) and each pad's learned tilt sign: records
        // of this Mac's devices, not settings.
        "InputConfig.handDevicesBefore17", "InputConfig.learnedTiltSigns",
        "InputConfig.handDevicesBy17",
        // The built-in updates declined per copy: a record about the
        // library, not a setting, or a reset offered every one again.
        BuiltInUpdate.declinedKey,
    ]
    private static let keptPrefixes = ["InputConfig.seededExample", "InputConfig.review.",
                                       // The presets still to offer the pre-1.6 row fix.
                                       "InputConfig.legacyRowCheck.",
                                       // Trash entries a restore sorted for the 1.7 cursor change.
                                       "InputConfig.gameCursorGuards17.trash"]

    static func isSetting(_ key: String) -> Bool {
        guard prefixes.contains(where: { key.hasPrefix($0) }) else { return false }
        if kept.contains(key) { return false }
        // Versioned keys (".v1", ".v2") are one-shot migrations and stored
        // data, never settings: clearing retiredKeyboardDeck.v1 sent a
        // restored Keyboard Deck back to the trash, and clearing
        // presetButtonFamilies.v1 forced every family back.
        if key.range(of: #"\.v[0-9]+$"#, options: .regularExpression) != nil { return false }
        return !keptPrefixes.contains(where: { key.hasPrefix($0) })
    }

    /// Keys a backup may write. Machine-local keys are never exported, so
    /// a backup that carries one was not made by this app.
    static let backupSkipped: Set<String> = [
        "InputConfig.lastActivatedPresetId", "InputConfig.recovery.lastFreezeAt",
        "InputConfig.TestBench", "InputConfig.midiSourceUniqueID",
        // The salt behind every stored device hash; with it, a backup's
        // hashes could be tested against guessed serials.
        DeviceSerial.saltKey,
        // This Mac's record of a stop chord it already warned about; on
        // another Mac it would silence that Mac's own warning.
        "InputConfig.emergencyStopWarnedChord",
        // This Mac's library was emptied on purpose; not another Mac's.
        "InputConfig.libraryEmptiedOnPurpose",
        // A tour's borrowed preset, from a backup made mid tour: restored
        // later, the next launch undid what changed since.
        "InputConfig.tourBorrowedPreset.v1",
        // The microphone chosen for voice phrases, by this Mac's own
        // device UID; another Mac has no such device.
        "InputConfig.voiceMicrophoneUID", "InputConfig.voiceMicrophoneName",
    ]

    static func isRestorable(_ key: String) -> Bool {
        prefixes.contains(where: { key.hasPrefix($0) }) && !backupSkipped.contains(key)
    }

    /// This Mac's record of what it has seeded and upgraded. Never written
    /// to a backup: restored into 1.5, a 1.6 backup's flags would make the
    /// later update to 1.6 skip every upgrade it owes that Mac. Listed by
    /// name, since other versioned keys (touchpadCalibration.v1 and the
    /// like) are real data.
    static let upgradeRecords: Set<String> = [
        "InputConfig.ankiShippedNotes.v1", "InputConfig.builtInRowFixes16.v1", "InputConfig.builtInRowFixes16.v2",
        "InputConfig.builtInRowNotes16.v1", "InputConfig.builtInRowNotes17.v1", "InputConfig.touchpadCalibrationReset17",
        "InputConfig.builtInTags16.v1", "InputConfig.desktopNavigationAClicks.v1",
        "InputConfig.driveThrottleSign16.v1", "InputConfig.eightBitDoBackButtons.v1", "InputConfig.nintendoFacePositions.v1",
        "InputConfig.presetButtonFamilies.v1", "InputConfig.presetButtonFamilies.v2", "InputConfig.presetButtonFamilies.v3",
        "InputConfig.retiredKeyboardDeck.v1", "InputConfig.sideButtonBlock.v1", "InputConfig.sideButtonBrackets.v1",
        ContentView.lastSeenVersionKey, "InputConfig.lastExampleSeedBuild", "InputConfig.first16LaunchAt",
        "InputConfig.gameCursorGuards17.v1", "InputConfig.first17LaunchAt", "InputConfig.shippedNotes17.v1",
        "InputConfig.shippedNotes17.v2", "InputConfig.shippedNotes17.v3", "InputConfig.tourBorrowedPreset.v1",
    ]
    static func isUpgradeRecord(_ key: String) -> Bool {
        upgradeRecords.contains(key) || key.hasPrefix("InputConfig.seededExample")
            || key.hasPrefix("InputConfig.legacyRowCheck.")
            || key.hasPrefix("InputConfig.gameCursorGuards17.trash")
    }

    /// Keys a backup carries but a restore leaves as they are on this Mac:
    /// which version last ran and which built-ins were seeded. Restoring a
    /// 1.5 backup's values made 1.6 forget its own seeding and upgrades.
    static func isRestoreSkipped(_ key: String) -> Bool {
        // Safety switches stay as they are on this Mac: a backup from
        // someone else turned the Emergency Stop off and auto-switch on.
        key == EmergencyStopService.enabledKey || key == EmergencyStopService.controllerKey
            || key == "InputConfig.autoSwitch.enabled"
            || key == ContentView.lastSeenVersionKey || key == "InputConfig.lastExampleSeedBuild"
            || key.hasPrefix("InputConfig.seededExample")
            // This Mac's own upgrade records: another Mac's would switch off
            // a check still owed here, or offer presets this Mac lacks.
            || isUpgradeRecord(key)
    }

    static let saltTagPrefix = "#mac:"
    /// A one-way tag of this Mac's device salt.
    static var saltTag: String { DeviceSerial.hashed("backup salt tag") }

    /// User data that a restore adds to rather than replaces: stars,
    /// devices connected by hand, and re-zero buttons. A list merges as a
    /// union; a table keeps this Mac's entries and adds the backup's others.
    static func merged(_ restored: Any, into key: String, idMap: [UUID: UUID] = [:]) -> Any? {
        let defaults = UserDefaults.standard
        // A value of the wrong type for a list or a table (a string where
        // the list belongs, in a damaged or hand edited backup) leaves what
        // is stored as it is: handed back raw it replaced the list, and
        // the readers, which ask for a list, then saw none.
        switch key {
        case "InputConfig.seenControllerNames":
            // Every pad either Mac has seen.
            guard let incoming = restored as? [String] else { return defaults.object(forKey: key) }
            let current = defaults.stringArray(forKey: key) ?? []
            return current + incoming.filter { !current.contains($0) }
        case "InputConfig.unreviewedImports":
            // Added to, never replaced: an import on this Mac not yet
            // confirmed keeps its review before the first start.
            guard let incoming = restored as? [String] else { return defaults.object(forKey: key) }
            let current = defaults.stringArray(forKey: key) ?? []
            return current + incoming.filter { !current.contains($0) }
        case BuiltInUpdate.declinedKey:
            // "update|preset id": the backup's declines beside this Mac's,
            // with the preset ids a restore folded into this Mac's copies.
            guard let incoming = restored as? [String] else { return defaults.object(forKey: key) }
            let current = defaults.stringArray(forKey: key) ?? []
            let mapped = incoming.map { entry -> String in
                let parts = entry.split(separator: "|", maxSplits: 1).map(String.init)
                guard parts.count == 2, let id = UUID(uuidString: parts[1]), let new = idMap[id] else { return entry }
                return parts[0] + "|" + new.uuidString
            }
            return current + mapped.filter { !current.contains($0) }
        case "InputConfig.ignoredInputDevices", "InputConfig.readInsteadOfGameController":
            // This Mac's switched-off pads stay off. The backup's per-unit
            // entries carry another Mac's salted serial and match only there.
            guard let incoming = restored as? [String] else { return defaults.object(forKey: key) }
            let current = defaults.stringArray(forKey: key) ?? []
            return current + incoming.filter { !current.contains($0) }
        case "InputConfig.favoritePresets", "InputConfig.manualHIDDevices":
            guard var incoming = restored as? [String] else { return defaults.object(forKey: key) }
            if key == "InputConfig.manualHIDDevices" {
                // Restored on the Mac that made the backup: its own keys
                // still match, and the plain vendor and product keys would
                // connect every identical pad, so they are left out.
                let sameMac = incoming.contains(saltTagPrefix + saltTag)
                incoming.removeAll { $0.hasPrefix(saltTagPrefix) }
                if sameMac {
                    let hashedPrefixes = Set(incoming.filter { $0.count > 9 }.map { String($0.prefix(9)) })
                    incoming.removeAll { $0.count == 9 && hashedPrefixes.contains($0) }
                }
            }
            // A star on a built-in the restore kept this Mac's copy of
            // follows to that copy.
            incoming = incoming.map { id in UUID(uuidString: id).flatMap { idMap[$0] }?.uuidString ?? id }
            let current = defaults.stringArray(forKey: key) ?? []
            return current + incoming.filter { !current.contains($0) }
        case "InputConfig.handDevicesBefore17", "InputConfig.handDevicesBy17":
            // Every device either Mac had connected by hand before 1.7. Its
            // keys are salted per Mac, so from another Mac the plain vendor
            // and product the backup adds are what still match; on the Mac
            // that made it they are left out, as for manualHIDDevices.
            guard var incoming = restored as? [String] else { return defaults.object(forKey: key) }
            let sameMac = incoming.contains(saltTagPrefix + saltTag)
            incoming.removeAll { $0.hasPrefix(saltTagPrefix) }
            if sameMac {
                let hashedPrefixes = Set(incoming.filter { $0.count > 9 }.map { String($0.prefix(9)) })
                incoming.removeAll { $0.count == 9 && hashedPrefixes.contains($0) }
            }
            let current = defaults.stringArray(forKey: key) ?? []
            return current + incoming.filter { !current.contains($0) }
        case "InputConfig.learnedTiltSigns":
            // This Mac's signs stay; the backup adds pads not seen here.
            guard let incoming = restored as? [String: Any] else { return defaults.object(forKey: key) }
            var current = defaults.dictionary(forKey: key) ?? [:]
            for (k, v) in incoming where current[k] == nil { current[k] = v }
            return current
        case "InputConfig.motion.clearedKeys":
            // This Mac's own list: its keys are salted per Mac, and an old
            // list switched drift learning off for pads calibrated since.
            return defaults.stringArray(forKey: key) ?? []
        case "InputConfig.motion.rezeroButtons", GameControllerService.lightChoicesKey:
            // The light bar choices too: this Mac's stay, and the backup's
            // per-unit entries match only on the Mac that made them.
            guard let incoming = restored as? [String: Any] else { return defaults.object(forKey: key) }
            var current = defaults.dictionary(forKey: key) ?? [:]
            for (k, v) in incoming where current[k] == nil { current[k] = v }
            return current
        default:
            return restored
        }
    }

    /// The keys `merged` reads as a list of strings.
    static let mergedListKeys: Set<String> = [
        "InputConfig.seenControllerNames", "InputConfig.unreviewedImports", BuiltInUpdate.declinedKey,
        "InputConfig.ignoredInputDevices", "InputConfig.favoritePresets", "InputConfig.manualHIDDevices",
        "InputConfig.handDevicesBefore17", "InputConfig.handDevicesBy17",
        "InputConfig.readInsteadOfGameController",
    ]
    /// The keys `merged` reads as a table.
    static let mergedTableKeys: Set<String> = ["InputConfig.learnedTiltSigns", "InputConfig.motion.rezeroButtons",
                                               GameControllerService.lightChoicesKey]

    /// A backup value made safe for UserDefaults: JSON null removed at any
    /// depth (UserDefaults aborts the app on NSNull), only property-list
    /// types kept, and the keys the app reads as unsigned codes, rates, and
    /// sizes kept in range. nil means skip the key.
    static func restorableValue(_ value: Any, forKey key: String) -> Any? {
        guard let clean = plistSafe(value) else { return nil }
        // The lists and tables `merged` adds to: the wrong type is skipped
        // and counted, never stored.
        if mergedListKeys.contains(key), !(clean is [String]) { return nil }
        if mergedTableKeys.contains(key), !(clean is [String: Any]) { return nil }
        if let range = numericRanges[key] {
            // A number written as text too: UserDefaults reads "0.01" as
            // 0.01, and the stop's hold came back far below its range.
            if let n = clean as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() {
                let v = n.doubleValue
                guard v.isFinite, range.contains(v) else { return nil }
                return snapped(v, forKey: key) ?? n
            } else if let text = clean as? String {
                guard let v = Double(text.trimmingCharacters(in: .whitespaces)), v.isFinite, range.contains(v) else { return nil }
                return snapped(v, forKey: key) ?? NSNumber(value: v)
            } else {
                return nil
            }
        }
        return clean
    }

    /// The keys a picker offers a fixed list for: a value between two
    /// choices (a hand-edited backup, or an older build's list) showed as
    /// an empty picker, so it moves to the nearest choice.
    private static func snapped(_ v: Double, forKey key: String) -> NSNumber? {
        switch key {
        case "InputConfig.panicHoldSeconds":
            let choices: [Double] = [1, 1.5, 2, 3, 4, 5]
            return NSNumber(value: choices.min { abs($0 - v) < abs($1 - v) } ?? v)
        case "InputConfig.pollHz", "InputConfig.pollHzOnAC", "InputConfig.pollHzOnBattery":
            let choices = [60, 120, 180, 240]
            return NSNumber(value: choices.min { abs(Double($0) - v) < abs(Double($1) - v) } ?? Int(v))
        case "InputConfig.panicControllerButton":
            // The standard slots the emergency stop's button picker lists.
            let choices = ButtonNames.all(for: .automatic).map(\.index)
            return NSNumber(value: choices.min { abs(Double($0) - v) < abs(Double($1) - v) } ?? Int(v))
        default:
            return nil
        }
    }

    private static let numericRanges: [String: ClosedRange<Double>] = [
        "InputConfig.panicKeyCode": 0...0xFFFF,
        "InputConfig.panicModifiers": 0...0xFFFF,
        "InputConfig.panicHoldSeconds": 0.5...30,
        "InputConfig.panicControllerButton": 0...127,
        "InputConfig.pollHz": 10...1000,
        "InputConfig.pollHzOnAC": 10...1000,
        "InputConfig.pollHzOnBattery": 10...1000,
        "InputConfig.rgbCycleSpeed": 0...100,
        "InputConfig.a11y.textSize": -1...4,
        "InputConfig.tap.minPeak": 0.01...1.0,
        "CursorGuard.recenterIntervalMs": 16...60_000,
        "CursorGuard.edgeBufferPx": 0...2000,
        "CursorGuard.sensitivity": 0.05...20,
        // Counters the app adds one to: Int.max from a damaged backup
        // overflowed and trapped on every launch.
        "InputConfig.review.launches": 0...1_000_000,
        "InputConfig.review.activations": 0...1_000_000,
        "InputConfig.tipCount": 0...1_000_000,
    ]

    private static func plistSafe(_ value: Any) -> Any? {
        switch value {
        case is NSNull:
            return nil
        case let n as NSNumber:
            return (CFGetTypeID(n) != CFBooleanGetTypeID() && !n.doubleValue.isFinite) ? nil : n
        case let s as String:
            return s
        case let d as Data:
            return d
        case let date as Date:
            return date
        case let list as [Any]:
            return list.compactMap(plistSafe)
        case let dict as [String: Any]:
            var out: [String: Any] = [:]
            for (k, v) in dict { if let safe = plistSafe(v) { out[k] = safe } }
            return out
        default:
            return nil
        }
    }

    @MainActor
    static func resetToDefaults() {
        let defaults = UserDefaults.standard
        guard let bundle = Bundle.main.bundleIdentifier,
              let domain = defaults.persistentDomain(forName: bundle) else { return }
        let keys = domain.keys.filter(isSetting)
        for key in keys { defaults.removeObject(forKey: key) }
        // The language picked in General goes back to Same as the system.
        AppLanguage.choose(nil)
        ActivityLog.shared.post(.event, "Settings", "Settings reset to defaults (\(keys.count) keys)")
    }
}

/// Push stored settings into the running services. Settings normally
/// applies each change from its own control's handler, but Reset and
/// Restore change stored values with no control involved, so without this
/// the old emergency-stop chord stayed registered, a hidden Dock icon stayed
/// hidden, and the watchdog kept its old state until relaunch.
@MainActor
enum AppSettingsApply {
    static func applyAll(engine: MappingEngine?, store: PresetStore?) {
        // The recorder's stop key is read once at launch: Reset and Restore
        // left the old one working until the next launch.
        let stopKey = (UserDefaults.standard.object(forKey: MacroRecorderService.stopKeyDefaultsKey) as? Int) ?? -1
        if MacroRecorderService.shared.stopKeyCode != stopKey { MacroRecorderService.shared.stopKeyCode = stopKey }
        let d = UserDefaults.standard
        var dock = (d.object(forKey: "InputConfig.showDockIcon") as? Bool) ?? true
        let menu = (d.object(forKey: MenuBarController.defaultsKey) as? Bool) ?? true
        // One way back to the app always stays: never both hidden.
        if !dock && !menu {
            dock = true
            d.set(true, forKey: "InputConfig.showDockIcon")
        }
        AppState.applyDockIconVisible(dock)
        MenuBarController.shared.setVisible(menu)
        ChassisTapService.shared.reloadThresholdFromDefaults()
        KeyboardLayoutService.shared.reloadFromDefaults()

        EmergencyStopService.shared.refreshRegistration()
        if d.bool(forKey: GlobalHotKeyService.enabledDefaultsKey) {
            if !GlobalHotKeyService.shared.enable() {
                d.set(false, forKey: GlobalHotKeyService.enabledDefaultsKey)
            }
        } else {
            GlobalHotKeyService.shared.disable()
        }
        FreezeWatchdogService.shared.reloadFromDefaults()
        CrashRecoveryService.shared.reloadFromDefaults()
        store?.reloadFavoritesFromDefaults()
        engine?.applyPollRate()
        // Settings the services keep in memory: the gaming utilities, the
        // menu bar glyph, built-in device exclusion and the RGB cycle speed.
        CursorGuardService.shared.reloadFromDefaults()
        MenuBarController.shared.refreshMenuBarImage()
        let exclude = d.bool(forKey: ExternalInputDeviceService.excludeBuiltInKey)
        if ExternalInputDeviceService.shared.excludeBuiltInDevices != exclude {
            ExternalInputDeviceService.shared.excludeBuiltInDevices = exclude
        }
        let rgb = (d.object(forKey: "InputConfig.rgbCycleSpeed") as? Double) ?? 1.0
        if let gc = engine?.controllerServiceForSettings, gc.rgbCycleSpeed != rgb { gc.rgbCycleSpeed = rgb }
        engine?.controllerServiceForSettings.reloadIgnoredDevicesFromDefaults()
        engine?.controllerServiceForSettings.reloadLightBarControlFromDefaults()
        // The Switch 2 Bluetooth search follows its stored switch, the
        // voice rows listen in the stored language, and the idle timers
        // start over under their stored minutes.
        Switch2BluetoothService.shared.setEnabled(d.bool(forKey: Switch2BluetoothService.enabledKey))
        // The microphone too: the capture in use moves to the stored one.
        VoicePhraseService.shared.storedMicrophoneChanged()
        // nil (never applied) restarts too, so the first restore that
        // changes the language takes.
        if voiceLocaleApplied == nil || VoicePhraseService.locale.identifier != voiceLocaleApplied {
            voiceLocaleApplied = VoicePhraseService.locale.identifier
            VoicePhraseService.shared.restartForLanguage()
        }
        ControllerPowerService.shared.settingsChanged()
    }

    /// The voice language the listener was last started for, so a restore
    /// that keeps it does not restart listening for nothing.
    private static var voiceLocaleApplied: String? = nil
}

/// The voice that reads a binding's spoken phrase. Default is the Mac's own
/// System Voice from Accessibility, Spoken Content, so a voice chosen there
/// (a premium male voice, for instance) carries into the app. Any installed
/// voice can be picked instead, so the feedback voice can differ from the
/// reading voice.
struct SpeechVoicePicker: View {
    @AppStorage(FeedbackService.voiceKey) private var voiceID = ""
    @State private var voices: [AVSpeechSynthesisVoice] = []

    /// The list as last read, the languages and chosen voice it was read for
    /// (installedVoices() keeps the chosen one whatever its language), and
    /// the ids of every installed voice when it was read (nil until the
    /// first check).
    /// Reading the list asks the speech daemon, 50 to 80 ms on the main
    /// thread, and it ran before the first frame of every Settings open and
    /// every return to General. Now it is read again only when a check off
    /// the main actor finds voices installed or removed since.
    @MainActor private static var kept: (voices: [AVSpeechSynthesisVoice], languages: [String], chosen: String, installed: Set<String>?)?

    /// The languages installedVoices() filters by: the Mac's and the app's.
    private static func languages() -> [String] {
        (CFPreferencesCopyValue("AppleLanguages" as CFString, kCFPreferencesAnyApplication,
                                kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? [String] ?? [])
            + Locale.preferredLanguages
    }

    private func reload(installed: Set<String>?) {
        voices = FeedbackService.installedVoices()
        // A voice removed from the Mac since: show what really speaks.
        if !voiceID.isEmpty, !voices.contains(where: { $0.identifier == voiceID }) { voiceID = "" }
        Self.kept = (voices, Self.languages(), voiceID, installed)
    }

    var body: some View {
        HStack(spacing: 10) {
            Text("Voice")
                .font(.callout)
            Picker("", selection: $voiceID) {
                Text("System voice (Accessibility, Spoken Content)").tag("")
                Divider()
                ForEach(voices, id: \.identifier) { v in
                    Text(label(v)).tag(v.identifier)
                }
            }
            .labelsHidden()
            .frame(maxWidth: 420)
            .accessibilityLabel("Spoken feedback voice")
            .voiceNames("Voice", "Spoken feedback voice")
            Button("Preview") {
                FeedbackService.shared.speak(String(localized: "Copy. Paste. Undo."), appText: true)
            }
            .buttonStyle(.solidSecondaryCompact)
            Spacer()
        }
        Text("Reads the phrase on rows with Speak on. More voices install in System Settings, Accessibility, Spoken Content, Manage Voices.")
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        .onAppear {
            // The kept list when it still fits; another chosen voice since
            // (a pick, a restored backup) reads it again, as before.
            if let kept = Self.kept, kept.languages == Self.languages(), kept.chosen == voiceID {
                voices = kept.voices
            } else {
                reload(installed: nil)
            }
        }
        .task {
            // Off the main actor, ids only: has anything been installed or
            // removed since the list was read?
            let installed = await Task.detached(priority: .utility) { () -> Set<String> in
                Set(AVSpeechSynthesisVoice.speechVoices().map(\.identifier))
            }.value
            guard !Task.isCancelled, let kept = Self.kept else { return }
            if kept.installed == nil {
                Self.kept = (kept.voices, kept.languages, kept.chosen, installed)
            } else if kept.installed != installed {
                reload(installed: installed)
            }
        }
    }

    private func label(_ v: AVSpeechSynthesisVoice) -> String {
        let quality: String
        switch v.quality {
        case .premium: quality = String(localized: " (Premium)")
        case .enhanced: quality = String(localized: " (Enhanced)")
        default: quality = ""
        }
        let lang = Locale.current.localizedString(forIdentifier: v.language) ?? v.language
        return "\(v.name)\(quality), \(lang)"
    }
}

struct LaunchAtLoginToggleView: View {
    @StateObject private var service = LoginItemService.shared
    /// Off keeps a login launch in the menu bar, with no window.
    @AppStorage(LoginLaunch.opensWindowKey) private var opensWindowAtLogin = true

    var body: some View {
        // Use a single-line Toggle. macOS Form right-aligns the toggle and
        // left-aligns its label cleanly when the label is a plain Text.
        Toggle("Launch at login", isOn: launchAtLoginBinding)
            .toggleStyle(.switch)
            .onAppear { service.refresh() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                service.refresh()
            }
        if service.needsApproval {
            HStack(spacing: 8) {
                Text("macOS needs you to allow InputConfig in Login Items first.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Open Login Items") { service.openLoginItemsSettings() }
                    .buttonStyle(.solidSecondaryCompact)
            }
        }
        if let err = service.lastError {
            Text(err)
                .font(.caption)
                .foregroundStyle(.red)
        }
        Toggle("Open the main window at login", isOn: $opensWindowAtLogin)
            .toggleStyle(.switch)
            .disabled(!service.isEnabled)
            .hoverHelp("Turn it off and a login starts InputConfig with no window, in the menu bar or the Dock. Opening the app yourself still shows the window.")
    }

    private var launchAtLoginBinding: SwiftUI.Binding<Bool> {
        SwiftUI.Binding(
            get: { service.isEnabled },
            set: { _ = service.setEnabled($0) }
        )
    }
}
#endif

/// A popover's scroll bar as an overlay: with Show scroll bars set to Always,
/// macOS gave it a solid black track against the popover's glass.
struct OverlayScrollers: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async { [weak nsView] in
            nsView?.enclosingScrollView?.scrollerStyle = .overlay
        }
    }
}

// MARK: - Changelog

/// The in-app release notes: one entry per version, newest first. The About
/// tab's View Changelog button opens this list. Add a new entry here as part of
/// preparing each release.
enum Changelog {
    struct Entry: Identifiable {
        var id: String { version }
        let version: String
        let points: [String]
    }

    /// The running app's version as people see it, "1.10": the build number
    /// is not shown anywhere in the app since 1.9.
    static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
    }

    static let entries: [Entry] = [
        Entry(version: "1.12", points: [
            String(localized: "New Accessibility menu, first in the output list: turn VoiceOver, Voice Control, the Accessibility Keyboard and 23 more features on or off from any button"),
            String(localized: "On macOS 27.3 and later, InputConfig guides you step by step through allowing it in System Settings"),
            String(localized: "The Virtual Controller can be an Xbox, PlayStation 5, PlayStation 4 or Switch Pro controller, chosen in the preset editor"),
            String(localized: "Up to four Virtual Controllers at once, one for each player or way of playing"),
            String(localized: "What the game sees: a preset's page shows its Virtual Controller live while it runs"),
            String(localized: "Aim by pointing: a screen region or touchpad region works as a Virtual Controller stick, and a touchpad swipe pushes one like a mouse"),
            String(localized: "Your controller's motion can pass through to a PlayStation or Switch Pro Virtual Controller, and its touchpad to a PlayStation one"),
            String(localized: "Ramp-up for Virtual Controller sticks and triggers: a key or button eases them in and out, like a pedal"),
            String(localized: "Game deadzone: the smallest stick push still moves a game that ignores the first part of the stick"),
            String(localized: "Sticks and triggers passed to the Virtual Controller keep nearly all their travel, and diagonals stay round"),
            String(localized: "Opposite stick directions on the Virtual Controller: the last key pressed wins"),
            String(localized: "The Virtual Controller stays connected when you switch to a preset that uses the same kind"),
            String(localized: "Send every control to the Virtual Controller in one step, from an input device's menu"),
            String(localized: "Broader Virtual Controller compatibility, including games and apps built on SDL 3"),
            String(localized: "New startup option: open in the menu bar or the Dock at login, without the main window"),
            String(localized: "A button holding Shift, Control, Option or Command now works with stick scrolling, as the keyboard does"),
            String(localized: "Macro text accepts PlayStation button names, such as controller cross"),
            String(localized: "The output list is easier to scan: Vibrate is under Controller, and Speak a phrase under System"),
        ]),
        Entry(version: "1.11", points: [
            String(localized: "Virtual Controller, a new output: InputConfig becomes a game controller that games read like one that is plugged in"),
            String(localized: "Play controller games from a keyboard, switches, MIDI, your voice, or a controller the game does not read"),
            String(localized: "Virtual sticks and triggers follow what drives them, or hold a set amount such as 50% for a walk"),
            String(localized: "Tilt a controller to steer or turn it to aim: motion rows move the virtual sticks"),
            String(localized: "The mouse can be a virtual stick: it pushes as far as the mouse moves fast, with its own speed setting"),
            String(localized: "Macros can tap, hold and release the virtual controller, in steps or as text such as hold controller a"),
            String(localized: "New built-in preset: Virtual Controller"),
            String(localized: "Block or unblock every key of a preset at once in the editor, and add a pause key that gives the keyboard back"),
            String(localized: "A blocked key stays blocked in InputConfig's own windows, and holds its row for as long as it is held"),
            String(localized: "A controller's light bar color and brightness are remembered and return when it reconnects"),
        ]),
        Entry(version: "1.10", points: [
            String(localized: "The preset editor is much faster, most of all in large presets"),
            String(localized: "Lighter all around, from opening folders and searching a preset to controllers over Bluetooth"),
            String(localized: "Hardware connectivity enhancements for PlayStation, Xbox, Switch 2 and Access controllers and racing wheels"),
            String(localized: "New in the Devices menu: Read Directly Instead, for a controller macOS lists but passes nothing from"),
            String(localized: "New output: mute or unmute a microphone, or keep it live only while a button is held"),
            String(localized: "New editor option: Scroll to Pressed Input brings the row of the button you press into view"),
            String(localized: "MIDI pedals, pads and fast repeated hits fire every time, and knobs have a new Trigger mode"),
            String(localized: "A slowed pointer crosses to the next display and no longer jumps back"),
            String(localized: "Steadier button sequences, stick gestures, touchpad swipes and macro recording"),
            String(localized: "Voice phrases pick up again when a microphone goes silent"),
            String(localized: "Importing a preset no longer brings another Mac's device options, and a damaged backup no longer replaces a stored list"),
            String(localized: "Fixed crashes when a controller connected while another was in use and from damaged preset files, and a hang on import"),
        ]),
        Entry(version: "1.9", points: [
            String(localized: "Macro recorder: click Record steps, use any app, and your keys, clicks, drags, scrolling and timing become steps"),
            String(localized: "Macro steps can type text, scroll, run a system action, wait, move the pointer, or wait for a color or words on screen"),
            String(localized: "Macro playback: Play once tries a macro from the editor, and a macro can set its speed, add random timing, or run until pressed again"),
            String(localized: "Macro text: read, edit, copy and paste any macro as plain lines such as cmd c, wait 300, type \"hello\""),
            String(localized: "Voice phrase, a new input: say a phrase and its row fires, through the microphone you choose, with a Voice Commands preset ready to try"),
            String(localized: "Screen color and Screen text, new inputs: a row fires from the color at a spot on screen, or from words as they appear"),
            String(localized: "Button sequence and Key sequence, new inputs: a row fires when buttons or keys come in a set order, such as Down, Down, A"),
            String(localized: "Block the key's own action: W mapped to Up Arrow no longer also types W"),
            String(localized: "Keyboard and mouse rows can wait for a second control, such as Left Command with a middle click"),
            String(localized: "New pointer outputs: Mouse Motion Step, Precision While Held, Save Pointer Spot, Return Pointer to Spot and Pointer to Next Screen"),
            String(localized: "Utilities, set per preset: the speed and direction of your mouse, trackpad and wheel, smooth scrolling, steadying for a shaky hand, the light bar, and controller disconnect and reconnect"),
            String(localized: "Only work in these apps: a preset that lists apps holds its outputs back while any other app is in front"),
            String(localized: "Activate with controller: a preset starts when a controller it lists connects, and steps aside when it leaves"),
            String(localized: "Access controller: fit your own caps and tags, and the visualizer draws them for each profile"),
            String(localized: "25 more controllers drawn in the Live Visualizer, including the 8BitDo Pro 3, Switch 2 Pro, Joy-Con 2, Backbone One, Razer Kishi V2, flight sticks and racing wheels"),
            String(localized: "Simple View in the View menu: big buttons for your favorite presets"),
            String(localized: "Much lighter on your Mac: a running preset uses less than half the CPU, and switching presets is nearly twice as fast"),
            String(localized: "Tap the Mac is no longer offered on macOS 27 in the App Store version"),
            String(localized: "Fixed crashes from damaged preset files and from unplugging a controller"),
            String(localized: "Keys and mouse buttons no longer stay held down if the app freezes"),
            String(localized: "Idle disconnect no longer drops a pad a game is using, and a pad that reconnects keeps its slot"),
            String(localized: "Fixed presets not opening from the sidebar on some Macs, and a hang at logout"),
        ]),
        Entry(version: "1.8", points: [
            String(localized: "Access controller: Socket 1 to 8, the stick, the center, PS and Profile buttons, and whatever is plugged into E1 to E4 are read by name, over USB-C and Bluetooth"),
            String(localized: "Access profiles: a Profile chip in the Live Visualizer lists the three stored profiles over USB-C, switches them, and edits one beside the drawing with the PS5's own settings"),
            String(localized: "Controller Profile, a new output: a row switches an Access controller to the next, previous, or a numbered profile"),
            String(localized: "DualSense Edge: its four stored profiles are read over USB-C and listed with what each one remaps"),
            String(localized: "Trigger feel: click L2 or R2 in the Live Visualizer of a DualSense or DualSense Edge for light, medium or firm resistance"),
            String(localized: "DualSense over Bluetooth reports its PS button before anything wakes it; DualShock 4 is polled at the system rate; DualShock 3 reads its pressure levels and accelerometer"),
            String(localized: "Xbox pads over Bluetooth: Share works on every firmware, Elite Series 2 paddles and profiles are read, and the Devices menu names the pads macOS does not read over USB"),
            String(localized: "Stream Deck +, + XL, Studio and Module 15: dials and touch strip are read; Elgato models the app cannot read yet are listed, not offered"),
            String(localized: "Logitech wheels: a G923 for PlayStation or a G29 left in another mode is switched to its own, and MOMO, Formula and Driving Force pedals are read separately"),
            String(localized: "Thrustmaster wheels use the same axes as Logitech wheels, so a preset carries between them"),
            String(localized: "Switch 2 Pro and GameCube controllers read their stick and trigger calibration and their motion sensors from the controller"),
            String(localized: "Switch 2 controllers over Bluetooth: with the new Devices setting on, a paired Switch 2 Pro, GameCube or Joy-Con 2 controller is read wirelessly; Joy-Con 2 are read over USB in the grip too"),
            String(localized: "GP2040-CE boards and sticks in Switch or PS4 mode read every button and stick"),
            String(localized: "Pen tablets: pressure, tilt, pen buttons, eraser and in range are inputs of their own"),
            String(localized: "Contour ShuttlePRO and 3Dconnexion SpaceMouse are read, jog, shuttle and all six axes included"),
            String(localized: "Mouse side buttons held for a hold row stay held, trackpad scrolls count their distance, Eject works, and keyboard rows say when a password field has the keyboard"),
            String(localized: "Row editor: Add another output is a labeled button under the outputs, Notes sit under Options, and a closed Options line says what it holds"),
            String(localized: "Triple tap: a row can do something else on three quick taps, beside its hold and double tap actions"),
            String(localized: "Wireless controllers: optionally disconnect a controller after it sits unused for 5 to 60 minutes, and try to reconnect paired controllers when the app opens, the Mac wakes or a preset starts"),
            String(localized: "Hide built-in presets, in Settings, Advanced, Data & storage, takes the shipped folders out of the sidebar, its search and the menu bar"),
            String(localized: "Menu bar: the pop-up lists the presets started last, with a search, in place of the New Preset, Smart Preset and Statistics tiles and the What's New button"),
        ]),
        Entry(version: "1.7", points: [
            String(localized: "InputConfig is translated into 26 languages: Arabic, Chinese (Simplified and Traditional), Czech, Danish, Dutch, Finnish, French, German, Hebrew, Hungarian, Indonesian, Italian, Japanese, Korean, Norwegian, Polish, Portuguese, Russian, Slovak, Spanish, Swedish, Thai, Turkish, Ukrainian, and Vietnamese"),
            String(localized: "The Live Visualizer's keyboard takes the shape of your keyboard, ANSI, ISO or JIS, and labels every key with what it types in your input source, so AZERTY, QWERTZ, Dvorak, Cyrillic, Arabic and every other layout macOS has show as printed; key names in the editor and the Live Visualizer follow your keyboard layout too; rows still store each key by its place, so presets work the same on every layout"),
            String(localized: "The keyboard map shows the navigation keys and number pad of Apple's Magic Keyboard with Numeric Keypad when one is connected or a row uses them, with every key lined up with the rows beside it; pick the keyboard map's shape, the layout its keys are labeled in, and when the number pad shows from the menu above the map"),
            String(localized: "In Arabic and Hebrew the app reads right to left, while the drawings of keyboards, controllers, touchpads, and screens keep their real left and right"),
            String(localized: "Starting a preset by hand that keeps the pointer off the screen edges, recenters or hides it, or takes over mouse buttons first says so and lists every way to stop it, from your own Emergency Stop settings; check Don't show this again to skip it for that preset"),
            String(localized: "Game presets no longer pull the pointer to the middle of the screen or hide it, so inventories and menus work with the stick again; the games lock and hide the mouse themselves while you play. The built-in Minecraft preset and game presets from the Smart Preset Maker are updated"),
            String(localized: "The built-in Minecraft preset also sprints with the left stick pushed all the way forward; a Minecraft preset already in your library offers just that in the editor, to add or turn down"),
            String(localized: "Flight sticks, wheels, pedals and button boxes are read in full from what they report: every flight and driving axis, hat switches that report an angle, and buttons sent as a list, numbered after the controls they already had so existing presets keep working; every axis, hat and button such a device reports can be scanned, added as a row, and clicked in the Live Visualizer, including a wheel's steering and pedals and a flight stick's twist and throttle"),
            String(localized: "Rests at one end, a new row option for pedals, throttles and levers, reads the whole travel from rest to full; Scan turns it on when the control starts from an end"),
            String(localized: "Set Up Full Gyro, on any motion row, adds the rows for gyro aiming, tilting to move with the arrow keys, or shakes and jabs, and skips rows the group already has"),
            String(localized: "New app actions turn motion on and off with one press, or let the motion rows work only while a button is held, from any input, a key or a foot pedal included"),
            String(localized: "Level is how you hold it, a new option for tilt and pointer rows, measures the lean from your grip instead of from lying flat"),
            String(localized: "Motion from the 2015 Steam Controller and from a single Joy-Con now reaches presets, Yaw angle rows work, the 2026 Steam Controller can be re-zeroed, and a stalled Steam Controller link no longer holds a motion row's key"),
            String(localized: "Gyro aiming is steadier: the pointer no longer creeps while the controller is still, a stalled sensor stops it, and each controller remembers which way its tilt runs"),
            String(localized: "Controllers that need Input Monitoring offer to turn it on from both device menus, and are read as soon as it is allowed"),
            String(localized: "Groups set to different controllers never share one pad, a pad picked from the USB or Bluetooth list is followed by name, and Use the connected controller switches to the pad that is here"),
            String(localized: "Switching a controller off in the Live Visualizer lets go of every key, click and note it was holding"),
            String(localized: "The Globe key can be bound as an input, tapped on its own or held as fn"),
            String(localized: "MIDI: a CC output can send a set value on press, Scan picks up aftertouch from a key already held, Any channel pitch bend follows the bend being played, All Notes Off and All Sound Off release held note rows, Aftertouch rows no longer offer a direction that silenced them, and Reconnect MIDI Sources lets go of notes and pedals held by a source that went quiet"),
            String(localized: "A two-finger click on a PlayStation touchpad no longer also counts as a two-finger tap"),
            String(localized: "Rows keep options written by a newer version of InputConfig when the preset is saved here"),
            String(localized: "Opening a second copy of InputConfig now says a copy is already running, instead of closing at once"),
            String(localized: "Stick regions are rings: an area between two distances from the center and two directions, so pushing a stick past half way up is one button and all the way up another"),
            String(localized: "Triggers and single axes take bands, a range of their travel such as the last third of a trigger pull, each one a button"),
            String(localized: "A stick row fires by a direction or by a region, picked side by side in its direction menu; while the stick is inside a region, that region's row fires and the stick's direction rows wait, unless the region shares the stick (regions in presets made before 1.7 keep sharing)"),
            String(localized: "A region row's Options name the direction rows and the other regions it overlaps, and say which rows fire where they meet"),
            String(localized: "Stick gestures: flicks of a stick in order, such as pulling it straight back twice, fire a row; pick the flicks or record them by doing them; with Quick flicks only on, a push held out never counts"),
            String(localized: "A stick or trigger row's Options show it live, with the deadzone, the part of the stick that fires the row and its regions, following the sliders as they move; click it for the full view"),
            String(localized: "The deadzone sliders are now Deadzone and Full push at, each with a line on what it does; they take effect on the row as you move them, and the rows behind the sheet light by them before you save"),
            String(localized: "The editor has Name, Tag, Activate and the Emergency Stop at the top, and scrolled down, Activate and the Emergency Stop stay in one row beside the preset's name; a preset that is on keeps working while you edit, with a warning that recommends turning it off"),
            String(localized: "A new showcase and built-in preset, Stick Zones & Gestures, shows rings, bands, regions that share the stick, and gestures"),
            String(localized: "The Logitech G920 and G923 for Xbox are read through macOS racing wheel support, numbered like the G29 so wheel presets work on them, and show with their own button names and the shifter's gears wherever controllers are listed; InputConfig holds the wheel only while a preset, the editor or the Live Visualizer reads it"),
            String(localized: "Stream Deck +: each of its four dials can be pressed and turned either way, and its touch strip tapped, long pressed and swiped, each one a button after the eight keys"),
            String(localized: "Two-port adapters that send each port on its own read the second port's stick too"),
            String(localized: "A Steam Controller connected over Bluetooth is listed with how to connect it, instead of being taken for a keyboard"),
            String(localized: "Knobs, dials and wheels that report turns rather than positions are read as turns, and a centered slider or dial is no longer taken for a trigger"),
            String(localized: "Some USB controllers that read nothing, because of how their descriptor numbers its reports, now work"),
            String(localized: "A controller with no drawing of its own is named the same way everywhere and lists the buttons it really has; the Stream Deck + files its keys, dials and touch strip under their own headings"),
            String(localized: "A controller that drops and reconnects takes its old slot back, a pinned group keeps its toggles and held keys when its controller only moves slots, and each controller's connected time survives another one connecting"),
            String(localized: "The editor clears options an input type cannot use when you change it, no longer offers held actions on taps and gestures that are never held, a direction row says which regions it waits in, and search finds mouse buttons, macro steps, Type Text and Activate Preset targets by what the row shows"),
            String(localized: "Long dropdowns in the editor, and the Live Visualizer's controller menu, start with Search: type to find any choice in them, nested ones too, then pick it with the arrow keys and Return"),
            String(localized: "Turning on Vibrate, Speak a phrase, a macro, or a held or double tap action from a row's output menu opens Options with that area glowing for a moment, so it is easy to find"),
            String(localized: "A section's plus now sits under its last row, Hat in the input type menu says it is a D-pad or thumb switch, and a region row's menu lists only its own stick or trigger and names its region beside a color dot that shows it in the Regions card"),
            String(localized: "Each device group in the editor ends with a Regions card listing that device's touchpad, trackpads, sticks, triggers and screen, where regions are drawn, moved and resized, right-clicked to rename, duplicate or delete, and each part's rows are a click away; every Edit regions button opens it there"),
            String(localized: "Undo and Redo in the editor take back regions drawn, moved, resized or renamed too"),
            String(localized: "The touchpad needs no calibration, so Calibrate Touchpad is gone: macOS reports the whole pad"),
            String(localized: "A Steam Controller's left and right trackpads each have regions of their own"),
            String(localized: "A stick or trigger direction row can wait for a region, set in its Options, and fire only while the stick is inside it"),
            String(localized: "The sidebar can be searched and sorted by name, or by when presets were edited or made; a new library starts A to Z and an existing one keeps its own order"),
            String(localized: "The Presets menu holds every folder and Trash action, so the library can be organized from the keyboard, VoiceOver or Voice Control; Next Preset, Previous Preset and the menu bar's list follow the sidebar's order, a zoomed map in the Live Visualizer pans from its right-click menu, and a click anywhere on a card's header opens or closes it"),
            String(localized: "The Quick Start tour is shorter and friendlier, shows regions, opens Help and the motion menu for you, and its pointer reaches the toolbar and the editor"),
            String(localized: "Tap the Mac says on its row, in its Options, and on its home card that it works only on some MacBooks"),
            String(localized: "The Live Visualizer draws stick regions inside the sticks and trigger bands inside the triggers, and clicking a stick or trigger shows its regions larger"),
            String(localized: "The Live Visualizer's 3D controller now turns, tips and leans the way the controller does"),
            String(localized: "The Smart Preset Maker offers gyro aim on Switch Pro, Joy-Con and Steam Controllers, sprinting with the left stick pushed all the way and walking quietly on a light push, keeps a game's Steam launch link, offers trigger rumble only where a trigger clicks, and names your controller's buttons in fighting and racing notes"),
            String(localized: "Open URL no longer opens files, Shortcuts, scripts, network shares or calls, the import review says what each link really does, and failed actions are counted in the activity log rather than written out"),
            String(localized: "Sheets and the main window fit a 13-inch display at the largest text size and a short window too, the View, Window and Presets menus lost their duplicates and gained separators, and the app uses less CPU with a controller connected and scrolls smoothly with One-Stick Driving open"),
            String(localized: "The Live Visualizer lights the D-pad key line and the 8BitDo Micro's D-pad, shows the latest MIDI pitch bend and program change, and puts a PlayStation pad's light bar color between L2 and R2"),
            String(localized: "VoiceOver and Voice Control reach every region in the Regions card and the Live Visualizer, and hear search results and each jump between a row and its regions"),
            String(localized: "Restoring a backup from before 1.5 keeps its stick regions, and Quit and Restart Now keep a field you were still typing in"),
        ]),
        Entry(version: "1.6", points: [
            String(localized: "Optimized for macOS 27, with a new app icon made for the Dark, Clear, and Tinted styles"),
            String(localized: "Added infrastructure for far more controllers: generic USB pads and arcade sticks take their button names from the community SDL GameControllerDB, and wheels, flight sticks, and pedals are read on every axis at full resolution and every hat switch"),
            String(localized: "Generic USB pads and a single Joy-Con number their controls like other controllers; InputConfig offers to update older rows on USB pads"),
            String(localized: "Added infrastructure for two-player adapters and dual arcade encoders, so each player gets a controller of their own"),
            String(localized: "Added infrastructure for Valve's 2026 Steam Controller on a USB cable, over Bluetooth, or through its Puck: every button, the four back buttons, both trackpads, the gyro, rumble, and battery, and a built-in preset"),
            String(localized: "Added trackpad handling for both Steam Controllers: slide, tap, double tap, and press on either pad"),
            String(localized: "Added infrastructure for the Logitech G29 and G923 wheels: a wheel in compatibility mode is switched to its own mode, the pedals read 0 to 1, and the Live Visualizer shows how far the wheel is turned in degrees"),
            String(localized: "Added infrastructure for the Stream Deck, the Neo's touch points and the Stream Deck modules included, connected from the Devices menu or the menu bar"),
            String(localized: "A controller that also acts as a keyboard, such as some arcade sticks, works once Input Monitoring is allowed for InputConfig in System Settings"),
            String(localized: "With two PlayStation controllers connected, each gets its own light color, rumble, and Edge paddles, and two identical controllers can go to two players"),
            String(localized: "A group set to one controller reads another of the same family when its own is away, such as an Edge for a DualSense, and otherwise says it is waiting, with one click to use the controller that is connected"),
            String(localized: "InputConfig explains controllers macOS cannot read: Xbox 360 pads in the Devices menu, and 8BitDo pads in the wrong mode in the main window"),
            String(localized: "Disconnect a controller from its entry at the top of the sidebar, or switch it off from its Live Visualizer panel so it reads as idle everywhere, remembered for that controller"),
            String(localized: "The Live Visualizer draws 19 controllers as themselves, with every control where it really is and what each one is bound to"),
            String(localized: "One menu on each Live Visualizer panel: Automatic, Screen, Keyboard, Touchpad, Mouse and MIDI, then Connected, where you pick which connected controller a group reads, and a menu for each maker for the model it is drawn as, even with nothing connected"),
            String(localized: "The Live Visualizer lists what each control does in a key down both sides of the drawing, each caption joined to its control by a line that never crosses another, so no label sits on a control or another label"),
            String(localized: "Drag the Live Visualizer map to move it around inside its panel; where you leave it and its zoom are kept for each preset, and Reset View puts it back"),
            String(localized: "The Live Visualizer marks every deadzone a group's rows set, on sticks, triggers, pedals, wheels and the gyro, the way the deadzone calibration does, and triggers are taller so the percent reads clearly"),
            String(localized: "Click a control, or any part of the Mouse, Keyboard, Touchpad, Screen or stick region map, in the Live Visualizer to see what it does and jump to its rows, and draw a screen region or open Touchpad Setup from there"),
            String(localized: "Light bar color as an output: any input can turn a DualSense or DualShock 4 light a color while held, set a color that stays, or switch the rainbow on and off, and a preset's rainbow runs at its own speed"),
            String(localized: "Share, Create, and Capture keep their macOS screenshot and recording shortcut unless the running preset uses them"),
            String(localized: "The controller emergency stop is a hold of Back and Start together, with a buzz a second in, and the same hold starts the preset again; on an Access Controller it is socket 7, and an Emergency Stop button under Activate and Edit shows the shortcut"),
            String(localized: "The binding editor opens faster and scrolls smoothly"),
            String(localized: "While the editor is open, the controller still moves the pointer and clicks, and Escape, Return, Tab, the arrows and Space still work from it, so Save and Cancel are always in reach"),
            String(localized: "Override on the editor's paused banner lets the running preset work fully while you edit; Scan still holds outputs back while it listens"),
            String(localized: "A row's hold and double tap each get a full second action at the bottom of Options: keys and shortcuts, clicks, typed text, MIDI, system functions, several outputs at once, and on a hold, pointer movement and scrolling"),
            String(localized: "Macro steps can send keyboard shortcuts, a row can repeat a held key like a real keyboard, and a repeating macro waits between passes"),
            String(localized: "Choose how long Scan waits, up to until canceled, and hear when it times out"),
            String(localized: "Type a screen region's, stick region's or touchpad region's place and size, and a fixed click point's X and Y, instead of only dragging"),
            String(localized: "Undo in the editor still steps back after Save and opening the editor again, and Previous versions lists a change the moment it is saved"),
            String(localized: "Every stick row shows its deadzone, and Adjust live sets it while you watch the stick"),
            String(localized: "Pointer speed and Scroll speed sliders on the preset page, Ramp-up on pointer rows, a D-pad that can take one direction at a time, and the pointer stops the moment you let go of the stick"),
            String(localized: "Re-zeroing the gyro centers the pointer on the display it is on, and tilt aiming is steadier: turning the controller no longer reads as tilt, and a resting hand no longer twitches the pointer"),
            String(localized: "Shortcuts in presets follow your keyboard layout, so Command A selects all on AZERTY, QWERTZ and Dvorak keyboards; Settings, Keyboard output can make typed keys follow it too, off by default since games read keys by position"),
            String(localized: "Bind keys from gaming, ISO, and Japanese keyboards, mouse buttons up to 32, controller buttons up to 128, and a tilt wheel"),
            String(localized: "MIDI Start, Continue, and Stop can be bound as inputs, and stick-driven MIDI CC reaches the full 0 to 127 range past the deadzone"),
            String(localized: "Name every button the Xbox, PlayStation, Nintendo, Stadia, GameCube, or Steam Controller way for each preset, or North, South, East, and West in Settings"),
            String(localized: "Pick the app's accent color in Settings, or any custom color"),
            String(localized: "Higher contrast text in Settings brightens hints and status lines, and turns on with the Mac's Increase Contrast"),
            String(localized: "A mouse side button can be kept from also going Back in a browser"),
            String(localized: "Star your favorite presets and show only favorites in the sidebar and the menu bar"),
            String(localized: "New built-in presets: Easy Browse for using the whole Mac from a controller, Easy Edit for a controller in one hand and a mouse in the other, and Auto Clicker, which clicks 5 to 20 times a second, on and off, while held, or a set number of times"),
            String(localized: "Restore Built-in Presets in Settings puts back any built-in you deleted"),
            String(localized: "Check Older Presets Again in Settings offers the update for presets made before 1.6 once more"),
            String(localized: "Import a preset by opening it or dropping it on the Dock icon: the review shows every action, macro and pointer setting in full, actions that open apps or websites can be removed first, and the preset asks before its first start"),
            String(localized: "Convert To makes a new preset beside the original"),
            String(localized: "The Smart Preset Maker fills back paddles, gives 13 apps their Mac shortcuts instead of Windows ones, and opens Steam games through Steam"),
            String(localized: "The built-in presets list rows on one stick or the D-pad in the same order on every install"),
            String(localized: "The Access Controller preset follows Sony's base profile: the center button clicks, socket 5 right-clicks, and socket 7 opens Spotlight"),
            String(localized: "Desktop Navigation: A clicks, and Select All moved to the right stick press"),
            String(localized: "Built-in presets you never changed are updated: Minecraft's right stick click swaps hands, the PS5 FPS touchpad opens the map, MIDI: Knob Deck scrolls from a centered knob, MIDI: Transport Control no longer drops the volume to 0, and Motion Cursor scrolls the same way as the other pointer presets"),
            String(localized: "In Trackpad & Mouse and Keyboard & Mouse Input, the side buttons send Command [ and ] and no longer also go Back on their own"),
            String(localized: "The Xbox and 8BitDo FPS presets, Minecraft, and Racing Game use Menu for Escape and View for Tab"),
            String(localized: "Keyboard Deck is retired: a copy you never changed moves to the Trash, and a copy you changed stays"),
            String(localized: "Confine, recenter, and hide cursor pause while InputConfig, the Finder, System Settings, the Dock or a permission prompt is in front; when a preset lists apps they work only there, and a preset that launches an app keeps them in the game it starts, such as Minecraft from its launcher"),
            String(localized: "New touchpad rows move the pointer as far up and down as they do side to side; rows made before 1.6 keep the speed they had"),
            String(localized: "One-Stick Driving with Throttle axis is a trigger uses the whole travel of a gas pedal that reads -1 to 1"),
            String(localized: "While the Mac sleeps or is locked no key is sent: at the lock screen only the pointer, clicks, and scrolling work"),
            String(localized: "After a crash, InputConfig asks before starting your preset again, and starts it by itself after 20 seconds with no answer"),
            String(localized: "Cancel in the editor asks before throwing away changes, and Empty Trash and deleting a folder ask first"),
            String(localized: "VoiceOver names every field in the binding editor and the visualizers, and the keyboard focus ring is back"),
            String(localized: "Text Size and Reduce Transparency reach every part of the app"),
            String(localized: "The menu bar icon turns orange when a running preset needs Accessibility, and rows start working the moment it is granted"),
            String(localized: "Statistics has a new look, and counts each controller's own time"),
            String(localized: "Uses less CPU and energy while nothing is moving"),
            String(localized: "Fixed the Switch Pro Controller and Joy-Con face buttons, where pressing A fired the rows meant for B; when one first connects, InputConfig offers to update rows recorded on it before"),
            String(localized: "Fixed 8BitDo back buttons, which were read as a DualSense Edge's Fn buttons, and the Pro 2's back buttons and wired model over USB; rows recorded on them before are offered the same update"),
            String(localized: "Fixed a gamepad that macOS GameController reads under a different name also being read directly, which doubled every press on a second slot"),
            String(localized: "Fixed a plain row and a chord row on the same button both lighting in the editor: a row lights only when it would fire, its held controls included"),
            String(localized: "Fixed keys and mouse buttons left held after a crash, a forced quit, or when two buttons share a key"),
            String(localized: "Fixed quick presses on two buttons mixing their shortcuts, and double clicks not opening files"),
            String(localized: "Fixed One-Stick Driving accelerating when the stick was pulled back; Invert throttle, the old workaround, is turned off"),
            String(localized: "Fixed recording a shortcut that InputConfig already uses, and Settings now says which shortcut or app holds a chord"),
            String(localized: "Fixed lifting or tilting a MacBook counting as a tap"),
            String(localized: "Fixed the Steam Controller's buttons, stick click, and wireless connection"),
            String(localized: "Fixed two identical controllers switching on and off together and sharing a motion zero, and controllers lost after a Bluetooth reconnect or a sleep"),
            String(localized: "Fixed the pointer vanishing past a screen edge, and recenter and confine fighting the stick"),
            String(localized: "Fixed chords firing the plain row on release, and gyro aim losing part of every turn"),
            String(localized: "Fixed Launchpad, brightness, keyboard light, Eject, Lock Screen, and Mouse Wheel Step outputs"),
            String(localized: "Fixed a damaged preset file freezing the app, and presets dropping rows made by a newer version"),
            String(localized: "Restoring a backup on a new Mac no longer duplicates the built-in presets, and says what it restored"),
            String(localized: "Fixed touchpad regions saving to the wrong preset, and Clear in Motion Calibration not sticking"),
            String(localized: "Fixed several built-in presets and Smart Presets whose rows did not match their notes"),
            String(localized: "Help is corrected throughout, and now covers gaming keypads, macro pads, pen tablets, switch interfaces, and Xbox Elite paddles"),
        ]),
        Entry(version: "1.5", points: [
            String(localized: "Tap the Mac is now enhanced with additional compatibility on more MacBooks"),
            String(localized: "Quadruple and quintuple taps are now available in the binding editor"),
            String(localized: "Tap the Mac: Calibrate Taps is now in the Options of any tap row. Knock on the chassis and watch each strike to set the firmness threshold with a slider"),
            String(localized: "Your Mac is now an official input: every key on the keyboard and every click, scroll, and Force Touch on the mouse or trackpad can be mapped"),
            String(localized: "The Live Visualizer's Keyboard and Mouse & Trackpad templates are live: press a key or click and it lights on the diagram"),
            String(localized: "Four new presets for the Mac's own devices: Keyboard Deck, Trackpad & Mouse, Modifier Holds, and Double Click Deck, each with a home page showcase"),
            String(localized: "Screen regions are now their own input: draw an area of any display and it fires while the pointer is inside it"),
            String(localized: "The Live Visualizer has a Screen template showing the display, its regions, and the live pointer"),
            String(localized: "Zones and regions now belong to the preset they were drawn in"),
            String(localized: "The Live Visualizer builds its map from the connected controller, with proper PlayStation button shapes, a condensed layout, zoom, and a choice of background"),
            String(localized: "Every control in the Live Visualizer is clickable and opens its row in the editor"),
            String(localized: "The editor has a search field that finds any row by input, output, section, or note"),
            String(localized: "Rows sit under section headings, and Automatically insert available inputs adds a row for every control the device has"),
            String(localized: "The device menu lists everything the app can hear from: controllers, Bluetooth and USB devices, this Mac's keyboard and mouse, and MIDI sources"),
            String(localized: "A row's Options panel is laid out as boxes, with the input side on the left and the output side on the right"),
            String(localized: "The output menu now lists your Shortcuts, applications, presets, and every key by group"),
            String(localized: "Chords can hold up to three controls, chosen from the menu or scanned"),
            String(localized: "Accessories plugged into a PlayStation Access Controller or Xbox Adaptive Controller are picked up as inputs"),
            String(localized: "Bluetooth headset and hearing aid buttons can be mapped as media keys"),
            String(localized: "Gyro pointing follows the controller's tilt like a laser pointer, and the gyro zero learns itself"),
            String(localized: "Motion Calibration is one simple sheet with a 3D controller model and a Re-zero button you can assign"),
            String(localized: "Pointer motion from a stick, touchpad, or gyro is smooth, and the touchpad no longer lags while the Live Visualizer is open"),
            String(localized: "Touchpad Mouse works, with one-finger tap, two-finger tap, and double tap as inputs"),
            String(localized: "Rumble on a DualSense Edge is much stronger, its strength setting works, and vibration has a Duration slider"),
            String(localized: "New presets: One-Stick Driving, Access Controller, Cursor Regions, Hold & Double-Tap, Keyboard & Mouse Input, Shortcuts & Apps, and Touchpad Zones"),
            String(localized: "Every built-in preset now carries notes on every row"),
            String(localized: "The Smart Preset Maker can add touchpad-as-trackpad, gyro fine aim, and trigger rumble"),
            String(localized: "Every Feature Showcase opens its preset, with arrows to step through them"),
            String(localized: "The sidebar splits into My Presets and Built-in Presets, with colored folder outlines and Move to Group"),
            String(localized: "Help is rewritten: shorter, plainer, and current, with every guide's steps in the app"),
            String(localized: "First launch opens with a welcome and the ways to reach out"),
            String(localized: "Settings: choose the menu bar icon, a spoken feedback voice, Next and Previous Preset, and Reset Settings"),
            String(localized: "The activity log shows everything the app does, pops out into its own window, and can save a report"),
            String(localized: "The emergency stop releases held keys, silences the motors, and stops any haptic"),
            String(localized: "VoiceOver speaks the Live Visualizer in plain words, and Reduce Motion applies immediately"),
            String(localized: "The app naps when idle and reads nothing from a controller nobody is looking at"),
            String(localized: "Fixed a crash on the first launch of a fresh install or after an update"),
            String(localized: "Fixed the pointer walking off target with two displays of different heights"),
            String(localized: "Fixed lone modifier keys being invisible to apps, and modifiers left held after quick presses"),
            String(localized: "Fixed mouse buttons 3 and up hanging the app"),
            String(localized: "Fixed the Speed sliders, Confine cursor, Recenter, and Hide cursor doing nothing while a preset ran"),
            String(localized: "Fixed touchpad zones being lost or copied between presets"),
            String(localized: "Fixed a fixed-point click forgetting its point on relaunch"),
            String(localized: "Presets saved by a newer version still open in an older one, and an unreadable preset is named in the log"),
            String(localized: "Export Backup carries every setting, and the privacy policy says nothing is transmitted"),
        ]),
        Entry(version: "1.4", points: [
            String(localized: "Tap the Mac. Your MacBook has a motion sensor, and InputConfig can now feel you knock on the case. Double tap or triple tap the palm rest or the lid to fire any output. It is the first input that needs no hardware at all: no controller, no MIDI device, nothing plugged in"),
            String(localized: "Taps are told apart by counting: two taps close together are a double, three are a triple, and a pause starts a new count. Typing is ignored on purpose, so working at the keyboard never sets it off"),
            String(localized: "New built-in preset Tap the Mac under Feature Showcases: double tap for Mission Control, triple tap to start dictation"),
            String(localized: "Emergency stop: one action that only ever stops, never starts. It halts the engine, releases every held key, button, and note, and gives the pointer back"),
            String(localized: "The emergency stop works three ways: a system-wide keyboard shortcut, holding Home / PS / Guide on the controller for two seconds, and a button in the menu bar. Any control can also be bound to it directly"),
            String(localized: "The controller hold works no matter what the preset maps that button to, so a preset that has taken over the keyboard and mouse can always be escaped from the controller itself"),
            String(localized: "Start Dictation as a System Function output: a control now presses the dictation key itself, exactly as pressing F5 does, so it works with no extra setup"),
            String(localized: "New Accessibility group under System Function: Start Dictation, Speak Selection, Zoom On / Off, Zoom In, and Zoom Out, so the accessibility shortcuts no longer have to be built by hand out of key combinations"),
            String(localized: "Per-preset shortcuts: give any preset its own system-wide key that switches to it, and press it again to stop it"),
            String(localized: "Chords: a binding can now require a second button, so Triangle + D-pad up can run a macro while D-pad up alone keeps its normal job. Set it under Press Behavior with the new While holding menu"),
            String(localized: "Gyro ratcheting: the new Pause Motion While Held app action stops motion aim while a button is held, so you can re-aim the controller without dragging the cursor, the way you lift a mouse"),
            String(localized: "The fn / Globe key is now available in two places, because macOS treats them as two different things. fn / Globe (hold) is under Modifier Keys and adds the fn modifier to another key, which is how shortcuts like Globe + E and Globe + D work. Globe Key (Emoji) is under Special Keys and presses the Globe key on its own, firing whatever you have set it to do"),
            String(localized: "Keyboard Brightness Up and Down added to the Display group"),
            String(localized: "Fixed: presets that use only the trackpad, a cursor region, or a Mac tap did nothing unless a game controller happened to be connected. They now work on their own, which is the whole point of them"),
            String(localized: "Presets can be reordered by dragging, and dragged from one folder into another. Drop a preset onto another to place it there. The order you set now sticks, instead of rearranging itself whenever a preset was edited"),
            String(localized: "Fixed a crash when dragging presets or folders in the sidebar"),
            String(localized: "The scan button now detects modifier keys pressed on their own, including Shift, Control, Option, Command and the fn / Globe key, plus the right Command key and F16 to F19. None of these could be scanned before"),
            String(localized: "The trigger deadzone bar is see-through, so the red inner-deadzone band stays visible while you pull the trigger"),
            String(localized: "InputConfig no longer opens a second copy of itself. Two copies fought over the keyboard and mouse, and only one could use the emergency stop"),
            String(localized: "The app now says so when another app has taken the emergency stop shortcut, instead of failing silently"),
            String(localized: "Editing a preset while it is running now takes effect straight away, instead of waiting for a restart"),
            String(localized: "Duplicating a binding or a slot, and converting a preset between controllers, now keep every setting. Chords, macros, deadzone and the rest used to be dropped"),
            String(localized: "Bindings switched to Axis or Hat by hand now pick a direction, so they fire the way the menu says"),
            String(localized: "Dragging with a controller works: holding a mapped click while moving the stick now sends real drag events, so window moves, text selection, sliders, and drag and drop all work"),
            String(localized: "Cursor motion from a stick no longer asks the system where the cursor is on every frame. This was the cause of high CPU with Variable Sensitivity on"),
            String(localized: "Slow scrolling from a stick is smooth instead of dead or jittery; the fractional part is carried between frames the way cursor motion already was"),
            String(localized: "A stick resting at the edge of its deadzone no longer chatters on and off every frame"),
            String(localized: "The binding editor scrolls and expands smoothly. Moving the pointer across the list no longer makes every row redraw, and row measurements no longer feed back into the layout"),
            String(localized: "Bindings can be reordered by dragging the handle on the left of each row. The row lifts and follows the pointer, the list opens a gap where it will land, and a row with its Options open folds them away while you drag it"),
            String(localized: "A controller reconnecting over Bluetooth no longer shows up twice in the list"),
            String(localized: "A Cancel button on the scan overlay, so a scan can be canceled without a keyboard"),
            String(localized: "The help guides have a search field, plus new guides for chords, ratcheting, and tapping the Mac"),
            String(localized: "New built-in preset Anki in Desktop & Productivity: the face buttons rate flashcards, the bumpers undo and replay audio, stick clicks mark and bury, and the D-pad scrolls the card. Every row is labeled with its Anki action, and Anki is in the Smart Preset Maker's app list too"),
            String(localized: "Fixed: the release notes you are reading now did not appear for people who already had the app installed, so earlier updates arrived silently"),
        ]),
        Entry(version: "1.3", points: [
            String(localized: "Knob modes for MIDI dials: Dial mode treats the center of the knob as zero, so scrolling and mouse motion speed up the further you turn, with a deadzone to stop at center"),
            String(localized: "Turn mode fires a nudge for every few steps of rotation, clockwise or counterclockwise, built for volume, brightness, and stepped scrolling"),
            String(localized: "Both modes work with the sensitivity curves, deadzone settings, and variable speed the analog sticks already use"),
            String(localized: "System volume as a fader: a new output that makes the Mac's volume follow a knob, the pitch wheel, aftertouch, or a controller trigger 1-to-1"),
            String(localized: "Turn Step setting per binding: Fine, Normal, Coarse, or Chunky nudge sensitivity for Turn mode"),
            String(localized: "The volume fader only takes over once you actually move the control, so activating a preset never jumps the volume"),
            String(localized: "New built-in preset MIDI: Knob Deck and a new welcome-screen demo showing MIDI devices driving the Mac"),
            String(localized: "System Function outputs: volume, mute, media keys, brightness, Mission Control, Launchpad, Spotlight, lock screen, screenshot, Siri Shortcuts, and opening any app or URL"),
            String(localized: "New built-in preset MIDI: Media Deck, with pads and knobs running media keys, volume steps, and brightness"),
            String(localized: "A What's New popup after each update, so new features are never silently installed"),
            String(localized: "The YapToText shoutout now lives at the bottom of the welcome screen with a one-click App Store link"),
            String(localized: "An About button on the welcome screen opens the redesigned About page: the story behind the app, the changelog, source code, and support"),
            String(localized: "An Accessibility area in Settings: app-wide text size, bold text, reduced transparency, and reduced motion"),
            String(localized: "MIDI is now a full Live Visualizer template: a seven-octave velocity-shaded keyboard, named knob dials, pitch bend and aftertouch meters, a channel strip, and a live event log, switchable like any layout and automatic for MIDI presets"),
            String(localized: "Five new welcome-screen cards: Siri Shortcuts, Keyboard & Mouse as Input, Hold & Double-Tap, Per-App Auto-Switch, and Cursor Regions, ordered by importance"),
            String(localized: "The version number now shows in the menu bar popover"),
        ]),

        Entry(version: "1.2.1", points: [
            String(localized: "Fixes MIDI devices not appearing as an option when creating a binding"),
            String(localized: "MIDI now works with no game controller connected, so a MIDI keyboard or pad controller can drive your Mac on its own"),
            String(localized: "Connected MIDI devices are listed by name when you pick an input, so you can confirm yours was found"),
            String(localized: "Input groups are now called Input Device rather than Joystick, since a group can hold MIDI, keyboard, and mouse bindings too"),
            String(localized: "A group no longer warns about a missing controller when nothing in it needs one"),
            String(localized: "The scan panel now tells you that you can play a note or twist a knob to map it"),
        ]),

        Entry(version: "1.2", points: [
            String(localized: "MIDI devices can now be used as an input: bind notes, pads, knobs, the pitch wheel, the sustain pedal, and aftertouch to keys, clicks, macros, or anything else"),
            String(localized: "DualSense Edge extra buttons: the back paddles, both FN buttons, and mute are now bindable like any other input, over Bluetooth and USB"),
            String(localized: "Light bar colors now work over Bluetooth: preset colors, the RGB cycle, and brightness all reach the controller wirelessly"),
            String(localized: "A new DualSense Edge help guide covers binding the extra buttons"),
            String(localized: "More reliable controller data reading behind the scenes, with an automatic fallback when a Bluetooth session goes quiet"),
        ]),
        Entry(version: "1.1.1", points: [
            String(localized: "Fixes a crash that prevented InputConfig from launching on macOS 14 Sonoma"),
        ]),
        Entry(version: "1.1", points: [
            String(localized: "431 built-in presets, over 300 of them new: games, creative and productivity apps, and accessibility workflows including VoiceOver Navigation, Numeric Keypad, Menu Bar and Dock, Emulator, and Comic Reader"),
            String(localized: "Much broader controller compatibility: DualShock 3, Logitech F-series in D mode, fight sticks, multi-mode pads, and wheels, with correct d-pad handling on far more controllers"),
            String(localized: "Keyboard shortcut outputs with modifiers (Cmd+C and friends) now fire as real combos"),
            String(localized: "Fixed stuck mouse buttons after sleep, stuck MIDI controllers and pitch bend after stopping a preset, and edits to a running preset not applying until reactivation"),
            String(localized: "Crash recovery now fully restores your active preset, including restarting the mapping engine"),
            String(localized: "Macros: Toggle plus Macro works as documented, the editor shows macro state accurately, and duplicating a binding keeps every setting"),
            String(localized: "VoiceOver: the input scan overlay announces itself and speaks what it detected, and the binding editor controls are labeled"),
            String(localized: "Live Visualizer: the zoomed controller map stays cleanly inside its panel"),
            String(localized: "Faster and lighter: large reductions in per-frame work across the input path and the interface"),
        ]),
        Entry(version: "1.0", points: [
            String(localized: "Initial release: map any controller, keyboard, or mouse to keyboard, mouse, MIDI, and more, anywhere on macOS"),
            String(localized: "Preset system with groups, notes, per-preset light bar colors, and app auto-activation"),
            String(localized: "Scan to bind: press any control and it maps instantly"),
            String(localized: "Live Visualizer with customizable widget layout"),
            String(localized: "Turbo, macros, hold and double-tap actions, haptics, and spoken feedback per binding"),
            String(localized: "Touchpad calibration and regions, gyroscope aim, deadzone tuning, one-stick driving"),
            String(localized: "MIDI notes, CC, and pitch bend outputs through a built-in virtual MIDI port"),
        ]),

        // Everything below shipped under the app's original name,
        // JoystickConfig, before the rename to InputConfig.
        Entry(version: String(localized: "1.2 (as JoystickConfig)"), points: [
            String(localized: "Support for controllers beyond Apple's framework: the app now reads raw HID gamepads directly, with a descriptor parser and a controller profile database"),
            String(localized: "Your Mac's own keyboard and mouse can be used as input sources"),
            String(localized: "Cursor regions and stick regions: fire bindings when the pointer or a stick enters a zone you draw"),
            String(localized: "Crash recovery restores your active preset after an unexpected quit"),
            String(localized: "Menu bar icon with quick preset switching"),
            String(localized: "Freeze watchdog and cursor guard for a safer always-on experience"),
        ]),
        Entry(version: String(localized: "1.1 (as JoystickConfig)"), points: [
            String(localized: "MIDI output: send notes, CC, and pitch bend to any music app through a built-in virtual port"),
            String(localized: "Steam Controller support"),
            String(localized: "Controller touchpad as a mouse, with calibration"),
            String(localized: "Deadzone calibration with a live plot"),
            String(localized: "Motion calibration for gyroscope presets"),
            String(localized: "Usage statistics, a test bench for trying bindings, and Launch at Login"),
        ]),
        Entry(version: String(localized: "1.0 (as JoystickConfig)"), points: [
            String(localized: "The original release: map a game controller to keyboard and mouse anywhere on macOS"),
            String(localized: "Presets, the mapping engine, and scan to bind"),
            String(localized: "DualSense light bar control and haptic feedback"),
        ]),
    ]
}


// MARK: - What's New popup

/// Shown once after every app update: the changelog entry for the version
/// the user just landed on, so new features are never silently installed.
/// ContentView drives presentation by comparing the last-seen version in
/// UserDefaults against the bundle's current version.
/// Every version's changes, newest first, in a scrolling list.
struct FullChangelogList: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("Changelog").font(.headline).accessibilityAddTraits(.isHeader)
                ForEach(Changelog.entries) { entry in
                    VStack(alignment: .leading, spacing: 5) {
                        Text(entry.version).font(.subheadline.weight(.semibold)).accessibilityAddTraits(.isHeader)
                        ForEach(entry.points, id: \.self) { point in
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text("\u{2022}").foregroundStyle(.secondary).accessibilityHidden(true)
                                Text(point).font(.callout)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
            }
            .padding(16)
            .frame(width: 400, alignment: .leading)
        }
        // Keys scroll it, with nothing focusable inside.
        .focusable()
        .frame(maxHeight: 480)
    }
}

struct WhatsNewView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var showFullChangelog = false

    /// The version the user last saw notes for. Everything released after it
    /// is included, so upgrading across two releases does not skip one.
    var since: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            featuresPage

            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .buttonStyle(.solid)
                    .keyboardShortcut(.defaultAction)
                    .closesOnEscape { dismiss() }
            }
        }
        .padding(22)
        .frame(width: 480)
    }

    private var featuresPage: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                if let appIcon = NSApp.applicationIconImage {
                    Image(nsImage: appIcon)
                        .resizable()
                        .frame(width: 44, height: 44)
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text("Welcome to version \(Changelog.currentVersion)")
                        .font(.title2.weight(.bold))
                        .accessibilityAddTraits(.isHeader)
                    Text("Here's what's new since your last update.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            VStack(alignment: .leading, spacing: 6) {
                // Scrolls at large Text Size, where the notes ran past the
                // bottom of the screen and took Done with them.
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(points, id: \.self) { point in
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text("\u{2022}").foregroundStyle(.secondary).accessibilityHidden(true)
                                Text(point).font(.caption)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .focusable()
                .frame(maxHeight: 360)
                .fixedSize(horizontal: false, vertical: true)
                // A link to the whole list, opened right here: Settings
                // cannot open over this sheet, so pointing at its path sent
                // people looking for it.
                Button("See the full changelog") { showFullChangelog = true }
                    .buttonStyle(.link)
                    .font(.caption)
                    .accessibilityHint("Shows every change in every version")
                    .popover(isPresented: $showFullChangelog, arrowEdge: .bottom) {
                        FullChangelogList()
                    }
            }
            .padding(12)
            .innerWell(radius: Metrics.sectionRadius)
        }
    }

    /// Every point released since the version the user last saw, newest
    /// release first. Falls back to the newest release on its own.
    private var points: [String] {
        guard let since,
              let index = Changelog.entries.firstIndex(where: { $0.version == since }),
              index > 0
        else { return Changelog.entries.first?.points ?? [] }
        return Changelog.entries[0..<index].flatMap(\.points)
    }
}


// MARK: - Emergency stop

/// The Emergency stop controls: the keyboard shortcut switch and recorder,
/// the controller hold with its button, hold time, and Start options, and
/// every refusal and warning they show. Settings shows it in General, and
/// the preset header's Emergency Stop button shows it in a popover, so the
/// two can never drift apart. The body is a flat list of rows for the
/// caller's own VStack to space.
struct EmergencyStopSettingsContent: View {
    @EnvironmentObject var presetStore: PresetStore

    /// Bumped when the chord changes so the chord field and the warning
    /// lines re-evaluate. Owned by the caller, since Settings bumps it
    /// after a reset or a restore too.
    @SwiftUI.Binding var specRevision: Int
    /// Why the last recorded chord was refused. Owned by the caller so the
    /// line outlives a switch of Settings tabs, as it always has.
    @SwiftUI.Binding var chordRefusal: String?

    /// Emergency stop. Defaults to on: a kill switch you have to switch on
    /// first is not a kill switch.
    @AppStorage(EmergencyStopService.enabledKey) private var panicHotkeyEnabled = true
    @AppStorage(EmergencyStopService.controllerKey) private var panicControllerEnabled = true
    @AppStorage(EmergencyStopService.controllerBtnKey) private var panicControllerButton =
        EmergencyStopService.defaultControllerButton
    @AppStorage(EmergencyStopService.holdSecondsKey) private var panicHoldSeconds =
        EmergencyStopService.defaultHoldSeconds
    @AppStorage(EmergencyStopService.withStartKey) private var panicWithStart = true
    /// Sets the refusal line and reads it out, so VoiceOver hears why a
    /// chord was not kept.
    private var panicChordRefusal: String? {
        get { chordRefusal }
        nonmutating set {
            chordRefusal = newValue
            if let newValue { AccessibilityNotification.Announcement(HotKeySpec.speakingChords(in: newValue)).post() }
        }
    }

    /// Why the keyboard stop is not live, naming a preset that holds its
    /// chord rather than blaming another app.
    /// What the hold does, built from the settings: socket 7 only stops
    /// while the button is still the default, and the two-button default
    /// gets a pointer to a single button.
    private var controllerHoldCaption: String {
        // The one-second warning needs a hold longer than a second.
        var parts = [panicHoldSeconds > 1
            ? String(localized: "Works in every preset. A normal press still does what the preset says. A second in, you feel a buzz, hear a sound and see a note. Once it stops, the same hold starts the preset again.")
            : String(localized: "Works in every preset. A normal press still does what the preset says. A one second hold stops at once, with no warning first. Once it stops, the same hold starts the preset again.")]
        if panicControllerButton == EmergencyStopService.defaultControllerButton {
            parts.append(String(localized: "On an Access Controller, hold socket 7 (Options). On a single Joy-Con, hold Minus or Plus. On a controller with no Back button, such as a GameCube controller, hold Start."))
            if panicWithStart { parts.append(String(localized: "If pressing two buttons at once is hard, pick one button below.")) }
        }
        return parts.joined(separator: " ")
    }

    private var unregisteredStopText: String? {
        let stop = EmergencyStopService.shared
        guard panicHotkeyEnabled, !stop.isRegistered else { return nil }
        if let owner = presetStore.presets.first(where: { $0.activateHotKey == stop.spec }) {
            return String(localized: "\u{201C}\(owner.shownName)\u{201D} uses \(stop.spec.displayString), so this shortcut does nothing. Choose another chord, or change that preset's.")
        }
        return String(localized: "Another app holds \(stop.spec.displayString), so this shortcut does nothing. Choose another chord.")
    }

    private var panicButtonChoice: some View {
        HStack(spacing: 10) {
            Text("Button")
                .foregroundStyle(.secondary)
                .fixedSize()
            Picker("Emergency stop button", selection: $panicControllerButton) {
                ForEach(BindingRowView.standardButtonLabels, id: \.index) { entry in
                    Text(entry.label).tag(entry.index)
                }
            }
            .labelsHidden()
            .voiceNames("Button", "Emergency stop button")
            .frame(width: 230)
        }
    }

    private var panicHoldChoice: some View {
        HStack(spacing: 10) {
            Text("held for")
                .foregroundStyle(.secondary)
                .fixedSize()
            Picker("Emergency stop hold time", selection: $panicHoldSeconds) {
                Text("1 second").tag(1.0)
                Text("1.5 seconds").tag(1.5)
                Text("2 seconds").tag(2.0)
                Text("3 seconds").tag(3.0)
                Text("4 seconds").tag(4.0)
                Text("5 seconds").tag(5.0)
            }
            .labelsHidden()
            .voiceNames("Held for", "Emergency stop hold time")
            .fixedSize()
        }
    }

    var body: some View {
        Text("Turns the active preset off and releases every key, mouse button, and note it was holding.")
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

        Toggle("Keyboard shortcut", isOn: $panicHotkeyEnabled)
            .onChange(of: panicHotkeyEnabled) { _, on in
                let chord = EmergencyStopService.shared.spec
                if on, let owner = presetStore.presets.first(where: { $0.activateHotKey == chord }) {
                    panicChordRefusal = String(localized: "\(chord.displayString) already activates \u{201C}\(owner.shownName)\u{201D}. Choose another chord.")
                    panicHotkeyEnabled = false
                    return
                }
                if on, GlobalHotKeyService.shared.isEnabled, chord == GlobalHotKeyService.spec {
                    panicChordRefusal = String(localized: "\(chord.displayString) already turns the last preset on and off. Choose another chord.")
                    panicHotkeyEnabled = false
                    return
                }
                EmergencyStopService.shared.setEnabled(on)
                if on && !EmergencyStopService.shared.isRegistered {
                    // The chord field stays usable while the switch is
                    // off, so a new chord can be tried.
                    panicChordRefusal = String(localized: "Another app already uses \(chord.displayString). Choose another chord.")
                    panicHotkeyEnabled = false
                } else if on {
                    panicChordRefusal = nil
                }
            }
        HStack(spacing: 10) {
            Text("Shortcut")
                .foregroundStyle(.secondary)
            HotKeyRecorderField(spec: EmergencyStopService.shared.spec, label: "Emergency stop shortcut") { newSpec in
                // InputConfig's own shortcuts are refused here: registering
                // one twice fails, which turned the keyboard stop off and
                // blamed another app.
                if GlobalHotKeyService.shared.isEnabled, newSpec == GlobalHotKeyService.spec {
                    panicChordRefusal = String(localized: "\(newSpec.displayString) already turns the last preset on and off. Choose another chord.")
                    specRevision &+= 1
                    return
                }
                if let owner = presetStore.presets.first(where: { $0.activateHotKey == newSpec }) {
                    panicChordRefusal = String(localized: "\(newSpec.displayString) already activates \u{201C}\(owner.shownName)\u{201D}. Choose another chord.")
                    specRevision &+= 1
                    return
                }
                panicChordRefusal = nil
                // A recorded chord also turns the switch on. One another
                // app holds is not kept: the chord and switch that were
                // there come back, and the field stays usable for another
                // try.
                if !EmergencyStopService.shared.trySpec(newSpec) {
                    panicChordRefusal = String(localized: "Another app already uses \(newSpec.displayString). Choose another chord.")
                } else {
                    // The field is rebuilt below, so say what was saved.
                    AccessibilityNotification.Announcement(String(localized: "Emergency stop shortcut set to \(newSpec.spokenString)")).post()
                    // A preset chord the old stop chord had kept from
                    // registering is free now; the library sink only
                    // re-registers when a preset's chord changes.
                    PresetHotKeyService.shared.sync(with: presetStore.presets)
                }
                panicHotkeyEnabled = EmergencyStopService.shared.isEnabled
                specRevision &+= 1
            }
            // Refreshed in place, not rebuilt, so keyboard and VoiceOver
            // focus stay on the field.
            .refreshedBy(specRevision)
            Spacer()
        }
        if EmergencyStopService.shared.spec.stealsATypingKey {
            Label("This key will no longer type anywhere on the Mac. A function key avoids that.",
                  systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
        if let refusal = panicChordRefusal ?? unregisteredStopText {
            Text(refusal)
                .accessibilityLabel(HotKeySpec.speakingChords(in: refusal))
                .font(.caption)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
        Text("Use at least one modifier, such as Control Option Command period, or a modifier with an unused key like F13.")
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .id(specRevision)
        if NSWorkspace.shared.isVoiceOverEnabled {
            Text(HotKeyRecorderField.voiceOverPassThrough)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }

        Divider()

        Toggle("Hold a button on the controller", isOn: $panicControllerEnabled)
        Text(controllerHoldCaption)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        // One line when it fits; in a long language (and in the narrow
        // emergency stop popover) the hold time moves to a line of its own
        // rather than squeezing the labels into broken words.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) { panicButtonChoice; panicHoldChoice; Spacer(minLength: 0) }
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) { panicButtonChoice; Spacer(minLength: 0) }
                HStack(spacing: 10) { panicHoldChoice; Spacer(minLength: 0) }
            }
        }
        .disabled(!panicControllerEnabled)
        if panicControllerButton == EmergencyStopService.defaultControllerButton {
            Toggle("With Start (Menu / Options / Plus) held too", isOn: $panicWithStart)
                .disabled(!panicControllerEnabled)
                .help("Back alone is used by Easy Browse and the game presets; a slow press of it should not stop them.")
        }

        Text("Any control can also be bound to Emergency Stop in the editor.")
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - Shortcut recorder

/// Click, then press the chord you want. Records the next key press that
/// carries at least one modifier, so a bare letter cannot be captured as a
/// system-wide shortcut by accident.
struct HotKeyRecorderField: View {
    let spec: HotKeySpec
    /// What the shortcut does, read by VoiceOver before the chord.
    var label: LocalizedStringKey = "Shortcut"
    /// The word shown beside the field ("Shortcut", "Key").
    var voiceName: LocalizedStringKey = "Shortcut"
    /// Bumped by the owner after a record, so a refused chord shows the one
    /// still in force.
    var revision = 0

    func refreshedBy(_ revision: Int) -> HotKeyRecorderField {
        var copy = self
        copy.revision = revision
        return copy
    }
    let onRecord: (HotKeySpec) -> Void

    @State private var recording = false
    /// Set when the user pressed a key with no modifiers, which macOS will
    /// not register as a global shortcut.
    @State private var needsModifier = false
    @State private var monitor: Any?
    @State private var current: HotKeySpec

    init(spec: HotKeySpec, label: LocalizedStringKey = "Shortcut", voiceName: LocalizedStringKey = "Shortcut",
         onRecord: @escaping (HotKeySpec) -> Void) {
        self.spec = spec
        self.label = label
        self.voiceName = voiceName
        self.onRecord = onRecord
        _current = State(initialValue: spec)
    }

    var body: some View {
        Button {
            recording ? stop() : start()
        } label: {
            Text(recording ? (hint ?? String(localized: "Press a key…")) : current.displayString)
                .font(.body.monospaced())
                .frame(minWidth: 130)
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 6)
                    .fill(recording ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.12)))
                .overlay(RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(recording ? Color.accentColor : Color.clear, lineWidth: 1))
                .contentShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityValue(recording ? (hint.map(HotKeySpec.speakingChords) ?? String(localized: "Recording, press a shortcut")) : current.spokenString)
        // Voice Control: the word shown beside the field, then its full name.
        .accessibilityInputLabels([Text(voiceName), Text(label)])
        .help("Click, then press the shortcut you want. It needs Command or Control, or Option with a function, arrow, or navigation key: macOS will not hand an app a single key, Shift or Option with a letter would stop that character typing anywhere, and Command Q, W, C, V and the like are macOS's own.")
        .onDisappear { stop() }
        // Recording lets every InputConfig chord go, the emergency stop's
        // included, so it ends when the app or window is left.
        .onChange(of: spec) { _, new in current = new }
        .onChange(of: revision) { _, _ in current = spec }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in stop() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in stop() }
        .onChange(of: hint) { _, new in
            if let new { AccessibilityNotification.Announcement(HotKeySpec.speakingChords(in: new)).post() }
        }
    }

    /// VoiceOver keeps Control Option chords, so the recorder never hears
    /// them unless they are passed through.
    static var voiceOverPassThrough: String {
        String(localized: "With VoiceOver on, press Control Option Tab first to pass a Control Option chord through, or use a chord without Control and Option together.")
    }

    /// What the field asks for when a press could not be taken.
    private var hint: String? {
        guard needsModifier else { return nil }
        // A system chord has no safe addition: Command Space plus Control
        // is Emoji & Symbols.
        if systemChord { return String(localized: "macOS uses that shortcut. Choose another.") }
        return macOSChord ? String(localized: "macOS uses that: add \u{2303} or \u{2325}") : String(localized: "Add \u{2318} or \u{2303}")
    }
    @State private var macOSChord = false
    @State private var systemChord = false

    /// Command (or Command Shift) with a key macOS and every app use, or
    /// one of macOS's own default shortcuts (Spotlight, screenshots, Force
    /// Quit, the lock screen, Mission Control, Show Desktop, Siri).
    private static func isMacOSShortcut(_ s: HotKeySpec) -> Bool {
        if isSystemHotKey(s) { return true }
        guard s.modifiers == UInt32(cmdKey) || s.modifiers == UInt32(cmdKey | shiftKey) else { return false }
        // Tab and Space by position; letters and the comma by the character
        // the key types, as menus match them (Command M sits on another key
        // on AZERTY, and the US Z position types Y on QWERTZ).
        if [kVK_Tab, kVK_Space].contains(Int(s.keyCode)) { return true }
        let typed = SystemActionService.character(forVirtualKey: Int(s.keyCode))?.lowercased()
        guard let typed else {
            return [kVK_ANSI_Q, kVK_ANSI_W, kVK_ANSI_H, kVK_ANSI_M, kVK_ANSI_C, kVK_ANSI_V,
                    kVK_ANSI_X, kVK_ANSI_Z, kVK_ANSI_A, kVK_ANSI_S, kVK_ANSI_Comma].contains(Int(s.keyCode))
        }
        return ["q", "w", "h", "m", "c", "v", "x", "z", "a", "s", ","].contains(typed)
    }

    /// The chords macOS registers for itself out of the box. Taking one
    /// would look set and never fire, or would stop the system feature.
    private static func isSystemHotKey(_ s: HotKeySpec) -> Bool {
        let cmd = UInt32(cmdKey), ctrl = UInt32(controlKey), opt = UInt32(optionKey), shift = UInt32(shiftKey)
        let key = Int(s.keyCode), mods = s.modifiers
        switch key {
        case kVK_Space:
            // Spotlight, the input source switch, Siri, Emoji & Symbols.
            return [cmd, cmd | opt, ctrl, ctrl | opt, opt, ctrl | cmd].contains(mods)
        case kVK_Escape:
            // Force Quit.
            return mods == cmd | opt
        case kVK_UpArrow, kVK_DownArrow, kVK_LeftArrow, kVK_RightArrow:
            // Mission Control, application windows, the spaces either side.
            return mods == ctrl || mods == ctrl | shift
        case kVK_F11:
            // Show Desktop, with the modifier variants macOS keeps for it.
            return [0, shift, ctrl, opt, cmd].contains(mods)
        default:
            break
        }
        // Lock screen, by the character as Command Q is matched above.
        let typed = SystemActionService.character(forVirtualKey: key)?.lowercased()
        if mods == ctrl | cmd, typed == "q" || (typed == nil && key == kVK_ANSI_Q) { return true }
        // Screenshots: Command Shift 3, 4 and 5, by position and by the
        // digit the key types.
        // With Control they go to the clipboard, and macOS still takes them.
        if mods == cmd | shift || mods == cmd | shift | ctrl {
            if [kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5].contains(key) { return true }
            if let typed, ["3", "4", "5"].contains(typed) { return true }
        }
        return false
    }

    private func start() {
        recording = true
        needsModifier = false
        macOSChord = false
        systemChord = false
        // Said, since a button's changed value is not reliably re-read.
        AccessibilityNotification.Announcement(String(localized: "Recording. Press the shortcut, or Escape to cancel.")
            + (NSWorkspace.shared.isVoiceOverEnabled ? " " + Self.voiceOverPassThrough : "")).post()
        HotKeyCenter.shared.suspendAll()
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { event in
            var mods: UInt32 = 0
            if event.modifierFlags.contains(.control) { mods |= UInt32(controlKey) }
            if event.modifierFlags.contains(.option)  { mods |= UInt32(optionKey) }
            if event.modifierFlags.contains(.shift)   { mods |= UInt32(shiftKey) }
            if event.modifierFlags.contains(.command) { mods |= UInt32(cmdKey) }
            if event.keyCode == UInt16(kVK_Escape) && mods == 0 {
                AccessibilityNotification.Announcement(String(localized: "Recording canceled")).post()
                stop()
                return nil
            }
            // At least one modifier is required. Measured on macOS 26:
            // RegisterEventHotKey never fires for a modifier-less chord, for
            // a plain key and a function key alike, so accepting one here
            // produced a shortcut that looked set and silently did nothing.
            // Keep listening instead of recording a dead chord.
            guard mods != 0 else {
                needsModifier = true; macOSChord = false; systemChord = false
                return nil
            }
            let recorded = HotKeySpec(keyCode: UInt32(event.keyCode), modifiers: mods)
            // Shift or Option with a typing key would take that character
            // from every app (Shift slash is "?"), so it needs one more
            // modifier.
            guard !recorded.stealsATypingKey else {
                needsModifier = true; macOSChord = false; systemChord = false
                return nil
            }
            // Command Q, W, C, V and the like, pressed out of habit, would
            // stop working in every app.
            guard !Self.isMacOSShortcut(recorded) else {
                needsModifier = true; macOSChord = true; systemChord = Self.isSystemHotKey(recorded)
                return nil
            }
            // Stopped first, so InputConfig's own chords are back before
            // the new one registers next to them.
            stop()
            current = recorded
            onRecord(recorded)
            return nil
        }
    }

    private func stop() {
        let wasRecording = recording
        recording = false
        if let m = monitor { NSEvent.removeMonitor(m); monitor = nil }
        guard wasRecording else { return }
        // The emergency stop comes back first; if it could not, its state
        // is worked out again so Settings and the menu bar stay truthful.
        let stop = EmergencyStopService.shared
        let lost = HotKeyCenter.shared.resumeAll(first: stop.tokens)
        if !lost.isDisjoint(with: stop.tokens) { stop.refreshRegistration() }
    }
}


/// A row of the menu bar glyphs to choose from; the chosen one wears a ring.
/// Accent color swatches, like System Settings' own row: Automatic first (the
/// multicolor wheel, which leaves macOS in charge), then the colors. The
/// choice takes effect at once in every window through appAccessibility().
struct AccentColorPicker: View {
    @AppStorage private var choiceRaw: String
    @AppStorage private var customHex: String
    /// Called after a pick, for a choice something outside SwiftUI draws
    /// (the menu bar icon).
    var onChange: () -> Void = {}

    /// The app accent by default; the menu bar's running color passes its
    /// own keys (Automatic there means the app accent).
    init(choiceKey: String = AppAccent.storageKey, customKey: String = AppAccent.customKey, onChange: @escaping () -> Void = {}) {
        _choiceRaw = AppStorage(wrappedValue: AppAccent.automatic.rawValue, choiceKey)
        _customHex = AppStorage(wrappedValue: "", customKey)
        self.onChange = onChange
    }

    private var choice: AppAccent { AppAccent(rawValue: choiceRaw) ?? .automatic }

    /// The color well's value. Picking a color stores it and selects Custom.
    private var customColor: Binding<Color> {
        Binding(
            get: { AppAccent.color(hex: customHex) ?? Color(red: 0.255, green: 0.616, blue: 0.812) },
            set: { newValue in
                if let hex = AppAccent.hex(of: newValue) { customHex = hex }
                choiceRaw = AppAccent.custom.rawValue
                onChange()
            })
    }

    var body: some View {
        HStack(spacing: 10) {
            ForEach(AppAccent.swatches) { option in
                Button {
                    choiceRaw = option.rawValue
                    onChange()
                } label: {
                    swatch(option)
                        .frame(width: 20, height: 20)
                        .padding(3)
                        .overlay(
                            Circle().strokeBorder(choice == option ? Color.primary.opacity(0.55) : Color.clear,
                                                  lineWidth: 2)
                        )
                }
                .buttonStyle(.plain)
                .help(option.label)
                .accessibilityLabel("\(option.label) accent color")
                .accessibilityAddTraits(choice == option ? .isSelected : [])
            }
            // Custom: the macOS color well. Clicking it opens the Colors
            // panel; any color picked there becomes the accent.
            ColorPicker("Custom", selection: customColor, supportsOpacity: false)
                .labelsHidden()
                .padding(3)
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(choice == .custom ? Color.primary.opacity(0.55) : Color.clear, lineWidth: 2)
                )
                .help("Custom")
                .accessibilityLabel("Custom accent color")
                .accessibilityAddTraits(choice == .custom ? .isSelected : [])
            Text(choice.label)
                .foregroundStyle(.secondary)
                .padding(.leading, 4)
        }
    }

    @ViewBuilder
    private func swatch(_ option: AppAccent) -> some View {
        if let color = option.color {
            Circle().fill(color)
        } else {
            Circle().fill(AngularGradient(colors: [.red, .orange, .yellow, .green, .blue, .purple, .pink, .red],
                                          center: .center))
        }
    }
}

struct MenuBarIconPicker: View {
    @AppStorage(MenuBarIconChoice.storageKey) private var choiceRaw: String = MenuBarIconChoice.controller.rawValue

    private var choice: MenuBarIconChoice { MenuBarIconChoice(rawValue: choiceRaw) ?? .controller }

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 44), spacing: 8)], spacing: 8) {
            ForEach(MenuBarIconChoice.allCases) { option in
                Button {
                    choiceRaw = option.rawValue
                    MenuBarController.shared.refreshMenuBarImage()
                } label: {
                    Group {
                        if option == .controller, let glyph = NSImage(named: "ControllerGlyph") {
                            Image(nsImage: glyph)
                                .renderingMode(.template)
                                .resizable()
                                .scaledToFit()
                                .frame(width: 22, height: 15)
                        } else {
                            Image(systemName: option.symbol)
                                .font(.system(size: 16, weight: .medium))
                        }
                    }
                    .foregroundStyle(.primary)
                    .frame(width: 44, height: 36)
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(choice == option ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.08))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(choice == option ? Color.accentColor : Color.clear, lineWidth: 1.5)
                    )
                }
                .buttonStyle(.plain)
                .help(option.label)
                .accessibilityLabel("\(option.label) menu bar icon")
                .accessibilityAddTraits(choice == option ? .isSelected : [])
            }
        }
    }
}

/// The About tab's two side by side boxes: the same padding, height and
/// card look as aboutCard.
private struct AboutBox: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 64, maxHeight: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color.secondary.opacity(0.06))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(Color.secondary.opacity(0.12), lineWidth: 0.5)
            )
    }
}

#if DEBUG
/// Marketing capture only: App Store screenshots may not call the app
/// "free", so the About page swaps those lines while the
/// `inputconfig.debug.nofree` toggle is on. Release builds always show
/// the normal copy.
@MainActor private func storeSafe(_ normal: String, _ storeCopy: String) -> String {
    DebugMarketing.shared.noFree ? storeCopy : normal
}
#else
@MainActor private func storeSafe(_ normal: String, _ storeCopy: String) -> String { normal }
#endif

#if DEBUG
/// Marketing capture only: App Store screenshots stay about the app itself,
/// so the About page's career row is left out while the same toggle is on.
@MainActor private func storeShowsCareerRow() -> Bool { !DebugMarketing.shared.noFree }
#else
@MainActor private func storeShowsCareerRow() -> Bool { true }
#endif

/// Settings, General, Language: the system's language or one picked for
/// InputConfig, applied by restarting the app.
private struct LanguagePicker: View {
    @State private var choice: String = AppLanguage.chosen ?? ""
    @State private var showRestart = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Language", selection: $choice) {
                Text("Same as the system").tag("")
                Divider()
                ForEach(AppLanguage.codes, id: \.self) { code in
                    Text(verbatim: AppLanguage.nativeName(code)).tag(code)
                }
            }
            .labelsHidden()
            .fixedSize()
            .onChange(of: choice) { _, new in
                AppLanguage.choose(new.isEmpty ? nil : new)
                showRestart = AppLanguage.nextLaunch != AppLanguage.current
                if showRestart {
                    AccessibilityNotification.Announcement(String(localized: "InputConfig changes language when it starts again.")).post()
                }
            }
            // A choice made earlier and not yet applied keeps its Restart Now.
            .onAppear { showRestart = AppLanguage.nextLaunch != AppLanguage.current }
            if showRestart {
                HStack(spacing: 8) {
                    Text("InputConfig changes language when it starts again.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button("Restart Now") { AppLanguage.relaunch() }
                        .buttonStyle(.solidCompact)
                }
            }
            Text("Same as the system follows System Settings, General, Language and Region, where you can also set a language for InputConfig alone.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Export Backup and Restore from Backup, apart from the Settings view so
/// they can be run on their own (the tests run them for real).
@MainActor
enum BackupService {
    struct Result {
        var title = ""
        var message = ""
        var refusedNewer = false
        var summary = PresetStore.RestoreSummary()
        var settingsRestored = 0
        var skippedSettings = 0
        var languageNote = false
        var clearedShortcuts: [String] = []
        var lines: [String] = []
    }

    /// What the envelope needs from the main actor, encoded so it can be
    /// carried to a background task: the store's presets, folders and
    /// trash, each as its own JSON.
    struct Snapshot: Sendable {
        var presets: [Data]
        var groups: [Data]
        var trash: [Data]
        var appLanguage: String?
        var motionCalibration: Data?
        /// Key names kept on main-actor services, read here so the builder
        /// off the main actor has them.
        var deviceListKeys: Set<String>
        var first16LaunchKey: String
        var first17LaunchKey: String
    }

    static func snapshot(presetStore: PresetStore) -> Snapshot {
        // Trash (soft-deleted presets). Captures both the preset and the
        // original deletedAt timestamp so a "restore on new Mac" landing
        // doesn't reset the trash's chronological ordering. Older
        // restores that lack this field just skip the trash block.
        // Gyro calibration lives in its own file; carried so a new Mac
        // starts with the pads already calibrated.
        Snapshot(presets: presetStore.presets.compactMap { try? JSONEncoder().encode($0) },
                 groups: presetStore.groups.compactMap { try? JSONEncoder().encode($0) },
                 trash: presetStore.snapshotTrashForBackup().compactMap { try? JSONEncoder().encode($0) },
                 appLanguage: AppLanguage.chosen,
                 motionCalibration: MotionCalibrationService.shared.exportData(),
                 deviceListKeys: [HIDDeviceRegistry.rememberedKey, HIDDeviceRegistry.bitwiseBefore17Key,
                                  HIDDeviceRegistry.rememberedBy17Key],
                 first16LaunchKey: PresetStore.first16LaunchKey,
                 first17LaunchKey: PresetStore.first17LaunchKey)
    }

    static func makeEnvelope(presetStore: PresetStore) -> [String: Any] {
        makeEnvelope(from: snapshot(presetStore: presetStore))
    }

    /// The envelope from a snapshot; runs off the main actor for Export
    /// Backup, so a large library does not stall the window.
    nonisolated static func makeEnvelope(from snapshot: Snapshot) -> [String: Any] {
        func dicts(_ items: [Data]) -> [[String: Any]] {
            items.compactMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
        }
        let presetsArray = dicts(snapshot.presets)
        let groupsArray = dicts(snapshot.groups)
        let trashArray = dicts(snapshot.trash)
        // Mirror selected UserDefaults that we own.
        let defaults = UserDefaults.standard
        var prefs: [String: Any] = [:]
        // Every UserDefaults key the app owns. Adding new keys here is
        // how they get carried by Export Backup; missing entries silently
        // reset when the user restores on a new Mac. Grouped roughly
        // by subsystem for readability.
        // Every setting the app owns, found by prefix in its own defaults
        // domain rather than listed by hand. The hand-kept list had drifted:
        // the emergency-stop and panic hotkeys, the global activate hotkey,
        // auto-switch, the manual HID devices, the accessibility text
        // settings and more were all missing, so restoring on a new Mac
        // silently dropped the kill switch. A few keys are machine-local
        // and skipped on purpose.
        let exportedKeys: [String] = defaults.dictionaryRepresentation().keys
            .filter { AppSettingsReset.isRestorable($0) && !AppSettingsReset.isUpgradeRecord($0) }
            .sorted()
        // The stop chord only when recorded: its registered default read as
        // a recorded chord after a restore, and pinned the stop to the US
        // period key on AZERTY, Dvorak and Turkish layouts.
        let ownDomain = Bundle.main.bundleIdentifier.flatMap { defaults.persistentDomain(forName: $0) } ?? [:]
        for key in exportedKeys {
            if key == EmergencyStopService.keyCodeKey || key == EmergencyStopService.modifiersKey, ownDomain[key] == nil { continue }
            if let v = defaults.object(forKey: key) {
                // Encode Data values as base64 strings for JSON portability.
                if let d = v as? Data {
                    prefs[key] = ["__data": d.base64EncodedString()]
                } else if snapshot.deviceListKeys.contains(key),
                          let list = v as? [String] {
                    // A device's key carries its serial hashed with a salt
                    // that stays on this Mac, so it cannot match on another.
                    // The backup also carries the plain vendor and product
                    // ("vvvv:pppp"), which still reconnects it after a
                    // restore there. Only in the backup: on this Mac that
                    // key would connect every identical pad.
                    let pairs = list.compactMap { $0.count >= 9 ? String($0.prefix(9)) : nil }
                    // A tag of this Mac's salt, so a restore here can tell
                    // and leave the plain keys out.
                    prefs[key] = Array(Set(list + pairs)).sorted() + [AppSettingsReset.saltTagPrefix + AppSettingsReset.saltTag]
                } else if JSONSerialization.isValidJSONObject([v]) {
                    prefs[key] = v
                }
            }
        }
        var envelope: [String: Any] = [
            "schemaVersion": 1,
            // Which version made it, and when 1.6 first ran on that Mac, so a
            // restore knows which presets and trash entries 1.6 already upgraded.
            "appVersion": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "",
            "exportedAt": ISO8601DateFormatter().string(from: Date()),
            "presets": presetsArray,
            "groups": groupsArray,
            "trash": trashArray,
            "userDefaults": prefs
        ]
        if let first = defaults.object(forKey: snapshot.first16LaunchKey) as? Date {
            envelope["first16LaunchAt"] = first.timeIntervalSince1970
        }
        let first17 = defaults.double(forKey: snapshot.first17LaunchKey)
        if first17 > 0 { envelope["first17LaunchAt"] = first17 }
        if let lang = snapshot.appLanguage { envelope["appLanguage"] = lang }
        if let motion = snapshot.motionCalibration {
            envelope["motionCalibration"] = motion.base64EncodedString()
        }
        return envelope
    }


    /// The app-wide zone lists a backup from before 1.5 carries, by kind:
    /// base64 under a "__data" marker, or a bare base64 string as those
    /// backups wrote them.
    static func legacyZones(in prefs: [String: Any]?) -> (touchpad: [TouchpadRegion], cursor: [TouchpadRegion], stick: [Int: [TouchpadRegion]]) {
        func data(_ key: String) -> Data? {
            guard let value = prefs?[key] else { return nil }
            if let dict = value as? [String: Any], let str = dict["__data"] as? String { return Data(base64Encoded: str) }
            if let str = value as? String { return Data(base64Encoded: str) }
            return nil
        }
        func list(_ key: String) -> [TouchpadRegion] {
            data(key).flatMap { try? JSONDecoder().decode([TouchpadRegion].self, from: $0) } ?? []
        }
        var stick: [Int: [TouchpadRegion]] = [:]
        if let d = data("InputConfig.stickRegions.v1"),
           let root = try? JSONDecoder().decode([String: [String: [TouchpadRegion]]].self, from: d) {
            for (key, zones) in root["byStick"] ?? [:] { if let i = Int(key) { stick[i] = zones } }
        }
        return (list("InputConfig.touchpadRegions.v1"), list("InputConfig.cursorRegions.v1"), stick)
    }

    /// Restore from Backup. applyToApp false (tests) leaves the running
    /// services, the Dock, the menu bar, attached devices and the system-wide
    /// stop shortcut alone. Returns the title and text the alert shows.
    @discardableResult
    static func restore(_ envelope: [String: Any], presetStore: PresetStore, mappingEngine: MappingEngine?,
                        controllerService: GameControllerService? = nil, applyToApp: Bool = true) -> Result {
        // v1 is the only published format. A newer backup is refused
        // rather than partly restored.
        let version = (envelope["schemaVersion"] as? Int) ?? 1
        guard version <= 1 else {
            return Result(title: String(localized: "Backup From a Newer Version"),
                          message: String(localized: "This backup was made by a newer InputConfig. Update the app, then restore it."),
                          refusedNewer: true)
        }
        func decodeAll<T: Decodable>(_ key: String, as type: T.Type, unreadable: inout Int) -> [T] {
            guard let list = envelope[key] as? [[String: Any]] else { return [] }
            return list.compactMap { dict in
                // A backup entry nested deeper than any preset is counted
                // as unreadable before the decode: see `JSONValue.nestsTooDeep`.
                guard let data = try? JSONSerialization.data(withJSONObject: dict),
                      !JSONValue.nestsTooDeep(data),
                      let value = try? JSONDecoder().decode(T.self, from: data) else {
                    unreadable += 1
                    return nil
                }
                return value
            }
        }
        var unreadable = 0
        var presets = decodeAll("presets", as: Preset.self, unreadable: &unreadable)
        let groups = decodeAll("groups", as: PresetGroup.self, unreadable: &unreadable)
        var trash = decodeAll("trash", as: PresetStore.TrashSnapshot.self, unreadable: &unreadable)
        // A backup made by 1.6 names its version (1.5 wrote none); one from
        // an early 1.6 build carried its one-shot flags instead.
        let prefs = envelope["userDefaults"] as? [String: Any]
        // Zones were one app-wide list per kind before 1.5. The one-shot
        // that hands them to the presets referring to them ran on this Mac
        // long ago, so a backup made before 1.5 hands them over here, or
        // every zone row it restores refers to a zone its preset does not carry.
        let legacy = legacyZones(in: prefs)
        if !legacy.touchpad.isEmpty || !legacy.cursor.isEmpty || !legacy.stick.isEmpty {
            for i in presets.indices {
                _ = presets[i].adoptLegacyRegions(touchpad: legacy.touchpad, cursor: legacy.cursor, stick: legacy.stick)
            }
            for i in trash.indices {
                var p = trash[i].preset
                if p.adoptLegacyRegions(touchpad: legacy.touchpad, cursor: legacy.cursor, stick: legacy.stick) {
                    trash[i] = PresetStore.TrashSnapshot(preset: p, deletedAt: trash[i].deletedAt)
                }
            }
        }
        let madeBy16 = envelope["appVersion"] != nil
            || prefs?["InputConfig.builtInRowFixes16.v1"] != nil
            || prefs?["InputConfig.desktopNavigationAClicks.v1"] != nil
        let source16 = (envelope["first16LaunchAt"] as? Double).map(Date.init(timeIntervalSince1970:))
        let backupVersion = envelope["appVersion"] as? String ?? ""
        let madeBefore17 = backupVersion.isEmpty || backupVersion.compare("1.7", options: .numeric) == .orderedAscending
        // What is already here and confirmed stays confirmed: the backup's
        // list of imports not yet looked at asked about them again.
        let unreviewedHere = Set(UserDefaults.standard.stringArray(forKey: PresetStore.unreviewedKey) ?? [])
        let confirmedHere = Set(presetStore.presets.map(\.id.uuidString)).subtracting(unreviewedHere)
        var summary = presetStore.restoreFromBackup(presets: presets, groups: groups, trash: trash,
                                                    madeBy16: madeBy16, madeBefore17: madeBefore17,
                                                    source16Since: source16,
                                                    source17Since: (envelope["first17LaunchAt"] as? Double).map(Date.init(timeIntervalSince1970:)))
        summary.unreadable = unreadable

        // UserDefaults. Data values travel as base64 under a "__data"
        // marker; backups written before 1.5 stored a few as bare strings.
        let dataKeys: Set<String> = [
            "InputConfig.touchpadCalibration.v1",
            "InputConfig.touchpadRegions.v1",
            "InputConfig.touchpadActiveDevice.v2",
            "InputConfig.cursorRegions.v1",
            "InputConfig.stickRegions.v1",
        ]
        var settingsRestored = 0
        var skippedSettings = 0
        if let prefs = envelope["userDefaults"] as? [String: Any] {
            let defaults = UserDefaults.standard
            // Only the app's own keys, and only values UserDefaults can hold:
            // a null crashed the app, a negative panic key code crashed every
            // launch after, and keys such as AppleLanguages could be planted.
            for (key, rawValue) in prefs where AppSettingsReset.isRestorable(key)
                && !AppSettingsReset.isRestoreSkipped(key) {
                guard let value = AppSettingsReset.restorableValue(rawValue, forKey: key) else {
                    skippedSettings += 1
                    continue
                }
                // A backup from before 1.7 carried the stop chord's registered
                // default as if recorded; written here it fixed the stop to
                // the US period key. Kept out unless this Mac recorded one
                // too. A 1.7 backup carries the chord only when recorded.
                if madeBefore17, key == EmergencyStopService.keyCodeKey || key == EmergencyStopService.modifiersKey,
                   let n = value as? Int,
                   n == (key == EmergencyStopService.keyCodeKey ? Int(EmergencyStopService.defaultSpec.keyCode) : Int(EmergencyStopService.defaultSpec.modifiers)),
                   Bundle.main.bundleIdentifier.flatMap({ defaults.persistentDomain(forName: $0)?[key] }) == nil {
                    continue
                }
                let restored: Any
                if let dict = value as? [String: Any], let str = dict["__data"] as? String,
                   let data = Data(base64Encoded: str) {
                    restored = data
                } else if dataKeys.contains(key), let str = value as? String, let data = Data(base64Encoded: str) {
                    restored = data
                } else {
                    restored = value
                }
                if key == "InputConfig.touchpadCalibration.v1" {
                    // A backup's touchpad calibration is not brought back:
                    // 1.7 reads the whole pad and has no way to clear one.
                } else {
                    defaults.set(AppSettingsReset.merged(restored, into: key, idMap: summary.idMap), forKey: key)
                }
                settingsRestored += 1
            }
        }
        if let list = UserDefaults.standard.stringArray(forKey: PresetStore.unreviewedKey) {
            UserDefaults.standard.set(list.filter { !confirmedHere.contains($0) }, forKey: PresetStore.unreviewedKey)
        }
        if let motion = envelope["motionCalibration"] as? String, let data = Data(base64Encoded: motion) {
            MotionCalibrationService.shared.mergeImported(data)
        }
        MotionCalibrationService.shared.reloadRezeroButtons()
        // A backup from before 1.7: its devices connected by hand were read
        // bit by bit, and its presets use those bit numbers, so they count
        // as connected before 1.7 here too.
        if madeBefore17, let hand = prefs?[HIDDeviceRegistry.rememberedKey] as? [String] {
            HIDDeviceRegistry.noteHandDevicesBefore17()
            let key = HIDDeviceRegistry.bitwiseBefore17Key
            let current = UserDefaults.standard.stringArray(forKey: key) ?? []
            var incoming = hand.filter { !$0.hasPrefix(AppSettingsReset.saltTagPrefix) }
            // On the Mac that made it, its own keys still match, and the
            // plain vendor and product would count every identical device
            // (one connected since in 1.7 too) as read bit by bit.
            if hand.contains(AppSettingsReset.saltTagPrefix + AppSettingsReset.saltTag) {
                let hashedPrefixes = Set(incoming.filter { $0.count > 9 }.map { String($0.prefix(9)) })
                incoming.removeAll { $0.count == 9 && hashedPrefixes.contains($0) }
            }
            let added = incoming.filter { !current.contains($0) }
            if !added.isEmpty { UserDefaults.standard.set(current + added, forKey: key) }
        }
        // The app language picked in the backup, when none is picked here;
        // macOS applies it at the next launch.
        var languageNote = false
        if let lang = envelope["appLanguage"] as? String, AppLanguage.codes.contains(lang),
           AppLanguage.chosen == nil, lang != AppLanguage.nextLaunch {
            // Against what the next launch would show: after a Reset in this
            // session the app still runs in the backup's language, and the
            // choice was skipped, so the relaunch came up in English.
            AppLanguage.choose(lang)
            languageNote = lang != AppLanguage.current
        }
        // The stored values changed underneath the running services.
        if applyToApp, let mappingEngine {
            AppSettingsApply.applyAll(engine: mappingEngine, store: presetStore)
        } else {
            // The reloads a restore depends on, without the Dock, the menu
            // bar or the system-wide shortcut.
            presetStore.reloadFavoritesFromDefaults()
            controllerService?.reloadIgnoredDevicesFromDefaults()
        }
        // Devices connected by hand on the other Mac that are plugged in
        // here already: opened now, as when they attach.
        if applyToApp { HIDDeviceRegistry.shared.adoptRememberedNow() }
        // Only now is the backup's Emergency Stop chord in place, so preset
        // shortcuts are checked against it here, not against this Mac's
        // before the restore (which cleared one for nothing, or let a preset
        // and the stop share a chord).
        let clearedShortcuts = presetStore.clearHotKeysClaimedByEmergencyStop()
        // The stop tried to register before that preset let go of its chord.
        let stopLost = applyToApp && !EmergencyStopService.shared.refreshRegistration()

        var lines: [String] = []
        if stopLost {
            lines.append(String(localized: "The Emergency Stop shortcut from this backup could not be set: another app holds it. Choose another in Settings, General."))
        }
        lines.append(summary.presetsAdded == 1 ? String(localized: "1 preset added") : String(localized: "\(summary.presetsAdded) presets added"))
        if summary.builtInsReplaced > 0 {
            lines.append(summary.builtInsReplaced == 1
                ? String(localized: "1 built-in preset from the backup added beside this Mac\u{2019}s copy, named \u{201C}(from backup)\u{201D}")
                : String(localized: "\(summary.builtInsReplaced) built-in presets from the backup added beside this Mac\u{2019}s copy, named \u{201C}(from backup)\u{201D}"))
        }
        if summary.presetsSkipped > 0 {
            lines.append(summary.presetsSkipped == 1 ? String(localized: "1 already here, kept as it is")
                         : String(localized: "\(summary.presetsSkipped) already here, kept as they are"))
        }
        if summary.groupsAdded > 0 {
            lines.append(summary.groupsAdded == 1 ? String(localized: "1 folder added") : String(localized: "\(summary.groupsAdded) folders added"))
        }
        if summary.trashAdded > 0 { lines.append(String(localized: "\(summary.trashAdded) in the Trash")) }
        lines.append(settingsRestored == 1 ? String(localized: "1 setting restored") : String(localized: "\(settingsRestored) settings restored"))
        if skippedSettings > 0 {
            lines.append(skippedSettings == 1 ? String(localized: "1 setting skipped as invalid") : String(localized: "\(skippedSettings) settings skipped as invalid"))
        }
        if summary.unreadable > 0 {
            lines.append(summary.unreadable == 1 ? String(localized: "1 item could not be read") : String(localized: "\(summary.unreadable) items could not be read"))
        }
        if !summary.withOpeners.isEmpty {
            let names = summary.withOpeners.prefix(5).map { "\u{201C}\($0)\u{201D}" }.joined(separator: ", ")
            if summary.withOpeners.count > 5 {
                lines.append(String(localized: "Opens apps or websites, or starts by itself: \(names) and \(summary.withOpeners.count - 5) more. Check these in the editor before running them."))
            } else {
                lines.append(String(localized: "Opens apps or websites, or starts by itself: \(names). Check these in the editor before running them."))
            }
        }
        if !clearedShortcuts.isEmpty {
            lines.append(String(localized: "No longer has a shortcut, because the emergency stop uses it again: \(ListFormatter.localizedString(byJoining: clearedShortcuts))"))
        }
        if languageNote {
            lines.append(String(localized: "The app language from the backup is used the next time InputConfig opens"))
        }
        ActivityLog.shared.info("Settings", "Backup restored: " + lines.joined(separator: ", "))
        return Result(title: String(localized: "Backup Restored"), message: lines.joined(separator: "\n"),
                      summary: summary, settingsRestored: settingsRestored, skippedSettings: skippedSettings,
                      languageNote: languageNote, clearedShortcuts: clearedShortcuts, lines: lines)
    }
}
