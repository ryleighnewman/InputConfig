import Foundation

/// Per-preset light-bar color override. Stored as 0-255 RGB so it
/// round-trips through JSON without floating-point precision drift.
struct RGBLightColor: Codable, Hashable {
    var r: UInt8
    var g: UInt8
    var b: UInt8

    /// Helpers for SwiftUI's Color <-> bytes round-trip.
    var floatR: Float { Float(r) / 255 }
    var floatG: Float { Float(g) / 255 }
    var floatB: Float { Float(b) / 255 }

    init(r: UInt8, g: UInt8, b: UInt8) {
        self.r = r; self.g = g; self.b = b
    }

    init(floatR: Float, floatG: Float, floatB: Float) {
        // Rounded, not truncated: 0.4 * 255 = 101.99... truncated to 101,
        // so every read-back-and-store cycle darkened the color one step.
        func byte(_ v: Float) -> UInt8 { v.isFinite ? UInt8(max(0, min(255, (v * 255).rounded()))) : 0 }
        self.r = byte(floatR)
        self.g = byte(floatG)
        self.b = byte(floatB)
    }
}

/// Sensitivity curve for analog inputs
enum SensitivityCurve: String, Codable, CaseIterable, Identifiable {
    case linear = "linear"
    case exponential = "exponential"
    case aggressive = "aggressive"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .linear: return String(localized: "Linear")
        case .exponential: return String(localized: "Smooth")
        case .aggressive: return String(localized: "Aggressive")
        }
    }

    func apply(_ value: Float) -> Float {
        switch self {
        case .linear: return value
        case .exponential: return value * value * (value > 0 ? 1 : -1)
        case .aggressive:
            let sign: Float = value >= 0 ? 1 : -1
            let abs = abs(value)
            return sign * sqrt(abs)
        }
    }
}

/// How a macro step treats its action: a full press-and-release tap (the
/// default), a press that stays held while later steps run, or the release
/// of an earlier held step. Hold and release kinds let one macro produce
/// chords like Cmd+C: Cmd hold down, C tap, Cmd release.
enum MacroStepKind: String, Codable, CaseIterable, Identifiable {
    case tap
    case down
    case up
    /// A pause of the step's wait; nothing is pressed.
    case wait
    /// The pointer goes to the step's point (the action's clickX and
    /// clickY, CoreGraphics coordinates); a hold is a glide that long.
    case moveTo
    /// The macro waits until the step's screen color or screen text watch
    /// (`watchID`) reads as pressed, up to `timeoutMs`; past that the rest
    /// of the macro is skipped.
    case waitFor
    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .tap: return String(localized: "Tap")
        case .down: return String(localized: "Hold down")
        case .up: return String(localized: "Release")
        case .wait: return String(localized: "Wait")
        case .moveTo: return String(localized: "Move pointer")
        case .waitFor: return String(localized: "Wait for screen")
        }
    }
    /// Whether the step presses its action at all.
    var presses: Bool { self == .tap || self == .down || self == .up }
}

/// A single step in a macro sequence
struct MacroStep: Identifiable, Codable, Hashable {
    let id: UUID
    var action: OutputAction      // What to do
    var delayMs: Int              // Delay BEFORE this step in milliseconds
    var holdMs: Int               // How long to hold (for press actions)
    var eventKind: MacroStepKind? // nil decodes as .tap, so old presets are unchanged
    /// Modifier keys (HID codes: Control, Option, Shift, Command) held with a
    /// key step, so one step can be a shortcut such as Command V. nil for a
    /// plain key, and for every step saved before this existed.
    var modifiers: [Int]?
    /// Lines for a scroll step (a Tap of a Mouse Wheel Step action), 1 to
    /// 100. nil is one.
    var count: Int?
    /// The screen color or screen text watch a Wait for screen step waits on.
    var watchID: UUID?
    /// How long a Wait for screen step waits at most, in milliseconds.
    /// nil is 10 seconds.
    var timeoutMs: Int?
    /// When true a Wait for screen step that times out lets the rest of
    /// the macro run; nil or false skips the rest.
    var continueOnTimeout: Bool?

    init(action: OutputAction, delayMs: Int = 50, holdMs: Int = 50,
         eventKind: MacroStepKind? = nil, modifiers: [Int]? = nil,
         count: Int? = nil, watchID: UUID? = nil, timeoutMs: Int? = nil,
         continueOnTimeout: Bool? = nil) {
        self.id = UUID()
        self.action = action
        self.delayMs = delayMs
        self.holdMs = holdMs
        self.eventKind = eventKind
        self.modifiers = modifiers
        self.count = count
        self.watchID = watchID
        self.timeoutMs = timeoutMs
        self.continueOnTimeout = continueOnTimeout
    }

    /// Seconds a wait or hold plays for: the milliseconds divided by the
    /// playback speed, spread by up to the jitter percent either way
    /// (`roll` in -1...1), never negative, capped at 30 s.
    static func playbackSeconds(_ ms: Int, speed: Double, jitterPercent: Int, roll: Double) -> Double {
        guard ms > 0 else { return 0 }
        let rate = speed.isFinite && speed > 0 ? min(4, max(0.25, speed)) : 1
        let spread = Double(min(50, max(0, jitterPercent))) / 100
        let r = roll.isFinite ? min(1, max(-1, roll)) : 0
        let seconds = Double(ms) / 1000 / rate * (1 + spread * r)
        return min(30, max(0, seconds))
    }

    /// What the step presses: its modifiers first, then its action.
    var pressedActions: [OutputAction] {
        guard action.type == .key, let modifiers, !modifiers.isEmpty else { return [action] }
        return modifiers.map { OutputAction(type: .key, keyCode: $0) } + [action]
    }

    /// Whether the step presses its action (Tap, Hold down, Release). A
    /// Wait, Move pointer or Wait for screen step keeps the action it had
    /// before its kind changed, and the engine sends none of it.
    var presses: Bool { (eventKind ?? .tap).presses }
}

/// Destination for spoken feedback when a binding fires
enum SpeechDestination: String, Codable, CaseIterable, Identifiable {
    case mac = "mac"
    case controller = "controller"
    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .mac: return String(localized: "Mac Speakers")
        case .controller: return String(localized: "Controller Speaker")
        }
    }
}

/// A single input-to-output binding
struct BindingModel: Identifiable, Codable, Hashable {
    /// A var only so `duplicated()` can copy every field and change this one.
    fileprivate(set) var id: UUID
    var input: InputEvent
    var outputs: [OutputAction]

    // Advanced options
    var deadzone: Float?         // Inner axis deadzone (0.0-0.9), nil = use default 0.25
                                 // Magnitudes below this are treated as zero.
    var outerDeadzone: Float?    // Optional outer/saturation deadzone (0.1-1.0). When set,
                                 // magnitudes ABOVE this clamp to full output. The active
                                 // range becomes [inner, outer] mapped linearly to [0, 1].
    var invertAxis: Bool?        // Invert axis direction
    var toggleMode: Bool?        // Toggle on/off instead of hold
    var turboEnabled: Bool?      // Rapid fire mode
    var turboRate: Int?          // Turbo presses per second (default 10)
    /// Auto-click settings on top of turbo. Interval in ms takes precedence
    /// over `turboRate` when set (an auto-clicker thinks in ms, not Hz);
    /// jitter adds a random +/- to every gap so the clicks are not perfectly
    /// regular; maxCount stops the run after that many presses (0 or nil is
    /// unlimited). All optional so old presets decode unchanged.
    var turboIntervalMs: Int?
    var turboJitterMs: Int?
    var turboMaxCount: Int?
    var sensitivityCurve: SensitivityCurve?  // Response curve for analog inputs
    var repeatCount: Int?        // Times to repeat outputs (nil or <= 1 fires once; > 1 repeats that many times)
    var repeatDelayMs: Int?      // Delay between repeats in ms (default 100)

    // Variable sensitivity: scale output magnitude by axis depth (0 to 1).
    // When false, the configured speed/value is used at full magnitude after the deadzone.
    var variableSensitivity: Bool?

    /// Ramp-up, in milliseconds: a stick row that moves the pointer starts at
    /// a fraction of its speed and eases up to full speed over this long of
    /// holding, so a short push makes a small, controllable move and only a
    /// held push travels fast. nil or 0 is off (every preset before 1.6).
    var rampMs: Int?

    // Feedback options
    var hapticEnabled: Bool?     // Vibrate the controller when this binding fires
    var hapticIntensity: Float?  // 0.0 to 1.0, default 0.6
    /// How long the vibration lasts, in milliseconds. nil (or under 60 ms)
    /// is the original short transient tap; longer values play a continuous
    /// rumble of that length. Optional so old presets decode unchanged.
    var hapticDurationMs: Int?
    var speechEnabled: Bool?     // Speak a phrase when this binding fires
    var speechText: String?      // Phrase to speak (defaults to the input name)
    var speechDestination: SpeechDestination?  // Where to play the speech

    // Macro sequence (overrides outputs when set)
    var macroSteps: [MacroStep]?
    /// Playback speed of the macro: every wait and hold is divided by it,
    /// 0.25 to 4. nil is 1, as recorded or typed.
    var macroSpeed: Double?
    /// Random spread on each wait and hold, in percent of its length, so
    /// a replayed macro does not land on the same milliseconds every time.
    /// nil or 0 is none.
    var macroJitterPercent: Int?
    /// When true the macro plays again and again until the input is
    /// pressed a second time (the second press stops it). nil is one run.
    var macroLoop: Bool?

    /// When true, releasing the input stops the rest of a running macro
    /// chain and releases any held steps. nil decodes as false.
    var macroInterruptOnRelease: Bool?

    // Tap-vs-hold: when set, holding the input past holdThresholdMs fires
    // these outputs (released when the input releases); letting go sooner
    // fires `outputs` as a quick tap instead. nil keeps the plain immediate
    // behavior with zero added latency.
    var holdOutputs: [OutputAction]?
    var holdThresholdMs: Int?

    // Double-tap: when set, two presses inside doubleTapWindowMs fire these
    // outputs; a single tap fires `outputs` once the window lapses.
    var doubleTapOutputs: [OutputAction]?
    var doubleTapWindowMs: Int?
    // Triple-tap: three presses, each inside doubleTapWindowMs of the one
    // before, fire these; two fire doubleTapOutputs (or the single action
    // twice when there is none) once the window lapses after the second.
    var tripleTapOutputs: [OutputAction]?

    /// Stick gesture rows: how far out a flick has to go (0.5 to 1, default
    /// 0.8), the most time between one flick and the next (default 600 ms),
    /// and the longest a flick may stay out (default 400 ms; 0 for any
    /// length). nil keeps the defaults.
    var gestureReach: Double?
    var gestureWindowMs: Int?
    var gestureFlickMs: Int?

    /// Stick zone rows: false makes the zone take over its stick, so only it
    /// fires while the stick is inside it. nil or true: the stick's direction
    /// rows keep firing too, as every zone did before 1.7 (a build that drops
    /// the field falls back to sharing, never to taking over).
    var zoneSharesStick: Bool?

    /// Stick and trigger direction rows: fires only while the stick (or the
    /// trigger) is also inside this region of its own, the way Second
    /// control waits for a button. nil fires anywhere past the deadzone.
    /// Absent in files written before 1.7.
    var onlyInRegion: UUID?

    /// Short, human-readable note describing what this binding does, shown in
    /// the editor row beneath the mapping (e.g. "Jump", "Sprint / hold to run").
    /// The Smart Preset Maker fills this in per-binding from the preset profile
    /// so every row explains itself, instead of one giant info dump on the
    /// preset's notes box. Optional + synthesized Codable means older preset
    /// files (no "note" key) decode with nil, so existing user presets that
    /// people created or edited are never lost on upgrade.
    var note: String?

    /// Section heading this row sits under in the editor ("Left stick",
    /// "Buttons", or whatever the user named it). Rows with the same section
    /// in a row share one heading; nil rows have none. Optional so older
    /// preset files decode unchanged.
    var section: String?

    /// Chord: when set, this row only fires while the modifier control is
    /// also held (Triangle + D-pad up). A plain row on the same input is
    /// suppressed while the chord is satisfied, so the two do not both
    /// fire. nil (every existing preset) keeps the plain behavior.
    var modifierInput: InputEvent?
    /// Mouse middle and side buttons only: while the preset runs, apps stop
    /// seeing the button, so it does only what this row says (a side
    /// button no longer also goes Back). nil = off.
    var blockOriginal: Bool?
    /// The row's Second control keys and mouse buttons are held back from
    /// other apps too, every time while the preset runs (a held key goes
    /// down before the app can know the rest of the chord is coming), so
    /// K held for W no longer types K. Modifiers never. nil = off.
    var blockHeldControls: Bool?
    /// Key outputs held by this row repeat like a held key (see
    /// InputSimulator). nil = off, as for every preset before 1.6; true
    /// turns it on for this row.
    var keyRepeat: Bool?
    /// Axis rows only: the control rests at one end (a pedal, a throttle, a
    /// lever), so the row reads its whole travel, 0 at rest to full at the
    /// far end, instead of only the half past the middle. Scan sets it when
    /// the control was resting at an end. nil = off, as before 1.7.
    var fullTravel: Bool?
    /// Screen region, touchpad region and touchpad swipe rows that send a
    /// Virtual Controller stick or trigger: true pushes it all the way (or
    /// as far as How far says) while the row is active, as a button does,
    /// which is what every such row did before 1.12. nil moves it by where
    /// the pointer or finger is in the region, or by how fast the finger
    /// moves.
    var holdsVirtualControl: Bool?
    /// Tilt angle rows only: measured from where the controller was held
    /// when the preset started or was last re-zeroed, not from lying flat,
    /// so a normal grip reads as level. nil = from flat, as before 1.7.
    var fromNeutral: Bool?
    /// Chords with more than one held control. A row can require up to three
    /// controls held together; `modifierInput` stays as the first of them so
    /// presets written before this field still load and still save readably.
    var extraModifierInputs: [InputEvent]?

    /// Every control this row needs held, in order. Empty means it fires on
    /// its own.
    var modifiers: [InputEvent] {
        var out: [InputEvent] = []
        if let first = modifierInput { out.append(first) }
        out.append(contentsOf: extraModifierInputs ?? [])
        return out
    }

    /// Replace the held-control list, keeping the first in `modifierInput`.
    mutating func setModifiers(_ list: [InputEvent]) {
        let capped = Array(list.prefix(BindingModel.maxModifiers))
        modifierInput = capped.first
        extraModifierInputs = capped.count > 1 ? Array(capped.dropFirst()) : nil
    }

    static let maxModifiers = 3

    init(input: InputEvent, outputs: [OutputAction] = []) {
        self.id = UUID()
        self.input = input
        self.outputs = outputs
    }

    init(id: UUID = UUID(), input: InputEvent, outputs: [OutputAction],
         deadzone: Float? = nil, outerDeadzone: Float? = nil, invertAxis: Bool? = nil, toggleMode: Bool? = nil,
         turboEnabled: Bool? = nil, turboRate: Int? = nil,
         turboIntervalMs: Int? = nil, turboJitterMs: Int? = nil, turboMaxCount: Int? = nil,
         sensitivityCurve: SensitivityCurve? = nil,
         repeatCount: Int? = nil, repeatDelayMs: Int? = nil,
         variableSensitivity: Bool? = nil,
         rampMs: Int? = nil,
         hapticEnabled: Bool? = nil, hapticIntensity: Float? = nil,
         hapticDurationMs: Int? = nil,
         speechEnabled: Bool? = nil, speechText: String? = nil,
         speechDestination: SpeechDestination? = nil,
         macroSteps: [MacroStep]? = nil,
         macroInterruptOnRelease: Bool? = nil,
         macroLoop: Bool? = nil,
         holdOutputs: [OutputAction]? = nil,
         holdThresholdMs: Int? = nil,
         doubleTapOutputs: [OutputAction]? = nil,
         doubleTapWindowMs: Int? = nil,
         tripleTapOutputs: [OutputAction]? = nil,
         modifierInput: InputEvent? = nil,
         extraModifierInputs: [InputEvent]? = nil,
         note: String? = nil,
         section: String? = nil) {
        self.id = id
        self.input = input
        self.outputs = outputs
        self.deadzone = deadzone
        self.outerDeadzone = outerDeadzone
        self.invertAxis = invertAxis
        self.toggleMode = toggleMode
        self.turboEnabled = turboEnabled
        self.turboRate = turboRate
        self.turboIntervalMs = turboIntervalMs
        self.turboJitterMs = turboJitterMs
        self.turboMaxCount = turboMaxCount
        self.sensitivityCurve = sensitivityCurve
        self.repeatCount = repeatCount
        self.repeatDelayMs = repeatDelayMs
        self.variableSensitivity = variableSensitivity
        self.rampMs = rampMs
        self.hapticEnabled = hapticEnabled
        self.hapticIntensity = hapticIntensity
        self.hapticDurationMs = hapticDurationMs
        self.speechEnabled = speechEnabled
        self.speechText = speechText
        self.speechDestination = speechDestination
        self.macroSteps = macroSteps
        self.macroInterruptOnRelease = macroInterruptOnRelease
        self.macroLoop = macroLoop
        self.holdOutputs = holdOutputs
        self.holdThresholdMs = holdThresholdMs
        self.doubleTapOutputs = doubleTapOutputs
        self.doubleTapWindowMs = doubleTapWindowMs
        self.tripleTapOutputs = tripleTapOutputs
        self.modifierInput = modifierInput
        self.extraModifierInputs = extraModifierInputs
        self.note = note
        self.section = section
    }

    /// Full-fidelity copy with a fresh identity: the whole row, so a field
    /// added later cannot be missed. The field-by-field version dropped
    /// whatever its list lacked (the chord's second button once, then
    /// Block original and key repeat in 1.6).
    /// This row in another row's place: its id, so the editor keeps the
    /// row (and keyboard and VoiceOver focus on it) while its contents change.
    func takingPlace(of other: BindingModel) -> BindingModel {
        var copy = self
        copy.id = other.id
        return copy
    }

    func duplicated() -> BindingModel {
        var copy = self
        copy.id = UUID()
        return copy
    }
}

/// Kind of input device a slot represents. Drives the Live Visualizer
/// layout: a slot whose `inputKind = .keyboard` swaps the controller
/// widgets for a keyboard-style chip layout, etc. `.auto` (default for
/// existing presets) infers from the bindings' type majority.
enum SlotInputKind: String, Codable, Hashable, CaseIterable {
    case djiRCN3    // dedicated USB serial input, independent of the group name
    case auto       // pick layout from the bindings' types
    case controller // game controller widgets
    case keyboard   // bound-keys chip map
    case touchpad   // touchpad surface + regions + finger trails
    case mouse      // bound mouse buttons / axes
    case midi       // MIDI instrument: keys, knobs, wheels, event log
    case screen     // a display: screen regions the pointer enters
}

extension JoystickMapping {
    /// The group's name as shown. Picking This Mac's keyboard, mouse or
    /// displays saves the English word, which also matches devices by
    /// name, so it is translated here rather than on disk; a built-in
    /// preset's group name goes through the shipped table.
    var shownCustomName: String? {
        guard let name = customName else { return nil }
        switch name {
        case "Keyboard": return String(localized: "Keyboard")
        case "Mouse": return String(localized: "Mouse")
        case "Screen": return String(localized: "Screen")
        default: return ShippedText.t(name)
        }
    }

    /// What a group reads when that is not a game controller: the kind it
    /// is set to, or on Automatic the Mac input every row comes from.
    /// nil for a controller group. Headers and chips name this instead of
    /// whichever pad happens to be plugged in.
    var macInputName: String? {
        guard let ordered = macInputKinds else { return nil }
        switch ordered.joined(separator: "+") {
        case "Keyboard": return String(localized: "Keyboard")
        case "Mouse": return String(localized: "Mouse")
        case "Screen": return String(localized: "Screen")
        case "MIDI": return String(localized: "MIDI")
        case "Keyboard+Mouse": return String(localized: "Keyboard and mouse")
        case "Keyboard+Screen": return String(localized: "Keyboard and screen")
        case "Keyboard+MIDI": return String(localized: "Keyboard and MIDI")
        case "Mouse+Screen": return String(localized: "Mouse and screen")
        case "Mouse+MIDI": return String(localized: "Mouse and MIDI")
        case "Screen+MIDI": return String(localized: "Screen and MIDI")
        case "Keyboard+Mouse+Screen": return String(localized: "Keyboard, mouse and screen")
        case "Keyboard+Mouse+MIDI": return String(localized: "Keyboard, mouse and MIDI")
        case "Keyboard+Screen+MIDI": return String(localized: "Keyboard, screen and MIDI")
        case "Mouse+Screen+MIDI": return String(localized: "Mouse, screen and MIDI")
        case "Voice": return String(localized: "Voice")
        case "Mac": return String(localized: "Tap the Mac")
        case let combo where combo.contains("Voice"): return String(localized: "Mac inputs and voice")
        default: return String(localized: "Keyboard, mouse, screen and MIDI")
        }
    }

    /// The Mac inputs behind `macInputName` as fixed English keys, in
    /// display order; nil for a controller group.
    private var macInputKinds: [String]? {
        switch inputKind {
        case .keyboard: return ["Keyboard"]
        case .mouse: return ["Mouse"]
        case .screen: return ["Screen"]
        case .midi: return ["MIDI"]
        case .controller, .touchpad, .djiRCN3: return nil
        case .auto: break
        }
        guard !bindings.isEmpty else { return nil }
        var kinds: [String] = []
        for b in bindings {
            let kind: String
            switch b.input.type {
            case .extKey, .keySequence: kind = "Keyboard"
            case .extMouse: kind = "Mouse"
            case .cursorRegion, .screenPixel, .screenText: kind = "Screen"
            case .voicePhrase: kind = "Voice"
            case .midi: kind = "MIDI"
            // Taps on the Mac read no device: the other rows decide, and a
            // group of taps alone is the Mac's. Missing, the built-in Tap the
            // Mac preset asked to pick an input device.
            case .chassisTap: continue
            default: return nil
            }
            if !kinds.contains(kind) { kinds.append(kind) }
        }
        if kinds.isEmpty { return ["Mac"] }
        let ordered = ["Keyboard", "Mouse", "Screen", "MIDI", "Voice"].filter(kinds.contains)
        return ordered.isEmpty ? nil : ordered
    }

    /// The symbol for `macInputName`.
    var macInputSymbol: String {
        switch macInputKinds?.joined(separator: "+") {
        case "Mouse"?: return "computermouse"
        case "Screen"?: return "display"
        case "MIDI"?: return "pianokeys"
        case "Voice"?: return "waveform"
        case "Mac"?: return "hand.tap"
        default: return "keyboard"
        }
    }
}

/// A joystick mapping group (one physical controller's bindings)
struct JoystickMapping: Identifiable, Codable, Hashable {
    /// Settable in this file only, so a group pasted twice in a hand-edited
    /// file can be given its own id on load.
    fileprivate(set) var id: UUID
    var tag: String
    var bindings: [BindingModel]
    var isExpanded: Bool
    /// Optional user-provided name for this joystick slot, e.g.
    /// "Player 1 - Steve's controller". When set, takes priority over
    /// the auto-derived controller product name in the UI. nil = fall
    /// back to the connected controller's product name (e.g. "DualSense
    /// Wireless Controller") or "Joystick #N" if no controller is bound
    /// to that slot. Stored separately from `tag` (which is a free-form
    /// description / comment).
    var customName: String?
    /// Kind of input device this slot represents. Picking a keyboard /
    /// mouse / specific controller from the slot menu sets this so the
    /// Live Visualizer can swap to the matching layout. Defaults to
    /// `.auto` so existing preset files decode unchanged.
    var inputKind: SlotInputKind = .auto
    /// The device these rows were scanned from: vendor and product plus a
    /// salted hash of its serial (see `GameControllerService.deviceFingerprint`).
    /// Meaningful only on this Mac, so exports and shares leave it out.
    /// Recorded when a row is scanned from this slot's controller; nil in
    /// presets made before 1.6 and for slots never scanned. Informational
    /// for now: rows still follow the slot number.
    var deviceFingerprint: String?
    /// The controller model this group is set up for (ControllerModelID raw
    /// value), chosen in the Live Visualizer's Controller picker. The
    /// visualizer draws it when no controller is connected. nil in presets
    /// made before 1.6; an id a later build wrote is kept as it is.
    var controllerModel: String?
    /// The virtual controller this group's rows press: 2 for the second,
    /// so two players, or two ways of playing, each have their own. nil
    /// is the first, as every group was before there was a second.
    var virtualPlayer: Int?
    /// Group fields this build has no key for (written by a newer version),
    /// kept and written back so saving here does not delete them.
    var extraFields: [String: JSONValue] = [:]
    /// Rows this build could not read (written by a newer version), kept
    /// exactly as they were and written back after `bindings`, so saving
    /// the preset here does not delete them.
    var unreadableRows: [JSONValue] = []
    /// Row fields this build has no key for (written by a newer version),
    /// by row id, written back into that row so saving here keeps them.
    var rowExtraFields: [UUID: [String: JSONValue]] = [:]
    /// A slot kind a newer build wrote that this one reads as Auto: written
    /// back while the group is still Auto, so saving here keeps it.
    var unknownInputKind: String?

    init(tag: String = "", bindings: [BindingModel] = [], isExpanded: Bool = true,
         customName: String? = nil, inputKind: SlotInputKind = .auto) {
        self.id = UUID()
        self.tag = tag
        self.bindings = bindings
        self.isExpanded = isExpanded
        self.customName = customName
        self.inputKind = inputKind
    }

    enum CodingKeys: String, CodingKey, CaseIterable {
        case id, tag, bindings, isExpanded, customName, inputKind, deviceFingerprint, controllerModel
        case virtualPlayer
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // A hand-written file may leave out the group id; give it a new one.
        self.id = (try? c.decode(UUID.self, forKey: .id)) ?? UUID()
        self.tag = try c.decodeIfPresent(String.self, forKey: .tag) ?? ""
        // Rows are decoded one at a time. A row this build cannot read,
        // typically an input or output type added by a newer version, is
        // dropped and counted rather than taking the whole preset with it.
        // Before, one unknown enum value anywhere in the file threw out of
        // the array decode and the preset silently vanished from the sidebar.
        //
        // An unreadable row is kept as raw JSON and written back, so a newer
        // build's rows survive a save here. A value even that cannot hold
        // (a number outside Double's range) stops the walk: a failed decode
        // does not advance the container, so looping on it never ended and
        // the file hung the app on every launch.
        var rows: [BindingModel] = []
        // Each row's newer-build fields, beside it: keyed by id here, two
        // rows sharing an id took each other's.
        var rowExtras: [[String: JSONValue]] = []
        var kept: [JSONValue] = []
        var dropped = 0
        if var list = try? c.nestedUnkeyedContainer(forKey: .bindings) {
            while !list.isAtEnd {
                if let read = try? list.decode(RowWithExtras.self) {
                    rows.append(read.row)
                    rowExtras.append(read.extras)
                } else if let raw = try? list.decode(JSONValue.self) {
                    // A hand-written row may leave out its ids (Help invites
                    // editing the files); given new ones it reads fine.
                    if let minted = Self.mintingMissingIDs(raw),
                       let data = try? JSONEncoder().encode(minted),
                       let row = try? JSONDecoder().decode(BindingModel.self, from: data) {
                        rows.append(row)
                        rowExtras.append([:])
                    } else {
                        kept.append(raw)
                    }
                } else {
                    dropped += max(1, (list.count ?? list.currentIndex + 1) - list.currentIndex)
                    break
                }
            }
        }
        // A row pasted twice keeps one id; the engine keys every row's state
        // by it, so the copy gets its own.
        var seenIDs = Set<UUID>()
        for i in rows.indices where !seenIDs.insert(rows[i].id).inserted {
            rows[i].id = UUID()
        }
        for i in rows.indices where !rowExtras[i].isEmpty { rowExtraFields[rows[i].id] = rowExtras[i] }
        self.bindings = rows
        self.unreadableRows = kept
        // A decode that brought its own counter (the store's launch read,
        // several files at once on several threads) counts there; every
        // other decode keeps using the statics.
        if let counts = decoder.userInfo[RowDecodeCounts.key] as? RowDecodeCounts {
            counts.kept += kept.count
            counts.dropped += dropped
        } else {
            if !kept.isEmpty { Self.keptRowsDuringDecode += kept.count }
            if dropped > 0 { Self.droppedRowsDuringDecode += dropped }
        }
        self.isExpanded = (try? c.decodeIfPresent(Bool.self, forKey: .isExpanded)) ?? true
        self.customName = try? c.decodeIfPresent(String.self, forKey: .customName)
        // try?: a slot kind added by a newer build must not make the preset unreadable.
        self.inputKind = (try? c.decodeIfPresent(SlotInputKind.self, forKey: .inputKind)) ?? .auto
        if inputKind == .auto, let raw = try? c.decodeIfPresent(String.self, forKey: .inputKind),
           SlotInputKind(rawValue: raw) == nil {
            unknownInputKind = raw
        }
        self.deviceFingerprint = try? c.decodeIfPresent(String.self, forKey: .deviceFingerprint)
        self.controllerModel = try? c.decodeIfPresent(String.self, forKey: .controllerModel)
        self.virtualPlayer = (try? c.decodeIfPresent(Int.self, forKey: .virtualPlayer)).flatMap {
            (2...VirtualGamepad.maxPlayers).contains($0) ? $0 : nil
        }
        let known = Set(CodingKeys.allCases.map(\.stringValue))
        if let all = try? decoder.container(keyedBy: AnyCodingKey.self) {
            for key in all.allKeys where !known.contains(key.stringValue) {
                if let value = try? all.decode(JSONValue.self, forKey: key) { extraFields[key.stringValue] = value }
            }
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(tag, forKey: .tag)
        var list = c.nestedUnkeyedContainer(forKey: .bindings)
        for row in bindings {
            if let extras = rowExtraFields[row.id], !extras.isEmpty {
                try list.encode(RowWithExtras(row: row, extras: extras))
            } else {
                try list.encode(row)
            }
        }
        for raw in unreadableRows { try list.encode(raw) }
        try c.encode(isExpanded, forKey: .isExpanded)
        try c.encodeIfPresent(customName, forKey: .customName)
        if inputKind == .auto, let raw = unknownInputKind {
            try c.encode(raw, forKey: .inputKind)
        } else {
            try c.encode(inputKind, forKey: .inputKind)
        }
        try c.encodeIfPresent(deviceFingerprint, forKey: .deviceFingerprint)
        try c.encodeIfPresent(controllerModel, forKey: .controllerModel)
        try c.encodeIfPresent(virtualPlayer, forKey: .virtualPlayer)
        if !extraFields.isEmpty {
            var extra = encoder.container(keyedBy: AnyCodingKey.self)
            for (key, value) in extraFields { try extra.encode(value, forKey: AnyCodingKey(key)) }
        }
    }

    /// Rows skipped by the last decode passes, for the store to report.
    /// Reset by whoever reads it.
    nonisolated(unsafe) static var droppedRowsDuringDecode = 0
    /// Unreadable rows kept as raw JSON by the last decode passes.
    nonisolated(unsafe) static var keptRowsDuringDecode = 0
}

/// The dropped and kept row counts of one decode, handed in through the
/// decoder's userInfo under `key`. The statics above are shared, so files
/// decoded at the same time on several threads mixed their counts. Each
/// file gets its own counter, touched only by the thread decoding it.
final class RowDecodeCounts: @unchecked Sendable {
    var dropped = 0
    var kept = 0
    static let key = CodingUserInfoKey(rawValue: "InputConfig.rowDecodeCounts")!
}

/// Any JSON value, kept as it was read, so parts of a file this build
/// cannot interpret are written back unchanged instead of deleted.
extension JoystickMapping {
    /// The row with an id added wherever the row, an output or a macro step
    /// has none, or nil when nothing was missing.
    static func mintingMissingIDs(_ row: JSONValue) -> JSONValue? {
        guard case .object(var dict) = row else { return nil }
        var changed = false
        func withID(_ value: JSONValue) -> JSONValue {
            guard case .object(var o) = value else { return value }
            if o["id"] == nil { o["id"] = .string(UUID().uuidString); changed = true }
            if let action = o["action"], case .object = action { o["action"] = withID(action) }
            return .object(o)
        }
        if dict["id"] == nil { dict["id"] = .string(UUID().uuidString); changed = true }
        for key in ["outputs", "holdOutputs", "doubleTapOutputs", "tripleTapOutputs", "macroSteps"] {
            if case .array(let list)? = dict[key] { dict[key] = .array(list.map(withID)) }
        }
        return changed ? .object(dict) : nil
    }
}

enum JSONValue: Codable, Hashable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        // Strings and numbers first: they are most of any preset file, and
        // every failed try before the right one costs a thrown error.
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode(Double.self) { self = .number(v) }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode([JSONValue].self) { self = .array(v) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        }
    }
}

/// A row read with the fields this build does not know, so they can be
/// written back. The row's own fields are its stored properties, since
/// BindingModel's coding is synthesized.
struct RowWithExtras: Codable {
    var row: BindingModel
    /// What the file held that this build does not write: unknown fields
    /// on the row, and inside its input, outputs and macro steps (a newer
    /// build's field one level down was dropped on save). Known keys hold
    /// only the nested part that differs.
    var extras: [String: JSONValue]

    init(row: BindingModel, extras: [String: JSONValue]) {
        self.row = row
        self.extras = extras
    }

    init(from decoder: Decoder) throws {
        row = try BindingModel(from: decoder)
        // Nearly every file was written by this build or an older one, so
        // it holds nothing this build does not know. Walking the file's key
        // names costs a few container probes; the full comparison below
        // decoded the row three more times (the file as a tree, the row
        // written back, that written back as a tree), five times the plain
        // decode, on every row at launch, in every version list and import.
        if Self.holdsOnlyKnownFields(decoder, row: row) {
            extras = [:]
            return
        }
        let raw = try JSONValue(from: decoder)
        guard case .object(let file) = raw,
              let data = try? JSONEncoder().encode(row),
              case .object(let written)? = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            extras = [:]
            return
        }
        extras = Self.difference(file, written)
    }

    // MARK: Known-field walk

    /// An output's keys, from its coding keys.
    private static let outputKeys = Set(OutputAction.CodingKeys.allCases.map(\.rawValue))
    /// A type with synthesized coding: its stored property names are its keys.
    private static func labels(_ value: Any) -> Set<String> {
        Set(Mirror(reflecting: value).children.compactMap(\.label))
    }
    /// The row's and the input's keys (property names: their coding is
    /// synthesized, the same sets the encoder treats as known), taken from
    /// the first row seen and kept: a Mirror walk per row cost more than
    /// the comparison this path skips.
    private static let knownKeysLock = NSLock()
    nonisolated(unsafe) private static var knownRowKeys: Set<String>?
    nonisolated(unsafe) private static var knownInputKeys: Set<String>?
    private static func knownKeys(for row: BindingModel) -> (row: Set<String>, input: Set<String>) {
        knownKeysLock.lock(); defer { knownKeysLock.unlock() }
        if let r = knownRowKeys, let i = knownInputKeys { return (r, i) }
        let r = labels(row), i = labels(row.input)
        knownRowKeys = r; knownInputKeys = i
        return (r, i)
    }

    /// True when every key in the file, at every level this walk reads, is
    /// one this build writes, and nothing structured sits where the walk
    /// does not look. Anything else takes the full comparison, so a newer
    /// build's field is never dropped: this is a fast path, not a rule.
    static func holdsOnlyKnownFields(_ decoder: Decoder, row: BindingModel) -> Bool {
        guard let c = try? decoder.container(keyedBy: AnyCodingKey.self) else { return false }
        let (rowKeys, inputKeys) = knownKeys(for: row)
        for key in c.allKeys {
            let name = key.stringValue
            guard rowKeys.contains(name) else { return false }
            switch name {
            case "input", "modifierInput":
                guard flatObject(c, key, known: inputKeys) else { return false }
            case "extraModifierInputs":
                guard flatList(c, key, known: inputKeys) else { return false }
            case "outputs", "holdOutputs", "doubleTapOutputs", "tripleTapOutputs":
                guard flatList(c, key, known: outputKeys) else { return false }
            case "macroSteps":
                guard let steps = row.macroSteps, macroStepsKnown(c, key, labels: steps.first.map(stepKeys) ?? []) else {
                    // A null or missing list decodes to nil: scalar, fine.
                    if holdsStructure(c, key) { return false }
                    continue
                }
            default:
                // A scalar is fine; an object or a list of objects here is
                // something this walk does not know how to read.
                if holdsStructure(c, key) { return false }
            }
        }
        return true
    }

    /// An object whose keys are all known and whose values are all scalars.
    private static func flatObject(_ c: KeyedDecodingContainer<AnyCodingKey>, _ key: AnyCodingKey, known: Set<String>) -> Bool {
        guard let o = try? c.nestedContainer(keyedBy: AnyCodingKey.self, forKey: key) else {
            // null (a missing optional) is a scalar
            return !holdsStructure(c, key)
        }
        return flat(o, known: known)
    }

    private static func flat(_ o: KeyedDecodingContainer<AnyCodingKey>, known: Set<String>) -> Bool {
        for k in o.allKeys {
            guard known.contains(k.stringValue), !holdsStructure(o, k) else { return false }
        }
        return true
    }

    /// A list of flat objects with known keys (an empty or null list is fine).
    private static func flatList(_ c: KeyedDecodingContainer<AnyCodingKey>, _ key: AnyCodingKey, known: Set<String>) -> Bool {
        guard var list = try? c.nestedUnkeyedContainer(forKey: key) else { return !holdsStructure(c, key) }
        while !list.isAtEnd {
            guard let o = try? list.nestedContainer(keyedBy: AnyCodingKey.self), flat(o, known: known) else { return false }
        }
        return true
    }

    nonisolated(unsafe) private static var knownStepKeys: Set<String>?
    private static func stepKeys(_ step: MacroStep) -> Set<String> {
        knownKeysLock.lock(); defer { knownKeysLock.unlock() }
        if let s = knownStepKeys { return s }
        let s = labels(step); knownStepKeys = s; return s
    }

    /// Macro steps: known step keys, scalar values, except the action, an
    /// output, and the modifiers, a list of numbers.
    private static func macroStepsKnown(_ c: KeyedDecodingContainer<AnyCodingKey>, _ key: AnyCodingKey, labels stepKeys: Set<String>) -> Bool {
        guard var list = try? c.nestedUnkeyedContainer(forKey: key) else { return !holdsStructure(c, key) }
        while !list.isAtEnd {
            guard let step = try? list.nestedContainer(keyedBy: AnyCodingKey.self) else { return false }
            for k in step.allKeys {
                guard stepKeys.contains(k.stringValue) else { return false }
                switch k.stringValue {
                case "action":
                    guard let o = try? step.nestedContainer(keyedBy: AnyCodingKey.self, forKey: k), flat(o, known: outputKeys) else { return false }
                case "modifiers":
                    guard scalarList(step, k) else { return false }
                default:
                    if holdsStructure(step, k) { return false }
                }
            }
        }
        return true
    }

    /// A list holding no object and no list (an empty one counts).
    private static func scalarList(_ c: KeyedDecodingContainer<AnyCodingKey>, _ key: AnyCodingKey) -> Bool {
        guard var list = try? c.nestedUnkeyedContainer(forKey: key) else { return !holdsStructure(c, key) }
        while !list.isAtEnd {
            if (try? list.nestedContainer(keyedBy: AnyCodingKey.self)) != nil { return false }
            if (try? list.nestedUnkeyedContainer()) != nil { return false }
            // A value that does not decode must not loop forever.
            if (try? list.decode(JSONValue.self)) == nil { return false }
        }
        return true
    }

    /// Whether the value at `key` is an object, or a list holding an object
    /// or a list.
    private static func holdsStructure(_ c: KeyedDecodingContainer<AnyCodingKey>, _ key: AnyCodingKey) -> Bool {
        if (try? c.nestedContainer(keyedBy: AnyCodingKey.self, forKey: key)) != nil { return true }
        guard var list = try? c.nestedUnkeyedContainer(forKey: key) else { return false }
        return !scalarListBody(&list)
    }

    private static func scalarListBody(_ list: inout UnkeyedDecodingContainer) -> Bool {
        while !list.isAtEnd {
            if (try? list.nestedContainer(keyedBy: AnyCodingKey.self)) != nil { return false }
            if (try? list.nestedUnkeyedContainer()) != nil { return false }
            // A value that does not decode must not loop forever.
            if (try? list.decode(JSONValue.self)) == nil { return false }
        }
        return true
    }

    func encode(to encoder: Encoder) throws {
        guard !extras.isEmpty,
              let data = try? JSONEncoder().encode(row),
              case .object(var written)? = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            try row.encode(to: encoder)
            return
        }
        // A field the row has (its own coding keys, which are its property
        // names) and no longer writes was cleared here: not put back as the
        // fragment a newer build's nested field left, which no build reads.
        let known = Set(Mirror(reflecting: row).children.compactMap(\.label))
        Self.merge(extras, into: &written, known: known)
        try JSONValue.object(written).encode(to: encoder)
    }

    /// The part of `file` that `written` lacks: keys it does not have, and
    /// for keys both have, the nested difference of objects and of arrays
    /// of the same length (an entry with no difference is null).
    static func difference(_ file: [String: JSONValue], _ written: [String: JSONValue]) -> [String: JSONValue] {
        var out: [String: JSONValue] = [:]
        for (key, value) in file {
            guard let mine = written[key] else {
                if value != .null { out[key] = value }
                continue
            }
            if let nested = nestedDifference(value, mine) { out[key] = nested }
        }
        return out
    }

    private static func nestedDifference(_ file: JSONValue, _ written: JSONValue) -> JSONValue? {
        switch (file, written) {
        case (.object(let a), .object(let b)):
            let d = difference(a, b)
            return d.isEmpty ? nil : .object(d)
        case (.array(let a), .array(let b)) where a.count == b.count:
            let parts = zip(a, b).map { nestedDifference($0, $1) ?? .null }
            return parts.contains(where: { $0 != .null }) ? .array(parts) : nil
        default:
            return nil
        }
    }

    static func merge(_ extras: [String: JSONValue], into written: inout [String: JSONValue], known: Set<String> = []) {
        for (key, value) in extras {
            guard let mine = written[key] else {
                if !known.contains(key) { written[key] = value }
                continue
            }
            written[key] = merged(value, into: mine)
        }
    }

    private static func merged(_ extra: JSONValue, into mine: JSONValue) -> JSONValue {
        switch (extra, mine) {
        case (.object(let e), .object(var m)):
            merge(e, into: &m)
            return .object(m)
        case (.array(let e), .array(let m)) where e.count == m.count:
            return .array(zip(e, m).map { $0 == .null ? $1 : merged($0, into: $1) })
        default:
            return mine
        }
    }
}

extension JSONValue {
    /// The fields of a keyed container this build has no key for, kept so
    /// a save here writes them back instead of deleting them.
    static func unknownFields(from decoder: Decoder, known: Set<String>) -> [String: JSONValue] {
        var out: [String: JSONValue] = [:]
        if let all = try? decoder.container(keyedBy: AnyCodingKey.self) {
            for key in all.allKeys where !known.contains(key.stringValue) {
                if let value = try? all.decode(JSONValue.self, forKey: key) { out[key.stringValue] = value }
            }
        }
        return out
    }

    /// Writes kept fields back beside the ones this build knows.
    static func encodeUnknownFields(_ extras: [String: JSONValue], to encoder: Encoder) throws {
        guard !extras.isEmpty else { return }
        var c = encoder.container(keyedBy: AnyCodingKey.self)
        for (key, value) in extras { try c.encode(value, forKey: AnyCodingKey(key)) }
    }

    /// The deepest nesting of arrays and objects a preset file may have.
    /// A file this app wrote nests about a dozen levels.
    static let maxNestingDepth = 64

    /// True when the JSON text nests arrays and objects deeper than
    /// `limit`: one pass over the bytes, brackets inside strings not
    /// counted. Asked before every decode of a file, since a kept unknown
    /// field costs far more than its size once it nests in the hundreds
    /// (each level pays the failed tries of `init(from:)` again), and a
    /// file of a few kilobytes held the thread reading it for seconds.
    static func nestsTooDeep(_ data: Data, limit: Int = maxNestingDepth) -> Bool {
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Bool in
            var depth = 0
            var inString = false
            var escaped = false
            for byte in bytes {
                if inString {
                    if escaped { escaped = false }
                    else if byte == 0x5C { escaped = true }
                    else if byte == 0x22 { inString = false }
                    continue
                }
                switch byte {
                case 0x22: inString = true
                case 0x5B, 0x7B:
                    depth += 1
                    if depth > limit { return true }
                case 0x5D, 0x7D: depth -= 1
                default: break
                }
            }
            return false
        }
    }

    /// The error a file refused by `nestsTooDeep` fails with.
    static var nestingError: DecodingError {
        .dataCorrupted(.init(codingPath: [],
                             debugDescription: "Nested deeper than \(maxNestingDepth) levels."))
    }
}

/// A coding key for field names not known at compile time.
struct AnyCodingKey: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }
    init(_ string: String) { stringValue = string }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
}

/// Per-preset automation: side effects that fire on preset activation
/// (auto-open an app) plus cursor utilities that only apply while the
/// preset is running (confine, recenter, hide). Lives on the preset so
/// each game / workflow gets its own choices; global Settings stays
/// out of the way.
struct PresetAutomation: Codable, Hashable {
    /// Posix path or bundle identifier of an app to launch when the
    /// preset activates. Empty string = no auto-launch. Examples:
    /// "/Applications/Steam.app", "com.valvesoftware.steam".
    var launchAppPath: String = ""
    /// Optional URL to open after launching the app (e.g. a steam://
    /// link to start a specific game). Empty = nothing.
    var launchURL: String = ""

    /// Confine the cursor away from screen edges while this preset
    /// runs. Same behavior as the global CursorGuard toggle, just
    /// preset-scoped.
    var confineCursor: Bool = false
    var confineBufferPx: Double = 24

    /// Periodically warp the cursor back to the center of its screen.
    var autoRecenterCursor: Bool = false
    var autoRecenterIntervalMs: Double = 500

    /// Hide the OS cursor for the duration of the preset.
    var hideCursorWhileActive: Bool = false

    /// Cursor sensitivity multiplier applied to mouse-move outputs the
    /// preset fires (independent of macOS pointer-speed slider).
    var sensitivityMultiplier: Double = 1.0

    /// The same for scrolling: multiplies every stick, dial and touchpad
    /// scroll the preset makes. Set from the preset's own page, next to the
    /// pointer speed, so no row has to be opened to change either.
    var scrollMultiplier: Double = 1.0

    /// Bundle identifiers of apps that automatically activate this preset
    /// when one of them comes to the front (gated by the global toggle in
    /// Settings). Optional, not defaulted, so preset files saved before
    /// this field existed decode unchanged.
    var autoActivateBundleIDs: [String]?

    /// Names of controllers that activate this preset when one connects;
    /// it steps aside when the last of them disconnects. Matched the way a
    /// device group picks its controller by name, and gated by the same
    /// automatic switching toggle in Settings. Optional so older files
    /// are unchanged.
    var autoActivateControllers: [String]?

    /// The D-pad counts one direction at a time: the direction pressed first
    /// keeps the pad until it is let go, and a diagonal that is pressed
    /// straight away waits until it settles on one side. A quick press on
    /// many pads grazes the neighboring direction, which fired two rows at
    /// once (Copy and Cut, a page and a tab). Optional so older files and
    /// presets that never set it are unchanged; nil is off.
    var dpadOneDirection: Bool?
    /// Opens the auto-launch app without bringing it to the front. Optional
    /// so older files are unchanged; nil brings it forward as before.
    var launchInBackground: Bool?
    /// Flips the scrolling this preset makes, up and down or sideways.
    /// Optional so older files are unchanged; nil is off.
    var scrollReverseVertical: Bool?
    var scrollReverseHorizontal: Bool?
    /// Glides each scroll this preset makes out over a short time instead
    /// of jumping, wheel notches included. nil is off.
    var smoothScrolling: Bool?
    /// How long a smooth scroll takes to settle, in milliseconds. nil is
    /// the default, kept while smooth scrolling is off.
    var smoothScrollMs: Double?
    static let defaultSmoothScrollMs: Double = 200
    /// The mouse wheel follows Scroll direction and Smooth scrolling too,
    /// unless these are set. nil is included.
    var scrollReverseSkipsMouse: Bool?
    var smoothScrollSkipsMouse: Bool?
    /// Scroll direction flips a trackpad and Magic Mouse too. nil is off:
    /// macOS's Natural Scrolling setting is theirs unless asked.
    var scrollReverseTrackpad: Bool?
    /// Scroll speed scales the mouse wheel and the trackpad too. nil is
    /// off, so a preset saved with a scroll speed keeps the real mouse as
    /// it was.
    var scrollSpeedIncludesMouse: Bool?
    var scrollSpeedIncludesTrackpad: Bool?
    /// Pointer speed scales the Mac's own mouse and trackpad too. nil is
    /// off, so a preset saved with a pointer speed keeps them as they were.
    var pointerSpeedIncludesMouse: Bool?
    /// The Mac's own mouse and trackpad move the pointer the other way,
    /// left and right, up and down. nil is off.
    var pointerReverseHorizontal: Bool?
    var pointerReverseVertical: Bool?
    /// Steadies the Mac's own mouse and trackpad: 0 off, up to 1, how much
    /// each move is smoothed into the ones before it, for a hand that
    /// shakes. nil is off.
    var pointerSteadying: Double?
    /// Device options for while this preset runs; nil follows Settings.
    /// The PlayStation light bar left to macOS and other apps.
    var leaveLightBar: Bool?
    /// Minutes a wireless controller may sit unused before it is
    /// disconnected; 0 never while this preset runs.
    var idleDisconnectMinutes: Int?
    /// Paired controllers are asked to connect when this preset starts.
    var reconnectOnStart: Bool?
    /// The preset does nothing unless one of autoActivateBundleIDs is in
    /// front, even when started by hand. nil is off.
    var onlyInListedApps: Bool?

    /// Automation fields this build has no key for (written by a newer
    /// version), kept and written back so saving here does not delete them.
    var extraFields: [String: JSONValue] = [:]
}

extension PresetAutomation {
    enum CodingKeys: String, CodingKey, CaseIterable {
        case launchAppPath, launchURL, confineCursor, confineBufferPx
        case autoRecenterCursor, autoRecenterIntervalMs, hideCursorWhileActive
        case sensitivityMultiplier, autoActivateBundleIDs
        case scrollMultiplier
        case dpadOneDirection
        case launchInBackground
        case scrollReverseVertical, scrollReverseHorizontal
        case smoothScrolling, smoothScrollMs
        case scrollReverseSkipsMouse, smoothScrollSkipsMouse, onlyInListedApps
        case scrollReverseTrackpad
        case scrollSpeedIncludesMouse, scrollSpeedIncludesTrackpad
        case pointerSpeedIncludesMouse
        case pointerReverseHorizontal, pointerReverseVertical, pointerSteadying
        case leaveLightBar, idleDisconnectMinutes, reconnectOnStart
        case autoActivateControllers
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(launchAppPath, forKey: .launchAppPath)
        try c.encode(launchURL, forKey: .launchURL)
        try c.encode(confineCursor, forKey: .confineCursor)
        try c.encode(confineBufferPx, forKey: .confineBufferPx)
        try c.encode(autoRecenterCursor, forKey: .autoRecenterCursor)
        try c.encode(autoRecenterIntervalMs, forKey: .autoRecenterIntervalMs)
        try c.encode(hideCursorWhileActive, forKey: .hideCursorWhileActive)
        try c.encode(sensitivityMultiplier, forKey: .sensitivityMultiplier)
        try c.encode(scrollMultiplier, forKey: .scrollMultiplier)
        try c.encodeIfPresent(autoActivateBundleIDs, forKey: .autoActivateBundleIDs)
        try c.encodeIfPresent(dpadOneDirection, forKey: .dpadOneDirection)
        try c.encodeIfPresent(launchInBackground, forKey: .launchInBackground)
        try c.encodeIfPresent(scrollReverseVertical, forKey: .scrollReverseVertical)
        try c.encodeIfPresent(scrollReverseHorizontal, forKey: .scrollReverseHorizontal)
        try c.encodeIfPresent(smoothScrolling, forKey: .smoothScrolling)
        try c.encodeIfPresent(smoothScrollMs, forKey: .smoothScrollMs)
        try c.encodeIfPresent(scrollReverseSkipsMouse, forKey: .scrollReverseSkipsMouse)
        try c.encodeIfPresent(smoothScrollSkipsMouse, forKey: .smoothScrollSkipsMouse)
        try c.encodeIfPresent(onlyInListedApps, forKey: .onlyInListedApps)
        try c.encodeIfPresent(scrollReverseTrackpad, forKey: .scrollReverseTrackpad)
        try c.encodeIfPresent(scrollSpeedIncludesMouse, forKey: .scrollSpeedIncludesMouse)
        try c.encodeIfPresent(scrollSpeedIncludesTrackpad, forKey: .scrollSpeedIncludesTrackpad)
        try c.encodeIfPresent(pointerSpeedIncludesMouse, forKey: .pointerSpeedIncludesMouse)
        try c.encodeIfPresent(pointerReverseHorizontal, forKey: .pointerReverseHorizontal)
        try c.encodeIfPresent(pointerReverseVertical, forKey: .pointerReverseVertical)
        try c.encodeIfPresent(pointerSteadying, forKey: .pointerSteadying)
        try c.encodeIfPresent(leaveLightBar, forKey: .leaveLightBar)
        try c.encodeIfPresent(idleDisconnectMinutes, forKey: .idleDisconnectMinutes)
        try c.encodeIfPresent(reconnectOnStart, forKey: .reconnectOnStart)
        try c.encodeIfPresent(autoActivateControllers, forKey: .autoActivateControllers)
        try JSONValue.encodeUnknownFields(extraFields, to: encoder)
    }

    /// Lenient decode: each field falls back to its default when missing.
    /// Swift's synthesized Decodable emits `decode` (not decodeIfPresent) for
    /// non-optional stored properties and throws keyNotFound on an absent key,
    /// which would take the whole Preset decode down and silently drop the
    /// preset from the sidebar. Adding one new automation field in a future
    /// build must never vanish a user's existing presets. Matches DriveConfig.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        var a = PresetAutomation()
        a.launchAppPath = c.lenient(String.self, .launchAppPath) ?? a.launchAppPath
        a.launchURL = c.lenient(String.self, .launchURL) ?? a.launchURL
        a.confineCursor = c.lenient(Bool.self, .confineCursor) ?? a.confineCursor
        a.confineBufferPx = c.lenient(Double.self, .confineBufferPx) ?? a.confineBufferPx
        a.autoRecenterCursor = c.lenient(Bool.self, .autoRecenterCursor) ?? a.autoRecenterCursor
        a.autoRecenterIntervalMs = c.lenient(Double.self, .autoRecenterIntervalMs) ?? a.autoRecenterIntervalMs
        a.hideCursorWhileActive = c.lenient(Bool.self, .hideCursorWhileActive) ?? a.hideCursorWhileActive
        a.sensitivityMultiplier = c.lenient(Double.self, .sensitivityMultiplier) ?? a.sensitivityMultiplier
        a.scrollMultiplier = c.lenient(Double.self, .scrollMultiplier) ?? a.scrollMultiplier
        a.autoActivateBundleIDs = c.lenient([String].self, .autoActivateBundleIDs) ?? a.autoActivateBundleIDs
        a.dpadOneDirection = c.lenient(Bool.self, .dpadOneDirection)
        a.launchInBackground = c.lenient(Bool.self, .launchInBackground)
        a.scrollReverseVertical = c.lenient(Bool.self, .scrollReverseVertical)
        a.scrollReverseHorizontal = c.lenient(Bool.self, .scrollReverseHorizontal)
        a.smoothScrolling = c.lenient(Bool.self, .smoothScrolling)
        a.smoothScrollMs = c.lenient(Double.self, .smoothScrollMs)
        a.scrollReverseSkipsMouse = c.lenient(Bool.self, .scrollReverseSkipsMouse)
        a.smoothScrollSkipsMouse = c.lenient(Bool.self, .smoothScrollSkipsMouse)
        a.onlyInListedApps = c.lenient(Bool.self, .onlyInListedApps)
        a.scrollReverseTrackpad = c.lenient(Bool.self, .scrollReverseTrackpad)
        a.scrollSpeedIncludesMouse = c.lenient(Bool.self, .scrollSpeedIncludesMouse)
        a.scrollSpeedIncludesTrackpad = c.lenient(Bool.self, .scrollSpeedIncludesTrackpad)
        a.pointerSpeedIncludesMouse = c.lenient(Bool.self, .pointerSpeedIncludesMouse)
        a.pointerReverseHorizontal = c.lenient(Bool.self, .pointerReverseHorizontal)
        a.pointerReverseVertical = c.lenient(Bool.self, .pointerReverseVertical)
        a.pointerSteadying = c.lenient(Double.self, .pointerSteadying)
        a.leaveLightBar = c.lenient(Bool.self, .leaveLightBar)
        a.idleDisconnectMinutes = c.lenient(Int.self, .idleDisconnectMinutes)
        a.reconnectOnStart = c.lenient(Bool.self, .reconnectOnStart)
        a.autoActivateControllers = c.lenient([String].self, .autoActivateControllers)
        a.extraFields = JSONValue.unknownFields(from: decoder, known: Set(CodingKeys.allCases.map(\.stringValue)))
        self = a
    }
}

/// A complete preset containing name, tag, and joystick mappings
/// One-stick "drive" mapping: turns a single analog stick into a full
/// vehicle control scheme the way a power wheelchair drives from one
/// joystick. Stick X steers, stick Y is throttle forward and brake back,
/// and a gesture (snapping the stick to the back wall a few times) shifts
/// between Drive and Reverse. Output is keyboard + mouse, so variable
/// throttle on a binary key is produced by fast on/off pulsing (PWM): the
/// further you push, the larger the share of each pulse cycle the key is
/// held, which most keyboard-driveable games read as proportional speed.
///
/// Every field has a default so older preset files (which have no
/// `driveConfig` key at all) decode cleanly.
struct DriveConfig: Codable, Hashable {
    /// Master switch. When false the engine ignores the whole block.
    var enabled: Bool = false
    /// Controller slot (0-3) the drive stick lives on.
    var slot: Int = 0
    /// Axis indices on that controller: X steers, Y is throttle/brake.
    var steerAxis: Int = 0
    var throttleAxis: Int = 1
    /// Some sticks report "up" as negative; flip per stick.
    var invertSteer: Bool = false
    var invertThrottle: Bool = false
    /// Center deadzone applied to both axes (0-1).
    var deadzone: Double = 0.12

    enum SteerMode: String, Codable, CaseIterable, Identifiable {
        case mouse, keys
        var id: String { rawValue }
        var displayName: String { self == .mouse ? String(localized: "Mouse (analog)") : String(localized: "Keys (A / D)") }
    }
    /// Steering output: analog mouse-X (smooth) or left/right keys (pulsed).
    var steerMode: SteerMode = .mouse
    /// Mouse pixels per frame at full lock when steerMode == .mouse.
    var steerMouseSpeed: Double = 18
    /// HID usage codes for key steering (default A / D).
    var steerLeftKey: Int = 4
    var steerRightKey: Int = 7

    /// HID usage codes for motion. Default W accelerate, S brake.
    var accelKey: Int = 26
    var brakeKey: Int = 22
    /// Key used to move while in Reverse gear. Defaults to the brake key
    /// (S), which many games treat as reverse once stopped.
    var reverseKey: Int = 22
    /// Response curve exponent for throttle (1 = linear, >1 = gentler off
    /// center for fine low-speed control).
    var throttleCurve: Double = 1.0
    /// Response curve exponent for steering (1 = linear, >1 = gentle center,
    /// progressive lock toward the edges).
    var steerCurve: Double = 1.0
    /// When true the throttle axis is a unipolar trigger that rests at one
    /// end (its whole range maps to forward; there is no backward, so the
    /// reverse gesture is disabled). When false it is a centered stick.
    var throttleIsTrigger: Bool = false
    /// Optional active slow-down: while the stick sits centered in Drive,
    /// hold the brake lightly so the vehicle decelerates instead of coasting,
    /// the way a power wheelchair stops when you release the stick. Off by
    /// default. `coastBrakeStrength` is the held brake duty (0-1).
    var coastBrake: Bool = false
    var coastBrakeStrength: Double = 0.5
    /// PWM cycle length in poll ticks (at 120 Hz, 6 ticks = 20 Hz pulsing).
    var pwmPeriodTicks: Int = 6

    /// Reverse gesture: snap the stick fully back `reverseTapCount` times
    /// within `reverseWindowMs` to shift into Reverse; push fully forward to
    /// shift back to Drive. `gestureThreshold` is the fraction of full
    /// deflection that counts as hitting the "wall".
    var reverseGestureEnabled: Bool = true
    var reverseTapCount: Int = 2
    var reverseWindowMs: Int = 700
    var gestureThreshold: Double = 0.85

    /// Drive mode fields this build has no key for (written by a newer
    /// version), kept and written back so saving here does not delete them.
    var extraFields: [String: JSONValue] = [:]
}

extension DriveConfig {
    enum CodingKeys: String, CodingKey, CaseIterable {
        case enabled, slot, steerAxis, throttleAxis, invertSteer, invertThrottle
        case deadzone, steerMode, steerMouseSpeed, steerLeftKey, steerRightKey
        case accelKey, brakeKey, reverseKey, throttleCurve, pwmPeriodTicks
        case reverseGestureEnabled, reverseTapCount, reverseWindowMs, gestureThreshold
        case steerCurve, throttleIsTrigger, coastBrake, coastBrakeStrength
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(enabled, forKey: .enabled)
        try c.encode(slot, forKey: .slot)
        try c.encode(steerAxis, forKey: .steerAxis)
        try c.encode(throttleAxis, forKey: .throttleAxis)
        try c.encode(invertSteer, forKey: .invertSteer)
        try c.encode(invertThrottle, forKey: .invertThrottle)
        try c.encode(deadzone, forKey: .deadzone)
        try c.encode(steerMode, forKey: .steerMode)
        try c.encode(steerMouseSpeed, forKey: .steerMouseSpeed)
        try c.encode(steerLeftKey, forKey: .steerLeftKey)
        try c.encode(steerRightKey, forKey: .steerRightKey)
        try c.encode(accelKey, forKey: .accelKey)
        try c.encode(brakeKey, forKey: .brakeKey)
        try c.encode(reverseKey, forKey: .reverseKey)
        try c.encode(throttleCurve, forKey: .throttleCurve)
        try c.encode(pwmPeriodTicks, forKey: .pwmPeriodTicks)
        try c.encode(reverseGestureEnabled, forKey: .reverseGestureEnabled)
        try c.encode(reverseTapCount, forKey: .reverseTapCount)
        try c.encode(reverseWindowMs, forKey: .reverseWindowMs)
        try c.encode(gestureThreshold, forKey: .gestureThreshold)
        try c.encode(steerCurve, forKey: .steerCurve)
        try c.encode(throttleIsTrigger, forKey: .throttleIsTrigger)
        try c.encode(coastBrake, forKey: .coastBrake)
        try c.encode(coastBrakeStrength, forKey: .coastBrakeStrength)
        try JSONValue.encodeUnknownFields(extraFields, to: encoder)
    }

    /// Lenient decode: every field falls back to its default when missing.
    /// Without this, a present-but-partial `driveConfig` object (hand-edited
    /// file or a forward/backward schema change) would throw and take the
    /// whole Preset decode down with it, silently dropping the preset. The
    /// default `init()` (all defaults) and memberwise init stay available
    /// because this lives in an extension. Matches the rest of the model.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        var d = DriveConfig()
        d.enabled = c.lenient(Bool.self, .enabled) ?? d.enabled
        // Never negative: a slot of -1 from a file indexed the groups on
        // the first poll.
        d.slot = max(0, c.lenient(Int.self, .slot) ?? d.slot)
        d.steerAxis = max(0, c.lenient(Int.self, .steerAxis) ?? d.steerAxis)
        d.throttleAxis = max(0, c.lenient(Int.self, .throttleAxis) ?? d.throttleAxis)
        d.invertSteer = c.lenient(Bool.self, .invertSteer) ?? d.invertSteer
        d.invertThrottle = c.lenient(Bool.self, .invertThrottle) ?? d.invertThrottle
        d.deadzone = c.lenient(Double.self, .deadzone) ?? d.deadzone
        // try?: a steering mode added by a newer build falls back to the default.
        d.steerMode = ((try? c.decodeIfPresent(SteerMode.self, forKey: .steerMode)) ?? nil) ?? d.steerMode
        d.steerMouseSpeed = c.lenient(Double.self, .steerMouseSpeed) ?? d.steerMouseSpeed
        d.steerLeftKey = c.lenient(Int.self, .steerLeftKey) ?? d.steerLeftKey
        d.steerRightKey = c.lenient(Int.self, .steerRightKey) ?? d.steerRightKey
        d.accelKey = c.lenient(Int.self, .accelKey) ?? d.accelKey
        d.brakeKey = c.lenient(Int.self, .brakeKey) ?? d.brakeKey
        d.reverseKey = c.lenient(Int.self, .reverseKey) ?? d.reverseKey
        d.throttleCurve = c.lenient(Double.self, .throttleCurve) ?? d.throttleCurve
        d.pwmPeriodTicks = c.lenient(Int.self, .pwmPeriodTicks) ?? d.pwmPeriodTicks
        d.reverseGestureEnabled = c.lenient(Bool.self, .reverseGestureEnabled) ?? d.reverseGestureEnabled
        d.reverseTapCount = c.lenient(Int.self, .reverseTapCount) ?? d.reverseTapCount
        d.reverseWindowMs = c.lenient(Int.self, .reverseWindowMs) ?? d.reverseWindowMs
        d.gestureThreshold = c.lenient(Double.self, .gestureThreshold) ?? d.gestureThreshold
        d.steerCurve = c.lenient(Double.self, .steerCurve) ?? d.steerCurve
        d.throttleIsTrigger = c.lenient(Bool.self, .throttleIsTrigger) ?? d.throttleIsTrigger
        d.coastBrake = c.lenient(Bool.self, .coastBrake) ?? d.coastBrake
        d.coastBrakeStrength = c.lenient(Double.self, .coastBrakeStrength) ?? d.coastBrakeStrength
        d.extraFields = JSONValue.unknownFields(from: decoder, known: Set(CodingKeys.allCases.map(\.stringValue)))
        self = d
    }
}

struct Preset: Identifiable, Codable, Hashable {
    let id: UUID
    var name: String
    var tag: String
    var joysticks: [JoystickMapping]
    var filename: String
    var isActive: Bool
    var createdAt: Date
    var modifiedAt: Date
    /// Optional group this preset belongs to in the sidebar. `nil` means
    /// the preset shows in the default "Ungrouped" section. Codable safe -
    /// older preset files without this key just decode with `nil` here.
    var groupID: UUID?
    /// Free-form per-preset notes shown on the detail page. Stays empty
    /// unless the user writes something. Codable-optional so older preset
    /// files decode without the field.
    var notes: String = ""

    /// The regions this preset draws: zones on the DualSense touchpad, areas
    /// of the screen for the pointer, and zones on each stick (keyed by stick
    /// index as a string, "0" left and "1" right). They belong to the preset
    /// and travel with it in the file. The region services only ever hold
    /// the copies of the preset that is running or being edited.
    var touchpadRegions: [TouchpadRegion] = []
    var cursorRegions: [TouchpadRegion] = []
    /// Screen color watches the rows refer to (1.9). Kept with the preset
    /// like its regions; loaded into ScreenPixelService while it runs.
    var screenPixels: [ScreenPixelWatch] = []
    /// Screen text watches and voice phrases (1.9), kept the same way.
    var screenTexts: [ScreenTextWatch] = []
    var voicePhrases: [VoicePhrase] = []
    var stickRegions: [String: [TouchpadRegion]] = [:]
    /// Written with every save; see `currentFormatVersion`.
    var formatVersion: Int = Preset.currentFormatVersion
    /// The version the file it was read from said, for telling a file
    /// written before 1.6 on import. Not saved.
    var writtenByFormatVersion: Int = Preset.currentFormatVersion
    /// Explicit position among its siblings (same folder, or ungrouped).
    ///
    /// `nil` means "this file predates manual ordering". Those presets fall
    /// back to newest-modified-first, exactly as before, and are assigned a
    /// real value the first time the library loads, so old preset files keep
    /// working and keep their familiar order.
    var sortOrder: Int?
    /// System-wide chord that switches to this preset. Pressing it while
    /// this preset is already the active one stops it instead. Optional, so
    /// presets saved before this existed decode unchanged.
    var activateHotKey: HotKeySpec?
    /// RGB light-bar color override stored as 0-255 components. When non-nil
    /// the mapping engine paints the controller's light bar with this color
    /// while the preset is active, and reverts to the slot's general color
    /// when the preset stops. Optional so older files decode cleanly.
    var lightBarColor: RGBLightColor?
    /// Brightness override applied alongside `lightBarColor` (0 = off,
    /// 1 = dim, 2 = bright). nil = inherit the slot's current brightness.
    var lightBarBrightness: Int?
    /// Rainbow (the RGB cycle) on the light bar while the preset runs, in
    /// place of `lightBarColor`. nil or false: no rainbow. Optional so
    /// older files decode unchanged.
    var lightBarRainbow: Bool?
    /// How fast that rainbow cycles: 1 is one full loop every 3 seconds,
    /// the same scale as the controller menu's speed slider
    /// (`lightBarRainbowSpeedRange`). nil is 1.
    var lightBarRainbowSpeed: Double?
    /// The speed slider's range, which a file's value is held to.
    static let lightBarRainbowSpeedRange: ClosedRange<Double> = 0.25...6.0
    /// The DualSense's adaptive triggers while the preset runs, L2 and R2
    /// each: nil or 0 leaves one alone, 1 light, 2 medium, 3 firm
    /// resistance across the pull.
    var triggerFeelLeft: Int?
    var triggerFeelRight: Int?
    /// The built-in updates (BuiltInUpdate ids) this copy has had: seeded
    /// with the rows, or taken in the editor. Kept across every save, where
    /// the format number is rewritten by each one, so a backup of an
    /// untouched older copy still reads as untouched once the update is
    /// applied, and rows deleted after it are the person's edit.
    var seenUpdates: [String]?

    /// Per-preset automation: cursor confine + recenter, hide cursor,
    /// auto-open an application on activate. Lives on the preset (not
    /// global Settings) because these are inherently per-game choices -
    /// the cursor confinement for an FPS preset shouldn't follow you
    /// into a desktop-tool preset. Optional so older preset files
    /// decode cleanly with defaults.
    var automation: PresetAutomation = PresetAutomation()

    /// The controller family this preset is made for (Xbox, PlayStation,
    /// Nintendo). Its face and menu buttons are named and drawn that way in
    /// the Live Visualizer and the editor, whatever pad is connected. nil
    /// (or Automatic) follows the connected controller and Settings.
    /// Optional, so older preset files decode unchanged.
    var buttonFamily: FaceLetters?
    /// The controller this preset's Virtual Controller outputs appear as
    /// to a game. nil is an Xbox controller, as every preset was before
    /// there was a choice. Optional, so older preset files decode unchanged.
    var virtualControllerKind: VirtualGamepadKind?
    /// The game's own stick deadzone, in percent, that the Virtual
    /// Controller lifts its sticks past, so the smallest push still moves
    /// the game. nil or 0 is none.
    var virtualControllerDeadzone: Int?
    /// Whether a PlayStation or Switch Pro Virtual Controller passes on the
    /// motion (and a PlayStation one the touchpad) of the real pad behind
    /// it, for games that aim by tilting or read the touchpad. nil is off:
    /// a pad lying still, no finger.
    var virtualControllerMotion: Bool?
    /// The family in place before the Live Visualizer's Controller menu
    /// first set one, so Automatic can put it back: nil when nothing is
    /// held, "" for none, else the family's raw value.
    var familyBeforeModel: String?

    /// One-stick driving scheme for this preset. nil / disabled for the
    /// vast majority of presets; opt-in per game. Optional so older preset
    /// files decode cleanly.
    var driveConfig: DriveConfig?

    /// Top-level fields and joystick groups this build could not read
    /// (written by a newer version), kept as they were and written back on
    /// save so a round trip through this build does not delete them.
    var extraFields: [String: JSONValue] = [:]
    var unreadableJoysticks: [JSONValue] = []
    /// Zones this build could not read (a newer version shaped one of
    /// their fields differently), kept as they were and written back after
    /// the readable zones of the same list, so a save here does not delete
    /// them: by list ("touchpadRegions", "cursorRegions"), and for stick
    /// zones by stick key.
    var unreadableRegions: [String: [JSONValue]] = [:]
    var unreadableStickRegions: [String: [JSONValue]] = [:]
    /// Screen colors, screen texts and voice phrases this build could not
    /// read, kept the same way, by list ("screenPixels", "screenTexts",
    /// "voicePhrases"): a save here dropped them, and the rows that wait for
    /// them had nothing to wait for back in the build that wrote them.
    var unreadableWatches: [String: [JSONValue]] = [:]
    /// How many zones are kept that way.
    var unreadableRegionCount: Int {
        unreadableRegions.values.reduce(0) { $0 + $1.count }
            + unreadableStickRegions.values.reduce(0) { $0 + $1.count }
    }

    init(name: String = "New Preset", tag: String = "No tag", joysticks: [JoystickMapping] = [],
         filename: String = "", isActive: Bool = false, groupID: UUID? = nil) {
        self.id = UUID()
        self.name = name
        self.tag = tag
        self.joysticks = joysticks
        self.filename = filename.isEmpty ? Preset.generateFilename() : filename
        self.isActive = isActive
        self.createdAt = Date()
        self.modifiedAt = Date()
        self.groupID = groupID
    }

    enum CodingKeys: String, CodingKey, CaseIterable {
        case id, name, tag, joysticks, filename, isActive, createdAt, modifiedAt
        case groupID, notes, lightBarColor, lightBarBrightness, automation, driveConfig
        case sortOrder
        case touchpadRegions, cursorRegions, stickRegions
        case screenPixels, screenTexts, voicePhrases
        // Was missing here, so the synthesized encode(to:) silently dropped
        // every per-preset shortcut on save and init(from:) never read one
        // back. Setting a preset shortcut appeared to work and then did
        // nothing, because it never reached disk.
        case activateHotKey
        case formatVersion
        case buttonFamily
        case familyBeforeModel
        case virtualControllerKind
        case virtualControllerDeadzone
        case virtualControllerMotion
        case lightBarRainbow, lightBarRainbowSpeed
        case triggerResistance, triggerFeelLeft, triggerFeelRight
        case seenUpdates
    }

    /// The on-disk format this file was written in. Absent means 1. Read
    /// so a later change of meaning has somewhere to branch, and so a much
    /// newer file can be recognized instead of misread.
    /// 2 from 1.6: a file with less was written before 1.6, so an import
    /// gets the 1.6 upgrades and the Switch and 8BitDo row check. 1.5
    /// reads a newer version as far as it understands it.
    /// 3 from 1.7: a stick zone takes over its stick's direction rows unless
    /// it shares the stick; zone rows in a file with less keep sharing, so a
    /// 1.6 preset behaves as it did.
    /// 4 from 1.9: Block also holds back a keyboard key, a key sequence's
    /// keys and a double-clicked mouse button. Before, only a pressed
    /// mouse button blocked, and the flag stayed on a row whose input was
    /// changed, so in a file with less it is dropped from every other row
    /// rather than silently swallowing a key after the update.
    /// 5 from 1.12: a screen region, touchpad region or touchpad swipe row
    /// on a Virtual Controller stick or trigger follows the pointer or the
    /// finger unless its Follow switch is off. Such a row in a file with
    /// less gets the switch off, so it keeps pushing the control as far as
    /// How far says, as it did before.
    static let currentFormatVersion = 5

    /// Custom Codable init so older preset files without `notes`,
    /// `lightBarColor`, or `lightBarBrightness` keys still decode cleanly
    /// (the synthesized Codable would otherwise require every key).
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(UUID.self, forKey: .id)
        self.name = try c.decode(String.self, forKey: .name)
        // Only the id and the name are genuinely required. Everything else
        // has a sensible default, so a hand-edited file or one written by a
        // build that stopped emitting a field still loads.
        self.tag = (try? c.decodeIfPresent(String.self, forKey: .tag)) ?? ""
        // One group at a time: a group this build cannot read is kept raw
        // instead of making the whole preset unreadable.
        var groups: [JoystickMapping] = []
        var rawGroups: [JSONValue] = []
        if var list = try? c.nestedUnkeyedContainer(forKey: .joysticks) {
            while !list.isAtEnd {
                if let group = try? list.decode(JoystickMapping.self) {
                    groups.append(group)
                } else if let raw = try? list.decode(JSONValue.self) {
                    rawGroups.append(raw)
                } else {
                    break
                }
            }
        }
        // Row ids are unique across the whole preset too: the engine keys
        // per-row state by id alone, so a slot copied by hand shared its
        // toggles and held keys with the slot it came from.
        var seenRowIDs = Set<UUID>()
        // Group ids too: the views tell groups apart by id.
        var seenGroupIDs = Set<UUID>()
        for g in groups.indices where !seenGroupIDs.insert(groups[g].id).inserted {
            groups[g].id = UUID()
        }
        for g in groups.indices {
            for r in groups[g].bindings.indices where !seenRowIDs.insert(groups[g].bindings[r].id).inserted {
                // The row's newer-build fields follow it to its new id.
                let old = groups[g].bindings[r].id
                groups[g].bindings[r].id = UUID()
                if let extras = groups[g].rowExtraFields.removeValue(forKey: old) {
                    groups[g].rowExtraFields[groups[g].bindings[r].id] = extras
                }
            }
        }
        self.joysticks = groups
        self.unreadableJoysticks = rawGroups
        self.filename = try c.decodeIfPresent(String.self, forKey: .filename) ?? "\(id.uuidString).json"
        self.isActive = try c.decodeIfPresent(Bool.self, forKey: .isActive) ?? false
        // Dates are metadata and never block a load: a file written by
        // another tool (or edited by hand) may carry ISO 8601 strings, which
        // failed the whole import as "doesn't match the preset schema".
        func date(_ key: CodingKeys) -> Date? {
            if let d = try? c.decodeIfPresent(Date.self, forKey: key) { return d }
            guard let text = try? c.decodeIfPresent(String.self, forKey: key) else { return nil }
            let iso = ISO8601DateFormatter()
            if let d = iso.date(from: text) { return d }
            iso.formatOptions.insert(.withFractionalSeconds)
            return iso.date(from: text)
        }
        self.createdAt = date(.createdAt) ?? Date()
        self.modifiedAt = date(.modifiedAt) ?? createdAt
        let version = (try? c.decodeIfPresent(Int.self, forKey: .formatVersion)) ?? 1
        // A newer file keeps its version: what this build does not
        // understand is written back unchanged (see extraFields), so the
        // newer build still recognizes its own file.
        self.formatVersion = max(version, Self.currentFormatVersion)
        self.writtenByFormatVersion = version
        if version > Self.currentFormatVersion {
            NSLog("Preset \(name): written by a newer format (\(version)); reading what this build understands")
        }
        self.groupID = (try? c.decodeIfPresent(UUID.self, forKey: .groupID)) ?? nil
        self.notes = try c.decodeIfPresent(String.self, forKey: .notes) ?? ""
        // Optional parts decode leniently: one field a newer build shaped
        // differently must not make the whole preset unreadable.
        self.lightBarColor = (try? c.decodeIfPresent(RGBLightColor.self, forKey: .lightBarColor)) ?? nil
        self.lightBarBrightness = (try? c.decodeIfPresent(Int.self, forKey: .lightBarBrightness)) ?? nil
        self.lightBarRainbow = (try? c.decodeIfPresent(Bool.self, forKey: .lightBarRainbow)) ?? nil
        self.lightBarRainbowSpeed = (try? c.decodeIfPresent(Double.self, forKey: .lightBarRainbowSpeed)) ?? nil
        // triggerResistance was one value for both triggers for a few days
        // of 1.8 development; it reads into both.
        let both = (try? c.decodeIfPresent(Int.self, forKey: .triggerResistance)) ?? nil
        self.triggerFeelLeft = ((try? c.decodeIfPresent(Int.self, forKey: .triggerFeelLeft)) ?? nil) ?? both
        self.triggerFeelRight = ((try? c.decodeIfPresent(Int.self, forKey: .triggerFeelRight)) ?? nil) ?? both
        self.seenUpdates = (try? c.decodeIfPresent([String].self, forKey: .seenUpdates)) ?? nil
        self.automation = ((try? c.decodeIfPresent(PresetAutomation.self, forKey: .automation)) ?? nil)
            ?? PresetAutomation()
        self.driveConfig = (try? c.decodeIfPresent(DriveConfig.self, forKey: .driveConfig)) ?? nil
        self.activateHotKey = (try? c.decodeIfPresent(HotKeySpec.self, forKey: .activateHotKey)) ?? nil
        self.sortOrder = (try? c.decodeIfPresent(Int.self, forKey: .sortOrder)) ?? nil
        // One region at a time: a region this build cannot read (a field
        // missing, or shaped differently by a newer version) leaves only
        // itself out, not the whole preset. It is kept as raw JSON and
        // written back: stepped over, it vanished without a word and the
        // next save deleted it from the file.
        func zones(_ list: inout UnkeyedDecodingContainer) -> (read: [TouchpadRegion], raw: [JSONValue]) {
            var out: [TouchpadRegion] = []
            var raw: [JSONValue] = []
            while !list.isAtEnd {
                if let r = try? list.decode(TouchpadRegion.self) { out.append(r) }
                else if let kept = try? list.decode(JSONValue.self) { raw.append(kept) }
                else { break }
            }
            return (out, raw)
        }
        var rawRegions: [String: [JSONValue]] = [:]
        func regions(_ key: CodingKeys) -> [TouchpadRegion] {
            guard var list = try? c.nestedUnkeyedContainer(forKey: key) else { return [] }
            let got = zones(&list)
            if !got.raw.isEmpty { rawRegions[key.stringValue] = got.raw }
            return got.read
        }
        self.touchpadRegions = regions(.touchpadRegions)
        self.cursorRegions = regions(.cursorRegions)
        self.unreadableRegions = rawRegions
        // Same tolerance for the watches: one bad entry never drops the rest.
        if var list = try? c.nestedUnkeyedContainer(forKey: .screenPixels) {
            var out: [ScreenPixelWatch] = []
            while !list.isAtEnd {
                if let w = try? list.decode(ScreenPixelWatch.self) { out.append(w) }
                else if let raw = try? list.decode(JSONValue.self) { unreadableWatches["screenPixels", default: []].append(raw) }
                else { break }
            }
            self.screenPixels = out
        }
        if var list = try? c.nestedUnkeyedContainer(forKey: .screenTexts) {
            var out: [ScreenTextWatch] = []
            while !list.isAtEnd {
                if let w = try? list.decode(ScreenTextWatch.self) { out.append(w) }
                else if let raw = try? list.decode(JSONValue.self) { unreadableWatches["screenTexts", default: []].append(raw) }
                else { break }
            }
            self.screenTexts = out
        }
        if var list = try? c.nestedUnkeyedContainer(forKey: .voicePhrases) {
            var out: [VoicePhrase] = []
            while !list.isAtEnd {
                if let w = try? list.decode(VoicePhrase.self) { out.append(w) }
                else if let raw = try? list.decode(JSONValue.self) { unreadableWatches["voicePhrases", default: []].append(raw) }
                else { break }
            }
            self.voicePhrases = out
        }
        var rawStickRegions: [String: [JSONValue]] = [:]
        if let byStick = try? c.nestedContainer(keyedBy: AnyKey.self, forKey: .stickRegions) {
            var out: [String: [TouchpadRegion]] = [:]
            for k in byStick.allKeys {
                guard var list = try? byStick.nestedUnkeyedContainer(forKey: k) else { continue }
                let got = zones(&list)
                out[k.stringValue] = got.read
                if !got.raw.isEmpty { rawStickRegions[k.stringValue] = got.raw }
            }
            self.stickRegions = out
        } else {
            self.stickRegions = [:]
        }
        self.unreadableStickRegions = rawStickRegions
        let rawZones = (Array(rawRegions.values) + Array(rawStickRegions.values)).reduce(0) { $0 + $1.count }
        if rawZones > 0 {
            NSLog("Preset \(name): \(rawZones) zone(s) this build cannot read, kept as written")
        }
        if version < 3 {
            for g in joysticks.indices {
                for r in joysticks[g].bindings.indices where joysticks[g].bindings[r].input.type == .stickRegion
                    && joysticks[g].bindings[r].zoneSharesStick == nil {
                    joysticks[g].bindings[r].zoneSharesStick = true
                }
            }
        }
        // try?: a family written by a newer build must not stop the preset loading.
        self.buttonFamily = (try? c.decodeIfPresent(FaceLetters.self, forKey: .buttonFamily)) ?? nil
        // Kept as written, so saving here does not drop it; a family picked
        // in this build replaces it (see encode).
        if buttonFamily == nil, let raw = try? c.decodeIfPresent(JSONValue.self, forKey: .buttonFamily) {
            extraFields[CodingKeys.buttonFamily.stringValue] = raw
        }
        self.familyBeforeModel = (try? c.decodeIfPresent(String.self, forKey: .familyBeforeModel)) ?? nil
        // try?: a kind written by a newer build must not stop the preset
        // loading. It is kept as written until one is picked here.
        self.virtualControllerKind = (try? c.decodeIfPresent(VirtualGamepadKind.self, forKey: .virtualControllerKind)) ?? nil
        if virtualControllerKind == nil, let raw = try? c.decodeIfPresent(JSONValue.self, forKey: .virtualControllerKind) {
            extraFields[CodingKeys.virtualControllerKind.stringValue] = raw
        }
        self.virtualControllerDeadzone = (try? c.decodeIfPresent(Int.self, forKey: .virtualControllerDeadzone))
            .flatMap { $0 }.map { max(0, min(40, $0)) }
        self.virtualControllerMotion = (try? c.decodeIfPresent(Bool.self, forKey: .virtualControllerMotion)).flatMap { $0 == true ? true : nil }

        // Keep any field this build has no key for.
        let known = Set(CodingKeys.allCases.map(\.stringValue))
        if let all = try? decoder.container(keyedBy: AnyCodingKey.self) {
            for key in all.allKeys where !known.contains(key.stringValue) {
                if let value = try? all.decode(JSONValue.self, forKey: key) {
                    extraFields[key.stringValue] = value
                }
            }
        }
        if version < 4 { dropStaleBlocks() }
        if version < 5 { keepVirtualPushRows() }
        // A hostile or damaged file cannot carry a value that traps later
        // (a negative controller slot, an infinite deadzone, a huge number).
        clampInPlace()
    }

    /// Region and swipe rows on a Virtual Controller stick or trigger from
    /// before format 5 (see currentFormatVersion) keep pushing it.
    private mutating func keepVirtualPushRows() {
        for g in joysticks.indices {
            for r in joysticks[g].bindings.indices where joysticks[g].bindings[r].holdsVirtualControl == nil
                && MappingEngine.virtualFollowChoiceApplies(joysticks[g].bindings[r]) {
                joysticks[g].bindings[r].holdsVirtualControl = true
            }
        }
    }

    /// Block on a row it never applied to before format 4 (see
    /// currentFormatVersion): anything but a pressed mouse button.
    private mutating func dropStaleBlocks() {
        for g in joysticks.indices {
            for r in joysticks[g].bindings.indices where joysticks[g].bindings[r].blockOriginal == true {
                let input = joysticks[g].bindings[r].input
                if input.type != .extMouse || (input.extMouseKind ?? .button) != .button {
                    joysticks[g].bindings[r].blockOriginal = nil
                }
            }
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(tag, forKey: .tag)
        var list = c.nestedUnkeyedContainer(forKey: .joysticks)
        for group in joysticks { try list.encode(group) }
        for raw in unreadableJoysticks { try list.encode(raw) }
        try c.encode(filename, forKey: .filename)
        try c.encode(isActive, forKey: .isActive)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encode(modifiedAt, forKey: .modifiedAt)
        try c.encodeIfPresent(groupID, forKey: .groupID)
        try c.encode(notes, forKey: .notes)
        try c.encodeIfPresent(lightBarColor, forKey: .lightBarColor)
        try c.encodeIfPresent(lightBarBrightness, forKey: .lightBarBrightness)
        try c.encodeIfPresent(lightBarRainbow, forKey: .lightBarRainbow)
        try c.encodeIfPresent(lightBarRainbowSpeed, forKey: .lightBarRainbowSpeed)
        try c.encodeIfPresent(triggerFeelLeft, forKey: .triggerFeelLeft)
        try c.encodeIfPresent(triggerFeelRight, forKey: .triggerFeelRight)
        try c.encodeIfPresent(seenUpdates, forKey: .seenUpdates)
        try c.encode(automation, forKey: .automation)
        try c.encodeIfPresent(driveConfig, forKey: .driveConfig)
        try c.encodeIfPresent(sortOrder, forKey: .sortOrder)
        // A list with zones kept raw is written by hand, the raw ones after
        // the readable; every other list as it always was.
        func writeRegions(_ regions: [TouchpadRegion], _ key: CodingKeys) throws {
            guard let raw = unreadableRegions[key.stringValue], !raw.isEmpty else {
                try c.encode(regions, forKey: key)
                return
            }
            var list = c.nestedUnkeyedContainer(forKey: key)
            for r in regions { try list.encode(r) }
            for r in raw { try list.encode(r) }
        }
        try writeRegions(touchpadRegions, .touchpadRegions)
        try writeRegions(cursorRegions, .cursorRegions)
        // Written only when there are some, so a preset from before 1.9
        // round-trips byte for byte.
        // With entries kept raw, the list is written by hand, the raw ones
        // after the readable, as the zones are.
        func writeWatches<W: Encodable>(_ watches: [W], _ key: CodingKeys) throws {
            let raw = unreadableWatches[key.stringValue] ?? []
            guard !raw.isEmpty else {
                if !watches.isEmpty { try c.encode(watches, forKey: key) }
                return
            }
            var list = c.nestedUnkeyedContainer(forKey: key)
            for w in watches { try list.encode(w) }
            for r in raw { try list.encode(r) }
        }
        try writeWatches(screenPixels, .screenPixels)
        try writeWatches(screenTexts, .screenTexts)
        try writeWatches(voicePhrases, .voicePhrases)
        if unreadableStickRegions.allSatisfy({ $0.value.isEmpty }) {
            try c.encode(stickRegions, forKey: .stickRegions)
        } else {
            var byStick = c.nestedContainer(keyedBy: AnyCodingKey.self, forKey: .stickRegions)
            for key in Set(stickRegions.keys).union(unreadableStickRegions.keys) {
                var list = byStick.nestedUnkeyedContainer(forKey: AnyCodingKey(key))
                for r in stickRegions[key] ?? [] { try list.encode(r) }
                for r in unreadableStickRegions[key] ?? [] { try list.encode(r) }
            }
        }
        try c.encodeIfPresent(activateHotKey, forKey: .activateHotKey)
        try c.encode(formatVersion, forKey: .formatVersion)
        try c.encodeIfPresent(buttonFamily, forKey: .buttonFamily)
        try c.encodeIfPresent(familyBeforeModel, forKey: .familyBeforeModel)
        try c.encodeIfPresent(virtualControllerKind, forKey: .virtualControllerKind)
        try c.encodeIfPresent(virtualControllerDeadzone, forKey: .virtualControllerDeadzone)
        try c.encodeIfPresent(virtualControllerMotion, forKey: .virtualControllerMotion)
        if !extraFields.isEmpty {
            var extra = encoder.container(keyedBy: AnyCodingKey.self)
            for (key, value) in extraFields
            where !(key == CodingKeys.buttonFamily.stringValue && buttonFamily != nil)
                && !(key == CodingKeys.virtualControllerKind.stringValue && virtualControllerKind != nil) {
                try extra.encode(value, forKey: AnyCodingKey(key))
            }
        }
    }

    // MARK: - Regions and the services

    /// Hand this preset's regions to the services, which is what makes
    /// them the ones the engine tests against and the editor shows.
    /// Which preset's regions the shared services are holding right now.
    /// The services are one working set shared by the running preset and
    /// the editor, so whoever loaded last owns them. Capturing without
    /// checking this wrote preset C's zones into preset A's file when a
    /// hotkey switched presets while A's editor was open.
    @MainActor
    static var regionWorkingSetOwner: UUID?

    @MainActor
    func applyRegionsToServices() {
        TouchpadService.shared.load(touchpadRegions)
        CursorRegionService.shared.load(cursorRegions)
        ScreenPixelService.shared.load(screenPixels)
        ScreenTextService.shared.load(screenTexts)
        VoicePhraseService.shared.load(voicePhrases)
        var byStick: [Int: [TouchpadRegion]] = [0: [], 1: []]
        for (key, list) in stickRegions { if let i = Int(key) { byStick[i] = list } }
        StickRegionService.shared.load(byStick)
        Self.regionWorkingSetOwner = id
    }

    /// Take whatever the services hold back into this preset; the editor
    /// calls it on Save after the region editors have been at work. Only
    /// when the working set is still this preset's: if another preset was
    /// loaded in the meantime, this preset keeps the regions it already
    /// has rather than adopting a stranger's.
    @MainActor
    mutating func captureRegionsFromServices() {
        guard Self.regionWorkingSetOwner == id else {
            ActivityLog.shared.warning("Presets", "Kept \(name)'s own regions on save: another preset's regions were loaded in the meantime")
            return
        }
        touchpadRegions = TouchpadService.shared.allRegions()
        cursorRegions = CursorRegionService.shared.allRegions()
        screenPixels = ScreenPixelService.shared.allWatches()
        screenTexts = ScreenTextService.shared.allWatches()
        voicePhrases = VoicePhraseService.shared.allPhrases()
        // Keys the service does not load (a newer build's, a hand-edited
        // file's) stay as they were, and empty lists are left out.
        let held = Set(StickRegionService.shared.regionsByStick.keys.map { "\($0)" })
        var keyed = stickRegions.filter { !held.contains($0.key) && !$0.value.isEmpty }
        for (i, list) in StickRegionService.shared.regionsByStick where !list.isEmpty { keyed["\(i)"] = list }
        stickRegions = keyed
    }

    /// Region ids the bindings refer to, by kind, for the migration that
    /// moves old app-wide regions into the presets that use them.
    var referencedRegionIDs: (touchpad: Set<UUID>, cursor: Set<UUID>, stick: Set<UUID>) {
        var t = Set<UUID>(), c = Set<UUID>(), st = Set<UUID>()
        for j in joysticks { for b in j.bindings {
            if let id = b.input.touchpadRegionID { t.insert(id) }
            if let id = b.input.cursorRegionID { c.insert(id) }
            if let id = b.input.stickRegionID { st.insert(id) }
        } }
        return (t, c, st)
    }

    /// Hands this preset the app-wide zones (kept before 1.5) its rows refer
    /// to and it does not carry yet: a backup from before 1.5 restored
    /// after the first-launch migration ran. True when any was added.
    mutating func adoptLegacyRegions(touchpad: [TouchpadRegion], cursor: [TouchpadRegion],
                                     stick: [Int: [TouchpadRegion]]) -> Bool {
        let refs = referencedRegionIDs
        var changed = false
        for r in touchpad where refs.touchpad.contains(r.id) && !touchpadRegions.contains(where: { $0.id == r.id }) {
            touchpadRegions.append(r); changed = true
        }
        for r in cursor where refs.cursor.contains(r.id) && !cursorRegions.contains(where: { $0.id == r.id }) {
            cursorRegions.append(r); changed = true
        }
        for (index, zones) in stick {
            for r in zones where refs.stick.contains(r.id) && !(stickRegions["\(index)"] ?? []).contains(where: { $0.id == r.id }) {
                stickRegions["\(index)", default: []].append(r); changed = true
            }
        }
        return changed
    }

    static func generateFilename() -> String {
        // Use a fresh UUID so two presets generated in the same second can't
        // collide on disk. Previously the format was "yyyyMMdd_HH-mm-ss.json",
        // which clobbered all-but-the-last-seeded preset during fresh-install
        // seeding (22 presets land within the same second).
        return UUID().uuidString + ".json"
    }

    /// Sort all bindings in all joystick groups alphabetically by
    /// input type then index. Every InputType must appear in the
    /// type-order table so new input categories (motion, touchpad,
    /// external key/mouse, cursor region, MIDI) don't all silently
    /// collapse to `0` and intermix with buttons in the editor list.
    /// Whether activating this preset produces any output: it has at least
    /// one binding, one-stick driving is enabled, or it changes how the
    /// mouse wheel or trackpad scrolls. Menu-bar activation and the engine
    /// both gate on this, so a pure drive or scroll preset stays reachable.
    var isRunnable: Bool { hasMappings || shapesScrolling || shapesPointer }

    /// At least one row, or one-stick driving.
    var hasMappings: Bool {
        joysticks.contains { !$0.bindings.isEmpty } || driveConfig?.enabled == true
    }

    /// Scroll direction, Smooth scrolling or Scroll speed reaches the mouse
    /// wheel or trackpad, as MappingEngine.applyScrollStyle hands them on.
    /// Only in these apps alone does nothing, so it does not count.
    var shapesScrolling: Bool {
        let a = automation
        let reverse = (a.scrollReverseVertical == true || a.scrollReverseHorizontal == true)
            && (a.scrollReverseSkipsMouse != true || a.scrollReverseTrackpad == true)
        let smooth = a.smoothScrolling == true && a.smoothScrollSkipsMouse != true
        let speed = a.scrollMultiplier != 1
            && (a.scrollSpeedIncludesMouse == true || a.scrollSpeedIncludesTrackpad == true)
        return reverse || smooth || speed
    }

    /// The preset changes the speed of the Mac's own mouse and trackpad.
    var shapesPointer: Bool {
        let a = automation
        return (a.pointerSpeedIncludesMouse == true && a.sensitivityMultiplier != 1)
            || a.pointerReverseHorizontal == true || a.pointerReverseVertical == true
            || (a.pointerSteadying ?? 0) > 0
    }

    mutating func sortBindings() {
        for i in joysticks.indices {
            // Within each section, sections kept in their order.
            var sectionRank: [String: Int] = [:]
            for row in joysticks[i].bindings where sectionRank[row.section ?? ""] == nil {
                sectionRank[row.section ?? ""] = sectionRank.count
            }
            joysticks[i].bindings.sort { a, b in
                let sa = sectionRank[a.section ?? ""] ?? 0, sb = sectionRank[b.section ?? ""] ?? 0
                if sa != sb { return sa < sb }
                let aType = Self.sortOrder(for: a.input.type)
                let bType = Self.sortOrder(for: b.input.type)
                if aType != bType { return aType < bType }
                if a.input.index != b.input.index { return a.input.index < b.input.index }
                return Self.directionRank(a.input) < Self.directionRank(b.input)
            }
        }
    }

    /// The order of rows on one input that differ only by direction: an
    /// axis minus before plus, the D-pad up, down, left, right, touch by
    /// finger then axis. Without it they kept whatever order they came in,
    /// which for the built-ins was a dictionary's, different on every launch.
    static func directionRank(_ e: InputEvent) -> Int {
        let dir = e.axisDirection == .negative ? 0 : (e.axisDirection == .positive ? 1 : 2)
        switch e.type {
        case .hat:
            switch e.hatDirection {
            case .up?: return 0
            case .down?: return 1
            case .left?: return 2
            case .right?: return 3
            case nil: return 4
            }
        case .touchpad:
            // Clamped: a hostile file's huge finger number must not overflow.
            return min(max(e.touchpadFinger ?? e.index, 0), 9) * 6 + (e.touchpadAxis == .y ? 3 : 0) + dir
        default:
            return dir
        }
    }

    /// Authoritative type-sort order. Every InputType case is listed
    /// so the comparator never falls through to a default of 0.
    private static func sortOrder(for type: InputType) -> Int {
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
}

extension Preset {
    /// The same preset under a fresh id and file name, every field kept.
    /// `id` is immutable, so the id is swapped through a Codable round trip.
    func withNewIdentity() -> Preset {
        var copy = self
        copy.filename = Preset.generateFilename()
        copy.isActive = false
        if let data = try? JSONEncoder().encode(copy),
           var dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            dict["id"] = UUID().uuidString
            if let patched = try? JSONSerialization.data(withJSONObject: dict),
               let fresh = try? JSONDecoder().decode(Preset.self, from: patched) {
                return fresh
            }
        }
        return Preset(name: copy.name, tag: copy.tag, joysticks: copy.joysticks,
                      filename: copy.filename, isActive: false, groupID: copy.groupID)
    }
}

// MARK: - Import safety

extension OutputAction {
    /// Opens an app, a URL, or a Shortcut, or types text: things a shared
    /// preset should not do on a first press without the user having seen
    /// them. Spotlight and Launchpad count too, since a macro of Spotlight
    /// and a few keys opens any app.
    var opensSomething: Bool {
        if type == .typeText { return true }
        // The Spotlight and Launchpad keys open what their System Functions
        // open, so they count the same.
        if type == .key, let code = keyCode, code == KeyCodeMap.spotlightKeyCode || code == 303 { return true }
        // A light bar color (and everything else outside System Functions)
        // opens nothing.
        guard type == .systemAction, let kind = systemActionKind else { return false }
        return kind == .runShortcut || kind == .openApp || kind == .openURL
            || kind == .spotlight || kind == .launchpad
    }

    /// Worth listing when a preset is imported: anything that opens
    /// something, and Type Text.
    var isAutomationAction: Bool { opensSomething || type == .typeText }

    /// Lock Screen and switching presets: listed on import, not removed.
    var isNotableOnImport: Bool {
        (type == .systemAction && systemActionKind == .lockScreen) || type == .appAction
    }

    /// One line for the import review, every character of it: a newline
    /// shows as a return mark, and a website shows its host first, since
    /// "https://good.example...@evil.invalid" names its real host last.
    var importReviewLine: String {
        let detail = (text ?? "").replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\n", with: " \u{21B5} ")
            .trimmingCharacters(in: .whitespaces)
        switch type {
        case .typeText:
            return detail.isEmpty ? String(localized: "Types text") : String(localized: "Types text: \(detail)")
        case .systemAction where systemActionKind == .openURL:
            // Said for what the link really does: a file:// or shortcuts://
            // link read as "Opens website", and was left in.
            let url = URL(string: (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
            guard let url, let scheme = url.scheme?.lowercased(), !scheme.isEmpty else {
                return String(localized: "A link with no scheme, which opens nothing: \(detail)")
            }
            if !SystemActionService.opensLink(url) {
                return String(localized: "Not opened, \(scheme): links are blocked: \(detail)")
            }
            if scheme == "http" || scheme == "https" {
                let host = url.host ?? String(localized: "no host")
                return String(localized: "Opens website on \(host): \(detail)")
            }
            return String(localized: "Opens a \(scheme): link: \(detail)")
        default:
            let what = type == .systemAction ? (systemActionKind?.displayName ?? String(localized: "Action")) : displayName
            return detail.isEmpty ? what : "\(what): \(detail)"
        }
    }
}

/// Command and Space, the Spotlight chord, in a row's outputs or a macro:
/// Spotlight and a few typed keys open any app, so it counts as an opener.
enum SpotlightChord {
    static let command: Set<Int> = [227, 231]
    static let space = 44
    /// `spotlightKey: false` counts only a real Command Space chord.
    static func inOutputs(_ outputs: [OutputAction], spotlightKey: Bool = true) -> Bool {
        let keys = Set(outputs.filter { $0.type == .key }.compactMap(\.keyCode))
        return (keys.contains(space) && !keys.isDisjoint(with: command)) || (spotlightKey && keys.contains(KeyCodeMap.spotlightKeyCode))
    }
    static func inMacro(_ steps: [MacroStep], spotlightKey: Bool = true) -> Bool {
        let steps = steps.filter(\.presses)
        // The Spotlight key alone opens it too.
        if spotlightKey, steps.contains(where: { $0.action.type == .key && $0.action.keyCode == KeyCodeMap.spotlightKeyCode }) { return true }
        let commandStep = steps.contains { $0.action.type == .key && command.contains($0.action.keyCode ?? -1) }
        return steps.contains { step in
            step.action.type == .key && step.action.keyCode == space
                && (commandStep || !Set(step.modifiers ?? []).isDisjoint(with: command))
        }
    }
}

extension Preset {
    /// Every output in the preset: row outputs, hold and double-tap
    /// outputs, and the actions of macro steps that press.
    var allOutputs: [OutputAction] {
        var out: [OutputAction] = []
        for group in joysticks {
            for row in group.bindings {
                out += row.outputs
                out += row.holdOutputs ?? []
                out += row.doubleTapOutputs ?? []
                out += row.tripleTapOutputs ?? []
                for step in row.macroSteps ?? [] where step.presses { out.append(step.action) }
            }
        }
        return out
    }

    /// Whether running this preset needs the Accessibility permission: any
    /// output that posts a key, click, pointer move, scroll, or typed text
    /// (row, hold, double-tap, and macro outputs alike, and the system
    /// actions that work by posting a key), any Mac keyboard or mouse
    /// input, which is read through the same permission, drive mode, a
    /// scroll style, and a Virtual Controller output: macOS makes the
    /// virtual controller only for an app on in Accessibility.
    var needsAccessibility: Bool { needsAccessibilityForEvents || sendsToVirtualController }

    /// Whether any output moves a Virtual Controller control.
    var sendsToVirtualController: Bool {
        joysticks.contains { $0.bindings.contains(where: MappingEngine.pressesVirtualController) }
    }

    /// The preset sends to the Virtual Controller and posts no key, click,
    /// scroll or text: its warnings name the controller, which is what a
    /// player misses, even when it also reads the Mac keyboard and mouse
    /// through the same permission (the built-in Virtual Controller preset).
    var needsAccessibilityOnlyForVirtualController: Bool { sendsToVirtualController && !needsAccessibilityToPost }

    private var needsAccessibilityForEvents: Bool {
        needsAccessibilityToPost || joysticks.contains { group in
            group.bindings.contains { row in
                ([row.input] + row.modifiers).contains { $0.type == .extKey || $0.type == .extMouse || $0.type == .keySequence }
            }
        }
    }

    /// Posts a key, click, pointer move, scroll or text, or shapes the real
    /// wheel and pointer through an event tap.
    private var needsAccessibilityToPost: Bool {
        // Mute writes the audio device directly, as the volume steps do.
        let quiet: Set<SystemActionKind> = [.openApp, .openURL, .runShortcut, .volumeUp, .volumeDown, .muteToggle,
                                            .microphoneToggle, .microphoneOnWhileHeld, .microphoneMutedWhileHeld,
                                            .missionControl, .launchpad]
        // Macro steps by what they do: a Move pointer step moves it, a Wait
        // or Wait for screen step does nothing whatever action it kept, and
        // a pressing step posts its actions.
        var movesPointer = false
        var outputs: [OutputAction] = []
        for group in joysticks {
            for row in group.bindings {
                outputs += row.outputs + (row.holdOutputs ?? []) + (row.doubleTapOutputs ?? []) + (row.tripleTapOutputs ?? [])
                for step in row.macroSteps ?? [] {
                    switch step.eventKind ?? .tap {
                    case .moveTo: movesPointer = true
                    case .wait, .waitFor: break
                    case .tap, .down, .up: outputs += step.pressedActions
                    }
                }
            }
        }
        let postsEvents = movesPointer || outputs.contains { output in
            switch output.type {
            case .key, .mouseButton, .mouseMotion, .mouseWheel, .mouseWheelStep, .mouseStep, .typeText:
                return true
            case .systemAction:
                return !(output.systemActionKind.map(quiet.contains) ?? true)
            case .lightBar:
                // Writes to the controller, posts no event.
                return false
            default:
                return false
            }
        }
        // Shaping the real wheel and trackpad runs through an event tap.
        return postsEvents || driveConfig?.enabled == true || shapesScrolling || shapesPointer
    }

    /// Outputs an import review should show the user.
    var automationOutputs: [OutputAction] { allOutputs.filter(\.isAutomationAction) }

    /// Longest Type Text an import keeps.
    static let importTextLimit = 10_000

    /// Whether any row sends the Spotlight chord (row outputs or a macro).
    var hasSpotlightChord: Bool { opensSpotlight(spotlightKey: true) }
    /// Only Command Space, for the review line that names those keys; the
    /// Spotlight key itself is listed with the other opening outputs.
    var hasCommandSpaceChord: Bool { opensSpotlight(spotlightKey: false) }

    private func opensSpotlight(spotlightKey k: Bool) -> Bool {
        joysticks.contains { g in
            g.bindings.contains { r in
                SpotlightChord.inOutputs(r.outputs, spotlightKey: k) || SpotlightChord.inOutputs(r.holdOutputs ?? [], spotlightKey: k)
                    || SpotlightChord.inOutputs(r.doubleTapOutputs ?? [], spotlightKey: k) || SpotlightChord.inOutputs(r.tripleTapOutputs ?? [], spotlightKey: k)
                    || SpotlightChord.inMacro(r.macroSteps ?? [], spotlightKey: k)
            }
        }
    }

    /// Every macro, for the import review: its input and each step.
    var importMacroLines: [String] {
        joysticks.flatMap { g in
            g.bindings.compactMap { r -> String? in
                guard let steps = r.macroSteps, !steps.isEmpty else { return nil }
                let list = steps.map { step -> String in
                    // A Wait, Move pointer or Wait for screen step by what it
                    // does, not by the action it kept from before.
                    if !(step.eventKind ?? .tap).presses { return MacroRecorderView.describe(step) }
                    if step.action.type == .typeText || step.action.type == .systemAction {
                        let mods = (step.modifiers ?? []).map { KeyCodeMap.name(for: $0) }
                        return (mods + [step.action.importReviewLine]).joined(separator: " ")
                    }
                    // Named as the engine sends the chord: Command Z is Undo
                    // on every layout.
                    return OutputAction.names(step.pressedActions).joined(separator: " ")
                }
                let inputName = r.input.displayName
                let heading = steps.count == 1 ? String(localized: "Macro on \(inputName), 1 step: ")
                    : String(localized: "Macro on \(inputName), \(steps.count) steps: ")
                return heading + list.joined(separator: ", ")
            }
        }
    }

    /// What the preset does to the pointer and drive mode, for the review.
    var importPointerLine: String? {
        var parts: [String] = []
        if automation.hideCursorWhileActive { parts.append(String(localized: "hides the pointer")) }
        if automation.confineCursor { parts.append(String(localized: "keeps the pointer away from the screen edges")) }
        if automation.autoRecenterCursor {
            parts.append(String(localized: "moves the pointer to the middle of the screen every \(Int(automation.autoRecenterIntervalMs)) ms"))
        }
        if automation.sensitivityMultiplier != 1 { parts.append(String(format: String(localized: "sets pointer speed to %.2fx"), locale: .current, automation.sensitivityMultiplier)) }
        if automation.scrollMultiplier != 1 { parts.append(String(format: String(localized: "sets scroll speed to %.2fx"), locale: .current, automation.scrollMultiplier)) }
        if automation.scrollReverseVertical == true || automation.scrollReverseHorizontal == true { parts.append(String(localized: "reverses its scrolling")) }
        if automation.smoothScrolling == true { parts.append(String(localized: "smooths its scrolling")) }
        if driveConfig?.enabled == true { parts.append(String(localized: "turns on drive mode, which holds keys from a stick")) }
        guard !parts.isEmpty else { return nil }
        let list = LocalizedList.and(parts)
        return String(localized: "While running it \(list).")
    }

    /// A preset from a file, made safe to add to the library: never marked
    /// running, no auto-launch app or URL, no automatic switching when an
    /// app comes to the front, no place in the sidebar order yet, and,
    /// when asked, without outputs that open apps, URLs, or Shortcuts.
    /// The preset's own hotkey is checked against the library by the store.
    /// For a file that leaves this Mac (Share, Export): a screen region's
    /// pinned display carries the monitor's serial and name, which match no
    /// other Mac's screens, so the region applies to every display instead.
    func withoutDisplayPins() -> Preset {
        var p = self
        p.cursorRegions = p.cursorRegions.map { var r = $0; r.display = nil; return r }
        p.screenPixels = p.screenPixels.map { var w = $0; w.display = nil; return w }
        p.screenTexts = p.screenTexts.map { var w = $0; w.display = nil; return w }
        return p
    }

    func sanitizedForImport(removingOpeners: Bool, removingPointerSettings: Bool = false) -> Preset {
        var p = self
        // Typed text has no use past a few pages, and posting a huge one
        // held the main thread.
        for g in p.joysticks.indices {
            for r in p.joysticks[g].bindings.indices {
                // The parameter of Open App, Open URL and Run Shortcut rides
                // in the same field and has no use past the limit either.
                func capped(_ o: OutputAction) -> OutputAction {
                    guard o.type == .typeText || o.type == .systemAction,
                          let t = o.text, t.count > Self.importTextLimit else { return o }
                    var c = o
                    c.text = String(t.prefix(Self.importTextLimit))
                    return c
                }
                var row = p.joysticks[g].bindings[r]
                row.outputs = row.outputs.map(capped)
                row.holdOutputs = row.holdOutputs?.map(capped)
                row.doubleTapOutputs = row.doubleTapOutputs?.map(capped)
                row.tripleTapOutputs = row.tripleTapOutputs?.map(capped)
                row.macroSteps = row.macroSteps?.map { var s = $0.clamped(); s.action = capped(s.action); return s }
                p.joysticks[g].bindings[r] = row
            }
        }
        // Names, tags, sections and notes likewise.
        p.capTextLengths()
        if removingPointerSettings {
            // Hide, confine and recenter the pointer, its speed, and drive
            // mode act on the whole Mac as soon as the preset starts.
            p.automation.confineCursor = false
            p.automation.autoRecenterCursor = false
            p.automation.hideCursorWhileActive = false
            p.automation.sensitivityMultiplier = 1
            p.automation.scrollMultiplier = 1
            p.automation.scrollReverseVertical = nil
            p.automation.scrollReverseHorizontal = nil
            p.automation.smoothScrolling = nil
            p.automation.scrollReverseTrackpad = nil
            p.automation.scrollReverseSkipsMouse = nil
            p.automation.smoothScrollSkipsMouse = nil
            p.automation.scrollSpeedIncludesMouse = nil
            p.automation.scrollSpeedIncludesTrackpad = nil
            p.automation.pointerSpeedIncludesMouse = nil
            p.automation.pointerReverseHorizontal = nil
            p.automation.pointerReverseVertical = nil
            p.automation.pointerSteadying = nil
            p.automation.smoothScrollMs = nil
            p.driveConfig?.enabled = false
        }
        p.isActive = false
        p.sortOrder = nil
        // The light bar's rainbow is the preset's look, like its color, and
        // comes along; its speed is held to the slider's range.
        p.lightBarRainbowSpeed = Self.clampedRainbowSpeed(p.lightBarRainbowSpeed)
        p.automation.launchAppPath = ""
        p.automation.launchURL = ""
        p.automation.autoActivateBundleIDs = nil
        p.automation.onlyInListedApps = nil
        p.automation.autoActivateControllers = nil
        // Nor the sharer's own system-wide shortcut: registered here unseen,
        // it took that chord from every app (a Command V one stopped paste).
        p.activateHotKey = nil
        // Nor the device options for while it runs, which the review never
        // names: a file could set controllers to disconnect after a minute
        // unused, to be asked to connect at start, or to leave the light bar
        // alone. They follow this Mac's Settings instead.
        p.automation.leaveLightBar = nil
        p.automation.idleDisconnectMinutes = nil
        p.automation.reconnectOnStart = nil
        // Device fingerprints only mean something on the Mac that made them.
        for g in p.joysticks.indices { p.joysticks[g].deviceFingerprint = nil }
        // Rows, groups and fields this build cannot read are not carried
        // in: they could hold an app or website opener that the review
        // below cannot show or remove, and a later build would run it.
        for g in p.joysticks.indices {
            p.joysticks[g].unreadableRows = []
            p.joysticks[g].extraFields = [:]
            p.joysticks[g].rowExtraFields = [:]
        }
        p.unreadableJoysticks = []
        p.unreadableRegions = [:]
        p.unreadableStickRegions = [:]
        p.unreadableWatches = [:]
        p.extraFields = [:]
        p.automation.extraFields = [:]
        p.driveConfig?.extraFields = [:]
        p.touchpadRegions = p.touchpadRegions.map { var r = $0; r.extraFields = [:]; return r }
        p.cursorRegions = p.cursorRegions.map { var r = $0; r.extraFields = [:]; return r }
        p.stickRegions = p.stickRegions.mapValues { $0.map { var r = $0; r.extraFields = [:]; return r } }
        // A watch keeps the name of a mode this build cannot read (one
        // word, so it stays a watch that does not fire here and not one of
        // another kind); the fields beside it are not carried in.
        p.screenPixels = p.screenPixels.map { var w = $0; w.extraFields = [:]; return w }
        p.screenTexts = p.screenTexts.map { var w = $0; w.extraFields = [:]; return w }
        p.voicePhrases = p.voicePhrases.map { var w = $0; w.extraFields = [:]; return w }
        if removingOpeners {
            for g in p.joysticks.indices {
                for r in p.joysticks[g].bindings.indices {
                    var row = p.joysticks[g].bindings[r]
                    // The Spotlight chord goes with them: its Space key.
                    func noSpotlight(_ list: [OutputAction]) -> [OutputAction] {
                        SpotlightChord.inOutputs(list) ? list.filter { !($0.type == .key && $0.keyCode == SpotlightChord.space) } : list
                    }
                    row.outputs = noSpotlight(row.outputs.filter { !$0.opensSomething })
                    row.holdOutputs = row.holdOutputs.map { noSpotlight($0.filter { !$0.opensSomething }) }
                    row.doubleTapOutputs = row.doubleTapOutputs.map { noSpotlight($0.filter { !$0.opensSomething }) }
                    row.tripleTapOutputs = row.tripleTapOutputs.map { noSpotlight($0.filter { !$0.opensSomething }) }
                    // A macro that opens Spotlight and types goes whole,
                    // checked before its Spotlight key step is taken out.
                    if let steps = row.macroSteps, SpotlightChord.inMacro(steps) { row.macroSteps = nil }
                    row.macroSteps?.removeAll(where: { $0.presses && $0.action.opensSomething })
                    // No steps left is no macro: an empty list pressed the
                    // row's output and never let it go.
                    if row.macroSteps?.isEmpty == true { row.macroSteps = nil }
                    p.joysticks[g].bindings[r] = row
                }
            }
        }
        return p
    }
}

// MARK: - Legacy Format Support (Joystick Mapper JSON)

extension Preset {
    /// Parse from legacy Joystick Mapper JSON format
    static func fromLegacyJSON(_ data: Data, filename: String = "") -> Preset? {
        // Only the legacy shape: a "joysticks" list whose entries carry
        // "binds". Any other JSON object (a backup, a preset from a newer
        // build, an unrelated file) used to become an empty preset that
        // looked ready to import.
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = json["joysticks"] as? [[String: Any]],
              list.contains(where: { $0["binds"] is [String: [String]] }) else {
            return nil
        }

        let name = json["name"] as? String ?? String(localized: "Imported Preset").withoutRTLMark
        let tag = json["tag"] as? String ?? "No tag"

        var joystickMappings: [JoystickMapping] = []

        if let joysticks = json["joysticks"] as? [[String: Any]] {
            for joystick in joysticks {
                let joyTag = joystick["tag"] as? String ?? ""
                var bindings: [BindingModel] = []

                if let binds = joystick["binds"] as? [String: [String]] {
                    for (inputStr, outputStrs) in binds {
                        guard let input = InputEvent.parse(inputStr) else { continue }
                        let outputs = outputStrs.compactMap { OutputAction.parse($0) }
                        bindings.append(BindingModel(input: input, outputs: outputs))
                    }
                }

                // Sort bindings by type then index. Uses the same
                // authoritative order as sortBindings() so legacy
                // import doesn't end up with a different layout than
                // the editor would have produced.
                bindings.sort { a, b in
                    let aOrder = Self.sortOrder(for: a.input.type)
                    let bOrder = Self.sortOrder(for: b.input.type)
                    if aOrder != bOrder { return aOrder < bOrder }
                    if a.input.index != b.input.index { return a.input.index < b.input.index }
                    let ra = Self.directionRank(a.input), rb = Self.directionRank(b.input)
                    if ra != rb { return ra < rb }
                    return a.input.serialized < b.input.serialized
                }

                joystickMappings.append(JoystickMapping(tag: joyTag, bindings: bindings))
            }
        }

        // Nothing this build could read is not a preset.
        guard joystickMappings.contains(where: { !$0.bindings.isEmpty }) else { return nil }
        return Preset(name: name, tag: tag, joysticks: joystickMappings, filename: filename)
    }
}

// MARK: - Controller Type Conversion

/// Known controller types for preset conversion
enum ControllerType: String, CaseIterable, Identifiable {
    case xbox360 = "Xbox 360"
    case xboxOne = "Xbox One"
    case xboxSeries = "Xbox Series"
    case ps3 = "PS3"
    case ps4 = "PS4"
    case ps5 = "PS5"
    case switchPro = "Switch Pro"
    case generic = "Generic"

    var id: String { rawValue }

    /// The name shown for the type; the brand names read the same everywhere.
    var displayName: String { self == .generic ? String(localized: "Generic") : rawValue }

    /// The family a preset converted to this type names its buttons in.
    var buttonFamily: FaceLetters? {
        switch self {
        case .xbox360, .xboxOne, .xboxSeries: return .xbox
        case .ps3, .ps4, .ps5: return .playstation
        case .switchPro: return .nintendo
        case .generic: return nil
        }
    }

    /// Standard button/axis mapping for this controller type.
    /// Uses GCController extended gamepad indices.
    var standardMapping: [String: String] {
        let keys = ["a", "b", "x", "y", "lb", "rb", "lt", "rt",
                     "lclick", "rclick", "back", "start", "home",
                     "dpad_up", "dpad_down", "dpad_left", "dpad_right",
                     "ls_up", "ls_down", "ls_left", "ls_right",
                     "rs_up", "rs_down", "rs_left", "rs_right"]

        let values: [String]
        switch self {
        case .xbox360:
            values = ["btn 0", "btn 1", "btn 2", "btn 3",
                      "btn 4", "btn 5", "axi 4 +", "axi 5 +",
                      "btn 11", "btn 12", "btn 8", "btn 9", "btn 10",
                      "hat 0 U", "hat 0 D", "hat 0 L", "hat 0 R",
                      "axi 1 -", "axi 1 +", "axi 0 -", "axi 0 +",
                      "axi 3 -", "axi 3 +", "axi 2 -", "axi 2 +"]
        case .xboxOne, .xboxSeries:
            values = ["btn 0", "btn 1", "btn 2", "btn 3",
                      "btn 4", "btn 5", "axi 4 +", "axi 5 +",
                      "btn 11", "btn 12", "btn 8", "btn 9", "btn 10",
                      "hat 0 U", "hat 0 D", "hat 0 L", "hat 0 R",
                      "axi 1 -", "axi 1 +", "axi 0 -", "axi 0 +",
                      "axi 3 -", "axi 3 +", "axi 2 -", "axi 2 +"]
        case .ps3:
            values = ["btn 0", "btn 1", "btn 2", "btn 3",
                      "btn 4", "btn 5", "axi 4 +", "axi 5 +",
                      "btn 11", "btn 12", "btn 8", "btn 9", "btn 10",
                      "hat 0 U", "hat 0 D", "hat 0 L", "hat 0 R",
                      "axi 1 -", "axi 1 +", "axi 0 -", "axi 0 +",
                      "axi 3 -", "axi 3 +", "axi 2 -", "axi 2 +"]
        case .ps4, .ps5:
            // PS layout: Cross=btn0, Circle=btn1, Square=btn2, Triangle=btn3
            values = ["btn 0", "btn 1", "btn 2", "btn 3",
                      "btn 4", "btn 5", "axi 4 +", "axi 5 +",
                      "btn 11", "btn 12", "btn 8", "btn 9", "btn 10",
                      "hat 0 U", "hat 0 D", "hat 0 L", "hat 0 R",
                      "axi 1 -", "axi 1 +", "axi 0 -", "axi 0 +",
                      "axi 3 -", "axi 3 +", "axi 2 -", "axi 2 +"]
        case .switchPro:
            // Switch: B=btn0(confirm), A=btn1(cancel), Y=btn2, X=btn3
            values = ["btn 1", "btn 0", "btn 3", "btn 2",
                      "btn 4", "btn 5", "axi 4 +", "axi 5 +",
                      "btn 11", "btn 12", "btn 8", "btn 9", "btn 10",
                      "hat 0 U", "hat 0 D", "hat 0 L", "hat 0 R",
                      "axi 1 -", "axi 1 +", "axi 0 -", "axi 0 +",
                      "axi 3 -", "axi 3 +", "axi 2 -", "axi 2 +"]
        case .generic:
            values = ["btn 0", "btn 1", "btn 2", "btn 3",
                      "btn 4", "btn 5", "axi 4 +", "axi 5 +",
                      "btn 11", "btn 12", "btn 8", "btn 9", "btn 10",
                      "hat 0 U", "hat 0 D", "hat 0 L", "hat 0 R",
                      "axi 1 -", "axi 1 +", "axi 0 -", "axi 0 +",
                      "axi 3 -", "axi 3 +", "axi 2 -", "axi 2 +"]
        }

        var mapping: [String: String] = [:]
        for (key, value) in zip(keys, values) {
            mapping[key] = value
        }
        return mapping
    }

    /// Types a preset made for this one can be converted to with a real
    /// change. Every layout but Switch Pro shares one button map, so
    /// Xbox to PS5, say, changed nothing and only rewrote the tag.
    var conversionTargets: [ControllerType] { Self.targets[self] ?? [] }

    /// Worked out once: every sidebar row's Convert To menu asked for it on
    /// each redraw, building and comparing all the mapping tables each time.
    private static let targets: [ControllerType: [ControllerType]] = Dictionary(uniqueKeysWithValues:
        allCases.map { type in (type, allCases.filter { $0 != type && $0.standardMapping != type.standardMapping }) })

    /// Convert a preset from this controller type to another
    static func convert(preset: Preset, from source: ControllerType, to destination: ControllerType) -> Preset {
        let sourceMap = source.standardMapping
        let destMap = destination.standardMapping

        // Build reverse map: source input string -> standard key
        var reverseSource: [String: String] = [:]
        for (key, value) in sourceMap {
            reverseSource[value] = key
        }

        // The user's own name and tag stay as they are.
        var converted = preset

        for i in converted.joysticks.indices {
            var newBindings: [BindingModel] = []
            for binding in converted.joysticks[i].bindings {
                let inputStr = binding.input.serialized
                if let standardKey = reverseSource[inputStr],
                   let destInputStr = destMap[standardKey],
                   let newInput = InputEvent.parse(destInputStr) {
                    // Copy the whole row and swap only the input. The bare
                    // BindingModel(input:outputs:) initializer discards
                    // deadzone, toggle, turbo, macros, hold / double-tap,
                    // haptics, speech and the chord's modifier, so converting
                    // a preset between controller types silently gutted it.
                    var moved = binding.duplicated()
                    moved.input = newInput
                    // The chord's held controls move the same way, or a chord
                    // on a face button kept the old position (Switch B for
                    // the Xbox A it meant).
                    moved.setModifiers(binding.modifiers.map { modifier in
                        reverseSource[modifier.serialized]
                            .flatMap { destMap[$0] }
                            .flatMap(InputEvent.parse) ?? modifier
                    })
                    // Fields a newer build wrote on the row follow its new id.
                    if let extra = converted.joysticks[i].rowExtraFields.removeValue(forKey: binding.id) {
                        converted.joysticks[i].rowExtraFields[moved.id] = extra
                    }
                    newBindings.append(moved)
                } else if binding.input.type == .buttonSequence, let steps = binding.input.sequenceSteps {
                    // A button sequence's steps are button numbers: each
                    // moves as a button row would, or Xbox Down, Down, A
                    // ended in Switch B.
                    var moved = binding
                    moved.input.sequenceSteps = steps.map { n in
                        let button = InputEvent(type: .button, index: n).serialized
                        return reverseSource[button].flatMap { destMap[$0] }.flatMap(InputEvent.parse)
                            .flatMap { $0.type == .button ? $0.index : nil } ?? n
                    }
                    moved.setModifiers(binding.modifiers.map { modifier in
                        reverseSource[modifier.serialized]
                            .flatMap { destMap[$0] }
                            .flatMap(InputEvent.parse) ?? modifier
                    })
                    newBindings.append(moved)
                } else {
                    // Its own input stays, but a chord on a face button moves:
                    // a gyro row held on Xbox A kept btn 0, Switch B.
                    var moved = binding
                    moved.setModifiers(binding.modifiers.map { modifier in
                        reverseSource[modifier.serialized]
                            .flatMap { destMap[$0] }
                            .flatMap(InputEvent.parse) ?? modifier
                    })
                    newBindings.append(moved)
                }
            }
            converted.joysticks[i].bindings = newBindings
        }
        // Named and drawn as the new pad: the editor's convert kept the old
        // family, so a moved Switch A read as Xbox B. The sidebar did this.
        if converted.buttonFamily != nil { converted.buttonFamily = destination.buttonFamily }

        return converted
    }
}


// MARK: - Preset Group

/// A user-named group of presets shown as a collapsible section in the
/// sidebar. Groups live in their own JSON file alongside the presets
/// directory so multiple presets can share a group without each preset
/// owning the metadata redundantly.
struct PresetGroup: Identifiable, Codable, Hashable {
    let id: UUID
    var name: String
    var sortOrder: Int
    var isExpanded: Bool
    /// User-pickable tint for the folder row in the sidebar. Stored as a
    /// stable name (matches `PresetGroup.colorOptions`) so it survives
    /// app updates and SwiftUI palette changes. nil means no tint, which
    /// renders as the neutral default.
    var color: String?
    /// Optional parent folder, enabling folders-inside-folders. nil means the
    /// folder is top-level. `sortOrder` orders siblings within the same
    /// parent. Optional + lenient Codable so older saves (no `parentID`)
    /// load as flat top-level folders, exactly as before.
    var parentID: UUID?
    /// True for the folders the app ships with. They sit under a Built-in
    /// Presets heading in the sidebar; the user's own folders sit under My
    /// Presets. Purely where the folder is listed: its presets are ordinary
    /// files, edits stick, moving a preset out sticks, and updates never
    /// touch them.
    var isBuiltIn: Bool = false

    init(id: UUID = UUID(), name: String, sortOrder: Int = 0,
         isExpanded: Bool = true, color: String? = nil, parentID: UUID? = nil,
         isBuiltIn: Bool = false) {
        self.id = id
        self.name = name
        self.sortOrder = sortOrder
        self.isExpanded = isExpanded
        self.color = color
        self.parentID = parentID
        self.isBuiltIn = isBuiltIn
    }

    /// Lenient Codable so older saves (which don't have a `color` or
    /// `parentID` key) still load. New saves write them when set.
    enum CodingKeys: String, CodingKey {
        case id, name, sortOrder, isExpanded, color, parentID, isBuiltIn
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(UUID.self, forKey: .id)
        self.name = try c.decode(String.self, forKey: .name)
        // Held to a range: the store adds and subtracts one to order
        // siblings, and Int.max from a hand-edited file trapped every save.
        self.sortOrder = ((try? c.decode(Int.self, forKey: .sortOrder)) ?? 0).clamped(Preset.sortOrderRange)
        self.isExpanded = (try? c.decode(Bool.self, forKey: .isExpanded)) ?? true
        self.color = try? c.decode(String.self, forKey: .color)
        self.parentID = try? c.decode(UUID.self, forKey: .parentID)
        self.isBuiltIn = (try? c.decode(Bool.self, forKey: .isBuiltIn)) ?? false
    }

    /// Palette of named colors the user can pick from. Each entry maps
    /// to a SwiftUI Color via `PresetGroup.color(named:)`. Kept in the
    /// model so the picker UI doesn't need its own hard-coded list.
    static let colorOptions: [String] = [
        "blue", "purple", "pink", "red", "orange",
        "yellow", "green", "teal", "indigo", "brown"
    ]
}

// MARK: - Safe ranges

private extension Comparable {
    func clamped(_ range: ClosedRange<Self>) -> Self { min(max(self, range.lowerBound), range.upperBound) }
}

private func finite(_ v: Double, _ range: ClosedRange<Double>, _ fallback: Double) -> Double {
    v.isFinite ? v.clamped(range) : fallback
}

extension OutputAction {
    /// Every number in range, so a damaged value cannot trap when used.
    func clampedValues() -> OutputAction {
        var o = self
        o.keyCode = o.keyCode?.clamped(0...0xFFFF)
        o.mouseButtonIndex = o.mouseButtonIndex?.clamped(0...31)
        o.clickX = o.clickX.map { finite($0, -100_000...100_000, 0) }
        o.clickY = o.clickY.map { finite($0, -100_000...100_000, 0) }
        o.speed = o.speed?.clamped(0...1000)
        o.midiNote = o.midiNote?.clamped(0...127)
        o.midiVelocity = o.midiVelocity?.clamped(0...127)
        o.midiCCNumber = o.midiCCNumber?.clamped(0...127)
        o.midiCCValue = o.midiCCValue?.clamped(0...127)
        o.midiChannel = o.midiChannel?.clamped(1...16)
        o.midiProgramNumber = o.midiProgramNumber?.clamped(0...127)
        // The Virtual Controller's How far, mouse speed and Ramp-up, as the
        // editor and the macro text offer them.
        o.controllerAmount = o.controllerAmount?.clamped(0...100)
        o.controllerMouseSpeed = o.controllerMouseSpeed?.clamped(0...400)
        o.controllerRampMs = o.controllerRampMs?.clamped(0...5000)
        // lightColor is three UInt8s (a file with 300 fails its decode and
        // the row is kept as written), so it has no range to clamp.
        return o
    }
}

extension MacroStep {
    /// Every number of a step in the range the editor offers: the action's
    /// values, wait and hold 0 to 30 s, scroll lines 1 to 100, a screen
    /// watch's timeout 100 ms to 60 s. Shared by the import, the file
    /// check and the macro text parser.
    static let waitRange = 0...30_000
    static let countRange = 1...100
    static let timeoutRange = 100...60_000

    func clamped() -> MacroStep {
        var s = self
        s.action = s.action.clampedValues()
        s.delayMs = s.delayMs.clamped(Self.waitRange)
        s.holdMs = s.holdMs.clamped(Self.waitRange)
        s.count = s.count?.clamped(Self.countRange)
        s.timeoutMs = s.timeoutMs?.clamped(Self.timeoutRange)
        // Modifier keys are HID codes; anything else from a file is dropped.
        s.modifiers = s.modifiers.map { $0.filter { (0...0xFFFF).contains($0) } }
        return s
    }
}

extension InputEvent {
    /// Every number in a range nothing downstream can trap on.
    func clampedValues() -> InputEvent {
        var e = self
        e.index = e.index.clamped(0...0xFF_FFFF)
        e.touchpadFinger = e.touchpadFinger?.clamped(0...9)
        e.touchpadSurface = e.touchpadSurface?.clamped(0...1)
        e.midiChannel = e.midiChannel?.clamped(1...16)
        e.midiTurnStep = e.midiTurnStep?.clamped(1...32)
        // A trigger row with no direction (a "+/-" row moved onto L2, or
        // a pasted "axi 4 b") fires like a plus row but rests a CC at 64,
        // and its menu cannot show the state: it becomes a plus row.
        // A stored minus is left alone here; the editor mends it when the
        // row is next changed.
        if e.type == .axis, InputEvent.isTriggerAxis(e.index), e.axisDirection == nil {
            e.axisDirection = .positive
        }
        if let steps = e.gestureSteps { e.gestureSteps = Array(steps.prefix(GestureStep.maxSteps)) }
        if let steps = e.sequenceSteps {
            // Buttons and hat codes stop at 255; key codes run past it
            // (media keys, Globe), the ceiling the parser uses.
            let top = e.type == .keySequence ? 0xFFFF : 255
            e.sequenceSteps = Array(steps.prefix(InputEvent.maxSequenceSteps)).map { $0.clamped(0...top) }
        }
        return e
    }
}

extension TouchpadRegion {
    func clampedValues() -> TouchpadRegion {
        var r = self
        r.minX = finite(r.minX, 0...1, 0); r.maxX = finite(r.maxX, 0...1, 1)
        r.minY = finite(r.minY, 0...1, 0); r.maxY = finite(r.maxY, 0...1, 1)
        if r.minX > r.maxX { swap(&r.minX, &r.maxX) }
        if r.minY > r.maxY { swap(&r.minY, &r.maxY) }
        r.colorIndex = r.colorIndex.clamped(0...1000)
        if let ring = r.ring {
            r.ring = ring.clamped()
            let box = r.ring!.boundingBox
            r.minX = box.minX; r.maxX = box.maxX; r.minY = box.minY; r.maxY = box.maxY
        }
        return r
    }
}

extension Preset {
    /// The preset with every number in a safe range. Applied on decode, so
    /// a preset loaded from disk, imported, or restored from a backup
    /// cannot crash the app with a negative slot, a NaN, or a huge value.
    func clampedValues() -> Preset {
        var p = self
        p.clampInPlace()
        return p
    }

    /// A rainbow speed held to the slider's range; a NaN or infinite one is
    /// dropped (nil, the normal speed).
    static func clampedRainbowSpeed(_ speed: Double?) -> Double? {
        guard let speed, speed.isFinite else { return nil }
        return speed.clamped(lightBarRainbowSpeedRange)
    }

    /// Sibling order values a file may carry; see clampInPlace().
    static let sortOrderRange = -1_000_000...1_000_000

    /// Characters a name, tag, group name or row section may hold; a notes
    /// box or row note holds more. Longer text is cut, not refused.
    static let labelLengthLimit = 300
    static let notesLengthLimit = 5_000
    /// The ceilings a file read from the library is held to. 1.8 had no
    /// limits, so these sit far above anything a person writes and only
    /// stop a damaged or hostile file from holding the sidebar or the
    /// editor; the limits above apply to an import, which is someone
    /// else's file. The next save would otherwise have kept the cut.
    static let labelLoadCeiling = 2_000
    static let notesLoadCeiling = 100_000
    static let macroStepsLoadCeiling = 2_000

    /// Cuts every label and note to its limit, so a file with megabytes in
    /// a name cannot hold the sidebar or the editor. Applied on decode, with
    /// the load ceilings, and on import, with the limits.
    mutating func capTextLengths(label labelLimit: Int = Preset.labelLengthLimit,
                                 notes notesLimit: Int = Preset.notesLengthLimit) {
        func cap(_ s: String, _ limit: Int) -> String {
            s.count > limit ? String(s.prefix(limit)) : s
        }
        name = cap(name, labelLimit)
        tag = cap(tag, labelLimit)
        notes = cap(notes, notesLimit)
        // Controller names are matched like a group's pinned name.
        automation.autoActivateControllers = automation.autoActivateControllers.map {
            Array($0.prefix(16)).map { cap($0, labelLimit) }
        }
        for g in joysticks.indices {
            joysticks[g].tag = cap(joysticks[g].tag, labelLimit)
            joysticks[g].customName = joysticks[g].customName.map { cap($0, labelLimit) }
            for r in joysticks[g].bindings.indices {
                joysticks[g].bindings[r].section = joysticks[g].bindings[r].section.map { cap($0, labelLimit) }
                joysticks[g].bindings[r].note = joysticks[g].bindings[r].note.map { cap($0, notesLimit) }
                joysticks[g].bindings[r].speechText = joysticks[g].bindings[r].speechText.map { cap($0, labelLimit) }
            }
        }
        for i in screenPixels.indices {
            screenPixels[i].name = cap(screenPixels[i].name, labelLimit)
            screenPixels[i].rawMode = screenPixels[i].rawMode.map { cap($0, labelLimit) }
        }
        for i in screenTexts.indices {
            screenTexts[i].name = cap(screenTexts[i].name, labelLimit)
            screenTexts[i].text = cap(screenTexts[i].text, labelLimit)
            screenTexts[i].rawMode = screenTexts[i].rawMode.map { cap($0, labelLimit) }
        }
        for i in voicePhrases.indices {
            voicePhrases[i].name = cap(voicePhrases[i].name, labelLimit)
            voicePhrases[i].phrase = cap(voicePhrases[i].phrase, labelLimit)
        }
    }

    mutating func clampInPlace() {
        func row(_ b: BindingModel) -> BindingModel {
            var b = b
            func f(_ v: Float?, _ r: ClosedRange<Float>) -> Float? {
                guard let v else { return nil }
                return v.isFinite ? v.clamped(r) : nil
            }
            // An empty macro is no macro (see sanitizedForImport).
            if b.macroSteps?.isEmpty == true { b.macroSteps = nil }
            // Input numbers from a file: a negative or huge index, finger,
            // surface or channel trapped in the 1.5 row check, the editor's
            // row label and the input names.
            b.input = b.input.clampedValues()
            b.modifierInput = b.modifierInput?.clampedValues()
            // The editor allows three held controls; a file with hundreds
            // was evaluated in full on every poll.
            b.extraModifierInputs = b.extraModifierInputs.map { Array($0.prefix(BindingModel.maxModifiers - 1)).map { $0.clampedValues() } }
            if b.extraModifierInputs?.isEmpty == true { b.extraModifierInputs = nil }
            b.deadzone = f(b.deadzone, 0...0.95)
            b.outerDeadzone = f(b.outerDeadzone, 0.05...1)
            b.hapticIntensity = f(b.hapticIntensity, 0...1)
            b.turboRate = b.turboRate?.clamped(1...100)
            b.turboIntervalMs = b.turboIntervalMs?.clamped(1...60_000)
            b.turboJitterMs = b.turboJitterMs?.clamped(0...10_000)
            b.turboMaxCount = b.turboMaxCount?.clamped(0...100_000)
            // The editor and Help say 100 passes, and the engine plays at most that.
            b.repeatCount = b.repeatCount?.clamped(0...100)
            b.repeatDelayMs = b.repeatDelayMs?.clamped(0...60_000)
            b.rampMs = b.rampMs?.clamped(0...10_000)
            b.hapticDurationMs = b.hapticDurationMs?.clamped(0...10_000)
            b.holdThresholdMs = b.holdThresholdMs?.clamped(50...5000)
            b.doubleTapWindowMs = b.doubleTapWindowMs?.clamped(100...2000)
            b.gestureReach = b.gestureReach.map { finite($0, 0.3...1, 0.8) }
            b.gestureWindowMs = b.gestureWindowMs?.clamped(150...3000)
            b.gestureFlickMs = b.gestureFlickMs?.clamped(0...3000)
            b.macroSpeed = b.macroSpeed.map { finite($0, 0.25...4, 1) }
            b.macroJitterPercent = b.macroJitterPercent?.clamped(0...50)
            b.outputs = b.outputs.map { $0.clampedValues() }
            b.holdOutputs = b.holdOutputs?.map { $0.clampedValues() }
            b.doubleTapOutputs = b.doubleTapOutputs?.map { $0.clampedValues() }
            b.tripleTapOutputs = b.tripleTapOutputs?.map { $0.clampedValues() }
            // The editor, the recorder and macro text make at most
            // MacroRecording.maxSteps steps; a longer macro from 1.8, which
            // had no limit, is kept and plays in full. Only a damaged file's
            // runaway list is cut.
            b.macroSteps = b.macroSteps.map { Array($0.prefix(Preset.macroStepsLoadCeiling)).map { $0.clamped() } }
            return b
        }
        for g in joysticks.indices { joysticks[g].bindings = joysticks[g].bindings.map(row) }
        touchpadRegions = touchpadRegions.map { $0.clampedValues() }
        cursorRegions = cursorRegions.map { $0.clampedValues() }
        screenPixels = Array(screenPixels.prefix(ScreenPixelWatch.maxWatches)).map { $0.clampedValues() }
        screenTexts = Array(screenTexts.prefix(ScreenTextWatch.maxWatches)).map { $0.clampedValues() }
        voicePhrases = Array(voicePhrases.prefix(VoicePhrase.maxPhrases))
        stickRegions = stickRegions.mapValues { $0.map { $0.clampedValues() } }
        automation.confineBufferPx = finite(automation.confineBufferPx, 1...200, 24)
        automation.autoRecenterIntervalMs = finite(automation.autoRecenterIntervalMs, 16...60_000, 500)
        automation.sensitivityMultiplier = finite(automation.sensitivityMultiplier, 0.05...20, 1)
        automation.scrollMultiplier = finite(automation.scrollMultiplier, 0.05...20, 1)
        if let ms = automation.smoothScrollMs {
            automation.smoothScrollMs = finite(ms, 30...1000, PresetAutomation.defaultSmoothScrollMs)
        }
        lightBarBrightness = lightBarBrightness?.clamped(0...255)
        lightBarRainbowSpeed = Self.clampedRainbowSpeed(lightBarRainbowSpeed)
        // The store adds and subtracts one to order siblings; Int.max from a
        // backup or hand-edited file trapped every later save.
        sortOrder = sortOrder?.clamped(Self.sortOrderRange)
        capTextLengths(label: Self.labelLoadCeiling, notes: Self.notesLoadCeiling)
        if var d = driveConfig {
            d.slot = d.slot.clamped(0...31)
            d.steerAxis = d.steerAxis.clamped(0...31)
            d.throttleAxis = d.throttleAxis.clamped(0...31)
            d.deadzone = finite(d.deadzone, 0...0.95, 0.12)
            d.steerMouseSpeed = finite(d.steerMouseSpeed, 0...1000, 18)
            for k in [\DriveConfig.steerLeftKey, \.steerRightKey, \.accelKey, \.brakeKey, \.reverseKey] {
                d[keyPath: k] = d[keyPath: k].clamped(0...0xFFFF)
            }
            d.throttleCurve = finite(d.throttleCurve, 0.1...10, 1)
            d.steerCurve = finite(d.steerCurve, 0.1...10, 1)
            d.coastBrakeStrength = finite(d.coastBrakeStrength, 0...1, 0.5)
            d.pwmPeriodTicks = d.pwmPeriodTicks.clamped(1...100)
            d.reverseTapCount = d.reverseTapCount.clamped(1...10)
            d.reverseWindowMs = d.reverseWindowMs.clamped(100...5000)
            d.gestureThreshold = finite(d.gestureThreshold, 0...1, 0.85)
            driveConfig = d
        }
    }
}

/// A coding key for a dictionary's own keys (stick region lists).
private struct AnyKey: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}

/// Ready-made motion rows, added from any motion row's Set Up Full Gyro
/// menu, for someone who does not know which channel does what.
enum MotionSetup: CaseIterable, Identifiable {
    /// The pointer follows the controller (the shipped Gyro Aim rows).
    case gyroAim
    /// Tilt to move: the arrow keys follow how far the controller leans.
    case tilt
    /// One row per jab, shake or lift, with the output left to choose.
    case shake

    var id: Self { self }

    var title: String {
        switch self {
        case .gyroAim: return String(localized: "Gyro Aim (moves the pointer)")
        case .tilt: return String(localized: "Tilt to Move (arrow keys)")
        case .shake: return String(localized: "Shake and Jab Rows (choose the outputs)")
        }
    }

    /// Section names stay English on disk, as every built-in heading does.
    var section: String {
        switch self {
        case .gyroAim: return "Gyro aim"
        case .tilt: return "Tilt"
        case .shake: return "Shake"
        }
    }

    var rows: [BindingModel] {
        var rows: [BindingModel]
        var notes: [String]
        switch self {
        case .gyroAim:
            // As the Gyro Aim preset, checked by hand on a DualSense: a
            // positive gyro X is nose up and screen Y grows downward, so the
            // pitch rows are crossed.
            rows = [
                BindingModel(input: .motion(.gyroY, direction: .positive),
                             outputs: [OutputAction(type: .mouseMotion, mouseAxis: .horizontal, mouseDirection: .positive, speed: 10)],
                             deadzone: 0.05, variableSensitivity: true),
                BindingModel(input: .motion(.gyroY, direction: .negative),
                             outputs: [OutputAction(type: .mouseMotion, mouseAxis: .horizontal, mouseDirection: .negative, speed: 10)],
                             deadzone: 0.05, variableSensitivity: true),
                BindingModel(input: .motion(.gyroX, direction: .positive),
                             outputs: [OutputAction(type: .mouseMotion, mouseAxis: .vertical, mouseDirection: .negative, speed: 10)],
                             deadzone: 0.05, variableSensitivity: true),
                BindingModel(input: .motion(.gyroX, direction: .negative),
                             outputs: [OutputAction(type: .mouseMotion, mouseAxis: .vertical, mouseDirection: .positive, speed: 10)],
                             deadzone: 0.05, variableSensitivity: true),
            ]
            notes = [String(localized: "Tilt right: aim right"), String(localized: "Tilt left: aim left"),
                     String(localized: "Tilt up: aim up"), String(localized: "Tilt down: aim down")]
        case .tilt:
            // Angles, so a lean holds the key for as long as it lasts.
            rows = [
                // Roll reads 1 at half a turn and pitch at a quarter, so the
                // roll rows' 0.075 is the same 13.5 degree lean.
                BindingModel(input: .motion(.rollAngle, direction: .positive),
                             outputs: [OutputAction(type: .key, keyCode: 79)], deadzone: 0.075),
                BindingModel(input: .motion(.rollAngle, direction: .negative),
                             outputs: [OutputAction(type: .key, keyCode: 80)], deadzone: 0.075),
                BindingModel(input: .motion(.pitchAngle, direction: .positive),
                             outputs: [OutputAction(type: .key, keyCode: 82)], deadzone: 0.15),
                BindingModel(input: .motion(.pitchAngle, direction: .negative),
                             outputs: [OutputAction(type: .key, keyCode: 81)], deadzone: 0.15),
            ]
            notes = [String(localized: "Lean right"), String(localized: "Lean left"),
                     String(localized: "Lean back (nose up)"), String(localized: "Lean forward (nose down)")]
        case .shake:
            rows = [
                BindingModel(input: .motion(.accelX, direction: .positive), outputs: []),
                BindingModel(input: .motion(.accelX, direction: .negative), outputs: []),
                BindingModel(input: .motion(.accelY, direction: .positive), outputs: []),
                BindingModel(input: .motion(.accelY, direction: .negative), outputs: []),
                BindingModel(input: .motion(.accelZ, direction: .positive), outputs: []),
                BindingModel(input: .motion(.accelZ, direction: .negative), outputs: []),
            ]
            // Movement reads against its direction on these channels, as
            // GameController reports it (the force holding the pad up, less
            // gravity): a jab right starts on accel X minus, and the 0.2 s
            // lockout then keeps the slow-down from firing the other row.
            notes = [String(localized: "Jab left"), String(localized: "Jab right"),
                     String(localized: "Pull back"), String(localized: "Push forward"),
                     String(localized: "Push down"), String(localized: "Lift up")]
        }
        for i in rows.indices {
            rows[i].note = notes[i]
            rows[i].section = section
            // A lean is measured from the grip, not from lying flat.
            if self == .tilt { rows[i].fromNeutral = true }
        }
        return rows
    }
}

/// The editor's handler for a row's Set Up Full Gyro menu: the row it was
/// picked on, and which setup.
enum MotionSetupAction {
    @MainActor static var perform: ((UUID, MotionSetup) -> Void)?
}

/// One field of the wrong type (a hand edit, a newer build's reshape) falls
/// back to its own default: a strict decode threw out the whole automation
/// or drive block, and the next save erased it.
extension KeyedDecodingContainer {
    func lenient<T: Decodable>(_ type: T.Type, _ key: Key) -> T? {
        (try? decodeIfPresent(type, forKey: key)) ?? nil
    }
}
