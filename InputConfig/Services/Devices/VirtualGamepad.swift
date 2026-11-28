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

    /// Report 0x01 for a state, with its ID.
    static func input(_ state: VirtualGamepadState) -> [UInt8] {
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

    /// What the two readers make of every control at once: a control is
    /// as far in as the furthest thing holding it, a button or key row
    /// holds it all the way, and a button driven by an analog input
    /// presses past the half way point.
    static func state(held: Set<GameControllerControl>, analog: [GameControllerControl: Float]) -> VirtualGamepadState {
        state(holders: Dictionary(uniqueKeysWithValues: held.map { ($0, ["held"]) }), analog: analog)
    }

    /// The same from the engine's own table of who holds each control, so
    /// the 120 Hz poll builds no set of its own.
    static func state(holders: [GameControllerControl: Set<String>], analog: [GameControllerControl: Float]) -> VirtualGamepadState {
        func amount(_ control: GameControllerControl) -> Float {
            let a = analog[control] ?? 0
            return max(holders[control]?.isEmpty == false ? 1 : 0, a.isFinite ? min(max(a, 0), 1) : 0)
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
        state.leftX = amount(.leftStickRight) - amount(.leftStickLeft)
        state.leftY = amount(.leftStickUp) - amount(.leftStickDown)
        state.rightX = amount(.rightStickRight) - amount(.rightStickLeft)
        state.rightY = amount(.rightStickUp) - amount(.rightStickDown)
        state.leftTrigger = amount(.leftTrigger)
        state.rightTrigger = amount(.rightTrigger)
        return state
    }

    static func properties(index: Int) -> [String: Any] {
        [
            kIOHIDReportDescriptorKey: Data(VirtualGamepadReport.descriptor),
            kIOHIDVendorIDKey: VirtualGamepadReport.vendorID,
            kIOHIDProductIDKey: VirtualGamepadReport.productID,
            kIOHIDVersionNumberKey: 0x0509,
            kIOHIDProductKey: productName,
            kIOHIDManufacturerKey: "InputConfig",
            kIOHIDSerialNumberKey: serialPrefix + String(index),
            kIOHIDTransportKey: kIOHIDTransportBluetoothValue,
            kIOHIDLocationIDKey: 0x1C0F_0000 + index,
            kIOHIDMaxInputReportSizeKey: VirtualGamepadReport.inputLength,
            kIOHIDMaxOutputReportSizeKey: VirtualGamepadReport.rumbleLength,
            kIOHIDPrimaryUsagePageKey: kHIDPage_GenericDesktop,
            kIOHIDPrimaryUsageKey: kHIDUsage_GD_GamePad,
            kIOHIDDeviceUsagePairsKey: [[kIOHIDDeviceUsagePageKey: kHIDPage_GenericDesktop,
                                         kIOHIDDeviceUsageKey: kHIDUsage_GD_GamePad]],
        ]
    }

    let index: Int
    private let device: IOHIDUserDevice
    private let queue: DispatchQueue
    private var last = VirtualGamepadState()
    private var closed = false
    /// A game asked for rumble: the two motors, 0 to 1. Called on the
    /// device's own queue.
    var onRumble: (@Sendable (_ strong: Float, _ weak: Float) -> Void)?
    /// Every set and get report request the system sends, for the probe.
    var onRequest: (@Sendable (_ text: String) -> Void)?

    init?(index: Int = 1) {
        guard let device = IOHIDUserDeviceCreateWithProperties(
            kCFAllocatorDefault, Self.properties(index: index) as CFDictionary,
            IOOptionBits(IOHIDUserDeviceOptions.createOnActivate.rawValue)) else { return nil }
        self.index = index
        self.device = device
        queue = DispatchQueue(label: "com.inputconfig.virtual-gamepad.\(index)", qos: .userInteractive)
        IOHIDUserDeviceRegisterSetReportBlock(device) { [weak self] type, reportID, report, length in
            let bytes = Array(UnsafeBufferPointer(start: report, count: length))
            self?.onRequest?("set type \(type.rawValue) id \(reportID) [\(bytes.map { String(format: "%02x", $0) }.joined(separator: " "))]")
            if reportID == UInt32(VirtualGamepadReport.rumbleReportID),
               let rumble = VirtualGamepadReport.rumble(report: bytes) {
                self?.onRumble?(rumble.strong, rumble.weak)
            }
            return kIOReturnSuccess
        }
        IOHIDUserDeviceRegisterGetReportBlock(device) { [weak self] type, reportID, _, length in
            self?.onRequest?("get type \(type.rawValue) id \(reportID) max \(length.pointee)")
            return kIOReturnUnsupported
        }
        IOHIDUserDeviceSetDispatchQueue(device, queue)
        IOHIDUserDeviceActivate(device)
        // A pad at rest from its first moment, as a real one reports.
        queue.async { [self] in _ = write(VirtualGamepadReport.input(last)) }
    }

    /// Shows a state. The Xbox button travels in its own report, sent only
    /// when it changes.
    func send(_ state: VirtualGamepadState) {
        queue.async { [self] in
            guard !closed, state != last else { return }
            let guideChanged = state.buttons.contains(.guide) != last.buttons.contains(.guide)
            last = state
            _ = write(VirtualGamepadReport.input(state))
            if guideChanged { _ = write(VirtualGamepadReport.guide(pressed: state.buttons.contains(.guide))) }
        }
    }

    /// Lets every control go and removes the device.
    func close() {
        queue.async { [self] in
            guard !closed else { return }
            if last != VirtualGamepadState() {
                _ = write(VirtualGamepadReport.input(VirtualGamepadState()))
                _ = write(VirtualGamepadReport.guide(pressed: false))
            }
            closed = true
            IOHIDUserDeviceCancel(device)
        }
    }

    private func write(_ report: [UInt8]) -> IOReturn {
        report.withUnsafeBufferPointer {
            IOHIDUserDeviceHandleReportWithTimeStamp(device, mach_absolute_time(), $0.baseAddress!, report.count)
        }
    }

    deinit { if !closed { IOHIDUserDeviceCancel(device) } }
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
