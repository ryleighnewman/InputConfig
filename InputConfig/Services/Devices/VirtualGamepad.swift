import Foundation
import GameController
import IOKit
import IOKit.hid
import Security

/// What a virtual controller is showing: every control an Xbox Series pad
/// reports over Bluetooth. Sticks run -1 to 1 with up and right positive,
/// triggers 0 to 1.
struct VirtualGamepadState: Equatable, Sendable {
    struct Buttons: OptionSet, Sendable {
        let rawValue: UInt16
        static let a = Buttons(rawValue: 1 << 0)
        static let b = Buttons(rawValue: 1 << 1)
        static let x = Buttons(rawValue: 1 << 2)
        static let y = Buttons(rawValue: 1 << 3)
        static let leftShoulder = Buttons(rawValue: 1 << 4)
        static let rightShoulder = Buttons(rawValue: 1 << 5)
        static let view = Buttons(rawValue: 1 << 6)
        static let menu = Buttons(rawValue: 1 << 7)
        static let leftStick = Buttons(rawValue: 1 << 8)
        static let rightStick = Buttons(rawValue: 1 << 9)
        static let share = Buttons(rawValue: 1 << 10)
        static let guide = Buttons(rawValue: 1 << 11)
        static let dpadUp = Buttons(rawValue: 1 << 12)
        static let dpadDown = Buttons(rawValue: 1 << 13)
        static let dpadLeft = Buttons(rawValue: 1 << 14)
        static let dpadRight = Buttons(rawValue: 1 << 15)
    }

    var buttons: Buttons = []
    var leftX: Float = 0
    var leftY: Float = 0
    var rightX: Float = 0
    var rightY: Float = 0
    var leftTrigger: Float = 0
    var rightTrigger: Float = 0
    /// A real pad's motion passed through, for the PlayStation kind:
    /// turning in radians a second and acceleration in g (gravity
    /// included), on GameController's axes for that pad. nil is a pad
    /// lying still.
    var motion: VirtualMotion?
    /// The touchpad's two finger slots, 0 to 1 across from the left and
    /// down from the top, nil (or missing) for a slot with no finger, for
    /// the PlayStation kind.
    var touches: [SIMD2<Float>?] = []
}

/// Motion a virtual PlayStation controller passes on from a real pad.
struct VirtualMotion: Equatable, Sendable {
    var rotation: SIMD3<Float>
    var acceleration: SIMD3<Float>
}

/// The reports of an Xbox Series controller over Bluetooth (045E:0B13),
/// the identity the virtual controller takes. macOS reads a controller it
/// knows by vendor and product, and this is one of the few it also reads
/// when the device is created in software: its entry in
/// AppleGameControllerPersonality carries GCIOMatchVirtual. The layout is
/// the real pad's, the same one `XboxBluetoothLayout` decodes.
///
/// Report 0x01, 16 bytes after the ID: left stick X and Y, right stick X
/// and Y (little endian, 0 left or up, 0x8000 rest, 65535 right or down),
/// LT and RT in 10 bits each, the hat (1 north, clockwise to 8, 0 rest),
/// 15 button bits, then Share. Report 0x02, 1 byte: the Xbox button as
/// System Main Menu, where GameController reads Home. Report 0x03, output,
/// 8 bytes: the rumble a game asks for.
///
/// The same state also goes out in the form an Xbox controller uses on a
/// cable (reports 0x20, 0x07 and output 0x09 on a vendor page). SDL 3 tells
/// a Bluetooth Xbox pad from a wired one by the device's connection type,
/// which macOS sets to "Virtual" for every device an app makes, so SDL 3
/// reads this controller as wired and takes every report as a wired packet.
/// GameController and SDL 2 read the Bluetooth reports and skip these.
enum VirtualGamepadReport {
    static let vendorID = 0x045E
    static let productID = 0x0B13
    static let inputReportID: UInt8 = 0x01
    static let guideReportID: UInt8 = 0x02
    static let rumbleReportID: UInt8 = 0x03
    /// Report 0x01 with its ID.
    static let inputLength = 17
    /// Report 0x03 with its ID.
    static let rumbleLength = 9
    /// The wired form: the state, the Xbox button and the rumble, each
    /// with its ID, which is also the packet's command.
    static let wiredStateReportID: UInt8 = 0x20
    static let wiredGuideReportID: UInt8 = 0x07
    static let wiredRumbleReportID: UInt8 = 0x09
    static let wiredStateLength = 22
    static let wiredGuideLength = 6
    static let wiredRumbleLength = 13
    /// The longest input report, with its ID.
    static let longestInput = wiredStateLength

    static let descriptor: [UInt8] = [
        0x05, 0x01,                     // Usage Page (Generic Desktop)
        0x09, 0x05,                     // Usage (Gamepad)
        0xA1, 0x01,                     // Collection (Application)
        0x85, 0x01,                     //   Report ID 1
        0x09, 0x01, 0xA1, 0x00,         //   Pointer, Collection (Physical): left stick
        0x09, 0x30, 0x09, 0x31,         //     X, Y
        0x15, 0x00, 0x27, 0xFF, 0xFF, 0x00, 0x00,   // 0 to 65535
        0x95, 0x02, 0x75, 0x10, 0x81, 0x02,         // two 16 bit values
        0xC0,
        0x09, 0x01, 0xA1, 0x00,         //   Pointer, Collection (Physical): right stick
        0x09, 0x32, 0x09, 0x35,         //     Z, Rz
        0x15, 0x00, 0x27, 0xFF, 0xFF, 0x00, 0x00,
        0x95, 0x02, 0x75, 0x10, 0x81, 0x02,
        0xC0,
        0x05, 0x02, 0x09, 0xC5,         //   Simulation, Brake: left trigger
        0x15, 0x00, 0x26, 0xFF, 0x03, 0x95, 0x01, 0x75, 0x0A, 0x81, 0x02,   // 10 bits
        0x15, 0x00, 0x25, 0x00, 0x75, 0x06, 0x95, 0x01, 0x81, 0x03,         // 6 bits unused
        0x05, 0x02, 0x09, 0xC4,         //   Simulation, Accelerator: right trigger
        0x15, 0x00, 0x26, 0xFF, 0x03, 0x95, 0x01, 0x75, 0x0A, 0x81, 0x02,
        0x15, 0x00, 0x25, 0x00, 0x75, 0x06, 0x95, 0x01, 0x81, 0x03,
        0x05, 0x01, 0x09, 0x39,         //   Hat switch
        0x15, 0x01, 0x25, 0x08, 0x35, 0x00, 0x46, 0x3B, 0x01, 0x66, 0x14, 0x00,
        0x75, 0x04, 0x95, 0x01, 0x81, 0x42,
        0x75, 0x04, 0x95, 0x01, 0x15, 0x00, 0x25, 0x00, 0x35, 0x00, 0x45, 0x00, 0x65, 0x00, 0x81, 0x03,
        0x05, 0x09, 0x19, 0x01, 0x29, 0x0F,         //   Buttons 1 to 15
        0x15, 0x00, 0x25, 0x01, 0x75, 0x01, 0x95, 0x0F, 0x81, 0x02,
        0x15, 0x00, 0x25, 0x00, 0x75, 0x01, 0x95, 0x01, 0x81, 0x03,
        0x05, 0x0C, 0x0A, 0xB2, 0x00,   //   Consumer, Record: Share
        0x15, 0x00, 0x25, 0x01, 0x95, 0x01, 0x75, 0x01, 0x81, 0x02,
        0x15, 0x00, 0x25, 0x00, 0x75, 0x07, 0x95, 0x01, 0x81, 0x03,
        0x05, 0x01, 0x09, 0x80,         //   System Control
        0x85, 0x02,                     //   Report ID 2
        0xA1, 0x00,
        0x09, 0x85,                     //     System Main Menu: the Xbox button
        0x15, 0x00, 0x25, 0x01, 0x95, 0x01, 0x75, 0x01, 0x81, 0x02,
        0x15, 0x00, 0x25, 0x00, 0x75, 0x07, 0x95, 0x01, 0x81, 0x03,
        0xC0,
        0x05, 0x0F, 0x09, 0x21,         //   Physical Interface, Set Effect Report
        0x85, 0x03,                     //   Report ID 3
        0xA1, 0x02,
        0x09, 0x97,                     //     Enable Actuators
        0x15, 0x00, 0x25, 0x01, 0x75, 0x04, 0x95, 0x01, 0x91, 0x02,
        0x15, 0x00, 0x25, 0x00, 0x75, 0x04, 0x95, 0x01, 0x91, 0x03,
        0x09, 0x70,                     //     Magnitude, four motors
        0x15, 0x00, 0x25, 0x64, 0x75, 0x08, 0x95, 0x04, 0x91, 0x02,
        0x09, 0x50,                     //     Duration
        0x66, 0x01, 0x10, 0x55, 0x0E, 0x15, 0x00, 0x26, 0xFF, 0x00, 0x75, 0x08, 0x95, 0x01, 0x91, 0x02,
        0x09, 0xA7,                     //     Start Delay
        0x15, 0x00, 0x26, 0xFF, 0x00, 0x75, 0x08, 0x95, 0x01, 0x91, 0x02,
        0x65, 0x00, 0x55, 0x00,
        0x09, 0x7C,                     //     Loop Count
        0x15, 0x00, 0x26, 0xFF, 0x00, 0x75, 0x08, 0x95, 0x01, 0x91, 0x02,
        0xC0,
        0x85, 0x04,                     //   Report ID 4
        0x05, 0x06, 0x09, 0x20,         //   Generic Device Controls, Battery Strength
        0x15, 0x00, 0x26, 0xFF, 0x00, 0x75, 0x08, 0x95, 0x01, 0x81, 0x02,
        0x06, 0x00, 0xFF,               //   Vendor page: the wired form
        0x85, 0x20, 0x09, 0x20,         //   Report ID 0x20: the state, 21 bytes
        0x15, 0x00, 0x26, 0xFF, 0x00, 0x75, 0x08, 0x95, 0x15, 0x81, 0x02,
        0x85, 0x07, 0x09, 0x21,         //   Report ID 0x07: the Xbox button, 5 bytes
        0x95, 0x05, 0x81, 0x02,
        0x85, 0x09, 0x09, 0x22,         //   Report ID 0x09, output: rumble, 12 bytes
        0x95, 0x0C, 0x91, 0x02,
        0xC0,
    ]

    /// A stick value as the report carries it. `inverted` for Y: the report
    /// counts down the screen, the state counts up.
    static func stick(_ value: Float, inverted: Bool = false) -> UInt16 {
        let v = value.isFinite ? max(-1, min(1, inverted ? -value : value)) : 0
        return UInt16(max(0, min(65535, (Double(v) * 32767.5 + 32768).rounded(.down))))
    }

    /// The part of each stick's travel macOS cuts out of the middle of an
    /// Xbox controller before a game reads it: nothing inside it, and the
    /// rest stretched over the whole range (7849 and 8689 of 32767, read
    /// back through GameController). A real stick needs that, as it never
    /// rests at exactly zero. This one does, so the cut would only lose
    /// the start of every push: half the way would read as a third, and a
    /// fifth of the way as nothing.
    static let leftStickDeadzone: Float = 7849.0 / 32767
    static let rightStickDeadzone: Float = 8689.0 / 32767

    /// A stick position moved out past that cut, so a game reads the
    /// position asked for: half the way reads as half the way. The middle
    /// stays the middle, and all the way stays all the way.
    static func pastDeadzone(x: Float, y: Float, deadzone: Float) -> (x: Float, y: Float) {
        let x = x.isFinite ? max(-1, min(1, x)) : 0
        let y = y.isFinite ? max(-1, min(1, y)) : 0
        let length = (x * x + y * y).squareRoot()
        guard length > 0.0005 else { return (0, 0) }
        let stretch = (1 - deadzone) + deadzone / length
        return (max(-1, min(1, x * stretch)), max(-1, min(1, y * stretch)))
    }

    /// What macOS hands a game for a stick position in a report: the
    /// reverse of `pastDeadzone`, for the tests.
    static func readThroughDeadzone(x: Float, y: Float, deadzone: Float) -> (x: Float, y: Float) {
        let length = (x * x + y * y).squareRoot()
        guard length > deadzone else { return (0, 0) }
        let scale = (length - deadzone) / (1 - deadzone) / length
        return (max(-1, min(1, x * scale)), max(-1, min(1, y * scale)))
    }

    static func trigger(_ value: Float) -> UInt16 {
        let v = value.isFinite ? max(0, min(1, value)) : 0
        return UInt16((Double(v) * 1023).rounded())
    }

    /// The D-pad directions as a real D-pad can be pressed: opposite
    /// directions held together cancel, as they do on the hat. Used by the
    /// reports that send each direction as its own bit, and the live view.
    static func dpad(_ buttons: VirtualGamepadState.Buttons) -> VirtualGamepadState.Buttons {
        var d = buttons.intersection([.dpadUp, .dpadDown, .dpadLeft, .dpadRight])
        if d.isSuperset(of: [.dpadLeft, .dpadRight]) { d.subtract([.dpadLeft, .dpadRight]) }
        if d.isSuperset(of: [.dpadUp, .dpadDown]) { d.subtract([.dpadUp, .dpadDown]) }
        return d
    }

    /// The hat for the four directions: 1 north, clockwise to 8, 0 at
    /// rest. Opposite directions held together cancel.
    static func hat(_ buttons: VirtualGamepadState.Buttons) -> UInt8 {
        let x = (buttons.contains(.dpadRight) ? 1 : 0) - (buttons.contains(.dpadLeft) ? 1 : 0)
        let y = (buttons.contains(.dpadUp) ? 1 : 0) - (buttons.contains(.dpadDown) ? 1 : 0)
        switch (x, y) {
        case (0, 1): return 1
        case (1, 1): return 2
        case (1, 0): return 3
        case (1, -1): return 4
        case (0, -1): return 5
        case (-1, -1): return 6
        case (-1, 0): return 7
        case (-1, 1): return 8
        default: return 0
        }
    }

    /// Report 0x01 for a state, with its ID. The left stick is moved by at
    /// most a fraction of a percent where needed so that SDL 3, reading the
    /// report as a wired packet (see `readsAsOneWiredPacket`), takes it as one
    /// packet it skips. Read as a wired packet its second byte is the
    /// packet's options and its fourth the start of its length; an
    /// unlucky stick position read as options asked for an answer or
    /// started a chunk, and a short length made the rest of the report
    /// read as a second packet, such as a state with nonsense in it.
    static func input(_ state: VirtualGamepadState) -> [UInt8] {
        var r = bluetoothInput(state)
        let x = nearest(UInt16(r[1]) | UInt16(r[2]) << 8) { wiredOptionsAreSkipped(UInt8($0 & 0xFF)) }
        r[1] = UInt8(x & 0xFF); r[2] = UInt8(x >> 8)
        let y = nearest(UInt16(r[3]) | UInt16(r[4]) << 8) { candidate in
            var t = r; t[3] = UInt8(candidate & 0xFF); t[4] = UInt8(candidate >> 8)
            return readsAsOneWiredPacket(t)
        }
        r[3] = UInt8(y & 0xFF); r[4] = UInt8(y >> 8)
        return r
    }

    /// Whether a byte, read as a wired packet's options, makes SDL 3 skip
    /// the packet and nothing else: the low four bits name a device plugged
    /// into the controller, and no bit asks for an answer (0x10) or starts
    /// or continues a chunk (0x40, 0x80).
    static func wiredOptionsAreSkipped(_ options: UInt8) -> Bool {
        options & 0x0F != 0 && options & 0xD0 == 0
    }

    /// Whether a Bluetooth report, read as SDL 3 reads a wired packet
    /// (command, options, sequence, then a length in up to four bytes of
    /// seven bits), is one packet SDL 3 skips that covers the whole report.
    static func readsAsOneWiredPacket(_ report: [UInt8]) -> Bool {
        guard report.count > 3, wiredOptionsAreSkipped(report[1]) else { return false }
        var length = 0, i = 0
        while i < 4, 3 + i < report.count {
            length |= Int(report[3 + i] & 0x7F) << (7 * i)
            if report[3 + i] & 0x80 == 0 { break }
            i += 1
        }
        return 3 + (i + 1) + length >= report.count
    }

    /// The value nearest `value` that passes `ok`, looking out to either
    /// side; `value` itself when it passes.
    static func nearest(_ value: UInt16, _ ok: (UInt16) -> Bool) -> UInt16 {
        if ok(value) { return value }
        for distance in 1...0xFFFF {
            let up = Int(value) + distance, down = Int(value) - distance
            if down >= 0, ok(UInt16(down)) { return UInt16(down) }
            if up <= 0xFFFF, ok(UInt16(up)) { return UInt16(up) }
            if down < 0, up > 0xFFFF { break }
        }
        return value
    }

    /// Report 0x01 exactly as a real pad would send this state.
    static func bluetoothInput(_ state: VirtualGamepadState) -> [UInt8] {
        var r = [UInt8](repeating: 0, count: inputLength)
        r[0] = inputReportID
        func put(_ value: UInt16, at index: Int) { r[index] = UInt8(value & 0xFF); r[index + 1] = UInt8(value >> 8) }
        let left = pastDeadzone(x: state.leftX, y: state.leftY, deadzone: leftStickDeadzone)
        let right = pastDeadzone(x: state.rightX, y: state.rightY, deadzone: rightStickDeadzone)
        put(stick(left.x), at: 1)
        put(stick(left.y, inverted: true), at: 3)
        put(stick(right.x), at: 5)
        put(stick(right.y, inverted: true), at: 7)
        put(trigger(state.leftTrigger), at: 9)
        put(trigger(state.rightTrigger), at: 11)
        r[13] = hat(state.buttons)
        let b = state.buttons
        if b.contains(.a) { r[14] |= 0x01 }
        if b.contains(.b) { r[14] |= 0x02 }
        if b.contains(.x) { r[14] |= 0x08 }
        if b.contains(.y) { r[14] |= 0x10 }
        if b.contains(.leftShoulder) { r[14] |= 0x40 }
        if b.contains(.rightShoulder) { r[14] |= 0x80 }
        if b.contains(.view) { r[15] |= 0x04 }
        if b.contains(.menu) { r[15] |= 0x08 }
        if b.contains(.guide) { r[15] |= 0x10 }
        if b.contains(.leftStick) { r[15] |= 0x20 }
        if b.contains(.rightStick) { r[15] |= 0x40 }
        if b.contains(.share) { r[16] |= 0x01 }
        return r
    }

    /// Report 0x02 for the Xbox button, with its ID.
    static func guide(pressed: Bool) -> [UInt8] { [guideReportID, pressed ? 0x01 : 0x00] }

    /// Report 0x20: the state as a wired pad sends it, with its ID. After
    /// the ID: options, sequence and length, then the buttons (Menu 0x04,
    /// View 0x08, A, B, X, Y; D-pad up, down, left, right, LB, RB, L3, R3),
    /// the triggers in 10 bits, the sticks signed with up positive, and
    /// Share. The sticks go out past the same cut as the Bluetooth
    /// report's, so a game reads the same position either way.
    static func wiredState(_ state: VirtualGamepadState, sequence: UInt8) -> [UInt8] {
        var r = [UInt8](repeating: 0, count: wiredStateLength)
        r[0] = wiredStateReportID
        r[2] = sequence
        r[3] = UInt8(wiredStateLength - 4)
        let b = state.buttons
        if b.contains(.menu) { r[4] |= 0x04 }
        if b.contains(.view) { r[4] |= 0x08 }
        if b.contains(.a) { r[4] |= 0x10 }
        if b.contains(.b) { r[4] |= 0x20 }
        if b.contains(.x) { r[4] |= 0x40 }
        if b.contains(.y) { r[4] |= 0x80 }
        let d = VirtualGamepadReport.dpad(b)
        if d.contains(.dpadUp) { r[5] |= 0x01 }
        if d.contains(.dpadDown) { r[5] |= 0x02 }
        if d.contains(.dpadLeft) { r[5] |= 0x04 }
        if d.contains(.dpadRight) { r[5] |= 0x08 }
        if b.contains(.leftShoulder) { r[5] |= 0x10 }
        if b.contains(.rightShoulder) { r[5] |= 0x20 }
        if b.contains(.leftStick) { r[5] |= 0x40 }
        if b.contains(.rightStick) { r[5] |= 0x80 }
        func put(_ value: UInt16, at index: Int) { r[index] = UInt8(value & 0xFF); r[index + 1] = UInt8(value >> 8) }
        func signed(_ value: Float) -> UInt16 {
            let v = value.isFinite ? max(-1, min(1, value)) : 0
            return UInt16(bitPattern: Int16((Double(v) * 32767).rounded()))
        }
        put(trigger(state.leftTrigger), at: 6)
        put(trigger(state.rightTrigger), at: 8)
        let left = pastDeadzone(x: state.leftX, y: state.leftY, deadzone: leftStickDeadzone)
        let right = pastDeadzone(x: state.rightX, y: state.rightY, deadzone: rightStickDeadzone)
        put(signed(left.x), at: 10)
        put(signed(left.y), at: 12)
        put(signed(right.x), at: 14)
        put(signed(right.y), at: 16)
        if b.contains(.share) { r[18] |= 0x01 }
        return r
    }

    /// Report 0x07: the Xbox button as a wired pad sends it, with its ID.
    static func wiredGuide(pressed: Bool, sequence: UInt8) -> [UInt8] {
        [wiredGuideReportID, 0x20, sequence, 0x02, pressed ? 0x01 : 0x00, 0x5B]
    }

    /// The two main motors a wired rumble packet asks for, 0 to 1 each, or
    /// nil for any other report. `report` starts at the ID or right after it.
    static func wiredRumble(report: [UInt8]) -> (strong: Float, weak: Float)? {
        let body = report.first == wiredRumbleReportID && report.count == wiredRumbleLength ? Array(report.dropFirst()) : report
        guard body.count == wiredRumbleLength - 1, body[3] == 0x00 else { return nil }
        let motors = body[4]
        let strong = motors & 0x02 != 0 ? Float(min(body[7], 100)) / 100 : 0
        let weak = motors & 0x01 != 0 ? Float(min(body[8], 100)) / 100 : 0
        return (strong, weak)
    }

    /// The two main motors a rumble report asks for, 0 to 1 each, or nil
    /// for any other report. `report` starts at the ID or right after it.
    static func rumble(report: [UInt8]) -> (strong: Float, weak: Float)? {
        let body = report.first == rumbleReportID && report.count == rumbleLength ? Array(report.dropFirst()) : report
        guard body.count == rumbleLength - 1 else { return nil }
        let enabled = body[0]
        let strong = enabled & 0x02 != 0 ? Float(min(body[3], 100)) / 100 : 0
        let weak = enabled & 0x01 != 0 ? Float(min(body[4], 100)) / 100 : 0
        return (strong, weak)
    }
}

/// What a game asks the virtual controller to play or show, for the
/// real pad behind it: the two motors, the Xbox triggers' own motors, the
/// PlayStation light bar, player lights and adaptive trigger effects. nil
/// for whatever the report does not set.
struct VirtualFeedback: Sendable, Equatable {
    var strong: Float?
    var weak: Float?
    /// How long the rumble plays, when the report says (an Xbox report
    /// carries a time and a repeat count). nil: until the next report, as
    /// a PlayStation or Switch pad holds it.
    var rumbleSeconds: Double?
    var leftTriggerRumble: Float?
    var rightTriggerRumble: Float?
    var light: RGBLightColor?
    var playerLights: UInt8?
    /// The 11-byte effect blocks of a DualSense output report.
    var leftEffect: [UInt8]?
    var rightEffect: [UInt8]?
}

extension VirtualGamepadReport {
    /// Everything an Xbox rumble report sets: the two motors and, when
    /// their bits are on, the triggers' motors, 0 to 1 each. The wireless
    /// form (0x03) and the wired one (0x09).
    static func feedback(report: [UInt8]) -> VirtualFeedback? {
        // The motors run for the start delay plus the time times the
        // repeats, in hundredths of a second (as an Xbox pad keeps them).
        func seconds(duration: UInt8, delay: UInt8, loop: UInt8) -> Double {
            (Double(delay) + Double(duration) * (Double(loop) + 1)) / 100
        }
        if let main = rumble(report: report) {
            let body = report.first == rumbleReportID && report.count == rumbleLength ? Array(report.dropFirst()) : report
            var out = VirtualFeedback(strong: main.strong, weak: main.weak)
            out.leftTriggerRumble = body[0] & 0x08 != 0 ? Float(min(body[1], 100)) / 100 : 0
            out.rightTriggerRumble = body[0] & 0x04 != 0 ? Float(min(body[2], 100)) / 100 : 0
            out.rumbleSeconds = seconds(duration: body[5], delay: body[6], loop: body[7])
            return out
        }
        if let main = wiredRumble(report: report) {
            let body = report.first == wiredRumbleReportID && report.count == wiredRumbleLength ? Array(report.dropFirst()) : report
            var out = VirtualFeedback(strong: main.strong, weak: main.weak)
            out.leftTriggerRumble = body[4] & 0x08 != 0 ? Float(min(body[5], 100)) / 100 : 0
            out.rightTriggerRumble = body[4] & 0x04 != 0 ? Float(min(body[6], 100)) / 100 : 0
            out.rumbleSeconds = seconds(duration: body[9], delay: body[10], loop: body[11])
            return out
        }
        return nil
    }
}

extension VirtualDualSenseReport {
    /// Everything a DualSense output report sets, by its valid flags: the
    /// motors (flag 0, bits 0 and 1), the right and left trigger effects
    /// (flag 0, bits 2 and 3, blocks at 11 and 22), the light bar (flag 1,
    /// bit 2, 45 to 47) and the player lights (flag 1, bit 4, 44). Offsets
    /// count from the report ID.
    static func feedback(report: [UInt8]) -> VirtualFeedback? {
        let r = report.first == outputReportID && report.count == outputLength ? report : [outputReportID] + report
        guard r.count == outputLength else { return nil }
        let flag0 = r[1], flag1 = r[2]
        var out = VirtualFeedback()
        // Every report sets the motors: with its rumble bits clear (flag 0
        // bits 0 and 1, and the newer rumble's bit 2 at 39) they stop, as
        // SDL stops them and as a real pad does.
        if let main = rumble(report: r) {
            out.strong = main.strong; out.weak = main.weak
        } else {
            out.strong = 0; out.weak = 0
        }
        if flag0 & 0x04 != 0 { out.rightEffect = Array(r[11..<22]) }
        if flag0 & 0x08 != 0 { out.leftEffect = Array(r[22..<33]) }
        if flag1 & 0x10 != 0 { out.playerLights = r[44] & 0x1F }
        if flag1 & 0x04 != 0 { out.light = RGBLightColor(r: r[45], g: r[46], b: r[47]) }
        return out
    }
}

/// Which controller a virtual controller presents as.
enum VirtualGamepadKind: String, Sendable, CaseIterable, Codable, Identifiable {
    /// An Xbox Series controller over Bluetooth.
    case xbox
    /// A DualSense over USB.
    case playStation
    /// A DualShock 4 over USB, for what knows the PlayStation 4 pad.
    case dualShock4
    /// A Switch Pro Controller over USB, for what reads Nintendo's pad.
    case switchPro

    var id: String { rawValue }

    /// The name in the editor's menu: the maker's own, the same in every
    /// language.
    var menuName: String {
        switch self {
        case .xbox: return "Xbox"
        case .playStation: return "PlayStation 5"
        case .dualShock4: return "PlayStation 4"
        case .switchPro: return "Switch Pro"
        }
    }

    /// A Sony pad: PlayStation names, glyphs, a touchpad and motion.
    var isPlayStation: Bool { self == .playStation || self == .dualShock4 }

    /// A pad with motion sensors of its own, which can pass on a real
    /// pad's motion: both PlayStation pads and the Switch Pro.
    var passesMotion: Bool { isPlayStation || self == .switchPro }

    /// The part of the device's serial that names the kind, so a player's
    /// pad has a different serial as each kind. macOS's controller service
    /// keeps what it learned about a pad under its serial for as long as
    /// the service runs: a Switch Pro that arrives under a serial it has
    /// seen on an Xbox pad stops the service, and every controller on the
    /// Mac drops for a moment.
    var serialTag: String {
        switch self {
        case .xbox: return "Xbox"
        case .playStation: return "PS5"
        case .dualShock4: return "PS4"
        case .switchPro: return "Switch"
        }
    }
}

/// The reports of a DualSense over USB (054C:0CE6), the identity the
/// virtual controller takes as a PlayStation controller. An app that looks
/// for a PlayStation controller by vendor and product, and reads the
/// device itself, reads this one.
///
/// Report 0x01, 63 bytes after the ID: left stick X and Y, right stick X
/// and Y (0 left or up, 0x80 rest, 255 right or down), L2 and R2, a
/// counter, the hat (0 north, clockwise to 7, 8 at rest) with Square,
/// Cross, Circle and Triangle above it, a byte of L1, R1, L2, R2, Create,
/// Options, L3 and R3, a byte of PS, touchpad click and mute, then motion,
/// two touch points and the battery. Report 0x02, output, 47 bytes: the
/// rumble a game asks for. The feature reports a host asks for on
/// connecting are answered too: calibration (0x05), the address (0x09)
/// and the firmware (0x20).
enum VirtualDualSenseReport {
    static let vendorID = 0x054C
    static let productID = 0x0CE6
    static let inputReportID: UInt8 = 0x01
    static let outputReportID: UInt8 = 0x02
    /// Report 0x01 with its ID.
    static let inputLength = 64
    /// Report 0x02 with its ID.
    static let outputLength = 48
    /// The longest feature report with its ID.
    static let featureLength = 64

    static let descriptor: [UInt8] = [
        0x05, 0x01, 0x09, 0x05, 0xA1, 0x01, 0x85, 0x01,   // Generic Desktop, Gamepad, Collection (Application), Report ID 1
        0x09, 0x30, 0x09, 0x31, 0x09, 0x32, 0x09, 0x35, 0x09, 0x33, 0x09, 0x34,   // X, Y, Z, Rz, Rx, Ry: both sticks, then L2 and R2
        0x15, 0x00, 0x26, 0xFF, 0x00, 0x75, 0x08, 0x95, 0x06, 0x81, 0x02,   // 0 to 255, six bytes
        0x06, 0x00, 0xFF, 0x09, 0x20, 0x95, 0x01, 0x81, 0x02,   // one vendor byte: the report counter
        0x05, 0x01, 0x09, 0x39, 0x15, 0x00, 0x25, 0x07, 0x35, 0x00, 0x46, 0x3B, 0x01, 0x65, 0x14, 0x75, 0x04, 0x95, 0x01, 0x81, 0x42, 0x65, 0x00,   // Hat switch, 0 north clockwise to 7, 8 at rest
        0x05, 0x09, 0x19, 0x01, 0x29, 0x0F, 0x15, 0x00, 0x25, 0x01, 0x75, 0x01, 0x95, 0x0F, 0x81, 0x02,   // Buttons 1 to 15
        0x06, 0x00, 0xFF, 0x09, 0x21, 0x95, 0x0D, 0x81, 0x02,   // 13 vendor bits
        0x06, 0x00, 0xFF, 0x09, 0x22, 0x15, 0x00, 0x26, 0xFF, 0x00, 0x75, 0x08, 0x95, 0x34, 0x81, 0x02,   // 52 vendor bytes: motion, touch, battery
        0x85, 0x02, 0x09, 0x23, 0x95, 0x2F, 0x91, 0x02,   // Report ID 2, output, 47 bytes: rumble, lights, triggers
        0x85, 0x05, 0x09, 0x33, 0x95, 0x28, 0xB1, 0x02,   // feature report 0x05, 40 bytes
        0x85, 0x08, 0x09, 0x34, 0x95, 0x2F, 0xB1, 0x02,   // feature report 0x08, 47 bytes
        0x85, 0x09, 0x09, 0x24, 0x95, 0x13, 0xB1, 0x02,   // feature report 0x09, 19 bytes
        0x85, 0x0A, 0x09, 0x25, 0x95, 0x1A, 0xB1, 0x02,   // feature report 0x0A, 26 bytes
        0x85, 0x20, 0x09, 0x26, 0x95, 0x3F, 0xB1, 0x02,   // feature report 0x20, 63 bytes
        0x85, 0x21, 0x09, 0x27, 0x95, 0x04, 0xB1, 0x02,   // feature report 0x21, 4 bytes
        0x85, 0x22, 0x09, 0x40, 0x95, 0x3F, 0xB1, 0x02,   // feature report 0x22, 63 bytes
        0x85, 0x80, 0x09, 0x28, 0x95, 0x3F, 0xB1, 0x02,   // feature report 0x80, 63 bytes
        0x85, 0x81, 0x09, 0x29, 0x95, 0x3F, 0xB1, 0x02,   // feature report 0x81, 63 bytes
        0x85, 0x82, 0x09, 0x2A, 0x95, 0x09, 0xB1, 0x02,   // feature report 0x82, 9 bytes
        0x85, 0x83, 0x09, 0x2B, 0x95, 0x3F, 0xB1, 0x02,   // feature report 0x83, 63 bytes
        0x85, 0x84, 0x09, 0x2C, 0x95, 0x3F, 0xB1, 0x02,   // feature report 0x84, 63 bytes
        0x85, 0x85, 0x09, 0x2D, 0x95, 0x02, 0xB1, 0x02,   // feature report 0x85, 2 bytes
        0x85, 0xA0, 0x09, 0x2E, 0x95, 0x01, 0xB1, 0x02,   // feature report 0xA0, 1 bytes
        0x85, 0xE0, 0x09, 0x2F, 0x95, 0x3F, 0xB1, 0x02,   // feature report 0xE0, 63 bytes
        0x85, 0xF0, 0x09, 0x30, 0x95, 0x3F, 0xB1, 0x02,   // feature report 0xF0, 63 bytes
        0x85, 0xF1, 0x09, 0x31, 0x95, 0x3F, 0xB1, 0x02,   // feature report 0xF1, 63 bytes
        0x85, 0xF2, 0x09, 0x32, 0x95, 0x0F, 0xB1, 0x02,   // feature report 0xF2, 15 bytes
        0x85, 0xF4, 0x09, 0x35, 0x95, 0x3F, 0xB1, 0x02,   // feature report 0xF4, 63 bytes
        0x85, 0xF5, 0x09, 0x36, 0x95, 0x03, 0xB1, 0x02,   // feature report 0xF5, 3 bytes
        0xC0,   // End Collection
    ]

    /// A stick value as the report carries it: 0x80 at rest, 0 and 255 at
    /// the ends. `inverted` for Y: the report counts down the screen, the
    /// state counts up.
    static func stick(_ value: Float, inverted: Bool = false) -> UInt8 {
        let v = value.isFinite ? max(-1, min(1, inverted ? -value : value)) : 0
        return UInt8(max(0, min(255, (Double(v) * 127.5 + 127.5).rounded())))
    }

    /// What macOS makes of a stick byte before its cut: the reverse of
    /// `stick`, for the tests.
    static func stickValue(_ byte: UInt8, inverted: Bool = false) -> Float {
        let v = (Float(byte) - 127.5) / 127.5
        return inverted ? -v : v
    }

    /// The part of each stick's travel macOS cuts out of the middle of a
    /// DualSense before a game reads it, with the rest stretched over the
    /// whole range: an eighth, the same on both sticks (read back through
    /// GameController). The report moves each position out past it, as
    /// the Xbox report does, so a game reads the position asked for.
    static let stickDeadzone: Float = 0.125

    static func trigger(_ value: Float) -> UInt8 {
        let v = value.isFinite ? max(0, min(1, value)) : 0
        return UInt8((Double(v) * 255).rounded())
    }

    /// The hat for the four directions: 0 north, clockwise to 7, 8 at
    /// rest. Opposite directions held together cancel.
    static func hat(_ buttons: VirtualGamepadState.Buttons) -> UInt8 {
        let x = (buttons.contains(.dpadRight) ? 1 : 0) - (buttons.contains(.dpadLeft) ? 1 : 0)
        let y = (buttons.contains(.dpadUp) ? 1 : 0) - (buttons.contains(.dpadDown) ? 1 : 0)
        switch (x, y) {
        case (0, 1): return 0
        case (1, 1): return 1
        case (1, 0): return 2
        case (1, -1): return 3
        case (0, -1): return 4
        case (-1, -1): return 5
        case (-1, 0): return 6
        case (-1, 1): return 7
        default: return 8
        }
    }

    /// Report 0x01 for a state, with its ID. The buttons sit where an Xbox
    /// pad has them: A is Cross, B is Circle, X is Square, Y is Triangle,
    /// View is Create, Menu is Options, Share is the touchpad click and
    /// the Xbox button is PS. `counter` and `clock` are the two running
    /// numbers a real pad stamps on every report.
    static func input(_ state: VirtualGamepadState, counter: UInt8 = 0, clock: UInt32 = 0) -> [UInt8] {
        var r = [UInt8](repeating: 0, count: inputLength)
        r[0] = inputReportID
        let left = VirtualGamepadReport.pastDeadzone(x: state.leftX, y: state.leftY, deadzone: stickDeadzone)
        let right = VirtualGamepadReport.pastDeadzone(x: state.rightX, y: state.rightY, deadzone: stickDeadzone)
        r[1] = stick(left.x)
        r[2] = stick(left.y, inverted: true)
        r[3] = stick(right.x)
        r[4] = stick(right.y, inverted: true)
        r[5] = trigger(state.leftTrigger)
        r[6] = trigger(state.rightTrigger)
        r[7] = counter
        let b = state.buttons
        r[8] = hat(b)
        if b.contains(.x) { r[8] |= 0x10 }
        if b.contains(.a) { r[8] |= 0x20 }
        if b.contains(.b) { r[8] |= 0x40 }
        if b.contains(.y) { r[8] |= 0x80 }
        if b.contains(.leftShoulder) { r[9] |= 0x01 }
        if b.contains(.rightShoulder) { r[9] |= 0x02 }
        if r[5] > 0 { r[9] |= 0x04 }
        if r[6] > 0 { r[9] |= 0x08 }
        if b.contains(.view) { r[9] |= 0x10 }
        if b.contains(.menu) { r[9] |= 0x20 }
        if b.contains(.leftStick) { r[9] |= 0x40 }
        if b.contains(.rightStick) { r[9] |= 0x80 }
        if b.contains(.guide) { r[10] |= 0x01 }
        if b.contains(.share) { r[10] |= 0x02 }
        // Motion: a real pad's, or at rest on a table: no turning, one g
        // straight up. Gyro X, Y, Z at 16, accelerometer at 22.
        let raw = motionRaw(state.motion)
        for i in 0..<6 {
            let v = UInt16(bitPattern: raw[i])
            r[16 + i * 2] = UInt8(v & 0xFF); r[17 + i * 2] = UInt8(v >> 8)
        }
        r[28] = UInt8(clock & 0xFF); r[29] = UInt8((clock >> 8) & 0xFF)
        r[30] = UInt8((clock >> 16) & 0xFF); r[31] = UInt8((clock >> 24) & 0xFF)
        // The touchpad: a finger's byte has its high bit clear while it
        // touches, then 12 bits across and 12 down.
        for finger in 0..<2 {
            let at = 33 + finger * 4
            guard finger < state.touches.count, let t = state.touches[finger] else { r[at] = 0x80; continue }
            let x = UInt16(max(0, min(1, t.x.isFinite ? t.x : 0)) * Float(touchWidth - 1))
            let y = UInt16(max(0, min(1, t.y.isFinite ? t.y : 0)) * Float(touchHeight - 1))
            r[at] = UInt8(finger)
            r[at + 1] = UInt8(x & 0xFF)
            r[at + 2] = UInt8((x >> 8) & 0x0F) | UInt8((y & 0x0F) << 4)
            r[at + 3] = UInt8((y >> 4) & 0xFF)
        }
        // On its cable, fully charged.
        r[53] = 0x2A
        return r
    }

    /// The touchpad's size in its own units, as readers scale it.
    static let touchWidth = 1920
    static let touchHeight = 1070

    /// Raw units of the motion the report carries, with the calibration
    /// this pad answers (feature 0x05). SDL turns a raw gyro value into
    /// degrees a second as raw times 1,080 * 1,024 / 17,678 over 1,024, so
    /// a radian a second is 17,678 / 1,080 * 180 / pi = 937.8 raw; the
    /// accelerometer is 8,192 a g. GameController reads the same: raw
    /// 3,584 came back as 3.822 radians a second (measured).
    static let gyroPerRadianPerSecond: Float = 17678 / 1080 * 180 / .pi
    static let accelPerG: Float = 8192

    /// Which GameController axis, and which way, fills each of the
    /// report's gyro and accelerometer axes, X, Y, Z. Measured by sending
    /// one raw axis at a time and reading GameController: gyro X came back
    /// as x, Y as z, Z as minus y; accelerometer X as minus x, Y as minus
    /// z, Z as y. A real pad's GameController reading sent through these
    /// reads back the same.
    static let gyroAxes: [(axis: Int, sign: Float)] = [(0, 1), (2, 1), (1, -1)]
    static let accelAxes: [(axis: Int, sign: Float)] = [(0, -1), (2, -1), (1, 1)]

    /// The six raw motion values, gyro X, Y, Z then accelerometer X, Y, Z,
    /// for a real pad's motion, or for a pad lying still.
    static func motionRaw(_ motion: VirtualMotion?) -> [Int16] {
        guard let motion else { return [0, 0, 0, 0, Int16(accelPerG), 0] }
        func clamp(_ v: Float) -> Int16 { Int16(max(-32768, min(32767, (v.isFinite ? v : 0).rounded()))) }
        let gyro = gyroAxes.map { clamp(motion.rotation[$0.axis] * $0.sign * gyroPerRadianPerSecond) }
        let accel = accelAxes.map { clamp(motion.acceleration[$0.axis] * $0.sign * accelPerG) }
        return gyro + accel
    }

    /// Every feature report the descriptor declares, with its length
    /// after the ID.
    static let featureLengths: [UInt8: Int] = [
        0x05: 40, 0x08: 47, 0x09: 19, 0x0A: 26, 0x20: 63, 0x21: 4, 0x22: 63, 0x80: 63, 0x81: 63,
        0x82: 9, 0x83: 63, 0x84: 63, 0x85: 2, 0xA0: 1, 0xE0: 63, 0xF0: 63, 0xF1: 63, 0xF2: 15,
        0xF4: 63, 0xF5: 3,
    ]

    /// What the pad answers when a host asks for a feature report, with
    /// its ID, or nil for a report it does not have. `index` makes each
    /// virtual controller's address its own.
    static func feature(id: UInt8, index: Int) -> [UInt8]? {
        guard let length = featureLengths[id] else { return nil }
        var r = [UInt8](repeating: 0, count: length + 1)
        r[0] = id
        func put(_ value: Int16, at offset: Int) {
            let v = UInt16(bitPattern: value)
            r[offset] = UInt8(v & 0xFF); r[offset + 1] = UInt8(v >> 8)
        }
        switch id {
        case 0x05:
            // Motion calibration: no bias, then the two ends of each gyro
            // axis, the gyro's speed, and the two ends of each
            // accelerometer axis, as a factory calibration stores them.
            for axis in 0..<3 {
                put(8839, at: 7 + axis * 4)
                put(-8839, at: 9 + axis * 4)
                put(8192, at: 23 + axis * 4)
                put(-8192, at: 25 + axis * 4)
            }
            put(540, at: 19)
            put(540, at: 21)
        case 0x09:
            // The pad's address, lowest byte first.
            r[1] = UInt8(truncatingIfNeeded: index)
            r[2] = 0x1C; r[3] = 0x0F; r[4] = 0x43; r[5] = 0x49; r[6] = 0x02
        case 0x20:
            // Firmware: a build date and time, then the versions.
            for (i, c) in Array("Jan  1 2026".utf8).enumerated() { r[1 + i] = c }
            for (i, c) in Array("12:00:00".utf8).enumerated() { r[12 + i] = c }
            r[20] = 0x03
            r[22] = 0x04
            r[24] = 0x13; r[25] = 0x04
            r[28] = 0x30; r[29] = 0x00; r[30] = 0x04; r[31] = 0x01
            r[44] = 0x30; r[45] = 0x06
        default:
            break
        }
        return r
    }

    /// The two motors a rumble report asks for, 0 to 1 each, or nil for
    /// a report that sets no rumble. `report` starts at the ID or right
    /// after it.
    static func rumble(report: [UInt8]) -> (strong: Float, weak: Float)? {
        let body = report.first == outputReportID && report.count == outputLength ? Array(report.dropFirst()) : report
        // The older rumble (flag 0 bits 0 and 1) or the newer one SDL uses
        // on firmware 2.24 and later (bit 2 of byte 38 after the ID).
        guard body.count == outputLength - 1, body[0] & 0x03 != 0 || body[38] & 0x04 != 0 else { return nil }
        return (Float(body[3]) / 255, Float(body[2]) / 255)
    }
}

/// The reports of a DualShock 4 over USB (054C:09CC), the identity the
/// virtual controller takes as a PlayStation 4 controller, for a game or
/// an app that knows the PlayStation 4 pad and not the DualSense. Laid out
/// as SDL's DualShock 4 driver reads it (SDL_hidapi_ps4.c).
///
/// Report 0x01, 63 bytes after the ID: left stick X and Y, right stick X
/// and Y (0 left or up, 0x80 rest), the hat (0 north, clockwise to 7, 8 at
/// rest) with Square, Cross, Circle and Triangle above it, a byte of L1,
/// R1, L2, R2, Share, Options, L3 and R3, a byte of PS and the touchpad
/// click with a counter above them, L2 and R2, a timestamp, motion, the
/// battery and two touch points. Report 0x05, output, 31 bytes: rumble and
/// the light bar. The feature reports a reader asks for on connecting are
/// answered: calibration (0x02), the address (0x12, 0x81) and the firmware
/// (0xA3).
enum VirtualDualShock4Report {
    static let vendorID = 0x054C
    static let productID = 0x09CC
    static let inputReportID: UInt8 = 0x01
    static let outputReportID: UInt8 = 0x05
    /// Report 0x01 with its ID.
    static let inputLength = 64
    /// Report 0x05 with its ID.
    static let outputLength = 32
    /// The longest feature report with its ID.
    static let featureLength = 49

    /// Every feature report the descriptor declares, with its length
    /// after the ID.
    static let featureLengths: [UInt8: Int] = [0x02: 36, 0x12: 15, 0x81: 6, 0xA3: 48]

    static let descriptor: [UInt8] = {
        var d: [UInt8] = [
            0x05, 0x01, 0x09, 0x05, 0xA1, 0x01,                      // Generic Desktop, Game Pad, Application
            0x85, 0x01,                                              // Report 0x01
            0x09, 0x30, 0x09, 0x31, 0x09, 0x32, 0x09, 0x35,          //   X, Y, Z, Rz: the two sticks
            0x15, 0x00, 0x26, 0xFF, 0x00, 0x75, 0x08, 0x95, 0x04, 0x81, 0x02,
            0x09, 0x39, 0x15, 0x00, 0x25, 0x07, 0x35, 0x00, 0x46, 0x3B, 0x01, 0x65, 0x14,
            0x75, 0x04, 0x95, 0x01, 0x81, 0x42, 0x65, 0x00,          //   Hat switch, 0 north to 7, 8 at rest
            0x05, 0x09, 0x19, 0x01, 0x29, 0x0E, 0x15, 0x00, 0x25, 0x01,
            0x75, 0x01, 0x95, 0x0E, 0x81, 0x02,                      //   14 buttons
            0x06, 0x00, 0xFF, 0x09, 0x20, 0x75, 0x06, 0x95, 0x01,
            0x15, 0x00, 0x25, 0x7F, 0x81, 0x02,                      //   the report counter, 6 bits
            0x05, 0x01, 0x09, 0x33, 0x09, 0x34, 0x15, 0x00, 0x26, 0xFF, 0x00,
            0x75, 0x08, 0x95, 0x02, 0x81, 0x02,                      //   Rx, Ry: L2 and R2
            0x06, 0x00, 0xFF, 0x09, 0x21, 0x95, 0x36, 0x81, 0x02,    //   54 bytes: time, motion, battery, touch
            0x85, 0x05, 0x09, 0x22, 0x95, 0x1F, 0x91, 0x02,          // Report 0x05, output, 31 bytes
        ]
        var usage: UInt8 = 0x23
        for (id, length) in featureLengths.sorted(by: { $0.key < $1.key }) {
            d += [0x85, id, 0x09, usage, 0x95, UInt8(length), 0xB1, 0x02]
            usage += 1
        }
        d.append(0xC0)
        return d
    }()

    /// Raw motion units with the calibration this pad answers (0x02): SDL
    /// reads gyro at a sixteenth of a degree a second times the speed sum
    /// over the plus and minus span, 1,080 / 17,280 * 16 = 1, so 16 raw a
    /// degree a second; the accelerometer is 8,192 a g.
    static let gyroPerRadianPerSecond: Float = 16 * 180 / .pi
    static let accelPerG: Float = 8192
    /// The touchpad's size in its own units, as SDL scales it.
    static let touchWidth = 1920
    static let touchHeight = 920

    static func input(_ state: VirtualGamepadState, counter: UInt8 = 0, clock: UInt16 = 0) -> [UInt8] {
        var r = [UInt8](repeating: 0, count: inputLength)
        r[0] = inputReportID
        let left = VirtualGamepadReport.pastDeadzone(x: state.leftX, y: state.leftY, deadzone: VirtualDualSenseReport.stickDeadzone)
        let right = VirtualGamepadReport.pastDeadzone(x: state.rightX, y: state.rightY, deadzone: VirtualDualSenseReport.stickDeadzone)
        r[1] = VirtualDualSenseReport.stick(left.x)
        r[2] = VirtualDualSenseReport.stick(left.y, inverted: true)
        r[3] = VirtualDualSenseReport.stick(right.x)
        r[4] = VirtualDualSenseReport.stick(right.y, inverted: true)
        let b = state.buttons
        r[5] = VirtualDualSenseReport.hat(b)
        if b.contains(.x) { r[5] |= 0x10 }
        if b.contains(.a) { r[5] |= 0x20 }
        if b.contains(.b) { r[5] |= 0x40 }
        if b.contains(.y) { r[5] |= 0x80 }
        r[8] = VirtualDualSenseReport.trigger(state.leftTrigger)
        r[9] = VirtualDualSenseReport.trigger(state.rightTrigger)
        if b.contains(.leftShoulder) { r[6] |= 0x01 }
        if b.contains(.rightShoulder) { r[6] |= 0x02 }
        if r[8] > 0 { r[6] |= 0x04 }
        if r[9] > 0 { r[6] |= 0x08 }
        if b.contains(.view) { r[6] |= 0x10 }
        if b.contains(.menu) { r[6] |= 0x20 }
        if b.contains(.leftStick) { r[6] |= 0x40 }
        if b.contains(.rightStick) { r[6] |= 0x80 }
        if b.contains(.guide) { r[7] |= 0x01 }
        if b.contains(.share) { r[7] |= 0x02 }
        r[7] |= (counter & 0x3F) << 2
        r[10] = UInt8(clock & 0xFF); r[11] = UInt8(clock >> 8)
        // Motion: a real pad's, or at rest on a table. Gyro X, Y, Z at 13,
        // accelerometer at 19.
        let raw = motionRaw(state.motion)
        for i in 0..<6 {
            let v = UInt16(bitPattern: raw[i])
            r[13 + i * 2] = UInt8(v & 0xFF); r[14 + i * 2] = UInt8(v >> 8)
        }
        // On its cable, fully charged.
        r[30] = 0x1B
        // The touchpad: one packet, two fingers, each with its high bit
        // clear while it touches, then 12 bits across and 12 down.
        r[33] = 1
        for finger in 0..<2 {
            let at = 35 + finger * 4
            guard finger < state.touches.count, let t = state.touches[finger] else { r[at] = 0x80; continue }
            let x = UInt16(max(0, min(1, t.x.isFinite ? t.x : 0)) * Float(touchWidth - 1))
            let y = UInt16(max(0, min(1, t.y.isFinite ? t.y : 0)) * Float(touchHeight - 1))
            r[at] = UInt8(finger)
            r[at + 1] = UInt8(x & 0xFF)
            r[at + 2] = UInt8((x >> 8) & 0x0F) | UInt8((y & 0x0F) << 4)
            r[at + 3] = UInt8((y >> 4) & 0xFF)
        }
        return r
    }

    /// Which GameController axis, and which way, fills each of the
    /// report's gyro and accelerometer axes, X, Y, Z: the same as the
    /// DualSense's. Measured the same way, one raw axis at a time read
    /// back through GameController, which reads each one exactly.
    static let gyroAxes: [(axis: Int, sign: Float)] = [(0, 1), (2, 1), (1, -1)]
    static let accelAxes: [(axis: Int, sign: Float)] = [(0, -1), (2, -1), (1, 1)]

    static func motionRaw(_ motion: VirtualMotion?) -> [Int16] {
        guard let motion else { return [0, 0, 0, 0, Int16(accelPerG), 0] }
        func clamp(_ v: Float) -> Int16 { Int16(max(-32768, min(32767, (v.isFinite ? v : 0).rounded()))) }
        let gyro = gyroAxes.map { clamp(motion.rotation[$0.axis] * $0.sign * gyroPerRadianPerSecond) }
        let accel = accelAxes.map { clamp(motion.acceleration[$0.axis] * $0.sign * accelPerG) }
        return gyro + accel
    }

    /// What the pad answers when a host asks for a feature report, with
    /// its ID, or nil for one it does not have.
    static func feature(id: UInt8, index: Int) -> [UInt8]? {
        guard let length = featureLengths[id] else { return nil }
        var r = [UInt8](repeating: 0, count: length + 1)
        r[0] = id
        func put(_ value: Int16, at offset: Int) {
            let v = UInt16(bitPattern: value)
            r[offset] = UInt8(v & 0xFF); r[offset + 1] = UInt8(v >> 8)
        }
        switch id {
        case 0x02:
            // Motion calibration as a wired pad stores it: no bias, the two
            // ends of pitch, yaw and roll in turn, the gyro's speed, and the
            // two ends of each accelerometer axis.
            for axis in 0..<3 {
                put(8640, at: 7 + axis * 4)
                put(-8640, at: 9 + axis * 4)
                put(8192, at: 23 + axis * 4)
                put(-8192, at: 25 + axis * 4)
            }
            put(540, at: 19)
            put(540, at: 21)
        case 0x12, 0x81:
            // The pad's address, lowest byte first.
            r[1] = UInt8(truncatingIfNeeded: index)
            r[2] = 0x2C; r[3] = 0x0F; r[4] = 0x43; r[5] = 0x49; r[6] = 0x02
        case 0xA3:
            // Firmware: a build date and time, then the versions.
            for (i, c) in Array("Jan  1 2026".utf8).enumerated() { r[1 + i] = c }
            for (i, c) in Array("12:00:00".utf8).enumerated() { r[17 + i] = c }
            r[33] = 0x01; r[35] = 0x31; r[37] = 0x01
        default:
            break
        }
        return r
    }

    /// Everything a DualShock 4 output report sets: the two motors and the
    /// light bar, by its flags (1 rumble, 2 light). Offsets count from the
    /// report ID.
    static func feedback(report: [UInt8]) -> VirtualFeedback? {
        let r = report.first == outputReportID && report.count == outputLength ? report : [outputReportID] + report
        guard r.count == outputLength else { return nil }
        var out = VirtualFeedback()
        if r[1] & 0x01 != 0 { out.strong = Float(r[5]) / 255; out.weak = Float(r[4]) / 255 }
        if r[1] & 0x02 != 0 { out.light = RGBLightColor(r: r[6], g: r[7], b: r[8]) }
        return out == VirtualFeedback() ? nil : out
    }
}

/// The reports of a Switch Pro Controller over USB (057E:2009), the
/// identity the virtual controller takes as a Nintendo controller, for a
/// game or an emulator that reads Nintendo's pad. Laid out as SDL's Switch
/// driver reads it (SDL_hidapi_switch.c).
///
/// A reader talks to the pad before it reads it: commands on output report
/// 0x80 (status, handshake, high speed, USB only) answered on input 0x81,
/// and subcommands on output 0x01 (device info, input mode, flash reads,
/// lights, motion, rumble on) answered on input 0x21 with the pad's state.
/// The pad then reports on 0x30: buttons, both sticks in 12 bits each, and
/// motion. Output 0x10 carries rumble alone. Buttons go by position, as
/// everywhere in the app: the bottom button, A on an Xbox pad, is B here.
enum VirtualSwitchProReport {
    static let vendorID = 0x057E
    static let productID = 0x2009
    /// ZL and ZR are on or off, as on the real pad: pressed once a
    /// trigger is past this, so a key at any How far presses them and a
    /// real trigger presses them early in its pull.
    static let triggerOn: Float = 0.1
    static let stateReportID: UInt8 = 0x30
    static let replyReportID: UInt8 = 0x21
    static let ackReportID: UInt8 = 0x81
    static let subcommandReportID: UInt8 = 0x01
    static let rumbleReportID: UInt8 = 0x10
    static let commandReportID: UInt8 = 0x80
    /// Every input report with its ID: the USB packet size.
    static let inputLength = 64
    static let outputLength = 64

    static let descriptor: [UInt8] = {
        var d: [UInt8] = [0x05, 0x01, 0x09, 0x05, 0xA1, 0x01,       // Generic Desktop, Game Pad, Application
                          0x06, 0x01, 0xFF, 0x15, 0x00, 0x26, 0xFF, 0x00, 0x75, 0x08]  // vendor bytes from here on
        var usage: UInt8 = 0x01
        for id: UInt8 in [0x21, 0x30, 0x81] {                       // inputs, 63 bytes after the ID
            d += [0x85, id, 0x09, usage, 0x95, 0x3F, 0x81, 0x02]; usage += 1
        }
        for id: UInt8 in [0x01, 0x10, 0x80, 0x82] {                 // outputs, 63 bytes after the ID
            d += [0x85, id, 0x09, usage, 0x95, 0x3F, 0x91, 0x02]; usage += 1
        }
        d.append(0xC0)
        return d
    }()

    /// The stick's center and its travel each way, in the pad's 12-bit
    /// units, as the calibration in its flash says.
    static let stickCenter = 2048
    static let stickTravel = 1600

    static func stickBytes(x: Float, y: Float) -> [UInt8] {
        func raw(_ v: Float) -> Int {
            let c = v.isFinite ? max(-1, min(1, v)) : 0
            return max(0, min(4095, stickCenter + Int((c * Float(stickTravel)).rounded())))
        }
        let rx = raw(x), ry = raw(y)
        return [UInt8(rx & 0xFF), UInt8(((rx >> 8) & 0x0F) | ((ry & 0x0F) << 4)), UInt8((ry >> 4) & 0xFF)]
    }

    /// The 12 bytes after the ID that every 0x30 and 0x21 report begins
    /// with: a timer, battery and connection, three button bytes, the two
    /// sticks, and the rumble code.
    static func controllerState(_ state: VirtualGamepadState, timer: UInt8) -> [UInt8] {
        let b = state.buttons
        var r = [UInt8](repeating: 0, count: 12)
        r[0] = timer
        // Full, on its cable.
        r[1] = 0x91
        if b.contains(.x) { r[2] |= 0x01 }          // left: Y
        if b.contains(.y) { r[2] |= 0x02 }          // top: X
        if b.contains(.a) { r[2] |= 0x04 }          // bottom: B
        if b.contains(.b) { r[2] |= 0x08 }          // right: A
        if b.contains(.rightShoulder) { r[2] |= 0x40 }
        if state.rightTrigger > VirtualSwitchProReport.triggerOn { r[2] |= 0x80 }
        if b.contains(.view) { r[3] |= 0x01 }       // Minus
        if b.contains(.menu) { r[3] |= 0x02 }       // Plus
        if b.contains(.rightStick) { r[3] |= 0x04 }
        if b.contains(.leftStick) { r[3] |= 0x08 }
        if b.contains(.guide) { r[3] |= 0x10 }      // Home
        if b.contains(.share) { r[3] |= 0x20 }      // Capture
        let d = VirtualGamepadReport.dpad(b)
        if d.contains(.dpadDown) { r[4] |= 0x01 }
        if d.contains(.dpadUp) { r[4] |= 0x02 }
        if d.contains(.dpadRight) { r[4] |= 0x04 }
        if d.contains(.dpadLeft) { r[4] |= 0x08 }
        if b.contains(.leftShoulder) { r[4] |= 0x40 }
        if state.leftTrigger > VirtualSwitchProReport.triggerOn { r[4] |= 0x80 }
        let left = stickBytes(x: state.leftX, y: state.leftY)
        let right = stickBytes(x: state.rightX, y: state.rightY)
        r[5] = left[0]; r[6] = left[1]; r[7] = left[2]
        r[8] = right[0]; r[9] = right[1]; r[10] = right[2]
        r[11] = 0x0C
        return r
    }

    /// Report 0x30, with its ID: the state, then three motion samples,
    /// each accelerometer X, Y, Z then gyro X, Y, Z: a real pad's motion
    /// passed on, or a pad at rest, flat, one g on its Z axis.
    static func input(_ state: VirtualGamepadState, timer: UInt8) -> [UInt8] {
        var r = [stateReportID] + controllerState(state, timer: timer)
        var sample: [UInt8] = []
        for v in motionRaw(state.motion) {
            let u = UInt16(bitPattern: v)
            sample += [UInt8(u & 0xFF), UInt8(u >> 8)]
        }
        for _ in 0..<3 { r += sample }
        r += [UInt8](repeating: 0, count: inputLength - r.count)
        return r
    }

    /// Raw motion units with the calibration this pad answers (0x6020):
    /// a reader takes a g as 4 over (16,384 - 0) of the raw scale, so 4,096
    /// raw, and a degree a second as 936 over (13,371 - 0), so a radian a
    /// second is 13,371 / 936 * 180 / pi raw.
    static let accelPerG: Float = 4096
    static let gyroPerRadianPerSecond: Float = 13371 / 936 * 180 / .pi

    /// Which GameController axis, and which way, fills each raw axis, X, Y,
    /// Z. SDL turns a Switch pad's axes into a PlayStation pad's (its X is
    /// minus the raw Y, its Y the raw Z, its Z minus the raw X). Measured:
    /// SDL reads the same motion from this pad as from the PlayStation
    /// kinds, at full scale, and GameController reads every axis the same
    /// way round, its gyro about 13% short (it scales a Switch pad's gyro
    /// by a constant of its own, not by the calibration). SDL is kept exact:
    /// it is what emulators read a Switch pad with.
    static let gyroAxes: [(axis: Int, sign: Float)] = [(1, 1), (0, -1), (2, 1)]
    static let accelAxes: [(axis: Int, sign: Float)] = [(1, -1), (0, 1), (2, -1)]

    /// The six raw motion values in the report's order, accelerometer X,
    /// Y, Z then gyro X, Y, Z, for a real pad's motion, or for a pad lying
    /// still.
    static func motionRaw(_ motion: VirtualMotion?) -> [Int16] {
        guard let motion else { return [0, 0, Int16(accelPerG), 0, 0, 0] }
        func clamp(_ v: Float) -> Int16 { Int16(max(-32768, min(32767, (v.isFinite ? v : 0).rounded()))) }
        let accel = accelAxes.map { clamp(motion.acceleration[$0.axis] * $0.sign * accelPerG) }
        let gyro = gyroAxes.map { clamp(motion.rotation[$0.axis] * $0.sign * gyroPerRadianPerSecond) }
        return accel + gyro
    }

    /// The pad's flash, as far as a reader asks: its serial (none), the
    /// motion and stick calibration, the colors, and no user calibration.
    static func flash(address: Int, length: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0xFF, count: length)
        func put16(_ table: inout [Int: UInt8], _ at: Int, _ v: Int16) {
            let u = UInt16(bitPattern: v); table[at] = UInt8(u & 0xFF); table[at + 1] = UInt8(u >> 8)
        }
        var table: [Int: UInt8] = [:]
        // 0x6020: motion calibration: accelerometer origin and scale, then
        // gyro origin and scale, three axes each.
        for axis in 0..<3 {
            put16(&table, 0x6020 + axis * 2, 0)
            put16(&table, 0x6026 + axis * 2, 16384)
            put16(&table, 0x602C + axis * 2, 0)
            put16(&table, 0x6032 + axis * 2, 13371)
        }
        // 0x603D: stick calibration. Left: travel above, center, travel
        // below; right: center, travel below, travel above. 12 bits each.
        func pack(_ a: Int, _ b: Int) -> [UInt8] { [UInt8(a & 0xFF), UInt8(((a >> 8) & 0x0F) | ((b & 0x0F) << 4)), UInt8((b >> 4) & 0xFF)] }
        let travel = pack(stickTravel, stickTravel), center = pack(stickCenter, stickCenter)
        for (i, byte) in (travel + center + travel).enumerated() { table[0x603D + i] = byte }
        for (i, byte) in (center + travel + travel).enumerated() { table[0x6046 + i] = byte }
        // 0x6012: the device type, a Pro Controller (Nintendo's own flash
        // holds 0x03 0xA0), and 0x601B: the colors below are set. Left at
        // 0xFF they read as type 7, which is none.
        table[0x6012] = 0x03
        table[0x6013] = 0xA0
        table[0x601B] = 0x01
        // 0x6050: body, buttons, left grip, right grip colors.
        for (i, byte) in ([0x32, 0x32, 0x32, 0xFF, 0xFF, 0xFF, 0x32, 0x32, 0x32, 0x32, 0x32, 0x32] as [UInt8]).enumerated() {
            table[0x6050 + i] = byte
        }
        // 0x6080 and 0x6098: the sticks' deadzone and range parameters,
        // as a Pro Controller's own, with no deadzone (the fourth byte and
        // the low half of the fifth). A real pad's 150 of 1600 kept every
        // push under about 9% from a reader that applies it, and made the
        // rest read short: GameController read half way as 0.448.
        for (i, byte) in ([0x50, 0xFD, 0x00, 0x00, 0xC6, 0x0F, 0x0F, 0x30, 0x61, 0x00, 0x30, 0xF3, 0xD4, 0x14, 0x54, 0x41,
                           0x15, 0x54, 0xC7, 0x79, 0x9C, 0x33, 0x36, 0x63] as [UInt8]).enumerated() {
            table[0x6080 + i] = byte
        }
        for (i, byte) in ([0x0F, 0x30, 0x61, 0x00, 0x30, 0xF3, 0xD4, 0x14, 0x54, 0x41, 0x15, 0x54, 0xC7, 0x79, 0x9C, 0x33,
                           0x36, 0x63] as [UInt8]).enumerated() {
            table[0x6098 + i] = byte
        }
        for i in 0..<length { if let v = table[address + i] { bytes[i] = v } }
        return bytes
    }

    /// The pad's answer to a command (0x80) or a subcommand (0x01), or nil
    /// for none. `state` and `timer` fill the state a subcommand reply
    /// carries.
    static func reply(to report: [UInt8], state: VirtualGamepadState, timer: UInt8, index: Int) -> [UInt8]? {
        guard let id = report.first else { return nil }
        let mac: [UInt8] = [0x02, 0x49, 0x43, 0x0F, 0x3C, UInt8(truncatingIfNeeded: index)]
        if id == commandReportID, report.count > 1 {
            var r = [UInt8](repeating: 0, count: inputLength)
            r[0] = ackReportID; r[1] = report[1]
            switch report[1] {
            case 0x01:
                // Status: a Pro Controller, and its address lowest byte first.
                r[3] = 0x03
                for (i, byte) in mac.reversed().enumerated() { r[4 + i] = byte }
            case 0x04:
                // USB only from here: no answer, the pad just reports.
                return nil
            default:
                break
            }
            return r
        }
        guard id == subcommandReportID, report.count > 10 else { return nil }
        let sub = report[10]
        var r = [replyReportID] + controllerState(state, timer: timer)
        var data: [UInt8] = []
        var ack: UInt8 = 0x80
        switch sub {
        case 0x02:
            // Device info: firmware 3.89, a Pro Controller, its address,
            // and colors in its flash.
            ack = 0x82
            data = [0x03, 0x89, 0x03, 0x02] + mac + [0x01, 0x01]
        case 0x10:
            // A flash read: the address and length asked, then the bytes.
            ack = 0x90
            guard report.count >= 16 else { return nil }
            let address = Int(report[11]) | Int(report[12]) << 8 | Int(report[13]) << 16 | Int(report[14]) << 24
            let length = min(Int(report[15]), 0x1D)
            data = Array(report[11...15]) + flash(address: address, length: length)
        case 0x04:
            // How long the triggers were held: never.
            ack = 0x83
            data = [UInt8](repeating: 0, count: 14)
        case 0x00:
            // Only the state, with the pad type.
            data = [0x03]
        default:
            // Input mode, lights, motion, rumble on: done.
            break
        }
        r += [ack, sub] + data
        r += [UInt8](repeating: 0, count: max(0, inputLength - r.count))
        return Array(r.prefix(inputLength))
    }

    /// The amplitudes a rumble report can carry, in order of their code,
    /// as 0 to 65535: SDL's encoding tables (EncodeRumbleHighAmplitude and
    /// EncodeRumbleLowAmplitude), which follow Nintendo's own log scale.
    static let rumbleAmplitudes: [Int] = [
        0, 514, 775, 921, 1096, 1303, 1550, 1843, 2192, 2606, 3100, 3686, 4383, 5213, 6199, 7372, 7698, 8039, 8395,
        8767, 9155, 9560, 9984, 10426, 10887, 11369, 11873, 12398, 12947, 13520, 14119, 14744, 15067, 15397, 15734,
        16079, 16431, 16790, 17158, 17534, 17918, 18310, 18711, 19121, 19540, 19967, 20405, 20851, 21308, 21775,
        22251, 22739, 23236, 23745, 24265, 24797, 25340, 25894, 26462, 27041, 27633, 28238, 28856, 29488, 30134,
        30794, 31468, 32157, 32861, 33581, 34316, 35068, 35836, 36620, 37422, 38242, 39079, 39935, 40809, 41703,
        42616, 43549, 44503, 45477, 46473, 47491, 48531, 49593, 50679, 51789, 52923, 54082, 55266, 56476, 57713,
        58977, 60268, 61588, 62936, 64315, 65535,
    ]

    /// The rumble a report carries (0x01 and 0x10 both lead with it, after
    /// the ID and a packet number), 0 to 1 each, the larger of the two
    /// sides. Strong is the low band: its amplitude is 9 bits, 0x40 and up
    /// in the side's fourth byte with a half step in the top bit of the
    /// third. Weak is the high band: the second byte's top seven bits.
    /// A side at rest (00 01 40 40, or 00 00 01 40) reads 0.
    static func feedback(report: [UInt8]) -> VirtualFeedback? {
        guard let id = report.first, id == subcommandReportID || id == rumbleReportID, report.count >= 10 else { return nil }
        func level(_ code: Int) -> Float {
            Float(rumbleAmplitudes[max(0, min(rumbleAmplitudes.count - 1, code))]) / 65535
        }
        func high(_ side: Int) -> Float { level(Int(report[3 + side * 4] & 0xFE) / 2) }
        func low(_ side: Int) -> Float {
            let code = (Int(report[5 + side * 4] & 0x7F) - 0x40) * 2 + (report[4 + side * 4] & 0x80 != 0 ? 1 : 0)
            return code < 0 ? 0 : level(code)
        }
        return VirtualFeedback(strong: max(low(0), low(1)), weak: max(high(0), high(1)))
    }
}

/// One virtual controller: a device created in software that macOS lists
/// beside real ones, so games read it. Creating it needs the
/// com.apple.developer.hid.virtual.device entitlement, which the App
/// Sandbox honors; without it `init` returns nil.
final class VirtualGamepad: @unchecked Sendable {
    static let entitlement = "com.apple.developer.hid.virtual.device"
    /// Every virtual controller's serial starts with this, so the app can
    /// tell its own devices from real pads and never read them as input.
    static let serialPrefix = "InputConfig-Virtual-"

    /// Whether this build carries the entitlement.
    static var isEntitled: Bool {
        guard let task = SecTaskCreateFromSelf(nil),
              let value = SecTaskCopyValueForEntitlement(task, entitlement as CFString, nil) else { return false }
        return (value as? Bool) == true
    }

    /// Whether a device's serial marks it as one of this app's own.
    static func isOwn(serial: String?) -> Bool { serial?.hasPrefix(serialPrefix) == true }

    /// Whether this build may set a device's connection type. The sandbox
    /// allows it only with the exception entitlement naming the user
    /// client; a build without it does not ask, so nothing is refused.
    static let maySetTransport: Bool = {
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        func value(_ name: String) -> Any? { SecTaskCopyValueForEntitlement(task, name as CFString, nil) }
        guard (value("com.apple.security.app-sandbox") as? Bool) == true else { return true }
        let classes = value("com.apple.security.temporary-exception.iokit-user-client-class") as? [String]
        return classes?.contains("IOHIDResourceDeviceUserClient") == true
    }()


    /// The name every virtual controller reports. GameController shows it
    /// as the controller's name and gives no serial, so the name is how
    /// the app knows its own controller there and never reads it as input.
    static let productName = "InputConfig Virtual Controller"
    static func isOwn(controllerName: String?) -> Bool { controllerName == productName }

    /// The controllers GameController lists, without this app's own. Every
    /// reader of that list asks here: counted as a pad, the virtual
    /// controller kept a real one from being read and joined the idle and
    /// reconnect counts.
    static func realControllers() -> [GCController] {
        GCController.controllers().filter { !isOwn(controllerName: $0.vendorName) }
    }

    /// How many of this app's virtual controllers GameController lists.
    static func listedOwnCount() -> Int {
        GCController.controllers().filter { isOwn(controllerName: $0.vendorName) }.count
    }

    /// What the two readers make of every control at once: a control is
    /// as far in as the furthest thing holding it, a button or key row
    /// holds it all the way, and a button driven by an analog input
    /// presses past the half way point.
    static func state(held: Set<GameControllerControl>, analog: [GameControllerControl: Float]) -> VirtualGamepadState {
        state(holders: Dictionary(uniqueKeysWithValues: held.map { ($0, ["held"]) }), analog: analog)
    }

    /// The same from the engine's own table of who holds each control, so
    /// the 120 Hz poll builds no set of its own. `latest` is when each
    /// control was last pressed: of two opposite stick directions held at
    /// once, the one pressed last wins, as a keyboard game takes it, since a
    /// stick cannot point both ways. Without times they cancel.
    /// `cap` holds a side down to a value: a Ramp-up turning the stick
    /// over from that side, pressed after it, glides it back through the
    /// middle instead of being hidden by the side's own hold.
    static func state(holders: [GameControllerControl: Set<String>], analog: [GameControllerControl: Float],
                      latest: [GameControllerControl: Double] = [:],
                      cap: [GameControllerControl: Float] = [:]) -> VirtualGamepadState {
        func amount(_ control: GameControllerControl) -> Float {
            let a = analog[control] ?? 0
            let raw = max(holders[control]?.isEmpty == false ? 1 : 0, a.isFinite ? min(max(a, 0), 1) : 0)
            if let limit = cap[control] { return min(raw, max(0, limit)) }
            return raw
        }
        func axis(_ plus: GameControllerControl, _ minus: GameControllerControl) -> Float {
            let p = amount(plus), m = amount(minus)
            guard p > 0, m > 0 else { return p - m }
            let tp = latest[plus] ?? 0, tm = latest[minus] ?? 0
            if tp == tm { return p - m }
            return tp > tm ? p : -m
        }
        /// A stick goes no further than its round gate: two directions
        /// held together make a diagonal as long as one, as on a real pad,
        /// not one 41% longer.
        func gate(_ x: Float, _ y: Float) -> (Float, Float) {
            let length = (x * x + y * y).squareRoot()
            return length > 1 ? (x / length, y / length) : (x, y)
        }
        func on(_ control: GameControllerControl) -> Bool { amount(control) >= 0.5 }
        var state = VirtualGamepadState()
        let map: [(GameControllerControl, VirtualGamepadState.Buttons)] = [
            (.a, .a), (.b, .b), (.x, .x), (.y, .y), (.leftShoulder, .leftShoulder), (.rightShoulder, .rightShoulder),
            (.view, .view), (.menu, .menu), (.guide, .guide), (.share, .share),
            (.leftStickClick, .leftStick), (.rightStickClick, .rightStick),
            (.dpadUp, .dpadUp), (.dpadDown, .dpadDown), (.dpadLeft, .dpadLeft), (.dpadRight, .dpadRight),
        ]
        for (control, button) in map where on(control) { state.buttons.insert(button) }
        (state.leftX, state.leftY) = gate(axis(.leftStickRight, .leftStickLeft), axis(.leftStickUp, .leftStickDown))
        (state.rightX, state.rightY) = gate(axis(.rightStickRight, .rightStickLeft), axis(.rightStickUp, .rightStickDown))
        state.leftTrigger = amount(.leftTrigger)
        state.rightTrigger = amount(.rightTrigger)
        return state
    }

    static func properties(index: Int, kind: VirtualGamepadKind = .xbox) -> [String: Any] {
        var properties: [String: Any] = [
            kIOHIDProductKey: productName,
            kIOHIDManufacturerKey: "InputConfig",
            kIOHIDSerialNumberKey: serialPrefix + kind.serialTag + "-" + String(index),
            kIOHIDPrimaryUsagePageKey: kHIDPage_GenericDesktop,
            kIOHIDPrimaryUsageKey: kHIDUsage_GD_GamePad,
            kIOHIDDeviceUsagePairsKey: [[kIOHIDDeviceUsagePageKey: kHIDPage_GenericDesktop,
                                         kIOHIDDeviceUsageKey: kHIDUsage_GD_GamePad]],
        ]
        switch kind {
        case .xbox:
            properties[kIOHIDReportDescriptorKey] = Data(VirtualGamepadReport.descriptor)
            properties[kIOHIDVendorIDKey] = VirtualGamepadReport.vendorID
            properties[kIOHIDProductIDKey] = VirtualGamepadReport.productID
            properties[kIOHIDVersionNumberKey] = 0x0509
            properties[kIOHIDTransportKey] = kIOHIDTransportBluetoothValue
            properties[kIOHIDLocationIDKey] = 0x1C0F_0000 + index
            properties[kIOHIDMaxInputReportSizeKey] = VirtualGamepadReport.longestInput
            properties[kIOHIDMaxOutputReportSizeKey] = VirtualGamepadReport.wiredRumbleLength
        case .switchPro:
            properties[kIOHIDReportDescriptorKey] = Data(VirtualSwitchProReport.descriptor)
            properties[kIOHIDVendorIDKey] = VirtualSwitchProReport.vendorID
            properties[kIOHIDProductIDKey] = VirtualSwitchProReport.productID
            properties[kIOHIDVersionNumberKey] = 0x0210
            properties[kIOHIDTransportKey] = kIOHIDTransportUSBValue
            properties[kIOHIDLocationIDKey] = 0x1C0F_3000 + index
            properties[kIOHIDMaxInputReportSizeKey] = VirtualSwitchProReport.inputLength
            properties[kIOHIDMaxOutputReportSizeKey] = VirtualSwitchProReport.outputLength
        case .dualShock4:
            properties[kIOHIDReportDescriptorKey] = Data(VirtualDualShock4Report.descriptor)
            properties[kIOHIDVendorIDKey] = VirtualDualShock4Report.vendorID
            properties[kIOHIDProductIDKey] = VirtualDualShock4Report.productID
            properties[kIOHIDVersionNumberKey] = 0x0100
            properties[kIOHIDTransportKey] = kIOHIDTransportUSBValue
            properties[kIOHIDLocationIDKey] = 0x1C0F_2000 + index
            properties[kIOHIDMaxInputReportSizeKey] = VirtualDualShock4Report.inputLength
            properties[kIOHIDMaxOutputReportSizeKey] = VirtualDualShock4Report.outputLength
            properties[kIOHIDMaxFeatureReportSizeKey] = VirtualDualShock4Report.featureLength
        case .playStation:
            properties[kIOHIDReportDescriptorKey] = Data(VirtualDualSenseReport.descriptor)
            properties[kIOHIDVendorIDKey] = VirtualDualSenseReport.vendorID
            properties[kIOHIDProductIDKey] = VirtualDualSenseReport.productID
            properties[kIOHIDVersionNumberKey] = 0x0100
            properties[kIOHIDTransportKey] = kIOHIDTransportUSBValue
            properties[kIOHIDLocationIDKey] = 0x1C0F_1000 + index
            properties[kIOHIDMaxInputReportSizeKey] = VirtualDualSenseReport.inputLength
            properties[kIOHIDMaxOutputReportSizeKey] = VirtualDualSenseReport.outputLength
            properties[kIOHIDMaxFeatureReportSizeKey] = VirtualDualSenseReport.featureLength
        }
        return properties
    }

    /// How many virtual controllers a preset can press at once: one for
    /// each player of a four-player game.
    static let maxPlayers = 4

    let index: Int
    let kind: VirtualGamepadKind
    private let device: IOHIDUserDevice
    private let queue: DispatchQueue
    private var last = VirtualGamepadState()
    private var closed = false
    /// Whether macOS took this device's connection type as a real pad's
    /// (USB or Bluetooth) in place of "Virtual".
    private(set) var reportsRealTransport = false
    /// A PlayStation pad reports all the time, moved or not, and stamps
    /// each report with a counter and a clock. The timer keeps that up.
    /// On the Xbox kind it repeats the wired state a few times a second:
    /// SDL 3 drops the first wired state after it opens the controller,
    /// so a reader that opens it later still has its first press read.
    private var heartbeat: DispatchSourceTimer?
    /// When the last main report went out, on the device's queue: the
    /// heartbeat skips a tick that would repeat one just sent.
    private var lastReportAt: UInt64 = 0
    private var counter: UInt8 = 0
    /// The wired packets' sequence number.
    private var sequence: UInt8 = 0
    private let opened = DispatchTime.now()
    /// The callbacks are set on main once the device is live and read on
    /// its queue as reports arrive, so both sides go through this lock.
    private let callbackLock = NSLock()
    private var rumbleCallback: (@Sendable (_ strong: Float, _ weak: Float) -> Void)?
    private var feedbackCallback: (@Sendable (_ feedback: VirtualFeedback) -> Void)?
    private var requestCallback: (@Sendable (_ text: String) -> Void)?
    /// A game asked for rumble: the two motors, 0 to 1. Called on the
    /// device's own queue.
    var onRumble: (@Sendable (_ strong: Float, _ weak: Float) -> Void)? {
        get { callbackLock.withLock { rumbleCallback } }
        set { callbackLock.withLock { rumbleCallback = newValue } }
    }
    /// A game asked for rumble, a light or a trigger effect. Called on the
    /// device's own queue.
    var onFeedback: (@Sendable (_ feedback: VirtualFeedback) -> Void)? {
        get { callbackLock.withLock { feedbackCallback } }
        set { callbackLock.withLock { feedbackCallback = newValue } }
    }
    /// Every set and get report request the system sends, for the probe.
    var onRequest: (@Sendable (_ text: String) -> Void)? {
        get { callbackLock.withLock { requestCallback } }
        set { callbackLock.withLock { requestCallback = newValue } }
    }

    /// Every virtual controller that is connected, for the freeze watchdog,
    /// which lets go of them from its own queue while main is hung.
    private static let liveLock = NSLock()
    nonisolated(unsafe) private static let live = NSHashTable<VirtualGamepad>.weakObjects()

    /// Sets every connected virtual controller at rest. Safe from any
    /// thread: each one writes on its own queue.
    static func restAll() {
        let pads = liveLock.withLock { live.allObjects }
        for pad in pads { pad.send(VirtualGamepadState()) }
    }

    init?(index: Int = 1, kind: VirtualGamepadKind = .xbox) {
        guard let device = IOHIDUserDeviceCreateWithProperties(
            kCFAllocatorDefault, Self.properties(index: index, kind: kind) as CFDictionary,
            IOOptionBits(IOHIDUserDeviceOptions.createOnActivate.rawValue)) else { return nil }
        self.index = index
        self.kind = kind
        self.device = device
        queue = DispatchQueue(label: "com.inputconfig.virtual-gamepad.\(index)", qos: .userInteractive)
        IOHIDUserDeviceRegisterSetReportBlock(device) { [weak self] type, reportID, report, length in
            let bytes = Array(UnsafeBufferPointer(start: report, count: length))
            self?.onRequest?("set type \(type.rawValue) id \(reportID) [\(bytes.map { String(format: "%02x", $0) }.joined(separator: " "))]")
            var feedback: VirtualFeedback?
            switch kind {
            case .xbox:
                if reportID == UInt32(VirtualGamepadReport.rumbleReportID)
                    || reportID == UInt32(VirtualGamepadReport.wiredRumbleReportID) {
                    feedback = VirtualGamepadReport.feedback(report: bytes)
                }
            case .playStation:
                if reportID == UInt32(VirtualDualSenseReport.outputReportID) {
                    feedback = VirtualDualSenseReport.feedback(report: bytes)
                }
            case .dualShock4:
                if reportID == UInt32(VirtualDualShock4Report.outputReportID) {
                    feedback = VirtualDualShock4Report.feedback(report: bytes)
                }
            case .switchPro:
                // A reader's command or subcommand is answered, as a real
                // pad answers before it reports; rumble rides along.
                let full = bytes.first == UInt8(truncatingIfNeeded: reportID) ? bytes : [UInt8(truncatingIfNeeded: reportID)] + bytes
                feedback = VirtualSwitchProReport.feedback(report: full)
                if let self, let answer = VirtualSwitchProReport.reply(to: full, state: self.last, timer: self.nextTimer(), index: index) {
                    _ = self.write(answer)
                }
            }
            if let feedback {
                if let strong = feedback.strong, let weak = feedback.weak { self?.onRumble?(strong, weak) }
                self?.onFeedback?(feedback)
            }
            return kIOReturnSuccess
        }
        IOHIDUserDeviceRegisterGetReportBlock(device) { [weak self] type, reportID, report, length in
            self?.onRequest?("get type \(type.rawValue) id \(reportID) max \(length.pointee)")
            let id = UInt8(truncatingIfNeeded: reportID)
            guard type == kIOHIDReportTypeFeature,
                  let answer = kind == .playStation ? VirtualDualSenseReport.feature(id: id, index: index)
                    : kind == .dualShock4 ? VirtualDualShock4Report.feature(id: id, index: index) : nil else {
                return kIOReturnUnsupported
            }
            let count = min(answer.count, length.pointee)
            answer.withUnsafeBufferPointer { report.update(from: $0.baseAddress!, count: count) }
            length.pointee = count
            return kIOReturnSuccess
        }
        IOHIDUserDeviceSetDispatchQueue(device, queue)
        // The device may be released only once its cancel handler has run
        // (IOHIDUserDevice.h): the handler holds the last reference.
        let keep = Unmanaged.passRetained(device)
        IOHIDUserDeviceSetCancelHandler(device) { keep.release() }
        IOHIDUserDeviceActivate(device)
        Self.liveLock.withLock { Self.live.add(self) }
        // macOS marks every device an app makes as "Virtual", whatever it
        // asks for, and some apps take only a controller on a cable or on
        // Bluetooth: one reads nothing from the Xbox kind, another never
        // opens the PlayStation kind. Once the device exists its connection
        // type can be set, to the one a real pad of this kind has. The
        // sandbox allows the set only with the exception entitlement for
        // this user client; without it the set is refused and the device
        // stays as it was.
        if Self.maySetTransport {
            let transport = kind == .xbox ? kIOHIDTransportBluetoothValue : kIOHIDTransportUSBValue
            reportsRealTransport = IOHIDUserDeviceSetProperty(device, kIOHIDTransportKey as CFString, transport as CFString)
        }
        // A pad at rest from its first moment, as a real one reports.
        queue.async { [self] in
            _ = write(report(for: last))
            if kind == .xbox { _ = write(nextWiredState()) }
        }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let every: DispatchTimeInterval = kind == .xbox ? .milliseconds(100) : .milliseconds(8)
        timer.schedule(deadline: .now() + every, repeating: every, leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in
            guard let self, !self.closed else { return }
            switch self.kind {
            case .playStation, .dualShock4, .switchPro:
                let now = DispatchTime.now().uptimeNanoseconds
                guard now &- self.lastReportAt >= 6_000_000 else { return }
                self.lastReportAt = now
                _ = self.write(self.report(for: self.last))
            case .xbox: _ = self.write(self.nextWiredState())
            }
        }
        heartbeat = timer
        timer.resume()
    }

    /// The main report for a state, as this kind of controller sends it.
    /// Called on the device's queue.
    private func report(for state: VirtualGamepadState) -> [UInt8] {
        switch kind {
        case .xbox:
            return VirtualGamepadReport.input(state)
        case .playStation:
            counter &+= 1
            // The pad's clock counts thirds of a microsecond.
            let nanoseconds = DispatchTime.now().uptimeNanoseconds &- opened.uptimeNanoseconds
            return VirtualDualSenseReport.input(state, counter: counter, clock: UInt32(truncatingIfNeeded: nanoseconds &* 3 / 1000))
        case .dualShock4:
            counter &+= 1
            // Its timestamp counts steps of 16 / 3 microseconds.
            let nanoseconds = DispatchTime.now().uptimeNanoseconds &- opened.uptimeNanoseconds
            return VirtualDualShock4Report.input(state, counter: counter, clock: UInt16(truncatingIfNeeded: nanoseconds &* 3 / 16000))
        case .switchPro:
            return VirtualSwitchProReport.input(state, timer: nextTimer())
        }
    }

    /// The Switch pad's report timer, one step a report.
    private func nextTimer() -> UInt8 {
        counter &+= 1
        return counter
    }

    /// The wired state for the last state shown, with the next sequence
    /// number. Called on the device's queue.
    private func nextWiredState() -> [UInt8] {
        sequence &+= 1
        return VirtualGamepadReport.wiredState(last, sequence: sequence)
    }

    /// Shows a state. On an Xbox pad the Xbox button travels in its own
    /// report, sent only when it changes, and each change goes out in the
    /// wired form too.
    func send(_ state: VirtualGamepadState) {
        queue.async { [self] in
            guard !closed, state != last else { return }
            let guideChanged = state.buttons.contains(.guide) != last.buttons.contains(.guide)
            last = state
            lastReportAt = DispatchTime.now().uptimeNanoseconds
            _ = write(report(for: state))
            guard kind == .xbox else { return }
            _ = write(nextWiredState())
            if guideChanged {
                let pressed = state.buttons.contains(.guide)
                _ = write(VirtualGamepadReport.guide(pressed: pressed))
                sequence &+= 1
                _ = write(VirtualGamepadReport.wiredGuide(pressed: pressed, sequence: sequence))
            }
        }
    }

    /// Lets every control go and removes the device.
    func close() {
        queue.async { [self] in
            guard !closed else { return }
            heartbeat?.cancel()
            heartbeat = nil
            if last != VirtualGamepadState() {
                let guideHeld = last.buttons.contains(.guide)
                last = VirtualGamepadState()
                _ = write(report(for: last))
                if kind == .xbox {
                    _ = write(nextWiredState())
                    if guideHeld {
                        _ = write(VirtualGamepadReport.guide(pressed: false))
                        sequence &+= 1
                        _ = write(VirtualGamepadReport.wiredGuide(pressed: false, sequence: sequence))
                    }
                }
            }
            closed = true
            Self.liveLock.withLock { Self.live.remove(self) }
            IOHIDUserDeviceCancel(device)
        }
    }

    private func write(_ report: [UInt8]) -> IOReturn {
        report.withUnsafeBufferPointer {
            IOHIDUserDeviceHandleReportWithTimeStamp(device, mach_absolute_time(), $0.baseAddress!, report.count)
        }
    }

    deinit {
        heartbeat?.cancel()
        if !closed { IOHIDUserDeviceCancel(device) }
    }
}

#if DEBUG
import ApplicationServices

/// DEBUG only: creates one virtual controller, drives a few controls and
/// writes what macOS made of it to tmp/vhidprobe.txt. Answers, on the Mac
/// it runs on: whether the device is created inside the sandbox, whether
/// GameController lists it and under which name, whether each control
/// arrives, and what the system asks the device for.
@MainActor
enum VirtualGamepadProbe {
    private final class Requests: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func add(_ text: String) { lock.lock(); items.append(text); lock.unlock() }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return items }
    }

    /// The whole path: a preset with Virtual Controller outputs started in
    /// the engine, its rows pressed, and GameController asked what the
    /// controller shows. Written to tmp/vpadrows.txt.
    static func runRows(engine: MappingEngine, service: GameControllerService) async {
        var lines: [String] = []
        func pause(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }
        func finish() {
            lines.append("done")
            let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("vpadrows.txt")
            try? lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        }
        guard !engine.isRunning else { lines.append("a preset is running"); finish(); return }
        func pad(_ control: GameControllerControl) -> [OutputAction] { [OutputAction(type: .gameController, controllerControl: control)] }
        let rows = [
            BindingModel(input: .button(0), outputs: pad(.a)),
            BindingModel(input: .button(1), outputs: pad(.leftStickRight)),
            BindingModel(input: .button(2), outputs: pad(.rightTrigger)),
            BindingModel(input: .button(3), outputs: pad(.dpadDown)),
        ]
        let preset = Preset(name: "Virtual pad probe", tag: "Tests", joysticks: [JoystickMapping(tag: "Pad", bindings: rows)])
        let keys = rows.map { MappingEngine.rowKey(group: 0, row: $0.id) }
        engine.debugQuiet = true
        engine.debugStartQuiet(preset)
        defer { engine.debugQuiet = false }
        var own: GCController?
        for tick in 0..<40 {
            await pause(0.1)
            engine.debugPollOnce()
            own = GCController.controllers().first { VirtualGamepad.isOwn(controllerName: $0.vendorName) }
            if own != nil { lines.append("GameController listed the preset's controller after \(Double(tick + 1) / 10) s"); break }
        }
        guard let own, let profile = own.extendedGamepad else {
            lines.append("no virtual controller in GameController")
            engine.debugStopQuiet()
            finish()
            return
        }
        service.refreshControllers()
        lines.append("app slots while it is connected: \(service.controllerNames.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" })")
        func hold(_ index: Int, _ name: String, read: () -> String) async {
            engine.debugHold(keys[index], true)
            for _ in 0..<4 { engine.debugPollOnce(); await pause(0.06) }
            lines.append("\(name) held: \(read())")
            engine.debugHold(keys[index], false)
            for _ in 0..<4 { engine.debugPollOnce(); await pause(0.06) }
            lines.append("\(name) let go: \(read())")
        }
        await hold(0, "A") { "A \(profile.buttonA.isPressed)" }
        await hold(1, "left stick right") { "x \(profile.leftThumbstick.xAxis.value)" }
        await hold(2, "right trigger") { "RT \(profile.rightTrigger.value)" }
        await hold(3, "D-pad down") { "y \(profile.dpad.yAxis.value)" }
        engine.debugHold(keys[0], true)
        for _ in 0..<4 { engine.debugPollOnce(); await pause(0.06) }
        engine.debugStopQuiet()
        await pause(1.5)
        lines.append("after the preset stopped with A held: \(GCController.controllers().map { $0.vendorName ?? "?" })")
        finish()
    }

    /// What a game reads for each stick position sent: both sticks pushed
    /// right, then up, then on a diagonal, by steps from a little to all
    /// the way, each read back through GameController. Only the sticks
    /// move. Written to tmp/vstickprobe.txt.
    static func runSticks(kind: VirtualGamepadKind) async {
        var lines: [String] = []
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("vstickprobe.txt")
        func save() { try? lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8) }
        func pause(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }
        let before = GCController.controllers()
        guard let pad = VirtualGamepad(index: 8, kind: kind) else { lines.append("create: refused"); lines.append("done"); save(); return }
        var listed: GCController?
        for _ in 0..<60 {
            await pause(0.1)
            listed = GCController.controllers().first { c in !before.contains { $0 === c } }
            if listed != nil { break }
        }
        guard let profile = listed?.extendedGamepad else { lines.append("not listed"); lines.append("done"); save(); pad.close(); return }
        lines.append("kind \(kind.rawValue), category \(listed?.productCategory ?? "?")")
        let steps: [Float] = [0.02, 0.04, 0.06, 0.08, 0.1, 0.12, 0.14, 0.16, 0.18, 0.2, 0.25, 0.3, 0.4, 0.5, 0.6, 0.7, 0.8, 0.9, 0.95, 1]
        func read(_ name: String, _ x: Float, _ y: Float) async {
            var state = VirtualGamepadState()
            state.leftX = x; state.leftY = y; state.rightX = x; state.rightY = y
            pad.send(state)
            await pause(0.12)
            lines.append(String(format: "%@ sent %.2f %.2f  left %.4f %.4f  right %.4f %.4f", name, x, y,
                                profile.leftThumbstick.xAxis.value, profile.leftThumbstick.yAxis.value,
                                profile.rightThumbstick.xAxis.value, profile.rightThumbstick.yAxis.value))
        }
        for v in steps { await read("right", v, 0) }
        for v in steps { await read("left ", -v, 0) }
        for v in steps { await read("up   ", 0, v) }
        for v in steps { await read("diag ", v, v) }
        pad.send(VirtualGamepadState())
        await pause(0.2)
        pad.close()
        lines.append("done")
        save()
    }

    /// The PlayStation kind beside another app: creates a virtual
    /// DualSense, notes what macOS and this app make of it, then taps D-pad
    /// right every few seconds for `seconds`, so an app that reads
    /// PlayStation pads can be watched reacting. With `shouldersOnly` it
    /// presses nothing but R1 and L1 in turn, for a game that is running. Every request the system
    /// or another app sends the device is kept. Written to
    /// tmp/vpsprobe.txt as it goes.
    static func runPlayStation(service: GameControllerService, seconds: Double, shouldersOnly: Bool = false, kind: VirtualGamepadKind = .playStation) async {
        var lines: [String] = []
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("vpsprobe.txt")
        func save() { try? lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8) }
        func pause(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }

        lines.append("entitled \(VirtualGamepad.isEntitled)")
        let before = GCController.controllers()
        lines.append("GameController before: \(before.map { $0.vendorName ?? "?" })")
        let requests = Requests()
        guard let pad = VirtualGamepad(index: 8, kind: kind) else {
            lines.append("create: refused")
            lines.append("done")
            save()
            return
        }
        let created = Date()
        pad.onRequest = { requests.add(String(format: "%7.0f ms  ", Date().timeIntervalSince(created) * 1000) + $0) }
        lines.append("create: ok")
        save()

        var listed: GCController?
        for tick in 0..<60 {
            await pause(0.1)
            listed = GCController.controllers().first { c in !before.contains { $0 === c } }
            if listed != nil { lines.append("GameController listed it after \(Double(tick + 1) / 10) s"); break }
        }
        if let c = listed {
            lines.append("name \(c.vendorName ?? "nil"), category \(c.productCategory), extended \(c.extendedGamepad != nil), motion \(c.motion != nil), haptics \(c.haptics != nil), battery \(c.battery != nil)")
            let identity = SonyPadIdentity.of(controller: c)
            lines.append("identity serial \(identity?.serial ?? "nil"), unique \(identity?.uniqueID ?? "nil"), own by serial \(VirtualGamepad.isOwn(serial: identity?.serial)), own by name \(VirtualGamepad.isOwn(controllerName: c.vendorName))")
        } else {
            lines.append("GameController did not list it in 6 s")
        }
        lines.append("app slots with it: \(service.controllerNames.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" })")
        lines.append("connection type set as a real pad's: \(pad.reportsRealTransport)")
        if !shouldersOnly, let profile = listed?.extendedGamepad {
            func drive(_ name: String, _ change: (inout VirtualGamepadState) -> Void, read: (GCExtendedGamepad) -> String) async {
                var state = VirtualGamepadState()
                change(&state)
                pad.send(state)
                await pause(0.25)
                lines.append("\(name): \(read(profile))")
                pad.send(VirtualGamepadState())
                await pause(0.15)
            }
            await drive("A as Cross") { $0.buttons = [.a] } read: { "A \($0.buttonA.isPressed) B \($0.buttonB.isPressed) X \($0.buttonX.isPressed) Y \($0.buttonY.isPressed)" }
            await drive("X as Square") { $0.buttons = [.x] } read: { "A \($0.buttonA.isPressed) B \($0.buttonB.isPressed) X \($0.buttonX.isPressed) Y \($0.buttonY.isPressed)" }
            await drive("left stick right and up") { $0.leftX = 1; $0.leftY = 1 } read: { "x \($0.leftThumbstick.xAxis.value) y \($0.leftThumbstick.yAxis.value)" }
            await drive("left stick half right") { $0.leftX = 0.5 } read: { "x \($0.leftThumbstick.xAxis.value)" }
            await drive("right stick half up") { $0.rightY = 0.5 } read: { "y \($0.rightThumbstick.yAxis.value)" }
            await drive("triggers") { $0.leftTrigger = 1; $0.rightTrigger = 0.5 } read: { "L2 \($0.leftTrigger.value) R2 \($0.rightTrigger.value)" }
            await drive("D-pad up") { $0.buttons = [.dpadUp] } read: { "x \($0.dpad.xAxis.value) y \($0.dpad.yAxis.value)" }
            await drive("Options Create") { $0.buttons = [.menu, .view] } read: { "Menu \($0.buttonMenu.isPressed) Options \($0.buttonOptions?.isPressed ?? false)" }
            lines.append("every button GameController names: \((listed?.physicalInputProfile.buttons ?? [:]).keys.sorted())")
        }
        save()

        // The watched part: one tap of D-pad right every 2.5 seconds.
        var taps = 0
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            var state = VirtualGamepadState()
            // Beside a live game only the two shoulder buttons go out, right
            // then left in turn: a menu's tab moves over and back, and
            // nothing in the game is chosen or changed.
            let button: VirtualGamepadState.Buttons = !shouldersOnly ? .dpadRight : (taps % 2 == 0 ? .rightShoulder : .leftShoulder)
            state.buttons = [button]
            pad.send(state)
            await pause(0.18)
            pad.send(VirtualGamepadState())
            taps += 1
            lines.append("tap \(taps) of \(!shouldersOnly ? "D-pad right" : (taps % 2 == 1 ? "R1" : "L1")) at \(Date())")
            save()
            await pause(2.32)
        }
        // Every read in the order it came, with its time since the device
        // appeared, then the writes counted by their first bytes.
        let all = requests.all
        func body(_ r: String) -> String { String(r.dropFirst(12)) }
        lines.append("requests to the device: \(all.count)")
        lines.append(contentsOf: all.filter { body($0).hasPrefix("get") }.prefix(60).map { "  " + $0 })
        var counts: [String: Int] = [:]
        var first: [String: String] = [:]
        var order: [String] = []
        for r in all where body(r).hasPrefix("set") {
            let key = String(body(r).prefix(60))
            if counts[key] == nil { order.append(key); first[key] = String(r.prefix(10)) }
            counts[key, default: 0] += 1
        }
        lines.append(contentsOf: order.prefix(40).map { "  \(counts[$0] ?? 0) x \($0)... first at \(first[$0] ?? "")" })
        pad.close()
        await pause(1.5)
        lines.append("GameController after close: \(GCController.controllers().map { $0.vendorName ?? "?" })")
        lines.append("done")
        save()
    }

    static func run(service: GameControllerService) async {
        var lines: [String] = []
        func finish() {
            lines.append("done")
            let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("vhidprobe.txt")
            try? lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        }
        func pause(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }

        lines.append("entitled \(VirtualGamepad.isEntitled), accessibility \(AXIsProcessTrusted())")
        let before = GCController.controllers()
        lines.append("GameController before: \(before.map { $0.vendorName ?? "?" })")
        lines.append("app slots before: \(service.controllerNames.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" })")

        let requests = Requests()
        guard let pad = VirtualGamepad(index: 9) else {
            lines.append("create: refused")
            finish()
            return
        }
        pad.onRequest = { requests.add($0) }
        lines.append("create: ok")

        var listed: GCController?
        for tick in 0..<60 {
            await pause(0.1)
            listed = GCController.controllers().first { c in !before.contains { $0 === c } }
            if listed != nil { lines.append("GameController listed it after \(Double(tick + 1) / 10) s"); break }
        }
        if let c = listed {
            lines.append("name \(c.vendorName ?? "nil"), category \(c.productCategory), extended \(c.extendedGamepad != nil), haptics \(c.haptics != nil), battery \(c.battery != nil)")
            let identity = SonyPadIdentity.of(controller: c)
            lines.append("identity serial \(identity?.serial ?? "nil"), unique \(identity?.uniqueID ?? "nil"), own \(VirtualGamepad.isOwn(serial: identity?.serial))")
        } else {
            lines.append("GameController did not list it in 6 s")
        }

        // The device as IOKit shows it.
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerSetDeviceMatching(manager, [kIOHIDVendorIDKey: VirtualGamepadReport.vendorID,
                                                kIOHIDProductIDKey: VirtualGamepadReport.productID] as CFDictionary)
        let devices = (IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice>) ?? []
        for device in devices {
            func text(_ key: String) -> String { (IOHIDDeviceGetProperty(device, key as CFString)).map { "\($0)" } ?? "nil" }
            let serial = IOHIDDeviceGetProperty(device, kIOHIDSerialNumberKey as CFString) as? String
            lines.append("IOKit device: product \(text(kIOHIDProductKey)), transport \(text(kIOHIDTransportKey)), serial \(serial ?? "nil"), own \(VirtualGamepad.isOwn(serial: serial)), GameController supports \(GCController.supportsHIDDevice(device))")
        }
        if devices.isEmpty { lines.append("IOKit device: none with this vendor and product") }

        // Each control, sent and read back through GameController.
        func drive(_ name: String, _ change: (inout VirtualGamepadState) -> Void, read: (GCExtendedGamepad) -> String) async {
            var state = VirtualGamepadState()
            change(&state)
            pad.send(state)
            await pause(0.25)
            let seen = listed?.extendedGamepad.map(read) ?? "no profile"
            lines.append("\(name): \(seen)")
            pad.send(VirtualGamepadState())
            await pause(0.15)
        }
        await drive("A") { $0.buttons = [.a] } read: { "A \($0.buttonA.isPressed) B \($0.buttonB.isPressed)" }
        await drive("Y") { $0.buttons = [.y] } read: { "Y \($0.buttonY.isPressed) X \($0.buttonX.isPressed)" }
        await drive("LB RB") { $0.buttons = [.leftShoulder, .rightShoulder] } read: { "LB \($0.leftShoulder.isPressed) RB \($0.rightShoulder.isPressed)" }
        await drive("left stick right and up") { $0.leftX = 1; $0.leftY = 1 } read: { "x \($0.leftThumbstick.xAxis.value) y \($0.leftThumbstick.yAxis.value)" }
        await drive("right stick left and down") { $0.rightX = -1; $0.rightY = -1 } read: { "x \($0.rightThumbstick.xAxis.value) y \($0.rightThumbstick.yAxis.value)" }
        await drive("triggers") { $0.leftTrigger = 1; $0.rightTrigger = 0.5 } read: { "LT \($0.leftTrigger.value) RT \($0.rightTrigger.value)" }
        await drive("D-pad up") { $0.buttons = [.dpadUp] } read: { "x \($0.dpad.xAxis.value) y \($0.dpad.yAxis.value)" }
        await drive("stick clicks") { $0.buttons = [.leftStick, .rightStick] } read: { "LS \($0.leftThumbstickButton?.isPressed ?? false) RS \($0.rightThumbstickButton?.isPressed ?? false)" }
        await drive("Menu View") { $0.buttons = [.menu, .view] } read: { "Menu \($0.buttonMenu.isPressed) View \($0.buttonOptions?.isPressed ?? false)" }
        func down(_ pad: GCExtendedGamepad) -> String {
            let pressed = (listed?.physicalInputProfile.buttons ?? [:]).filter { $0.value.isPressed }.keys.sorted()
            return "profile \(type(of: pad)), pressed \(pressed)"
        }
        await drive("Share") { $0.buttons = [.share] } read: { pad in
            "Share \((pad as? GCXboxGamepad)?.buttonShare?.isPressed ?? false), \(down(pad))"
        }
        await drive("Xbox button") { $0.buttons = [.guide] } read: { "Home \($0.buttonHome?.isPressed ?? false), \(down($0))" }
        lines.append("every button GameController names: \((listed?.physicalInputProfile.buttons ?? [:]).keys.sorted())")
        // What a game that reads HID itself (SDL, Steam) gets: the element
        // values of the device, asked for after a press of each kind.
        if let device = devices.first(where: { VirtualGamepad.isOwn(serial: IOHIDDeviceGetProperty($0, kIOHIDSerialNumberKey as CFString) as? String) }) {
            let opened = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone))
            lines.append("HID client open: \(opened == kIOReturnSuccess ? "ok" : String(format: "0x%08X", opened))")
            let elements = (IOHIDDeviceCopyMatchingElements(device, nil, IOOptionBits(kIOHIDOptionsTypeNone)) as? [IOHIDElement]) ?? []
            func value(page: Int, usage: Int) -> Int? {
                guard let e = elements.first(where: { Int(IOHIDElementGetUsagePage($0)) == page && Int(IOHIDElementGetUsage($0)) == usage }) else { return nil }
                var ref: Unmanaged<IOHIDValue> = Unmanaged.passUnretained(IOHIDValueCreateWithIntegerValue(kCFAllocatorDefault, e, 0, 0))
                guard IOHIDDeviceGetValue(device, e, &ref) == kIOReturnSuccess else { return nil }
                return IOHIDValueGetIntegerValue(ref.takeUnretainedValue())
            }
            func hid(_ name: String, _ change: (inout VirtualGamepadState) -> Void, _ read: () -> String) async {
                var state = VirtualGamepadState()
                change(&state)
                pad.send(state)
                await pause(0.2)
                lines.append("HID \(name): \(read())")
                pad.send(VirtualGamepadState())
                await pause(0.1)
            }
            await hid("A") { $0.buttons = [.a] } _: { "button 1 = \(value(page: 9, usage: 1).map(String.init) ?? "nil")" }
            await hid("Share") { $0.buttons = [.share] } _: { "consumer record = \(value(page: 0x0C, usage: 0xB2).map(String.init) ?? "nil")" }
            await hid("Xbox button") { $0.buttons = [.guide] } _: {
                "button 13 = \(value(page: 9, usage: 13).map(String.init) ?? "nil"), system main menu = \(value(page: 1, usage: 0x85).map(String.init) ?? "nil")"
            }
            await hid("left stick right") { $0.leftX = 1 } _: { "X = \(value(page: 1, usage: 0x30).map(String.init) ?? "nil")" }
            await hid("right trigger") { $0.rightTrigger = 1 } _: { "accelerator = \(value(page: 2, usage: 0xC4).map(String.init) ?? "nil")" }
            IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
        }

        // What this app's own reading makes of it: it must not treat its
        // own virtual controller as input.
        lines.append("app slots with it: \(service.controllerNames.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" })")
        lines.append("requests from the system: \(requests.all.isEmpty ? "none" : "")")
        lines.append(contentsOf: requests.all.prefix(40).map { "  " + $0 })

        pad.close()
        await pause(1.5)
        lines.append("GameController after close: \(GCController.controllers().map { $0.vendorName ?? "?" })")
        finish()
    }
}
#endif
