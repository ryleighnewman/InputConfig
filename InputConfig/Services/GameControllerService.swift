import Foundation
import Darwin
import QuartzCore
import GameController
import Combine
import AppKit
import IOKit.hid

/// Readable info about a connected controller.
///
/// Equatable so the 30 s details refresh can skip re-assigning the
/// @Published `controllerDetails` dict when nothing actually changed.
/// `connectedAt` is intentionally excluded from the comparison - it's
/// always slightly different per refresh and we don't want that to
/// invalidate equality and trigger a view storm.
struct ControllerInfo: Equatable {
    var name: String
    var productCategory: String
    var hasExtendedGamepad: Bool
    var hasLight: Bool
    var hasBattery: Bool
    var batteryLevel: Float?
    var batteryState: String?
    var buttonCount: Int
    var axisCount: Int
    var supportsMotion: Bool
    var connectedAt: Date = Date()
    var hasTouchpad: Bool = false
    var hasMicroGamepad: Bool = false
    var physicalButtonNames: [String] = []
    var brand: ControllerBrand = .unknown
    /// Stick axes and triggers the device really has, when known. `axisCount`
    /// is the highest axis index in use, so a pad with one stick and two
    /// triggers reports 6 there (triggers sit at 4 and 5) and 2 and 2 here.
    /// nil means only `axisCount` is known.
    var stickAxisCount: Int? = nil
    var triggerCount: Int? = nil
    /// Axes past the triggers (index 6 and up: sliders, dials, throttles).
    var extraAxisCount: Int = 0

    /// Axes to show the user: the real sticks plus triggers when known,
    /// and any extra axes.
    var shownAxisCount: Int {
        stickAxisCount.map { $0 + (triggerCount ?? 0) + extraAxisCount } ?? axisCount
    }

    static func == (lhs: ControllerInfo, rhs: ControllerInfo) -> Bool {
        return lhs.name == rhs.name
            && lhs.productCategory == rhs.productCategory
            && lhs.hasExtendedGamepad == rhs.hasExtendedGamepad
            && lhs.hasLight == rhs.hasLight
            && lhs.hasBattery == rhs.hasBattery
            && lhs.batteryLevel == rhs.batteryLevel
            && lhs.batteryState == rhs.batteryState
            && lhs.buttonCount == rhs.buttonCount
            && lhs.axisCount == rhs.axisCount
            && lhs.supportsMotion == rhs.supportsMotion
            && lhs.hasTouchpad == rhs.hasTouchpad
            && lhs.hasMicroGamepad == rhs.hasMicroGamepad
            && lhs.physicalButtonNames == rhs.physicalButtonNames
            && lhs.brand == rhs.brand
            && lhs.stickAxisCount == rhs.stickAxisCount
            && lhs.triggerCount == rhs.triggerCount
            && lhs.extraAxisCount == rhs.extraAxisCount
    }
}

/// Represents the current state of a connected controller
struct ControllerState {
    var buttons: [Int: Float] = [:]   // button index -> value (0.0 or 1.0)
    var axes: [Int: Float] = [:]      // axis index -> value (-1.0 to 1.0)
    var hats: [Int: (x: Float, y: Float)] = [:] // hat index -> (x, y) direction
    /// Motion-sensor channels - populated when the controller exposes a
    /// non-nil `motion` property (DualSense, DualShock 4, Switch Pro,
    /// Joy-Con). nil otherwise. Channel-keyed Float so MappingEngine can
    /// treat them like axis values.
    var motion: [MotionChannel: Float] = [:]
    /// Radians the controller actually turned around each gyro axis since
    /// the previous poll, summed from every sensor sample (drift removed).
    /// The pointer path uses this, not the rate, so a movement and its
    /// exact reverse cancel to zero no matter how fast either was.
    var motionAngle: [MotionChannel: Float] = [:]
    /// Extra radians this poll from the accelerometer anchor on pitch: the
    /// amount the fused estimate moved beyond what the gyro reported. The
    /// pointer path adds it untouched (no tightening, no gate), so the
    /// pointer always ends where the controller's real angle says.
    var motionCorrection: [MotionChannel: Float] = [:]
    /// Absolute tilt in radians, fused gyro + accelerometer, keyed by the
    /// gyro channel that rotates about that axis: `.gyroX` is pitch (nose
    /// up positive), `.gyroY` is roll (right side down positive). The
    /// pointing path positions the pointer from these.
    var motionAbsolute: [MotionChannel: Float] = [:]
    /// Detents a relative axis (a knob, a scroll wheel) turned this report, signed; nothing reads it yet.
    var relativeSteps: [Int: Int] = [:]

    /// Pre-size the backing dictionaries so the per-frame population in the
    /// 120 Hz poll loop (and the 30 Hz raw-input refresh) does not repeatedly
    /// rehash as it inserts. A controller reports up to ~21 buttons and 6
    /// axes; reserving once per fresh state removes that steady-state growth
    /// churn on the main actor without changing any read logic or output.
    init() {
        buttons.reserveCapacity(24)
        axes.reserveCapacity(8)
        hats.reserveCapacity(4)
        motion.reserveCapacity(8)
    }
}

/// One observed press from a physical input profile button.
struct PhysicalPressLog: Identifiable {
    let id = UUID()
    let slot: Int
    let name: String
    let mappedIndex: Int?
    let at: Date
}

/// Diagnostic log of recent physical button presses, shown only in the
/// Settings "Live press log". Kept OUT of GameControllerService so its
/// high-frequency, per-press updates don't invalidate the root ContentView,
/// which observes the controller service.
@MainActor
final class PhysicalPressLogStore: ObservableObject {
    static let shared = PhysicalPressLogStore()
    private init() {}

    @Published var recent: [PhysicalPressLog] = []

    func log(slot: Int, name: String, mappedIndex: Int?) {
        recent.insert(PhysicalPressLog(slot: slot, name: name, mappedIndex: mappedIndex, at: Date()), at: 0)
        if recent.count > 30 {
            recent.removeLast(recent.count - 30)
        }
    }
}

/// Holds an NSProcessInfo activity while anything needs full-rate timers
/// in the background, and drops it the moment nothing does.
@MainActor
final class AppActivity {
    static let shared = AppActivity()
    private var reasons: Set<String> = []
    private var token: NSObjectProtocol?
    private init() {}

    func retain(_ reason: String) {
        reasons.insert(reason)
        guard token == nil else { return }
        token = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep],
            reason: "Keeping controller input and light timers at full rate")
    }

    func release(_ reason: String) {
        reasons.remove(reason)
        guard reasons.isEmpty, let t = token else { return }
        ProcessInfo.processInfo.endActivity(t)
        token = nil
    }

    /// The engine announces itself through notifications; follow them.
    func observeEngine() {
        NotificationCenter.default.addObserver(forName: MappingEngine.didStartNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.retain("engine") }
            // The DualSense report stream is the engine's own call now (see
            // MappingEngine.updateSupplementWanted): it is wanted only by a
            // preset that reads the PS button, mute, FN or a paddle.
            RawHIDGamepadService.shared.setDecodingWanted(true, reason: "engine")
            // The Steam Controller's lizard mode is set by the engine at the
            // end of start, where it knows whether outputs are paused.
        }
        NotificationCenter.default.addObserver(forName: MappingEngine.didStopNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.release("engine") }
            RawHIDGamepadService.shared.setDecodingWanted(false, reason: "engine")
            SteamControllerService.shared.setLizardModeOff(false)
        }
    }
}

/// The two live-input sets the editor lights its rows from, kept away
/// from the service and engine objects that the whole window observes.
/// Publishing them from those objects re-rendered the root view, the
/// sidebar and the log on every input edge: with frosted layers that
/// meant the main thread waiting on the WindowServer while the engine's
/// own poll timer, which shares that thread, fired late. That was the
/// touchpad lag whenever the visualizer was on screen. Only the editor's
/// row list observes this store.
@MainActor
final class LiveInputStore: ObservableObject {
    static let shared = LiveInputStore()
    /// Raw controller activity: buttons, axes, hats, zones and gestures.
    @Published var raw: Set<String> = []
    /// What the running preset considers active, 10 Hz at most.
    @Published var active: Set<String> = []
    private init() {}
}

/// Manages game controller detection and input reading
@MainActor
class GameControllerService: ObservableObject {
    @Published var connectedControllers: [GCController] = [] {
        didSet { if connectedControllers.isEmpty != oldValue.isEmpty { inputSourcesChanged() } }
    }
    @Published var controllerNames: [Int: String] = [:]
    @Published var controllerDetails: [Int: ControllerInfo] = [:] {
        didSet { rememberSeenNames() }
    }
    // Not @Published: no view observes these (LED state is driven to hardware
    // and the RGB/brightness UI reads rgbCycleActive/lightPresets instead), so
    // publishing fired the whole service's objectWillChange on every 10 Hz RGB
    // tick for zero UI benefit. Plain vars: identical internal reads/writes.
    var lightColors: [Int: (r: Float, g: Float, b: Float)] = [:]
    var lightBrightness: [Int: UInt8] = [:] // 0=off, 1=dim, 2=bright
    // NOTE: there used to be a `@Published var lastInput` here that every
    // scan handler wrote on every input event. Nothing read it, but each
    // write fired objectWillChange on this service at the controller's
    // report rate (250+ Hz on Bluetooth), forcing a full re-layout of every
    // observing view. Held sticks pinned the main thread at 90%+ CPU.
    // Not @Published: no view reads it (the engine reads it in functions,
    // the overlay and the editor keep their own state), and each Scan's two
    // writes re-ran every view observing this service, the editor's whole
    // body and its groups among them, for nothing they show.
    var isScanning: Bool = false {
        didSet {
            if isScanning != oldValue {
                applyShareGestures()
                SteamControllerService.shared.holdLizardModeOffForScan(isScanning)
            }
        }
    }

    /// Buttons the running preset has rows on, set by the engine. Share,
    /// Create and Capture are taken from macOS's screenshot and recording
    /// gesture only while a running preset uses them or Scan is waiting;
    /// otherwise they keep doing what macOS does with them.
    var buttonsInUse: Set<Int> = [] {
        didSet { if buttonsInUse != oldValue { applyShareGestures() } }
    }

    /// The emergency-stop hold's buttons while a preset runs: delivered to
    /// the app as well as to macOS, so the screenshot shortcut keeps working
    /// and the hold still arrives.
    var emergencyButtons: Set<Int> = [] {
        didSet { if emergencyButtons != oldValue { applyShareGestures() } }
    }

    private static let shareElementWords = ["Share", "Create", "Capture"]

    /// Hands Share, Create and Capture presses to the app or back to macOS.
    func applyShareGestures() {
        for (slot, controller) in connectedControllers.enumerated() {
            applyShareGestures(to: controller, slot: slot)
        }
    }

    private func applyShareGestures(to controller: GCController, slot: Int) {
        let brand = controllerDetails[slot]?.brand ?? ControllerTypeDetector.detect(controller)
        func state(_ name: String) -> GCControllerElement.SystemGestureState {
            let index = Self.firedIndex(forElement: name, brand: brand)
            if isScanning || index.map(buttonsInUse.contains) == true { return .disabled }
            return index.map(emergencyButtons.contains) == true ? .alwaysReceive : .enabled
        }
        for (name, button) in controller.physicalInputProfile.buttons
        where Self.shareElementWords.contains(where: { name.contains($0) }) {
            button.preferredSystemGestureState = state(name)
        }
        // A DualSense's Create and a DualShock 4's Share arrive as the
        // Options element, which the names above miss.
        if controller.extendedGamepad is GCDualSenseGamepad || controller.extendedGamepad is GCDualShockGamepad,
           let options = controller.extendedGamepad?.buttonOptions {
            options.preferredSystemGestureState = state("Button Options")
        }
    }
    /// Serialized input event strings (e.g. "btn 5", "axi 0 +") that are
    /// currently pressed / deflected across *any* connected controller.
    /// Refreshed at 10 Hz independent of the mapping engine, so the editor's
    /// binding row highlight works even when no preset is running.
    /// Not published here on purpose: see LiveInputStore. The store gets
    /// the same value on every change.
    var rawActiveInputs: Set<String> = [] {
        didSet { LiveInputStore.shared.raw = rawActiveInputs }
    }

    /// When true, the Quick Tour has injected a synthetic DualSense
    /// Edge entry into `controllerDetails[0]` so the visualizer can
    /// render all its widgets even with no real controller connected.
    /// The tour clears this on tear-down. Backing storage for the
    /// real entry (if any) is preserved.
    @Published private(set) var tutorialFakeControllerActive: Bool = false
    private var preTutorialControllerDetails: ControllerInfo?

    /// Install a synthetic DualSense Edge entry into slot 0 so the
    /// Quick Tour can light up every visualizer widget regardless of
    /// what hardware the user has plugged in. Reversible via
    /// `disableTutorialFakeController()`.
    func enableTutorialFakeController() {
        // Slot 0 held by a pad read directly, the Steam Controller or a
        // wheel: that one runs the tour. Overlaid, the fake's details were
        // republished over on the next sync and read a battery it has not.
        guard rawHIDGamepadSlots[0] == nil, steamControllerSlot != 0, racingWheelSlots[0] == nil else { return }
        preTutorialControllerDetails = controllerDetails[0]
        let info = ControllerInfo(
            name: "DualSense Edge Wireless Controller (Tutorial)",
            productCategory: "DualSense Edge",
            hasExtendedGamepad: true,
            hasLight: true,
            hasBattery: true,
            batteryLevel: 1.0,
            batteryState: "charging",
            buttonCount: 18,
            axisCount: 6,
            supportsMotion: true,
            hasTouchpad: true,
            hasMicroGamepad: false,
            physicalButtonNames: ["A", "B", "X", "Y", "LB", "RB",
                                  "LT", "RT", "Share", "Menu", "Home",
                                  "L3", "R3", "Touchpad", "Mute",
                                  "Left Paddle", "Right Paddle"],
            brand: .dualSense
        )
        controllerDetails[0] = info
        tutorialFakeControllerActive = true
        // Set a flag so a force-quit during the tour doesn't leave the
        // synthetic controller in place on next launch. We check this
        // in init() and immediately undo if found.
        UserDefaults.standard.set(true, forKey: Self.tutorialFakeFlagKey)
    }

    /// Remove the synthetic Quick Tour controller and restore whatever
    /// real entry was there before (or nothing).
    func disableTutorialFakeController() {
        // Only take slot 0 back while it still shows the fake: a real pad
        // that connected during the tour owns it now, and restoring the
        // old entry erased it (or brought back one that had left).
        if controllerDetails[0]?.name.hasSuffix("(Tutorial)") == true {
            if !connectedControllers.isEmpty {
                controllerDetails[0] = buildControllerInfo(connectedControllers[0])
            } else if let real = preTutorialControllerDetails, rawHIDGamepadSlots[0] != nil || steamControllerSlot == 0 {
                controllerDetails[0] = real
            } else {
                controllerDetails.removeValue(forKey: 0)
            }
        }
        preTutorialControllerDetails = nil
        tutorialFakeControllerActive = false
        UserDefaults.standard.removeObject(forKey: Self.tutorialFakeFlagKey)
    }

    /// UserDefaults key for the "synthetic tutorial controller is
    /// currently injected" flag. Persists across launches so a force-
    /// quit during the tour can be detected and cleaned up.
    private static let tutorialFakeFlagKey = "InputConfig.tutorialFakeActive"

    /// Called from init() to clear any lingering synthetic controller
    /// left behind by a force-quit during the previous tour session.
    /// Safe to call when no synthetic was active.
    private func clearStaleTutorialFakeIfNeeded() {
        guard UserDefaults.standard.bool(forKey: Self.tutorialFakeFlagKey) else { return }
        // The synthetic only ever lives at slot 0. Anything that was
        // there is gone now anyway - real controllers re-register
        // through the connect notification.
        controllerDetails.removeValue(forKey: 0)
        UserDefaults.standard.removeObject(forKey: Self.tutorialFakeFlagKey)
        NSLog("[GameControllerService] Cleared stale tutorial fake controller from previous session")
    }

    /// True while the DEBUG marketing capture fakes are installed. Always
    /// false in Release, so the shipping sidebar is unaffected.
    var debugMarketingFakeActive: Bool {
        #if DEBUG
        return marketingFakeActive
        #else
        return false
        #endif
    }

    #if DEBUG
    @Published private(set) var marketingFakeActive = false {
        didSet { if marketingFakeActive != oldValue { inputSourcesChanged() } }
    }
    /// Marketing capture: hold a trigger and two buttons on the synthetic
    /// pad (inputconfig.debug.fakepress toggles it). DEBUG only.
    var marketingFakePress = false
    /// Marketing capture: what the synthetic Access Controller has in its
    /// expansion ports (inputconfig.debug.fakeports "2:trigger 4:stick").
    /// Drawing only. DEBUG only.
    static var debugAccessPorts: [Int: AccessControllerPortService.PortDevice] = [:]
    /// Test hook: when set, the synthetic pad reports exactly these axis
    /// values and nothing else (inputconfig.debug.fakeaxes "0:0.2 1:0").
    /// Used to measure deadzones against real engine output. DEBUG only.
    static var debugFixedAxes: [Int: Float]?
    /// Tests only: the state each slot reports, exactly, in place of any
    /// device (see TestCapture and the end-to-end engine tests).
    static var debugScriptedStates: [Int: ControllerState] = [:]
    /// DEBUG / marketing-capture only: inject two clean-named synthetic
    /// controllers (a DualSense Edge in slot 0, a PlayStation Access Controller
    /// in slot 1) so App Store screenshots show a populated sidebar and a
    /// fully-drawn visualizer with no hardware attached. Unlike the Quick Tour
    /// fake there is no "(Tutorial)" suffix. `refreshControllers()` is guarded
    /// to leave these in place. Driven by DebugMarketing.fakeController (which
    /// the `inputconfig.debug.fakecontroller` notification toggles); never
    /// compiled into a Release build.
    /// Marketing capture with a pad left plugged in: IC_NO_REAL_PADS keeps
    /// real hardware out of the slots, so the synthetic set is all there is.
    nonisolated static let ignoresRealPads = ProcessInfo.processInfo.environment["IC_NO_REAL_PADS"] != nil

    func setMarketingFakeControllers(_ on: Bool) {
        guard on != marketingFakeActive else { return }
        setMarketingFakeSet(on ? ["dualsense-edge", "access"] : [])
    }

    /// How many slots the synthetic set fills, from slot 0.
    @Published private(set) var marketingFakeCount = 0
    /// Slots of the synthetic set read as raw HID pads.
    private var marketingFakeRawSlots: Set<Int> = []

    /// Marketing capture: any mix of synthetic controllers, one per slot from
    /// slot 0 (`post inputconfig.debug.fakeset "dualsense,xbox"`), so article
    /// screenshots can show pads that are not on the desk. GameController
    /// kinds get a description the way a stand-in does; raw kinds get a
    /// RawHIDGamepad that is never opened (it borrows any HID device as its
    /// placeholder and nothing writes to it). An empty list removes them all.
    func setMarketingFakeSet(_ kinds: [String]) {
        for slot in 0..<marketingFakeCount {
            ActivityLog.shared.info("Controllers", "Disconnected \(controllerNames[slot] ?? "a controller") from slot \(slot)", slot: slot)
            controllerDetails.removeValue(forKey: slot)
            controllerNames.removeValue(forKey: slot)
        }
        for slot in marketingFakeRawSlots { rawHIDGamepadSlots.removeValue(forKey: slot) }
        marketingFakeRawSlots = []
        marketingFakeCount = 0
        marketingFakeActive = false
        guard !kinds.isEmpty else { return }
        marketingFakeActive = true
        for (slot, kind) in kinds.enumerated() {
            if let info = Self.marketingFakeInfo(kind) {
                controllerNames[slot] = info.name
                controllerDetails[slot] = info
                ActivityLog.shared.info("Controllers", "Connected \(info.name) in slot \(slot)", slot: slot)
            } else if let pad = Self.marketingFakeRawPad(kind, slot: slot) {
                rawHIDGamepadSlots[slot] = pad
                marketingFakeRawSlots.insert(slot)
                let names = pad.profile?.physicalButtonNames ?? []
                controllerNames[slot] = pad.displayName
                var deckKeys: Int?
                if case .streamDeck(let format)? = pad.profile?.layout { deckKeys = format.controls }
                controllerDetails[slot] = ControllerInfo(
                    name: pad.displayName, productCategory: "Raw HID",
                    hasExtendedGamepad: deckKeys == nil, hasLight: false, hasBattery: false,
                    batteryLevel: nil, batteryState: nil,
                    buttonCount: deckKeys ?? names.count, axisCount: Self.rawHIDAxisCount(pad),
                    supportsMotion: false, hasTouchpad: false, hasMicroGamepad: false,
                    physicalButtonNames: names,
                    brand: ControllerTypeDetector.brand(fromName: "\(pad.manufacturer ?? "") \(pad.productName)", vendorID: pad.vendorID) ?? .unknown)
                ActivityLog.shared.info("Controllers", "Connected \(pad.displayName) in slot \(slot)", slot: slot)
            }
        }
        marketingFakeCount = kinds.count
    }

    private static func marketingFakeInfo(_ kind: String) -> ControllerInfo? {
        let sony = ["A", "B", "X", "Y", "LB", "RB", "LT", "RT", "Share", "Menu", "Home", "L3", "R3", "Touchpad"]
        let xbox = ["A", "B", "X", "Y", "LB", "RB", "LT", "RT", "View", "Menu", "Home", "L3", "R3"]
        switch kind {
        case "dualsense-edge":
            return ControllerInfo(
                name: "DualSense Edge Wireless Controller", productCategory: "DualSense Edge",
                hasExtendedGamepad: true, hasLight: true, hasBattery: true,
                batteryLevel: 1.0, batteryState: "charging",
                buttonCount: 18, axisCount: 6, supportsMotion: true,
                hasTouchpad: true, hasMicroGamepad: false,
                physicalButtonNames: sony + ["Mute", "Left Paddle", "Right Paddle"], brand: .dualSense)
        case "dualsense":
            return ControllerInfo(
                name: "DualSense Wireless Controller", productCategory: "DualSense",
                hasExtendedGamepad: true, hasLight: true, hasBattery: true,
                batteryLevel: 0.8, batteryState: "discharging",
                buttonCount: 16, axisCount: 6, supportsMotion: true,
                hasTouchpad: true, hasMicroGamepad: false,
                physicalButtonNames: sony + ["Mute"], brand: .dualSense)
        case "dualshock4":
            return ControllerInfo(
                name: "DUALSHOCK 4 Wireless Controller", productCategory: "DualShock 4",
                hasExtendedGamepad: true, hasLight: true, hasBattery: true,
                batteryLevel: 0.6, batteryState: "discharging",
                buttonCount: 15, axisCount: 6, supportsMotion: true,
                hasTouchpad: true, hasMicroGamepad: false,
                physicalButtonNames: sony, brand: .dualShock4)
        case "xbox":
            return ControllerInfo(
                name: "Xbox Wireless Controller", productCategory: "Xbox One",
                hasExtendedGamepad: true, hasLight: false, hasBattery: true,
                batteryLevel: 0.7, batteryState: "discharging",
                buttonCount: 14, axisCount: 6, supportsMotion: false,
                hasTouchpad: false, hasMicroGamepad: false,
                physicalButtonNames: xbox + ["Share"], brand: .xbox)
        case "elite":
            return ControllerInfo(
                name: "Xbox Elite Wireless Controller Series 2", productCategory: "Xbox One",
                hasExtendedGamepad: true, hasLight: false, hasBattery: true,
                batteryLevel: 0.9, batteryState: "discharging",
                buttonCount: 17, axisCount: 6, supportsMotion: false,
                hasTouchpad: false, hasMicroGamepad: false,
                physicalButtonNames: xbox + ["Paddle 1", "Paddle 2", "Paddle 3", "Paddle 4"], brand: .xbox)
        case "switchpro":
            return ControllerInfo(
                name: "Pro Controller", productCategory: "Switch Pro Controller",
                hasExtendedGamepad: true, hasLight: false, hasBattery: true,
                batteryLevel: 0.75, batteryState: "discharging",
                buttonCount: 15, axisCount: 6, supportsMotion: true,
                hasTouchpad: false, hasMicroGamepad: false,
                physicalButtonNames: ["A", "B", "X", "Y", "LB", "RB", "LT", "RT", "Minus", "Plus", "Home", "L3", "R3", "Capture"],
                brand: .switchPro)
        case _ where kind.hasPrefix("gc:"):
            // "gc:Name;Category;brand;light;motion;touchpad", any controller
            // GameController would list, for pages about a specific pad.
            let p = kind.dropFirst(3).split(separator: ";", omittingEmptySubsequences: false).map(String.init)
            guard p.count >= 3 else { return nil }
            let brand = ControllerBrand(rawValue: p[2]) ?? .mfiGeneric
            let flag = { (i: Int) in p.count > i && p[i] == "1" }
            let names = ["A", "B", "X", "Y", "LB", "RB", "LT", "RT", "View", "Menu", "Home", "L3", "R3"]
            return ControllerInfo(
                name: p[0], productCategory: p[1],
                hasExtendedGamepad: true, hasLight: flag(3), hasBattery: true,
                batteryLevel: 0.85, batteryState: "discharging",
                buttonCount: names.count, axisCount: 6, supportsMotion: flag(4),
                hasTouchpad: flag(5), hasMicroGamepad: false,
                physicalButtonNames: names, brand: brand)
        case "access":
            return ControllerInfo(
                name: "Access Controller", productCategory: "Access Controller",
                hasExtendedGamepad: true, hasLight: false, hasBattery: true,
                batteryLevel: 0.95, batteryState: "discharging",
                buttonCount: 8, axisCount: 2, supportsMotion: false,
                hasTouchpad: false, hasMicroGamepad: false,
                physicalButtonNames: ["1", "2", "3", "4", "5", "6", "7", "8"], brand: .accessController)
        default:
            return nil
        }
    }

    /// Any HID device, held only so a synthetic RawHIDGamepad has one.
    private static var marketingPlaceholderDevice: IOHIDDevice? {
        let registry = HIDDeviceRegistry.shared
        if registry.debugAnyDevice == nil { registry.rescan(); registry.rescan() }
        return registry.debugAnyDevice
    }

    private static func marketingFakeRawPad(_ kind: String, slot: Int) -> RawHIDGamepad? {
        guard let device = marketingPlaceholderDevice else { return nil }
        func generic(_ name: String, _ vid: Int32, _ pid: Int32, buttons: Int, axes: Int) -> ControllerProfile {
            let layout = ControllerProfile.GenericLayout(
                buttonBitOffsets: Array(0..<buttons), axisByteOffsets: (0..<axes).map { 2 + $0 },
                axisByteWidths: Array(repeating: 1, count: axes), axisIsSignedFlags: Array(repeating: false, count: axes),
                axisUsages: Array([0x30, 0x31, 0x32, 0x35, 0x33, 0x34].prefix(axes)),
                hatByteOffset: nil, triggerByteOffsets: [], reportSize: 2 + axes + 1, hasReportID: false)
            return ControllerProfile(identifier: "generic-hid-\(vid)-\(pid)-fake\(slot)", displayName: name, vendorID: vid,
                                     productMatches: [.exact(pid)], layout: .generic(layout),
                                     physicalButtonNames: (1...buttons).map { "Button \($0)" })
        }
        let profile: ControllerProfile
        var manufacturer: String?
        switch kind {
        case "usbpad": profile = generic("USB Gamepad", 0x0079, 0x0011, buttons: 12, axes: 4)
        case "g29":
            profile = generic("G29 Driving Force Racing Wheel", 0x046D, 0xC24F, buttons: 25, axes: 4)
            manufacturer = "Logitech"
        case "encoder1": profile = generic("Xin-Mo Dual Arcade (player 1)", 0x16C0, 0x05E1, buttons: 10, axes: 2)
        case "encoder2": profile = generic("Xin-Mo Dual Arcade (player 2)", 0x16C0, 0x05E1, buttons: 10, axes: 2)
        case _ where kind.hasPrefix("raw:"):
            // "raw:Name;vid;pid;buttons;axes", a pad read from its own reports.
            let p = kind.dropFirst(4).split(separator: ";").map(String.init)
            guard p.count >= 5, let vid = Int32(p[1], radix: 16), let pid = Int32(p[2], radix: 16),
                  let b = Int(p[3]), let a = Int(p[4]) else { return nil }
            profile = generic(p[0], vid, pid, buttons: b, axes: a)
        case "streamdeck":
            guard let p = ControllerProfileDatabase.streamDeckProfiles.first(where: { $0.identifier == "elgato-stream-deck-0080" }) else { return nil }
            profile = p
            manufacturer = "Elgato"
        case "steam2026":
            guard let p = ControllerProfileDatabase.all.first(where: { $0.identifier == "valve-steam-controller-2026" }) else { return nil }
            profile = p
            manufacturer = "Valve"
        default: return nil
        }
        var pid: Int32 = 0
        if case .exact(let p)? = profile.productMatches.first { pid = p }
        return RawHIDGamepad(device: device, id: 0xFA4E_0000 + UInt64(slot), vendorID: profile.vendorID, productID: pid,
                             productName: profile.displayName, manufacturer: manufacturer, transport: "USB", profile: profile)
    }

    /// Marketing capture: swap the two synthetic pads' slots, so a preset
    /// whose rows sit in its first group can be photographed with the Access
    /// Controller there (inputconfig.debug.fakeswap). Both slots report the
    /// same synthetic state, so only the names and details move.
    func swapMarketingFakeControllers() {
        guard marketingFakeActive else { return }
        let n0 = controllerNames[0], d0 = controllerDetails[0]
        controllerNames[0] = controllerNames[1]; controllerDetails[0] = controllerDetails[1]
        controllerNames[1] = n0; controllerDetails[1] = d0
    }
    #endif

    /// Per-slot snapshot of the latest `ControllerState`. Updated at the
    /// same 30 Hz cadence as `rawActiveInputs`. Drives the live virtual
    /// controller visualizer.
    ///
    /// **Intentionally NOT `@Published`.** `ControllerState` doesn't conform
    /// to `Equatable` (the hat tuples can't auto-derive it), so this dict is
    /// reassigned every 30 Hz tick whether or not anything actually changed.
    /// Publishing it triggered every `@EnvironmentObject controllerService`
    /// observer to re-render 30x/sec, which made the editor and other busy
    /// views laggy. The visualizer reads this dictionary via `TimelineView`
    /// at its own cadence, so observation isn't necessary.
    var currentStates: [Int: ControllerState] = [:]

    /// Rolling log of every physical-profile button name that fired on each
    /// connected controller. Drives the Settings > Controllers diagnostic
    /// so the user can see whether a press registers and under what name -
    /// useful when a controller's button (e.g. DualSense Edge paddle) has
    /// a name our mapping table doesn't recognize. Capped at 30 entries.
    // The live physical-press diagnostic log lives in PhysicalPressLogStore
    // (defined just above this class), NOT here. It updates on every button
    // press, and on this @Published-heavy service that invalidated the root
    // ContentView (which observes the service) on every press. Only the
    // Settings "Live press log" observes the store now.

    /// Cached mapping of physical profile button name -> button index for each controller slot.
    /// Built once on connection, used every poll frame to avoid re-sorting/re-matching at 120Hz.
    private var cachedExtraButtons: [Int: [(GCControllerButtonInput, Int)]] = [:]

    /// Live snapshot of every "extra" button (PS, mute, paddles, FN,
    /// share, etc.) registered for a controller slot. Each entry pairs
    /// a human-readable label with the current pressed value. The
    /// visualizer renders these as chips so users can see at a glance
    /// what their controller is reporting.
    struct ExtraButton: Identifiable, Equatable {
        /// Stable identity derived from the button's logical index.
        /// Previously this was a fresh UUID per snapshot, which made
        /// every call to `extraButtonsSnapshot` return arrays that
        /// SwiftUI considered "different" - downstream views received
        /// new `extraButtons` parameters every 30 Hz poll tick and
        /// interfered with the binding row's highlight animation.
        var id: Int { index }
        let label: String
        let index: Int
        let pressed: Bool
    }

    func extraButtonsSnapshot(for slot: Int) -> [ExtraButton] {
        #if DEBUG
        // Marketing capture: the synthetic DualSense Edge in slot 0 lists the
        // extras a real Edge reports (mute, both paddles, both FN buttons), so
        // the visualizer shot shows the row a connected pad shows.
        if marketingFakeActive && controllerDetails[slot]?.productCategory == "DualSense Edge" && cachedExtraButtons[slot] == nil {
            return [15, 16, 17, 20, 21]
                .map { ExtraButton(label: ButtonNames.playStation[$0] ?? "Button \($0)", index: $0, pressed: false) }
        }
        #endif
        // Native GCController path: KVC-discovered buttons (paddles,
        // mute, share, FN) live in cachedExtraButtons.
        if let cached = cachedExtraButtons[slot] {
            let family = namingFamily(forSlot: slot)
            var out = cached.map { (button, index) in
                ExtraButton(label: Self.labelForExtraButton(index: index, button: button, family: family),
                            index: index,
                            pressed: button.value > 0.5)
            }
            // Augment with DualSense Edge supplemental buttons (paddle/
            // FN/mute) when the slot's controller is a DualSense. We
            // read those bits via raw HID in DualSenseSupplementService
            // because Apple's GameController framework doesn't expose
            // them. The merge is keyed by index so a name from the
            // native list (if any) takes priority over our static names.
            if slot < connectedControllers.count {
                let c = connectedControllers[slot]
                let nameBlob = ((c.vendorName ?? "") + " " + c.productCategory).lowercased()
                let isDualSense = nameBlob.contains("dualsense") && padBrand(c) != .accessController
                let isEdge = nameBlob.contains("edge")
                if isDualSense {
                    let supplement = supplementalButtons(forSlot: slot)
                    let existingIndices = Set(out.map(\.index))
                    // Every DualSense has the mute button. Only the Edge has
                    // paddles and FN buttons; listing them on a plain
                    // DualSense made the automatic layout offer controls the
                    // pad does not have.
                    let supplementNames: [Int: String] = Dictionary(uniqueKeysWithValues:
                        (isEdge ? [15, 16, 17, 20, 21] : [15]).map { ($0, ButtonNames.playStation[$0] ?? String(localized: "Button \($0)")) })
                    for (idx, name) in supplementNames where !existingIndices.contains(idx) {
                        let pressed = (supplement[idx] ?? 0) > 0.5
                        out.append(ExtraButton(label: name, index: idx, pressed: pressed))
                    }
                }
                // A PlayStation Access controller's own buttons, read raw.
                let existing = Set(out.map(\.index))
                out += accessPortExtraButtons(forSlot: slot).filter { !existing.contains($0.index) }
            }
            return out.sorted { $0.index < $1.index }
        }
        // Raw HID path: anything in state.buttons beyond the standard
        // 0-12 slots (face/shoulder/trigger/menu/stick-click) is an
        // "extra" button. Most gamepads have none; fight sticks /
        // arcade pads / custom controllers can have many.
        if let gamepad = rawHIDGamepadSlots[slot] {
            let state = gamepad.state
            let names = gamepad.profile?.physicalButtonNames ?? []
            // The buttons the device has, not only the ones reported so far:
            // a Stream Deck reports a key only when it changes, and the
            // names were missing until one was pressed.
            var keys = Set(state.buttons.keys.filter { $0 > 12 })
            switch gamepad.profile?.layout {
            case .generic(let generic)?: keys.formUnion(HIDExtendedLayoutRegistry.extended(for: generic).buttonIndices.filter { $0 > 12 })
            case .streamDeck(let format)?: keys.formUnion(ControllerProfile.StreamDeckFormat.firstSlot..<(ControllerProfile.StreamDeckFormat.firstSlot + format.controls))
            default: break
            }
            let extraKeys = keys.sorted()
            // A GameControllerDB row puts its paddles on known slots, so
            // they take the family's names (an Elite's P1 is upper right).
            let family = (gamepad.profile?.identifier.hasPrefix("sdl-") ?? false) ? namingFamily(forSlot: slot) : nil
            // The recognized model's own names first (a Stadia's Assistant,
            // an N64 pad's C buttons on extra slots).
            let model = modelNames(forSlot: slot)
            return extraKeys.map { idx in
                let label = model.renamed[idx].map(LayoutText.t)
                    ?? family.flatMap { ButtonNames.name(idx, family: $0) }
                    ?? (idx < names.count ? LayoutText.t(names[idx]) : String(localized: "Button \(idx)"))
                return ExtraButton(label: label,
                                   index: idx,
                                   pressed: (state.buttons[idx] ?? 0) > 0.5)
            }
        }
        // A racing wheel read through macOS racing wheel support: the
        // buttons it has past the standard block (Xbox, plus, minus, dial).
        if let wheel = racingWheelSlots[slot] {
            let pressed = readRacingWheel(wheel).buttons
            return racingWheelButtons(forSlot: slot).filter { $0.index > 12 }.map { entry in
                ExtraButton(label: entry.name, index: entry.index, pressed: (pressed[entry.index] ?? 0) > 0.5)
            }
        }
        return []
    }

    /// Same idea for axes: anything past axis 5 (which is the standard
    /// RT analog) is an extra axis the visualizer should surface.
    /// Returns (index, label, value) tuples sorted by index. Currently
    /// only relevant for raw HID gamepads since GameController
    /// framework only exposes 6 axes.
    struct ExtraAxis: Identifiable, Equatable {
        /// Same stable-id rationale as ExtraButton above - avoids
        /// re-rendering downstream views on every snapshot tick.
        var id: Int { index }
        let label: String
        let index: Int
        let value: Float
    }

    func extraAxesSnapshot(for slot: Int) -> [ExtraAxis] {
        if let extras = cachedExtraAxes[slot], !extras.isEmpty {
            return extras.map { axis, index, name in
                ExtraAxis(label: name, index: index, value: axis.value)
            }
        }
        let ports = accessPortAxes(forSlot: slot)
        if !ports.isEmpty {
            return ports.sorted { $0.key < $1.key }.map { index, value in
                ExtraAxis(label: AccessControllerPortService.axisLabel(index), index: index, value: value)
            }
        }
        if let gamepad = rawHIDGamepadSlots[slot] {
            let state = gamepad.state
            let extraKeys = state.axes.keys.filter { $0 > 5 }.sorted()
            let family = namingFamily(forSlot: slot)
            return extraKeys.map { idx in
                ExtraAxis(label: ButtonNames.axisName(idx, family: family) ?? String(localized: "Axis \(idx)"), index: idx,
                          value: state.axes[idx] ?? 0)
            }
        }
        return []
    }

    /// Friendly name to show on each extra-button chip. Prefers the
    /// runtime's localizedName, falls back to the family's name for the
    /// index, then a static map by index.
    private static func labelForExtraButton(index: Int, button: GCControllerButtonInput,
                                            family: FaceLetters?) -> String {
        if let localized = button.localizedName, !localized.isEmpty {
            return localized
        }
        if let family, let named = ButtonNames.name(index, family: family) { return named }
        switch index {
        case 13: return String(localized: "Touchpad")
        case 14: return "Share"
        case 15: return String(localized: "Microphone")
        case 16: return String(localized: "Paddle 1")
        case 17: return String(localized: "Paddle 2")
        case 18: return String(localized: "Paddle 3")
        case 19: return String(localized: "Paddle 4")
        case 20: return "FN1"
        case 21: return "FN2"
        default: return String(localized: "Button \(index)")
        }
    }

    /// Slot index assigned to a connected Steam Controller. nil when no
    /// Steam Controller is currently reporting input. Always sits just past
    /// the last real MFi controller so presets keep their numbering.
    @Published var steamControllerSlot: Int? {
        didSet { if (steamControllerSlot == nil) != (oldValue == nil) { inputSourcesChanged() } }
    }

    /// Slot indices assigned to raw HID gamepads (8BitDo Ultimate 2C in
    /// XInput mode, Xbox 360 wired, Logitech F310/F710, generic XInput
    /// pads, DualShock 3 over USB, etc.). Each entry maps a controller
    /// slot index → `RawHIDGamepad`. Slots are allocated after Steam.
    /// See `syncRawHIDGamepadSlots()`.
    @Published var rawHIDGamepadSlots: [Int: RawHIDGamepad] = [:] {
        didSet { if rawHIDGamepadSlots.isEmpty != oldValue.isEmpty { inputSourcesChanged() } }
    }

    /// Slot indices for racing wheels read through GameController's
    /// GCRacingWheel: the Logitech G920 and G923 for Xbox, which speak the
    /// Xbox protocol and are not HID. Slots are allocated after the raw HID
    /// pads. See `syncRacingWheelSlots()`.
    @Published private(set) var racingWheelSlots: [Int: GCRacingWheel] = [:] {
        didSet { if racingWheelSlots.isEmpty != oldValue.isEmpty { inputSourcesChanged() } }
    }

    /// A first controller of some kind arrived, or the last one left: the
    /// 30 Hz snapshot and the slot watches follow.
    private func inputSourcesChanged() {
        updateLiveSnapshotTimer()
        updatePadWatches()
    }

    /// Set once the bus services are up; the watches below start no
    /// earlier than they used to.
    private var padWatchesStarted = false
    /// The Steam and raw HID slot syncs (2 Hz) and the accessory watch
    /// (1 Hz) run only while a controller of some kind is there. With none
    /// they looped over nothing five times a second, plus a Task hop each,
    /// for the app's whole life. A pad arriving starts them: a Game
    /// Controller pad through `connectedControllers`, a raw HID pad through
    /// the service's list (see startBusServices), a Steam Controller through
    /// its connection callback, a wheel through its own notifications.
    /// While one is there they run exactly as before, which keeps the
    /// ignored-device answers and a 2026 pad's battery as fresh as before.
    private func updatePadWatches() {
        guard padWatchesStarted else { return }
        let anyPad = !connectedControllers.isEmpty || steamControllerSlot != nil || !rawHIDGamepadSlots.isEmpty
            || !racingWheelSlots.isEmpty || SteamControllerService.shared.isConnected
            || !RawHIDGamepadService.shared.connectedGamepads.isEmpty
        if anyPad {
            if steamWatchTimer == nil { startSteamControllerWatch() }
            if rawHIDWatchTimer == nil { startRawHIDGamepadWatch() }
        } else {
            steamWatchTimer?.invalidate()
            steamWatchTimer = nil
            rawHIDWatchTimer?.invalidate()
            rawHIDWatchTimer = nil
        }
        // The accessory watch reads Game Controller pads only.
        if !connectedControllers.isEmpty {
            startAccessoryWatch()
        } else if let t = accessoryWatchTimer {
            t.invalidate()
            accessoryWatchTimer = nil
        }
    }

    /// A racing wheel GameController lists, in the order it connected, which
    /// is the order the wheels are given slots in.
    private struct RacingWheelEntry {
        let wheel: GCRacingWheel
        /// New for each connection, for `occupantToken`.
        let serial: Int
        /// When acquiring it may be tried again. Acquisition is exclusive,
        /// so a wheel another app holds is retried now and then, not on
        /// every sync.
        var nextAcquireAt: TimeInterval = 0
        var loggedFailure = false
        /// Logged once a connection: it is acquired again each time a
        /// preset starts or the editor opens.
        var loggedRead = false
        /// Each button's name to its number, worked out once: the buttons a
        /// wheel has do not change while it is connected.
        var buttonIndex: [String: Int] = [:]
        /// Number and the name the wheel gives it, for the editor's rows.
        var buttonNames: [(index: Int, name: String)] = []
    }
    private var racingWheels: [RacingWheelEntry] = []
    private var racingWheelWatchStarted = false
    /// Who reads the wheels right now: a running preset that reads a
    /// wheel's slot ("read"), or the live snapshot (editor, visualizer,
    /// Scan). Acquiring a wheel is exclusive, so it is held only while one
    /// of them is, and let go after, for a game that reads the wheel itself.
    private var racingWheelReaders: Set<String> = []
    /// When a preset last read a wheel's slot; "read" ends 2 s after.
    private var racingWheelLastRead: TimeInterval = 0

    /// Whether the wheel in this slot is held now; the emergency stop's
    /// check of every slot skips one that is not, so the check alone never
    /// takes a wheel from a game.
    func racingWheelIsHeld(_ slot: Int) -> Bool {
        racingWheelSlots[slot]?.isAcquired == true
    }

    func setRacingWheelsWanted(_ wanted: Bool, reason: String) {
        let before = !racingWheelReaders.isEmpty
        if wanted { racingWheelReaders.insert(reason) } else { racingWheelReaders.remove(reason) }
        if before != !racingWheelReaders.isEmpty, racingWheelWatchStarted { syncRacingWheelSlots(announce: false) }
    }

    /// The fallback name of a wheel that gives none.
    static let racingWheelFallbackName = String(localized: "Racing Wheel")

    private var pollTimer: Timer?
    private var detailsTimer: Timer?
    private var steamWatchTimer: Timer?
    private var rawHIDWatchTimer: Timer?
    private var rawActivePollTimer: Timer?
    private var scanCallback: ((InputEvent) -> Void)?
    private var cancellables = Set<AnyCancellable>()

    #if DEBUG
    /// Tests: how many services are alive, to catch ones never let go.
    nonisolated(unsafe) static var debugAlive = 0
    #endif

    init() {
        #if DEBUG
        Self.debugAlive += 1
        #endif
        // Apple normally suppresses the Home / PS button event when an app
        // isn't actively claiming the controller. Setting this flag lets us
        // receive Home and other "background" events regardless of whether
        // the window has key focus.
        GCController.shouldMonitorBackgroundEvents = true

        // App Nap is held off only while there is a reason: a preset
        // running, or a light color being held. Both need their timers at
        // full rate in the background. Asserting it for the whole process
        // lifetime, as before, kept the app out of App Nap with no
        // controller, no preset and no window.
        AppActivity.shared.observeEngine()

        setupControllerNotifications()
        refreshControllers()
        startDetailsPolling()
        // Spin up the Steam Controller helper at launch so the device is
        // detected immediately on plug-in. The helper does nothing until a
        // physical Steam Controller appears, then disables lizard mode and
        // starts streaming raw input reports. Re-running detection at 2 Hz
        // updates the virtual slot's ControllerInfo as the helper connects.
        updateLiveInputPolling()

        // Everything below is a bus walk, a subprocess, or a system
        // client, and none of it is needed for the first frame. It ran
        // synchronously inside this init, which runs inside the app's
        // state construction before the window exists, so launch waited
        // on an IOKit enumeration, a CoreMIDI client, a fork and exec and
        // three HID opens. A 50 ms delay counted from here, before the rest
        // of the app's state and the first layout, so it could still land
        // inside the first frame. Now on the first of: the main window's
        // first frame (startBusServicesOnce from its onAppear), a preset
        // starting, or half a second, for a launch that shows no window.
        busStartObserver = NotificationCenter.default.addObserver(
            forName: MappingEngine.didStartNotification, object: nil, queue: nil
        ) { [weak self] _ in
            // After the start that posted it returns, not inside it.
            RunLoop.main.perform { MainActor.assumeIsolated { self?.startBusServicesOnce() } }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            MainActor.assumeIsolated { self?.startBusServicesOnce() }
        }

        // If a previous run force-quit during the Quick Tour, the
        // synthetic DualSense Edge entry could still be sitting at
        // slot 0 in memory we just initialized. Clean it up before
        // any UI binds to controllerDetails.
        clearStaleTutorialFakeIfNeeded()
    }

    private var busServicesStarted = false
    private var busStartObserver: NSObjectProtocol?

    /// Starts the bus services the first time it is called. See init.
    func startBusServicesOnce() {
        guard !busServicesStarted else { return }
        busServicesStarted = true
        if let busStartObserver { NotificationCenter.default.removeObserver(busStartObserver) }
        busStartObserver = nil
        startBusServices()
    }

    /// The services that talk to the bus and the system, started after
    /// the first frame. See init.
    private func startBusServices() {
        let busInterval = LaunchSignpost.begin("BusServices")
        defer { LaunchSignpost.end("BusServices", busInterval) }
        // Spin up the Steam Controller helper so the device is detected
        // immediately on plug-in. The helper does nothing until a physical
        // Steam Controller appears, then disables lizard mode and starts
        // streaming raw input reports. Re-running detection at 2 Hz
        // updates the virtual slot's ControllerInfo as the helper connects.
        // Its arrival and departure start and stop the slot watches (see
        // updatePadWatches); the slot is synced on that edge at once.
        SteamControllerService.shared.setConnectionChangeHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.syncSteamControllerSlot()
                self.updatePadWatches()
            }
        }
        SteamControllerService.shared.retain()

        // Boot the raw HID gamepad layer. Covers controllers that
        // Apple's GameController framework doesn't see (8BitDo Ultimate
        // 2C in XInput mode, Xbox 360 wired pads, Logitech F310/F710,
        // DualShock 3, generic XInput controllers).
        RawHIDGamepadService.shared.start()
        // A raw pad attaching or leaving syncs the slots at once and starts
        // or stops the watches. On the main queue, after the list is stored:
        // @Published sends before it stores.
        RawHIDGamepadService.shared.$connectedGamepads
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.syncRawHIDGamepadSlots()
                    self.updatePadWatches()
                }
            }
            .store(in: &cancellables)
        // Logitech's wheels for Xbox, which only GameController's racing
        // wheel support reads.
        startRacingWheelWatch()
        padWatchesStarted = true
        updatePadWatches()
        // Everything else on the bus, for the InputConfig ▸ Devices menu.
        HIDDeviceRegistry.shared.start()
        // Idle disconnect and reconnect attempts (both off by default).
        ControllerPowerService.shared.start()

        // DualSense / DualSense Edge supplement. Apple's framework
        // surfaces the standard DualSense buttons but NOT the Edge's
        // exclusive ones (left/right paddle, FN1/FN2, mute). We open
        // the device a second time in non-seize mode and parse those
        // bits out of the raw report, then merge them into the
        // matching slot's ControllerState.
        DualSenseSupplementService.shared.onStateChange = { [weak self] in Self.reportActivity(self) }
        // The Edge's profiles arrive off the main thread after attach;
        // the editor's chip reads them through edgeProfiles(forSlot:), so
        // the service publishes once when they land.
        DualSenseSupplementService.shared.onEdgeProfilesChange = { [weak self] in
            MainActor.assumeIsolated { self?.objectWillChange.send() }
        }
        DualSenseSupplementService.shared.start()

        // PlayStation Access controller: its own buttons, its stick and
        // its expansion ports, which GameController does not read, come
        // from the raw report and are merged into the controller's slot.
        AccessControllerPortService.shared.start()

        // MIDI input. Opens one CoreMIDI client and connects to every
        // source, so a MIDI keyboard / pad controller is bindable the
        // same way a gamepad is. Started for the session so the binding
        // editor can list devices and Scan can capture a key press
        // without the user first activating a MIDI preset.
        MIDIInputService.shared.start()
        // The InputConfig MIDI port exists from launch, as Help says, so a
        // DAW can be set up to listen before any preset runs.
        _ = MIDIService.shared.isReady

        // Open the in-process LED writer so focus-change re-asserts and
        // the RGB cycle can write instantly, without spawning the helper
        // subprocess. It's re-enumerated on each controller
        // connect/disconnect via refreshControllers().
        InProcessLightWriter.shared.open()
    }

    deinit {
        #if DEBUG
        Self.debugAlive -= 1
        #endif
        // GameController + connect/disconnect observers are registered
        // against the singleton's lifetime. The service almost always
        // outlives the app process, but adding a clean teardown makes
        // the type safe to recreate in tests and stops the leak
        // analyzer flagging it. Timer cleanup is deliberately omitted:
        // Swift 6 strict-concurrency forbids touching @MainActor /
        // non-Sendable state from a nonisolated deinit, and Timer
        // properties on a main-actor class fall into that category.
        // The Timers retain self, so deinit only ever runs once the
        // run loop has already dropped them - explicit invalidate
        // would be a no-op at that point anyway.
        NotificationCenter.default.removeObserver(self)
    }

    /// Periodically refresh battery level and other dynamic details.
    /// Only re-publishes a slot's `ControllerInfo` when it actually
    /// changed - the equality check excludes the `connectedAt`
    /// timestamp so an unchanged battery reading doesn't kick every
    /// observer into a re-render every 30 seconds.
    private func startDetailsPolling() {
        detailsTimer = Timer.scheduledTimer(withTimeInterval: 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self = self else { return }
                for (index, controller) in self.connectedControllers.enumerated() {
                    var next = self.buildControllerInfo(controller)
                    // Keep the connection time, or the uptime reset to 0:00
                    // whenever the battery reading changed.
                    if let old = self.controllerDetails[index] { next.connectedAt = old.connectedAt }
                    // The tour's stand-in keeps slot 0 until the tour ends.
                    if self.tourStandInHolds(index) { continue }
                    if self.controllerDetails[index] != next {
                        self.controllerDetails[index] = next
                    }
                }
            }
        }
    }

    // MARK: - Controller Discovery

    private var pendingRefresh: DispatchWorkItem?

    /// A Bluetooth reconnect can deliver "connected" for the new object
    /// before "disconnected" for the old one. Rebuilding on every
    /// notification listed both, which is the duplicate DualSense people
    /// saw. One trailing rebuild per burst collapses the pair.
    private func scheduleRefresh() {
        pendingRefresh?.cancel()
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.refreshControllers() }
        }
        pendingRefresh = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: item)
    }

    private func setupControllerNotifications() {
        // A running preset reads every pad: their handlers on main while it does.
        NotificationCenter.default.addObserver(
            forName: MappingEngine.didStartNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.setControllersRead(true, reason: "engine") }
        }
        NotificationCenter.default.addObserver(
            forName: MappingEngine.didStopNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.setControllersRead(false, reason: "engine") }
        }

        NotificationCenter.default.addObserver(
            forName: .GCControllerDidConnect,
            object: nil, queue: .main
        ) { [weak self] note in
            // The app's own virtual controller is never read as a pad, so
            // its coming and going changes nothing here. Refreshing for it
            // reopened the light writer, which stops every Sony pad's rumble.
            if VirtualGamepad.isOwn(controllerName: (note.object as? GCController)?.vendorName) { return }
            // Not counted here: the identity diff in refreshControllers
            // counts it, so a Bluetooth reconnect is not a second pad.
            Task { @MainActor in
                self?.scheduleRefresh()
            }
        }

        NotificationCenter.default.addObserver(
            forName: .GCControllerDidDisconnect,
            object: nil, queue: .main
        ) { [weak self] note in
            let gone = note.object as? GCController
            // A virtual PlayStation controller going away reads as a Sony
            // pad below and reset the real touchpad mid-use.
            if VirtualGamepad.isOwn(controllerName: gone?.vendorName) { return }
            // Identity only crosses to the main actor: the object itself
            // is not needed there, just which one it was.
            let goneID = gone.map { ObjectIdentifier($0) }
            let goneWasSony = gone?.extendedGamepad is GCDualSenseGamepad
                || gone?.extendedGamepad is GCDualShockGamepad
            Task { @MainActor in
                guard let self = self else {
                    if goneWasSony { TouchpadService.shared.touchSourceDisconnected() }
                    return
                }
                // Only the pad feeding the touch surface resets it: another
                // Sony pad powering off let go of a zone held by a finger
                // resting on the one in use. With no source set every Sony
                // pad feeds the surface, so the gone pad may own the finger
                // and its lift never arrives: the surface is reset then too.
                // A pad whose details say it has a touchpad counts as well
                // (one macOS gives a plain extended gamepad object).
                let goneSlot = self.connectedControllers.firstIndex { ObjectIdentifier($0) == goneID }
                let goneHadTouchpad = goneWasSony
                    || goneSlot.flatMap { self.controllerDetails[$0]?.hasTouchpad } == true
                if goneHadTouchpad {
                    if let source = self.touchpadSourceSlot {
                        if goneSlot == nil || goneSlot == source { TouchpadService.shared.touchSourceDisconnected() }
                    } else {
                        TouchpadService.shared.touchSourceDisconnected()
                    }
                }
                // Statistics are counted by the identity diff in
                // refreshControllers, not per notification.
                if let goneID {
                    // Per-controller state keyed by object identity goes
                    // with the controller. Left behind, a later pad can be
                    // handed the same identity and inherit a stale haptic
                    // engine or a non-zero gyro accumulator, which shows up
                    // as no buzz or a one-time aim jump on reconnect.
                    FeedbackService.shared.forgetController(id: goneID)
                    self.forgetMotionState(id: goneID)
                    self.brandByController.removeValue(forKey: goneID)
                    self.connectionSerials.removeValue(forKey: goneID)
                }
                self.scheduleRefresh()
            }
        }

        // gamecontrolleragentd repaints the DualSense LED to the player
        // color on EVERY system focus change - not just when our own app's
        // active state flips. The app-level didResignActive/didBecomeActive
        // only fire on our own transitions, so once we're backgrounded,
        // switching between two OTHER apps let the daemon repaint and our
        // color never came back until our app was reactivated (exactly the
        // "switching windows again reverts it" behavior).
        //
        // NSWorkspace.didActivateApplicationNotification is posted to every
        // running app whenever ANY app becomes active, so a backgrounded
        // InputConfig still receives it. We re-assert on each activation
        // (including our own), which covers every case the app-local
        // notifications missed.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.handleFocusChange() }
        }
    }

    /// Colors assigned to each controller slot
    static let slotColors: [(r: Float, g: Float, b: Float)] = [
        (0.2, 0.8, 0.4),  // green
        (0.6, 0.3, 0.8),  // purple
        (0.9, 0.3, 0.3),  // red
        (0.9, 0.6, 0.2),  // orange
        (0.2, 0.8, 0.8),  // cyan
        (0.9, 0.4, 0.6),  // pink
    ]

    /// Static snapshot of currently connected controllers. Used by the test
    /// bench so injectors can grab the first available controller without
    /// needing a reference to the service singleton.
    static func snapshotControllers() -> [GCController] {
        return VirtualGamepad.realControllers()
    }

    /// Where a pad that told us its unique ID or serial sat when it left, for
    /// two minutes: a pad that drops and reconnects takes its old slot back
    /// instead of being appended, which handed its player's rows to an
    /// identical pad. Pads with no such ID keep macOS's order.
    private var departedSlots: [String: (slot: Int, at: TimeInterval)] = [:]
    private var padPrints: [ObjectIdentifier: String] = [:]
    /// The slot each fingerprint first had this session. A pad that had
    /// moved down a slot when another left was remembered at the moved
    /// slot, so two pads returning together could claim one slot and swap.
    private var homeSlots: [String: Int] = [:]

    private func padFingerprint(_ controller: GCController) -> String? {
        guard let identity = SonyPadIdentity.of(controller: controller) else { return nil }
        let id = (identity.uniqueID?.isEmpty == false ? identity.uniqueID : identity.serial) ?? ""
        return id.isEmpty ? nil : MotionCalibrationService.baseKey(for: controller) + "#" + id
    }

    /// Pads already here keep their order; a returning pad goes back to the
    /// slot it left; new pads follow, in macOS's order.
    private func orderReturningPads(_ pads: [GCController], previous: [GCController]) -> [GCController] {
        let now = CACurrentMediaTime()
        // A pad gone past the window comes back as a newcomer, at a new slot:
        // its old home is dropped so a later blip does not put it back there
        // and swap two players.
        let livePrints = Set(padPrints.values)
        for (print, left) in departedSlots where now - left.at >= 120 && !livePrints.contains(print) {
            homeSlots[print] = nil
        }
        departedSlots = departedSlots.filter { now - $0.value.at < 120 }
        let live = Set(pads.map(ObjectIdentifier.init))
        for (slot, c) in previous.enumerated() where !live.contains(ObjectIdentifier(c)) {
            if let print = padPrints[ObjectIdentifier(c)] { departedSlots[print] = (homeSlots[print] ?? slot, now) }
        }
        padPrints = padPrints.filter { live.contains($0.key) }
        for c in pads where padPrints[ObjectIdentifier(c)] == nil {
            if let print = padFingerprint(c) { padPrints[ObjectIdentifier(c)] = print }
        }
        let result = placeReturningPads(pads, previous: previous)
        // The first slot a pad is seen in is its home for the session; a
        // later, shifted slot does not replace it. A pad first seen while
        // another is away takes a home past every one given out, not the
        // absent pad's: a blip of that pad then put it after the newcomer.
        for (slot, c) in result.enumerated() {
            guard let print = padPrints[ObjectIdentifier(c)], homeSlots[print] == nil else { continue }
            homeSlots[print] = max(slot, (homeSlots.values.max() ?? -1) + 1)
        }
        return result
    }

    private func placeReturningPads(_ pads: [GCController], previous: [GCController]) -> [GCController] {
        // Kept in the previous order even with nobody away: macOS lists a
        // returned pad last, so the next refresh swapped two live players.
        // With every pad gone for a refresh there is no previous order, but
        // the slots they left are remembered: they go back to those rather
        // than to macOS's order.
        guard !previous.isEmpty || !departedSlots.isEmpty else { return pads }
        let previousIDs = previous.map(ObjectIdentifier.init)
        var ordered = pads.filter { previousIDs.contains(ObjectIdentifier($0)) }
            .sorted { (previousIDs.firstIndex(of: ObjectIdentifier($0)) ?? 0) < (previousIDs.firstIndex(of: ObjectIdentifier($1)) ?? 0) }
        var returning: [(pad: GCController, slot: Int)] = []
        var newcomers: [GCController] = []
        for c in pads where !previousIDs.contains(ObjectIdentifier(c)) {
            if let print = padPrints[ObjectIdentifier(c)], let left = departedSlots[print] {
                returning.append((c, left.slot))
                departedSlots[print] = nil
            } else {
                newcomers.append(c)
            }
        }
        // Back among the pads still here in the order they were first seen
        // in: ahead of the first one whose home comes after its own. Put at
        // its home slot by number, a pad that blipped after another had
        // left and the rest shifted landed past a live pad and swapped two
        // players. Two pads claiming one place: the earlier claim first.
        func home(_ c: GCController, fallback: Int) -> Int {
            padPrints[ObjectIdentifier(c)].flatMap { homeSlots[$0] } ?? fallback
        }
        for r in returning.enumerated().sorted(by: { (home($0.element.pad, fallback: $0.element.slot), $0.offset)
                                                      < (home($1.element.pad, fallback: $1.element.slot), $1.offset) }).map(\.element) {
            let mine = home(r.pad, fallback: r.slot)
            // A pad with no id or serial has no home: its place before the
            // blip stands in, and a tie goes to the returning pad's side, or
            // a blip swapped it with such a pad (1.8 kept the order).
            let at = ordered.indices.first(where: { i in
                home(ordered[i], fallback: previousIDs.firstIndex(of: ObjectIdentifier(ordered[i])) ?? i) >= mine
            }) ?? ordered.count
            ordered.insert(r.pad, at: at)
        }
        return ordered + newcomers
    }

    func refreshControllers() {
        // Pads come and go here; their touch-surface lookup is redone.
        touchDpadNames.removeAll()
        #if DEBUG
        // Marketing capture: leave the synthetic controllers in place rather
        // than rebuilding the (empty) slot dict from real hardware.
        if marketingFakeActive { return }
        #endif
        // Capture light/RGB state by controller identity BEFORE we
        // rebuild the slot dict. After the rebuild we reassign by
        // identity rather than blind slot index - otherwise when a
        // low-numbered controller disconnects, every higher controller
        // shifts left and a custom color set for slot 1 silently
        // transfers to whatever controller now occupies slot 1.
        var lightByIdentity: [ObjectIdentifier: (r: Float, g: Float, b: Float)] = [:]
        var brightnessByIdentity: [ObjectIdentifier: UInt8] = [:]
        var rgbActiveByIdentity: Set<ObjectIdentifier> = []
        for (slot, c) in connectedControllers.enumerated() {
            let key = ObjectIdentifier(c)
            if let color = lightColors[slot] { lightByIdentity[key] = color }
            if let bri = lightBrightness[slot] { brightnessByIdentity[key] = bri }
            if rgbCycleActive[slot] == true { rgbActiveByIdentity.insert(key) }
        }
        let oldControllerSlots = connectedControllers.map(ObjectIdentifier.init)
        // How long each pad has been connected survives the rebuild: another
        // pad connecting, a wake or Refresh restarted every pad's uptime.
        var connectedAtByIdentity: [ObjectIdentifier: Date] = [:]
        for (slot, c) in connectedControllers.enumerated() {
            if let since = controllerDetails[slot]?.connectedAt { connectedAtByIdentity[ObjectIdentifier(c)] = since }
        }

        let previousNames = controllerNames
        let previousIdentities = slotIdentities()
        // The English fallback stays the statistics key; spoken, the word
        // is in the app's language.
        let previousStatsNames = connectedControllers.map { $0.vendorName ?? "Controller" }
        // The app's own virtual controller is an output, never an input:
        // read like a pad, a row sending it a button would press itself.
        connectedControllers = orderReturningPads(VirtualGamepad.realControllers(), previous: connectedControllers)
        #if DEBUG
        if Self.ignoresRealPads { connectedControllers = [] }
        #endif
        // Slots are handed out again: the per-slot answers go with them.
        ignoredCache.removeAll()
        touchpadClickBySlot.removeAll()
        lastLoggedTemporaryLight.removeAll()
        #if DEBUG
        // A test run reads only its scripted pads, never the Mac's own.
        if TestCapture.inTestRun { connectedControllers = [] }
        #endif
        controllerNames.removeAll()
        controllerDetails.removeAll()
        cachedExtraButtons.removeAll()
        // A slot's next occupant must not show the last one's accessory
        // axes, or be compared against its shape.
        cachedExtraAxes.removeAll()
        cachedProfileAxisMap.removeAll()
        profileShape.removeAll()
        dualSenseSlots.removeAll()
        dualShockSlots.removeAll()
        // Drop press-logger bookkeeping for controllers that are gone, so the
        // wired set cannot grow across plug / unplug cycles.
        let liveControllerIDs = Set(connectedControllers.map(ObjectIdentifier.init))
        pressLoggerWired.formIntersection(liveControllerIDs)
        // The same for the per-controller caches: a poll in the 0.25 s
        // before this refresh put a gone pad's brand and motion state back,
        // and a new pad handed the same object identity inherited them (a
        // Switch pad read with a DualSense's face order).
        brandByController = brandByController.filter { liveControllerIDs.contains($0.key) }
        gravityEstimate = gravityEstimate.filter { liveControllerIDs.contains($0.key) }
        axisFusion = axisFusion.filter { liveControllerIDs.contains($0.key.controller) }
        tiltGravity = tiltGravity.filter { liveControllerIDs.contains($0.key) }
        tiltSignSeeds = tiltSignSeeds.filter { liveControllerIDs.contains($0.key) }
        lastFuseAt = lastFuseAt.filter { liveControllerIDs.contains($0.key) }
        connectionSerials = connectionSerials.filter { liveControllerIDs.contains($0.key) }
        gyroLock.lock()
        gyroAccumulators = gyroAccumulators.filter { liveControllerIDs.contains($0.key) }
        gyroLock.unlock()
        lightColors.removeAll()
        lightBrightness.removeAll()
        rgbCycleActive.removeAll()
        lightChoiceLoaded = lightChoiceLoaded.filter { liveControllerIDs.contains($0.key) }
        remapLightRestoreState(from: oldControllerSlots)
        // Re-enumerate the in-process LED writer before the per-slot light
        // writes below are queued, so each slot's write is matched against
        // the current pad set (a just-connected pad is not in the old one).
        InProcessLightWriter.shared.open()
        for (index, controller) in connectedControllers.enumerated() {
            // Restore per-controller-identity light state into the new slot.
            let key = ObjectIdentifier(controller)
            if let color = lightByIdentity[key] { lightColors[index] = color }
            if let bri = brightnessByIdentity[key] { lightBrightness[index] = bri }
            if rgbActiveByIdentity.contains(key) { rgbCycleActive[index] = true }
            // A pad that was away gets the color picked for it back.
            loadLightChoice(at: index)
            cacheExtraButtons(for: controller, at: index)
            installPhysicalPressLogger(for: controller, slot: index)
            // Not on an Access controller, which has no motion sensors or
            // touchpad even when macOS gives it DualSense objects.
            if ControllerTypeDetector.detect(controller) != .accessController {
                activateMotionSensors(for: controller)
                installTouchpadHandlers(for: controller, slot: index)
            }
            installLiveInputHandler(for: controller)
            // A pad that just connected still has changes queued for main,
            // where GameController starts every pad: see holdIdleQueue.
            let wantedQueue: DispatchQueue = handlersOnMain ? .main : Self.idleHandlerQueue
            if controller.handlerQueue !== wantedQueue {
                if !handlersOnMain { holdIdleQueue() }
                controller.handlerQueue = wantedQueue
            }
            controllerNames[index] = controller.vendorName ?? String(localized: "Controller \(index)")
            controllerDetails[index] = buildControllerInfo(controller)
            if let since = connectedAtByIdentity[key] { controllerDetails[index]?.connectedAt = since }
            // A running preset's rainbow takes in a pad that connects mid-run,
            // not a slot whose rainbow a light row stopped or paused.
            if presetRainbow != nil, controllerDetails[index]?.hasLight == true, rgbCycleActive[index] != true,
               !outputLayerOwnsLight(index) {
                temporaryLightSlots.insert(index)
                // Its own color comes back when the preset stops, not the
                // last rainbow frame.
                if colorBeforePresetRainbow[index] == nil { colorBeforePresetRainbow[index] = .some(lightColors[index]) }
                startRGBCycle(at: index)
            }

            // Clear the player index up front so macOS doesn't assign a
            // player-number LED color it would later repaint over ours on
            // focus changes. See handleFocusChange() for the full rationale.
            // Not with the light bar left to macOS: its player color is
            // what that setting keeps.
            if !leaveLightBar {
                controller.playerIndex = .indexUnset
            }

            // Set light immediately
            setControllerLight(at: index)

            // Retry after a delay since some controllers need time after connection
            let idx = index
            // Each retry looks for the raw pad first: a scan that found
            // nothing a moment ago would otherwise drop the retry's write.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self else { return }
                if self.writesSonyLight(forSlot: idx) { InProcessLightWriter.shared.scanForConnectedPad() }
                // Its serial may be readable only now: see loadLightChoice.
                self.loadLightChoice(at: idx)
                self.setControllerLight(at: idx)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self, weak controller] in
                guard let self, let controller else { return }
                if self.writesSonyLight(forSlot: idx) { InProcessLightWriter.shared.scanForConnectedPad() }
                self.loadLightChoice(at: idx)
                self.setControllerLight(at: idx)
                // Update details again (battery may not be ready immediately),
                // only while this controller still holds the slot: slots move
                // when another pad leaves, and this wrote a departed pad's
                // details over the one that took its place.
                if idx < self.connectedControllers.count, self.connectedControllers[idx] === controller {
                    let since = self.controllerDetails[idx]?.connectedAt
                    var rebuilt = self.buildControllerInfo(controller)
                    if let since { rebuilt.connectedAt = since }
                    // Written only when something changed: every view
                    // reading the details re-rendered for a copy of itself.
                    if self.controllerDetails[idx] != rebuilt { self.controllerDetails[idx] = rebuilt }
                }
            }
        }
        // A running preset's trigger feel reaches a DualSense that joined or
        // came back mid-run: it powers up with its triggers off, and the feel
        // was sent only at start. Again later, as the light is, for a pad
        // whose HID node lags its connect.
        if presetTriggerFeel != (0, 0) {
            let feel = presetTriggerFeel
            InProcessLightWriter.shared.setTriggerResistance(left: feel.left, right: feel.right)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self, self.presetTriggerFeel != (0, 0) else { return }
                InProcessLightWriter.shared.setTriggerResistance(left: self.presetTriggerFeel.left, right: self.presetTriggerFeel.right)
            }
        }
        // Re-base the Steam and raw-HID virtual slots onto the new MFi slot
        // count and re-publish their metadata on this same main-actor turn.
        // refreshControllers just wiped controllerNames/controllerDetails and
        // only repopulated the MFi slots, and the base index (derived from
        // connectedControllers.count) has just shifted, so without this the
        // virtual slots would overlap or lose their metadata until the next
        // 0.5s sync tick.
        // Not announced here: the identity diff below says it once, with
        // the reconnect rule.
        syncSteamControllerSlot(announce: false)
        syncRawHIDGamepadSlots(announce: false)
        // Arrivals and departures, for the activity log, by which pad it is,
        // not by slot: a pad that only moved slots was logged as leaving,
        // and with two identical pads the wrong one was named.
        let currentIdentities = slotIdentities()
        let before = Set(previousIdentities.values), now = Set(currentIdentities.values)
        // A pad that leaves and comes back under the same name in one
        // refresh is a reconnect: neither is said. Departures are spoken
        // first, so the last thing heard is never "disconnected" for a pad
        // that works.
        let arrivedNames = Set(currentIdentities.filter { !before.contains($0.value) }.compactMap { controllerNames[$0.key] })
        let departedNames = Set(previousIdentities.filter { !now.contains($0.value) }.compactMap { previousNames[$0.key] })
        // Statistics count Game Controller pads from this same diff (the
        // Steam Controller, pads read directly and wheels count in their
        // own sync): per notification, a Bluetooth reconnect was a
        // disconnect and a connect, and a reconnect is neither here.
        let survivors = before.intersection(now)
        for (slot, id) in previousIdentities where !now.contains(id) {
            ActivityLog.shared.info("Controllers", "Disconnected \(previousNames[slot] ?? "a controller") from slot \(slot)", slot: slot)
            guard !arrivedNames.contains(previousNames[slot] ?? "") else { continue }
            if id.hasPrefix("gc:"), slot < previousStatsNames.count {
                StatsService.shared.controllerDisconnected(
                    name: previousStatsNames[slot], anyStillConnected: !survivors.isEmpty)
            }
            AccessibilityNotification.Announcement(String(localized: "\(previousNames[slot] ?? String(localized: "Controller")) disconnected")).post()
        }
        for (slot, id) in currentIdentities where !before.contains(id) {
            let name = controllerNames[slot] ?? "Controller"
            let info = controllerDetails[slot]
            var caps: [String] = []
            if info?.supportsMotion == true { caps.append("motion") }
            if info?.hasLight == true { caps.append("light bar") }
            if info?.hasTouchpad == true { caps.append("touchpad") }
            ActivityLog.shared.info("Controllers", "Connected \(name) in slot \(slot)" + (caps.isEmpty ? "" : " (" + caps.joined(separator: ", ") + ")"), slot: slot)
            // Spoken here, from the settled list, for every kind of pad: per
            // notification, a Bluetooth reconnect said "connected" and then
            // "disconnected" for the pad that was there.
            guard !departedNames.contains(controllerNames[slot] ?? "") else { continue }
            if id.hasPrefix("gc:"), slot < connectedControllers.count {
                StatsService.shared.controllerConnected(name: connectedControllers[slot].vendorName ?? "Controller")
            }
            AccessibilityNotification.Announcement(String(localized: "\(controllerNames[slot] ?? String(localized: "Controller")) connected")).post()
        }
        // (The in-process LED writer was re-enumerated above, before the
        // per-slot light writes.)
        // With no controller left, stop hammering the LED so we don't spin the
        // re-assert timer for nothing.
        // The Quick Tour's stand-in pad sits in slot 0 while no real pad
        // does; the rebuild above dropped it.
        if tutorialFakeControllerActive, connectedControllers.isEmpty, controllerDetails[0] == nil {
            enableTutorialFakeController()
        }
        // A controller that connects or leaves mid-Scan: the rebuild above
        // replaced handlers, so Scan would stop hearing every pad (and
        // profile-only pads lost theirs outright). Put them back.
        if isScanning {
            for (i, c) in connectedControllers.enumerated() { setupScanHandlers(for: c, index: i) }
        }
        // Colors are re-asserted per slot on focus changes. A slot past the
        // end is a pad that left; re-asserting its color painted the pad
        // that remained. Slots still in use were rewritten above.
        lastAppliedColor = lastAppliedColor.filter { $0.key < connectedControllers.count }
        lastShownColor = lastShownColor.filter { $0.key < connectedControllers.count }
        // Nothing left to hold a color on: no controller, or no Sony pad.
        if connectedControllers.isEmpty || dualSenseSlots.union(dualShockSlots).isEmpty {
            InProcessLightWriter.shared.stopHold()
        }

    }

    private func buildControllerInfo(_ controller: GCController) -> ControllerInfo {
        let profile = controller.physicalInputProfile
        var batteryLevel: Float?
        var batteryState: String?
        if let battery = controller.battery {
            batteryLevel = battery.batteryLevel
            switch battery.batteryState {
            case .charging: batteryState = "Charging"
            case .full: batteryState = "Full"
            case .discharging: batteryState = "Discharging"
            case .unknown: batteryState = "Unknown"
            @unknown default: batteryState = "Unknown"
            }
        }
        let buttonNames = Array(profile.buttons.keys).sorted()
        let brand = ControllerTypeDetector.detect(controller)
        // The PlayStation Access controller has no light bar, touchpad or
        // motion sensors, even when macOS models it as a DualSense and so
        // hands it light, touchpad and motion objects.
        let isAccess = brand == .accessController
        let hasTouchpad = !isAccess && buttonNames.contains(where: { $0.lowercased().contains("touchpad") })
        let pid = controller.productCategory

        return ControllerInfo(
            name: controller.vendorName ?? "Unknown Controller",
            productCategory: pid,
            hasExtendedGamepad: controller.extendedGamepad != nil,
            hasLight: !isAccess && controller.light != nil,
            hasBattery: controller.battery != nil,
            batteryLevel: batteryLevel,
            batteryState: batteryState,
            // Real buttons only: the touchpad's finger components, thumbstick
            // and D-pad composites are not buttons a person can bind, and
            // counting them made a plain DualSense look like it had 34, which
            // the automatic layout then filled in with paddles.
            buttonCount: profile.buttons.keys.filter { name in
                !Self.isIgnoredProfileName(name)
            }.count,
            axisCount: profile.axes.count,
            supportsMotion: !isAccess && controller.motion != nil,
            connectedAt: Date(),
            hasTouchpad: hasTouchpad,
            hasMicroGamepad: controller.microGamepad != nil,
            physicalButtonNames: buttonNames,
            brand: brand
        )
    }

    /// Angle turned since the engine last read a controller, per controller,
    /// summed from every sensor sample as it arrives. The poll loop runs at
    /// 120 Hz but a Bluetooth controller delivers motion in bursts, so
    /// reading `rotationRate` at poll time sees only the latest sample and
    /// misses the rest of a fast flick. Integrating in the sensor callback
    /// makes the pointer travel a distance that depends only on how far the
    /// controller turned, not on how quickly.
    private struct GyroAccumulator {
        var angle = SIMD3<Float>(repeating: 0)   // radians since last drain
        /// Seconds the drained samples cover (their own intervals), so the
        /// rate a switch row compares is the samples' average, not the
        /// angle over a poll they did not line up with.
        var covered: Double = 0
        /// That average from the last poll that had samples.
        var lastRate = SIMD3<Float>(repeating: 0)
        var lastSample: CFTimeInterval = 0
        var lastDrain: CFTimeInterval = 0
        var samples = 0
        /// Raw rate averaged over roughly the last half second, for re-zero
        /// (one sample is too noisy to zero on) and drift learning.
        var mean = SIMD3<Float>(repeating: 0)
        /// How much the raw rate wobbles around that mean (same time
        /// constant). Small wobble plus 1 g on the accelerometer means the
        /// controller is physically still, whatever the current bias says.
        var jitter = SIMD3<Float>(repeating: 0)
        /// When the controller was last judged to be moving.
        var lastMotion: CFTimeInterval = 0
        /// Largest |rate| seen per axis since the debug readout last asked.
        var peak = SIMD3<Float>(repeating: 0)
    }

    #if DEBUG
    /// Peak |rate| per axis since the last call, for the debug readout.
    func debugTakePeakRate(for controller: GCController) -> SIMD3<Float> {
        gyroLock.lock(); defer { gyroLock.unlock() }
        let id = ObjectIdentifier(controller)
        let p = gyroAccumulators[id]?.peak ?? .zero
        gyroAccumulators[id]?.peak = .zero
        return p
    }
    #endif
    private var gyroAccumulators: [ObjectIdentifier: GyroAccumulator] = [:]
    private let gyroLock = NSLock()

    #if DEBUG
    /// Total sensor callbacks seen for a controller, for the debug readout.
    func debugGyroSampleCount(for controller: GCController) -> Int {
        gyroLock.lock(); defer { gyroLock.unlock() }
        return gyroTotalSamples[ObjectIdentifier(controller)] ?? 0
    }
    private var gyroTotalSamples: [ObjectIdentifier: Int] = [:]
    #endif

    #if DEBUG
    /// The rotation integrated since the engine last drained it (radians
    /// about X, Y and Z), for the bench's turn test: with no preset
    /// running nothing drains it, so a quarter turn on a table should move
    /// one component by about 1.57.
    func debugIntegratedAngle(for controller: GCController) -> SIMD3<Float> {
        gyroLock.lock(); defer { gyroLock.unlock() }
        return gyroAccumulators[ObjectIdentifier(controller)]?.angle ?? .zero
    }
    #endif

    private func installGyroIntegrator(_ motion: GCMotion, for controller: GCController) {
        let key = ObjectIdentifier(controller)
        gyroLock.lock()
        if gyroAccumulators[key] == nil { gyroAccumulators[key] = GyroAccumulator() }
        gyroLock.unlock()
        motion.valueChangedHandler = { [weak self] m in
            guard let self, m.hasRotationRate else { return }
            let now = CACurrentMediaTime()
            let r = m.rotationRate
            // An uncalibrated pad can publish NaN just after connecting;
            // one such sample would poison the running mean for good.
            guard r.x.isFinite, r.y.isFinite, r.z.isFinite else { return }
            self.gyroLock.lock()
            var acc = self.gyroAccumulators[key] ?? GyroAccumulator()
            // First sample after a pause has no interval to integrate over;
            // clamp long gaps so a stall does not land as one giant step.
            let dt = acc.lastSample == 0 ? 0 : min(0.05, now - acc.lastSample)
            let sample = SIMD3(Float(r.x), Float(r.y), Float(r.z))
            acc.angle += sample * Float(dt)
            acc.covered += dt
            acc.peak = SIMD3(max(acc.peak.x, abs(sample.x)), max(acc.peak.y, abs(sample.y)), max(acc.peak.z, abs(sample.z)))
            // EMA with a 0.5 s time constant.
            let alpha = dt > 0 ? Float(1 - exp(-dt / 0.5)) : 1
            acc.mean += (sample - acc.mean) * alpha
            let dev = SIMD3(abs(sample.x - acc.mean.x), abs(sample.y - acc.mean.y), abs(sample.z - acc.mean.z))
            acc.jitter += (dev - acc.jitter) * alpha
            acc.lastSample = now
            acc.samples += 1
            self.gyroAccumulators[key] = acc
            #if DEBUG
            self.gyroTotalSamples[key, default: 0] += 1
            #endif
            self.gyroLock.unlock()
        }
    }

    /// Per channel bookkeeping for the tilt estimate (pitch on gyro X, roll
    /// on gyro Y) and the integrated turn on gyro Z. The tilt itself is read
    /// from `tiltGravity`; `estimate` keeps the latest pitch or roll so the
    /// editor's display read can show it. The sign relating each gyro axis
    /// to the accelerometer is learned from the first real movement rather
    /// than assumed, so a differently mounted sensor still works.
    private struct AxisFusion {
        var estimate: Float = 0          // radians, fused
        var gyroOnly: Float = 0          // radians, gyro integral alone
        var lastAccelAngle: Float = 0
        var lastGyroOnly: Float = 0
        var correlation: Float = 0
        /// +1 from the measured frame (X right, Y forward, Z up out of the
        /// face, right-handed): nose up makes both the gyro X integral and
        /// the accelerometer pitch positive; right side down does the same
        /// for gyro Y and accelerometer roll. Flipped only if real movement
        /// proves otherwise.
        var sign: Float = 1
        /// Whether `sign` has been settled by movement (or a saved sign);
        /// flipping it again then takes a stronger correlation.
        var committed = false
        var seeded = false
        var lastCorrectedRate = SIMD3<Float>(repeating: 0)
    }
    private struct FusionKey: Hashable { let controller: ObjectIdentifier; let channel: MotionChannel }
    private var axisFusion: [FusionKey: AxisFusion] = [:]
    /// Gravity as each controller sees it: a unit vector in the
    /// accelerometer's frame ((0, 0, -1) lying flat), carried through every
    /// turn by the gyro and eased onto the accelerometer while the controller
    /// is quiet. Pitch and roll are both read from it. They used to be two
    /// separate integrals of the gyro X and Y rates, each pulled onto its own
    /// accelerometer angle; a controller held nose up and turned left or
    /// right shows much of that turn on gyro Y, so the roll integral moved
    /// with the turn and the accelerometer then dragged it back over half a
    /// second: on Gyro Aim the pointer went sideways and glided home again,
    /// the "spazzy" and drifting feel. Carried as one vector, a turn about
    /// gravity changes neither pitch nor roll, so only a real tilt moves them.
    private var tiltGravity: [ObjectIdentifier: SIMD3<Float>] = [:]
    static let motionRezeroedNotification = Notification.Name("InputConfig.motionRezeroed")
    /// A pad's tilt sign was learned or changed: the pointer re-anchors.
    static let tiltSignLearnedNotification = Notification.Name("InputConfig.tiltSignLearned")
    /// Per pad (by its calibration identity), the sign found between gyro X
    /// and Y and the accelerometer's pitch and roll.
    static let learnedTiltSignsKey = "InputConfig.learnedTiltSigns"
    static var learnedTiltSigns: [String: [Float]] {
        get { (UserDefaults.standard.dictionary(forKey: learnedTiltSignsKey) as? [String: [Float]]) ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: learnedTiltSignsKey) }
    }

    /// The accelerometer's angle for a tilt axis, from the gravity direction
    /// it reports (down, in the controller's frame; (0, 0, -1) when flat).
    /// Rotation rate about gravity, positive when the pad turns clockwise
    /// seen from above (pointing right). Nil when the accelerometer is not
    /// reading gravity cleanly, in which case the caller uses the pad's own
    /// Z rate, which is the same thing for a pad held flat.
    private func worldYawRate(gx: Float, gy: Float, gz: Float, motion: GCMotion) -> Float? {
        var g: SIMD3<Float>
        if motion.hasGravityAndUserAcceleration {
            g = SIMD3(Float(motion.gravity.x), Float(motion.gravity.y), Float(motion.gravity.z))
        } else {
            let a = motion.acceleration
            g = SIMD3(Float(a.x), Float(a.y), Float(a.z))
            let mag = (g * g).sum().squareRoot()
            guard mag.isFinite, abs(mag - 1) < 0.15 else { return nil }
        }
        let mag = (g * g).sum().squareRoot()
        guard mag.isFinite, mag > 0.5 else { return nil }
        g /= mag
        // Gravity points down. Turning right is clockwise from above, which is
        // a negative rotation about up, so a positive rotation about down.
        let rate = gx * g.x + gy * g.y + gz * g.z
        return rate.isFinite ? rate : nil
    }

    /// Gyro Z as every reader sees it: the turn about gravity. While the
    /// accelerometer is not reading gravity cleanly (a fast flick adds
    /// centripetal force) the tracked gravity direction stands in, which
    /// keeps the same sign; the pad's own Z rate has the opposite sign for
    /// a pad held flat, so the pointer jerked back for a poll or two in the
    /// middle of fast turns.
    private func turnRate(_ controller: GCController, gx: Float, gy: Float, gz: Float, motion: GCMotion) -> Float {
        if let rate = worldYawRate(gx: gx, gy: gy, gz: gz, motion: motion) { return rate }
        if let g = tiltGravity[ObjectIdentifier(controller)] {
            let rate = gx * g.x + gy * g.y + gz * g.z
            if rate.isFinite { return rate }
        }
        return gz
    }

    private static func accelAngle(_ channel: MotionChannel, ax: Float, ay: Float, az: Float) -> Float {
        switch channel {
        case .gyroX: return atan2(-ay, (ax * ax + az * az).squareRoot())   // pitch: nose up +
        case .gyroY: return atan2(ax, (ay * ay + az * az).squareRoot())    // roll: right side down +
        default: return 0
        }
    }

    #if DEBUG
    func debugPitchFusion(for controller: GCController) -> String {
        let id = ObjectIdentifier(controller)
        guard let f = axisFusion[FusionKey(controller: id, channel: .gyroX)] else { return "fusion: none" }
        let r = axisFusion[FusionKey(controller: id, channel: .gyroY)]
        let key = MotionCalibrationService.identityKey(for: controller)
        let cal = MotionCalibrationService.shared.calibration(forKey: key)
        return String(format: "fusion: pitch sign=%+.0f est=%.4f gyroOnly=%.4f accel=%.4f | roll sign=%+.0f est=%.4f gyroOnly=%.4f accel=%.4f | corrected x=%+.4f y=%+.4f z=%+.4f | stored drift x=%.5f y=%.5f z=%.5f",
                      f.sign, f.estimate, f.gyroOnly, f.lastAccelAngle,
                      r?.sign ?? 0, r?.estimate ?? 0, r?.gyroOnly ?? 0, r?.lastAccelAngle ?? 0,
                      f.lastCorrectedRate.x, f.lastCorrectedRate.y, f.lastCorrectedRate.z,
                      cal?.gyroDriftX ?? 0, cal?.gyroDriftY ?? 0, cal?.gyroDriftZ ?? 0)
    }
    #endif

    /// One channel of fused tilt for a poll: the gyro's own turn, the extra
    /// change the estimate made beyond it, and the absolute angle (radians).
    struct FusedTilt { var gyro: Float; var correction: Float; var absolute: Float }

    /// Turn a world-fixed direction, seen from the controller, by the
    /// controller's own rotation over one step. The controller turns by
    /// `rate * dt` (rad/s about its X, Y and Z axes, right-handed), so the
    /// direction turns the other way in its frame. Exact for any step size
    /// (Rodrigues' formula), and a unit vector stays a unit vector.
    nonisolated static func rotateIntoBody(_ v: SIMD3<Float>, rate: SIMD3<Float>, dt: Float) -> SIMD3<Float> {
        let theta = rate * dt
        let angle = (theta * theta).sum().squareRoot()
        guard angle.isFinite, angle > 1e-9 else { return v }
        let k = theta / angle
        let c = cosf(angle), s = -sinf(angle)
        let kxv = SIMD3(k.y * v.z - k.z * v.y, k.z * v.x - k.x * v.z, k.x * v.y - k.y * v.x)
        return v * c + kxv * s + k * (k * v).sum() * (1 - c)
    }

    /// One poll of the gravity estimate: carried by the gyro, then eased
    /// toward the measured direction while the accelerometer reads gravity
    /// alone and the controller is not turning fast (a fast turn adds
    /// centripetal force to the reading). Over a few tenths of a second, and
    /// never more than about a degree per poll, so a movement that stops
    /// leaves no lump. Pure, for the tests.
    nonisolated static func stepGravity(_ g: SIMD3<Float>, measured: SIMD3<Float>, rate: SIMD3<Float>,
                                        dt: Float, gravityOnly: Bool) -> SIMD3<Float> {
        var out = rotateIntoBody(g, rate: rate, dt: dt)
        let speed = (rate * rate).sum().squareRoot()
        if gravityOnly, dt > 0, speed < 1.5 {
            let tau: Float = speed < 0.05 ? 0.2 : 0.6
            var step = (measured - out) * (1 - expf(-dt / tau))
            let length = (step * step).sum().squareRoot()
            if length > 0.02 { step *= 0.02 / length }
            out += step
        }
        let n = (out * out).sum().squareRoot()
        return n.isFinite && n > 1e-6 ? out / n : measured
    }

    /// Pitch and roll this poll, fused from gyro and accelerometer (see
    /// `tiltGravity`). Nil without a usable accelerometer reading. The
    /// absolutes are signed the way the gyro turns (nose up and right side
    /// down positive on the measured frame), as the pointing path expects.
    /// When the engine last fused each pad's tilt. A display read with no
    /// recent fuse (no preset running, or none reading this pad) works the
    /// angles out from gravity itself: the meters stood still or froze at
    /// the last preset's angle.
    private var lastFuseAt: [ObjectIdentifier: TimeInterval] = [:]

    private func fuseTilt(controller: GCController, motion: GCMotion, rate: SIMD3<Float>,
                          interval: Float) -> (pitch: FusedTilt, roll: FusedTilt)? {
        let a = motion.acceleration
        let accel = SIMD3(Float(a.x), Float(a.y), Float(a.z))
        let mag = (accel * accel).sum().squareRoot()
        guard mag.isFinite, mag > 0.2 else { return nil }
        let measured = accel / mag
        let id = ObjectIdentifier(controller)
        let now = ProcessInfo.processInfo.systemUptime
        // A gap (the preset stopped, the pad set down and picked up at
        // another angle) starts the estimate where the pad is now: the old
        // one glided the pointer about 500 px with the pad held still.
        let resumed = lastFuseAt[id].map { now - $0 > 0.25 } ?? true
        if resumed { tiltGravity[id] = nil }
        lastFuseAt[id] = now
        let gravityOnly = abs(mag - 1) < 0.1
        let xKey = FusionKey(controller: id, channel: .gyroX)
        let yKey = FusionKey(controller: id, channel: .gyroY)
        // A pad seen before starts with the way its gyro and accelerometer
        // were found to relate, rather than learning it again on every
        // connection, which sent the pointer the wrong way at first and
        // then leapt when the sign was learned.
        if axisFusion[xKey] == nil || axisFusion[yKey] == nil {
            let saved = seededTiltSigns(for: controller)
            for (key, sign) in [(xKey, saved?.x), (yKey, saved?.y)] where axisFusion[key] == nil {
                var seeded = AxisFusion()
                if let sign { seeded.sign = sign; seeded.committed = true }
                axisFusion[key] = seeded
            }
        }
        var fx = axisFusion[xKey] ?? AxisFusion()
        var fy = axisFusion[yKey] ?? AxisFusion()
        if resumed { fx.seeded = false; fy.seeded = false }
        let signsBefore = (fx.sign, fy.sign)
        for (channel, gyroRate) in [(MotionChannel.gyroX, rate.x), (.gyroY, rate.y)] {
            var f = channel == .gyroX ? fx : fy
            let accelAngle = Self.accelAngle(channel, ax: measured.x, ay: measured.y, az: measured.z)
            f.gyroOnly += gyroRate * interval
            if !f.seeded { f.lastAccelAngle = accelAngle; f.lastGyroOnly = f.gyroOnly }
            if gravityOnly {
                let dA = max(-0.2, min(0.2, accelAngle - f.lastAccelAngle))
                let dG = max(-0.2, min(0.2, f.gyroOnly - f.lastGyroOnly))
                f.correlation = max(-1, min(1, f.correlation + dA * dG))
                // A sign once committed holds until the evidence runs well
                // the other way (0.3, not 0.05): hovering at the edge flipped
                // it on every crossing, each one a defaults write and a
                // pointer re-anchor.
                let flip: Float = f.committed ? 0.3 : 0.05
                if f.correlation < -flip, f.sign != -1 { f.sign = -1; f.committed = true }
                else if f.correlation > flip, f.sign != 1 { f.sign = 1; f.committed = true }
                else if !f.committed, abs(f.correlation) > flip { f.committed = true }
            }
            f.lastAccelAngle = accelAngle; f.lastGyroOnly = f.gyroOnly
            f.lastCorrectedRate = rate
            if channel == .gyroX { fx = f } else { fy = f }
        }
        if (fx.sign, fy.sign) != signsBefore {
            // Remembered for this pad, and the pointer's tilt anchor taken
            // again where the pad is now, so the new sign does not leap it.
            var all = Self.learnedTiltSigns
            let identity = MotionCalibrationService.identityKey(for: controller)
            if all[identity] != [fx.sign, fy.sign] {
                all[identity] = [fx.sign, fy.sign]
                Self.learnedTiltSigns = all
            }
            tiltSignSeeds[id] = .some((fx.sign, fy.sign))
            NotificationCenter.default.post(name: Self.tiltSignLearnedNotification, object: nil)
        }
        let previous = tiltGravity[id] ?? measured
        // Which way each gyro axis carries the gravity estimate, learned
        // from the controller rather than assumed: `sign` says whether the
        // accelerometer's angle rises or falls as that gyro axis turns, and
        // the gyro's turn of the estimate must move the angle the same way.
        // An assumed right-handed frame was backward on a DualSense, so the
        // estimate followed every movement the wrong way and the pointer
        // went the opposite direction until the accelerometer caught up.
        func turnSign(_ channel: MotionChannel, axis: Int) -> Float {
            var unit = SIMD3<Float>(repeating: 0)
            unit[axis] = 1
            let turned = Self.rotateIntoBody(previous, rate: unit, dt: 0.01)
            let d = Self.accelAngle(channel, ax: turned.x, ay: turned.y, az: turned.z)
                - Self.accelAngle(channel, ax: previous.x, ay: previous.y, az: previous.z)
            return d >= 0 ? 1 : -1
        }
        let flipX: Float = turnSign(.gyroX, axis: 0) == fx.sign ? 1 : -1
        let flipY: Float = turnSign(.gyroY, axis: 1) == fy.sign ? 1 : -1
        let g = Self.stepGravity(previous, measured: measured,
                                 rate: SIMD3(rate.x * flipX, rate.y * flipY, rate.z),
                                 dt: interval, gravityOnly: gravityOnly)
        tiltGravity[id] = g
        func output(_ channel: MotionChannel, _ f: inout AxisFusion, gyroRate: Float) -> FusedTilt {
            let absolute = f.sign * Self.accelAngle(channel, ax: g.x, ay: g.y, az: g.z)
            let gyro = gyroRate * interval
            let correction = f.seeded ? (absolute - f.estimate) - gyro : 0
            f.estimate = absolute
            f.seeded = true
            return FusedTilt(gyro: gyro, correction: correction, absolute: absolute)
        }
        let pitch = output(.gyroX, &fx, gyroRate: rate.x)
        let roll = output(.gyroY, &fy, gyroRate: rate.y)
        axisFusion[xKey] = fx
        axisFusion[yKey] = fy
        return (pitch, roll)
    }

    /// Drop the gyro accumulator and fusion state of a controller that left.
    /// The tilt signs remembered for a pad, read from the defaults once per
    /// controller object: nil when none were learned. The display read
    /// them from the defaults on every poll.
    private var tiltSignSeeds: [ObjectIdentifier: (x: Float, y: Float)?] = [:]
    private func seededTiltSigns(for controller: GCController) -> (x: Float, y: Float)? {
        let id = ObjectIdentifier(controller)
        if let seeded = tiltSignSeeds[id] { return seeded }
        let saved = Self.learnedTiltSigns[MotionCalibrationService.identityKey(for: controller)]
        var signs: (x: Float, y: Float)?
        if let saved, saved.count == 2 { signs = (saved[0] < 0 ? -1 : 1, saved[1] < 0 ? -1 : 1) }
        tiltSignSeeds[id] = .some(signs)
        return signs
    }

    func forgetMotionState(id: ObjectIdentifier) {
        gyroLock.lock(); gyroAccumulators.removeValue(forKey: id); gyroLock.unlock()
        gravityEstimate.removeValue(forKey: id)
        tiltGravity.removeValue(forKey: id)
        tiltSignSeeds.removeValue(forKey: id)
        lastFuseAt.removeValue(forKey: id)
        for channel in MotionChannel.allCases {
            axisFusion.removeValue(forKey: FusionKey(controller: id, channel: channel))
        }
    }

    /// The raw rate averaged over the last half second, or the instantaneous
    /// value when no samples have arrived yet.
    private func meanRawGyroRate(for controller: GCController) -> SIMD3<Float>? {
        gyroLock.lock(); defer { gyroLock.unlock() }
        guard let acc = gyroAccumulators[ObjectIdentifier(controller)], acc.samples >= 0, acc.lastSample > 0 else { return nil }
        return acc.mean
    }

    /// Below this drift-corrected rate (rad/s, about 0.6 degrees per second)
    /// a controller counts as lying still. Shared with the engine's rest gate.
    static let motionRestLimit: Float = 0.01

    /// Drift learning: once the controller has been still for a second, ease
    /// the stored zero toward what it is reading, so slow sensor wander never
    /// becomes pointer creep and nobody has to recalibrate.
    private func learnGyroDrift(controller: GCController, motion: GCMotion,
                                corrected g: SIMD3<Float>, interval: Float, key: String) {
        let id = ObjectIdentifier(controller)
        let now = CACurrentMediaTime()
        let a = motion.acceleration
        let mag = Float((a.x * a.x + a.y * a.y + a.z * a.z).squareRoot())
        gyroLock.lock()
        var acc = gyroAccumulators[id] ?? GyroAccumulator()
        // Still means: the raw rate is steady (hand tremor and real motion
        // both wobble it) and the accelerometer reads gravity and nothing
        // else. Deliberately not "corrected rate is small", which a wrong
        // bias would fail forever.
        let steady = acc.jitter.x < 0.006 && acc.jitter.y < 0.006 && acc.jitter.z < 0.006
        // A NaN reading is not gravity alone: it counted as still, and a
        // wrong zero was learned from it.
        let onlyGravity = mag.isFinite && abs(mag - 1) < 0.05
        let still = steady && onlyGravity && acc.samples >= 0 && acc.lastSample > 0
        if !still { acc.lastMotion = now }
        if acc.lastMotion == 0 { acc.lastMotion = now }
        let restingFor = now - acc.lastMotion
        let mean = acc.mean
        gyroAccumulators[id] = acc
        gyroLock.unlock()
        guard still, restingFor > 1.0 else { return }
        // Ease the stored zero toward the steady raw reading: 10% per poll
        // settles in a tenth of a second and also heals a zero that was
        // taken while moving.
        guard let cal = MotionCalibrationService.shared.calibration(forKey: key) else {
            // A zero the user cleared stays cleared until they zero again;
            // seeding one here undid Clear about a second later.
            guard !MotionCalibrationService.shared.wasCleared(key) else { return }
            MotionCalibrationService.shared.quickZero(forKey: key, gyroX: mean.x, gyroY: mean.y, gyroZ: mean.z,
                                                      accelX: 0, accelY: 0, accelZ: 0, automatic: true)
            return
        }
        let k: Float = 0.1
        MotionCalibrationService.shared.nudgeGyroDrift(dx: (mean.x - cal.gyroDriftX) * k,
                                                      dy: (mean.y - cal.gyroDriftY) * k,
                                                      dz: (mean.z - cal.gyroDriftZ) * k, forKey: key)
    }

    /// True when the controller has been physically still for the last
    /// half second (steady gyro, 1 g on the accelerometer).
    private func isPhysicallyStill(_ controller: GCController, motion: GCMotion) -> Bool {
        let a = motion.acceleration
        let mag = Float((a.x * a.x + a.y * a.y + a.z * a.z).squareRoot())
        gyroLock.lock(); defer { gyroLock.unlock() }
        guard let acc = gyroAccumulators[ObjectIdentifier(controller)] else { return false }
        return acc.jitter.x < 0.006 && acc.jitter.y < 0.006 && acc.jitter.z < 0.006
            && mag.isFinite && abs(mag - 1) < 0.05
    }

    /// The angle turned since the last drain (every sample counted) and the
    /// length of that interval. `angle` is nil when no sample arrived, in
    /// which case the caller integrates the instantaneous rate over the
    /// interval instead.
    /// `quiet`: no sample arrived since the last poll while the pad is
    /// reporting; the next sample's own time step covers this poll, so the
    /// poll turned nothing. Filling it from the rate counted that time
    /// twice, and the pointer went up to 1.7 times as far as the pad turned
    /// on pads whose samples come slower than the engine polls.
    private func drainGyro(for controller: GCController) -> (angle: SIMD3<Float>?, interval: Float, quiet: Bool, rate: SIMD3<Float>?) {
        let key = ObjectIdentifier(controller)
        let now = CACurrentMediaTime()
        gyroLock.lock(); defer { gyroLock.unlock() }
        var acc = gyroAccumulators[key] ?? GyroAccumulator()
        let interval = acc.lastDrain > 0 ? Float(min(0.1, max(1.0 / 1000.0, now - acc.lastDrain))) : 1.0 / 120.0
        // Turn gathered while nobody drained (the engine was off, or this is
        // its first frame) is old: dumping it into the pointer threw the
        // view by every rotation since the engine last ran.
        let stale = acc.lastDrain == 0 || now - acc.lastDrain > 0.25
        let angle: SIMD3<Float>? = acc.samples > 0 && !stale ? acc.angle : nil
        // Any pad that has sent samples and sent none this poll turned
        // nothing, however long ago the last one was: when samples stall
        // (a Bluetooth hiccup, sensors switched off) the instantaneous rate
        // still holds the last value, and integrating it kept the pointer
        // moving for up to a second after the pad stopped.
        let quiet = acc.samples == 0 && !stale && acc.lastSample > 0
        // The rate for switch rows: the samples' own average. Over the poll
        // it read twice the turn when one 60 Hz sample landed in a 120 Hz
        // poll (a key chattered at half its deadzone), and a quiet poll fell
        // back to the last raw rate, which held a key through a stall. The
        // last average carries over a quiet poll or two, then reads still.
        var rate: SIMD3<Float>?
        if angle != nil, acc.covered > 0 {
            rate = acc.angle / Float(acc.covered)
            acc.lastRate = rate ?? .zero
        } else if quiet {
            rate = now - acc.lastSample < 0.05 ? acc.lastRate : .zero
        }
        acc.angle = .zero; acc.covered = 0; acc.samples = 0; acc.lastDrain = now
        gyroAccumulators[key] = acc
        return (angle, interval, quiet, rate)
    }

    /// Ask the controller's `GCMotion` to start reporting gyro and
    /// accelerometer data. Some controllers (Switch Pro, Joy-Con, and some
    /// Bluetooth-paired DualSense / DualShock 4) require explicit activation
    /// before `motion.rotationRate` / `motion.userAcceleration` return
    /// anything other than zero. Apple exposes this via
    /// `sensorsRequireManualActivation` + `sensorsActive`; setting
    /// `sensorsActive = true` is a no-op for controllers that don't require
    /// it, so we always set it.
    /// Whether anything reads motion (the engine, the editor, the
    /// visualizer, the calibration sheet): with nothing reading, every pad's
    /// gyro stream woke the main thread about 250 times a second for the
    /// app's whole life.
    private(set) var motionWanted = false
    private func setMotionSensors(_ wanted: Bool) {
        motionOffRequest &+= 1
        guard wanted != motionWanted else { return }
        if wanted {
            applyMotionSensors(true)
            return
        }
        // A preset switch lets go and retains on one main turn: turned off
        // at once, every pad's IMU went off and on with a fresh integrator.
        let request = motionOffRequest
        DispatchQueue.main.async { [weak self] in
            guard let self, request == self.motionOffRequest else { return }
            self.applyMotionSensors(false)
        }
    }
    private var motionOffRequest = 0

    private func applyMotionSensors(_ wanted: Bool) {
        motionWanted = wanted
        for controller in connectedControllers where ControllerTypeDetector.detect(controller) != .accessController {
            if wanted {
                activateMotionSensors(for: controller)
            } else if let motion = controller.motion {
                motion.valueChangedHandler = nil
                motion.sensorsActive = false
                gyroLock.lock()
                gyroAccumulators[ObjectIdentifier(controller)] = nil
                gyroLock.unlock()
            }
        }
    }

    private func activateMotionSensors(for controller: GCController) {
        guard motionWanted, let motion = controller.motion else { return }
        // Force activation regardless of `sensorsRequireManualActivation`:
        // it's safe on controllers that auto-activate and required on the
        // ones that don't.
        motion.sensorsActive = true
        installGyroIntegrator(motion, for: controller)
        #if DEBUG
        print("[GCS] Motion activated for \(controller.vendorName ?? "?")"
              + " manual=\(motion.sensorsRequireManualActivation)"
              + " active=\(motion.sensorsActive)"
              + " hasRotation=\(motion.hasRotationRate)"
              + " hasAttitude=\(motion.hasAttitude)"
              + " hasGravity=\(motion.hasGravityAndUserAcceleration)")
        #endif
    }

    /// Pre-compute the mapping of extra physical profile buttons for a controller.
    /// This runs once on connection so readControllerState doesn't rebuild it every frame.
    private func cacheExtraButtons(for controller: GCController, at index: Int) {
        // Cache the DualSense check here, once per connection. It is a
        // connection-lifetime constant, and recomputing it per poll frame
        // cost two String.lowercased() allocations per slot.
        let nameBlob = ((controller.vendorName ?? "") + " " + controller.productCategory).lowercased()
        // Not an Access controller GameController names as a DualSense: it
        // has no light bar or Mute, and as one its slot's color and rumble
        // went to the real DualSense.
        let accessPad = ControllerTypeDetector.detect(controller) == .accessController
        if nameBlob.contains("dualsense"), !accessPad {
            dualSenseSlots.insert(index)
        } else if nameBlob.contains("dualshock"), !accessPad {
            dualShockSlots.insert(index)
        }
        guard let gamepad = controller.extendedGamepad else {
            // Profile-only devices (a solo Joy-Con, a remote, an adaptive
            // board with no gamepad profile) get the same treatment as the
            // extras on a gamepad: every button gets one stable index that
            // the state read, Scan, the press log and the automatic layout
            // all share. Known names take their standard index; anything
            // else takes a dynamic index from 20 up, in name order. Before
            // this, unknown names fell back to "digits in the name", which
            // mapped SL, SR and every letter-named button onto A.
            var result: [(GCControllerButtonInput, Int)] = []
            var nextDynamic = 20
            for (name, button) in controller.physicalInputProfile.buttons.sorted(by: { $0.key < $1.key }) {
                if Self.isIgnoredProfileName(name) { continue }
                if let known = Self.knownButtonMap[name] {
                    result.append((button, known))
                } else {
                    result.append((button, nextDynamic)); nextDynamic += 1
                }
            }
            cachedExtraButtons[index] = result
            // The axis map once per connection (read every poll), the axes
            // past the triggers for the extra-axes row, and the shape the
            // accessory watch compares against. Without the shape the watch
            // saw a "changed" device every second, logged it, and rebuilt
            // its details (uptime stuck at 0:00).
            let axisMap = Self.profileAxisIndices(Array(controller.physicalInputProfile.axes.keys))
            cachedProfileAxisMap[index] = axisMap
            cachedExtraAxes[index] = controller.physicalInputProfile.axes
                .compactMap { name, axis in axisMap[name].flatMap { $0 >= 6 ? (axis, $0, name) : nil } }
                .sorted { $0.1 < $1.1 }
            profileShape[index] = controller.physicalInputProfile.elements.count
            return
        }

        var handledObjects = Set<ObjectIdentifier>()
        handledObjects.insert(ObjectIdentifier(gamepad.buttonA))
        handledObjects.insert(ObjectIdentifier(gamepad.buttonB))
        handledObjects.insert(ObjectIdentifier(gamepad.buttonX))
        handledObjects.insert(ObjectIdentifier(gamepad.buttonY))
        handledObjects.insert(ObjectIdentifier(gamepad.leftShoulder))
        handledObjects.insert(ObjectIdentifier(gamepad.rightShoulder))
        handledObjects.insert(ObjectIdentifier(gamepad.leftTrigger as GCControllerButtonInput))
        handledObjects.insert(ObjectIdentifier(gamepad.rightTrigger as GCControllerButtonInput))
        if let o = gamepad.buttonOptions { handledObjects.insert(ObjectIdentifier(o)) }
        if let m = gamepad.buttonMenu as GCControllerButtonInput? { handledObjects.insert(ObjectIdentifier(m)) }
        if let h = gamepad.buttonHome { handledObjects.insert(ObjectIdentifier(h)) }
        if let l = gamepad.leftThumbstickButton { handledObjects.insert(ObjectIdentifier(l)) }
        if let r = gamepad.rightThumbstickButton { handledObjects.insert(ObjectIdentifier(r)) }

        var result: [(GCControllerButtonInput, Int)] = []
        var nextDynamic = 20

        // Apple's GameController framework exposes the DualSense touchpad
        // click and microphone button on a specific subclass, not through
        // the standard physical profile, so cast and pull them explicitly.
        // This ensures the touchpad always maps to index 13 (and mic to 15)
        // regardless of how the physical profile names them.
        // The PlayStation Access controller may be modeled as a DualSense.
        // It has no touch surface or mute button, but a profile can give a
        // socket the touch pad button's function, which arrives on this
        // element: it reads as btn 13, as in 1.5. Its finger positions and
        // mute are still not registered.
        let isAccess = ControllerTypeDetector.detect(controller) == .accessController
        if let dualSense = gamepad as? GCDualSenseGamepad {
            result.append((dualSense.touchpadButton, 13))
            handledObjects.insert(ObjectIdentifier(dualSense.touchpadButton))
        }
        if let dualShock = gamepad as? GCDualShockGamepad,
           let touchpad = dualShock.touchpadButton {
            result.append((touchpad, 13))
            handledObjects.insert(ObjectIdentifier(touchpad))
        }

        // KVC-based discovery for buttons that Apple's typed classes
        // expose but aren't in every SDK: microphoneButton (DualSense
        // mute), and the Edge-specific paddle / function buttons. We
        // ask the runtime whether the property is there - if so, pull
        // the button via `value(forKey:)` and register it with a stable
        // index. This makes the Edge's hardware buttons reachable
        // without depending on a build-time `GCDualSenseEdgeGamepad`
        // symbol that this SDK may not contain.
        let kvcSpecial: [(String, Int)] = [
            ("microphoneButton",      15),
            ("leftPaddleButton",      16),
            ("rightPaddleButton",     17),
            ("leftFunctionButton",    20),
            ("rightFunctionButton",   21)
        ]
        let ns = gamepad as NSObject
        for (key, btnIndex) in kvcSpecial {
            if isAccess && key == "microphoneButton" { continue }
            guard ns.responds(to: NSSelectorFromString(key)) else { continue }
            guard let button = ns.value(forKey: key) as? GCControllerButtonInput else { continue }
            // Skip if we somehow already registered this exact button.
            if handledObjects.contains(ObjectIdentifier(button)) { continue }
            result.append((button, btnIndex))
            handledObjects.insert(ObjectIdentifier(button))
            #if DEBUG
            print("[GCS] KVC discovered \(key) -> btn \(btnIndex) on \(controller.vendorName ?? "?")")
            #endif
        }

        // Diagnostic: log every button name the profile reports the
        // moment we cache. NSLog (not print) so it reaches the unified
        // log immediately and survives across-process redirects - lets
        // the user see via `log stream` in Terminal exactly which
        // names Apple's framework is sending. If the PS / mute /
        // paddle / FN buttons don't appear here AND none were found
        // via KVC above, Apple's framework isn't sending them and we
        // can't map them through standard MFi APIs.
        #if DEBUG
        let profileButtonNames = Array(controller.physicalInputProfile.buttons.keys).sorted()
        NSLog("[GCS] Profile button names for %@ (slot %d): %@",
              controller.vendorName ?? "?",
              index,
              profileButtonNames.joined(separator: ", "))
        NSLog("[GCS] cacheExtraButtons -> %d entries: %@",
              result.count,
              result.map { "\($0.1)" }.joined(separator: ", "))
        #endif

        for (name, button) in controller.physicalInputProfile.buttons.sorted(by: { $0.key < $1.key }) {
            if handledObjects.contains(ObjectIdentifier(button)) { continue }
            if Self.ignoredProfileNames.contains(where: { name.contains($0) }) { continue }
            if isAccess {
                let lower = name.lowercased()
                if lower.contains("touchpad") || lower.contains("mute") || lower.contains("microphone") { continue }
            }

            result.append((button, Self.extraButtonIndex(name, nextDynamic: &nextDynamic)))
        }

        cachedExtraButtons[index] = result

        // Extra analog inputs. An accessory plugged into an Access
        // Controller or an Xbox Adaptive Controller (a third trigger, a
        // pedal, a proportional joystick) shows up in the profile as an
        // axis past the six a standard pad has. Give each one a stable
        // index from 6 up so it can be read, drawn, and bound like any
        // other axis.
        let standardAxisNames: Set<String> = [
            "Left Thumbstick X Axis", "Left Thumbstick Y Axis",
            "Right Thumbstick X Axis", "Right Thumbstick Y Axis",
            "Direction Pad X Axis", "Direction Pad Y Axis",
        ]
        var axisResult: [(GCControllerAxisInput, Int, String)] = []
        // An Access slot's 6 to 15 belong to AccessControllerPortService, so its GameController extras start at 16.
        var nextAxis = isAccess ? 16 : 6
        for (name, axis) in controller.physicalInputProfile.axes.sorted(by: { $0.key < $1.key })
        where !standardAxisNames.contains(name) {
            // The touchpad's finger positions are axes too, with raw HID
            // names on some controllers; they belong to the touchpad path,
            // not to the accessory list.
            let lower = (axis.localizedName ?? name).lowercased() + " " + name.lowercased()
            if lower.contains("touchpad") { continue }
            axisResult.append((axis, nextAxis, axis.localizedName ?? name))
            nextAxis += 1
        }
        cachedExtraAxes[index] = axisResult
        // The profile's shape is what tells us an accessory arrived or
        // left; remember it so the watcher below can notice a change.
        profileShape[index] = controller.physicalInputProfile.elements.count
    }

    /// Extra analog inputs per slot, discovered from the profile.
    private var cachedExtraAxes: [Int: [(GCControllerAxisInput, Int, String)]] = [:]
    /// Profile-only devices' axis slots by element name, per slot.
    private var cachedProfileAxisMap: [Int: [String: Int]] = [:]
    /// Element count per slot, to spot an accessory being plugged in or out.
    private var profileShape: [Int: Int] = [:]

    /// Accessories can be plugged into a controller that is already
    /// connected: a switch into an Access Controller's expansion port, a
    /// button or pedal into an Xbox Adaptive Controller. macOS sends no
    /// notification for that, so the profile's element count is checked a
    /// few times a second and the slot re-read when it changes. Cheap: one
    /// integer compare per controller per tick.
    private func startAccessoryWatch() {
        guard accessoryWatchTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                for (index, controller) in self.connectedControllers.enumerated() {
                    // A DualSense needs its motion sensors switched on by
                    // hand, and anything else that opens the controller can
                    // switch them off again, which reads as "the gyro
                    // stopped working". Re-assert it while we are here.
                    if self.motionWanted, ControllerTypeDetector.detect(controller) != .accessController,
                       let motion = controller.motion, !motion.sensorsActive {
                        motion.sensorsActive = true
                        self.installGyroIntegrator(motion, for: controller)
                        ActivityLog.shared.info("Controllers",
                            "Motion sensors re-enabled on \(controller.vendorName ?? "controller")")
                    }
                    let shape = controller.physicalInputProfile.elements.count
                    guard self.profileShape[index] != shape else { continue }
                    ActivityLog.shared.info("Controllers",
                        "\(controller.vendorName ?? "Controller") changed shape (\(shape) inputs): re-reading its accessories")
                    self.cacheExtraButtons(for: controller, at: index)
                    self.touchDpadNames.removeValue(forKey: ObjectIdentifier(controller))
                    // Republished only when something a view shows changed
                    // (and the connection time kept), so observers do not
                    // re-render and the uptime does not reset.
                    var info = self.buildControllerInfo(controller)
                    if let old = self.controllerDetails[index] { info.connectedAt = old.connectedAt }
                    if !self.tourStandInHolds(index), self.controllerDetails[index] != info { self.controllerDetails[index] = info }
                    // A new element reads 0 on macOS 26 until it has a value
                    // handler, so the live handlers go on again.
                    self.installLiveInputHandler(for: controller)
                    // A scan in progress should hear the new control too.
                    if self.isScanning { self.setupScanHandlers(for: controller, index: index) }
                }
            }
        }
        // Slack lets macOS fold these slow watches into other wakeups.
        timer.tolerance = 0.2
        accessoryWatchTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }
    private var accessoryWatchTimer: Timer?

    /// The slot a device with this name is connected to, if any. Picking a
    /// device from an input device's menu names it; this is what turns that
    /// name back into the controller whose inputs should be read for that
    /// group, so choosing a DualSense on a group that was set up for an
    /// Access Controller really does switch to the DualSense.
    /// The slot of a connected controller with this name. With several of
    /// the same name (two DualSenses for two players), `preferring` wins
    /// when it is one of them, else the lowest: the dictionaries are
    /// unordered, so both groups could read the same pad, a different one
    /// on each launch.
    func slot(forDeviceNamed name: String, preferring own: Int? = nil) -> Int? {
        let slots = matchingSlots(forDeviceNamed: name)
        guard !slots.isEmpty else { return nil }
        if let own, slots.contains(own) { return own }
        return slots.first
    }

    /// Every connected slot whose controller has this name, lowest first:
    /// exact names, then the names macOS reported, then partial matches.
    /// A pad switched off in the Live Visualizer is left out while another
    /// pad matches, so the working one of two identical pads is read.
    func matchingSlots(forDeviceNamed name: String) -> [Int] {
        let all = allMatchingSlots(forDeviceNamed: name)
        let live = all.filter { !isIgnored(slot: $0) }
        return live.isEmpty ? all : live
    }

    /// Whether some connected pad has exactly this name (or reported it),
    /// so the name is that pad's own and not a partial match.
    func hasWholeNameMatch(_ name: String) -> Bool {
        let wanted = name.trimmingCharacters(in: .whitespaces).lowercased()
        guard !wanted.isEmpty else { return false }
        return controllerDetails.values.contains { $0.name.lowercased() == wanted }
            || controllerNames.values.contains { $0.lowercased() == wanted }
            || rawHIDGamepadSlots.values.contains { $0.productName.lowercased() == wanted }
    }

    private func allMatchingSlots(forDeviceNamed name: String) -> [Int] {
        let wanted = name.trimmingCharacters(in: .whitespaces).lowercased()
        guard !wanted.isEmpty else { return [] }
        let exact = controllerDetails.filter { $0.value.name.lowercased() == wanted }.map(\.key)
        if !exact.isEmpty { return exact.sorted() }
        let reported = controllerNames.filter { $0.value.lowercased() == wanted }.map(\.key)
        if !reported.isEmpty { return reported.sorted() }
        // A pad read raw, by the product string USB or Bluetooth lists it
        // under ("PLAYSTATION(R)3 Controller" for the "DualShock 3" slot),
        // as a pin picked from those lists in 1.6 stored.
        let product = rawHIDGamepadSlots.filter { $0.value.productName.lowercased() == wanted }.map(\.key)
        if !product.isEmpty { return product.sorted() }
        // "Xbox Wireless Controller 2": the second pad of that name, as the
        // device menu numbers them.
        if let space = wanted.lastIndex(of: " "), let n = Int(wanted[wanted.index(after: space)...]), n >= 2 {
            let base = String(wanted[..<space])
            let same = controllerDetails.filter { $0.value.name.lowercased() == base }.map(\.key).sorted()
            // With fewer pads of that name than the number, the group reads
            // nothing: the partial match below gave it the first pad, so
            // player 1's presses fired player 2's rows too.
            if !same.isEmpty { return same.count >= n ? [same[n - 1]] : [] }
        }
        // The two Steam Controller models number their buttons differently,
        // so a name meant for one never falls through to the other. After
        // the numbered rule, so "... 2" still picks the second pad.
        if wanted == "steam controller" { return [] }
        if wanted.hasPrefix("steam controller (2026") {
            return controllerDetails.keys.filter { namingFamily(forSlot: $0) == .steamController2026 }.sorted()
        }
        // A device whose name holds the wanted one first, so "Steam
        // Controller (2026" finds the 2026 pad and not the 2015 one, whose
        // shorter name it also holds.
        let holding = controllerDetails.filter { $0.value.name.lowercased().contains(wanted) }.map(\.key)
        if !holding.isEmpty { return holding.sorted() }
        return controllerDetails.filter { wanted.contains($0.value.name.lowercased()) }.map(\.key).sorted()
    }

    /// The controller each group of a preset reads, worked out together.
    /// Groups pinned to the same device name get different pads of that
    /// name (each its own number first), so two players on two identical
    /// pads never both read one. A group sent to another pad for motion or
    /// the touchpad is not sent to a pad another controller group reads by
    /// number.
    func effectiveSlots(for groups: [JoystickMapping]) -> [Int: Int] {
        var result: [Int: Int] = [:]
        var byName: [String: [Int]] = [:]
        for (i, g) in groups.enumerated() {
            if let n = g.customName?.trimmingCharacters(in: .whitespaces).lowercased(), !n.isEmpty {
                byName[n, default: []].append(i)
            }
        }
        // Numbered names first: "Name 2" is that one pad, so it is taken
        // out of what a plain "Name" can match. Swapping two identical pads
        // between groups left both reading pad 2.
        var taken = Set<Int>()
        // Then whole names, then partial ones: a pin that only holds part
        // of a pad's name never takes the pad another group reads by its
        // whole name.
        func rank(_ name: String) -> Int {
            if unfilledOrNumberedBase(name) != nil { return 0 }
            return hasWholeNameMatch(name) ? 1 : 2
        }
        let ordered = byName.sorted { a, b in
            let ra = rank(a.key), rb = rank(b.key)
            return ra != rb ? ra < rb : a.key < b.key
        }
        // Auto groups with controller rows read their own number, so a
        // family stand-in is not sent there.
        let controllerTypes: Set<InputType> = [.button, .axis, .hat, .motion, .touchpad, .touchpadRegion, .touchpadGesture,
                                               .stickRegion, .stickGesture, .buttonSequence]
        let autoOwn = Set(groups.indices.filter { i in
            (groups[i].customName ?? "").trimmingCharacters(in: .whitespaces).isEmpty
                && controllerDetails[i] != nil
                && groups[i].bindings.contains { controllerTypes.contains($0.input.type) }
        })
        // Pins whose own pad is away are placed after every name that
        // matched, so a family stand-in never takes a pad another group
        // reads by its exact name.
        var away: [(name: String, indices: [Int])] = []
        for (name, indices) in ordered {
            let all = matchingSlots(forDeviceNamed: name)
            let numbered = unfilledOrNumberedBase(name) != nil
            let partial = !numbered && !hasWholeNameMatch(name)
            // A partial name whose only matches are read by whole name
            // waits for its own pad instead.
            if all.isEmpty || (partial && all.allSatisfy { taken.contains($0) }) {
                away.append((name, indices))
                continue
            }
            var matches = numbered ? all : all.filter { !taken.contains($0) }
            // Fewer live pads of that name than groups: a pad switched off
            // in the Live Visualizer stays a group's (it reads nothing)
            // rather than that group doubling up on another group's pad.
            if !numbered, matches.count < indices.count {
                matches += allMatchingSlots(forDeviceNamed: name).filter { !taken.contains($0) && !matches.contains($0) }
            }
            if matches.isEmpty { matches = all }
            var free = matches
            for i in indices where free.contains(i) {
                result[i] = i
                free.removeAll { $0 == i }
            }
            for i in indices where result[i] == nil {
                result[i] = free.isEmpty ? matches[0] : free.removeFirst()
            }
            if !partial { taken.formUnion(indices.compactMap { result[$0] }) }
        }
        for (name, indices) in away {
            let numbered = unfilledOrNumberedBase(name) != nil
            // Pad 2 of a name whose pad 1 is here but pad 2 is not reads
            // nothing; falling back to the group's own number read pad 1
            // and fired both players' rows.
            if numbered, unfilledOrNumberedBase(name).map({ base in controllerDetails.values.contains { $0.name.lowercased() == base } }) == true {
                for i in indices { result[i] = Self.noSlot }
            }
            // A pad of the same family numbers its controls the same
            // way (an Edge for a DualSense pin, an Elite for an Xbox
            // one), so it is read as 1.5 read whatever pad was there.
            for i in indices where result[i] == nil && groups[i].inputKind == .controller {
                if let sibling = familySlot(forDeviceNamed: name, avoiding: taken.union(result.values).union(autoOwn)) {
                    result[i] = sibling
                    taken.insert(sibling)
                }
            }
            // A group pinned to a pad that is away reads nothing, and
            // so claims no slot another group's motion or touchpad rows
            // could fall back to.
            for i in indices where result[i] == nil && groups[i].inputKind == .controller && isDevicePin(name) {
                result[i] = Self.noSlot
            }
        }
        let claimed = Set(groups.indices.filter { i in
            result[i] == nil && groups[i].bindings.contains { controllerTypes.contains($0.input.type) }
        })
        let pinned = Set(groups.indices.filter { result[$0] != nil && Self.readsController(groups[$0]) }
            .compactMap { result[$0] }.filter { $0 != Self.noSlot })
        for (i, g) in groups.enumerated() where result[i] == nil {
            var slot = effectiveSlot(for: g, groupIndex: i, avoiding: claimed.subtracting([i]).union(pinned))
            // An Auto group whose own pad another group reads by name takes
            // the next pad no controller group reads (nor a later Auto
            // group's own), so one pad never fires both groups' rows.
            if slot == i, pinned.contains(i), autoOwn.contains(i) {
                let earlier = groups.indices.filter { $0 < i && Self.readsController(groups[$0]) }.compactMap { result[$0] }
                let used = pinned.union(earlier).union(claimed.subtracting([i]))
                slot = controllerDetails.keys.filter { !used.contains($0) && !isIgnored(slot: $0) }.sorted().first ?? Self.noSlot
            }
            result[i] = slot
        }
        return result
    }

    /// A slot no controller ever holds, for a group that should read nothing.
    static let noSlot = 9_999

    /// effectiveSlots for views that ask many times a frame (the Live
    /// Visualizer reads its pad through it dozens of times per redraw):
    /// the same groups within a tenth of a second get the last answer.
    private var slotCache: (key: [String], at: CFTimeInterval, result: [Int: Int])?
    func effectiveSlotsCached(for groups: [JoystickMapping]) -> [Int: Int] {
        let key = groups.map { "\($0.customName ?? "")|\($0.inputKind.rawValue)|\($0.bindings.count)" }
        let now = CACurrentMediaTime()
        if let cache = slotCache, cache.key == key, now - cache.at < 0.1 { return cache.result }
        let result = effectiveSlots(for: groups)
        slotCache = (key, now, result)
        return result
    }

    /// Whether a raw pad's plan already reads this axis 0 to 1 (a Logitech
    /// wheel's clutch, a descriptor trigger): Rests at one end would then
    /// make it read half way at rest.
    func axisReadsOneWay(slot: Int, index: Int) -> Bool {
        guard let pad = rawHIDGamepadSlots[slot], case .generic(let layout)? = pad.profile?.layout,
              let plan = layout.extended else { return false }
        return plan.reports.contains { $0.axes.contains { $0.index == index && $0.unipolar } }
    }

    /// Whether a group reads a controller: set to one, or Auto with
    /// controller rows. Keyboard, mouse, MIDI and screen groups do not,
    /// though they resolve to their own number.
    static func readsController(_ group: JoystickMapping) -> Bool {
        switch group.inputKind {
        case .controller: return true
        // A touchpad group reads a controller's touchpad when its rows do.
        case .auto, .touchpad:
            let types: Set<InputType> = [.button, .axis, .hat, .motion, .touchpad, .touchpadRegion, .touchpadGesture,
                                         .stickRegion, .stickGesture, .buttonSequence]
            return group.bindings.contains { types.contains($0.input.type) }
        default: return false
        }
    }

    /// Pads that number every control the same way, by the words in their
    /// names: a group pinned to one reads another of the same family when
    /// its own is away.
    static func padFamily(_ name: String) -> String? {
        let n = name.lowercased()
        if n.contains("dualsense") { return "dualsense" }
        if n.contains("dualshock 4") { return "dualshock4" }
        if n.contains("xbox") && !n.contains("360") && !n.contains("adaptive") { return "xbox" }
        return nil
    }

    /// The lowest connected slot whose pad is of the same family as a
    /// pinned name, when no pad of that exact name is here.
    func familySlot(forDeviceNamed name: String, avoiding: Set<Int> = []) -> Int? {
        guard let family = Self.padFamily(name) else { return nil }
        // "Xbox Wireless Controller 2" is player 2's own pad: player 1's
        // must not stand in for it.
        // Only when the rest is a pad's own name: "Series 2" is part of the
        // Elite Series 2's name, and its pin got no stand-in.
        let lower = name.lowercased()
        if let space = lower.lastIndex(of: " "), Int(lower[lower.index(after: space)...]) != nil,
           isDevicePin(String(name[..<space])) { return nil }
        return controllerDetails.filter { !avoiding.contains($0.key) && !isIgnored(slot: $0.key) && Self.padFamily($0.value.name) == family }
            .keys.sorted().first
    }

    /// The device a group is waiting for: pinned to a controller that is
    /// away while another one is connected. Nil when the group reads a pad
    /// or nothing is connected at all.
    func waitingDeviceName(forGroup index: Int, in groups: [JoystickMapping]) -> String? {
        guard index < groups.count, groups[index].inputKind == .controller,
              let name = groups[index].customName, !controllerDetails.isEmpty,
              effectiveSlots(for: groups)[index] == Self.noSlot else { return nil }
        return name
    }

    /// Use the connected controller found every pad read by another group.
    @MainActor static func sayEveryPadInUse() {
        NSSound.beep()
        AccessibilityNotification.Announcement(String(localized: "Every connected controller is read by another input device")).post()
    }

    /// The connected pad a waiting group should read instead, by the name
    /// the device menu gives it: the lowest slot no other group reads. Nil
    /// when every connected pad is read by another group.
    func standInPadName(forGroup index: Int, in groups: [JoystickMapping]) -> String? {
        let others = Set(effectiveSlots(for: groups).filter { $0.key != index && $0.key < groups.count && Self.readsController(groups[$0.key]) }.map(\.value))
        let gc = connectedControllers.map { $0.vendorName ?? $0.productCategory }
        let raw = rawHIDGamepadSlots.sorted { $0.key < $1.key }
        let wheels = racingWheelNames
        let names = JoystickGroupView.numberedNames(gc + raw.map(\.value.displayName) + wheels.map(\.name))
        var bySlot: [Int: String] = [:]
        for i in gc.indices { bySlot[i] = names[i] }
        for (j, entry) in raw.enumerated() { bySlot[entry.key] = names[gc.count + j] }
        for (j, entry) in wheels.enumerated() { bySlot[entry.slot] = names[gc.count + raw.count + j] }
        if let steam = steamControllerSlot, let name = controllerDetails[steam]?.name { bySlot[steam] = name }
        guard let slot = bySlot.keys.filter({ !others.contains($0) && !isIgnored(slot: $0) }).sorted().first else { return nil }
        return bySlot[slot]
    }

    /// Names of every pad this Mac has had connected, lowercased, so a
    /// group's name can be told apart as a device pin or a label.
    private static let seenNamesKey = "InputConfig.seenControllerNames"
    private var seenNames: Set<String> = Set(UserDefaults.standard.stringArray(forKey: GameControllerService.seenNamesKey) ?? [])

    private func rememberSeenNames() {
        let fresh = controllerDetails.values.map { $0.name.lowercased() }
            .filter { !$0.isEmpty && !$0.hasSuffix("(tutorial)") && !seenNames.contains($0) }
        guard !fresh.isEmpty else { return }
        #if DEBUG
        if marketingFakeActive { return }
        #endif
        // With what is stored, so names a backup restore added are kept.
        seenNames.formUnion(UserDefaults.standard.stringArray(forKey: Self.seenNamesKey) ?? [])
        seenNames.formUnion(fresh)
        UserDefaults.standard.set(Array(seenNames.sorted().prefix(200)), forKey: Self.seenNamesKey)
    }

    /// Whether a group's name pins it to one device: the name of a pad this
    /// Mac has had connected (a trailing pad number aside), or a built-in
    /// preset's target. A name typed as a label ("Player 1") is not one,
    /// and that group reads its own slot, as in 1.5.
    func isDevicePin(_ name: String) -> Bool {
        let wanted = name.trimmingCharacters(in: .whitespaces).lowercased()
        guard !wanted.isEmpty else { return false }
        if wanted == ExamplePresets.steamTarget2015.lowercased() || wanted == ExamplePresets.steamTarget2026.lowercased() { return true }
        func known(_ name: String) -> Bool {
            if seenNames.contains(name) { return true }
            // A name a backup restore added since this list was read.
            let stored = UserDefaults.standard.stringArray(forKey: Self.seenNamesKey) ?? []
            guard stored.contains(name) else { return false }
            seenNames.formUnion(stored)
            return true
        }
        if known(wanted) { return true }
        if let space = wanted.lastIndex(of: " "), Int(wanted[wanted.index(after: space)...]) != nil {
            return known(String(wanted[..<space]))
        }
        return false
    }

    /// The base of a numbered device name ("xbox wireless controller" for
    /// "xbox wireless controller 2") when no pad has the whole name, else nil.
    private func unfilledOrNumberedBase(_ name: String) -> String? {
        let wanted = name.trimmingCharacters(in: .whitespaces).lowercased()
        guard let space = wanted.lastIndex(of: " "), let n = Int(wanted[wanted.index(after: space)...]), n >= 2,
              !controllerDetails.values.contains(where: { $0.name.lowercased() == wanted }) else { return nil }
        return String(wanted[..<space])
    }

    /// The controller an input device group should read. In order: the
    /// device picked from its menu when that device is connected; then, if
    /// the group binds motion or the touchpad and the controller at its own
    /// position has neither, the connected controller that does (so a gyro
    /// preset works when the gyro controller is not the first one plugged
    /// in); otherwise the slot with the same number as the group.
    func effectiveSlot(for mapping: JoystickMapping, groupIndex: Int, avoiding: Set<Int> = []) -> Int {
        // Not a pad another group has: a group named "Xbox" with one pad here
        // fired on every press of the pad group 0 is pinned to.
        if let name = mapping.customName, let picked = slot(forDeviceNamed: name, preferring: groupIndex), !avoiding.contains(picked) {
            return picked
        }
        // A group set to one controller from the device menu reads nothing
        // while that controller is away: reading whatever pad sat at its
        // slot fired rows written for another layout.
        if mapping.inputKind == .controller, let name = mapping.customName {
            if let sibling = familySlot(forDeviceNamed: name, avoiding: avoiding) { return sibling }
            if isDevicePin(name) { return Self.noSlot }
        }
        let own = controllerDetails[groupIndex]
        let usesMotion = mapping.bindings.contains { $0.input.type == .motion }
        // Not to the 2015 Steam Controller, which numbers its buttons its
        // own way: the group's other rows fired the wrong controls there.
        // Unless the rows are written for it (scanned from it, or drawn as it).
        let steamRows = mapping.deviceFingerprint == "steam" || mapping.controllerModel == ControllerModelID.steamController2015.rawValue
        if usesMotion, own?.supportsMotion != true,
           let capable = controllerDetails.filter({ $0.value.supportsMotion && !avoiding.contains($0.key) && !isIgnored(slot: $0.key)
                && (steamRows || namingFamily(forSlot: $0.key) != .steamController) })
            .keys.sorted().first {
            return capable
        }
        let usesTouchpad = mapping.bindings.contains {
            [.touchpad, .touchpadRegion, .touchpadGesture].contains($0.input.type)
        }
        if usesTouchpad, own?.hasTouchpad != true,
           let capable = controllerDetails.filter({ $0.value.hasTouchpad && !avoiding.contains($0.key) && !isIgnored(slot: $0.key)
                && (steamRows || namingFamily(forSlot: $0.key) != .steamController) })
            .keys.sorted().first {
            return capable
        }
        return groupIndex
    }

    /// Which pad holds each slot, as a stable identity for the hot-plug log.
    private func slotIdentities() -> [Int: String] {
        var out: [Int: String] = [:]
        for (i, c) in connectedControllers.enumerated() { out[i] = "gc:\(ObjectIdentifier(c).hashValue)" }
        if let s = steamControllerSlot { out[s] = "steam" }
        for (slot, pad) in rawHIDGamepadSlots { out[slot] = "hid:\(pad.id)" }
        for slot in racingWheelSlots.keys { out[slot] = occupantToken(forSlot: slot) }
        return out
    }

    /// The touch sensors a button sequence leaves out, as Scan does: a thumb
    /// touches a Steam Controller's pad or stick before it clicks, so a
    /// touch recorded as a step, or breaking a sequence between presses.
    /// Slot 0 shows the tour's stand-in: a refresh of the real pad's
    /// details there replaced it mid-tour.
    func tourStandInHolds(_ index: Int) -> Bool {
        index == 0 && tutorialFakeControllerActive && controllerDetails[0]?.name.hasSuffix("(Tutorial)") == true
    }

    func sequenceTouchCodes(slot: Int) -> Set<Int> {
        if slot == steamControllerSlot {
            return Set([SteamControllerButton.leftPadTouch, .rightPadTouch, .stickActive].map(\.rawValue))
        }
        if rawHIDGamepadSlots[slot]?.profile?.layout == .steamController2026 { return Set(20...25) }
        return []
    }

    func controllerName(at index: Int) -> String {
        if index < connectedControllers.count {
            return connectedControllers[index].vendorName ?? String(localized: "Controller \(index)")
        }
        // Steam Controller virtual slot just past the real MFi ones.
        if let steamSlot = steamControllerSlot, index == steamSlot {
            return "Steam Controller"
        }
        #if DEBUG
        // Marketing capture: name the synthetic controllers so the visualizer
        // header reads like a real session instead of "No controller in slot".
        if marketingFakeActive, let name = controllerNames[index] { return name }
        #endif
        // Pads read directly (generic USB pads, the GameCube adapter, a
        // Stream Deck) have their own slots; they showed as missing.
        if let gamepad = rawHIDGamepadSlots[index] { return gamepad.displayName }
        if let wheel = racingWheelSlots[index] { return wheel.vendorName ?? Self.racingWheelFallbackName }
        // The tour's stand-in: its slot read "No controller in slot 0" beside
        // a green Connected dot.
        if tutorialFakeControllerActive, index == 0, let name = controllerDetails[0]?.name { return name }
        return String(localized: "No controller in slot \(index)")
    }

    /// Whether a name is the "No controller in slot N" placeholder, in the
    /// app's language (views ask this instead of searching English text).
    static func isNoControllerName(_ name: String) -> Bool { noControllerNames.contains(name) }
    private static let noControllerNames: Set<String> =
        Set((0..<64).map { String(localized: "No controller in slot \($0)") } + (0..<64).map { "No controller in slot \($0)" })

    /// Set the controller's light bar color (DualSense, DualShock 4)
    func setControllerLight(at index: Int) {
        guard index < connectedControllers.count else { return }
        // A held row's color, or else a Set and keep row's, stays through a
        // refresh's repaints, as a kept one does through a held color let
        // go (restoreOutputLight).
        if let kept = outputLight.held[index] ?? outputLight.standing[index] {
            writeOutputLight(slot: index, color: kept)
            return
        }
        // A running preset's color outranks both the stored color and the
        // slot default, so reconnecting a controller cannot change the light
        // out from under an active preset.
        if let o = presetLightOverride {
            applyTemporaryLight(at: index, red: o.r, green: o.g, blue: o.b, brightness: o.brightness)
            return
        }
        // Use stored custom color if set, otherwise use slot default
        if let custom = lightColors[index] {
            applyLight(at: index, red: custom.r, green: custom.g, blue: custom.b)
        } else {
            let colorIndex = index % Self.slotColors.count
            let color = Self.slotColors[colorIndex]
            applyLight(at: index, red: color.r, green: color.g, blue: color.b)
        }
    }

    /// Set a custom light color on a controller
    func setControllerLight(at index: Int, red: Float, green: Float, blue: Float) {
        guard index < connectedControllers.count else { return }
        lightColors[index] = (r: red, g: green, b: blue)
        // Picked while a rainbow runs or ran on the slot: this is the color
        // to put back when the rainbow ends, not the one from before it.
        if colorBeforePresetRainbow[index] != nil { colorBeforePresetRainbow[index] = .some((r: red, g: green, b: blue)) }
        if outputLight.colorBeforeRainbow[index] != nil { outputLight.colorBeforeRainbow[index] = .some((r: red, g: green, b: blue)) }
        saveLightChoice(at: index, color: (r: red, g: green, b: blue), brightness: nil)
        applyLight(at: index, red: red, green: green, blue: blue)
    }

    /// Set light brightness (0=off, 1=dim, 2=bright) by scaling the RGB values
    func setControllerBrightness(at index: Int, brightness: UInt8) {
        guard index < connectedControllers.count else { return }
        lightBrightness[index] = brightness
        // The brightness alone: during a rainbow the slot's color is the
        // cycle's last frame, not a color anyone picked.
        saveLightChoice(at: index, color: nil, brightness: brightness)
        // The same choice as everywhere: a running preset's color first,
        // then the stored one. Repainting the stored color here covered the
        // preset's light on every brightness change.
        setControllerLight(at: index)
    }

    // MARK: Light bar choices kept per controller

    /// The color and brightness picked for a controller from its entry at
    /// the top of the sidebar, by unit (`unitIdentity`), kept across
    /// reconnects and launches. Without it a pad that disconnected and came
    /// back, after sleep or a dropped Bluetooth link, showed its slot's
    /// default color again. The stored table is read at each use, so Reset
    /// Settings and a restored backup take effect at once. Rainbow is not
    /// kept: a pad comes back with the last color picked for it.
    nonisolated static let lightChoicesKey = "InputConfig.controllerLightChoices"

    struct LightChoice: Equatable {
        var red: Float?
        var green: Float?
        var blue: Float?
        var brightness: UInt8?
        var color: (r: Float, g: Float, b: Float)? {
            guard let red, let green, let blue else { return nil }
            return (r: red, g: green, b: blue)
        }
    }

    /// One unit's entry in the stored table, or nil for none. A table from
    /// a hand-edited backup may hold anything: a color needs all three
    /// parts as finite numbers and is held to 0...1, brightness to 0...2,
    /// and an entry with neither counts as none.
    nonisolated static func lightChoice(in table: [String: Any]?, unit: String) -> LightChoice? {
        guard let entry = table?[unit] as? [String: Any] else { return nil }
        func part(_ key: String) -> Float? {
            guard let n = entry[key] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite else { return nil }
            return Float(min(max(n.doubleValue, 0), 1))
        }
        var choice = LightChoice()
        if let r = part("r"), let g = part("g"), let b = part("b") { choice.red = r; choice.green = g; choice.blue = b }
        if let n = entry["brightness"] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite {
            choice.brightness = UInt8(min(max(n.doubleValue.rounded(), 0), 2))
        }
        return choice == LightChoice() ? nil : choice
    }

    /// The table with a unit's choice changed. A nil part keeps what the
    /// unit already had: picking a color keeps its brightness, and setting
    /// the brightness keeps its color.
    nonisolated static func storingLightChoice(color: (r: Float, g: Float, b: Float)?, brightness: UInt8?,
                                               unit: String, in table: [String: Any]) -> [String: Any] {
        var table = table
        var entry = table[unit] as? [String: Any] ?? [:]
        if let color {
            entry["r"] = Double(color.r); entry["g"] = Double(color.g); entry["b"] = Double(color.b)
        }
        if let brightness { entry["brightness"] = Int(min(brightness, 2)) }
        table[unit] = entry
        return table
    }

    /// What each connected pad's stored choice was last looked up under.
    /// A PlayStation pad's serial can be unreadable in the first moments
    /// of a connection, and its unit then reads as the model alone: the
    /// retries after a connection look again once the unit has changed,
    /// and never after a color or brightness was picked this connection.
    private var lightChoiceLoaded: [ObjectIdentifier: String] = [:]
    private static let lightChoicePickedHere = "picked"

    private func loadLightChoice(at index: Int) {
        guard index < connectedControllers.count,
              let table = UserDefaults.standard.dictionary(forKey: Self.lightChoicesKey), !table.isEmpty,
              let unit = unitIdentity(at: index) else { return }
        let id = ObjectIdentifier(connectedControllers[index])
        guard lightChoiceLoaded[id] != unit, lightChoiceLoaded[id] != Self.lightChoicePickedHere else { return }
        lightChoiceLoaded[id] = unit
        guard let choice = Self.lightChoice(in: table, unit: unit) else { return }
        // A rainbow carried over a refresh keeps its own moving color.
        if let color = choice.color, rgbCycleActive[index] != true { lightColors[index] = color }
        if let brightness = choice.brightness { lightBrightness[index] = brightness }
    }

    private func saveLightChoice(at index: Int, color: (r: Float, g: Float, b: Float)?, brightness: UInt8?) {
        guard index < connectedControllers.count, let unit = unitIdentity(at: index) else { return }
        #if DEBUG
        // A test run's scripted pads are not this Mac's controllers.
        if TestCapture.inTestRun { return }
        #endif
        let table = UserDefaults.standard.dictionary(forKey: Self.lightChoicesKey) ?? [:]
        UserDefaults.standard.set(Self.storingLightChoice(color: color, brightness: brightness, unit: unit, in: table),
                                  forKey: Self.lightChoicesKey)
        lightChoiceLoaded[ObjectIdentifier(connectedControllers[index])] = Self.lightChoicePickedHere
    }

    /// Last RGB (already brightness-scaled, 0-255) written per slot. macOS
    /// repaints the DualSense light to its default on focus changes, so we
    /// re-assert this on every system app activation (see the NSWorkspace
    /// observer in init) to keep the user's / preset's color showing.
    private var lastAppliedColor: [Int: (r: UInt8, g: UInt8, b: UInt8)] = [:]
    /// The color this app last put on a slot's light bar, for the Live
    /// Visualizer when the preset sets none.
    /// The color the light is set to, before Dim scales it: the drawing
    /// shows the color itself, and a dimmed one drawn at a quarter read as
    /// black. Off still draws dark.
    private var lastShownColor: [Int: (r: UInt8, g: UInt8, b: UInt8)] = [:]
    func shownLightColor(slot: Int) -> (r: UInt8, g: UInt8, b: UInt8)? { lastShownColor[slot] ?? lastAppliedColor[slot] }
    /// Whether the slot's light shows this color now, as its last write left it.
    func showsLight(_ color: RGBLightColor, slot: Int) -> Bool {
        guard let shown = lastShownColor[slot] else { return false }
        return shown.r == UInt8(min(max(color.floatR * 255, 0), 255)) && shown.g == UInt8(min(max(color.floatG * 255, 0), 255))
            && shown.b == UInt8(min(max(color.floatB * 255, 0), 255))
    }

    /// Last color the RGB rainbow wrote (brightness-scaled, 0-255). When a
    /// focus change interrupts the cycle we snap straight back to THIS color
    /// so the rainbow stays visually continuous across an app switch instead
    /// of flashing the system default.
    private var lastRGBColor: (r: UInt8, g: UInt8, b: UInt8)?

    /// Re-assert the current color via the in-process writer - instant, no
    /// subprocess spawn, no daemon kill - so an app switch snaps back to our
    /// color as fast as possible. During the RGB cycle we re-send the exact
    /// last rainbow color; otherwise each slot's last applied color.
    func reassertLights() {
        guard !leaveLightBar else { return }
        if rgbCycleActive.values.contains(true) {
            if let c = lastRGBColor {
                for (slot, on) in rgbCycleActive where on && writesThroughWriter(slot: slot) {
                    InProcessLightWriter.shared.write(red: c.r, green: c.g, blue: c.b,
                                                      target: lightTarget(forSlot: slot))
                }
            }
            return
        }
        for (slot, c) in lastAppliedColor where writesThroughWriter(slot: slot) {
            InProcessLightWriter.shared.write(red: c.r, green: c.g, blue: c.b,
                                              target: lightTarget(forSlot: slot))
        }
    }

    /// Defense against the focus-change LED repaint. gamecontrolleragentd
    /// repaints the LED on every system focus change; we (1) clear the
    /// player index so it has no player color to repaint TO, and (2)
    /// re-assert our color via the in-process writer on a tight burst of
    /// delays so our write wins the instant the daemon repaints. In-process
    /// writes are essentially free, so we fire several inside the first
    /// ~400 ms to make the correction as fast and smooth as possible.
    private func handleFocusChange() {
        clearPlayerIndices()
        reassertLights()
        for delay in [0.02, 0.05, 0.1, 0.2, 0.4] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.clearPlayerIndices()
                self?.reassertLights()
            }
        }
    }

    /// Set every connected controller's player index to "unset" so macOS
    /// shows no player-number LED color. Cheap and idempotent; safe to
    /// call repeatedly. Nothing else in the app keys off `playerIndex`
    /// (slot numbering is by array index), so clearing it has no side
    /// effects beyond suppressing the system LED color.
    private func clearPlayerIndices() {
        // The light bar left to macOS keeps the player color macOS gives.
        guard !leaveLightBar else { return }
        for c in connectedControllers {
            c.playerIndex = .indexUnset
        }
    }

    /// RGB cycle mode
    @Published var rgbCycleActive: [Int: Bool] = [:]
    private var rgbHue: Float = 0
    /// Drives the live RGB rainbow. A single shared timer services every
    /// slot with the cycle enabled (the LED write targets all Sony
    /// controllers, matching the rest of the light path).
    private var rgbTimer: Timer?
    /// Base loop length and LED update rate. 40 Hz makes the rainbow
    /// seamless; the user-facing speed slider scales the per-tick hue
    /// advance via `rgbCycleSpeed`.
    private let rgbFullLoopSeconds: Double = 3.0
    private let rgbUpdateHz: Double = 40.0
    /// User-adjustable cycle speed (the slider in every RGB menu). 1.0 = one
    /// full rainbow every `rgbFullLoopSeconds`; higher = faster. Persisted so
    /// the choice sticks across launches.
    @Published var rgbCycleSpeed: Double =
        (UserDefaults.standard.object(forKey: "InputConfig.rgbCycleSpeed") as? Double) ?? 1.0 {
        didSet { UserDefaults.standard.set(rgbCycleSpeed, forKey: "InputConfig.rgbCycleSpeed") }
    }
    /// Throttle so we publish to `lightColors` (the UI swatch) at ~10 Hz
    /// instead of the full LED rate, avoiding a 40 Hz SwiftUI re-render storm.
    private var rgbTickCount: Int = 0
    /// What binding rows' light bar outputs changed, so it can be put back
    /// (see the Light bar outputs extension at the end of this file).
    private var outputLight = OutputLightState()

    func toggleRGBCycle(at index: Int) {
        if rgbCycleActive[index] == true {
            stopRGBCycle(at: index)
        } else {
            startRGBCycle(at: index)
        }
    }

    private func startRGBCycle(at index: Int) {
        rgbCycleActive[index] = true
        // The cycle feeds its color into the same background hammer as solid
        // colors (via rgbTick -> startHold), so it survives app-switch throttling.
        // Re-enumerate + open the controller(s) for fast, subprocess-free
        // writes (kept open afterwards for the focus-change re-assert).
        InProcessLightWriter.shared.open()
        startRainbowTimerIfWanted()
    }

    /// Whether the shared rainbow timer has work: a slot is cycling and the
    /// light bar is this app's to write. Left to macOS, a tick would write
    /// nothing, so no timer runs then.
    nonisolated static func rainbowTimerWanted(cycling: Bool, leaveLightBar: Bool) -> Bool {
        cycling && !leaveLightBar
    }

    /// Start the shared rainbow timer unless it runs already or has no work.
    private func startRainbowTimerIfWanted() {
        guard rgbTimer == nil else { return }   // shared timer already running
        guard Self.rainbowTimerWanted(cycling: rgbCycleActive.values.contains(true), leaveLightBar: leaveLightBar) else { return }
        // Do NOT reset rgbHue here: keep the rainbow's current position so the
        // cycle resumes where it left off rather than snapping back to red when
        // it restarts (e.g. after setting a color or a menu round-trip).
        rgbTickCount = 0
        let timer = Timer(timeInterval: 1.0 / rgbUpdateHz, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.rgbTick() }
        }
        rgbTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    #if DEBUG
    /// Whether the shared rainbow timer is running, for the Test Bench.
    var debugRainbowTimerRunning: Bool { rgbTimer != nil }
    #endif

    /// One frame of the rainbow: advance the hue (scaled by the speed
    /// slider), write it straight to the LED via the in-process writer, and
    /// (throttled) update the UI swatch.
    private func rgbTick() {
        // Stop once no slot wants the cycle anymore. We leave the in-process
        // writer open so the focus-change re-assert stays instant.
        guard rgbCycleActive.values.contains(true) else {
            rgbTimer?.invalidate(); rgbTimer = nil
            return
        }

        // Left to the system: the cycle keeps its state for the swatch
        // and writes nothing, so the timer stops too. Turning the switch
        // off starts it again (reloadLightBarControlFromDefaults).
        guard !leaveLightBar else {
            rgbTimer?.invalidate(); rgbTimer = nil
            return
        }
        let (r, g, b) = Self.hsbToRGB(h: rgbHue, s: 1.0, b: 1.0)
        // Honor the brightness of the lowest active slot (a dictionary has
        // no first) the same way applyLight() does - pre-scale the RGB; the
        // report's brightness byte stays at its default.
        // A running preset's rainbow uses the preset's brightness when it sets one.
        let bri = presetRainbow?.brightness ?? rgbCycleActive.filter(\.value).keys.min()
            .flatMap { lightBrightness[$0] } ?? 2
        let scale: Float = switch bri { case 0: 0.0; case 1: 0.25; default: 1.0 }
        let r8 = UInt8(min(max(r * scale * 255, 0), 255))
        let g8 = UInt8(min(max(g * scale * 255, 0), 255))
        let b8 = UInt8(min(max(b * scale * 255, 0), 255))
        // Feed the rainbow frame into the background hammer (200 Hz) instead of
        // writing once from this main-thread timer, which the OS throttles on
        // app switch (causing the LED to flash to the system default mid-cycle).
        for (slot, on) in rgbCycleActive where on && writesThroughWriter(slot: slot) {
            InProcessLightWriter.shared.setHeldColor(red: r8, green: g8, blue: b8,
                                                     target: lightTarget(forSlot: slot))
        }
        lastRGBColor = (r8, g8, b8)   // snap-back target for app switches

        // Publish to the UI swatch at ~10 Hz, not the full 40 Hz LED rate.
        rgbTickCount += 1
        if rgbTickCount % 4 == 0 {
            for (slot, on) in rgbCycleActive where on { lightColors[slot] = (r, g, b) }
        }

        // Hue advance per tick scaled by the speed slider (clamped so the
        // cycle can't stall or run away).
        // A running preset's rainbow cycles at the preset's own speed.
        let speed = min(max(presetRainbow?.speed ?? rgbCycleSpeed, 0.1), 8.0)
        rgbHue += Float(speed / (rgbFullLoopSeconds * rgbUpdateHz))
        if rgbHue > 1.0 { rgbHue -= 1.0 }
    }

    func stopRGBCycle(at index: Int) {
        // Nothing to stop: no publish and no second light write. A drag in
        // the color panel asks this before every color it sets.
        guard rgbCycleActive[index] == true else { return }
        rgbCycleActive[index] = false
        // Freeze on the current color and route it through the normal path
        // so the focus-change re-assert keeps showing it. For this slot
        // even while another still cycles: skipped then, its recorded color
        // stayed the one from before the rainbow and it jumped back to it.
        setControllerLight(at: index)
        // Tear down the shared timer only when no slot is still cycling.
        guard !rgbCycleActive.values.contains(true) else { return }
        rgbTimer?.invalidate(); rgbTimer = nil
        lastRGBColor = nil
    }

    /// Stop the rainbow on every slot at once. Called when a preset with a
    /// light-bar color activates so the preset's color overrides the cycle
    /// instead of being overwritten by the next rainbow frame.
    func stopAllRGBCycles() {
        guard rgbCycleActive.values.contains(true) else { return }
        for key in rgbCycleActive.keys { rgbCycleActive[key] = false }
        rgbTimer?.invalidate(); rgbTimer = nil
        lastRGBColor = nil
    }


    private static func hsbToRGB(h: Float, s: Float, b: Float) -> (Float, Float, Float) {
        let c = b * s
        let x = c * (1 - abs(fmodf(h * 6, 2) - 1))
        let m = b - c
        let (r, g, bl): (Float, Float, Float)
        switch Int(h * 6) % 6 {
        case 0: (r, g, bl) = (c, x, 0)
        case 1: (r, g, bl) = (x, c, 0)
        case 2: (r, g, bl) = (0, c, x)
        case 3: (r, g, bl) = (0, x, c)
        case 4: (r, g, bl) = (x, 0, c)
        default: (r, g, bl) = (c, 0, x)
        }
        return (r + m, g + m, bl + m)
    }

    #if DEBUG
    /// Every preset color this session tried to apply, for the readout.
    var debugTempLightLog: [String] = []
    #endif

    /// The color the running preset asked for. While a preset is active
    /// this is the truth for every light-capable slot: a controller that
    /// connects or reconnects, a refresh, or a rainbow ending must all land
    /// on this, not on the slot's default color. Without it the default
    /// (slot 0 is green) quietly replaced the preset's color mid-session.
    private(set) var presetLightOverride: (r: Float, g: Float, b: Float, brightness: UInt8?)?

    /// Apply a preset's light color to every light-capable slot and keep it
    /// as the override until the preset stops. Safe to call with no
    /// controller connected: the color is applied when one arrives.
    /// The running preset's trigger feel on every DualSense: 0 none, then
    /// light, medium and firm resistance across the whole pull.
    private(set) var presetTriggerFeel: (left: Int, right: Int) = (0, 0)

    func applyPresetTriggerFeel(left: Int, right: Int) {
        presetTriggerFeel = (max(0, min(3, left)), max(0, min(3, right)))
        InProcessLightWriter.shared.setTriggerResistance(left: presetTriggerFeel.left, right: presetTriggerFeel.right)
    }

    /// Lets the triggers go when the preset stops; nothing is sent when no
    /// preset set a feel, so a pad's own state is left alone.
    func revertTriggerFeel() {
        guard presetTriggerFeel != (0, 0) else { return }
        presetTriggerFeel = (0, 0)
        InProcessLightWriter.shared.setTriggerResistance(left: 0, right: 0)
    }

    // MARK: - Access controller profiles

    func accessProfileState(forSlot slot: Int) -> AccessControllerPortService.ProfileState {
        guard isAccessSlot(slot) else { return AccessControllerPortService.ProfileState() }
        return AccessControllerPortService.shared.profileState(for: accessIdentity(forSlot: slot),
                                                               accessSlotCount: accessSlotCount(forSlot: slot))
    }

    func setAccessProfile(_ number: Int, slot: Int,
                          completion: @escaping @MainActor @Sendable (Result<Void, AccessControllerPortService.ProfileError>) -> Void) {
        guard isAccessSlot(slot) else { completion(.failure(.notConnected)); return }
        AccessControllerPortService.shared.setActiveProfile(number, for: accessIdentity(forSlot: slot),
                                                            accessSlotCount: accessSlotCount(forSlot: slot)) { result in
            DispatchQueue.main.async { MainActor.assumeIsolated { completion(result) } }
        }
    }

    func writeAccessProfile(_ profile: AccessControllerPortService.Profile, slot: Int,
                            completion: @escaping @MainActor @Sendable (Result<Void, AccessControllerPortService.ProfileError>) -> Void) {
        guard isAccessSlot(slot) else { completion(.failure(.notConnected)); return }
        AccessControllerPortService.shared.writeProfile(profile, for: accessIdentity(forSlot: slot),
                                                        accessSlotCount: accessSlotCount(forSlot: slot)) { result in
            DispatchQueue.main.async { MainActor.assumeIsolated { completion(result) } }
        }
    }

    func refreshAccessProfiles(forSlot slot: Int) {
        guard isAccessSlot(slot) else { return }
        AccessControllerPortService.shared.refreshProfiles(for: accessIdentity(forSlot: slot),
                                                           accessSlotCount: accessSlotCount(forSlot: slot))
    }

    /// A Controller Profile output: every Access controller here switches.
    func switchAccessProfiles(_ action: ControllerProfileAction) {
        for slot in connectedControllers.indices where isAccessSlot(slot) {
            let state = accessProfileState(forSlot: slot)
            if state.switchingDisabled {
                ActivityLog.shared.info("Controllers", "Profile switching is turned off on the Access controller in slot \(slot) (a PS5 setting), so the Controller Profile output did nothing", slot: slot)
                continue
            }
            let target = action.target(from: state.active)
            guard target != state.active || action == .first || action == .second || action == .third else { continue }
            setAccessProfile(target, slot: slot) { _ in }
        }
    }

    func applyPresetLight(red: Float, green: Float, blue: Float, brightness: UInt8?) {
        presetLightOverride = (red, green, blue, brightness)
        if presetRainbow != nil {
            // The preset's own rainbow gives way to its color; those cycles
            // were the preset's, not the user's, so they are not remembered.
            // The colors from before the rainbow come back, so the stop does
            // not keep a rainbow frame as each pad's color.
            presetRainbow = nil
            for (slot, color) in colorBeforePresetRainbow { lightColors[slot] = color }
            colorBeforePresetRainbow.removeAll()
        } else {
            // Remember which slots were cycling, so the rainbow comes back when
            // the preset stops instead of being switched off for good.
            cyclingBeforePresetLight.formUnion(rgbCycleActive.filter(\.value).map(\.key))
        }
        stopAllRGBCycles()
        for slot in controllerDetails.keys where controllerDetails[slot]?.hasLight == true {
            applyTemporaryLight(at: slot, red: red, green: green, blue: blue, brightness: brightness)
        }
    }

    /// The running preset's rainbow: its speed (the controller menu's
    /// slider scale) and its brightness (nil inherits). While set, the
    /// shared cycle runs at this speed and a controller that connects joins
    /// it. Cleared by `revertTemporaryLights` and by a preset color.
    private(set) var presetRainbow: (speed: Double, brightness: UInt8?)?

    /// Run the rainbow on every light-capable slot for a preset, until the
    /// preset stops (`revertTemporaryLights`). Calling it again while it
    /// runs only changes the speed or brightness.
    func applyPresetRainbow(speed: Double, brightness: UInt8?) {
        if presetRainbow == nil && presetLightOverride == nil {
            // The user's own cycles come back when the preset stops.
            cyclingBeforePresetLight.formUnion(rgbCycleActive.filter(\.value).map(\.key))
        }
        presetLightOverride = nil
        let clamped = speed.isFinite ? min(max(speed, 0.25), 6.0) : 1.0
        presetRainbow = (clamped, brightness)
        for slot in controllerDetails.keys
        where controllerDetails[slot]?.hasLight == true && slot < connectedControllers.count {
            // The rainbow writes each frame into the slot's stored color;
            // kept here so the stop puts the slot's own color back, not the
            // last rainbow frame.
            if colorBeforePresetRainbow[slot] == nil { colorBeforePresetRainbow[slot] = .some(lightColors[slot]) }
            temporaryLightSlots.insert(slot)
            if rgbCycleActive[slot] != true && !outputLayerOwnsLight(slot) { startRGBCycle(at: slot) }
        }
    }

    /// A slot whose rainbow a light row switched off or paused under a held,
    /// kept or game color: the preset's rainbow does not start over it.
    private func outputLayerOwnsLight(_ slot: Int) -> Bool {
        outputLight.stoppedRainbow.contains(slot) || outputLight.pausedRainbow.contains(slot)
    }

    /// Each slot's stored color before a preset's rainbow started.
    private var colorBeforePresetRainbow: [Int: (r: Float, g: Float, b: Float)?] = [:]

    /// Slots currently showing a preset's temporary color, so a stop can
    /// put back exactly those and leave a general rainbow cycle alone.
    private var temporaryLightSlots: Set<Int> = []
    /// Slots whose rainbow a preset's color paused.
    private var cyclingBeforePresetLight: Set<Int> = []

    /// The colors and rainbows a running preset will put back are kept by
    /// slot; when pads shift slots they follow their pad, and a pad that
    /// left takes its entries with it, so the remaining pad does not end
    /// up in the departed one's color.
    fileprivate func remapLightRestoreState(from oldSlots: [ObjectIdentifier]) {
        var newSlot: [ObjectIdentifier: Int] = [:]
        for (i, c) in connectedControllers.enumerated() { newSlot[ObjectIdentifier(c)] = i }
        // Slots past the old controller count belong to other readers and
        // stay as they are.
        func moved(_ slot: Int) -> Int? {
            guard slot < oldSlots.count else { return slot }
            return newSlot[oldSlots[slot]]
        }
        func remap<V>(_ d: [Int: V]) -> [Int: V] {
            var out: [Int: V] = [:]
            for (k, v) in d { if let n = moved(k) { out[n] = v } }
            return out
        }
        func remap(_ set: Set<Int>) -> Set<Int> { Set(set.compactMap(moved)) }
        colorBeforePresetRainbow = remap(colorBeforePresetRainbow)
        temporaryLightSlots = remap(temporaryLightSlots)
        cyclingBeforePresetLight = remap(cyclingBeforePresetLight)
        outputLight.standing = remap(outputLight.standing)
        outputLight.held = remap(outputLight.held)
        outputLight.pausedRainbow = remap(outputLight.pausedRainbow)
        outputLight.startedRainbow = remap(outputLight.startedRainbow)
        outputLight.stoppedRainbow = remap(outputLight.stoppedRainbow)
        outputLight.colorBeforeRainbow = remap(outputLight.colorBeforeRainbow)
    }

    /// Put every slot that was showing a temporary color back on its
    /// stored general color. Returns whether anything was reverted.
    @discardableResult
    func revertTemporaryLights() -> Bool {
        presetLightOverride = nil
        // The preset's rainbow stops; the user's own cycles restart below.
        if presetRainbow != nil {
            presetRainbow = nil
            stopAllRGBCycles()
            for (slot, color) in colorBeforePresetRainbow { lightColors[slot] = color }
        }
        colorBeforePresetRainbow.removeAll()
        let slots = temporaryLightSlots
        temporaryLightSlots.removeAll()
        lastLoggedTemporaryLight.removeAll()
        for slot in slots where slot < connectedControllers.count {
            setControllerLight(at: slot)
        }
        for slot in cyclingBeforePresetLight where slot < connectedControllers.count {
            startRGBCycle(at: slot)
        }
        cyclingBeforePresetLight.removeAll()
        return !slots.isEmpty
    }

    /// Apply a light color WITHOUT storing it as the slot's default. Used by
    /// the mapping engine to flash a preset's chosen color while the preset
    /// is active; calling `setControllerLight(at:)` on stop restores the
    /// stored (user-default) color. Pass `brightness` to override the
    /// stored brightness for the duration; nil inherits.
    /// The last preset color logged for each slot, so retries of the same
    /// write are not logged again.
    private var lastLoggedTemporaryLight: [Int: (Float, Float, Float, UInt8?)] = [:]

    func applyTemporaryLight(at index: Int, red: Float, green: Float, blue: Float, brightness: UInt8? = nil) {
        guard index < connectedControllers.count, !leaveLightBar else { return }
        #if DEBUG
        debugTempLightLog.append(String(format: "slot %d R%.0f G%.0f B%.0f", index, red * 255, green * 255, blue * 255))
        if debugTempLightLog.count > 40 { debugTempLightLog.removeFirst(debugTempLightLog.count - 40) }
        #endif
        temporaryLightSlots.insert(index)
        // Logged once per pad per color: the +0.5 s and +1.5 s writes after
        // a connection repeat the first and said nothing new.
        let logged: (Float, Float, Float, UInt8?) = (red, green, blue, brightness)
        if lastLoggedTemporaryLight[index].map({ $0 != logged }) ?? true {
            lastLoggedTemporaryLight[index] = logged
            ActivityLog.shared.info("Light bar", String(format: "Preset color on slot %d: R%.0f G%.0f B%.0f", index, red * 255, green * 255, blue * 255), slot: index)
        }
        let bri = brightness ?? lightBrightness[index] ?? 2
        let scale = lightScale(brightness: bri, slot: index)
        let r = UInt8(min(max(red * scale * 255, 0), 255))
        let g = UInt8(min(max(green * scale * 255, 0), 255))
        let b = UInt8(min(max(blue * scale * 255, 0), 255))
        lastAppliedColor[index] = (r, g, b)
        lastShownColor[index] = scale == 0 ? (0, 0, 0) : (UInt8(min(max(red * 255, 0), 255)), UInt8(min(max(green * 255, 0), 255)), UInt8(min(max(blue * 255, 0), 255)))
        applyAppleLight(at: index, red: r, green: g, blue: b)
        // HOLD the color, don't fire one shot. macOS's controller daemon owns
        // the DualSense light bar and repaints it on its own loop, so a single
        // write is overwritten within milliseconds and the user sees nothing
        // change when a preset with a light-bar override activates. The general
        // light path (applyLight) already holds for exactly this reason; the
        // per-preset override was the one path still doing a bare write.
        // stopHold happens on revert via setControllerLight, and when the last
        // controller disconnects.
        if writesThroughWriter(slot: index) {
            InProcessLightWriter.shared.startHold(red: r, green: g, blue: b,
                                                  target: lightTarget(forSlot: index))
        }
    }

    /// Set the light through GameController's own light API as well as the
    /// raw report. This is the part that matters while a buzz is playing:
    /// macOS takes the controller's report stream to drive the haptics and
    /// repaints the light bar itself, and no raw re-assert is fast enough to
    /// win that. Told through its own API, it repaints our color instead of
    /// its own. The raw write stays as the fallback for pads it does not
    /// cover, and paints the same color, so the two cannot disagree.
    private func applyAppleLight(at index: Int, red: UInt8, green: UInt8, blue: UInt8) {
        guard !leaveLightBar else { return }
        // One writer per pad. When this app's own report writer owns a Sony
        // pad, the light is already in that report, and asking the system's
        // GCDeviceLight for the same color hands the pad's output stream to
        // the system, whose writes carry zeroed motor fields and stomp a
        // rumble in progress. Measured on a DualSense Edge: the same motor
        // bytes felt strong with no preset running and weak with one, and
        // this call was the difference.
        // A Sony pad the writer does not have open (refused, or not yet
        // found) is lit through its own system light: the writer's report
        // never reaches it.
        if InProcessLightWriter.shared.ownsAnyDualSense, !writerMissesPad(slot: index) { return }
        guard index < connectedControllers.count,
              let light = connectedControllers[index].light else { return }
        #if DEBUG
        if TestCapture.blocksDevices { TestCapture.note("light \(index)"); return }
        #endif
        light.color = GCColor(red: Float(red) / 255, green: Float(green) / 255, blue: Float(blue) / 255)
    }

    /// Re-assert the color a slot is meant to be showing. Called after a
    /// haptic, which is when the system is most likely to have repainted.
    func reassertLight(at index: Int) {
        guard !leaveLightBar, let c = lastAppliedColor[index] else { return }
        applyAppleLight(at: index, red: c.0, green: c.1, blue: c.2)
        if writesThroughWriter(slot: index) {
            InProcessLightWriter.shared.startHold(red: c.0, green: c.1, blue: c.2,
                                                  target: lightTarget(forSlot: index))
        }
    }

    /// Apply the light color in-process via the shared LED writer, scaling by
    /// brightness. (Previously spawned the LightHelper subprocess, which crashed
    /// with SIGTRAP at launch because the helper was signed with its own device
    /// entitlements instead of app-sandbox + inherit, so the LED never updated.)
    private func applyLight(at index: Int, red: Float, green: Float, blue: Float) {
        guard index < connectedControllers.count, !leaveLightBar else { return }
        let brightness = lightBrightness[index] ?? 2
        let scale = lightScale(brightness: brightness, slot: index)
        let r = UInt8(min(max(red * scale * 255, 0), 255))
        let g = UInt8(min(max(green * scale * 255, 0), 255))
        let b = UInt8(min(max(blue * scale * 255, 0), 255))
        connectedControllers[index].playerIndex = .indexUnset
        lastAppliedColor[index] = (r, g, b)
        lastShownColor[index] = scale == 0 ? (0, 0, 0) : (UInt8(min(max(red * 255, 0), 255)), UInt8(min(max(green * 255, 0), 255)), UInt8(min(max(blue * 255, 0), 255)))
        applyAppleLight(at: index, red: r, green: g, blue: b)
        // Hand the color to the high-rate hold writer, which hammers it onto the
        // LED from its own background queue. macOS 26's gamecontrollerd repaints
        // the LED on focus changes and on a loop while we're foreground, so a
        // single write loses (the color only appeared after clicking away, when
        // the daemon let go). Hammering overwrites the daemon within a few ms.
        // Aimed at this slot's own pad, so two Sony pads keep two colors.
        if writesThroughWriter(slot: index) {
            InProcessLightWriter.shared.startHold(red: r, green: g, blue: b,
                                                  target: lightTarget(forSlot: index))
        }
    }

    // MARK: - Motion re-zero

    /// Snapshot the controller's current motion reading as its resting
    /// zero, the same as the editor's Quick Zero, with a short pulse so the
    /// user knows it took. Returns false when the controller has no gyro.
    /// Whether the last re-zero stored a new zero. A pad that was moving
    /// is only re-anchored, and the calibration sheet says so.
    private(set) var lastRezeroStoredZero = false

    @discardableResult
    func rezeroMotion(slot: Int) -> Bool {
        lastRezeroStoredZero = false
        // The 2026 Steam Controller's gyro is read directly and keeps its
        // own zero; it said it had no gyroscope and did nothing.
        if let steam = steamControllerSlot, slot == steam, SteamControllerService.shared.hasMotion {
            lastRezeroStoredZero = SteamControllerService.shared.imu.rezeroGyro()
            ActivityLog.shared.info("Motion", lastRezeroStoredZero
                ? "Re-zeroed the Steam Controller in slot \(slot)"
                : "Re-zero: the Steam Controller was moving, keeping its learned zero and re-anchoring the pointer", slot: slot)
            NotificationCenter.default.post(name: Self.motionRezeroedNotification, object: nil,
                                            userInfo: ["slot": slot])
            return true
        }
        // Switch 2 pads read their gyro directly too (readControllerState's
        // test): Re-zero Motion did nothing on them.
        if slot >= connectedControllers.count, let pad = rawHIDGamepadSlots[slot],
           pad.profile?.layout == .steamController2026 || RawHIDGamepadService.isSwitch2Layout(pad.profile?.layout) {
            lastRezeroStoredZero = pad.rezeroGyro()
            ActivityLog.shared.info("Motion", lastRezeroStoredZero
                ? "Re-zeroed \(pad.displayName) in slot \(slot)"
                : "Re-zero: \(pad.displayName) was moving, keeping its learned zero and re-anchoring the pointer", slot: slot)
            NotificationCenter.default.post(name: Self.motionRezeroedNotification, object: nil,
                                            userInfo: ["slot": slot])
            return true
        }
        guard slot < connectedControllers.count else { return false }
        let controller = connectedControllers[slot]
        guard let motion = controller.motion, motion.hasRotationRate else {
            ActivityLog.shared.warning("Motion", "Re-zero asked for slot \(slot) but it reports no gyroscope", slot: slot)
            return false
        }
        ActivityLog.shared.info("Motion", "Re-zeroed \(controller.vendorName ?? "controller") in slot \(slot)", slot: slot)
        let hasAccel = motion.hasGravityAndUserAcceleration
        // The gyro zero is only taken from a controller that is physically
        // still; a press mid-movement would store the movement as "rest"
        // and the pointer would creep until the next zero. When it is not
        // still, the pointer is still re-anchored (below, by the caller) and
        // drift learning takes the zero the next time it settles.
        let still = isPhysicallyStill(controller, motion: motion)
        if still, let g = meanRawGyroRate(for: controller) {
            MotionCalibrationService.shared.quickZero(
                forKey: MotionCalibrationService.identityKey(for: controller),
                gyroX: g.x, gyroY: g.y, gyroZ: g.z,
                accelX: hasAccel ? Float(motion.userAcceleration.x) : 0,
                accelY: hasAccel ? Float(motion.userAcceleration.y) : 0,
                accelZ: hasAccel ? Float(motion.userAcceleration.z) : 0)
            lastRezeroStoredZero = true
        } else {
            ActivityLog.shared.info("Motion", "Re-zero: controller was moving, keeping the stored zero and re-anchoring the pointer", slot: slot)
        }
        FeedbackService.shared.vibrate(controller: controller, intensity: 0.35)
        // A still controller's tilt is snapped onto the accelerometer, which
        // then reads gravity and nothing else. A controller in the hand keeps
        // its fused tilt: one accelerometer sample taken as the button is
        // pressed carries the jolt of the press, and snapping to it put the
        // tilt off by a degree or more, which the filter then eased back out
        // over the next half second, gliding the just centered pointer away
        // (further with every re-zero). The fused tilt is already within a
        // fraction of a degree of the truth whenever the hand is steady.
        let id = ObjectIdentifier(controller)
        let acc = motion.acceleration
        let measured = SIMD3(Float(acc.x), Float(acc.y), Float(acc.z))
        let mag = (measured * measured).sum().squareRoot()
        if still, mag.isFinite, mag > 0.5 {
            let g = measured / mag
            tiltGravity[id] = g
            for channel in [MotionChannel.gyroX, .gyroY] {
                let key = FusionKey(controller: id, channel: channel)
                if var f = axisFusion[key] {
                    f.estimate = f.sign * Self.accelAngle(channel, ax: g.x, ay: g.y, az: g.z)
                    axisFusion[key] = f
                }
            }
        }
        // Yaw has no reference to snap to: where the pad points now is zero.
        axisFusion[FusionKey(controller: id, channel: .gyroZ)] = nil
        NotificationCenter.default.post(name: Self.motionRezeroedNotification, object: nil,
                                        userInfo: ["slot": slot])
        return true
    }

    // MARK: - Input Scanning

    /// Slot of the controller behind the latest scanned input, when the
    /// scan path knows it (GameController pads and their motion). nil for
    /// MIDI, touchpad gestures, and inputs caught by the raw state poll.
    private(set) var lastScanSlot: Int?

    /// The device behind the scan is the one that answered first: Scan keeps
    /// listening for a moment while the overlay confirms, and a later input
    /// on another device changed it (its rest values, its fingerprint and the
    /// chord check were then read from the wrong device).
    private var scanSlotTaken = false
    private func noteScanSlot(_ slot: Int?) {
        guard !scanSlotTaken else { return }
        scanSlotTaken = true
        lastScanSlot = slot
    }

    private func emitScan(_ event: InputEvent, slot: Int?) {
        // A device switched off in the Live Visualizer does not answer Scan.
        if let slot, isIgnored(slot: slot) { return }
        noteScanSlot(slot)
        scanCallback?(event)
    }

    // MARK: - Devices switched off

    /// Devices whose input is switched off from the Live Visualizer's
    /// device switch, by identity (slots are handed out again on every
    /// reconnect): a GameController pad by its name and category, a pad
    /// read directly by vendor and product, the Steam Controller as one.
    /// Off, the device reads as idle everywhere: presets, the editor's row
    /// lights, the Live Visualizer and Scan. For a controller counted
    /// twice, or one to leave out for a while without unplugging it.
    nonisolated static let ignoredDevicesKey = "InputConfig.ignoredInputDevices"
    @Published private(set) var ignoredDevices: Set<String> =
        Set(UserDefaults.standard.stringArray(forKey: GameControllerService.ignoredDevicesKey) ?? []) {
        didSet { ignoredCache.removeAll() }
    }

    /// Each slot's answer to `isIgnored`, by the object in the slot. With a
    /// unit entry for a connected model, every call hashed the serial or
    /// asked IOKit, on every poll, display read and touch sample. Cleared
    /// when slots are handed out again or the list changes.
    private var ignoredCache: [Int: (token: String, ignored: Bool)] = [:]

    /// The identity a slot's device is remembered by, or nil for no device.
    func deviceIdentity(at slot: Int) -> String? {
        guard slot >= 0 else { return nil }
        if let steam = steamControllerSlot, slot == steam { return "steam-controller" }
        if slot < connectedControllers.count {
            let c = connectedControllers[slot]
            return "gc:\(c.vendorName ?? "")|\(c.productCategory)"
        }
        if let pad = rawHIDGamepadSlots[slot] {
            return String(format: "hid:%04X:%04X", pad.vendorID, pad.productID)
        }
        // GCRacingWheel gives no USB IDs; the name tells the models apart.
        if let wheel = racingWheelSlots[slot] { return "wheel:\(wheel.vendorName ?? "")" }
        return nil
    }

    /// The key the caps on an Access controller are kept under: this unit.
    func accessCapsUnit(forSlot slot: Int) -> String? { unitIdentity(at: slot) }

    /// The identity of this one unit: two pads of the same model (both
    /// ports of a GameCube adapter, two DualSense pads) share
    /// `deviceIdentity`, so switching one off switched off both. Adds the
    /// unit's fingerprint (adapter port, hashed serial) when there is one.
    private func unitIdentity(at slot: Int) -> String? {
        guard let coarse = deviceIdentity(at: slot) else { return nil }
        guard coarse != "steam-controller", let print = deviceFingerprint(forSlot: slot) else { return coarse }
        return coarse + "|" + print
    }

    func isIgnored(slot: Int) -> Bool {
        let raw = RawHIDGamepadService.shared
        guard !ignoredDevices.isEmpty || !raw.insteadOfGameController.isEmpty else { return false }
        var token = occupantToken(forSlot: slot) ?? ""
        // A pad read directly instead of through GameController: its choice
        // changes the answer without a slot changing hands.
        if !raw.insteadOfGameController.isEmpty { token += "#\(raw.insteadOfGameControllerRevision)" }
        if let cached = ignoredCache[slot], cached.token == token { return cached.ignored }
        let ignored = computeIsIgnored(slot: slot)
        ignoredCache[slot] = (token, ignored)
        return ignored
    }

    private func computeIsIgnored(slot: Int) -> Bool {
        // GameController's copy of a pad the person chose to read directly
        // instead (Devices, Read Directly Instead): off, or every press
        // arrived twice.
        if slot < connectedControllers.count, steamControllerSlot != slot,
           RawHIDGamepadService.shared.readsDirectlyInstead(of: connectedControllers[slot]) { return true }
        guard let id = deviceIdentity(at: slot) else { return false }
        // Entries saved before 1.7 name the model only, and still count.
        if ignoredDevices.contains(id) { return true }
        guard ignoredDevices.contains(where: { $0.hasPrefix(id + "|") }), let unit = unitIdentity(at: slot) else { return false }
        return ignoredDevices.contains(unit)
    }

    func setIgnored(_ ignored: Bool, slot: Int) {
        if !ignored, slot < connectedControllers.count,
           RawHIDGamepadService.shared.readsDirectlyInstead(of: connectedControllers[slot]) {
            ActivityLog.shared.info("Devices", "\(controllerName(at: slot)) is read directly instead of through macOS GameController, so this copy stays off. Untick it in the Devices menu to read it through macOS again", slot: slot)
        }
        guard let id = deviceIdentity(at: slot), let unit = unitIdentity(at: slot) else { return }
        if ignored { ignoredDevices.insert(unit) } else { ignoredDevices.remove(unit); ignoredDevices.remove(id) }
        // A zone or trackpad click held at that moment is let go, the
        // Steam Controller's own surfaces included.
        if ignored {
            if touchpadSourceSlot == slot || controllerDetails[slot]?.hasTouchpad == true {
                TouchpadService.shared.touchSourceDisconnected()
            }
            if isSteamSlot(slot) { steamTrackpadsLeft() }
            // Its click is not read from here on: a press held at that
            // moment stayed in the merge, and no tap on another pad fired
            // until a controller came or went.
            if touchpadClickBySlot[slot] != nil {
                let rest = Self.clicksWithout(slot, in: touchpadClickBySlot)
                touchpadClickBySlot = rest.clicks
                if touchpadSourceSlot == nil { TouchpadService.shared.setTouchpadButtonPressed(rest.pressed) }
            }
        }
        UserDefaults.standard.set(Array(ignoredDevices).sorted(), forKey: Self.ignoredDevicesKey)
        ActivityLog.shared.info("Devices", "\(controllerName(at: slot)): input \(ignored ? "switched off" : "switched back on") in the Live Visualizer", slot: slot)
    }

    /// Reset Settings and Restore from Backup change the stored list; the
    /// set in memory follows, or the next switch wrote the old list back.
    /// The Settings switch "Leave PlayStation light bars to macOS and other
    /// apps". On, the app never writes a light bar (slot colors, preset
    /// colors, Light Bar Color outputs, the rainbow), through neither the
    /// raw report nor the system's light API, so Steam or System Settings
    /// can own it; rumble is untouched. One gate, read by every light
    /// write, so turning it on cannot reach into anything else.
    nonisolated static let leaveLightBarKey = "InputConfig.leaveLightBar"
    private(set) var leaveLightBar = UserDefaults.standard.bool(forKey: GameControllerService.leaveLightBarKey)

    /// Re-read the switch (Settings, a backup restore). Turning it on lets
    /// go of every held color at once; turning it off puts each slot's
    /// color back.
    func reloadLightBarControlFromDefaults() {
        // A running preset's own choice (Utilities, Light bar) stands in
        // for Settings while it runs.
        let engine = MappingEngine.current
        let fromPreset = engine?.isRunning == true ? engine?.activePreset?.automation.leaveLightBar : nil
        let leave = fromPreset ?? UserDefaults.standard.bool(forKey: Self.leaveLightBarKey)
        guard leave != leaveLightBar else { return }
        leaveLightBar = leave
        InProcessLightWriter.shared.setLightControl(!leave)
        if leave {
            // The rainbow writes nothing while this is on: its 40 a second
            // timer stops, and the cycling slots stay marked for the swatch.
            rgbTimer?.invalidate(); rgbTimer = nil
            InProcessLightWriter.shared.stopHold()
            // Their index was cleared while this was off, and nothing else
            // gives one out: without it a pad keeps our last color.
            let indices: [GCControllerPlayerIndex] = [.index1, .index2, .index3, .index4]
            for (slot, pad) in connectedControllers.enumerated() { pad.playerIndex = indices[min(slot, 3)] }
            ActivityLog.shared.info("Light bar", fromPreset != nil ? "Left to macOS and other apps (this preset)" : "Left to macOS and other apps (Settings)")
        } else {
            ActivityLog.shared.info("Light bar", fromPreset != nil ? "Set by InputConfig (this preset)" : "Set by InputConfig again (Settings)")
            for slot in connectedControllers.indices where controllerDetails[slot]?.hasLight == true {
                setControllerLight(at: slot)
            }
            // The slots that were cycling when the switch went on cycle again.
            startRainbowTimerIfWanted()
        }
        // The game's own lights through a Virtual Controller follow the switch.
        engine?.leaveLightBarChanged()
    }

    func reloadIgnoredDevicesFromDefaults() {
        let stored = Set(UserDefaults.standard.stringArray(forKey: Self.ignoredDevicesKey) ?? [])
        if stored != ignoredDevices { ignoredDevices = stored }
        // The pads read directly instead of through GameController follow
        // the stored list too.
        RawHIDGamepadService.shared.reloadInsteadOfGameControllerFromDefaults()
        ignoredCache.removeAll()
    }

    /// Every pad's axes as Scan began, so the editor can tell a pedal or
    /// throttle that was resting at one end from a centered stick.
    /// Keyed by the object in the slot, not the slot: slots move when a
    /// pad leaves mid-Scan, and the rest read was another pad's.
    private var scanRestStates: [String: ControllerState] = [:]

    /// The key a slot's rest state is kept by.
    private func scanRestKey(forSlot slot: Int) -> String {
        occupantToken(forSlot: slot) ?? "slot:\(slot)"
    }

    /// Where an axis rested when Scan began, on the slot that answered.
    func scanRestValue(slot: Int, axis: Int) -> Float? {
        scanRestStates[scanRestKey(forSlot: slot)]?.axes[axis]
    }

    func startScanning(completion: @escaping (InputEvent) -> Void) {
        // Before the rest states below are read.
        setControllersRead(true, reason: "scan")
        var rest: [Int: ControllerState] = [:]
        var restSlots = Array(connectedControllers.indices) + Array(rawHIDGamepadSlots.keys) + Array(racingWheelSlots.keys)
        if let steam = steamControllerSlot { restSlots.append(steam) }
        #if DEBUG
        if marketingFakeActive { restSlots += Array(0..<marketingFakeCount) }
        #endif
        var restByOccupant: [String: ControllerState] = [:]
        for slot in Set(restSlots) {
            if let state = peekControllerState(at: slot) {
                rest[slot] = state
                restByOccupant[scanRestKey(forSlot: slot)] = state
            }
        }
        scanRestStates = restByOccupant
        // Scan compares each tick with the last; the first tick compares
        // with what every pad held now, so a control already down when Scan
        // starts is not a press, even when nothing was reading before.
        lastScanStates = rest
        var tokens: [Int: String] = [:]
        for slot in rest.keys { tokens[slot] = occupantToken(forSlot: slot) ?? "" }
        lastScanTokens = tokens
        isScanning = true
        scanCallback = completion
        lastScanSlot = nil
        scanSlotTaken = false
        updateLiveInputPolling()

        // Set up value changed handlers on all connected controllers
        for (controllerIndex, controller) in connectedControllers.enumerated() {
            setupScanHandlers(for: controller, index: controllerIndex)
        }

        // Watch for motion deflection too - tilting the controller past
        // a threshold during scan fires InputEvent.motion so the user
        // can assign gyro tilts to outputs from the same Scan flow.
        motionScanTimer?.invalidate()
        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkMotionForScan() }
        }
        motionScanTimer = timer
        RunLoop.main.add(timer, forMode: .common)

        // MIDI devices join the same Scan flow: press a key, twist a
        // knob, or move the bend wheel and it is captured like any
        // button. Opens the input port on demand so users who never
        // touch MIDI never pay for a CoreMIDI client.
        MIDIInputService.shared.startScanning { [weak self] event in
            Task { @MainActor in self?.emitScan(event, slot: nil) }
        }
        // Touchpad taps join Scan too, so a one-finger or two-finger tap on
        // the pad is captured as its own input, distinct from the press.
        TouchpadService.shared.scanGestureCallback = { [weak self] kind in
            Task { @MainActor in self?.emitScan(InputEvent.touchpadGesture(kind), slot: nil) }
        }
    }

    func stopScanning() {
        isScanning = false
        updateLiveInputPolling()
        setControllersRead(false, reason: "scan")
        scanCallback = nil
        MIDIInputService.shared.stopScanning()
        TouchpadService.shared.scanGestureCallback = nil
        motionScanTimer?.invalidate()
        motionScanTimer = nil
        motionScanFiredThisGesture = false
        // Remove the scan handlers, then immediately re-assert the live-input
        // handler so the poll keeps reading values after the editor closes.
        for controller in connectedControllers {
            removeScanHandlers(for: controller)
            installLiveInputHandler(for: controller)
            // Scan teardown wipes every element handler; the touchpad feed
            // lives on the pad's direction pads, so put it back explicitly.
            if let slot = connectedControllers.firstIndex(where: { $0 === controller }),
               ControllerTypeDetector.detect(controller) != .accessController {
                installTouchpadHandlers(for: controller, slot: slot)
            }
            // Scanning replaces the per-button handlers, which takes the
            // press logger with it; without this the live press log in
            // Settings, Devices stops recording after the first scan and
            // never comes back.
            pressLoggerWired.remove(ObjectIdentifier(controller))
            if let slot = connectedControllers.firstIndex(where: { $0 === controller }) {
                installPhysicalPressLogger(for: controller, slot: slot)
            }
        }
    }

    /// Timer that polls every connected controller's gyro rate during
    /// scan. Single-shot per gesture (latched in
    /// `motionScanFiredThisGesture`) so a sustained tilt doesn't spam
    /// the scan callback.
    private var motionScanTimer: Timer?
    private var motionScanFiredThisGesture: Bool = false
    /// rad/s threshold. ~1.5 is roughly a brisk tilt; lower triggers on
    /// noise, higher requires the user to whip the controller.
    private let motionScanThreshold: Float = 1.5

    private func checkMotionForScan() {
        guard isScanning, let cb = scanCallback else { return }

        // Find max-magnitude axis across all connected motion controllers.
        // Whichever axis crosses threshold first wins the scan.
        var samples: [(slot: Int, gx: Float, gy: Float, gz: Float)] = []
        for (slot, controller) in connectedControllers.enumerated() where !isIgnored(slot: slot) {
            guard let motion = controller.motion, motion.hasRotationRate else { continue }
            let key = MotionCalibrationService.identityKey(for: controller)
            let (gx, gy, gz) = MotionCalibrationService.shared.correctedGyro(
                x: Float(motion.rotationRate.x),
                y: Float(motion.rotationRate.y),
                z: Float(motion.rotationRate.z),
                forKey: key)
            // Gyro Z as the engine reads it (the turn about gravity), so a
            // turn to the right scans as the direction that then fires on a
            // turn to the right; the pad's own Z rate is the reverse when
            // it lies flat.
            samples.append((slot, gx, gy, turnRate(controller, gx: gx, gy: gy, gz: gz, motion: motion)))
        }
        // The 2015 Steam Controller's gyro, through its helper, scans too.
        if let slot = steamControllerSlot, !isIgnored(slot: slot) {
            let m = SteamControllerService.shared.imu.freshMotion(SteamControllerService.shared.motion)
            if !m.isEmpty { samples.append((slot, m[.gyroX] ?? 0, m[.gyroY] ?? 0, m[.gyroZ] ?? 0)) }
        }
        // The 2026 Steam Controller's and the Switch 2 pads' gyros, read
        // directly, scan too.
        for (slot, pad) in rawHIDGamepadSlots
        where (pad.profile?.layout == .steamController2026 || RawHIDGamepadService.isSwitch2Layout(pad.profile?.layout))
            && !isIgnored(slot: slot) {
            let m = pad.imu.freshMotion(pad.state.motion)
            samples.append((slot, m[.gyroX] ?? 0, m[.gyroY] ?? 0, m[.gyroZ] ?? 0))
        }
        // Latch: only fire once per gesture. Reset when every pad's rates
        // drop back below 25% of threshold so the user can re-tilt for a
        // second scan. Per sample, a resting second pad cleared the latch
        // on every tick and the tilting pad fired again at 30 Hz.
        let peak = samples.map { max(abs($0.gx), abs($0.gy), abs($0.gz)) }.max() ?? 0
        if motionScanFiredThisGesture {
            if peak < motionScanThreshold * 0.25 { motionScanFiredThisGesture = false }
            return
        }
        guard peak >= motionScanThreshold else { return }
        // The strongest tilt wins the scan.
        for (slot, gx, gy, gz) in samples.sorted(by: { max(abs($0.gx), abs($0.gy), abs($0.gz)) > max(abs($1.gx), abs($1.gy), abs($1.gz)) }) {
            let mag = max(abs(gx), abs(gy), abs(gz))
            guard mag >= motionScanThreshold else { continue }

            let event: InputEvent
            if abs(gx) >= abs(gy) && abs(gx) >= abs(gz) {
                event = .motion(.gyroX, direction: gx > 0 ? .positive : .negative)
            } else if abs(gy) >= abs(gz) {
                event = .motion(.gyroY, direction: gy > 0 ? .positive : .negative)
            } else {
                event = .motion(.gyroZ, direction: gz > 0 ? .positive : .negative)
            }
            motionScanFiredThisGesture = true
            noteScanSlot(slot)
            cb(event)
            return
        }
    }

    /// Maps well-known physical profile button names to stable button indices.
    private static let knownButtonMap: [String: Int] = buildKnownButtonMap()

    /// Public mirror of `knownButtonMap` so views (e.g. Settings' controller
    /// diagnostic) can show which name maps to which button index.
    static let publicKnownButtonMap: [String: Int] = buildKnownButtonMap()

    private static func buildKnownButtonMap() -> [String: Int] {
        var m = [String: Int]()
        m["Button A"] = 0; m["Button B"] = 1; m["Button X"] = 2; m["Button Y"] = 3
        m["Left Shoulder"] = 4; m["Right Shoulder"] = 5
        m["Left Trigger"] = 6; m["Right Trigger"] = 7
        m["Button Options"] = 8; m["Button Menu"] = 9; m["Button Home"] = 10
        m["Left Thumbstick Button"] = 11; m["Right Thumbstick Button"] = 12
        m["Button Touchpad"] = 13; m["Touchpad Button"] = 13; m["Touchpad Primary Button"] = 13
        m["Button Share"] = 14; m["Button Capture"] = 14
        m["Create Button"] = 14; m["Share Button"] = 14
        m["Button Mute"] = 15; m["Microphone Button"] = 15; m["Mute Button"] = 15
        m["PS Button"] = 10; m["PlayStation Button"] = 10
        m["Left Paddle"] = 16; m["Right Paddle"] = 17
        m["Left Paddle Button"] = 16; m["Right Paddle Button"] = 17
        m["Button Paddle 1"] = 16; m["Button Paddle 2"] = 17
        m["Button Paddle 3"] = 18; m["Button Paddle 4"] = 19
        m["Paddle 1"] = 16; m["Paddle 2"] = 17; m["Paddle 3"] = 18; m["Paddle 4"] = 19
        // 8BitDo Pro 2 and Ultimate back buttons (P2 on the left, P1 on the
        // right). They were numbered as unknown extras from 20, the DualSense
        // Edge's Fn buttons, and named that way.
        m["Back Left Button 0"] = 16; m["Back Right Button 0"] = 17
        // 8BitDo Pro 3: L4 and R4 beside the bumpers, and its back paddles,
        // which GameController names M2 (left) and M1 (right). Numbered as
        // its SDL row reads them raw, so a preset works on both paths; as
        // unknown extras they took 20 to 23 by name.
        m["L4 Button"] = 16; m["R4 Button"] = 17
        m["M2 Button"] = 18; m["M1 Button"] = 19
        // DualSense Edge function buttons (the two small buttons just below
        // each analog stick).
        m["Left Function Button"] = 20; m["Right Function Button"] = 21
        m["FN1 Button"] = 20; m["FN2 Button"] = 21
        m["FN1"] = 20; m["FN2"] = 21
        return m
    }

    /// Button names that are composites (D-pad, sticks), not individual buttons
    /// A composite or finger element, not a bindable button. Stick clicks
    /// ("Left Thumbstick Button") are buttons even though their names
    /// contain "Left Thumbstick"; on profile-only devices they were skipped.
    private static func isIgnoredProfileName(_ name: String) -> Bool {
        if name.hasSuffix("Thumbstick Button") { return false }
        return ignoredProfileNames.contains(where: { name.contains($0) })
    }

    /// The number an extra element (past the standard gamepad buttons)
    /// reads as on a pad with a gamepad profile: its known number, else by
    /// its name (a touchpad 13, share or capture 14, mute 15), else the
    /// next free number from 20. The live mapping and the reachability
    /// tests both use it.
    static func extraButtonIndex(_ name: String, nextDynamic: inout Int) -> Int {
        if let known = knownButtonMap[name] { return known }
        let lower = name.lowercased()
        if lower.contains("touchpad") || lower.contains("pad button") { return 13 }
        if lower.contains("share") || lower.contains("create") || lower.contains("capture") { return 14 }
        if lower.contains("mute") || lower.contains("microphone") { return 15 }
        defer { nextDynamic += 1 }
        return nextDynamic
    }

    private static let ignoredProfileNames: [String] = [
        "Direction Pad", "Left Thumbstick", "Right Thumbstick",
        // The touchpad's finger positions arrive as direction pads whose
        // components are named "Touchpad 1 Up" and so on. They are finger
        // contact, read by TouchpadService, not buttons: mapping them to
        // index 13 made any touch look like the physical press and let a
        // later component zero a real press in the same poll.
        "Touchpad 1", "Touchpad 2"
    ]

    /// The four face buttons in InputConfig's order, by position: 0 the
    /// bottom one, 1 the right, 2 the left, 3 the top. GameController names
    /// a Nintendo pad's buttons by the letter printed on them, and a Switch
    /// pad prints A on the right and B on the bottom, so its letters are
    /// swapped into place (as SDL and Godot do). Before, pressing A on a
    /// Switch Pro Controller fired the rows named B, the bottom button.
    /// The index a named element fires on for a pad of `brand`: the face
    /// buttons by position as `faceButtonsByPosition` reads them, anything
    /// else by `knownButtonMap`. For the press log and the diagnostic, which
    /// tell people what to type into a row.
    static func firedIndex(forElement name: String, brand: ControllerBrand?) -> Int? {
        if brand == .switchPro || brand == .joyConPair {
            switch name {
            case "Button A": return 1
            case "Button B": return 0
            case "Button X": return 3
            case "Button Y": return 2
            default: break
            }
        }
        return knownButtonMap[name]
    }

    /// A pad's brand from the pad itself, remembered per controller: the
    /// slot's ControllerInfo can be the Quick Tour's stand-in while the real
    /// pad is still read in that slot.
    private var brandByController: [ObjectIdentifier: ControllerBrand] = [:]
    private func padBrand(_ controller: GCController) -> ControllerBrand {
        let id = ObjectIdentifier(controller)
        if let known = brandByController[id] { return known }
        let brand = ControllerTypeDetector.detect(controller)
        if brandByController.count > 32 { brandByController.removeAll() }
        brandByController[id] = brand
        return brand
    }

    static func faceButtonsByPosition(_ gamepad: GCExtendedGamepad, brand: ControllerBrand) -> [GCControllerButtonInput] {
        if brand == .switchPro || brand == .joyConPair {
            return [gamepad.buttonB, gamepad.buttonA, gamepad.buttonY, gamepad.buttonX]
        }
        return [gamepad.buttonA, gamepad.buttonB, gamepad.buttonX, gamepad.buttonY]
    }

    private func setupScanHandlers(for controller: GCController, index: Int) {
        // An Access controller read from its own report: Scan takes its
        // presses from the polled state like the sockets, never from
        // GameController's events, which name the wrong function
        // (Triangle fired as Circle and won the race against the socket).
        if accessMapped(forSlot: index) != nil { return }
        guard let gamepad = controller.extendedGamepad else {
            setupPhysicalProfileScanHandlers(for: controller, index: index)
            return
        }

        // --- Standard extendedGamepad buttons ---
        let face = Self.faceButtonsByPosition(gamepad, brand: padBrand(controller))
        let buttons: [(GCControllerButtonInput, Int)] = [
            (face[0], 0),
            (face[1], 1),
            (face[2], 2),
            (face[3], 3),
            (gamepad.leftShoulder, 4),
            (gamepad.rightShoulder, 5),
            (gamepad.leftTrigger, 6),
            (gamepad.rightTrigger, 7),
        ]

        var allMappedButtons: [(GCControllerButtonInput, Int)] = buttons

        if let options = gamepad.buttonOptions { allMappedButtons.append((options, 8)) }
        if let menu = gamepad.buttonMenu as GCControllerButtonInput? { allMappedButtons.append((menu, 9)) }
        if let home = gamepad.buttonHome { allMappedButtons.append((home, 10)) }
        if let l3 = gamepad.leftThumbstickButton { allMappedButtons.append((l3, 11)) }
        if let r3 = gamepad.rightThumbstickButton { allMappedButtons.append((r3, 12)) }

        // Diagnostic: log which typed buttons we successfully wired up.
        // If buttonHome is missing from this list, gamepad.buttonHome
        // returned nil on this controller and the PS press won't fire
        // our typed handler at all - we'd have to fall through to the
        // physical-profile scan handler instead.
        #if DEBUG
        NSLog("[GCS] setupScanHandlers wired %d typed buttons on slot %d (controller=%@, hasHome=%@, hasOptions=%@, hasMenu=%@)",
              allMappedButtons.count, index,
              controller.vendorName ?? "?",
              gamepad.buttonHome != nil ? "YES" : "no",
              gamepad.buttonOptions != nil ? "YES" : "no",
              gamepad.buttonMenu as GCControllerButtonInput? != nil ? "YES" : "no")
        #endif

        for (button, btnIndex) in allMappedButtons {
            button.pressedChangedHandler = { [weak self] _, _, pressed in
                if pressed {
                    Task { @MainActor in
                        // Loud diagnostic so we can see if the typed-handler
                        // path is actually firing for PS / Home / Mute /
                        // paddle presses. Visible via `log stream` in
                        // Terminal so the user can confirm presses reach us.
                        #if DEBUG
                        NSLog("[GCS] SCAN typed btn fired: slot=%d index=%d", index, btnIndex)
                        #endif
                        let event = InputEvent.button(btnIndex)
                        self?.emitScan(event, slot: index)
                    }
                }
            }
        }

        // --- Extra physical profile buttons (touchpad click, share, mute,
        //     paddles, DualSense Edge FN buttons, etc.) ---
        // Use the EXACT same mapping that `readControllerState` will use to
        // read state every frame. Previously the scan path and the read
        // path each built their own dynamic-index mapping; if they
        // disagreed for any unknown name (very common on DualSense Edge),
        // scanning would record one button index and the engine would
        // never see it pressed under that index again.
        let alreadyHandled = Set(allMappedButtons.map { ObjectIdentifier($0.0) })
        let cached = cachedExtraButtons[index] ?? []
        for (button, btnIndex) in cached where !alreadyHandled.contains(ObjectIdentifier(button)) {
            button.pressedChangedHandler = { [weak self] _, _, pressed in
                if pressed {
                    Task { @MainActor in
                        let event = InputEvent.button(btnIndex)
                        self?.emitScan(event, slot: index)
                    }
                }
            }
        }

        #if DEBUG
        let names = Array(controller.physicalInputProfile.buttons.keys).sorted()
        print("[GCS] Physical profile buttons for \(controller.vendorName ?? "?"): \(names)")
        print("[GCS] Cached extras (button -> index):")
        for (_, btnIndex) in cached {
            print("[GCS]   -> btn \(btnIndex)")
        }
        #endif

        // --- Extra analog inputs from an accessory ---
        // An extra trigger, pedal, or proportional stick plugged into an
        // adaptive controller reads like any other axis, so Scan captures
        // it the same way: push it past halfway and the row is bound.
        for (axis, axisIndex, _) in cachedExtraAxes[index] ?? [] {
            axis.valueChangedHandler = { [weak self] _, value in
                guard abs(value) > 0.5 else { return }
                Task { @MainActor in
                    self?.emitScan(InputEvent.axis(axisIndex,
                                                   direction: value > 0 ? .positive : .negative),
                                   slot: index)
                }
            }
        }

        // --- D-pad ---
        gamepad.dpad.valueChangedHandler = { [weak self] _, xValue, yValue in
            Task { @MainActor in
                var event: InputEvent?
                if yValue > 0.5 { event = InputEvent.hat(0, direction: .up) }
                else if yValue < -0.5 { event = InputEvent.hat(0, direction: .down) }
                else if xValue < -0.5 { event = InputEvent.hat(0, direction: .left) }
                else if xValue > 0.5 { event = InputEvent.hat(0, direction: .right) }

                if let event = event {
                    self?.emitScan(event, slot: index)
                }
            }
        }

        // --- Sticks ---
        gamepad.leftThumbstick.valueChangedHandler = { [weak self] _, xValue, yValue in
            Task { @MainActor in
                if abs(xValue) > 0.5 {
                    let event = InputEvent.axis(0, direction: xValue > 0 ? .positive : .negative)
                    self?.emitScan(event, slot: index)
                }
                if abs(yValue) > 0.5 {
                    let event = InputEvent.axis(1, direction: yValue > 0 ? .negative : .positive)
                    self?.emitScan(event, slot: index)
                }
            }
        }

        gamepad.rightThumbstick.valueChangedHandler = { [weak self] _, xValue, yValue in
            Task { @MainActor in
                if abs(xValue) > 0.5 {
                    let event = InputEvent.axis(2, direction: xValue > 0 ? .positive : .negative)
                    self?.emitScan(event, slot: index)
                }
                if abs(yValue) > 0.5 {
                    let event = InputEvent.axis(3, direction: yValue > 0 ? .negative : .positive)
                    self?.emitScan(event, slot: index)
                }
            }
        }

        // --- Trigger analog axes ---
        gamepad.leftTrigger.valueChangedHandler = { [weak self] _, value, _ in
            if value > 0.5 {
                Task { @MainActor in
                    let event = InputEvent.axis(4, direction: .positive)
                    self?.emitScan(event, slot: index)
                }
            }
        }

        gamepad.rightTrigger.valueChangedHandler = { [weak self] _, value, _ in
            if value > 0.5 {
                Task { @MainActor in
                    let event = InputEvent.axis(5, direction: .positive)
                    self?.emitScan(event, slot: index)
                }
            }
        }
    }

    private func setupPhysicalProfileScanHandlers(for controller: GCController, index: Int) {
        let profile = controller.physicalInputProfile

        for (name, button) in profile.buttons {
            if Self.isIgnoredProfileName(name) { continue }
            // Capture the button's ObjectIdentifier outside the Task -
            // it's a Sendable value (just a pointer wrapper) where the
            // class reference itself is not Sendable and can't cross
            // the @MainActor boundary under strict concurrency.
            let buttonID = ObjectIdentifier(button)
            button.pressedChangedHandler = { [weak self] _, _, pressed in
                if pressed {
                    Task { @MainActor in
                        guard let self = self else { return }
                        // Resolve the right index for this button.
                        //
                        // 1) Prefer the cached extras lookup - it was built
                        //    on connect via KVC, so it has the correct
                        //    index for DualSense Edge paddles ("Left Paddle"
                        //    → 16, "Right Paddle" → 17, "Mute"/microphone →
                        //    15, FN buttons → 20/21) and for special MFi
                        //    names like "Touchpad Button"/"Share Button"
                        //    that don't embed a digit in their name.
                        // 2) Fall back to the static knownButtonMap for
                        //    common synthetic names.
                        // 3) As a last resort use extractButtonIndex which
                        //    only works when the name happens to embed a
                        //    digit ("Button 5"). This used to be the only
                        //    path, which silently mapped every extra
                        //    button to slot 0 (= A button) during scan -
                        //    the user complained that paddle/FN/Home/mute
                        //    presses were "not detected" when in fact they
                        //    were detected but mapped to the wrong slot.
                        let btnIndex: Int
                        if let cached = self.cachedExtraButtons[index]?
                            .first(where: { ObjectIdentifier($0.0) == buttonID }) {
                            btnIndex = cached.1
                        } else if let known = Self.knownButtonMap[name] {
                            btnIndex = known
                        } else {
                            btnIndex = self.extractButtonIndex(from: name)
                        }
                        let event = InputEvent.button(btnIndex)
                        self.emitScan(event, slot: index)
                    }
                }
            }
        }

        let axisIndices = Self.profileAxisIndices(Array(profile.axes.keys))
        for (name, axis) in profile.axes {
            let sign = Self.profileAxisSign(name)
            axis.valueChangedHandler = { [weak self] _, raw in
                let value = raw * sign
                if abs(value) > 0.5 {
                    Task { @MainActor in
                        let axisIndex = axisIndices[name] ?? 0
                        let event = InputEvent.axis(axisIndex, direction: value > 0 ? .positive : .negative)
                        self?.emitScan(event, slot: index)
                    }
                }
            }
        }
    }

    private func removeScanHandlers(for controller: GCController) {
        // Clear all extendedGamepad handlers
        if let gamepad = controller.extendedGamepad {
            gamepad.buttonA.pressedChangedHandler = nil
            gamepad.buttonB.pressedChangedHandler = nil
            gamepad.buttonX.pressedChangedHandler = nil
            gamepad.buttonY.pressedChangedHandler = nil
            gamepad.leftShoulder.pressedChangedHandler = nil
            gamepad.rightShoulder.pressedChangedHandler = nil
            gamepad.leftTrigger.pressedChangedHandler = nil
            gamepad.leftTrigger.valueChangedHandler = nil
            gamepad.rightTrigger.pressedChangedHandler = nil
            gamepad.rightTrigger.valueChangedHandler = nil
            gamepad.dpad.valueChangedHandler = nil
            gamepad.leftThumbstick.valueChangedHandler = nil
            gamepad.rightThumbstick.valueChangedHandler = nil
            gamepad.buttonOptions?.pressedChangedHandler = nil
            (gamepad.buttonMenu as GCControllerButtonInput?)?.pressedChangedHandler = nil
            gamepad.buttonHome?.pressedChangedHandler = nil
            gamepad.leftThumbstickButton?.pressedChangedHandler = nil
            gamepad.rightThumbstickButton?.pressedChangedHandler = nil
        }

        // Clear ALL physical profile handlers (covers every button/axis including
        // touchpad, mute, share, paddles, adaptive controller buttons, etc.)
        for (_, button) in controller.physicalInputProfile.buttons {
            button.pressedChangedHandler = nil
            button.valueChangedHandler = nil
        }
        for (_, axis) in controller.physicalInputProfile.axes {
            axis.valueChangedHandler = nil
        }
    }

    /// Keep a controller's input stream active during normal (non-scan)
    /// operation. On macOS 26 the GameController framework only refreshes a
    /// profile's pollable `.value`s while a handler is attached to it. The app
    /// reads state by polling (`readControllerState`) every frame, so with no
    /// handler installed every poll returns zero, and the live visualizer, the
    /// mapping engine, and the connect-time light all see a dead controller.
    /// Installing a profile-level handler keeps the values live. It is
    /// deliberately a no-op: the 30 Hz poll does the actual reading. The scan
    /// path installs its own per-element handlers on top and clears them on
    /// exit; this profile-level handler is independent and survives that.
    /// Called on every value change of a connected controller while the
    /// mapping engine wants to know (it rests its poll when nothing moves).
    /// Kept to a timestamp on the engine's side: it runs per report.
    var onInputActivity: (() -> Void)? {
        didSet {
            activityLock.lock(); activityWanted = onInputActivity != nil; activityLock.unlock()
        }
    }
    /// Whether `onInputActivity` is set, for handlers off the main queue.
    /// Under activityLock.
    nonisolated(unsafe) private var activityWanted = false
    private let activityLock = NSLock()

    /// Tell the engine a controller changed. GameController calls element
    /// handlers on the main queue while anything reads the pads, and on
    /// idleHandlerQueue otherwise, when the engine is stopped and nothing
    /// is set: the hop is made only if something would receive it, or every
    /// change of a pad played in a game in front was a Task to main.
    nonisolated private static func reportActivity(_ service: GameControllerService?) {
        if Thread.isMainThread {
            MainActor.assumeIsolated { service?.onInputActivity?() }
        } else if let service {
            service.activityLock.lock()
            let wanted = service.activityWanted
            service.activityLock.unlock()
            if wanted { Task { @MainActor in service.onInputActivity?() } }
        }
    }

    // MARK: - Handler queue

    /// Where GameController delivers element changes while nothing reads
    /// the pads (no preset, no editor, visualizer or calibration open, no
    /// Scan, no restart hold): on the main queue each change of a pad used
    /// in a game in front woke the main thread, about 250 times a second
    /// per pad, to stamp a time and note use for the idle disconnect. The
    /// handlers stay installed, so the values stay fresh; only the thread
    /// they run on changes, and it is main again before anything reads.
    nonisolated static let idleHandlerQueue = DispatchQueue(label: "com.inputconfig.gchandlers", qos: .userInteractive)
    /// Who reads the pads now: "engine", "live", "scan", "restartHold".
    private var controllerReaders: Set<String> = []
    /// Where the connected controllers' handlers run. Nothing reads at launch.
    private var handlersOnMain = false
    private var handlerQueueRequest = 0

    func setControllersRead(_ read: Bool, reason: String) {
        if read { controllerReaders.insert(reason) } else { controllerReaders.remove(reason) }
        handlerQueueRequest &+= 1
        if !controllerReaders.isEmpty { applyHandlerQueues(onMain: true); return }
        // As with the motion sensors: a preset switch lets go and retains
        // on one main turn, and each pad would move off main and back.
        let request = handlerQueueRequest
        DispatchQueue.main.async { [weak self] in
            guard let self, request == self.handlerQueueRequest, self.controllerReaders.isEmpty else { return }
            self.applyHandlerQueues(onMain: false)
        }
    }

    private func applyHandlerQueues(onMain: Bool) {
        guard onMain != handlersOnMain else { return }
        handlersOnMain = onMain
        if onMain {
            for controller in connectedControllers where controller.handlerQueue !== DispatchQueue.main {
                controller.handlerQueue = .main
            }
            // Changes already queued off main land before the first read
            // here, and before any change queued for main: this is main, so
            // none of those runs until this returns. Nothing on that queue
            // waits for main, so this cannot deadlock; a held queue is let
            // go first, or the wait would never end.
            releaseIdleQueue()
            Self.idleHandlerQueue.sync {}
        } else {
            holdIdleQueue()
            for controller in connectedControllers where controller.handlerQueue !== Self.idleHandlerQueue {
                controller.handlerQueue = Self.idleHandlerQueue
            }
        }
    }

    /// idleHandlerQueue is suspended. Main actor.
    private var idleQueueHeld = false
    private var idleQueueHoldRequest = 0
    /// How long idleHandlerQueue stays held after a pad moves onto it.
    nonisolated static let idleQueueHoldSeconds = 0.25

    /// GameController keeps one serial queue per handlerQueue it was given,
    /// so a pad moved off main can have a change still queued for main and
    /// the next one already running on idleHandlerQueue: two threads in the
    /// same pad's state at once, which GameController ends with "Recursive
    /// or concurrent mutation detected" (the crash of builds 35 to 40 when a
    /// preset stopped while a pad was sending). Holding idleHandlerQueue
    /// until main has drained what it was handed closes that: call this
    /// before a pad's handlerQueue becomes idleHandlerQueue. Nothing reads
    /// the pads then, so the late values cost nothing.
    private func holdIdleQueue() {
        if !idleQueueHeld { idleQueueHeld = true; Self.idleHandlerQueue.suspend() }
        idleQueueHoldRequest &+= 1
        let request = idleQueueHoldRequest
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.idleQueueHoldSeconds) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, request == self.idleQueueHoldRequest else { return }
                self.releaseIdleQueue()
            }
        }
    }

    private func releaseIdleQueue() {
        idleQueueHoldRequest &+= 1
        guard idleQueueHeld else { return }
        idleQueueHeld = false
        Self.idleHandlerQueue.resume()
    }

    #if DEBUG
    /// Test Bench: the handler queue state, and whether idleHandlerQueue runs.
    var debugHandlerQueueState: (onMain: Bool, held: Bool) { (handlersOnMain, idleQueueHeld) }
    #endif

    private func installLiveInputHandler(for controller: GCController) {
        if let pad = controller.extendedGamepad {
            pad.valueChangedHandler = { [weak self] gamepad, element in
                Self.reportActivity(self)
                ControllerPowerService.shared.noteActivity(controller: gamepad.controller, element: element)
            }
        } else {
            // Profile-only devices (solo Joy-Con orientations, remote-class or
            // adaptive hardware) need per-element handlers for the same macOS
            // 26 keep-values-fresh reason. Without this, the first scan's
            // teardown left them permanently reading zeros until replug.
            let profile = controller.physicalInputProfile
            for (_, button) in profile.buttons {
                button.valueChangedHandler = { [weak self, weak controller] element, _, _ in
                    Self.reportActivity(self)
                    ControllerPowerService.shared.noteActivity(controller: controller, element: element)
                }
            }
            for (_, axis) in profile.axes {
                axis.valueChangedHandler = { [weak self, weak controller] element, _ in
                    Self.reportActivity(self)
                    ControllerPowerService.shared.noteActivity(controller: controller, element: element)
                }
            }
            for (_, dpad) in profile.dpads {
                dpad.valueChangedHandler = { [weak self, weak controller] element, _, _ in
                    Self.reportActivity(self)
                    ControllerPowerService.shared.noteActivity(controller: controller, element: element)
                }
            }
        }
    }

    // MARK: - Polling (for mapping engine)

    /// The state for display: the same as `readControllerState`, except the
    /// gyro reports its current rate and nothing is used up. The gyro's
    /// turn-since-last-read accumulator belongs to the engine; the 30 Hz UI
    /// loop and the deadzone sheet each drained it too, so a running preset
    /// lost part of every turn and the pointer crept.
    func peekControllerState(at index: Int) -> ControllerState? {
        #if DEBUG
        if let scripted = Self.debugScriptedStates[index] { return isIgnored(slot: index) ? ControllerState() : scripted }
        #endif
        readingForDisplay = true
        defer { readingForDisplay = false }
        return readControllerState(at: index)
    }

    private var readingForDisplay = false
    /// Gravity, low-passed from total acceleration, for pads that do not
    /// separate it themselves, with when it was last moved on.
    private var gravityEstimate: [ObjectIdentifier: (g: SIMD3<Float>, at: TimeInterval)] = [:]

    /// Steam Controller pads touched on the last engine read, by pad key and
    /// surface, so a lift is fed exactly once.
    private var steamPadTouching: Set<String> = []

    /// A Steam Controller left: both surfaces it fed let go, so a zone it
    /// held is released and a later touch does not jump from its last spot.
    private func steamTrackpadsLeft() {
        // Only the Steam surfaces: a DualSense's touchpad is its own.
        TouchpadService.steamRight.touchSourceDisconnected()
        TouchpadService.second.touchSourceDisconnected()
        steamPadTouching.removeAll()
    }

    /// Feeds a Steam Controller's two trackpads to the touch surfaces: the
    /// right pad to the main one (unless a PlayStation touchpad is the
    /// touch source), the left pad to the second. Only while touched, plus
    /// the lift: an idle pad's steady "not touching" lifted another pad's
    /// finger. Axes are -1...1 with y down; the touch feed wants y up.
    private func feedSteamTrackpads(state: ControllerState, key: UInt64, slot: Int,
                                    right: (touch: Int, x: Int, y: Int, click: Int),
                                    left: (touch: Int, x: Int, y: Int, click: Int)) {
        for (surface, pad) in [(0, right), (1, left)] {
            if surface == 0, touchpadSteamSourceSlot != nil, touchpadSteamSourceSlot != slot { continue }
            if surface == 1, touchpadSecondSourceSlot != nil, touchpadSecondSourceSlot != slot { continue }
            let id = "\(key)/\(surface)"
            let touching = (state.buttons[pad.touch] ?? 0) > 0.5
            let was = steamPadTouching.contains(id)
            if touching { steamPadTouching.insert(id) } else { steamPadTouching.remove(id) }
            guard touching || was else { continue }
            let service = TouchpadService.forSurface(surface, steam: true)
            service.setTouchpadButtonPressed((state.buttons[pad.click] ?? 0) > 0.5)
            // The pads are square, the touch surface wider than tall and
            // measured by its width, so horizontal motion is scaled to the
            // height: otherwise a vertical slide moved the pointer about half
            // as far as the same horizontal one. The position keeps the
            // whole width, so zones reach the pad's edges.
            let x = state.axes[pad.x] ?? 0, y = -(state.axes[pad.y] ?? 0)
            service.ingestGameControllerTouchpad(
                f0Active: touching, f0NormalizedX: x, f0NormalizedY: y,
                f1Active: false, f1NormalizedX: 0, f1NormalizedY: 0,
                xMotionScale: 1080.0 / 1920.0)
        }
    }

    func readControllerState(at index: Int) -> ControllerState? {
        // A negative slot (from a damaged preset) has no controller.
        guard index >= 0 else { return nil }
        // Switched off in the Live Visualizer: there, but at rest.
        if isIgnored(slot: index) { return ControllerState() }
        #if DEBUG
        if let scripted = Self.debugScriptedStates[index] { return scripted }
        // A fake Access slot fed by a synthetic raw pad (replay): only what
        // the Access reader says, as psAccess draws it.
        if isDebugFakeAccessSlot(index), AccessControllerPortService.shared.debugHasSyntheticPad {
            var st = ControllerState()
            for (btnIndex, value) in accessPortButtons(forSlot: index) { st.buttons[btnIndex] = value }
            for (axisIndex, value) in accessPortAxes(forSlot: index) { st.axes[axisIndex] = value }
            // The profile's functions too, as a real Access slot reads them.
            if let m = accessMapped(forSlot: index) {
                for (b, v) in m.buttons { st.buttons[b] = v }
                for (a, v) in m.axes { st.axes[a] = v }
                st.hats[0] = m.hat
            }
            return st
        }
        // Marketing capture: drive the sticks and triggers along a slow sweep
        // so calibration plots draw a full trail and the live readouts show
        // real numbers instead of a dead 0%. Never compiled into Release.
        if marketingFakeActive, index < marketingFakeCount, let fixed = Self.debugFixedAxes {
            var st = ControllerState()
            for (axis, value) in fixed { st.axes[axis] = value }
            if marketingFakePress { st.buttons[0] = 1.0; st.buttons[2] = 1.0 }
            return st
        }
        if marketingFakeActive, index < marketingFakeCount {
            let t = CACurrentMediaTime()
            var st = ControllerState()
            st.axes[0] = Float(cos(t * 2.1)) * 0.93
            st.axes[1] = Float(sin(t * 2.1)) * 0.93
            st.axes[2] = Float(cos(t * 1.6)) * 0.72
            st.axes[3] = Float(sin(t * 1.6)) * 0.72
            st.axes[4] = Float((sin(t * 1.15) + 1) / 2)
            st.axes[5] = Float((cos(t * 0.95) + 1) / 2)
            if marketingFakePress {
                // Held still, so the left trigger reads the same in every
                // shoot instead of landing wherever its sweep happens to be.
                st.axes[4] = 0.9
                // Photographed "in use": right trigger pulled, Cross and R1
                // down, left stick pushed up-right.
                st.axes[5] = 0.85
                st.buttons[0] = 1.0
                st.buttons[5] = 1.0
                st.axes[0] = 0.62; st.axes[1] = -0.7
            }
            return st
        }
        #endif
        // Steam Controllers occupy the virtual slot just past the last
        // MFi controller. When a binding targets that slot we ask the
        // SteamControllerService for its synthesized ControllerState.
        if let steamIndex = steamControllerSlot, index == steamIndex {
            var state = SteamControllerService.shared.makeControllerState()
            // Its IMU, read through the helper: the rate for display, the
            // turn since the last read for the engine (0 on a poll with no
            // new report, as for the 2026 model).
            // A stalled link reads as rest, not as the last turn.
            let motion = SteamControllerService.shared.imu.freshMotion(SteamControllerService.shared.motion)
            if !motion.isEmpty {
                state.motion = motion
                if !readingForDisplay {
                    var turn = SteamControllerService.shared.imu.takeMotionAngle()
                    for c in [MotionChannel.gyroX, .gyroY, .gyroZ] where motion[c] != nil && turn[c] == nil { turn[c] = 0 }
                    state.motionAngle = turn
                }
            }
            // Both round pads as touch surfaces: right the main one, left
            // the second (button numbers are SteamControllerButton's).
            // On display reads too, so the editor lights taps and Scan
            // catches them with no preset running; a sample fed twice adds
            // no motion.
            feedSteamTrackpads(state: state, key: 0, slot: index,
                               right: (touch: 20, x: 2, y: 3, click: 18),
                               left: (touch: 19, x: 6, y: 7, click: 17))
            return state
        }
        // A real MFi controller at this slot always takes precedence over a
        // raw-HID entry at the same index, so a hot-plugged MFi controller can
        // never be shadowed by a raw-HID pad that was assigned a low slot while
        // no MFi controller was present. Slots at or past the MFi count belong
        // to Steam (handled above) or to raw-HID gamepads, whose state comes
        // from the lock-protected snapshot the HID report callback wrote.
        guard index < connectedControllers.count else {
            if let gamepad = rawHIDGamepadSlots[index] {
                // The engine's read tells the pad its short presses were
                // seen; a display read does not.
                var state = readingForDisplay ? gamepad.state : gamepad.stateForPoll()
                // Any raw pad read with an IMU (the 2026 Steam Controller,
                // the Switch 2 controllers): its motion goes through the
                // shared IMU code, so the turn and the stall guard are the
                // same for all of them.
                if gamepad.profile?.layout == .steamController2026 || !state.motion.isEmpty {
                    // A stalled link reads as rest, not as the last turn.
                    state.motion = gamepad.imu.freshMotion(state.motion)
                    // The turn since the last frame, and the right trackpad
                    // as the touchpad for Touchpad rows.
                    // A display read leaves the turn for the engine.
                    if readingForDisplay {
                        state.motionAngle = [:]
                    } else {
                        // A poll with no new report turned 0, not rate x
                        // poll time: the next report counts that time itself.
                        var turn = gamepad.takeMotionAngle()
                        for c in [MotionChannel.gyroX, .gyroY, .gyroZ] where state.motion[c] != nil && turn[c] == nil { turn[c] = 0 }
                        state.motionAngle = turn
                    }
                    // Both square pads as touch surfaces: right the main
                    // one, left the second.
                    if gamepad.profile?.layout == .steamController2026 {
                        feedSteamTrackpads(state: state, key: gamepad.id, slot: index,
                                           right: (touch: 21, x: 8, y: 9, click: 19),
                                           left: (touch: 20, x: 6, y: 7, click: 18))
                    }
                }
                return state
            }
            // A Logitech wheel for Xbox, read through GCRacingWheel. A
            // preset reading it asks for it to be held; the live snapshot
            // holds it through its own reason.
            if let wheel = racingWheelSlots[index] {
                if !readingForDisplay {
                    racingWheelLastRead = CACurrentMediaTime()
                    if !racingWheelReaders.contains("read") { setRacingWheelsWanted(true, reason: "read") }
                }
                return readRacingWheel(wheel)
            }
            return nil
        }
        let controller = connectedControllers[index]

        var state = ControllerState()

        if let gamepad = controller.extendedGamepad {
            // --- Standard extendedGamepad buttons (0-12) ---
            let face = Self.faceButtonsByPosition(gamepad, brand: padBrand(controller))
            state.buttons[0] = face[0].value
            state.buttons[1] = face[1].value
            state.buttons[2] = face[2].value
            state.buttons[3] = face[3].value
            state.buttons[4] = gamepad.leftShoulder.value
            state.buttons[5] = gamepad.rightShoulder.value
            state.buttons[6] = gamepad.leftTrigger.value
            state.buttons[7] = gamepad.rightTrigger.value

            if let options = gamepad.buttonOptions { state.buttons[8] = options.value }
            if let menu = gamepad.buttonMenu as GCControllerButtonInput? { state.buttons[9] = menu.value }
            if let home = gamepad.buttonHome { state.buttons[10] = home.value }
            if let l3 = gamepad.leftThumbstickButton { state.buttons[11] = l3.value }
            if let r3 = gamepad.rightThumbstickButton { state.buttons[12] = r3.value }

            // --- Extra physical profile buttons (touchpad, mute, share, paddles, etc.) ---
            // Uses pre-cached mapping built on connection so no sorting or matching at 120Hz
            if let extras = cachedExtraButtons[index] {
                for (button, btnIndex) in extras {
                    state.buttons[btnIndex] = button.value
                    // Tell the tap detector when the pad is physically
                    // pressed, so a click is never also reported as a tap.
                    if btnIndex == 13 {
                        if touchpadSourceSlot == index {
                            TouchpadService.shared.setTouchpadButtonPressed(button.value > 0.5)
                        } else if touchpadSourceSlot == nil {
                            // Every Sony pad feeds the surface: the click is
                            // any pad's, not the last slot read this tick.
                            touchpadClickBySlot[index] = button.value > 0.5
                            TouchpadService.shared.setTouchpadButtonPressed(touchpadClickBySlot.values.contains(true))
                        }
                    }
                }
            }

            // --- DualSense Edge supplemental buttons ---
            // Apple's GameController framework doesn't expose the
            // Edge's paddles, FN1/FN2, or microphone-mute. We read
            // them directly via IOHIDManager in
            // `DualSenseSupplementService` and merge the result here
            // so existing bindings against indices 15/16/17/20/21
            // light up the same way native MFi buttons do. Skipped
            // for non-DualSense slots (the dictionary is empty for
            // those, so the loop is a no-op).
            // DualShock 4 slots take part for the PS button only (the
            // supplement publishes nothing else for a DS4).
            if dualSenseSlots.contains(index) || dualShockSlots.contains(index) {
                let supplement = supplementalButtons(forSlot: index)
                for (btnIndex, value) in supplement where value > 0.5 {
                    state.buttons[btnIndex] = value
                }
                checkSonyAgreement(slot: index, state: state)
            }
            // A PlayStation Access controller's own buttons, read raw.
            for (btnIndex, value) in accessPortButtons(forSlot: index) {
                state.buttons[btnIndex] = value
            }

            // --- Axes ---
            state.axes[0] = gamepad.leftThumbstick.xAxis.value
            state.axes[1] = -gamepad.leftThumbstick.yAxis.value
            state.axes[2] = gamepad.rightThumbstick.xAxis.value
            state.axes[3] = -gamepad.rightThumbstick.yAxis.value
            state.axes[4] = gamepad.leftTrigger.value
            state.axes[5] = gamepad.rightTrigger.value

            // Analog inputs from an accessory (an extra trigger, a pedal,
            // a proportional stick on an adaptive controller) sit past the
            // standard six and are read the same way.
            if let extras = cachedExtraAxes[index] {
                for (axis, axisIndex, _) in extras {
                    state.axes[axisIndex] = axis.value
                }
            }
            // A PlayStation Access controller's expansion ports, read raw.
            for (axisIndex, value) in accessPortAxes(forSlot: index) {
                state.axes[axisIndex] = value
            }

            // --- Hat (D-pad) ---
            state.hats[0] = (gamepad.dpad.xAxis.value, gamepad.dpad.yAxis.value)

            if connectedControllers.count == 1, gamepad is GCDualSenseGamepad {
                AudioPadLink.shared.merge(&state)
            }
            // A PlayStation Access controller: the functions its profile
            // sends come from its own report, never GameController, which
            // misreads them (Triangle as Circle, Circle and Square lost).
            if let mapped = accessMapped(forSlot: index) {
                for (btnIndex, value) in mapped.buttons { state.buttons[btnIndex] = value }
                for (axisIndex, value) in mapped.axes { state.axes[axisIndex] = value }
                state.hats[0] = mapped.hat
            }
        } else {
            // Physical input profile fallback for non-standard controllers.
            // CRITICAL: resolve names with the SAME chain the scan path uses
            // (knownButtonMap first, digit extraction as last resort). The old
            // digit-only fallback mapped every letter-named button ("Button B")
            // to index 0, so anything scanned on these devices could never
            // fire at runtime.
            let profile = controller.physicalInputProfile
            // Same indices Scan and the layout use (see cacheExtraButtons).
            // An empty cache means no bindable buttons: the old fallback put
            // D-pad and touchpad components on buttons 0 and 1, so a D-pad
            // press could fire an A row.
            for (button, idx) in cachedExtraButtons[index] ?? [] { state.buttons[idx] = button.value }
            let axisIndex = cachedProfileAxisMap[index] ?? Self.profileAxisIndices(Array(profile.axes.keys))
            for (name, axis) in profile.axes {
                state.axes[axisIndex[name] ?? 0] = axis.value * Self.profileAxisSign(name)
            }
            // D-pads were previously ignored here entirely, leaving hats dead
            // on profile-only devices. GCControllerDirectionPad's yAxis is
            // already up-positive (the app's hat convention).
            for (hatIdx, entry) in profile.dpads.sorted(by: { $0.key < $1.key }).enumerated() {
                state.hats[hatIdx] = (x: entry.value.xAxis.value, y: entry.value.yAxis.value)
            }
        }

        // Read for every controller with sensors, not only those with the
        // extended gamepad profile: a single Joy-Con is profile only, and
        // its gyro rows (which Scan binds) never moved.
        // --- Motion sensors (gyro + accel + attitude) ---
        // Populated only when the controller actually exposes motion.
        // Bindings of type `.motion` consume these via MappingEngine.
        // Drift correction: subtract the per-controller calibration
        // baseline (zero gyro/accel at rest) so a still controller
        // reads exactly 0 on every motion channel.
        if let motion = controller.motion {
            let key = MotionCalibrationService.identityKey(for: controller)
            // Guard the accel read like the gyro block below: a controller
            // that exposes motion but not gravity/user-acceleration returns
            // undefined values here, which would feed NaN/garbage into the
            // calibration and motion bindings.
            if motion.hasGravityAndUserAcceleration {
                let (ax, ay, az) = MotionCalibrationService.shared.correctedAccel(
                    x: Float(motion.userAcceleration.x),
                    y: Float(motion.userAcceleration.y),
                    z: Float(motion.userAcceleration.z),
                    forKey: key)
                state.motion[.accelX] = ax
                state.motion[.accelY] = ay
                state.motion[.accelZ] = az
            } else {
                // A pad that reports only total acceleration: take the
                // slowly moving part as gravity and the rest as motion,
                // so the accelerometer rows work there too. By elapsed
                // time (about 0.1 s to settle), so the engine's reads and
                // the editor's display reads, at their different rates,
                // move one estimate the same way.
                let total = SIMD3(Float(motion.acceleration.x), Float(motion.acceleration.y), Float(motion.acceleration.z))
                let id = ObjectIdentifier(controller)
                let now = ProcessInfo.processInfo.systemUptime
                var g = total
                if let last = gravityEstimate[id] {
                    let dt = Float(min(1, max(0, now - last.at)))
                    g = last.g + (total - last.g) * (1 - exp(-dt / 0.1))
                }
                gravityEstimate[id] = (g, now)
                let user = total - g
                let (ax, ay, az) = MotionCalibrationService.shared.correctedAccel(x: user.x, y: user.y, z: user.z, forKey: key)
                state.motion[.accelX] = ax
                state.motion[.accelY] = ay
                state.motion[.accelZ] = az
            }
            if motion.hasRotationRate, readingForDisplay {
                // A NaN sample reads as no turn here too, as in the engine.
                let raw = SIMD3(Float(motion.rotationRate.x), Float(motion.rotationRate.y), Float(motion.rotationRate.z))
                let shown = (raw.x.isFinite && raw.y.isFinite && raw.z.isFinite) ? raw : .zero
                let (gx, gy, gz) = MotionCalibrationService.shared.correctedGyro(
                    x: shown.x, y: shown.y, z: shown.z, forKey: key)
                state.motion[.gyroX] = gx
                state.motion[.gyroY] = gy
                state.motion[.gyroZ] = turnRate(controller, gx: gx, gy: gy, gz: gz, motion: motion)
                // The engine's running estimates, read and left alone.
                for channel in [MotionChannel.gyroX, .gyroY, .gyroZ] {
                    if let fusion = axisFusion[FusionKey(controller: ObjectIdentifier(controller), channel: channel)] {
                        state.motionAbsolute[channel] = fusion.estimate
                    }
                }
                // And the tilt angles from them, so the editor's light and
                // meters follow a tilt row as the engine reads it.
                if !motion.hasAttitude, let turned = state.motionAbsolute[.gyroZ] {
                    state.motion[.yawAngle] = remainder(turned, 2 * .pi) / .pi
                }
                let id = ObjectIdentifier(controller)
                let fusing = lastFuseAt[id].map { ProcessInfo.processInfo.systemUptime - $0 < 0.25 } ?? false
                if !motion.hasAttitude, fusing {
                    if let p = state.motionAbsolute[.gyroX] { state.motion[.pitchAngle] = p / (.pi / 2) }
                    if let r = state.motionAbsolute[.gyroY] { state.motion[.rollAngle] = r / .pi }
                } else if !motion.hasAttitude {
                    let a = SIMD3(Float(motion.acceleration.x), Float(motion.acceleration.y), Float(motion.acceleration.z))
                    let mag = (a * a).sum().squareRoot()
                    if mag.isFinite, mag > 0.2 {
                        let u = a / mag
                        let saved = seededTiltSigns(for: controller)
                        let sx: Float = axisFusion[FusionKey(controller: id, channel: .gyroX)]?.sign ?? saved?.x ?? 1
                        let sy: Float = axisFusion[FusionKey(controller: id, channel: .gyroY)]?.sign ?? saved?.y ?? 1
                        let pitch = sx * Self.accelAngle(.gyroX, ax: u.x, ay: u.y, az: u.z)
                        let roll = sy * Self.accelAngle(.gyroY, ax: u.x, ay: u.y, az: u.z)
                        state.motionAbsolute[.gyroX] = pitch
                        state.motionAbsolute[.gyroY] = roll
                        state.motion[.pitchAngle] = pitch / (.pi / 2)
                        state.motion[.rollAngle] = roll / .pi
                    }
                }
            } else if motion.hasRotationRate {
                // The angle actually turned since the last poll (every
                // sensor sample counted) is the truth; the rate is its
                // average over the interval. See `GyroAccumulator`.
                let drained = drainGyro(for: controller)
                let measured = drained.angle.map { $0 / drained.interval }
                    ?? SIMD3(Float(motion.rotationRate.x), Float(motion.rotationRate.y), Float(motion.rotationRate.z))
                // A NaN sample counts as no turn: fed in, it stayed in
                // the tilt and yaw estimates until the pad reconnected.
                let rate = (measured.x.isFinite && measured.y.isFinite && measured.z.isFinite) ? measured : .zero
                let (gx, gy, gz) = MotionCalibrationService.shared.correctedGyro(
                    x: rate.x, y: rate.y, z: rate.z,
                    forKey: key)
                // Switch rows read the samples' average rate (see drainGyro);
                // the turn below still comes from the angle the samples made.
                let even = drained.rate.map { r in
                    (r.x.isFinite && r.y.isFinite && r.z.isFinite) ? r : SIMD3<Float>.zero
                }
                let shown = even.map { MotionCalibrationService.shared.correctedGyro(x: $0.x, y: $0.y, z: $0.z, forKey: key) }
                state.motion[.gyroX] = shown?.0 ?? gx
                state.motion[.gyroY] = shown?.1 ?? gy
                // Turn this poll: none on a quiet poll (see drainGyro).
                let turnTime: Float = drained.quiet ? 0 : drained.interval
                state.motionAngle[.gyroX] = gx * turnTime
                state.motionAngle[.gyroY] = gy * turnTime
                // Gyro Z is "turn left or right": the rotation about
                // gravity, whatever way the pad is held, positive when
                // pointing right. Pointing a controller left and right is
                // a yaw, not a roll; a pointer driven from roll (gyro Y)
                // only saw the small sideways tilt that comes with it,
                // which is why left and right lagged behind up and down.
                // Measured about gravity rather than the pad's own Z so
                // a pad held nose-up still turns the pointer sideways.
                let yawRate = turnRate(controller, gx: gx, gy: gy, gz: gz, motion: motion)
                state.motion[.gyroZ] = shown.map { turnRate(controller, gx: $0.0, gy: $0.1, gz: $0.2, motion: motion) } ?? yawRate
                state.motionAngle[.gyroZ] = yawRate * turnTime
                // No gravity reference for yaw, so its absolute is the
                // integrated turn since the last re-zero; the learned
                // gyro zero keeps it from creeping.
                let yawKey = FusionKey(controller: ObjectIdentifier(controller), channel: .gyroZ)
                var yaw = axisFusion[yawKey] ?? AxisFusion()
                // Leftover sensor bias below the rest floor (the one the
                // relative path uses) is not counted: with no reference for
                // yaw it crept the pointer sideways in pointing mode while
                // the pad was held still.
                if abs(yawRate) >= 0.005 { yaw.estimate += yawRate * turnTime }
                axisFusion[yawKey] = yaw
                state.motionAbsolute[.gyroZ] = yaw.estimate
                state.motionCorrection[.gyroZ] = 0
                // Yaw angle rows: no pad here reports a heading, so the
                // turn since the last re-zero, wrapped to a half turn
                // each way (it was never set, and those rows never fired).
                if !motion.hasAttitude {
                    let wrapped = remainder(yaw.estimate, 2 * .pi)
                    state.motion[.yawAngle] = wrapped / .pi
                }
                // Pitch gets the accelerometer anchor; the pointer path
                // reads the fused change, so a slam the gyro could not
                // follow still ends with the pointer where "flat" was.
                if let fused = fuseTilt(controller: controller, motion: motion,
                                        rate: SIMD3(gx, gy, gz), interval: turnTime) {
                    state.motionAngle[.gyroX] = fused.pitch.gyro
                    state.motionCorrection[.gyroX] = fused.pitch.correction
                    state.motionAbsolute[.gyroX] = fused.pitch.absolute
                    state.motionAngle[.gyroY] = fused.roll.gyro
                    state.motionCorrection[.gyroY] = fused.roll.correction
                    state.motionAbsolute[.gyroY] = fused.roll.absolute
                    if !motion.hasAttitude {
                        state.motion[.pitchAngle] = fused.pitch.absolute / (.pi / 2)
                        state.motion[.rollAngle] = fused.roll.absolute / .pi
                    }
                }
                learnGyroDrift(controller: controller, motion: motion, corrected: SIMD3(gx, gy, gz),
                               interval: drained.interval, key: key)
            }
            if motion.hasAttitude {
                // Convert quaternion (x,y,z,w) to Euler roll/pitch/yaw.
                // The output is in radians; downstream code normalizes
                // by dividing by π to land in roughly [-1, 1].
                let q = motion.attitude
                let qx = Float(q.x), qy = Float(q.y), qz = Float(q.z), qw = Float(q.w)
                // Named as the gyro path names them: pitch is the turn
                // about X (nose up positive), roll the turn about Y (right
                // side down positive), yaw positive for a turn to the right.
                let pitch = atan2(2 * (qw * qx + qy * qz),
                                  1 - 2 * (qx * qx + qy * qy))
                let rollArg = 2 * (qw * qy - qz * qx)
                let roll  = asin(max(-1.0, min(1.0, rollArg)))
                let yaw   = -atan2(2 * (qw * qz + qx * qy),
                                   1 - 2 * (qy * qy + qz * qz))
                state.motion[.rollAngle]  = roll  / .pi   // ≈ -1...1
                state.motion[.pitchAngle] = pitch / (.pi / 2)
                state.motion[.yawAngle]   = yaw   / .pi
            }
        }

        return state
    }

    // MARK: - Helpers

    /// Slots whose controller is a DualSense / DualSense Edge, computed once
    /// per connection in `cacheExtraButtons`. Read every poll frame by
    /// `readControllerState` for the supplement merge.
    private var dualSenseSlots: Set<Int> = []
    /// Slots whose controller is a DualShock 4, same lifetime as above. The
    /// supplement reads only the PS button for these.
    private var dualShockSlots: Set<Int> = []

    /// How many PlayStation Access controllers GameController lists.
    private var accessSlotCount: Int {
        connectedControllers.filter { ControllerTypeDetector.detect($0) == .accessController }.count
    }

    /// How far a brightness level scales a light's color.
    private func lightScale(brightness: UInt8, slot: Int) -> Float {
        switch brightness {
        case 0: return 0
        case 1: return 0.25
        default: return 1
        }
    }

    /// Whether a slot holds a PlayStation Access controller.
    private func isAccessSlot(_ slot: Int) -> Bool {
        if isDebugFakeAccessSlot(slot) { return true }
        // The brand is cached per pad (padBrand); the detector used to run
        // again here on every read of every slot.
        return slot < connectedControllers.count && padBrand(connectedControllers[slot]) == .accessController
    }

    /// DEBUG only: a marketing fake Access slot, read from the raw reader's
    /// synthetic pad instead of a GCController. Always false in Release.
    private func isDebugFakeAccessSlot(_ slot: Int) -> Bool {
        #if DEBUG
        return marketingFakeActive && slot < marketingFakeCount && controllerDetails[slot]?.brand == .accessController
        #else
        return false
        #endif
    }

    /// The identity the raw reader matches a slot's pad by; nil for a fake
    /// slot, which takes the reader's single pad fallback.
    private func accessIdentity(forSlot slot: Int) -> SonyPadIdentity? {
        guard !isDebugFakeAccessSlot(slot), slot < connectedControllers.count else { return nil }
        return SonyPadIdentity.of(controller: connectedControllers[slot])
    }

    private func accessSlotCount(forSlot slot: Int) -> Int {
        isDebugFakeAccessSlot(slot) ? 1 : accessSlotCount
    }

    /// The stick, expansion port and discovered axes of the Access
    /// controller in a slot (none for any other controller).
    private func accessPortAxes(forSlot slot: Int) -> [Int: Float] {
        guard isAccessSlot(slot) else { return [:] }
        return AccessControllerPortService.shared.axes(for: accessIdentity(forSlot: slot),
                                                       accessSlotCount: accessSlotCount(forSlot: slot))
    }

    /// What the Access controller in a slot's profile sends, read from
    /// the controller itself (nil for any other controller, or before its
    /// first full report).
    private func accessMapped(forSlot slot: Int) -> AccessControllerPortService.Mapped? {
        guard isAccessSlot(slot) else { return nil }
        return AccessControllerPortService.shared.mapped(for: accessIdentity(forSlot: slot),
                                                         accessSlotCount: accessSlotCount(forSlot: slot))
    }

    /// The Access controller's own buttons that are down, by its numbering.
    private func accessPortButtons(forSlot slot: Int) -> [Int: Float] {
        guard isAccessSlot(slot) else { return [:] }
        return AccessControllerPortService.shared.buttons(for: accessIdentity(forSlot: slot),
                                                          accessSlotCount: accessSlotCount(forSlot: slot))
    }

    /// What is in each expansion port of the Access controller in a slot,
    /// for the drawing and the rows.
    func accessPortDevices(forSlot slot: Int) -> [Int: AccessControllerPortService.PortDevice] {
        guard isAccessSlot(slot) else { return [:] }
        #if DEBUG
        if marketingFakeActive, !Self.debugAccessPorts.isEmpty { return Self.debugAccessPorts }
        #endif
        return AccessControllerPortService.shared.portDevices(for: accessIdentity(forSlot: slot),
                                                              accessSlotCount: accessSlotCount(forSlot: slot))
    }

    /// The profile the Access controller in a slot has active, with what it
    /// maps when the controller answered for it (USB only).
    func accessProfile(forSlot slot: Int) -> (number: Int, profile: AccessControllerPortService.Profile?) {
        guard isAccessSlot(slot) else { return (0, nil) }
        return AccessControllerPortService.shared.activeProfile(for: accessIdentity(forSlot: slot),
                                                                accessSlotCount: accessSlotCount(forSlot: slot))
    }

    /// What the sockets of the Access controller in a slot send, learned
    /// from its own reports (see AccessControllerPortService.learnedAction);
    /// nil for any other controller.
    func accessLearnedActions(forSlot slot: Int) -> [Int: Int]? {
        guard isAccessSlot(slot) else { return nil }
        return AccessControllerPortService.shared.learnedActions(for: accessIdentity(forSlot: slot),
                                                                 accessSlotCount: accessSlotCount(forSlot: slot))
    }

    /// The Access controller's buttons pressed so far, for the extras row.
    private func accessPortExtraButtons(forSlot slot: Int) -> [ExtraButton] {
        guard isAccessSlot(slot) else { return [] }
        let identity = accessIdentity(forSlot: slot)
        let service = AccessControllerPortService.shared
        let down = service.buttons(for: identity, accessSlotCount: accessSlotCount(forSlot: slot))
        return service.seenButtons(for: identity, accessSlotCount: accessSlotCount(forSlot: slot)).map { index in
            ExtraButton(label: AccessControllerPortService.buttonLabel(index), index: index, pressed: down[index] != nil)
        }
    }

    /// The supplement's buttons for one slot's own pad. Two Sony pads used
    /// to share one merged snapshot, so a paddle on either fired on both.
    /// The profiles stored on a DualSense Edge in a slot, read over USB.
    func edgeProfiles(forSlot slot: Int) -> [DualSenseEdgeProfiles.Profile] {
        guard slot < connectedControllers.count,
              ((connectedControllers[slot].vendorName ?? "") + " " + connectedControllers[slot].productCategory).lowercased().contains("edge") else { return [] }
        return DualSenseSupplementService.shared.edgeProfiles(for: SonyPadIdentity.of(controller: connectedControllers[slot]),
            sonySlotCount: dualSenseSlots.count + dualShockSlots.count)
    }

    // MARK: - GameController checked against the pad

    /// Since Apple's GameController misread the Access controller's face
    /// buttons (macOS 27.0.1), every DualSense and DualShock 4
    /// whose own report this app reads is compared with GameController on
    /// each read. A button the two disagree on for half a second is logged
    /// once, under Problems, naming the pad and the button. Nothing is
    /// changed: the check only makes a wrong mapping visible.
    private var sonyDisagreeSince: [Int: TimeInterval] = [:]
    private var sonyDisagreeLogged: Set<Int> = []
    private var sonyLastCheck: [Int: TimeInterval] = [:]
    /// Create and Share are left out: macOS can hold them for its own
    /// screenshot gesture, which GameController then reports as up.
    private static let sonyCheckedButtons = [0, 1, 2, 3, 4, 5, 9, 11, 12]

    private func checkSonyAgreement(slot: Int, state: ControllerState) {
        guard slot < connectedControllers.count else { return }
        let controller = connectedControllers[slot]
        guard let raw = DualSenseSupplementService.shared.mainButtonsDown(for: SonyPadIdentity.of(controller: controller)) else { return }
        // Checks with a gap between them (no reads while nothing ran) start
        // the half second over, so an old start time never counts.
        let checkedAt = ProcessInfo.processInfo.systemUptime
        if let last = sonyLastCheck[slot], checkedAt - last > 0.1 {
            for b in Self.sonyCheckedButtons { sonyDisagreeSince[slot * 100 + b] = nil }
        }
        sonyLastCheck[slot] = checkedAt
        var now: TimeInterval?
        for button in Self.sonyCheckedButtons {
            let key = slot * 100 + button
            let apple = (state.buttons[button] ?? 0) > 0.5
            if apple == raw.contains(button) {
                if sonyDisagreeSince[key] != nil { sonyDisagreeSince[key] = nil }
                continue
            }
            let t = now ?? ProcessInfo.processInfo.systemUptime
            now = t
            let since = sonyDisagreeSince[key] ?? t
            sonyDisagreeSince[key] = since
            if t - since >= 0.5, sonyDisagreeLogged.insert(key).inserted {
                let name = controller.vendorName ?? "PlayStation controller"
                ActivityLog.shared.warning("Controllers", "\(name): macOS reports \(Self.sonyButtonName(button)) as \(apple ? "down" : "up"), but the controller's own report says \(apple ? "up" : "down"). If that button is customized in System Settings, Game Controllers, that is the reason; if not, please tell the developer.")
            }
        }
    }

    private static func sonyButtonName(_ button: Int) -> String {
        [0: "Cross", 1: "Circle", 2: "Square", 3: "Triangle", 4: "L1", 5: "R1", 8: "Create", 9: "Options", 11: "L3", 12: "R3"][button] ?? "button \(button)"
    }

    private func supplementalButtons(forSlot slot: Int) -> [Int: Float] {
        guard slot < connectedControllers.count else { return [:] }
        return DualSenseSupplementService.shared.supplementalButtons(
            for: SonyPadIdentity.of(controller: connectedControllers[slot]),
            sonySlotCount: dualSenseSlots.count + dualShockSlots.count)
    }

    /// Which raw Sony pad a slot's light and rumble writes should reach.
    /// Nil leaves the writer on its old every-pad path.
    private func lightTarget(forSlot slot: Int) -> SonyPadIdentity? {
        guard slot < connectedControllers.count else { return nil }
        return SonyPadIdentity.of(controller: connectedControllers[slot])
    }

    /// Whether a slot's color should go to the raw Sony light writer at all.
    /// A non-Sony slot (an Xbox pad in slot 0 next to a DualSense in slot 1)
    /// used to push its slot color onto the Sony pad; it is skipped whenever
    /// a Sony slot exists to own the writer. With no Sony slot known the old
    /// behavior stands, since the writer then has nothing of its own to aim at.
    private func writesSonyLight(forSlot slot: Int) -> Bool {
        let sony = dualSenseSlots.union(dualShockSlots)
        return sony.isEmpty || sony.contains(slot)
    }

    /// Controllers whose press logger is already installed. Without this,
    /// every `refreshControllers()` (one per hotplug event) re-wrapped each
    /// button's handler in one more pass-through closure, growing the handler
    /// chain without bound.
    private var pressLoggerWired: Set<ObjectIdentifier> = []
    /// How many buttons each pad had when its logger was wired: an accessory
    /// that adds elements later had no logger until the next Scan.
    private var pressLoggerButtonCounts: [ObjectIdentifier: Int] = [:]

    /// Wires the logger again for a pad whose buttons changed. Beside the
    /// raw pad watch, twice a second.
    private func rewirePressLoggersForNewElements() {
        for (slot, controller) in connectedControllers.enumerated() {
            let id = ObjectIdentifier(controller)
            guard pressLoggerWired.contains(id), !isScanning,
                  let wired = pressLoggerButtonCounts[id], wired != controller.physicalInputProfile.buttons.count else { continue }
            removeScanHandlers(for: controller)
            installLiveInputHandler(for: controller)
            pressLoggerWired.remove(id)
            installPhysicalPressLogger(for: controller, slot: slot)
        }
    }

    // MARK: - Physical press diagnostic log

    /// Install a pass-through press logger on every button in the
    /// physical input profile. Fires alongside (NOT instead of) the
    /// scan / read handlers so we can show the user EXACTLY which name
    /// Apple's framework reports for the button they just pressed. The
    /// Settings > Controllers diagnostic surfaces this list.
    private func installPhysicalPressLogger(for controller: GCController, slot: Int) {
        // Idempotent: refreshControllers runs on every hotplug, and wiring a
        // second time would re-wrap each prior handler in another pass-through
        // closure, growing the chain (and per-press cost) without bound. The
        // closure resolves the slot at fire time so the log stays correct when
        // slots reshuffle after another controller disconnects.
        let identity = ObjectIdentifier(controller)
        guard !pressLoggerWired.contains(identity) else { return }
        pressLoggerWired.insert(identity)
        let profile = controller.physicalInputProfile
        pressLoggerButtonCounts[identity] = profile.buttons.count
        // macOS eats the Home / PS / Guide button as a system gesture, so an
        // app never sees it: Scan waits forever and no binding on it can
        // fire. Asking for the gesture to be disabled hands the press to us
        // instead, always, since the emergency-stop hold needs its button to
        // arrive whatever the system would rather do with it.
        for (name, button) in profile.buttons
        where ["Home", "PS", "Guide"].contains(where: { name.contains($0) })
            && !Self.shareElementWords.contains(where: { name.contains($0) }) {
            button.preferredSystemGestureState = .disabled
        }
        // Share, Create and Capture only while a running preset or Scan
        // wants them; the rest of the time macOS keeps its screenshot and
        // recording gesture on them.
        applyShareGestures(to: controller, slot: slot)
        for (name, button) in profile.buttons {
            // Skip the composite "Direction Pad", thumbsticks, etc.
            if Self.isIgnoredProfileName(name) { continue }
            // Capture any prior handler (set by setupScanHandlers or our
            // cache loop) so we can call it after logging.
            let prior = button.pressedChangedHandler
            let mappedIndex = Self.firedIndex(forElement: name, brand: controllerDetails[slot]?.brand ?? ControllerTypeDetector.detect(controller))
                ?? (cachedExtraButtons[slot]?.first(where: { ObjectIdentifier($0.0) == ObjectIdentifier(button) })?.1)
            button.pressedChangedHandler = { [weak self, weak controller] btn, value, pressed in
                if pressed {
                    Task { @MainActor in
                        guard let self else { return }
                        let liveSlot = controller.flatMap { c in
                            self.connectedControllers.firstIndex(where: { $0 === c })
                        } ?? slot
                        self.logPhysicalPress(name: name, slot: liveSlot, mappedIndex: mappedIndex)
                    }
                }
                prior?(btn, value, pressed)
            }
        }
    }

    private func logPhysicalPress(name: String, slot: Int, mappedIndex: Int?) {
        PhysicalPressLogStore.shared.log(slot: slot, name: name, mappedIndex: mappedIndex)
    }

    // MARK: - Raw active inputs (drives editor highlight without a running preset)

    /// Threshold for considering an analog axis "active". Matches the engine's
    /// defaultAxisThreshold so highlight and binding fire feel the same.
    private let rawActiveAxisThreshold: Float = 0.5
    private let rawActiveHatThreshold: Float = 0.5

    /// Minimum time a detected input stays in `rawActiveInputs` after we
    /// last saw it pressed. Even a single-frame tap (which a slow polling
    /// loop would miss entirely) lingers long enough to be visible as the
    /// green row highlight in the editor.
    private let rawActiveLingerSeconds: TimeInterval = 0.20

    /// Per-input expiry timestamps. We keep an entry in `rawActiveInputs`
    /// as long as its expiry is in the future.
    private var rawActiveExpiry: [String: Date] = [:]

    private func startRawActiveInputsPolling() {
        // 30 Hz polling - catches quick taps a 10 Hz loop would miss. Cheap
        // because we only read controller state and update a Set.
        rawActivePollTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            // The timer fires on RunLoop.main (main thread = main actor), so run
            // inline instead of spawning a Task per tick (an allocation + hop
            // 30x/second). The fast-path guard inside then runs with zero cost.
            MainActor.assumeIsolated {
                self?.refreshRawActiveInputs()
            }
        }
        if let t = rawActivePollTimer { RunLoop.main.add(t, forMode: .common) }
    }

    /// Snapshot every connected controller's current state and turn pressed
    /// buttons / deflected axes / hat directions into the serialized strings
    /// the editor uses to match binding rows. Each detected input gets a
    /// 200 ms expiry so quick taps remain visible.
    /// Who is reading the 30 Hz snapshot right now: the editor, the
    /// visualizer, the motion calibrator, or the running engine (which
    /// needs the touchpad feed this loop provides for pads macOS does not
    /// give a typed Sony class). With none of them, and no scan, the loop
    /// does nothing at all, so an idle app with a controller plugged in
    /// costs nothing. It was doing the full read thirty times a second
    /// for as long as any controller was connected.
    private var liveConsumers: Set<String> = []
    func retainLiveInput(_ reason: String) { liveConsumers.insert(reason); updateLiveInputPolling() }
    var debugLiveConsumers: [String] { liveConsumers.sorted() }
    func releaseLiveInput(_ reason: String) { liveConsumers.remove(reason); updateLiveInputPolling() }

    /// Runs the 30 Hz snapshot timer, and the DualSense report poll, only
    /// while someone reads them. The timer used to wake the main thread
    /// 30 times a second for the app's whole life, doing nothing.
    private func updateLiveInputPolling() {
        let wanted = !liveConsumers.isEmpty || isScanning
        setControllersRead(wanted, reason: "live")
        setMotionSensors(wanted)
        updateLiveSnapshotTimer()
        DualSenseSupplementService.shared.setPollingWanted(wanted, reason: "live")
        RawHIDGamepadService.shared.setDecodingWanted(wanted, reason: "live")
        setRacingWheelsWanted(Self.wheelsWantedForLive(consumers: liveConsumers, scanning: isScanning), reason: "live")
    }

    /// Whether the live snapshot holds the racing wheels. A running preset
    /// with touchpad or motion rows keeps the snapshot on ("engine") but
    /// shows no wheel; a preset that reads a wheel asks through its own
    /// reason ("read"). Held for it, a wheel no row read was taken from
    /// the game for as long as the preset ran.
    nonisolated static func wheelsWantedForLive(consumers: Set<String>, scanning: Bool) -> Bool {
        scanning || !consumers.subtracting(["engine"]).isEmpty
    }

    /// The 30 Hz snapshot timer runs while someone reads it and there is
    /// something to read: a source connected, a scan, or highlight state
    /// left to clear. With a reader and nothing connected (the preset page
    /// open with no pad) it fired 30 times a second only to take the fast
    /// path below; it stops there now and a source arriving starts it
    /// (inputSourcesChanged).
    private func updateLiveSnapshotTimer() {
        let reading = !liveConsumers.isEmpty || isScanning
        let wanted = reading && (liveSnapshotHasSource || !rawActiveExpiry.isEmpty
            || !rawActiveInputs.isEmpty || !currentStates.isEmpty)
        if wanted, rawActivePollTimer == nil {
            startRawActiveInputsPolling()
        } else if !wanted, let t = rawActivePollTimer {
            refreshRawActiveInputs()   // clears what is left, once
            t.invalidate()
            rawActivePollTimer = nil
        }
    }

    /// Something the snapshot reads: the same list as its fast path.
    private var liveSnapshotHasSource: Bool {
        var fakeActive = false
        #if DEBUG
        fakeActive = marketingFakeActive
        #endif
        return !connectedControllers.isEmpty || steamControllerSlot != nil || !rawHIDGamepadSlots.isEmpty
            || !racingWheelSlots.isEmpty || fakeActive || isScanning
    }

    private func refreshRawActiveInputs() {
        // Nobody reading: clear whatever derived state is left once, so no
        // stale highlight or snapshot survives, then do nothing.
        if liveConsumers.isEmpty, !isScanning {
            if !rawActiveExpiry.isEmpty || !rawActiveInputs.isEmpty || !currentStates.isEmpty {
                rawActiveExpiry.removeAll()
                rawActiveInputs = []
                currentStates = [:]
            }
            return
        }
        // Fast path: when no input source is connected and there is no
        // lingering highlight state or visualizer snapshot left to clear,
        // there is nothing to read or update. Skipping the whole body means
        // the 30 Hz timer costs effectively nothing on the welcome screen or
        // any time every controller is unplugged. The guard is conservative:
        // it only returns when a scan is not running and every piece of
        // derived state is already empty, so no stale highlight or snapshot
        // can be left behind.
        var fakeActive = false
        #if DEBUG
        fakeActive = marketingFakeActive
        #endif
        if connectedControllers.isEmpty,
           steamControllerSlot == nil,
           rawHIDGamepadSlots.isEmpty,
           racingWheelSlots.isEmpty,
           !fakeActive,
           !isScanning,
           rawActiveExpiry.isEmpty,
           rawActiveInputs.isEmpty,
           currentStates.isEmpty {
            // Nothing to read and nothing left to clear: the timer stops
            // until a source connects (updateLiveSnapshotTimer starts it).
            if let t = rawActivePollTimer {
                t.invalidate()
                rawActivePollTimer = nil
            }
            return
        }

        // Reuse mutable scratch containers across ticks. Previously this
        // method allocated fresh Set<String> and [Int: ControllerState]
        // every 30 Hz frame, generating ~60 collection allocations per
        // second just for the editor highlight bookkeeping.
        scratchFreshlyActive.removeAll(keepingCapacity: true)
        scratchSnapshots.removeAll(keepingCapacity: true)
        scratchScanStates.removeAll(keepingCapacity: true)

        // Real MFi controllers
        for i in connectedControllers.indices {
            guard let state = peekControllerState(at: i) else { continue }
            scratchSnapshots[i] = state
            scratchScanStates[i] = state
            accumulate(into: &scratchFreshlyActive, state: state)
            // Bridge any DualSense / DualShock 4 touchpad data the
            // GameController framework reports through to the touchpad
            // pipeline (see notes in feedTouchpadFromController).
            feedTouchpadFromController(connectedControllers[i], slot: i)
        }
        #if DEBUG
        // The marketing capture's synthetic pads (slots 0 and 1) light the
        // editor's rows the way a real pad does, so a shot can show rows
        // firing.
        if marketingFakeActive, connectedControllers.isEmpty {
            for i in 0..<marketingFakeCount {
                guard let state = peekControllerState(at: i) else { continue }
                scratchSnapshots[i] = state
                scratchScanStates[i] = state
                accumulate(into: &scratchFreshlyActive, state: state)
            }
        }
        #endif
        // Steam Controller virtual slot
        if let slot = steamControllerSlot, var state = peekControllerState(at: slot) {
            scratchSnapshots[slot] = state
            // A thumb touches a pad before it clicks or lifts: Scan leaves
            // the pad touch bits and the in-use flag out, so the D-pad, a
            // pad click or a tap is what gets bound.
            if isScanning {
                for b in [SteamControllerButton.leftPadTouch, .rightPadTouch, .stickActive] { state.buttons[b.rawValue] = nil }
                // The pads' positions jump at touchdown, before a click.
                for a in [2, 3, 6, 7] { state.axes[a] = nil }
            }
            scratchScanStates[slot] = state
            accumulate(into: &scratchFreshlyActive, state: state)
        }
        // Raw HID gamepads (8BitDo XInput, Xbox 360 wired, etc.)
        for (slot, pad) in rawHIDGamepadSlots {
            guard var state = peekControllerState(at: slot) else { continue }
            scratchSnapshots[slot] = state
            // A thumb touches the 2026 Steam Controller's stick, trackpad or
            // grip before it moves or clicks, so Scan leaves the touch
            // sensors out; they bound instead of the control meant.
            if isScanning, pad.profile?.layout == .steamController2026 {
                for b in 20...25 { state.buttons[b] = nil }
                // The trackpads' position and pressure jump at touchdown.
                for a in 6...11 { state.axes[a] = nil }
            }
            scratchScanStates[slot] = state
            accumulate(into: &scratchFreshlyActive, state: state)
        }
        // Racing wheels read through GCRacingWheel (Logitech's wheels for Xbox)
        for slot in racingWheelSlots.keys {
            guard let state = peekControllerState(at: slot) else { continue }
            scratchSnapshots[slot] = state
            scratchScanStates[slot] = state
            accumulate(into: &scratchFreshlyActive, state: state)
        }
        // A controller's re-zero button (chosen in the Motion Calibration
        // sheet) works with no preset running: a fresh press snapshots that
        // controller's resting zero. Rising edge against the previous tick.
        for i in connectedControllers.indices {
            guard let state = scratchSnapshots[i],
                  let btn = MotionCalibrationService.shared.rezeroButton(
                      forKey: MotionCalibrationService.identityKey(for: connectedControllers[i])),
                  (state.buttons[btn] ?? 0) > 0.5,
                  (currentStates[i]?.buttons[btn] ?? 0) <= 0.5 else { continue }
            rezeroMotion(slot: i)
        }

        // Regions are inputs too, and the editor lights a row from this
        // same set. Without these, touching a zone on the pad lit it in
        // the visualizer (which reads the services directly) while the
        // row for that zone sat dark, which read as the zone not working.
        accumulateRegions(into: &scratchFreshlyActive)

        // ControllerState isn't Equatable (its hat tuples can't auto-
        // derive it), so we always assign. Cost is negligible for 1-2
        // controllers at 30 Hz; copy is a single shallow Dict copy.
        let previousStates = currentStates
        currentStates = scratchSnapshots
        defer {
            // What Scan compares against next tick, and which pad held
            // each slot.
            lastScanStates = scratchScanStates
            var tokens: [Int: String] = [:]
            for slot in scratchScanStates.keys { tokens[slot] = occupantToken(forSlot: slot) ?? "" }
            lastScanTokens = tokens
        }

        // Bridge supplemental inputs into the scan flow. Some buttons -
        // notably the PS / Home button on DualSense under macOS 26's
        // Game Mode - are swallowed by Apple's framework before our
        // typed pressedChangedHandlers fire. Our raw HID supplement
        // still sees those presses and merges them into state.buttons;
        // we detect a 0→1 transition here and fire the scanCallback so
        // the binding editor's Scan button can still capture them.
        // Axis keys Scan holds back this tick; not marked active, so they
        // count as fresh once the axis really moves.
        var heldBackKeys = Set<String>()
        if !isScanning, !scanAxisFirst.isEmpty { scanAxisFirst.removeAll() }
        // An axis back near the middle is known now: its next push counts.
        for (pending, _) in scanAxisFirst {
            let parts = pending.split(separator: ":").compactMap { Int($0) }
            guard parts.count == 2 else { scanAxisFirst[pending] = nil; continue }
            if abs(scratchSnapshots[parts[0]]?.axes[parts[1]] ?? 0) < 0.5 { scanAxisFirst[pending] = nil }
        }
        if isScanning, let cb = scanCallback {
            // Find a freshly-active input that wasn't active last tick.
            // Avoid `Set.subtracting`'s new-Set allocation by looping.
            // Zones are not what Scan asks for: a stick inside a stick zone,
            // a finger in a touchpad zone or the pointer in a screen region
            // goes active in the same tick as the control itself (or before
            // it, for a zone inward of the 50 percent a stick needs), and the
            // row was bound to the zone. Zones are picked from the row's menu.
            var firedKey: String?
            // Several new in one tick (a Steam pad's D-pad edge is also its
            // pad click and a hat; a trigger crossing as a button and an
            // axis): the most specific wins, the same way every launch,
            // not the set's order. A hat, then a button (the lower number,
            // so a D-pad edge before a whole-pad click), then an axis.
            func rank(_ e: InputEvent) -> Int {
                switch e.type {
                case .hat: return 0
                case .button: return 1
                case .axis: return 2
                default: return 3
                }
            }
            // Worked out per device: merged, a control held on one stick (a
            // throttle at idle reads full) hid the same-numbered control on
            // another, which then could never be scanned.
            // From the states Scan sees (touch sensors and pad positions left
            // out), against the last tick's, per slot. A slot whose pad
            // changed (pads shifting when one connects) has nothing new this
            // tick: its held controls are not presses.
            let slots = scratchScanStates.keys.sorted()
            var nowBySlot: [Int: Set<String>] = [:]
            var prevBySlot: [Int: Set<String>] = [:]
            var samePad = Set<Int>()
            for slot in slots {
                var current = Set<String>()
                if let state = scratchScanStates[slot] { accumulate(into: &current, state: state) }
                nowBySlot[slot] = current
                // A pad new to the slot (connected this tick) has nothing new
                // either: what it holds as it arrives is not a press.
                if let before = lastScanTokens[slot], before == (occupantToken(forSlot: slot) ?? "") {
                    samePad.insert(slot)
                    var before = Set<String>()
                    if let state = lastScanStates[slot] { accumulate(into: &before, state: state) }
                    prevBySlot[slot] = before
                } else {
                    prevBySlot[slot] = current
                }
            }
            var fresh: [(key: String, event: InputEvent, slot: Int)] = []
            for slot in slots {
                for key in nowBySlot[slot] ?? [] {
                    // Already down last tick: not new, unless it is an axis
                    // Scan held back on its first value, checked again below.
                    let pendingAxis = InputEvent.parse(key).map { $0.type == .axis && scanAxisFirst["\(slot):\($0.index)"] != nil } ?? false
                    if prevBySlot[slot]?.contains(key) == true, !pendingAxis { continue }
                    // Still lingering from this pad's own last press (a
                    // bounce) is not new; held only on another pad, it is.
                    let heldElsewhere = slots.contains { $0 != slot && samePad.contains($0) && (prevBySlot[$0]?.contains(key) ?? false) }
                    if rawActiveInputs.contains(key), !heldElsewhere, !pendingAxis { continue }
                    guard let event = InputEvent.parse(key) else { continue }
                    if event.type == .touchpadRegion || event.type == .cursorRegion || event.type == .stickRegion || event.type == .screenPixel || event.type == .screenText || event.type == .voicePhrase { continue }
                    // An axis's first value since the device connected is where
                    // it rests (a pedal that reports only when moved), not a
                    // press: it scanned in the resting direction and held the row on.
                    // It counts once the axis has moved from that first value:
                    // a pedal that rests at an end stays put, a press moves on.
                    if event.type == .axis {
                        let index = event.index
                        let pending = "\(slot):\(index)"
                        let seenBefore = !samePad.contains(slot) || lastScanStates[slot]?.axes[index] != nil
                        if !seenBefore || scanAxisFirst[pending] != nil {
                            let now = scratchSnapshots[slot]?.axes[index] ?? 0
                            if let first = scanAxisFirst[pending] {
                                // Moved, and toward this key's side: a pedal
                                // leaving -1 is a press of +, not of -.
                                let toward = event.axisDirection == .negative ? first - now : now - first
                                if toward < 0.15 { heldBackKeys.insert(key); continue }
                                scanAxisFirst[pending] = nil
                            } else {
                                scanAxisFirst[pending] = now
                                heldBackKeys.insert(key)
                                continue
                            }
                        }
                    }
                    fresh.append((key, event, slot))
                }
            }
            // A Steam pad's trackpad tap or gesture comes from its touch
            // surfaces, not a slot's state: taken as before, on that pad.
            let steamSlot = steamControllerSlot
                ?? rawHIDGamepadSlots.first(where: { $0.value.profile?.layout == .steamController2026 })?.key
            // A PlayStation pad's gestures reach Scan through its own
            // callback; taken here too, every tap was delivered twice.
            let fromSteam = CACurrentMediaTime() - steamGestureAt < 1
            if fromSteam {
                for key in scratchFreshlyActive where !rawActiveInputs.contains(key) {
                    guard let event = InputEvent.parse(key), event.type == .touchpadGesture else { continue }
                    fresh.append((key, event, steamSlot ?? -1))
                }
            }
            fresh.sort { a, b in
                let ra = rank(a.event), rb = rank(b.event)
                if ra != rb { return ra < rb }
                if a.event.index != b.event.index { return a.event.index < b.event.index }
                return a.slot != b.slot ? a.slot < b.slot : a.key < b.key
            }
            firedKey = fresh.first?.key
            if let pick = fresh.first {
                // Which slot pressed it: the one where it went down this tick.
                noteScanSlot(pick.slot >= 0 ? pick.slot : nil)
                let event = pick.event
                cb(event)
            }
        }

        // Stamp expiry timestamps for everything currently pressed.
        let now = Date()
        let expiryDate = now.addingTimeInterval(rawActiveLingerSeconds)
        for key in scratchFreshlyActive where !heldBackKeys.contains(key) {
            rawActiveExpiry[key] = expiryDate
        }
        // Drop entries whose expiry has passed. Collect into a reused scratch
        // array (not a fresh `Array(rawActiveExpiry.keys)` every 30 Hz tick) to
        // avoid mutating-during-iteration UB with zero per-tick allocation.
        scratchExpiredKeys.removeAll(keepingCapacity: true)
        for (key, date) in rawActiveExpiry where date <= now {
            scratchExpiredKeys.append(key)
        }
        for key in scratchExpiredKeys {
            rawActiveExpiry.removeValue(forKey: key)
        }
        // Build the published Set only when the membership actually
        // changed. Skip the equality check on the common steady-state
        // tick where no new keys were added or expired.
        if rawActiveExpiry.count != rawActiveInputs.count
            || !rawActiveInputs.isSuperset(of: rawActiveExpiry.keys) {
            rawActiveInputs = Set(rawActiveExpiry.keys)
        }
    }

    /// Scratch containers reused by `refreshRawActiveInputs` so the
    /// 30 Hz loop doesn't allocate fresh collections on every tick.
    /// Sit at the type level next to other state so they're not
    /// re-allocated on every call.
    private var scratchFreshlyActive: Set<String> = []
    /// An axis Scan saw for the first time, and the value it first read: it
    /// counts once it moves from there (see the scan in refreshRawActiveInputs).
    private var scanAxisFirst: [String: Float] = [:]
    /// The states Scan reads (touch sensors left out), this tick and last,
    /// and which pad held each slot last tick.
    private var scratchScanStates: [Int: ControllerState] = [:]
    private var lastScanStates: [Int: ControllerState] = [:]
    private var lastScanTokens: [Int: String] = [:]
    /// Reused across 30 Hz ticks to collect expired raw-active keys without a
    /// fresh Array allocation per tick.
    private var scratchExpiredKeys: [String] = []
    private var scratchSnapshots: [Int: ControllerState] = [:]

    /// Read touchpad finger positions from a `GCDualSenseGamepad` or
    /// `GCDualShockGamepad` profile and push them into TouchpadService.
    /// No-op for any controller that doesn't expose a touchpad.
    ///
    /// macOS 14+ exposes the DualSense / DS4 touchpad through
    /// `touchpadPrimary` / `touchpadSecondary` direction pads on the
    /// typed extendedGamepad subclass. Reading them this way works
    /// even when `gamecontrollerd` has the device open exclusively.
    ///
    /// Slot is accepted for symmetry but not used yet; TouchpadService
    /// is single-instance and tracks one device's worth of state. If
    /// we ever support two touchpads simultaneously, we route by slot.
    /// Wire `valueChangedHandler` on a controller's touchpad direction
    /// pads so finger motion is pushed into TouchpadService at the
    /// controller's native HID rate (≈1000 Hz USB DualSense, ≈250 Hz
    /// Bluetooth) instead of the 30 Hz `refreshRawActiveInputs` poll.
    ///
    /// The 30 Hz poll path stays as a fallback for controllers that
    /// don't take the typed-subclass branch here (generic dpads scan in
    /// `feedTouchpadFromController`). Dual writes are safe because
    /// TouchpadService.ingestGameControllerTouchpad locks the underlying
    /// state and the latest write wins.
    #if DEBUG
    /// What the touchpad handler install saw, per slot, for the debug readout.
    var debugTouchpadInstall: [Int: String] = [:]
    #endif

    private func installTouchpadHandlers(for controller: GCController, slot: Int) {
        guard let pad = controller.extendedGamepad else {
            #if DEBUG
            debugTouchpadInstall[slot] = "no extendedGamepad"
            #endif
            return
        }

        if let ds = pad as? GCDualSenseGamepad {
            attachTouchpadHandlers(primary: ds.touchpadPrimary,
                                   secondary: ds.touchpadSecondary,
                                   button: ds.touchpadButton, controller: controller)
            #if DEBUG
            debugTouchpadInstall[slot] = "DualSense typed, handlers attached, primary handler set=\(ds.touchpadPrimary.valueChangedHandler != nil)"
            #endif
        } else if let ds4 = pad as? GCDualShockGamepad {
            attachTouchpadHandlers(primary: ds4.touchpadPrimary,
                                   secondary: ds4.touchpadSecondary,
                                   button: ds4.touchpadButton, controller: controller)
            #if DEBUG
            debugTouchpadInstall[slot] = "DualShock typed, handlers attached"
            #endif
        } else {
            #if DEBUG
            let dpads = Array(controller.physicalInputProfile.dpads.keys).sorted()
            debugTouchpadInstall[slot] = "generic \(type(of: pad)); profile dpads: \(dpads)"
            #endif
        }
    }

    /// Shared handler installer used by both the DualSense and DS4
    /// branches. Pulls the pair's latest (x, y) on every change and
    /// pushes both fingers through TouchpadService as a single
    /// transaction so a one-finger update doesn't latch finger 1 active.
    private func attachTouchpadHandlers(primary: GCControllerDirectionPad,
                                        secondary: GCControllerDirectionPad?,
                                        button: GCControllerButtonInput? = nil,
                                        controller: GCController? = nil) {
        // Capture the optional secondary outside the closure so the
        // closure body can read it without re-checking the type each
        // event. Apple guarantees these direction pad objects are
        // stable for the controller's lifetime.
        // Weak: each pad's handler holds this closure, so a strong capture of
        // the pads here was a cycle that kept them alive past a disconnect.
        let lastButton = TouchpadButtonMemory()
        let push: () -> Void = { [weak self, weak primary, weak secondary, weak button, weak controller] in
            guard let primary else { return }
            if let self, !MainActor.assumeIsolated({ self.touchpadFeedAccepted(from: controller) }) { return }
            let sec = secondary
            let p1x = primary.xAxis.value
            let p1y = primary.yAxis.value
            // GameController reports a lifted finger as exactly (0, 0) and
            // offers no separate contact flag for these pads, so a finger
            // resting at the exact center reads the same as no finger. A
            // touchpad click that starts in this very sample counts as
            // contact at dead center; a button still held from before does
            // not, since a second finger (or a late button update) kept the
            // lifted first finger stuck at the center.
            let buttonContact = button.map { $0.isPressed || $0.isTouched } ?? false
            let justClicked = buttonContact && !lastButton.down
            lastButton.down = buttonContact
            let p1Active = abs(p1x) > 0.001 || abs(p1y) > 0.001 || justClicked
            let p2x = sec?.xAxis.value ?? 0
            let p2y = sec?.yAxis.value ?? 0
            let p2Active = sec != nil && (abs(p2x) > 0.001 || abs(p2y) > 0.001)
            TouchpadService.shared.ingestGameControllerTouchpad(
                f0Active: p1Active, f0NormalizedX: p1x, f0NormalizedY: p1y,
                f1Active: p2Active, f1NormalizedX: p2x, f1NormalizedY: p2y
            )
            // The Statistics tile counts finger samples; this runs once per
            // change, on the main queue, like the other counters.
            if p1Active || p2Active { StatsService.shared.recordTouchpadEvent() }
        }
        // Off main only while nothing reads the pads (idleHandlerQueue): the
        // feed's checks are main actor work, so the change is handed over,
        // one block per change as before.
        let deliver: () -> Void = {
            if Thread.isMainThread { push() } else { DispatchQueue.main.async { push() } }
        }
        primary.valueChangedHandler = { _, _, _ in deliver() }
        secondary?.valueChangedHandler = { _, _, _ in deliver() }
        // No handler is added to the button itself: Scan replaces button
        // handlers and its teardown clears them, so the contact check rides
        // on the direction pad events above.
    }

    /// The touchpad button's state at the last sample, per pad.
    private final class TouchpadButtonMemory { var down = false }

    /// The slot whose touchpad feeds TouchpadService, set by the engine to
    /// the slot its touchpad group reads. TouchpadService tracks one
    /// surface, so with two DualSenses the second player's touches drove
    /// the first player's rows and the two pads fought over finger 0. nil
    /// (no touchpad preset running) takes every pad.
    var touchpadSourceSlot: Int? {
        didSet {
            // While a source slot was set the other pads' clicks were not
            // read, so an entry could hold a press from before. The map
            // starts over when every pad feeds the surface again.
            guard touchpadSourceSlot == nil, oldValue != nil else { return }
            touchpadClickBySlot.removeAll()
            TouchpadService.shared.setTouchpadButtonPressed(false)
        }
    }
    /// Each Sony slot's touchpad click as last read, OR'd into the tap
    /// detector while no source slot is set.
    private var touchpadClickBySlot: [Int: Bool] = [:]
    /// The clicks and their merge once a slot is no longer read.
    nonisolated static func clicksWithout(_ slot: Int, in clicks: [Int: Bool]) -> (clicks: [Int: Bool], pressed: Bool) {
        var rest = clicks
        rest[slot] = nil
        return (rest, rest.values.contains(true))
    }
    /// The slot whose Steam Controller feeds the second surface (its left
    /// pad); nil takes any.
    var touchpadSecondSourceSlot: Int?
    /// The slot whose Steam Controller feeds the Steam right-pad surface.
    var touchpadSteamSourceSlot: Int?
    /// When a Steam right pad last made a gesture, so Scan can tell its tap
    /// from a PlayStation touchpad's (both arrive under the same key).
    private(set) var steamGestureAt: CFTimeInterval = 0

    /// A slot read as a Steam Controller (either model).
    func isSteamSlot(_ slot: Int) -> Bool {
        slot == steamControllerSlot || rawHIDGamepadSlots[slot]?.profile?.layout == .steamController2026
    }

    func touchpadFeedAccepted(from controller: GCController?) -> Bool {
        // A pad switched off in the Live Visualizer feeds nothing, its
        // touchpad included.
        if let controller, let slot = connectedControllers.firstIndex(where: { $0 === controller }), isIgnored(slot: slot) { return false }
        guard let source = touchpadSourceSlot else { return true }
        guard let controller,
              let index = connectedControllers.firstIndex(where: { $0 === controller }) else { return false }
        return index == source
    }

    /// Touch-surface direction pad names per connected pad; see
    /// feedTouchpadFromController.
    private var touchDpadNames: [ObjectIdentifier: [String]] = [:]

    private func feedTouchpadFromController(_ controller: GCController, slot: Int) {
        guard let pad = controller.extendedGamepad else { return }
        guard !isIgnored(slot: slot), touchpadSourceSlot == nil || touchpadSourceSlot == slot else { return }

        // Typed subclasses (DualSense / DualShock 4) are handled by
        // `installTouchpadHandlers`'s event-driven path which runs at
        // controller-native rate. Skip them here so we don't double-
        // write and don't waste cycles re-reading them every 33 ms.
        if pad is GCDualSenseGamepad || pad is GCDualShockGamepad {
            return
        }

        var f0Active = false
        var f0X: Float = 0
        var f0Y: Float = 0
        var f1Active = false
        var f1X: Float = 0
        var f1Y: Float = 0
        var sourced = false

        // Generic fallback for any other touchpad-capable controller
        // Apple exposes via the physical input profile. Some third-
        // party gamepads and future controllers ship with a touchpad
        // surface registered under names like "Touchpad 1" / "Touch 1".
        // Walk `pad.dpads` looking for those name patterns and use
        // whichever we find. This means future hardware that exposes
        // its surface through the standard profile will Just Work
        // without us shipping a new typed subclass per device.
        // Which direction pads are touch surfaces, worked out once per pad
        // rather than lowercasing every name 30 times a second.
        let key = ObjectIdentifier(controller)
        let touchNames: [String]
        if let cached = touchDpadNames[key] {
            touchNames = cached
        } else {
            touchNames = pad.dpads.keys.filter {
                let lower = $0.lowercased()
                return lower.contains("touchpad") || lower.contains("touch ") || lower.contains("trackpad")
            }
            touchDpadNames[key] = touchNames
        }
        guard !touchNames.isEmpty else { return }
        for name in touchNames {
            guard let dpad = pad.dpads[name] else { continue }
            let lower = name.lowercased()
            let x = dpad.xAxis.value
            let y = dpad.yAxis.value
            let active = abs(x) > 0.001 || abs(y) > 0.001
            if lower.contains("2") || lower.contains("secondary") {
                f1X = x; f1Y = y; f1Active = active
            } else {
                f0X = x; f0Y = y; f0Active = active
            }
            sourced = true
        }

        guard sourced else { return }

        TouchpadService.shared.ingestGameControllerTouchpad(
            f0Active: f0Active, f0NormalizedX: f0X, f0NormalizedY: f0Y,
            f1Active: f1Active, f1NormalizedX: f1X, f1NormalizedY: f1Y
        )
    }

    // Memoized serialized input keys. accumulate() runs at 30 Hz for each
    // currently-active input; without these caches it rebuilt an InputEvent and
    // an interpolated String every tick. The key for a given (kind, index,
    // direction) never changes, so cache it on first use. Touched only on the
    // main actor (this is a @MainActor class), so plain dictionaries are safe.
    private var btnKeyCache: [Int: String] = [:]
    private var axisPosKeyCache: [Int: String] = [:]
    private var axisNegKeyCache: [Int: String] = [:]
    private var hatKeyCache: [Int: (u: String, d: String, l: String, r: String)] = [:]

    private func btnKey(_ i: Int) -> String {
        if let k = btnKeyCache[i] { return k }
        let k = InputEvent.button(i).serialized
        btnKeyCache[i] = k
        return k
    }
    private func axisKey(_ i: Int, positive: Bool) -> String {
        if positive {
            if let k = axisPosKeyCache[i] { return k }
            let k = InputEvent.axis(i, direction: .positive).serialized
            axisPosKeyCache[i] = k
            return k
        }
        if let k = axisNegKeyCache[i] { return k }
        let k = InputEvent.axis(i, direction: .negative).serialized
        axisNegKeyCache[i] = k
        return k
    }
    private func hatKeys(_ i: Int) -> (u: String, d: String, l: String, r: String) {
        if let k = hatKeyCache[i] { return k }
        let k = (InputEvent.hat(i, direction: .up).serialized,
                 InputEvent.hat(i, direction: .down).serialized,
                 InputEvent.hat(i, direction: .left).serialized,
                 InputEvent.hat(i, direction: .right).serialized)
        hatKeyCache[i] = k
        return k
    }

    /// Zones and gestures that are live right now, in the same serialized
    /// form a binding stores, so anything that highlights from
    /// `rawActiveInputs` lights up for them as well: touchpad zones and
    /// taps, stick zones, and screen regions while the cursor is sampled.
    /// Gesture rows in the open editor, with their settings, so a row lights
    /// when its gesture is made there with no preset running.
    struct LiveGesture: Hashable { var input: InputEvent; var reach: Double; var windowMs: Int; var flickMs: Int
        var invert = false }
    var liveGestures: [LiveGesture] = [] {
        didSet { if liveGestures != oldValue { liveGestureRecognizers.removeAll() } }
    }
    private var liveGestureRecognizers: [String: StickGestureRecognizer] = [:]
    struct LiveSequence: Hashable { var input: InputEvent; var windowMs: Int }
    var liveSequences: [LiveSequence] = [] {
        didSet { if liveSequences != oldValue { liveSequenceRecognizers.removeAll() } }
    }
    private var liveSequenceRecognizers: [String: ButtonSequenceRecognizer] = [:]

    /// The open editor's axis rows, so each lights at its own deadzone with
    /// no preset running (the raw set lights a stick only past half way),
    /// and at the deadzone sheet's value while it is being moved.
    struct LiveAxisRow: Hashable { var id: UUID; var index: Int; var direction: AxisDirection?; var deadzone: Float; var invert: Bool
        var fullTravel = false
        /// The region the row waits in (Options, Region), as the engine gates it.
        var onlyInRegion: UUID? = nil }
    var liveAxisRows: [LiveAxisRow] = []
    /// The editor's zone rows that take over their stick, so a direction row
    /// stays dark while the stick is inside one, as the engine runs it.
    var liveTakeoverZones: [(key: Int, id: UUID, deadzone: Double, invert: Bool, rowID: UUID, modifiers: [String])] = []

    nonisolated static func axisRowKey(_ id: UUID) -> String { "row " + id.uuidString }

    /// The editor's zone rows, lit by their own deadzone and Invert as the
    /// engine reads them (the shared zone keys use the default gate).
    struct LiveZoneRow: Hashable { var id: UUID; var key: Int; var zone: UUID; var deadzone: Double; var invert: Bool }
    var liveZoneRows: [LiveZoneRow] = []

    private func accumulateZoneRows(into set: inout Set<String>) {
        guard !liveZoneRows.isEmpty else { return }
        for row in liveZoneRows {
            guard let found = StickRegionService.shared.region(with: row.zone) else { continue }
            for (slot, state) in scratchSnapshots
            where isInside(found.region, key: row.key, slot: slot, state: state, deadzone: row.deadzone, invert: row.invert) {
                set.insert(Self.axisRowKey(row.id)); break
            }
        }
    }

    /// Whether a stick or band is inside one of its regions on this slot,
    /// read as the engine reads a region row.
    private func isInside(_ region: TouchpadRegion, key: Int, slot: Int, state: ControllerState,
                          deadzone t: Double, invert: Bool) -> Bool {
        if StickRegionService.isBandKey(key) {
            let axis = key - StickRegionService.bandKeyBase
            guard let v = state.axes[axis] else { return false }
            let oneWay = StickRegionService.axisIsOneWay(axis) || axisReadsOneWay(slot: slot, index: axis)
            var f = StickRegionService.travelFraction(axis: axis, value: v, oneWay: oneWay)
            if invert { f = 1 - f }
            if !oneWay, Double(abs(v)) < t,
               region.minY < 0.5 - t / 2 || region.maxY > 0.5 + t / 2 { return false }
            return region.maxY > region.minY && region.containsTravel(f)
        }
        var x = Double(state.axes[key == 1 ? 2 : 0] ?? 0), y = Double(state.axes[key == 1 ? 3 : 1] ?? 0)
        if invert { x = -x; y = -y }
        return hypot(x, y) >= t && region.contains(normalizedX: (x + 1) / 2, y: (y + 1) / 2)
    }

    private func accumulateAxisRows(into set: inout Set<String>) {
        accumulateZoneRows(into: &set)
        guard !liveAxisRows.isEmpty else { return }
        let preview = MappingEngine.deadzonePreview
        // Per slot, the axes a held takeover zone claims right now.
        var taken: [Int: Set<Int>] = [:]
        // The regions doing the taking, so a row gated to one still lights.
        var takenIDs: [Int: Set<UUID>] = [:]
        for (slot, state) in scratchSnapshots {
            for z in liveTakeoverZones {
                // A zone row with a second control takes over only while
                // that control is held, as the engine's pre-pass does.
                guard z.modifiers.allSatisfy(set.contains),
                      let found = StickRegionService.shared.region(with: z.id) else { continue }
                let dz = (preview?.id == z.rowID ? preview.map { Double($0.inner) } : nil) ?? z.deadzone
                if StickRegionService.isBandKey(z.key) {
                    let axis = z.key - StickRegionService.bandKeyBase
                    guard let v = state.axes[axis] else { continue }
                    let oneWay = StickRegionService.axisIsOneWay(axis) || axisReadsOneWay(slot: slot, index: axis)
                    var f = StickRegionService.travelFraction(axis: axis, value: v, oneWay: oneWay)
                    if z.invert { f = 1 - f }
                    // A two-way band reaching past the deadzone waits for a push.
                    if !oneWay, abs(Double(v)) < dz,
                       found.region.minY < 0.5 - dz / 2 || found.region.maxY > 0.5 + dz / 2 { continue }
                    if found.region.maxY > found.region.minY, found.region.containsTravel(f) {
                        taken[slot, default: []].insert(axis)
                        takenIDs[slot, default: []].insert(z.id)
                    }
                } else {
                    var x = Double(state.axes[z.key == 1 ? 2 : 0] ?? 0), y = Double(state.axes[z.key == 1 ? 3 : 1] ?? 0)
                    if z.invert { x = -x; y = -y }
                    if hypot(x, y) >= dz, found.region.contains(normalizedX: (x + 1) / 2, y: (y + 1) / 2) {
                        taken[slot, default: []].formUnion(z.key == 1 ? [2, 3] : [0, 1])
                        takenIDs[slot, default: []].insert(z.id)
                    }
                }
            }
        }
        for row in liveAxisRows {
            let t = (preview?.id == row.id ? preview?.inner : nil) ?? row.deadzone
            for (slot, state) in scratchSnapshots {
                if taken[slot]?.contains(row.index) == true,
                   !(row.onlyInRegion.map { takenIDs[slot]?.contains($0) == true } ?? false) { continue }
                guard var v = state.axes[row.index] else { continue }
                if row.invert { v = -v }
                // Rests at one end, as the engine reads it: the whole travel.
                if row.fullTravel, row.index != 4, row.index != 5,
                   !axisReadsOneWay(slot: slot, index: row.index) {
                    switch row.direction {
                    case .positive?: v = max(0, min(1, (v + 1) / 2))
                    case .negative?: v = -max(0, min(1, (1 - v) / 2))
                    case nil: break
                    }
                }
                let on: Bool
                switch row.direction {
                case .positive?: on = v > t
                case .negative?: on = v < -t
                case nil: on = abs(v) > t
                }
                // Waiting in a region on its own stick: dark outside it.
                if on, let gate = row.onlyInRegion, let found = StickRegionService.shared.region(with: gate),
                   found.stickIndex == StickRegionService.gateKey(forAxis: row.index),
                   !isInside(found.region, key: found.stickIndex, slot: slot, state: state,
                             deadzone: 0.25, invert: false) { continue }   // the engine reads the gate at the default deadzone
                if on { set.insert(Self.axisRowKey(row.id)); break }
            }
        }
    }

    private func accumulateGestures(into set: inout Set<String>) {
        guard !liveGestures.isEmpty else { return }
        let now = CACurrentMediaTime()
        for (i, g) in liveGestures.enumerated() {
            guard let steps = g.input.gestureSteps, !steps.isEmpty else { continue }
            for (slot, state) in scratchSnapshots {
                let key = "\(i)#\(slot)"
                var r = liveGestureRecognizers[key] ?? StickGestureRecognizer()
                r.reach = g.reach; r.windowMs = g.windowMs; r.maxFlickMs = g.flickMs
                var x = Double(state.axes[g.input.index == 1 ? 2 : 0] ?? 0)
                var y = Double(state.axes[g.input.index == 1 ? 3 : 1] ?? 0)
                if g.invert { x = -x; y = -y }
                if r.feed(x: x, y: y, now: now, steps: steps,
                          matches: { StickGestureRecognizer.stepMatches($0, x: $1, y: $2, stick: g.input.index == 1 ? 1 : 0) }) {
                    set.insert(g.input.serialized)
                }
                liveGestureRecognizers[key] = r
            }
        }
    }

    private func accumulateSequences(into set: inout Set<String>) {
        guard !liveSequences.isEmpty else { return }
        let now = CACurrentMediaTime()
        for (i, g) in liveSequences.enumerated() {
            guard let steps = g.input.sequenceSteps, !steps.isEmpty else { continue }
            for (slot, state) in scratchSnapshots {
                let key = "\(i)#\(slot)"
                var r = liveSequenceRecognizers[key] ?? ButtonSequenceRecognizer()
                r.windowMs = g.windowMs
                let touch = sequenceTouchCodes(slot: slot).subtracting(steps)
                if r.feed(down: ButtonSequenceRecognizer.downSet(state).subtracting(touch), now: now, steps: steps) {
                    set.insert(g.input.serialized)
                }
                liveSequenceRecognizers[key] = r
            }
        }
    }

    private func accumulateRegions(into set: inout Set<String>) {
        accumulateGestures(into: &set)
        accumulateSequences(into: &set)
        accumulateAxisRows(into: &set)
        let pad = TouchpadService.shared.snapshotRegions()
        for id in pad.pressed { set.insert(InputEvent.touchpadRegion(id).serialized) }
        for kind in TouchpadGestureKind.allCases where TouchpadService.shared.peekGesture(kind) {
            set.insert(InputEvent.touchpadGesture(kind).serialized)
        }
        // A Steam Controller's right pad, under the main surface's keys.
        let steamPad = TouchpadService.steamRight.snapshotRegions()
        for id in steamPad.pressed { set.insert(InputEvent.touchpadRegion(id).serialized) }
        for kind in TouchpadGestureKind.allCases where TouchpadService.steamRight.peekGesture(kind) {
            set.insert(InputEvent.touchpadGesture(kind).serialized)
            steamGestureAt = CACurrentMediaTime()
        }
        // A Steam Controller's left pad, under its own " s1" keys: its
        // regions and its gestures.
        for id in TouchpadService.second.snapshotRegions().pressed {
            var e = InputEvent.touchpadRegion(id)
            e.touchpadSurface = 1
            set.insert(e.serialized)
        }
        for kind in TouchpadGestureKind.allCases where TouchpadService.second.peekGesture(kind) {
            var e = InputEvent.touchpadGesture(kind)
            e.touchpadSurface = 1
            set.insert(e.serialized)
        }
        if CursorRegionService.shared.isTracking {
            // The service decides, so a region that belongs to another
            // display stays dark here exactly as it stays silent in the engine.
            for r in CursorRegionService.shared.regions
            where CursorRegionService.shared.isRegionPressed(r.id) {
                set.insert(InputEvent.cursorRegion(r.id).serialized)
            }
        }
        if ScreenPixelService.shared.isTracking {
            for w in ScreenPixelService.shared.watches where ScreenPixelService.shared.isPressed(w.id) {
                set.insert(InputEvent.screenPixel(w.id).serialized)
            }
        }
        if ScreenTextService.shared.isTracking {
            for w in ScreenTextService.shared.watches where ScreenTextService.shared.isPressed(w.id) {
                set.insert(InputEvent.screenText(w.id).serialized)
            }
        }
        if VoicePhraseService.shared.isTracking {
            for p in VoicePhraseService.shared.phrases where VoicePhraseService.shared.isPressed(p.id) {
                set.insert(InputEvent.voicePhrase(p.id).serialized)
            }
        }
        // Any connected stick counts: a zone belongs to the stick, not to a
        // particular controller, so two pads mapping the same zone both
        // light the row.
        for (stick, list) in StickRegionService.shared.regionsByStick where !list.isEmpty {
            if StickRegionService.isBandKey(stick) {
                let axis = stick - StickRegionService.bandKeyBase
                for (slot, state) in scratchSnapshots where state.axes[axis] != nil {
                    // The engine's read, rest included: a band on a two-way
                    // axis lit with the stick untouched.
                    for r in list where isInside(r, key: stick, slot: slot, state: state, deadzone: 0.25, invert: false) {
                        set.insert(InputEvent.stickRegion(stickIndex: stick, id: r.id).serialized)
                    }
                }
                continue
            }
            for state in scratchSnapshots.values {
                let x = Double(state.axes[stick * 2] ?? 0)
                let y = Double(state.axes[stick * 2 + 1] ?? 0)
                // The engine gates a zone at the row's deadzone (0.25 unless
                // set), so a zone over the center does not light at rest.
                guard hypot(x, y) >= 0.25 else { continue }
                for r in list where r.contains(normalizedX: (x + 1) / 2, y: (y + 1) / 2) {
                    set.insert(InputEvent.stickRegion(stickIndex: stick, id: r.id).serialized)
                }
            }
        }
    }

    private func accumulate(into set: inout Set<String>, state: ControllerState) {
        for (index, value) in state.buttons where value > 0.5 {
            set.insert(btnKey(index))
        }
        for (index, value) in state.axes {
            if value > rawActiveAxisThreshold {
                set.insert(axisKey(index, positive: true))
            } else if value < -rawActiveAxisThreshold {
                set.insert(axisKey(index, positive: false))
            }
        }
        for (index, hat) in state.hats {
            let keys = hatKeys(index)
            if hat.y > rawActiveHatThreshold { set.insert(keys.u) }
            if hat.y < -rawActiveHatThreshold { set.insert(keys.d) }
            if hat.x < -rawActiveHatThreshold { set.insert(keys.l) }
            if hat.x > rawActiveHatThreshold { set.insert(keys.r) }
        }
    }

    // MARK: - Steam Controller integration

    /// Poll `SteamControllerService` at 2 Hz, syncing the synthesized virtual
    /// slot index + ControllerInfo so the rest of the app (sidebar status
    /// bar, preset detail metadata, binding row) sees a Steam Controller
    /// the same way it sees any MFi gamepad.
    private func startSteamControllerWatch() {
        steamWatchTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.syncSteamControllerSlot()
            }
        }
        steamWatchTimer?.tolerance = 0.1
        if let t = steamWatchTimer { RunLoop.main.add(t, forMode: .common) }
    }

    private func syncSteamControllerSlot(announce: Bool = true) {
        let isConnected = SteamControllerService.shared.isConnected
        let desiredSlot = isConnected ? connectedControllers.count : nil

        // Same slot and its details still there: nothing to do. A refresh
        // (Refresh Controllers, Rescan Devices, waking from sleep) wipes
        // every slot's details, and returning on the slot alone left the
        // Steam Controller unlisted until it disconnected.
        // Rebuilt once its IMU starts reporting, so motion rows and the
        // visualizer's motion meters appear for it.
        if desiredSlot == steamControllerSlot,
           desiredSlot.map({ controllerDetails[$0] != nil
               && controllerDetails[$0]?.supportsMotion == SteamControllerService.shared.hasMotion }) ?? true { return }
        // The slot is changing hands: the per-slot answers go with it.
        ignoredCache.removeAll()

        // Clean up any prior virtual entry.
        // Only while the entry is still the Steam Controller's: a pad that
        // connected since may own that slot now, and its details were deleted.
        if let oldSlot = steamControllerSlot, controllerDetails[oldSlot]?.brand == .steamController,
           oldSlot >= connectedControllers.count {
            controllerDetails.removeValue(forKey: oldSlot)
            controllerNames.removeValue(forKey: oldSlot)
        }

        let steamSlotChanged = steamControllerSlot != desiredSlot
        // Statistics count the Steam Controller like any other controller.
        if steamSlotChanged {
            if desiredSlot != nil, steamControllerSlot == nil {
                StatsService.shared.controllerConnected(name: "Steam Controller")
                if announce { AccessibilityNotification.Announcement(String(localized: "\("Steam Controller") connected")).post() }
            } else if desiredSlot == nil, steamControllerSlot != nil {
                if announce { AccessibilityNotification.Announcement(String(localized: "\("Steam Controller") disconnected")).post() }
                StatsService.shared.controllerDisconnected(
                    name: "Steam Controller",
                    anyStillConnected: !connectedControllers.isEmpty || !rawHIDGamepadSlots.isEmpty
                        || !racingWheelSlots.isEmpty)
            }
        }
        // The 2015 model leaving mid-touch: a held zone key let go.
        if steamSlotChanged, desiredSlot == nil, steamControllerSlot != nil { steamTrackpadsLeft() }
        steamControllerSlot = desiredSlot
        // Raw HID pads move out of (or back into) that slot now, not on
        // their own timer half a second later, so the slot never reads the
        // Steam Controller under the raw pad's identity.
        defer { if steamSlotChanged { syncRawHIDGamepadSlots(announce: announce) } }

        if let slot = desiredSlot {
            controllerNames[slot] = "Steam Controller"
            controllerDetails[slot] = ControllerInfo(
                name: "Steam Controller",
                productCategory: "Vendor HID",
                hasExtendedGamepad: false,
                hasLight: false,
                hasBattery: false,
                batteryLevel: nil,
                batteryState: nil,
                buttonCount: 22,
                // Stick 0 and 1, right pad 2 and 3, triggers 4 and 5, left
                // pad 6 and 7. Its gyro and accelerometer reach the engine
                // once the helper has turned them on and they report. Its
                // two trackpads feed the touch surfaces, so it is a touch
                // source like the 2026 model.
                axisCount: 8,
                supportsMotion: SteamControllerService.shared.hasMotion,
                hasTouchpad: true,
                hasMicroGamepad: false,
                physicalButtonNames: SteamControllerButton.allCases.filter { $0 != .stickActive }.map(\.displayName),
                brand: .steamController
            )
        }
    }

    // MARK: - Raw HID Gamepad integration

    /// Poll `RawHIDGamepadService` at 2 Hz, allocating + reclaiming slot
    /// indices for HID gamepads the same way `syncSteamControllerSlot`
    /// does for the Steam Controller. Each detected gamepad gets a slot
    /// just past the MFi + Steam slots so existing preset slot
    /// indexes for native controllers stay stable.
    private func startRawHIDGamepadWatch() {
        // Idempotent. Stored on the instance so we don't leak timers
        // if the service is ever recreated (a previous version of
        // this method dropped the local `let timer` reference, which
        // kept polling forever in zombie service instances).
        rawHIDWatchTimer?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.syncRawHIDGamepadSlots()
                self?.rewirePressLoggersForNewElements()
            }
        }
        timer.tolerance = 0.1
        rawHIDWatchTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func syncRawHIDGamepadSlots(announce: Bool = true) {
        #if DEBUG
        // The marketing capture's synthetic raw pads own the slots meanwhile.
        if !marketingFakeRawSlots.isEmpty { return }
        #endif
        ignoredCache.removeAll()
        let attached = RawHIDGamepadService.shared.connectedGamepads
        let baseIndex = connectedControllers.count + (steamControllerSlot != nil ? 1 : 0)

        // One ordering, placed from baseIndex up: pads that already had a
        // slot keep their order, newcomers follow in attach order. The base
        // moves when an Xbox pad or a Steam Controller comes or goes, and the
        // pads move with it without gaps and without trading places. Two
        // passes rotated them: the pad below a new base went to the end, so
        // player 1's pad drove player 2's rows.
        var previousSlot: [RawHIDGamepad.ID: Int] = [:]
        for (slot, gamepad) in rawHIDGamepadSlots {
            previousSlot[gamepad.id] = min(slot, previousSlot[gamepad.id] ?? slot)
        }
        let ordered = attached.enumerated().sorted { a, b in
            let sa = previousSlot[a.element.id] ?? Int.max
            let sb = previousSlot[b.element.id] ?? Int.max
            return sa != sb ? sa < sb : a.offset < b.offset
        }.map(\.element)
        let desired = Dictionary(uniqueKeysWithValues: ordered.enumerated().map { (baseIndex + $0.offset, $0.element) })

        // Apply if changed. Equality is by slot key set + per-slot id.
        let changed = desired.count != rawHIDGamepadSlots.count
            // The object too: a GameCube port reseated within one sync gets a
            // new pad with the same id, and the slot kept reading the old one.
            || desired.contains(where: { rawHIDGamepadSlots[$0.key]?.id != $0.value.id || rawHIDGamepadSlots[$0.key] !== $0.value })
        if changed {
            // Detach controller info for slots that are no longer used.
            let removedSlots = Set(rawHIDGamepadSlots.keys).subtracting(desired.keys)
            // A 2026 Steam Controller that fed the touchpad and left: its
            // last touch would keep a Touchpad Zone key held.
            let desiredIDs = Set(desired.values.map(\.id))
            if rawHIDGamepadSlots.values.contains(where: { $0.profile?.layout == .steamController2026 && !desiredIDs.contains($0.id) }) {
                steamTrackpadsLeft()
            }
            for slot in removedSlots where controllerDetails[slot]?.productCategory == "Raw HID"
                && slot >= connectedControllers.count && slot != steamControllerSlot {
                controllerDetails.removeValue(forKey: slot)
                controllerNames.removeValue(forKey: slot)
            }
            // Statistics count pads read directly too.
            let oldIDs = Set(rawHIDGamepadSlots.values.map(\.id))
            for pad in desired.values where !oldIDs.contains(pad.id) {
                StatsService.shared.controllerConnected(name: pad.displayName)
                // Spoken like a Game Controller pad's arrival.
                if announce { AccessibilityNotification.Announcement(String(localized: "\(pad.displayName) connected")).post() }
            }
            for pad in rawHIDGamepadSlots.values where !desiredIDs.contains(pad.id) {
                if announce { AccessibilityNotification.Announcement(String(localized: "\(pad.displayName) disconnected")).post() }
                StatsService.shared.controllerDisconnected(
                    name: pad.displayName,
                    anyStillConnected: !connectedControllers.isEmpty || !desired.isEmpty || steamControllerSlot != nil
                        || !racingWheelSlots.isEmpty)
            }
            rawHIDGamepadSlots = desired
        }

        // Publish controller info for each active slot so the rest of the app
        // sees these gamepads like any other controller. This also runs when
        // the slot map did NOT change but the metadata is missing, because
        // refreshControllers wipes controllerNames/controllerDetails on every
        // MFi hot-plug and only repopulates the MFi slots; republishing here
        // keeps an unrelated MFi change from stranding the raw-HID slots without
        // metadata. The per-slot guard skips the writes in steady state (already
        // published, unchanged) so there is no spurious @Published churn.
        // A 2026 Steam Controller's battery is republished when it changes.
        func batteryStale(_ slot: Int, _ gamepad: RawHIDGamepad) -> Bool {
            guard let b = gamepad.battery, let info = controllerDetails[slot],
                  !info.name.hasSuffix("(Tutorial)") else { return false }
            return info.batteryLevel != Float(b.level) / 100
                || info.batteryState != b.state
        }
        for (slot, gamepad) in rawHIDGamepadSlots where changed || controllerDetails[slot] == nil || batteryStale(slot, gamepad) {
            let steam2026 = gamepad.profile?.layout == .steamController2026
            let battery = gamepad.battery
            let names = gamepad.profile?.physicalButtonNames
                ?? ControllerProfileDatabase.xinputButtonNames
            // A Stream Deck's names start with 22 gamepad placeholders before
            // its keys; it has its keys (and a Plus its dials and touch strip)
            // and no gamepad.
            var streamDeckKeys: Int?
            if case .streamDeck(let format)? = gamepad.profile?.layout { streamDeckKeys = format.controls }
            controllerNames[slot] = gamepad.displayName
            controllerDetails[slot] = ControllerInfo(
                name: gamepad.displayName,
                productCategory: "Raw HID",
                hasExtendedGamepad: streamDeckKeys == nil,
                hasLight: false,
                hasBattery: battery != nil,
                batteryLevel: battery.map { Float($0.level) / 100 },
                batteryState: battery.map(\.state),
                // How many buttons a descriptor pad has, not its highest number
                // (they are not in a row) and counting array buttons.
                buttonCount: streamDeckKeys ?? {
                    if case .generic(let generic)? = gamepad.profile?.layout, generic.extended != nil {
                        return Set(HIDExtendedLayoutRegistry.extended(for: generic).buttonIndices).count
                    }
                    return names.count
                }(),
                axisCount: Self.rawHIDAxisCount(gamepad),
                // The 2026 Steam Controller and the Switch 2 controllers
                // carry an IMU in their reports (report 0x05 for Nintendo's).
                supportsMotion: steam2026 || RawHIDGamepadService.isSwitch2Layout(gamepad.profile?.layout),
                hasTouchpad: steam2026,
                hasMicroGamepad: false,
                physicalButtonNames: names,
                // The Switch 2 Pro Controller is lettered and laid out like
                // the Switch Pro Controller, so it is named and drawn as one.
                // Other pads read directly take their brand from their name,
                // so a HORIPAD for Switch gets Nintendo letters and a
                // DualShock 3 PlayStation symbols, with Nintendo's vendor ID
                // as the fallback; it showed "Unknown" for every one.
                // GameCube pads number their buttons their own way: as a
                // Switch Pro the Smart Preset Maker put its rows on the wrong
                // buttons, so they are no brand it builds for.
                brand: steam2026 ? .steamController
                    : gamepad.profile?.layout == .switch2GameCube
                        || gamepad.profile?.identifier.hasPrefix("nintendo-gamecube-adapter") == true ? .unknown
                    : gamepad.profile?.layout == .switch2Pro ? .switchPro
                    : gamepad.profile?.layout == .switch2JoyConLeft ? .joyConLeft
                    : gamepad.profile?.layout == .switch2JoyConRight ? .joyConRight
                    : (ControllerTypeDetector.brand(fromName: "\(gamepad.manufacturer ?? "") \(gamepad.productName)",
                                                   vendorID: gamepad.vendorID)
                        ?? (gamepad.vendorID == 0x057E ? .switchPro
                            : gamepad.vendorID == 0x054C ? .dualShock4 : .unknown)),
                stickAxisCount: Self.rawHIDStickAxisCount(gamepad),
                triggerCount: Self.rawHIDTriggerCount(gamepad),
                extraAxisCount: steam2026 ? 6 : (Self.rawHIDAxisIndices(gamepad)?.filter { $0 >= 6 }.count ?? 0)
            )
        }
        // Racing wheels sit after the raw pads, so they move when the raw
        // pads do, in the same pass.
        syncRacingWheelSlots(announce: announce)
    }

    // MARK: - Racing wheels (GCRacingWheel)

    /// GameController lists Logitech's wheels for Xbox (G920, G923 for
    /// Xbox) as GCRacingWheel, never as a GCController. Their connect and
    /// disconnect notifications resync the slots at once; the raw HID
    /// watch's 2 Hz sync keeps them in place as other pads come and go.
    private func startRacingWheelWatch() {
        #if DEBUG
        // A test run never touches the Mac's own devices.
        if TestCapture.inTestRun { return }
        #endif
        guard !racingWheelWatchStarted else { return }
        racingWheelWatchStarted = true
        for name in [Notification.Name.GCRacingWheelDidConnect, .GCRacingWheelDidDisconnect] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                // The wheel is looked up again on the main actor from
                // connectedRacingWheels, so nothing from the notification
                // crosses over.
                Task { @MainActor in self?.syncRacingWheelSlots() }
            }
        }
        syncRacingWheelSlots(announce: false)
    }

    /// Whether the Mac's racing wheels may be read: never in a test run.
    private var readsRealRacingWheels: Bool {
        #if DEBUG
        if TestCapture.inTestRun { return false }
        #endif
        return racingWheelWatchStarted
    }

    private func syncRacingWheelSlots(announce: Bool = true) {
        #if DEBUG
        // The marketing capture's synthetic raw pads own the slots meanwhile.
        if !marketingFakeRawSlots.isEmpty { return }
        #endif
        ignoredCache.removeAll()
        let present = readsRealRacingWheels ? Array(GCRacingWheel.connectedRacingWheels).filter { !$0.isSnapshot } : []
        let presentIDs = Set(present.map(ObjectIdentifier.init))
        racingWheels.removeAll { !presentIDs.contains(ObjectIdentifier($0.wheel)) }
        // Newcomers after the wheels already here, by name when several
        // arrive at once (the set has no order).
        let known = Set(racingWheels.map { ObjectIdentifier($0.wheel) })
        for wheel in present.filter({ !known.contains(ObjectIdentifier($0)) })
            .sorted(by: { ($0.vendorName ?? "") < ($1.vendorName ?? "") }) {
            nextConnectionSerial += 1
            racingWheels.append(RacingWheelEntry(wheel: wheel, serial: nextConnectionSerial))
        }

        // A wheel is read only while acquired, and acquired only while
        // something reads it; otherwise it is let go, so a game can have it.
        let now = CACurrentMediaTime()
        // A preset that stopped reading the wheel (stopped, or switched to
        // one that does not) lets it go.
        if racingWheelReaders.contains("read"), now - racingWheelLastRead > 2 { racingWheelReaders.remove("read") }
        let wanted = !racingWheelReaders.isEmpty
        if !wanted {
            for i in racingWheels.indices {
                if racingWheels[i].wheel.isAcquired { racingWheels[i].wheel.relinquishDevice() }
                racingWheels[i].nextAcquireAt = 0
                racingWheels[i].loggedFailure = false
            }
        }
        for i in racingWheels.indices where wanted && !racingWheels[i].wheel.isAcquired && now >= racingWheels[i].nextAcquireAt {
            let wheel = racingWheels[i].wheel
            let name = wheel.vendorName ?? Self.racingWheelFallbackName
            do {
                try wheel.acquireDevice()
                racingWheels[i].loggedFailure = false
                if !racingWheels[i].loggedRead {
                    racingWheels[i].loggedRead = true
                    ActivityLog.shared.info("Controllers", "\(name) is read through macOS racing wheel support")
                }
            } catch {
                racingWheels[i].nextAcquireAt = now + 5
                if !racingWheels[i].loggedFailure {
                    racingWheels[i].loggedFailure = true
                    ActivityLog.shared.warning("Controllers", "\(name) could not be opened: \(error.localizedDescription). Another app may be using it; trying again every few seconds")
                }
            }
        }
        var namesLearned = false
        for i in racingWheels.indices where racingWheels[i].wheel.isAcquired && racingWheels[i].buttonIndex.isEmpty {
            namesLearned = true
            let buttons = Self.racingWheelButtonElements(racingWheels[i].wheel.wheelInput)
            let index = Self.racingWheelButtonIndices(buttons.map(\.name))
            racingWheels[i].buttonIndex = index
            racingWheels[i].buttonNames = buttons.compactMap { b in index[b.name].map { ($0, b.label) } }
                .sorted { $0.index < $1.index }
        }

        // Every wheel macOS lists keeps its slot, held or not, so presets
        // and the editor see it while it is let go.
        let reading = racingWheels
        let baseIndex = max(connectedControllers.count + (steamControllerSlot != nil ? 1 : 0),
                            (rawHIDGamepadSlots.keys.max() ?? -1) + 1)
        let desired = Dictionary(uniqueKeysWithValues: reading.enumerated().map { (baseIndex + $0.offset, $0.element.wheel) })
        let changed = desired.count != racingWheelSlots.count
            || desired.contains(where: { racingWheelSlots[$0.key] !== $0.value })
        if changed {
            // Only a slot still holding a wheel's details: a raw pad that
            // moved into it has written its own.
            for slot in Set(racingWheelSlots.keys).subtracting(desired.keys)
            where controllerDetails[slot]?.productCategory == Self.racingWheelCategory
                && slot >= connectedControllers.count && slot != steamControllerSlot && rawHIDGamepadSlots[slot] == nil {
                controllerDetails.removeValue(forKey: slot)
                controllerNames.removeValue(forKey: slot)
            }
            let oldIDs = Set(racingWheelSlots.values.map(ObjectIdentifier.init))
            let newIDs = Set(desired.values.map(ObjectIdentifier.init))
            for wheel in desired.values where !oldIDs.contains(ObjectIdentifier(wheel)) {
                let name = wheel.vendorName ?? Self.racingWheelFallbackName
                StatsService.shared.controllerConnected(name: name)
                if announce { AccessibilityNotification.Announcement(String(localized: "\(name) connected")).post() }
                // A turn, pedal or press wakes the engine's resting poll, as a
                // GameController pad's change handler does. Read nothing here:
                // the poll reads the wheel itself.
                let source = ObjectIdentifier(wheel)
                wheel.wheelInput.elementValueDidChangeHandler = { _, _ in DirectPadActivity.shared.noteChange(source) }
            }
            for wheel in racingWheelSlots.values where !newIDs.contains(ObjectIdentifier(wheel)) {
                let name = wheel.vendorName ?? Self.racingWheelFallbackName
                if announce { AccessibilityNotification.Announcement(String(localized: "\(name) disconnected")).post() }
                StatsService.shared.controllerDisconnected(
                    name: name,
                    anyStillConnected: !connectedControllers.isEmpty || !rawHIDGamepadSlots.isEmpty
                        || steamControllerSlot != nil || !desired.isEmpty)
            }
            racingWheelSlots = desired
            // The Devices menu stops listing these wheels as unreadable.
            HIDDeviceRegistry.shared.setRacingWheelsRead(desired.count)
        }

        // Published like a raw pad's details, and again after a refresh
        // wiped them.
        for (slot, wheel) in racingWheelSlots where changed || namesLearned || controllerDetails[slot] == nil {
            let input = wheel.wheelInput
            let names = racingWheelButtons(forSlot: slot)
            let name = wheel.vendorName ?? Self.racingWheelFallbackName
            controllerNames[slot] = name
            controllerDetails[slot] = ControllerInfo(
                name: name,
                productCategory: Self.racingWheelCategory,
                hasExtendedGamepad: false,
                hasLight: false,
                hasBattery: false,
                batteryLevel: nil,
                batteryState: nil,
                // The buttons it has, as the editor lists them, not the
                // highest number (the Xbox button is 24).
                buttonCount: names.count,
                // Steering 0, clutch 1, brake 4, gas 5, as LogitechWheel
                // puts every Logitech wheel read raw.
                axisCount: input.clutchPedal != nil || input.brakePedal != nil || input.acceleratorPedal != nil ? 6 : 1,
                supportsMotion: false,
                hasTouchpad: false,
                hasMicroGamepad: false,
                physicalButtonNames: names.map(\.name),
                brand: .unknown,
                // The axes it has: steering and clutch, brake and gas.
                stickAxisCount: 1 + (input.clutchPedal != nil ? 1 : 0),
                triggerCount: (input.brakePedal != nil ? 1 : 0) + (input.acceleratorPedal != nil ? 1 : 0),
                extraAxisCount: 0
            )
        }
    }

    /// The product category a racing wheel's details carry.
    static let racingWheelCategory = "Racing Wheel"

    /// Each racing wheel read through macOS racing wheel support, in slot
    /// order, by the name the device menus give it.
    var racingWheelNames: [(slot: Int, name: String)] {
        racingWheelSlots.keys.sorted().map { slot in
            (slot, racingWheelSlots[slot]?.vendorName ?? controllerDetails[slot]?.name ?? Self.racingWheelFallbackName)
        }
    }

    /// The buttons of a racing wheel in a slot, numbered, with the names the
    /// wheel gives them: for the editor's rows.
    func racingWheelButtons(forSlot slot: Int) -> [(index: Int, name: String)] {
        guard let wheel = racingWheelSlots[slot] else { return [] }
        var out = racingWheels.first { $0.wheel === wheel }?.buttonNames ?? []
        // A pattern shifter's gears sit on buttons 12 to 17 and reverse on
        // 18, read and heard by Scan, so the editor lists them too.
        if wheel.wheelInput.shifter?.patternInput != nil {
            for g in 1...6 { out.append((Self.racingWheelFirstGearButton + g - 1, String(localized: "Gear \(g)"))) }
            out.append((Self.racingWheelReverseButton, String(localized: "Reverse")))
        }
        return out
    }

    /// Whether the racing wheel in a slot has a pedal of each kind, and a
    /// D-pad, for the editor's rows.
    func racingWheelControls(forSlot slot: Int) -> (gas: Bool, brake: Bool, clutch: Bool, dpad: Bool)? {
        guard let input = racingWheelSlots[slot]?.wheelInput else { return nil }
        return (input.acceleratorPedal != nil, input.brakePedal != nil, input.clutchPedal != nil,
                !input.dpads.isEmpty)
    }

    /// The wheel's buttons, pedals left out (they are buttons to
    /// GameController but axes here), each with the name it is numbered by
    /// and the name shown for it.
    private static func racingWheelButtonElements(_ input: GCRacingWheelInput) -> [(element: any GCButtonElement, name: String, label: String)] {
        let pedals: [AnyObject] = [input.acceleratorPedal, input.brakePedal, input.clutchPedal].compactMap { $0 as AnyObject? }
        // By name too, in case GameController hands the pedals back as
        // other objects in the button list.
        var out: [(element: any GCButtonElement, name: String, label: String)] = []
        for element in input.buttons where !pedals.contains(where: { $0 === (element as AnyObject) })
            && !element.aliases.contains(where: { $0.localizedCaseInsensitiveContains("pedal") }) {
            // The name the numbering knows, else the first alias in order,
            // so the same wheel gets the same name every time.
            let aliases = element.aliases.sorted()
            guard let name = aliases.first(where: { racingWheelKnownButtons[$0] != nil }) ?? aliases.first ?? element.localizedName
            else { continue }
            out.append((element, name, element.localizedName ?? name))
        }
        return out
    }

    /// The live state of a racing wheel, numbered as `racingWheelState`.
    private func readRacingWheel(_ wheel: GCRacingWheel) -> ControllerState {
        guard wheel.isAcquired else { return ControllerState() }
        let input = wheel.wheelInput
        var reading = RacingWheelReading()
        reading.angle = input.wheel.absoluteInput?.value ?? 0
        reading.maximumDegreesOfRotation = input.wheel.maximumDegreesOfRotation
        reading.accelerator = input.acceleratorPedal?.pressedInput.value
        reading.brake = input.brakePedal?.pressedInput.value
        reading.clutch = input.clutchPedal?.pressedInput.value
        if let dpad = input.dpads.first {
            reading.hat = (x: dpad.xAxis.value, y: dpad.yAxis.value)
        }
        for b in Self.racingWheelButtonElements(input) {
            reading.buttons[b.name] = b.element.pressedInput.value
        }
        // A pattern shifter only; a sequential one reports a change, not a
        // position, and is not read yet.
        if let pattern = input.shifter?.patternInput { reading.gear = pattern.position }
        let index = racingWheels.first { $0.wheel === wheel }?.buttonIndex
            ?? Self.racingWheelButtonIndices(Array(reading.buttons.keys))
        return Self.racingWheelState(reading, buttonIndex: index)
    }

    /// What a racing wheel reports at one moment, as plain values, so the
    /// mapping to a ControllerState can be checked without a wheel.
    struct RacingWheelReading {
        /// Degrees from center, as GCSteeringWheelElement reports it.
        var angle: Float = 0
        /// How far the wheel turns lock to lock, in degrees.
        var maximumDegreesOfRotation: Float = 900
        /// Each pedal 0 released to 1 floored; nil for a pedal not there.
        var accelerator: Float?
        var brake: Float?
        var clutch: Float?
        /// The D-pad, up positive; nil without one.
        var hat: (x: Float, y: Float)?
        /// Each button's value, 0 to 1, by the name it is numbered by.
        var buttons: [String: Float] = [:]
        /// A pattern shifter's position: -1 reverse, 0 neutral, 1 and up
        /// the gears. nil without a pattern shifter.
        var gear: Int?
    }

    /// The G29's button numbers (see Layout+LogitechG29) for the Xbox
    /// wheel's buttons that sit where a G29 button does, so a preset made
    /// for the PlayStation and PC G29 or G923 works on the Xbox wheels: A
    /// where Cross is, X where Square is, B where Circle is, Y where
    /// Triangle is, View and Menu where Share and Options are, the stick
    /// buttons where L3 and R3 are, the Xbox button where PS is.
    nonisolated static let racingWheelKnownButtons: [String: Int] = [
        "Button A": 0, "Button X": 1, "Button B": 2, "Button Y": 3,
        "Right Paddle": 4, "Left Paddle": 5,
        "Right Shoulder": 6, "Left Shoulder": 7,
        "Button Options": 8, "Button Menu": 9,
        "Right Thumbstick Button": 10, "Left Thumbstick Button": 11,
        "Button Home": 24,
    ]
    /// The G29 numbers its shifter's gears 1 to 6 on buttons 12 to 17 and
    /// reverse on 18; the Xbox wheels' gears go to the same buttons.
    nonisolated static let racingWheelFirstGearButton = 12
    nonisolated static let racingWheelReverseButton = 18
    /// Buttons the G29 has no place for are numbered after its 25, in name
    /// order, so the same wheel numbers them the same way every time.
    nonisolated static let racingWheelFirstExtraButton = 25

    /// Each button name to its number: the G29's number where the button has
    /// one there, else the next number from 25 in sorted name order. A name
    /// whose G29 number is already taken counts as an extra. D-pad
    /// directions are left out: the D-pad is hat 0.
    nonisolated static func racingWheelButtonIndices(_ names: [String]) -> [String: Int] {
        var out: [String: Int] = [:]
        var taken = Set<Int>()
        var next = racingWheelFirstExtraButton
        let sorted = Set(names).filter { !$0.hasPrefix("Direction Pad") }.sorted()
        for name in sorted {
            if let index = racingWheelKnownButtons[name], !taken.contains(index) {
                out[name] = index
                taken.insert(index)
            }
        }
        for name in sorted where out[name] == nil {
            out[name] = next
            next += 1
        }
        return out
    }

    /// A racing wheel's reading on the plan LogitechWheel.normalize gives
    /// every Logitech wheel read raw: steering on axis 0 (-1 full left, 1
    /// full right, the angle over half the rotation range), clutch on axis 1,
    /// brake on axis 4, gas on axis 5 (each 0 released, 1 floored), the
    /// D-pad on hat 0, the buttons by `buttonIndex`, and a pattern
    /// shifter's gear on the G29's gear buttons.
    nonisolated static func racingWheelState(_ reading: RacingWheelReading, buttonIndex: [String: Int]) -> ControllerState {
        func unit(_ v: Float) -> Float { v.isFinite ? min(max(v, 0), 1) : 0 }
        var state = ControllerState()
        // A wheel that reports no range is taken as 900 degrees, the range
        // of every wheel GCRacingWheel reads.
        let range = reading.maximumDegreesOfRotation.isFinite && reading.maximumDegreesOfRotation > 0
            ? reading.maximumDegreesOfRotation : 900
        let steering = reading.angle / (range / 2)
        state.axes[0] = steering.isFinite ? min(max(steering, -1), 1) : 0
        if let clutch = reading.clutch { state.axes[1] = unit(clutch) }
        if let brake = reading.brake { state.axes[4] = unit(brake) }
        if let gas = reading.accelerator { state.axes[5] = unit(gas) }
        if let hat = reading.hat { state.hats[0] = hat }
        for (name, value) in reading.buttons {
            guard let index = buttonIndex[name] else { continue }
            state.buttons[index] = max(state.buttons[index] ?? 0, unit(value))
        }
        // Every gear button reads, 0 or 1, while a shifter is there, so
        // a gear let go of reads released.
        if let gear = reading.gear {
            for g in 1...6 { state.buttons[racingWheelFirstGearButton + g - 1] = gear == g ? 1 : 0 }
            state.buttons[racingWheelReverseButton] = gear < 0 ? 1 : 0
        }
        return state
    }

    /// The family the controller in a slot names its buttons in (see
    /// ButtonNames), from what reads it: the Steam Controllers and the
    /// GameCube controllers by their decoder, everything else by brand.
    /// nil for an empty slot or a pad printed either way.
    func namingFamily(forSlot slot: Int) -> FaceLetters? {
        if slot == steamControllerSlot { return .steamController }
        if let profile = rawHIDGamepadSlots[slot]?.profile {
            if profile.layout == .steamController2026 { return .steamController2026 }
            if profile.layout == .switch2GameCube || profile.identifier.hasPrefix("nintendo-gamecube-adapter") {
                return .gameCube
            }
        }
        // The other raw decoders say which family printed the pad: a
        // DualShock 3 or a PS4 class stick has no brand rule of its own.
        if let layout = rawHIDGamepadSlots[slot]?.profile?.layout {
            switch layout {
            case .dualShock3, .dualShock4, .dualSenseAlt: return .playstation
            case .xinput, .xboxBluetooth, .eightBitDo: return .xbox
            case .switch2Pro, .switch2JoyConLeft, .switch2JoyConRight: return .nintendo
            default: break
            }
        }
        guard let brand = controllerDetails[slot]?.brand else { return nil }
        return ButtonNames.family(forBrand: brand)
    }

    /// Where the pad in a slot differs from its family's names: a
    /// DualShock 4's Share, a DualShock 3's Select and Start.
    func modelNames(forSlot slot: Int) -> ButtonNames.ModelNames {
        let ds3 = rawHIDGamepadSlots[slot]?.profile?.layout == .dualShock3
        let byBrand = ButtonNames.ModelNames.of(brand: controllerDetails[slot]?.brand, dualShock3: ds3)
        guard byBrand == .none else { return byBrand }
        // The recognized model's own names and missing buttons (an Xbox One
        // has no Share, a Series pad no paddles), from its layout.
        // A racing wheel's drawing is experimental, hidden in a Release
        // build; its button names must not depend on whether it is drawn,
        // or its X and B read swapped and its paddles as LB and RB.
        let layout = racingWheelSlots[slot] != nil
            ? ControllerLayoutResolver.cachedMatchIncludingHidden(service: self, slot: slot).flatMap(ControllerLayoutCatalog.anyLayout)
            : ControllerLayoutResolver.cachedMatch(service: self, slot: slot)
        return layout?.modelNames(on: ControllerLayoutResolver.readPath(service: self, slot: slot)) ?? .none
    }

    /// The family and model names a slot's rows are shown with, for a
    /// preset's Buttons choice: the one rule every surface uses (see
    /// ButtonNames.resolve).
    func naming(forSlot slot: Int, presetFamily: FaceLetters?) -> (family: FaceLetters?, model: ButtonNames.ModelNames) {
        let device = namingFamily(forSlot: slot)
        let connected = controllerDetails[slot] != nil || rawHIDGamepadSlots[slot] != nil
        let family = ButtonNames.resolve(preset: presetFamily, device: device, connected: connected)
        return (family, family == device ? modelNames(forSlot: slot) : .none)
    }

    /// What a preset remembers about the device in a slot: vendor and
    /// product plus a salted hash of the serial when the device gives one
    /// (raw HID pads), or the GameController name and category plus a hash
    /// of the unit's serial or unique ID. Never the raw serial, which is
    /// often the Bluetooth address. nil for an empty slot.
    func deviceFingerprint(forSlot slot: Int) -> String? {
        if let gamepad = rawHIDGamepadSlots[slot] {
            guard let device = gamepad.device, var key = HIDDeviceRegistry.rememberKey(for: device) else { return nil }
            // GameCube adapter ports share one USB device.
            if let id = gamepad.profile?.identifier, id.hasPrefix("nintendo-gamecube-adapter-port") {
                key += "/" + id.replacingOccurrences(of: "nintendo-gamecube-adapter-", with: "")
            }
            // So do the players of a two-player adapter: switching one off
            // switched off both.
            if let id = gamepad.profile?.identifier, let range = id.range(of: "-player", options: .backwards) {
                key += "/" + String(id[id.index(after: range.lowerBound)...])
            }
            return "hid:" + key
        }
        if slot == steamControllerSlot { return "steam" }
        if let wheel = racingWheelSlots[slot] { return "wheel:" + (wheel.vendorName ?? "") }
        guard slot < connectedControllers.count else { return nil }
        let controller = connectedControllers[slot]
        var key = "gc:" + MotionCalibrationService.baseKey(for: controller)
        if let identity = SonyPadIdentity.of(controller: controller) {
            if let unique = identity.uniqueID, !unique.isEmpty { key += "#" + DeviceSerial.hashed(unique) }
            else if let serial = identity.serial, !serial.isEmpty { key += "#" + DeviceSerial.hashed(serial) }
        }
        return key
    }

    /// The object in a slot right now, for noticing a different controller
    /// taking the slot. Changes on every reconnect; never persisted.
    func occupantToken(forSlot slot: Int) -> String? {
        if let gamepad = rawHIDGamepadSlots[slot] { return "hid:\(gamepad.id)" }
        if slot == steamControllerSlot { return "steam" }
        if let wheel = racingWheelSlots[slot], let entry = racingWheels.first(where: { $0.wheel === wheel }) {
            return "wheel:\(entry.serial)"
        }
        guard slot < connectedControllers.count else { return nil }
        return "gc:\(connectionSerial(for: connectedControllers[slot]))"
    }

    /// A number per controller object, new for each connection. The
    /// object's address alone was the token, and a pad that connects into
    /// the memory a gone one freed can get the same address, so the swap
    /// went unnoticed. The weak reference tells a reused address apart.
    private final class WeakController {
        weak var controller: GCController?
        init(_ controller: GCController) { self.controller = controller }
    }
    private var connectionSerials: [ObjectIdentifier: (ref: WeakController, serial: Int)] = [:]
    private var nextConnectionSerial = 0
    private func connectionSerial(for controller: GCController) -> Int {
        let id = ObjectIdentifier(controller)
        if let entry = connectionSerials[id], entry.ref.controller === controller { return entry.serial }
        nextConnectionSerial += 1
        connectionSerials[id] = (WeakController(controller), nextConnectionSerial)
        return nextConnectionSerial
    }

    /// The axis slots a descriptor-built layout fills, from its full decode
    /// plan, or nil for a layout without one. The legacy fields count only
    /// the primary report's sticks and triggers: they missed axes 6 and up,
    /// and a pad with one trigger on slot 5 alone counted as having 4.
    static func rawHIDAxisIndices(_ gamepad: RawHIDGamepad) -> Set<Int>? {
        guard case .generic(let g)? = gamepad.profile?.layout, let plan = g.extended else { return nil }
        return Set(plan.reports.flatMap { $0.axes.map(\.index) })
    }

    /// How many axis indices a raw HID pad actually publishes. The fixed
    /// layouts (XInput, DualShock 3, Switch 2 Pro) always fill 0-5. A layout
    /// built from the HID descriptor fills one index per stick axis it found
    /// and puts triggers at 4 and up, so a four-axis pad with no triggers
    /// reports 4 instead of claiming triggers it does not have. Unknown
    /// layouts keep the old 6.
    static func rawHIDAxisCount(_ gamepad: RawHIDGamepad) -> Int {
        if let indices = rawHIDAxisIndices(gamepad) { return (indices.max() ?? -1) + 1 }
        guard let layout = gamepad.profile?.layout else { return 6 }
        switch layout {
        case .generic(let g):
            let triggerTop = g.triggerByteOffsets.isEmpty ? 0 : 4 + g.triggerByteOffsets.count
            return max(g.axisByteOffsets.count, triggerTop)
        case .streamDeck:
            return 0
        case .steamController2026:
            return 12
        default:
            return 6
        }
    }

    /// Stick axes a raw HID pad has (indices 0-3). Fixed layouts have both sticks.
    static func rawHIDStickAxisCount(_ gamepad: RawHIDGamepad) -> Int {
        if let indices = rawHIDAxisIndices(gamepad) { return indices.filter { $0 < 4 }.count }
        if case .generic(let g)? = gamepad.profile?.layout { return min(g.axisByteOffsets.count, 4) }
        if case .streamDeck? = gamepad.profile?.layout { return 0 }
        return 4
    }

    /// Analog triggers a raw HID pad has (indices 4 and 5).
    static func rawHIDTriggerCount(_ gamepad: RawHIDGamepad) -> Int {
        if let indices = rawHIDAxisIndices(gamepad) { return indices.filter { $0 == 4 || $0 == 5 }.count }
        if case .generic(let g)? = gamepad.profile?.layout { return min(g.triggerByteOffsets.count, 2) }
        if case .streamDeck? = gamepad.profile?.layout { return 0 }
        return 2
    }

    private func extractButtonIndex(from name: String) -> Int {
        // Try to parse "Button 0", "Button A", etc.
        let digits = name.filter { $0.isNumber }
        return Int(digits) ?? 0
    }

    /// A stable index for each axis of a profile-only controller: the
    /// standard sticks and triggers where the name says so, a number in the
    /// name where there is one, and the rest from 6 up in name order. Every
    /// axis without a digit in its name used to land on axis 0, on top of
    /// the left stick and of each other.
    nonisolated static func profileAxisIndices(_ names: [String]) -> [String: Int] {
        // Read every poll, so the map is built once per set of names.
        let cacheKey = names.sorted().joined(separator: "\u{1}")
        axisIndexCacheLock.lock()
        if let hit = axisIndexCache[cacheKey] { axisIndexCacheLock.unlock(); return hit }
        axisIndexCacheLock.unlock()
        // A solo Joy-Con's stick is its direction pad: on 0 and 1, like a
        // left stick, so a 1.5 row scanned on it (always axis 0 then) still
        // fires for left and right, unless a real left stick has them.
        let known: [String: Int] = [
            "Left Thumbstick X Axis": 0, "Left Thumbstick Y Axis": 1,
            "Right Thumbstick X Axis": 2, "Right Thumbstick Y Axis": 3,
            "Left Trigger": 4, "Right Trigger": 5,
            "Direction Pad X Axis": 0, "Direction Pad Y Axis": 1,
        ]
        var out: [String: Int] = [:]
        var used = Set<Int>()
        // Standard names first (thumbsticks before the direction pad), then
        // numbered ones, then the rest from 6 up. One pass in name order let
        // "Axis 1" take slot 1 before "Left Thumbstick Y Axis" claimed it,
        // so two axes shared a slot.
        var rest: [String] = []
        let knownNames = names.filter { known[$0] != nil }.sorted()
        for name in knownNames.filter({ !$0.hasPrefix("Direction") }) + knownNames.filter({ $0.hasPrefix("Direction") }) {
            if let k = known[name], !used.contains(k) {
                out[name] = k; used.insert(k)
            } else {
                rest.append(name)
            }
        }
        for name in names.sorted() where known[name] == nil {
            if let n = Int(name.filter(\.isNumber)), !used.contains(n) {
                out[name] = n; used.insert(n)
            } else {
                rest.append(name)
            }
        }
        var next = 6
        for name in rest {
            while used.contains(next) { next += 1 }
            out[name] = next; used.insert(next)
        }
        axisIndexCacheLock.lock()
        axisIndexCache[cacheKey] = out
        axisIndexCacheLock.unlock()
        return out
    }
    nonisolated(unsafe) private static var axisIndexCache: [String: [String: Int]] = [:]
    nonisolated private static let axisIndexCacheLock = NSLock()

    /// Standard stick Y axes report up as positive; every other path in the
    /// app reads stick down as positive (`axes[1] = -yAxis`), so a profile
    /// device's sticks are flipped to match.
    nonisolated static func profileAxisSign(_ name: String) -> Float {
        ["Left Thumbstick Y Axis", "Right Thumbstick Y Axis", "Direction Pad Y Axis"].contains(name) ? -1 : 1
    }

}

// MARK: - Light bar outputs

/// What binding rows' light bar outputs have changed on each slot, so a
/// release, a stop, or the end of the preset can put back what was there.
struct OutputLightState {
    /// Colors a "Set and keep" output left standing.
    var standing: [Int: RGBLightColor] = [:]
    /// The color a While held row shows on top while it is down. A
    /// refresh's repaint, a brightness change or a rainbow switched off
    /// shows it again; any other color shown over it takes its place.
    var held: [Int: RGBLightColor] = [:]
    /// Rainbows paused under a held or set color, to resume on release.
    var pausedRainbow: Set<Int> = []
    /// Rainbows a light output switched on.
    var startedRainbow: Set<Int> = []
    /// Rainbows a light output switched off.
    var stoppedRainbow: Set<Int> = []
    /// The slot's stored color before an output's rainbow started: the
    /// rainbow writes each frame into it for the swatch, and switching it
    /// off would otherwise freeze the slot on whatever frame it reached.
    var colorBeforeRainbow: [Int: (r: Float, g: Float, b: Float)?] = [:]
}

extension GameControllerService {
    /// Slots whose controller has a color light bar (DualSense, DualShock 4).
    func lightBarSlots() -> [Int] {
        controllerDetails.keys.filter { controllerDetails[$0]?.hasLight == true }.sorted()
    }

    /// Show a light output's color on a slot without storing it as the
    /// slot's color. A rainbow running there pauses until the light is put
    /// back. Goes through the same writers as the preset's own color, aimed
    /// at this slot's pad only.
    func showOutputLight(slot: Int, color: RGBLightColor) {
        guard slot < connectedControllers.count else { return }
        outputLight.held[slot] = nil
        if rgbCycleActive[slot] == true {
            rgbCycleActive[slot] = false
            outputLight.pausedRainbow.insert(slot)
        }
        writeOutputLight(slot: slot, color: color)
    }

    /// A While held row's color: shown as showOutputLight shows it, and
    /// kept as the slot's top color until the row is let go.
    func showHeldLight(slot: Int, color: RGBLightColor) {
        guard slot < connectedControllers.count else { return }
        showOutputLight(slot: slot, color: color)
        outputLight.held[slot] = color
    }

    /// A "Set and keep" color: shown now, and what a held color goes back
    /// to, until another light output changes it or the preset stops. A
    /// rainbow under it ends instead of pausing.
    func setOutputLight(slot: Int, color: RGBLightColor) {
        guard slot < connectedControllers.count else { return }
        if rgbCycleActive[slot] == true || outputLight.pausedRainbow.contains(slot) {
            rgbCycleActive[slot] = false
            outputLight.pausedRainbow.remove(slot)
            if outputLight.startedRainbow.remove(slot) == nil { outputLight.stoppedRainbow.insert(slot) }
            // A rainbow a row started has its color from before put back
            // first, as the row's own off does: left alone, the slot kept a
            // rainbow frame after the preset stopped.
            restoreColorBeforeRainbow(slot: slot)
        }
        outputLight.held[slot] = nil
        outputLight.standing[slot] = color
        writeOutputLight(slot: slot, color: color)
    }

    /// The last held color on a slot was let go: back to a paused rainbow,
    /// a standing color, the preset's color, or the controller's own.
    func restoreOutputLight(slot: Int) {
        guard slot < connectedControllers.count else { return }
        outputLight.held[slot] = nil
        if outputLight.pausedRainbow.remove(slot) != nil {
            startRGBCycle(at: slot)
        } else if let color = outputLight.standing[slot] {
            writeOutputLight(slot: slot, color: color)
        } else {
            // Lands on the preset's color while one is running.
            setControllerLight(at: slot)
        }
    }

    /// Switch the rainbow on a slot on or off. Returns whether it is on now.
    @discardableResult
    func toggleOutputRainbow(slot: Int) -> Bool {
        guard slot < connectedControllers.count else { return false }
        if rgbCycleActive[slot] == true || outputLight.pausedRainbow.contains(slot) {
            rgbCycleActive[slot] = false
            outputLight.pausedRainbow.remove(slot)
            if outputLight.startedRainbow.remove(slot) == nil { outputLight.stoppedRainbow.insert(slot) }
            restoreColorBeforeRainbow(slot: slot)
            // A held row still down keeps its color on top.
            if let color = outputLight.held[slot] ?? outputLight.standing[slot] {
                writeOutputLight(slot: slot, color: color)
            } else {
                setControllerLight(at: slot)
            }
            return false
        }
        // The rainbow replaces a standing color; switched off again, the
        // light goes to the preset's or the controller's color.
        outputLight.standing[slot] = nil
        if outputLight.stoppedRainbow.remove(slot) == nil {
            outputLight.startedRainbow.insert(slot)
            outputLight.colorBeforeRainbow[slot] = lightColors[slot]
        }
        temporaryLightSlots.insert(slot)
        startRGBCycle(at: slot)
        return true
    }

    /// Undo every light output change: rainbows the outputs started stop,
    /// rainbows they paused or stopped start again, and standing colors are
    /// forgotten. Called as the preset stops, before its own color is
    /// reverted, so the light ends where the preset found it.
    func endOutputLights() {
        let state = outputLight
        for slot in state.startedRainbow {
            restoreColorBeforeRainbow(slot: slot)
            guard rgbCycleActive[slot] == true else { continue }
            rgbCycleActive[slot] = false
            if slot < connectedControllers.count { setControllerLight(at: slot) }
        }
        outputLight = OutputLightState()
        for slot in state.pausedRainbow.union(state.stoppedRainbow).subtracting(state.startedRainbow)
        where slot < connectedControllers.count {
            startRGBCycle(at: slot)
        }
    }

    /// Put back the stored color an output's rainbow wrote over.
    private func restoreColorBeforeRainbow(slot: Int) {
        guard let saved = outputLight.colorBeforeRainbow.removeValue(forKey: slot) else { return }
        if let saved { lightColors[slot] = saved } else { lightColors.removeValue(forKey: slot) }
    }

    /// One write of a light output's color, at the brightness the preset or
    /// the slot asks for. A slot set to Off still shows an output's color:
    /// the row asked for it by name.
    private func writeOutputLight(slot: Int, color: RGBLightColor) {
        guard !leaveLightBar else { return }
        temporaryLightSlots.insert(slot)
        var bri = presetLightOverride?.brightness ?? lightBrightness[slot] ?? 2
        if bri == 0 { bri = 2 }
        let scale = lightScale(brightness: bri, slot: slot)
        let r = UInt8(min(max(color.floatR * scale * 255, 0), 255))
        let g = UInt8(min(max(color.floatG * scale * 255, 0), 255))
        let b = UInt8(min(max(color.floatB * scale * 255, 0), 255))
        lastAppliedColor[slot] = (r, g, b)
        lastShownColor[slot] = (UInt8(min(max(color.floatR * 255, 0), 255)), UInt8(min(max(color.floatG * 255, 0), 255)), UInt8(min(max(color.floatB * 255, 0), 255)))
        applyAppleLight(at: slot, red: r, green: g, blue: b)
        if writesThroughWriter(slot: slot) {
            InProcessLightWriter.shared.startHold(red: r, green: g, blue: b, target: lightTarget(forSlot: slot))
        }
    }

    /// Whether a slot's color goes to the raw Sony writer: a Sony slot, and
    /// one whose pad the writer has open. A write aimed at a pad it does not
    /// have would reach the pads it has, another player's; that pad is lit
    /// through its own system light instead (applyAppleLight).
    private func writesThroughWriter(slot: Int) -> Bool {
        writesSonyLight(forSlot: slot) && !writerMissesPad(slot: slot)
    }

    /// A Sony slot the writer does not have open while it has others: a
    /// write aimed at it would reach the open pads instead.
    private func writerMissesPad(slot: Int) -> Bool {
        guard writesSonyLight(forSlot: slot), InProcessLightWriter.shared.ownsAnyDualSense,
              let target = lightTarget(forSlot: slot) else { return false }
        return !InProcessLightWriter.shared.ownsPad(target)
    }
}


@MainActor
private final class AudioPadLink {
  static let shared = AudioPadLink()
  private var fd: Int32 = -1
  private var retry: UInt64 = 0
  private var buffer = [UInt8](repeating: 0, count: 24)
  private var used = 0
  private var data = [UInt8](repeating: 0, count: 24)
  private var stamp: UInt64 = 0
  private var active = false
  private func connectIfNeeded(_ now: UInt64) {
    guard fd < 0, now >= retry else { return }
    retry = now + 200_000_000
    let path = "/var/run/ds5-pad-\(geteuid()).sock"
    guard access(path, F_OK) == 0 else { return }
    let s = socket(AF_UNIX, SOCK_STREAM, 0)
    guard s >= 0 else { return }
    guard fcntl(s, F_SETFL, O_NONBLOCK) == 0 else {
      close(s)
      return
    }
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: path.utf8) }
    let rc = withUnsafePointer(to: &addr) { p in
      p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.connect(s, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
    var uid: uid_t = 1
    var gid: gid_t = 1
    guard rc == 0, getpeereid(s, &uid, &gid) == 0, uid == 0 else {
      close(s)
      return
    }
    fd = s
  }
  func merge(_ state: inout ControllerState) {
    let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    connectIfNeeded(now)
    var fresh = false
    for _ in 0..<64 {
      if fd < 0 { break }
      let n = buffer.withUnsafeMutableBytes {
        recv(fd, $0.baseAddress!.advanced(by: used), 24 - used, MSG_DONTWAIT)
      }
      if n < 0 && (errno == EAGAIN || errno == EINTR) { break }
      if n <= 0 {
        close(fd)
        fd = -1
        used = 0
        stamp = 0
        break
      }
      used += n
      if used == 24 {
        used = 0
        stamp = buffer.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }
        data = buffer
        fresh = true
      }
    }
    let valid = stamp > 0 && clock_gettime_nsec_np(CLOCK_UPTIME_RAW) &- stamp < 125_000_000
    if valid != active {
      active = valid
      ActivityLog.shared.info(
        "Controllers",
        valid ? "DualSense audio bridge active" : "DualSense returned to GameController")
      if !valid { TouchpadService.shared.touchSourceDisconnected() }
    }
    guard valid else { return }
    let p = data
    for i in 0..<4 { state.axes[i] = max(-1, min(1, (Float(p[8 + i]) - 127.5) / 127.5)) }
    for i in 0..<2 {
      let v = Float(p[12 + i]) / 255
      state.buttons[6 + i] = v
      state.axes[4 + i] = v
    }
    for (i, b, m) in [
      (0, 14, 32), (1, 14, 64), (2, 14, 16), (3, 14, 128), (4, 15, 1), (5, 15, 2), (8, 15, 16),
      (9, 15, 32), (10, 16, 1), (11, 15, 64), (12, 15, 128), (13, 16, 2), (15, 16, 4),
    ] {
      state.buttons[i] = (p[b] & UInt8(m)) != 0 ? 1 : 0
    }
    let h = Int(p[14] & 15)
    let hats: [(Float, Float)] = [
      (0, 1), (1, 1), (1, 0), (1, -1), (0, -1), (-1, -1), (-1, 0), (-1, 1), (0, 0),
    ]
    state.hats[0] = h < 9 ? hats[h] : (0, 0)
    if fresh {
      let x = Int(p[18]) + Int(p[19] & 15) * 256
      let y = Int(p[19] >> 4) + Int(p[20]) * 16
      TouchpadService.shared.ingestGameControllerTouchpad(
        f0Active: p[17] & 128 == 0 && x < 1920 && y < 1080, f0NormalizedX: Float(x) / 960 - 1,
        f0NormalizedY: 1 - Float(y) / 540, f1Active: false, f1NormalizedX: 0, f1NormalizedY: 0)
    }
  }
}
