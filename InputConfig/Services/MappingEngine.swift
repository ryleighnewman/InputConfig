import Foundation
import Combine
import AppKit
import AVFoundation
import Speech
import GameController

extension BindingModel {
    /// What belongs to the input a row just left. Block held back the key a
    /// row was changed to (a 1.8 middle-click row made a key row swallowed
    /// that key after the update), and Only while held has no release to
    /// stop at on an input that is never held: the editor showed Every
    /// press while the engine cut the macro after one step.
    @MainActor mutating func forgetInputBoundOptions() {
        blockOriginal = nil
        if MappingEngine.isNeverHeld(input) { macroInterruptOnRelease = nil }
    }
}

/// The core engine that reads controller inputs and fires output actions.
/// 120Hz polling with debug logging capability.
@MainActor
class MappingEngine: ObservableObject {
    @Published var isRunning: Bool = false {
        didSet {
            if isRunning, !oldValue { ControllerPowerService.shared.presetStarted() }
            // The light bar follows the running preset's choice, else Settings:
            // weighed after this turn of the run loop, so a reload's stop and
            // start (or a switch between presets) never flips it in between.
            if isRunning != oldValue {
                DispatchQueue.main.async { [weak self] in self?.controllerService.reloadLightBarControlFromDefaults() }
            }
            // A preset made for a Switch 2 controller looks for one over
            // Bluetooth while it runs, without changing the Settings switch.
            // Weighed after this turn of the run loop: a reload or a switch
            // stops and starts in one turn, and the link must not drop.
            if isRunning != oldValue { weighSwitch2SearchSoon() }
            #if DEBUG
            if isRunning { Self.debugRunning[ObjectIdentifier(self)] = activePreset?.name ?? "?" } else { Self.debugRunning.removeValue(forKey: ObjectIdentifier(self)) }
            #endif
        }
    }
    #if DEBUG
    /// Tests: the engines running right now, to catch one left running.
    nonisolated(unsafe) static var debugRunning: [ObjectIdentifier: String] = [:]
    #endif
    @Published var activePreset: Preset? {
        // Scroll direction and Smooth scrolling follow the running preset,
        // edits included, and are off when nothing runs.
        didSet { applyScrollStyle() }
    }

    /// Whether a preset is made for a controller macOS reads only through
    /// InputConfig's own Bluetooth link: a group set to the Switch 2 Pro
    /// Controller, the GameCube controller for Switch 2 or a Joy-Con 2 pair.
    static func wantsSwitch2Bluetooth(_ preset: Preset) -> Bool {
        let models: Set<ControllerModelID> = [.switch2Pro, .gameCubeSwitch2, .joyCon2Pair]
        return preset.joysticks.contains { group in
            guard let m = group.controllerModel else { return false }
            return models.contains(ControllerModelID(m).base)
        }
    }

    /// Whether a preset holds the Switch 2 search: one made for such a
    /// controller runs, or the restart hold is watched for one that
    /// stopped. The hold has to come from that controller, and with its
    /// link closed at the stop it never could: the way back was lost for
    /// someone who runs the Mac from that controller alone.
    static func holdsSwitch2Search(running: Bool, presetWants: Bool, restartWatched: Bool, watchedWants: Bool) -> Bool {
        running ? presetWants : restartWatched && watchedWants
    }

    /// Asks it after this turn of the run loop, when a stop and the start
    /// or the restart watch that follows it in the same turn are done.
    private func weighSwitch2SearchSoon() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if Self.holdsSwitch2Search(running: self.isRunning,
                                       presetWants: self.activePreset.map(Self.wantsSwitch2Bluetooth) ?? false,
                                       restartWatched: self.restartWatch != nil,
                                       watchedWants: self.restartWatchWantsSwitch2) {
                Switch2BluetoothService.shared.startForPreset()
            } else {
                Switch2BluetoothService.shared.stopForPreset()
            }
        }
    }

    /// Hands the running preset's Scroll direction and Smooth scrolling to
    /// the simulator; the Test Bench calls it again after its own checks.
    func applyScrollStyle() {
        // A reload applies it once, at its end: stop and start in between
        // removed the wheel tap and made it again, and cut a pad's glide.
        guard !reloadHoldsScrollStyle else { return }
        let a = activePreset?.automation
        let reverseV = a?.scrollReverseVertical == true
        let reverseH = a?.scrollReverseHorizontal == true
        let smooth = a?.smoothScrolling == true
        InputSimulator.shared.setScrollStyle(
            reverseVertical: reverseV, reverseHorizontal: reverseH,
            glideMs: smooth ? (a?.smoothScrollMs ?? PresetAutomation.defaultSmoothScrollMs) : nil)
        // The mouse wheel too, unless the preset leaves it out, and not
        // while outputs are suspended (asleep, locked, an unlisted app),
        // paused, or held for a Scan in the editor.
        let mouse = suspendReasons.isEmpty && !outputsPaused && !editorScanGate
        // Held to the slider's range, as the poll loop holds it.
        let stored = a?.scrollMultiplier ?? 1
        let speed = stored.isFinite && stored > 0 ? min(20, max(0.05, stored)) : 1
        // Held back, the shaper keeps its tap and lets scrolls pass, so an
        // app switch or a lock does not remove and remake it.
        MouseWheelShaper.shared.configure(
            reverseVertical: reverseV,
            reverseHorizontal: reverseH,
            wheel: a?.scrollReverseSkipsMouse != true,
            trackpad: a?.scrollReverseTrackpad == true,
            smooth: smooth && a?.smoothScrollSkipsMouse != true,
            wheelSpeed: a?.scrollSpeedIncludesMouse == true ? speed : 1,
            trackpadSpeed: a?.scrollSpeedIncludesTrackpad == true ? speed : 1,
            passing: !mouse)
        // Pointer speed on the Mac's own mouse and trackpad, when asked.
        let pointerStored = a?.sensitivityMultiplier ?? 1
        let pointerSpeed = pointerStored.isFinite && pointerStored > 0 ? min(20, max(0.05, pointerStored)) : 1
        let steady = a?.pointerSteadying ?? 0
        PointerSpeedShaper.shared.configure(speed: a?.pointerSpeedIncludesMouse == true ? pointerSpeed : 1,
                                            reverseX: a?.pointerReverseHorizontal == true,
                                            reverseY: a?.pointerReverseVertical == true,
                                            steadying: steady.isFinite ? min(1, max(0, steady)) : 0,
                                            passing: !mouse)
        // The light bar follows the running preset's choice, else Settings
        // (an edit to it included), weighed once the moment settles.
        DispatchQueue.main.async { [weak self] in self?.controllerService.reloadLightBarControlFromDefaults() }
    }
    private var reloadHoldsScrollStyle = false

    /// The reason held while Only in these apps keeps the preset quiet.
    static let unlistedAppReason = "app not listed"

    /// Only in these apps: outputs are suspended while an app the preset
    /// does not list is in front. InputConfig itself always counts as
    /// listed, so the preset can still be stopped and edited from here.
    func updateAppGate(frontmost: String? = NSWorkspace.shared.frontmostApplication?.bundleIdentifier) {
        // The lock screen, the screen saver and password prompts are not an
        // app switched to, at a start either: gated there, "app not listed"
        // sat beside "screen lock" and ended the lock-screen pointer.
        guard Self.frontmostCountsForGate(frontmost) else { return }
        if let a = activePreset?.automation, Self.appGateHolds(a, frontmost: frontmost) {
            suspend(Self.unlistedAppReason)
        } else {
            resume(Self.unlistedAppReason)
        }
    }

    nonisolated static func frontmostCountsForGate(_ bundleID: String?) -> Bool {
        bundleID.map { !FrontmostAppWatcher.systemOverlays.contains($0) } ?? true
    }

    /// Whether Only in these apps holds the preset back with this app in
    /// front. An unknown app in front, or an empty list, holds nothing.
    nonisolated static func appGateHolds(_ a: PresetAutomation, frontmost: String?) -> Bool {
        guard a.onlyInListedApps == true,
              let listed = a.autoActivateBundleIDs, !listed.isEmpty,
              let front = frontmost?.lowercased(),
              front != Bundle.main.bundleIdentifier?.lowercased()
        else { return false }
        return !listed.contains { $0.lowercased() == front }
    }

    /// Non-published copies of exactly what the 120 Hz poll loop reads.
    ///
    /// `pollControllers` used to start with `guard let preset = activePreset`,
    /// which goes through the @Published getter and re-materializes the whole
    /// Preset - every JoystickMapping, BindingModel and OutputAction - on
    /// EVERY tick. That showed up in a profile as `initializeWithCopy for
    /// BindingModel` / `OutputAction` and as time inside
    /// `activePreset.getter`. These are refreshed only when the preset
    /// actually changes.
    private var pollJoysticks: [JoystickMapping] = []
    private var pollDriveConfig: DriveConfig?
    /// Effective poll rate of the active timer in Hz. Driven by
    /// `installPollTimer()` so the UI (DebugLogView footer, Settings
    /// readout) always shows the *actual* rate, not the saved
    /// default. 120 is the same default we apply in installPollTimer
    /// when no setting is saved yet.
    @Published var currentPollHz: Int = 120
    /// Adaptive polling. A preset that reads only controller buttons, sticks
    /// and the D-pad (MIDI, keys and mouse buttons too) drops to
    /// `idlePollHz` after `idleAfter` seconds with nothing pressed, held or
    /// moving, and any input brings it straight back: GameController's change
    /// callback, a MIDI message or a key event wakes it at once, and the
    /// slower poll sees every other change itself. Polling a still
    /// controller 120 times a second was most of what the app cost while it
    /// sat in the background with a preset on. Raw HID pads, the Steam
    /// Controller and racing wheels wake it through DirectPadActivity.
    private var idlePolling = false {
        didSet { if idlePolling != oldValue { DirectPadActivity.shared.setResting(idlePolling) } }
    }
    private var idleEligible = false
    /// The running preset's "D-pad: one direction at a time", and which axis
    /// of each D-pad went down first (1 across, 2 up and down), keyed by
    /// group times 16 plus the hat index.
    private var dpadOneWay = false
    private var dpadHeldAxis: [Int: UInt8] = [:]
    private var lastInputChangeAt: CFTimeInterval = 0
    private static let idlePollHz = 30
    private static let idleAfter: CFTimeInterval = 2.0
    /// The running preset reads a controller at all (any input that needs
    /// a slot), as against only the Mac's keyboard and mouse, MIDI and the
    /// like. Set at start; the idle rate reads it.
    private var idleReadsPads = true
    /// The rate the poll timer was installed at, 0 for no timer.
    private var installedPollHz = 0
    /// Mirror of currently-active inputs. NOT @Published - observers update
    /// via the throttled `activeInputsPublished` instead so a fast-changing
    /// joystick does not re-render the editor 120 times per second.
    var activeInputs: Set<String> = []
    /// Not published here on purpose: see LiveInputStore. Mirrored there
    /// at the same 10 Hz cadence, so the editor rows still light without
    /// the whole window re-rendering.
    var activeInputsPublished: Set<String> = [] {
        didSet { LiveInputStore.shared.active = activeInputsPublished }
    }
    private var activeInputsLastFlush: CFTimeInterval = -.infinity

    private var controllerService: GameControllerService
    /// For Settings' reload after Reset or Restore.
    var controllerServiceForSettings: GameControllerService { controllerService }
    private var pollTimer: Timer?

    /// Subscription to `ExternalInputDeviceService.events`. Established in
    /// `start()` and canceled in `stop()` so the engine only listens to
    /// keyboards / mice while a preset is active.
    private var externalEventSubscription: AnyCancellable?
    /// Tracks the last seen power-source label so we can re-install
    /// the poll timer only when the user actually plugs / unplugs.
    /// Without this gate the @Published source string would trigger an
    /// applyPollRate on every IOPS refresh tick (every 5 s).
    private var powerSourceSubscription: AnyCancellable?
    /// True while this engine holds a SystemStatsService retain.
    private var holdsSystemStats = false
    private var controllerListSubscription: AnyCancellable?
    private var rawSlotSubscription: AnyCancellable?
    private var steamSlotSubscription: AnyCancellable?
    private var racingWheelSlotSubscription: AnyCancellable?
    private var ignoredSubscription: AnyCancellable?
    private var accessibilitySubscription: AnyCancellable?
    /// Which controller object held each slot at the last check, so a
    /// different pad taking a slot resets that slot's held state.
    private var slotOccupants: [Int: String] = [:]
    private var lastSeenPowerSource: String?

    /// Per-device map of currently-held HID keyboard usages. Updated by the
    /// IOHIDManager callback in `ExternalInputDeviceService`; read by the
    /// 120 Hz poll loop the same way it reads controller state.
    private var externalKeysDown: [String: Set<Int>] = [:]
    /// Per-device map of currently-held mouse button indices.
    private var externalMouseButtonsDown: [String: Set<Int>] = [:]
    /// Accumulated mouse motion deltas since the last poll frame, per device.
    /// Reset to zero at the start of every poll frame.
    private var externalMouseDX: [String: Int] = [:]
    private var externalMouseDY: [String: Int] = [:]
    /// Accumulated scroll wheel ticks since the last poll frame, per device.
    private var externalScrollDX: [String: Int] = [:]
    private var externalScrollDY: [String: Int] = [:]

    private var activeStates: [Int: Set<String>] = [:]
    private let defaultAxisThreshold: Float = 0.25
    /// The smallest per-frame touchpad move a row counts, as a fraction of
    /// the pad: just under one native step on every pad. A PlayStation step
    /// is 1/1919 (0.00052); a Steam Controller's sideways step is scaled by
    /// 1080/1920 (0.00029), and at 0.0005 every slow horizontal slide on it
    /// was dropped.
    private static let touchpadMotionThreshold: Float = 0.00025
    private let hatThreshold: Float = 0.5

    // Toggle mode state: tracks which bindings are currently toggled on
    private var toggleStates: [String: Bool] = [:]
    /// Presses fired so far in the current turbo run, per binding, for the
    /// auto-click "stop after N presses" setting.
    private var turboCounts: [String: Int] = [:]
    /// The controller slot whose bindings are being evaluated right now, so
    /// an app action fired from a button can act on that controller.
    private var pollingJoystickIndex: Int = 0
    /// Group index to the controller slot it reads; see `effectiveSlot`.
    /// Every pad arriving, leaving or moving goes through an assignment
    /// here, so the direct pads the idle poll listens to follow it.
    private var slotForGroup: [Int: Int] = [:] {
        didSet { refreshDirectPadWatch() }
    }
    /// The raw HID pads, Steam Controller and racing wheels the groups read,
    /// as handed to DirectPadActivity. Only the ones this preset reads: a
    /// Stream Deck or adapter left plugged in kept every preset awake.
    private var directPadSources: Set<ObjectIdentifier> = []
    /// A group reads a racing wheel: the preset keeps the full rate, as in
    /// 1.9. Whether GameController calls the wheel's change handler on an
    /// acquired wheel is not yet checked on hardware, and
    /// without it a paddle flick between two slow ticks was lost.
    private var readsRacingWheel = false

    /// Runs on every slot map assignment (the poll's 2 Hz resolve too), so
    /// it walks the dictionaries by slot and hands the set over only when it
    /// changed. A preset that reads no pad (keys, mouse buttons, MIDI) does
    /// not listen even when its groups' slots hold one.
    private func refreshDirectPadWatch() {
        var sources: Set<ObjectIdentifier> = []
        var wheelRead = false
        if idleEligible, idleReadsPads {
            let raw = controllerService.rawHIDGamepadSlots, wheels = controllerService.racingWheelSlots
            let steam = controllerService.steamControllerSlot
            for slot in slotForGroup.values {
                if let pad = raw[slot] { sources.insert(ObjectIdentifier(pad)) }
                if let wheel = wheels[slot] { sources.insert(ObjectIdentifier(wheel)); wheelRead = true }
                if slot == steam { sources.insert(ObjectIdentifier(SteamControllerService.shared)) }
            }
        }
        readsRacingWheel = wheelRead
        guard sources != directPadSources else { return }
        directPadSources = sources
        DirectPadActivity.shared.watch(sources)
    }
    /// Groups that read the touchpad feed's controller; nil lets every group.
    /// TouchpadService tracks one surface, so a second player's touchpad
    /// rows fired from the first player's pad.
    private var touchpadGroups: Set<Int>?
    /// The same for the second surface (a Steam Controller's left pad).
    private var secondTouchGroups: Set<Int>?
    /// The same for the Steam right-pad surface.
    private var steamTouchGroups: Set<Int>?

    /// Whether the group being polled reads a Steam Controller.
    private var pollingSteamGroup: Bool {
        controllerService.isSteamSlot(slotForGroup[pollingJoystickIndex] ?? pollingJoystickIndex)
    }

    /// The touch surface a row on the group being polled reads.
    private func touchService(_ surface: Int?) -> TouchpadService {
        TouchpadService.forSurface(surface, steam: pollingSteamGroup)
    }

    /// The groups allowed to read that surface, nil for any.
    private func touchGate(_ surface: Int?) -> Set<Int>? {
        if surface == 1 { return secondTouchGroups }
        return pollingSteamGroup ? steamTouchGroups : touchpadGroups
    }

    /// Tilt pointing (position control). The pointer's offset is a function
    /// of the controller's absolute tilt: offset = gain x (angle - angle at
    /// anchor). Point up, slam down to flat, and the pointer is back on the
    /// anchor because the anchor is an angle, not a sum of steps. This is how
    /// console pointer modes work (Wii, Switch); a relative gyro-as-mouse
    /// cannot promise it. Re-anchored on start, re-zero and Center Pointer.
    /// The state and its filter live in `TiltPointer`.
    /// Keyed by group and tilt channel (pitch on gyro X, roll on gyro Y).
    private var pitchAnchors: [Int: TiltPointer] = [:]
    /// Set to drop every anchor. Taken up only on a later poll than the one
    /// that asked (`pitchAnchorResetPoll`): a re-zero pressed on the
    /// controller fires in the middle of a poll whose state was read before
    /// the re-zero touched the tilt estimate, and anchoring on that stale
    /// state put the whole difference onto the pointer one poll later, a
    /// jump away from the center it had just been put on.
    private var pitchAnchorReset = true {
        didSet { if pitchAnchorReset { pitchAnchorResetPoll = pollCount } }
    }
    private var pitchAnchorResetPoll = 0
    /// Groups whose anchors a re-zero on one pad drops, with the poll that
    /// asked: taken up on a later poll, as `pitchAnchorReset` is.
    private var groupAnchorResets: [Int: Int] = [:]
    private func anchorKey(_ group: Int, _ channel: MotionChannel) -> Int { group &* 16 &+ channelIndex(channel) }

    /// A re-center in progress: where the pointer was put, and when. Motion
    /// rows send nothing until it is confirmed, then anchor on fresh state.
    /// `groups` is the set a re-zero on one pad asked for (nil: every
    /// group), so the confirmation drops only those anchors.
    private var motionRecenter: (point: CGPoint, poll: Int, at: CFTimeInterval, groups: Set<Int>?)?

    /// Make the controller's current tilt the pointer's new neutral, with
    /// the pointer at the center of the display it is on (every re-zero, the
    /// Center Pointer action). Only while a preset is moving the pointer from
    /// motion (in the editor too, where the pointer keeps working); with
    /// none, a re-zero leaves the pointer alone.
    ///
    /// With a `slot` (the re-zero was pressed on one pad), only the groups
    /// reading that pad let go of their anchors; a re-zero on a pad no
    /// group reads leaves the pointer alone. Without one, every group.
    /// With a `point` (Return Pointer to Spot), the pointer stays there and
    /// the motion rows anchor from it instead of the center: re-centering
    /// threw the spot away.
    func reanchorMotion(slot: Int? = nil, at point: CGPoint? = nil) {
        var groups: Set<Int>?
        if let slot {
            let reading = Set((activePreset?.joysticks.indices ?? 0..<0).filter { (slotForGroup[$0] ?? $0) == slot })
            guard !reading.isEmpty else { return }
            for g in reading { groupAnchorResets[g] = pollCount }
            angleNeutral = angleNeutral.filter { !reading.contains($0.key / 16) }
            groups = reading
        } else {
            pitchAnchorReset = true
            // Return Pointer to Spot and Next Screen place the pointer, they
            // do not re-zero: a tilt row measured from the grip keeps it.
            if point == nil { angleNeutral.removeAll() }
        }
        guard isRunning, !outputsBlocked || pointerOnly, let preset = activePreset,
              preset.joysticks.indices.contains(where: { g in
                  groups?.contains(g) != false
                      && preset.joysticks[g].bindings.contains { $0.input.type == .motion && Self.drivesPointer($0) }
              }) else { return }
        // Whatever this poll's motion rows already added is dropped, so it
        // does not land after the warp.
        pendingMotionDeltaX = 0
        pendingMotionDeltaY = 0
        guard let center = point ?? InputSimulator.shared.centerPointerOnCurrentScreen() else { return }
        motionRecenter = (center, pollCount, CACurrentMediaTime(), groups)
    }

    /// Called at the top of every poll. The pointer pump may still be paying
    /// out the motion of the poll before the re-center (it spreads each
    /// poll's movement over the next few milliseconds), which nudged the
    /// pointer off the center it was just put on. Once that has run out (two
    /// polls and 40 ms), the pointer is put back on the same center and the
    /// motion rows anchor from there. A re-zero on one pad keeps the drop
    /// to the groups reading that pad; the others keep pointing as they were.
    private func confirmMotionRecenter() {
        guard let pending = motionRecenter else { return }
        if let groups = pending.groups {
            for g in groups { groupAnchorResets[g] = pollCount }
        } else {
            pitchAnchorReset = true
        }
        guard pollCount >= pending.poll + 2, CACurrentMediaTime() - pending.at >= 0.04 else { return }
        InputSimulator.shared.warpPointer(to: pending.point)
        motionRecenter = nil
    }

    /// Radians of tilt offset not yet sent to the pointer for this group,
    /// smoothed (see `TiltPointer`), or nil when the controller has no
    /// absolute tilt. Positive = nose up (or right side down) relative to
    /// the anchor. Zero while a re-anchor waits for fresh state.
    private func pendingTilt(group: Int, channel: MotionChannel, state: ControllerState,
                             deadzone: Float? = nil) -> Float? {
        guard let absolute = state.motionAbsolute[channel] else { return nil }
        if pitchAnchorReset {
            guard pollCount > pitchAnchorResetPoll, motionRecenter == nil else { return 0 }
            pitchAnchors = [:]
            pitchAnchorReset = false
        }
        if let asked = groupAnchorResets[group] {
            guard pollCount > asked, motionRecenter == nil else { return 0 }
            groupAnchorResets[group] = nil
            dropAnchors(group: group)
        }
        let key = anchorKey(group, channel)
        var entry = pitchAnchors[key] ?? TiltPointer(anchor: absolute)
        // Once per poll per channel, however many rows read it.
        if entry.updatedPoll != pollCount {
            entry.update(absolute: absolute, dt: frameScale / 120,
                         deadzone: deadzone ?? TiltPointer.defaultDeadzone)
            entry.updatedPoll = pollCount
        }
        pitchAnchors[key] = entry
        return entry.owed
    }
    private var slotResolveTick = 0
    private var loggedSlotRedirect: [Int: Int] = [:]
    /// Fader engagement per absolute-volume binding: resting position at
    /// activation, and whether the user has moved the control since.
    private var faderBaseline: [UUID: Float] = [:]
    private var faderEngaged: Set<UUID> = []
    // Turbo state: tracks last fire time for turbo bindings
    /// Last fire time per turbo binding, expressed as CACurrentMediaTime
    /// seconds (monotonic, allocation-free). Was previously [String: Date]
    /// which forced a fresh Date() allocation on every turbo poll.
    private var turboTimestamps: [String: CFTimeInterval] = [:]
    /// bindKeys whose macro chain is currently executing. Used to
    /// suppress a fresh executeMacro() call on a re-press while the
    /// previous chain is still running, preventing parallel macro
    /// threads that doubled outputs.
    private var macrosInFlight: Set<String> = []
    /// The newest chain started on each row. Pauses and locks clear
    /// `macrosInFlight` while chains still run, so an older chain's finish
    /// cleared the flag of a newer one and a third press ran two at once.
    private var macroChainToken: [String: Int] = [:]
    private var macroChainCounter = 0
    /// Rows whose current press began inside their double-tap window.
    private var secondTapPressed: Set<String> = []
    /// Rows with an app action whose control has been seen up since the
    /// preset started; cleared on every start.
    private var armedAppActionRows: Set<String> = []
    /// After a preset starts and after a Scan starts or ends in the editor,
    /// a row whose control is already down waits for it to come up before
    /// it can fire: a click held through an auto-switch came back as the
    /// second half of a double click, and a scanned toggle or tap-hold row
    /// started clicking inside the editor. Rows seen up since then:
    private var rowsSeenUp: Set<String> = []
    private var requireSeenUp = false
    private var heldRowBlockedThisPoll = false
    private var lastPointerWhileEditing = false

    /// Pointer motion and scrolling from a held stick carry on through
    /// those edges; they have no press to repeat. Nor has a virtual stick or
    /// trigger that follows its input: a throttle held through a preset
    /// switch read nothing until it was let go.
    private static func waitsForRelease(_ binding: BindingModel) -> Bool {
        guard binding.holdOutputs == nil, binding.doubleTapOutputs == nil, binding.tripleTapOutputs == nil, binding.macroSteps == nil,
              binding.toggleMode != true, binding.turboEnabled != true, !binding.outputs.isEmpty else { return true }
        let follows = rowFollowsVirtualAnalog(binding)
        return !binding.outputs.allSatisfy {
            $0.type == .mouseMotion || $0.type == .mouseWheel
                || (follows && $0.type == .gameController && $0.resolvedControllerControl.isAnalog)
        }
    }

    /// Starts the wait above for every row.
    private func holdBackHeldRows() {
        rowsSeenUp.removeAll()
        requireSeenUp = true
    }

    /// What the poll reads about one row that cannot change while the
    /// preset runs, worked out once by start (a reload starts again) from
    /// `pollJoysticks`, the rows the loop goes through. Each poll used to
    /// look these up by row id in five caches, build a chord row's held
    /// controls again (an array per row per poll), and scan every row's
    /// outputs in four passes for answers that never changed. A class, so
    /// the loop takes one reference per row rather than a copy of each field.
    private final class PollRow {
        /// "group:uuid": the row's own press state, timers and held keys.
        let bindKey: String
        /// The input's serialized form, shared by the rows on that input.
        let plainKey: String
        /// plainKey, or for a chord its input and held controls.
        let inputKey: String
        let modifiers: [InputEvent]
        let modifierSet: Set<String>
        /// The row's input, for a MIDI note played As played.
        let input: InputEvent
        /// Any of its lists sends an app action (see armedAppActionRows).
        let isAppAction: Bool
        /// Its outputs include one fireContinuousOutputs acts on.
        let hasContinuousOutputs: Bool
        let hasAbsoluteVolume: Bool
        /// The axes its zone takes over while held (a zone row that does
        /// not share its stick); empty otherwise.
        let zoneAxes: Set<Int>
        /// The per-poll one-shot answer key of its input, and the one a Steam
        /// pad's right trackpad uses (see cachedKey(forInput:)).
        let oneShotKey: String
        let oneShotSteamKey: String?
        /// A Virtual Controller output on this row follows the row's stick
        /// or knob, moving its control as far as that is pushed. Only a
        /// plain analog row: with a toggle, auto click, hold, tap count or
        /// macro the row is a press, and holds the control all the way.
        var virtualFollowsAnalog = false
        /// The row's Invert, for a mouse movement row read where only the
        /// row is at hand.
        var invertsAxis = false

        init(bindKey: String, plainKey: String, inputKey: String, modifiers: [InputEvent], modifierSet: Set<String>,
             input: InputEvent, isAppAction: Bool, hasContinuousOutputs: Bool, hasAbsoluteVolume: Bool,
             zoneAxes: Set<Int>, oneShotKey: String, oneShotSteamKey: String?) {
            self.bindKey = bindKey
            self.plainKey = plainKey
            self.inputKey = inputKey
            self.modifiers = modifiers
            self.modifierSet = modifierSet
            self.input = input
            self.isAppAction = isAppAction
            self.hasContinuousOutputs = hasContinuousOutputs
            self.hasAbsoluteVolume = hasAbsoluteVolume
            self.zoneAxes = zoneAxes
            self.oneShotKey = oneShotKey
            self.oneShotSteamKey = oneShotSteamKey
        }
    }

    /// One group's rows in the table, and the rows each pass before the
    /// main loop reads, by position, in order.
    private struct PollGroup {
        var rows: [PollRow] = []
        /// Stick zone rows that do not share the stick.
        var zoneRows: [Int] = []
        /// Rows with held controls.
        var chordRows: [Int] = []
        /// Pause Motion While Held and Motion Only While Held rows.
        var muteRows: [Int] = []
        var enableRows: [Int] = []
        /// The groups those two act on (see motionTargets).
        var motionTargets: [Int] = []
    }
    /// Index for index with `pollJoysticks`, set and cleared with it.
    private var pollTable: [PollGroup] = []

    /// Outputs fireContinuousOutputs acts on; every other type it skips.
    static let continuousOutputTypes: Set<OutputType> = [.mouseMotion, .mouseWheel, .absoluteVolume, .midiCC, .midiPitchBend,
                                                         .gameController]

    // MARK: - Virtual controller

    /// The game controller this app creates while a preset with Game
    /// Controller outputs runs. Made when such a preset starts and removed
    /// when it stops, so a game sees it connect and disconnect with the
    /// preset. nil in a build without the entitlement, or when macOS
    /// refuses the device; the outputs then do nothing and the log says so.
    /// One for each controller, Controller 1 first: groups set to
    /// Controller 2, 3 or 4 give each player, or each way of playing, a pad
    /// of their own.
    private var virtualPads: [VirtualGamepad?] = Array(repeating: nil, count: VirtualGamepad.maxPlayers) {
        // The live view hears of a controller made or closed at once, not
        // at the next flush: a resting poll may not flush for a long time.
        didSet {
            let connected = virtualPads.map { $0 != nil }
            if VirtualPadMonitor.shared.connected != connected { VirtualPadMonitor.shared.connected = connected }
        }
    }
    private var presetUsesVirtualPad = false
    /// The virtual controller each group's rows press, 1 to 4, by group.
    private var groupPlayers: [Int] = []
    /// The Controller numbers the running preset sends to.
    private var virtualPlayersNeeded: Set<Int> = []
    /// A row for each controller, Controller 1 first.
    private static var emptyVirtualRows: [[GameControllerControl: Float]] {
        Array(repeating: [:], count: VirtualGamepad.maxPlayers)
    }
    private static var restingVirtualStates: [VirtualGamepadState] {
        Array(repeating: VirtualGamepadState(), count: VirtualGamepad.maxPlayers)
    }
    /// The rows holding each control down: a button, a key, a macro step.
    /// Each row's name begins with its group, which says which controller.
    private var virtualHeld: [GameControllerControl: Set<String>] = [:]
    /// How far each control is pushed by an analog input this frame, by
    /// controller: index 0 is Controller 1.
    private var virtualAnalog: [[GameControllerControl: Float]] = MappingEngine.emptyVirtualRows
    /// The rows holding a stick or trigger part of the way, with how far.
    private var virtualPartial: [GameControllerControl: [String: Float]] = [:]
    /// A control on one controller, for the edges below.
    private struct VirtualEdgeKey: Hashable {
        let control: GameControllerControl
        let player: Int
    }
    /// Controls whose hold changed since the last flush. A second change
    /// waits for the next flush, so a press and its release inside one
    /// poll are both sent (a short tap, a fast turbo, a double tap, Play
    /// once at the editor's slower poll) instead of neither, or one hold.
    private var virtualChangedSinceFlush: Set<VirtualEdgeKey> = []
    /// The changes waiting, oldest first, applied after each flush until
    /// one moves the control: the row, and nil to let go, 1 to hold all
    /// the way or less to hold part way.
    private var virtualEdgeBacklog: [VirtualEdgeKey: [(owner: String, amount: Float?)]] = [:]
    /// A stick or trigger easing toward where a row's Ramp-up takes it:
    /// from where it was, toward the row's amount while held or toward
    /// rest once let go, at the same pace both ways.
    struct VirtualRamp: Equatable {
        var from: Float
        var to: Float
        var start: CFTimeInterval
        /// How far it moves in a second: the amount over the ramp's time.
        var perSecond: Float

        func value(at now: CFTimeInterval) -> Float {
            let moved = Float(max(0, now - start)) * perSecond
            return to >= from ? min(to, from + moved) : max(to, from - moved)
        }
    }
    /// The rows easing a stick or trigger (Ramp-up), by control and row.
    private var virtualRamps: [GameControllerControl: [String: VirtualRamp]] = [:]
    /// Ramp-up rows still held while a later press turned the stick the
    /// other way: they wait, and take the stick back from where it is once
    /// that press lets go.
    private var virtualRampsWaiting: [GameControllerControl: [String: VirtualRamp]] = [:]
    /// When each held Ramp-up row was pressed, so of the rows that take the
    /// stick back the one pressed last wins, as among held keys.
    private var virtualRampPressedAt: [String: CFTimeInterval] = [:]
    /// When each control was last pressed, by controller, so of two
    /// opposite stick directions the one pressed last wins.
    private var virtualPressedAt: [[GameControllerControl: Double]] = Array(repeating: [:], count: VirtualGamepad.maxPlayers)
    /// When each row pressed each control. A control's time is that of the
    /// latest row still holding it: with two rows on one direction, the one
    /// tapped and let go left its own later time behind, and that direction
    /// kept beating the opposite way pressed in between.
    private var virtualOwnerPressedAt: [GameControllerControl: [String: Double]] = [:]
    /// The state each controller was last given, for the live view.
    private var virtualLastState = MappingEngine.restingVirtualStates
    /// The same before the Game deadzone lift, for a Ramp-up that turns the
    /// stick the other way: it starts from where the rows put the stick.
    private var virtualRowState = MappingEngine.restingVirtualStates
    /// Bumped when a stopped preset leaves its controllers connected, and
    /// when the next one starts, so the late close knows it was taken over.
    private var virtualPadParking = 0
    /// Bumped when a preset starts or its controllers go, so controllers
    /// still waiting their turn to connect are not made for a preset that
    /// is gone.
    private var virtualPadMaking = 0
    /// How long a stopped preset's controllers wait for the next preset.
    static let virtualPadParkSeconds: Double = 2
    /// The preset's Game deadzone as a fraction, 0 for none.
    private var virtualGameDeadzone: Float = 0
    /// Whether a PlayStation virtual controller passes on the real pad's
    /// motion and touchpad.
    private var virtualPassMotion = false
    /// Whether the virtual controllers' triggers are buttons (Switch Pro ZL
    /// and ZR): on or off, with no How far or Ramp-up.
    private var virtualOnOffTriggers = false
    /// The most an output pushes its control. ZL and ZR on a Switch Pro
    /// press all the way and at once, whatever How far or Ramp-up a row
    /// kept from another kind (the editor hides both for them).
    private func virtualAmount(_ output: OutputAction) -> Float {
        onOffTrigger(output.resolvedControllerControl) ? 1 : output.resolvedControllerAmount
    }
    private func virtualRampSeconds(_ output: OutputAction) -> Double {
        onOffTrigger(output.resolvedControllerControl) ? 0 : output.resolvedControllerRamp
    }
    private func onOffTrigger(_ control: GameControllerControl) -> Bool {
        virtualOnOffTriggers && (control == .leftTrigger || control == .rightTrigger)
    }
    /// Whether a preset passes a real pad's motion (and a PlayStation
    /// touchpad) on to a virtual controller it uses.
    static func passesVirtualMotion(_ preset: Preset) -> Bool {
        preset.virtualControllerMotion == true && (preset.virtualControllerKind ?? .xbox).passesMotion
            && preset.joysticks.contains { group in
                group.bindings.contains { row in pressesVirtualController(row) }
            }
    }
    /// Whether the touchpad surface is fed by a pad of Controller 1's
    /// groups, so another player's fingers never reach virtual Controller 1.
    private var touchesReachControllerOne: Bool {
        if groupPlayers.allSatisfy({ $0 == 1 }) { return true }
        guard let source = controllerService.touchpadSourceSlot else { return false }
        return realPads(forPlayer: 1).contains { $0.slot == source }
    }
    /// Slots showing a light bar color a game set through a virtual
    /// controller, with the color, put back when the preset stops.
    private var virtualGameLights: [Int: RGBLightColor] = [:]
    /// The last light color each controller's game set, by Controller
    /// number: a game sends it once, so it is shown again on that player's
    /// pads when something repaints them (a pad joining, a reload, the end
    /// of a pause, a held light row let go).
    private var virtualGameLightByPlayer: [Int: RGBLightColor] = [:]
    /// Slots where a light row painted over a game's color: true for a Set
    /// and keep or rainbow row, which keeps the light until the game picks
    /// another color; false for a row held down, which gives it back.
    private var lightRowOverGame: [Int: Bool] = [:]
    /// Moves on when the controllers close, so a reshow scheduled before
    /// shows nothing after.
    private var gameLightEpoch = 0
    /// Slots a game's color was shown on since the lights were last put
    /// back. Kept through a reload or a pad change, which clear the record
    /// above so a color sent again is not skipped, so a pause or a stop
    /// still puts each slot's own color back.
    private var virtualGameLitSlots: Set<Int> = []
    /// Set when what the virtual controllers show is not known (the freeze
    /// watchdog rested them from its own queue, and a poll may have run
    /// since): the next flush sends every controller's state as it is.
    private var virtualMustResend = false
    /// What a game last set on the real DualSense behind each controller:
    /// trigger effects and player lights, so a repeat is not sent again.
    private var virtualGameSent: [Int: VirtualFeedback] = [:]
    /// The last flush passed a real pad's motion or touches to an open
    /// virtual controller: only then does motion keep the poll at full rate.
    private var virtualMotionPassed = false
    /// Whether a game set a trigger effect on a real DualSense since the
    /// triggers were last put back. Kept through a reload or a pad change,
    /// which clear the record above, so a pause or a stop still lets the
    /// triggers go.
    private var virtualTriggerEffectsSet = false

    /// How far a state has a control pushed, signed: a stick pushed the
    /// other way reads below zero.
    nonisolated static func shownValue(_ control: GameControllerControl, in s: VirtualGamepadState) -> Float {
        switch control {
        case .leftStickRight: return s.leftX
        case .leftStickLeft: return -s.leftX
        case .leftStickUp: return s.leftY
        case .leftStickDown: return -s.leftY
        case .rightStickRight: return s.rightX
        case .rightStickLeft: return -s.rightX
        case .rightStickUp: return s.rightY
        case .rightStickDown: return -s.rightY
        case .leftTrigger: return s.leftTrigger
        case .rightTrigger: return s.rightTrigger
        default: return 0
        }
    }

    /// A macro step's Ramp-up at the row's playback speed, as its waits and
    /// holds are: at 2x, a step that ramps over its hold still reaches its
    /// How far.
    nonisolated static func rampsAtSpeed(_ actions: [OutputAction], speed: Double) -> [OutputAction] {
        let rate = speed.isFinite && speed > 0 ? min(4, max(0.25, speed)) : 1
        guard rate != 1 else { return actions }
        return actions.map { action in
            guard action.type == .gameController, let ms = action.controllerRampMs, ms > 0 else { return action }
            var out = action
            out.controllerRampMs = max(1, Int((Double(min(ms, 5000)) / rate).rounded()))
            return out
        }
    }

    /// A press of a row with Ramp-up on a stick or trigger: it eases from
    /// wherever it is now toward the amount, reaching it from rest in the
    /// ramp's time.
    nonisolated static func ramped(_ current: VirtualRamp?, press: Bool, amount: Float, seconds: Double,
                                   now: CFTimeInterval) -> VirtualRamp {
        let from = current?.value(at: now) ?? 0
        let pace = amount / Float(max(0.001, seconds))
        return VirtualRamp(from: from, to: press ? amount : 0, start: now, perSecond: pace)
    }

    /// Sticks lifted past a game's own deadzone: the smallest push lands
    /// just past it and all the way stays all the way, so a slow walk or
    /// a fine aim reaches a game that ignores the first part of the stick.
    /// Rest stays rest.
    nonisolated static func pastGameDeadzone(_ state: VirtualGamepadState, _ deadzone: Float) -> VirtualGamepadState {
        func lift(_ x: Float, _ y: Float) -> (Float, Float) {
            let length = (x * x + y * y).squareRoot()
            guard length > 0.02, deadzone > 0 else { return length > 0.02 ? (x, y) : (0, 0) }
            let lifted = deadzone + (1 - deadzone) * min(1, length)
            return (x / length * lifted, y / length * lifted)
        }
        var s = state
        (s.leftX, s.leftY) = lift(s.leftX, s.leftY)
        (s.rightX, s.rightY) = lift(s.rightX, s.rightY)
        return s
    }

    /// The virtual controller a press goes to, from the group at the start
    /// of its owner's name ("group:row", with any suffix): 1 to 4.
    private func virtualPlayer(ofOwner owner: String) -> Int {
        // The editor's Play once names no group: it presses the controller
        // of the group whose row it plays.
        // Each chain keeps the controller it started on: an easing it left
        // finishes there after the next Play once starts on another.
        if owner.hasPrefix(Self.editorPlayKey) {
            let rest = owner.dropFirst(Self.editorPlayKey.count + "#macro#".count)
            if let token = rest.split(separator: "#", maxSplits: 1).first.flatMap({ Int($0) }),
               let player = editorChainPlayers[token] { return player }
            return editorPlayPlayer
        }
        guard let group = owner.split(separator: ":", maxSplits: 1).first.flatMap({ Int($0) }) else { return 1 }
        return virtualPlayer(ofGroup: group)
    }

    private func virtualPlayer(ofGroup group: Int) -> Int {
        groupPlayers.indices.contains(group) ? groupPlayers[group] : 1
    }

    /// Pushes a control this far on a controller for this frame.
    private func pushVirtual(_ control: GameControllerControl, _ value: Float, player: Int) {
        let p = max(1, min(VirtualGamepad.maxPlayers, player)) - 1
        virtualAnalog[p][control] = max(virtualAnalog[p][control] ?? 0, value)
    }

    /// What each controller was last asked to show, so a frame with nothing
    /// new costs no hop to its queue.
    private var virtualShown = MappingEngine.restingVirtualStates
    /// Mouse movement driving a stick, by row and control: where the
    /// stick is now (signed, toward the control when positive), the counts
    /// of the last few polls (signed the same way), this poll's counts,
    /// the most the row pushes, and the controller. Movement arrives in
    /// bursts, at a rate that differs from one mouse or trackpad to the
    /// next, so the stick goes by the average over those polls and eases
    /// there and back.
    private var virtualMouse: [String: (control: GameControllerControl, value: Float, recent: [Float], pending: Float, cap: Float, stamp: Int, player: Int)] = [:]
    #if DEBUG
    /// Tests only: takes each state Controller 1 would show.
    var debugVirtualSink: ((VirtualGamepadState) -> Void)?
    private var debugLastVirtual = VirtualGamepadState()
    /// Tests only: the state each controller last showed.
    private(set) var debugVirtualStates = MappingEngine.restingVirtualStates
    /// Tests only: the state Controller 1 last showed.
    var debugVirtualState: VirtualGamepadState { debugVirtualStates[0] }
    /// Tests only: each real virtual controller the engine tried to make, in turn, with how
    /// many of this app's controllers GameController listed just before.
    var debugVirtualPadsMade: [(player: Int, listedBefore: Int)] = []
    #endif

    private func clearVirtualTables() {
        virtualHeld.removeAll()
        virtualAnalog = Self.emptyVirtualRows
        virtualPartial.removeAll()
        virtualChangedSinceFlush.removeAll()
        virtualEdgeBacklog.removeAll()
        virtualRamps.removeAll()
        virtualPressedAt = Array(repeating: [:], count: VirtualGamepad.maxPlayers)
        virtualOwnerPressedAt.removeAll()
        virtualLastState = Self.restingVirtualStates
        virtualRowState = Self.restingVirtualStates
        virtualRampsWaiting.removeAll()
        virtualRampPressedAt.removeAll()
        virtualMouse.removeAll()
    }

    /// A row holds a control all the way or part way, or lets it go (nil).
    /// A control already moved in this poll waits its turn.
    private func setVirtualHold(_ control: GameControllerControl, owner: String, amount: Float?) {
        let key = VirtualEdgeKey(control: control, player: virtualPlayer(ofOwner: owner))
        if virtualChangedSinceFlush.contains(key) || virtualEdgeBacklog[key] != nil {
            var waiting = virtualEdgeBacklog[key] ?? []
            waiting.append((owner, amount))
            // Faster than the flushes can show (a turbo quicker than the
            // poll): the oldest two go at once, a press and its release
            // in turn, so nothing is lost and the list stays short.
            while waiting.count > 4 {
                applyVirtualHold(control, owner: waiting[0].owner, amount: waiting[0].amount)
                applyVirtualHold(control, owner: waiting[1].owner, amount: waiting[1].amount)
                waiting.removeFirst(2)
            }
            virtualEdgeBacklog[key] = waiting
        } else if applyVirtualHold(control, owner: owner, amount: amount) {
            virtualChangedSinceFlush.insert(key)
        }
        wakeForVirtualChange()
    }

    /// How far the rows of one controller hold a control: 1 for all the
    /// way, the furthest part way hold, or 0.
    private func virtualHoldLevel(_ control: GameControllerControl, player: Int) -> Float {
        if virtualHeld[control]?.contains(where: { virtualPlayer(ofOwner: $0) == player }) == true { return 1 }
        var level: Float = 0
        for (owner, amount) in virtualPartial[control] ?? [:] where virtualPlayer(ofOwner: owner) == player {
            level = max(level, amount)
        }
        return level
    }

    /// Applies one row's hold. True when the control moved on its
    /// controller.
    @discardableResult
    private func applyVirtualHold(_ control: GameControllerControl, owner: String, amount: Float?) -> Bool {
        let player = virtualPlayer(ofOwner: owner)
        let before = virtualHoldLevel(control, player: player)
        if virtualHeld[control]?.remove(owner) != nil, virtualHeld[control]?.isEmpty == true {
            virtualHeld[control] = nil
        }
        if virtualPartial[control]?.removeValue(forKey: owner) != nil, virtualPartial[control]?.isEmpty == true {
            virtualPartial[control] = nil
        }
        if let amount {
            if amount < 1 {
                virtualPartial[control, default: [:]][owner] = amount
            } else {
                virtualHeld[control, default: []].insert(owner)
            }
        }
        return virtualHoldLevel(control, player: player) != before
    }

    /// After a flush: each waiting control takes its next change, for the
    /// next flush to send.
    private func advanceVirtualEdges() {
        virtualChangedSinceFlush.removeAll(keepingCapacity: true)
        guard !virtualEdgeBacklog.isEmpty else { return }
        for (key, pending) in virtualEdgeBacklog {
            var waiting = pending
            while !waiting.isEmpty {
                let next = waiting.removeFirst()
                if applyVirtualHold(key.control, owner: next.owner, amount: next.amount) {
                    virtualChangedSinceFlush.insert(key)
                    break
                }
            }
            virtualEdgeBacklog[key] = waiting.isEmpty ? nil : waiting
        }
    }

    /// Whether a row of this player still holds `control` with Ramp-up.
    private func rampHeld(_ control: GameControllerControl, player: Int, except owner: String? = nil) -> Bool {
        virtualRamps[control]?.contains { $0.key != owner && $0.value.to != 0 && virtualPlayer(ofOwner: $0.key) == player } == true
    }

    /// Whether held Ramp-up rows of this player wait on either side of
    /// `control`'s stick axis.
    private func rampsWait(around control: GameControllerControl, player: Int) -> Bool {
        let sides = control.opposite == control ? [control] : [control, control.opposite]
        return sides.contains { side in
            virtualRampsWaiting[side]?.contains { virtualPlayer(ofOwner: $0.key) == player } == true
        }
    }

    /// The last held Ramp-up row on `control` let go: every row of this
    /// player that waited while another pushed the stick takes it back, the
    /// same way from where the stick is and the other way through the
    /// middle, and of those the one pressed last wins.
    private func restoreWaitingRamps(around control: GameControllerControl, player: Int, current: Float,
                                     now: CFTimeInterval) {
        guard !rampHeld(control, player: player) else { return }
        let sides: [(GameControllerControl, Float)] = control.opposite == control
            ? [(control, Float(1))] : [(control, Float(1)), (control.opposite, Float(-1))]
        for (side, sign) in sides {
            guard let waiting = virtualRampsWaiting[side] else { continue }
            var latest: CFTimeInterval?
            for (owner, held) in waiting where virtualPlayer(ofOwner: owner) == player {
                virtualRampsWaiting[side]?[owner] = nil
                virtualRamps[side, default: [:]][owner] = VirtualRamp(from: sign * current, to: held.to, start: now,
                                                                      perSecond: held.perSecond)
                latest = max(latest ?? 0, virtualRampPressedAt[owner] ?? 0)
            }
            if virtualRampsWaiting[side]?.isEmpty == true { virtualRampsWaiting[side] = nil }
            if let latest { virtualPressedAt[player - 1][side] = latest }
        }
    }

    /// Lets go of every virtual control these rows hold, as their release
    /// would: a hold is let go, a Ramp-up eases back to rest and a stick
    /// the mouse drives stops. For rows whose release can no longer come.
    private func releaseVirtualOwners(where matches: (String) -> Bool) {
        for (key, waiting) in virtualEdgeBacklog {
            let kept = waiting.filter { !matches($0.owner) }
            virtualEdgeBacklog[key] = kept.isEmpty ? nil : kept
        }
        for control in Array(virtualHeld.keys) {
            virtualHeld[control] = virtualHeld[control]?.filter { !matches($0) }
            if virtualHeld[control]?.isEmpty == true { virtualHeld[control] = nil }
        }
        for control in Array(virtualPartial.keys) {
            virtualPartial[control] = virtualPartial[control]?.filter { !matches($0.key) }
            if virtualPartial[control]?.isEmpty == true { virtualPartial[control] = nil }
        }
        for control in Array(virtualOwnerPressedAt.keys) {
            virtualOwnerPressedAt[control] = virtualOwnerPressedAt[control]?.filter { !matches($0.key) }
            if virtualOwnerPressedAt[control]?.isEmpty == true { virtualOwnerPressedAt[control] = nil }
        }
        let now = CACurrentMediaTime()
        for control in Array(virtualRampsWaiting.keys) {
            virtualRampsWaiting[control] = virtualRampsWaiting[control]?.filter { !matches($0.key) }
            if virtualRampsWaiting[control]?.isEmpty == true { virtualRampsWaiting[control] = nil }
        }
        var handBack: [(control: GameControllerControl, player: Int, current: Float)] = []
        for control in Array(virtualRamps.keys) {
            guard var owners = virtualRamps[control] else { continue }
            for (owner, ramp) in owners where matches(owner) && ramp.to != 0 {
                let player = virtualPlayer(ofOwner: owner)
                let current = ramp.value(at: now)
                virtualRampPressedAt[owner] = nil
                if rampsWait(around: control, player: player) {
                    owners[owner] = nil
                    handBack.append((control, player, current))
                } else {
                    owners[owner] = VirtualRamp(from: current, to: 0, start: now, perSecond: ramp.perSecond)
                }
            }
            virtualRamps[control] = owners.isEmpty ? nil : owners
        }
        for h in handBack { restoreWaitingRamps(around: h.control, player: h.player, current: h.current, now: now) }
        virtualMouse = virtualMouse.filter { !matches($0.key) }
        wakeForVirtualChange()
    }

    /// A virtual control changed outside the poll while it rests: it runs
    /// at full rate again, or the change never reached the controller (a
    /// resting keyboard preset has no poll at all).
    private func wakeForVirtualChange() {
        guard idlePolling else { return }
        // Not from inside the poll: noteInputActivity polls at once.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.noteInputActivity() }
        }
    }

    private func startVirtualPad(for preset: Preset, isReload: Bool = false) {
        // A controller a stopped preset left connected is this one's now.
        virtualPadParking &+= 1
        let playersBefore = groupPlayers
        // A group with no Virtual Controller output is Controller 1's: the
        // editor hides the Controller choice then, and a number left saved
        // from earlier rows must not keep its pad from Controller 1's
        // feedback, motion and touchpad.
        let sendsToPad = preset.joysticks.map { group in
            group.bindings.contains { row in Self.pressesVirtualController(row) }
        }
        groupPlayers = preset.joysticks.indices.map { sendsToPad[$0] ? (preset.joysticks[$0].virtualPlayer ?? 1) : 1 }
        let players = Set(preset.joysticks.indices.filter { sendsToPad[$0] }.map { groupPlayers[$0] })
        virtualPlayersNeeded = players
        presetUsesVirtualPad = !players.isEmpty
        virtualGameDeadzone = Float(max(0, min(40, preset.virtualControllerDeadzone ?? 0))) / 100
        // Only with a Virtual Controller to pass it to: the choice stays
        // saved when the preset's controller rows are changed to keys.
        virtualPassMotion = presetUsesVirtualPad && preset.virtualControllerMotion == true
            && (preset.virtualControllerKind ?? .xbox).passesMotion
        virtualOnOffTriggers = preset.virtualControllerKind == .switchPro
        clearVirtualTables()
        guard presetUsesVirtualPad else { stopVirtualPad(); return }
        #if DEBUG
        if debugVirtualSink != nil { debugLastVirtual = VirtualGamepadState(); return }
        #endif
        let kind = preset.virtualControllerKind ?? .xbox
        var toMake: [Int] = []
        var closedOne = false
        for player in 1...VirtualGamepad.maxPlayers {
            // One the preset no longer uses, or of the other kind, goes;
            // the right one stays connected through a switch or an edit.
            if let existing = virtualPads[player - 1], !players.contains(player) || existing.kind != kind {
                existing.close()
                virtualPads[player - 1] = nil
                virtualShown[player - 1] = VirtualGamepadState()
                virtualGameLightByPlayer[player] = nil
                closedOne = true
            }
            if virtualPads[player - 1] == nil, players.contains(player) { toMake.append(player) }
        }
        // What a game set through a controller that just went (a kind
        // changed in the editor, a Controller number removed) is put back:
        // the game can no longer undo it.
        // A group moved to another Controller number in the editor takes
        // its real pad with it: what the game set for the old number is
        // put back, or that pad keeps it.
        let moved = isReload && zip(playersBefore, groupPlayers).contains { $0 != $1 }
        if closedOne || moved { endGameFeedback() }
        // A reload paints the preset's own light again; the game's color,
        // sent once, goes back on its controller's pads.
        if isReload { reshowGameLightsLater(after: 0.3) }
        makeVirtualPads(toMake, kind: kind)
    }

    /// Makes the controllers the running preset needs that macOS refused
    /// at start, once Accessibility is turned on: nothing else tries again
    /// until the preset is started anew.
    private func makeMissingVirtualPads() {
        guard isRunning, presetUsesVirtualPad, let preset = activePreset else { return }
        #if DEBUG
        if debugVirtualSink != nil { return }
        #endif
        let missing = virtualPlayersNeeded.sorted().filter { virtualPads[$0 - 1] == nil }
        guard !missing.isEmpty else { return }
        makeVirtualPads(missing, kind: preset.virtualControllerKind ?? .xbox)
    }

    /// Connects the controllers a preset needs, the lowest number first and
    /// each once macOS lists exactly the ones made before it, at most half
    /// a second each. Made all at once, SDL numbered them in whatever order
    /// macOS finished connecting them, so Controller 3 could be a game's
    /// player 1 (measured: out of order in 2 of 4 runs, in order in 6 of 6
    /// made this way). Controllers closed a moment ago (another kind, a
    /// park running out) stay listed until macOS drops them; counted as
    /// made, they let the next ones connect at once.
    private func makeVirtualPads(_ players: [Int], kind: VirtualGamepadKind) {
        virtualPadMaking &+= 1
        guard !players.isEmpty else { return }
        var waiting = players[...]
        if virtualPadsListed {
            let first = waiting.removeFirst()
            #if DEBUG
            debugVirtualPadsMade.append((first, VirtualGamepad.listedOwnCount()))
            #endif
            virtualShown[first - 1] = VirtualGamepadState()
            virtualPads[first - 1] = makeVirtualPad(player: first, kind: kind)
        }
        guard !waiting.isEmpty else { return }
        let ticket = virtualPadMaking
        Task { @MainActor [weak self] in
            for player in waiting {
                for _ in 0..<25 {
                    guard let self, self.virtualPadMaking == ticket else { return }
                    if self.virtualPadsListed { break }
                    try? await Task.sleep(for: .milliseconds(20))
                }
                guard let self, self.virtualPadMaking == ticket, self.presetUsesVirtualPad,
                      self.virtualPads[player - 1] == nil else { return }
                #if DEBUG
                self.debugVirtualPadsMade.append((player, VirtualGamepad.listedOwnCount()))
                #endif
                self.virtualShown[player - 1] = VirtualGamepadState()
                self.virtualPads[player - 1] = self.makeVirtualPad(player: player, kind: kind)
            }
        }
    }

    /// Whether macOS lists the virtual controllers that are open, and no
    /// others.
    private var virtualPadsListed: Bool {
        VirtualGamepad.listedOwnCount() == virtualPads.compactMap({ $0 }).count
    }

    private func makeVirtualPad(player: Int, kind: VirtualGamepadKind) -> VirtualGamepad? {
        guard let pad = VirtualGamepad(index: player, kind: kind) else {
            if !AXIsProcessTrusted() {
                // macOS makes a virtual device only for an app it trusts
                // with Accessibility; the general reason below would leave
                // the user guessing.
                activity(AccessibilityPermissionService.usesProtectionOverride
                         ? String(localized: "The virtual controller could not be created: macOS makes one only for an app allowed in System Settings, Privacy & Security, \(AccessibilityPermissionService.paneTitle)")
                         : String(localized: "The virtual controller could not be created: macOS makes one only for an app that is on in System Settings, Privacy & Security, Accessibility"))
            } else {
                activity(String(localized: "The virtual controller could not be created, so this preset's Virtual Controller outputs do nothing"))
            }
            return nil
        }
        let padID = ObjectIdentifier(pad)
        pad.onFeedback = { feedback in
            Task { @MainActor in MappingEngine.current?.virtualFeedback(feedback, player: player, from: padID) }
        }
        switch (kind.isPlayStation, player) {
        case (false, 1): activity(String(localized: "Virtual controller connected"))
        case (true, 1): activity(String(localized: "Virtual PlayStation controller connected"))
        case (false, _): activity(String(localized: "Virtual controller \(player) connected"))
        case (true, _): activity(String(localized: "Virtual PlayStation controller \(player) connected"))
        }
        return pad
    }

    /// A preset that stops leaves its controllers connected, at rest, for
    /// a moment: the next preset that also uses one takes it over, so a
    /// game does not see its controller leave and come back on a preset
    /// switch and drop its player. With no such preset they disconnect.
    private func parkVirtualPad() {
        guard virtualPads.contains(where: { $0 != nil }) else { stopVirtualPad(); return }
        clearVirtualTables()
        endGameFeedback()
        // The game's color ends with the preset, as the Help says; a preset
        // that takes the controllers over starts without it.
        virtualGameLightByPlayer.removeAll()
        gameLightEpoch &+= 1
        virtualFeedbackBlocked = false
        virtualShown = Self.restingVirtualStates
        for pad in virtualPads { pad?.send(VirtualGamepadState()) }
        virtualPadParking &+= 1
        let ticket = virtualPadParking
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.virtualPadParkSeconds))
            guard let self, self.virtualPadParking == ticket else { return }
            self.stopVirtualPad()
        }
    }

    private func stopVirtualPad() {
        virtualPadMaking &+= 1
        clearVirtualTables()
        endGameFeedback()
        virtualGameLightByPlayer.removeAll()
        gameLightEpoch &+= 1
        virtualFeedbackBlocked = false
        VirtualPadMonitor.shared.states = Self.restingVirtualStates
        VirtualPadMonitor.shared.connected = Array(repeating: false, count: VirtualGamepad.maxPlayers)
        for pad in virtualPads { pad?.close() }
        virtualPads = Array(repeating: nil, count: VirtualGamepad.maxPlayers)
        virtualShown = Self.restingVirtualStates
    }

    /// The real controllers behind a virtual one, for what a game sends
    /// back: those of the groups that press it. A preset played from the
    /// keyboard has no pad of its own, so Controller 1 uses the first.
    private func realPads(forPlayer player: Int) -> [(slot: Int, pad: GCController)] {
        let pads = controllerService.connectedControllers
        var slots: [Int] = []
        // A group that reads a controller this list does not hold (a raw
        // HID pad, a Steam Controller, a wheel, or one not connected yet):
        // its player's feedback has no pad here, and none is borrowed.
        var readsOther = false
        for (group, p) in groupPlayers.enumerated() where p == player {
            // A keyboard or mouse group, and an empty group, read no pad.
            if let preset = activePreset, preset.joysticks.indices.contains(group),
               preset.joysticks[group].macInputName != nil || preset.joysticks[group].bindings.isEmpty { continue }
            let slot = slotForGroup[group] ?? group
            if slot < pads.count { if !slots.contains(slot) { slots.append(slot) } } else { readsOther = true }
        }
        if slots.isEmpty, player == 1, !readsOther {
            // Never a pad another controller's group reads: Controller 2's
            // player felt Controller 1's rumble and saw its lights.
            var taken = Set<Int>()
            for (group, p) in groupPlayers.enumerated() where p != player {
                if let preset = activePreset, preset.joysticks.indices.contains(group),
                   preset.joysticks[group].macInputName != nil { continue }
                taken.insert(slotForGroup[group] ?? group)
            }
            if let free = pads.indices.first(where: { !taken.contains($0) && !controllerService.isIgnored(slot: $0) }) { slots = [free] }
        }
        return slots.map { ($0, pads[$0]) }
    }

    /// What a game sent a virtual controller, played or shown on the real
    /// pad behind it: rumble, the Xbox triggers' motors, the light bar,
    /// and a DualSense's player lights and trigger effects.
    private func virtualFeedback(_ feedback: VirtualFeedback, player: Int, from padID: ObjectIdentifier) {
        guard isRunning else { return }
        // Only from a controller still open for this preset: a report from
        // one closed by a switch or an edit arrives after the next preset
        // started, which may have no Virtual Controller at all.
        guard presetUsesVirtualPad, virtualPads.indices.contains(player - 1),
              virtualPads[player - 1].map(ObjectIdentifier.init) == padID else { return }
        // The game's latest color is kept even when it cannot be shown now
        // (paused, held back, no pad yet): it is shown once it can be.
        let previousColor = virtualGameLightByPlayer[player]
        if let color = feedback.light {
            virtualGameLightByPlayer[player] = color
            // A new color wins over a light row's even when it cannot be
            // shown yet: it shows once outputs come back.
            if previousColor != color { for p in realPads(forPlayer: player) { lightRowOverGame[p.slot] = nil } }
        }
        // Paused, locked or held back for another app: the controllers
        // rest, and nothing a game sends reaches the real pads either.
        guard !outputsBlocked else { return }
        // A stop counts even with no pad behind (one reconnecting): the
        // rumble held from before would come back with it.
        if feedback.strong != nil || feedback.weak != nil { holdGameRumble(feedback, player: player) }
        let pads = realPads(forPlayer: player)
        guard !pads.isEmpty else { return }
        if let color = feedback.light {
            // A new color wins over a light row's; the same color again is
            // shown only where no light row holds the light and something
            // else painted over it (a refresh, the system), so a held row
            // keeps its color for the whole hold.
            let changed = previousColor != color
            for p in pads {
                if changed { lightRowOverGame[p.slot] = nil }
                let rowHolds = lightRowOverGame[p.slot] != nil || heldLights.contains { $0.slots.contains(p.slot) }
                guard changed || (!rowHolds && !controllerService.showsLight(color, slot: p.slot)) else { continue }
                showGameLight(color, slot: p.slot)
            }
        }
        // The light bar left to macOS (Settings or the preset) keeps macOS's
        // player number too, as it keeps the bar's color; trigger effects
        // still pass. Dropped here, before being recorded as sent, so the
        // game's next write goes through once the setting is off.
        let wantLights = controllerService.leaveLightBar ? nil : feedback.playerLights
        if feedback.leftEffect != nil || feedback.rightEffect != nil || wantLights != nil {
            // Only to the PlayStation pads behind this controller. With
            // none, the writer would have set every DualSense on the Mac.
            let targets = pads.compactMap { SonyPadIdentity.of(controller: $0.pad) }
            guard !targets.isEmpty else { return }
            var sent = virtualGameSent[player] ?? VirtualFeedback()
            let left = feedback.leftEffect.flatMap { $0 == sent.leftEffect ? nil : $0 }
            let right = feedback.rightEffect.flatMap { $0 == sent.rightEffect ? nil : $0 }
            let lights = wantLights.flatMap { $0 == sent.playerLights ? nil : $0 }
            guard left != nil || right != nil || lights != nil else { return }
            if let left { sent.leftEffect = left }
            if let right { sent.rightEffect = right }
            if left != nil || right != nil { virtualTriggerEffectsSet = true }
            if let lights { sent.playerLights = lights }
            virtualGameSent[player] = sent
            InProcessLightWriter.shared.setGameFeedback(left: left, right: right, playerLights: lights, targets: targets)
        }
    }

    /// A game's rumble on one controller: the motors, the Xbox triggers'
    /// motors, and until when it plays.
    private struct GameRumble {
        var level: Float
        var left: Float
        var right: Float
        var until: CFTimeInterval
    }
    private var gameRumble: [Int: GameRumble] = [:]
    /// Whether the last flush was held back, for the edge that puts back
    /// what games set.
    private var virtualFeedbackBlocked = false
    private var gameRumbleTimer: Timer?
    /// The longest a game's rumble plays with no word from the game. SDL
    /// says it again every 2 seconds and Chrome sets 5.1 at most; a real
    /// PlayStation pad holds it until told otherwise.
    static let gameRumbleHoldSeconds: Double = 5
    /// How often a held rumble is played again, each play lasting as long.
    static let gameRumbleTickMs = 100

    /// Holds what a game asks of the motors on the real pads behind this
    /// controller until it asks again, stops, or its time runs out. Played
    /// once per report, a rumble a game sends once and holds (SDL, Chrome)
    /// was a single short buzz.
    private func holdGameRumble(_ feedback: VirtualFeedback, player: Int) {
        let level = max(feedback.strong ?? 0, feedback.weak ?? 0)
        let left = feedback.leftTriggerRumble ?? 0, right = feedback.rightTriggerRumble ?? 0
        guard level > 0 || left > 0 || right > 0 else {
            // A stop: the motors go quiet now, not when the last play ends.
            if gameRumble.removeValue(forKey: player) != nil {
                for p in realPads(forPlayer: player) {
                    FeedbackService.shared.vibrate(controller: p.pad, intensity: 0, durationMs: 40, replacing: true)
                }
            }
            return
        }
        let seconds = min(feedback.rumbleSeconds ?? Self.gameRumbleHoldSeconds, Self.gameRumbleHoldSeconds)
        let previous = gameRumble[player]
        gameRumble[player] = GameRumble(level: level, left: left, right: right, until: CACurrentMediaTime() + max(0, seconds))
        // The same levels again only move the end: the timer plays them
        // within a tick, and a play on every report (a PlayStation game
        // sends one for each light or trigger change too) stacked haptic
        // players on pads without the Sony writer.
        if let previous, previous.level == level, previous.left == left, previous.right == right, gameRumbleTimer != nil { return }
        playGameRumble()
        guard gameRumbleTimer == nil else { return }
        let timer = Timer(timeInterval: Double(Self.gameRumbleTickMs) / 1000, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.playGameRumble() }
        }
        RunLoop.main.add(timer, forMode: .common)
        gameRumbleTimer = timer
    }

    /// One play of every held rumble; the timer stops once none is left.
    private func playGameRumble() {
        let now = CACurrentMediaTime()
        gameRumble = gameRumble.filter { $0.value.until > now }
        guard isRunning, !outputsBlocked, !gameRumble.isEmpty else {
            gameRumble.removeAll()
            gameRumbleTimer?.invalidate()
            gameRumbleTimer = nil
            return
        }
        for (player, rumble) in gameRumble {
            for p in realPads(forPlayer: player) {
                if rumble.level > 0 {
                    FeedbackService.shared.vibrate(controller: p.pad, intensity: rumble.level, durationMs: Self.gameRumbleTickMs,
                                                   replacing: true)
                }
                if max(rumble.left, rumble.right) > 0 {
                    FeedbackService.shared.vibrateTriggers(controller: p.pad, left: rumble.left, right: rumble.right,
                                                           durationMs: Self.gameRumbleTickMs)
                }
            }
        }
    }

    private func showGameLight(_ color: RGBLightColor, slot: Int) {
        virtualGameLights[slot] = color
        virtualGameLitSlots.insert(slot)
        controllerService.showOutputLight(slot: slot, color: color)
    }

    /// Shows each controller's game color again on its pads, where no light
    /// row holds the light: after a pad joined (once the refresh's own
    /// repaints are done), a reload, or the end of a pause.
    private func reshowGameLights() {
        guard isRunning, presetUsesVirtualPad, !outputsBlocked, !virtualGameLightByPlayer.isEmpty else { return }
        var lit: Set<Int> = []
        for (player, color) in virtualGameLightByPlayer {
            for p in realPads(forPlayer: player)
            where lightRowOverGame[p.slot] == nil && !heldLights.contains(where: { $0.slots.contains(p.slot) }) {
                showGameLight(color, slot: p.slot)
                lit.insert(p.slot)
            }
        }
        // A pad still showing a game's color that its controller no longer
        // has (it moved to another player's slot) gets its own light back:
        // a rainbow paused under the color resumes.
        for slot in virtualGameLitSlots.subtracting(lit)
        where lightRowOverGame[slot] == nil && !heldLights.contains(where: { $0.slots.contains(slot) })
            && !virtualGameLightByPlayer.contains(where: { realPads(forPlayer: $0.key).contains { $0.slot == slot } }) {
            controllerService.restoreOutputLight(slot: slot)
            virtualGameLitSlots.remove(slot)
        }
    }

    /// The light bar was left to macOS, or given back (Settings, a reset or
    /// restore, the preset's own choice): the game's player lights go out on
    /// its next write even when it repeats the last value (it was dropped,
    /// not shown), and given back, the game's light bar color shows again.
    func leaveLightBarChanged() {
        for player in virtualGameSent.keys { virtualGameSent[player]?.playerLights = nil }
        if !controllerService.leaveLightBar { reshowGameLights() }
    }

    /// By its own count, not the engine's generation: a reload bumps that
    /// right after scheduling this, and the reshow is for exactly a reload.
    private func reshowGameLightsLater(after seconds: Double) {
        guard !virtualGameLightByPlayer.isEmpty else { return }
        let epoch = gameLightEpoch
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self, self.gameLightEpoch == epoch else { return }
            self.reshowGameLights()
        }
    }

    /// The game's color for a slot: its record, or else the color of the
    /// controller whose real pads include the slot. Only while it can be
    /// shown (a release during a pause or a stop must not paint it).
    private func gameColor(forSlot slot: Int) -> RGBLightColor? {
        guard isRunning, presetUsesVirtualPad, !outputsBlocked else { return nil }
        if let color = virtualGameLights[slot] { return color }
        for (player, color) in virtualGameLightByPlayer where realPads(forPlayer: player).contains(where: { $0.slot == slot }) {
            return color
        }
        return nil
    }

    /// Puts back what games set through the virtual controllers: the
    /// light bar's own color, and the triggers to the preset's own feel.
    /// `keepRowMarks` (a pause or a hold-back): a kept or rainbow light row
    /// still holds its slot when outputs come back.
    private func endGameFeedback(keepRowMarks: Bool = false) {
        gameRumble.removeAll()
        gameRumbleTimer?.invalidate()
        gameRumbleTimer = nil
        for slot in virtualGameLitSlots.union(virtualGameLights.keys) { controllerService.restoreOutputLight(slot: slot) }
        virtualGameLights.removeAll()
        virtualGameLitSlots.removeAll()
        lightRowOverGame = keepRowMarks ? lightRowOverGame.filter { $0.value } : [:]
        if virtualTriggerEffectsSet || virtualGameSent.values.contains(where: { $0.leftEffect != nil || $0.rightEffect != nil }) {
            virtualTriggerEffectsSet = false
            // The preset's own Trigger feel, or none: a pause must not leave
            // the triggers loose when the preset set a feel.
            let feel = controllerService.presetTriggerFeel
            InProcessLightWriter.shared.setTriggerResistance(left: feel.left, right: feel.right)
        }
        virtualGameSent.removeAll()
    }

    /// Shows this frame's controls on the virtual controllers. Held back
    /// while outputs are paused: the controllers rest.
    private func flushVirtualPad(blocked: Bool) {
        // Paused, locked or held back for another app: what a game set on
        // the real pads (a stiff trigger, its light bar color, a rumble) is
        // put back too, as it is when the preset stops.
        if blocked != virtualFeedbackBlocked {
            virtualFeedbackBlocked = blocked
            if blocked { endGameFeedback(keepRowMarks: true) } else { reshowGameLights() }
        }
        if blocked {
            // Paused or held back: the controllers rest, and a control let
            // go meanwhile is not still held when outputs come back (its
            // release never reaches fireOutputs). The editor's Play once is
            // let through, as it is for keys.
            for control in Array(virtualHeld.keys) {
                virtualHeld[control] = virtualHeld[control]?.filter { editorPlayPasses($0) }
                if virtualHeld[control]?.isEmpty == true { virtualHeld[control] = nil }
            }
            for control in Array(virtualPartial.keys) {
                virtualPartial[control] = virtualPartial[control]?.filter { editorPlayPasses($0.key) }
                if virtualPartial[control]?.isEmpty == true { virtualPartial[control] = nil }
            }
            for control in Array(virtualRamps.keys) {
                virtualRamps[control] = virtualRamps[control]?.filter { editorPlayPasses($0.key) }
                if virtualRamps[control]?.isEmpty == true { virtualRamps[control] = nil }
            }
            for control in Array(virtualRampsWaiting.keys) {
                virtualRampsWaiting[control] = virtualRampsWaiting[control]?.filter { editorPlayPasses($0.key) }
                if virtualRampsWaiting[control]?.isEmpty == true { virtualRampsWaiting[control] = nil }
            }
            for (key, waiting) in virtualEdgeBacklog {
                let kept = waiting.filter { editorPlayPasses($0.owner) }
                virtualEdgeBacklog[key] = kept.isEmpty ? nil : kept
            }
            for control in Array(virtualOwnerPressedAt.keys) {
                virtualOwnerPressedAt[control] = virtualOwnerPressedAt[control]?.filter { editorPlayPasses($0.key) }
                if virtualOwnerPressedAt[control]?.isEmpty == true { virtualOwnerPressedAt[control] = nil }
            }
            virtualAnalog = Self.emptyVirtualRows
            virtualMouse.removeAll(keepingCapacity: true)
        }
        // A stick the mouse drives eases toward this poll's movement, and
        // back to rest once the mouse is still.
        if !virtualMouse.isEmpty {
            // By the clock, not the poll: the same mouse speed is the same
            // push at 60 polls a second as at 120.
            let hz = installedPollHz > 0 ? installedPollHz : 120
            let polls = Self.mouseStickPolls(at: hz)
            let ease = Self.mouseStickEase(at: hz)
            for key in Array(virtualMouse.keys) {
                guard var entry = virtualMouse[key] else { continue }
                entry.recent.append(entry.pending)
                if entry.recent.count > polls { entry.recent.removeFirst(entry.recent.count - polls) }
                entry.pending = 0
                let average = entry.recent.reduce(0, +) / Float(polls) * Float(hz) / 120
                let target = Self.mouseStickTarget(average) * entry.cap
                entry.value += (target - entry.value) * ease
                if target == 0, abs(entry.value) < 0.03 { virtualMouse[key] = nil; continue }
                virtualMouse[key] = entry
                let control = entry.value < 0 ? entry.control.opposite : entry.control
                pushVirtual(control, min(1, abs(entry.value)), player: entry.player)
            }
        }
        for (control, owners) in virtualPartial {
            for (owner, amount) in owners { pushVirtual(control, amount, player: virtualPlayer(ofOwner: owner)) }
        }
        // Who holds each control, and when each control still pressed was
        // pressed, by controller: the same rule decides which way wins and
        // whether a Ramp-up's turnover is newer than the other side's press.
        var holdersByPlayer = Array(repeating: [GameControllerControl: Set<String>](), count: VirtualGamepad.maxPlayers)
        var latestByPlayer = Array(repeating: [GameControllerControl: Double](), count: VirtualGamepad.maxPlayers)
        for player in 1...VirtualGamepad.maxPlayers {
            let p = player - 1
            var holders: [GameControllerControl: Set<String>] = [:]
            for (control, owners) in virtualHeld {
                // Every row on Controller 1: all of them press it, except
                // the editor's Play once of a row set to another controller.
                let theirs = player == 1 && groupPlayers.allSatisfy({ $0 == 1 })
                    ? owners.filter { !$0.hasPrefix(Self.editorPlayKey) || virtualPlayer(ofOwner: $0) == 1 }
                    : owners.filter { virtualPlayer(ofOwner: $0) == player }
                if !theirs.isEmpty { holders[control] = theirs }
            }
            holdersByPlayer[p] = holders
            // Only a control still pressed counts: a Ramp-up easing back
            // after its release, or a key let go, must not beat a stick
            // pushed the other way.
            guard !virtualPressedAt[p].isEmpty else { continue }
            latestByPlayer[p] = virtualPressedAt[p].filter { control, _ in
                holders[control] != nil
                    || virtualPartial[control]?.keys.contains(where: { virtualPlayer(ofOwner: $0) == player }) == true
                    || virtualRamps[control]?.contains(where: { $0.value.to != 0 && virtualPlayer(ofOwner: $0.key) == player }) == true
                    || virtualRampsWaiting[control]?.keys.contains(where: { virtualPlayer(ofOwner: $0) == player }) == true
            }
        }
        // Ramp-up: each eases by the clock, and one let go is dropped once
        // it is back at rest.
        var turnoverCap = Array(repeating: [GameControllerControl: Float](), count: VirtualGamepad.maxPlayers)
        if !virtualRamps.isEmpty {
            let now = CACurrentMediaTime()
            for control in Array(virtualRamps.keys) {
                guard var owners = virtualRamps[control] else { continue }
                for (owner, ramp) in owners {
                    let v = ramp.value(at: now)
                    if ramp.to == 0, abs(v) < 0.0001 { owners[owner] = nil; continue }
                    // Below zero while it turns over from the other way.
                    let player = virtualPlayer(ofOwner: owner)
                    pushVirtual(v < 0 ? control.opposite : control, abs(v), player: player)
                    // Held and pressed after the other way: that side's own
                    // hold (a key, a stick) does not hide the turnover, so
                    // the stick glides back through the middle.
                    if v < 0, ramp.to != 0, (1...VirtualGamepad.maxPlayers).contains(player),
                       (virtualRampPressedAt[owner] ?? 0) > (latestByPlayer[player - 1][control.opposite] ?? 0) {
                        let side = control.opposite
                        turnoverCap[player - 1][side] = min(turnoverCap[player - 1][side] ?? 1, abs(v))
                    }
                }
                virtualRamps[control] = owners.isEmpty ? nil : owners
            }
        }
        var motionPassed = false
        for player in 1...VirtualGamepad.maxPlayers {
            let p = player - 1
            var state = VirtualGamepad.state(holders: holdersByPlayer[p], analog: virtualAnalog[p],
                                             latest: latestByPlayer[p], cap: turnoverCap[p])
            virtualRowState[p] = state
            if virtualGameDeadzone > 0 { state = Self.pastGameDeadzone(state, virtualGameDeadzone) }
            if virtualPassMotion, !blocked {
                // The real pad's own readings, not the engine's: those have
                // gravity taken out and drift corrected for the pointer.
                // From the first of the player's pads with a gyro: an Xbox
                // pad has none, and the Access controller's motion object
                // has no sensor behind it.
                if let motion = realPads(forPlayer: player).lazy.compactMap({ p -> GCMotion? in
                    // Not from a pad switched off in the Live Visualizer:
                    // it reads as idle everywhere.
                    guard !self.controllerService.isIgnored(slot: p.slot), let m = p.pad.motion, m.hasRotationRate,
                          ControllerTypeDetector.detect(p.pad) != .accessController else { return nil }
                    return m
                }).first {
                    let rate = motion.hasRotationRate
                        ? SIMD3(Float(motion.rotationRate.x), Float(motion.rotationRate.y), Float(motion.rotationRate.z)) : .zero
                    let pull = motion.hasGravityAndUserAcceleration
                        ? SIMD3(Float(motion.gravity.x + motion.userAcceleration.x), Float(motion.gravity.y + motion.userAcceleration.y),
                                Float(motion.gravity.z + motion.userAcceleration.z))
                        : SIMD3(Float(motion.acceleration.x), Float(motion.acceleration.y), Float(motion.acceleration.z))
                    state.motion = VirtualMotion(rotation: rate, acceleration: pull)
                    if virtualPads[p] != nil { motionPassed = true }
                }
                if player == 1, touchesReachControllerOne {
                    state.touches = TouchpadService.shared.liveFingers
                    if virtualPads[p] != nil, state.touches.contains(where: { $0 != nil }) { motionPassed = true }
                }
            }
            virtualLastState[p] = state
            #if DEBUG
            debugVirtualStates[p] = state
            if debugVirtualSink != nil {
                if player == 1, state != debugLastVirtual { debugLastVirtual = state; debugVirtualSink?(state) }
                continue
            }
            #endif
            guard state != virtualShown[p] || virtualMustResend else { continue }
            virtualShown[p] = state
            virtualPads[p]?.send(state)
        }
        virtualMustResend = false
        virtualMotionPassed = motionPassed
        advanceVirtualEdges()
        virtualAnalog = Self.emptyVirtualRows
        // The live view on the preset page, about 30 times a second, and
        // only while one is on screen.
        let monitor = VirtualPadMonitor.shared
        if monitor.watchers > 0 {
            let now = CACurrentMediaTime()
            if now - monitor.lastWrite >= 1.0 / 30 {
                monitor.lastWrite = now
                publishVirtualMonitor()
            }
        }
    }

    /// Writes what the virtual controllers show now to the live view. Also
    /// when a live view appears: a resting poll with no timer would leave it
    /// drawing what it last saw until the next input.
    func publishVirtualMonitor() {
        let monitor = VirtualPadMonitor.shared
        // Without the motion and the fingers, which the view does not
        // draw: passed through, they change every poll.
        let drawn = presetUsesVirtualPad ? virtualLastState.map { state -> VirtualGamepadState in
            var s = state
            s.motion = nil
            s.touches = []
            return s
        } : Array(repeating: VirtualGamepadState(), count: VirtualGamepad.maxPlayers)
        if monitor.states != drawn { monitor.states = drawn }
        let connected = virtualPads.map { $0 != nil }
        if monitor.connected != connected { monitor.connected = connected }
    }

    /// True for a row with no toggle, repeat, macro, hold or tap count: one
    /// that is simply down while its control is.
    nonisolated static func isPlainPress(_ row: BindingModel) -> Bool {
        row.toggleMode != true && row.turboEnabled != true && (row.macroSteps ?? []).isEmpty
            && (row.repeatCount ?? 1) <= 1
            && (row.holdOutputs ?? []).isEmpty && (row.doubleTapOutputs ?? []).isEmpty
            && (row.tripleTapOutputs ?? []).isEmpty
    }

    /// A motion row that tilts a virtual stick or pulls a virtual trigger
    /// as far as the controller is tilted, or as fast as it is turned: a
    /// plain row whose Virtual Controller output is a stick or a trigger.
    /// On a button the row stays a switch.
    nonisolated static func motionFollowsVirtualStick(_ row: BindingModel) -> Bool {
        row.input.type == .motion && isPlainPress(row)
            && row.outputs.contains { $0.type == .gameController && $0.resolvedControllerControl.isAnalog }
    }

    /// A row whose Virtual Controller stick or trigger follows its input
    /// as far as it goes: a plain stick, trigger, knob, tilt, mouse
    /// movement, touchpad swipe or screen region row. Anything else holds
    /// the control while it is held, at once or over its Ramp-up.
    static func rowFollowsVirtualAnalog(_ row: BindingModel) -> Bool {
        let input = row.input
        let analog = input.type == .axis || isContinuousMIDI(input) || motionFollowsVirtualStick(row)
            || mouseFollowsVirtualStick(row) || touchpadFollowsVirtualStick(row) || regionFollowsVirtualStick(row)
        return analog && isPlainPress(row)
    }

    /// A screen region, touchpad region or touchpad swipe row that can
    /// either follow the pointer or finger with its Virtual Controller stick
    /// or trigger, or push it as a button does (holdsVirtualControl).
    nonisolated static func virtualFollowChoiceApplies(_ row: BindingModel) -> Bool {
        var follows = row
        follows.holdsVirtualControl = nil
        return regionFollowsVirtualStick(follows) || touchpadFollowsVirtualStick(follows)
    }

    /// A touchpad swipe row that pushes a virtual stick or trigger as fast
    /// as the finger moves, as a mouse does: a plain row whose Virtual
    /// Controller output is a stick or a trigger.
    nonisolated static func touchpadFollowsVirtualStick(_ row: BindingModel) -> Bool {
        row.holdsVirtualControl != true && row.input.type == .touchpad && row.input.touchpadAxis != nil && isPlainPress(row)
            && row.outputs.contains { $0.type == .gameController && $0.resolvedControllerControl.isAnalog }
    }

    /// A screen region or touchpad zone row that pushes a virtual stick or
    /// trigger by where the pointer, or a finger, is inside it: the middle
    /// is rest and an edge is all the way. For aiming with a head pointer
    /// or eye tracking, or with a thumb resting on the touchpad.
    nonisolated static func regionFollowsVirtualStick(_ row: BindingModel) -> Bool {
        row.holdsVirtualControl != true
            && (row.input.type == .cursorRegion || row.input.type == .touchpadRegion) && isPlainPress(row)
            && row.outputs.contains { $0.type == .gameController && $0.resolvedControllerControl.isAnalog }
    }

    /// The deadzone of such a row that sets none: a pointer or a finger
    /// held about still near the middle leaves the stick at rest.
    static let regionStickDeadzone: Float = 0.12

    /// Where a point sits in a region, from its middle: -1 to 1 across,
    /// right positive, and -1 to 1 up and down, up positive (the point's
    /// y counts down, as the region's does). nil for a region with no area.
    nonisolated static func regionOffset(_ point: CGPoint, in region: TouchpadRegion) -> SIMD2<Float>? {
        let halfWidth = (region.maxX - region.minX) / 2, halfHeight = (region.maxY - region.minY) / 2
        guard halfWidth > 0, halfHeight > 0 else { return nil }
        let x = (Double(point.x) - (region.minX + halfWidth)) / halfWidth
        let y = ((region.minY + halfHeight) - Double(point.y)) / halfHeight
        return SIMD2(Float(max(-1, min(1, x))), Float(max(-1, min(1, y))))
    }

    /// How far a region pushes one control, signed toward the control's
    /// own way: the distance from the middle, through the row's deadzone
    /// (`remap`), split between across and up as the point lies, so the
    /// stick turns as smoothly as the pointer does. A trigger takes the
    /// distance alone.
    nonisolated static func regionStickValue(_ offset: SIMD2<Float>, control: GameControllerControl,
                                             remap: (Float) -> Float) -> Float {
        let length = (offset.x * offset.x + offset.y * offset.y).squareRoot()
        guard length > 0, length.isFinite else { return 0 }
        let pushed = remap(min(1, length))
        switch control {
        case .leftStickRight, .rightStickRight: return offset.x / length * pushed
        case .leftStickLeft, .rightStickLeft: return -offset.x / length * pushed
        case .leftStickUp, .rightStickUp: return offset.y / length * pushed
        case .leftStickDown, .rightStickDown: return -offset.y / length * pushed
        default: return pushed
        }
    }

    /// Where the pointer is in a screen region row's region, or a finger
    /// in a touchpad zone row's zone, from its middle; nil when it is not
    /// there.
    private func regionOffset(_ input: InputEvent) -> SIMD2<Float>? {
        if input.type == .cursorRegion, let id = input.cursorRegionID {
            let service = CursorRegionService.shared
            guard service.isTracking, let region = service.region(with: id), service.regionApplies(region) else { return nil }
            return Self.regionOffset(service.cursorNormalized, in: region)
        }
        if input.type == .touchpadRegion, let id = input.touchpadRegionID,
           let found = touchService(input.touchpadSurface).fingerPoint(inRegion: id) {
            return Self.regionOffset(found.point, in: found.region)
        }
        return nil
    }

    /// A mouse or touchpad row whose stick goes by how fast it moves.
    nonisolated static func swipeFollowsVirtualStick(_ row: BindingModel) -> Bool {
        mouseFollowsVirtualStick(row) || touchpadFollowsVirtualStick(row)
    }

    /// How fast a finger crosses the touchpad, in pad widths a second, to
    /// push a stick all the way: a brisk swipe, not a flick.
    nonisolated static let touchpadStickFullPerSecond: Float = 1.5

    /// A touchpad's movement this poll, a fraction of the pad's width, in
    /// the mouse counts the stick goes by: all the way at
    /// `touchpadStickFullPerSecond`, as a mouse is at
    /// `mouseStickFullCounts` in a 120th of a second.
    nonisolated static func touchpadStickCounts(_ delta: Float) -> Float {
        guard delta.isFinite else { return 0 }
        return delta * mouseStickFullCounts * 120 / touchpadStickFullPerSecond
    }

    /// A mouse movement row that pushes a virtual stick or trigger as fast
    /// as the mouse moves: a plain row whose Virtual Controller output is
    /// a stick or a trigger. On a button it stays a press while moving.
    nonisolated static func mouseFollowsVirtualStick(_ row: BindingModel) -> Bool {
        row.input.type == .extMouse && [.moveX, .moveY].contains(row.input.extMouseKind ?? .button) && isPlainPress(row)
            && row.outputs.contains { $0.type == .gameController && $0.resolvedControllerControl.isAnalog }
    }

    /// The mouse counts in a 120th of a second that put a stick all the
    /// way over.
    nonisolated static let mouseStickFullCounts: Float = 14
    /// The time a mouse's movement is averaged over. Long enough that a
    /// mouse reporting 20 times a second holds the stick steady, short
    /// enough that the stick stops with the hand.
    nonisolated static let mouseStickWindow: Double = 0.06
    /// That window in polls at a poll rate.
    nonisolated static func mouseStickPolls(at hz: Int) -> Int {
        max(2, Int((mouseStickWindow * Double(max(1, hz))).rounded()))
    }
    /// How much of the way to its target the stick goes in one poll at a
    /// poll rate: `mouseStickEase` at 120 a second, more at a slower rate.
    nonisolated static func mouseStickEase(at hz: Int) -> Float {
        1 - pow(1 - mouseStickEase, 120 / Float(max(1, hz)))
    }
    /// The least a moving mouse pushes the stick: past the inner deadzone
    /// most games give a stick, so a slow move still turns the view.
    nonisolated static let mouseStickFloor: Float = 0.2
    /// How much of the way to its target the stick goes in a 120th of a
    /// second.
    nonisolated static let mouseStickEase: Float = 0.4

    /// How far mouse movement pushes a stick, from its counts in a 120th
    /// of a second,
    /// signed like the movement: nothing at rest, the floor for the slowest
    /// move, all the way at `mouseStickFullCounts`.
    nonisolated static func mouseStickTarget(_ counts: Float) -> Float {
        guard counts != 0, counts.isFinite else { return 0 }
        let speed = min(1, abs(counts) / mouseStickFullCounts)
        let push = mouseStickFloor + (1 - mouseStickFloor) * speed
        return counts < 0 ? -push : push
    }

    /// The deadzone of a stick, trigger or knob row that sets none. One
    /// that moves a Virtual Controller stick or trigger as far as it goes
    /// passes nearly the whole travel, so light throttle and slow aim reach
    /// the game, which keeps its own deadzone: a quarter cut first lost the
    /// first quarter of a trigger, and cut each stick axis apart, so slow
    /// diagonals snapped to straight lines. Anything else waits for a
    /// quarter push. The row's Options show the same number.
    static func axisDefaultDeadzone(_ row: BindingModel) -> Float {
        let input = row.input
        if regionFollowsVirtualStick(row) { return regionStickDeadzone }
        // Only a row that sends nothing else: a key or a click beside the
        // stick would fire on drift at the stick's small cut.
        guard input.type == .axis || isContinuousMIDI(input), isPlainPress(row), !row.outputs.isEmpty,
              row.outputs.allSatisfy({ $0.type == .gameController && $0.resolvedControllerControl.isAnalog })
        else { return 0.25 }
        return input.type == .axis && InputEvent.isTriggerAxis(input.index) ? virtualTriggerDeadzone : virtualStickDeadzone
    }
    /// The cut on a stick or a trigger passed to the Virtual Controller:
    /// past a resting stick's drift, and nothing more.
    static let virtualStickDeadzone: Float = 0.06
    static let virtualTriggerDeadzone: Float = 0.03

    /// A row's deadzone: its own, or the default for what it does.
    private func axisDeadzone(_ binding: BindingModel?) -> Float {
        if let set = binding?.deadzone { return set }
        guard let row = binding else { return defaultAxisThreshold }
        return Self.axisDefaultDeadzone(row)
    }

    /// The deadzone of a motion row that sets none: small for a row that
    /// moves the pointer or a virtual stick, wider for one that works as a
    /// switch. The row's Motion panel shows the same number.
    nonisolated static func motionDefaultDeadzone(_ row: BindingModel) -> Double {
        drivesPointer(row) ? 0.05 : (motionFollowsVirtualStick(row) ? 0.08 : motionSwitchDeadzone)
    }

    /// The reading at which a motion row has a virtual stick all the way
    /// over: a tilt of about 34 degrees, a turn of about 170 degrees a
    /// second, or one g.
    nonisolated static func motionStickFull(_ channel: MotionChannel) -> Float {
        switch channel {
        case .rollAngle, .pitchAngle, .yawAngle: return 0.6
        case .gyroX, .gyroY, .gyroZ: return 3.0
        case .accelX, .accelY, .accelZ: return 1.0
        }
    }

    /// How far a motion reading pushes a virtual stick, 0 to 1: nothing
    /// inside the deadzone, all the way at the channel's full reading.
    nonisolated static func motionStickAmount(_ value: Float, channel: MotionChannel, deadzone: Float) -> Float {
        let full = max(motionStickFull(channel), deadzone + 0.01)
        let amount = (abs(value) - deadzone) / (full - deadzone)
        return amount.isFinite ? max(0, min(1, amount)) : 0
    }

    /// The key a row's press state is kept under: its group and its id.
    nonisolated static func rowKey(group: Int, row: UUID) -> String { "\(group):\(row.uuidString)" }

    /// This poll's mouse movement along a movement row's axis, in counts:
    /// from the row's own mouse, or from every mouse when it names none.
    private func externalMoveCounts(_ input: InputEvent) -> Int {
        switch input.extMouseKind {
        case .moveX: return input.extDeviceID.flatMap { externalMouseDX[$0] } ?? externalMouseDX.values.reduce(0, +)
        case .moveY: return input.extDeviceID.flatMap { externalMouseDY[$0] } ?? externalMouseDY.values.reduce(0, +)
        default: return 0
        }
    }

    /// Adds this poll's movement of a mouse or touchpad row to the stick
    /// it drives, once a poll for each row and control.
    private func noteMouseStick(_ row: PollRow, output: OutputAction) {
        let wanted = output.resolvedControllerControl
        guard wanted.isAnalog else { return }
        var counts: Float
        if row.input.type == .touchpad, let axis = row.input.touchpadAxis {
            let delta = touchService(row.input.touchpadSurface)
                .peekDelta(finger: row.input.touchpadFinger ?? row.input.index, axis: axis)
            counts = Self.touchpadStickCounts(delta)
        } else {
            counts = Float(externalMoveCounts(row.input))
        }
        if row.invertsAxis { counts = -counts }
        switch row.input.axisDirection {
        case .positive: counts = max(0, counts)
        case .negative: counts = min(0, counts)
        case .none: break
        }
        guard counts != 0 else { return }
        let key = row.bindKey + "|" + wanted.rawValue
        var entry = virtualMouse[key] ?? (wanted, 0, [], 0, 1, -1, virtualPlayer(ofOwner: row.bindKey))
        guard entry.stamp != pollCount else { return }
        entry.stamp = pollCount
        entry.control = wanted
        // A row on the negative half pushes its own control: "mouse left"
        // on Right stick left.
        entry.pending += (row.input.axisDirection == nil ? counts : abs(counts)) * output.resolvedControllerMouseSpeed
        entry.cap = virtualAmount(output)
        virtualMouse[key] = entry
    }

    #if DEBUG
    /// Tests only: a keyboard or mouse event as the engine takes them.
    func debugIngest(_ event: ExternalInputDeviceService.Event) { ingestExternalEvent(event) }

    /// Tests only: rows held down by key (`rowKey`). A row held here reads
    /// as pressed whatever its own control is doing, so the bench can
    /// press a row through the real poll with no controller connected.
    private(set) var debugHeldRows: Set<String> = []

    func debugHold(_ rowKey: String, _ down: Bool) {
        guard isRunning else { debugHeldRows.removeAll(); return }
        if down { debugHeldRows.insert(rowKey) } else { debugHeldRows.remove(rowKey) }
    }
    #endif

    /// The table for these groups. Keys go by row id first, as the caches it
    /// replaces did: a row id the preset repeats (decoding gives every row
    /// its own, a draft may not) keeps sharing the first such row's keys.
    private static func buildPollTable(for groups: [JoystickMapping]) -> [PollGroup] {
        var bindKeys: [UUID: String] = [:]
        var plainKeys: [UUID: String] = [:]
        var chordKeys: [UUID: (key: String, mods: Set<String>)] = [:]
        var appActions: [UUID: Bool] = [:]
        let motionGroups = groups.indices.filter { g in groups[g].bindings.contains { $0.input.type == .motion } }
        var table: [PollGroup] = []
        table.reserveCapacity(groups.count)
        for (g, group) in groups.enumerated() {
            var entry = PollGroup()
            entry.rows.reserveCapacity(group.bindings.count)
            entry.motionTargets = group.bindings.contains { $0.input.type == .motion } ? [g] : motionGroups
            for (r, row) in group.bindings.enumerated() {
                let input = row.input
                let serialized = input.serialized
                let bindKey = bindKeys[row.id] ?? rowKey(group: g, row: row.id)
                bindKeys[row.id] = bindKey
                let plainKey = plainKeys[row.id] ?? serialized
                plainKeys[row.id] = plainKey
                let modifiers = row.modifiers
                var inputKey = plainKey
                var modifierSet = Set<String>()
                if !modifiers.isEmpty {
                    let chord = chordKeys[row.id]
                        ?? (plainKey + "+" + modifiers.map(\.serialized).joined(separator: "+"), Set(modifiers.map(\.serialized)))
                    chordKeys[row.id] = chord
                    inputKey = chord.key
                    modifierSet = chord.mods
                    entry.chordRows.append(r)
                }
                let isAppAction = appActions[row.id] ?? everyOutput(of: row).contains { $0.type == .appAction }
                appActions[row.id] = isAppAction
                let isZone = input.type == .stickRegion && row.zoneSharesStick == false
                if isZone { entry.zoneRows.append(r) }
                if row.outputs.contains(where: { $0.type == .appAction && $0.appActionKind == .holdMuteMotion }) { entry.muteRows.append(r) }
                if hasMotionAction(row, .holdEnableMotion) { entry.enableRows.append(r) }
                var oneShotKey = serialized
                if input.type == .midi, input.midiCCMode == .relative, let step = input.midiTurnStep {
                    oneShotKey = serialized + " step \(step)"
                }
                entry.rows.append(PollRow(
                    bindKey: bindKey, plainKey: plainKey, inputKey: inputKey, modifiers: modifiers, modifierSet: modifierSet,
                    input: input, isAppAction: isAppAction,
                    hasContinuousOutputs: row.outputs.contains { continuousOutputTypes.contains($0.type) },
                    hasAbsoluteVolume: row.outputs.contains { $0.type == .absoluteVolume },
                    zoneAxes: isZone ? axesOfZone(key: input.index, id: input.stickRegionID) : [],
                    oneShotKey: oneShotKey,
                    oneShotSteamKey: input.type == .touchpadGesture && input.touchpadSurface != 1 ? serialized + " steam" : nil))
                if row.outputs.contains(where: { $0.type == .gameController }) {
                    entry.rows[entry.rows.count - 1].virtualFollowsAnalog = Self.rowFollowsVirtualAnalog(row)
                    entry.rows[entry.rows.count - 1].invertsAxis = row.invertAxis == true
                }
            }
            table.append(entry)
        }
        return table
    }

    /// Monotonically increasing counter bumped on every start()/stop().
    /// Background blocks (macros, turbo release) capture this at schedule
    /// time and bail before re-entering the engine when the value has
    /// changed - prevents stuck keys after stop() invalidates the poll
    /// timer but in-flight macro / turbo blocks still try to release a
    /// key from a preset that's no longer active.
    private var engineGeneration: Int = 0 {
        // Mirrored for the chain threads: a glide or screen wait in
        // progress has to end at stop(), a pause edge or a lock at once.
        didSet { MacroCancelFlags.shared.setGeneration(engineGeneration) }
    }

    /// Scratch Sets reused across poll frames so the 120 Hz hot path
    /// doesn't allocate a fresh `Set<String>` per joystick per tick.
    /// At 120 Hz × 4 joysticks × small bindings each, the old code
    /// burned ~3,840 Set allocations / sec just on highlight
    /// bookkeeping. `removeAll(keepingCapacity:)` keeps the hash
    /// table allocated and just zeroes the count.
    private var scratchActiveSet: Set<String> = []
    /// Press edges per row (by bindKey), so two rows on one input each get
    /// their own press: a second row with a higher deadzone, or a flick row
    /// beside a gyro pointer row, never pressed while edges were shared by
    /// input. `activeStates` (by input) stays for highlighting and idling.
    private var rowActiveStates: [Int: Set<String>] = [:]
    private var scratchRowActiveSet: Set<String> = []
    /// Emergency stop: when the panic button was first seen held, per slot.
    /// nil means it is not currently down anywhere.
    private var panicHoldStart: TimeInterval?

    /// Chords: plain input keys claimed this frame by a satisfied chord row
    /// on the slot being polled, so the plain row on the same input stays quiet.
    private var chordClaimed: Set<String> = []
    /// Axes a held stick zone takes over this frame, in the group being
    /// polled: while the stick is inside a zone a row binds, the stick's
    /// direction rows step aside, the way a chord takes over its plain row.
    /// A zone row set to share the stick leaves them firing.
    private var zoneTakenAxes: Set<Int> = []
    /// The regions behind those takeovers: a direction row that waits in
    /// one of them is the one row meant to fire there.
    private var zoneTakenRegionIDs: Set<UUID> = []
    /// The held-control sets of the chords satisfied this frame, by input,
    /// so a chord with more held controls takes over from one with fewer.
    private var chordSatisfied: [String: [Set<String>]] = [:]
    /// Plain inputs a chord used, per group, kept quiet until they are let
    /// go. Letting go of LB before A in an LB+A chord used to fire A's plain
    /// row on the way out.
    private var chordLatched: [Int: Set<String>] = [:]
    /// Gyro ratchet: true while a "Pause Motion While Held" row on the slot
    /// being polled is held. Motion bindings read 0 for the frame.
    private var currentSlotMotionMuted = false
    /// Groups whose motion a held Pause Motion row mutes, this poll and the
    /// last: a row on a keyboard, pedal or second device mutes the groups
    /// that move by motion, which may be polled before it.
    private var motionMutedGroups: Set<Int> = []
    private var motionMutedLastPoll: Set<Int> = []
    /// Groups a Motion On / Off press has turned off. Every preset starts on.
    private var motionToggledOff: Set<Int> = []
    /// Groups whose motion runs only while a Motion Only While Held row is
    /// held, worked out when the preset starts, and the ones held now.
    private var motionHoldGate: Set<Int> = []
    private var motionHeldGroups: Set<Int> = []
    private var motionHeldLastPoll: Set<Int> = []

    /// The groups a motion app action on group `group` acts on: its own,
    /// or, from a group with no motion rows (a keyboard, a pedal, another
    /// pad), every group that has them.
    private func motionTargets(from group: Int, in joysticks: [JoystickMapping]) -> [Int] {
        guard joysticks.indices.contains(group) else { return [] }
        if joysticks[group].bindings.contains(where: { $0.input.type == .motion }) { return [group] }
        return joysticks.indices.filter { g in joysticks[g].bindings.contains { $0.input.type == .motion } }
    }

    private static func hasMotionAction(_ b: BindingModel, _ kind: AppActionKind) -> Bool {
        b.outputs.contains { $0.type == .appAction && $0.appActionKind == kind }
    }

    /// Set up the motion switches for a preset that starts: on, and the
    /// groups that move only while a button is held.
    private func resetMotionSwitches(for preset: Preset) {
        angleNeutral.removeAll()
        accelLock.removeAll()
        motionToggledOff.removeAll()
        motionHeldGroups.removeAll()
        motionHeldLastPoll.removeAll()
        var gate = Set<Int>()
        for (g, group) in preset.joysticks.enumerated()
        where group.bindings.contains(where: { Self.hasMotionAction($0, .holdEnableMotion) }) {
            gate.formUnion(motionTargets(from: g, in: preset.joysticks))
        }
        motionHoldGate = gate
    }

    /// A Motion On / Off press on group `group`.
    private func toggleMotion(from group: Int) {
        guard let preset = activePreset else { return }
        let targets = motionTargets(from: group, in: preset.joysticks)
        guard !targets.isEmpty else { return }
        // All off when any is on, so a mixed state ends in one press.
        let turningOff = targets.contains { !motionToggledOff.contains($0) }
        for t in targets {
            if turningOff { motionToggledOff.insert(t) } else { motionToggledOff.remove(t) }
            dropAnchors(group: t)
        }
        let said = turningOff ? String(localized: "Motion off") : String(localized: "Motion on")
        activity(said, joystick: group)
        AccessibilityNotification.Announcement(said).post()
    }

    /// Lets go of one group's tilt anchors, so it re-anchors where the
    /// controller is now; other groups keep pointing as they were.
    private func dropAnchors(group: Int) {
        pitchAnchors = pitchAnchors.filter { $0.key / 16 != group }
        angleNeutral = angleNeutral.filter { $0.key / 16 != group }
    }

    /// Per group and angle channel, the angle that counts as level for rows
    /// measured from the grip (BindingModel.fromNeutral). Taken on the
    /// first read after a start, a re-zero or motion coming back on.
    private var angleNeutral: [Int: Float] = [:]

    /// A tilt angle measured from the grip when the row asks for it
    /// (BindingModel.fromNeutral): the angle when the preset started or was
    /// re-zeroed is level. Any other reading comes back as it is. Switch
    /// rows and pointer rows both read through here, so the toggle means the
    /// same on either.
    private func fromNeutralValue(_ raw: Float, channel: MotionChannel, binding: BindingModel?) -> Float {
        guard binding?.fromNeutral == true, [.pitchAngle, .rollAngle, .yawAngle].contains(channel) else { return raw }
        let key = anchorKey(pollingJoystickIndex, channel)
        if angleNeutral[key] == nil { angleNeutral[key] = raw }
        var value = raw - (angleNeutral[key] ?? raw)
        // Yaw wraps at a half turn each way: the difference is wrapped too,
        // or a turn across the seam read as a turn the other way.
        if channel == .yawAngle { value = Self.wrapHalfTurn(value) }
        return value
    }
    /// Per group and accel channel, which way last fired and until when the
    /// other way stays quiet.
    private var accelLock: [Int: (sign: Int, until: CFTimeInterval)] = [:]
    /// True while evaluating a binding that was active last frame, so an
    /// axis releases at 90% of its threshold instead of chattering at the
    /// deadzone edge.
    private var hysteresisActive = false
    private var scratchAllActiveSet: Set<String> = []

    /// Follows the "show developer activity log" setting. This used to be
    /// hard-wired to true with no setter, so every press and release built a
    /// log string and the 5 Hz published log flush invalidated the root view
    /// in shipping builds, for a panel almost nobody has open.
    private var debugEnabled = false
    private var debugSettingObserver: NSObjectProtocol?
    private static let debugLogDefaultsKey = "InputConfig.showDebugLog"
    private var debugLineCount = 0

    /// True while the active preset retains TouchpadService. Tracked
    /// separately so stop() only releases when start() retained.
    private var usesTouchpadInput = false
    /// Mirrors usesTouchpadInput for cursor-region presets: tracks
    /// whether we asked CursorRegionService to poll the cursor, so
    /// stop() balances the beginTracking() call exactly once.
    private var usesCursorRegionInput = false
    /// Same for screen color rows and ScreenPixelService.
    private var usesScreenPixelInput = false
    private var usesScreenTextInput = false
    private var usesVoicePhraseInput = false
    /// Tracking a reload's stop left running for the start right after it.
    private var carriedTrackers: (pixel: Bool, text: Bool, voice: Bool) = (false, false, false)

    /// When true, the engine keeps polling and updating `activeInputs` so the
    /// editor's row highlights and the touchpad calibration UI keep working,
    /// but it does NOT fire any outputs (no mouse motion, no keystrokes, no
    /// MIDI). Set while the preset editor is open so a touchpad-as-mouse
    /// preset can't fling the cursor across the screen while the user is
    /// trying to configure it.
    @Published var outputsPaused: Bool = false {
        didSet {
            // Re-rate the poll loop for the new state. Dropping from 120 Hz to
            // 15 Hz while the editor is open is what stops the timer competing
            // with scrolling.
            // Back to the full rate on either edge: an idle 30 Hz carried
            // into the editor sampled the passthrough pointer every 33 ms.
            if oldValue != outputsPaused, isRunning { idlePolling = false; installPollTimer() }
            // Tilt made while paused is not owed to the pointer on resume.
            if oldValue != outputsPaused { pitchAnchorReset = true }
            if outputsPaused {
                // Release any output state that was currently held so the
                // user doesn't end up with a stuck key or held mouse button
                // the moment we pause.
                driveProcessor.releaseAll()
                InputSimulator.shared.releaseAll()
                MIDIService.shared.releaseAllNotes()
                releaseHeldLights()
                // Clear the logical toggle bookkeeping too. The physical outputs
                // were just released, so leaving toggleStates marked "on" would
                // desync them: an un-pause would not re-press a held toggle, and
                // the next press would immediately toggle it back off.
                toggleStates.removeAll()
                MouseMotionPump.shared.setVelocity(x: 0, y: 0)
                MouseMotionPump.shared.setScrollVelocity(x: 0, y: 0)
                pendingMouseDeltaX = 0
                pendingMouseDeltaY = 0
                pendingMotionDeltaX = 0
                pendingMotionDeltaY = 0
                mouseCarryX = 0
                mouseCarryY = 0
                pendingScrollDeltaX = 0
                pendingScrollDeltaY = 0
            }
            if oldValue && !outputsPaused {
                // The pointer rows could act while the editor was open (a
                // grab toggle, a hold click); let go of what they hold, since
                // the latches that would release it are cleared below.
                driveProcessor.releaseAll()
                InputSimulator.shared.releaseAll()
                MouseMotionPump.shared.setVelocity(x: 0, y: 0)
                MouseMotionPump.shared.setScrollVelocity(x: 0, y: 0)
            }
            // Paused (from the menu bar, or the editor over a preset whose
            // pointer does not pass through), the Steam Controller gets its
            // own mouse and keys back, since the preset sends nothing.
            if oldValue != outputsPaused { applyLizardMode() }
            // Paused, the person's own wheel and trackpad go back to normal.
            if oldValue != outputsPaused { applyScrollStyle() }
            if oldValue != outputsPaused {
                // Presses made while paused still ran the latch logic, so a
                // toggle turbo row came back as a running auto-clicker and a
                // plain toggle sent a bare key-up on its next press. Clear
                // the latches on both edges; nothing was sent while paused.
                // Running macro, turbo and repeat chains stop with them.
                engineGeneration &+= 1
                clearLatches()
                // As at a suspend: the virtual controllers rest at the pause
                // itself, not at the next poll.
                if outputsPaused, presetUsesVirtualPad { flushVirtualPad(blocked: true) }
                applyBlockingPaused()
                // Recenter, confine and hide pause with everything else:
                // they kept pulling the pointer to the middle while Pause
                // Outputs was on and over the open editor's Save button.
                CursorGuardService.shared.setSuspended(outputsBlocked)
            }
        }
    }

    /// Observes PresetStore saves so the running engine follows edits.
    private var presetSaveObserver: NSObjectProtocol?
    /// The freeze watchdog and an Accessibility revoke let go of every
    /// posted key and button behind the engine's back; this squares the
    /// engine's latches with that, so a toggled row is not inverted after.
    private var forcedReleaseObserver: NSObjectProtocol?

    /// Re-arm on the edited preset when it is the one currently running.
    /// `start(with:)` already calls `stop()` first, so this is a clean
    /// restart rather than a merge.
    func activePresetWasEdited(_ updated: Preset) {
        guard isRunning, activePreset?.id == updated.id else { return }
        reload(with: updated)
    }

    /// Follow an edit to the running preset. Not an activation: no
    /// auto-launch, no review-prompt count, no "Started" line, no stats
    /// bump. Every save used to run a full start, so typing an 8-letter
    /// name counted 8 activations and opened the auto-launch URL 8 times.
    /// A change only to the name, tag, notes, or order does nothing at all,
    /// and a preset edited down to no rows and no drive stops.
    /// Set by reload while it writes its own Stopped line, so stop() does
    /// not write a second one for the same stop.
    private var stopLineWritten = false

    func reload(with updated: Preset) {
        guard isRunning, let current = activePreset, current.id == updated.id else { return }
        if Self.runtimeShape(of: current) == Self.runtimeShape(of: updated) {
            activePreset = updated   // keep the displayed name current
            return
        }
        // Rows, drive, or a scroll style: a scroll-only preset keeps
        // running through an automation edit.
        guard updated.isRunnable else {
            activity(String(localized: "Stopped \u{201C}\(updated.shownName)\u{201D}: it has no rows left"))
            stopLineWritten = true
            stop()
            stopLineWritten = false
            // The store still marked it running; the menu bar clears that.
            NotificationCenter.default.post(name: Self.stoppedEmptyPresetNotification, object: updated.id)
            return
        }
        reloadHoldsScrollStyle = true
        start(with: updated, isReload: true)
        reloadHoldsScrollStyle = false
        applyScrollStyle()
    }

    /// The parts of a preset the engine runs on, with the descriptive ones
    /// blanked, for telling a real edit from a rename.
    private static func runtimeShape(of preset: Preset) -> Preset {
        var p = preset
        p.name = ""
        p.tag = ""
        p.notes = ""
        p.filename = ""
        p.isActive = false
        p.createdAt = .distantPast
        p.modifiedAt = .distantPast
        p.sortOrder = nil
        p.groupID = nil
        p.activateHotKey = nil
        for g in p.joysticks.indices {
            p.joysticks[g].tag = ""
            // customName stays: it picks the controller the group reads
            // (effectiveSlot), so changing it is a real edit.
            p.joysticks[g].isExpanded = true
            for r in p.joysticks[g].bindings.indices {
                p.joysticks[g].bindings[r].note = nil
                p.joysticks[g].bindings[r].section = nil
            }
        }
        return p
    }

    /// The app's engine, for views that show what it reads (the motion
    /// meter's level for a tilt row measured from the grip).
    nonisolated(unsafe) static weak var current: MappingEngine?
    /// The slot the group being polled reads, for per-device checks deep in
    /// the row reading.
    private var pollingReadSlot = 0

    /// A yaw angle difference (in half turns, -1 to 1 per side) brought back
    /// into -1...1 across the seam.
    nonisolated static func wrapHalfTurn(_ v: Float) -> Float {
        remainder(v * .pi, 2 * .pi) / .pi
    }

    /// The emergency hold's buttons, which macOS must hand over (a Create
    /// or Share screenshot gesture otherwise takes the press).
    private var holdButtons: Set<Int> {
        let emergency = EmergencyStopService.shared
        return !emergency.controllerHoldEnabled ? []
            : emergency.holdNeedsStart ? [emergency.controllerButton, EmergencyStopService.startButton]
            : [emergency.controllerButton]
    }

    /// The hold switched on or moved to another button mid-run: its buttons
    /// are taken from macOS now, not at the next start.
    private func refreshHoldButtons() {
        guard isRunning || restartWatch != nil else { return }
        let wanted = holdButtons
        if controllerService.emergencyButtons != wanted { controllerService.emergencyButtons = wanted }
        // The hold moved to (or off) the PS button or a paddle, or was
        // switched on or off: the stream and the idle rate follow.
        updateSupplementWanted()
        reRateIdlePoll()
    }

    /// The running preset reads PS, mute, FN or a paddle (set at start).
    private var presetReadsSupplement = false
    /// What this engine last asked of the DualSense report stream.
    private var supplementWanted = false

    /// The DualSense report stream (about 250 main thread callbacks a
    /// second per wired pad) is wanted by a running preset only when it
    /// reads what only the stream gives, or the emergency hold is on one of
    /// those buttons. Every preset wanted it, so a preset of plain buttons
    /// and sticks paid for buttons it never read. The editor, the
    /// visualizer, Scan and the restart hold want it on their own.
    private func updateSupplementWanted() {
        let wanted = isRunning && (presetReadsSupplement || Self.wantsSupplement(buttonsRead: [], holdButtons: holdButtons))
        guard wanted != supplementWanted else { return }
        supplementWanted = wanted
        DualSenseSupplementService.shared.setPollingWanted(wanted, reason: "engine")
    }

    /// Whether these buttons, read by rows or held for the emergency stop,
    /// need the DualSense supplement's report stream.
    static func wantsSupplement(buttonsRead: Set<Int>, holdButtons: Set<Int>) -> Bool {
        !buttonsRead.isDisjoint(with: DualSenseSupplementService.publishedButtons)
            || !holdButtons.isDisjoint(with: DualSenseSupplementService.publishedButtons)
    }
    private var holdSettingsObserver: NSObjectProtocol?

    /// A centered knob's 0 to 127 as -1 to 1: each half scaled on its own,
    /// so 0 reads -1, 64 reads 0 and 127 reads 1 (over 63.5 the plus side
    /// stopped at 0.992, and a Dial to CC row topped out at 126).
    nonisolated static func dialValue(_ raw: Int) -> Float {
        let d = Float(raw - 64)
        return max(-1, min(1, raw >= 64 ? d / 63 : d / 64))
    }

    /// The slot drive reads: its own number, or, when the group of that
    /// number is set to one controller, the pad that group reads, so a
    /// wheel pinned by name is followed when the pads enumerate in another
    /// order.
    func driveReadSlot(_ drive: DriveConfig, in groups: [JoystickMapping]) -> Int {
        guard groups.indices.contains(drive.slot), groups[drive.slot].inputKind == .controller,
              groups[drive.slot].customName != nil,
              let slot = slotForGroup[drive.slot] else { return drive.slot }
        // Away: nothing is read, as for the group's own rows.
        return slot
    }

    /// The level a running tilt row measured from the grip uses, for the
    /// group reading this slot, or nil when none has taken one.
    func angleNeutral(readSlot: Int, channel: MotionChannel) -> Float? {
        // A stopped preset's level is not the one the next start takes.
        guard isRunning else { return nil }
        for (group, slot) in slotForGroup where slot == readSlot {
            if let v = angleNeutral[anchorKey(group, channel)] { return v }
        }
        return nil
    }

    init(controllerService: GameControllerService) {
        defer { MappingEngine.current = self }
        self.controllerService = controllerService
        installControllerDisconnectObserver()
        installSleepWakeObservers()
        presetSaveObserver = NotificationCenter.default.addObserver(
            forName: PresetStore.presetSavedNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let preset = note.userInfo?["preset"] as? Preset else { return }
            MainActor.assumeIsolated { self?.activePresetWasEdited(preset) }
        }
        forcedReleaseObserver = NotificationCenter.default.addObserver(
            forName: InputSimulator.outputsForcedReleaseNotification, object: nil, queue: .main
        ) { [weak self] note in
            let reason = note.userInfo?["reason"] as? String
            MainActor.assumeIsolated { self?.squareAfterForcedRelease(reason: reason) }
        }
    }

    /// The simulator already let everything go (and on the Accessibility
    /// path kept its own record for the re-grant sweep, so it is not asked
    /// again here); the engine's side of a press is cleared the way a pause
    /// edge clears it, and nothing is suspended: MIDI, apps, speech and
    /// lights keep working.
    private func squareAfterForcedRelease(reason: String?) {
        engineGeneration &+= 1
        driveProcessor.releaseAll()
        MIDIService.shared.releaseAllNotes()
        releaseHeldLights()
        MouseMotionPump.shared.setVelocity(x: 0, y: 0)
        MouseMotionPump.shared.setScrollVelocity(x: 0, y: 0)
        clearLatches()
        // The virtual controllers too: a tap's timed release is dropped by
        // the generation check and a held Hold action never sees its
        // release, so those controls stayed held until the preset stopped.
        // The next poll sends them at rest.
        if presetUsesVirtualPad {
            clearVirtualTables()
            // The watchdog set the controllers at rest on their own queue,
            // and a poll may have sent a newer state since: the next one
            // sends each as it is, so a stick held steady through the hang,
            // or a button pressed during it, is right in the game. Any other
            // release left the controllers as they were, so the record is
            // kept and the next poll sends them at rest.
            if reason == "freeze" { virtualMustResend = true }
        }
    }

    /// Release every synthesized output when the machine sleeps, and refresh
    /// the controller set on wake. Without this, a key or mouse button held
    /// by a binding at the moment of sleep stayed logically down through the
    /// nap, and Bluetooth pads that dropped during sleep kept stale slots
    /// until the user opened the controller popover by hand.
    /// Why outputs are held back right now: the Mac asleep, the screen
    /// locked, or another user's session in front. (Not display sleep: a
    /// controller press has to reach the Mac to wake the display.) The
    /// poll loop keeps running (the emergency stop still works), but nothing
    /// is sent: a Return or Type Text row used to type into the login
    /// window's password field, and a latched Shift stayed held there.
    private var suspendReasons: Set<String> = []
    /// Held back now (asleep, locked, another user, an unlisted app), for
    /// Siri and Shortcuts to say so.
    var isSuspended: Bool { !suspendReasons.isEmpty }
    /// Held back only by Only in these apps.
    var isHeldByAppGate: Bool { suspendReasons == [Self.unlistedAppReason] }
    /// A permission the running preset's screen or voice rows need is
    /// missing, so those rows do nothing yet.
    var missingInputPermission: Bool {
        let screen = (usesScreenPixelInput || usesScreenTextInput) && !CGPreflightScreenCaptureAccess()
        let voice = usesVoicePhraseInput && (AVCaptureDevice.authorizationStatus(for: .audio) != .authorized
                                             || SFSpeechRecognizer.authorizationStatus() != .authorized)
        return screen || voice
    }

    /// Outputs are held back while paused by the editor or suspended.
    private var outputsBlocked: Bool { outputsPaused || !suspendReasons.isEmpty || editorScanGate }
    private var debugLeavesVoice: Bool {
        #if DEBUG
        debugWalking
        #else
        false
        #endif
    }

    // MARK: - Override in the editor

    /// A pause asked for by name (Siri, a shortcut, the Pause row) while the
    /// editor holds a running preset paused: it stays when the editor closes.
    var pauseAskedWhileEditing = false

    /// Set by the host while the preset editor is open.
    var editorOpen = false {
        didSet {
            if editorOpen, !oldValue { pauseAskedWhileEditing = false }
            if !editorOpen { editorOverride = false; editorDraftHeld = false }
            // The paused rate depends on the editor: re-rate when it opens or
            // closes while outputs stay paused.
            if oldValue != editorOpen, outputsPaused, isRunning { idlePolling = false; installPollTimer() }
            // So does the idle rate: no timer only with the editor closed.
            if oldValue != editorOpen { reRateIdlePoll() }
        }
    }

    /// Set by the editor while it holds an edit back from the running
    /// preset because running it would take away the way out of the editor
    /// (see `draftKeepsWayOut`); the banner then says it waits for Save.
    @Published var editorDraftHeld = false

    /// Whether the editor may run its unsaved draft on the running preset:
    /// the draft still has rows, and it keeps the pointer rows and the
    /// navigation-key rows (Escape, Return, Tab, arrows, Space) the saved
    /// preset has. Without them a controller-only user could no longer
    /// reach Undo, Cancel or Save, so such an edit waits for Save.
    static func draftKeepsWayOut(saved: Preset, draft: Preset) -> Bool {
        guard draft.isRunnable else { return false }
        if hasPointerOutputs(saved) && !hasPointerOutputs(draft) { return false }
        if hasEditorSafeKeyRows(saved) && !hasEditorSafeKeyRows(draft) { return false }
        return true
    }

    /// Whether any row sends only keys the editor lets through.
    static func hasEditorSafeKeyRows(_ preset: Preset) -> Bool {
        preset.joysticks.contains { group in
            group.bindings.contains { keysAllSafe($0.outputs) }
        }
    }

    /// Override, from the editor's paused banner: the running preset works
    /// fully while the editor is open, keys and MIDI included, for anyone
    /// who wants to try a change on the live preset or needs every output
    /// to get around. Off whenever the editor opens or closes.
    @Published var editorOverride = false {
        didSet {
            guard editorOverride != oldValue, editorOpen else { return }
            outputsPaused = !editorOverride
            if isRunning { log(editorOverride ? "Outputs on while editing" : "Outputs paused while editing") }
        }
    }

    /// With the override on, a Scan (or a sheet waiting for a controller
    /// button) still holds every output back, so the press being scanned
    /// does not also fire its row.
    private var editorScanGate: Bool {
        // A take too: it stores the raw input, so a running preset must
        // not reshape what the target app sees meanwhile.
        // A listening sheet holds back without the editor too: Motion
        // Calibration opened from the menu fired the running row for the
        // button being assigned.
        (editorOpen && (controllerService.isScanning || MacroRecorderService.shared.isRecording)) || Self.editorListenerArmed
    }
    private var lastEditorScanGate = false

    /// At the lock screen alone (not asleep, not another user's session),
    /// the pointer, clicks and scrolling still go through, so someone who
    /// uses the controller as their mouse is not stuck there: the login
    /// window's Accessibility Keyboard works by clicking. Keys and text
    /// stay blocked, so nothing can type into the password field by itself.
    /// Rows on a Mac modifier whose own modifier output was dropped; see
    /// selfModifierRows.
    private var selfModifierByRow: [UUID: Int] = [:]

    /// At the lock screen with the editor open, the pointer still works too,
    /// or a controller-only user who left the editor up was locked out.
    private var pointerOnlyAtLockScreen: Bool {
        // The gate's reason does not count: locked from an unlisted app, a
        // controller-only user still needs the pointer at the login window.
        // Counted rather than compared with a new set: the pointer flush asks
        // this every poll while the preset is held back.
        suspendReasons.contains("screen lock")
            && suspendReasons.count == (suspendReasons.contains(Self.unlistedAppReason) ? 2 : 1)
            && (!outputsPaused || editorPassthroughApplies)
    }

    /// The Steam Controller's own mouse and keys are off while the running
    /// preset sends something (pointer passthrough in the editor and at the
    /// lock screen included) and back on while it is paused or suspended,
    /// so in an app Only in these apps does not list the pad still works.
    private func applyLizardMode(starting: Bool = false) {
        let sending = suspendReasons.isEmpty && (!outputsPaused || editorPassthroughApplies)
        #if DEBUG
        if let sink = debugLizardSink { sink(sending || pointerOnlyAtLockScreen); return }
        #endif
        guard isRunning || starting else { return }
        let off = sending || pointerOnlyAtLockScreen
        // Written when it changes: each app switch under the gate sent the
        // Steam helper a report and a task for the same value.
        guard starting || off != lastLizardOff else { return }
        lastLizardOff = off
        SteamControllerService.shared.setLizardModeOff(off)
    }
    private var lastLizardOff: Bool?

    /// Set while the preset editor holds outputs back. The pointer, clicks
    /// and scrolling still go through, so someone who uses the controller
    /// as their mouse can reach Save and Cancel; keys, macros and MIDI stay
    /// paused. Off for a preset that moves the pointer from the touchpad,
    /// which would fling it while the touchpad is being set up, and while
    /// a Scan is listening, so the scanned press does not also click.
    var editorPointerPassthrough = false {
        didSet { if oldValue != editorPointerPassthrough, isRunning { installPollTimer() } }
    }
    /// Whether the running preset has pointer outputs at all, and none
    /// driven from the touchpad. Set at start, so a preset started while
    /// the editor is open is judged too, and a preset with no pointer rows
    /// keeps the editor's slow poll.
    private var presetSuitsEditorPassthrough = false
    var editorPassthroughApplies: Bool { editorPointerPassthrough && presetSuitsEditorPassthrough }
    private var pointerWhileEditing: Bool {
        // Not during a take: as with a Scan, the preset's own clicks and keys
        // reached the app being recorded and were not in the take.
        outputsPaused && editorPassthroughApplies && suspendReasons.isEmpty
            && !controllerService.isScanning && !Self.editorListenerArmed && !MacroRecorderService.shared.isRecording
    }
    /// Set while a sheet waits for a controller button or keys (the re-zero
    /// button in Motion Calibration, from the editor or the menu, and the
    /// sequence recorders), so that press does not also fire a row.
    static var editorListenerArmed = false {
        // A sheet listening needs its scan edge seen by the poll, so an
        // idle poll with no timer takes one again.
        didSet { if editorListenerArmed != oldValue { current?.reRateIdlePoll() } }
    }

    /// Whether any row of the preset sends a pointer output, leaving out
    /// touchpad rows when asked (they stay paused in the editor).
    static func hasPointerOutputs(_ preset: Preset, excludingTouchpad: Bool = false) -> Bool {
        preset.joysticks.contains { group in
            group.bindings.contains { row in
                if excludingTouchpad, row.input.type == .touchpad || row.input.type == .touchpadGesture { return false }
                let lists = [row.outputs] + [row.holdOutputs, row.doubleTapOutputs, row.tripleTapOutputs].compactMap { $0 }
                    + [row.macroSteps?.filter(\.presses).flatMap(\.pressedActions) ?? []]
                return lists.contains { $0.contains { pointerOutputTypes.contains($0.type) } } || macroMovesPointer(row)
            }
        }
    }
    /// Only pointer outputs may go through right now.
    private var pointerOnly: Bool { pointerOnlyAtLockScreen || pointerWhileEditing }
    /// Row keys ("group:id") of touchpad rows, held back while editing.
    private var touchpadRowOwners: Set<String> = []
    /// Set while Touchpad Setup is open: touchpad pointer rows wait then,
    /// since a finger setting up zones would fling the pointer. Otherwise
    /// they pass in the editor, so a preset whose pointer is the touchpad
    /// can still reach Save and Cancel. Counted, not a flag: the first of
    /// two open sheets to close cleared it for the one still open.
    static var touchpadSetupOpenCount = 0
    static var touchpadSetupOpen: Bool { touchpadSetupOpenCount > 0 }

    /// Touchpad Setup open over the editor: the touchpad's rows wait, so a
    /// finger drawing zones does not move the pointer or fire zone rows,
    /// whether or not the running preset is paused (it no longer is).
    private func touchpadSetupHolds(owner: String) -> Bool {
        guard editorOpen, Self.touchpadSetupOpen, touchpadRowOwners.contains(where: { owner.hasPrefix($0) }) else { return false }
        let group = owner.split(separator: ":", maxSplits: 1).first.flatMap { Int($0) } ?? pollingJoystickIndex
        return !controllerService.isSteamSlot(slotForGroup[group] ?? group)
    }

    private func touchpadHeldBack(owner: String) -> Bool {
        guard pointerWhileEditing, !pointerOnlyAtLockScreen, Self.touchpadSetupOpen,
              touchpadRowOwners.contains(where: { owner.hasPrefix($0) })
        else { return false }
        // A Steam Controller's trackpads are its pointer, and their rows
        // have no Touchpad Setup or zone drawing to protect: they pass, so
        // the controller can still reach Save and Cancel.
        let group = owner.split(separator: ":", maxSplits: 1).first.flatMap { Int($0) } ?? pollingJoystickIndex
        return !controllerService.isSteamSlot(slotForGroup[group] ?? group)
    }

    private static let pointerOutputTypes: Set<OutputType> = [.mouseButton, .mouseMotion, .mouseWheel, .mouseWheelStep, .mouseStep]

    /// Keys that move around and answer the editor: Escape, Return, Tab,
    /// Space, the arrows, and Shift (for Shift Tab). They pass while the
    /// editor is open, so a preset that works the Mac by keyboard
    /// navigation does not shut its user in the sheet.
    private static let editorSafeKeys: Set<Int> = [41, 40, 43, 44, 79, 80, 81, 82, 225, 229]

    /// What still goes out while outputs are held back: pointer outputs,
    /// and in the editor a row whose keys are all safe keys (a row with
    /// Command Tab keeps none of its keys, rather than sending a bare Tab).
    private func passingOutputs(_ outputs: [OutputAction]) -> [OutputAction] {
        let keysPass = safeKeysPass(outputs)
        return outputs.filter { Self.pointerOutputTypes.contains($0.type) || (keysPass && $0.type == .key) }
    }

    /// Whether a row's keys go out while the editor holds outputs back: it
    /// has keys, all of them safe. The keep set reads the same answer.
    private func safeKeysPass(_ outputs: [OutputAction]) -> Bool {
        pointerWhileEditing && !pointerOnlyAtLockScreen && Self.keysAllSafe(outputs)
    }

    static func keysAllSafe(_ outputs: [OutputAction]) -> Bool {
        let keys = outputs.filter { $0.type == .key }
        return !keys.isEmpty && keys.allSatisfy { editorSafeKeys.contains($0.keyCode ?? -1) }
    }

    /// Whether a preset has rows the editor lets through: a pointer row,
    /// a touchpad pointer row, or a row of only safe keys.
    static func suitsEditorPassthrough(_ preset: Preset) -> Bool {
        hasPointerOutputs(preset) || hasEditorSafeKeyRows(preset)
    }

    private func startRCN3IfNeeded() {
        if isRunning, suspendReasons.isEmpty, activePreset?.joysticks.contains(where: { $0.inputKind == .djiRCN3 }) == true {
            controllerService.rcn3.start()
        }
    }

    private func suspend(_ reason: String) {
        controllerService.rcn3.stop()
        let wasSuspended = !suspendReasons.isEmpty
        let wasPointerOnly = pointerOnlyAtLockScreen
        // A Play once chain running under Only in these apps stops at a
        // lock, sleep or user switch, and lets go of what it holds: the
        // early return below bumps no generation.
        if reason != Self.unlistedAppReason, macrosInFlight.contains(Self.editorPlayKey) {
            editorPlaybackWasCut = true
            macroCancelRequests.insert(Self.editorPlayKey)
            InputSimulator.shared.releaseOwners(withPrefix: Self.editorPlayKey)
            MIDIService.shared.releaseNotes(ownerPrefix: Self.editorPlayKey)
            releaseHeldLights(withPrefix: Self.editorPlayKey)
        }
        suspendReasons.insert(reason)
        suspendedSince[reason] = suspendedSince[reason] ?? Date()
        startReconcileTimer()
        // A second reason while the lock screen was letting the pointer
        // through (it locked, then slept): what the pointer rows hold goes.
        // Every edge answers lizard mode and the wheel: sleep then lock
        // left lizard on at the login window, typing into the password field.
        guard !wasSuspended || (wasPointerOnly && !pointerOnlyAtLockScreen) else {
            // The gate, then the lock: the pointer begins to pass here, as
            // at every other such edge, so a latch flipped or a chain
            // started under the gate (unseen there) must not go live at
            // the login window.
            if !wasPointerOnly, pointerOnlyAtLockScreen {
                engineGeneration &+= 1
                pitchAnchorReset = true
                MouseMotionPump.shared.setVelocity(x: 0, y: 0)
                MouseMotionPump.shared.setScrollVelocity(x: 0, y: 0)
                clearLatches()
            }
            applyBlockingPaused()
            applyScrollStyle()
            applyLizardMode()
            return
        }
        engineGeneration &+= 1   // in-flight macros, turbo and repeats stop
        driveProcessor.releaseAll()
        InputSimulator.shared.releaseAll()
        MIDIService.shared.releaseAllNotes()
        releaseHeldLights()
        MouseMotionPump.shared.setVelocity(x: 0, y: 0)
        MouseMotionPump.shared.setScrollVelocity(x: 0, y: 0)
        // Reset toggle latches and deferred tap/hold state so nothing
        // resolves against a press from before.
        clearLatches()
        // The virtual controllers rest now, not at the next poll: with the
        // latches cleared, a control still held when the Mac woke before a
        // poll ran stayed pressed with no row to let it go.
        if presetUsesVirtualPad { flushVirtualPad(blocked: true) }
        CursorGuardService.shared.setSuspended(true)
        applyBlockingPaused()
        if !debugLeavesVoice { VoicePhraseService.shared.setSuspended(true) }
        applyScrollStyle()
        applyLizardMode()
        // Under a pause the gate's lines are not logged, as its resumed line is not.
        if isRunning, reason != Self.unlistedAppReason || !outputsPaused { log("Outputs suspended: \(reason)") }
    }

    private func resume(_ reason: String) {
        suspendedSince[reason] = nil
        let wasPointerOnly = pointerOnlyAtLockScreen
        guard suspendReasons.remove(reason) != nil else { return }
        startRCN3IfNeeded()
        guard suspendReasons.isEmpty else {
            // Unlocked into an app the preset does not list: what the pointer
            // rows hold goes now, as their release would be dropped under
            // the gate and a click or drag lock stayed down in that app.
            if wasPointerOnly && !pointerOnlyAtLockScreen {
                engineGeneration &+= 1
                InputSimulator.shared.releaseAll()
                MouseMotionPump.shared.setVelocity(x: 0, y: 0)
                MouseMotionPump.shared.setScrollVelocity(x: 0, y: 0)
                clearLatches()
            }
            // Woken into the lock screen under the gate: the pointer begins
            // to pass, so a latch or chain made unseen under the gate must
            // not go live at the login window (suspend's twin).
            if !wasPointerOnly && pointerOnlyAtLockScreen {
                engineGeneration &+= 1
                pitchAnchorReset = true
                MouseMotionPump.shared.setVelocity(x: 0, y: 0)
                MouseMotionPump.shared.setScrollVelocity(x: 0, y: 0)
                clearLatches()
            }
            applyBlockingPaused()
            applyScrollStyle()
            applyLizardMode()
            return
        }
        reconcileTimer?.invalidate()
        reconcileTimer = nil
        pitchAnchorReset = true
        // Presses at the lock screen still ran the latch logic (a toggle
        // turbo row came back as a running auto-clicker), so the latches
        // and anything started in that time are cleared again. activeStates
        // is kept: it holds what is pressed right now, so an input held
        // through the unlock does not fire until it is let go and pressed.
        // Clicks pressed at the lock screen (a drag-lock toggle, an
        // auto-click mid-pulse) are let go too, or the button stayed down
        // with its latch cleared.
        engineGeneration &+= 1
        InputSimulator.shared.releaseAll()
        MouseMotionPump.shared.setVelocity(x: 0, y: 0)
        MouseMotionPump.shared.setScrollVelocity(x: 0, y: 0)
        clearLatches()
        CursorGuardService.shared.setSuspended(outputsBlocked)
        applyBlockingPaused()
        if !debugLeavesVoice { VoicePhraseService.shared.setSuspended(false) }
        applyScrollStyle()
        applyLizardMode()
        // Motion passed to a virtual controller has no input event of its
        // own to wake a resting poll.
        if virtualPassMotion { wakeForVirtualChange() }
        // Only in these apps lifting under a paused preset resumes nothing.
        if isRunning, !outputsPaused { log("Outputs resumed") }
    }

    /// Clears every press latch: toggles, turbo, tap and hold decisions,
    /// chords, repeats and macro bookkeeping. Called when outputs are
    /// paused or resumed and when the Mac sleeps, locks or wakes.
    private func clearLatches() {
        toggleStates.removeAll()
        turboPulseDown.removeAll()
        turboTimestamps.removeAll()
        turboCounts.removeAll()
        turboNextInterval.removeAll()
        deferredPressStart.removeAll()
        modifierKeyDownMark.removeAll()
        holdFired.removeAll()
        lastTapTime.removeAll()
        tapCount.removeAll()
        gestureRecognizers.removeAll()
        sequenceRecognizers.removeAll()
        keySequenceRecognizers.removeAll()
        keySequenceFiredUntil.removeAll()
        keySequenceLitUntil.removeAll()
        pendingSingleTapToken.removeAll()
        secondTapPressed.removeAll()
        repeatsInFlight.removeAll()
        macrosInFlight.removeAll()
        macroCancelRequests.removeAll()
        // Every edge that clears the latches (Pause, lock, sleep, the app
        // gate, a Scan, a forced release) also never sees a held Precision
        // While Held row's release.
        InputSimulator.shared.clearPrecision()
    }

    /// When each reason began, so a missed ending can be noticed.
    private var suspendedSince: [String: Date] = [:]
    private var reconcileTimer: Timer?

    private func startReconcileTimer() {
        guard reconcileTimer == nil else { return }
        reconcileTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.reconcileSuspendReasons() }
        }
        reconcileTimer?.tolerance = 0.5
    }

    /// The pairs of notifications are trusted, but not only: one missed
    /// unlock, wake or session return held every key back until relaunch.
    /// The real session state drops a reason that no longer holds. A reason
    /// is a few seconds old first, so a lock is not undone before the
    /// session itself says locked. Sleep has no state to read; a timer that
    /// still runs a minute after the Mac went to sleep means it is awake.
    func reconcileSuspendReasons() {
        guard !suspendReasons.isEmpty else {
            reconcileTimer?.invalidate(); reconcileTimer = nil
            return
        }
        let now = Date()
        func old(_ reason: String, _ seconds: TimeInterval) -> Bool {
            suspendedSince[reason].map { now.timeIntervalSince($0) > seconds } ?? true
        }
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        let onConsole = session?[kCGSessionOnConsoleKey as String] as? Bool ?? true
        let locked = session?["CGSSessionScreenIsLocked"] as? Bool ?? false
        if suspendReasons.contains("screen lock"), !locked, onConsole, old("screen lock", 3) {
            log("Outputs: the screen is unlocked, though no unlock notice arrived")
            resume("screen lock")
        }
        if suspendReasons.contains("user switch"), onConsole, old("user switch", 3) {
            log("Outputs: this session is back, though no notice arrived")
            resume("user switch")
        }
        if suspendReasons.contains("sleep"), old("sleep", 60) {
            log("Outputs: the Mac is awake, though no wake notice arrived")
            resume("sleep")
        }
    }

    private func installSleepWakeObservers() {
        let center = NSWorkspace.shared.notificationCenter
        // The wheel shaper and the key and button blocks leave InputConfig's
        // own windows alone.
        let selfFront = NSWorkspace.shared.frontmostApplication?.bundleIdentifier == Bundle.main.bundleIdentifier
        MouseWheelShaper.shared.setSelfInFront(selfFront)
        PointerSpeedShaper.shared.setSelfInFront(selfFront)
        ExternalInputDeviceService.shared.setSelfInFront(selfFront)
        center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            let bundleID = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
            MouseWheelShaper.shared.setSelfInFront(bundleID == Bundle.main.bundleIdentifier)
            PointerSpeedShaper.shared.setSelfInFront(bundleID == Bundle.main.bundleIdentifier)
            ExternalInputDeviceService.shared.setSelfInFront(bundleID == Bundle.main.bundleIdentifier)
            Task { @MainActor in self?.updateAppGate(frontmost: bundleID) }
        }
        let pairs: [(Notification.Name, Notification.Name, String)] = [
            (NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification, "sleep"),
            (NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification, "user switch"),
        ]
        for (off, on, reason) in pairs {
            center.addObserver(forName: off, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.suspend(reason) }
            }
            center.addObserver(forName: on, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    self?.resume(reason)
                    if reason == "sleep" { self?.controllerService.refreshControllers() }
                }
            }
        }
        let distributed = DistributedNotificationCenter.default()
        distributed.addObserver(forName: NSNotification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.suspend("screen lock") }
        }
        distributed.addObserver(forName: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.resume("screen lock")
                // No app activation need follow an unlock: the gate read
                // again, now and once the login window has gone.
                self?.updateAppGate()
                try? await Task.sleep(for: .seconds(1))
                self?.updateAppGate()
            }
        }
    }

    /// Drop cached active-input / toggle / turbo / macro state for any
    /// controller slot that has gone out of range whenever the controller set
    /// changes. Without this, a controller that disconnects mid-press leaves
    /// orphaned bindKeys in toggleStates + turboTimestamps + macrosInFlight;
    /// when the user reconnects to a different slot the same UUID is now under a
    /// fresh bindKey, but the OLD bindKey is still flagged "toggled on", which
    /// shows the binding as latched with no way to turn it off.
    ///
    /// This subscribes to GameControllerService.$connectedControllers rather
    /// than the raw GCControllerDidDisconnect notification. The notification
    /// fired concurrently with GameControllerService's own observer (which
    /// rebuilds connectedControllers and the virtual slots), so reading the slot
    /// count in the handler raced and could see a stale value. Delivered on the
    /// main runloop, the publisher fires AFTER the rebuild, so cleanup always
    /// sees the authoritative slot count. On a connect, only a group whose
    /// slot now holds a different controller is reset, and only its own
    /// outputs are let go. Storing the cancellable also fixes the previous fire-and-forget
    /// NotificationCenter observer, which was never removed.
    private func installControllerDisconnectObserver() {
        // Each also re-rates an idle poll: a pad arriving gives a poll that
        // had no timer (nothing to read) its idle timer back.
        controllerListSubscription = controllerService.$connectedControllers
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.cleanupAfterControllerDisconnect()
                self?.reRateIdlePoll()
            }
        // Raw HID pads come and go without touching connectedControllers
        // (a GameCube adapter port, a pad swapped on the same USB port).
        rawSlotSubscription = controllerService.$rawHIDGamepadSlots
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.cleanupAfterControllerDisconnect()
                self?.reRateIdlePoll()
            }
        // The Steam Controller's slot too: its disconnect touched neither
        // list, so a toggled key or auto-click on it kept going.
        steamSlotSubscription = controllerService.$steamControllerSlot
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.cleanupAfterControllerDisconnect()
                self?.reRateIdlePoll()
            }
        // A racing wheel read through GCRacingWheel the same way.
        racingWheelSlotSubscription = controllerService.$racingWheelSlots
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.cleanupAfterControllerDisconnect()
                self?.reRateIdlePoll()
            }
        ignoredSubscription = controllerService.$ignoredDevices
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.cleanupAfterControllerDisconnect()
            }
        // The wheel shaper's tap could not be made without Accessibility
        // and nothing else asks again, so a scroll-only preset stayed dead.
        accessibilitySubscription = AccessibilityPermissionService.shared.$isTrusted
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] trusted in
                self?.applyScrollStyle()
                // The virtual controllers macOS refused without it.
                if trusted { self?.makeMissingVirtualPads() }
            }
        // A re-zero (Quick Zero, the re-zero button, Motion Calibration)
        // restarts the tilt estimate, so the pointer's neutral moves with
        // it; keeping the old anchor made the pointer leap.
        rezeroObserver = NotificationCenter.default.addObserver(
            forName: GameControllerService.motionRezeroedNotification, object: nil, queue: .main
        ) { [weak self] note in
            let slot = note.userInfo?["slot"] as? Int
            MainActor.assumeIsolated { self?.reanchorMotion(slot: slot) }
        }
        // A tilt sign learned mid-use: anchor again where the pad is, with
        // no re-center, so the pointer does not leap by twice the tilt.
        holdSettingsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: nil
        ) { [weak self] _ in
            // Not queue: .main: a block observer on a queue makes the
            // writer wait for it, so the freeze watchdog's stamp from its
            // own queue waited on the hung main thread.
            DispatchQueue.main.async { self?.refreshHoldButtons() }
        }
        tiltSignObserver = NotificationCenter.default.addObserver(
            forName: GameControllerService.tiltSignLearnedNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.pitchAnchorReset = true }
        }
    }
    private var rezeroObserver: NSObjectProtocol?
    private var tiltSignObserver: NSObjectProtocol?

    /// Whether a slot that held nothing now holds a pad.
    nonisolated static func slotGained(old: [Int: String], new: [Int: String]) -> Bool {
        new.keys.contains { old[$0] == nil }
    }

    /// Wipe per-bindKey state for any controller slot whose index is
    /// now out of range. Re-runs after refreshControllers() so the
    /// connected-controllers count is up to date. Belt-and-suspenders:
    /// also release any keys / mouse buttons currently held - if the
    /// disconnect happened while a binding was firing a continuous
    /// output (mouse motion, scroll), the poll loop's next tick won't
    /// see the input as active and the release path normally clears
    /// it, but a stuck simulated key on disconnect is the kind of
    /// stuck-output bug that's hard to undo without a relaunch.
    private func cleanupAfterControllerDisconnect() {
        // Which controller holds each slot now. A slot whose controller left,
        // or was replaced by another, invalidates the state of every group
        // that reads it. Groups are compared by the slot they actually read,
        // not by their position: comparing a two-group preset's keyboard or
        // MIDI group against the controller count treated it as stale on
        // every refresh and released everything each time.
        var occupants: [Int: String] = [:]
        for slot in 0..<32 {
            // A pad switched off in the Live Visualizer counts as a change,
            // so its toggled keys, auto-clicks and notes are let go: it
            // reads idle from then on and could never turn them off.
            if let token = controllerService.occupantToken(forSlot: slot) {
                occupants[slot] = controllerService.isIgnored(slot: slot) ? token + "|off" : token
            }
        }
        let changedSlots = Set(slotOccupants.compactMap { slot, old in occupants[slot] != old ? slot : nil })
        let previousOccupants = slotOccupants
        slotOccupants = occupants
        // A pad that came back starts with its triggers off and its own
        // light, and any change to the list (a pad joining an empty slot
        // too) repaints every slot and sets the preset's Trigger feel
        // again: what a game sets next is sent again, not skipped as a
        // repeat.
        if !changedSlots.isEmpty || occupants != previousOccupants {
            virtualGameSent.removeAll()
            virtualGameLights.removeAll()
            // A pad that moved to another slot (a gap closed, a pad back in
            // its own slot) takes the light records with it, as the
            // controller service moves its own by pad: a held color is let
            // go, and a game's color put back, on the pad that has it now.
            // A pad that left takes its records away.
            func pad(_ token: String?) -> String? { token.map { $0.hasSuffix("|off") ? String($0.dropLast(4)) : $0 } }
            var slotOfPad: [String: Int] = [:]
            for (slot, token) in occupants { if let p = pad(token) { slotOfPad[p] = slot } }
            func moved(_ slot: Int) -> Int? {
                guard let before = previousOccupants[slot] else { return slot }
                return pad(before).flatMap { slotOfPad[$0] }
            }
            heldLights = heldLights.map { ($0.owner, $0.slots.compactMap(moved), $0.color) }
            virtualGameLitSlots = Set(virtualGameLitSlots.compactMap(moved))
            var claims: [Int: Bool] = [:]
            for (slot, kept) in lightRowOverGame { if let now = moved(slot) { claims[now] = kept } }
            // A kept or rainbow row still holds its pad.
            lightRowOverGame = claims.filter { $0.value }
        }
        // A game sends its color once: shown again on each player's pads
        // after a refresh's repaints (at once, 0.5 and 1.5 s), which come
        // with every list change, the same pads refreshed included.
        reshowGameLightsLater(after: 1.8)
        guard !changedSlots.isEmpty else {
            // A pad arriving in a slot that was empty changes no slot that
            // held one, but a group pinned to it by name is still on its
            // stand-in: the next poll works out the slots again, rather
            // than up to 60 polls later.
            if Self.slotGained(old: previousOccupants, new: occupants) { slotResolveTick = 60 }
            return
        }
        // A pad that came back is a new controller with a fresh tilt
        // estimate; the old anchor would make the pointer leap. Only when a
        // slot did change: dropping every anchor on each controller list
        // emission put every tilt pointer back on its neutral.
        pitchAnchorReset = true
        guard let preset = activePreset else { return }

        let controllerTypes: Set<InputType> = [.button, .axis, .hat, .touchpad, .touchpadRegion,
                                               .touchpadGesture, .motion, .stickRegion, .stickGesture, .buttonSequence]
        // A group is affected when the pad it reads is not the pad it read:
        // compared by occupant, not by slot number, so a pinned pad that
        // only moved to another slot (a second pad plugged in ahead of it)
        // keeps its toggles, held keys and running macros.
        let fresh = controllerService.effectiveSlots(for: preset.joysticks)
        let affected = preset.joysticks.indices.filter { g in
            let readsController = preset.joysticks[g].bindings.contains { controllerTypes.contains($0.input.type) }
            guard readsController else { return false }
            let before = previousOccupants[slotForGroup[g] ?? g]
            let now = occupants[fresh[g] ?? g]
            return before != now
        }
        // Pads moved between slots: the next poll works out again which
        // slot each group reads, rather than up to 60 polls later, when a
        // group would read whatever pad moved into its old number.
        slotResolveTick = 60
        // Drive follows its own slot, read even when no group's rows do:
        // a new device there starts from rest, not with the last one's
        // bipolar pedal or gear.
        if let drive = preset.driveConfig, drive.enabled,
           changedSlots.contains(drive.slot) || changedSlots.contains(driveReadSlot(drive, in: preset.joysticks)) {
            driveProcessor.releaseAll()
        }
        // Read the moved pads where they are now, from the next poll on.
        slotForGroup = fresh
        guard !affected.isEmpty else { return }
        for g in affected {
            activeStates[g] = nil
            rowActiveStates[g] = nil
            // A pad that left or came back starts its tilt angles from zero
            // again, so the level its grip rows measure from is taken anew.
            dropAnchors(group: g)
            let prefix = "\(g):"
            toggleStates = toggleStates.filter { !$0.key.hasPrefix(prefix) }
            turboTimestamps = turboTimestamps.filter { !$0.key.hasPrefix(prefix) }
            turboCounts = turboCounts.filter { !$0.key.hasPrefix(prefix) }
            turboNextInterval = turboNextInterval.filter { !$0.key.hasPrefix(prefix) }
            // A pulse mid-hold when the pad left is released by owner
            // below; its entry would send that release a second time.
            turboPulseDown = turboPulseDown.filter { !$0.key.hasPrefix(prefix) }
            // A Move pointer glide reads only the cancel flag. The next
            // press on the row clears it.
            macroCancelRequests.formUnion(macrosInFlight.filter { $0.hasPrefix(prefix) })
            macrosInFlight = macrosInFlight.filter { !$0.hasPrefix(prefix) }
            secondTapPressed = secondTapPressed.filter { !$0.hasPrefix(prefix) }
            lastTapTime = lastTapTime.filter { !$0.key.hasPrefix(prefix) }
            tapCount = tapCount.filter { !$0.key.hasPrefix(prefix) }
            pendingSingleTapToken = pendingSingleTapToken.filter { !$0.key.hasPrefix(prefix) }
            // Plain inputs a chord on this pad was keeping quiet.
            chordLatched[g] = nil
            // Running chains on these rows stop pressing (their press hop
            // checks the token), so a new press does not run a second chain.
            macroChainToken = macroChainToken.filter { !$0.key.hasPrefix(prefix) }
            // And repeat runs (repeatStep checks its entry before each press).
            repeatsInFlight = repeatsInFlight.filter { !$0.key.hasPrefix(prefix) }
        }
        // Let go of what the affected groups hold, and only that. Releasing
        // everything turned off every toggle and let go of keys and MIDI
        // notes on the other controllers too, whenever a pad connected and
        // shifted a slot.
        for g in affected {
            let prefix = "\(g):"
            InputSimulator.shared.releaseOwners(withPrefix: prefix)
            InputSimulator.shared.clearPrecision(ownerPrefix: prefix)
            releaseHeldLights(withPrefix: prefix)
            // The notes this group's rows hold, and no others.
            MIDIService.shared.releaseNotes(ownerPrefix: prefix)
            for row in preset.joysticks[g].bindings {
                for output in row.outputs + (row.holdOutputs ?? []) {
                    let ch = output.midiChannel ?? 1
                    switch output.type {
                    case .midiNote:
                        break   // released by owner above
                    // A bend or a held CC (sustain) goes back to rest too:
                    // its release edge can no longer come once the row's
                    // state is wiped, and the synth stayed detuned or held.
                    case .midiCC:
                        let rest = row.input.type == .axis && row.input.axisDirection == nil ? 64 : 0
                        MIDIService.shared.sendCC(controller: output.midiCCNumber ?? 1, value: rest, channel: ch)
                    case .midiPitchBend:
                        MIDIService.shared.sendPitchBend(value: 8192, channel: ch)
                    default:
                        break
                    }
                }
            }
            // Its virtual controls too: with the row's state wiped no
            // release comes, and a trigger or button held when the pad left
            // stayed held until the preset stopped.
            if presetUsesVirtualPad { releaseVirtualOwners(where: { $0.hasPrefix(prefix) }) }
            deferredPressStart = deferredPressStart.filter { !$0.key.hasPrefix(prefix) }
            modifierKeyDownMark = modifierKeyDownMark.filter { !$0.key.hasPrefix(prefix) }
            holdFired = holdFired.filter { !$0.hasPrefix(prefix) }
            lastTapTime = lastTapTime.filter { !$0.key.hasPrefix(prefix) }
            tapCount = tapCount.filter { !$0.key.hasPrefix(prefix) }
        }
    }

    // MARK: - Start / Stop

    /// A mouse row that blocks its button: the middle or a side button,
    /// pressed or double clicked, with "Block the button's own action" on.
    /// Mouse buttons arrive through one event tap that cannot tell mice
    /// apart, so only a row for any mouse (or that tap's own mouse) blocks;
    /// a row bound to one particular device never fires from the tap and
    /// must not silence every mouse.
    private static func blocksMouseButton(_ row: BindingModel) -> Bool {
        row.blockOriginal == true && row.input.type == .extMouse
            && [.button, .doubleClick].contains(row.input.extMouseKind ?? .button)
            && row.input.index >= 2
            && [nil, "any", ExternalInputDeviceService.builtInMouseID].contains(row.input.extDeviceID)
    }

    /// Per blocked mouse button, the held controls each blocking row waits
    /// for (its Second control). An empty list blocks whenever the preset
    /// runs; otherwise the button is held back only while that chord is held.
    static func mouseBlockChords(in preset: Preset) -> [Int: [[InputEvent]]] {
        var out: [Int: [[InputEvent]]] = [:]
        for group in preset.joysticks {
            for row in group.bindings {
                if blocksMouseButton(row) {
                    // A pad's or a screen's Second control cannot be read
                    // from the tap: the button blocks on every press, as 1.8.
                    out[row.input.index, default: []].append(chordIsReadable(row.modifiers) ? row.modifiers : [])
                }
                if row.blockHeldControls == true {
                    for m in row.modifiers where heldControlCanBlock(m) && m.type == .extMouse {
                        out[m.index, default: []].append([])
                    }
                }
            }
        }
        return out
    }

    /// A Second control the row can hold back from other apps: an ordinary
    /// key or a middle or side mouse button, on any keyboard or mouse.
    nonisolated static func heldControlCanBlock(_ m: InputEvent) -> Bool {
        switch m.type {
        case .extKey:
            return keyCanBlock(m.index)
                && [nil, "any", ExternalInputDeviceService.builtInKeyboardID].contains(m.extDeviceID)
        case .extMouse:
            return (m.extMouseKind ?? .button) == .button && m.index >= 2
                && [nil, "any", ExternalInputDeviceService.builtInMouseID].contains(m.extDeviceID)
        default:
            return false
        }
    }

    /// Whether the taps can tell a chord is held: only keys and mouse
    /// buttons can, so a key row's block waits on nothing else.
    nonisolated static func chordIsReadable(_ chord: [InputEvent]) -> Bool {
        chord.allSatisfy { $0.type == .extKey || $0.type == .extMouse }
    }

    /// Mouse buttons a preset asks to block.
    static func blockedMouseButtons(in preset: Preset) -> Set<Int> {
        Set(mouseBlockChords(in: preset).keys)
    }

    /// A key the tap can hold back: never a modifier (a lost Shift or
    /// Command takes the Mac's shortcuts with it) and never a key without a
    /// virtual key code (media, brightness, Globe), which macOS handles
    /// before any app. Nor Caps Lock: it arrives as a flags change, which
    /// the tap does not see.
    nonisolated static func keyCanBlock(_ code: Int) -> Bool {
        !(224...231).contains(code) && code != 57 && KeyCodeMap.hidToVirtualKeyCode[code] != nil
    }

    /// Per blocked key (HID code), the held controls each blocking row
    /// waits for. A key row on any keyboard (or the Mac's own) blocks its
    /// key; a key sequence row blocks every key in its sequence, since the
    /// tap cannot know a key starts the sequence until the next one comes.
    nonisolated static func keyBlockChords(in preset: Preset) -> [Int: [[InputEvent]]] {
        var out: [Int: [[InputEvent]]] = [:]
        for group in preset.joysticks {
            // A Second control the tap cannot read (a pad's button) never
            // arms: the editor hides Block there, and the key is not listed.
            for row in group.bindings where row.blockOriginal == true && chordIsReadable(row.modifiers) {
                let codes: [Int]
                switch row.input.type {
                case .extKey where [nil, "any", ExternalInputDeviceService.builtInKeyboardID].contains(row.input.extDeviceID):
                    codes = [row.input.index]
                case .keySequence:
                    codes = row.input.sequenceSteps ?? []
                default:
                    codes = []
                }
                // Keyed as the tap reads the key (KeyCodeMap.canonicalInputCode).
                for code in Set(codes.map(KeyCodeMap.canonicalInputCode)) where keyCanBlock(code) {
                    out[code, default: []].append(row.modifiers)
                }
            }
            // A held key blocked for its chord: every time, no condition.
            for row in group.bindings where row.blockHeldControls == true {
                for m in row.modifiers where heldControlCanBlock(m) && m.type == .extKey {
                    out[KeyCodeMap.canonicalInputCode(m.index), default: []].append([])
                }
            }
        }
        return out
    }

    /// Whether a row's key can be held back from the Mac: an ordinary key
    /// on any keyboard, or a key sequence with one, behind Second controls
    /// the tap can read. The row's own Block toggle and the editor's
    /// preset-wide one both go by this.
    nonisolated static func keyRowCanBlock(_ row: BindingModel) -> Bool {
        guard chordIsReadable(row.modifiers) else { return false }
        if row.input.type == .keySequence {
            return (row.input.sequenceSteps ?? []).contains(where: keyCanBlock)
        }
        return row.input.type == .extKey && keyCanBlock(row.input.index)
            && [nil, "any", ExternalInputDeviceService.builtInKeyboardID].contains(row.input.extDeviceID)
    }

    /// How many key rows of a preset can be blocked, and how many are.
    nonisolated static func keyBlockingCount(in preset: Preset) -> (can: Int, blocked: Int) {
        var can = 0, blocked = 0
        for group in preset.joysticks {
            for row in group.bindings where keyRowCanBlock(row) {
                can += 1
                if row.blockOriginal == true { blocked += 1 }
            }
        }
        return (can, blocked)
    }

    /// The preset with every key row that can be blocked set to block, or
    /// none of them.
    nonisolated static func settingKeyBlocking(_ on: Bool, in preset: Preset) -> Preset {
        var out = preset
        for g in out.joysticks.indices {
            for r in out.joysticks[g].bindings.indices where keyRowCanBlock(out.joysticks[g].bindings[r]) {
                out.joysticks[g].bindings[r].blockOriginal = on ? true : nil
            }
        }
        return out
    }

    /// The first row that sends Pause / Resume Outputs: a press of it
    /// lets blocked keys through to the Mac, and another blocks them again.
    static func pauseRow(in preset: Preset) -> (group: Int, row: Int)? {
        for (g, group) in preset.joysticks.enumerated() {
            if let r = group.bindings.firstIndex(where: { row in
                everyOutput(of: row).contains { $0.type == .appAction && ($0.appActionKind ?? .togglePauseOutputs) == .togglePauseOutputs }
            }) { return (g, r) }
        }
        return nil
    }

    /// The keys a new pause row is offered, in order: F8 to F12, which a
    /// game on a controller does not need.
    nonisolated static let pauseKeyChoices = [65, 66, 67, 68, 69]

    /// The first of those keys no row of the preset reads.
    nonisolated static func freePauseKey(in preset: Preset) -> Int? {
        var used: Set<Int> = []
        for group in preset.joysticks {
            for row in group.bindings {
                for event in [row.input] + row.modifiers where event.type == .extKey { used.insert(event.index) }
                if row.input.type == .keySequence { used.formUnion(row.input.sequenceSteps ?? []) }
            }
        }
        return pauseKeyChoices.first { !used.contains($0) }
    }

    /// The preset with a pause row added: Pause / Resume Outputs on a free
    /// key, blocked itself, first in the group that holds the first key
    /// row that can block and in that group's first section. Nil when the
    /// preset has no such row or no key is free.
    static func addingPauseRow(to preset: Preset, note: String) -> (preset: Preset, group: Int, rowID: UUID, key: Int)? {
        guard let g = preset.joysticks.firstIndex(where: { $0.bindings.contains(where: keyRowCanBlock) }),
              let key = freePauseKey(in: preset) else { return nil }
        var row = BindingModel(input: .extKey(hidCode: key),
                               outputs: [OutputAction(type: .appAction, appActionKind: .togglePauseOutputs)],
                               note: note)
        row.blockOriginal = true
        row.section = preset.joysticks[g].bindings.first?.section
        var out = preset
        out.joysticks[g].bindings.insert(row, at: 0)
        return (out, g, row.id, key)
    }

    /// Keys (HID codes) the preset's rows block the own action of.
    nonisolated static func blockedKeys(in preset: Preset) -> Set<Int> {
        Set(keyBlockChords(in: preset).keys)
    }

    /// Whether an output still runs while outputs are held back, read the
    /// way fireOutputs reads it: under a plain pause (the editor, the menu
    /// bar's Pause) every app action runs; suspended, only the ones that
    /// stop things, and under Only in these apps alone the preset switches
    /// and Open App and Open URL too. Motion On / Off and Precision While
    /// Held are the engine's own state and run under every hold; the motion
    /// holds count while pointer outputs pass.
    private func runsWhileHeldBack(_ output: OutputAction) -> Bool {
        let gateOnly = suspendReasons.count == 1 && suspendReasons.contains(Self.unlistedAppReason)
        switch output.type {
        case .appAction:
            let kind = output.appActionKind ?? .togglePauseOutputs
            if kind == .toggleMotion { return true }
            // Precision only scales the pointer, so it does nothing unless
            // the pointer is moving.
            if [.holdPrecision, .holdMuteMotion, .holdEnableMotion].contains(kind) { return pointerOnly }
            if suspendReasons.isEmpty { return true }
            return [.togglePauseOutputs, .deactivate, .emergencyStop].contains(kind)
                || (gateOnly && [.activatePreset, .nextPreset, .previousPreset].contains(kind))
        case .systemAction:
            return gateOnly && !outputsPaused && !editorScanGate && [.openApp, .openURL].contains(output.systemActionKind)
        default:
            return false
        }
    }

    /// Every output a row can send: its own, held, double and triple tap
    /// outputs, and what its macro's pressing steps press. A Wait, Move
    /// pointer or Wait for screen step keeps the action it had and sends
    /// none of it; a Move pointer step's glide is `macroMovesPointer`.
    nonisolated static func everyOutput(of row: BindingModel) -> [OutputAction] {
        row.outputs + (row.holdOutputs ?? []) + (row.doubleTapOutputs ?? []) + (row.tripleTapOutputs ?? [])
            + (row.macroSteps?.filter(\.presses).flatMap(\.pressedActions) ?? [])
    }

    /// Whether a row's macro moves the pointer with a Move pointer step.
    nonisolated static func macroMovesPointer(_ row: BindingModel) -> Bool {
        row.macroSteps?.contains { $0.eventKind == .moveTo } == true
    }

    /// Whether a row presses the Virtual Controller: an output, or a macro
    /// step that presses (a Wait, Move pointer or Wait for screen step keeps
    /// the control it had and presses nothing).
    nonisolated static func pressesVirtualController(_ row: BindingModel) -> Bool {
        let outputs = row.outputs + (row.holdOutputs ?? []) + (row.doubleTapOutputs ?? []) + (row.tripleTapOutputs ?? [])
        return outputs.contains { $0.type == .gameController }
            || row.macroSteps?.contains { $0.action.type == .gameController && ($0.eventKind ?? .tap).presses } == true
    }

    /// Hands the pause to the taps, with the blocked keys and buttons whose
    /// rows run anyway: left to pass, F5 on Pause or Resume Outputs reloaded
    /// the page each time it resumed, and a side button on it went Back. One
    /// rule with fireOutputs (runsWhileHeldBack, and the editor's safe-key
    /// pass), key sequence rows and every output list included. Per key the
    /// chords of the rows that run, so a plain W to Up Arrow still passes
    /// while Shift W to Pause keeps its block. The chords of rows that send
    /// pointer outputs are handed over too, per key and per button, held
    /// back only while the pointer passes: a plain W to E beside Shift W to
    /// a click still types in the app.
    private func applyBlockingPaused() {
        var running: [Int: [[InputEvent]]] = [:]
        var buttons: [Int: [[InputEvent]]] = [:]
        var pointerKeys: [Int: [[InputEvent]]] = [:]
        var pointerButtons: [Int: [[InputEvent]]] = [:]
        if outputsBlocked, let preset = activePreset {
            for group in preset.joysticks {
                for row in group.bindings {
                    let outputs = Self.everyOutput(of: row)
                    // The editor's safe-key pass goes by each list as it is
                    // fired, as fireOutputs does.
                    let runs = outputs.contains(where: runsWhileHeldBack)
                        || [row.outputs, row.holdOutputs ?? [], row.doubleTapOutputs ?? [], row.tripleTapOutputs ?? []].contains(where: safeKeysPass)
                        || (row.macroSteps ?? []).filter(\.presses).contains { safeKeysPass($0.pressedActions) }
                    let readable = Self.chordIsReadable(row.modifiers)
                    let pointer = outputs.contains { Self.pointerOutputTypes.contains($0.type) } || Self.macroMovesPointer(row)
                    if row.blockOriginal == true {
                        switch row.input.type {
                        case .extKey where readable:
                            // Keyed as the tap reads the key, like the block set.
                            let key = KeyCodeMap.canonicalInputCode(row.input.index)
                            if runs { running[key, default: []].append(row.modifiers) }
                            if pointer { pointerKeys[key, default: []].append(row.modifiers) }
                        case .keySequence where readable:
                            let keys = Set((row.input.sequenceSteps ?? []).map(KeyCodeMap.canonicalInputCode))
                            if runs { for code in keys { running[code, default: []].append(row.modifiers) } }
                            // Its keys are pointer keys too when it clicks.
                            if pointer { for code in keys { pointerKeys[code, default: []].append(row.modifiers) } }
                        case .extMouse where Self.blocksMouseButton(row):
                            // A pad's Second control cannot be read from the
                            // tap: kept on every press, as the block set does
                            // (mouseBlockChords), or a running row's button
                            // also went Back in the browser.
                            if runs { buttons[row.input.index, default: []].append(readable ? row.modifiers : []) }
                            if pointer { pointerButtons[row.input.index, default: []].append(readable ? row.modifiers : []) }
                        default:
                            break
                        }
                    }
                    // A held control the row blocks too stays blocked while
                    // the row runs: it also did its own action under a pause.
                    if row.blockHeldControls == true, runs || pointer {
                        for m in row.modifiers where Self.heldControlCanBlock(m) {
                            if m.type == .extKey {
                                let key = KeyCodeMap.canonicalInputCode(m.index)
                                if runs { running[key, default: []].append([]) }
                                if pointer { pointerKeys[key, default: []].append([]) }
                            } else if m.type == .extMouse {
                                if runs { buttons[m.index, default: []].append([]) }
                                if pointer { pointerButtons[m.index, default: []].append([]) }
                            }
                        }
                    }
                }
            }
        }
        ExternalInputDeviceService.shared.setBlockingPaused(outputsBlocked, keeping: running, buttons: buttons,
                                                            pointerKeys: pointerKeys, pointerButtons: pointerButtons)
        // The taps read these as values on their own thread: whether the
        // pointer passes, and what is held of the chords just handed over.
        ExternalInputDeviceService.shared.setPointerOutputsPassing(pointerOnly)
        refreshBlockChordHeld()
    }

    /// The key and button taps run on their own thread and cannot call in
    /// here: after each change to the external held state, the chord
    /// members they wait for are answered and handed over. The taps answer
    /// a key or button they saw go down or up themselves, at the event;
    /// this answer covers the rest (held since before the tap was made, or
    /// never seen by a tap). Nothing to do while no blocking row's chord has
    /// a held key or mouse input in it.
    private func refreshBlockChordHeld() {
        ExternalInputDeviceService.shared.updateHeldChordMembers { blockChordMemberHeld($0) }
    }

    /// Whether a chord's held control (not a modifier key, which the tap
    /// reads from the event's own flags) is down right now, for the key and
    /// button taps. Only keys and mouse buttons can be told from the tap;
    /// anything else reads as up, so the key keeps its own action rather
    /// than being lost on a guess.
    fileprivate func blockChordMemberHeld(_ input: InputEvent) -> Bool {
        switch input.type {
        case .extKey, .extMouse: return checkExternalInput(input)
        default: return false
        }
    }

    /// True when a blocking row for this mouse button sends a click,
    /// pointer move or scroll, which passes while outputs are paused.
    private static func mouseButtonRowSendsPointer(_ button: Int, in preset: Preset) -> Bool {
        preset.joysticks.contains { group in
            group.bindings.contains { row in
                blocksMouseButton(row) && row.input.index == button
                    // A click or a Move pointer step in its macro counts too.
                    && (everyOutput(of: row).contains { pointerOutputTypes.contains($0.type) } || macroMovesPointer(row))
            }
        }
    }

    /// Posted on the main thread when a preset starts or stops running.
    static let didStartNotification = Notification.Name("InputConfig.engine.didStart")
    static let didStopNotification = Notification.Name("InputConfig.engine.didStop")
    /// Posted when the running preset was saved with no rows left and
    /// stopped; the object is its id.
    static let stoppedEmptyPresetNotification = Notification.Name("InputConfig.engine.stoppedEmptyPreset")

    /// Settings' Speed times the preset's own multiplier, refreshed once
    /// per second rather than read through two published properties on
    /// every poll frame.
    private var pointerGain: Float {
        let now = CACurrentMediaTime()
        if now - pointerGainCheckedAt > 1 {
            pointerGainCheckedAt = now
            let global = Float(CursorGuardService.shared.sensitivityMultiplier)
            let preset = Float(activePreset?.automation.sensitivityMultiplier ?? 1)
            let g = global * preset
            // Held to what the sliders allow (Settings 0.1 to 5, the preset
            // 0.05 to 20): a huge finite value from a file trapped where
            // the scroll gain is rounded to an Int of lines. A stored zero
            // or negative value is the default 1, as main treats it, not
            // the floor of the clamp.
            pointerGainCache = g.isFinite && g > 0 ? min(100, max(0.005, g)) : 1
            let s = Float(activePreset?.automation.scrollMultiplier ?? 1)
            scrollGainCache = s.isFinite && s > 0 ? min(20, max(0.05, s)) : 1
        }
        return pointerGainCache
    }
    private var pointerGainCache: Float = 1
    /// The preset's Scroll speed, refreshed with pointerGain; read it after.
    private var scrollGainCache: Float = 1
    /// The edited preset's Scroll speed while its Play once chain runs. The
    /// poll cache above is refreshed only by a running preset, so a Scroll
    /// step played from the editor scrolled at the last running preset's
    /// speed, or 1 line per count when nothing had run. nil keeps the cache.
    private var editorScrollGain: Float?
    private var pointerGainCheckedAt: CFTimeInterval = 0

    /// Every input type the preset reads: each row's own input plus the
    /// controls it holds as a chord.
    private static func inputTypesUsed(by preset: Preset) -> Set<InputType> {
        var types = Set<InputType>()
        for group in preset.joysticks {
            for b in group.bindings {
                types.insert(b.input.type)
                for m in b.modifiers { types.insert(m.type) }
            }
        }
        return types
    }

    func start(with preset: Preset) {
        start(with: preset, isReload: false)
    }

    private func start(with preset: Preset, isReload: Bool) {
        // Decide first whether this preset can run at all. Everything below
        // touches live state (the region working sets, the chassis sensor,
        // the slot map), and doing that before this check meant activating
        // an empty preset while another was running replaced the running
        // preset's zones with nothing and left it dead.
        guard preset.isRunnable else { return }
        // A stale sleep, lock or user-switch reason is dropped here too:
        // starting a preset again is what a user tries first.
        reconcileSuspendReasons()
        CursorGuardService.shared.setSuspended(outputsBlocked)
        // Share, Create and Capture are taken from macOS only when a row
        // uses them (see GameControllerService.buttonsInUse).
        // The emergency-stop hold's buttons must arrive too, but macOS can
        // keep its own action on them (see emergencyButtons).
        // Through endRestartWatch, so the restart hold's extra decoding and
        // polling are let go too (they ran for the rest of the session).
        // First: it clears the hold's buttons while nothing runs, and run
        // after the line below it took them away for the whole run, so
        // macOS kept its screenshot gesture on Create.
        endRestartWatch()
        let allRows: [BindingModel] = preset.joysticks.flatMap(\.bindings)
        var inUse = Set(allRows.flatMap { [$0.input] + $0.modifiers }.filter { $0.type == .button }.map(\.index))
        // Buttons inside a sequence are in use too, so Share or Create in
        // one loses its system screenshot gesture like a bound button.
        for row in allRows where row.input.type == .buttonSequence {
            inUse.formUnion(row.input.sequenceSteps ?? [])
        }
        controllerService.buttonsInUse = inUse
        controllerService.emergencyButtons = holdButtons
        presetReadsSupplement = Self.wantsSupplement(buttonsRead: inUse, holdButtons: [])
        // A pause a row started belongs to that run: the next preset starts
        // live, or it sent nothing and nothing in it could resume.
        if !isReload, !editorOpen, outputsPaused { outputsPaused = false }
        // Motion starts on; the held gate follows the rows (a reload keeps
        // a Motion On / Off choice made with the old version).
        if !isReload { resetMotionSwitches(for: preset) } else {
            // By the group's id, not its number: a group deleted above it
            // moved the choice onto the wrong group.
            let old = activePreset?.joysticks ?? []
            let offIDs = Set(motionToggledOff.compactMap { old.indices.contains($0) ? old[$0].id : nil })
            resetMotionSwitches(for: preset)
            motionToggledOff = Set(preset.joysticks.indices.filter { offIDs.contains(preset.joysticks[$0].id) })
        }
        if !isReload { MIDIInputService.shared.clearMomentaryHits() }
        if !isReload {
            // Rating ask: counts real use, so the card only appears for
            // someone who has been running presets for a while.
            ReviewPromptService.shared.recordActivation()
            lastActivityAt = [:]
            activity(String(localized: "Started \u{201C}\(preset.shownName)\u{201D}"))
        }
        // Make start() idempotent. The "edit the currently-active preset"
        // path re-enters start() with no intervening stop(); without this,
        // reference-counted services (touchpad helper, cursor-region timer,
        // system-stats timer, external-input monitors) get retained again
        // and never balanced, leaking a live subprocess and timers, and
        // stale deferred-tap/toggle state carries into the reloaded preset.
        // It runs before any service is retained below: stop() releases
        // them, and a retain placed ahead of it was being released a few
        // lines later, which switched the chassis sensor off on every
        // re-activation.
        if isRunning { stop(isReload: isReload) }

        // This preset's touchpad, screen, and stick regions are the ones
        // the engine tests against from now on. Not while the editor holds
        // the working set: zones drawn there live only in the services until
        // Save, and a preset started meanwhile (auto-switch, a hotkey, the
        // menu bar) wiped them or had the editor save its own. The editor
        // hands the running preset its regions when it closes; its own live
        // reload has already taken the working set into the draft.
        if editorOpen, let owner = Preset.regionWorkingSetOwner, owner != preset.id || !isReload {
            ActivityLog.shared.info("Presets", "Kept the editor's zones in place; \(preset.shownName)'s load when the editor closes")
        } else if !quietRun {
            preset.applyRegionsToServices()
        }
        slotForGroup = [:]
        pitchAnchorReset = true
        loggedSlotRedirect = [:]
        // Every input a row listens to, including the controls it holds as
        // a chord. A row whose modifier is a MIDI note or a screen region
        // needs that service running as much as a row whose input is.
        let inputTypes = Self.inputTypesUsed(by: preset)
        // The Mac's own accelerometer streams at ~800 Hz, so only wake it when
        // this preset actually binds a chassis tap.
        if inputTypes.contains(.chassisTap) {
            ChassisTapService.shared.retain("engine")
        } else {
            ChassisTapService.shared.release("engine")
        }

        debugEnabled = UserDefaults.standard.bool(forKey: Self.debugLogDefaultsKey)
        if debugSettingObserver == nil {
            debugSettingObserver = NotificationCenter.default.addObserver(
                forName: UserDefaults.didChangeNotification, object: nil, queue: nil
            ) { [weak self] _ in
                // Off the writer's thread without making it wait; see above.
                DispatchQueue.main.async {
                    self?.debugEnabled = UserDefaults.standard.bool(forKey: Self.debugLogDefaultsKey)
                }
            }
        }

        activePreset = preset
        applyBlockingPaused()
        // Chords first, so the taps never read a new key with an old chord,
        // and what is held of them with them.
        ExternalInputDeviceService.shared.setBlockChords(keys: Self.keyBlockChords(in: preset),
                                                         buttons: Self.mouseBlockChords(in: preset))
        refreshBlockChordHeld()
        let blocked = Self.blockedMouseButtons(in: preset)
        ExternalInputDeviceService.shared.setBlockedMouseButtons(
            blocked, pointerRows: blocked.filter { Self.mouseButtonRowSendsPointer($0, in: preset) })
        ExternalInputDeviceService.shared.setBlockedKeys(Self.blockedKeys(in: preset))
        // The 30 Hz snapshot loop feeds the touchpad of pads macOS gives no
        // typed Sony class; the engine reads everything else itself. Kept
        // off otherwise, so a running preset does not wake the app 30 more
        // times a second for nothing.
        // Motion presets keep it too: the controller re-zero button chosen
        // in Motion Calibration is handled in the same loop.
        // And a preset that passes a pad's motion and touchpad to its
        // virtual controller: a DualSense reports no motion until its
        // sensors are switched on, which this keeps.
        if inputTypes.contains(.touchpad) || inputTypes.contains(.touchpadRegion)
            || inputTypes.contains(.touchpadGesture) || inputTypes.contains(.motion)
            || Self.passesVirtualMotion(preset) {
            controllerService.retainLiveInput("engine")
        } else {
            controllerService.releaseLiveInput("engine")
        }
        if !quietRun { NotificationCenter.default.post(name: Self.didStartNotification, object: nil) }
        pointerGainCheckedAt = 0   // pick up this preset's Speed at once
        let selfMods = Self.selfModifierRows(preset.joysticks)
        pollJoysticks = selfMods.groups
        pollTable = Self.buildPollTable(for: pollJoysticks)
        // Touchpad rows stay paused in the editor, but the preset's other
        // pointer rows pass: Touchpad Mouse's Cross and Circle clicks were
        // paused too, and a controller-only user could not reach Save.
        presetSuitsEditorPassthrough = Self.suitsEditorPassthrough(preset)
        // The taps' copy of the pointer passthrough, with this preset's own.
        ExternalInputDeviceService.shared.setPointerOutputsPassing(pointerOnly)
        touchpadRowOwners = Set(preset.joysticks.enumerated().flatMap { j, group in
            // Zone rows too: a finger checking a zone in Touchpad Setup
            // fired the row's key into the app in front.
            group.bindings.filter { [.touchpad, .touchpadGesture, .touchpadRegion].contains($0.input.type) }
                .map { "\(j):\($0.id.uuidString)" }
        })
        // The Steam Controller's own mouse and keys go off while a preset
        // runs and sends something, as Help says. Set on every start, reloads
        // included, by the same rule as pausing: a preset switch or an edit
        // while paused turned them off with nothing sent in their place.
        applyLizardMode(starting: true)
        selfModifierByRow = selfMods.dropped
        // Rows' inputs and their chords' held controls: a Shift held as a
        // chord's layer key is not passed on to the chord's own keys.
        let rows: [BindingModel] = preset.joysticks.flatMap { $0.bindings }
        let readKeys: [InputEvent] = rows.flatMap { row -> [InputEvent] in [row.input] + row.modifiers }
        InputSimulator.shared.inputModifierCodes = Set(readKeys
            .filter { $0.type == .extKey && (224...231).contains($0.index) }.map(\.index))
        pollDriveConfig = preset.driveConfig
        // The voice a Speak row will use is resolved now, off the poll loop.
        if rows.contains(where: { $0.speechEnabled == true }) { FeedbackService.shared.prepareSpeech() }
        isRunning = true
        startRCN3IfNeeded()
        startVirtualPad(for: preset, isReload: isReload)
        // The DualSense stream, on the same main turn the didStart observer
        // used to ask for it.
        updateSupplementWanted()
        engineGeneration &+= 1
        activeStates.removeAll()
        rowActiveStates.removeAll()
        armedAppActionRows.removeAll()
        holdBackHeldRows()
        activeInputs.removeAll()
        toggleStates.removeAll()
        turboTimestamps.removeAll()
        turboPulseDown.removeAll()
        turboCounts.removeAll()
        turboNextInterval.removeAll()
        macrosInFlight.removeAll()
        // Per-session state that used to survive start() and stop(). A
        // holdFired entry left over from the previous run swallowed the next
        // tap and sent a phantom key-up; a stale chord key kept
        // edge-detecting an edited chord under its old key forever (the
        // row table above is built new on every start).
        deferredPressStart.removeAll()
        modifierKeyDownMark.removeAll()
        holdFired.removeAll()
        lastTapTime.removeAll()
        tapCount.removeAll()
        gestureRecognizers.removeAll()
        sequenceRecognizers.removeAll()
        keySequenceRecognizers.removeAll()
        keySequenceFiredUntil.removeAll()
        keySequenceLitUntil.removeAll()
        secondTapPressed.removeAll()
        pendingSingleTapToken.removeAll()
        chordLatched.removeAll()
        repeatsInFlight.removeAll()
        macroCancelRequests.removeAll()
        lastSlotState.removeAll()
        debugLineCount = 0

        for i in preset.joysticks.indices {
            activeStates[i] = Set<String>()
        }

        if !isReload { StatsService.shared.engineStarted(presetName: preset.name) }
        log("Engine started with preset: \(preset.name)")
        log("Joysticks: \(preset.joysticks.count), Total bindings: \(preset.joysticks.flatMap(\.bindings).count)")
        log("Connected controllers: \(controllerService.connectedControllers.count)")

        // Hold the touchpad only when the preset uses touchpad inputs, so its
        // touch state is reset when the preset stops.
        let usesTouchpad = inputTypes.contains(.touchpad) || inputTypes.contains(.touchpadRegion)
            || inputTypes.contains(.touchpadGesture)
        if usesTouchpad {
            TouchpadService.shared.retain()
            TouchpadService.second.retain()
            TouchpadService.steamRight.retain()
            // A view that already held the pad (the Live Visualizer, the
            // Touchpad Regions sheet) kept the motion swiped while no
            // preset ran: drained here, or it goes out as one jump on the
            // first poll.
            TouchpadService.shared.endFrame()
            TouchpadService.second.endFrame()
            TouchpadService.steamRight.endFrame()
            usesTouchpadInput = true
            log("Touchpad input enabled")
        } else {
            usesTouchpadInput = false
        }

        // Cursor-region bindings read the live cursor position. That used
        // to arrive via the system event tap; it now comes from a
        // permission-free NSEvent.mouseLocation poll owned by
        // CursorRegionService. Only start it when the preset actually
        // uses a cursor region, and balance it in stop().
        let usesCursorRegion = inputTypes.contains(.cursorRegion)
        if usesCursorRegion {
            CursorRegionService.shared.beginTracking()
            usesCursorRegionInput = true
            log("Cursor region tracking enabled")
        } else {
            usesCursorRegionInput = false
        }
        // Screen color rows sample the display while the preset runs. The
        // service says once in the log when Screen Recording is not allowed.
        // A macro that waits for a screen color or text needs the watches
        // read while the preset runs, whether or not a row reads them.
        let macroWaits = preset.joysticks.flatMap(\.bindings).contains { row in
            (row.macroSteps ?? []).contains { $0.eventKind == .waitFor }
        }
        // What the reload's stop kept running stays on through the edit,
        // the microphone and the display list included.
        let carried = carriedTrackers
        carriedTrackers = (false, false, false)
        usesScreenPixelInput = inputTypes.contains(.screenPixel) || macroWaits
        if usesScreenPixelInput {
            if !carried.pixel { ScreenPixelService.shared.beginTracking() }
            log("Screen color sampling enabled")
        } else if carried.pixel {
            ScreenPixelService.shared.endTracking()
        }
        usesScreenTextInput = inputTypes.contains(.screenText) || macroWaits
        if usesScreenTextInput {
            if !carried.text { ScreenTextService.shared.beginTracking() }
            log("Screen text reading enabled")
        } else if carried.text {
            ScreenTextService.shared.endTracking()
        }
        if macroWaits { log("Screen watches read for a macro's Wait for screen steps") }
        usesVoicePhraseInput = inputTypes.contains(.voicePhrase)
        if usesVoicePhraseInput {
            if !carried.voice { VoicePhraseService.shared.beginTracking() }
            log("Voice phrase listening enabled")
        } else if carried.voice {
            VoicePhraseService.shared.endTracking()
        }

        for (i, ctrl) in controllerService.connectedControllers.enumerated() {
            log("  Controller \(i): \(ctrl.vendorName ?? "Unknown"), hasExtendedGamepad: \(ctrl.extendedGamepad != nil)")
        }

        // Open the MIDI input port when this preset binds anything to a
        // MIDI message, so a keyboard / pad controller is live the moment
        // the preset activates. Cheap to leave open, but there is no
        // reason to hold a CoreMIDI client for presets that never use it.
        let usesMIDIInput = inputTypes.contains(.midi)
        if usesMIDIInput {
            // The client is opened at launch for the whole session (the
            // device list and the visualizer's MIDI view read it too), so
            // this only reconnects sources; nothing to close on stop.
            MIDIInputService.shared.start()
            log("MIDI input opened for this preset")
        }

        // Fader (absolute volume) engagement resets on every activation:
        // the volume must never jump to wherever a knob happens to be
        // sitting. Each fader binding re-arms below by observing its
        // control's resting position and engaging only once the user
        // actually moves it.
        faderBaseline.removeAll()
        faderEngaged.removeAll()

        // Push the preset's light-bar override (if any) so every
        // light-capable controller flashes the preset's color while it's
        // active. We apply temporarily - the slot's stored default color is
        // untouched, so revert in stop() simply re-asserts it.
        #if DEBUG
        controllerService.debugTempLightLog.append(
            "start override=\(preset.lightBarColor.map { "(\($0.r),\($0.g),\($0.b))" } ?? "nil") "
            + "slots=\(Array(controllerService.controllerDetails.keys).sorted()) "
            + "hasLight=\(controllerService.controllerDetails.mapValues { $0.hasLight })")
        #endif
        if preset.lightBarRainbow == true {
            // The preset's rainbow, at its own speed, until stop() reverts it.
            let bri: UInt8? = preset.lightBarBrightness.map { UInt8(max(0, min(2, $0))) }
            controllerService.applyPresetRainbow(speed: preset.lightBarRainbowSpeed ?? 1, brightness: bri)
            log("Applied preset light-bar rainbow")
        } else if let override = preset.lightBarColor {
            // Handed over as the standing override rather than written once:
            // a controller that connects later, or reconnects, then lands on
            // the preset's color instead of the slot default.
            let bri: UInt8? = preset.lightBarBrightness.map { UInt8(max(0, min(2, $0))) }
            controllerService.applyPresetLight(
                red: override.floatR, green: override.floatG,
                blue: override.floatB, brightness: bri)
            log("Applied preset light-bar override (\(override.r),\(override.g),\(override.b))")
        }
        let feelL = preset.triggerFeelLeft ?? 0, feelR = preset.triggerFeelRight ?? 0
        if feelL > 0 || feelR > 0 {
            controllerService.applyPresetTriggerFeel(left: feelL, right: feelR)
            log("Applied preset trigger feel L\(feelL) R\(feelR)")
        }

        // Polling rate is configurable from Settings → General → Polling Rate.
        // Default 120 Hz balances latency vs. UI cost; 240 doubles latency
        // headroom but cascades twice as many @Published mirror writes, so
        // the editor sheet can hitch. 60 cuts CPU in half but feels laggy
        // for fast-twitch inputs. Stored in UserDefaults so it persists.
        dpadOneWay = preset.automation.dpadOneDirection == true
        dpadHeldAxis.removeAll()
        // MIDI too: its input wakes the poll the moment a message arrives.
        // Keys, key sequences and mouse buttons too: their events wake it
        // from the subscription below. Not the mouse's moves and wheel,
        // which rows read as what piled up since the last poll.
        let eventFed: Set<InputType> = [.button, .axis, .hat, .midi, .extKey, .keySequence, .extMouse]
        let readsMouseDeltas = preset.joysticks.contains { group in
            group.bindings.contains { row in
                ([row.input] + row.modifiers).contains {
                    $0.type == .extMouse && [.moveX, .moveY, .scrollX, .scrollY].contains($0.extMouseKind ?? .button)
                }
            }
        }
        idleEligible = inputTypes.isSubset(of: eventFed) && !readsMouseDeltas && preset.driveConfig?.enabled != true
        idleReadsPads = inputTypes.contains { !Self.readsNoSlot($0) }
        idlePolling = false
        lastInputChangeAt = CACurrentMediaTime()
        // Only a preset that reads a pad: one on keys or MIDI alone was woken
        // to the full rate by every press on a controller used in a game.
        controllerService.onInputActivity = idleEligible && idleReadsPads ? { [weak self] in self?.noteInputActivity() } : nil
        // Raw HID pads, the Steam Controller and wheels: the same wake, sent
        // to main by DirectPadActivity from whichever thread read the report.
        if idleEligible && idleReadsPads {
            DirectPadActivity.shared.setWake { [weak self] in self?.noteInputActivity() }
        } else {
            DirectPadActivity.shared.setWake(nil)
        }
        MIDIInputService.shared.setActivityHandler(idleEligible && inputTypes.contains(.midi)
            ? { [weak self] in MainActor.assumeIsolated { self?.noteInputActivity() } } : nil)
        // Retained before the poll timer's rate is chosen, so the power
        // source is already known: the first preset of a session ran at
        // the AC rate on battery until the next plug or unplug.
        if !holdsSystemStats {
            SystemStatsService.shared.retain()
            holdsSystemStats = true
        }
        installPollTimer()
        // The pump is a 125 Hz strict timer; it only runs for a preset that
        // can move the pointer or scroll. Every other service here is gated
        // on use, and this one was the exception: four keyboard bindings
        // paid for 125 wakeups a second they never used.
        let movesPointer = preset.joysticks.contains { group in
            group.bindings.contains { row in
                (row.outputs + (row.holdOutputs ?? []) + (row.doubleTapOutputs ?? []) + (row.tripleTapOutputs ?? [])).contains {
                    $0.type == .mouseMotion || $0.type == .mouseWheel || $0.type == .mouseWheelStep || $0.type == .mouseStep
                }
            }
        } || preset.driveConfig?.enabled == true
        if movesPointer { MouseMotionPump.shared.start() }

        // Per-preset automation: apply CursorGuard overrides + auto-
        // launch any app the preset names. Applied BEFORE the cursor-
        // guard engine flag flips so the new settings are already in
        // place when the service activates.
        CursorGuardService.shared.applyPresetOverride(preset.automation)
        if !isReload { applyPresetAutoLaunch(preset.automation) }

        // Let the cursor-guard service know the engine is up so it can
        // hide the system cursor / start its recenter loop if the user
        // enabled those toggles.
        CursorGuardService.shared.engineDidChangeState(running: true)
        updateAppGate()

        // Watch power-source transitions so applyPollRate() runs
        // exactly once per plug / unplug when the user has enabled
        // "Auto-switch on power source" in Settings. Retain the
        // SystemStatsService poll timer for the duration so the
        // source field is actually being updated.
        lastSeenPowerSource = SystemStatsService.shared.power.source
        powerSourceSubscription = SystemStatsService.shared.$power
            .map(\.source)
            .removeDuplicates()
            .sink { [weak self] newSource in
                guard let self = self else { return }
                let auto = UserDefaults.standard
                    .bool(forKey: "InputConfig.autoPollHzByPower")
                // Remembered with the switch off too: a later plug back to the
                // remembered source was taken for no change and ignored.
                let changed = newSource != self.lastSeenPowerSource
                self.lastSeenPowerSource = newSource
                guard auto, changed else { return }
                // On the next turn: @Published sends before it stores, so the
                // rate read the old source and ran AC's rate on battery.
                DispatchQueue.main.async { [weak self] in self?.applyPollRate() }
            }

        // Subscribe to external keyboard / mouse events for the lifetime of
        // this preset. Both paths ride only on the approved Accessibility
        // permission (mouse via a listen-only CGEventTap, keyboard via NSEvent
        // monitors); neither uses Input Monitoring. Our own posted output
        // events carry an own-event marker, so they are filtered out and
        // cannot loop back in as input.
        let usesExtMouse = inputTypes.contains(.extMouse)
        let usesExtKey = inputTypes.contains(.extKey) || inputTypes.contains(.keySequence)
        keySequenceRows = preset.joysticks.flatMap(\.bindings)
            .filter { $0.input.type == .keySequence && !($0.input.sequenceSteps ?? []).isEmpty }
            .map { ($0.id, $0.input.serialized, ($0.input.sequenceSteps ?? []).map(KeyCodeMap.canonicalInputCode), max(150, min(3000, $0.gestureWindowMs ?? 600))) }
        if usesExtMouse || usesExtKey {
            externalEventSubscription = ExternalInputDeviceService.shared.events
                .receive(on: DispatchQueue.main)
                .sink { [weak self] event in
                    guard let self else { return }
                    self.ingestExternalEvent(event)
                    // A resting preset wakes on a key or button here, as a
                    // pad's change callback wakes it, and polls at once, so
                    // a tap between two slow polls is seen. After the state
                    // is in, never from inside a poll (the held-back
                    // releases a poll replays come through ingest alone).
                    if self.idleEligible, Self.wakesRestingPoll(event) { self.noteInputActivity() }
                }
            // Hold only what the preset actually needs; the visualizer and
            // the editor's Scan hold their own, so stopping the engine
            // never pulls a monitor out from under them.
            let readsMovement = preset.joysticks.contains { $0.bindings.contains {
                $0.input.type == .extMouse && [.moveX, .moveY].contains($0.input.extMouseKind ?? .button)
            } }
            ExternalInputDeviceService.shared.retain("engine", mouse: usesExtMouse, keyboard: usesExtKey,
                                                     movement: readsMovement)
            if usesExtMouse { log("External mouse input enabled") }
            if usesExtKey { log("External keyboard input enabled") }
        }

    }

    /// (Re-)installs the controller poll timer using the current
    /// `InputConfig.pollHz` UserDefaults value. Called from start()
    /// during initial install and from `applyPollRate()` when the user
    /// changes the rate in Settings while the engine is already
    /// running. Clamped to [30, 240] to keep CPU sane.
    func installPollTimer() {
        pollTimer?.invalidate()
        let fullHz = resolveEffectivePollHz()
        // Idle polling is not shown as the engine's rate: it is the same
        // setting, only resting until the controller is touched.
        let pollHz = idlePolling ? idlePollRate(fullHz: fullHz) : fullHz
        installedPollHz = pollHz
        guard pollHz > 0 else {
            // Resting with nothing to read: no timer at all until a wake
            // (noteInputActivity) or a re-rate (reRateIdlePoll).
            if currentPollHz != fullHz { currentPollHz = fullHz }
            pollTimer = nil
            return
        }
        let pollInterval: TimeInterval = 1.0 / Double(pollHz)
        MouseMotionPump.shared.setPollInterval(pollInterval)
        // Only on a change: @Published fires on every assignment, and this
        // runs on each idle step-down and wake (every tap on a resting pad),
        // re-rendering ContentView and the visualizer twice per tap for a
        // value that had not moved.
        if currentPollHz != fullHz { currentPollHz = fullHz }
        let t = Timer.scheduledTimer(withTimeInterval: pollInterval, repeats: true) { [weak self] _ in
            // Fires on RunLoop.main (main thread = main actor). Run inline
            // rather than spawning a Task per tick (an allocation + actor hop
            // up to 240x/second) for identical behavior.
            MainActor.assumeIsolated {
                self?.pollControllers()
            }
        }
        pollTimer = t
        RunLoop.main.add(t, forMode: .common)
    }

    /// Reads UserDefaults and decides what rate the engine should
    /// actually run at right now. When auto-switching is off, returns
    /// the saved `pollHz`. When on, returns the battery rate if the
    /// Mac is currently on battery (per SystemStatsService.power.source),
    /// else the AC rate. Clamped to [30, 240].
    /// Poll rate while an editor sheet has outputs paused. Nothing can fire
    /// at all in that state, so 120 Hz is pure waste: it was the single
    /// biggest main-thread cost measured while scrolling the binding editor.
    /// Not zero, because the controller's emergency-stop hold is checked in
    /// the same loop and has to stay responsive; a 2-second hold is still
    /// sampled 30 times at this rate.
    private static let pausedPollHz = 15

    private func resolveEffectivePollHz() -> Int {
        // The slow rate is for an open editor only: a pause from the menu bar
        // or a Pause / Resume row kept polling at 15 Hz, and a quick tap of
        // that row to resume fell between two samples.
        outputsPaused && editorOpen && !editorPassthroughApplies ? Self.pausedPollHz : Self.configuredPollHz()
    }

    /// The rate the settings ask for right now, the one place it is worked
    /// out: Settings shows this, and the engine runs at it. The AC rate
    /// falls back to the single `pollHz` when it was never set.
    static func configuredPollHz() -> Int {
        let defaults = UserDefaults.standard
        let autoSwitch = defaults.bool(forKey: "InputConfig.autoPollHzByPower")
        let fallback = defaults.object(forKey: "InputConfig.pollHz") as? Int ?? 120
        let rate: Int
        if autoSwitch {
            let acRate = defaults.object(forKey: "InputConfig.pollHzOnAC") as? Int ?? fallback
            let battRate = defaults.object(forKey: "InputConfig.pollHzOnBattery") as? Int ?? 60
            let source = (SystemStatsService.shared.power.source ?? "").lowercased()
            rate = source.contains("battery") ? battRate : acRate
        } else {
            rate = fallback
        }
        return max(30, min(240, rate))
    }

    /// Re-read the poll-rate setting from UserDefaults and rebuild the
    /// timer in place. Safe to call from a SwiftUI `.onChange` while
    /// the engine is running - the only externally visible effect is a
    /// brief one-tick gap while the old timer is torn down and the new
    /// one starts.
    func applyPollRate() {
        guard isRunning else {
            // Engine isn't running - just bump the cached rate so the
            // settings UI's "current rate" label updates immediately.
            currentPollHz = Self.configuredPollHz()
            return
        }
        let oldHz = currentPollHz
        installPollTimer()
        log("Poll rate live-updated: \(oldHz) Hz → \(currentPollHz) Hz")
    }

    /// Open the application the preset names, if any. Accepts a posix
    /// path ("/Applications/Steam.app") or a bundle identifier
    /// ("com.valvesoftware.steam"). Empty string = no-op. Optionally
    /// follows the path with `NSWorkspace.open(url:)` on a non-empty
    /// launchURL so a preset can deep-link to a specific game via a
    /// steam:// or itch:// scheme.
    private func applyPresetAutoLaunch(_ automation: PresetAutomation) {
        #if DEBUG
        if TestCapture.active { TestCapture.note("autolaunch \(automation.launchAppPath) \(automation.launchURL)"); return }
        #endif
        let trimmedApp = automation.launchAppPath
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedApp.isEmpty {
            let ws = NSWorkspace.shared
            let config = NSWorkspace.OpenConfiguration()
            config.activates = automation.launchInBackground != true
            if trimmedApp.hasPrefix("/") {
                // Apple's own apps live in /System/Applications: a preset made
                // before 1.9 named /Applications/Mail.app, which opened nothing.
                var path = trimmedApp
                let fm = FileManager.default
                if !fm.fileExists(atPath: path), path.hasPrefix("/Applications/"),
                   fm.fileExists(atPath: "/System" + path) {
                    path = "/System" + path
                }
                if fm.fileExists(atPath: path) {
                    let shown = path
                    ws.openApplication(at: URL(fileURLWithPath: path), configuration: config) { _, error in
                        guard let error else { return }
                        let line = "Preset auto-launch: couldn't open \(shown): \(error.localizedDescription)"
                        DispatchQueue.main.async { MappingEngine.current?.log(line) }
                    }
                } else {
                    log("Preset auto-launch: \(path) is not on this Mac")
                }
            } else if let url = ws.urlForApplication(withBundleIdentifier: trimmedApp) {
                ws.openApplication(at: url, configuration: config, completionHandler: nil)
            } else {
                log("Preset auto-launch: couldn't resolve \(trimmedApp)")
            }
        }
        let trimmedURL = automation.launchURL
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedURL.isEmpty, let url = URL(string: trimmedURL) {
            if SystemActionService.opensLink(url) {
                let config = NSWorkspace.OpenConfiguration()
                config.activates = automation.launchInBackground != true
                NSWorkspace.shared.open(url, configuration: config, completionHandler: nil)
            } else {
                log("Preset auto-launch: \(url.scheme ?? "this kind of") links are not opened")
            }
        }
    }

    func stop() {
        stop(isReload: false)
    }

    private func stop(isReload: Bool) {
        // A Precision While Held row held as the preset stops, or as it
        // reloads, never sees its release.
        InputSimulator.shared.clearPrecision()
        // A reload puts the preset's own trigger feel and light back on the
        // pads; what a game sets afterwards is sent again, not skipped as
        // a repeat of what it set before.
        if isReload {
            virtualGameSent.removeAll()
            virtualGameLights.removeAll()
            lightRowOverGame.removeAll()
        }
        if !isReload, isRunning, !stopLineWritten, let name = activePreset?.shownName { activity(String(localized: "Stopped \u{201C}\(name)\u{201D}")) }
        idlePolling = false
        idleEligible = false
        // The hold's buttons stay with the app while the restart hold is
        // armed (a second stop with nothing running), or macOS took Create.
        if !isReload { controllerService.buttonsInUse = []; controllerService.emergencyButtons = restartWatch != nil ? holdButtons : [] }
        controllerService.onInputActivity = nil
        DirectPadActivity.shared.reset()
        directPadSources = []
        readsRacingWheel = false
        MIDIInputService.shared.setActivityHandler(nil)
        controllerService.touchpadSourceSlot = nil
        controllerService.touchpadSecondSourceSlot = nil
        controllerService.touchpadSteamSourceSlot = nil
        secondTouchGroups = nil
        steamTouchGroups = nil
        motionRecenter = nil
        groupAnchorResets.removeAll()
        MouseMotionPump.shared.stop()
        smoothedAxes.removeAll()
        smoothedAt.removeAll()
        smoothedPoll.removeAll()
        rampStart.removeAll()
        lastFrameTime = 0
        ChassisTapService.shared.release("engine")
        if !isReload { StatsService.shared.engineStopped() }
        // The pen as the tablet last said: a pen hovering at Stop read as in
        // range at the next start and held its row's key by itself.
        if !isReload {
            externalPen = (pressure: 0, tiltX: 0, tiltY: 0, buttons: 0, inRange: false, eraser: false)
            externalPressure = 0
            externalPressureStage = 0
        }
        engineGeneration &+= 1   // poison any in-flight macro/turbo blocks
        pollTimer?.invalidate()
        pollTimer = nil
        isRunning = false
        controllerService.rcn3.stop()
        #if DEBUG
        debugHeldRows.removeAll()
        #endif
        // A reload keeps the controller connected, at rest: a game that
        // saw it leave and come back on every edit would drop its player.
        if isReload {
            clearVirtualTables()
            virtualShown = Self.restingVirtualStates
            for pad in virtualPads { pad?.send(VirtualGamepadState()) }
        } else {
            parkVirtualPad()
            presetUsesVirtualPad = false
        }
        // Clear deferred state so a future start() with a different
        // preset doesn't see stale toggle / turbo / cache entries.
        toggleStates.removeAll()
        turboTimestamps.removeAll()
        turboPulseDown.removeAll()
        turboCounts.removeAll()
        turboNextInterval.removeAll()
        macrosInFlight.removeAll()
        // A chain abandoned by this stop still reaches its end hop; with
        // its token gone it cannot flip the toggle of a row reloaded since.
        macroChainToken.removeAll()
        // Per-session state that used to survive start() and stop(). A
        // holdFired entry left over from the previous run swallowed the next
        // tap and sent a phantom key-up; a stale chord key kept
        // edge-detecting an edited chord under its old key forever.
        deferredPressStart.removeAll()
        modifierKeyDownMark.removeAll()
        holdFired.removeAll()
        lastTapTime.removeAll()
        tapCount.removeAll()
        gestureRecognizers.removeAll()
        sequenceRecognizers.removeAll()
        keySequenceRecognizers.removeAll()
        keySequenceFiredUntil.removeAll()
        keySequenceLitUntil.removeAll()
        secondTapPressed.removeAll()
        pendingSingleTapToken.removeAll()
        chordLatched.removeAll()
        repeatsInFlight.removeAll()
        macroCancelRequests.removeAll()
        lastSlotState.removeAll()
        turnConsumerKeys.removeAll()
        externalEventSubscription?.cancel()
        externalEventSubscription = nil
        // Blocking ends before the monitor is let go, so a blocked button
        // still held keeps its tap until its release (which is swallowed).
        if !isReload {
            ExternalInputDeviceService.shared.setBlockedMouseButtons([])
            ExternalInputDeviceService.shared.setBlockedKeys([])
        }
        ExternalInputDeviceService.shared.release("engine")
        externalDoubleClickUntil.removeAll()
        externalScrollGestureActive.removeAll()
        externalKeysDown.removeAll()
        externalMouseButtonsDown.removeAll()
        externalDownSincePoll.removeAll()
        pendingExternalUps.removeAll()
        externalMouseDX.removeAll()
        externalMouseDY.removeAll()
        externalScrollDX.removeAll()
        externalScrollDY.removeAll()
        refreshBlockChordHeld()
        driveProcessor.releaseAll()
        // The editor's drive readout and test car stop showing the last state.
        driveLiveState = nil
        InputSimulator.shared.releaseAll()
        MIDIService.shared.releaseAllNotes()
        // A reload's start decides again.
        if !isReload { controllerService.releaseLiveInput("engine") }
        // Not on a reload, which starts again at once: each edit of the
        // running preset turned the Steam Controller's own mouse on and off
        // and stopped and restarted the pad polls.
        if !isReload {
            updateSupplementWanted()
            if !quietRun { NotificationCenter.default.post(name: Self.didStopNotification, object: nil) }
        }
        if usesTouchpadInput {
            TouchpadService.shared.release()
            TouchpadService.second.release()
            TouchpadService.steamRight.release()
            usesTouchpadInput = false
        }
        if usesCursorRegionInput {
            CursorRegionService.shared.endTracking()
            usesCursorRegionInput = false
        }
        if isReload {
            carriedTrackers = (usesScreenPixelInput, usesScreenTextInput, usesVoicePhraseInput)
        } else {
            if usesScreenPixelInput { ScreenPixelService.shared.endTracking() }
            if usesScreenTextInput { ScreenTextService.shared.endTracking() }
            if usesVoicePhraseInput { VoicePhraseService.shared.endTracking() }
        }
        usesScreenPixelInput = false
        usesScreenTextInput = false
        usesVoicePhraseInput = false

        // Cursor-guard goes idle: re-show the cursor if we hid it,
        // stop the recenter timer. Order matters: clear the preset
        // override AFTER the engine flag flips so the service has a
        // chance to undo its own state with the override still
        // active, then we discard the override.
        CursorGuardService.shared.engineDidChangeState(running: false)
        CursorGuardService.shared.clearPresetOverride()
        // A reload keeps the gate: the start right after answers it again,
        // and dropping it wrote lizard L1 then L0 and logged a lone suspend.
        if !isReload { resume(Self.unlistedAppReason) }

        // Drop the power-source watcher; matched against the retain
        // call in start() so SystemStatsService can park its timer
        // when nothing else is observing.
        powerSourceSubscription?.cancel()
        powerSourceSubscription = nil
        lastSeenPowerSource = nil
        // Only a stop that follows a start holds a retain to give back.
        // stop() runs before every start and from many other places, and
        // releasing each time drove the count to zero under a running
        // preset, which silently ended power-source rate switching.
        if holdsSystemStats {
            SystemStatsService.shared.release()
            holdsSystemStats = false
        }

        // Drop any held MIDI notes so a key held at the moment the preset
        // stopped can't leave its binding latched on.
        MIDIInputService.shared.releaseAll()

        // Revert any preset light-bar override by re-asserting each
        // light-capable controller's stored slot color. setControllerLight
        // reads from `lightColors` / slot defaults, so the user-configured
        // general color comes back automatically.
        // Not gated on the engine's copy of the preset: the color can be
        // set from the visualizer while the preset runs, after this copy
        // was taken. Re-asserting the slot color is cheap either way.
        // Light bar outputs first: held colors let go and their rainbows
        // and standing colors undone, so the preset's own revert below
        // starts from the light the preset itself set up.
        releaseHeldLights()
        controllerService.endOutputLights()
        controllerService.revertTriggerFeel()
        if controllerService.revertTemporaryLights() {
            log("Reverted light bar to general color")
        }

        activeStates.removeAll()
        rowActiveStates.removeAll()
        activeInputs.removeAll()
        // The published copy too: rows lit at the stop went dark only when
        // another preset started.
        activeInputsPublished = []
        activeInputsLastFlush = -.infinity
        faderBaseline.removeAll()
        faderEngaged.removeAll()
        activePreset = nil
        // On a reload the start right after sets them again, so a tap whose
        // keys did not change is neither rebuilt nor logged.
        if !isReload {
            ExternalInputDeviceService.shared.setBlockedMouseButtons([])
            ExternalInputDeviceService.shared.setBlockedKeys([])
        }
        InputSimulator.shared.inputModifierCodes = []
        pollJoysticks = []
        pollTable = []
        pollDriveConfig = nil
        log("Engine stopped")
    }

    // MARK: - Debug Logging

    /// The activity stream everyone sees: one plain line per thing that
    /// happened, always on (the raw PRESS / RELEASE debug lines stay behind
    /// the developer toggle). Repeats of the same row inside half a second
    /// are dropped so a stick held across the deadzone edge does not flood
    /// the log.
    private var lastActivityAt: [String: CFTimeInterval] = [:]
    /// The text is built only when the line is written: a row that fires
    /// many times a second (turbo, a stick resting on its deadzone edge)
    /// used to build its localized line on every press and then drop it.
    private func activity(_ text: @autoclosure () -> String, key: String? = nil, joystick: Int? = nil) {
        if quietRun { return }
        if let key {
            let now = CACurrentMediaTime()
            if let last = lastActivityAt[key], now - last < 0.5 { return }
            lastActivityAt[key] = now
        }
        ActivityLog.shared.event("Engine", text(), slot: joystick)
    }

    /// Whether a line under this key would be written now. Asked before a
    /// caller builds the parts of its line.
    private func activityDue(_ key: String) -> Bool {
        if quietRun { return false }
        guard let last = lastActivityAt[key] else { return true }
        return CACurrentMediaTime() - last >= 0.5
    }

    /// Outputs for the log, keys named as they are sent (Command Z for
    /// Undo on every layout).
    private func describe(_ outputs: [OutputAction]) -> String {
        outputs.isEmpty ? String(localized: "nothing bound") : logNames(outputs).joined(separator: " + ")
    }

    /// Virtual Controller controls named as the running preset's kind
    /// names them, not the kind of the preset the window shows.
    private func logNames(_ outputs: [OutputAction]) -> [String] {
        let shown = OutputAction.names(outputs)
        let kind = activePreset?.virtualControllerKind ?? .xbox
        return zip(outputs, shown).map { o, name in
            o.type == .key ? name : o.type == .gameController ? o.controllerDisplayName(as: kind) : o.logName
        }
    }

    private func log(_ message: String, joystick: Int? = nil, level known: ActivityLog.Level? = nil) {
        if quietRun { return }
        debugLineCount += 1
        // The poll's own lines say what they are: sorting them by their
        // words lowercased and searched every line, on every press and
        // release, and a key named "Error" turned its line red.
        if let known {
            ActivityLog.shared.post(known, "Engine", message, slot: joystick)
            #if DEBUG
            print("[MappingEngine] \(message)")
            #endif
            return
        }
        // The same line goes to the app-wide activity log, classified so
        // the developer log can color and count it.
        let level: ActivityLog.Level
        let lower = message.lowercased()
        if lower.contains("fail") || lower.contains("error") || lower.contains("could not") {
            level = .error
        } else if lower.contains("no controller") || lower.contains("skipp") || lower.contains("missing") {
            level = .warning
        } else if message.contains("PRESS") || message.contains("RELEASE") || message.contains("Raw state") {
            level = .event
        } else {
            level = .info
        }
        ActivityLog.shared.post(level, "Engine", message, slot: joystick)
        #if DEBUG
        print("[MappingEngine] \(message)")
        #endif
    }

    /// Copy accumulated log entries into the @Published `debugLog` array.
    /// Only fires when there's something new and only at the timer's rate.
    ///

    // MARK: - Polling

    private var pollCount = 0

    /// Accumulated mouse motion delta for the current poll frame. Each
    /// continuous axis binding adds to this, and a single CGEvent is
    /// posted at the end of the poll. This produces true diagonal motion
    /// when, for example, a stick is pushed up-and-left and two separate
    /// bindings (X+ and Y-) both fire in the same frame.
    // Mouse motion accumulates as Float so slow, sub-pixel stick deflections
    // are not truncated to zero every frame. The whole-pixel part is posted at
    // flush and the fractional remainder is carried into the next frame, so a
    // gentle, precise stick still moves the cursor smoothly (important for fine
    // pointer control and accessibility).
    private var pendingMouseDeltaX: Float = 0
    private var pendingMouseDeltaY: Float = 0
    private var mouseCarryX: Float = 0
    private var mouseCarryY: Float = 0
    /// Gyro-driven pointer displacement this frame, in exact pixels (angle
    /// turned x gain). Handed to the pump at frame end, which pays it out
    /// smoothly without ever dropping any of it.
    private var pendingMotionDeltaX: Float = 0
    private var pendingMotionDeltaY: Float = 0
    /// Stick-driven pointer speed this frame, in pixels per 120 Hz frame.
    /// Handed to MouseMotionPump as a velocity at the end of the frame; the
    /// pump moves the pointer on its own timer, so the motion stays fluid
    /// when this poll runs late.
    private var pendingMouseRateX: Float = 0
    private var pendingMouseRateY: Float = 0
    /// Stick- and dial-driven scroll speed this frame, in scroll units per
    /// 120 Hz frame, handed to the pump like the pointer rate.
    private var pendingScrollRateX: Float = 0
    private var pendingScrollRateY: Float = 0

    /// When the previous poll frame ran, so analog motion can be scaled by
    /// the time that actually passed. Speed values are defined per 120 Hz
    /// frame; a late frame moves the cursor by the missed amount instead
    /// of stalling, and a fast one by proportionally less, so the pointer
    /// travels at a steady rate however the timer fires.
    private var lastFrameTime: Double = 0
    /// The factor for this frame: elapsed time over one 120 Hz frame,
    /// clamped so a long pause (sleep, a stalled main thread) cannot
    /// fling the cursor when polling resumes.
    private var frameScale: Float = 1

    /// Low-passed stick values, keyed by slot and axis. Stick sensors are
    /// noisy at the few-percent level and their values step rather than
    /// glide, which reaches the cursor as a fine shake and as robotic
    /// changes of pace. A short filter (about 25 ms) takes both out without
    /// a feel of lag; a full push still reaches full speed in a few frames.
    private var smoothedAxes: [Int: Float] = [:]
    /// When each smoothed axis was last updated, so a value left over from an
    /// earlier push is not filtered against.
    private var smoothedAt: [Int: CFTimeInterval] = [:]
    /// The poll each smoothed axis was last filtered in, so a second row
    /// reading the same axis in that poll gets the same value.
    private var smoothedPoll: [Int: Int] = [:]

    /// When each ramping stick row started moving the pointer, by binding.
    /// Cleared the frame the row goes quiet, so every new push starts slow.
    /// When each stick's push began, by group and stick ("0:1" is group 0's
    /// right stick); other inputs by row. Kept per stick, not per row: each
    /// half-axis row ramped on its own, so rolling the stick from right to
    /// up-right restarted the new direction at a fifth of its speed and bent
    /// the pointer's path. A key unused for a whole frame (the stick back
    /// inside its deadzone) is dropped, which restarts the ramp.
    private var rampStart: [String: CFTimeInterval] = [:]
    private var rampUsedThisFrame: Set<String> = []

    /// Ramp-up factor for a row with `rampMs`: 0.2 of full speed at the start
    /// of a push, easing to 1.0 once the stick has been held that long.
    private func rampFactor(for binding: BindingModel) -> Float {
        guard let ms = binding.rampMs, ms > 0 else { return 1 }
        let now = CACurrentMediaTime()
        let key = binding.input.type == .axis
            ? "\(pollingJoystickIndex):\(binding.input.index / 2)"
            : binding.id.uuidString
        rampUsedThisFrame.insert(key)
        let start: CFTimeInterval
        if let s = rampStart[key] { start = s } else { rampStart[key] = now; start = now }
        let t = min(1, (now - start) * 1000 / Double(ms))
        let eased = t * t * (3 - 2 * t)
        return Float(0.2 + 0.8 * eased)
    }


    /// A stable small number per motion channel, for the smoothing keys.
    private func channelIndex(_ channel: MotionChannel) -> Int {
        MotionChannel.allCases.firstIndex(of: channel) ?? 0
    }

    /// The smoothed value for one stick axis this frame.
    private func smoothedAxis(_ raw: Float, joystick: Int, axis: Int) -> Float {
        let key = joystick &* 256 &+ axis
        // Every row reading this axis advanced the filter again in the same
        // poll, so three rows on one stick ran it three times as fast. The
        // first row filters; the rest read what it produced.
        if smoothedPoll[key] == pollCount, let value = smoothedAxes[key] { return value }
        smoothedPoll[key] = pollCount
        let now = CACurrentMediaTime()
        defer { smoothedAt[key] = now }
        // A value last filtered more than a few frames ago belongs to an
        // earlier push (the row went quiet in between), not to this one.
        // Filtering against it started every new push at the old speed.
        guard let previous = smoothedAxes[key],
              let at = smoothedAt[key], now - at < 0.05 else {
            smoothedAxes[key] = raw
            return raw
        }
        // Snap when the stick is let go or pushed the other way, so release
        // is instant and there is no glide through center.
        if raw == 0 || (raw > 0) != (previous > 0) {
            smoothedAxes[key] = raw
            return raw
        }
        // alpha = 1 - e^(-dt / tau), dt from frameScale (1 = 8.3 ms). A rising
        // value keeps the 25 ms filter that takes out sensor shake. A falling
        // one follows within a frame: easing off or letting go must slow the
        // pointer at once, or it runs past what it was aimed at.
        let dt = frameScale / 120
        let tau: Float = abs(raw) < abs(previous) ? 0.006 : 0.025
        let alpha = 1 - expf(-dt / tau)
        let value = previous + (raw - previous) * alpha
        smoothedAxes[key] = value
        return value
    }

    /// One-stick drive-mode engine (build 18). Holds gear/PWM/gesture state
    /// across poll frames; fed from the active preset's driveConfig.
    private let driveProcessor = DriveModeProcessor()
    /// Per-frame cache of controller states read by the binding loop, reused
    /// by the drive block so it doesn't re-read (and re-derive) the same slot.
    private var lastSlotState: [Int: ControllerState] = [:]
    /// The same frame's states keyed by the controller slot they were read
    /// from (a group can read another slot than its own index), for the
    /// emergency hold and drive mode, which ask by slot.
    private var stateByReadSlot: [Int: ControllerState] = [:]
    /// Throttled live mirror of drive telemetry for on-screen feedback.
    /// nil when drive mode is off / inactive.
    /// Drive telemetry lives on its own object: published on the engine, it
    /// re-rendered every view that observes the engine, the main window's
    /// root included, 15 times a second while a drive preset ran.
    var driveLiveState: DriveModeProcessor.LiveState? {
        get { DriveTelemetry.shared.state }
        set { DriveTelemetry.shared.state = newValue }
    }
    private var pendingScrollDeltaX: Float = 0
    private var pendingScrollDeltaY: Float = 0
    private var scrollCarryX: Float = 0
    private var scrollCarryY: Float = 0

    #if DEBUG
    /// Tests only: one poll, as the timer runs it, and the timer stopped so
    /// a test steps the engine itself.
    func debugPollOnce() { pollControllers() }
    func debugFire(_ outputs: [OutputAction], press: Bool, owner: String) { fireOutputs(outputs, press: press, owner: owner) }
    /// Tests only: receives what lizard mode would be set to.
    var debugLizardSink: ((Bool) -> Void)?
    /// The bench's suspend and resume leave the microphone alone: a voice
    /// preset's recognizer was restarted and its transcript wiped.
    private var debugWalking = false
    func debugSuspend(_ reason: String) { debugWalking = true; suspend(reason); debugWalking = false }
    func debugResume(_ reason: String) { debugWalking = true; resume(reason); debugWalking = false }
    func debugStopPollTimer() { pollTimer?.invalidate(); pollTimer = nil }
    /// Tests only: a run that leaves nothing behind: no activity or engine
    /// lines, no start or stop notification (the auto-switch memory, the
    /// DualSense stream and the Accessibility watch follow those), and the
    /// region working sets left as they are. Set around the two below.
    var debugQuiet = false
    /// Tests only: starts a preset the way a reload does (no activation
    /// count, stats, Started line or auto-launch), with the poll timer
    /// stopped so the test steps every poll itself.
    func debugStartQuiet(_ preset: Preset, pollHz: Int? = nil) {
        start(with: preset, isReload: true)
        debugStopPollTimer()
        // A case that feeds movement per poll pins the rate its numbers are
        // for, whatever the poll rate setting (or Auto by power on battery)
        // put in.
        if let pollHz { installedPollHz = pollHz }
    }
    /// Tests only: the engine's side of a forced release (the freeze
    /// watchdog, Accessibility revoked).
    func debugSquareAfterForcedRelease(reason: String = "freeze") { squareAfterForcedRelease(reason: reason) }
    /// Tests only: Controller 1's left stick tables in words.
    var debugLeftStickTables: String {
        let t0 = CACurrentMediaTime()
        func age(_ t: Double?) -> String { t.map { String(format: "%.2f", t0 - $0) } ?? "-" }
        let held = [GameControllerControl.leftStickLeft, .leftStickRight].map { c in
            "\(c.rawValue): held \(virtualHeld[c]?.sorted() ?? []) at \(age(virtualPressedAt[0][c])) ramps \(virtualRamps[c]?.map { "\($0.key) to \($0.value.to)" } ?? []) waiting \(virtualRampsWaiting[c]?.keys.sorted() ?? [])"
        }
        return held.joined(separator: "; ")
    }
    /// Tests only: no virtual control is held, part way, easing, waiting,
    /// driven by the mouse or waiting its turn.
    var debugVirtualTablesEmpty: Bool {
        virtualHeld.isEmpty && virtualPartial.isEmpty && virtualRamps.isEmpty && virtualRampsWaiting.isEmpty
            && virtualMouse.isEmpty && virtualEdgeBacklog.isEmpty
    }
    /// Tests only: whether, after a forced release for this reason with A
    /// recorded as shown, the next poll relies on that record (sending the
    /// controller only if its state differs) rather than sending it anew.
    func debugShownKeptAfterForcedRelease(reason: String) -> Bool {
        var held = VirtualGamepadState()
        held.buttons = [.a]
        virtualShown[0] = held
        squareAfterForcedRelease(reason: reason)
        let kept = virtualShown[0] == held && !virtualMustResend
        virtualShown = Self.restingVirtualStates
        virtualMustResend = false
        return kept
    }
    /// Tests only: lets go of one group's virtual controls, as a pad that
    /// leaves does.
    func debugReleaseVirtualGroup(_ group: Int) { releaseVirtualOwners(where: { $0.hasPrefix("\(group):") }) }
    /// Tests only: whether a row waits for its control to come up after a
    /// preset starts.
    static func debugWaitsForRelease(_ binding: BindingModel) -> Bool { waitsForRelease(binding) }
    /// Tests only: stops it with no Stopped line.
    func debugStopQuiet() {
        stopLineWritten = true
        stop()
        stopLineWritten = false
    }
    #endif

    /// The bench's quiet run (see debugQuiet); always false in Release.
    private var quietRun: Bool {
        #if DEBUG
        debugQuiet
        #else
        false
        #endif
    }

    private func pollControllers() {
        motionMutedLastPoll = motionMutedGroups
        motionMutedGroups.removeAll(keepingCapacity: true)
        motionHeldLastPoll = motionHeldGroups
        motionHeldGroups.removeAll(keepingCapacity: true)
        // The id once per frame: the @Published struct was copied per row.
        guard let presetID = activePreset?.id else { return }
        let previewing = Self.deadzonePreview != nil
        let preset = (joysticks: pollJoysticks, driveConfig: pollDriveConfig)
        // Held for the whole poll beside the rows it describes: a row's app
        // action can start another preset in the middle of this loop.
        let table = pollTable
        pollCount += 1
        confirmMotionRecenter()
        // A Scan starting or ending in the editor is a pause edge: what the
        // pointer rows held is let go, latches made during the scan are
        // dropped, and the scanned control must come up before it fires.
        let pointerNow = pointerWhileEditing
        let scanGateNow = editorScanGate
        if pointerNow != lastPointerWhileEditing || scanGateNow != lastEditorScanGate {
            if scanGateNow != lastEditorScanGate { applyScrollStyle() }
            lastPointerWhileEditing = pointerNow
            lastEditorScanGate = scanGateNow
            applyBlockingPaused()
            // The Steam Controller's own mouse and keys follow too: a pause
            // made inside the editor left them off after it closed.
            applyLizardMode()
            CursorGuardService.shared.setSuspended(outputsBlocked)
            engineGeneration &+= 1
            clearLatches()
            InputSimulator.shared.releaseAll()
            // Notes and the drive keys too, as every other pause edge does.
            MIDIService.shared.releaseAllNotes()
            driveProcessor.releaseAll()
            releaseHeldLights()
            MouseMotionPump.shared.setVelocity(x: 0, y: 0)
            MouseMotionPump.shared.setScrollVelocity(x: 0, y: 0)
            holdBackHeldRows()
        }
        // The taps' copy of the pointer passthrough, current to this tick as
        // the outputs are; read by them only while outputs are held back.
        if outputsBlocked { ExternalInputDeviceService.shared.setPointerOutputsPassing(pointerOnly) }
        heldRowBlockedThisPoll = false
        defer { if requireSeenUp, !heldRowBlockedThisPoll { requireSeenUp = false } }
        // Cumulative session counter for the Stats panel - cheap UInt64
        // increment, ignored when the panel isn't subscribed.
        SystemStatsService.shared.recordControllerPolls()
        pendingMouseDeltaX = 0
        pendingMouseDeltaY = 0
        pendingMotionDeltaX = 0
        pendingMotionDeltaY = 0
        pendingScrollDeltaX = 0
        pendingScrollDeltaY = 0
        pendingMouseRateX = 0
        pendingMouseRateY = 0
        pendingScrollRateX = 0
        pendingScrollRateY = 0

        // Hoist time-source reads out of the per-binding inner loop.
        // CACurrentMediaTime is a monotonic Double seconds counter with
        // no allocation cost; replaces the Date() that used to be
        // constructed per turbo binding per poll frame.
        let nowMonotonic = CACurrentMediaTime()
        if lastFrameTime > 0 {
            let dt = Float(nowMonotonic - lastFrameTime)
            frameScale = max(0.25, min(4, dt * 120))
        } else {
            frameScale = 1
        }
        lastFrameTime = nowMonotonic
        // The raw-state log line and the published-active-inputs flush
        // also wanted a Date(), but they only fire infrequently so we
        // build one lazily inside those branches.
        let shouldLogRawState = (pollCount % 120 == 1)

        lastSlotState.removeAll(keepingCapacity: true)
        stateByReadSlot.removeAll(keepingCapacity: true)
        oneShotFrame.removeAll(keepingCapacity: true)
        // The MIDI presses that last one poll (a Program Change, a tapped
        // note, a pedal that sends on the press only) are handed to this one.
        MIDIInputService.shared.beginPoll()
        // Refresh the group-to-controller map every 60 polls (half a
        // second at 120 Hz, two seconds at 30 Hz).
        slotResolveTick += 1
        if slotResolveTick >= 60 || slotForGroup.isEmpty {
            slotResolveTick = 0
            let resolved = controllerService.effectiveSlots(for: preset.joysticks)
            // The touchpad feed follows the first group that reads a touchpad.
            let touchTypes: Set<InputType> = [.touchpad, .touchpadRegion, .touchpadGesture]
            // Only a slot that has a touchpad: a touch-only group left on an
            // empty slot made that slot the source and every touch dropped.
            // Rows on a Steam Controller's left pad (surface 1) do not
            // compete for the main surface, so they do not pick its source,
            // and a Steam pad's right-pad rows have a surface of their own.
            let touchGroups = preset.joysticks.indices.filter { i in
                preset.joysticks[i].bindings.contains { touchTypes.contains($0.input.type) && $0.input.touchpadSurface != 1 }
            }
            let touchCapable = { (slot: Int) in
                self.controllerService.controllerDetails[slot]?.hasTouchpad == true && !self.controllerService.isSteamSlot(slot)
            }
            // With no touch rows, a preset that passes the touchpad on to
            // virtual Controller 1 while other players have controllers
            // takes it from Controller 1's own pad, not from any Sony pad.
            let playerOneGroups = preset.joysticks.indices.filter { i in
                groupPlayers.indices.contains(i) && groupPlayers[i] == 1 && preset.joysticks[i].macInputName == nil
            }
            let passOnSlot = virtualPassMotion && groupPlayers.contains { $0 != 1 }
                ? playerOneGroups.lazy.compactMap { resolved[$0] }.first(where: touchCapable) : nil
            let touchSlot = touchGroups.lazy.compactMap { resolved[$0] }.first(where: touchCapable) ?? passOnSlot
            let steamSlot = touchGroups.lazy.compactMap { resolved[$0] }.first { self.controllerService.isSteamSlot($0) }
            if controllerService.touchpadSteamSourceSlot != steamSlot {
                if controllerService.touchpadSteamSourceSlot != nil { TouchpadService.steamRight.touchSourceDisconnected() }
                controllerService.touchpadSteamSourceSlot = steamSlot
            }
            steamTouchGroups = steamSlot.map { slot in Set(preset.joysticks.indices.filter { resolved[$0] == slot }) }
            if controllerService.touchpadSourceSlot != touchSlot {
                // The old source's finger is let go: its lift would now be
                // rejected, and a zone it held stayed pressed. With no source
                // yet, every Sony pad fed the surface, so a finger resting on
                // another pad than the new source is let go the same way (its
                // lift would be rejected too); one pad alone keeps its finger.
                let old = controllerService.touchpadSourceSlot
                let anotherFed = old == nil && touchSlot != nil
                    && controllerService.controllerDetails.contains { $0.key != touchSlot && $0.value.hasTouchpad }
                if old != nil || anotherFed { TouchpadService.shared.touchSourceDisconnected() }
                controllerService.touchpadSourceSlot = touchSlot
            }
            touchpadGroups = touchSlot.map { slot in Set(preset.joysticks.indices.filter { resolved[$0] == slot }) }
            // The second surface the same way: the first group with left
            // pad rows picks the Steam Controller that feeds it, so two
            // players' left pads do not drive each other's rows.
            let secondGroups = preset.joysticks.indices.filter { i in
                preset.joysticks[i].bindings.contains { touchTypes.contains($0.input.type) && $0.input.touchpadSurface == 1 }
            }
            let secondSlot = secondGroups.lazy.compactMap { resolved[$0] }
                .first { self.controllerService.controllerDetails[$0]?.hasTouchpad == true }
            if controllerService.touchpadSecondSourceSlot != secondSlot {
                if controllerService.touchpadSecondSourceSlot != nil { TouchpadService.second.touchSourceDisconnected() }
                controllerService.touchpadSecondSourceSlot = secondSlot
            }
            secondTouchGroups = secondSlot.map { slot in Set(preset.joysticks.indices.filter { resolved[$0] == slot }) }
            for index in preset.joysticks.indices {
                let slot = resolved[index] ?? index
                if slot != index, loggedSlotRedirect[index] != slot {
                    loggedSlotRedirect[index] = slot
                    if slot == GameControllerService.noSlot {
                        log("Input device \(index) is waiting for \(preset.joysticks[index].customName ?? "its controller") to connect",
                            joystick: index)
                    } else {
                        log("Input device \(index) is reading \(controllerService.controllerName(at: slot)) in slot \(slot)",
                            joystick: index)
                    }
                }
            }
            slotForGroup = resolved
        }

        // One read per controller per frame: a read drains the gyro, so a
        // second group on the same pad got an empty accumulator and no motion.
        // stateByReadSlot holds this frame's reads (a second dictionary built
        // per poll held the same states).
        for (joystickIndex, joystickMapping) in preset.joysticks.enumerated() {
            // External-only bindings can fire even without a controller, so
            // we don't bail out when the slot is empty - we just skip the
            // controller-side checks for that binding.
            // Which controller this group reads. Resolved every half second
            // rather than every frame: the answer only changes when a
            // controller connects or the user picks a different device.
            let readSlot = slotForGroup[joystickIndex] ?? joystickIndex
            pollingReadSlot = readSlot
            var state = stateByReadSlot[readSlot]
            if state == nil {
                state = controllerService.readControllerState(at: readSlot)
                if let state { stateByReadSlot[readSlot] = state }
            }
            let pollGroup = table[joystickIndex]
            if dpadOneWay, let hats = state?.hats, !hats.isEmpty {
                state?.hats = oneDirectionHats(hats, group: joystickIndex)
            }
            if let state { lastSlotState[joystickIndex] = state }

            // Log raw state once per second for debugging. The .filter +
            // .map + String(format:) chain allocates several arrays per
            // call - now gated behind both the 1Hz cadence AND the
            // debugEnabled flag so it's free when the user has the
            // panel collapsed.
            if shouldLogRawState && debugEnabled, let state = state {
                let activeButtons = state.buttons.filter { $0.value > 0.5 }.map { "btn\($0.key)" }
                let activeAxes = state.axes.filter { abs($0.value) > defaultAxisThreshold }.map { "axi\($0.key)=\(String(format: "%.2f", $0.value))" }
                if !activeButtons.isEmpty || !activeAxes.isEmpty {
                    log("Raw state J\(joystickIndex): \(activeButtons + activeAxes)", joystick: joystickIndex)
                }
            }

            // Reuse the scratch set instead of allocating a fresh
            // Set<String> every joystick every poll frame.
            scratchActiveSet.removeAll(keepingCapacity: true)
            scratchRowActiveSet.removeAll(keepingCapacity: true)

            // Pre-pass: which plain inputs a held chord claims this frame,
            // and whether a gyro-ratchet row is held. Both must be known
            // before any row fires, so the order of rows does not matter.
            chordClaimed.removeAll(keepingCapacity: true)
            chordSatisfied.removeAll(keepingCapacity: true)
            currentSlotMotionMuted = false
            // Set first: touchpad inputs are read only for the group that
            // reads the touchpad, and the pre-pass read them as the group
            // polled last.
            pollingJoystickIndex = joystickIndex
            zoneTakenAxes.removeAll(keepingCapacity: true)
            zoneTakenRegionIDs.removeAll(keepingCapacity: true)
            // The passes below go through only the rows the table lists for
            // them, in row order: each used to go through every row.
            for r in pollGroup.zoneRows {
                let row = pollGroup.rows[r]
                let stored = joystickMapping.bindings[r]
                let b = previewing ? Self.withDeadzonePreview(stored, presetID: presetID) : stored
                // Read with the same hold margin the zone row itself gets
                // below: tested against the drawn edge alone, the takeover
                // ended while the row was still held through its give, and
                // the direction rows fired beside it on the way out.
                hysteresisActive = rowActiveStates[joystickIndex]?.contains(row.bindKey) ?? false
                let zoneHeld = inputIsActive(b.input, state: state, binding: b, row: row)
                hysteresisActive = false
                guard zoneHeld,
                      row.modifiers.allSatisfy({ inputIsActive($0, state: state, binding: nil) }) else { continue }
                zoneTakenAxes.formUnion(row.zoneAxes)
                if let id = b.input.stickRegionID { zoneTakenRegionIDs.insert(id) }
            }
            for r in pollGroup.chordRows {
                let row = pollGroup.rows[r]
                let b = joystickMapping.bindings[r]
                if row.modifiers.allSatisfy({ inputIsActive($0, state: state, binding: nil) }),
                   inputIsActive(b.input, state: state, binding: b, row: row) {
                    chordClaimed.insert(row.plainKey)
                    chordSatisfied[row.plainKey, default: []].append(row.modifierSet)
                }
            }
            // A Pause Motion row honors its own chord, and a plain one stays
            // quiet while a chord holds its input.
            for r in pollGroup.muteRows {
                let row = pollGroup.rows[r]
                let b = joystickMapping.bindings[r]
                let mods = row.modifiers
                guard inputIsActive(b.input, state: state, binding: b, row: row) else { continue }
                if mods.isEmpty ? !chordClaimed.contains(row.plainKey)
                    : mods.allSatisfy({ inputIsActive($0, state: state, binding: nil) }) {
                    // This group's motion, or, from a group with no motion
                    // rows (a keyboard, a pedal, another pad), every group
                    // that has them.
                    for t in pollGroup.motionTargets where motionMutedGroups.insert(t).inserted {
                        // The ratchet: wherever the controller is let go is
                        // the new neutral, for the muted groups only.
                        dropAnchors(group: t)
                    }
                    break
                }
            }
            // Motion Only While Held rows: held now, their groups move.
            for r in pollGroup.enableRows {
                let row = pollGroup.rows[r]
                let b = joystickMapping.bindings[r]
                let mods = row.modifiers
                // A plain row stays quiet while a chord holds its input, as
                // for Pause Motion above.
                guard inputIsActive(b.input, state: state, binding: b, row: row),
                      mods.isEmpty ? !chordClaimed.contains(row.plainKey)
                        : mods.allSatisfy({ inputIsActive($0, state: state, binding: nil) }) else { continue }
                motionHeldGroups.formUnion(pollGroup.motionTargets)
            }
            let heldOpen = motionHeldGroups.contains(joystickIndex) || motionHeldLastPoll.contains(joystickIndex)
            currentSlotMotionMuted = motionMutedGroups.contains(joystickIndex) || motionMutedLastPoll.contains(joystickIndex)
                || motionToggledOff.contains(joystickIndex)
                || (motionHoldGate.contains(joystickIndex) && !heldOpen)
            // A closed gate takes the anchors with it, so opening it starts
            // from where the controller is then, not the turn made meanwhile.
            if motionHoldGate.contains(joystickIndex) && !heldOpen { dropAnchors(group: joystickIndex) }

            for (r, stored) in joystickMapping.bindings.enumerated() {
                let row = pollGroup.rows[r]
                let binding = previewing ? Self.withDeadzonePreview(stored, presetID: presetID) : stored
                let plainKey = row.plainKey
                // bindKey is keyed by binding UUID so two distinct
                // bindings on the same physical input (e.g. one toggle,
                // one turbo, or two different macros) don't share
                // toggleStates / turboTimestamps entries or a press edge.
                // Every row gets one: plain rows name the keys they hold
                // with it (so two rows holding W keep it down until both
                // let go), hold and double-tap rows keep their timers under
                // it, and the activity log tells rows apart by it. From the
                // table, so the 120 Hz loop does not allocate a uuidString
                // per row per frame.
                let bindKey = row.bindKey
                firingRow = row
                // Read once: nothing below changes it before the row's own
                // edge is decided, and it was looked up twice.
                let wasActive = rowActiveStates[joystickIndex]?.contains(bindKey) ?? false
                hysteresisActive = wasActive
                var isActive = inputIsActive(binding.input, state: state, binding: binding, row: row)
                hysteresisActive = false
                // Set when a chord or a zone takes the row over while its
                // control is still down: that is not a release, so a hold
                // or double tap row must not read it as a tap.
                var forcedOff = false
                // A held zone on this stick takes over its direction rows,
                // except one gated to that very region: it was asked to
                // fire there.
                if isActive, binding.input.type == .axis, zoneTakenAxes.contains(binding.input.index),
                   !(binding.onlyInRegion.map { zoneTakenRegionIDs.contains($0) } ?? false) {
                    isActive = false
                    forcedOff = true
                }
                let inputKey = row.inputKey
                let rowModifiers = row.modifiers
                if !rowModifiers.isEmpty {
                    // The row's own control, before its held controls count.
                    let ownDown = isActive
                    // Chord row: every held control must be down too, and it
                    // tracks its own press state so it never shares an edge
                    // with the plain row.
                    if isActive {
                        isActive = rowModifiers.allSatisfy { inputIsActive($0, state: state, binding: nil) }
                    }
                    // A satisfied chord holding more controls on the same
                    // input wins: LB + RB + A, not also LB + A.
                    if isActive, let others = chordSatisfied[plainKey], others.count > 1 {
                        let mine = row.modifierSet
                        // Taken over, not let go: no tap, no double tap
                        // window, as the other two takeovers below.
                        if others.contains(where: { $0.isStrictSuperset(of: mine) }) {
                            isActive = false
                            forcedOff = true
                            chordLatched[joystickIndex, default: []].insert(inputKey)
                        }
                    }
                    // Still held since the bigger chord took it over: letting
                    // go of RB with LB and A down is leaving the chord, not
                    // pressing LB + A. Cleared once A itself comes up.
                    if isActive, chordLatched[joystickIndex]?.contains(inputKey) == true {
                        isActive = false
                    } else if !ownDown {
                        chordLatched[joystickIndex]?.remove(inputKey)
                    }
                } else {
                    if isActive, chordClaimed.contains(plainKey) {
                        chordLatched[joystickIndex, default: []].insert(plainKey)
                        isActive = false
                        forcedOff = true
                    } else if isActive, chordLatched[joystickIndex]?.contains(plainKey) == true {
                        isActive = false   // still held since the chord
                    } else if !isActive {
                        chordLatched[joystickIndex]?.remove(plainKey)
                    }
                }
                #if DEBUG
                // Tests only: a row the bench holds is pressed.
                if !debugHeldRows.isEmpty, debugHeldRows.contains(bindKey) {
                    isActive = true
                    forcedOff = false
                }
                #endif
                // A row that switches presets (Next Preset, Activate Preset)
                // and was already held when this preset started waits for its
                // control to come up first: otherwise each preset it switched
                // to saw the same held button as a new press, and one tap
                // stepped through the folder about ten times.
                if row.isAppAction {
                    if !isActive { armedAppActionRows.insert(bindKey) }
                    else if !armedAppActionRows.contains(bindKey) { isActive = false }
                }
                if requireSeenUp {
                    if !isActive { rowsSeenUp.insert(bindKey) }
                    else if !rowsSeenUp.contains(bindKey) {
                        if Self.waitsForRelease(binding) { isActive = false; heldRowBlockedThisPoll = true }
                        else { rowsSeenUp.insert(bindKey) }
                    }
                }
                if isActive {
                    scratchActiveSet.insert(inputKey)
                    scratchRowActiveSet.insert(bindKey)
                }

                // Axis-driven MIDI CC / pitch-bend must never fire on the press
                // or release edge - that spikes the value for one frame and
                // slams it on release. fireOutputs suppresses those two output
                // types when this is true; the continuous path handles them.
                // A MIDI knob, wheel or aftertouch that drives CC or pitch
                // bend follows its value the same way: it jumped to 127 and
                // back, and a bend down sent a full bend up. By the input
                // alone, as for a stick: a row mixing a CC with a key sent
                // the CC at 127 on the press, then followed the knob.
                let inputIsAxis = binding.input.type == .axis || Self.isContinuousMIDI(binding.input)

                if binding.toggleMode == true {
                    // Toggle mode: press toggles on/off
                    if isActive && !wasActive {
                        let isToggledOn = toggleStates[bindKey] ?? false
                        if isToggledOn {
                            if debugEnabled { log("TOGGLE OFF: \(inputKey)", joystick: joystickIndex, level: .info) }
                            // An auto-click pulse still down is let go here
                            // with the rest; its own release would send a
                            // second Note Off (see TURBO END).
                            turboPulseDown[bindKey] = nil
                            fireOutputs(binding.outputs, press: false, inputIsAxis: inputIsAxis, owner: bindKey,
                                        restingCCValue: binding.input.axisDirection == nil ? 64 : 0)
                            // A toggled auto clicker buzzes when it stops as
                            // well as when it starts, so a hand on the pad
                            // feels the run end.
                            if binding.turboEnabled == true { fireFeedback(for: binding, joystickIndex: joystickIndex) }
                            // Toggling a macro row off stops its chain; it ran
                            // on to the end, and the next press started nothing.
                            if binding.macroSteps?.isEmpty == false, macrosInFlight.contains(bindKey) {
                                macroCancelRequests.insert(bindKey)
                            }
                            toggleStates[bindKey] = false
                        } else if binding.macroSteps?.isEmpty == false, macrosInFlight.contains(bindKey) {
                            // The chain toggled off a moment ago is still
                            // letting go. Nothing starts and the row stays
                            // off; logging it as on with no chain running
                            // left the next press only switching it off.
                        } else {
                            if debugEnabled {
                                log("TOGGLE ON: \(inputKey) -> \(logNames(binding.outputs))", joystick: joystickIndex, level: .info)
                            }
                            // A macro binding with Toggle enabled fires its
                            // chain on the ON transition. The toggle branch
                            // used to consult only binding.outputs, so the
                            // documented "Toggle + Macro" combination
                            // silently did nothing.
                            if let steps = binding.macroSteps, !steps.isEmpty {
                                macrosInFlight.insert(bindKey)
                                macroCancelRequests.remove(bindKey)
                                // The chain gets the stacked outputs too: when
                                // it ends on its own it switches the toggle
                                // off, and only TOGGLE OFF above let them go,
                                // so a Shift pressed here stayed down.
                                executeMacro(steps, joystickIndex: joystickIndex, bindKey: bindKey,
                                             repeatCount: binding.repeatCount ?? 1,
                                             repeatDelayMs: binding.repeatDelayMs ?? 100,
                                             speed: binding.macroSpeed ?? 1,
                                             jitterPercent: binding.macroJitterPercent ?? 0,
                                             loop: binding.macroLoop == true,
                                             toggledOutputs: binding.outputs,
                                             toggledInputIsAxis: inputIsAxis,
                                             toggledRestingCCValue: binding.input.axisDirection == nil ? 64 : 0)
                                // What is stacked beside the macro (Type Text,
                                // a System Function) fires from the same press,
                                // as Help says.
                                fireOutputs(binding.outputs, press: true, inputIsAxis: inputIsAxis, owner: bindKey)
                            } else if binding.turboEnabled != true {
                                fireOutputs(binding.outputs, press: true, inputIsAxis: inputIsAxis, owner: bindKey)
                            } else {
                                // The run's light bar color, once; the pulses
                                // leave it out (see `turboPulseOutputs`).
                                fireOutputs(binding.outputs.filter { $0.type == .lightBar }, press: true,
                                            inputIsAxis: inputIsAxis, owner: bindKey)
                            }
                            // An auto-click (toggle plus turbo) leaves its first
                            // press to turboTick below, in this same frame;
                            // pressing here too sent it twice (two scroll steps,
                            // text typed twice, Stop after N sending N + 1).
                            toggleStates[bindKey] = true
                            activity(String(localized: "\(binding.input.displayName) toggled on \u{2192} \(describe(binding.outputs))"), joystick: joystickIndex)
                            fireFeedback(for: binding, joystickIndex: joystickIndex)
                        }
                    }
                    // Keep firing continuous outputs while toggled on
                    if row.hasContinuousOutputs, toggleStates[bindKey] == true,
                       let s = state ?? (Self.readsNoSlot(binding.input.type) ? Self.detachedState : nil) {
                        fireContinuousOutputs(binding.outputs, input: binding.input, state: s, binding: binding)
                    }
                    // Toggle plus turbo is an auto-clicker: one press starts
                    // the repeating run, the next press (or the press limit)
                    // stops it. A macro takes the row over, so it never
                    // repeats beside the macro.
                    if binding.turboEnabled == true, binding.macroSteps?.isEmpty != false {
                        if toggleStates[bindKey] == true {
                            if !turboTick(binding, bindKey: bindKey, inputIsAxis: inputIsAxis, now: nowMonotonic) {
                                // Stop after N ends the run the way a second
                                // press does: the run's light bar color goes
                                // and the stop buzz is felt. The Nth pulse
                                // keeps its scheduled release, as in 1.8:
                                // let go at once it was a zero-length press
                                // that frame-sampling games missed and a
                                // MIDI note too short to sound.
                                var letGo: [OutputAction] = []
                                if inputIsAxis { letGo += binding.outputs.filter { $0.type == .midiCC || $0.type == .midiPitchBend } }
                                letGo += binding.outputs.filter { $0.type == .lightBar }
                                fireOutputs(letGo, press: false, inputIsAxis: inputIsAxis, owner: bindKey,
                                            restingCCValue: binding.input.axisDirection == nil ? 64 : 0)
                                fireFeedback(for: binding, joystickIndex: joystickIndex)
                                toggleStates[bindKey] = false
                                turboTimestamps.removeValue(forKey: bindKey)
                                turboCounts.removeValue(forKey: bindKey)
                            }
                        } else if turboTimestamps[bindKey] != nil {
                            turboTimestamps.removeValue(forKey: bindKey)
                            turboCounts.removeValue(forKey: bindKey)
                        }
                    }
                } else if binding.turboEnabled == true, binding.macroSteps?.isEmpty != false {
                    // Turbo mode: rapid fire while held. A row with a macro
                    // runs the macro below instead.
                    if isActive {
                        if !wasActive {
                            if debugEnabled {
                                log("TURBO START: \(inputKey) -> \(logNames(binding.outputs))", joystick: joystickIndex, level: .info)
                            }
                            fireFeedback(for: binding, joystickIndex: joystickIndex)
                            // A light bar color follows the physical hold, not
                            // the pulses (see `turboPulseOutputs`).
                            fireOutputs(binding.outputs.filter { $0.type == .lightBar }, press: true,
                                        inputIsAxis: inputIsAxis, owner: bindKey)
                        }
                        _ = turboTick(binding, bindKey: bindKey, inputIsAxis: inputIsAxis, now: nowMonotonic)
                        if row.hasContinuousOutputs, let s = state ?? (Self.readsNoSlot(binding.input.type) ? Self.detachedState : nil) {
                            fireContinuousOutputs(binding.outputs, input: binding.input, state: s, binding: binding)
                        }
                    } else if wasActive {
                        if debugEnabled { log("TURBO END: \(inputKey)", joystick: joystickIndex, level: .info) }
                        // Only what is still down: the last pulse if it has
                        // not been let go, and on a stick a CC or bend's rest
                        // value (pulses leave those out). Everything else was
                        // released by its pulse, and a second Note Off went out.
                        var letGo = turboPulseDown.removeValue(forKey: bindKey)?.outputs ?? []
                        if inputIsAxis { letGo += binding.outputs.filter { $0.type == .midiCC || $0.type == .midiPitchBend } }
                        letGo += binding.outputs.filter { $0.type == .lightBar }
                        fireOutputs(letGo, press: false, inputIsAxis: inputIsAxis, owner: bindKey,
                                        restingCCValue: binding.input.axisDirection == nil ? 64 : 0)
                        turboTimestamps.removeValue(forKey: bindKey)
                        turboCounts.removeValue(forKey: bindKey)
                    }
                } else {
                    // Normal mode
                    let usesDeferred = binding.macroSteps?.isEmpty != false
                        && (binding.holdOutputs != nil || binding.doubleTapOutputs != nil || binding.tripleTapOutputs != nil)
                    // A moving mouse is continuous, as motion and the touchpad
                    // are: every report was a press and a release in the log,
                    // hundreds a second, and a button press in the statistics.
                    let mouseMoves = binding.input.type == .extMouse
                        && (binding.input.extMouseKind == .moveX || binding.input.extMouseKind == .moveY)
                    if isActive && !wasActive {
                        if !mouseMoves { StatsService.shared.recordButtonPress(inputKey: inputKey) }
                        if debugEnabled, !mouseMoves {
                            log("PRESS: \(inputKey) -> \(logNames(binding.outputs))", joystick: joystickIndex, level: .event)
                        }
                        // Motion and touchpad rows are continuous; their edges
                        // are not events anyone wants a line for. Nor is a
                        // press made during Pause: nothing goes out for it.
                        if binding.input.type != .motion, binding.input.type != .touchpad, !mouseMoves,
                           !outputsBlocked || pointerOnly, activityDue(bindKey) {
                            let what: String
                            if let steps = binding.macroSteps, !steps.isEmpty {
                                what = (steps.count == 1 ? String(localized: "macro, 1 step") : String(localized: "macro, \(steps.count) steps"))
                            } else if binding.holdOutputs != nil || binding.doubleTapOutputs != nil || binding.tripleTapOutputs != nil {
                                what = String(localized: "tap: \(describe(binding.outputs))")
                            } else {
                                what = describe(binding.outputs)
                            }
                            activity(String(localized: "\(binding.input.displayName) \u{2192} \(what)"), key: bindKey, joystick: joystickIndex)
                        }
                        // Check for macro. Guard against a re-press
                        // while the previous macro chain is still in
                        // flight - previously this kicked off a fresh
                        // executeMacro on every press transition,
                        // running the chain twice in parallel and
                        // duplicating every output event. Now the
                        // second press is ignored until the first
                        // chain finishes (it bumps macrosInFlight).
                        if let steps = binding.macroSteps, !steps.isEmpty {
                            if !macrosInFlight.contains(bindKey) {
                                macrosInFlight.insert(bindKey)
                                macroCancelRequests.remove(bindKey)
                                executeMacro(steps, joystickIndex: joystickIndex, bindKey: bindKey,
                                             repeatCount: binding.repeatCount ?? 1,
                                             repeatDelayMs: binding.repeatDelayMs ?? 100,
                                             speed: binding.macroSpeed ?? 1,
                                             jitterPercent: binding.macroJitterPercent ?? 0,
                                             loop: binding.macroLoop == true)
                                // What is stacked beside the macro (Type Text,
                                // a System Function) fires from the same press,
                                // as Help says. Once per chain: a press while it
                                // runs starts neither.
                                fireOutputs(binding.outputs, press: true, inputIsAxis: inputIsAxis, owner: bindKey)
                            } else if binding.macroLoop == true {
                                // Until pressed again: this is the again.
                                macroCancelRequests.insert(bindKey)
                            }
                        } else if usesDeferred {
                            // Tap-vs-hold / double-tap: record the press and
                            // defer the decision to the hold threshold check
                            // below or the release handler.
                            deferredPressStart[bindKey] = nowMonotonic
                            // A second press inside the double-tap window is
                            // the double tap's second half, however long it
                            // is held: the pending single is called off now,
                            // not left to fire while the button is down.
                            if binding.doubleTapOutputs != nil || binding.tripleTapOutputs != nil, let last = lastTapTime[bindKey],
                               nowMonotonic - last <= Double(max(100, min(2000, binding.doubleTapWindowMs ?? 300))) / 1000.0 {
                                pendingSingleTapToken[bindKey, default: 0] += 1
                                secondTapPressed.insert(bindKey)
                            }
                            if Self.isModifierKeyInput(binding.input) {
                                // Modifiers are read at 30 Hz, so this edge can
                                // trail the press by up to ~40 ms; a key that
                                // went down in that gap still counts as a
                                // shortcut.
                                let recent = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown) < 0.05
                                modifierKeyDownMark[bindKey] = Self.keyDownEventCount() &- (recent ? 1 : 0)
                            }
                        } else if (binding.repeatCount ?? 1) > 1 {
                            fireWithRepeat(binding, bindKey: bindKey)
                        } else {
                            fireOutputs(binding.outputs, press: true, inputIsAxis: inputIsAxis, owner: bindKey,
                                        repeats: binding.keyRepeat == true)
                            // Not a double click: it moves for its 200 ms window, as 1.8.
                            if Self.isOneShot(binding.input), !(binding.input.type == .extMouse && binding.input.extMouseKind == .doubleClick) {
                                nudgePointer(for: binding.outputs, owner: bindKey)
                            }
                            // A gyro pointer row moves on its first frame too:
                            // the turn made then was dropped, so a short flick
                            // moved nothing and a turn and its reverse did not
                            // cancel.
                            if binding.input.type == .motion,
                               binding.outputs.contains(where: { $0.type == .mouseMotion || $0.type == .mouseWheel }),
                               let s = state {
                                fireContinuousOutputs(binding.outputs, input: binding.input, state: s, binding: binding)
                            }
                        }
                        fireFeedback(for: binding, joystickIndex: joystickIndex)
                    } else if isActive, usesDeferred,
                              !holdFired.contains(bindKey),
                              let hold = binding.holdOutputs,
                              let start = deferredPressStart[bindKey],
                              nowMonotonic - start >= Double(max(50, min(5000, binding.holdThresholdMs ?? 300))) / 1000.0,
                              !otherKeyPressedDuringModifier(bindKey) {
                        // Held past the threshold: this press is the HOLD
                        // action. It stays pressed until the input releases.
                        holdFired.insert(bindKey)
                        // A tap then a press held long: the first tap's
                        // single action, called off when this press began,
                        // still goes out ahead of the hold.
                        if secondTapPressed.contains(bindKey) {
                            lastTapTime.removeValue(forKey: bindKey)
                            let taps = tapCount.removeValue(forKey: bindKey) ?? 1
                            pulseTaps(binding, count: taps, bindKey: bindKey)
                        }
                        if debugEnabled { log("HOLD: \(inputKey)", joystick: joystickIndex, level: .info) }
                        if !outputsBlocked || pointerOnly {
                            activity(String(localized: "\(binding.input.displayName) held \u{2192} \(describe(hold))"), joystick: joystickIndex)
                        }
                        // A discrete action, like the tap: on a stick or
                        // trigger the axis flag sent a hold's MIDI CC or pitch
                        // bend nothing on press and only its rest value later.
                        fireOutputs(hold, press: true, inputIsAxis: false, owner: bindKey + "#hold",
                                    repeats: binding.keyRepeat == true)
                    } else if isActive, usesDeferred, holdFired.contains(bindKey),
                              let hold = binding.holdOutputs,
                              hold.contains(where: { $0.type == .mouseMotion || $0.type == .mouseWheel }),
                              let s = state ?? (Self.readsNoSlot(binding.input.type) ? Self.detachedState : nil) {
                        // A held action that moves the pointer or scrolls
                        // keeps doing it every poll while the hold lasts, as
                        // a main action does: the hold is a second action of
                        // its own, not only a key.
                        fireContinuousOutputs(hold.filter { $0.type == .mouseMotion || $0.type == .mouseWheel },
                                              input: binding.input, state: s, binding: binding)
                    } else if !isActive && wasActive {
                        if debugEnabled, !mouseMoves { log("RELEASE: \(inputKey)", joystick: joystickIndex, level: .event) }
                        if usesDeferred {
                            if forcedOff, !holdFired.contains(bindKey) {
                                // Taken over by a chord or a region, not let
                                // go: the press under the hold threshold is
                                // no tap and opens no double tap window, or
                                // the row's main action landed beside the
                                // chord's output. A clean tap just before
                                // this press still goes out, as it does when
                                // a modifier was used in a shortcut. A hold
                                // already fired is let go through the normal
                                // path.
                                deferredPressStart.removeValue(forKey: bindKey)
                                modifierKeyDownMark.removeValue(forKey: bindKey)
                                lastTapTime.removeValue(forKey: bindKey)
                                if secondTapPressed.remove(bindKey) != nil {
                                    let taps = tapCount.removeValue(forKey: bindKey) ?? 1
                                    pulseTaps(binding, count: taps, bindKey: bindKey)
                                } else {
                                    tapCount.removeValue(forKey: bindKey)
                                }
                            } else {
                                handleDeferredRelease(binding, bindKey: bindKey, now: nowMonotonic)
                            }
                        } else if binding.macroSteps?.isEmpty != false && (binding.repeatCount ?? 1) <= 1 {
                            fireOutputs(binding.outputs, press: false, inputIsAxis: inputIsAxis, owner: bindKey,
                                        restingCCValue: binding.input.axisDirection == nil ? 64 : 0)
                        } else if binding.macroSteps?.isEmpty == false, !binding.outputs.isEmpty {
                            // The outputs stacked beside a macro let go with the press.
                            fireOutputs(binding.outputs, press: false, inputIsAxis: inputIsAxis, owner: bindKey,
                                        restingCCValue: binding.input.axisDirection == nil ? 64 : 0)
                        }
                        // Stop-on-release: letting go asks the running chain
                        // to halt at its next press hop and release held steps.
                        // Not for an input that is never held (a voice phrase,
                        // a tap, a sequence): its release comes a poll later
                        // and cut every such macro after one step.
                        if binding.macroSteps?.isEmpty == false,
                           binding.macroInterruptOnRelease == true,
                           !Self.isNeverHeld(binding.input),
                           macrosInFlight.contains(bindKey) {
                            macroCancelRequests.insert(bindKey)
                        }
                    } else if isActive, !usesDeferred, row.hasContinuousOutputs,
                              let s = state ?? (Self.readsNoSlot(binding.input.type) ? Self.detachedState : nil) {
                        // Deferred bindings skip continuous firing: which
                        // action this press means is not decided yet. A row
                        // with nothing continuous (a held key) skips the call.
                        // MIDI bindings pass an empty controller state:
                        // their analog value comes from midiAxisValue, so
                        // a dial keeps scrolling with no gamepad attached.
                        fireContinuousOutputs(binding.outputs, input: binding.input, state: s, binding: binding)
                    } else if !isActive, !usesDeferred, !forcedOff, row.hasAbsoluteVolume,
                              // Inactive for being under threshold only: with
                              // its chord's held control up, or taken over,
                              // the volume followed the trigger anyway.
                              rowModifiers.allSatisfy({ inputIsActive($0, state: state, binding: nil) }),
                              !(rowModifiers.isEmpty && (chordClaimed.contains(plainKey)
                                  || chordLatched[joystickIndex]?.contains(plainKey) == true)),
                              let s = state ?? (Self.readsNoSlot(binding.input.type) ? Self.detachedState : nil) {
                        // Fader outputs follow the control's position even
                        // while the binding reads "inactive": a knob at 20%
                        // is below every press threshold but the volume
                        // should still be 20%.
                        fireContinuousOutputs(binding.outputs, input: binding.input, state: s, binding: binding)
                    }
                }
            }

            // Swap, not copy: shared with the dictionary's entry, the
            // scratch set's removeAll(keepingCapacity:) reallocated it on
            // every frame after one with anything active. The old entry is
            // now the scratch, held by nothing else.
            swap(&activeStates[joystickIndex, default: []], &scratchActiveSet)
            swap(&rowActiveStates[joystickIndex, default: []], &scratchRowActiveSet)
        }

        // The kill switch. Runs after the binding loop so it can reuse the
        // controller state already read this frame; it stays independent of
        // what the preset maps that button to.
        checkEmergencyHold(now: nowMonotonic)
        // The emergency stop (or a row's app action) may have stopped the
        // engine inside this frame. The rest of the frame ran on its local
        // copy and pressed the drive throttle again after the stop.
        guard isRunning else { return }
        // A stick not pushed this frame starts its ramp over next time.
        if !rampStart.isEmpty {
            rampStart = rampStart.filter { rampUsedThisFrame.contains($0.key) }
        }
        rampUsedThisFrame.removeAll(keepingCapacity: true)

        // One-stick drive mode (build 18). Runs after the binding loops so
        // its analog steering rides the same per-frame mouse flush below.
        // Releases every held key whenever drive is off or outputs pause.
        if let drive = preset.driveConfig, drive.enabled, !outputsBlocked {
            // Reuse the slot state already read by the binding loop when the
            // drive slot is one of the polled joysticks; only read again if the
            // drive slot sits outside that range.
            let driveSlot = driveReadSlot(drive, in: preset.joysticks)
            let dstate = stateByReadSlot[driveSlot] ?? controllerService.readControllerState(at: driveSlot)
            // No controller in the drive slot: nothing is held, rather than
            // the coast brake tapping S into whatever app is in front.
            let ax = dstate?.axes[drive.steerAxis] ?? 0
            let ay = dstate?.axes[drive.throttleAxis] ?? 0
            if dstate == nil {
                driveProcessor.releaseAll()
                if driveLiveState != nil { driveLiveState = nil }
            } else {
            // Steering is a speed per 120 Hz frame, like stick rows: as a
            // rate it goes through the pump with both Pointer speed sliders,
            // and no longer steers faster or slower with the poll rate.
            pendingMouseRateX += driveProcessor.process(drive, axisX: ax, axisY: ay, now: nowMonotonic)
            // Publish live telemetry at ~15 Hz so the editor's drive readout
            // can show gear / throttle without churning the UI at 120 Hz.
            if pollCount % 8 == 0 {
                let s = driveProcessor.liveState
                if driveLiveState != s { driveLiveState = s }
            }
            }
        } else {
            driveProcessor.releaseAll()
            if driveLiveState != nil { driveLiveState = nil }
        }

        if presetUsesVirtualPad { flushVirtualPad(blocked: outputsBlocked) }

        // Flush accumulated mouse and scroll deltas as a single CGEvent.
        // Skipped while outputsPaused so the editor can stay open over an
        // active touchpad-mouse preset without the cursor flying around.
        // (Deltas themselves are zeroed at the start of every frame.)
        if !outputsBlocked || pointerOnly {
            // The two Speed multipliers, Settings' and the preset's, apply
            // here, at the one place every pointer movement passes through.
            // Neither was read anywhere before: both sliders were inert.
            let gain = pointerGain
            let scrollGain = scrollGainCache
            // Stick speed is per 120 Hz frame; the pump wants pixels per second.
            MouseMotionPump.shared.setVelocity(x: pendingMouseRateX * 120 * gain, y: pendingMouseRateY * 120 * gain)
            MouseMotionPump.shared.addDisplacement(x: pendingMotionDeltaX * gain, y: pendingMotionDeltaY * gain)
            MouseMotionPump.shared.setScrollVelocity(x: pendingScrollRateX * 120 * scrollGain,
                                                     y: pendingScrollRateY * 120 * scrollGain)
            let pumped = MouseMotionPump.shared.takeMovedPixels()
            if pumped > 0 { StatsService.shared.recordMouseMotion(pixels: pumped) }
            let scrolled = MouseMotionPump.shared.takeScrolledUnits()
            if scrolled > 0 { StatsService.shared.recordScroll(ticks: scrolled) }
            // Convert the Float accumulator to whole pixels and carry the
            // fractional remainder into the next frame so slow motion is smooth.
            let totalX = pendingMouseDeltaX + mouseCarryX
            let totalY = pendingMouseDeltaY + mouseCarryY
            // Clamp before Int(): a malformed / imported preset with an absurd
            // speed could push the accumulator past Int range (a hard trap) or
            // to NaN. Normal deltas are a few pixels, far below this budget.
            let clampedX = totalX.isFinite ? max(-100_000, min(100_000, totalX)) : 0
            let clampedY = totalY.isFinite ? max(-100_000, min(100_000, totalY)) : 0
            let wholeX = Int(clampedX)
            let wholeY = Int(clampedY)
            mouseCarryX = clampedX - Float(wholeX)
            mouseCarryY = clampedY - Float(wholeY)
            if wholeX != 0 || wholeY != 0 {
                InputSimulator.shared.moveMouseScaled(deltaX: wholeX, deltaY: wholeY)
                StatsService.shared.recordMouseMotion(pixels: abs(wholeX) + abs(wholeY))
            }
            // Whole-pixel scroll with the fraction carried, exactly like the
            // cursor path: no dead band at low deflection, and fewer,
            // larger events instead of one single-pixel event per frame.
            let scrollX = pendingScrollDeltaX * scrollGain + scrollCarryX
            let scrollY = pendingScrollDeltaY * scrollGain + scrollCarryY
            let wholeScrollX = Int32(max(-100_000, min(100_000, scrollX.isFinite ? scrollX : 0)))
            let wholeScrollY = Int32(max(-100_000, min(100_000, scrollY.isFinite ? scrollY : 0)))
            scrollCarryX = scrollX - Float(wholeScrollX)
            scrollCarryY = scrollY - Float(wholeScrollY)
            if wholeScrollX != 0 || wholeScrollY != 0 {
                InputSimulator.shared.scrollWheel(deltaX: wholeScrollX, deltaY: wholeScrollY)
                StatsService.shared.recordScroll(ticks: Int(abs(wholeScrollX) + abs(wholeScrollY)))
            }
        }

        // Drain the touchpad per-frame deltas exactly once, after every binding
        // has read them via peekDelta. This lets two bindings on the same finger
        // and axis both see the motion (the old consumeDelta zeroed it on the
        // first read, so the second got 0). Unconditional so deltas can't pile
        // up and fling the cursor when outputs resume after a pause.
        TouchpadService.shared.endFrame()
        TouchpadService.second.endFrame()
        TouchpadService.steamRight.endFrame()
        updateIdlePolling(now: nowMonotonic)

        // Update active inputs for UI highlighting. Reuse the scratch
        // set so the union doesn't allocate a fresh container every
        // poll frame.
        scratchAllActiveSet.removeAll(keepingCapacity: true)
        for (_, states) in activeStates {
            scratchAllActiveSet.formUnion(states)
        }
        if scratchAllActiveSet != activeInputs {
            activeInputs = scratchAllActiveSet
        }
        // Mirror to the @Published copy at most 10 Hz so the highlighted row in
        // the editor doesn't trigger a full sheet re-render on every poll frame.
        // This is a trailing reconcile, not gated on a change this frame, so a
        // change that was throttled out still converges within ~0.1s instead of
        // leaving the published mirror permanently stale. Uses the monotonic
        // clock already captured at the top of pollControllers.
        // A key sequence that fired stays in the mirror for its lit time,
        // past the few polls its row is active; the trailing reconcile
        // clears it on the next window.
        if !keySequenceLitUntil.isEmpty {
            for (k, until) in keySequenceLitUntil where until <= nowMonotonic { keySequenceLitUntil.removeValue(forKey: k) }
        }
        let publishable = keySequenceLitUntil.isEmpty ? activeInputs : activeInputs.union(keySequenceLitUntil.keys)
        if activeInputsPublished != publishable,
           nowMonotonic - activeInputsLastFlush > 0.1 {
            activeInputsLastFlush = nowMonotonic
            activeInputsPublished = publishable
        }

        // Drain external motion / scroll deltas now that bindings have read
        // them. Buttons and held keys stay sticky until released.
        externalMouseDX.removeAll(keepingCapacity: true)
        externalMouseDY.removeAll(keepingCapacity: true)
        externalScrollDX.removeAll(keepingCapacity: true)
        externalScrollDY.removeAll(keepingCapacity: true)
        // This poll saw the quick taps; their releases go through now.
        externalDownSincePoll.removeAll(keepingCapacity: true)
        if !pendingExternalUps.isEmpty {
            let ups = pendingExternalUps
            pendingExternalUps.removeAll()
            for up in ups { ingestExternalEvent(up) }
        }
        // Deltas drained, double clicks timed out: the taps' answers follow.
        refreshBlockChordHeld()
    }

    /// One answer for "is this control down right now", whatever device
    /// it lives on. Keyboard, mouse, and MIDI inputs fire with no game
    /// controller connected; controller inputs need the slot's state.
    /// `row` is given for a row's own input, whose one-shot key the table
    /// holds; a held control's is built here.
    private func inputIsActive(_ input: InputEvent, state: ControllerState?, binding: BindingModel?, row: PollRow? = nil) -> Bool {
        // One-shot inputs are used up when read. Read each once per frame and
        // share the answer, so the chord pre-pass does not eat a Program
        // Change before its row sees it, and two rows on the same one fire.
        if Self.isOneShot(input) {
            // The touchpad group gate before the shared answer: a gesture
            // one group read (and used up) fired the other group's row too.
            if input.type == .touchpadGesture, let groups = touchGate(input.touchpadSurface),
               !groups.contains(pollingJoystickIndex) { return false }
            let key: String
            if let row {
                if let steam = row.oneShotSteamKey, pollingSteamGroup { key = steam } else { key = row.oneShotKey }
            } else {
                key = cachedKey(forInput: input)
            }
            if let seen = oneShotFrame[key] { return seen }
            let result = readInput(input, state: state, binding: binding)
            oneShotFrame[key] = result
            return result
        }
        return readInput(input, state: state, binding: binding)
    }

    /// A one-shot input (a Turn knob step, a tap on the Mac, a touchpad
    /// gesture) is active for a single frame, which continuous pointer and
    /// scroll outputs never saw, so they did nothing. Each step moves or
    /// scrolls once instead: a wheel notch, or a nudge of the row's speed.
    private func nudgePointer(for outputs: [OutputAction], owner: String) {
        guard !outputsBlocked || (pointerOnly && !touchpadHeldBack(owner: owner)) else { return }
        guard !touchpadSetupHolds(owner: owner) else { return }
        // Read first: it also refreshes the scroll gain the wheel case uses.
        let gain = pointerGain
        for output in outputs {
            let sign = output.resolvedMouseDirection == .positive ? 1 : -1
            switch output.type {
            case .mouseWheel:
                InputSimulator.shared.scrollWheelStep(axis: output.resolvedMouseAxis,
                                                      direction: output.resolvedMouseDirection,
                                                      lines: Int(scrollGainCache.rounded()))
            case .mouseMotion:
                // Scaled by both Pointer speed sliders, as every other row is;
                // at least a point, the low end can round to nothing.
                let distance = sign * max(1, Int((Float(max(1, output.speed ?? 6) * 4) * gain).rounded()))
                if output.resolvedMouseAxis == .horizontal {
                    InputSimulator.shared.moveMouseScaled(deltaX: distance, deltaY: 0)
                } else {
                    InputSimulator.shared.moveMouseScaled(deltaX: 0, deltaY: distance)
                }
            default:
                break
            }
        }
    }

    /// A one-shot input, or one that is made rather than held (a stick
    /// gesture, a button or key sequence): it fires when complete and its
    /// release follows a poll later. The editor asks this too.
    static func isNeverHeld(_ input: InputEvent) -> Bool {
        [.stickGesture, .buttonSequence, .keySequence].contains(input.type) || isOneShot(input)
    }

    /// Answers for one-shot inputs this frame; cleared at each frame start.
    private var oneShotFrame: [String: Bool] = [:]

    /// Inputs that read pressed for a moment and are never held. The editor
    /// asks this too, so the hold modes it offers cannot drift from it.
    static func isOneShot(_ input: InputEvent) -> Bool {
        switch input.type {
        case .touchpadGesture, .chassisTap, .voicePhrase: return true
        case .extMouse:
            // A double click's 200 ms window and a wheel notch are over at once.
            return [.doubleClick, .scrollX, .scrollY].contains(input.extMouseKind ?? .button)
        case .screenText:
            // A short press when the text appears; held while it shows.
            guard let id = input.screenTextID else { return false }
            return ScreenTextService.shared.watch(with: id)?.mode == .appears
        case .screenPixel:
            // A short press when the color changes; held while it shows.
            guard let id = input.screenPixelID else { return false }
            return ScreenPixelService.shared.watch(with: id)?.mode == .change
        case .midi:
            switch input.midiKind ?? .note {
            case .programChange, .transport: return true
            case .cc: return input.midiCCMode == .relative || input.midiCCMode == .trigger
            default: return false
            }
        default: return false
        }
    }

    /// The per-frame answer cache key. A relative CC row's Turn step is not
    /// part of `serialized`, so two Turn rows on the same CC with different
    /// steps shared one answer and the second step never applied.
    private func cachedKey(forInput input: InputEvent) -> String {
        if input.type == .midi, input.midiCCMode == .relative, let step = input.midiTurnStep {
            return input.serialized + " step \(step)"
        }
        // A Steam pad's right trackpad is its own instance: its taps are
        // not the PlayStation touchpad's, though the rows read the same.
        if input.type == .touchpadGesture, input.touchpadSurface != 1, pollingSteamGroup {
            return input.serialized + " steam"
        }
        return input.serialized
    }

    private func readInput(_ input: InputEvent, state: ControllerState?, binding: BindingModel?) -> Bool {
        // Each surface answers only the groups on the pad that feeds it.
        if [.touchpad, .touchpadRegion, .touchpadGesture].contains(input.type) {
            // A group whose pinned controller is away claims no surface, as
            // it claims no buttons.
            if slotForGroup[pollingJoystickIndex] == GameControllerService.noSlot { return false }
            if let groups = touchGate(input.touchpadSurface), !groups.contains(pollingJoystickIndex) { return false }
        }
        // A direction row limited to a region waits until its stick (or its
        // trigger) is inside it, read as that region's own row would be.
        // Only a region on the row's own stick or band counts: one left on
        // another stick after the row's axis changed is not shown, so it
        // must not gate either.
        if input.type == .axis, let gate = binding?.onlyInRegion,
           let found = StickRegionService.shared.region(with: gate),
           found.stickIndex == StickRegionService.gateKey(forAxis: input.index) {
            var inRegion = InputEvent(type: .stickRegion, index: found.stickIndex)
            inRegion.stickRegionID = gate
            guard readInput(inRegion, state: state, binding: nil) else { return false }
        }
        switch input.type {
        case .extKey, .extMouse:
            return checkExternalInput(input)
        case .keySequence:
            // Fed by the keyboard events as they arrive (ingestExternalEvent);
            // read as pressed for a few polls after its last key. By row id:
            // the uuidString key was built per row per poll. A held control
            // has no row, and was never fired under its input's text.
            return pollCount <= ((binding?.id).flatMap { keySequenceFiredUntil[$0] } ?? -1)
        case .midi:
            return checkMIDIInput(input, binding: binding,
                                  threshold: axisDeadzone(binding))
        default:
            if let s = state {
                return checkInput(input, state: s, binding: binding)
            }
            // These read their own service rather than a controller slot, so
            // they have to keep firing when no controller is connected at all
            // (a trackpad-only or tap-only preset is perfectly valid). Every
            // other type genuinely needs the slot's state.
            switch input.type {
            case .touchpad, .touchpadRegion, .touchpadGesture, .cursorRegion, .chassisTap, .screenPixel, .screenText, .voicePhrase:
                return checkInput(input, state: Self.detachedState, binding: binding)
            default:
                return false
            }
        }
    }

    /// Stand-in slot state for inputs that never read the controller.
    private static let detachedState = ControllerState()
    /// Inputs that do not come from a controller slot (MIDI, the Mac's
    /// keyboard and mouse, regions, taps, the touchpad feed). Their pointer
    /// and scroll outputs run with no controller in the group's slot.
    private static func readsNoSlot(_ type: InputType) -> Bool {
        switch type {
        case .midi, .extKey, .extMouse, .keySequence, .cursorRegion, .chassisTap, .screenPixel, .screenText, .voicePhrase,
             .touchpad, .touchpadRegion, .touchpadGesture: return true
        default: return false
        }
    }

    /// Holding the panic button on ANY connected controller for the
    /// configured time stops everything. Deliberately independent of the
    /// preset's bindings: if a preset has taken over the keyboard and mouse,
    /// the controller in your hands has to be a way out.
    private func checkEmergencyHold(now: TimeInterval) {
        let service = EmergencyStopService.shared
        guard service.controllerHoldEnabled else {
            panicHoldStart = nil
            return
        }
        guard emergencyHoldIsDown(useFrame: true) else {
            panicHoldStart = nil
            panicBuzzed = false
            return
        }
        guard let start = panicHoldStart else {
            panicHoldStart = now
            return
        }
        // A buzz a second in, so a hand holding on feels that the stop is
        // coming and can let go.
        // Only with time left: on a 1 second hold the warning landed on the
        // same frame as the stop.
        if !panicBuzzed, service.holdSeconds > 1, now - start >= 1 {
            panicBuzzed = true
            buzzEveryController(intensity: 0.5, ms: 150)
            // Heard and seen too: the pad being held may be one that cannot
            // rumble (the Access Controller, the Adaptive Controller) while
            // another connected pad buzzes in nobody's hands.
            #if DEBUG
            if TestCapture.active { TestCapture.note("hold warning sound") } else { NSSound(named: "Tink")?.play() }
            #else
            NSSound(named: "Tink")?.play()
            #endif
            let said = String(localized: "Keep holding to stop")
            AccessibilityNotification.Announcement(said).post()
            StatusHUD.shared.show(said, seconds: max(1, service.holdSeconds - 1))
        }
        if now - start >= service.holdSeconds {
            panicHoldStart = nil
            panicBuzzed = false
            service.stop(reason: .controllerHold)
        }
    }

    private var panicBuzzed = false

    func buzzEveryController(intensity: Float, ms: Int) {
        for c in controllerService.connectedControllers {
            FeedbackService.shared.vibrate(controller: c, intensity: intensity, durationMs: ms)
        }
        // The pads read directly that have a motor path, the way a Vibrate
        // row reaches them (see fireFeedback): a preset run from one of
        // these alone got no warning before the stop. Any other raw pad has
        // no motor path and stays still.
        for pad in controllerService.rawHIDGamepadSlots.values {
            if pad.profile?.layout == .steamController2026 {
                RawHIDGamepadService.shared.rumbleSteamController2026(gamepadID: pad.id, intensity: intensity, durationMs: ms)
            } else if !XInputUSBService.shared.rumble(key: pad.id, intensity: intensity, durationMs: ms) {
                RawHIDGamepadService.shared.rumbleEightBitDo(gamepadID: pad.id, intensity: intensity, durationMs: ms)
            }
        }
    }

    /// Whether the controller emergency hold is held on any pad right now:
    /// the button from Settings, with Start too when the default needs it,
    /// or Options alone on an Access Controller (its base profile sends
    /// neither Create nor Start).
    private static let padsWithNoBack: Set<ControllerModelID> = [.gameCubeAdapter, .gameCubeSwitch2, .nsoN64, .nsoGenesis]

    func emergencyHoldIsDown(useFrame: Bool = false) -> Bool {
        let service = EmergencyStopService.shared
        let button = service.controllerButton
        let needsStart = service.holdNeedsStart
        // Every slot with a controller in it, by the slot it sits in: a
        // group redirected to slot 1 left the pad in slot 0 unread, and a
        // count-based range missed a raw HID pad in a higher slot.
        // Lowest first, each once, with no Set and no sort per poll: the
        // answer is an OR, but a pad no group reads is read here, so the
        // order the reads happen in stays as it was.
        let details = controllerService.controllerDetails, raw = controllerService.rawHIDGamepadSlots
        let steamSlot = controllerService.steamControllerSlot
        var last = Int.min
        while true {
            var slot = Int.max
            for s in details.keys where s > last && s < slot { slot = s }
            for s in raw.keys where s > last && s < slot { slot = s }
            if let s = steamSlot, s > last, s < slot { slot = s }
            guard slot != Int.max else { break }
            last = slot
            // A racing wheel nothing holds is left to the game that may be
            // using it: reading it here would take it.
            if controllerService.racingWheelSlots[slot] != nil, !controllerService.racingWheelIsHeld(slot) { continue }
            // Prefer the state this frame already read.
            guard let state = (useFrame ? stateByReadSlot[slot] : nil) ?? controllerService.readControllerState(at: slot) else { continue }
            func down(_ standard: Int) -> Bool {
                // The Steam Controller numbers its buttons its own way: its
                // index 8 is D-pad up, so holding it stopped every preset.
                let index = slot == controllerService.steamControllerSlot
                    ? SteamControllerButton.index(forStandardButton: standard) : standard
                return index.map { (state.buttons[$0] ?? 0) > 0.5 } ?? false
            }
            // Nothing down: the layout below only decides which of the two
            // buttons count, and resolving it cost every frame for nothing.
            guard down(button) || down(EmergencyStopService.startButton) else { continue }
            if button == EmergencyStopService.defaultControllerButton {
                let layout = ControllerLayoutResolver.cachedMatch(service: controllerService, slot: slot)?.id
                if layout == .psAccess, down(EmergencyStopService.startButton) { return true }
                // A single Joy-Con has only one of Minus and Plus, so either
                // alone is the hold on it.
                if layout == .joyConLeft || layout == .joyConRight,
                   down(EmergencyStopService.defaultControllerButton) || down(EmergencyStopService.startButton) {
                    return true
                }
                // Pads with no Back button at all (the GameCube controllers,
                // the N64 and Genesis pads, anything that never sends 8):
                // Start alone is the hold, or it could never fire.
                let noBack = Self.padsWithNoBack
                // Matched with the hidden drawings too: these pads' drawings are
                // experimental and hidden in Release, where the shown-only
                // match found nothing and a Genesis pad (which sends a
                // button 8 that is Minus) could never fire the hold.
                let model = ControllerLayoutResolver.cachedMatchIncludingHidden(service: controllerService, slot: slot)
                if (model.map(noBack.contains) == true || state.buttons[EmergencyStopService.defaultControllerButton] == nil),
                   slot != controllerService.steamControllerSlot,
                   down(EmergencyStopService.startButton) {
                    return true
                }
            }
            if down(button) && (!needsStart || down(EmergencyStopService.startButton)) { return true }
        }
        return false
    }

    // MARK: - Starting again after a controller stop

    private var restartWatch: Timer?
    private var restartHoldStart: TimeInterval?

    /// After the controller hold stopped everything, the same hold starts
    /// the last preset again, so someone who runs the Mac from a controller
    /// is not left with a dead controller and no way back. Watches until a
    /// preset starts another way: a time limit stranded the person who
    /// rested longer than it.
    private var restartAction: (() -> Void)?
    private var restartReleased = false
    /// The watched preset is made for a Switch 2 controller: its Bluetooth
    /// link stays for as long as the watch does (see holdsSwitch2Search).
    private var restartWatchWantsSwitch2 = false

    func watchForRestartHold(for preset: Preset? = nil, _ restart: @escaping () -> Void) {
        restartWatch?.invalidate()
        restartHoldStart = nil
        restartAction = restart
        restartReleased = false
        // Pads read directly (raw HID, a DualSense's extra buttons) are only
        // decoded while something wants them; the engine let go at its stop,
        // so the hold would never be seen.
        RawHIDGamepadService.shared.setDecodingWanted(true, reason: "restartHold")
        DualSenseSupplementService.shared.setPollingWanted(true, reason: "restartHold")
        // The watch reads the GameController pads on main: their handlers too.
        controllerService.setControllersRead(true, reason: "restartHold")
        // Full-rate timers in the background, or App Nap spaced the watch's
        // ticks out behind a game and the hold was missed.
        AppActivity.shared.retain("restartHold")
        // The hold's buttons stay the app's, as while a preset runs: back
        // with macOS, Create's screenshot gesture could take the hold.
        let emergency = EmergencyStopService.shared
        controllerService.emergencyButtons = !emergency.controllerHoldEnabled ? []
            : emergency.holdNeedsStart ? [emergency.controllerButton, EmergencyStopService.startButton]
            : [emergency.controllerButton]
        // In the common modes, as the poll timer is: an alert left up (Turn
        // On Accessibility, Start X?) runs the modal mode, where a default
        // mode timer never fires and the hold could not start it again.
        let watch = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.restartTick() }
        }
        RunLoop.main.add(watch, forMode: .common)
        restartWatch = watch
        // Armed in the turn of the stop, the weighing that stop queued sees
        // it; armed later, the search starts again here.
        let wants = preset.map(Self.wantsSwitch2Bluetooth) ?? false
        if wants || restartWatchWantsSwitch2 { weighSwitch2SearchSoon() }
        restartWatchWantsSwitch2 = wants
    }

    private func restartTick() {
        guard !isRunning,
              EmergencyStopService.shared.controllerHoldEnabled, let restart = restartAction else {
            endRestartWatch(); return
        }
        let down = emergencyHoldIsDown()
        // The hold that stopped it has to be let go first.
        if !down { restartReleased = true; restartHoldStart = nil; return }
        guard restartReleased else { return }
        let now = CACurrentMediaTime()
        guard let start = restartHoldStart else { restartHoldStart = now; return }
        if now - start >= EmergencyStopService.shared.holdSeconds {
            endRestartWatch()
            buzzEveryController(intensity: 0.6, ms: 120)
            restart()
        }
    }

    private func endRestartWatch() {
        restartWatch?.invalidate()
        restartWatch = nil
        restartAction = nil
        RawHIDGamepadService.shared.setDecodingWanted(false, reason: "restartHold")
        DualSenseSupplementService.shared.setPollingWanted(false, reason: "restartHold")
        controllerService.setControllersRead(false, reason: "restartHold")
        AppActivity.shared.release("restartHold")
        // A start sets them again itself.
        if !isRunning { controllerService.emergencyButtons = [] }
        // The Switch 2 link the watch kept: weighed once the start that
        // ended the watch (if one did) has run.
        if restartWatchWantsSwitch2 {
            restartWatchWantsSwitch2 = false
            weighSwitch2SearchSoon()
        }
    }


    /// Remap a raw axis magnitude (0...1) through the binding's inner and
    /// outer deadzones. Below the inner deadzone the result is 0. Above the
    /// outer deadzone the result is 1. Between them the value is linearly
    /// scaled so the full 0...1 output range is reached without having to
    /// push the stick to the absolute mechanical limit.
    private func remapMagnitude(_ magnitude: Float, binding: BindingModel?) -> Float {
        let inner = axisDeadzone(binding)
        let outer = binding?.outerDeadzone ?? 1.0
        let safeOuter = max(min(outer, 1.0), inner + 0.01)  // never collapse the range
        let m = max(0, min(1, magnitude))
        if m <= inner { return 0 }
        if m >= safeOuter { return 1 }
        return (m - inner) / (safeOuter - inner)
    }

    // MARK: - External Input Ingestion

    /// Routes one event from `ExternalInputDeviceService` into the parallel
    /// state maps. Called on main, so no locking is needed - the 120 Hz
    /// poll loop reads the same maps from the same actor.
    /// Latest Force Touch pressure (0-1) and click stage from the Mac
    /// trackpad, fed by pressureChanged events while external-input
    /// monitoring runs.
    private var externalPressure: Float = 0
    private var externalPressureStage: Int = 0
    /// A double click is a moment, not a state: the second click stamps a
    /// short window during which a Double click row reads as pressed.
    private var externalDoubleClickUntil: [String: Date] = [:]
    /// Devices with a finger scroll gesture in progress, momentum included.
    private var externalScrollGestureActive: Set<String> = []

    /// Keys and buttons that went down since the last poll. A release of
    /// one of them waits for that poll, so a tap shorter than a frame (a
    /// page-turner pedal, a remote's shutter button) is still seen.
    private var externalDownSincePoll: Set<String> = []
    private var pendingExternalUps: [ExternalInputDeviceService.Event] = []

    /// The active preset's key sequence rows: the row's key, the serialized
    /// input the editor lights it by, its keys and its window, read on every
    /// key down.
    private var keySequenceRows: [(key: UUID, input: String, steps: [Int], windowMs: Int)] = []
    private var keySequenceRecognizers: [UUID: ButtonSequenceRecognizer] = [:]
    private var keySequenceFiredUntil: [UUID: Int] = [:]
    /// Serialized input to the monotonic time the row light stays on until.
    /// A sequence row is active for only three or four polls, and the
    /// editor's mirror is published at most every 100 ms, so the light Help
    /// promises was skipped whenever another row had changed just before.
    private var keySequenceLitUntil: [String: CFTimeInterval] = [:]

    private func feedKeySequences(_ code: Int) {
        guard !keySequenceRows.isEmpty else { return }
        let now = CACurrentMediaTime()
        for row in keySequenceRows {
            var r = keySequenceRecognizers[row.key] ?? .forEvents()
            r.windowMs = row.windowMs
            // One key down is one press: down, then up again at once.
            let fired = r.feed(down: [code], now: now, steps: row.steps)
            _ = r.feed(down: [], now: now, steps: row.steps)
            keySequenceRecognizers[row.key] = r
            if fired {
                keySequenceFiredUntil[row.key] = pollCount + 3
                // Lit for 150 ms in the mirror, and the next poll publishes
                // at once; the fired window itself stays short so the row's
                // outputs are not held any longer.
                keySequenceLitUntil[row.input] = now + 0.15
                activeInputsLastFlush = -.infinity
            }
        }
    }

    private func ingestExternalEvent(_ event: ExternalInputDeviceService.Event) {
        defer { refreshBlockChordHeld() }
        switch event {
        case .keyDown(let dev, let code):
            feedKeySequences(code)
            var s = externalKeysDown[dev] ?? []
            s.insert(code)
            externalKeysDown[dev] = s
            externalDownSincePoll.insert("k\(dev)/\(code)")
            // Pressed again: a release held back for the earlier tap is
            // over, or the key read as up while still held.
            pendingExternalUps.removeAll { if case .keyUp(let d, let c) = $0 { return d == dev && c == code }; return false }
        case .keyUp(let dev, let code):
            if externalDownSincePoll.contains("k\(dev)/\(code)") { pendingExternalUps.append(event); return }
            var s = externalKeysDown[dev] ?? []
            s.remove(code)
            externalKeysDown[dev] = s
        case .mouseButtonDown(let dev, let btn):
            var s = externalMouseButtonsDown[dev] ?? []
            s.insert(btn)
            externalMouseButtonsDown[dev] = s
            externalDownSincePoll.insert("m\(dev)/\(btn)")
            pendingExternalUps.removeAll { if case .mouseButtonUp(let d, let b) = $0 { return d == dev && b == btn }; return false }
        case .mouseButtonUp(let dev, let btn):
            if externalDownSincePoll.contains("m\(dev)/\(btn)") { pendingExternalUps.append(event); return }
            var s = externalMouseButtonsDown[dev] ?? []
            s.remove(btn)
            externalMouseButtonsDown[dev] = s
        case .mouseMove(let dev, let dx, let dy):
            externalMouseDX[dev] = (externalMouseDX[dev] ?? 0) + dx
            externalMouseDY[dev] = (externalMouseDY[dev] ?? 0) + dy
        case .scroll(let dev, let dx, let dy):
            externalScrollDX[dev] = (externalScrollDX[dev] ?? 0) + dx
            externalScrollDY[dev] = (externalScrollDY[dev] ?? 0) + dy
        case .pressureChanged(_, let value, let stage):
            externalPressure = value
            externalPressureStage = stage
        case .mouseDoubleClick(let dev, let btn):
            externalDoubleClickUntil["\(dev)/\(btn)"] = Date().addingTimeInterval(0.2)
        case .scrollGesture(let dev, let active):
            if active { externalScrollGestureActive.insert(dev) } else { externalScrollGestureActive.remove(dev) }
        case .tabletPoint(_, let pressure, let tiltX, let tiltY, let buttons):
            externalPen.pressure = pressure
            externalPen.tiltX = tiltX
            externalPen.tiltY = tiltY
            externalPen.buttons = buttons
        case .tabletProximity(_, let entering, let eraser):
            externalPen.inRange = entering
            externalPen.eraser = entering && eraser
            if !entering { externalPen.pressure = 0; externalPen.buttons = 0 }
        }
    }

    /// The pen tablet's state, from the tap's tablet events.
    private var externalPen = (pressure: Float(0), tiltX: Float(0), tiltY: Float(0), buttons: 0, inRange: false, eraser: false)

    /// Evaluates an external `.extKey` or `.extMouse` input against the
    /// parallel state maps. `nil` device ID matches any device - useful
    /// for bindings the user wants to fire from "any keyboard".
    private func checkExternalInput(_ input: InputEvent) -> Bool {
        switch input.type {
        case .extKey:
            // As the key arrives: two list entries are read under a twin.
            let hidCode = KeyCodeMap.canonicalInputCode(input.index)
            if let dev = input.extDeviceID {
                return externalKeysDown[dev]?.contains(hidCode) ?? false
            }
            for (_, set) in externalKeysDown where set.contains(hidCode) {
                return true
            }
            return false
        case .extMouse:
            switch input.extMouseKind ?? .button {
            case .button:
                let btn = input.index
                if let dev = input.extDeviceID {
                    return externalMouseButtonsDown[dev]?.contains(btn) ?? false
                }
                for (_, set) in externalMouseButtonsDown where set.contains(btn) {
                    return true
                }
                return false
            case .pressure:
                // Analog Force Touch press as a threshold input. 0.25 sits
                // just under the force of a normal click, so a deliberate
                // light press fires without requiring the full click.
                return externalPressure >= 0.25
            case .deepPress:
                return externalPressureStage >= 2
            case .doubleClick:
                let now = Date()
                if let dev = input.extDeviceID {
                    return (externalDoubleClickUntil["\(dev)/\(input.index)"] ?? .distantPast) > now
                }
                return externalDoubleClickUntil.contains { $0.key.hasSuffix("/\(input.index)") && $0.value > now }
            case .scrollGesture:
                if let dev = input.extDeviceID { return externalScrollGestureActive.contains(dev) }
                return !externalScrollGestureActive.isEmpty
            case .penPressure:
                return externalPen.pressure > ExternalInputDeviceService.penPressureThreshold
            case .penTiltX, .penTiltY:
                let value = input.extMouseKind == .penTiltX ? externalPen.tiltX : externalPen.tiltY
                switch input.axisDirection {
                case .negative: return value < -ExternalInputDeviceService.penTiltThreshold
                default: return value > ExternalInputDeviceService.penTiltThreshold
                }
            case .penButton:
                return externalPen.buttons & (1 << max(0, input.index)) != 0
            case .penEraser:
                return externalPen.eraser
            case .penInRange:
                return externalPen.inRange
            case .moveX, .moveY, .scrollX, .scrollY:
                // Half-axis style: positive direction means delta > 0, etc.
                // Threshold is 1 because HID deltas come through as integer
                // ticks that can be very small per frame.
                let delta: Int
                switch input.extMouseKind {
                case .moveX:
                    delta = input.extDeviceID.flatMap { externalMouseDX[$0] }
                        ?? externalMouseDX.values.reduce(0, +)
                case .moveY:
                    delta = input.extDeviceID.flatMap { externalMouseDY[$0] }
                        ?? externalMouseDY.values.reduce(0, +)
                case .scrollX:
                    delta = input.extDeviceID.flatMap { externalScrollDX[$0] }
                        ?? externalScrollDX.values.reduce(0, +)
                case .scrollY:
                    delta = input.extDeviceID.flatMap { externalScrollDY[$0] }
                        ?? externalScrollDY.values.reduce(0, +)
                default:
                    delta = 0
                }
                switch input.axisDirection {
                case .positive: return delta > 0
                case .negative: return delta < 0
                case .none:     return delta != 0
                }
            }
        default:
            return false
        }
    }

    // MARK: - Input Checking

    /// A stick gesture row: fed the stick once a poll, pressed for a few
    /// polls (about 25 ms) when its last flick lands, so the row's press,
    /// release and every row option run as for a quick button press.
    private func stickGestureActive(_ input: InputEvent, state: ControllerState, binding: BindingModel?) -> Bool {
        guard let steps = input.gestureSteps, !steps.isEmpty else { return false }
        let key = RecognizerKey(row: binding?.id, input: binding == nil ? input.serialized : nil, slot: pollingReadSlot)
        var entry = gestureRecognizers[key] ?? (StickGestureRecognizer(), -1, -1)
        if entry.poll != pollCount {
            entry.poll = pollCount
            entry.recognizer.reach = max(0.3, min(1, binding?.gestureReach ?? 0.8))
            entry.recognizer.windowMs = max(150, min(3000, binding?.gestureWindowMs ?? 600))
            entry.recognizer.maxFlickMs = max(0, min(3000, binding?.gestureFlickMs ?? 400))
            var x = Double(state.axes[input.index == 1 ? 2 : 0] ?? 0)
            var y = Double(state.axes[input.index == 1 ? 3 : 1] ?? 0)
            if binding?.invertAxis == true { x = -x; y = -y }
            if entry.recognizer.feed(x: x, y: y, now: CACurrentMediaTime(), steps: steps,
                                     matches: { StickGestureRecognizer.stepMatches($0, x: $1, y: $2, stick: input.index == 1 ? 1 : 0) }) {
                entry.pressedUntilPoll = pollCount + 2
            }
            gestureRecognizers[key] = entry
        }
        return pollCount <= entry.pressedUntilPoll
    }

    /// The buttons down in the group being polled, worked out once a poll
    /// for all its sequence rows: each row built the same Set again.
    private var sequenceDownFrame: (poll: Int, group: Int, down: Set<Int>) = (-1, -1, [])

    /// A button sequence row: fed the buttons down once a poll, pressed for
    /// a few polls when its last press lands, like a stick gesture.
    private func buttonSequenceActive(_ input: InputEvent, state: ControllerState, binding: BindingModel?) -> Bool {
        guard let steps = input.sequenceSteps, !steps.isEmpty else { return false }
        let key = RecognizerKey(row: binding?.id, input: binding == nil ? input.serialized : nil, slot: pollingReadSlot)
        var entry = sequenceRecognizers[key] ?? (ButtonSequenceRecognizer(), -1, -1)
        if entry.poll != pollCount {
            entry.poll = pollCount
            entry.recognizer.windowMs = max(150, min(3000, binding?.gestureWindowMs ?? 600))
            let touch = controllerService.sequenceTouchCodes(slot: pollingReadSlot).subtracting(steps)
            if sequenceDownFrame.poll != pollCount || sequenceDownFrame.group != pollingJoystickIndex {
                sequenceDownFrame = (pollCount, pollingJoystickIndex, ButtonSequenceRecognizer.downSet(state))
            }
            let down = touch.isEmpty ? sequenceDownFrame.down : sequenceDownFrame.down.subtracting(touch)
            if entry.recognizer.feed(down: down, now: CACurrentMediaTime(), steps: steps) {
                entry.pressedUntilPoll = pollCount + 2
            }
            sequenceRecognizers[key] = entry
        }
        return pollCount <= entry.pressedUntilPoll
    }

    /// A button's value as held or not. A trigger scanned as a button
    /// reports how far it is pulled: a row already held lets go a little
    /// below the half pull that pressed it, so a trigger resting near half
    /// is not a press and release on every reading. A plain button reads 0
    /// or 1 and is the same either way.
    nonisolated static func buttonHeld(_ value: Float, wasHeld: Bool) -> Bool {
        value > (wasHeld ? 0.45 : 0.5)
    }

    private func checkInput(_ input: InputEvent, state: ControllerState, binding: BindingModel? = nil) -> Bool {
        let axisThreshold = axisDeadzone(binding)

        switch input.type {
        case .button:
            return Self.buttonHeld(state.buttons[input.index] ?? 0, wasHeld: hysteresisActive)

        case .axis:
            guard let value = axisReading(state, input, binding) else { return false }
            // Release a little below the activation point, so sensor noise
            // at the edge is not a press and release every frame.
            let threshold = hysteresisActive ? axisThreshold * 0.9 : axisThreshold
            switch input.axisDirection {
            case .positive:
                return value > threshold
            case .negative:
                return value < -threshold
            case .none:
                return abs(value) > threshold
            }

        case .hat:
            guard let hat = state.hats[input.index] else { return false }
            // Inclusive (>=) comparisons so an exact-edge value of 0.5
            // counts as pressed. Many d-pads quantize to {-1, 0, +1};
            // the > variant was correct for those but missed analog
            // d-pads that report exactly the threshold value on a
            // slow-press transition.
            switch input.hatDirection {
            case .up:
                return hat.y >= hatThreshold
            case .down:
                return hat.y <= -hatThreshold
            case .left:
                return hat.x <= -hatThreshold
            case .right:
                return hat.x >= hatThreshold
            case .none:
                return false
            }

        case .touchpad:
            // A touchpad "axis" is considered active while the finger is in
            // contact AND there is non-trivial motion in the requested
            // direction since the last poll. Motion driven outputs read the
            // delta directly via processAxisInput.
            let finger = input.touchpadFinger ?? input.index
            let pad = touchService(input.touchpadSurface)
            guard pad.isFingerActive(finger),
                  let axis = input.touchpadAxis else { return false }
            // Peek without consuming so the continuous-output pass
            // later in the same poll frame still sees the delta. The
            // old code called consumeDelta here, zeroing the
            // accumulator, which broke analog touchpad-to-mouse
            // bindings (they fired once on swipe entry, then nothing).
            var value = pad.peekDelta(finger: finger, axis: axis)
            // Invert direction counts a swipe the other way, as the
            // continuous outputs do.
            if binding?.invertAxis == true { value = -value }
            // This is a per-frame delta as a fraction of the pad, not a
            // stick position, so a stick deadzone is the wrong yardstick by
            // three orders of magnitude: against the default 0.25 a finger
            // would have to cross a quarter of the pad inside one 8 ms poll
            // to count, so no swipe ever activated the row and nothing was
            // output. Anything past a pixel or so of real movement counts.
            let moved = Self.touchpadMotionThreshold
            switch input.axisDirection {
            case .positive: return value > moved
            case .negative: return value < -moved
            case .none:     return abs(value) > moved
            }

        case .touchpadRegion:
            // Press for as long as any finger sits inside the named region.
            // A Steam Controller's left trackpad (surface 1) has its own.
            guard let id = input.touchpadRegionID else { return false }
            return touchService(input.touchpadSurface).isRegionPressed(id, active: hysteresisActive)

        case .cursorRegion:
            // Mac-trackpad / mouse analog of `.touchpadRegion`: press
            // while the cursor sits inside a user-defined screen rect.
            // Position is fed continuously by ExternalInputDeviceService's
            // CGEventTap as the cursor moves.
            guard let id = input.cursorRegionID else { return false }
            return CursorRegionService.shared.isRegionPressed(id, active: hysteresisActive)

        case .screenPixel:
            // What the screen shows at the watch's point: held while the
            // color matches, or a short press when it changes, as the
            // watch says. The service samples while the preset runs.
            guard let id = input.screenPixelID else { return false }
            return ScreenPixelService.shared.isPressed(id)

        case .screenText:
            // Words read inside an area of the screen: held while they show,
            // or a short press when they appear.
            guard let id = input.screenTextID else { return false }
            return ScreenTextService.shared.isPressed(id)

        case .voicePhrase:
            // A short press each time the phrase is heard.
            guard let id = input.voicePhraseID else { return false }
            return VoicePhraseService.shared.isPressed(id)

        case .stickRegion:
            // Joystick stick analog of `.touchpadRegion`: press
            // while the stick at input.index (0 = left, 1 = right)
            // is deflected into the named region. We respect the
            // binding's deadzone (so resting drift can't fire a
            // center region) and invertAxis (so a flipped-stick
            // binding sees the region in the same logical orientation
            // the user drew it).
            guard let id = input.stickRegionID else { return false }
            // A band on one axis's travel: the band is its own threshold,
            // so no deadzone gate; Invert turns the travel over.
            if let found = StickRegionService.shared.region(with: id),
               StickRegionService.isBandKey(found.stickIndex) {
                let axis = found.stickIndex - StickRegionService.bandKeyBase
                let oneWay = StickRegionService.axisIsOneWay(axis)
                    || controllerService.axisReadsOneWay(slot: pollingReadSlot, index: axis)
                let v = state.axes[axis] ?? 0
                var f = StickRegionService.travelFraction(axis: axis, value: v, oneWay: oneWay)
                if binding?.invertAxis == true { f = 1 - f }
                // A two-way axis at rest sits half way: a band that covers the
                // middle and reaches past the deadzone (50 to 100 for "pushed
                // right") waits until the control is pushed. A band that sits
                // inside the deadzone is about rest and still fires there.
                // Released a little inside the deadzone edge while the row
                // holds, as the zone's own edges are, so a stick resting on
                // the deadzone radius does not chatter.
                let gate = hysteresisActive ? axisThreshold * 0.9 : axisThreshold
                if !oneWay, abs(v) < gate,
                   found.region.minY < 0.5 - Double(axisThreshold) / 2 || found.region.maxY > 0.5 + Double(axisThreshold) / 2 {
                    return false
                }
                return StickRegionService.shared.isBandPressed(id, fraction: f, active: hysteresisActive)
            }
            // Pull the two axes for the requested stick.
            let xAxisIdx = input.index == 1 ? 2 : 0
            let yAxisIdx = input.index == 1 ? 3 : 1
            var xRaw = state.axes[xAxisIdx] ?? 0
            var yRaw = state.axes[yAxisIdx] ?? 0
            // Deadzone gate: if the stick magnitude is below the
            // threshold, no region fires - prevents drift-driven
            // false positives. A little lower while the row holds, as
            // the zone's edges are, so the rim of the deadzone does not
            // chatter.
            if hypot(xRaw, yRaw) < (hysteresisActive ? axisThreshold * 0.9 : axisThreshold) { return false }
            if binding?.invertAxis == true {
                xRaw = -xRaw
                yRaw = -yRaw
            }
            // Pass the corrected values directly. Re-packing them into a
            // cloned axes dict copied the slot's whole dictionary every
            // deflected frame just to override these two entries.
            return StickRegionService.shared.isRegionPressed(id, x: xRaw, y: yRaw, active: hysteresisActive)

        case .stickGesture:
            return stickGestureActive(input, state: state, binding: binding)

        case .buttonSequence:
            return buttonSequenceActive(input, state: state, binding: binding)

        case .keySequence:
            return pollCount <= ((binding?.id).flatMap { keySequenceFiredUntil[$0] } ?? -1)

        case .touchpadGesture:
            // Touchpad gestures (two-finger tap, etc.) are edge-fire:
            // TouchpadService sets a one-shot flag when it detects the
            // gesture; consumeGesture returns true exactly once and
            // resets. The MappingEngine treats that single-frame pulse
            // as a press + release, which fires whatever output the
            // user bound. Multiple bindings on the same gesture all
            // see the flag inside this poll frame because consume only
            // resets once they've all read true once - no, wait:
            // consume clears immediately. If two bindings reference
            // the same gesture, only one fires. That's intended:
            // stack bindings live in the SAME row's outputs[], not
            // separate rows.
            guard let kind = input.touchpadGestureKind else { return false }
            return touchService(input.touchpadSurface).consumeGesture(kind)

        case .motion:
            // Motion is treated as a half-axis: pick the channel and
            // direction the binding asked for, threshold on a small dead
            // zone so resting drift doesn't fire the binding.
            guard let channel = input.motionChannel,
                  let raw = state.motion[channel] else { return false }
            // Motion off still reads the row that switches it: a shake bound
            // to Motion On / Off, or to Re-zero Motion, had no way back on.
            if currentSlotMotionMuted,
               // In any of its lists: a Hold, a double tap or a macro step
               // that switched motion off left the row deaf for good.
               !(binding.map { Self.everyOutput(of: $0).contains { o in
                   o.type == .appAction && (o.appActionKind == .toggleMotion || o.appActionKind == .rezeroMotion) } } ?? false) {
                return false
            }
            // A row that presses keys, buttons, or MIDI is a half-axis switch:
            // its own direction, past its deadzone. The either-way firing
            // below is for pointer rows, which zero the half they do not own;
            // for a key it meant "Gyro Y +" pressed on any tilt, even tremor.
            if let binding, !Self.drivesPointer(binding) {
                let value = fromNeutralValue(raw, channel: channel, binding: binding)
                let deadzone = binding.deadzone ?? Float(Self.motionDefaultDeadzone(binding))
                // Let go a little inside the press point, as axes do, so a
                // lean held at the edge holds the key instead of chattering.
                let fires = Self.motionFires(value: value, direction: input.axisDirection,
                                             invert: binding.invertAxis ?? false,
                                             deadzone: hysteresisActive ? deadzone * 0.9 : deadzone)
                // A jab stops as hard as it starts, which read as the opposite
                // jab: after one way fires, the other way of that accel
                // channel waits a moment.
                if [.accelX, .accelY, .accelZ].contains(channel), input.axisDirection != .none {
                    let key = anchorKey(pollingJoystickIndex, channel)
                    let sign = (input.axisDirection == .positive) != (binding.invertAxis == true) ? 1 : -1
                    let now = CACurrentMediaTime()
                    if let lock = accelLock[key], lock.sign != sign, now < lock.until { return false }
                    if fires { accelLock[key] = (sign, now + 0.2) }
                }
                return fires
            }
            // Both half-axis rows fire whenever there is anything to move;
            // each zeroes the half it does not own when it computes its delta.
            if let pending = pendingTilt(group: pollingJoystickIndex, channel: channel, state: state,
                                         deadzone: binding?.deadzone) {
                // Pointing: fire while the pointer still has offset to cover.
                // 0.0003 rad is under a third of a pixel at Speed 6.
                return abs(pending) > 0.0003
            }
            let correction = state.motionCorrection[channel] ?? 0
            return abs(fromNeutralValue(raw, channel: channel, binding: binding)) >= 0.005 || abs(correction) > 0.00001

        case .extKey, .extMouse:
            // Routed through `checkExternalInput` instead; this branch is
            // only reachable from legacy code paths that don't expect
            // external types.
            return checkExternalInput(input)

        case .chassisTap:
            // Edge-fire, exactly like a touchpad gesture: the service raises a
            // one-shot flag when a tap group closes and holds it briefly so
            // the poll loop sees a press and then a release.
            return ChassisTapService.shared.consumeTap(count: input.index)

        case .midi:
            return checkMIDIInput(input, binding: binding, threshold: axisThreshold)
        }
    }

    /// Deadzone for a motion row that works as a switch, when the row sets
    /// none: gyro rad/s or accelerometer g, the same default the row's
    /// Motion panel shows.
    nonisolated static let motionSwitchDeadzone: Double = 0.25

    /// Whether a motion reading fires a switch-style row. Shared with the
    /// row's Motion panel so the green light matches what the engine does.
    nonisolated static func motionFires(value: Float, direction: AxisDirection?, invert: Bool, deadzone: Float) -> Bool {
        let v = invert ? -value : value
        switch direction {
        case .positive: return v > deadzone
        case .negative: return v < -deadzone
        default:        return abs(v) > deadzone
        }
    }

    /// A Mac keyboard modifier row (left Command) that also sends that same
    /// modifier as an output (Command Tab) can never see the key let go:
    /// while the app holds the key, the key reads down. The output dropped
    /// it, and the person's own finger already holds it, so Command Tab
    /// still works and the key is released when they let go.
    ///
    /// The groups with those outputs dropped, and for each such row the
    /// modifier it dropped. Its other keys still carry that modifier while
    /// the person holds it (see InputSimulator.scopedModifierFlags): a
    /// posted key writes all of its flags, so without it Command Tab went
    /// out as a plain Tab.
    nonisolated static func selfModifierRows(_ groups: [JoystickMapping]) -> (groups: [JoystickMapping], dropped: [UUID: Int]) {
        var groups = groups
        var dropped: [UUID: Int] = [:]
        for g in groups.indices {
            for r in groups[g].bindings.indices {
                let input = groups[g].bindings[r].input
                // fn and Caps Lock are polled keys too: a row on fn that also
                // sent fn never saw its own release and stayed held.
                guard input.type == .extKey,
                      (224...231).contains(input.index) || input.index == KeyCodeMap.globeFnCode || input.index == 57
                else { continue }
                // Caps Lock toggles rather than holds: its press already
                // toggled it, so it is no scope for the row's other keys.
                let toggles = input.index == 57
                let row = groups[g].bindings[r]
                // Only what fires while the key is physically down: on a tap
                // or double tap row the tap and double-tap actions go out
                // after the key is let go, when there is no finger to supply
                // the modifier, so they keep it (Shift Command 4 on a double
                // tap became Command 4). The engine never reads a key it holds
                // itself, so a pulse after release cannot latch the input.
                let deferred = row.macroSteps == nil && (row.holdOutputs != nil || row.doubleTapOutputs != nil || row.tripleTapOutputs != nil)
                let heldLists = deferred ? [row.holdOutputs].compactMap { $0 }
                                         : [row.outputs] + [row.holdOutputs].compactMap { $0 }
                if !toggles, heldLists.contains(where: { $0.contains { $0.type == .key && $0.keyCode == input.index } }) {
                    dropped[row.id] = input.index
                }
                func strip(_ list: [OutputAction]) -> [OutputAction] {
                    list.filter { !($0.type == .key && $0.keyCode == input.index) }
                }
                if !deferred { groups[g].bindings[r].outputs = strip(groups[g].bindings[r].outputs) }
                groups[g].bindings[r].holdOutputs = groups[g].bindings[r].holdOutputs.map(strip)
            }
        }
        return (groups, dropped)
    }

    /// Rows that move the pointer from their input. Not scroll: the scroll
    /// path has no motion branch, so a tilt-to-scroll row counted as a
    /// pointer row fired whichever way the pad turned, at full speed, and a
    /// tilt-forward and tilt-back pair canceled out. A motion row that
    /// scrolls is a direction switch past its deadzone, like a key row.
    /// A one-way MIDI CC from a 0 to 1 magnitude: 0.5 sends 64. Shared with
    /// the Test Bench, which checked its own arithmetic before.
    nonisolated static func ccValue(magnitude: Float) -> Int {
        guard magnitude.isFinite else { return 0 }
        return Int((max(0, min(1, magnitude)) * 127).rounded())
    }

    /// A CC from -1 to 1 for a stick read both ways, centered on 64: full
    /// down is 0, full up 127 (64 steps below, 63 above, so each end is
    /// reached and a release's 64 is the middle).
    nonisolated static func ccValue(centered v: Float) -> Int {
        guard v.isFinite else { return 64 }
        let c = max(-1, min(1, v))
        return max(0, min(127, 64 + Int((c < 0 ? c * 64 : c * 63).rounded())))
    }

    /// A stick read both ways, through the row's deadzones with its sign
    /// kept: 0 inside the deadzone, then a smooth rise to 1 or -1 at Full
    /// push, so the value leaves the center gently instead of jumping.
    nonisolated static func bipolarValue(_ v: Float, inner: Float, outer: Float) -> Float {
        guard v.isFinite else { return 0 }
        let safeOuter = max(min(outer, 1.0), inner + 0.01)
        let m = max(0, min(1, abs(v)))
        if m <= inner { return 0 }
        let mag = m >= safeOuter ? 1 : (m - inner) / (safeOuter - inner)
        return v < 0 ? -mag : mag
    }

    /// The side of the stick, for a row set to both ways ("+/-") that
    /// drives an output with a direction of its own (Mouse Motion, Mouse
    /// Wheel): -1 on the stick's negative side, where the output runs the
    /// other way, else 1. A row with a direction stored is always 1: the
    /// output's own direction stands.
    nonisolated static func bothWaysSide(_ value: Float, direction: AxisDirection?) -> Float {
        direction == nil && value < 0 ? -1 : 1
    }

    /// The same for a row at full speed (Variable Sensitivity off), which
    /// keeps running with the stick let go when it is latched on: below
    /// the point where the row lets go (`restBelow`) the reading is a
    /// resting stick's noise and no side, so the output's own direction
    /// stands, as it did before the side counted.
    nonisolated static func bothWaysSide(_ value: Float, direction: AxisDirection?, restBelow: Float) -> Float {
        abs(value) > restBelow ? bothWaysSide(value, direction: direction) : 1
    }

    private func bipolarValue(_ v: Float, binding: BindingModel?) -> Float {
        Self.bipolarValue(v, inner: axisDeadzone(binding), outer: binding?.outerDeadzone ?? 1.0)
    }

    /// Pitch bend from -1 to 1, centered on 8192: full down is 0, full up
    /// 16383 (the halves differ by one step, so each end is reached).
    nonisolated static func pitchBendValue(_ v: Float) -> Int {
        guard v.isFinite else { return 8192 }
        let c = max(-1, min(1, v))
        return max(0, min(16383, 8192 + Int((c < 0 ? c * 8192 : c * 8191).rounded())))
    }

    nonisolated static func drivesPointer(_ binding: BindingModel) -> Bool {
        binding.outputs.contains { $0.type == .mouseMotion }
    }

    /// Evaluates a `.midi` input against MIDIInputService's live state.
    /// Notes and program changes behave like buttons; CC, pitch bend, and
    /// aftertouch are continuous, so they threshold like an axis and can
    /// also drive analog outputs through `midiAxisValue`.
    private func checkMIDIInput(_ input: InputEvent,
                                binding: BindingModel?,
                                threshold: Float) -> Bool {
        let service = MIDIInputService.shared
        let channel = input.midiChannel
        let device = input.midiDeviceID

        switch input.midiKind ?? .note {
        case .note:
            return service.isNoteDown(input.index, channel: channel, deviceID: device)

        case .programChange:
            // Momentary: true for exactly one poll frame after arrival.
            return service.consumeProgramChange(input.index, channel: channel, deviceID: device)

        case .transport:
            // Momentary like Program Change; transport has no channel.
            return service.consumeTransport(UInt8(clamping: input.index), deviceID: device)

        case .cc:
            switch input.midiCCMode ?? .threshold {
            case .threshold:
                // A knob at rest reads its last value, so a plain "CC moved"
                // binding uses the halfway point as the press threshold -
                // that matches how a sustain pedal or a switch-style CC
                // (0 = off, 127 = on) behaves, which is the common case.
                // A control that sends the same value on every press and
                // nothing between (a foot switch sending 127 each time) is
                // read as one press per message: the service knows which.
                if input.axisDirection != .negative {
                    return service.ccSwitchDown(input.index, channel: channel, deviceID: device)
                }
                guard let value = service.ccValue(input.index, channel: channel, deviceID: device) else {
                    return false
                }
                return Float(value) / 127.0 < 0.5

            case .trigger:
                // Every message is one press, whatever its value.
                return service.ccTriggerDown(input.index, channel: channel, deviceID: device)

            case .centered:
                // Dial mode: center (64) is zero and the binding behaves
                // like a stick axis, so the same deadzone that gates a
                // stick gates the dial. The + direction is the right half
                // of the knob, - the left half.
                guard let raw = service.ccValue(input.index, channel: channel, deviceID: device) else {
                    return false
                }
                var v = MappingEngine.dialValue(raw)
                if binding?.invertAxis == true { v = -v }
                switch input.axisDirection {
                case .positive: return v > threshold
                case .negative: return v < -threshold
                case .none:     return abs(v) > threshold
                }

            case .relative:
                // Turn mode: every few raw units of travel in the bound
                // direction is one step, delivered as a press frame
                // followed by a forced release frame so consecutive
                // steps arrive as distinct key presses.
                let up = (input.axisDirection ?? .positive) != .negative
                let key = (binding?.id).map { turnConsumerKey($0, up: up) } ?? (up ? "scan+" : "scan-")
                let step = max(1, min(32, input.midiTurnStep ?? 4))
                return service.consumeRelativeStep(cc: input.index, channel: channel,
                                                   deviceID: device, up: up,
                                                   consumerKey: key, stepUnits: step)
            }

        case .pitchBend:
            let value = service.pitchBendValue(channel: channel, deviceID: device)
            let v = (binding?.invertAxis == true) ? -value : value
            switch input.axisDirection {
            case .positive: return v > threshold
            case .negative: return v < -threshold
            case .none:     return abs(v) > threshold
            }

        case .aftertouch:
            let value = Float(service.aftertouchValue(channel: channel, deviceID: device)) / 127.0
            return value > threshold
        }
    }

    /// A Turn row's consumer keys ("uuid+" and "uuid-"), built once per row
    /// rather than a uuidString and a join per row per poll.
    private var turnConsumerKeys: [UUID: (up: String, down: String)] = [:]
    private func turnConsumerKey(_ id: UUID, up: Bool) -> String {
        if let keys = turnConsumerKeys[id] { return up ? keys.up : keys.down }
        let s = id.uuidString
        let keys = (up: s + "+", down: s + "-")
        turnConsumerKeys[id] = keys
        return up ? keys.up : keys.down
    }

    /// A MIDI control with a position (a knob in Switch or Dial mode, the
    /// pitch wheel, aftertouch), as opposed to notes and Turn knobs.
    static func isContinuousMIDI(_ input: InputEvent) -> Bool {
        guard input.type == .midi else { return false }
        switch input.midiKind ?? .note {
        case .pitchBend, .aftertouch: return true
        // Only a knob in Dial mode: in Switch mode the row is a switch at the
        // halfway point, and following its value there could never send 1
        // to 63 and dropped to 0 at the middle.
        case .cc: return (input.midiCCMode ?? .threshold) == .centered
        default: return false
        }
    }

    /// An axis, or a MIDI control with a position, as the CC and pitch bend
    /// outputs follow it (inverted when the row says so).
    private func continuousReading(_ state: ControllerState, _ input: InputEvent, _ binding: BindingModel?) -> Float? {
        if input.type == .axis { return axisReading(state, input, binding) }
        guard Self.isContinuousMIDI(input), var v = midiAxisValue(input) else { return nil }
        if binding?.invertAxis == true { v = -v }
        return v
    }

    /// An axis as a row reads it: inverted when the row says so, and over
    /// its whole travel when the control rests at one end (a pedal or a
    /// throttle): 0 at rest to 1 at the far end on the row's side, so the
    /// row answers from the first bit of travel instead of from the middle.
    /// `smoothed` runs the stick filter on the raw reading, before this
    /// row's Invert and full travel: the filter is shared per axis across
    /// rows, so two rows on one stick with different Invert must feed it
    /// the same value.
    func axisReading(_ state: ControllerState, _ input: InputEvent, _ binding: BindingModel?,
                     smoothed: Bool = false) -> Float? {
        guard var v = state.axes[input.index] else { return nil }
        if smoothed { v = smoothedAxis(v, joystick: pollingJoystickIndex, axis: input.index) }
        if binding?.invertAxis == true { v = -v }
        // Not on the trigger slots, which already read 0 to 1, nor on an
        // axis the pad itself reads 0 to 1 (a Logitech wheel's clutch), which
        // then read half pressed at rest.
        if binding?.fullTravel == true, input.index != 4, input.index != 5,
           !controllerService.axisReadsOneWay(slot: pollingReadSlot, index: input.index) {
            switch input.axisDirection {
            case .positive: v = max(0, min(1, (v + 1) / 2))
            case .negative: v = -max(0, min(1, (1 - v) / 2))
            case .none: break
            }
        }
        return v
    }

    /// Absolute 0...1 position of a continuous input, for outputs that
    /// FOLLOW the control rather than react to it (system volume). A CC
    /// knob reports its raw position regardless of knob mode; the pitch
    /// wheel and full-range axes map -1...1 onto 0...1; triggers and
    /// aftertouch are naturally 0...1 already.
    private func absolutePosition(for input: InputEvent, state: ControllerState, binding: BindingModel?) -> Float? {
        switch input.type {
        case .midi:
            let service = MIDIInputService.shared
            switch input.midiKind ?? .note {
            case .cc:
                guard let v = service.ccValue(input.index, channel: input.midiChannel,
                                              deviceID: input.midiDeviceID) else { return nil }
                return Float(v) / 127.0
            case .pitchBend:
                let v = service.pitchBendValue(channel: input.midiChannel,
                                               deviceID: input.midiDeviceID)
                return (v + 1) / 2
            case .aftertouch:
                return Float(service.aftertouchValue(channel: input.midiChannel,
                                                     deviceID: input.midiDeviceID)) / 127.0
            case .note, .programChange, .transport:
                return nil
            }
        case .axis:
            // Inverted as the row says, like the CC and pitch bend outputs.
            guard var v = axisReading(state, input, binding) else { return nil }
            switch input.axisDirection {
            case .positive: return max(0, min(1, v))
            case .negative: return max(0, min(1, -v))
            case .none:
                v = max(-1, min(1, v))
                return (v + 1) / 2
            }
        default:
            return nil
        }
    }

    /// Continuous value for a `.midi` input, normalized to the same
    /// -1...1 range the axis outputs (mouse motion, scroll) expect.
    /// Returns nil for message families that aren't continuous.
    func midiAxisValue(_ input: InputEvent) -> Float? {
        let service = MIDIInputService.shared
        let channel = input.midiChannel
        let device = input.midiDeviceID
        switch input.midiKind ?? .note {
        case .cc:
            guard let v = service.ccValue(input.index, channel: channel, deviceID: device) else { return nil }
            switch input.midiCCMode ?? .threshold {
            case .centered:
                // Signed dial position, -1 at full left through +1 at
                // full right, center = 0.
                return MappingEngine.dialValue(v)
            case .threshold:
                // A minus row is active below the middle, so its strength
                // grows toward 0 and is signed for the half-axis filter.
                if input.axisDirection == .negative { return -(1 - Float(v) / 127.0) }
                return Float(v) / 127.0
            case .relative, .trigger:
                // Turn and Trigger have no standing position; they are
                // read as presses in checkMIDIInput.
                return nil
            }
        case .pitchBend:
            return service.pitchBendValue(channel: channel, deviceID: device)
        case .aftertouch:
            return Float(service.aftertouchValue(channel: channel, deviceID: device)) / 127.0
        case .note, .programChange, .transport:
            return nil
        }
    }

    // MARK: - Output Firing

    /// One poll step of a turbo run: fires when the gap has elapsed, with the
    /// row's interval (ms takes precedence over the older presses-per-second),
    /// an optional random +/- on every gap, and an optional press limit.
    /// Returns false once the limit is reached so a toggled run can stop.
    /// Each turbo row's next gap, drawn when it last fired.
    private var turboNextInterval: [String: Double] = [:]

    /// True while turboTick fires a pulse, so its clicks go out as single
    /// clicks rather than chaining into double and triple clicks.
    private var firingTurboPulse = false

    /// Each row's turbo pulse that is down and not yet let go.
    private var turboPulseDown: [String: (pulse: Int, outputs: [OutputAction], axis: Bool)] = [:]
    private var turboPulseCounter = 0

    private func turboTick(_ binding: BindingModel, bindKey: String, inputIsAxis: Bool, now: CFTimeInterval) -> Bool {
        let maxCount = binding.turboMaxCount ?? 0
        let fired = turboCounts[bindKey] ?? 0
        if maxCount > 0, fired >= maxCount { return false }
        let base: Double
        if let ms = binding.turboIntervalMs, ms > 0 {
            base = Double(max(5, min(60_000, ms))) / 1000
        } else {
            // Clamp the rate so a zero or negative value from a malformed
            // preset cannot produce an infinite interval. 1 Hz to 60 Hz.
            base = 1.0 / Double(max(1, min(60, binding.turboRate ?? 10)))
        }
        // The gap to wait, drawn once per fire. Drawing a fresh random gap
        // on every 120 Hz poll made the wait the shortest of many draws, so
        // "vary by N ms" sped clicking up instead of spreading it evenly.
        let releaseDelay = min(0.08, base * 0.4)
        let interval = turboNextInterval[bindKey] ?? base
        let lastFire = turboTimestamps[bindKey] ?? -.infinity
        guard now - lastFire >= interval else { return true }
        var next = base
        if let jitter = binding.turboJitterMs, jitter > 0 {
            next = base + Double.random(in: -Double(jitter)...Double(jitter)) / 1000
        }
        // Never before the previous press has been let go, or two presses
        // run together into one. 2 ms of air is enough; the 10 ms this used
        // to add held a 5 to 10 ms turbo to every second frame.
        turboNextInterval[bindKey] = max(releaseDelay + 0.002, next)
        // The previous pulse not let go yet (the main thread stalled past
        // the gap): let go now, or this press found the key still down,
        // went nowhere, and was counted anyway, so Stop after N sent fewer.
        if let pending = turboPulseDown[bindKey] {
            turboPulseDown[bindKey] = nil
            fireOutputs(pending.outputs, press: false, inputIsAxis: pending.axis, owner: bindKey)
        }
        let pulseOutputs = Self.turboPulseOutputs(binding.outputs)
        firingTurboPulse = true
        fireOutputs(pulseOutputs, press: true, inputIsAxis: inputIsAxis, owner: bindKey)
        firingTurboPulse = false
        turboCounts[bindKey] = fired + 1
        // Release after ~40% of the gap (capped so slow auto-clicks still
        // feel like clicks). engineGeneration guards a stop() in between.
        let gen = engineGeneration
        // On a stick or trigger, a CC or pitch bend follows the stick on the
        // continuous path; a pulse release sent its rest value (CC 0, bend
        // center) ten times a second, so the value flickered. The rest value
        // goes out once, when the row really lets go (TURBO END).
        let outputs = inputIsAxis
            ? pulseOutputs.filter { $0.type != .midiCC && $0.type != .midiPitchBend }
            : pulseOutputs
        let axisFlag = inputIsAxis
        turboPulseCounter &+= 1
        let pulse = turboPulseCounter
        turboPulseDown[bindKey] = (pulse, outputs, axisFlag)
        DispatchQueue.main.asyncAfter(deadline: .now() + releaseDelay) { [weak self] in
            guard let self = self, self.engineGeneration == gen,
                  self.turboPulseDown[bindKey]?.pulse == pulse else { return }
            self.turboPulseDown[bindKey] = nil
            self.fireOutputs(outputs, press: false, inputIsAxis: axisFlag, owner: bindKey)
        }
        // Due times advance by the gap rather than snapping to the poll
        // frame, so the rate averages what the editor shows (a 10 ms gap at
        // 120 Hz ran at 60 a second). Never more than one gap behind.
        turboTimestamps[bindKey] = lastFire.isFinite ? max(lastFire + interval, now - interval) : now
        return !(maxCount > 0 && fired + 1 >= maxCount)
    }

    /// A turbo pulse's outputs: everything but a light bar color. Fired per
    /// pulse, a While held color went on and off ten times a second, each
    /// side a write and a ten-report burst at the writer (about 220 light
    /// reports a second, the rate that flickers the light and swallows
    /// rumble packets), a Rainbow toggled at the turbo rate, and a Set
    /// color was burst every pulse. The light now goes on once at TURBO
    /// START and off once at TURBO END, so it follows the physical hold:
    /// two light writes a hold instead of two a pulse.
    static func turboPulseOutputs(_ outputs: [OutputAction]) -> [OutputAction] {
        outputs.filter { $0.type != .lightBar }
    }

    /// "D-pad: one direction at a time". The direction that went down first
    /// keeps the pad while it is held; a diagonal reached from rest counts as
    /// nothing until it settles on one side, so a graze never fires the
    /// neighboring row.
    private func oneDirectionHats(_ hats: [Int: (x: Float, y: Float)], group: Int) -> [Int: (x: Float, y: Float)] {
        Self.oneDirectionHats(hats, group: group, held: &dpadHeldAxis, threshold: hatThreshold)
    }

    /// The same, with the memory of which axis went down first passed in
    /// (1 across, 2 up and down, keyed by group times 16 plus the hat), so
    /// it can be checked on its own.
    nonisolated static func oneDirectionHats(_ hats: [Int: (x: Float, y: Float)], group: Int,
                                 held: inout [Int: UInt8], threshold: Float) -> [Int: (x: Float, y: Float)] {
        var out = hats
        for (index, hat) in hats {
            let key = group &* 16 &+ index
            let across = abs(hat.x) >= threshold
            let upDown = abs(hat.y) >= threshold
            switch (across, upDown) {
            case (false, false): held[key] = nil
            case (true, false): held[key] = 1
            case (false, true): held[key] = 2
            case (true, true):
                switch held[key] {
                case 1: out[index] = (x: hat.x, y: 0)
                case 2: out[index] = (x: 0, y: hat.y)
                default: out[index] = (x: 0, y: 0)
                }
            }
        }
        return out
    }

    /// Slow the poll after a quiet spell, and bring it back the moment a
    /// row is active again. See `idlePolling`.
    private func updateIdlePolling(now: CFTimeInterval) {
        // pointerOnly, not pointerWhileEditing: with the editor open at the
        // lock screen the pointer still passes, and idling never ran there.
        guard idleEligible, !outputsPaused || pointerOnly else { return }
        let busy = activeStates.values.contains { !$0.isEmpty }
            || toggleStates.values.contains(true)
            || !macrosInFlight.isEmpty || !deferredPressStart.isEmpty || !holdFired.isEmpty
            || readsRacingWheel
            // A Ramp-up easing, a stick the mouse drives settling, a Repeat
            // still pressing, or a change waiting its turn: each needs the
            // flushes to reach the virtual controller.
            || !virtualRamps.isEmpty || !virtualMouse.isEmpty || (presetUsesVirtualPad && !repeatsInFlight.isEmpty)
            || !virtualEdgeBacklog.isEmpty
            // Motion passed on to a virtual controller changes with no
            // input event to wake the poll, so it keeps the full rate while
            // outputs pass (resume wakes it again), and only while a pad
            // behind an open virtual controller has motion to pass: with
            // none (an Xbox pad, the pad switched off, no virtual pad made)
            // the poll rests as it does without pass-through.
            || (virtualPassMotion && virtualMotionPassed && !outputsBlocked)
        if busy { lastInputChangeAt = now }
        // Raw HID and Steam pads and wheels had no change callback, so they
        // were kept at the full rate for good (a quick tap between two slow
        // ticks was lost). They stamp their changes now, as GameController
        // pads do through noteInputActivity, and wake the resting poll the
        // same way.
        if !directPadSources.isEmpty {
            lastInputChangeAt = max(lastInputChangeAt, DirectPadActivity.shared.lastChangeTime)
        }
        if idlePolling {
            if busy {
                idlePolling = false
                installPollTimer()
            }
        } else if now - lastInputChangeAt > Self.idleAfter {
            idlePolling = true
            installPollTimer()
        }
    }

    /// The idle rate for the running preset now. A preset at rest with no
    /// controller it could read (none connected, or it reads none and the
    /// hold is off) has nothing to poll: every input it reads wakes it
    /// (noteInputActivity), and a pad arriving re-rates it. It polled an
    /// empty slot list 30 times a second. The editor and a listening sheet
    /// keep the idle timer, since the poll sees their scan edges.
    private func idlePollRate(fullHz: Int) -> Int {
        let s = controllerService
        let padConnected = !s.connectedControllers.isEmpty || !s.controllerDetails.isEmpty
            || !s.rawHIDGamepadSlots.isEmpty || s.steamControllerSlot != nil || !s.racingWheelSlots.isEmpty
        // Motion pass-through reads the pads too: the resting poll keeps
        // looking, so a pad with a gyro that connects brings the full rate back.
        return Self.idlePollRate(fullHz: fullHz, padConnected: padConnected, readsPads: idleReadsPads || virtualPassMotion,
                                 holdEnabled: EmergencyStopService.shared.controllerHoldEnabled,
                                 editorOpen: editorOpen, listenerArmed: Self.editorListenerArmed)
    }

    static func idlePollRate(fullHz: Int, padConnected: Bool, readsPads: Bool, holdEnabled: Bool,
                             editorOpen: Bool, listenerArmed: Bool) -> Int {
        // A pad matters to a resting preset when a row reads it or the
        // emergency hold could be held on it.
        let padMatters = padConnected && (readsPads || holdEnabled)
        if !padMatters, !editorOpen, !listenerArmed { return 0 }
        return min(idlePollHz, fullHz)
    }

    /// Something the idle rate depends on changed: a pad came or went, the
    /// editor or a listening sheet opened or closed, the hold setting. An
    /// idle poll takes its new rate; a timer already at it is left alone.
    private func reRateIdlePoll() {
        guard idlePolling, isRunning else { return }
        if idlePollRate(fullHz: resolveEffectivePollHz()) != installedPollHz { installPollTimer() }
    }

    /// GameController reported a change on a controller. This runs on every
    /// stick and button report, so it only stamps the time, and swaps the
    /// timer back to full rate (with a poll right away) when it was resting.
    private func noteInputActivity() {
        lastInputChangeAt = CACurrentMediaTime()
        guard idlePolling, isRunning, !outputsPaused || pointerOnly else { return }
        idlePolling = false
        installPollTimer()
        pollControllers()
    }

    /// Whether a keyboard or mouse event can change what a resting preset
    /// reads. Moves and wheel deltas cannot: a preset reading them never
    /// rests (see idleEligible).
    private static func wakesRestingPoll(_ event: ExternalInputDeviceService.Event) -> Bool {
        switch event {
        case .mouseMove, .scroll: return false
        default: return true
        }
    }

    /// Control, Shift, Option, Command (left and right) and Globe.
    private static func isModifierKeyCode(_ code: Int) -> Bool {
        (224...231).contains(code) || code == KeyCodeMap.globeFnCode
    }

    /// `owner` names who holds the keys and buttons this press puts down
    /// (a row's bindKey, its hold action, its macro). A key another row
    /// still holds stays down when this owner lets go; see InputSimulator.
    /// The row being evaluated in the poll, for outputs that follow its
    /// input (a MIDI note played As played). Set per row in the loop, as a
    /// reference: the key and input copied per row per poll were most of a
    /// plain row's refcounting.
    private var firingRow: PollRow?

    private func fireOutputs(_ outputs: [OutputAction], press: Bool, inputIsAxis: Bool = false,
                             owner: String = "", repeats: Bool = false, restingCCValue: Int? = nil) {
        // App actions run even while outputs are paused; otherwise a
        // controller-bound Pause / Resume binding could pause the engine and
        // never resume it. Hopped to main async because activating a preset
        // restarts the engine, which must not happen mid-poll.
        // Not from the editor's Play once: its steps are being checked, not
        // run as a preset, and Activate Preset, Next Preset, Deactivate or
        // Pause would restart or stop the engine and abandon the rest of the
        // chain (Help: plays the steps without activating the preset).
        // Precision While Held follows the press and the release.
        for output in outputs where output.type == .appAction && output.appActionKind == .holdPrecision {
            InputSimulator.shared.setPrecision(press ? Double(output.resolvedPrecisionPercent) / 100 : nil, owner: owner)
        }
        // Touchpad Setup holds the row's app actions too: a finger setting up
        // regions ran its Next Preset or Deactivate.
        if press, !owner.hasPrefix(Self.editorPlayKey), !touchpadSetupHolds(owner: owner) {
            for output in outputs where output.type == .appAction {
                let kind = output.appActionKind ?? .togglePauseOutputs
                // Held-only gates, handled per frame in pollControllers.
                if kind == .holdMuteMotion || kind == .holdEnableMotion || kind == .holdPrecision { continue }
                // Motion on and off is the engine's own state, not the app's.
                if kind == .toggleMotion {
                    let group = owner.split(separator: ":", maxSplits: 1).first.flatMap { Int($0) } ?? pollingJoystickIndex
                    toggleMotion(from: group)
                    continue
                }
                // At the lock screen or asleep only the actions that stop
                // things run; switching presets or re-zeroing waits. Held
                // back by Only in these apps alone, switching presets runs
                // too: a row that moves to another preset is how to leave
                // an app the preset does not list. The keep set reads the
                // same rule.
                guard runsWhileHeldBack(output) else { continue }
                let target = output.targetPresetID
                // The controller slot this group is reading, not the group
                // number: re-zero must hit the controller that was pressed.
                // A press fired later (a single tap resolved after the
                // double-tap window, a repeat step) runs after the loop, so
                // the group comes from the owner ("2:..."), not from the
                // group polled last.
                let group = owner.split(separator: ":", maxSplits: 1).first.flatMap { Int($0) } ?? pollingJoystickIndex
                var source = slotForGroup[group] ?? group
                // A keyboard, mouse, screen or MIDI row has no pad of its
                // own, and a pad with no motion rows (an Xbox pad, a pedal)
                // has no gyro to re-zero: either re-zeros the pad the
                // motion rows read, as Motion On / Off reaches them.
                if let preset = activePreset, preset.joysticks.indices.contains(group),
                   preset.joysticks[group].macInputName != nil
                    || !preset.joysticks[group].bindings.contains(where: { $0.input.type == .motion }),
                   let motionGroup = preset.joysticks.indices.first(where: { g in
                       preset.joysticks[g].bindings.contains { $0.input.type == .motion }
                   }) {
                    source = slotForGroup[motionGroup] ?? motionGroup
                }
                let spot = output.resolvedPointerSpot
                // The pointer is placed now, ahead of the row's other
                // outputs: queued, the row's click went down at the old
                // spot and the jump arrived as a drag from there.
                // Save Pointer Spot too: queued, it saved where the row's
                // Center Pointer or fixed click had just put the pointer.
                if [.centerPointer, .returnPointer, .nextScreenPointer, .savePointer].contains(kind) {
                    MenuBarController.shared.performAppAction(kind, targetPresetID: target, sourceJoystick: source, spot: spot)
                    continue
                }
                DispatchQueue.main.async {
                    MenuBarController.shared.performAppAction(kind, targetPresetID: target, sourceJoystick: source, spot: spot)
                }
            }
        }
        var outputs = outputs
        // Releases pass: a drag lock toggled before Touchpad Setup opened
        // stayed down for the whole session, as its toggle off was held too.
        if press, touchpadSetupHolds(owner: owner) { return }
        // Held back by Only in these apps alone, Open App and Open URL
        // still run: they are how a row brings up the app the preset is for.
        // The same rule as the keep set (runsWhileHeldBack).
        let opens: (OutputAction) -> Bool = { $0.type == .systemAction && self.runsWhileHeldBack($0) }
        if outputsBlocked, outputs.contains(where: opens) {
            outputs = outputs.filter(opens)
        // The editor's Play once is the one thing the editing pause lets
        // through: it was asked for from the editor itself.
        } else if outputsBlocked, !editorPlayPasses(owner) {
            // A release is always safe: a touchpad row toggled off while
            // Touchpad Setup is open must still let its outputs go.
            guard pointerOnly, !press || !touchpadHeldBack(owner: owner) else { return }
            outputs = passingOutputs(outputs)
            if outputs.isEmpty { return }
        }
        if press {
            for output in outputs {
                switch output.type {
                case .key: StatsService.shared.recordKeyPress()
                case .mouseButton: StatsService.shared.recordMouseClick()
                case .midiNote, .midiCC, .midiPitchBend, .midiProgramChange, .midiTransport:
                    StatsService.shared.recordMidiEvent()
                // A press of a Virtual Controller control. Not a mouse or a
                // finger on the touchpad driving a stick: each of its reports
                // arrives as a new press. By owner, as the press path below
                // tells that row apart: firingRow is the last row polled, and a
                // macro step, a repeat or a deferred tap fires after the poll.
                case .gameController where presetUsesVirtualPad
                    && !(firingRow.map { owner == $0.bindKey && $0.virtualFollowsAnalog
                            && output.resolvedControllerControl.isAnalog
                            && ($0.input.type == .extMouse || $0.input.type == .touchpad) } ?? false):
                    StatsService.shared.recordVirtualControllerPress()
                default: break
                }
            }
        }
        // Every key of this row, so each key carries only its own row's
        // modifiers (plus any held on their own); see InputSimulator.keyDown.
        var chordKeys = outputs.compactMap { $0.type == .key ? $0.keyCode : nil }
        // A row on a Mac modifier that also sent that modifier: its keys
        // carry the modifier the person is holding.
        if !chordKeys.isEmpty, !selfModifierByRow.isEmpty,
           let idText = owner.split(separator: ":", maxSplits: 1).dropFirst().first.map({ String($0.prefix(36)) }),
           let rowID = UUID(uuidString: idText), let mod = selfModifierByRow[rowID] {
            chordKeys.append(mod)
        }
        // On a press the keys go first, modifiers ahead of the key they
        // modify; on a release the keys go last, the key ahead of its
        // modifiers. That is the order a hand uses: Command goes down before
        // C and comes up after it, and an Option drag lets go of the mouse
        // before Option, so a copy does not turn into a move at the end.
        let ordered: [OutputAction]
        if chordKeys.isEmpty {
            ordered = outputs
        } else {
            let mods = outputs.filter { $0.type == .key && ($0.keyCode.map(Self.isModifierKeyCode) ?? false) }
            let keys = outputs.filter { $0.type == .key && !($0.keyCode.map(Self.isModifierKeyCode) ?? false) }
            let rest = outputs.filter { $0.type != .key }
            ordered = press ? mods + keys + rest : rest + keys + mods
        }
        for output in ordered {
            switch output.type {
            case .key:
                if let code = output.keyCode {
                    if press {
                        InputSimulator.shared.keyDown(code, chord: chordKeys, owner: owner, repeats: repeats)
                    } else {
                        InputSimulator.shared.keyUp(code, owner: owner)
                    }
                }

            case .mouseButton:
                do {
                    let btn = output.resolvedMouseButton
                    if press {
                        if let x = output.clickX, let y = output.clickY {
                            // The point was captured on a display that may be
                            // gone (a laptop off its monitor); clicking there
                            // would land wherever the pointer is. Skip it.
                            var count: UInt32 = 0
                            CGGetDisplaysWithPoint(CGPoint(x: x, y: y), 0, nil, &count)
                            guard count > 0 else {
                                // Keyed, so a turbo row logs it twice a
                                // second rather than once per pulse.
                                activity(String(localized: "Fixed click point (\(Int(x)), \(Int(y))) is off every screen; click skipped"), key: owner)
                                continue
                            }
                            InputSimulator.shared.placePointer(atX: x, y: y)
                        }
                        InputSimulator.shared.mouseButtonDown(btn, owner: owner, singleClick: firingTurboPulse)
                    } else {
                        InputSimulator.shared.mouseButtonUp(btn, owner: owner)
                    }
                }

            case .mouseWheelStep:
                if press {
                    // The editor's Play once scrolls at the edited preset's
                    // speed; a running preset's own steps keep the poll cache.
                    let gain = owner.hasPrefix(Self.editorPlayKey) ? (editorScrollGain ?? scrollGainCache) : scrollGainCache
                    InputSimulator.shared.scrollWheelStep(axis: output.resolvedMouseAxis,
                                                          direction: output.resolvedMouseDirection,
                                                          lines: Int(gain.rounded()))
                }

            case .mouseStep:
                // One set distance per press; holding it does nothing more
                // unless the row repeats.
                if press {
                    let d = output.stepDelta
                    InputSimulator.shared.moveMouse(deltaX: d.x, deltaY: d.y)
                }

            case .typeText:
                // Fire on press only; there is nothing to release.
                if press, let text = output.text, !text.isEmpty {
                    InputSimulator.shared.typeString(text)
                }

            case .appAction:
                // Dispatched above, before the pause gate.
                break

            case .absoluteVolume:
                // Follows the input continuously via fireContinuousOutputs;
                // a press edge has no meaning for a fader.
                break

            case .systemAction:
                // Fire on press only - a system function has no release
                // half. Hold + turbo and Turn-mode knobs repeat naturally
                // because each pulse is a fresh press edge.
                // The two microphone kinds that act while held are the
                // exception: their release undoes the press, and only a
                // press that was made here is undone.
                if let kind = output.systemActionKind {
                    if press {
                        SystemActionService.shared.perform(kind, parameter: output.text)
                        if kind.actsWhileHeld {
                            heldSystemActions.removeAll { $0.owner == owner }
                            heldSystemActions.append((owner, kind, output.text))
                        }
                    } else if kind.actsWhileHeld, let i = heldSystemActions.firstIndex(where: { $0.owner == owner }) {
                        let held = heldSystemActions.remove(at: i)
                        SystemActionService.shared.letGo(held.kind, parameter: held.parameter)
                    }
                }

            case .mouseMotion, .mouseWheel:
                break

            case .lightBar:
                fireLightOutput(output, press: press, owner: owner)

            case .controllerProfile:
                // On press only, like a System Function; the controller
                // changes its active profile and says so in its report.
                if press { controllerService.switchAccessProfiles(output.resolvedProfileAction) }

            case .gameController:
                // A preset with no Virtual Controller has no controller to
                // press: the editor's Play once of another preset's step
                // left a change no flush would ever take.
                guard presetUsesVirtualPad else { break }
                // A plain analog row moves its control every frame it is
                // active (fireContinuousOutputs); its edge would slam the
                // control to full. Anything else holds the control while
                // the row is held: a button, a key, and an analog row with
                // a toggle, auto click, hold or macro.
                let control = output.resolvedControllerControl
                if press {
                    // A button beside it is pressed as any row presses one.
                    if let row = firingRow, owner == row.bindKey, row.virtualFollowsAnalog, control.isAnalog {
                        // A mouse that reports less often than the poll is a
                        // new press each time: its movement counts here too.
                        if row.input.type == .extMouse || row.input.type == .touchpad { noteMouseStick(row, output: output) }
                        break
                    }
                    // Part of the way: a stick tilted for a walk, a trigger
                    // half pulled.
                    let amount = virtualAmount(output)
                    let ramp = virtualRampSeconds(output)
                    let now = CACurrentMediaTime()
                    let player = virtualPlayer(ofOwner: owner)
                    virtualPressedAt[player - 1][control] = now
                    virtualOwnerPressedAt[control, default: [:]][owner] = now
                    if ramp > 0 {
                        // Ramp-up: eased to the amount by the clock
                        // (flushVirtualPad), as a foot presses a pedal. A
                        // stick turned the other way goes from where it is,
                        // through the middle. An easing of the other way
                        // that was let go is taken over; one still held
                        // waits, and takes the stick back when this lets go.
                        var from = virtualRamps[control]?[owner]
                        if from == nil, control.opposite != control {
                            let shown = Self.shownValue(control, in: virtualRowState[player - 1])
                            if shown < 0 { from = VirtualRamp(from: shown, to: shown, start: now, perSecond: 0) }
                            for (other, otherRamp) in virtualRamps[control.opposite] ?? [:]
                            where virtualPlayer(ofOwner: other) == player {
                                virtualRamps[control.opposite]?[other] = nil
                                if otherRamp.to != 0 { virtualRampsWaiting[control.opposite, default: [:]][other] = otherRamp }
                            }
                            if virtualRamps[control.opposite]?.isEmpty == true { virtualRamps[control.opposite] = nil }
                        }
                        // Pressed again while it waited behind the other
                        // way (a macro's next pass): this press stands in
                        // for that entry, or its release brought it back.
                        if virtualRampsWaiting[control]?.removeValue(forKey: owner) != nil,
                           virtualRampsWaiting[control]?.isEmpty == true { virtualRampsWaiting[control] = nil }
                        virtualRamps[control, default: [:]][owner] = Self.ramped(
                            from, press: true, amount: amount, seconds: ramp, now: now)
                        virtualRampPressedAt[owner] = now
                        wakeForVirtualChange()
                    } else {
                        setVirtualHold(control, owner: owner, amount: amount)
                    }
                } else {
                    // Ramp-up: back to rest at the same pace, or, with a
                    // row of the other way still held, that row takes the
                    // stick back from here.
                    if let ramp = virtualRamps[control]?[owner] {
                        let now = CACurrentMediaTime()
                        let player = virtualPlayer(ofOwner: owner)
                        let current = ramp.value(at: now)
                        virtualRampPressedAt[owner] = nil
                        if !rampHeld(control, player: player, except: owner), rampsWait(around: control, player: player) {
                            virtualRamps[control]?[owner] = nil
                            if virtualRamps[control]?.isEmpty == true { virtualRamps[control] = nil }
                            restoreWaitingRamps(around: control, player: player, current: current, now: now)
                        } else {
                            virtualRamps[control]?[owner] = VirtualRamp(from: current, to: 0, start: now,
                                                                        perSecond: ramp.perSecond)
                        }
                    } else if virtualRampsWaiting[control]?.removeValue(forKey: owner) != nil {
                        virtualRampPressedAt[owner] = nil
                        if virtualRampsWaiting[control]?.isEmpty == true { virtualRampsWaiting[control] = nil }
                    }
                    // The control's time goes back to the latest row still
                    // holding it on this controller.
                    if virtualOwnerPressedAt[control]?.removeValue(forKey: owner) != nil {
                        let player = virtualPlayer(ofOwner: owner)
                        if let latest = virtualOwnerPressedAt[control]?.filter({ virtualPlayer(ofOwner: $0.key) == player }).values.max() {
                            virtualPressedAt[player - 1][control] = latest
                        }
                        if virtualOwnerPressedAt[control]?.isEmpty == true { virtualOwnerPressedAt[control] = nil }
                    }
                    setVirtualHold(control, owner: owner, amount: nil)
                }

            case .midiNote:
                let note = output.midiNote ?? 60
                var vel = output.midiVelocity ?? 100
                // As played: the striking velocity of the MIDI note that
                // fired the row, so soft and loud playing come through.
                // Only for the row the poll is on: a timer firing later
                // (hold, double tap) or a macro falls back to the set value.
                if press, output.velocityFromInput == true, let row = firingRow,
                   owner == row.bindKey, case let input = row.input, input.type == .midi, (input.midiKind ?? .note) == .note,
                   let played = MIDIInputService.shared.noteVelocity(input.index, channel: input.midiChannel, deviceID: input.midiDeviceID) {
                    vel = played
                }
                let ch = output.midiChannel ?? 1
                if press {
                    MIDIService.shared.sendNoteOn(note: note, velocity: vel, channel: ch, owner: owner)
                } else {
                    MIDIService.shared.sendNoteOff(note: note, channel: ch, owner: owner)
                }

            case .midiCC:
                // Axis-driven CC is continuous: fireContinuousOutputs sends the
                // smoothly-scaled value every active frame. Firing on the edge
                // for an axis would spike the CC to the fixed value (127) for
                // one frame on every deadzone entry and slam it to 0 on
                // release, the same reason .mouseMotion/.mouseWheel break above.
                // Buttons still fire the configured value on press, 0 on release.
                // An axis row's release does send its rest value, or the CC
                // stayed wherever the stick was when it crossed back into the
                // deadzone: the continuous path stops at that edge.
                if inputIsAxis {
                    if !press {
                        MIDIService.shared.sendCC(controller: output.midiCCNumber ?? 1,
                                                  value: restingCCValue ?? 0,
                                                  channel: output.midiChannel ?? 1)
                    }
                    break
                }
                let cc = output.midiCCNumber ?? 1
                let ch = output.midiChannel ?? 1
                let value = press ? (output.midiCCValue ?? 127) : 0
                MIDIService.shared.sendCC(controller: cc, value: value, channel: ch)

            case .midiPitchBend:
                // Same as .midiCC: axes ride the continuous path; only buttons
                // snap to full bend on press and recenter on release. An axis
                // row recenters on release too (see .midiCC).
                if inputIsAxis {
                    if !press { MIDIService.shared.sendPitchBend(value: 8192, channel: output.midiChannel ?? 1) }
                    break
                }
                let ch = output.midiChannel ?? 1
                let value = press ? 16383 : 8192
                MIDIService.shared.sendPitchBend(value: value, channel: ch)

            case .midiProgramChange:
                // Program Change fires only on press. There's no "release"
                // for a program change - the instrument stays on the new
                // patch until something else changes it.
                if press {
                    let prog = output.midiProgramNumber ?? 0
                    let ch = output.midiChannel ?? 1
                    MIDIService.shared.sendProgramChange(program: prog, channel: ch)
                }

            case .midiTransport:
                // Transport messages fire on press only. Stop is symmetric
                // with Start in user terms - assign both to different buttons.
                if press {
                    MIDIService.shared.sendTransport(output.midiTransport ?? .start)
                }
            }
        }
    }

    // MARK: - Light bar outputs

    /// "While held" light colors that are showing, in press order, with the
    /// slots each one colored. The newest one on a slot is what it shows;
    /// letting it go shows the one under it, or puts the light back.
    private var heldLights: [(owner: String, slots: [Int], color: RGBLightColor)] = []
    /// The System Functions that act while held and are down now, by row.
    private var heldSystemActions: [(owner: String, kind: SystemActionKind, parameter: String?)] = []

    /// The slots a row's light output colors: the controller its group
    /// reads, when that one has a light bar. A group that reads the Mac's
    /// keyboard, mouse, screen or MIDI has no controller of its own, so it
    /// colors every light bar.
    private func lightSlots(forOwner owner: String) -> [Int] {
        let group = owner.split(separator: ":", maxSplits: 1).first.flatMap { Int($0) } ?? pollingJoystickIndex
        let lit = controllerService.lightBarSlots()
        if let preset = activePreset, preset.joysticks.indices.contains(group),
           preset.joysticks[group].macInputName != nil {
            return lit
        }
        let slot = slotForGroup[group] ?? group
        return lit.contains(slot) ? [slot] : []
    }

    private func fireLightOutput(_ output: OutputAction, press: Bool, owner: String) {
        #if DEBUG
        if TestCapture.active { TestCapture.note("lightbar \(press ? "on" : "off") \(owner)") }
        #endif
        // A press that lets itself go a moment later (a double tap's
        // pulse) would only flash a held color, so it keeps it instead.
        var mode = output.resolvedLightMode
        if mode == .whileHeld, owner.contains("#pulse-") { mode = .set }
        guard press else {
            if mode == .whileHeld { releaseHeldLight(owner: owner) }
            return
        }
        let slots = lightSlots(forOwner: owner)
        guard !slots.isEmpty else {
            activity(String(localized: "Light bar color skipped: no DualSense or DualShock 4 on this row's controller"),
                     key: "light-none")
            return
        }
        let color = output.resolvedLightColor
        // Over a game's color: a held color gives it back when let go, a
        // kept color or a rainbow keeps the light until the game picks
        // another color.
        for slot in slots where mode != .rainbowToggle && gameColor(forSlot: slot) != nil {
            if mode == .whileHeld { if lightRowOverGame[slot] != true { lightRowOverGame[slot] = false } }
            else { lightRowOverGame[slot] = true }
        }
        switch mode {
        case .whileHeld:
            heldLights.removeAll { $0.owner == owner }
            heldLights.append((owner, slots, color))
            for slot in slots { controllerService.showHeldLight(slot: slot, color: color) }
        case .set:
            // The newest color wins on the light; a held one still down
            // gives way to it and comes back to this color when let go.
            for slot in slots { controllerService.setOutputLight(slot: slot, color: color) }
        case .rainbowToggle:
            for slot in slots {
                let on = controllerService.toggleOutputRainbow(slot: slot)
                guard let game = gameColor(forSlot: slot) else { continue }
                if on {
                    lightRowOverGame[slot] = true
                } else if heldLights.contains(where: { $0.slots.contains(slot) }) {
                    // A held row still down has its color back on top, and
                    // gives the game's color back when let go.
                    lightRowOverGame[slot] = false
                } else {
                    // Switched off over a game's color: the game's comes back.
                    lightRowOverGame[slot] = nil
                    showGameLight(game, slot: slot)
                }
            }
        }
    }

    /// Let go of one row's held light color.
    private func releaseHeldLight(owner: String) {
        guard let i = heldLights.firstIndex(where: { $0.owner == owner }) else { return }
        let entry = heldLights.remove(at: i)
        for slot in entry.slots {
            if let under = heldLights.last(where: { $0.slots.contains(slot) }) {
                controllerService.showHeldLight(slot: slot, color: under.color)
            } else if lightRowOverGame[slot] != true, let game = gameColor(forSlot: slot) {
                // Only held colors were over the game's (or it arrived
                // during the hold): its color comes back.
                lightRowOverGame[slot] = nil
                showGameLight(game, slot: slot)
            } else {
                controllerService.restoreOutputLight(slot: slot)
            }
        }
    }

    /// Let go of every held light color, or only those of the rows whose
    /// owner starts with `prefix` (one group's, on a disconnect).
    private func releaseHeldLights(withPrefix prefix: String? = nil) {
        let owners = heldLights.map(\.owner).filter { prefix == nil || $0.hasPrefix(prefix!) }
        for owner in owners { releaseHeldLight(owner: owner) }
        // A microphone held on or held muted is let go with them, so a
        // preset that stops mid-press leaves no microphone open.
        let held = heldSystemActions.filter { prefix == nil || $0.owner.hasPrefix(prefix!) }
        heldSystemActions.removeAll { prefix == nil || $0.owner.hasPrefix(prefix!) }
        for entry in held { SystemActionService.shared.letGo(entry.kind, parameter: entry.parameter) }
    }

    /// Execute a macro sequence asynchronously.
    ///
    /// Captures `engineGeneration` at schedule time. Each fireOutputs
    /// hop to main re-checks the captured value and bails immediately
    /// when they differ - i.e. the engine was stopped or restarted
    /// mid-macro. Without this guard a long macro (30 steps × 200 ms)
    /// keeps firing keyDown / keyUp events for minutes after the user
    /// deactivates the preset, leaving stuck synthesized keys.
    ///
    /// Step delays and holds are clamped to 30 s each so a malformed
    /// or adversarial preset with delayMs / holdMs = Int.max can't
    /// park a background thread for billions of years.
    // MARK: - Tap-vs-hold / double-tap state

    /// Monotonic press time per deferred binding (one with holdOutputs or
    /// doubleTapOutputs), recorded on the press transition; the decision of
    /// WHICH action fires is deferred until the hold threshold or release.
    private var deferredPressStart: [String: TimeInterval] = [:]
    /// Deferred bindings whose hold action is currently pressed.
    private var holdFired: Set<String> = []
    /// For a Mac modifier key row with a hold or double tap: the system's
    /// key-down count when the modifier went down. If it has moved by the
    /// hold threshold or the release, another key was pressed with it, so
    /// the modifier was part of a shortcut (Shift for a capital, Command C)
    /// and neither its hold nor its tap fires. Holding Right Shift through
    /// a word of capitals opened Mission Control.
    private var modifierKeyDownMark: [String: UInt32] = [:]

    /// Mac keyboard modifier keys (HID 224 to 231: Control, Shift, Option,
    /// Command, left and right). They send no key-down of their own, so
    /// the count only moves when some other key is pressed.
    private static func isModifierKeyInput(_ input: InputEvent) -> Bool {
        input.type == .extKey && (224...231).contains(input.index)
    }

    private static func keyDownEventCount() -> UInt32 {
        CGEventSource.counterForEventType(.combinedSessionState, eventType: .keyDown)
    }

    private func otherKeyPressedDuringModifier(_ bindKey: String) -> Bool {
        guard let mark = modifierKeyDownMark[bindKey] else { return false }
        return Self.keyDownEventCount() != mark
    }
    /// Last tap-release time per double-tap binding, for window matching.
    private var lastTapTime: [String: TimeInterval] = [:]

    /// The deadzone sheet's values while it is open, for its row only, so
    /// the rows behind it light (and a running preset fires) by the slider
    /// as it moves. Save writes them to the row; Save or Cancel clears this.
    nonisolated(unsafe) static var deadzonePreview: (id: UUID, inner: Float, outer: Float)?
    /// The preset the editor holding that preview is open on. A duplicate or
    /// an import keeps its rows' ids, so a different running preset with the
    /// same row id must not read the dragged value. nil applies to any preset.
    nonisolated(unsafe) static var deadzonePreviewPresetID: UUID?

    /// The axes a zone covers: a stick's two, or a band's one.
    static func axesOfZone(key: Int, id: UUID?) -> Set<Int> {
        if StickRegionService.isBandKey(key) { return [key - StickRegionService.bandKeyBase] }
        return key == 1 ? [2, 3] : [0, 1]
    }

    private static func withDeadzonePreview(_ row: BindingModel, presetID: UUID?) -> BindingModel {
        guard let p = deadzonePreview, p.id == row.id,
              deadzonePreviewPresetID == nil || deadzonePreviewPresetID == presetID else { return row }
        var b = row
        b.deadzone = p.inner
        b.outerDeadzone = p.outer < 0.995 ? p.outer : nil
        return b
    }
    /// Stick gesture rows, by row and the controller slot they read: the
    /// recognizer, the poll it last saw (a row is checked more than once a
    /// poll), and until when the row reads as pressed after a gesture lands.
    /// A row (or an input with no row) on a read slot, with no string built
    /// per frame: the uuidString key cost two allocations a frame per row.
    private struct RecognizerKey: Hashable { let row: UUID?; let input: String?; let slot: Int }
    private var gestureRecognizers: [RecognizerKey: (recognizer: StickGestureRecognizer, poll: Int, pressedUntilPoll: Int)] = [:]
    private var sequenceRecognizers: [RecognizerKey: (recognizer: ButtonSequenceRecognizer, poll: Int, pressedUntilPoll: Int)] = [:]
    /// Incrementing token per binding that invalidates a scheduled
    /// single-tap fire when a second tap lands inside the window.
    private var pendingSingleTapToken: [String: Int] = [:]

    /// Resolve a tap-vs-hold / double-tap binding when its input releases.
    private func handleDeferredRelease(_ binding: BindingModel, bindKey: String, now: TimeInterval) {
        // No press on record: it was cleared by a pause, a lock or a sleep
        // while the control was held. The hold it started was let go then;
        // this release is not a tap.
        guard deferredPressStart.removeValue(forKey: bindKey) != nil else {
            modifierKeyDownMark.removeValue(forKey: bindKey)
            holdFired.remove(bindKey)
            secondTapPressed.remove(bindKey)
            return
        }
        let usedInShortcut = otherKeyPressedDuringModifier(bindKey)
        modifierKeyDownMark.removeValue(forKey: bindKey)
        if holdFired.contains(bindKey) {
            // The hold action is down; release it.
            holdFired.remove(bindKey)
            secondTapPressed.remove(bindKey)
            fireOutputs(binding.holdOutputs ?? [], press: false, owner: bindKey + "#hold")
            return
        }
        // A modifier that took part in a shortcut was doing its normal job:
        // no tap, no double tap, and it does not start a double-tap window.
        if usedInShortcut {
            lastTapTime.removeValue(forKey: bindKey)
            // The tap before this press was a clean tap; its single action,
            // called off when this press began, still goes out.
            if secondTapPressed.remove(bindKey) != nil {
                let taps = tapCount.removeValue(forKey: bindKey) ?? 1
                pulseTaps(binding, count: taps, bindKey: bindKey)
            }
            return
        }
        // Released before the hold threshold: this press is a tap. With a
        // double or triple tap action the taps are counted: each tap inside
        // the window of the one before adds one; the count fires at once
        // when it reaches the row's highest action, else once the window
        // lapses with no further tap.
        if binding.doubleTapOutputs != nil || binding.tripleTapOutputs != nil {
            let window = Double(max(100, min(2000, binding.doubleTapWindowMs ?? 300))) / 1000.0
            let chained = secondTapPressed.remove(bindKey) != nil
                || lastTapTime[bindKey].map({ now - $0 <= window }) == true
            let count = chained ? (tapCount[bindKey] ?? 1) + 1 : 1
            let highest = binding.tripleTapOutputs != nil ? 3 : 2
            if count >= highest {
                // The last tap of the chain: its action fires now, and the
                // pending lower count is canceled via the token bump.
                lastTapTime.removeValue(forKey: bindKey)
                tapCount.removeValue(forKey: bindKey)
                pendingSingleTapToken[bindKey, default: 0] += 1
                pulseTaps(binding, count: count, bindKey: bindKey)
            } else {
                // Wait out the window before firing this count's action, in
                // case another tap arrives.
                // A tap that starts a new chain while the one before is
                // still parked (its window is over, its late block has not
                // run yet): the parked count is paid here, since the token
                // below calls that block off and the tap was lost.
                if !chained, lastTapTime[bindKey] != nil {
                    pulseTaps(binding, count: tapCount[bindKey] ?? 1, bindKey: bindKey)
                }
                lastTapTime[bindKey] = now
                tapCount[bindKey] = count
                let token = (pendingSingleTapToken[bindKey] ?? 0) + 1
                pendingSingleTapToken[bindKey] = token
                let gen = engineGeneration
                DispatchQueue.main.asyncAfter(deadline: .now() + window) { [weak self] in
                    guard let self,
                          self.engineGeneration == gen,
                          self.pendingSingleTapToken[bindKey] == token,
                          self.lastTapTime[bindKey] != nil else { return }
                    self.lastTapTime.removeValue(forKey: bindKey)
                    self.tapCount.removeValue(forKey: bindKey)
                    self.pulseTaps(binding, count: count, bindKey: bindKey)
                }
            }
        } else {
            // Plain tap-vs-hold: the tap action fires as a quick pulse.
            pulse(binding.outputs, bindKey: bindKey)
        }
    }

    /// How many taps a chain has reached, per binding, beside lastTapTime.
    private var tapCount: [String: Int] = [:]

    /// The action a chain of `count` taps fires: one tap the row's outputs,
    /// two its double tap action, three its triple tap action. A count with
    /// no action of its own (two taps on a row with only a triple tap
    /// action) sends the row's outputs that many times, as separate taps
    /// would have.
    private func pulseTaps(_ binding: BindingModel, count: Int, bindKey: String) {
        if count >= 3, let triple = binding.tripleTapOutputs { pulse(triple, bindKey: bindKey); return }
        if count >= 2, let double = binding.doubleTapOutputs { pulse(double, bindKey: bindKey); return }
        let gen = engineGeneration
        for i in 0..<max(1, count) {
            if i == 0 { pulse(binding.outputs, bindKey: bindKey); continue }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.09 * Double(i)) { [weak self] in
                guard let self, self.engineGeneration == gen else { return }
                self.pulse(binding.outputs, bindKey: bindKey)
            }
        }
    }

    /// Fire outputs as a short press-then-release pulse. The release is
    /// generation-guarded like turbo's scheduled release, so a stop()
    /// between the two cannot leave a synthesized key down on a preset
    /// that has moved on (releaseAll in stop() covers the gap).
    private func pulse(_ outputs: [OutputAction], bindKey: String) {
        // Named after the row (its group comes first), so an app action
        // fired later knows which controller pressed it.
        let owner = bindKey + "#pulse-" + UUID().uuidString
        fireOutputs(outputs, press: true, owner: owner)
        // A tap of a row with a Hold or Double tap action: its Mouse Motion
        // or Mouse Wheel moves once, as a plain row's press does.
        nudgePointer(for: outputs, owner: bindKey)
        let gen = engineGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self, self.engineGeneration == gen else { return }
            self.fireOutputs(outputs, press: false, owner: owner)
        }
    }

    /// bindKeys whose running macro chain should stop at the next press hop.
    /// Set by the release transition when the binding opts into
    /// macroInterruptOnRelease; consumed (and cleared) by executeMacro.
    private var macroCancelRequests: Set<String> = [] {
        // Mirrored for the chain threads, which wait between steps and
        // have to see a release at once (see MacroCancelFlags).
        didSet { MacroCancelFlags.shared.set(macroCancelRequests) }
    }

    /// The row key the editor's Play once uses; nothing else is keyed by it.
    static let editorPlayKey = "editor#play"

    /// Whether a macro's Move pointer step may move the pointer now: as a
    /// row's pointer output passes (fireOutputs), or the editor's Play once.
    private func pointerMayMove(owner: String) -> Bool {
        if editorPlayPasses(owner) { return true }
        guard outputsBlocked else { return true }
        return pointerOnly && !touchpadHeldBack(owner: owner)
    }

    /// The editor's Play once goes past the editing pause and Only in these
    /// apps (it plays into the app the person switched to), never past a
    /// lock, sleep or another user: it typed and clicked at the login window.
    private func editorPlayPasses(_ owner: String) -> Bool {
        owner.hasPrefix(Self.editorPlayKey) && suspendReasons.subtracting([Self.unlistedAppReason]).isEmpty
    }

    /// Plays a macro from the editor once, after the editor's countdown,
    /// so the steps can be checked without activating the preset. Outputs
    /// paused for editing let this chain through, and only this chain.
    /// The editor's Play once began the screen watches for a Wait for
    /// screen step; the chain's end hop balances them.
    private var editorPlayTracksScreen = false
    /// The virtual controller the editor's Play once presses.
    private var editorPlayPlayer = 1
    /// The controller of each of the last few Play once chains, by chain.
    private var editorChainPlayers: [Int: Int] = [:]

    /// `scrollMultiplier` is the edited preset's Scroll speed, so a Scroll
    /// step plays at the speed the preset will run with; nil keeps the
    /// poll cache (the last running preset's speed).
    /// False when nothing started: the Mac locked or slept during the count.
    @discardableResult
    func playMacroFromEditor(_ steps: [MacroStep], speed: Double, jitterPercent: Int, scrollMultiplier: Double? = nil,
                             virtualPlayer: Int = 1) -> Bool {
        guard !steps.isEmpty, !macrosInFlight.contains(Self.editorPlayKey),
              suspendReasons.subtracting([Self.unlistedAppReason]).isEmpty else { return false }
        macrosInFlight.insert(Self.editorPlayKey)
        editorPlayPlayer = max(1, min(VirtualGamepad.maxPlayers, virtualPlayer))
        editorPlaybackWasCut = false
        macroCancelRequests.remove(Self.editorPlayKey)
        // The same clamp pointerGain applies to the running preset's value.
        if let m = scrollMultiplier {
            let s = Float(m)
            editorScrollGain = s.isFinite && s > 0 ? min(20, max(0.05, s)) : 1
        } else {
            editorScrollGain = nil
        }
        // A Wait for screen step reads the watches, which only sample
        // while something tracks them: the preset may not be running.
        // The services count callers, so this sits beside start().
        if steps.contains(where: { $0.eventKind == .waitFor }) {
            ScreenPixelService.shared.beginTracking()
            ScreenTextService.shared.beginTracking()
            editorPlayTracksScreen = true
        }
        if steps.contains(where: { $0.action.type == .gameController && ($0.eventKind ?? .tap).presses }) {
            switch editorPlayPadReach(player: editorPlayPlayer) {
            case .reaches: break
            case .noRunningPreset:
                activity(String(localized: "Play once: its Virtual Controller steps press nothing, as no running preset has that controller"))
            case .notMade:
                activity(String(localized: "Play once: its Virtual Controller steps press nothing, as macOS has not made the running preset's virtual controller, which needs Accessibility"))
            }
        }
        executeMacro(steps, joystickIndex: 0, bindKey: Self.editorPlayKey, speed: speed, jitterPercent: jitterPercent)
        editorChainPlayers[macroChainCounter] = editorPlayPlayer
        if editorChainPlayers.count > 8, let oldest = editorChainPlayers.keys.min() { editorChainPlayers[oldest] = nil }
        return true
    }

    enum EditorPadReach { case reaches, noRunningPreset, notMade }

    /// Whether the editor's Play once of a step on this controller reaches
    /// a virtual controller: only the running preset's are open, and macOS
    /// may have refused to make one (Accessibility off).
    func editorPlayPadReach(player: Int) -> EditorPadReach {
        let p = max(1, min(VirtualGamepad.maxPlayers, player))
        guard presetUsesVirtualPad else { return .noRunningPreset }
        #if DEBUG
        if debugVirtualSink != nil { return .reaches }
        #endif
        if virtualPads[p - 1] != nil { return .reaches }
        return virtualPlayersNeeded.contains(p) ? .notMade : .noRunningPreset
    }

    /// Stops the editor's Play once chain, as a second click does.
    func stopEditorPlayback() {
        guard macrosInFlight.contains(Self.editorPlayKey) else { return }
        macroCancelRequests.insert(Self.editorPlayKey)
    }

    var editorPlaybackRunning: Bool { macrosInFlight.contains(Self.editorPlayKey) }
    /// The running Play once was cut by a lock or sleep, not finished.
    private(set) var editorPlaybackWasCut = false

    /// `toggledOutputs` are the outputs a Toggles on and off row pressed
    /// beside its macro at TOGGLE ON; the chain lets them go when it ends
    /// on its own, before it switches the toggle off.
    private func executeMacro(_ steps: [MacroStep], joystickIndex: Int, bindKey: String,
                              repeatCount: Int = 1, repeatDelayMs: Int = 0,
                              speed: Double = 1, jitterPercent: Int = 0, loop: Bool = false,
                              toggledOutputs: [OutputAction] = [], toggledInputIsAxis: Bool = false,
                              toggledRestingCCValue: Int = 64) {
        StatsService.shared.recordMacroExecution()
        if debugEnabled { log("MACRO: executing \(steps.count) steps", joystick: joystickIndex) }
        let scheduledGen = engineGeneration
        let repeats = max(1, min(100, repeatCount))
        // One counter for every row, so a token is never handed out twice
        // even after a row's entry was dropped.
        macroChainCounter &+= 1
        let chainToken = macroChainCounter
        macroChainToken[bindKey] = chainToken
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            // Set when a press hop observes a generation change (engine
            // stopped or preset switched): the rest of the chain exits
            // instead of sleeping out its full duration, and no further
            // releases fire for presses that never happened.
            var chainAbandoned = false
            // Actions pressed by .down steps that have not been released by a
            // matching .up step yet. Anything left when the chain ends (or is
            // abandoned) gets released so a chord can never stay stuck.
            // Each with the owner of the step that pressed it: every step
            // presses under its own owner, so a later step pressing and
            // releasing Shift does not let go of a Shift a Down step holds.
            var heldActions: [(action: OutputAction, owner: String)] = []
            // The wait the row shows between repeats, which the macro used
            // to ignore. Clamped like everything else here. Until pressed
            // again gets the editor's 10 ms floor as well: a file can store
            // 0, and a one step macro with no wait and no hold then spun
            // this thread against the main queue, posting key down and up
            // as fast as the hops were served, until the second press.
            let between = loop
                ? min(max(Double(max(0, repeatDelayMs)) / 1000.0, 0.01), 30.0)
                : min(Double(max(0, repeatDelayMs)) / 1000.0, 30.0)
            // Every wait and hold through the row's speed and random spread.
            func scaled(_ ms: Int) -> Double {
                MacroStep.playbackSeconds(ms, speed: speed, jitterPercent: jitterPercent, roll: Double.random(in: -1...1))
            }
            // Until pressed again: the passes go on until the row's cancel
            // request (the second press) or the engine ends them.
            var pass = 0
            outer: while pass < repeats || loop {
                defer { pass += 1 }
                if pass > 0, between > 0 { MacroCancelFlags.shared.sleep(between, row: bindKey, generation: scheduledGen) }
                if pass > 0, MacroCancelFlags.shared.isCanceled(bindKey, generation: scheduledGen) { break }
                for (stepIndex, step) in steps.enumerated() {
                    guard self != nil, !chainAbandoned else { break outer }
                    let stepOwner = bindKey + "#macro#\(chainToken)#\(stepIndex)"
                    // Pre-step delay (clamped to 30s).
                    if step.delayMs > 0 {
                        MacroCancelFlags.shared.sleep(scaled(step.delayMs), row: bindKey, generation: scheduledGen)
                    }
                    let kind = step.eventKind ?? .tap
                    // Still wanted, asked on main where the flags live: a
                    // chain stop() or the emergency stop ended must not go
                    // on to move the pointer or wait on the screen. A Tap or
                    // Hold down step asks in its press hop below, which
                    // refuses on the same three conditions; asked here too,
                    // every press waited on main twice. A Release step keeps
                    // this gate, as its release goes out with none of its own.
                    // A Move pointer step also learns here whether the
                    // pointer may move, which was a third round trip.
                    var pointerMayMoveNow = false
                    if kind != .tap && kind != .down {
                        let liveGate = DispatchSemaphore(value: 0)
                        let live = MacroPressOutcome()
                        let mayMove = MacroPressOutcome()
                        let asksPointer = kind == .moveTo
                        DispatchQueue.main.async { [weak self] in
                            if let self, self.engineGeneration == scheduledGen,
                               self.macroChainToken[bindKey] == chainToken,
                               !self.macroCancelRequests.contains(bindKey) {
                                live.didPress = true
                                if asksPointer { MainActor.assumeIsolated { mayMove.didPress = self.pointerMayMove(owner: bindKey) } }
                            }
                            liveGate.signal()
                        }
                        liveGate.wait()
                        if !live.didPress { chainAbandoned = true; break outer }
                        pointerMayMoveNow = mayMove.didPress
                    }
                    // The steps that press nothing.
                    if kind == .wait { continue }
                    if kind == .moveTo {
                        let px = step.action.clickX ?? 0, py = step.action.clickY ?? 0
                        // The same check a fixed click point gets: the point
                        // was recorded on a display that may be gone (a
                        // laptop off its monitor). The recorder writes this
                        // step to aim the click that follows, so gliding
                        // anyway would land that click wherever the window
                        // server left the pointer. The rest of the pass is
                        // skipped instead. Logged on main, where activity lives.
                        var onDisplays: UInt32 = 0
                        CGGetDisplaysWithPoint(CGPoint(x: px, y: py), 0, nil, &onDisplays)
                        guard onDisplays > 0 else {
                            DispatchQueue.main.async { [weak self] in
                                self?.activity(String(localized: "Move pointer to (\(Int(px)), \(Int(py))) is off every screen; macro stopped"), key: bindKey)
                            }
                            chainAbandoned = true
                            break outer
                        }
                        // Not while outputs are held back (a pause, the
                        // editor without passthrough, an unlisted app, a
                        // Scan): the key and click steps are dropped there,
                        // and the glide moved the real pointer on its own.
                        // Asked in the live gate above.
                        guard pointerMayMoveNow else { continue }
                        InputSimulator.shared.glidePointer(toX: px, y: py,
                                                           seconds: scaled(step.holdMs), row: bindKey, generation: scheduledGen)
                        continue
                    }
                    if kind == .waitFor {
                        guard let watch = step.watchID else { continue }
                        // Until the watch reads as pressed, asked on main where
                        // the services live, or the timeout passes: then the
                        // rest of the macro is skipped, as nothing it was
                        // waiting for happened.
                        let deadline = CACurrentMediaTime() + min(Double(step.timeoutMs ?? 10_000) / 1000.0, 60.0)
                        var seen = false
                        repeat {
                            let gate = DispatchSemaphore(value: 0)
                            let box = MacroPressOutcome()
                            DispatchQueue.main.async {
                                box.didPress = ScreenPixelService.shared.isPressed(watch) || ScreenTextService.shared.isPressed(watch)
                                gate.signal()
                            }
                            gate.wait()
                            seen = box.didPress
                            if seen || MacroCancelFlags.shared.isCanceled(bindKey, generation: scheduledGen) { break }
                            MacroCancelFlags.shared.sleep(0.05, row: bindKey, generation: scheduledGen)
                        } while CACurrentMediaTime() < deadline
                        // Past the timeout the rest is skipped, unless the
                        // step says to go on regardless.
                        if !seen, step.continueOnTimeout != true { chainAbandoned = true; break outer }
                        continue
                    }

                    // A Release step lets go of an earlier held action. The
                    // release fires regardless of generation (scoped, safe)
                    // and the step has no press/hold phase of its own.
                    // A step can be a shortcut (its modifiers with its key);
                    // everything it presses goes down and up together.
                    let actions = Self.rampsAtSpeed(step.pressedActions, speed: speed)
                    if kind == .up {
                        // Released by whichever Down step pressed it. A
                        // release of one action lets go of every held copy,
                        // as in 1.8 (Hold Shift A, Hold Shift B, Release
                        // Shift lets go of Shift). A shortcut's release lets
                        // go of one copy per part (key before its modifiers,
                        // as a tap lets go), so a modifier another Down step
                        // also holds stays held for it.
                        var releasing: [(action: OutputAction, owner: String)] = []
                        var unmatched: [OutputAction] = []
                        for a in actions.reversed() {
                            if actions.count == 1 {
                                let all = heldActions.filter { $0.action.holdIdentity == a.holdIdentity }
                                heldActions.removeAll { $0.action.holdIdentity == a.holdIdentity }
                                if all.isEmpty { unmatched.append(a) } else { releasing += all }
                            } else if let i = heldActions.firstIndex(where: { $0.action.holdIdentity == a.holdIdentity }) {
                                releasing.append(heldActions.remove(at: i))
                            } else {
                                unmatched.append(a)
                            }
                        }
                        let toRelease = releasing, unheld = unmatched
                        DispatchQueue.main.async { [weak self] in
                            for held in toRelease { self?.fireOutputs([held.action], press: false, owner: held.owner) }
                            if !unheld.isEmpty { self?.fireOutputs(unheld, press: false, owner: stepOwner) }
                        }
                        continue
                    }

                    // Press - guard generation and cancel requests on main
                    // where they are safe to read. The semaphore makes the
                    // press outcome visible to this thread (signal/wait
                    // orders the memory access) before the hold sleep starts;
                    // the box exists only to satisfy strict concurrency
                    // checking for that pattern.
                    let outcome = MacroPressOutcome()
                    let pressGate = DispatchSemaphore(value: 0)
                    DispatchQueue.main.async { [weak self] in
                        if let self,
                           self.engineGeneration == scheduledGen,
                           self.macroChainToken[bindKey] == chainToken,
                           !self.macroCancelRequests.contains(bindKey) {
                            self.fireOutputs(actions, press: true, owner: stepOwner)
                            // A scroll step of several lines is that many presses.
                            if step.action.type == .mouseWheelStep, let lines = step.count, lines > 1 {
                                for _ in 1..<min(lines, 100) { self.fireOutputs(actions, press: true, owner: stepOwner) }
                            }
                            outcome.didPress = true
                        }
                        pressGate.signal()
                    }
                    pressGate.wait()
                    // Press was skipped (generation changed or the user
                    // released with stop-on-release): firing the release
                    // anyway could drop an input the next preset is
                    // legitimately holding. Exit the chain now, as the live
                    // gate did before this hop asked for both: waiting out
                    // the hold first only kept the chain in flight longer.
                    guard outcome.didPress else { chainAbandoned = true; break outer }
                    // Hold (clamped to 30s).
                    if step.holdMs > 0 {
                        MacroCancelFlags.shared.sleep(scaled(step.holdMs), row: bindKey, generation: scheduledGen)
                    }
                    if kind == .down {
                        // Stay held for the following steps (chords).
                        // Once per step: a looping macro whose Hold down
                        // step has no Release came round to it every
                        // pass and the list grew for as long as it ran.
                        for a in actions where !heldActions.contains(where: { $0.owner == stepOwner && $0.action.holdIdentity == a.holdIdentity }) {
                            heldActions.append((a, stepOwner))
                        }
                    } else {
                        // Release ONLY this step's output, whether or not
                        // the generation still matches by now: a macro
                        // mid-hold that gets shut down by stop() must not
                        // leave a synthesized key permanently down. Scoped
                        // to the step, so a mid-macro preset switch cannot
                        // drop the NEXT preset's freshly-pressed keys the
                        // way a global releaseAll here once did.
                        DispatchQueue.main.async { [weak self] in
                            self?.fireOutputs(Array(actions.reversed()), press: false, owner: stepOwner)
                        }
                    }
                }
            }
            // Let go of anything a .down step left held, newest first, so an
            // abandoned or unbalanced chain cannot leave a chord stuck.
            if !heldActions.isEmpty {
                let leftovers = Array(heldActions.reversed())
                DispatchQueue.main.async { [weak self] in
                    for held in leftovers {
                        self?.fireOutputs([held.action], press: false, owner: held.owner)
                    }
                }
            }
            // Chain done or abandoned; clear the in-flight flag so the next
            // press can fire a fresh macro execution, and drop any unconsumed
            // cancel request so it cannot abort a future chain.
            // Not after a stop, pause or preset switch: those cleared the
            // flags themselves, and the row may have been reloaded since.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                // The editor's chain ends its screen tracking whatever the
                // generation: a start() or stop() meanwhile does not own it.
                if bindKey == Self.editorPlayKey, self.editorPlayTracksScreen {
                    ScreenPixelService.shared.endTracking()
                    ScreenTextService.shared.endTracking()
                    self.editorPlayTracksScreen = false
                }
                guard self.engineGeneration == scheduledGen,
                      self.macroChainToken[bindKey] == chainToken else { return }
                self.macrosInFlight.remove(bindKey)
                self.macroCancelRequests.remove(bindKey)
                // A toggled macro that ran to its end is off again, so the
                // next press starts it rather than only switching it off.
                // What was stacked beside it goes up first, as TOGGLE OFF
                // does; with the toggle cleared, nothing else would let it go.
                if self.toggleStates[bindKey] == true {
                    if !toggledOutputs.isEmpty {
                        self.fireOutputs(toggledOutputs, press: false, inputIsAxis: toggledInputIsAxis,
                                         owner: bindKey, restingCCValue: toggledRestingCCValue)
                    }
                    self.toggleStates[bindKey] = false
                }
            }
        }
    }

    /// Execute outputs with repeat count.
    ///
    /// Repeat count is clamped to 100 (the editor's cap, and what Help
    /// states) and delay to 30 s to bound the worst-case from an
    /// adversarial / malformed preset. Each fire
    /// hop checks `engineGeneration` against the value captured at
    /// schedule time so an active repeat won't leak past stop().
    private func fireWithRepeat(_ binding: BindingModel, bindKey: String) {
        // One run per row at a time: pressing again mid-run used to start a
        // second chain whose presses interleaved with the first.
        guard repeatsInFlight[bindKey] == nil else { return }
        let count = max(1, min(100, binding.repeatCount ?? 1))
        let delaySecs = min(Double(binding.repeatDelayMs ?? 100) / 1000.0, 30.0)
        repeatRunCounter &+= 1
        repeatsInFlight[bindKey] = repeatRunCounter
        // A one-shot input (a voice phrase, a tap on the Mac, a gesture)
        // has no held frames to move or scroll on: each press nudges, as a
        // plain row's one press does. A held button scrolls while held.
        let nudges = Self.isOneShot(binding.input)
            && !(binding.input.type == .extMouse && binding.input.extMouseKind == .doubleClick)
        repeatStep(0, of: count, delay: delaySecs, outputs: binding.outputs,
                   bindKey: bindKey, generation: engineGeneration, run: repeatRunCounter, nudges: nudges)
    }

    /// Rows running a repeat, by bindKey, with the run's number. An old run
    /// ended by a pause or reload clears the entry only while it is still
    /// its own, so it cannot free the row for a third, overlapping run.
    private var repeatsInFlight: [String: Int] = [:]
    private var repeatRunCounter = 0

    /// One press and release of a repeat, then the next after the delay.
    /// Timed on the main queue rather than a sleeping background thread,
    /// which held a thread for the whole run (minutes, at 100 repeats 5 s
    /// apart), and every hop checks the generation, so Stop and the
    /// emergency stop end the run.
    private func repeatStep(_ i: Int, of count: Int, delay: Double, outputs: [OutputAction],
                            bindKey: String, generation: Int, run: Int, nudges: Bool = false) {
        let owner = bindKey + "#repeat"
        // A light bar color goes on with the run's first press and off with
        // its last release, or when the run is cut short, not on and off
        // with each of the N clicks (see `turboPulseOutputs`).
        let lights = outputs.filter { $0.type == .lightBar }
        let pulse = Self.turboPulseOutputs(outputs)
        func endRun(lightOff: Bool = true) {
            // Not when a newer run holds the row (started after a pause or an
            // app switch cleared this one's entry): the light is that run's.
            let current = repeatsInFlight[bindKey]
            if current == run { repeatsInFlight.removeValue(forKey: bindKey) }
            if lightOff, !lights.isEmpty, current == nil || current == run {
                fireOutputs(lights, press: false, owner: owner)
            }
        }
        // The run's own entry too: a controller that disconnects drops its
        // groups' entries, and a run with 100 presses 500 ms apart kept
        // clicking for 50 seconds after the pad was gone.
        guard engineGeneration == generation, repeatsInFlight[bindKey] == run else { endRun(); return }
        // A run of 2 or 3 is a double or triple click (the double-click
        // presets repeat a click twice). A longer run is a string of single
        // clicks, as turbo sends: counted on, Repeat 10 on Left Click opened
        // a Finder file over and over.
        firingTurboPulse = count > 3
        fireOutputs(i == 0 ? outputs : pulse, press: true, owner: owner)
        firingTurboPulse = false
        if nudges { nudgePointer(for: outputs, owner: bindKey) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self else { return }
            guard self.engineGeneration == generation else { endRun(); return }
            let last = i + 1 >= count
            self.fireOutputs(last ? outputs : pulse, press: false, owner: owner)
            guard !last else { endRun(lightOff: false); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.repeatStep(i + 1, of: count, delay: delay, outputs: outputs,
                                 bindKey: bindKey, generation: generation, run: run, nudges: nudges)
            }
        }
    }

    private func fireContinuousOutputs(_ outputs: [OutputAction], input: InputEvent, state: ControllerState, binding: BindingModel? = nil) {
        var outputs = outputs
        if editorOpen, Self.touchpadSetupOpen, !pollingSteamGroup,
           input.type == .touchpad || input.type == .touchpadGesture { return }
        if outputsBlocked {
            guard pointerOnly else { return }
            if pointerWhileEditing, !pointerOnlyAtLockScreen, !pollingSteamGroup, Self.touchpadSetupOpen,
               input.type == .touchpad || input.type == .touchpadGesture { return }
            outputs = outputs.filter { Self.pointerOutputTypes.contains($0.type) }
        }
        for output in outputs {
            switch output.type {
            case .mouseMotion:
                let axis = output.resolvedMouseAxis, dir = output.resolvedMouseDirection
                let speed = output.speed ?? 6

                // Variable sensitivity defaults to true for axis input (gives natural feel).
                // When false, output fires at full speed once the axis crosses the deadzone.
                // Motion has no full-speed mode (its toggle is hidden), so a
                // false left over from a rescanned stick row is ignored.
                let useVariable = input.type == .motion
                    || (binding?.variableSensitivity ?? (input.type == .axis || input.type == .touchpad || input.type == .midi))

                var magnitude: Float = 1.0
                var signedMagnitude: Float = 1.0   // for touchpad / motion: sign indicates direction of motion
                // A stick row set to both ways ("+/-") moves the way the
                // output says on the stick's positive side and the other
                // way on its negative side. Any other row stays at 1.
                var side: Float = 1
                if useVariable, input.type == .axis, var axisValue = axisReading(state, input, binding, smoothed: true) {
                    // Only this row's half of the stick: a toggled-on row runs
                    // every frame, and the other half moved it its own way.
                    if input.axisDirection == .positive { axisValue = max(0, axisValue) }
                    else if input.axisDirection == .negative { axisValue = min(0, axisValue) }
                    side = Self.bothWaysSide(axisValue, direction: input.axisDirection)
                    let rawMag = min(abs(axisValue), 1.0)
                    // Apply inner/outer deadzone remap before the curve so
                    // the curve operates on the post-deadzone normalized
                    // 0...1 range, not the raw analog value.
                    magnitude = remapMagnitude(rawMag, binding: binding)
                    if let curve = binding?.sensitivityCurve {
                        magnitude = abs(curve.apply(magnitude))
                    }
                } else if input.type == .axis, input.axisDirection == nil, let axisValue = axisReading(state, input, binding) {
                    // Full speed past the deadzone: the stick's side still
                    // counts. Not for a latched row with the stick at rest
                    // (below the release point checkInput uses).
                    side = Self.bothWaysSide(axisValue, direction: nil, restBelow: axisDeadzone(binding) * 0.9)
                } else if input.type == .touchpad,
                          let tpAxis = input.touchpadAxis {
                    let finger = input.touchpadFinger ?? input.index
                    // Touchpad already reports a per-frame delta; we don't
                    // need to remap by a deadzone here. Sign carries motion
                    // direction. Use a much larger gain than axes because
                    // delta values are typically very small (a fraction of
                    // surface width per frame).
                    // peek, not consume: the per-frame delta is drained once at
                    // the end of pollControllers so multiple bindings on the
                    // same finger+axis all read the same motion.
                    let surface = input.touchpadSurface ?? 0
                    var delta = touchService(surface).peekDelta(finger: finger, axis: tpAxis)
                    // The finger's movement since the last poll, turned into
                    // a rate by the time that poll actually took, so a late
                    // poll does not arrive as a lurch. Lightly filtered like
                    // the sticks: touch sampling is coarse and a finger
                    // never moves in a straight line at one speed. Filtered
                    // before this row's Invert and scale: the filter is
                    // shared per finger axis across rows.
                    delta = delta / frameScale
                    delta = smoothedAxis(delta, joystick: pollingJoystickIndex,
                                         axis: 300 + surface * 4 + finger * 2 + (tpAxis == .x ? 0 : 1))
                    if binding?.invertAxis == true { delta = -delta }
                    // A vertical row recorded before 1.6 moves as it did then,
                    // when each axis was divided by its own span.
                    if tpAxis == .y, let b = binding, LegacyRowCheck.isOlderRow(b) {
                        delta *= touchService(surface).legacyVerticalScale
                    }
                    // Filter by requested half-axis: + means motion in the
                    // positive direction counts, motion in the other direction
                    // is ignored. This lets users bind "swipe right" → mouse
                    // right and "swipe left" → mouse left independently.
                    switch input.axisDirection {
                    case .positive: if delta < 0 { delta = 0 }
                    case .negative: if delta > 0 { delta = 0 }
                    case .none: break
                    }
                    // Touchpad speed multiplier - delta is in [-1, 1] roughly
                    // per second of motion; scale so a normal swipe moves the
                    // cursor a healthy distance.
                    let gain: Float = 80.0
                    signedMagnitude = delta * gain
                    magnitude = abs(signedMagnitude)
                }

                // Ramp-up: a stick row with rampMs starts slow and eases to full
                // speed over that long, whether or not its speed follows the
                // stick's depth.
                if input.type == .axis, let b = binding, b.rampMs != nil {
                    if magnitude > 0 { magnitude *= rampFactor(for: b) }
                }

                // Motion moves the pointer by the angle the controller turned
                // this poll, not by its rate. Pixels = radians x gain, so a
                // tilt and its reverse cancel exactly and the pointer comes
                // back to where it started, however fast either half was.
                // A positive gyro Y bound to mouse-X+ moves the pointer right;
                // the binding's invertAxis flag flips the polarity.
                if useVariable, input.type == .motion,
                   let channel = input.motionChannel,
                   let rate = state.motion[channel] {
                    var angle: Float
                    var correction: Float = 0
                    var pointing = false
                    if !currentSlotMotionMuted,
                       let pending = pendingTilt(group: pollingJoystickIndex, channel: channel, state: state,
                                                 deadzone: binding?.deadzone) {
                        // Position control: send whatever offset is still
                        // owed. The row that owns this sign of movement
                        // sends it and records it as emitted; the other
                        // row then sees nothing left to do this poll.
                        pointing = true
                        angle = binding?.invertAxis == true ? -pending : pending
                    } else {
                        // A tilt angle row measured from the grip, as its
                        // meter shows it: at the resting grip nothing moves.
                        let level = fromNeutralValue(rate, channel: channel, binding: binding)
                        angle = state.motionAngle[channel] ?? (level * frameScale / 120)
                        correction = state.motionCorrection[channel] ?? 0
                        if binding?.invertAxis == true { angle = -angle; correction = -correction }
                    }
                    if pointing {
                        // Half-axis ownership, then book the emitted share.
                        switch input.axisDirection {
                        case .positive: if angle < 0 { angle = 0 }
                        case .negative: if angle > 0 { angle = 0 }
                        case .none: break
                        }
                        // What is owed is already smoothed (the row's
                        // deadzone sets how strongly; see TiltPointer), so
                        // tremor is taken out and a remainder is paid out
                        // over the next few polls, never in one lump. The
                        // tightening that used to sit here held a slow
                        // movement's share back and then paid all of it on
                        // the next quick one: a jump. Under half a pixel
                        // waits, so a resting controller never twitches the
                        // pointer by a pixel back and forth. Only what is
                        // sent is booked; the rest stays owed, so the
                        // pointer comes back to its anchor when the
                        // controller does.
                        if abs(angle) * 160 * Float(speed) < 0.5 { angle = 0 }
                        if angle != 0 {
                            let signedSent = binding?.invertAxis == true ? -angle : angle
                            pitchAnchors[anchorKey(pollingJoystickIndex, channel)]?.book(signedSent)
                        }
                        signedMagnitude = angle * 160 * Float(speed)
                        magnitude = abs(signedMagnitude)
                    } else if currentSlotMotionMuted {
                        // Gyro ratchet held: re-aim without moving the pointer.
                        // For pitch the anchor moves with the controller so
                        // release does not snap back.
                        signedMagnitude = 0; magnitude = 0
                        dropAnchors(group: pollingJoystickIndex)
                    } else {
                    // Tightening (the standard gyro-aim treatment for a hand
                    // that is never perfectly still): below the row's
                    // deadzone the movement is scaled down smoothly in
                    // proportion to how slow it is, so tremor barely moves
                    // the pointer while a deliberate slow tilt still does.
                    // Nothing is cut outright except pure sensor noise.
                    let tightenBelow = max(0.005, binding?.deadzone ?? 0.05)
                    if abs(rate) < 0.005 {
                        angle = 0
                    } else if abs(rate) < tightenBelow {
                        angle *= abs(rate) / tightenBelow
                    }
                    // The accelerometer anchor's share goes through as is.
                    angle += correction
                    // Filter by half-axis like we do for touchpad.
                    switch input.axisDirection {
                    case .positive: if angle < 0 { angle = 0 }
                    case .negative: if angle > 0 { angle = 0 }
                    case .none: break
                    }
                    // Same feel as before: at Speed 6 one radian of turn is
                    // about 960 px, a degree about 17 px.
                    signedMagnitude = angle * 160 * Float(speed)
                    magnitude = abs(signedMagnitude)
                    }
                }

                // MIDI dials feed the analog mouse path the way a stick
                // does: midiAxisValue is signed for centered sources, the
                // half-axis direction filters which side of the dial this
                // binding responds to, and the shared deadzone remap plus
                // sensitivity curve shape the response.
                if useVariable, input.type == .midi, var v = midiAxisValue(input) {
                    if binding?.invertAxis == true { v = -v }
                    switch input.axisDirection {
                    case .positive: if v < 0 { v = 0 }
                    case .negative: if v > 0 { v = 0 }
                    case .none: break
                    }
                    let rawMag = min(abs(v), 1.0)
                    magnitude = remapMagnitude(rawMag, binding: binding)
                    if let curve = binding?.sensitivityCurve {
                        magnitude = abs(curve.apply(magnitude))
                    }
                }

                let scaledSpeed: Float
                if input.type == .motion {
                    // Already whole pixels for this poll (angle x gain); no
                    // further speed scaling. NaN guard as below.
                    scaledSpeed = signedMagnitude.isFinite ? abs(signedMagnitude) : 0
                } else if input.type == .touchpad {
                    // signedMagnitude already encodes direction + speed;
                    // mouseDirection picks which CGEvent axis it adds to.
                    // Guard against NaN/Inf: an uncalibrated DualSense
                    // can briefly publish NaN motion samples right
                    // after connect, and Float(.nan) accumulation would
                    // poison the carry.
                    let raw = abs(signedMagnitude) * Float(speed) / 6.0
                    scaledSpeed = raw.isFinite ? raw : 0
                } else {
                    let raw = Float(speed) * magnitude * side
                    scaledSpeed = raw.isFinite ? raw : 0
                }
                // Everything reaches the pump as a rate: sticks and dials by
                // position, the gyroscope by angular rate, the touchpad by
                // finger movement over the poll interval.
                // The touchpad's displacement was turned into a rate above,
                // so it takes the pump path too. Motion is the exception: it
                // is an exact pixel delta for this poll and goes straight to
                // the frame accumulator, so nothing between the sensor and
                // the pointer can round a movement and its reverse apart.
                let isRate = input.type != .motion
                switch (axis, dir, isRate) {
                case (.horizontal, .positive, false): pendingMotionDeltaX += scaledSpeed
                case (.horizontal, .negative, false): pendingMotionDeltaX -= scaledSpeed
                case (.vertical, .positive, false): pendingMotionDeltaY += scaledSpeed
                case (.vertical, .negative, false): pendingMotionDeltaY -= scaledSpeed
                case (.horizontal, .positive, true): pendingMouseRateX += scaledSpeed
                case (.horizontal, .negative, true): pendingMouseRateX -= scaledSpeed
                case (.vertical, .positive, true): pendingMouseRateY += scaledSpeed
                case (.vertical, .negative, true): pendingMouseRateY -= scaledSpeed
                }

            case .mouseWheel:
                let axis = output.resolvedMouseAxis, dir = output.resolvedMouseDirection
                let speed = output.speed ?? 6

                let useVariable = binding?.variableSensitivity ?? (input.type == .axis || input.type == .midi)

                var magnitude: Float = 1.0
                // A both ways ("+/-") stick row scrolls the other way on the
                // stick's negative side, as in Mouse Motion above.
                var side: Float = 1
                if useVariable, input.type == .axis, var axisValue = axisReading(state, input, binding, smoothed: true) {
                    // Only this row's half of the stick: a toggled-on row runs
                    // every frame, and the other half moved it its own way.
                    if input.axisDirection == .positive { axisValue = max(0, axisValue) }
                    else if input.axisDirection == .negative { axisValue = min(0, axisValue) }
                    side = Self.bothWaysSide(axisValue, direction: input.axisDirection)
                    let rawMag = min(abs(axisValue), 1.0)
                    magnitude = remapMagnitude(rawMag, binding: binding)
                    if let curve = binding?.sensitivityCurve {
                        magnitude = abs(curve.apply(magnitude))
                    }
                } else if input.type == .axis, input.axisDirection == nil, let axisValue = axisReading(state, input, binding) {
                    side = Self.bothWaysSide(axisValue, direction: nil, restBelow: axisDeadzone(binding) * 0.9)
                }
                // MIDI dial: scroll speed proportional to how far off
                // center the knob sits, same shaping as the mouse path.
                if useVariable, input.type == .midi, var v = midiAxisValue(input) {
                    if binding?.invertAxis == true { v = -v }
                    switch input.axisDirection {
                    case .positive: if v < 0 { v = 0 }
                    case .negative: if v > 0 { v = 0 }
                    case .none: break
                    }
                    let rawMag = min(abs(v), 1.0)
                    magnitude = remapMagnitude(rawMag, binding: binding)
                    if let curve = binding?.sensitivityCurve {
                        magnitude = abs(curve.apply(magnitude))
                    }
                }

                // Same NaN guard as the mouse-motion path above. Stick-driven
                // scrolling is time-scaled like the pointer; a dial's value is
                // a position, not a rate, and is left alone.
                let rawScroll = Float(speed) * magnitude * side
                // Clamp before Int32(): an absurd imported scroll speed would
                // otherwise trap even though isFinite is true.
                let scaledSpeed = rawScroll.isFinite
                    ? max(-1_000_000, min(1_000_000, rawScroll)) : 0
                // Every scroll source is a rate while it is active (a stick
                // or dial by its position, a touchpad finger while it moves),
                // and goes to the pump.
                let scrollIsRate = true
                switch (axis, dir, scrollIsRate) {
                case (.horizontal, .positive, false): pendingScrollDeltaX += scaledSpeed
                case (.horizontal, .negative, false): pendingScrollDeltaX -= scaledSpeed
                case (.vertical, .positive, false): pendingScrollDeltaY += scaledSpeed
                case (.vertical, .negative, false): pendingScrollDeltaY -= scaledSpeed
                case (.horizontal, .positive, true): pendingScrollRateX += scaledSpeed
                case (.horizontal, .negative, true): pendingScrollRateX -= scaledSpeed
                case (.vertical, .positive, true): pendingScrollRateY += scaledSpeed
                case (.vertical, .negative, true): pendingScrollRateY -= scaledSpeed
                }

            case .gameController:
                // A stick or a knob pushes the control as far as it is
                // pushed itself. A button row's press is held by
                // fireOutputs and has nothing to follow here.
                guard firingRow?.virtualFollowsAnalog == true, output.resolvedControllerControl.isAnalog else { continue }
                var magnitude: Float = 0
                var side: Float = 1
                if input.type == .axis, var v = axisReading(state, input, binding, smoothed: true) {
                    if input.axisDirection == .positive { v = max(0, v) }
                    else if input.axisDirection == .negative { v = min(0, v) }
                    side = Self.bothWaysSide(v, direction: input.axisDirection)
                    magnitude = remapMagnitude(min(abs(v), 1), binding: binding)
                } else if input.type == .midi, Self.isContinuousMIDI(input), var v = midiAxisValue(input) {
                    if binding?.invertAxis == true { v = -v }
                    switch input.axisDirection {
                    case .positive: if v < 0 { v = 0 }
                    case .negative: if v > 0 { v = 0 }
                    case .none: break
                    }
                    // A row with a direction pushes its own control; only
                    // a both-ways row picks the side from the sign.
                    side = Self.bothWaysSide(v, direction: input.axisDirection)
                    magnitude = remapMagnitude(min(abs(v), 1), binding: binding)
                } else if input.type == .cursorRegion || input.type == .touchpadRegion {
                    // Where the pointer or the finger is in the region: the
                    // middle is rest, an edge all the way.
                    guard let offset = regionOffset(input) else { continue }
                    var v = Self.regionStickValue(offset, control: output.resolvedControllerControl) {
                        self.remapMagnitude($0, binding: binding)
                    }
                    if binding?.invertAxis == true { v = -v }
                    side = v < 0 ? -1 : 1
                    magnitude = abs(v)
                } else if input.type == .extMouse || input.type == .touchpad, let row = firingRow {
                    // The mouse or a finger on the touchpad: the stick goes
                    // as far as it is moving fast, and eases there
                    // (flushVirtualPad).
                    noteMouseStick(row, output: output)
                    continue
                } else if input.type == .motion, let channel = input.motionChannel, let raw = state.motion[channel],
                          !currentSlotMotionMuted {
                    // Tilt or turn: the stick goes as far as the controller
                    // is tilted from its grip, or as fast as it is turned.
                    var v = fromNeutralValue(raw, channel: channel, binding: binding)
                    if binding?.invertAxis == true { v = -v }
                    switch input.axisDirection {
                    case .positive: if v < 0 { v = 0 }
                    case .negative: if v > 0 { v = 0 }
                    case .none: break
                    }
                    side = Self.bothWaysSide(v, direction: input.axisDirection)
                    let deadzone = binding?.deadzone ?? Float(binding.map(Self.motionDefaultDeadzone) ?? Self.motionSwitchDeadzone)
                    magnitude = Self.motionStickAmount(v, channel: channel, deadzone: deadzone)
                } else {
                    continue
                }
                // Not on a Switch Pro's ZL or ZR, which is on or off: a curve
                // kept from another kind would only move where it presses.
                if let curve = binding?.sensitivityCurve, !onOffTrigger(output.resolvedControllerControl) {
                    magnitude = abs(curve.apply(magnitude))
                }
                // The output's amount is the most the row pushes it.
                magnitude *= virtualAmount(output)
                let wanted = output.resolvedControllerControl
                let control = side < 0 ? wanted.opposite : wanted
                pushVirtual(control, magnitude, player: virtualPlayer(ofGroup: pollingJoystickIndex))

            case .absoluteVolume:
                // Fader semantics: the system volume tracks the input's
                // absolute position - but only once the user MOVES the
                // control. On activation the control's resting position is
                // recorded as a baseline and nothing happens; the fader
                // engages when the position travels 2% from that baseline,
                // so activating a preset never yanks the volume to
                // wherever a knob was left. Intentional movement is the
                // consent. The setter drops sub-epsilon changes, so a
                // resting control costs nothing per frame.
                if let position = absolutePosition(for: input, state: state, binding: binding) {
                    if let id = binding?.id {
                        if let baseline = faderBaseline[id] {
                            if !faderEngaged.contains(id), abs(position - baseline) > 0.02 {
                                faderEngaged.insert(id)
                            }
                        } else {
                            faderBaseline[id] = position
                        }
                        guard faderEngaged.contains(id) else { continue }
                    }
                    SystemVolumeService.shared.setVolume(position)
                }

            case .midiCC:
                // Continuous axis driving a CC. Map the axis's full range to
                // 0..127. For positive-only inputs (triggers, axis "positive"
                // direction) we map 0..1 to 0..127. For full-range axes we
                // map -1..1 to 0..127.
                guard let axisValue = continuousReading(state, input, binding) else { continue }

                let ccValue: Int
                // Through the deadzones first, so the low end is reachable:
                // a 0.25 deadzone used to make 0 to 31 impossible to send.
                if input.axisDirection == .positive {
                    var mag = remapMagnitude(max(0, min(1, axisValue)), binding: binding)
                    if let curve = binding?.sensitivityCurve { mag = abs(curve.apply(mag)) }
                    ccValue = Self.ccValue(magnitude: mag)
                } else if input.axisDirection == .negative {
                    var mag = remapMagnitude(max(0, min(1, -axisValue)), binding: binding)
                    if let curve = binding?.sensitivityCurve { mag = abs(curve.apply(mag)) }
                    ccValue = Self.ccValue(magnitude: mag)
                } else if input.type == .axis {
                    // A stick both ways: the row's deadzones and curve on
                    // each side of the center, which stays at 64.
                    var v = bipolarValue(axisValue, binding: binding)
                    if let curve = binding?.sensitivityCurve {
                        let mag = abs(curve.apply(abs(v)))
                        v = v < 0 ? -mag : mag
                    }
                    ccValue = Self.ccValue(centered: v)
                } else {
                    // Full-range MIDI input: -1..1 maps to 0..127
                    let normalized = (axisValue + 1) / 2
                    // Rounded, so center is 64, the value its release sends.
                    ccValue = Int((max(0, min(1, normalized)) * 127).rounded())
                }
                let cc = output.midiCCNumber ?? 1
                let ch = output.midiChannel ?? 1
                MIDIService.shared.sendCC(controller: cc, value: ccValue, channel: ch)

            case .midiPitchBend:
                // Pitch bend is signed and centered at 8192. -1..1 maps to 0..16383.
                guard let axisValue = continuousReading(state, input, binding) else { continue }
                var v: Float
                // Half axes go through the deadzones first, as CC does, so
                // the first part of the bend past a deadzone is reachable.
                if input.axisDirection == .positive {
                    v = remapMagnitude(max(0, min(1, axisValue)), binding: binding)
                } else if input.axisDirection == .negative {
                    v = -remapMagnitude(max(0, min(1, -axisValue)), binding: binding)
                } else if input.type == .axis {
                    v = bipolarValue(axisValue, binding: binding)
                } else {
                    v = max(-1, min(1, axisValue))
                }
                if let curve = binding?.sensitivityCurve {
                    let mag = curve.apply(abs(v))
                    v = v >= 0 ? mag : -mag
                }
                // Centered on 8192, the value a release sends.
                let pbValue = Self.pitchBendValue(v)
                let ch = output.midiChannel ?? 1
                MIDIService.shared.sendPitchBend(value: pbValue, channel: ch)

            default:
                break
            }
        }
    }

    // MARK: - Feedback (Haptics + Speech)

    /// Fire haptic and speech feedback for a binding press event.
    /// The name the editor shows for an input, for Speak with no phrase: a
    /// button by its family's name ("A", "Cross"), a zone or region by its
    /// own name, anything else by its display name.
    static func spokenInputName(_ input: InputEvent, family: FaceLetters?) -> String {
        // By the row's type, so an id left over from an earlier type never names it.
        if input.type == .touchpadRegion, let id = input.touchpadRegionID, let r = TouchpadService.shared.region(with: id) { return r.shownName }
        if input.type == .cursorRegion, let id = input.cursorRegionID, let r = CursorRegionService.shared.region(with: id) { return r.shownName }
        if input.type == .screenPixel, let id = input.screenPixelID, let w = ScreenPixelService.shared.watch(with: id) { return w.shownName }
        if input.type == .screenText, let id = input.screenTextID, let w = ScreenTextService.shared.watch(with: id) { return w.shownName }
        if input.type == .voicePhrase, let id = input.voicePhraseID, let p = VoicePhraseService.shared.phrase(with: id) { return p.shownName }
        if input.type == .stickRegion, let id = input.stickRegionID, let r = StickRegionService.shared.region(with: id) { return r.region.shownName }
        if input.type == .extMouse, (input.extMouseKind ?? .button) == .button {
            return BindingRowView.mouseButtonName(input.index)
        }
        let name = ButtonNames.spokenGlyphs(ButtonNames.inputName(input, family: family))
        // A key by its spoken name, so "." is "period".
        // Each mark in it too: "Keypad ." is "Keypad period".
        if input.type == .extKey { return HotKeySpec.spokenMarks(in: name) }
        // The direction as a word: "Left stick X minus", not a silent "-".
        let directional: Bool
        switch input.type {
        case .axis, .motion, .touchpad: directional = true
        case .extMouse: directional = [.moveX, .moveY, .scrollX, .scrollY].contains(input.extMouseKind ?? .button)
        default: directional = false
        }
        if directional, let last = name.last, last == "+" || last == "-" {
            let word = (last == "+" ? AxisDirection.positive : AxisDirection.negative).spokenName
            return String(name.dropLast()).trimmingCharacters(in: .whitespaces) + " " + word
        }
        // A MIDI CC or pitch bend half carries its sign mid-name ("CC 7 + (ch1)").
        if input.type == .midi {
            return name.components(separatedBy: " ").map {
                $0 == "+" ? AxisDirection.positive.spokenName : $0 == "-" ? AxisDirection.negative.spokenName : $0
            }.joined(separator: " ")
        }
        return name
    }

    private func fireFeedback(for binding: BindingModel, joystickIndex: Int) {
        if outputsBlocked { return }
        // The controller this group reads, which need not be the one at the
        // group's own index.
        let slot = slotForGroup[joystickIndex] ?? joystickIndex
        if binding.hapticEnabled == true,
           controllerService.connectedControllers.indices.contains(slot) {
            let controller = controllerService.connectedControllers[slot]
            let intensity = binding.hapticIntensity ?? 0.6
            FeedbackService.shared.vibrate(controller: controller, intensity: intensity,
                                           durationMs: binding.hapticDurationMs ?? FeedbackService.defaultDurationMs)
        } else if binding.hapticEnabled == true, let pad = controllerService.rawHIDGamepadSlots[slot],
                  pad.profile?.layout == .steamController2026 {
            // The 2026 Steam Controller's motors, through its own report.
            RawHIDGamepadService.shared.rumbleSteamController2026(
                gamepadID: pad.id, intensity: binding.hapticIntensity ?? 0.6,
                durationMs: binding.hapticDurationMs ?? FeedbackService.defaultDurationMs)
        } else if binding.hapticEnabled == true, let pad = controllerService.rawHIDGamepadSlots[slot],
                  XInputUSBService.shared.rumble(key: pad.id, intensity: binding.hapticIntensity ?? 0.6,
                                                 durationMs: binding.hapticDurationMs ?? FeedbackService.defaultDurationMs) {
            // An Xbox 360 class pad over USB: its own motor message, sent.
        } else if binding.hapticEnabled == true, let pad = controllerService.rawHIDGamepadSlots[slot] {
            // An 8BitDo pad read directly whose motors are proven (see
            // RawHIDGamepadService.eightBitDoRumbleProducts); any other raw
            // pad has no motor path and stays still.
            RawHIDGamepadService.shared.rumbleEightBitDo(
                gamepadID: pad.id, intensity: binding.hapticIntensity ?? 0.6,
                durationMs: binding.hapticDurationMs ?? FeedbackService.defaultDurationMs)
        }

        if binding.speechEnabled == true {
            // An empty phrase says the input's name, as Help promises, not
            // its storage code ("btn 0").
            let typed = binding.speechText?.isEmpty == false ? binding.speechText! : nil
            let phrase = typed.map(ShippedText.phrase)
                ?? Self.spokenInputName(binding.input, family: activePreset?.buttonFamily)
            let destination = binding.speechDestination ?? .mac
            // The app's own words (a shipped phrase, an input name) are in
            // the app's language; a typed phrase is in whatever was typed.
            let appText = typed.map { ShippedText.shippedPhrases.contains($0) } ?? true
            FeedbackService.shared.speak(phrase, destination: destination, appText: appText)
        }
    }
}

/// Carries a macro step's press outcome from the main-queue hop back to the
/// macro's background thread. The DispatchSemaphore signal/wait pair in
/// executeMacro orders the write before the read; this box exists because
/// strict concurrency checking cannot see that ordering on a captured var.
private final class MacroPressOutcome: @unchecked Sendable {
    var didPress = false
}

/// The rows whose stop-on-release macro was let go, readable from the
/// macro chain threads. A chain waiting out a step's hold or delay (up to
/// 30 s) kept its keys down that long after the button came up, though the
/// editor says letting go stops the rest and releases what is held.
final class MacroCancelFlags: @unchecked Sendable {
    static let shared = MacroCancelFlags()
    private let lock = NSLock()
    private var rows: Set<String> = []
    private var generation = 0
    func set(_ value: Set<String>) { lock.lock(); rows = value; lock.unlock() }
    func contains(_ row: String) -> Bool { lock.lock(); defer { lock.unlock() }; return rows.contains(row) }
    func setGeneration(_ value: Int) { lock.lock(); generation = value; lock.unlock() }
    /// True once `row` is let go or the engine moved past `generation`
    /// (stop, a pause edge, a lock: those clear the rows, so a chain
    /// sleeping on its row alone slept on).
    func isCanceled(_ row: String, generation: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return rows.contains(row) || self.generation != generation
    }

    /// Sleep up to `seconds`, waking early once `row` is let go or the
    /// engine generation moved.
    func sleep(_ seconds: Double, row: String, generation: Int) {
        // Monotonic, like the rest of the engine: a wall clock stepped back
        // kept a step's hold going that much longer.
        let end = CACurrentMediaTime() + seconds
        while CACurrentMediaTime() < end {
            if isCanceled(row, generation: generation) { return }
            Thread.sleep(forTimeInterval: min(0.02, end - CACurrentMediaTime()))
        }
    }
}

/// Runtime engine for `DriveConfig`: converts one analog stick into a full
/// vehicle control scheme (steering + throttle/brake) with a Drive/Reverse
/// gear gesture. Holds the per-frame state (gear, PWM phase, pressed keys,
/// gesture history) so the MappingEngine poll loop stays clean. Throttle
/// keys are emitted through InputSimulator; steering-by-mouse is returned to
/// the caller so it can be merged into the engine's mouse-delta accumulator.
final class DriveModeProcessor {
    enum Gear { case drive, reverse }
    private(set) var gear: Gear = .drive

    /// Live telemetry for on-screen feedback, refreshed every process() call.
    struct LiveState: Equatable {
        var reverse = false
        var throttle: Float = 0   // 0-1 forward power being applied
        var brake: Float = 0      // 0-1 brake / backward
        var steer: Float = 0      // -1..1 after curve
    }
    private(set) var liveState = LiveState()

    private var pressed = Set<Int>()
    private var pwmTick: [Int: Int] = [:]
    private var backHits: [Double] = []
    private var wasAtBackWall = false
    /// When the throttle was last applied, for the coast brake window.
    private var lastThrottleAt: Double = -.infinity
    private static let coastBrakeSeconds: Double = 3
    /// The trigger-style throttle has been seen below -0.5: a pedal that
    /// reads -1 to 1 (a Thrustmaster or Fanatec wheel, a standalone pedal
    /// set), not a 0 to 1 trigger, so its whole travel is mapped to 0...1.
    private var throttleIsBipolar = false

    /// Process one poll frame. Returns the steering mouse-X delta (pixels)
    /// to add to the engine's pending mouse delta; 0 when steering by keys.
    @discardableResult
    func process(_ cfg: DriveConfig, axisX: Float, axisY: Float, now: Double) -> Float {
        var x = axisX; if cfg.invertSteer { x = -x }
        // Stick up is negative everywhere in the app, and forward is up. A
        // trigger already reads 0 at rest to 1 pulled.
        var y = cfg.throttleIsTrigger ? axisY : -axisY
        let dz = Float(cfg.deadzone)
        let steer = deadzoned(x, dz)

        // Forward / backward throttle components. A trigger-style axis rests
        // at one end (no center, no backward): map its whole range to forward.
        let fwd: Float, back: Float
        if cfg.throttleIsTrigger {
            // Trigger axes normalize to 0...1 resting at 0 everywhere in this
            // app (GC buttonInput.value, HID byte/255, Steam byte/255), so use
            // the value directly. The old (y+1)/2 remap assumed a -1...1 trigger
            // and left the accelerator held at ~43% with the trigger released.
            // A -1...1 pedal is told by its raw reading, before any invert,
            // and inverting is 1 minus the pull: a sign flip read as such a
            // pedal and held half throttle at rest.
            // Inverted it rests at +1 and a 0 to 1 axis never goes below 0,
            // so any clear negative tells: waiting for -0.5 read most of the
            // first press as full throttle.
            if y < (cfg.invertThrottle ? -0.05 : -0.5) { throttleIsBipolar = true }
            var pull = throttleIsBipolar ? (y + 1) / 2 : y
            if cfg.invertThrottle { pull = 1 - pull }
            fwd = max(0, deadzoned(pull, dz))
            back = 0
        } else {
            if cfg.invertThrottle { y = -y }
            fwd = max(0, deadzoned(y, dz))
            back = max(0, deadzoned(-y, dz))
        }
        if fwd > 0.001 { lastThrottleAt = now }

        // Gear / reverse gesture: count rising-edge "wall hits" at full back.
        // Disabled for trigger axes (they have no backward deflection).
        var shiftedToDriveThisFrame = false
        if cfg.reverseGestureEnabled && !cfg.throttleIsTrigger {
            let thr = Float(cfg.gestureThreshold)
            let atWall = back >= thr
            if atWall && !wasAtBackWall { backHits.append(now) }
            wasAtBackWall = atWall
            let window = Double(cfg.reverseWindowMs) / 1000.0
            backHits.removeAll { now - $0 > window }
            if gear == .drive && backHits.count >= max(1, cfg.reverseTapCount) {
                gear = .reverse; backHits.removeAll()
            }
            if gear == .reverse && fwd >= thr {   // full forward returns to Drive
                gear = .drive; backHits.removeAll()
                shiftedToDriveThisFrame = true
            }
        } else {
            gear = .drive
        }

        // Accumulate the desired duty per HID code so a code used by more than
        // one role (a shared steer/throttle key) is pulsed exactly ONCE with
        // its max duty, never double-advancing its PWM phase or fighting itself.
        var want: [Int: Float] = [:]
        func request(_ code: Int, _ d: Float) { if d > (want[code] ?? 0) { want[code] = d } }

        // Steering (with its own response curve, sign preserved).
        let steerShaped = signed(curve(abs(steer), Float(cfg.steerCurve)), steer)
        var steerMouseDX: Float = 0
        if cfg.steerMode == .mouse {
            steerMouseDX = steerShaped * Float(cfg.steerMouseSpeed)
        } else {
            request(cfg.steerLeftKey, steerShaped < 0 ? abs(steerShaped) : 0)
            request(cfg.steerRightKey, steerShaped > 0 ? abs(steerShaped) : 0)
        }

        // Throttle / brake by gear. PWM gives variable speed on a binary key:
        // duty scales with how far the stick is pushed. Skipped on the exact
        // frame the full-forward gesture shifts Reverse -> Drive so the stale
        // full-forward reading doesn't also slam the accelerator (no lurch).
        let exp = Float(cfg.throttleCurve)
        let cf = curve(fwd, exp)
        let cb = curve(back, exp)
        if !shiftedToDriveThisFrame {
            switch gear {
            case .drive:
                request(cfg.accelKey, cf)
                request(cfg.brakeKey, cb)
                // Active slow-down: when the stick is centered (no throttle,
                // no brake) hold a light brake so the vehicle decelerates
                // instead of coasting. `request` takes the max, so this never
                // fights a real throttle or brake input.
                // Only while the car is still rolling: for a few seconds after
                // the throttle let go. Held for good, it tapped S forever at
                // rest, which most games read as reverse.
                if cfg.coastBrake && fwd <= 0.001 && back <= 0.001 && now - lastThrottleAt < Self.coastBrakeSeconds {
                    request(cfg.brakeKey, Float(min(max(cfg.coastBrakeStrength, 0), 1)))
                }
            case .reverse:
                request(cfg.reverseKey, cf)
                request(cfg.brakeKey, cb)
            }
        }

        // Apply once per unique HID code this config can touch (unrequested
        // codes get duty 0 and are released).
        let codes: Set<Int> = [cfg.accelKey, cfg.brakeKey, cfg.reverseKey,
                               cfg.steerLeftKey, cfg.steerRightKey]
        for code in codes { pwm(code, want[code] ?? 0, cfg) }

        liveState = LiveState(reverse: gear == .reverse,
                              throttle: shiftedToDriveThisFrame ? 0 : cf,
                              brake: shiftedToDriveThisFrame ? 0 : cb,
                              steer: steerShaped)
        return steerMouseDX
    }

    /// Release every held key and clear gear/gesture state. Call when drive
    /// turns off, outputs pause, or the preset stops.
    func releaseAll() {
        // Read again from the next frame: a bipolar pedal at rest reads -1 at once.
        throttleIsBipolar = false
        for code in pressed { InputSimulator.shared.keyUp(code) }
        pressed.removeAll()
        pwmTick.removeAll()
        backHits.removeAll()
        wasAtBackWall = false
        gear = .drive
        liveState = LiveState()
    }

    // MARK: - Helpers

    private func deadzoned(_ v: Float, _ dz: Float) -> Float {
        let a = abs(v)
        if a <= dz { return 0 }
        let scaled = (a - dz) / max(0.0001, 1 - dz)
        return v < 0 ? -min(scaled, 1) : min(scaled, 1)
    }

    private func curve(_ v: Float, _ exp: Float) -> Float {
        guard v > 0 else { return 0 }
        return exp == 1 ? min(v, 1) : powf(min(v, 1), max(0.1, exp))
    }

    private func signed(_ mag: Float, _ ref: Float) -> Float { ref < 0 ? -mag : mag }

    private func setKey(_ code: Int, _ down: Bool) {
        let isDown = pressed.contains(code)
        if down && !isDown {
            InputSimulator.shared.keyDown(code); pressed.insert(code)
        } else if !down && isDown {
            InputSimulator.shared.keyUp(code); pressed.remove(code)
        }
    }

    /// Pulse a key on/off so its average hold time tracks `duty` (0-1).
    private func pwm(_ code: Int, _ duty: Float, _ cfg: DriveConfig) {
        if duty <= 0.02 { setKey(code, false); pwmTick[code] = 0; return }
        if duty >= 0.98 { setKey(code, true); return }
        let period = max(2, cfg.pwmPeriodTicks)
        // Clamp on-ticks to period-1 so any duty below the 0.98 cutoff keeps
        // at least one off-tick (no silent dead-band that reads as full hold).
        let onTicks = min(period - 1, max(1, Int((duty * Float(period)).rounded())))
        let t = (pwmTick[code] ?? 0) % period
        setKey(code, t < onTicks)
        pwmTick[code] = (t + 1) % period
    }
}

/// Live one-stick drive readout (gear, throttle), for the drive section.
@MainActor
final class DriveTelemetry: ObservableObject {
    static let shared = DriveTelemetry()
    @Published var state: DriveModeProcessor.LiveState?
}

/// One tilt channel's pointing state: the angle the pointer is anchored
/// to, how much of the offset from it the pointer has been sent, and a
/// filter between the raw offset and what is sent.
///
/// The filter is the adaptive low pass commonly used for pointing (the "one
/// euro" filter): the slower the tilt is changing, the lower its cutoff.
/// A hand is never perfectly still, and at Speed 10 a tenth of a degree of
/// tremor is about three pixels, so the raw angle made the pointer shimmer.
/// A resting hand's tremor goes back and forth and so barely raises the
/// filtered speed, and is cut to well under a pixel; a deliberate movement
/// raises the cutoff within a few polls and comes through with a few
/// milliseconds of lag. Because the filter is continuous, whatever has not
/// been sent yet is paid out smoothly over the following polls, never as
/// one jump. Pure value type, for the tests.
struct TiltPointer {
    var anchor: Float
    /// Radians of offset already sent to the pointer.
    var emitted: Float = 0
    /// The smoothed offset from the anchor, radians: where the pointer
    /// should be.
    var target: Float = 0
    /// The offset's smoothed rate of change, radians per second.
    var speed: Float = 0
    var lastOffset: Float = 0
    /// The engine poll that last updated this channel.
    var updatedPoll = Int.min

    /// A row with no deadzone of its own.
    static let defaultDeadzone: Float = 0.05
    /// Cutoff of the speed estimate, Hz.
    static let speedCutoff: Float = 2
    /// How fast the cutoff rises with speed, Hz per radian per second.
    static let speedGain: Float = 20

    init(anchor: Float) { self.anchor = anchor }

    /// The cutoff at rest. The row's deadzone (rad/s, the Motion panel's
    /// band) sets it: the default 0.05 gives 1.2 Hz, a wider band smooths
    /// more, a narrower one less.
    static func restCutoff(deadzone: Float) -> Float {
        min(8, max(0.5, 0.06 / max(0.005, deadzone)))
    }

    static func alpha(cutoff: Float, dt: Float) -> Float {
        let tau = 1 / (2 * Float.pi * cutoff)
        return 1 / (1 + tau / dt)
    }

    /// One poll: the controller's absolute angle now and the poll's length.
    mutating func update(absolute: Float, dt: Float, deadzone: Float) {
        guard absolute.isFinite, dt.isFinite, dt > 0 else { return }
        let offset = absolute - anchor
        let rawSpeed = (offset - lastOffset) / dt
        lastOffset = offset
        speed += (rawSpeed - speed) * Self.alpha(cutoff: Self.speedCutoff, dt: dt)
        let cutoff = Self.restCutoff(deadzone: deadzone) + Self.speedGain * abs(speed)
        target += (offset - target) * Self.alpha(cutoff: cutoff, dt: dt)
    }

    /// Radians the pointer still has to move to reach `target`.
    var owed: Float { target - emitted }

    /// Record what a row sent.
    mutating func book(_ sent: Float) { emitted += sent }
}
