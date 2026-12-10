import Foundation

/// Represents an output action type
enum OutputType: String, Codable, CaseIterable, Identifiable {
    case key = "key"
    case mouseButton = "mbt"
    case mouseMotion = "mou"
    case mouseWheel = "whe"
    case mouseWheelStep = "whs"
    /// Moves the pointer a set distance per press, then stops: Mouse
    /// Motion's step, the way Mouse Wheel Step is the wheel's. The
    /// distance in points rides in `speed`.
    case mouseStep = "mst"
    case midiNote = "mni"
    case midiCC = "mcc"
    case midiPitchBend = "mpb"
    case midiProgramChange = "mpc"
    case midiTransport = "mtr"
    case typeText = "txt"
    case appAction = "app"
    /// Absolute system volume: the Mac's output level follows the bound
    /// input's position 1-to-1. Built for continuous sources - a MIDI
    /// knob, the pitch wheel, aftertouch, or a controller trigger. Unlike
    /// the volume KEYS, which nudge in steps, this is a fader.
    case absoluteVolume = "avl"
    /// A named system function: volume nudges, media keys, brightness,
    /// Mission Control, lock screen, a Siri Shortcut, opening an app or
    /// URL. Fires on press; the specific function lives in
    /// `systemActionKind` with an optional string parameter in `text`.
    case systemAction = "sys"
    /// Colors the controller's light bar (DualSense, DualShock 4): the
    /// color rides in `lightColor`, and `lightMode` says whether it shows
    /// while the input is held, stays until something else changes it, or
    /// switches the rainbow on and off. Posts no events.
    case lightBar = "lit"
    /// Switches the profile a PlayStation Access controller has active,
    /// the same thing its Profile button does: next, previous or one of
    /// the three by number. Over USB-C only; the action rides in
    /// `profileAction`. Posts no events.
    case controllerProfile = "cpf"
    /// One control of the virtual game controller the app creates while a
    /// preset that uses it runs: a button held while the row is, or a stick
    /// direction or trigger that follows an analog input. Games read that
    /// controller like one that is plugged in. The control rides in
    /// `controllerControl`. Posts no events.
    case gameController = "gcn"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .key: return String(localized: "Keyboard Key")
        case .typeText: return String(localized: "Type Text")
        case .appAction: return String(localized: "App Action")
        case .absoluteVolume: return String(localized: "System Volume (follows input)")
        case .systemAction: return String(localized: "System Function")
        case .lightBar: return String(localized: "Light Bar Color")
        case .controllerProfile: return String(localized: "Controller Profile")
        case .gameController: return String(localized: "Virtual Controller")
        case .mouseButton: return String(localized: "Mouse Button")
        case .mouseMotion: return String(localized: "Mouse Motion")
        case .mouseWheel: return String(localized: "Mouse Wheel")
        case .mouseWheelStep: return String(localized: "Mouse Wheel Step")
        case .mouseStep: return String(localized: "Mouse Motion Step")
        case .midiNote: return String(localized: "MIDI Note")
        case .midiCC: return String(localized: "MIDI CC (Control Change)")
        case .midiPitchBend: return String(localized: "MIDI Pitch Bend")
        case .midiProgramChange: return String(localized: "MIDI Program Change")
        case .midiTransport: return String(localized: "MIDI Transport")
        }
    }

    var isMIDI: Bool {
        switch self {
        case .midiNote, .midiCC, .midiPitchBend, .midiProgramChange, .midiTransport: return true
        default: return false
        }
    }
}

/// Which MIDI real-time transport message to send. The DAW typically responds
/// by playing, stopping, or continuing playback at its current position.
enum MIDITransport: String, Codable, CaseIterable, Identifiable {
    case start = "start"
    case stop = "stop"
    case `continue` = "continue"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .start: return String(localized: "Start")
        case .stop: return String(localized: "Stop")
        case .continue: return String(localized: "Continue")
        }
    }

    /// The MIDI real-time status byte for this transport message.
    var statusByte: UInt8 {
        switch self {
        case .start: return 0xFA
        case .stop: return 0xFC
        case .continue: return 0xFB
        }
    }
}

/// A system-level function a binding can trigger. Grouped for the picker:
/// sound, media, display, Mac shortcuts, and automation. The three
/// automation kinds carry a string parameter (shortcut name, app name or
/// path, URL) in the output's `text` field.
enum SystemActionKind: String, Codable, CaseIterable, Identifiable {
    // Sound
    case volumeUp = "vup"
    case volumeDown = "vdn"
    case muteToggle = "mut"
    /// Each press mutes or unmutes a microphone: the one the Mac is using,
    /// or one chosen by name, kept in the output's `text` field (see
    /// MicrophoneSwitch).
    case microphoneToggle = "mic"
    /// The microphone is live only while the input is held.
    case microphoneOnWhileHeld = "mih"
    /// The microphone is muted only while the input is held.
    case microphoneMutedWhileHeld = "mim"
    // Media
    case playPause = "ply"
    case nextTrack = "nxt"
    case previousTrack = "prv"
    // Display
    case brightnessUp = "bup"
    case brightnessDown = "bdn"
    case keyboardBrightnessUp = "kbu"
    case keyboardBrightnessDown = "kbd"
    // Accessibility
    case startDictation = "dct"
    case speakSelection = "spk"
    /// macOS accessibility features, each turned on or off through the
    /// shortcut InputConfig adds to Shortcuts (AccessibilityShortcut).
    case accessibilityKeyboard = "akb"
    case voiceOver = "avo"
    case hoverText = "aht"
    case hoverTyping = "aty"
    case increaseContrast = "aic"
    case reduceTransparency = "art"
    case reduceMotion = "arm"
    case smartInvert = "asi"
    case classicInvert = "aci"
    case colorFilters = "acf"
    case motionCues = "amc"
    case audioDescriptions = "aad"
    case voiceControl = "avc"
    case switchControl = "asw"
    case headPointer = "ahp"
    case mouseKeys = "amk"
    case stickyKeys = "ask"
    case slowKeys = "asl"
    case fullKeyboardAccess = "afk"
    case alternatePointer = "aap"
    case liveCaptions = "alc"
    case monoAudio = "ama"
    case backgroundSounds = "abs"
    case captions = "acc"
    case liveSpeech = "als"
    case zoomToggle = "zom"
    case zoomIn = "zmi"
    case zoomOut = "zmo"
    // Mac
    case missionControl = "mct"
    case launchpad = "lpd"
    case spotlight = "spt"
    case lockScreen = "lck"
    case screenshotMenu = "scr"
    // Automation
    case runShortcut = "sct"
    case openApp = "opa"
    case openURL = "our"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .volumeUp: return String(localized: "Volume Up")
        case .volumeDown: return String(localized: "Volume Down")
        case .muteToggle: return String(localized: "Mute / Unmute")
        case .microphoneToggle: return String(localized: "Mute / Unmute Microphone")
        case .microphoneOnWhileHeld: return String(localized: "Microphone On While Held")
        case .microphoneMutedWhileHeld: return String(localized: "Microphone Muted While Held")
        case .playPause: return String(localized: "Play / Pause")
        case .nextTrack: return String(localized: "Next Track")
        case .previousTrack: return String(localized: "Previous Track")
        case .brightnessUp: return String(localized: "Brightness Up")
        case .brightnessDown: return String(localized: "Brightness Down")
        case .keyboardBrightnessUp: return String(localized: "Keyboard Brightness Up")
        case .keyboardBrightnessDown: return String(localized: "Keyboard Brightness Down")
        case .startDictation: return String(localized: "Start Dictation")
        case .speakSelection: return String(localized: "Speak Selection")
        case .accessibilityKeyboard: return String(localized: "Accessibility Keyboard On / Off")
        case .voiceOver: return String(localized: "VoiceOver On / Off")
        case .hoverText: return String(localized: "Hover Text On / Off")
        case .hoverTyping: return String(localized: "Hover Typing On / Off")
        case .increaseContrast: return String(localized: "Increase Contrast On / Off")
        case .reduceTransparency: return String(localized: "Reduce Transparency On / Off")
        case .reduceMotion: return String(localized: "Reduce Motion On / Off")
        case .smartInvert: return String(localized: "Smart Invert On / Off")
        case .classicInvert: return String(localized: "Classic Invert On / Off")
        case .colorFilters: return String(localized: "Color Filters On / Off")
        case .motionCues: return String(localized: "Vehicle Motion Cues On / Off")
        case .audioDescriptions: return String(localized: "Audio Descriptions On / Off")
        case .voiceControl: return String(localized: "Voice Control On / Off")
        case .switchControl: return String(localized: "Switch Control On / Off")
        case .headPointer: return String(localized: "Head Pointer On / Off")
        case .mouseKeys: return String(localized: "Mouse Keys On / Off")
        case .stickyKeys: return String(localized: "Sticky Keys On / Off")
        case .slowKeys: return String(localized: "Slow Keys On / Off")
        case .fullKeyboardAccess: return String(localized: "Full Keyboard Access On / Off")
        case .alternatePointer: return String(localized: "Alternate Pointer Actions On / Off")
        case .liveCaptions: return String(localized: "Live Captions On / Off")
        case .monoAudio: return String(localized: "Mono Audio On / Off")
        case .backgroundSounds: return String(localized: "Background Sounds On / Off")
        case .captions: return String(localized: "Closed Captions and SDH On / Off")
        case .liveSpeech: return String(localized: "Live Speech On / Off")
        case .zoomToggle: return String(localized: "Zoom On / Off")
        case .zoomIn: return String(localized: "Zoom In")
        case .zoomOut: return String(localized: "Zoom Out")
        case .missionControl: return String(localized: "Mission Control")
        case .launchpad:
            if #available(macOS 26, *) { return String(localized: "Apps (Launchpad)") }
            return String(localized: "Launchpad")
        case .spotlight: return String(localized: "Spotlight Search")
        case .lockScreen: return String(localized: "Lock Screen")
        case .screenshotMenu: return String(localized: "Screenshot Menu")
        case .runShortcut: return String(localized: "Run Siri Shortcut")
        case .openApp: return String(localized: "Open App")
        case .openURL: return String(localized: "Open URL")
        }
    }

    /// True when the kind needs a user-supplied string parameter.
    var needsParameter: Bool {
        switch self {
        case .runShortcut, .openApp, .openURL: return true
        default: return false
        }
    }

    /// The three kinds that mute or unmute a microphone.
    var isMicrophone: Bool {
        switch self {
        case .microphoneToggle, .microphoneOnWhileHeld, .microphoneMutedWhileHeld: return true
        default: return false
        }
    }

    /// The kinds with a release half: what the press did is undone when
    /// the input is let go.
    var actsWhileHeld: Bool { self == .microphoneOnWhileHeld || self == .microphoneMutedWhileHeld }

    var iconName: String {
        switch self {
        case .volumeUp: return "speaker.plus.fill"
        case .volumeDown: return "speaker.minus.fill"
        case .muteToggle: return "speaker.slash.fill"
        case .microphoneToggle: return "mic.slash.fill"
        case .microphoneOnWhileHeld: return "mic.fill"
        case .microphoneMutedWhileHeld: return "mic.slash"
        case .playPause: return "playpause.fill"
        case .nextTrack: return "forward.fill"
        case .previousTrack: return "backward.fill"
        case .brightnessUp: return "sun.max.fill"
        case .brightnessDown: return "sun.min.fill"
        case .keyboardBrightnessUp: return "keyboard.badge.ellipsis"
        case .keyboardBrightnessDown: return "keyboard"
        case .startDictation: return "mic.fill"
        case .speakSelection: return "speaker.wave.2.fill"
        case .accessibilityKeyboard: return "keyboard.fill"
        case .voiceOver: return "voiceover"
        case .hoverText: return "text.magnifyingglass"
        case .hoverTyping: return "character.cursor.ibeam"
        case .increaseContrast: return "circle.lefthalf.filled"
        case .reduceTransparency: return "square.on.square"
        case .reduceMotion: return "figure.walk.motion"
        case .smartInvert: return "circle.righthalf.filled"
        case .classicInvert: return "circle.righthalf.filled.inverse"
        case .colorFilters: return "camera.filters"
        case .motionCues: return "car.side"
        case .audioDescriptions: return "text.bubble"
        case .voiceControl: return "waveform"
        case .switchControl: return "switch.2"
        case .headPointer: return "face.dashed"
        case .mouseKeys: return "computermouse"
        case .stickyKeys: return "command"
        case .slowKeys: return "tortoise"
        case .fullKeyboardAccess: return "keyboard.badge.ellipsis"
        case .alternatePointer: return "cursorarrow.click.2"
        case .liveCaptions: return "captions.bubble"
        case .monoAudio: return "speaker.wave.1"
        case .backgroundSounds: return "ear"
        case .captions: return "captions.bubble.fill"
        case .liveSpeech: return "person.wave.2"
        case .zoomToggle: return "plus.magnifyingglass"
        case .zoomIn: return "plus.magnifyingglass"
        case .zoomOut: return "minus.magnifyingglass"
        case .missionControl: return "rectangle.3.group.fill"
        case .launchpad: return "square.grid.3x3.fill"
        case .spotlight: return "magnifyingglass"
        case .lockScreen: return "lock.fill"
        case .screenshotMenu: return "camera.viewfinder"
        case .runShortcut: return "sparkles.rectangle.stack.fill"
        case .openApp: return "arrow.up.forward.app.fill"
        case .openURL: return "safari.fill"
        }
    }

    /// Section header the kind appears under in the output picker.
    var category: String {
        switch self {
        case .volumeUp, .volumeDown, .muteToggle,
             .microphoneToggle, .microphoneOnWhileHeld, .microphoneMutedWhileHeld: return String(localized: "Sound")
        case .playPause, .nextTrack, .previousTrack: return String(localized: "Media")
        case .brightnessUp, .brightnessDown,
             .keyboardBrightnessUp, .keyboardBrightnessDown: return String(localized: "Display")
        case .startDictation, .speakSelection, .accessibilityKeyboard,
             .zoomToggle, .zoomIn, .zoomOut, .voiceOver, .hoverText, .hoverTyping, .increaseContrast, .reduceTransparency, .reduceMotion, .smartInvert, .classicInvert, .colorFilters, .motionCues, .audioDescriptions, .voiceControl, .switchControl, .headPointer, .mouseKeys, .stickyKeys, .slowKeys, .fullKeyboardAccess, .alternatePointer, .liveCaptions, .monoAudio, .backgroundSounds, .captions, .liveSpeech: return String(localized: "Accessibility")
        case .missionControl, .launchpad, .spotlight, .lockScreen, .screenshotMenu: return String(localized: "Mac")
        case .runShortcut, .openApp, .openURL: return String(localized: "Automation")
        }
    }

    /// One line under the name in the picker, for the kinds that depend on a
    /// macOS setting being switched on.
    var requirementNote: String? {
        switch self {
        case .startDictation:
            return String(localized: "Needs Dictation switched on in System Settings, Keyboard")
        case .speakSelection:
            return String(localized: "Needs Accessibility, Spoken Content, Speak selection switched on")
        case .zoomIn, .zoomOut:
            return String(localized: "Needs Accessibility, Zoom, Use keyboard shortcuts to zoom switched on")
        default:
            return shortcutWord != nil ? String(localized: "The first time, Shortcuts asks to add its shortcut") : nil
        }
    }

    /// The word the InputConfig Accessibility shortcut matches to turn this
    /// feature on or off, for the kinds that go through it; nil for the rest.
    var shortcutWord: String? {
        switch self {
        case .accessibilityKeyboard: return "keyboard"
        case .zoomToggle: return "zoom"
        case .voiceOver: return "voiceover"
        case .hoverText: return "hovertext"
        case .hoverTyping: return "hovertyping"
        case .increaseContrast: return "contrast"
        case .reduceTransparency: return "transparency"
        case .reduceMotion: return "reducemotion"
        case .smartInvert: return "smartinvert"
        case .classicInvert: return "classicinvert"
        case .colorFilters: return "colorfilters"
        case .motionCues: return "motioncues"
        case .audioDescriptions: return "audiodescriptions"
        case .voiceControl: return "voicecontrol"
        case .switchControl: return "switchcontrol"
        case .headPointer: return "headpointer"
        case .mouseKeys: return "mousekeys"
        case .stickyKeys: return "stickykeys"
        case .slowKeys: return "slowkeys"
        case .fullKeyboardAccess: return "fullkeyboardaccess"
        case .alternatePointer: return "alternatepointer"
        case .liveCaptions: return "livecaptions"
        case .monoAudio: return "monoaudio"
        case .backgroundSounds: return "backgroundsounds"
        case .captions: return "captions"
        case .liveSpeech: return "livespeech"
        default: return nil
        }
    }

    /// The Accessibility outputs, in the groups System Settings uses, for the
    /// output menu's Accessibility section.
    static let accessibilityGroups: [(title: String, kinds: [SystemActionKind])] = [
        (String(localized: "Vision"), [.voiceOver, .zoomToggle, .zoomIn, .zoomOut, .hoverText, .hoverTyping, .speakSelection,
                                       .increaseContrast, .reduceTransparency, .smartInvert, .classicInvert, .colorFilters,
                                       .reduceMotion, .motionCues, .audioDescriptions]),
        (String(localized: "Hearing"), [.liveCaptions, .captions, .monoAudio, .backgroundSounds]),
        (String(localized: "Physical and Motor"), [.accessibilityKeyboard, .voiceControl, .switchControl, .headPointer,
                                                   .mouseKeys, .stickyKeys, .slowKeys, .fullKeyboardAccess, .alternatePointer]),
        (String(localized: "Speech"), [.startDictation, .liveSpeech]),
    ]

    /// Picker order, grouped by category.
    static let grouped: [(category: String, kinds: [SystemActionKind])] = [
        (String(localized: "Sound"), [.volumeUp, .volumeDown, .muteToggle,
                                      .microphoneToggle, .microphoneOnWhileHeld, .microphoneMutedWhileHeld]),
        (String(localized: "Media"), [.playPause, .nextTrack, .previousTrack]),
        (String(localized: "Display"), [.brightnessUp, .brightnessDown,
                     .keyboardBrightnessUp, .keyboardBrightnessDown]),
        (String(localized: "Mac"), [.missionControl, .launchpad, .spotlight, .lockScreen, .screenshotMenu]),
        (String(localized: "Automation"), [.runShortcut, .openApp, .openURL]),
    ]
}

/// How a light bar output uses its color.
enum LightOutputMode: String, Codable, CaseIterable, Identifiable {
    /// The color shows while the input is held, then the light goes back
    /// to what it was showing (a standing color, the preset's color, a
    /// rainbow, or the controller's own color).
    case whileHeld = "held"
    /// The color stays until another light output changes it or the
    /// preset stops.
    case set = "set"
    /// Each press switches the rainbow cycle on or off.
    case rainbowToggle = "rainbow"

    var id: String { rawValue }

    /// A mode added by a newer build reads as While Held, the one that
    /// always puts the light back, instead of making the row unreadable.
    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = LightOutputMode(rawValue: raw) ?? .whileHeld
    }

    var displayName: String {
        switch self {
        case .whileHeld: return String(localized: "While held")
        case .set: return String(localized: "Set and keep")
        case .rainbowToggle: return String(localized: "Rainbow on / off")
        }
    }
}

extension RGBLightColor {
    /// The named colors the preset's light bar picker offers, in its order.
    static let namedSwatches: [(name: String, color: RGBLightColor)] = [
        (String(localized: "Red"), RGBLightColor(r: 255, g: 0, b: 0)),
        (String(localized: "Orange"), RGBLightColor(r: 255, g: 89, b: 0)),
        (String(localized: "Yellow"), RGBLightColor(r: 255, g: 179, b: 0)),
        (String(localized: "Green"), RGBLightColor(r: 0, g: 255, b: 0)),
        (String(localized: "Cyan"), RGBLightColor(r: 0, g: 255, b: 255)),
        (String(localized: "Blue"), RGBLightColor(r: 0, g: 0, b: 255)),
        (String(localized: "Purple"), RGBLightColor(r: 128, g: 0, b: 255)),
        (String(localized: "Pink"), RGBLightColor(r: 255, g: 0, b: 153)),
        (String(localized: "White"), RGBLightColor(r: 255, g: 255, b: 255)),
        (String(localized: "Off"), RGBLightColor(r: 0, g: 0, b: 0)),
    ]

    /// The swatch name this color matches, or the nearest one for a
    /// custom color, so a row reads "red" rather than three numbers.
    var nearestName: String {
        func distance(_ c: RGBLightColor) -> Int {
            let dr = Int(r) - Int(c.r), dg = Int(g) - Int(c.g), db = Int(b) - Int(c.b)
            return dr * dr + dg * dg + db * db
        }
        return Self.namedSwatches.min { distance($0.color) < distance($1.color) }?.name ?? String(localized: "Custom")
    }

    /// True when the color is exactly one of the named swatches.
    var isNamedSwatch: Bool { Self.namedSwatches.contains { $0.color == self } }
}

/// Mouse motion / wheel axis
enum MouseAxis: Int, Codable, CaseIterable {
    case horizontal = 0
    case vertical = 1

    var displayName: String {
        switch self {
        case .horizontal: return String(localized: "Horizontal")
        case .vertical: return String(localized: "Vertical")
        }
    }
}

/// Mouse motion / wheel direction
enum MouseDirection: String, Codable, CaseIterable {
    case positive = "+"
    case negative = "-"

    /// Presets are stored as "+" / "-", but a file that was hand-edited (or
    /// written by an older tool) can carry the long spelling. Reading it
    /// strictly would throw and quietly cost the binding its row, which
    /// looks to a person like "this direction just stopped working", so the
    /// long forms are accepted too.
    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        switch raw.lowercased() {
        case "+", "positive": self = .positive
        case "-", "negative": self = .negative
        default:
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                    debugDescription: "Unknown mouse direction \(raw)"))
        }
    }

    var displayName: String {
        switch self {
        case .positive: return "+"
        case .negative: return "-"
        }
    }

    /// For mouse motion display
    func axisDirectionName(axis: MouseAxis) -> String {
        switch (axis, self) {
        case (.vertical, .negative): return String(localized: "Up")
        case (.horizontal, .positive): return String(localized: "Right")
        case (.vertical, .positive): return String(localized: "Down")
        case (.horizontal, .negative): return String(localized: "Left")
        }
    }
}

/// Represents a single output action (keyboard key, mouse button, mouse movement, MIDI message, etc.)
/// Internal app actions a binding can trigger: runtime control of InputConfig
/// itself from the controller. The escape hatch matters most for users who
/// cannot reach the menu bar or a keyboard chord mid-session.
enum AppActionKind: String, Codable, CaseIterable, Identifiable {
    case activatePreset = "act"
    case nextPreset = "next"
    case previousPreset = "prev"
    case deactivate = "off"
    case togglePauseOutputs = "pause"
    /// Gyro ratchet: motion bindings on this controller stop moving the
    /// cursor while the input is held, so the controller can be re-aimed
    /// without dragging the view. Nothing happens on release.
    case holdMuteMotion = "mutemotion"
    /// Motion on and off by a press: one press stops the motion rows (the
    /// pointer stays where it is), the next starts them again from where
    /// the controller is then. Starts on with every preset.
    case toggleMotion = "togglemotion"
    /// Motion only while held: the motion rows move nothing unless this is
    /// held, the way Steam Input's "gyro on while touching" works.
    case holdEnableMotion = "holdmotion"
    /// Stop everything now: halt the engine, release every held key, button
    /// and note, and deactivate the preset. Never starts anything.
    case emergencyStop = "estop"
    /// Snapshot the pressing controller's current gyro and accelerometer
    /// reading as its new resting zero, the same thing the editor's Quick
    /// Zero button does, from a button you can reach mid-session.
    case rezeroMotion = "rezero"
    /// Put the pointer in the middle of the screen it is on. Pairs with
    /// Re-zero Motion on the same button for gyro pointing: the controller
    /// at rest becomes "pointer at center" again in one press.
    case centerPointer = "center"
    /// Every pointer motion runs slower while this is held (the share in
    /// the output's `speed`, as a percent, default 25), for placing the
    /// pointer exactly. A Mouse Motion Step keeps its set distance.
    case holdPrecision = "precise"
    /// Remember where the pointer is, in spot 1, 2 or 3 (the output's
    /// `speed`), for Return Pointer to Spot. Kept until the app quits.
    case savePointer = "savept"
    /// Put the pointer back where Save Pointer Spot left that spot.
    case returnPointer = "retpt"
    /// Put the pointer in the middle of the next display, in the order the
    /// displays sit left to right.
    case nextScreenPointer = "nextscreen"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .activatePreset: return String(localized: "Activate Preset")
        case .nextPreset: return String(localized: "Next Preset (in this folder)")
        case .previousPreset: return String(localized: "Previous Preset (in this folder)")
        case .deactivate: return String(localized: "Deactivate")
        case .togglePauseOutputs: return String(localized: "Pause / Resume Outputs")
        case .holdMuteMotion: return String(localized: "Pause Motion While Held")
        case .toggleMotion: return String(localized: "Motion On / Off")
        case .holdEnableMotion: return String(localized: "Motion Only While Held")
        case .emergencyStop: return String(localized: "Emergency Stop (release everything)")
        case .rezeroMotion: return String(localized: "Re-zero Motion (this controller)")
        case .centerPointer: return String(localized: "Center Pointer on Screen")
        case .holdPrecision: return String(localized: "Precision While Held")
        case .savePointer: return String(localized: "Save Pointer Spot")
        case .returnPointer: return String(localized: "Return Pointer to Spot")
        case .nextScreenPointer: return String(localized: "Pointer to Next Screen")
        }
    }
}

extension OutputAction {
    /// Whether a row's outputs form a Command or Control shortcut, which
    /// sends its letter and punctuation keys by character.
    static func isShortcut(_ outputs: [OutputAction]) -> Bool {
        outputs.contains { $0.type == .key && KeyCodeMap.shortcutModifierCodes.contains($0.keyCode ?? -1) }
    }

    /// The names of a row's outputs as sent: "Command (Left) + Z" for Undo
    /// on every keyboard layout.
    static func names(_ outputs: [OutputAction]) -> [String] {
        let shortcut = isShortcut(outputs)
        return outputs.map { o in
            if o.type == .key, let code = o.keyCode { return KeyCodeMap.outputName(for: code, inShortcut: shortcut) }
            return o.displayName
        }
    }
}

struct OutputAction: Codable, Hashable, Identifiable {
    let id: UUID

    var type: OutputType
    var keyCode: Int?
    var mouseButtonIndex: Int?
    /// Optional fixed screen point for a mouse button output, in CoreGraphics
    /// coordinates (origin top-left of the main display). When set the
    /// pointer is moved there before the click, which is what an auto-clicker
    /// parked on a button on screen needs. nil clicks wherever the pointer is.
    var clickX: Double?
    var clickY: Double?
    var mouseAxis: MouseAxis?
    var mouseDirection: MouseDirection?
    var speed: Int?

    // MIDI-specific fields (only used when type is one of the MIDI cases).
    // midiNote/midiCC values are 0-127. midiChannel is 1-16 (stored as 0-15
    // internally to match the MIDI spec).
    var midiNote: Int?         // 0-127, e.g. 60 = middle C
    var midiVelocity: Int?     // 0-127
    var midiCCNumber: Int?     // 0-127, e.g. 1 = modulation, 7 = volume, 11 = expression
    var midiCCValue: Int?      // 0-127 (used for fixed-value CC presses; variable axes drive it dynamically)
    var midiChannel: Int?      // 1-16 (defaults to 1 if nil)
    var midiProgramNumber: Int?  // 0-127, used for Program Change messages
    var midiTransport: MIDITransport?  // Start, Stop, Continue for transport bindings

    /// Literal text typed when a .typeText output fires (press only).
    var text: String?

    /// Which internal app action a .appAction output performs, and the
    /// preset it targets when the kind is .activatePreset.
    var appActionKind: AppActionKind?
    var targetPresetID: UUID?

    /// Which system function a .systemAction output performs. The
    /// parameter for Run Shortcut / Open App / Open URL rides in `text`.
    var systemActionKind: SystemActionKind?

    /// The color and mode of a .lightBar output.
    var lightColor: RGBLightColor?
    var lightMode: LightOutputMode?
    /// What a .controllerProfile output does.
    var profileAction: ControllerProfileAction?
    /// The control a .gameController output drives.
    var controllerControl: GameControllerControl?
    /// How far a .gameController output pushes a stick or pulls a trigger,
    /// in percent. nil is all the way. A button has no amount.
    var controllerAmount: Int?
    /// How fast mouse movement pushes this stick control, in percent: 200
    /// reaches all the way with half the move. nil is 100. Read only on a
    /// mouse movement row.
    var controllerMouseSpeed: Int?
    /// Ramp-up, in milliseconds, for a stick or trigger a key or button
    /// presses: it eases to its amount over this long, as a foot presses a
    /// pedal, and back to rest over the same time when let go. nil is at
    /// once. A stick or trigger row follows its own input instead.
    var controllerRampMs: Int?
    /// A diagonal Mouse Motion Step: the up or down half, added to the left
    /// or right of `mouseDirection` on the horizontal axis. nil = straight.
    var stepVertical: MouseDirection?
    /// A MIDI Note output played as loud as the key that fired it (a MIDI
    /// note row only); `midiVelocity` is used for anything else.
    var velocityFromInput: Bool?

    init(type: OutputType, keyCode: Int? = nil, mouseButtonIndex: Int? = nil,
         mouseAxis: MouseAxis? = nil, mouseDirection: MouseDirection? = nil, speed: Int? = nil,
         midiNote: Int? = nil, midiVelocity: Int? = nil,
         midiCCNumber: Int? = nil, midiCCValue: Int? = nil,
         midiChannel: Int? = nil,
         midiProgramNumber: Int? = nil,
         midiTransport: MIDITransport? = nil,
         text: String? = nil,
         appActionKind: AppActionKind? = nil,
         targetPresetID: UUID? = nil,
         systemActionKind: SystemActionKind? = nil,
         lightColor: RGBLightColor? = nil,
         lightMode: LightOutputMode? = nil,
         profileAction: ControllerProfileAction? = nil,
         controllerControl: GameControllerControl? = nil) {
        self.id = UUID()
        self.type = type
        self.keyCode = keyCode
        self.mouseButtonIndex = mouseButtonIndex
        self.mouseAxis = mouseAxis
        self.mouseDirection = mouseDirection
        self.speed = speed
        self.midiNote = midiNote
        self.midiVelocity = midiVelocity
        self.midiCCNumber = midiCCNumber
        self.midiCCValue = midiCCValue
        self.midiChannel = midiChannel
        self.midiProgramNumber = midiProgramNumber
        self.midiTransport = midiTransport
        self.text = text
        self.appActionKind = appActionKind
        self.targetPresetID = targetPresetID
        self.systemActionKind = systemActionKind
        self.lightColor = lightColor
        self.lightMode = lightMode
        self.profileAction = profileAction
        self.controllerControl = controllerControl
    }

    var displayName: String {
        switch type {
        case .key:
            if let code = keyCode {
                return KeyCodeMap.outputName(for: code, inShortcut: false)
            }
            return String(localized: "Key")
        case .mouseButton:
            if let btn = mouseButtonIndex {
                switch btn {
                case 0: return String(localized: "Mouse Click")
                case 1: return String(localized: "Right Click")
                case 2: return String(localized: "Middle Click")
                default: return String(localized: "Mouse \(btn)")
                }
            }
            return String(localized: "Mouse Button")
        case .mouseMotion:
            if let axis = mouseAxis, let dir = mouseDirection {
                let dirName = dir.axisDirectionName(axis: axis)
                let spd = speed ?? 6
                return String(localized: "Mouse \(dirName) (\(spd)x)")
            }
            return String(localized: "Mouse Motion")
        case .mouseWheel:
            if let axis = mouseAxis, let dir = mouseDirection {
                let dirName = dir.axisDirectionName(axis: axis)
                let spd = speed ?? 6
                return String(localized: "Scroll \(dirName) (\(spd)x)")
            }
            return String(localized: "Mouse Wheel")
        case .mouseWheelStep:
            if let axis = mouseAxis, let dir = mouseDirection {
                let dirName = dir.axisDirectionName(axis: axis)
                return String(localized: "Scroll Step \(dirName)")
            }
            return String(localized: "Mouse Wheel Step")
        case .mouseStep:
            if mouseAxis != nil, mouseDirection != nil {
                return String(localized: "Move \(stepDirectionName) \(resolvedStepDistance) pt")
            }
            return String(localized: "Mouse Motion Step")
        case .midiNote:
            let note = midiNote ?? 60
            let ch = midiChannel ?? 1
            let noteName = MIDIService.noteName(note)
            return String(localized: "MIDI \(noteName), ch \(ch)")
        case .midiCC:
            let cc = midiCCNumber ?? 1
            let ch = midiChannel ?? 1
            return String(localized: "MIDI CC \(cc), ch \(ch)")
        case .midiPitchBend:
            let ch = midiChannel ?? 1
            return String(localized: "MIDI Pitch Bend, ch \(ch)")
        case .midiProgramChange:
            let prog = midiProgramNumber ?? 0
            let ch = midiChannel ?? 1
            return String(localized: "MIDI Program \(prog), ch \(ch)")
        case .midiTransport:
            let transportName = (midiTransport ?? .start).displayName
            return String(localized: "MIDI \(transportName)")
        case .typeText:
            let t = text ?? ""
            if t.isEmpty { return String(localized: "Type Text") }
            let preview = t.count > 18 ? String(t.prefix(18)) + "\u{2026}" : t
            return String(localized: "Type \"\(preview)\"")
        case .appAction:
            return appActionKind?.displayName ?? String(localized: "App Action")
        case .absoluteVolume:
            return String(localized: "System Volume")
        case .systemAction:
            guard let kind = systemActionKind else { return String(localized: "System Function") }
            if kind.needsParameter, let t = text, !t.isEmpty {
                let preview = t.count > 18 ? String(t.prefix(18)) + "\u{2026}" : t
                return "\(kind.displayName): \(preview)"
            }
            return kind.displayName
        case .lightBar:
            switch resolvedLightMode {
            case .rainbowToggle: return String(localized: "Light bar: rainbow on / off")
            case .whileHeld:
                let color = resolvedLightColor.nearestName.lowercased()
                return String(localized: "Light bar: \(color), while held")
            case .set:
                let color = resolvedLightColor.nearestName.lowercased()
                return String(localized: "Light bar: \(color), stays on")
            }
        case .controllerProfile:
            return resolvedProfileAction.displayName
        case .gameController:
            return controllerDisplayName(as: GameControllerControl.shownKind)
        }
    }

    /// A Virtual Controller output's name as one kind of controller names
    /// its control, for text about a running preset rather than the one on
    /// screen.
    func controllerDisplayName(as kind: VirtualGamepadKind) -> String {
        let amount = resolvedControllerAmount
        let ramp = resolvedControllerRamp
        let name = resolvedControllerControl.menuName(as: kind)
        return String(localized: "Controller: \(name)")
            + (amount < 1 ? " " + String(localized: "\(Int((amount * 100).rounded()))%") : "")
            + (ramp > 0 ? ", " + String(format: String(localized: "Ramp-up %.3g s"), locale: .current, ramp) : "")
    }

    var resolvedProfileAction: ControllerProfileAction { profileAction ?? .next }
    var resolvedControllerControl: GameControllerControl { controllerControl ?? .a }
    /// The amount of a stick or trigger as a fraction, 0.05 to 1. Always 1
    /// for a button.
    var resolvedControllerAmount: Float {
        guard resolvedControllerControl.isAnalog, let amount = controllerAmount else { return 1 }
        return Float(max(5, min(100, amount))) / 100
    }

    /// The ramp of a stick or trigger in seconds; 0 for none and always 0
    /// for a button. A row sets up to 5 (the editor, the text and the load
    /// clamp keep it there); a macro at a quarter of its speed stretches a
    /// step's to 20, as it does the step's waits and holds.
    var resolvedControllerRamp: Double {
        guard resolvedControllerControl.isAnalog, let ms = controllerRampMs, ms > 0 else { return 0 }
        return Double(min(ms, 20_000)) / 1000
    }

    /// The mouse speed of a stick control as a factor, 0.25 to 4.
    var resolvedControllerMouseSpeed: Float {
        Float(max(25, min(400, controllerMouseSpeed ?? 100))) / 100
    }

    /// The name written to the activity log: typed text, website
    /// addresses, app paths and Shortcut names are counted, not quoted,
    /// since a saved report goes wherever its owner sends it.
    var logName: String {
        switch type {
        case .typeText:
            return "Type Text (\((text ?? "").count) characters)"
        case .systemAction:
            guard let kind = systemActionKind else { return displayName }
            if kind.needsParameter, let t = text, !t.isEmpty { return "\(kind.displayName) (\(t.count) characters)" }
            return kind.displayName
        default:
            return displayName
        }
    }

    /// Serialize to original format: "key 26", "mbt 0", "mou 1 - 11", "whe 0 + 6", "whs 1 +"
    // MARK: Mouse defaults
    //
    // What the editor shows when a mouse field is unset: Main Click, and
    // vertical "Up" at speed 6. The engine and export read through these
    // too, so an output switched to a mouse type without touching its
    // pickers does what the row says instead of nothing.
    static let defaultMouseButton = 0
    static let defaultMouseAxis: MouseAxis = .vertical
    static let defaultMouseDirection: MouseDirection = .negative
    static let defaultMouseSpeed = 6
    static let defaultStepDistance = 10
    static let stepDistanceRange = 1...500
    /// Precision While Held's share of normal pointer speed, in percent.
    var resolvedPrecisionPercent: Int { min(max(speed ?? 25, 5), 90) }
    /// Save Pointer Spot and Return Pointer to Spot's spot, 1 to 3.
    var resolvedPointerSpot: Int { min(max(speed ?? 1, 1), 3) }
    /// A Mouse Motion Step's direction as one word: Up, Down, Left, Right,
    /// or a diagonal such as Up-Left.
    var stepDirectionName: String {
        let axis = resolvedMouseAxis, dir = resolvedMouseDirection
        guard axis == .horizontal, let v = stepVertical else { return dir.axisDirectionName(axis: axis) }
        switch (v, dir) {
        case (.negative, .negative): return String(localized: "Up-Left")
        case (.negative, .positive): return String(localized: "Up-Right")
        case (.positive, .negative): return String(localized: "Down-Left")
        case (.positive, .positive): return String(localized: "Down-Right")
        }
    }
    /// A Mouse Motion Step's move in points, x then y (y grows down).
    var stepDelta: (x: Int, y: Int) {
        let n = resolvedStepDistance
        let sign = resolvedMouseDirection == .positive ? 1 : -1
        if resolvedMouseAxis == .vertical { return (0, sign * n) }
        let v = stepVertical.map { $0 == .positive ? n : -n } ?? 0
        return (sign * n, v)
    }
    /// A Mouse Motion Step's distance in points, clamped.
    var resolvedStepDistance: Int {
        min(max(speed ?? Self.defaultStepDistance, Self.stepDistanceRange.lowerBound), Self.stepDistanceRange.upperBound)
    }

    var resolvedMouseButton: Int { mouseButtonIndex ?? Self.defaultMouseButton }
    var resolvedMouseAxis: MouseAxis { mouseAxis ?? Self.defaultMouseAxis }
    var resolvedMouseDirection: MouseDirection { mouseDirection ?? Self.defaultMouseDirection }

    /// A light bar output with no color set shows red, held.
    static let defaultLightColor = RGBLightColor(r: 255, g: 0, b: 0)
    var resolvedLightColor: RGBLightColor { lightColor ?? Self.defaultLightColor }
    var resolvedLightMode: LightOutputMode { lightMode ?? .whileHeld }

    /// Fill the fields the current type needs with the editor's defaults.
    /// Called whenever a row's output type changes.
    mutating func fillDefaultsForType() {
        switch type {
        case .key:
            // The key picker shows A with no key stored, and the row sent
            // nothing; it stores the A it shows.
            if keyCode == nil { keyCode = 4 }
        case .mouseButton:
            if mouseButtonIndex == nil { mouseButtonIndex = Self.defaultMouseButton }
        case .appAction:
            // Here it is a percent or a spot number, not a carried speed.
            speed = nil
        case .mouseMotion, .mouseWheel:
            if mouseAxis == nil { mouseAxis = Self.defaultMouseAxis }
            if mouseDirection == nil { mouseDirection = Self.defaultMouseDirection }
            // Kept in this type's own range: a 300 pt Step turned into Mouse
            // Motion ran at 300, six times the slider's top.
            speed = min(max(speed ?? Self.defaultMouseSpeed, 1), 50)
        case .mouseWheelStep:
            if mouseAxis == nil { mouseAxis = Self.defaultMouseAxis }
            if mouseDirection == nil { mouseDirection = Self.defaultMouseDirection }
        case .mouseStep:
            if mouseAxis == nil { mouseAxis = .horizontal }
            if mouseDirection == nil { mouseDirection = .positive }
            speed = min(max(speed ?? Self.defaultStepDistance, Self.stepDistanceRange.lowerBound), Self.stepDistanceRange.upperBound)
        case .lightBar:
            if lightColor == nil { lightColor = Self.defaultLightColor }
            if lightMode == nil { lightMode = .whileHeld }
        case .controllerProfile:
            if profileAction == nil { profileAction = .next }
        case .gameController:
            if controllerControl == nil { controllerControl = .a }
        default:
            break
        }
    }

    var serialized: String {
        switch type {
        case .key:
            return "key \(keyCode ?? 4)"
        case .mouseButton:
            return "mbt \(resolvedMouseButton)"
        case .mouseMotion:
            let a = resolvedMouseAxis.rawValue
            let d = resolvedMouseDirection.rawValue
            let s = speed ?? 6
            return "mou \(a) \(d) \(s)"
        case .mouseWheel:
            let a = resolvedMouseAxis.rawValue
            let d = resolvedMouseDirection.rawValue
            let s = speed ?? 6
            return "whe \(a) \(d) \(s)"
        case .mouseWheelStep:
            let a = resolvedMouseAxis.rawValue
            let d = resolvedMouseDirection.rawValue
            return "whs \(a) \(d)"
        case .mouseStep:
            let a = resolvedMouseAxis.rawValue
            let d = resolvedMouseDirection.rawValue
            if a == MouseAxis.horizontal.rawValue, let v = stepVertical { return "mst \(a) \(d) \(resolvedStepDistance) \(v.rawValue)" }
            return "mst \(a) \(d) \(resolvedStepDistance)"
        case .midiNote:
            return "mni \(midiNote ?? 60) \(midiVelocity ?? 100) \(midiChannel ?? 1)"
        case .midiCC:
            return "mcc \(midiCCNumber ?? 1) \(midiCCValue ?? 127) \(midiChannel ?? 1)"
        case .midiPitchBend:
            return "mpb \(midiChannel ?? 1)"
        case .midiProgramChange:
            return "mpc \(midiProgramNumber ?? 0) \(midiChannel ?? 1)"
        case .midiTransport:
            return "mtr \(midiTransport?.rawValue ?? "start")"
        case .typeText:
            // Percent-encode so the space-delimited token format survives
            // arbitrary text (including spaces and quotes).
            let encoded = (text ?? "").addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
            return "txt \(encoded)"
        case .appAction:
            let kind = (appActionKind ?? .togglePauseOutputs).rawValue
            if appActionKind == .activatePreset, let target = targetPresetID {
                return "app \(kind) \(target.uuidString)"
            }
            if [.holdPrecision, .savePointer, .returnPointer].contains(appActionKind), let n = speed {
                return "app \(kind) \(n)"
            }
            return "app \(kind)"
        case .absoluteVolume:
            return "avl"
        case .systemAction:
            let kind = (systemActionKind ?? .playPause).rawValue
            if let t = text, !t.isEmpty {
                let encoded = t.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
                return "sys \(kind) \(encoded)"
            }
            return "sys \(kind)"
        case .lightBar:
            // lit <held|set|rainbow> <r> <g> <b>
            let c = resolvedLightColor
            return "lit \(resolvedLightMode.rawValue) \(c.r) \(c.g) \(c.b)"
        case .controllerProfile:
            // cpf <next|prev|1|2|3>
            return "cpf \(resolvedProfileAction.rawValue)"
        case .gameController:
            // gcn <control> [amount] [s<mouse speed>] [r<ramp ms>]
            let amount = resolvedControllerAmount < 1 ? " \(Int((resolvedControllerAmount * 100).rounded()))" : ""
            let speed = controllerMouseSpeed.map { $0 == 100 ? "" : " s\($0)" } ?? ""
            let ramp = resolvedControllerRamp > 0 ? " r\(Int((resolvedControllerRamp * 1000).rounded()))" : ""
            return "gcn \(resolvedControllerControl.rawValue)\(amount)\(speed)\(ramp)"
        }
    }

    /// Parse from serialized format
    static func parse(_ string: String) -> OutputAction? {
        let parts = string.split(separator: " ").map(String.init)
        guard !parts.isEmpty else { return nil }

        switch parts[0] {
        case "key":
            guard parts.count >= 2, let code = Int(parts[1]) else { return nil }
            return OutputAction(type: .key, keyCode: code)
        case "mbt":
            guard parts.count >= 2, let btn = Int(parts[1]) else { return nil }
            return OutputAction(type: .mouseButton, mouseButtonIndex: btn)
        case "mou":
            guard parts.count >= 3,
                  let axisVal = Int(parts[1]),
                  let axis = MouseAxis(rawValue: axisVal) else { return nil }
            guard let dir = MouseDirection(rawValue: parts[2]) else { return nil }
            let spd = parts.count >= 4 ? Int(parts[3]) : nil
            return OutputAction(type: .mouseMotion, mouseAxis: axis, mouseDirection: dir, speed: spd)
        case "whe":
            guard parts.count >= 3,
                  let axisVal = Int(parts[1]),
                  let axis = MouseAxis(rawValue: axisVal) else { return nil }
            guard let dir = MouseDirection(rawValue: parts[2]) else { return nil }
            let spd = parts.count >= 4 ? Int(parts[3]) : nil
            return OutputAction(type: .mouseWheel, mouseAxis: axis, mouseDirection: dir, speed: spd)
        case "whs":
            guard parts.count >= 3,
                  let axisVal = Int(parts[1]),
                  let axis = MouseAxis(rawValue: axisVal) else { return nil }
            guard let dir = MouseDirection(rawValue: parts[2]) else { return nil }
            return OutputAction(type: .mouseWheelStep, mouseAxis: axis, mouseDirection: dir)
        case "mst":
            guard parts.count >= 3,
                  let axisVal = Int(parts[1]),
                  let axis = MouseAxis(rawValue: axisVal) else { return nil }
            guard let dir = MouseDirection(rawValue: parts[2]) else { return nil }
            let dist = parts.count >= 4 ? Int(parts[3]) : nil
            var step = OutputAction(type: .mouseStep, mouseAxis: axis, mouseDirection: dir, speed: dist)
            if axis == .horizontal, parts.count >= 5 { step.stepVertical = MouseDirection(rawValue: parts[4]) }
            return step
        case "mni":
            // mni <note> <velocity> <channel>
            guard parts.count >= 4,
                  let note = Int(parts[1]),
                  let vel = Int(parts[2]),
                  let ch = Int(parts[3]) else { return nil }
            return OutputAction(type: .midiNote, midiNote: note, midiVelocity: vel, midiChannel: ch)
        case "mcc":
            // mcc <ccNumber> <ccValue> <channel>
            guard parts.count >= 4,
                  let cc = Int(parts[1]),
                  let val = Int(parts[2]),
                  let ch = Int(parts[3]) else { return nil }
            return OutputAction(type: .midiCC, midiCCNumber: cc, midiCCValue: val, midiChannel: ch)
        case "mpb":
            // mpb <channel>
            guard parts.count >= 2, let ch = Int(parts[1]) else { return nil }
            return OutputAction(type: .midiPitchBend, midiChannel: ch)
        case "mpc":
            // mpc <program> <channel>
            guard parts.count >= 3,
                  let prog = Int(parts[1]),
                  let ch = Int(parts[2]) else { return nil }
            return OutputAction(type: .midiProgramChange, midiChannel: ch, midiProgramNumber: prog)
        case "mtr":
            // mtr <start|stop|continue>
            guard parts.count >= 2 else { return nil }
            guard let t = MIDITransport(rawValue: parts[1]) else { return nil }
            return OutputAction(type: .midiTransport, midiTransport: t)
        case "avl":
            return OutputAction(type: .absoluteVolume)
        case "sys":
            guard parts.count >= 2, let kind = SystemActionKind(rawValue: parts[1]) else { return nil }
            let param = parts.count >= 3 ? parts[2].removingPercentEncoding : nil
            return OutputAction(type: .systemAction, text: param, systemActionKind: kind)
        case "lit":
            // lit <held|set|rainbow> [<r> <g> <b>]
            let mode: LightOutputMode
            if parts.count >= 2 {
                guard let read = LightOutputMode(rawValue: parts[1]) else { return nil }
                mode = read
            } else {
                mode = .whileHeld
            }
            var color = OutputAction.defaultLightColor
            if parts.count >= 5, let r = Int(parts[2]), let g = Int(parts[3]), let b = Int(parts[4]) {
                color = RGBLightColor(r: UInt8(clamping: r), g: UInt8(clamping: g), b: UInt8(clamping: b))
            }
            return OutputAction(type: .lightBar, lightColor: color, lightMode: mode)
        case "cpf":
            let action: ControllerProfileAction
            if parts.count >= 2 {
                guard let read = ControllerProfileAction(rawValue: parts[1]) else { return nil }
                action = read
            } else {
                action = .next
            }
            return OutputAction(type: .controllerProfile, profileAction: action)
        case "gcn":
            let control: GameControllerControl
            if parts.count >= 2 {
                guard let read = GameControllerControl(rawValue: parts[1]) else { return nil }
                control = read
            } else {
                control = .a
            }
            var out = OutputAction(type: .gameController, controllerControl: control)
            for part in parts.dropFirst(2) where control.isAnalog {
                if part.hasPrefix("s"), let speed = Int(part.dropFirst()), (25...400).contains(speed), speed != 100 {
                    out.controllerMouseSpeed = speed
                } else if part.hasPrefix("r"), let ms = Int(part.dropFirst()), (25...5000).contains(ms) {
                    out.controllerRampMs = ms
                } else if let amount = Int(part), (5..<100).contains(amount) {
                    out.controllerAmount = amount
                }
            }
            return out
        case "txt":
            // txt <percent-encoded text>
            let decoded = parts.count >= 2 ? (parts[1].removingPercentEncoding ?? "") : ""
            return OutputAction(type: .typeText, text: decoded)
        case "app":
            // app <kind> [<target preset uuid>]
            guard parts.count >= 2, let kind = AppActionKind(rawValue: parts[1]) else { return nil }
            let target = parts.count >= 3 ? UUID(uuidString: parts[2]) : nil
            let number = parts.count >= 3 && [.holdPrecision, .savePointer, .returnPointer].contains(kind) ? Int(parts[2]) : nil
            var action = OutputAction(type: .appAction, appActionKind: kind, targetPresetID: target)
            action.speed = number
            return action
        default:
            return nil
        }
    }

    // Custom coding to handle UUID stability. Every stored property must be
    // listed: a property left out of a hand-written key set is silently
    // never written, and `clickX` / `clickY` were exactly that, so a click
    // parked on a screen point was shown in the row and lost on relaunch.
    enum CodingKeys: String, CodingKey, CaseIterable {
        case id, type, keyCode, mouseButtonIndex, clickX, clickY, mouseAxis, mouseDirection, speed
        case midiNote, midiVelocity, midiCCNumber, midiCCValue, midiChannel
        case midiProgramNumber, midiTransport
        case text
        case appActionKind, targetPresetID
        case systemActionKind
        case lightColor, lightMode
        case profileAction
        case controllerControl, controllerAmount, controllerMouseSpeed, controllerRampMs
        case stepVertical
        case velocityFromInput
    }
}

// MARK: - Macro text

extension OutputAction {
    /// The words the macro text (MacroText) calls each System Function by:
    /// the English name lowercased with its slashes and parentheses
    /// dropped, plus `apps`, the macOS 26 name of Launchpad. The first
    /// word for a kind is the one the writer uses. English in every
    /// language, so a macro reads the same everywhere.
    static let macroTextSystemWords: [(word: String, kind: SystemActionKind)] = [
        ("volume up", .volumeUp), ("volume down", .volumeDown), ("mute", .muteToggle),
        ("play pause", .playPause), ("next track", .nextTrack), ("previous track", .previousTrack),
        ("brightness up", .brightnessUp), ("brightness down", .brightnessDown),
        ("keyboard brightness up", .keyboardBrightnessUp), ("keyboard brightness down", .keyboardBrightnessDown),
        ("start dictation", .startDictation), ("speak selection", .speakSelection),
        ("accessibility keyboard", .accessibilityKeyboard),
        ("voiceover", .voiceOver),
        ("hover text", .hoverText),
        ("hover typing", .hoverTyping),
        ("increase contrast", .increaseContrast),
        ("reduce transparency", .reduceTransparency),
        ("reduce motion", .reduceMotion),
        ("smart invert", .smartInvert),
        ("classic invert", .classicInvert),
        ("color filters", .colorFilters),
        ("vehicle motion cues", .motionCues),
        ("audio descriptions", .audioDescriptions),
        ("voice control", .voiceControl),
        ("switch control", .switchControl),
        ("head pointer", .headPointer),
        ("mouse keys", .mouseKeys),
        ("sticky keys", .stickyKeys),
        ("slow keys", .slowKeys),
        ("full keyboard access", .fullKeyboardAccess),
        ("alternate pointer actions", .alternatePointer),
        ("live captions", .liveCaptions),
        ("mono audio", .monoAudio),
        ("background sounds", .backgroundSounds),
        ("closed captions and sdh", .captions),
        ("live speech", .liveSpeech),
        ("zoom toggle", .zoomToggle), ("zoom in", .zoomIn), ("zoom out", .zoomOut),
        ("mission control", .missionControl), ("launchpad", .launchpad), ("apps", .launchpad),
        ("spotlight", .spotlight), ("lock screen", .lockScreen), ("screenshot menu", .screenshotMenu),
        ("run shortcut", .runShortcut), ("open app", .openApp), ("open url", .openURL),
        ("mute microphone", .microphoneToggle), ("microphone on while held", .microphoneOnWhileHeld),
        ("microphone muted while held", .microphoneMutedWhileHeld),
    ]

    /// The System Function a macro text phrase names, in any case, or nil.
    static func macroTextSystemKind(forWord word: String) -> SystemActionKind? {
        let w = word.lowercased().trimmingCharacters(in: .whitespaces)
        return macroTextSystemWords.first { $0.word == w }?.kind
    }

    /// The phrase the macro text writes a System Function as.
    static func macroTextSystemWord(for kind: SystemActionKind) -> String {
        macroTextSystemWords.first { $0.kind == kind }?.word ?? kind.rawValue
    }

    /// Text inside the macro text's quotes: two quotes stand for one.
    static func macroTextQuoted(_ text: String) -> String {
        "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    /// Whether a text fits on one macro text line. One with a line break
    /// is written as the step's JSON instead.
    private static func fitsMacroTextLine(_ text: String) -> Bool {
        !text.unicodeScalars.contains { [0x0A, 0x0D, 0x85, 0x2028, 0x2029].contains($0.value) }
    }

    /// The macro text's words for this output: a key's name, a click, a
    /// scroll direction, `type "..."`, or a System Function and its
    /// quoted parameter. nil for an output the text has no words for (a
    /// click parked on a point, a light bar color, MIDI, an app action, a
    /// controller profile, the volume fader, continuous mouse motion or
    /// wheel, a text with a line break), which is written as `step {json}`.
    var macroTextWords: String? {
        switch type {
        case .key:
            guard let code = keyCode else { return nil }
            return KeyCodeMap.textWord(for: code) ?? "key \(code)"
        case .mouseButton:
            guard clickX == nil, clickY == nil else { return nil }
            switch resolvedMouseButton {
            case 0: return "click"
            case 1: return "right click"
            case 2: return "middle click"
            default: return "mouse \(resolvedMouseButton)"
            }
        case .mouseWheelStep:
            switch (resolvedMouseAxis, resolvedMouseDirection) {
            case (.vertical, .negative): return "scroll up"
            case (.vertical, .positive): return "scroll down"
            case (.horizontal, .negative): return "scroll left"
            case (.horizontal, .positive): return "scroll right"
            }
        case .mouseStep:
            let n = resolvedStepDistance
            let h = resolvedMouseDirection == .negative ? "left" : "right"
            switch (resolvedMouseAxis, resolvedMouseDirection, stepVertical) {
            case (.vertical, .negative, _): return "nudge up \(n)"
            case (.vertical, .positive, _): return "nudge down \(n)"
            case (.horizontal, _, .negative?): return "nudge up-\(h) \(n)"
            case (.horizontal, _, .positive?): return "nudge down-\(h) \(n)"
            case (.horizontal, _, nil): return "nudge \(h) \(n)"
            }
        case .typeText:
            let t = text ?? ""
            guard Self.fitsMacroTextLine(t) else { return nil }
            return "type " + Self.macroTextQuoted(t)
        case .systemAction:
            guard let kind = systemActionKind else { return nil }
            let word = Self.macroTextSystemWord(for: kind)
            let t = text ?? ""
            if kind.needsParameter {
                guard Self.fitsMacroTextLine(t) else { return nil }
                return word + " " + Self.macroTextQuoted(t)
            }
            // A parameter on a kind that takes none would be lost in words.
            return t.isEmpty ? word : nil
        case .gameController:
            // A part push says how far, controller left stick up 50%, and
            // a Ramp-up how long: controller rt ramp 500ms.
            var words = "controller " + resolvedControllerControl.macroWords(as: GameControllerControl.shownKind)
            if resolvedControllerAmount < 1 { words += " \(Int((resolvedControllerAmount * 100).rounded()))%" }
            if resolvedControllerRamp > 0 { words += " ramp \(Int((resolvedControllerRamp * 1000).rounded()))ms" }
            return words
        default:
            return nil
        }
    }

    /// What a macro's Release step matches against an earlier Hold down
    /// step: the action, whatever amount a stick or trigger was held at,
    /// so `release controller left stick up` lets go of one held at 50%.
    var holdIdentity: String {
        guard type == .gameController, controllerAmount != nil || controllerRampMs != nil else { return serialized }
        var whole = self
        whole.controllerAmount = nil
        whole.controllerRampMs = nil
        return whole.serialized
    }

    /// The output a macro text verb and its arguments name: `click`,
    /// `right click`, `middle click`, `mouse` with a button number, `key`
    /// with a code, `scroll` with a direction, `type` with its text, or a
    /// System Function phrase with its quoted parameter when it takes
    /// one. Keys by name are read by MacroText, which also handles the
    /// modifiers. nil when the words name nothing.
    static func fromMacroText(verb: String, args: [String]) -> OutputAction? {
        let v = verb.lowercased().trimmingCharacters(in: .whitespaces)
        switch v {
        case "controller":
            guard let control = args.first.flatMap({ GameControllerControl(rawValue: $0) }) else { return nil }
            var out = OutputAction(type: .gameController, controllerControl: control)
            // How far, for a stick or trigger: 5 to 100, all the way unsaid;
            // and its Ramp-up, written r and milliseconds.
            for arg in args.dropFirst() where control.isAnalog {
                if arg.hasPrefix("r"), let ms = Int(arg.dropFirst()), (25...5000).contains(ms) {
                    out.controllerRampMs = ms
                } else if let amount = Int(arg) {
                    let held = max(5, min(100, amount))
                    out.controllerAmount = held >= 100 ? nil : held
                }
            }
            return out
        case "click", "left click":
            return OutputAction(type: .mouseButton, mouseButtonIndex: 0)
        case "right click":
            return OutputAction(type: .mouseButton, mouseButtonIndex: 1)
        case "middle click":
            return OutputAction(type: .mouseButton, mouseButtonIndex: 2)
        case "mouse":
            guard let n = args.first.flatMap({ Int($0) }), (0...31).contains(n) else { return nil }
            return OutputAction(type: .mouseButton, mouseButtonIndex: n)
        case "key":
            guard let n = args.first.flatMap({ Int($0) }), (0...0xFFFF).contains(n) else { return nil }
            return OutputAction(type: .key, keyCode: n)
        case "scroll":
            let axisAndDirection: (MouseAxis, MouseDirection)
            switch args.first?.lowercased() {
            case "up": axisAndDirection = (.vertical, .negative)
            case "down": axisAndDirection = (.vertical, .positive)
            case "left": axisAndDirection = (.horizontal, .negative)
            case "right": axisAndDirection = (.horizontal, .positive)
            default: return nil
            }
            return OutputAction(type: .mouseWheelStep, mouseAxis: axisAndDirection.0, mouseDirection: axisAndDirection.1)
        case "nudge":
            let move: (MouseAxis, MouseDirection, MouseDirection?)
            switch args.first?.lowercased() {
            case "up": move = (.vertical, .negative, nil)
            case "down": move = (.vertical, .positive, nil)
            case "left": move = (.horizontal, .negative, nil)
            case "right": move = (.horizontal, .positive, nil)
            case "up-left": move = (.horizontal, .negative, .negative)
            case "up-right": move = (.horizontal, .positive, .negative)
            case "down-left": move = (.horizontal, .negative, .positive)
            case "down-right": move = (.horizontal, .positive, .positive)
            default: return nil
            }
            let dist = args.count >= 2 ? Int(args[1]) : nil
            var step = OutputAction(type: .mouseStep, mouseAxis: move.0, mouseDirection: move.1,
                                    speed: dist.map { min(max($0, stepDistanceRange.lowerBound), stepDistanceRange.upperBound) })
            step.stepVertical = move.2
            return step
        case "type":
            guard let t = args.first else { return nil }
            return OutputAction(type: .typeText, text: t)
        default:
            guard let kind = macroTextSystemKind(forWord: v) else { return nil }
            if kind.needsParameter {
                guard let t = args.first else { return nil }
                return OutputAction(type: .systemAction, text: t, systemActionKind: kind)
            }
            return OutputAction(type: .systemAction, systemActionKind: kind)
        }
    }
}

/// What a Controller Profile output does to a PlayStation Access
/// controller's active profile.
/// One control of the virtual game controller: its buttons, the four ways
/// of the D-pad and of each stick, and the two triggers. A stick direction
/// or a trigger takes an amount, so an analog input moves it as far as the
/// input is pushed; from a button or a key it goes all the way.
enum GameControllerControl: String, Codable, CaseIterable, Identifiable {
    case a, b, x, y
    case leftShoulder = "lb", rightShoulder = "rb", leftTrigger = "lt", rightTrigger = "rt"
    case view, menu, guide, share
    case leftStickClick = "ls", rightStickClick = "rs"
    case dpadUp = "du", dpadDown = "dd", dpadLeft = "dl", dpadRight = "dr"
    case leftStickUp = "lsu", leftStickDown = "lsd", leftStickLeft = "lsl", leftStickRight = "lsr"
    case rightStickUp = "rsu", rightStickDown = "rsd", rightStickLeft = "rsl", rightStickRight = "rsr"

    var id: String { rawValue }

    static let buttons: [GameControllerControl] = [.a, .b, .x, .y, .leftShoulder, .rightShoulder, .leftTrigger, .rightTrigger,
                                                   .view, .menu, .guide, .share, .leftStickClick, .rightStickClick]
    static let dpad: [GameControllerControl] = [.dpadUp, .dpadDown, .dpadLeft, .dpadRight]
    static let leftStick: [GameControllerControl] = [.leftStickUp, .leftStickDown, .leftStickLeft, .leftStickRight]
    static let rightStick: [GameControllerControl] = [.rightStickUp, .rightStickDown, .rightStickLeft, .rightStickRight]

    /// The kind of controller the preset on screen sends, which names its
    /// controls: A on an Xbox controller is Cross on a PlayStation one.
    /// Set by the view showing a preset, and by anything that puts a
    /// preset into words, before it asks for a name.
    nonisolated(unsafe) static var shownKind: VirtualGamepadKind = .xbox

    /// The name in the editor's menu, for the kind on screen.
    var menuName: String { menuName(as: Self.shownKind) }

    /// The name on one kind of controller. The controls sit in the same
    /// places on every kind, so a row keeps its control when the kind
    /// changes.
    func menuName(as kind: VirtualGamepadKind) -> String {
        if kind == .switchPro { return nintendoMenuName }
        guard kind.isPlayStation else { return xboxMenuName }
        switch self {
        case .a: return String(localized: "Cross")
        case .b: return String(localized: "Circle")
        case .x: return String(localized: "Square")
        case .y: return String(localized: "Triangle")
        case .leftShoulder: return "L1"
        case .rightShoulder: return "R1"
        case .leftTrigger: return "L2"
        case .rightTrigger: return "R2"
        // The names the app gives the same button on a real pad.
        case .view: return kind == .dualShock4 ? String(localized: "ps.share", defaultValue: "Share")
            : String(localized: "ps.create", defaultValue: "Create")
        case .menu: return "Options"
        case .guide: return String(localized: "PS button")
        case .share: return String(localized: "Touchpad press")
        default: return xboxMenuName
        }
    }

    /// A Switch Pro Controller's names, by position: the bottom button is
    /// B there, the right one A.
    private var nintendoMenuName: String {
        switch self {
        case .a: return "B"
        case .b: return "A"
        case .x: return "Y"
        case .y: return "X"
        case .leftShoulder: return "L"
        case .rightShoulder: return "R"
        case .leftTrigger: return "ZL"
        case .rightTrigger: return "ZR"
        case .view: return String(localized: "Minus")
        case .menu: return String(localized: "Plus")
        case .guide: return ButtonNames.homeButton
        case .share: return String(localized: "Capture")
        default: return xboxMenuName
        }
    }

    private var xboxMenuName: String {
        switch self {
        case .a: return "A"
        case .b: return "B"
        case .x: return "X"
        case .y: return "Y"
        case .leftShoulder: return "LB"
        case .rightShoulder: return "RB"
        case .leftTrigger: return "LT"
        case .rightTrigger: return "RT"
        case .view: return String(localized: "View")
        case .menu: return String(localized: "Menu")
        case .guide: return String(localized: "Xbox button")
        case .share: return String(localized: "Share")
        case .leftStickClick: return String(localized: "Left stick press")
        case .rightStickClick: return String(localized: "Right stick press")
        case .dpadUp: return String(localized: "D-pad up")
        case .dpadDown: return String(localized: "D-pad down")
        case .dpadLeft: return String(localized: "D-pad left")
        case .dpadRight: return String(localized: "D-pad right")
        // A stick's name and an arrow: the same in every language.
        case .leftStickUp: return String(localized: "Left stick") + " \u{2191}"
        case .leftStickDown: return String(localized: "Left stick") + " \u{2193}"
        case .leftStickLeft: return String(localized: "Left stick") + " \u{2190}"
        case .leftStickRight: return String(localized: "Left stick") + " \u{2192}"
        case .rightStickUp: return String(localized: "Right stick") + " \u{2191}"
        case .rightStickDown: return String(localized: "Right stick") + " \u{2193}"
        case .rightStickLeft: return String(localized: "Right stick") + " \u{2190}"
        case .rightStickRight: return String(localized: "Right stick") + " \u{2192}"
        }
    }

    var displayName: String {
        let name = menuName
        return String(localized: "Controller: \(name)")
    }

    /// The control in the macro text as a PlayStation controller names it,
    /// where that differs: `controller cross` is `controller a`.
    var playStationMacroWords: String? {
        switch self {
        case .a: return "cross"
        case .b: return "circle"
        case .x: return "square"
        case .y: return "triangle"
        case .leftShoulder: return "l1"
        case .rightShoulder: return "r1"
        case .leftTrigger: return "l2"
        case .rightTrigger: return "r2"
        case .view: return "create"
        case .menu: return "options"
        case .guide: return "ps"
        case .share: return "touchpad"
        default: return nil
        }
    }

    /// The words the macro text is written in for a kind of controller.
    func macroWords(as kind: VirtualGamepadKind) -> String {
        kind.isPlayStation ? (playStationMacroWords ?? macroWords) : macroWords
    }

    /// True for a stick direction or a trigger, which can be pushed part
    /// of the way.
    var isAnalog: Bool {
        switch self {
        case .a, .b, .x, .y, .leftShoulder, .rightShoulder, .view, .menu, .guide, .share,
             .leftStickClick, .rightStickClick, .dpadUp, .dpadDown, .dpadLeft, .dpadRight: return false
        default: return true
        }
    }

    /// The control in the macro text, after the word `controller`.
    var macroWords: String {
        switch self {
        case .a: return "a"
        case .b: return "b"
        case .x: return "x"
        case .y: return "y"
        case .leftShoulder: return "lb"
        case .rightShoulder: return "rb"
        case .leftTrigger: return "lt"
        case .rightTrigger: return "rt"
        case .view: return "view"
        case .menu: return "menu"
        case .guide: return "home"
        case .share: return "share"
        case .leftStickClick: return "left stick press"
        case .rightStickClick: return "right stick press"
        case .dpadUp: return "dpad up"
        case .dpadDown: return "dpad down"
        case .dpadLeft: return "dpad left"
        case .dpadRight: return "dpad right"
        case .leftStickUp: return "left stick up"
        case .leftStickDown: return "left stick down"
        case .leftStickLeft: return "left stick left"
        case .leftStickRight: return "left stick right"
        case .rightStickUp: return "right stick up"
        case .rightStickDown: return "right stick down"
        case .rightStickLeft: return "right stick left"
        case .rightStickRight: return "right stick right"
        }
    }

    /// The control the words after `controller` name, and how many words
    /// that took: the longest run that names one.
    static func fromMacroWords(_ words: [String]) -> (control: GameControllerControl, count: Int)? {
        for count in stride(from: min(3, words.count), through: 1, by: -1) {
            let phrase = words.prefix(count).joined(separator: " ").lowercased()
            // Either controller's words name a control, whatever kind the
            // preset sends.
            if let control = allCases.first(where: { $0.macroWords == phrase || $0.playStationMacroWords == phrase }) {
                return (control, count)
            }
        }
        return nil
    }

    /// How far, read from a macro text word after a stick or trigger: `50%`
    /// is 50. Nil for any other word.
    static func macroAmount(_ word: String) -> Int? {
        guard word.hasSuffix("%"), let amount = Int(word.dropLast()), (1...100).contains(amount) else { return nil }
        return amount
    }

    /// The other way on the same stick or D-pad axis, for a stick row set
    /// to both ways. A button has none.
    var opposite: GameControllerControl {
        switch self {
        case .dpadUp: return .dpadDown
        case .dpadDown: return .dpadUp
        case .dpadLeft: return .dpadRight
        case .dpadRight: return .dpadLeft
        case .leftStickUp: return .leftStickDown
        case .leftStickDown: return .leftStickUp
        case .leftStickLeft: return .leftStickRight
        case .leftStickRight: return .leftStickLeft
        case .rightStickUp: return .rightStickDown
        case .rightStickDown: return .rightStickUp
        case .rightStickLeft: return .rightStickRight
        case .rightStickRight: return .rightStickLeft
        default: return self
        }
    }
}

enum ControllerProfileAction: String, Codable, CaseIterable, Identifiable {
    case next = "next"
    case previous = "prev"
    case first = "1"
    case second = "2"
    case third = "3"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .next: return String(localized: "Controller profile: next")
        case .previous: return String(localized: "Controller profile: previous")
        case .first: return String(localized: "Controller profile 1")
        case .second: return String(localized: "Controller profile 2")
        case .third: return String(localized: "Controller profile 3")
        }
    }

    /// The short name in the editor's menu.
    var menuName: String {
        switch self {
        case .next: return String(localized: "Next")
        case .previous: return String(localized: "Previous")
        case .first: return String(localized: "Profile 1")
        case .second: return String(localized: "Profile 2")
        case .third: return String(localized: "Profile 3")
        }
    }

    /// The profile to make active, from the one active now (1...3).
    func target(from active: Int) -> Int {
        switch self {
        case .next: return active >= 3 || active < 1 ? 1 : active + 1
        case .previous: return active <= 1 ? 3 : active - 1
        case .first: return 1
        case .second: return 2
        case .third: return 3
        }
    }
}
