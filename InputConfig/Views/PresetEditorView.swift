import SwiftUI
import Carbon.HIToolbox

/// Payload that asks the editor to scroll to and highlight a specific
/// binding row. Posted from the Live Visualizer popovers via the
/// `inputConfigJumpToBinding` notification and routed in by ContentView.
struct EditorJumpTarget: Equatable, Hashable {
    /// Joystick index the visualizer click came from. The editor uses this
    /// to disambiguate when multiple joystick groups all bind the same input
    /// (e.g. two controllers each mapping Button A).
    let joystickIndex: Int
    /// Serialized form of the InputEvent (e.g. "axi 0 +", "btn 5"). Matched
    /// against every binding's `input.serialized` to locate the right row.
    let inputSerialized: String
    /// The exact row, when known (a search hit): a chord row has the same
    /// input text as the plain row, and the first match won.
    var bindingID: UUID? = nil
    /// Something to do on arrival besides scrolling to the row.
    var action: EditorJumpAction? = nil
    /// Re-triggers the jump even when the user clicks the same widget twice
    /// in a row. Equatable comparison includes this token.
    var token: UUID = UUID()
}

/// What a jump into the editor does on arrival.
enum EditorJumpAction: Hashable {
    /// Add a Screen region row to the group and open the region drawing
    /// sheet; the region drawn there is attached to the new row.
    case addScreenRegion
    /// Open the group's Zones section on one part: its touchpad, a stick,
    /// a trigger, the screen.
    case showZones(ZonePart)
}

/// Full-featured preset editor with joystick groups and bindings.
/// Shows live input highlighting via mappingEngine environment object.
struct PresetEditorView: View {
    @State var preset: Preset
    /// The running engine follows the draft live while this preset runs,
    /// so a change shows at once (with Override, or on the pointer and
    /// lights) instead of only after the editor closes. Cancel puts the
    /// saved preset back on the engine.
    /// Not observed (unobservedEngine): the body reads only whether it
    /// runs, kept in engineRunning. Observing it re-ran this whole editor,
    /// every group and row, on each live apply of an edit.
    @Environment(\.unobservedEngine) private var unobservedEngine
    private var liveEngine: MappingEngine { unobservedEngine! }
    /// Whether the engine runs, for the Automation card's On now.
    @State private var engineRunning = MappingEngine.current?.isRunning == true
    @State private var liveApplyTask: Task<Void, Never>?
    /// Whether this preset was running when the editor opened, so Cancel
    /// can start it again if an edit stopped it.
    @State private var runningAtOpen = false
    /// Set once Save or Cancel has put the regions back.
    @State private var regionsRestored = false

    /// True when the mapping engine was active at the moment the editor
    /// opened. Drives the "Engine paused while editing" banner so the user
    /// sees why their preset stopped firing inputs.
    var enginePausedNotice: Bool = false
    /// Optional jump-to-row request set by ContentView when the user clicks
    /// an input on the Live Visualizer. nil for a normal open.
    var pendingJump: EditorJumpTarget? = nil
    /// Activate or Deactivate this preset from the editor, by the same path
    /// as the detail page's button (its first-start checks included).
    var onToggleActive: ((Preset) -> Void)? = nil
    let onSave: (Preset) -> Void

    @EnvironmentObject var controllerService: GameControllerService
    // PresetEditorView itself never reads the mapping engine; only the child
    // JoystickGroupView rows do, and they inherit it from the sheet-level
    // injection in ContentView. Subscribing here rebuilt the ENTIRE editor body
    // on every 10-30 Hz engine publish while a preset was active.
    @EnvironmentObject var presetStore: PresetStore
    // The mapping engine is not observed here: only the paused banner reads
    // it, and observing it re-ran the whole editor, every group and row
    // included, on each of its debug log flushes while a preset ran.
    @Environment(\.dismiss) private var dismiss
    /// Above Huge the rows are wider than a laptop screen: the editor then
    /// scrolls sideways too, so the handle, Add output and Remove stay reachable.
    @Environment(\.appTextScale) private var editorScale
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.appReduceMotion) private var appReduceMotion
    /// The system setting or the app's own: jumps and reveals do not glide.
    private var editorReduceMotion: Bool { systemReduceMotion || appReduceMotion }

    @State private var scanningBinding: (joystickIndex: Int, bindingIndex: Int)?
    /// The scanned row by id: an Undo in the moment after a detection moved
    /// or removed it, and the deferred completion subscripted past the end.
    @State private var scanningRowID: UUID?
    /// The header has scrolled away: its title, the preset's name and the
    /// two run buttons sit in one row pinned at the top.
    @State private var headerCollapsed = false
    /// Built-in updates added or turned down while the editor is open.
    @State private var addedUpdates: Set<String> = []
    @State private var declinedUpdates: Set<String> = []
    @Namespace private var headerMorph
    static let scrollSpace = "editorScroll"
    /// True while the scan is for a row's chord control rather than its input.
    @State private var scanningModifier = false
    /// The chord slot a modifier scan replaces; nil adds a new one.
    @State private var scanningModifierSlot: Int?
    /// Whether this editor holds a cursor-tracking claim. Begin and end
    /// used to be decided separately from whether regions existed at open
    /// and at close, so drawing a first region or deleting the last one
    /// ended tracking the editor never began (freezing a running preset's
    /// regions) or left the 60 Hz timer running forever.
    @State private var trackingCursor = false
    @State private var confirmingCancel = false

    /// Edits to the rows, or to the zones and regions, which live in the
    /// region services while the editor is open and never marked it dirty.
    private var hasUnsavedChanges: Bool {
        // Macro lines typed or pasted and not applied are a change too.
        if !EditorInlineEdit.heldPanes(in: preset).isEmpty { return true }
        // Compared with the preset as opened, not by the undo history:
        // collapsing a device group, or the old placeholder tag being
        // cleared, is not an edit and must not ask to save.
        // The regions compared are the ones the editors hold: Undo writes a
        // step's regions into the draft too, and later edits go only to
        // the services, so the draft's own could be stale.
        let owner = Preset.regionWorkingSetOwner == preset.id
        var now = preset
        if owner { now.captureRegionsFromServices() }
        now.stickRegions = now.stickRegions.filter { !$0.value.isEmpty }
        if var opened = openedPreset {
            opened.stickRegions = opened.stickRegions.filter { !$0.value.isEmpty }
            return Self.differsBeyondLayout(now, opened)
        }
        if !undoStack.isEmpty { return true }
        guard owner else { return false }
        return now.touchpadRegions != preset.touchpadRegions
            || now.cursorRegions != preset.cursorRegions
            || now.screenPixels != preset.screenPixels
            || now.screenTexts != preset.screenTexts
            || now.voicePhrases != preset.voicePhrases
            || now.stickRegions != preset.stickRegions.filter { !$0.value.isEmpty }
    }
    @State private var showingScanOverlay = false

    /// Identifies which header text field (if any) currently owns the
    /// keyboard focus. Used to:
    /// 1. Let the user click anywhere outside the field to deselect it.
    /// 2. Force focus off when a scan starts, so keypresses don't type
    ///    into the name/tag field while the user is trying to scan
    ///    a controller input.
    @FocusState private var focusedHeaderField: HeaderField?
    private enum HeaderField: Hashable { case name, tag }
    @State private var preSortSnapshot: [JoystickMapping]?
    @State private var postSortSnapshot: [JoystickMapping]?
    /// UUID of the binding row currently pulsing yellow because we just
    /// jumped to it. nil when no pulse is active.
    @State private var pulsingBindingID: UUID?
    /// The row that takes VoiceOver and keyboard focus after its neighbor
    /// was removed, so focus does not fall back to the top of the sheet.
    @State private var focusBindingID: UUID?
    /// The row a jump is heading for, built ahead of the staged reveal.
    @State private var revealBindingID: UUID?
    /// The latest jump, so a quicker second click cancels the first.
    @State private var jumpToken = 0
    /// More menu: pressing a controller button, trigger, stick or D-pad
    /// direction brings its row into view.
    @AppStorage("InputConfig.editor.scrollToPressedInput") private var scrollsToPressedInput = false
    /// "Draw a screen region" from the visualizer: the drawing sheet, the
    /// row waiting for its region, and the regions there were before.
    @State private var regionRowAwaitingRegion: UUID?
    @State private var regionsBeforeDrawing: Set<UUID> = []
    /// A jump requested by the finder (the parent's `pendingJump` is a plain
    /// input, so the editor keeps its own for rows it adds itself).
    @State private var finderJump: EditorJumpTarget?
    /// After a directional scan we pop a confirmation dialog asking whether
    /// to wire the input directly to mouse motion or just record it raw and
    /// let the user assign an output manually.
    @State private var pendingScanMapping: PendingScanMapping?
    /// Touchpad scan: the candidates the overlay saw (press, tap, two-finger
    /// tap), for the "which one did you mean" dialog.
    @State private var pendingTouchpadChoice: [InputEvent]?

    /// Carries the scan result + the binding location through the
    /// confirmation dialog. We have to keep these together because
    /// confirmationDialog's button closures need the data captured at the
    /// time of presentation.
    private struct PendingScanMapping: Identifiable {
        let id = UUID()
        let event: InputEvent
        let joystickIndex: Int
        let bindingIndex: Int
        /// True for axis + touchpad. We don't prompt on plain button taps.
        let isDirectional: Bool
        /// True only for touchpad inputs, which take the optional Region path.
        let isTouchpad: Bool
    }

    // Unlimited undo/redo: every time the preset changes we push the
    // previous state onto undoStack. Redo is populated when the user
    // undoes - undoing pushes the current state onto redoStack so they
    // can redo back up the chain. A small flag `isApplyingHistory`
    // prevents the change observer from re-recording history during
    // undo/redo itself.
    @State private var undoStack: [Preset] = []
    @State private var redoStack: [Preset] = []
    /// Whether Undo and Redo have a step, for their buttons. The toolbar
    /// read the stacks themselves, so every edit's new undo step ran the
    /// whole editor, every group and row, a second time.
    @State private var canUndo = false
    @State private var canRedo = false
    /// Counts the region, watch and phrase edits the history has taken in.
    /// Read by the body, so such an edit, which lives in the services and
    /// not in the draft, still runs it and the rows get the new names
    /// (the undo stack the toolbar read used to do that).
    @State private var serviceEdits = 0
    @State private var isApplyingHistory: Bool = false
    @State private var lastSnapshot: Preset? = nil
    /// Which text field the last undo step came from, and when: see
    /// `recordHistory`.
    @State private var typingBurst = EditorTypingBurst()
    /// The preset as it was when the editor opened.
    @State private var openedPreset: Preset?

    /// The preset with what is only view state set aside: whether each
    /// device group is expanded, and the old placeholder tag.
    /// Hands the rows' Set Up Full Gyro menu to this editor.
    private func installMotionSetup() {
        MotionSetupAction.perform = { id, setup in setUpMotion(setup, from: id) }
    }

    /// What the editor's rows hand back when it closes: row lights, an
    /// inline edit's Escape, the motion setup menu.
    private func clearEditorHooks() {
        LiveRowLights.shared.reset()
        EditorInlineEdit.resetAll()
        // A pad that connected while the editor was open is looked at now.
        ControllerConnectWatcher.shared.recheck()
        DispatchQueue.main.async { FrontmostAppWatcher.shared.recheck() }
        MotionSetupAction.perform = nil
    }

    /// Whether two states of a preset differ in more than layout: a group
    /// folded or unfolded, or the placeholder tag set or cleared, is not
    /// an edit. One copy and one compare: this ran as a whole compare,
    /// two rewritten copies and a second compare on every change.
    static func differsBeyondLayout(_ a: Preset, _ b: Preset) -> Bool {
        guard a.joysticks.count == b.joysticks.count else { return true }
        func plain(_ tag: String) -> String { tag == "Add bindings here" ? "" : tag }
        // `a` with `b`'s layout wherever the two say the same thing.
        var aligned = a
        for i in aligned.joysticks.indices {
            aligned.joysticks[i].isExpanded = b.joysticks[i].isExpanded
            if plain(aligned.joysticks[i].tag) == plain(b.joysticks[i].tag) {
                aligned.joysticks[i].tag = b.joysticks[i].tag
            }
        }
        return aligned != b
    }

    /// Drives the Calibrate Touchpad sheet. Only shown when at least one
    /// connected controller reports a touchpad (DualSense, DualSense Edge,
    /// DualShock 4, etc.).
    /// The editor's own sheets: Calibrate Motion, Calibrate Taps (only
    /// offered on Macs that publish the chassis accelerometer; checked once
    /// so the toolbar never hits IOKit on every body pass), and the Screen
    /// Colors, Screen Texts and Voice Phrases lists opened from a row.
    private enum EditorSheet: String, Identifiable {
        case motionCalibration, tapCalibration, screenColors, screenTexts, voicePhrases
        var id: String { rawValue }
    }
    /// One slot, so a request while a sheet is up is dropped instead of
    /// leaving a second one queued behind it.
    @State private var editorSheet: EditorSheet?

    /// Opens one of the editor's sheets, unless one is already up.
    private func present(_ sheet: EditorSheet) {
        guard editorSheet == nil else { return }
        editorSheet = sheet
    }
    @State private var hasChassisTapSensor: Bool = ChassisTapService.shared.isAvailable
    /// True when a motion input was scanned but no controller is yet
    /// calibrated. Drives an alert that offers to jump into calibration.
    @State private var pendingMotionCalibrationOffer: Bool = false

    /// Brief toast shown after the Quick Zero toolbar button fires so
    /// users get visible confirmation that the snapshot calibration
    /// landed (the actual save is silent on disk).
    @State private var showQuickZeroToast: Bool = false
    @State private var quickZeroToastMessage: String = ""
    @State private var quickZeroToastToken = 0

    /// True when any connected controller has a touchpad surface. The
    /// Calibrate Touchpad toolbar button is hidden otherwise.
    private var hasTouchpadCapableController: Bool {
        controllerService.controllerDetails.values.contains { $0.hasTouchpad }
    }

    /// True when any connected controller exposes motion sensors. Drives
    /// the Calibrate Motion toolbar button's visibility.
    private var hasMotionCapableController: Bool {
        controllerService.controllerDetails.values.contains { $0.supportsMotion }
    }

    var body: some View {
        #if DEBUG
        let _ = BodyRuns.note("PresetEditorView")
        let _ = BodyRuns.printChangesIfAsked() ? Self._printChanges() : ()
        #endif
        // Every Virtual Controller control is named for the kind this
        // preset sends, here and in whatever the rows put into words.
        let _ = { GameControllerControl.shownKind = preset.virtualControllerKind ?? .xbox }()
        editorBody
            // Every row names the face buttons for the family this preset is for.
            .environment(\.presetButtonFamily, preset.buttonFamily)
            .environment(\.presetVirtualControllerKind, preset.virtualControllerKind ?? .xbox)
            .environment(\.presetScrollMultiplier, preset.automation.scrollMultiplier)
            .modifier(TutorialSheetOverlay())
            .onReceive(liveEngine.$isRunning.removeDuplicates()) { engineRunning = $0 }
    }

    @ViewBuilder private var editorBody: some View {
        NavigationStack {
            ScrollViewReader { proxy in
            ScrollView(editorScale > 1.5 ? [.vertical, .horizontal] : .vertical) {
                // Plain VStack, deliberately NOT lazy. The editor has only a
                // handful of top-level sections, but one of them (a joystick
                // group) can be thousands of points tall. LazyVStack's item
                // phase tracking oscillates on huge children during fast
                // scrolling (LazyLayoutViewCache.updateItemPhase kept
                // re-dirtying the graph mid-layout), hanging the app. Eager
                // layout is deterministic and converges in one pass.
                VStack(alignment: .leading, spacing: 16) {
                    Text("Edit Bindings & Mappings")
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)
                    // Name, tag and key on the left; Activate with the
                    // Emergency Stop under it on the right, as on the
                    // preset's page.
                    HStack(alignment: .top, spacing: 20) {
                        headerSection
                        // As wide as the Emergency Stop's own label, Activate
                        // matching it: no wider than what they say. Scrolled
                        // away, they move up into the top row, side by side.
                        runButtonSlots(inTopRow: false)
                    }
                    .background(GeometryReader { g in
                        Color.clear.preference(key: EditorHeaderBottomKey.self,
                                               value: g.frame(in: .named(Self.scrollSpace)).maxY)
                    })

                    EditorRunBanner(presetID: preset.id, runnable: preset.isRunnable, part: .notes) {}
                        .equatable()

                    builtInUpdateOffers

                    // Search the rows of this preset; a click scrolls to the row.
                    presetSearchBar

                    if preset.joysticks.contains(where: { $0.bindings.contains { $0.input.type == .chassisTap } }) {
                        ChassisTapWarning(sensorPresent: hasChassisTapSensor)
                    }

                    keyBlockingLine

                    if sendsMIDI {
                        // One line, so a music app is pointed at the right port.
                        Label {
                            Text("This preset sends MIDI from the \u{201C}\(MIDIService.portName)\u{201D} port. In your music app, choose \u{201C}\(MIDIService.portName)\u{201D} as the MIDI input; if your keyboard's own notes still play too, choose only \u{201C}\(MIDIService.portName)\u{201D} there.")
                        } icon: {
                            Image(systemName: "pianokeys")
                        }
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    }

                    if sendsVirtualController {
                        // One line, so two controllers in a game are no surprise.
                        Label {
                            Text("This preset sends a virtual controller, which games read like one that is plugged in. A game that also reads your own controller sees both.")
                        } icon: {
                            Image(systemName: "gamecontroller")
                        }
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                        // macOS marks every device an app makes as virtual,
                        // and a few apps ignore any controller marked so.
                        Label {
                            Text("Some apps, such as PS Remote Play, ignore virtual controllers. A fix will come in a future update, once Apple approves the software it needs.")
                        } icon: {
                            Image(systemName: "info.circle")
                        }
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                        // Which controller a game sees. The rows keep their
                        // controls; only the names and the device change.
                        HStack(spacing: 8) {
                            Text("Controller")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                            Picker("Controller", selection: SwiftUI.Binding(
                                get: { preset.virtualControllerKind ?? .xbox },
                                set: {
                                    preset.virtualControllerKind = $0 == .xbox ? nil : $0
                                    // A kind a newer build wrote, kept as written,
                                    // is replaced by the one picked here, Xbox too.
                                    preset.extraFields["virtualControllerKind"] = nil
                                })) {
                                ForEach(VirtualGamepadKind.allCases) { Text(verbatim: $0.menuName).tag($0) }
                            }
                            .labelsHidden()
                            .pickerStyle(.segmented)
                            .controlSize(.small)
                            .fixedSize()
                            .hoverHelp("The controller a game sees. Each has its buttons and sticks in the same places; the Switch Pro's triggers are on or off, as on the real pad. Choose the one your game or app knows.")
                            // A game that ignores the first part of a stick:
                            // the virtual sticks start just past it.
                            Text("Game deadzone")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .padding(.leading, 8)
                            let deadzones = [0, 10, 15, 20, 25, 30]
                            Picker("Game deadzone", selection: SwiftUI.Binding(
                                get: { preset.virtualControllerDeadzone ?? 0 },
                                set: { preset.virtualControllerDeadzone = $0 == 0 ? nil : $0 })) {
                                ForEach(deadzones, id: \.self) { value in
                                    (value == 0 ? Text("Off") : Text("\(value)%")).tag(value)
                                }
                                let own = preset.virtualControllerDeadzone ?? 0
                                if !deadzones.contains(own) { Text("\(own)%").tag(own) }
                            }
                            .labelsHidden()
                            .controlSize(.small)
                            .fixedSize()
                            .hoverHelp("For a game that ignores the first part of a stick: the virtual sticks start just past this much, so the smallest push still moves the game. Off sends the sticks as they are. It does not stop drift: for that, raise Deadzone in a stick row's Options.")
                            // A PlayStation controller has a gyro and a
                            // touchpad a game can read, a Switch Pro a gyro:
                            // the real pad's, passed on.
                            let kind = preset.virtualControllerKind ?? .xbox
                            if kind.passesMotion {
                                Toggle(isOn: SwiftUI.Binding(
                                    get: { preset.virtualControllerMotion == true },
                                    set: { preset.virtualControllerMotion = $0 ? true : nil })) {
                                    Text(kind.isPlayStation ? String(localized: "Motion and touchpad") : String(localized: "Motion"))
                                        .font(.callout)
                                        .foregroundStyle(.secondary)
                                }
                                    .toggleStyle(.checkbox)
                                    .controlSize(.small)
                                    .padding(.leading, 8)
                                    .help(kind.isPlayStation
                                        ? String(localized: "Passes your controller's tilt, turning and touchpad on to the virtual PlayStation controller, for games that aim by tilting or read the touchpad.")
                                        : String(localized: "Passes your controller's tilt and turning on to the virtual Switch Pro controller, for games that aim by tilting."))
                            }
                        }
                        .padding(.leading, 28)
                    }

                    Divider()

                    // Rows name regions, watches and phrases by lookup, so a
                    // rename or recolor has to reach rows whose own data did
                    // not change. One cheap hash per render of the draft.
                    // From the working set: a rename in a sheet lives in the
                    // services until Save, and rows showed the old name.
                    // The MIDI device list too: a row pinned to one said
                    // Missing device after it was plugged in.
                    let _ = serviceEdits
                    let namesVersion = Self.namesVersion(of: fullState) &+ midiDevicesVersion
                        &+ (preset.virtualControllerKind ?? .xbox).hashValue
                    // The App Action picker's preset list, built once per
                    // pass (it was built again for every group), and one
                    // hash of it for the rows to compare in place of the
                    // list, which every row walked entry by entry.
                    let presetChoices = presetStore.presets.map { (id: $0.id, name: $0.shownName) }
                    let presetChoicesVersion = Self.choicesVersion(of: presetChoices)
                    // Which pad each group reads, worked out once for all the
                    // groups rather than once for every group.
                    let readSlots = controllerService.effectiveSlots(for: preset.joysticks)
                    let automationLive = engineRunning && presetStore.activePresetId == preset.id
                    let automationPlayStation = presetUsesLightBarPad
                    ForEach(preset.joysticks.indices, id: \.self) { index in
                        // Guard the subscript: while a group is being removed, a
                        // retained JoystickGroupView can re-render (on a live
                        // controller publish) with a now-out-of-range index.
                        if preset.joysticks.indices.contains(index) {
                            groupShell(index, readSlot: readSlots[index],
                                       presetChoices: presetChoices, presetChoicesVersion: presetChoicesVersion,
                                       namesVersion: namesVersion,
                                       automationLive: automationLive, automationPlayStation: automationPlayStation)
                                .id(preset.joysticks[index].id)
                        }
                    }
                    // Suppress the implicit remove transition so a deleted group
                    // is not retained (and re-rendered against a stale index)
                    // during a fade, mirroring the bindings list.
                    .animation(nil, value: preset.joysticks.count)

                    Button {
                        addInputDevice()
                    } label: {
                        Label(preset.joysticks.isEmpty ? String(localized: "Add an input device") : String(localized: "Add another input device"),
                              systemImage: "plus.circle")
                            .frame(maxWidth: .infinity)
                            .padding(12)
                            .background(
                                RoundedRectangle(cornerRadius: Metrics.innerRadius, style: .continuous)
                                    .stroke(style: StrokeStyle(lineWidth: 1, dash: [6]))
                                    .foregroundStyle(.green.opacity(0.5))
                            )
                    }
                    .buttonStyle(.plain)

                    Divider()
                        .padding(.vertical, 8)

                    // With no device groups the Automation card has no Regions
                    // card to sit beside, so it stands here on its own.
                    if preset.joysticks.isEmpty { automationCard }

                    // MARK: Accessibility Tools Suite
                    // Alternative-input schemes built for accessibility, with
                    // One-Stick Driving as the first tool. Anchored at the
                    // bottom as its own named category so it reads as a suite
                    // that will grow, not a stray extra.
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 8) {
                            Image(systemName: "figure.roll")
                                .font(.title3)
                                .foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 1) {
                                Text("Accessibility Tools Suite")
                                    .font(.callout.weight(.semibold))
                                Text("Alternative input schemes built for accessibility.")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityAddTraits(.isHeader)

                        DriveModeSection(driveConfig: $preset.driveConfig, groups: preset.joysticks)
                            .id("editor-drive")
                    }
                    .padding(.top, 6)
                }
                .frame(minWidth: editorScale > 1.5 ? 1200 + BindingRowView.extraEditorWidth(scale: editorScale) : nil,
                       alignment: .leading)
                .padding(20)
                // Transparent tap-anywhere layer that releases keyboard
                // focus from the Name / Tag fields. Child controls
                // (TextFields, Buttons, Pickers) hit-test first and keep
                // their normal click behavior; only a click on empty
                // editor whitespace falls through here.
                .background(
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture { focusedHeaderField = nil }
                )
                .background(ScrollContentPrewarmer().frame(width: 0, height: 0))
            }
            .coordinateSpace(name: Self.scrollSpace)
            .onPreferenceChange(EditorHeaderBottomKey.self) { bottom in
                // Collapsed once the header has gone up under the top row;
                // back a little further down, so it does not flicker at the edge.
                let collapse = headerCollapsed ? bottom < 64 : bottom < 48
                guard collapse != headerCollapsed else { return }
                withAnimation(editorReduceMotion ? nil : .smooth(duration: 0.28)) {
                    headerCollapsed = collapse
                }
            }
            .overlay(alignment: .top) { topLayers }
            // The title bar and the bottom bar let the rows show through,
            // rather than sitting on two solid dark bands.
            .modifier(SoftScrollEdges())
            .background(NoInitialTextFocus().frame(width: 0, height: 0))
            // The title is drawn in the editor itself: the system title
            // strip drew a darker band of its own over the glass. The window
            // keeps the title (hidden) for VoiceOver; TransparentTitlebar sets it.
            .navigationTitle("")
            .overlay(alignment: .top) {
                // Brief confirmation toast for the Quick Zero toolbar
                // button. Calibration save is silent on disk; the toast
                // gives the user visible confirmation the click took
                // effect. Auto-dismisses ~2 s after quickZeroGyro fires.
                if showQuickZeroToast {
                    Text(quickZeroToastMessage)
                        .font(.callout.weight(.medium))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .liquidGlass(in: Capsule())
                        .overlay(Capsule().stroke(Color.accentColor.opacity(0.4), lineWidth: 1))
                        .padding(.top, 12)
                        .transition(.move(edge: .top).combined(with: .opacity))
                        .accessibilityLabel(quickZeroToastMessage)
                        .accessibilityAddTraits(.isStaticText)
                }
            }
            .animation(.easeOut(duration: 0.2), value: showQuickZeroToast)
            .onAppear {
                // The preset page's number field may still be registered:
                // its Escape and its commit are not this editor's.
                EditorInlineEdit.reset()
                installMotionSetup()
                // Saved and opened again: the undo history from before the
                // Save comes back, so Undo still steps back to how the
                // preset was. It closed with the editor before, and a change
                // just saved could only be taken back from Previous versions.
                if lastSnapshot == nil, undoStack.isEmpty, let kept = EditorHistory.history(for: preset) {
                    undoStack = kept
                    syncUndoButtons()
                }
                if lastSnapshot == nil { lastSnapshot = preset }
                if openedPreset == nil {
                    openedPreset = preset
                    runningAtOpen = liveEngine.isRunning && presetStore.activePresetId == preset.id
                }
                // Load your Shortcuts and applications now, in the
                // background, so the output menu opens instantly later.
                SystemListsCache.shared.refreshIfStale()
                // Screen region rows light as the pointer moves, which needs
                // the cursor sampled while the editor is open.
                updateCursorTracking()
                controllerService.retainLiveInput("editor")
                updateLiveGestures()
                // The region editors and the row pickers work on the
                // services' working set: make it this preset's.
                preset.applyRegionsToServices()
                // Knocks should light up rows while the editor is open,
                // preset active or not. (Scan does not pick up taps.)
                // Only while the preset has a tap row: the accelerometer ran at
                // about 800 Hz for every preset being edited.
                updateTapSensor()
                updateKeyboardMouseMonitor()
                OpenEditor.current = OpenEditor(
                    name: { preset.shownName },
                    isDirty: {
                        // A section name still being typed counts (Quit asks
                        // this right away, before the field's own commit).
                        // Held Text pane lines count as a change already;
                        // applied here, Quit then said they were not saved
                        // and Cancel left a List change that never happened.
                        EditorInlineEdit.commitField()
                        return hasUnsavedChanges
                    },
                    notSaved: {
                        EditorInlineEdit.heldPanes(in: preset).compactMap { row, pane in
                            if case .clean = pane.wait(row) { return nil }
                            return pane.lostLine(row)
                        }
                    },
                    save: {
                        EditorInlineEdit.commitField()
                        EditorInlineEdit.commitPanes(in: &preset)
                        recordHistory()
                        preset.captureRegionsFromServices()
                        EditorHistory.keep(undoStack, savedAs: preset, store: presetStore)
                        onSave(preset)
                        restoreRunningPresetRegions(savedDraft: preset)
                    },
                    discard: { restoreRunningPresetRegions() },
                    close: { dismiss() },
                    presetID: preset.id,
                    draft: { preset },
                    edit: { change in change(&preset) })
            }
            .onDisappear {
                clearEditorHooks()
                // Closed some other way than Save or Cancel (the Quick Start
                // tour, a window closing): the running preset's regions go
                // back, or its screen corners and zones did nothing until it
                // was started again.
                if !regionsRestored { restoreRunningPresetRegions() }
                OpenEditor.current = nil
                // A preset file opened while the editor was up.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { OpenedPresetFiles.flush() }
                ChassisTapService.shared.release("editor")
                ExternalInputDeviceService.shared.release(Self.externalHold)
                if trackingCursor {
                    CursorRegionService.shared.endTracking()
                    trackingCursor = false
                }
                controllerService.releaseLiveInput("editor")
                clearLiveEditorInputs()
            }
            .onChange(of: preset) { _, _ in recordHistory(); scheduleLiveApply(); updateLiveGestures() }
            #if DEBUG
            .modifier(EditNoteHook(preset: $preset))
            #endif
            .modifier(RegionHistoryHooks { recordServiceEdit() })
            .modifier(EditorSettingsSheet(presetStore: presetStore, controllerService: controllerService))
            // Stopped on purpose while the editor was open (emergency stop,
            // menu bar, a shortcut): closing it does not start it again.
            .onChange(of: presetStore.activePresetId) { _, id in if id != preset.id { runningAtOpen = false } }
            .onChange(of: preset.cursorRegions.isEmpty) { _, _ in updateCursorTracking() }
            .onReceive(NotificationCenter.default.publisher(for: MIDIInputService.devicesChangedNotification)
                .receive(on: DispatchQueue.main)) { _ in midiDevicesVersion &+= 1 }
            .modifier(EditorLiveHooks(hasTapRows: hasTapRows, keyboardMouseRows: keyboardMouseRows,
                                      onTapRowsChange: updateTapSensor,
                                      onKeyboardMouseChange: updateKeyboardMouseMonitor,
                                      onScreenRegionsChange: attachDrawnRegion))
            // While the editor is open, regions drawn in the sheet live in
            // the service and reach `preset` only on Save, so watch there too
            // or the first region's row did not light until a reopen.
            .onReceive(CursorRegionService.shared.$regions.map(\.isEmpty).removeDuplicates()) { _ in
                updateCursorTracking()
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        // Escape in the search field clears the search first.
                        // Only for the Escape key: a click or a spoken "Cancel"
                        // closes as labeled.
                        // Escape in a section heading or note being typed ends
                        // that edit, not the editor.
                        if NSApp.currentEvent?.type == .keyDown, let end = EditorInlineEdit.end, end() {
                            EditorInlineEdit.reset()
                            return
                        }
                        if NSApp.currentEvent?.type == .keyDown, PresetSearchBar.clearActiveSearch?() == true {
                            AccessibilityNotification.Announcement(String(localized: "Search cleared")).post()
                            return
                        }
                        // Nothing to lose: close. Otherwise ask, since Cancel
                        // and Escape used to throw away every change silently.
                        if hasUnsavedChanges {
                            confirmingCancel = true
                        } else {
                            restoreRunningPresetRegions()
                            dismiss()
                        }
                    }
                        .keyboardShortcut(.cancelAction)
                        .confirmationDialog("Save the changes to \u{201C}\(preset.shownName)\u{201D}?",
                                            isPresented: $confirmingCancel, titleVisibility: .visible) {
                            Button("Save") { saveAndClose() }
                            Button("Don\u{2019}t Save", role: .destructive) {
                                restoreRunningPresetRegions()
                                dismiss()
                            }
                            Button("Keep Editing", role: .cancel) {}
                        }
                        .buttonStyle(.solidSecondary)
                        .spotlightAnchor(SpotlightID.editorCancel)
                        .accessibilityLabel("Cancel editing")
                        .voiceNames("Cancel", "Cancel editing")
                        .accessibilityHint("Closes the editor, asking first if there are unsaved changes")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { saveAndClose() }
                    .buttonStyle(.solid)
                    // Command S, so Save is in reach even when the sheet is
                    // wider than the screen at a large Text Size.
                    .keyboardShortcut("s", modifiers: .command)
                    .spotlightAnchor(SpotlightID.editorSave)
                    .accessibilityLabel("Save preset")
                    .voiceNames("Save", "Save preset")
                    .accessibilityHint("Saves the current bindings and closes the editor")
                }
                // Undo / Redo. Available everywhere in the editor and bound
                // to the standard Cmd+Z / Cmd+Shift+Z shortcuts. One item, so
                // the two stay together and in sight.
                ToolbarItemGroup(placement: .automatic) {
                    Button {
                        performUndo()
                    } label: {
                        Image(systemName: "arrow.uturn.backward")
                    }
                    .buttonStyle(.solidSecondaryCompact)
                    .disabled(!canUndo)
                    .keyboardShortcut("z", modifiers: .command)
                    .help("Undo")
                    .accessibilityLabel("Undo")
                    Button {
                        performRedo()
                    } label: {
                        Image(systemName: "arrow.uturn.forward")
                    }
                    .buttonStyle(.solidSecondaryCompact)
                    .disabled(!canRedo)
                    .keyboardShortcut("z", modifiers: [.command, .shift])
                    .help("Redo")
                    .accessibilityLabel("Redo")
                }
                // A quiet way to help, beside undo and redo. Help opens in its
                // own window, so it works with the editor open; reaching out
                // goes to the project's issue page.
                ToolbarItem(placement: .automatic) {
                    // Short, and allowed to give way: at its full length
                    // and fixed size it took the room the toolbar had, and
                    // macOS moved Undo and Redo out of sight into the
                    // overflow menu.
                    HStack(spacing: 4) {
                        Text("Need help or have a feature request?")
                            .foregroundStyle(.secondary)
                        Button("Open Help") { HelpGuideWindowController.shared.show() }
                            .buttonStyle(.link)
                        Text("or please")
                            .foregroundStyle(.secondary)
                        Link("reach out", destination: URL(string: "https://github.com/ryleighnewman/InputConfig/issues")!)
                    }
                    .font(.callout)
                    .lineLimit(1)
                    .padding(.leading, 6)
                    .help("Trouble connecting a device or need help? Open Help, or please reach out")
                    .accessibilityElement(children: .contain)
                }
                // Touchpad calibration button - only visible when a
                // touchpad-capable controller (DualSense / DS4) is connected.
                // Calibrators (touchpad, motion, quick zero, taps) live in the
                // Options of the rows they tune; nothing on the toolbar.
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button("Sort All Bindings") {
                            preSortSnapshot = preset.joysticks
                            withAnimation { preset.sortBindings() }
                            postSortSnapshot = preset.joysticks
                        }

                        // Only while nothing has changed since the sort:
                        // later, it rolled back every edit made after it.
                        if preSortSnapshot != nil, postSortSnapshot == preset.joysticks {
                            Button("Undo Sort") {
                                if let snapshot = preSortSnapshot {
                                    withAnimation { preset.joysticks = snapshot }
                                    preSortSnapshot = nil
                                }
                            }
                        }

                        Button("Copy all macros as text") { copyAllMacrosAsText() }
                            .disabled(macroRows.isEmpty)

                        Toggle("Scroll to Pressed Input", isOn: $scrollsToPressedInput)

                        Divider()
                        Menu("Convert Controller Type…") {
                            ForEach(ControllerType.allCases.filter { !$0.conversionTargets.isEmpty }) { source in
                                Menu("From \(source.displayName)") {
                                    ForEach(source.conversionTargets) { dest in
                                        Button("To \(dest.displayName)") {
                                            preset = ControllerType.convert(preset: preset, from: source, to: dest)
                                        }
                                    }
                                }
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .font(.callout.weight(.medium))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(Color.secondary.opacity(0.16), in: Capsule())
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("More: sort, undo sort, copy all macros as text, convert controller type")
                    .accessibilityLabel("More actions")
                    .accessibilityHint("Sort all bindings, undo sort, copy all macros as text, or convert controller type")
                }
            }
            .modifier(ClearToolbarBackdrop())
            .sheet(item: $editorSheet) { sheet in
                switch sheet {
                case .motionCalibration:
                    MotionCalibrationView()
                        .environmentObject(controllerService)
                        .glassBackground()
                case .tapCalibration:
                    TapCalibrationView()
                        .glassBackground(windowTint: 0.3)   // as translucent as the main window
                case .screenColors:
                    ScreenPixelsView()
                        .glassBackground()
                case .screenTexts:
                    ScreenTextsView()
                        .glassBackground()
                case .voicePhrases:
                    VoicePhrasesView()
                        .glassBackground()
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: ShowScreenColorsRequest.name)) { note in
                guard let request = note.object as? ShowScreenColorsRequest else { return }
                // Only the editor holding that row opens it; with no row named, any open editor.
                if let id = request.bindingID,
                   !preset.joysticks.contains(where: { $0.bindings.contains { $0.id == id } }) { return }
                present(.screenColors)
            }
            .onReceive(NotificationCenter.default.publisher(for: ShowScreenTextsRequest.name)) { note in
                guard let request = note.object as? ShowScreenTextsRequest else { return }
                if let id = request.bindingID,
                   !preset.joysticks.contains(where: { $0.bindings.contains { $0.id == id } }) { return }
                present(.screenTexts)
            }
            .onReceive(NotificationCenter.default.publisher(for: ShowVoicePhrasesRequest.name)) { note in
                guard let request = note.object as? ShowVoicePhrasesRequest else { return }
                if let id = request.bindingID,
                   !preset.joysticks.contains(where: { $0.bindings.contains { $0.id == id } }) { return }
                present(.voicePhrases)
            }
            #if DEBUG
            // `post inputconfig.debug.editorsheet tap|motion` opens one of
            // the editor's own sheets, so they can be captured from outside.
            .onReceive({ () -> NotificationCenter.Publisher in
                DebugHookRelay.shared.ensure("inputconfig.debug.editorsheet")
                return NotificationCenter.default.publisher(for: Notification.Name("inputconfig.debug.editorsheet"))
            }()) { note in
                switch (note.object as? String) ?? "" {
                case "tap": present(.tapCalibration)
                case "motion": present(.motionCalibration)
                default: break
                }
            }
            // `post inputconfig.debug.enrichrow <row number>` fills that row
            // of the first group, in memory only, with a combination the
            // engine really runs: a tap, a different action when held, a
            // double tap, and feedback. `enrichrow "macro <row number>"`
            // turns the same row into a macro instead, since a macro takes
            // the row over. Both exist so the Options panel can be captured
            // populated.
            .onReceive({ () -> NotificationCenter.Publisher in
                DebugHookRelay.shared.ensure("inputconfig.debug.enrichrow")
                return NotificationCenter.default.publisher(for: Notification.Name("inputconfig.debug.enrichrow"))
            }()) { note in
                enrichRowForCapture((note.object as? String) ?? "")
            }
            // `post inputconfig.debug.echocheck <tag>`: adds a line to
            // echocheck.txt saying whether every row and group last drew
            // itself from the preset as it is now. `groupwrite <name>`
            // renames the first group through the editor's own binding,
            // and `editorundo` is the editor's Undo.
            .onReceive({ () -> NotificationCenter.Publisher in
                DebugHookRelay.shared.ensure("inputconfig.debug.echocheck")
                return NotificationCenter.default.publisher(for: Notification.Name("inputconfig.debug.echocheck"))
            }()) { note in
                RowEcho.check(preset, tag: (note.object as? String) ?? "")
            }
            .onReceive({ () -> NotificationCenter.Publisher in
                DebugHookRelay.shared.ensure("inputconfig.debug.groupwrite")
                return NotificationCenter.default.publisher(for: Notification.Name("inputconfig.debug.groupwrite"))
            }()) { note in
                guard !preset.joysticks.isEmpty else { return }
                binding(for: 0).wrappedValue.tag = (note.object as? String) ?? ""
            }
            .onReceive({ () -> NotificationCenter.Publisher in
                DebugHookRelay.shared.ensure("inputconfig.debug.editorundo")
                return NotificationCenter.default.publisher(for: Notification.Name("inputconfig.debug.editorundo"))
            }()) { _ in
                performUndo()
            }
            #endif
            .alert("Calibrate motion first?",
                   isPresented: $pendingMotionCalibrationOffer) {
                Button("Calibrate now") {
                    present(.motionCalibration)
                }
                Button("Skip", role: .cancel) { }
            } message: {
                Text("You just scanned a gyroscope input. Without calibration, a still controller will still slowly drift the cursor. Run a 2-second calibration to set the resting zero.")
            }
            // Touchpad scan: a press and a tap feel the same under a finger, so
            // the person picks. Every option is offered; the ones the pad
            // actually reported are marked.
            .confirmationDialog(
                "Touchpad: which one?",
                isPresented: Binding(get: { pendingTouchpadChoice != nil },
                                     set: { if !$0 { pendingTouchpadChoice = nil } }),
                titleVisibility: .visible
            ) {
                if let seen = pendingTouchpadChoice {
                    let options: [InputEvent] = [
                        InputEvent.button(13),
                        InputEvent.touchpadGesture(.oneFingerTap),
                        InputEvent.touchpadGesture(.doubleTap),
                        InputEvent.touchpadGesture(.twoFingerTap),
                    ]
                    ForEach(options, id: \.serialized) { option in
                        let detected = seen.contains(where: { $0.serialized == option.serialized })
                        Button(detected ? String(localized: "\(touchpadOptionLabel(option)) (detected)") : touchpadOptionLabel(option)) {
                            pendingTouchpadChoice = nil
                            handleScannedInput(option)
                        }
                    }
                    Button("Cancel", role: .cancel) { pendingTouchpadChoice = nil }
                }
            } message: {
                Text("A press is the pad clicked down; a tap is a finger touching and lifting without a click; a double tap is two of those quickly. Pick the one this row should react to. For a double press, keep the press and turn on When double tapped, do something else under Extra actions in the row's Options.")
            }
            // Post-scan prompt for axis + touchpad inputs: offer to auto-wire
            // the matching mouse motion, or keep the input raw so the user
            // can choose an output manually. For touchpad inputs we also
            // surface a one-tap "Calibrate first" shortcut so the resulting
            // mouse motion uses the user's actual touchpad bounds.
            .confirmationDialog(
                pendingScanMapping?.event.displayName ?? String(localized: "Scanned input"),
                isPresented: Binding(
                    get: { pendingScanMapping != nil },
                    set: { newValue in
                        if newValue == false { pendingScanMapping = nil }
                    }
                ),
                titleVisibility: .visible
            ) {
                if let pending = pendingScanMapping {
                    Button("Auto-map to mouse motion") {
                        applyScanMapping(pending, kind: .mouse)
                        pendingScanMapping = nil
                    }
                    Button("Keep raw, I'll pick the output", role: .cancel) {
                        applyScanMapping(pending, kind: .raw)
                        pendingScanMapping = nil
                    }
                }
            } message: {
                if let pending = pendingScanMapping {
                    Text("Auto-map sends mouse motion in the matching direction. Keep raw to wire your own output (key, MIDI, macro, etc.).")
                }
            }
            .onReceive(NotificationCenter.default.publisher(
                for: PresetEditorView.debugStartScanNotification)) { _ in
                #if DEBUG
                if !preset.joysticks.isEmpty, !preset.joysticks[0].bindings.isEmpty {
                    startScan(joystickIndex: 0, bindingIndex: 0)
                }
                #endif
            }
            .overlay {
                if showingScanOverlay {
                    ScanOverlayView(
                        controllerService: controllerService,
                        onInputDetected: { event in
                            handleScannedInput(event)
                        },
                        onCancel: {
                            showingScanOverlay = false
                            controllerService.stopScanning()
                        },
                        onTouchpadChoice: { candidates in
                            showingScanOverlay = false
                            controllerService.stopScanning()
                            // The chord scan has no ambiguity to resolve.
                            if scanningModifier, let first = candidates.first {
                                handleScannedInput(first)
                            } else {
                                pendingTouchpadChoice = candidates
                            }
                        }
                    )
                }
            }
            // Honor a pending jump-to-binding when the editor first appears,
            // and also any time ContentView updates the target (e.g. the user
            // clicks another input on the Live Visualizer while the editor is
            // already open).
            .onAppear {
                if let target = pendingJump {
                    performJump(to: target, using: proxy, sheetOpening: true)
                }
            }
            .onChange(of: finderJump) { _, newValue in
                if let target = newValue {
                    performJump(to: target, using: proxy)
                }
            }
            .onChange(of: pendingJump) { _, newValue in
                if let target = newValue {
                    performJump(to: target, using: proxy)
                }
            }
            .onReceive(LiveRowLights.shared.pressed) { press in
                guard scrollsToPressedInput, !showingScanOverlay,
                      let id = Self.pressedRow(added: press.added, down: press.down, in: preset.joysticks)
                else { return }
                // No anchor: the list moves only as far as it takes to show
                // the row, and a row already in view stays where it is.
                withAnimation(editorReduceMotion ? nil : .smooth(duration: 0.45)) {
                    proxy.scrollTo(id)
                }
            }
            .onReceive(NotificationCenter.default.publisher(
                for: .inputConfigScrollToAutomation)) { _ in
                withAnimation(editorReduceMotion ? nil : .easeInOut(duration: 0.6)) {
                    proxy.scrollTo("editor-automation", anchor: .top)
                }
            }
            .onReceive(NotificationCenter.default.publisher(
                for: .inputConfigScrollToFirstBinding)) { note in
                // Scroll to the first binding's ID so the Options
                // disclosure is in view. preset.joysticks.first?.bindings.first
                // gives the row's id; ForEach in JoystickGroupView
                // applies .id(binding.id) so this resolves.
                // "top": the row near the top, so its Options open below it in view.
                let anchor: UnitPoint = (note.object as? String) == "top" ? UnitPoint(x: 0.5, y: 0.12) : .center
                if let firstID = preset.joysticks.first?.bindings.first?.id {
                    withAnimation(editorReduceMotion ? nil : .easeInOut(duration: 0.6)) {
                        proxy.scrollTo(firstID, anchor: anchor)
                    }
                }
            }
            }  // ScrollViewReader
        }
    }

    // MARK: - Jump-to-binding

    /// Locate the binding row matching the jump target's joystick + input
    /// and scroll/pulse it. Walks the joystick group first to honor the
    /// click's controller-of-origin, then falls back to *any* joystick
    /// group that binds the same input.
    /// Snapshot every motion-capable connected controller's current
    /// gyro+accel reading and save it as their new resting baseline.
    /// One-frame variant of the multi-second still-hold capture in
    /// MotionCalibrationView; intended for quick re-zero when the
    /// controller is already at rest.
    /// After the editor closes, the services go back to holding the
    /// running preset's regions (or the just-saved preset's, when it is the
    /// one running), so a preset edited while another runs never leaves its
    /// zones behind in the engine.
    /// Hold a cursor-tracking claim exactly while this preset has screen
    /// regions, so their rows light as the pointer moves.
    /// The editor's gesture rows, so each lights when its gesture is made,
    /// and its axis rows, so each lights at its own deadzone.
    /// The editor's live lights end with it.
    /// What `naming` reads from the controller service, folded into a
    /// string: each slot's name, the raw HID slots, and the Steam
    /// Controller slot. Battery and other per-second details stay out.
    private var namingKey: String {
        let names = controllerService.controllerNames.sorted { $0.key < $1.key }
            .map { "\($0.key):\($0.value)" }
        let raw = controllerService.rawHIDGamepadSlots.keys.sorted()
            .map { "\($0):\(controllerService.rawHIDGamepadSlots[$0]?.profile?.identifier ?? "")" }
        return (names + raw + ["steam:\(controllerService.steamControllerSlot.map(String.init) ?? "")"]).joined(separator: ",")
    }

    private var presetSearchBar: some View {
        PresetSearchBar(preset: preset, naming: { [controllerService, preset] g in
            let slots = controllerService.effectiveSlots(for: preset.joysticks)
            return controllerService.naming(forSlot: slots[g] ?? g, presetFamily: preset.buttonFamily)
        }, namingKey: namingKey,
        presetName: { [presetStore] id in presetStore.presets.first { $0.id == id }?.shownName }) { hit in
            finderJump = EditorJumpTarget(joystickIndex: hit.joystickIndex, inputSerialized: hit.inputSerialized,
                                          bindingID: hit.id)
        }
    }

    private func clearLiveEditorInputs() {
        controllerService.liveGestures = []
        controllerService.liveSequences = []
        controllerService.liveAxisRows = []
        controllerService.liveTakeoverZones = []
        controllerService.liveZoneRows = []
        // A deadzone slider's preview never outlives the editor (Cancel
        // would otherwise leave a running preset on the dragged value).
        MappingEngine.deadzonePreview = nil
        MappingEngine.deadzonePreviewPresetID = nil
    }

    private func updateLiveGestures() {
        // Deadzone previews from this editor apply to this preset only.
        MappingEngine.deadzonePreviewPresetID = preset.id
        let live = Self.liveRows(of: preset)
        controllerService.liveZoneRows = live.zoneRows
        controllerService.liveTakeoverZones = live.takeoverZones
        controllerService.liveAxisRows = live.axisRows
        controllerService.liveSequences = live.sequences
        controllerService.liveGestures = live.gestures
    }

    /// The five lists the live preview reads, in row order.
    struct LiveRows {
        var zoneRows: [GameControllerService.LiveZoneRow] = []
        var takeoverZones: [(key: Int, id: UUID, deadzone: Double, invert: Bool, rowID: UUID, modifiers: [String])] = []
        var axisRows: [GameControllerService.LiveAxisRow] = []
        var sequences: [GameControllerService.LiveSequence] = []
        var gestures: [GameControllerService.LiveGesture] = []
    }

    /// One walk of the rows fills all five. Each list was its own sweep
    /// that first copied every row of the preset, on every change.
    static func liveRows(of preset: Preset) -> LiveRows {
        var live = LiveRows()
        for group in preset.joysticks {
            for row in group.bindings {
                switch row.input.type {
                case .stickRegion:
                    guard let zone = row.input.stickRegionID else { break }
                    let deadzone = Double(row.deadzone ?? 0.25)
                    live.zoneRows.append(GameControllerService.LiveZoneRow(
                        id: row.id, key: row.input.index, zone: zone,
                        deadzone: deadzone, invert: row.invertAxis == true))
                    if row.zoneSharesStick == false {
                        live.takeoverZones.append((key: row.input.index, id: zone, deadzone: deadzone,
                                                   invert: row.invertAxis == true, rowID: row.id,
                                                   modifiers: row.modifiers.map(\.serialized)))
                    }
                case .axis:
                    live.axisRows.append(GameControllerService.LiveAxisRow(
                        id: row.id, index: row.input.index, direction: row.input.axisDirection,
                        deadzone: row.deadzone ?? MappingEngine.axisDefaultDeadzone(row), invert: row.invertAxis == true,
                        fullTravel: row.fullTravel == true, onlyInRegion: row.onlyInRegion))
                case .buttonSequence:
                    live.sequences.append(GameControllerService.LiveSequence(
                        input: row.input, windowMs: max(150, min(3000, row.gestureWindowMs ?? 600))))
                case .stickGesture:
                    live.gestures.append(GameControllerService.LiveGesture(
                        input: row.input, reach: max(0.3, min(1, row.gestureReach ?? 0.8)),
                        windowMs: row.gestureWindowMs ?? 600, flickMs: row.gestureFlickMs ?? 400,
                        invert: row.invertAxis == true))
                default:
                    break
                }
            }
        }
        return live
    }

    private func updateCursorTracking() {
        let wants = !preset.cursorRegions.isEmpty || !CursorRegionService.shared.regions.isEmpty
        if wants && !trackingCursor {
            CursorRegionService.shared.beginTracking()
            trackingCursor = true
        } else if !wants && trackingCursor {
            CursorRegionService.shared.endTracking()
            trackingCursor = false
        }
    }

    #if DEBUG
    /// See `inputconfig.debug.enrichrow`.
    private func enrichRowForCapture(_ spec: String) {
        let words = spec.split(separator: " ")
        let asMacro = words.first == "macro"
        guard let n = Int(words.last ?? ""), !preset.joysticks.isEmpty,
              preset.joysticks[0].bindings.indices.contains(n - 1) else { return }
        var row = preset.joysticks[0].bindings[n - 1]
        row.turboEnabled = nil
        row.repeatCount = nil
        if words.first == "clipboard" {
            // Poster 03: a clipboard button where every setting runs on the
            // same press. Command and C together copy; it fires only while
            // L1 is held too; holding pastes and a double tap selects all;
            // a rumble and a spoken "Done" on every press.
            let cmd = { (key: Int) in [OutputAction(type: .key, keyCode: 227), OutputAction(type: .key, keyCode: key)] }
            row.outputs = cmd(6)
            row.macroSteps = nil
            row.turboEnabled = nil
            row.repeatCount = nil
            row.holdOutputs = cmd(25)
            row.holdThresholdMs = 400
            row.doubleTapOutputs = cmd(4)
            row.doubleTapWindowMs = 300
            if let l1 = InputEvent.parse("btn 4") { row.setModifiers([l1]) }
            row.hapticEnabled = true
            row.hapticIntensity = 0.7
            row.speechEnabled = true
            row.speechText = "Done"
            preset.joysticks[0].bindings[n - 1] = row
            return
        }
        if words.first == "classic" {
            // Poster 03 as 1.5 showed it: the row's own outputs, Repeats
            // while held twice per press, a double tap that sends Return, a
            // two-step Command C macro, and "Copied" with a 70% rumble.
            row.turboEnabled = true
            row.repeatCount = 2
            row.repeatDelayMs = 100
            row.holdOutputs = nil
            row.holdThresholdMs = nil
            row.doubleTapOutputs = [OutputAction(type: .key, keyCode: 40)]
            row.doubleTapWindowMs = 300
            row.macroSteps = [
                MacroStep(action: OutputAction(type: .key, keyCode: 227), delayMs: 0, holdMs: 40),
                MacroStep(action: OutputAction(type: .key, keyCode: 6), delayMs: 30, holdMs: 40),
            ]
            row.hapticEnabled = true
            row.hapticIntensity = 0.7
            row.speechEnabled = true
            row.speechText = "Copied"
            preset.joysticks[0].bindings[n - 1] = row
            return
        }
        if words.first == "copy" {
            // A one-button copy: Command and C go down together, the copy
            // repeats while the button is held, and it says "Copied" with a
            // rumble. Repeating runs on its own, so no hold, double tap or
            // macro sits beside it.
            row.outputs = [OutputAction(type: .key, keyCode: 227), OutputAction(type: .key, keyCode: 6)]
            row.macroSteps = nil
            row.holdOutputs = nil
            row.holdThresholdMs = nil
            row.doubleTapOutputs = nil
            row.doubleTapWindowMs = nil
            row.tripleTapOutputs = nil
            row.turboEnabled = true
            row.hapticEnabled = true
            row.hapticIntensity = 0.7
            row.speechEnabled = true
            row.speechText = "Copied"
            preset.joysticks[0].bindings[n - 1] = row
            return
        }
        if asMacro {
            row.holdOutputs = nil
            row.holdThresholdMs = nil
            row.doubleTapOutputs = nil
            row.doubleTapWindowMs = nil
            row.tripleTapOutputs = nil
            row.macroSteps = [
                MacroStep(action: OutputAction(type: .key, keyCode: 227), delayMs: 0, holdMs: 40),
                MacroStep(action: OutputAction(type: .key, keyCode: 6), delayMs: 30, holdMs: 40),
            ]
        } else {
            row.macroSteps = nil
            row.holdOutputs = [OutputAction(type: .key, keyCode: 41)]
            row.holdThresholdMs = 400
            row.doubleTapOutputs = [OutputAction(type: .key, keyCode: 40)]
            row.doubleTapWindowMs = 300
        }
        row.hapticEnabled = true
        row.hapticIntensity = 0.7
        row.speechEnabled = true
        row.speechText = "Sent"
        preset.joysticks[0].bindings[n - 1] = row
    }
    #endif

    /// The pad a group actually reads, for its header: a motion group can
    /// fall back to another slot than its own number.
    private func groupControllerName(_ index: Int, readSlot: Int?) -> String {
        guard let slot = readSlot, slot != GameControllerService.noSlot else {
            return controllerService.controllerName(at: index)
        }
        return controllerService.controllerName(at: slot)
    }

    /// The running engine takes the draft after a short pause, so typing in
    /// a field or dragging a slider reloads once at the end, not every step.
    /// An edit that would leave nothing to run, or take away the pointer or the
    /// navigation keys the saved preset has, is held until Save: the engine
    /// keeps the last version that still had them, so Undo, Cancel and Save
    /// stay in reach from the controller.
    private func scheduleLiveApply() {
        let opened = preset
        liveApplyTask?.cancel()
        liveApplyTask = Task { @MainActor in
            var draft = opened
            try? await Task.sleep(for: .milliseconds(300))
            // regionsRestored: a Cancel with a number still being typed
            // commits it as the field goes, after the task was canceled.
            guard !Task.isCancelled, !regionsRestored, liveEngine.isRunning,
                  presetStore.activePresetId == draft.id else { return }
            // A held click is a drag in progress (a slider moved with the
            // stick); the reload would let go of it, so wait for the release.
            if InputSimulator.shared.holdsMouseButton {
                scheduleLiveApply()
                return
            }
            // Zones drawn while the editor is open live in the services until
            // Save; the reload loads the draft's lists into them, so take the
            // working set first or the new zones are wiped.
            if Preset.regionWorkingSetOwner == draft.id { draft.captureRegionsFromServices() }
            let saved = presetStore.presets.first(where: { $0.id == draft.id }) ?? draft
            if MappingEngine.draftKeepsWayOut(saved: saved, draft: draft) {
                if liveEngine.editorDraftHeld { liveEngine.editorDraftHeld = false }
                liveEngine.reload(with: draft)
            } else if !liveEngine.editorDraftHeld {
                liveEngine.editorDraftHeld = true
            }
        }
    }

    private func refusesScanFromOtherController(_ event: InputEvent, joystickIndex: Int) -> Bool {
        // Buttons, sticks and hats only: a group's motion and touchpad rows
        // go to the pad that has them, so a first gyro row scanned from a
        // DualSense next to an Xbox pad belongs there.
        let controllerTypes: Set<InputType> = [.button, .axis, .hat]
        guard controllerTypes.contains(event.type), let from = controllerService.lastScanSlot else { return false }
        let rowSlot = controllerService.effectiveSlots(for: preset.joysticks)[joystickIndex] ?? joystickIndex
        guard rowSlot != from, controllerService.controllerDetails[rowSlot] != nil else { return false }
        return true
    }

    /// A new group, announced by the number its header shows (from 0).
    private func addInputDevice() {
        withAnimation {
            preset.joysticks.append(JoystickMapping(tag: ""))
        }
        let index = preset.joysticks.count - 1
        AccessibilityNotification.Announcement(String(localized: "Input device \(index) added")).post()
    }

    private func restoreRunningPresetRegions(savedDraft: Preset? = nil) {
        regionsRestored = true
        liveApplyTask?.cancel()
        liveEngine.editorDraftHeld = false
        // Closed without saving: the engine, which followed the draft, goes
        // back to the saved preset, and starts it again if an edit stopped it.
        if savedDraft == nil, let saved = presetStore.presets.first(where: { $0.id == preset.id }) {
            if liveEngine.isRunning {
                liveEngine.reload(with: saved)
            } else if runningAtOpen, presetStore.activePresetId == saved.id {
                // Asked of the library as well as the flag: a stop that
                // came while the sheet was already closing never reached
                // the flag, and the preset just stopped started again.
                MenuBarController.activate(saved, store: presetStore, engine: liveEngine, background: true)
            }
        }
        if let running = presetStore.presets.first(where: { $0.isActive }) {
            if let savedDraft, savedDraft.id == running.id {
                savedDraft.applyRegionsToServices()
            } else {
                running.applyRegionsToServices()
            }
        } else if let savedDraft {
            savedDraft.applyRegionsToServices()
        } else if let stored = presetStore.presets.first(where: { $0.id == preset.id }) {
            // Discarded with nothing running: the working set goes back to
            // the saved regions. Left holding the discarded draft, the
            // touchpad sheet opened later saved it into the preset.
            stored.applyRegionsToServices()
        }
    }

    private func quickZeroGyro() {
        var count = 0
        var moving = 0
        // Through the service's re-zero: it averages the recent gyro
        // samples and only stores a zero from a pad that is still. One raw
        // sample, taken whatever the pad was doing, stored the noise or
        // the movement as rest.
        for slot in controllerService.connectedControllers.indices {
            guard controllerService.rezeroMotion(slot: slot) else { continue }
            if controllerService.lastRezeroStoredZero { count += 1 } else { moving += 1 }
        }
        quickZeroToastMessage = count == 0 && moving == 0
            ? String(localized: "No motion-capable controller connected")
            : count == 0
                ? String(localized: "The controller was moving. Hold it still and try again")
                : count == 1 ? String(localized: "Gyro zeroed on 1 controller")
                             : String(localized: "Gyro zeroed on \(count) controllers")
        showQuickZeroToast = true
        quickZeroToastToken &+= 1
        let token = quickZeroToastToken
        // The toast is a transient overlay VoiceOver would otherwise miss.
        // Announce the same message so the outcome reaches VoiceOver users.
        AccessibilityNotification.Announcement(quickZeroToastMessage).post()
        // A failure stays up long enough to find and read at a high zoom.
        let failed = count == 0
        DispatchQueue.main.asyncAfter(deadline: .now() + (failed ? 8.0 : 2.0)) {
            // Not an earlier toast's timer cutting this one short.
            if token == quickZeroToastToken { showQuickZeroToast = false }
        }
    }

    /// What a Scan does to the row it fills: the new input, and the rules
    /// for leaving the old one, the same as picking a type from the menu.
    static func applyScannedInput(_ event: InputEvent, to row: inout BindingModel) {
        var scanned = event
        let previous = row.input
        // A knob scanned onto a row that already reads a knob keeps how the
        // row reads it (Switch, Dial or Turn, its direction and step): the
        // built-in MIDI decks' Turn pairs both became Switch rows.
        if scanned.type == .midi, previous.type == .midi, scanned.midiKind == previous.midiKind,
           scanned.midiKind == .cc || scanned.midiKind == .pitchBend {
            scanned.midiCCMode = previous.midiCCMode
            // A pitch bend keeps the way it was just bent.
            if scanned.midiKind == .cc { scanned.axisDirection = previous.axisDirection }
            scanned.midiTurnStep = previous.midiTurnStep
        }
        row.input = scanned
        // Not its own chord too: "A while holding A" silenced the plain A row,
        // which the chord scan refuses.
        let kept = row.modifiers.filter { $0.serialized != scanned.serialized }
        if kept.count != row.modifiers.count { row.setModifiers(kept) }
        if scanned.type != previous.type {
            BindingRowView.clearOptionsWithoutControls(&row)
        }
        // Another control: Block and Only while held belonged to the old
        // one (a Button 4 row with Block scanned onto W held W back from
        // every app, with no toggle shown), and a one-shot has no hold.
        // The whole input: a left click scanned onto a wheel notch has the
        // same type and number, and kept its held action.
        if scanned.serialized != previous.serialized {
            row.forgetInputBoundOptions()
            BindingRowView.clearHoldIfOneShot(&row)
        }
        // The scanned direction is the one the control really moved, so an
        // Invert left from before would make the row answer the other way.
        if [.axis, .motion, .touchpad].contains(scanned.type) {
            row.invertAxis = nil
        }
        // A MIDI row has no Second control box: a chord left from another
        // row could not be seen or removed. A key or mouse row has one.
        if scanned.type == .midi {
            row.setModifiers([])
        }
        // A MIDI row has no Invert or Deadzone controls, so what an earlier
        // stick or trigger set there is cleared rather than kept unseen.
        if scanned.type == .midi || scanned.type == .touchpad, previous.type == .axis {
            row.variableSensitivity = nil
            row.rampMs = nil
        }
        if scanned.type == .midi, previous.type != .midi {
            row.invertAxis = nil
            row.deadzone = nil
            row.outerDeadzone = nil
            row.sensitivityCurve = nil
        }
    }

    /// Save and close, asking first about macro lines that cannot be
    /// written without a yes: a line with a problem, a line that opens or
    /// types something, or lines over steps changed in the List view since.
    private func saveAndClose() {
        // Every reason per pane; the panes that can be written with a yes,
        // and the ones that cannot at all (a line with a problem), which
        // are named and left out whatever is chosen.
        var askable: [(row: BindingModel, pane: EditorInlineEdit.HeldPane)] = []
        var lines: [String] = []
        for (row, pane) in EditorInlineEdit.heldPanes(in: preset) {
            switch pane.wait(row) {
            case .clean: continue
            case .needsYes(let reasons): askable.append((row, pane)); lines += reasons
            case .blocked(let why): lines.append(why)
            }
        }
        if !lines.isEmpty {
            let alert = NSAlert()
            alert.messageText = String(localized: "Some macro lines are not applied yet")
            alert.informativeText = lines.joined(separator: "\n\n")
            let canApply = !askable.isEmpty
            if canApply { alert.addButton(withTitle: String(localized: "Apply Them and Save")) }
            alert.addButton(withTitle: String(localized: "Save Without Them"))
            alert.addButton(withTitle: String(localized: "Keep Editing"))
            let answer = alert.runModal()
            let apply = canApply && answer == .alertFirstButtonReturn
            let without = answer == (canApply ? .alertSecondButtonReturn : .alertFirstButtonReturn)
            guard apply || without else { return }
            if apply {
                for (row, pane) in askable {
                    guard let change = pane.write(row, true) else { continue }
                    EditorInlineEdit.apply(change, to: row.id, in: &preset)
                }
            }
        }
        commitFieldsThen {
            // Zones drawn while editing live in the services;
            // take them into the preset so they save with it.
            recordHistory()
            preset.captureRegionsFromServices()
            EditorHistory.keep(undoStack, savedAs: preset, store: presetStore)
            onSave(preset)
            restoreRunningPresetRegions(savedDraft: preset)
            dismiss()
        }
    }

    /// Ends text editing first, so a number typed into a field and not yet
    /// committed with Return or Tab is in the preset when it saves.
    private func commitFieldsThen(_ work: @escaping () -> Void) {
        // A section name still being typed is written first: its own
        // commit waits for the focus change, after the save had run.
        EditorInlineEdit.commitField()
        EditorInlineEdit.commitPanes(in: &preset)
        NSApp.keyWindow?.makeFirstResponder(nil)
        DispatchQueue.main.async(execute: work)
    }

    private var hasTapRows: Bool {
        preset.joysticks.contains { $0.bindings.contains { $0.input.type == .chassisTap } }
    }

    /// Whether rows read the Mac's keyboard and its mouse.
    private var keyboardMouseRows: [Bool] {
        let types = preset.joysticks.flatMap(\.bindings).map(\.input.type)
        return [types.contains(.extKey) || types.contains(.keySequence), types.contains(.extMouse)]
    }

    private static let externalHold = "editor"

    /// Keys and mouse buttons light their rows while the editor is open,
    /// preset running or not: the keyboard and mouse are only listened to
    /// while something asks, and nothing asked while editing, so a row
    /// whose key was just scanned stayed dark when the key was pressed.
    private func updateKeyboardMouseMonitor() {
        let rows = keyboardMouseRows
        if rows.contains(true) {
            ExternalInputDeviceService.shared.retain(Self.externalHold, mouse: rows[1], keyboard: rows[0])
        } else {
            ExternalInputDeviceService.shared.release(Self.externalHold)
        }
    }

    private func updateTapSensor() {
        if hasChassisTapSensor && hasTapRows {
            ChassisTapService.shared.retain("editor")
        } else {
            ChassisTapService.shared.release("editor")
        }
    }

    /// The row a press scrolls the list to: the first row in an open group,
    /// on a button, stick, trigger or D-pad direction, that the press just
    /// lit. Keys, the mouse and motion are left out: typing, moving the
    /// pointer or scrolling the list would move the list themselves.
    static func pressedRow(added: Set<String>, down: Set<String>, in groups: [JoystickMapping]) -> UUID? {
        let kinds: Set<InputType> = [.button, .axis, .hat]
        for group in groups where group.isExpanded {
            for row in group.bindings where kinds.contains(row.input.type) {
                let key = row.input.serialized
                guard added.contains(key) || added.contains("!" + key)
                        || added.contains(GameControllerService.axisRowKey(row.id)) else { continue }
                if LiveRowLights.RowLight(row, in: group.bindings, inputKey: key).isLit(down) { return row.id }
            }
        }
        return nil
    }

    /// One smooth sequence: let the sheet finish sliding in (scrolling
    /// during the slide is what stuttered), glide the row to the middle,
    /// then light it once it has arrived and hold the light long enough to
    /// find it.
    private func performJump(to target: EditorJumpTarget, using proxy: ScrollViewProxy, sheetOpening: Bool = false) {
        if target.action == .addScreenRegion {
            addScreenRegionRow(group: target.joystickIndex, using: proxy, sheetOpening: sheetOpening)
            return
        }
        if case .showZones(let part) = target.action, !preset.joysticks.isEmpty {
            let g = min(max(target.joystickIndex, 0), preset.joysticks.count - 1)
            preset.joysticks[g].isExpanded = true
            // Once the sheet has slid in and the group is built.
            DispatchQueue.main.asyncAfter(deadline: .now() + (sheetOpening ? 0.7 : 0.05)) {
                ShowZonesRequest(groupIndex: g, part: part).post()
            }
            return
        }
        guard let bindingID = locateBindingID(for: target) else { return }
        // A collapsed group has no rows to scroll to; open it first.
        if let g = preset.joysticks.firstIndex(where: { $0.bindings.contains { $0.id == bindingID } }),
           !preset.joysticks[g].isExpanded {
            preset.joysticks[g].isExpanded = true
        }
        jumpToken &+= 1
        let token = jumpToken
        pulsingBindingID = nil
        revealBindingID = bindingID
        // On open, after the sheet has slid in and its rows are all built
        // (the group builds them in batches just after the slide).
        let settle = sheetOpening ? 0.6 : 0.05
        DispatchQueue.main.asyncAfter(deadline: .now() + settle) {
            guard token == jumpToken else { return }
            withAnimation(editorReduceMotion ? nil : .smooth(duration: 0.55)) {
                proxy.scrollTo(bindingID, anchor: .center)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + settle + 0.4) {
            guard token == jumpToken else { return }
            pulsingBindingID = bindingID
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + settle + 0.4 + 2.2) {
            guard token == jumpToken, pulsingBindingID == bindingID else { return }
            pulsingBindingID = nil
        }
    }

    /// The visualizer's "Draw a screen region": a Screen region row in the
    /// slot's group, scrolled to and lit, then the drawing sheet; when the
    /// sheet closes, the row takes the first region it does not have yet.
    private func addScreenRegionRow(group: Int, using proxy: ScrollViewProxy, sheetOpening: Bool) {
        if preset.joysticks.isEmpty { preset.joysticks.append(JoystickMapping(tag: "", bindings: [])) }
        let g = min(max(group, 0), preset.joysticks.count - 1)
        var row = BindingModel(input: InputEvent(type: .cursorRegion, index: 0), outputs: [])
        row.section = "Screen regions"
        preset.joysticks[g].bindings.append(row)
        preset.joysticks[g].isExpanded = true
        regionRowAwaitingRegion = row.id
        regionsBeforeDrawing = Set(CursorRegionService.shared.allRegions().map(\.id))
        performJump(to: EditorJumpTarget(joystickIndex: g, inputSerialized: row.input.serialized, bindingID: row.id),
                    using: proxy, sheetOpening: sheetOpening)
        // Drawn in the group's Regions section, on the screen, right here.
        DispatchQueue.main.asyncAfter(deadline: .now() + (sheetOpening ? 0.9 : 0.5)) {
            ShowZonesRequest(bindingID: row.id, part: .screen).post()
        }
    }

    /// The first screen region drawn after "Draw a screen region" goes to
    /// the row that waits for it.
    private func attachDrawnRegion() {
        guard let rowID = regionRowAwaitingRegion else { return }
        // The row got a region another way (its own menu): the wait is over,
        // or the next region drawn for another row replaced its choice.
        if preset.joysticks.contains(where: { $0.bindings.contains { $0.id == rowID && $0.input.cursorRegionID != nil } }) {
            regionRowAwaitingRegion = nil
            return
        }
        guard let region = CursorRegionService.shared.allRegions().first(where: { !regionsBeforeDrawing.contains($0.id) })
        else { return }
        regionRowAwaitingRegion = nil
        for g in preset.joysticks.indices {
            if let i = preset.joysticks[g].bindings.firstIndex(where: { $0.id == rowID }) {
                preset.joysticks[g].bindings[i].input.cursorRegionID = region.id
            }
        }
    }

    private func locateBindingID(for target: EditorJumpTarget) -> UUID? {
        if let id = target.bindingID,
           preset.joysticks.contains(where: { $0.bindings.contains { $0.id == id } }) {
            return id
        }
        // 1) Prefer a binding in the joystick group that matches the
        // visualizer's controller slot.
        if target.joystickIndex < preset.joysticks.count {
            let group = preset.joysticks[target.joystickIndex]
            if let hit = group.bindings.first(where: { $0.input.serialized == target.inputSerialized }) {
                return hit.id
            }
        }
        // 2) Fall back: search every joystick for any binding that matches.
        for group in preset.joysticks {
            if let hit = group.bindings.first(where: { $0.input.serialized == target.inputSerialized }) {
                return hit.id
            }
        }
        return nil
    }

    // MARK: - Header

    /// Features added to this preset's built-in since it was made, one line
    /// each: what it is, Add and No Thanks. Add is an edit like any other.
    @ViewBuilder
    private var builtInUpdateOffers: some View {
        let offers = BuiltInUpdate.offers(for: preset).filter { !declinedUpdates.contains($0.id) }
        let added = BuiltInUpdate.all.filter { addedUpdates.contains($0.id) && $0.isApplied(preset) }
        if !offers.isEmpty || !added.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(offers) { u in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Image(systemName: "sparkles")
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(u.title).font(.callout.weight(.semibold))
                            Text(u.detail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 12)
                        Button("No Thanks") {
                            BuiltInUpdate.decline(u, for: preset)
                            declinedUpdates.insert(u.id)
                            AccessibilityNotification.Announcement(String(localized: "Not added: \(u.title)")).post()
                        }
                        .buttonStyle(.solidSecondaryCompact)
                        Button("Add") { addBuiltInUpdate(u) }
                            .buttonStyle(.solidCompact)
                    }
                    .accessibilityElement(children: .contain)
                }
                ForEach(added) { u in
                    Label(String(localized: "Added: \(u.title). Undo takes it out; Save keeps it."), systemImage: "checkmark.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    /// Only the update's rows and regions: the regions go where the region
    /// editors hold them until Save, so Undo takes both back as one step.
    private func addBuiltInUpdate(_ u: BuiltInUpdate) {
        let regions = u.apply(&preset)
        BuiltInUpdate.markSeen([u.id], on: &preset)
        // The rows are the shipped ones now, so the text describing them is
        // too. Not when the person's own row was kept in place of a shipped
        // one (their X row on Macros & Turbo): the tag then named a typed
        // macro the copy does not have.
        let shipped = ExamplePresets.byName[preset.name].map {
            PresetStore.matchesShipped(preset, $0, builtInFolder: preset.groupID, exact: true)
        } ?? false
        if shipped {
            PresetStore.refreshShippedNotes(&preset)
            PresetStore.refreshShippedTags(&preset)
        }
        for (key, list) in regions {
            if Preset.regionWorkingSetOwner == preset.id {
                for r in list { StickRegionService.shared.upsert(r, stickIndex: key) }
            } else {
                preset.stickRegions["\(key)", default: []] += list
            }
        }
        addedUpdates.insert(u.id)
        AccessibilityNotification.Announcement(String(localized: "Added: \(u.title). Undo takes it out; Save keeps it.")).post()
    }

    /// Activate and Emergency Stop live once, in a layer over the scroll
    /// view and the top row (floatingRunButtons). The header and the top row
    /// hold only invisible stand-ins of the same size; the stand-in for the
    /// current state is the matched geometry's source, so the one real pair
    /// follows the header as it scrolls and slides up into the top row (and
    /// back) when the header collapses. Two real copies cross-faded before:
    /// the header's slid up under the top row's glass while the top row's
    /// faded in, and the two words showed through each other mid-move.
    private func runButtonSlots(inTopRow: Bool) -> some View {
        let current = inTopRow == headerCollapsed
        let activate = runActivateButton(announces: false)
            .hidden()
            .matchedGeometryEffect(id: "activate", in: headerMorph, isSource: current)
        let stop = PresetDetailView.EmergencyStopHeaderButton(presetStore: presetStore)
            .hidden()
            .matchedGeometryEffect(id: "emergencyStop", in: headerMorph, isSource: current)
        // In the top row Activate takes the corner, with Emergency Stop to
        // its left; in the header Activate is on top.
        return Group {
            if inTopRow {
                HStack(spacing: 8) { stop; activate }
            } else {
                VStack(spacing: 8) { activate; stop }
            }
        }
        .fixedSize()
        .disabled(true)
        .accessibilityHidden(true)
    }

    private func runActivateButton(announces: Bool) -> some View {
        EditorRunBanner(presetID: preset.id, runnable: preset.isRunnable, part: .button, announces: announces) {
            onToggleActive?(preset)
            // Started from here: run the draft, not the saved copy,
            // once the engine is up.
            scheduleLiveApply()
        }
        .equatable()
    }

    /// Whether any row holds a key back from the Mac, for the line that
    /// says so under the search.
    private var blocksKeys: Bool {
        !MappingEngine.keyBlockChords(in: preset).isEmpty
    }

    /// The keyboard line under the search: whether this preset's keys
    /// also reach the Mac, a way to block or unblock all of them at once,
    /// and the row that gives the keyboard back while it runs, or a way
    /// to add one. Shown for any preset with a key that can be blocked.
    @ViewBuilder
    private var keyBlockingLine: some View {
        let count = MappingEngine.keyBlockingCount(in: preset)
        let blocks = blocksKeys
        if count.can > 0 || blocks {
            Label {
                // On one line when it fits, the links under the words
                // when it does not.
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: 14) {
                        keyBlockingWords(blocks: blocks)
                        keyBlockingLinks(count: count, blocks: blocks)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        keyBlockingWords(blocks: blocks).fixedSize(horizontal: false, vertical: true)
                        HStack(alignment: .firstTextBaseline, spacing: 14) {
                            keyBlockingLinks(count: count, blocks: blocks)
                        }
                    }
                }
            } icon: {
                Image(systemName: "keyboard")
            }
            .font(.callout)
            .foregroundStyle(.secondary)
        }
    }

    private func keyBlockingWords(blocks: Bool) -> Text {
        blocks
            ? Text("This preset blocks the own action of some keys while it runs, so they do not also type.")
            : Text("The keys in this preset also do their own actions on the Mac.")
    }

    @ViewBuilder
    private func keyBlockingLinks(count: (can: Int, blocked: Int), blocks: Bool) -> some View {
        if blocks {
            if let at = MappingEngine.pauseRow(in: preset) {
                let row = preset.joysticks[at.group].bindings[at.row]
                let slots = controllerService.effectiveSlots(for: preset.joysticks)
                let names = controllerService.naming(forSlot: slots[at.group] ?? at.group, presetFamily: preset.buttonFamily)
                let input = ButtonNames.inputName(row.input, family: names.family, model: names.model)
                Button {
                    finderJump = EditorJumpTarget(joystickIndex: at.group, inputSerialized: row.input.serialized, bindingID: row.id)
                } label: {
                    Text("\(input) gives the keyboard back at a press.")
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.accentColor)
                .hoverHelp("Shows this row in the editor")
            } else if let key = MappingEngine.freePauseKey(in: preset), count.can > 0 {
                Button("Add a pause key") { addPauseRow() }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.accentColor)
                    .hoverHelp("Adds a row on \(KeyCodeMap.name(for: key)) with Pause / Resume Outputs: a press gives the keyboard back to the Mac, and another carries on.")
            }
        }
        if count.blocked < count.can {
            Button("Block the keys' own actions") { setKeyBlocking(true, keys: count.can) }
                .buttonStyle(.plain)
                .foregroundStyle(Color.accentColor)
        }
        if count.blocked > 0 {
            Button("Let the keys do their own actions too") { setKeyBlocking(false, keys: count.can) }
                .buttonStyle(.plain)
                .foregroundStyle(Color.accentColor)
        }
    }

    private func setKeyBlocking(_ on: Bool, keys: Int) {
        preset = MappingEngine.settingKeyBlocking(on, in: preset)
        AccessibilityNotification.Announcement(on
            ? String(localized: "Blocking the own action of \(keys) keys")
            : String(localized: "Keys do their own actions again")).post()
    }

    /// Adds the row that gives the keyboard back, and shows it.
    private func addPauseRow() {
        guard let added = MappingEngine.addingPauseRow(
            to: preset, note: String(localized: "Gives the keyboard back to the Mac so you can type. Press again to carry on.")) else { return }
        preset = added.preset
        AccessibilityNotification.Announcement(String(localized: "Pause row added on \(KeyCodeMap.name(for: added.key))")).post()
        let target = EditorJumpTarget(joystickIndex: added.group, inputSerialized: InputEvent.extKey(hidCode: added.key).serialized,
                                      bindingID: added.rowID)
        // Once the new row is in the list.
        DispatchQueue.main.async { finderJump = target }
    }

    /// Whether any row sends a virtual controller, for its line under the
    /// search.
    private var sendsVirtualController: Bool {
        preset.joysticks.contains { $0.bindings.contains(where: MappingEngine.pressesVirtualController) }
    }

    private var sendsMIDI: Bool {
        preset.joysticks.contains { g in
            g.bindings.contains { b in
                (b.outputs + (b.holdOutputs ?? []) + (b.doubleTapOutputs ?? []) + (b.tripleTapOutputs ?? [])
                    + (b.macroSteps?.map(\.action) ?? [])).contains { $0.type.isMIDI }
            }
        }
    }

    /// The top row, and the run buttons above it and above the rows.
    /// The preset is made for, or reads, a PlayStation pad with a light
    /// bar (DualSense, DualSense Edge, DualShock 4).
    private var presetUsesLightBarPad: Bool {
        let models: Set<ControllerModelID> = [.dualSense, .dualSenseEdge, .dualShock4]
        if preset.buttonFamily == .playstation { return true }
        if preset.joysticks.contains(where: { g in g.controllerModel.map { models.contains(ControllerModelID($0).base) } ?? false }) { return true }
        // The Access controller reports a DualSense name and has no light bar.
        return controllerService.connectedControllers.contains { c in
            let n = ((c.vendorName ?? "") + " " + c.productCategory).lowercased()
            return (n.contains("dualsense") || n.contains("dualshock"))
                && ControllerTypeDetector.detect(c) != .accessController
        }
    }

    /// Per-preset Automation: cursor and gaming utilities, and an app to
    /// open on activation. Laid beside the last group's Regions card.
    private var automationCard: some View {
        // Another preset running is not this one: its note said On now.
        automationCard(live: engineRunning && presetStore.activePresetId == preset.id,
                       playStation: presetUsesLightBarPad)
    }

    private func automationCard(live: Bool, playStation: Bool) -> some View {
        EditorAutomationCard(automation: $preset.automation, value: preset.automation,
                             isLive: live, usesPlayStation: playStation)
            .equatable()
    }

    /// One device group, in a shell that compares what the group shows, so
    /// an edit elsewhere (another group, the header, Undo's state, the top
    /// row collapsing on scroll, a toast) does not run the group and every
    /// one of its rows again. The closures act on the editor's state by
    /// index, so the ones from an earlier pass do the same thing.
    private func groupShell(_ index: Int, readSlot: Int?,
                            presetChoices: [(id: UUID, name: String)], presetChoicesVersion: Int,
                            namesVersion: Int, automationLive: Bool, automationPlayStation: Bool) -> some View {
        let joystick = preset.joysticks[index]
        let isLast = index == preset.joysticks.count - 1
        let controllerName = groupControllerName(index, readSlot: readSlot)
        let revealAll = revealBindingID.map { id in
            (preset.joysticks.firstIndex { $0.bindings.contains { $0.id == id } } ?? -1) > index
        } ?? false
        let feel: (left: Int, right: Int) = (preset.triggerFeelLeft ?? 0, preset.triggerFeelRight ?? 0)
        let group = JoystickGroupView(
            source: UntrackedBinding(binding(for: index)),
            joystickIndex: index,
            controllerName: controllerName,
            onAddBinding: { addBinding(to: index) },
            onRemoveBinding: { bindIdx in removeBinding(at: bindIdx, from: index) },
            onDuplicateBinding: { bindIdx in duplicateBinding(at: bindIdx, in: index) },
            onScanInput: { bindIdx in startScan(joystickIndex: index, bindingIndex: bindIdx) },
            onScanModifierInput: { bindIdx, slot in startScan(joystickIndex: index, bindingIndex: bindIdx, forModifier: true, modifierSlot: slot) },
            onSortBindings: { sortBindings(in: index) },
            onDuplicate: { duplicateJoystick(at: index) },
            onRemoveJoystick: { removeJoystick(at: index) },
            pulsingBindingID: pulsingBindingID,
            focusBindingID: focusBindingID,
            revealThrough: revealBindingID,
            revealAll: revealAll,
            resolvedSlot: readSlot,
            standInPadName: { controllerService.standInPadName(forGroup: index, in: preset.joysticks) },
            besideRegions: isLast ? AnyView(automationCard(live: automationLive, playStation: automationPlayStation)) : nil,
            // Plain values so the row views stay free of
            // store subscriptions; used by the App Action
            // output's target-preset picker.
            availablePresets: presetChoices,
            presetsVersion: presetChoicesVersion,
            namesVersion: namesVersion,
            triggerFeel: feel,
            onSetTriggerFeel: { left, level in
                let value = level == 0 ? nil : level
                if left { preset.triggerFeelLeft = value } else { preset.triggerFeelRight = value }
            }
        )
        return EditorGroupShell(
            group: group, snapshot: joystick, index: index, controllerName: controllerName,
            pulsingBindingID: pulsingBindingID, focusBindingID: focusBindingID,
            revealThrough: revealBindingID, revealAll: revealAll, resolvedSlot: readSlot,
            presetsVersion: presetChoicesVersion, namesVersion: namesVersion,
            triggerFeelLeft: feel.left, triggerFeelRight: feel.right,
            automation: isLast ? preset.automation : nil,
            automationLive: isLast && automationLive, automationPlayStation: isLast && automationPlayStation)
            .equatable()
    }

    private var topLayers: some View {
        ZStack(alignment: .top) {
            collapsedTopRow
            floatingRunButtons
        }
    }

    /// The one real pair, placed on whichever stand-in is current. Clipped
    /// to the scroll view, so in the header it leaves at the top edge the
    /// way the header does.
    private var floatingRunButtons: some View {
        ZStack(alignment: .topLeading) {
            runActivateButton(announces: true)
                .fixedSize()
                .matchedGeometryEffect(id: "activate", in: headerMorph, properties: .position, isSource: false)
            PresetDetailView.EmergencyStopHeaderButton(presetStore: presetStore)
                .fixedSize()
                .matchedGeometryEffect(id: "emergencyStop", in: headerMorph, properties: .position, isSource: false)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .clipped()
    }

    /// The top row the header becomes once scrolled away: the editor's
    /// title where it always is, the preset's name in the middle, and the
    /// run buttons side by side on the right, on the editor's own glass.
    private var collapsedTopRow: some View {
        ZStack {
            HStack(spacing: 12) {
                Text("Edit Bindings & Mappings")
                    .font(.headline)
                    .opacity(headerCollapsed ? 1 : 0)
                Spacer(minLength: 12)
                runButtonSlots(inTopRow: true)
            }
            Text(ShippedText.t(preset.name))
                .font(.headline)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: 360)
                .opacity(headerCollapsed ? 1 : 0)
                .offset(y: headerCollapsed ? 0 : 8)
        }
        .padding(.leading, 20)
        // The row spans the scroll bar too; the buttons end where the
        // header's did, over the rows' right edge.
        .padding(.trailing, 20 + (NSScroller.preferredScrollerStyle == .legacy
                                  ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) : 0))
        .padding(.vertical, 10)
        .background(
            VisualEffectBackground()
                .overlay(Color(nsColor: .windowBackgroundColor).opacity(0.62))
                .opacity(headerCollapsed ? 1 : 0)
        )
        .allowsHitTesting(headerCollapsed)
        .accessibilityElement(children: .contain)
        .accessibilityHidden(!headerCollapsed)
    }

    private var headerSection: some View {
        // A grid, so the label column is as wide as its longest label in
        // every language ("Étiquette :", "Клавиша:") and the fields line up.
        Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 12) {
            GridRow {
                Text("Name:")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize()
                    .gridColumnAlignment(.trailing)
                DraftTextField(.shipped($preset.name)) { text in
                    TextField("Preset Name", text: text)
                        .voiceNames("Name", "Preset Name")
                        .textFieldStyle(.roundedBorder)
                        .focused($focusedHeaderField, equals: .name)
                }
            }
            GridRow {
                Text("Tag:")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize()
                DraftTextField(.shipped($preset.tag)) { text in
                    TextField("Tag / Description", text: text)
                        .voiceNames("Tag", "Tag / Description")
                        .textFieldStyle(.roundedBorder)
                        .focused($focusedHeaderField, equals: .tag)
                }
            }
            GridRow {
                Text("Key:")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize()
                HStack(spacing: 8) {
                    if let spec = preset.activateHotKey {
                        HotKeyRecorderField(spec: spec, label: "Preset shortcut", voiceName: "Key") { new in
                            preset.activateHotKey = new
                            // Said, with a clash, since the warning beside it
                            // is only drawn.
                            let said = PresetHotKeyService.conflicts(for: new, excluding: preset.id, in: presetStore.presets)
                                ? String(localized: "Preset shortcut set to \(new.spokenString). Another shortcut already uses it.")
                                : String(localized: "Preset shortcut set to \(new.spokenString)")
                            AccessibilityNotification.Announcement(said).post()
                        }
                        // Undo and Redo change the chord from outside; the
                        // field follows (onChange inside), not rebuilt, so
                        // focus stays on it.
                        Button("Remove") {
                            preset.activateHotKey = nil
                            AccessibilityNotification.Announcement(String(localized: "Preset shortcut removed")).post()
                        }
                            .buttonStyle(.plain)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        if PresetHotKeyService.conflicts(for: spec, excluding: preset.id,
                                                         in: presetStore.presets) {
                            Label("Another shortcut already uses this", systemImage: "exclamationmark.triangle.fill")
                                .font(.callout)
                                .foregroundStyle(.orange)
                        } else if PresetHotKeyService.shared.failed.contains(preset.id),
                                  preset.activateHotKey == presetStore.presets.first(where: { $0.id == preset.id })?.activateHotKey {
                            Label("Another app already uses this shortcut", systemImage: "exclamationmark.triangle.fill")
                                .font(.callout)
                                .foregroundStyle(.orange)
                        } else {
                            Text("Switches to this preset from anywhere. Press it again to stop.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Button("Add a shortcut") {
                            let spec = HotKeySpec(keyCode: UInt32(kVK_ANSI_1),
                                                  modifiers: UInt32(controlKey | optionKey | cmdKey))
                            preset.activateHotKey = spec
                            // Said: a live, system-wide chord was just set.
                            let said = PresetHotKeyService.conflicts(for: spec, excluding: preset.id, in: presetStore.presets)
                                ? String(localized: "Preset shortcut set to \(spec.spokenString). Another shortcut already uses it.")
                                : String(localized: "Preset shortcut set to \(spec.spokenString)")
                            AccessibilityNotification.Announcement(said).post()
                        }
                        .buttonStyle(.plain)
                        .font(.callout)
                        .foregroundStyle(Color.accentColor)
                        Text("A system-wide key that turns this preset on.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
            }
        }
    }

    // MARK: - Undo / Redo

    /// Record the previous preset value before a change. Called from the
    /// editor's `.onChange(of: preset)` observer. Skips recording when
    /// `isApplyingHistory` is true so undo/redo themselves don't pollute
    /// the history. Redo is cleared on any fresh edit, like every other
    /// editor on the planet.
    private func recordHistory() {
        let typed = EditorTyping.take()
        let keys = EditorTyping.takeKeys()
        guard !isApplyingHistory else { return }
        let now = fullState
        if let previous = lastSnapshot, Self.differsBeyondLayout(previous, now) {
            // A burst of typing in one text field is one step. Each key
            // used to be its own: a 150 character note pushed every older
            // step off the stack, and Undo took it back a letter at a time.
            let field = typed.flatMap { EditorTyping.changed($0, from: previous, to: now) ? $0 : nil }
            let time = ProcessInfo.processInfo.systemUptime
            if typingBurst.startsStep(field: field, from: keys?.first ?? time, to: keys?.last ?? time) {
                undoStack.append(previous)
                // Bound the history so a long editing session can't grow an
                // unbounded stack of whole-preset deep copies.
                if undoStack.count > 100 {
                    undoStack.removeFirst(undoStack.count - 100)
                }
            }
            redoStack.removeAll()
        }
        lastSnapshot = now
        syncUndoButtons()
    }

    /// A settled change in the region services: a step of history, and a
    /// pass of the body when it changed anything, for the rows' names.
    private func recordServiceEdit() {
        let before = lastSnapshot
        recordHistory()
        if lastSnapshot != before { serviceEdits &+= 1 }
    }

    /// The buttons' flags, written only when one flips.
    private func syncUndoButtons() {
        if canUndo == undoStack.isEmpty { canUndo = !undoStack.isEmpty }
        if canRedo == redoStack.isEmpty { canRedo = !redoStack.isEmpty }
    }

    /// The preset with the regions the region editors are working on: they
    /// live in the region services while the editor is open, so a step of
    /// history without them could not undo a region drawn, moved or typed.
    private var fullState: Preset {
        var p = preset
        if Preset.regionWorkingSetOwner == preset.id { p.captureRegionsFromServices() }
        return p
    }

    /// A step back or forward puts its regions back where the editors read them.
    private func restore(_ snapshot: Preset) {
        let restored = keepingPlace(snapshot)
        preset = restored
        if Preset.regionWorkingSetOwner == preset.id { restored.applyRegionsToServices() }
        lastSnapshot = restored
        // Typing after a step back or forward is a step of its own.
        typingBurst = EditorTypingBurst()
        // The services announce the load on the next turn; that is not an edit.
        DispatchQueue.main.async {
            lastSnapshot = fullState
            isApplyingHistory = false
        }
    }

    /// A step back or forward changes what the preset does, not where it
    /// sits: history kept across Save held the old sidebar order and
    /// folder, so Undo then Save moved a preset dragged since back.
    private func keepingPlace(_ snapshot: Preset) -> Preset {
        var p = snapshot
        p.sortOrder = preset.sortOrder
        p.groupID = preset.groupID
        p.isActive = preset.isActive
        return p
    }

    /// The macro Text pane, when it has focus: its typing is undone there.
    private var focusedMacroText: NSTextView? {
        guard let view = NSApp.keyWindow?.firstResponder as? NSTextView,
              view.identifier == MacroTextEditor.identifier else { return nil }
        return view
    }

    private func performUndo() {
        if let text = focusedMacroText, let undo = text.undoManager, undo.canUndo { undo.undo(); return }
        // A region change still settling is a step of its own first.
        recordHistory()
        guard let previous = undoStack.popLast() else {
            AccessibilityNotification.Announcement(String(localized: "Nothing to undo")).post(); return
        }
        isApplyingHistory = true
        redoStack.append(fullState)
        syncUndoButtons()
        restore(previous)
        AccessibilityNotification.Announcement(String(localized: "Undone")).post()
    }

    private func performRedo() {
        if let text = focusedMacroText, let undo = text.undoManager, undo.canRedo { undo.redo(); return }
        // A region change still settling is a fresh edit: it clears redo.
        recordHistory()
        guard let next = redoStack.popLast() else {
            AccessibilityNotification.Announcement(String(localized: "Nothing to redo")).post(); return
        }
        isApplyingHistory = true
        undoStack.append(fullState)
        syncUndoButtons()
        restore(next)
        AccessibilityNotification.Announcement(String(localized: "Redone")).post()
    }

    // MARK: - Binding Helpers

    private func binding(for joystickIndex: Int) -> SwiftUI.Binding<JoystickMapping> {
        // Bounds-safe: a binding captured by a group that is mid-removal must
        // never trap if it is read once more before SwiftUI tears the row down.
        SwiftUI.Binding(
            get: { preset.joysticks.indices.contains(joystickIndex)
                   ? preset.joysticks[joystickIndex] : JoystickMapping() },
            set: { if preset.joysticks.indices.contains(joystickIndex) {
                       preset.joysticks[joystickIndex] = $0 } }
        )
    }

    private func addBinding(to joystickIndex: Int) {
        withAnimation {
            // No output until one is picked: a running preset keeps working
            // in the editor, and a default A key typed into it from button 0.
            let newBinding = BindingModel(
                input: InputEvent.button(0),
                outputs: []
            )
            preset.joysticks[joystickIndex].bindings.append(newBinding)
        }
        AccessibilityNotification.Announcement(String(localized: "Row \(preset.joysticks[joystickIndex].bindings.count) added")).post()
    }

    /// A hash of the names and colors the rows look up live: cursor and
    /// stick regions, screen pixels and texts, voice phrases and touchpad
    /// regions. Fed to the rows so an edit to one redraws them.
    @State private var midiDevicesVersion = 0

    /// A hash of the preset list the rows' App Action picker shows, in
    /// order: it moves when a preset is added, removed, renamed or moved,
    /// and at no other store change.
    static func choicesVersion(of choices: [(id: UUID, name: String)]) -> Int {
        var h = Hasher()
        for choice in choices { h.combine(choice.id); h.combine(choice.name) }
        return h.finalize()
    }

    private static func namesVersion(of preset: Preset) -> Int {
        var h = Hasher()
        for r in preset.cursorRegions + preset.touchpadRegions { h.combine(r.id); h.combine(r.name); h.combine(r.colorIndex) }
        for key in preset.stickRegions.keys.sorted() {
            h.combine(key)
            for r in preset.stickRegions[key] ?? [] { h.combine(r.id); h.combine(r.name); h.combine(r.colorIndex) }
        }
        for w in preset.screenPixels { h.combine(w.id); h.combine(w.name); h.combine(w.red); h.combine(w.green); h.combine(w.blue); h.combine(w.display); h.combine(w.colorIndex) }
        for w in preset.screenTexts { h.combine(w.id); h.combine(w.name); h.combine(w.text); h.combine(w.mode); h.combine(w.display); h.combine(w.colorIndex) }
        for p in preset.voicePhrases { h.combine(p.id); h.combine(p.name); h.combine(p.phrase); h.combine(p.colorIndex) }
        return h.finalize()
    }

    private func removeBinding(at bindingIndex: Int, from joystickIndex: Int) {
        // A row's closure can fire after the row is gone, with a stale index.
        guard preset.joysticks.indices.contains(joystickIndex),
              preset.joysticks[joystickIndex].bindings.indices.contains(bindingIndex) else { return }
        // Its unapplied macro lines go with it: brought back by Undo, the
        // row has its steps again, not lines it last showed before.
        EditorInlineEdit.dropPane(preset.joysticks[joystickIndex].bindings[bindingIndex].id)
        withAnimation {
            preset.joysticks[joystickIndex].bindings.remove(at: bindingIndex)
        }
        AccessibilityNotification.Announcement(String(localized: "Row \(bindingIndex + 1) removed")).post()
        // Focus to the row now in its place, else the one before.
        let rows = preset.joysticks[joystickIndex].bindings
        let next = rows.indices.contains(bindingIndex) ? rows[bindingIndex].id : rows.last?.id
        focusBindingID = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { focusBindingID = next }
    }

    /// Adds a ready-made set of motion rows to the group of the row it was
    /// picked on, after that row, skipping inputs the group already reads.
    /// A motion row with no output yet becomes the first of them.
    private func setUpMotion(_ setup: MotionSetup, from rowID: UUID) {
        guard let g = preset.joysticks.firstIndex(where: { $0.bindings.contains { $0.id == rowID } }),
              var r = preset.joysticks[g].bindings.firstIndex(where: { $0.id == rowID }) else { return }
        // A motion row with nothing set on it yet (Insert rows makes four,
        // with a name and a heading only) is filled in place by the setup
        // row for its input. A held control, deadzone, invert or any other
        // option counts as set: those rows are left as they are.
        func isEmpty(_ b: BindingModel) -> Bool {
            b.input.type == .motion && b.outputs.isEmpty && b.macroSteps == nil
                && b.holdOutputs == nil && b.doubleTapOutputs == nil && b.tripleTapOutputs == nil && b.modifiers.isEmpty
                && b.deadzone == nil && b.outerDeadzone == nil && b.invertAxis == nil && b.sensitivityCurve == nil
                && b.variableSensitivity == nil && b.toggleMode == nil && b.turboEnabled == nil
                && b.fromNeutral == nil && b.hapticEnabled == nil && b.speechEnabled == nil
        }
        var bindings = preset.joysticks[g].bindings
        var changed = 0
        var toInsert: [BindingModel] = []
        for row in setup.rows {
            if let i = bindings.firstIndex(where: { $0.input.serialized == row.input.serialized }) {
                // Already read: filled when empty, unless the setup row would
                // add nothing to it (the shake rows have no outputs).
                if isEmpty(bindings[i]), !isEmpty(row) || bindings[i].note != row.note {
                    bindings[i] = row.takingPlace(of: bindings[i])
                    changed += 1
                }
            } else {
                toInsert.append(row)
            }
        }
        // The run of rows under the picked row's heading: new rows go after
        // it, so they never split that heading in two.
        let oldSection = bindings[r].section
        var runStart = r, runEnd = r
        while runStart > 0, bindings[runStart - 1].section == oldSection { runStart -= 1 }
        while runEnd + 1 < bindings.count, bindings[runEnd + 1].section == oldSection { runEnd += 1 }
        // The row it was picked on, when empty and not one of the set,
        // becomes the first new row instead of staying behind blank: when
        // it starts or ends its run, so its old heading stays in one piece.
        if isEmpty(bindings[r]), !setup.rows.contains(where: { $0.input.serialized == bindings[r].input.serialized }),
           r == runStart || r == runEnd,
           let first = toInsert.first {
            bindings[r] = first.takingPlace(of: bindings[r])
            toInsert.removeFirst()
            changed += 1
            r = min(r, bindings.count - 1)
            bindings.insert(contentsOf: toInsert, at: r + 1)
        } else {
            bindings.insert(contentsOf: toInsert, at: min(runEnd + 1, bindings.count))
        }
        changed += toInsert.count
        withAnimation { preset.joysticks[g].bindings = bindings }
        // Focus stays on the row the menu was picked on.
        focusBindingID = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { focusBindingID = rowID }
        let said = changed == 0 ? String(localized: "These motion rows are already in this group")
            : changed == 1 ? String(localized: "1 motion row added") : String(localized: "\(changed) motion rows added")
        AccessibilityNotification.Announcement(said).post()
    }

    private func duplicateBinding(at bindingIndex: Int, in joystickIndex: Int) {
        guard preset.joysticks.indices.contains(joystickIndex),
              preset.joysticks[joystickIndex].bindings.indices.contains(bindingIndex) else { return }
        withAnimation {
            let original = preset.joysticks[joystickIndex].bindings[bindingIndex]
            // duplicated() carries every advanced field; the bare
            // initializer silently dropped turbo, macros, deadzone, etc.
            let clone = original.duplicated()
            preset.joysticks[joystickIndex].bindings.insert(clone, at: bindingIndex + 1)
            // Fields a newer build wrote on the row, kept for the copy too.
            preset.joysticks[joystickIndex].rowExtraFields[clone.id] = preset.joysticks[joystickIndex].rowExtraFields[original.id]
        }
        AccessibilityNotification.Announcement(String(localized: "Row duplicated as row \(bindingIndex + 2)")).post()
    }

    private func sortBindings(in joystickIndex: Int) {
        // Delegate to the model's authoritative sort which covers every
        // InputType case. Earlier this view had its own truncated
        // table (button/axis/hat only) that silently collapsed every
        // other input type to slot 0 in the editor list.
        // Within each section, sections kept in their order, so a heading
        // never splits into two runs.
        withAnimation {
            let rows = preset.joysticks[joystickIndex].bindings
            var sectionRank: [String: Int] = [:]
            for row in rows where sectionRank[row.section ?? ""] == nil {
                sectionRank[row.section ?? ""] = sectionRank.count
            }
            preset.joysticks[joystickIndex].bindings.sort { a, b in
                let sa = sectionRank[a.section ?? ""] ?? 0, sb = sectionRank[b.section ?? ""] ?? 0
                if sa != sb { return sa < sb }
                let aOrder = Self.bindingSortOrder(for: a.input.type)
                let bOrder = Self.bindingSortOrder(for: b.input.type)
                if aOrder != bOrder { return aOrder < bOrder }
                if a.input.index != b.input.index { return a.input.index < b.input.index }
                // Then by direction, as Sort All Bindings does: the D-pad's
                // four rows kept whatever order they came in.
                return Preset.directionRank(a.input) < Preset.directionRank(b.input)
            }
        }
    }

    private static func bindingSortOrder(for type: InputType) -> Int {
        switch type {
        case .button:          return 0
        case .axis:            return 1
        case .hat:             return 2
        case .touchpad:        return 3
        case .touchpadRegion:  return 4
        case .touchpadGesture: return 5
        case .motion:          return 6
        case .extKey:          return 7
        case .extMouse:        return 8
        case .cursorRegion:    return 9
        case .screenPixel:     return 9
        case .screenText:      return 9
        case .voicePhrase:     return 13
        case .stickRegion:     return 10
        case .stickGesture:    return 10
        case .buttonSequence:  return 10
        case .keySequence:     return 7
        case .midi:            return 11
        case .chassisTap:      return 12
        }
    }

    /// The rows that carry a macro, in preset order.
    private var macroRows: [BindingModel] {
        preset.joysticks.flatMap(\.bindings).filter { !($0.macroSteps ?? []).isEmpty }
    }

    /// Every macro as text on the clipboard: one block per row, headed by
    /// the row's input, with the row's settings as its option lines.
    private func copyAllMacrosAsText() {
        let watches = preset.screenPixels.map { (id: $0.id, name: $0.name) }
            + preset.screenTexts.map { (id: $0.id, name: $0.name) }
        GameControllerControl.shownKind = preset.virtualControllerKind ?? .xbox
        let blocks = macroRows.map { row in
            MacroText.write(steps: row.macroSteps ?? [], options: MacroTextOptions(row: row),
                            watches: watches, heading: row.input.displayName)
        }
        guard !blocks.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(blocks.joined(separator: "\n\n"), forType: .string)
        AccessibilityNotification.Announcement(blocks.count == 1
            ? String(localized: "Copied 1 macro")
            : String(localized: "Copied \(blocks.count) macros")).post()
    }

    private func duplicateJoystick(at index: Int) {
        withAnimation {
            let source = preset.joysticks[index]
            // Carry the slot's own settings across too. Rebuilding from just
            // (tag, bindings) dropped customName and inputKind, so a
            // duplicated slot lost its name and reverted to auto-detect.
            var clone = JoystickMapping(
                tag: source.tag,
                bindings: source.bindings.map { $0.duplicated() },
                isExpanded: source.isExpanded
            )
            clone.customName = source.customName
            clone.inputKind = source.inputKind
            // And the model it is drawn and named as, its device
            // fingerprint, and what this build could not read in it.
            clone.controllerModel = source.controllerModel
            clone.deviceFingerprint = source.deviceFingerprint
            clone.extraFields = source.extraFields
            clone.unreadableRows = source.unreadableRows
            // And which virtual controller it presses.
            clone.virtualPlayer = source.virtualPlayer
            // What a newer build wrote that this one keeps unread: each
            // row's own, under the copy's new row id, and the slot kind.
            for (old, new) in zip(source.bindings, clone.bindings) {
                clone.rowExtraFields[new.id] = source.rowExtraFields[old.id]
            }
            clone.unknownInputKind = source.unknownInputKind
            preset.joysticks.insert(clone, after: index)
        }
        AccessibilityNotification.Announcement(String(localized: "Input device duplicated")).post()
    }

    private func removeJoystick(at index: Int) {
        let rows = preset.joysticks.indices.contains(index) ? preset.joysticks[index].bindings.count : 0
        // The rows' unapplied macro lines go with them, as removeBinding's do.
        if preset.joysticks.indices.contains(index) {
            for row in preset.joysticks[index].bindings { EditorInlineEdit.dropPane(row.id) }
        }
        withAnimation {
            preset.joysticks.remove(at: index)
        }
        // The menu that removed it went with it: say what happened.
        AccessibilityNotification.Announcement(rows == 1
            ? String(localized: "Input device removed, 1 row. Undo with Command Z.")
            : String(localized: "Input device removed, \(rows) rows. Undo with Command Z.")).post()
    }

    // MARK: - Scanning

    /// DEBUG: open a scan on the first row, so the scanner can be exercised
    /// and the scan overlay captured for marketing without a human click.
    static let debugStartScanNotification = Notification.Name("InputConfig.DebugStartScan")

    private func startScan(joystickIndex: Int, bindingIndex: Int, forModifier: Bool = false, modifierSlot: Int? = nil) {
        scanningModifier = forModifier
        scanningModifierSlot = forModifier ? modifierSlot : nil
        // Release any keyboard focus from the Name / Tag fields so that
        // pressing keys during scan doesn't accidentally type into them.
        // (The user's intent during a scan is to identify a controller
        // input, not to edit the preset name.)
        focusedHeaderField = nil
        scanningBinding = (joystickIndex, bindingIndex)
        scanningRowID = preset.joysticks.indices.contains(joystickIndex) && preset.joysticks[joystickIndex].bindings.indices.contains(bindingIndex)
            ? preset.joysticks[joystickIndex].bindings[bindingIndex].id : nil
        showingScanOverlay = true
        controllerService.startScanning { event in
            // Input received - handled in handleScannedInput
        }
    }

    private func touchpadOptionLabel(_ e: InputEvent) -> String {
        if e.type == .button { return String(localized: "Touchpad press (click the pad down)") }
        switch e.touchpadGestureKind {
        case .oneFingerTap: return String(localized: "Touchpad tap (one finger)")
        case .doubleTap: return String(localized: "Touchpad double tap")
        case .twoFingerTap: return String(localized: "Two-finger tap")
        default: return e.displayName
        }
    }

    private func handleScannedInput(_ event: InputEvent) {
        guard scanningBinding != nil else { return }
        // The row as the draft holds it now, by id.
        guard let rowID = scanningRowID,
              let g = preset.joysticks.firstIndex(where: { $0.bindings.contains { $0.id == rowID } }),
              let b = preset.joysticks[g].bindings.firstIndex(where: { $0.id == rowID }) else {
            // Gone (an Undo took the row away): nothing to fill.
            showingScanOverlay = false
            controllerService.stopScanning()
            scanningBinding = nil
            scanningModifier = false
            scanningModifierSlot = nil
            return
        }
        let scanning = (joystickIndex: g, bindingIndex: b)
        if scanningModifier {
            // Chord control: anything the scanner can see qualifies, since
            // the engine checks the modifier with the same code as a row
            // input. The row's own input is left alone.
            // Scan from an existing slot's menu replaces that control;
            // the Scan button adds to the chord, up to three.
            var row = preset.joysticks[scanning.joystickIndex].bindings[scanning.bindingIndex]
            var mods = row.modifiers
            // Any MIDI device, as for a row input: pinned to one CoreMIDI ID,
            // the chord never fired after a re-pair or on another Mac.
            var event = event
            if event.type == .midi { event.midiDeviceID = nil }
            // Not the row's own input, nor a control already in the chord:
            // "A while holding A" silenced the plain A row too.
            let otherSlots = mods.indices.filter { $0 != scanningModifierSlot }
            if event.serialized == row.input.serialized
                || otherSlots.contains(where: { mods[$0].serialized == event.serialized }) {
                AccessibilityNotification.Announcement(String(localized: "That control is already part of this row. Nothing was added.")).post()
                showingScanOverlay = false
                controllerService.stopScanning()
                scanningBinding = nil
                scanningModifier = false
                scanningModifierSlot = nil
                return
            }
            // A controller's control is read on the row's own controller, so
            // one held on another device would never count: refused, said.
            let controllerTypes: Set<InputType> = [.button, .axis, .hat, .motion, .touchpad, .touchpadRegion, .touchpadGesture, .stickRegion, .stickGesture, .buttonSequence]
            let rowSlot = controllerService.effectiveSlots(for: preset.joysticks)[scanning.joystickIndex] ?? scanning.joystickIndex
            // Only when the row's own controller is here, as the row's own
            // Scan has it: with none connected, any pad's control counts.
            if controllerTypes.contains(event.type), let from = controllerService.lastScanSlot, from != rowSlot,
               controllerService.controllerDetails[rowSlot] != nil {
                AccessibilityNotification.Announcement(String(localized: "Hold a control on the same controller as this row. Nothing was added.")).post()
                showingScanOverlay = false
                controllerService.stopScanning()
                scanningBinding = nil
                scanningModifier = false
                scanningModifierSlot = nil
                return
            }
            if let slot = scanningModifierSlot, mods.indices.contains(slot) {
                mods[slot] = event
            } else {
                mods.append(event)
            }
            row.setModifiers(mods)
            scanningModifierSlot = nil
            preset.joysticks[scanning.joystickIndex].bindings[scanning.bindingIndex] = row
            AccessibilityNotification.Announcement(String(localized: "Row \(scanning.bindingIndex + 1): also holding \(MappingEngine.spokenInputName(event, family: preset.buttonFamily))")).post()
            showingScanOverlay = false
            controllerService.stopScanning()
            scanningBinding = nil
            scanningModifier = false
            return
        }
        // A control on another connected controller would be read on this
        // row's own one (its button 3 is a different control): refused and
        // said, as for a held control. A group with no controller of its own
        // connected yet still takes it.
        if refusesScanFromOtherController(event, joystickIndex: scanning.joystickIndex) {
            AccessibilityNotification.Announcement(String(localized: "Press a control on the controller this row reads. Nothing was changed.")).post()
            showingScanOverlay = false
            controllerService.stopScanning()
            scanningBinding = nil
            return
        }
        // Always record the input on the binding so the row reflects what
        // the user just scanned.
        // A scanned MIDI row keeps its channel but listens to any device,
        // as Help says: CoreMIDI's device IDs differ on another Mac and
        // after a Bluetooth re-pair, and a pinned row then never fired.
        // A device is pinned only when picked from the row's menu.
        var scanned = event
        if scanned.type == .midi { scanned.midiDeviceID = nil }
        Self.applyScannedInput(scanned, to: &preset.joysticks[scanning.joystickIndex].bindings[scanning.bindingIndex])
        // A pedal, throttle or lever pressed from where it rests at one end
        // reads its whole travel; a stick pushed from the middle does not.
        // Not on a trigger slot (which reads 0 to 1 anyway) or another kind
        // of input: the option is cleared there, as its toggle is hidden.
        if !(scanned.type == .axis && scanned.index != 4 && scanned.index != 5) {
            preset.joysticks[scanning.joystickIndex].bindings[scanning.bindingIndex].fullTravel = nil
        }
        // Only tilt angles are measured from the grip.
        if !(scanned.type == .motion && [.pitchAngle, .rollAngle, .yawAngle].contains(scanned.motionChannel ?? .gyroX)) {
            preset.joysticks[scanning.joystickIndex].bindings[scanning.bindingIndex].fromNeutral = nil
        }
        if scanned.type == .axis, scanned.index != 4, scanned.index != 5 {
            let rest = controllerService.lastScanSlot.flatMap { controllerService.scanRestValue(slot: $0, axis: scanned.index) }
            let fromEnd = rest.map { r in
                scanned.axisDirection == .positive ? r < -0.8 : scanned.axisDirection == .negative ? r > 0.8 : false
            } ?? false
            preset.joysticks[scanning.joystickIndex].bindings[scanning.bindingIndex].fullTravel = fromEnd ? true : nil
        }
        // The overlay's "Detected" line shows for a moment only; say it.
        AccessibilityNotification.Announcement(String(localized: "Row \(scanning.bindingIndex + 1) input: \(MappingEngine.spokenInputName(scanned, family: preset.buttonFamily))")).post()
        // Remember which device these rows came from, when the press came
        // from the controller this group drives: its pinned controller, or
        // the slot it falls back to, not simply the slot with its number.
        let drivenSlot = controllerService.effectiveSlots(for: preset.joysticks)[scanning.joystickIndex]
            ?? scanning.joystickIndex
        if controllerService.lastScanSlot == drivenSlot,
           let fingerprint = controllerService.deviceFingerprint(forSlot: drivenSlot),
           preset.joysticks[scanning.joystickIndex].deviceFingerprint != fingerprint {
            preset.joysticks[scanning.joystickIndex].deviceFingerprint = fingerprint
        }
        showingScanOverlay = false
        controllerService.stopScanning()

        // Motion-scanned input: gate on calibration. If no motion-capable
        // controller has been calibrated, prompt the user to run calibration
        // first - tilt-to-aim feels wrong otherwise.
        // Only for a GameController pad: the Steam Controllers keep their own
        // zero, and the calibration sheet does not list them.
        if event.type == .motion, (controllerService.lastScanSlot ?? 0) < controllerService.connectedControllers.count {
            let anyCalibrated = controllerService.connectedControllers.contains { ctrl in
                let key = MotionCalibrationService.identityKey(for: ctrl)
                return MotionCalibrationService.shared.isCalibrated(forKey: key)
            }
            if !anyCalibrated {
                // Show ONLY the calibration offer, not the auto-map dialog on
                // top of it. The motion input is already recorded on the
                // binding; the user calibrates first, then wires the output.
                pendingMotionCalibrationOffer = true
                scanningBinding = nil
                return
            }
        }

        // For axis + touchpad + motion inputs, offer to auto-wire the
        // output. Plain button presses don't get this dialog - the user
        // already knows it's a button-style binding.
        let isAxis = event.type == .axis
        let isTouchpad = event.type == .touchpad
        let isMotion = event.type == .motion
        if isAxis || isTouchpad || isMotion {
            pendingScanMapping = PendingScanMapping(
                event: event,
                joystickIndex: scanning.joystickIndex,
                bindingIndex: scanning.bindingIndex,
                isDirectional: true,
                isTouchpad: isTouchpad
            )
        }

        scanningBinding = nil
    }

    /// Apply the user's choice from the post-scan confirmation dialog.
    /// `.mouse` auto-wires a mouse-motion output in the matching direction;
    /// `.raw` keeps just the recorded input and lets the user pick an output
    /// manually. Used by both the axis-scan and touchpad-scan flows.
    private enum ScanAutoMapping { case mouse, raw }

    private func applyScanMapping(_ pending: PendingScanMapping, kind: ScanAutoMapping) {
        switch kind {
        case .raw:
            // Nothing to do - the input is already recorded.
            return
        case .mouse:
            // Translate the input direction into a sensible mouseMotion
            // output. Standard convention: axis 0/touchpad-X → horizontal,
            // axis 1/touchpad-Y → vertical. Direction flows straight from
            // the scanned event's axisDirection.
            let mouseAxis: MouseAxis
            let mouseDirection: MouseDirection
            switch pending.event.type {
            case .axis:
                // Even axes (0, 2, 4) are X-style, odd (1, 3) Y-style in MFi.
                mouseAxis = (pending.event.index % 2 == 0) ? .horizontal : .vertical
                mouseDirection = (pending.event.axisDirection == .negative) ? .negative : .positive
            case .touchpad:
                mouseAxis = (pending.event.touchpadAxis == .y) ? .vertical : .horizontal
                mouseDirection = (pending.event.axisDirection == .negative) ? .negative : .positive
            case .motion:
                // Gyro Y (yaw rate) -> horizontal mouse, Gyro X (pitch)
                // -> vertical mouse. Z (roll) is unusual to bind so we
                // default to horizontal too. Matches the Showcase: Gyro
                // Aim preset's defaults.
                switch pending.event.motionChannel {
                case .gyroY, .yawAngle:
                    mouseAxis = .horizontal
                case .gyroX, .pitchAngle:
                    mouseAxis = .vertical
                default:
                    mouseAxis = .horizontal
                }
                // Yaw is straight (a positive gyro Y rate is a turn to the
                // right); pitch is crossed (a positive gyro X rate is nose
                // up, screen Y grows downward). See MotionChannel.
                let crossed = (pending.event.motionChannel == .gyroX || pending.event.motionChannel == .pitchAngle)
                let inputPositive = pending.event.axisDirection != .negative
                mouseDirection = (inputPositive != crossed) ? .positive : .negative
            default:
                return
            }
            let speed: Int
            switch pending.event.type {
            case .touchpad: speed = 12
            case .motion:   speed = 14  // Gyro is sensitive; lower-than-stick speed feels right.
            default:        speed = 18
            }
            let output = OutputAction(type: .mouseMotion,
                                      mouseAxis: mouseAxis,
                                      mouseDirection: mouseDirection,
                                      speed: speed)
            preset.joysticks[pending.joystickIndex].bindings[pending.bindingIndex].outputs = [output]
            // Sensible defaults to make this feel like the showcase preset.
            var binding = preset.joysticks[pending.joystickIndex].bindings[pending.bindingIndex]
            binding.variableSensitivity = true
            // A pointer row is moved by the control, not pressed: a hold,
            // double tap, macro, toggle or turbo left from before stopped
            // the continuous path, and the pointer never moved.
            binding.holdOutputs = nil; binding.holdThresholdMs = nil
            binding.doubleTapOutputs = nil; binding.doubleTapWindowMs = nil; binding.tripleTapOutputs = nil
            binding.macroSteps = nil; binding.toggleMode = nil; binding.turboEnabled = nil
            if pending.event.type == .axis {
                // Mild smooth curve + moderate deadzone for joysticks.
                binding.deadzone = 0.10
                binding.sensitivityCurve = .exponential
            }
            preset.joysticks[pending.joystickIndex].bindings[pending.bindingIndex] = binding
        }
    }
}

// Helper extension for inserting after an index
private extension Array {
    mutating func insert(_ element: Element, after index: Int) {
        let insertIndex = Swift.min(index + 1, count)
        insert(element, at: insertIndex)
    }
}


// MARK: - Initial focus

/// Stops AppKit handing the freshly presented sheet's keyboard focus to the
/// preset-name field.
///
/// Nobody opens the binding editor to rename the preset, so the focus was
/// unwanted to begin with, and it was expensive: a focused `TextField` puts
/// AppKit's field editor - the window's only `cursorUpdate` tracking area -
/// inside the scrolling content. Every frame that content moves, AppKit marks
/// tracking regions dirty and resets the cursor, and a customized pointer
/// (Accessibility > Display > Pointer) makes each of those resets regenerate
/// and re-upload the cursor images to WindowServer. That showed up as
/// `displayCycleUpdateStructuralRegions -> NSCursor set ->
/// SLSRegisterCursorWithImages` eating roughly half the editor's scroll time.
///
/// Clicking the field still focuses it normally.
struct NoInitialTextFocus: NSViewRepresentable {
    /// Hands the focus to the nearest list instead of to nothing, so the
    /// arrow keys move through it from launch (the sidebar's search field).
    var focusNearestList = false

    func makeNSView(context: Context) -> ClearFocusView {
        let v = ClearFocusView()
        v.focusNearestList = focusNearestList
        return v
    }
    func updateNSView(_ nsView: ClearFocusView, context: Context) {}

    final class ClearFocusView: NSView {
        private var done = false
        var focusNearestList = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard !done, let window else { return }
            done = true
            window.initialFirstResponder = nil
            // SwiftUI installs the field editor after the sheet is on screen,
            // so clear once now and once on the next turn of the run loop.
            clear(window)
            DispatchQueue.main.async { [weak window] in
                guard let window else { return }
                window.initialFirstResponder = nil
                self.clear(window)
            }
        }

        private func clear(_ window: NSWindow) {
            guard window.firstResponder is NSText else { return }
            if focusNearestList, let list = nearestTable() {
                window.makeFirstResponder(list)
            } else {
                window.makeFirstResponder(nil)
            }
        }

        private func nearestTable() -> NSTableView? {
            func find(_ v: NSView) -> NSTableView? {
                if let t = v as? NSTableView { return t }
                for sub in v.subviews { if let t = find(sub) { return t } }
                return nil
            }
            var ancestor = superview
            while let a = ancestor {
                if let t = find(a) { return t }
                ancestor = a.superview
            }
            return nil
        }
    }
}

/// One line under the header when this preset binds Tap the Mac but the
/// sensor cannot be heard: absent on this Mac, or macOS refused the wake and
/// nothing is arriving. Polled every couple of seconds since the tap service
/// is not observable.
private struct ChassisTapWarning: View {
    let sensorPresent: Bool

    var body: some View {
        TimelineView(.periodic(from: .now, by: 2)) { _ in
            if let message {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var message: String? {
        guard sensorPresent else {
            return String(localized: "This Mac has no motion sensor, so the Tap the Mac bindings will not fire.")
        }
        let s = ChassisTapService.shared.calibrationSnapshot(window: 0)
        if s.running && s.wakeDenied && s.silence > 0.5 {
            return String(localized: "macOS refused to switch the motion sensor on, so taps are not being heard right now.")
        }
        if s.running && s.notResponding {
            return String(localized: "The motion sensor on this Mac is not responding, so taps are not being heard.")
        }
        return nil
    }
}

/// The bar at the top of the editor: whether this preset is on, with the
/// same Activate and Deactivate as the preset page. A running preset keeps
/// working while the editor is open, so the bar warns and recommends turning
/// it off, rather than pausing it. Its own view, so only it observes the
/// engine.
private struct EditorRunBanner: View, Equatable {
    let presetID: UUID
    let runnable: Bool
    /// The Activate button, in the header's column; or the line about the
    /// preset being on (or why it cannot be activated), under the header.
    enum Part { case button, notes }
    var part: Part = .button
    /// Off for the copy out of view, so a change is said once.
    var announces = true
    let onToggle: () -> Void
    @EnvironmentObject private var mappingEngine: MappingEngine
    @EnvironmentObject private var presetStore: PresetStore
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.appReduceMotion) private var appReduceMotion

    /// The values the banner shows. The engine and the store redraw it
    /// themselves, and the action works on the editor's state, so a pass
    /// of the editor with the same values (every edit) leaves it alone.
    nonisolated static func == (l: Self, r: Self) -> Bool {
        l.presetID == r.presetID && l.runnable == r.runnable && l.part == r.part && l.announces == r.announces
    }

    private var isOn: Bool { mappingEngine.isRunning && presetStore.activePresetId == presetID }
    /// Another preset running behind the editor.
    private var otherName: String? {
        guard mappingEngine.isRunning, let id = presetStore.activePresetId, id != presetID else { return nil }
        return presetStore.presets.first(where: { $0.id == id })?.shownName
    }
    private var held: Bool { mappingEngine.editorDraftHeld }
    /// Paused from the menu bar before the editor opened; that pause stays.
    private var pausedByUser: Bool { mappingEngine.outputsPaused }

    private var offTitle: String {
        if let otherName {
            return pausedByUser
                ? String(localized: "This preset is off. \(otherName) is paused while you edit this one")
                : String(localized: "This preset is off. \(otherName) is running")
        }
        return String(localized: "This preset is off")
    }

    private var offNote: String {
        runnable
            ? String(localized: "Your changes take effect once it is on. Activate it to try them as you make them.")
            : String(localized: "Add a row to be able to activate it.")
    }

    /// The line under the warning, when there is more to say.
    private var onNote: String {
        if held {
            // Held for having nothing left to run (no rows, drive or scroll
            // style), or for losing the rows that get around the editor.
            return runnable
                ? String(localized: "This change waits for Save: it would take away the rows that get you around the editor, so the running preset keeps its last version until you save.")
                : String(localized: "This change waits for Save: it would leave the preset with nothing to run, so the running preset keeps its last version until you save.")
        }
        if pausedByUser { return String(localized: "Its outputs are paused.") }
        return String(localized: "It is recommended to turn it off while editing.")
    }

    /// One stable row, whichever way the preset is: Activate and Deactivate
    /// are the same button in the same place, so keyboard and VoiceOver focus
    /// stay on it when it flips. Only the text beside it and the box around
    /// the row change. On: the warning, centered in the box, with a hidden
    /// copy of the button on the left so the text stays centered at any text
    /// size without running under the button. Off: no box, only Activate at
    /// the top right, with a plain line beside it when another preset is
    /// running or paused while this one is edited, or when it cannot be
    /// activated yet.
    var body: some View {
        switch part {
        case .button:
            // One stable button: Activate and Deactivate are the same control
            // in the same place, so focus stays on it when it flips.
            toggleButton
                .accessibilityValue(isOn ? "" : offTitle)
                // Started or stopped from the menu bar or a hotkey while the
                // editor is open, it changes with nothing to focus, so say it.
                .onChange(of: isOn) { _, on in
                    guard announces else { return }
                    AccessibilityNotification.Announcement(
                        on ? String(localized: "Warning! This preset is on.") + " " + onNote : offTitle).post()
                }
        case .notes:
            notes
        }
    }

    /// On: the warning, centered in a box. Off: a plain line only when
    /// another preset is running or paused while this one is edited, or
    /// when it cannot be activated yet.
    @ViewBuilder
    private var notes: some View {
        if isOn {
            VStack(spacing: 2) {
                Label {
                    Text("Warning! This preset is on.")
                        .font(.callout.weight(.semibold))
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .iconTint(.yellow)
                        .accessibilityHidden(true)
                }
                Text(onNote)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.yellow.opacity(0.15)))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.yellow.opacity(0.55), lineWidth: 1))
        } else if otherName != nil || !runnable {
            VStack(alignment: .trailing, spacing: 2) {
                if otherName != nil {
                    Text(offTitle)
                }
                if !runnable {
                    // Why Activate is dimmed, where it can be read.
                    Text(offNote)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.trailing)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private var toggleButton: some View {
        Button(action: onToggle) {
            Label {
                Text(isOn ? String(localized: "Deactivate") : String(localized: "Activate"))
            } icon: {
                Image(systemName: isOn ? "stop.fill" : "play.fill").imageScale(.small)
                    // Play turns into Stop and back in place, rather than swapping.
                    .contentTransition(.symbolEffect(.replace))
                    .animation(systemReduceMotion || appReduceMotion ? nil : .snappy(duration: 0.2), value: isOn)
            }
            // As wide as the Emergency Stop under it.
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(SolidButton(tint: isOn ? .red : .green))
        .controlSize(.small)
        .disabled(!isOn && !runnable)
        .help(isOn ? "" : offNote)
        .accessibilityHint(isOn
                           ? String(localized: "Stops the mapping engine for this preset")
                           : (runnable
                              ? String(localized: "Starts the mapping engine and applies this preset")
                              : offNote))
        .accessibilityInputLabels(isOn ? [Text("Deactivate")] : [Text("Activate")])
    }
}

/// The editor's live-input hooks, and the watch on screen regions that
/// gives the visualizer's "Draw a screen region" row the region drawn for
/// it, in one modifier so the editor's long modifier chain stays cheap to
/// type-check.
private struct EditorLiveHooks: ViewModifier {
    let hasTapRows: Bool
    let keyboardMouseRows: [Bool]
    let onTapRowsChange: () -> Void
    let onKeyboardMouseChange: () -> Void
    let onScreenRegionsChange: () -> Void
    func body(content: Content) -> some View {
        content
            .onChange(of: hasTapRows) { _, _ in onTapRowsChange() }
            .onChange(of: keyboardMouseRows) { _, _ in onKeyboardMouseChange() }
            .onReceive(CursorRegionService.shared.$regions.map(\.count).removeDuplicates()) { _ in
                onScreenRegionsChange()
            }
    }
}

/// No backdrop of its own behind the sheet's title and bottom bars, so they
/// sit on the sheet's frosted glass like the rows do.
private struct ClearToolbarBackdrop: ViewModifier {
    func body(content: Content) -> some View {
        content
            .toolbarBackground(.hidden, for: .windowToolbar)
            .toolbarBackground(.hidden, for: .automatic)
            // The top strip holds nothing (the title is drawn in the editor
            // and the buttons sit in the bottom bar) but drew a dark band.
            .toolbar(.hidden, for: .windowToolbar)
            // The title bar draws a material of its own over the sheet's
            // glass; a transparent title bar lets the same glass show there.
            .background(TransparentTitlebar().frame(width: 0, height: 0))
    }
}

/// Makes the sheet window's title bar transparent, so the frosted glass
/// behind the rows also shows behind the title.
private struct TransparentTitlebar: NSViewRepresentable {
    final class Probe: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            window.titlebarAppearsTransparent = true
            window.titlebarSeparatorStyle = .none
            window.titleVisibility = .hidden
            // Not shown, but VoiceOver and Voice Control name the sheet by it.
            window.title = String(localized: "Edit Bindings & Mappings")
            // A transparent title bar over nothing shows the dark window
            // behind it; the editor's own backdrop has to reach up under it.
            window.styleMask.insert(.fullSizeContentView)
            DispatchQueue.main.async { [weak self] in self?.matchChrome() }
            // A second attach must not stack a second set of observers.
            NotificationCenter.default.removeObserver(self)
            for name in [NSWindow.didResizeNotification, NSWindow.didUpdateNotification] {
                NotificationCenter.default.addObserver(self, selector: #selector(chromeChanged), name: name, object: window)
            }
        }

        @objc private func chromeChanged() { matchChrome() }

        private static let tintID = NSUserInterfaceItemIdentifier("EditorChromeTint")

        /// The two bands, made the same glass as the rows: the window's own
        /// glass under the bottom bar is a darker material, so it takes the
        /// rows' material and window tint; the scroll view's backdrop strip
        /// under the title is hidden, so the rows' glass shows there.
        func matchChrome() {
            guard let window, let frame = window.contentView?.superview else { return }
            // SwiftUI clears the title to match navigationTitle("").
            if window.title.isEmpty { window.title = String(localized: "Edit Bindings & Mappings") }
            if let fx = frame.subviews.first(where: { $0 is NSVisualEffectView }) as? NSVisualEffectView {
                // The material and tint the sheet's own glass uses (glassBackground).
                if fx.material != .hudWindow { fx.material = .hudWindow }
                if fx.blendingMode != .behindWindow { fx.blendingMode = .behindWindow }
                if fx.state != .followsWindowActiveState { fx.state = .followsWindowActiveState }
                if !fx.subviews.contains(where: { $0.identifier == Self.tintID }) {
                    let tint = NSView(frame: fx.bounds)
                    tint.identifier = Self.tintID
                    tint.autoresizingMask = [.width, .height]
                    tint.wantsLayer = true
                    tint.layer?.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(0.62).cgColor
                    fx.addSubview(tint)
                }
            }
            // This runs after every event (the backdrop strip comes back when
            // the scroll view rebuilds), so it never descends into a scroll
            // view's rows: only the scroll view's own chrome is looked at,
            // and a walk stays a few dozen views however long the preset is.
            func walk(_ v: NSView) {
                if let scroll = v as? NSScrollView {
                    // The rows' scroll view painted a gray of its own over the
                    // glass, which the bars did not have.
                    if scroll.drawsBackground { scroll.drawsBackground = false }
                    for sub in scroll.subviews where sub !== scroll.contentView && !sub.isHidden
                        && String(describing: type(of: sub)) == "BackdropView" {
                        sub.isHidden = true
                    }
                    return
                }
                v.subviews.forEach(walk)
            }
            walk(frame)
        }

        deinit { NotificationCenter.default.removeObserver(self) }
    }
    func makeNSView(context: Context) -> NSView { Probe() }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

/// No scroll edge pocket under the toolbars: rows fade under the title by
/// the header fade instead of meeting a solid band (macOS 26 and later;
/// earlier systems draw none).
private struct SoftScrollEdges: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            // The pocket macOS draws under the title was a dark band even
            // at rest; the header fade already dissolves rows under it.
            content.scrollEdgeEffectHidden(true, for: .all)
        } else {
            content
        }
    }
}

/// Asks the editor's scroll view to draw all of its rows once they are
/// built, instead of only the visible ones. AppKit draws content beyond the
/// visible area only while the app is idle, which right after the editor
/// opens it is not, so the first scroll drew each row as it came into view
/// and dropped frames; every later scroll was smooth.
private struct ScrollContentPrewarmer: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { PrewarmView() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class PrewarmView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil else { return }
            // After the rows' staged build (JoystickGroupView's reveal).
            for delay in [1.0, 2.0] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let scroll = self?.enclosingScrollView, let document = scroll.documentView else { return }
                    // The visible rows and two screens below them, not the
                    // whole document: preparing every row drew and kept
                    // every row's layers, offscreen ones too, which is most
                    // of what a long preset's editor took in memory.
                    let visible = scroll.documentVisibleRect
                    let ahead = visible.insetBy(dx: 0, dy: -visible.height * 2).intersection(document.bounds)
                    document.prepareContent(in: ahead)
                }
            }
        }
    }
}


/// Each preset's editor undo history, kept for the app session when the
/// editor saves, so opening the editor again can still undo what was saved.
/// Used only while the preset is still exactly as that Save left it.
@MainActor
enum EditorHistory {
    private static var kept: [UUID: (undo: [Preset], savedAs: Preset)] = [:]
    /// Preset ids, most recently kept or read first.
    private static var recent: [UUID] = []
    /// How many presets' histories stay: each can hold up to 100 copies.
    private static let presetCap = 20
    /// Bytes all kept histories may hold together. The two caps bounded
    /// how many copies stayed, not their size: twenty 300-row presets kept
    /// hundreds of MB after their Saves. A library of shipped-size presets
    /// never comes near it.
    static let byteBudget = 64 << 20

    static func keep(_ undo: [Preset], savedAs preset: Preset, store: PresetStore) {
        guard !undo.isEmpty else { forget(preset.id); return }
        kept[preset.id] = (Array(undo.suffix(100)), preset)
        touch(preset.id)
        // Presets deleted for good are gone from both lists; theirs is
        // dropped, and beyond the cap the longest unused goes too.
        let live = Set(store.presets.map(\.id)).union(store.recentlyDeleted.map(\.preset.id))
        for id in kept.keys where !live.contains(id) { forget(id) }
        while recent.count > presetCap, let last = recent.last { forget(last) }
        // Then the byte budget, oldest steps first.
        trim(&kept, order: recent, budget: byteBudget)
        recent.removeAll { kept[$0] == nil }
    }

    /// Fits `histories` within `budget` by dropping their oldest steps:
    /// what stays of each is its newest steps, in order, so Undo still
    /// walks back one step at a time, just not as far. Under the budget
    /// nothing changes. `order` is most recently used first; a history
    /// left with no steps is removed.
    static func trim(_ histories: inout [UUID: (undo: [Preset], savedAs: Preset)], order: [UUID], budget: Int) {
        let fit = fitting(order, histories.mapValues { $0.undo.map(snapshotBytes) }, budget: budget)
        for (id, steps) in fit {
            guard let entry = histories[id], steps < entry.undo.count else { continue }
            histories[id] = steps == 0 ? nil : (Array(entry.undo.suffix(steps)), entry.savedAs)
        }
    }

    /// What one step holds on its own, estimated: a step shares every
    /// buffer with its neighbors except the edited group's rows and the
    /// list of groups, so its largest group's rows plus its groups.
    static func snapshotBytes(_ p: Preset) -> Int {
        (p.joysticks.map(\.bindings.count).max() ?? 0) * MemoryLayout<BindingModel>.stride
            + p.joysticks.count * MemoryLayout<JoystickMapping>.stride
    }

    /// How many of its newest steps each history keeps within `budget`:
    /// the oldest steps go first, so the preset used longest ago loses its
    /// steps one at a time from its oldest, and only once it has none does
    /// the next one start. The one used last always keeps its newest step.
    /// `order` is most recently used first; `stepBytes` is oldest step first.
    static func fitting(_ order: [UUID], _ stepBytes: [UUID: [Int]], budget: Int) -> [UUID: Int] {
        var keep = stepBytes.mapValues(\.count)
        var total = stepBytes.values.reduce(0) { $0 + $1.reduce(0, +) }
        for id in order.reversed() where total > budget {
            guard let steps = stepBytes[id] else { continue }
            let floor = id == order.first ? 1 : 0
            var n = steps.count
            var i = 0
            while total > budget, n > floor {
                total -= steps[i]
                i += 1
                n -= 1
            }
            keep[id] = n
        }
        return keep
    }

    static func history(for preset: Preset) -> [Preset]? {
        guard let entry = kept[preset.id], comparable(entry.savedAs) == comparable(preset) else { return nil }
        touch(preset.id)
        return entry.undo
    }

    private static func touch(_ id: UUID) {
        recent.removeAll { $0 == id }
        recent.insert(id, at: 0)
    }

    private static func forget(_ id: UUID) {
        kept[id] = nil
        recent.removeAll { $0 == id }
    }

    /// The content only: the store stamps the save time and owns whether
    /// it runs, and a group's open or closed state is not an edit.
    private static func comparable(_ p: Preset) -> Preset {
        var copy = p
        copy.modifiedAt = Date(timeIntervalSince1970: 0)
        copy.isActive = false
        copy.sortOrder = nil
        for i in copy.joysticks.indices { copy.joysticks[i].isExpanded = true }
        return copy
    }
}


// MARK: - Typed text, written after a pause

/// The text being typed in one editor field, not yet written to the draft
/// preset. Every change of the draft re-renders the editor (about 60 ms on
/// a full preset), so a field bound straight to the draft paid that on
/// every key, and typing fell behind the keys. The field shows its own
/// copy at once (see `DraftTextField`); the copy is written through the
/// field's own binding once the typing pauses, and before anything that
/// reads the draft: a click, a shortcut, Return, Tab, Escape, Save, Quit.
@MainActor final class EditorTextDraft {
    private var write: (() -> Void)?
    private var timer: Task<Void, Never>?
    /// When the first and the last key of the text not yet written were
    /// typed, for the editor's undo steps.
    private var firstKeyAt = 0.0, lastKeyAt = 0.0

    /// Whether typed text is waiting to be written.
    var isWaiting: Bool { write != nil }

    /// Keeps the latest text's write for the next pause in the typing.
    func hold(at time: Double = ProcessInfo.processInfo.systemUptime, _ write: @escaping () -> Void) {
        if self.write == nil { firstKeyAt = time }
        lastKeyAt = time
        self.write = write
        EditorTextDrafts.add(self)
        timer?.cancel()
        timer = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(EditorTextDrafts.pauseMilliseconds))
            guard !Task.isCancelled else { return }
            self?.commit()
        }
    }

    /// Writes the waiting text now.
    func commit() {
        timer?.cancel()
        timer = nil
        guard let write else { return }
        self.write = nil
        EditorTextDrafts.remove(self)
        EditorTyping.keys = (firstKeyAt, lastKeyAt)
        write()
    }

    /// Forgets the waiting text: its field is gone. Everything that takes
    /// a field away writes the text first (see `EditorTextDrafts`), and a
    /// write after the field has gone could land in the row or output
    /// that took its place.
    func drop() {
        timer?.cancel()
        timer = nil
        write = nil
        EditorTextDrafts.remove(self)
    }
}

/// Every field holding typed text not yet written to the draft preset.
@MainActor enum EditorTextDrafts {
    /// How long after the last key the text is written. Longer than the
    /// gap between two keys of steady typing, so a run of typing is one
    /// write; short enough that nothing on screen reads stale for long.
    static let pauseMilliseconds = 300
    private static var waiting: [ObjectIdentifier: EditorTextDraft] = [:]
    private static var monitor: Any?

    static var isEmpty: Bool { waiting.isEmpty }

    static func add(_ draft: EditorTextDraft) {
        waiting[ObjectIdentifier(draft)] = draft
        watch()
    }

    static func remove(_ draft: EditorTextDraft) {
        waiting[ObjectIdentifier(draft)] = nil
    }

    /// Writes every waiting text now. Called before anything reads or
    /// changes the draft preset from outside the field being typed in.
    static func flushAll() {
        guard !waiting.isEmpty else { return }
        for draft in Array(waiting.values) { draft.commit() }
    }

    /// Whether a key press is more than typing: a shortcut, or a key that
    /// leaves or ends the field. The text is written before such a key is
    /// handled, so Undo, Save, Tab and Return all find it in the draft.
    nonisolated static func keyEndsTyping(keyCode: UInt16, command: Bool, control: Bool) -> Bool {
        // Return, Tab, Escape, keypad Enter.
        command || control || [36, 48, 53, 76].contains(keyCode)
    }

    /// Watches the app's own clicks and keys from the first typed text on.
    /// A click on a button does not take the focus from a text field on
    /// the Mac, so the field would not know its text was about to be read.
    private static func watch() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown]) { event in
            guard !isEmpty else { return event }
            if event.type != .keyDown
                || keyEndsTyping(keyCode: event.keyCode,
                                 command: event.modifierFlags.contains(.command),
                                 control: event.modifierFlags.contains(.control)) {
                flushAll()
            }
            return event
        }
    }
}

/// A text field of the editor that keeps what is typed in a copy of its
/// own and writes it to the draft preset when the typing pauses (see
/// `EditorTextDraft`). `field` builds the real field around the copy, so
/// every modifier the field had stays where it was.
struct DraftTextField<Field: View>: View {
    private let source: SwiftUI.Binding<String>
    private let field: (SwiftUI.Binding<String>) -> Field
    @State private var text: String
    @State private var draft = EditorTextDraft()

    init(_ source: SwiftUI.Binding<String>, @ViewBuilder field: @escaping (SwiftUI.Binding<String>) -> Field) {
        self.source = source
        self.field = field
        _text = State(initialValue: source.wrappedValue)
    }

    var body: some View {
        field(SwiftUI.Binding(get: { text }, set: { typed($0) }))
            // The draft preset changed under the field (Undo, a name
            // picked from a list, a limit the binding applies): show that,
            // unless newer keys are still waiting to be written.
            .onChange(of: source.wrappedValue) { _, new in
                if !draft.isWaiting, new != text { text = new }
            }
            .onDisappear { draft.drop() }
    }

    private func typed(_ new: String) {
        guard new != text else { return }
        text = new
        let source = source
        draft.hold {
            if source.wrappedValue != new { source.wrappedValue = new }
        }
    }
}

/// A text field of one row whose typing the editor's history folds into
/// one undo step.
struct EditorTypingField: Hashable {
    enum Field: Hashable { case note }
    let row: UUID
    let field: Field
}

/// A text field that writes typing into the preset names itself here
/// just before it writes, so the editor's history can take a burst of
/// typing as one undo step. The editor's next history check reads the name
/// and clears it.
enum EditorTyping {
    @MainActor static var pending: EditorTypingField?
    /// When the first and the last key of the text being written were
    /// typed (see `EditorTextDraft`): the write comes a moment after the
    /// keys, and the undo steps are counted from the keys.
    @MainActor static var keys: (first: Double, last: Double)?

    @MainActor static func take() -> EditorTypingField? {
        defer { pending = nil }
        return pending
    }

    @MainActor static func takeKeys() -> (first: Double, last: Double)? {
        defer { keys = nil }
        return keys
    }

    /// Whether the step from one state to the other changed that field. A
    /// name left behind by a key that changed nothing must not fold some
    /// other edit into the typing before it.
    static func changed(_ field: EditorTypingField, from old: Preset, to new: Preset) -> Bool {
        func text(in preset: Preset) -> String?? {
            for joystick in preset.joysticks {
                if let row = joystick.bindings.first(where: { $0.id == field.row }) {
                    switch field.field {
                    case .note: return .some(row.note)
                    }
                }
            }
            return nil
        }
        guard let before = text(in: old), let after = text(in: new) else { return false }
        return before != after
    }
}

/// Which text field the editor's last undo step came from, and when its
/// last key was typed. A key typed in the same field under a second after
/// the key before it joins that step, so a run of typing at any speed is
/// one step; any other edit, or a pause of a second, starts the next.
struct EditorTypingBurst {
    static let window = 1.0
    private var field: EditorTypingField?
    private var lastKeyAt = 0.0

    /// Whether a change made at `time` (seconds, any steady clock) gets an
    /// undo step of its own. `field` is nil for every edit but typing.
    mutating func startsStep(field new: EditorTypingField?, at time: Double) -> Bool {
        startsStep(field: new, from: time, to: time)
    }

    /// The same for typing written in one piece after its keys: `first`
    /// and `last` are when the first and the last key of the piece were
    /// typed, so a pause is still measured from key to key.
    mutating func startsStep(field new: EditorTypingField?, from first: Double, to last: Double) -> Bool {
        let joins = new != nil && new == field && first - lastKeyAt < Self.window
        field = new
        lastKeyAt = last
        return !joins
    }
}

/// The inline edit in progress in the editor (a section heading, a row's
/// note), which Escape ends before it reaches the editor's Cancel.
enum EditorInlineEdit {
    @MainActor static var end: (() -> Bool)?
    /// Which field set `end`, so a field losing focus after another edit
    /// has started clears only its own closure.
    @MainActor static var owner: AnyHashable?

    /// Writes the field's text where it belongs, for a Save that comes
    /// before the field's own commit (which runs on its next update).
    @MainActor static var commit: (() -> Void)?

    @MainActor static func begin(_ id: AnyHashable, onCommit: (() -> Void)? = nil, _ close: @escaping () -> Bool) {
        owner = id
        end = close
        commit = onCommit
    }

    /// The field's commit again, from its latest render: rows moved while
    /// it was being typed, and the first one renamed the rows that had
    /// moved into the old place.
    @MainActor static func refreshCommit(_ id: AnyHashable, _ onCommit: @escaping () -> Void) {
        guard owner == id else { return }
        commit = onCommit
    }

    @MainActor static func reset() {
        end = nil
        owner = nil
        commit = nil
    }

    /// Macro Text panes holding lines nobody applied, by row. Kept while
    /// the pane is hidden (the List view, a paste or import started there),
    /// since the lines are kept too, and apart from the one focused field
    /// above, so a heading edited after the pane cannot take its place.
    /// Every closure takes the row as the draft holds it now, never the
    /// row view's own binding: that binding reached its group by index, so
    /// a group removed above it, or a row deleted and undone, left the
    /// closure reading a dead or wrong view.
    struct HeldPane {
        /// Every reason to ask, together: a pane both stale and opening
        /// something was written after the stale sentence alone.
        enum Wait { case clean, needsYes([String]), blocked(String) }
        /// Whether the lines can be written without asking, and why not.
        let wait: (BindingModel) -> Wait
        /// The change the lines make to the row, or nil when they must
        /// not be written; `confirmed` when the person said yes.
        let write: (BindingModel, _ confirmed: Bool) -> ((inout BindingModel) -> Void)?
        /// For Quit's alert: what is lost when they are not written.
        let lostLine: (BindingModel) -> String
    }
    @MainActor static var panes: [UUID: HeldPane] = [:]

    @MainActor static func holdPane(_ row: UUID, _ pane: HeldPane) { panes[row] = pane }
    @MainActor static func dropPane(_ row: UUID) { panes[row] = nil }

    /// The panes of rows still in the draft (a deleted row's lines go with
    /// it), with each row as the draft holds it, in the draft's order.
    @MainActor static func heldPanes(in preset: Preset) -> [(row: BindingModel, pane: HeldPane)] {
        preset.joysticks.flatMap(\.bindings).compactMap { row in panes[row.id].map { (row, $0) } }
    }

    /// Writes a pane's change to its row in the draft.
    @MainActor static func apply(_ change: (inout BindingModel) -> Void, to rowID: UUID, in preset: inout Preset) {
        for g in preset.joysticks.indices {
            if let i = preset.joysticks[g].bindings.firstIndex(where: { $0.id == rowID }) {
                change(&preset.joysticks[g].bindings[i])
                return
            }
        }
    }

    /// The focused field's text. Called on its own, before any `&preset`:
    /// the editor's preset is @State, whose inout access works on a copy
    /// taken first and written back after, so a field committed inside
    /// that access (a section name, an Automation number) was overwritten.
    @MainActor static func commitField() {
        // Text typed a moment ago and not yet written (see `EditorTextDraft`).
        EditorTextDrafts.flushAll()
        commit?()
    }

    /// Every pane whose lines read clean. Run commitField() first.
    @MainActor static func commitPanes(in preset: inout Preset) {
        for (row, pane) in heldPanes(in: preset) {
            guard case .clean = pane.wait(row), let change = pane.write(row, false) else { continue }
            apply(change, to: row.id, in: &preset)
            // Written: no longer held, so nothing says its lines were lost.
            dropPane(row.id)
        }
    }

    /// Everything the editor hands back when it closes.
    @MainActor static func resetAll() {
        reset()
        panes = [:]
    }

    @MainActor static func clear(_ id: AnyHashable) {
        guard owner == id else { return }
        end = nil
        owner = nil
        commit = nil
    }
}

/// A device group with the values it shows beside it, compared in place of
/// the group's binding and closures (see `groupShell`). Every input the
/// group draws from is here; the stand-in pad name is read only when its
/// button is clicked, through the editor's state, so it is not.
private struct EditorGroupShell: View, Equatable {
    let group: JoystickGroupView
    /// The group as the editor held it at this pass. Not the binding's
    /// value: old and new shells' bindings read the same storage.
    let snapshot: JoystickMapping
    let index: Int
    let controllerName: String
    let pulsingBindingID: UUID?
    let focusBindingID: UUID?
    let revealThrough: UUID?
    let revealAll: Bool
    let resolvedSlot: Int?
    let presetsVersion: Int
    let namesVersion: Int
    let triggerFeelLeft: Int
    let triggerFeelRight: Int
    /// The Automation card's values, on the last group only (it sits
    /// beside that group's Regions card); nil on every other group.
    let automation: PresetAutomation?
    let automationLive: Bool
    let automationPlayStation: Bool

    // nonisolated: Equatable's requirement is not actor-isolated, and the
    // comparison touches only Sendable value-type stored properties.
    nonisolated static func == (l: Self, r: Self) -> Bool {
        l.snapshot == r.snapshot && l.index == r.index && l.controllerName == r.controllerName
            && l.pulsingBindingID == r.pulsingBindingID && l.focusBindingID == r.focusBindingID
            && l.revealThrough == r.revealThrough && l.revealAll == r.revealAll
            && l.resolvedSlot == r.resolvedSlot && l.presetsVersion == r.presetsVersion
            && l.namesVersion == r.namesVersion
            && l.triggerFeelLeft == r.triggerFeelLeft && l.triggerFeelRight == r.triggerFeelRight
            && l.automation == r.automation && l.automationLive == r.automationLive
            && l.automationPlayStation == r.automationPlayStation
    }

    var body: some View { group }
}

/// The Automation card, run again only when its own values change: as a
/// plain input it ran with every row edit, its binding being new each pass.
private struct EditorAutomationCard: View, Equatable {
    let automation: SwiftUI.Binding<PresetAutomation>
    /// Compared in place of the binding, which reads the live draft.
    let value: PresetAutomation
    let isLive: Bool
    let usesPlayStation: Bool

    nonisolated static func == (l: Self, r: Self) -> Bool {
        l.value == r.value && l.isLive == r.isLive && l.usesPlayStation == r.usesPlayStation
    }

    var body: some View {
        PresetAutomationSection(automation: automation, isLive: isLive, usesPlayStation: usesPlayStation)
            // The jump lands on a mark above the section, so its
            // heading stops below the collapsed top row, not under it.
            .background(alignment: .top) {
                Color.clear.frame(height: 1).offset(y: -64).id("editor-automation")
            }
    }
}

/// Where the editor's header ends, in the scroll view's own space, so the
/// header can turn into the top row once it has scrolled away.
private struct EditorHeaderBottomKey: PreferenceKey {
    static let defaultValue: CGFloat = .infinity
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = min(value, nextValue()) }
}

/// A region drawn, moved, resized, renamed or typed in a region editor
/// changes a region service, not the preset: each one is a step of the
/// editor's undo history too. Read a turn later, once the change has landed.
/// Settings over the open editor: Cmd-comma and the menu bar's Settings
/// reached only the main window's sheet, which cannot show while the editor
/// is up, so they did nothing (1.8 had a separate Settings window).
private struct EditorSettingsSheet: ViewModifier {
    let presetStore: PresetStore
    let controllerService: GameControllerService
    @State private var tab: SettingsView.SettingsTab?

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: .inputConfigOpenSettings)) { _ in
                _ = MenuBarController.takePendingMainAction(.settings)
                open(.general)
            }
            .onReceive(NotificationCenter.default.publisher(for: .inputConfigOpenAbout)) { _ in
                _ = MenuBarController.takePendingMainAction(.about)
                open(.about)
            }
            // Over the editor it is out of reach of ContentView's closer.
            .onReceive(NotificationCenter.default.publisher(for: .inputConfigCloseSheetsForQuit)) { _ in tab = nil }
            .sheet(item: $tab) { t in
                SettingsSheet(tab: t) { tab = nil }
                    .environmentObject(presetStore)
                    .environmentObject(controllerService)
            }
    }

    /// Not over a sheet the editor itself has up, a window whose parent is
    /// the editor. Asked of every window: the key window can be nil just
    /// after the app comes forward.
    private func open(_ wanted: SettingsView.SettingsTab) {
        guard tab == nil, !NSApp.windows.contains(where: { $0.sheetParent?.sheetParent != nil }) else { return }
        tab = wanted
    }
}

private struct RegionHistoryHooks: ViewModifier {
    let onChange: () -> Void
    /// Changes in quick succession (every step of a drag) settle into one
    /// step: the history records once they have stopped for a moment.
    @State private var pending: DispatchWorkItem?

    private func settle() {
        pending?.cancel()
        let work = DispatchWorkItem {
            // A drag held still is still one drag: wait for the button to
            // come up, so Undo goes back to where the drag started.
            if NSEvent.pressedMouseButtons & 1 != 0 { settle(); return }
            onChange()
        }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    func body(content: Content) -> some View {
        content
            .onReceive(StickRegionService.shared.$regionsByStick.dropFirst()) { _ in settle() }
            .onReceive(CursorRegionService.shared.$regions.dropFirst()) { _ in settle() }
            .onReceive(NotificationCenter.default.publisher(for: TouchpadService.regionsDidChange)) { _ in settle() }
            // The Screen Colors, Screen Text and Voice Phrases sheets edit
            // their services too; outside the history, the next row edit
            // snapshotted stale watches and Undo took the sheet edit back.
            .onReceive(ScreenPixelService.shared.$watches.dropFirst()) { _ in settle() }
            .onReceive(ScreenTextService.shared.$watches.dropFirst()) { _ in settle() }
            .onReceive(VoicePhraseService.shared.$phrases.dropFirst()) { _ in settle() }
    }
}

#if DEBUG
/// `inputconfig.debug.editnote "<group> <row> <text>"`: the perf bench's
/// keystroke, one row's note set as its note field sets it. A modifier of its
/// own: one more closure in the editor's chain did not type-check in time.
private struct EditNoteHook: ViewModifier {
    @Binding var preset: Preset
    func body(content: Content) -> some View {
        content.onReceive(DebugHookRelay.shared.publisher("inputconfig.debug.editnote")) { note in
            let parts = ((note.object as? String) ?? "").split(separator: " ", maxSplits: 2).map(String.init)
            guard parts.count == 3, let g = Int(parts[0]), let r = Int(parts[1]),
                  preset.joysticks.indices.contains(g), preset.joysticks[g].bindings.indices.contains(r) else { return }
            preset.joysticks[g].bindings[r].note = parts[2]
        }
    }
}
#endif
