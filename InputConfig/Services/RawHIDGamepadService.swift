import Foundation
import IOKit
import IOKit.hid
import GameController
import Combine
import IOBluetooth

/// Enumerates HID gamepads via IOKit and reads their input reports
/// directly, bypassing Apple's GameController framework. This is how
/// InputConfig supports controllers that GameController can't see:
/// 8BitDo Ultimate 2C in XInput mode, DInput-mode pads, the GameCube
/// adapter, the Switch 2 Pro Controller, fight sticks, wheels, etc.
/// (Xbox 360 style XUSB pads are not HID: XInputUSBService reads them
/// over USB and lists them here as external pads.)
///
/// Architecture overview:
///
///   1. `IOHIDManager` is configured with a match dictionary covering
///      Generic Desktop / Joystick + Generic Desktop / Gamepad usage
///      pages. Whenever a matching device appears the connect handler
///      fires.
///   2. For each device we look up a `ControllerProfile` from
///      `ControllerProfileDatabase`. If we find one we install an input
///      report callback and start parsing. If no profile matches we
///      record the device but skip input until we add a descriptor
///      parser (see `HIDDescriptorParser`).
///   3. The input report callback runs on the run loop each device is
///      scheduled on: `RawHIDReportThread`'s, not the main one. It calls
///      a `nonisolated` handler that decodes the report off-actor and
///      writes the resulting state into the lock-protected
///      `RawHIDGamepad`. No Task/main-actor hop on the hot path.
///   4. `GameControllerService` polls the published gamepad list each
///      half second to slot them in alongside the GCControllers + Steam
///      Controller, and queries `state(for:)` from its mapping
///      pipeline.
@MainActor
final class RawHIDGamepadService: ObservableObject {

    static let shared = RawHIDGamepadService()

    /// All gamepads we have seen and successfully started reading.
    /// Published so the controller list UI and `GameControllerService`
    /// can react to attach / detach.
    @Published private(set) var connectedGamepads: [RawHIDGamepad] = []

    /// HID devices we found but couldn't identify with a hand-coded
    /// profile. Kept for diagnostic display in Settings → Devices.
    @Published private(set) var unidentifiedDevices: [UnidentifiedDevice] = []

    struct UnidentifiedDevice: Identifiable, Equatable {
        let id: UInt64
        let vendorID: Int32
        let productID: Int32
        let productName: String
    }

    private var manager: IOHIDManager?
    /// Open gamepads keyed by the IORegistry entry ID of the HID interface
    /// (see `deviceKey`), not the bus location: every interface of a USB
    /// device shares one location, so a two-port adapter or a dongle with
    /// several gamepad interfaces lost all but one, and a Bluetooth pad
    /// that reconnected before its old device object went away collided
    /// with itself. The entry ID is the same for every IOHIDDevice object
    /// made for one interface (this service's and the registry's), and new
    /// for every reconnect.
    private var openDevices: [UInt64: RawHIDGamepad] = [:]
    /// Interfaces opened by hand or remembered from an earlier manual
    /// connection. These stay open even if GameController lists the device.
    private var forcedKeys: Set<UInt64> = []
    /// Logitech wheels sent the native-mode switch, by location, and when:
    /// within half a minute the same wheel is not switched again (it is
    /// read as it is if the switch did nothing). The stamp is set only
    /// when the switch was written, and goes when the wheel comes back in
    /// its own mode, so the next plug-in at that port is switched again.
    private var wheelsSwitched: [UInt64: Date] = [:]

    /// Whether a Logitech wheel attaching at `location` is sent the mode
    /// switch now. A wheel with no switch command is in its own mode
    /// already: its stamp is removed (it stayed for good, and a wheel
    /// plugged in again within half a minute was left in compatibility
    /// mode). A wheel that ignored the switch still has a command and
    /// waits out the half minute, so it is not switched in a loop.
    nonisolated static func wheelSwitchDue(_ stamps: inout [UInt64: Date], location: UInt64,
                                           hasCommand: Bool, now: Date) -> Bool {
        guard hasCommand else { stamps[location] = nil; return false }
        return stamps[location].map { now.timeIntervalSince($0) > 30 } ?? true
    }
    /// Interfaces waiting a moment for GameController to claim them.
    private var awaitingGameController: Set<UInt64> = []
    /// How long to give GameController to list a controller from a vendor
    /// it supports before this service reads the device itself.
    private let gameControllerGrace: TimeInterval = 1.5
    /// Pads GameController itself supports by name get longer: at login or
    /// on a Bluetooth reconnect it can take a few seconds to list one, and
    /// reading it here meanwhile drove slot 0 with generic numbers, then
    /// handed it back mid-press.
    /// So do pads macOS says GameController supports: it lists them under a
    /// name of its own, which the name match cannot catch afterward.
    private func grace(vendorID: Int32, productID: Int32, supported: Bool = false) -> TimeInterval {
        supported || Self.gameControllerKeywords(vendorID: vendorID, productID: productID) != nil ? 4 : gameControllerGrace
    }
    /// Pads read here that GameController says it supports, with when they
    /// were opened: one GameController lists soon after is that same pad.
    private var supportedOpenedAt: [UInt64: Date] = [:]
    private var gcObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?

    /// Pads that come back from sleep in their silent state and are woken
    /// with their start-up commands; their state from before is stale.
    nonisolated static func wakesSilent(_ pad: RawHIDGamepad) -> Bool {
        switch pad.profile?.layout {
        case .dualShock3?, .switch2Pro?, .switch2GameCube?, .switch2JoyConLeft?, .switch2JoyConRight?: return true
        default:
            return pad.vendorID == 0x057E && pad.productID == ControllerProfileDatabase.gameCubeAdapterProductID
        }
    }

    /// The Switch 2 controllers started by Switch2USBEnabler and read from
    /// report 0x05 (Pro, GameCube, Joy-Con 2 left and right).
    nonisolated static func isSwitch2Layout(_ layout: ControllerProfile.ReportLayout?) -> Bool {
        switch layout {
        case .switch2Pro?, .switch2GameCube?, .switch2JoyConLeft?, .switch2JoyConRight?: return true
        default: return false
        }
    }

    /// Commands some pads need before they send anything. The report bytes
    /// come from RawHIDStartupCommands, so the bench can check them.
    private func sendStartupCommands(_ device: IOHIDDevice, profile: ControllerProfile?,
                                     vendorID: Int32, productID: Int32) {
        let name = (IOHIDDeviceGetProperty(device, kIOHIDProductKey as CFString) as? String) ?? ""
        let steps = RawHIDStartupCommands.steps(for: profile, vendorID: vendorID, productID: productID, productName: name)
        for step in steps {
            switch step {
            case .getFeature(let id, let length):
                var buffer = [UInt8](repeating: 0, count: length), bufferLength = CFIndex(length)
                IOHIDDeviceGetReport(device, kIOHIDReportTypeFeature, id, &buffer, &bufferLength)
            case .set(let type, let id, let report):
                var bytes = report
                let kr = HIDWrite.setReport(device, type, id, &bytes, bytes.count)
                if kr != kIOReturnSuccess, RawHIDStartupCommands.isGameCubeStart(step, vendorID: vendorID, productID: productID) {
                    ActivityLog.shared.warning("Devices", "GameCube adapter did not accept its start command (\(kr))")
                }
            }
        }
        // The Switch 2 Pro Controller is silent in the same way, but its
        // start-up commands go to a separate USB interface, not through HID.
        if let p = profile, Self.isSwitch2Layout(p.layout) {
            Switch2USBEnabler.shared.enableConnectedControllers()
        }
        // The 2026 Steam Controller sends its gyro and accelerometer only
        // when asked, and only while something reads it.
        if let p = profile, p.layout == .steamController2026 {
            applySteam2026IMU(device)
            if steam2026LizardOff { sendSteam2026Setting(device, setting: SteamController2026Commands.lizardSetting, value: 0) }
            ensureSteam2026LizardTimer()
        }
    }
    private var reportBuffers: [UInt64: UnsafeMutablePointer<UInt8>] = [:]
    private var reportBufferSizes: [UInt64: Int] = [:]
    /// Floor for per-device report buffer allocation. Devices that
    /// report a larger `kIOHIDMaxInputReportSizeKey` get a buffer
    /// matched to their declared maximum so fight-stick HID reports
    /// (up to ~128 bytes) aren't truncated mid-decode.
    private let minimumReportBufferSize = 64

    /// Maps the raw IOHIDDevice pointer identity to its interface key so
    /// the nonisolated callback can find the matching gamepad without
    /// taking a lock or rummaging through ObservableObject state.
    /// Access serialized via `deviceLookupLock`.
    nonisolated(unsafe) private var deviceToKey: [ObjectIdentifier: UInt64] = [:]
    private let deviceLookupLock = NSLock()

    /// Same idea for the gamepad itself - the report callback needs to
    /// reach the RawHIDGamepad to write its updated state without
    /// hopping to the main actor each frame.
    nonisolated(unsafe) private var gamepadsByKey: [UInt64: RawHIDGamepad] = [:]

    /// Ports 2 to 4 of a GameCube controller adapter, by adapter key and
    /// port. The adapter sends all four ports in one report; port 1 is the
    /// adapter's own gamepad, and each other port becomes its own gamepad
    /// (sharing the adapter's device) while a pad is plugged into it.
    /// Access serialized via `deviceLookupLock`.
    nonisolated(unsafe) private var gameCubePorts: [UInt64: [Int: RawHIDGamepad]] = [:]
    /// Extra players of a two-player adapter, by interface key and report
    /// ID; see HIDDescriptorParser.playerLayouts. Under deviceLookupLock.
    nonisolated(unsafe) private var playerPads: [UInt64: [Int: RawHIDGamepad]] = [:]
    /// Who reads raw pads right now ("engine", "live"); reports are only
    /// decoded while someone does. Under deviceLookupLock.
    nonisolated(unsafe) private var decodeReasons: Set<String> = []
    /// The last report of each ID from each interface, kept undecoded so
    /// reading can start from where every control sits. Under deviceLookupLock.
    nonisolated(unsafe) private var lastReports: [UInt64: [UInt32: [UInt8]]] = [:]

    // MARK: 2026 Steam Controller

    /// 0x1302 wired, 0x1303 Bluetooth, 0x1304 and 0x1305 the Puck dongles.
    nonisolated static let steamController2026Products: [Int32] = [0x1302, 0x1303, 0x1304, 0x1305]
    nonisolated static func isSteamController2026Dongle(_ productID: Int32) -> Bool {
        productID == 0x1304 || productID == 0x1305
    }
    /// Puck slots with no controller in them: open, so their reports are
    /// heard, but not offered as controllers. Under deviceLookupLock.
    nonisolated(unsafe) private var dormantKeys: Set<UInt64> = []
    /// Lizard mode (the controller's own mouse and keys) is off while a
    /// preset runs. The controller turns it back on by itself when the
    /// command stops coming, so it is sent again every 2 seconds.
    nonisolated(unsafe) private var steam2026LizardOff = false
    nonisolated(unsafe) private var steam2026LizardTimer: DispatchSourceTimer?
    /// A running rumble, re-sent every 40 ms: the controller stops on its
    /// own about 50 ms after the last command.
    nonisolated(unsafe) private var steam2026Rumble: [UInt64: (timer: DispatchSourceTimer, until: TimeInterval)] = [:]

    /// The 2026 controller's writes and their timers run here, off the main
    /// thread: a blocking write over Bluetooth stalled the poll loop.
    nonisolated static let steam2026Queue = DispatchQueue(label: "InputConfig.steamController2026")

    /// One settings write (feature report 1, message 0x87). Nothing is sent
    /// to a pad with no device (a synthetic one).
    nonisolated private func sendSteam2026Setting(_ device: IOHIDDevice?, setting: UInt8, value: UInt16) {
        guard let device else { return }
        let report = SteamController2026Commands.setting(setting, value: value)
        // On the controller's own queue: a feature write over Bluetooth
        // waits for the controller's answer, and on the main thread that
        // wait stalled the engine's poll.
        let r = report
        Self.steam2026Queue.async {
            var bytes = r
            HIDWrite.setReport(device, kIOHIDReportTypeFeature, 0x01, &bytes, bytes.count)
        }
    }

    /// Every open 2026 Steam Controller with a controller in it.
    nonisolated private func activeSteam2026Pads() -> [RawHIDGamepad] {
        deviceLookupLock.lock()
        defer { deviceLookupLock.unlock() }
        return gamepadsByKey.filter { key, pad in
            pad.profile?.layout == .steamController2026 && !dormantKeys.contains(key)
        }.map(\.value)
    }

    /// Turn the controllers' own mouse and keys off (a preset runs) or back on.
    nonisolated func setSteamController2026LizardOff(_ off: Bool) {
        deviceLookupLock.lock()
        let changed = steam2026LizardOff != off
        steam2026LizardOff = off
        deviceLookupLock.unlock()
        for pad in activeSteam2026Pads() {
            sendSteam2026Setting(pad.device, setting: SteamController2026Commands.lizardSetting, value: off ? 0 : 1)   // lizard mode
        }
        _ = changed
        // Always: a pad may have arrived since the last call.
        ensureSteam2026LizardTimer()
    }

    /// The keep-alive runs only while lizard mode is wanted off and a 2026
    /// controller is there; it stops itself when the last one goes.
    nonisolated private func ensureSteam2026LizardTimer() {
        Self.steam2026Queue.async { [weak self] in
            guard let self else { return }
            self.deviceLookupLock.lock()
            let off = self.steam2026LizardOff
            self.deviceLookupLock.unlock()
            let wanted = off && !self.activeSteam2026Pads().isEmpty
            if !wanted {
                self.steam2026LizardTimer?.cancel()
                self.steam2026LizardTimer = nil
                return
            }
            guard self.steam2026LizardTimer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: Self.steam2026Queue)
            timer.schedule(deadline: .now() + 2, repeating: 2, leeway: .milliseconds(200))
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                // A tick queued just as the preset stopped must not turn
                // lizard mode back off after the "on" write.
                self.deviceLookupLock.lock()
                let stillOff = self.steam2026LizardOff
                self.deviceLookupLock.unlock()
                guard stillOff else { return }
                let pads = self.activeSteam2026Pads()
                if pads.isEmpty { self.ensureSteam2026LizardTimer(); return }
                for pad in pads { self.sendSteam2026Setting(pad.device, setting: SteamController2026Commands.lizardSetting, value: 0) }
            }
            timer.resume()
            self.steam2026LizardTimer = timer
        }
    }

    /// The gyro and accelerometer stream only while something reads the
    /// pads: at about 250 reports a second they kept the main thread busy
    /// and the controller's battery draining with nothing running.
    nonisolated private func applySteam2026IMU(_ device: IOHIDDevice? = nil) {
        deviceLookupLock.lock()
        let on = !decodeReasons.isEmpty
        deviceLookupLock.unlock()
        let devices = device.map { [$0] } ?? activeSteam2026Pads().compactMap(\.device)
        for d in devices { sendSteam2026Setting(d, setting: SteamController2026Commands.imuSetting, value: on ? SteamController2026Commands.imuOnValue : 0) }
    }

    /// Rumble both motors at `intensity` (0 to 1) for `durationMs`.
    nonisolated func rumbleSteamController2026(gamepadID: UInt64, intensity: Float, durationMs: Int) {
        deviceLookupLock.lock()
        let pad = gamepadsByKey[gamepadID]
        deviceLookupLock.unlock()
        guard let pad, pad.profile?.layout == .steamController2026 else { return }
        let speed = UInt16(max(0, min(1, intensity)) * 65535)
        let until = ProcessInfo.processInfo.systemUptime + Double(max(60, durationMs)) / 1000
        Self.steam2026Queue.async { [weak self] in
            guard let self else { return }
            self.steam2026Rumble[gamepadID]?.timer.cancel()
            let timer = DispatchSource.makeTimerSource(queue: Self.steam2026Queue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(40), leeway: .milliseconds(5))
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                let done = ProcessInfo.processInfo.systemUptime >= until
                self.writeSteam2026Rumble(pad.device, speed: done ? 0 : speed)
                if done {
                    self.steam2026Rumble[gamepadID]?.timer.cancel()
                    self.steam2026Rumble[gamepadID] = nil
                }
            }
            self.steam2026Rumble[gamepadID] = (timer, until)
            timer.resume()
        }
    }

    // MARK: - 8BitDo motors (SDL_hidapi_8bitdo.c)

    /// 8BitDo pads whose motors take output report 0x05 as macOS reads them,
    /// from SDL's 8BitDo driver (libsdl-org/SDL main, 2026-11-07): the
    /// Ultimate 2 Wireless in its Bluetooth mode, 2DC8:6012. Only its v1.03
    /// firmware and later has the motors there; that firmware sends 34 byte
    /// input reports and v1.02 sends 12, which is how SDL tells them apart,
    /// so the size of the pad's last report decides here too. The Pro 2,
    /// Pro 3 and SN30 Pro need a feature report that switches their input
    /// report to SDL's format first, which would break how this app reads
    /// them, so they are left alone.
    nonisolated static let eightBitDoRumbleVendor: Int32 = 0x2DC8
    nonisolated static let eightBitDoRumbleProducts: [Int32: Int] = [0x6012: 34]
    nonisolated(unsafe) private var eightBitDoRumbleStop: [UInt64: DispatchWorkItem] = [:]

    /// The 5 byte motor report: ID 0x05, the low and high frequency motors,
    /// then the trigger motors, which these pads do not have.
    nonisolated static func eightBitDoRumbleReport(intensity: Float) -> [UInt8] {
        let level = UInt8(max(0, min(1, intensity)) * 255)
        return [0x05, level, level, 0x00, 0x00]
    }

    /// Whether a raw pad's motors can be driven: the model, and its report
    /// size proving the firmware.
    nonisolated func canRumbleEightBitDo(gamepadID: UInt64) -> Bool {
        deviceLookupLock.lock(); defer { deviceLookupLock.unlock() }
        guard let pad = gamepadsByKey[gamepadID], pad.device != nil, pad.vendorID == Self.eightBitDoRumbleVendor,
              let minimum = Self.eightBitDoRumbleProducts[pad.productID] else { return false }
        let longest = lastReports[gamepadID]?.values.map(\.count).max() ?? 0
        return longest >= minimum
    }

    /// Both motors at `intensity` (0 to 1) for `durationMs`, then off: a pad
    /// holds its motors until told otherwise.
    @discardableResult
    nonisolated func rumbleEightBitDo(gamepadID: UInt64, intensity: Float, durationMs: Int) -> Bool {
        guard canRumbleEightBitDo(gamepadID: gamepadID) else { return false }
        deviceLookupLock.lock()
        let device = gamepadsByKey[gamepadID]?.device
        deviceLookupLock.unlock()
        guard let device else { return false }
        Self.steam2026Queue.async { [weak self] in
            guard let self else { return }
            self.eightBitDoRumbleStop[gamepadID]?.cancel()
            var on = Self.eightBitDoRumbleReport(intensity: intensity)
            HIDWrite.setReport(device, kIOHIDReportTypeOutput, 0x05, &on, on.count)
            let stop = DispatchWorkItem { [weak self] in
                var off = Self.eightBitDoRumbleReport(intensity: 0)
                HIDWrite.setReport(device, kIOHIDReportTypeOutput, 0x05, &off, off.count)
                self?.eightBitDoRumbleStop[gamepadID] = nil
            }
            self.eightBitDoRumbleStop[gamepadID] = stop
            Self.steam2026Queue.asyncAfter(deadline: .now() + .milliseconds(max(60, durationMs)), execute: stop)
        }
        return true
    }

    /// Stop every 8BitDo buzz now: each pending stop is cancelled and the
    /// off report written here (a cancelled work item runs nothing when
    /// performed, which left the motors on after an emergency stop).
    /// `wait` runs it before returning, for quit, where queued work
    /// would die with the process and leave the motors on.
    nonisolated func stopEightBitDoRumble(wait: Bool = false) {
        let work = { [weak self] in
            guard let self else { return }
            for (id, stop) in self.eightBitDoRumbleStop {
                stop.cancel()
                self.deviceLookupLock.lock()
                var device = self.gamepadsByKey[id]?.device
                self.deviceLookupLock.unlock()
                if device == nil {
                    self.eightBitDoListedLock.lock()
                    device = self.eightBitDoListed[id]
                    self.eightBitDoListedLock.unlock()
                }
                if let device {
                    var off = Self.eightBitDoRumbleReport(intensity: 0)
                    HIDWrite.setReport(device, kIOHIDReportTypeOutput, 0x05, &off, off.count)
                }
            }
            self.eightBitDoRumbleStop.removeAll()
        }
        if wait { Self.steam2026Queue.sync(execute: work) } else { Self.steam2026Queue.async(execute: work) }
    }

    // MARK: - 8BitDo motors of a pad macOS GameController lists

    /// The devices opened only to write the motor report, by IORegistry
    /// entry ID; the ones whose pad refused it; the ones already said to
    /// work. Guarded by `eightBitDoListedLock`.
    nonisolated(unsafe) private var eightBitDoListed: [UInt64: IOHIDDevice] = [:]
    nonisolated(unsafe) private var eightBitDoListedRefused: Set<UInt64> = []
    nonisolated(unsafe) private var eightBitDoListedSaid: Set<UInt64> = []
    nonisolated private let eightBitDoListedLock = NSLock()

    /// Which of the model's HID devices a buzz for one GameController
    /// controller goes to. `named` says, per device, whether GameController
    /// lists it as that controller: those that are, else a lone device.
    nonisolated static func eightBitDoListedTargets(named: [Bool]) -> [Int] {
        let own = named.indices.filter { named[$0] }
        if !own.isEmpty { return own }
        return named.count == 1 ? [0] : []
    }

    /// The motors of an 8BitDo pad that macOS GameController lists. macOS
    /// reads such a pad's buttons but has no haptics for it (8BitDo's page
    /// for Apple devices: rumble is not supported), while the pad still
    /// takes its own motor report. So that report is written straight to
    /// the HID device, opened shared beside GameController, which goes on
    /// reading the buttons. False when `controller` is no such pad, or its
    /// pad refused the report (firmware older than the one with motors).
    @discardableResult
    func rumbleListedEightBitDo(controller: GCController, intensity: Float, durationMs: Int) -> Bool {
        let matching = IOServiceMatching(kIOHIDDeviceKey) as NSMutableDictionary
        matching[kIOHIDVendorIDKey as String] = Self.eightBitDoRumbleVendor
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else { return false }
        defer { IOObjectRelease(iterator) }
        // The pads read here have their own motor path (rumbleEightBitDo).
        let readHere = Set(openDevices.values.compactMap { $0.device.flatMap(Self.registryEntryID) })
        var present: [(id: UInt64, entry: io_service_t, name: String, named: Bool)] = []
        defer { for item in present { IOObjectRelease(item.entry) } }
        var entry = IOIteratorNext(iterator)
        while entry != 0 {
            defer { entry = IOIteratorNext(iterator) }
            func property(_ key: String) -> Any? {
                IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
            }
            var id: UInt64 = 0
            // A game pad or joystick collection of one of the models; an
            // interface that says nothing about its use is taken too.
            let page = (property(kIOHIDPrimaryUsagePageKey) as? NSNumber)?.intValue
            let usage = (property(kIOHIDPrimaryUsageKey) as? NSNumber)?.intValue
            guard let pid = (property(kIOHIDProductIDKey) as? NSNumber)?.int32Value,
                  Self.eightBitDoRumbleProducts[pid] != nil,
                  page == nil || (page == 1 && (usage == 4 || usage == 5)),
                  IORegistryEntryGetRegistryEntryID(entry, &id) == KERN_SUCCESS, id != 0, !readHere.contains(id) else {
                IOObjectRelease(entry)
                continue
            }
            let name = (property(kIOHIDProductKey) as? String) ?? "8BitDo controller"
            let named = Self.listingController(vendorID: Self.eightBitDoRumbleVendor, productID: pid, productName: name) === controller
            present.append((id, entry, name, named))
        }
        eightBitDoListedLock.lock()
        // A pad that left: its device is let go of.
        let live = Set(present.map(\.id))
        for (id, device) in eightBitDoListed where !live.contains(id) {
            IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
            eightBitDoListed[id] = nil
        }
        eightBitDoListedRefused.formIntersection(live)
        eightBitDoListedSaid.formIntersection(live)
        var targets: [(id: UInt64, device: IOHIDDevice, name: String)] = []
        for index in Self.eightBitDoListedTargets(named: present.map(\.named)) {
            let item = present[index]
            guard !eightBitDoListedRefused.contains(item.id) else { continue }
            if let device = eightBitDoListed[item.id] {
                targets.append((item.id, device, item.name))
            } else if let device = IOHIDDeviceCreate(kCFAllocatorDefault, item.entry) {
                let opened = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone))
                if opened == kIOReturnSuccess {
                    eightBitDoListed[item.id] = device
                    targets.append((item.id, device, item.name))
                } else if eightBitDoListedRefused.insert(item.id).inserted {
                    // Not asked again while it stays connected, and said once.
                    let name = item.name, text = String(format: "0x%x", opened)
                    DispatchQueue.main.async {
                        ActivityLog.shared.warning("Controllers", "\(name) could not be opened for its vibration (\(text))")
                    }
                }
            }
        }
        eightBitDoListedLock.unlock()
        guard !targets.isEmpty else { return false }
        let ms = max(60, durationMs)
        Self.steam2026Queue.async { [weak self] in
            guard let self else { return }
            for target in targets {
                self.eightBitDoRumbleStop[target.id]?.cancel()
                self.eightBitDoRumbleStop[target.id] = nil
                var on = Self.eightBitDoRumbleReport(intensity: intensity)
                let result = HIDWrite.setReport(target.device, kIOHIDReportTypeOutput, 0x05, &on, on.count)
                guard result == kIOReturnSuccess else {
                    self.refuseListedEightBitDo(target.id, name: target.name, code: result)
                    continue
                }
                self.sayListedEightBitDo(target.id, name: target.name)
                let device = target.device, id = target.id
                let stop = DispatchWorkItem { [weak self] in
                    var off = Self.eightBitDoRumbleReport(intensity: 0)
                    HIDWrite.setReport(device, kIOHIDReportTypeOutput, 0x05, &off, off.count)
                    self?.eightBitDoRumbleStop[id] = nil
                }
                self.eightBitDoRumbleStop[id] = stop
                Self.steam2026Queue.asyncAfter(deadline: .now() + .milliseconds(ms), execute: stop)
            }
        }
        return true
    }

    nonisolated private static func registryEntryID(_ device: IOHIDDevice) -> UInt64? {
        var id: UInt64 = 0
        return IORegistryEntryGetRegistryEntryID(IOHIDDeviceGetService(device), &id) == KERN_SUCCESS && id != 0 ? id : nil
    }

    /// The pad did not take the report: let go of, not tried again while it
    /// stays connected, and said once with what usually cures it.
    nonisolated private func refuseListedEightBitDo(_ id: UInt64, name: String, code: IOReturn) {
        eightBitDoListedLock.lock()
        let device = eightBitDoListed.removeValue(forKey: id)
        let first = eightBitDoListedRefused.insert(id).inserted
        eightBitDoListedLock.unlock()
        if let device { IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone)) }
        guard first else { return }
        let text = String(format: "0x%x", code)
        DispatchQueue.main.async {
            ActivityLog.shared.warning("Controllers", "\(name) did not take the vibration report (\(text)). Firmware 1.03 and later has vibration over Bluetooth; it is updated with 8BitDo Ultimate Software V2")
        }
    }

    nonisolated private func sayListedEightBitDo(_ id: UInt64, name: String) {
        eightBitDoListedLock.lock()
        let first = eightBitDoListedSaid.insert(id).inserted
        eightBitDoListedLock.unlock()
        guard first else { return }
        DispatchQueue.main.async {
            ActivityLog.shared.info("Controllers", "\(name): vibration goes through the controller's own report, since macOS has no haptics for it")
        }
    }

    /// Stop every rumble now (an emergency stop, a disconnect).
    nonisolated func stopSteamController2026Rumble() {
        Self.steam2026Queue.async { [weak self] in
            guard let self else { return }
            for (id, entry) in self.steam2026Rumble {
                entry.timer.cancel()
                self.deviceLookupLock.lock()
                let pad = self.gamepadsByKey[id]
                self.deviceLookupLock.unlock()
                if let pad { self.writeSteam2026Rumble(pad.device, speed: 0) }
            }
            self.steam2026Rumble.removeAll()
        }
    }

    /// Output report 0x80: type, intensity, then each motor's speed and gain.
    nonisolated private func writeSteam2026Rumble(_ device: IOHIDDevice?, speed: UInt16) {
        guard let device else { return }
        var report = SteamController2026Commands.rumble(speed: speed)
        HIDWrite.setReport(device, kIOHIDReportTypeOutput, 0x80, &report, report.count)
    }

    nonisolated private func dormantSteam2026(_ key: UInt64) -> Bool {
        deviceLookupLock.lock(); defer { deviceLookupLock.unlock() }
        return dormantKeys.contains(key)
    }

    /// A Puck slot gains or loses its controller.
    private func setSteam2026Dormant(_ key: UInt64, _ dormant: Bool) {
        deviceLookupLock.lock()
        let was = dormantKeys.contains(key)
        if dormant { dormantKeys.insert(key) } else { dormantKeys.remove(key) }
        let lizardOff = steam2026LizardOff
        deviceLookupLock.unlock()
        guard was != dormant, let pad = openDevices[key] else { return }
        // Another controller may join the Puck slot: none of this one's
        // learned gyro rest or gravity carries over.
        pad.imu.reset()
        if dormant {
            // Between two reports, as when they arrived on the main thread.
            RawHIDReportThread.shared.sync {
                pad.resetState()
                // Its saved reports would bring the empty slot back on the next
                // decode start, then take it away again.
                deviceLookupLock.lock()
                lastReports.removeValue(forKey: key)
                deviceLookupLock.unlock()
            }
            connectedGamepads.removeAll { $0.id == key }
            ActivityLog.shared.info("Devices", "A Steam Controller left the Steam Controller Puck")
        } else {
            if let device = pad.device { applySteam2026IMU(device) }
            if lizardOff { sendSteam2026Setting(pad.device, setting: SteamController2026Commands.lizardSetting, value: 0) }
            ensureSteam2026LizardTimer()
            if !connectedGamepads.contains(where: { $0.id == key }) { connectedGamepads.append(pad) }
            ActivityLog.shared.info("Devices", "A Steam Controller connected through the Steam Controller Puck")
        }
    }

    /// A 2026 Steam Controller report: state, battery, or the Puck saying
    /// a controller came or went.
    nonisolated private func handleSteam2026Report(_ data: Data, key: UInt64, gamepad: RawHIDGamepad, profile: ControllerProfile) {
        guard let id = data.first else { return }
        deviceLookupLock.lock()
        let dormant = dormantKeys.contains(key)
        deviceLookupLock.unlock()
        switch id {
        case 0x42, 0x45, 0x47:
            if dormant {
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated { self?.setSteam2026Dormant(key, false) }
                }
            }
            var state = HIDReportDecoder.decode(report: data, profile: profile)
            // Until the IMU setting takes, its fields are zero; those are not
            // readings (gravity would be learned as zero and an Accel row
            // fire), so the last motion stands, as on the 2015 model.
            let a = (state.motion[.accelX] ?? 0, state.motion[.accelY] ?? 0, state.motion[.accelZ] ?? 0)
            if a.0 != 0 || a.1 != 0 || a.2 != 0 {
                state.motion = gamepad.processMotion(state.motion)
            } else {
                state.motion = [:]
            }
            gamepad.updateState(state)
        case 0x43 where data.count >= 3:
            // Valve's charge states: 1 discharging, 2 charging, 4 charged on
            // the cable; reset and validating are not known yet.
            let state: String
            switch data[1] {
            case 1: state = "Discharging"
            case 2: state = "Charging"
            case 4: state = "Full"
            default: state = "Unknown"
            }
            gamepad.setBattery(level: Int(data[2]), state: state)
        case 0x46, 0x79:
            guard data.count >= 2, data[1] == 1 || data[1] == 2 else { return }
            let gone = data[1] == 1
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.setSteam2026Dormant(key, gone) }
            }
        default:
            break
        }
    }

    /// Reports arrive at up to 1000 a second; with no preset, editor,
    /// visualizer or scan reading them they are not decoded. A pad goes
    /// back to rest when reading stops, so nothing is held over, and when
    /// reading starts again each interface's last reports are decoded: a
    /// throttle, a latched switch or a held hat that sends nothing until it
    /// moves read at rest after every preset switch.
    func setDecodingWanted(_ wanted: Bool, reason: String) {
        // On the report thread, between two reports, as when the reports
        // came on the main thread: a live report decoded between the copy of
        // the saved reports and their replay was overwritten by older bytes.
        RawHIDReportThread.shared.sync { applyDecodingWanted(wanted, reason: reason) }
    }

    nonisolated private func applyDecodingWanted(_ wanted: Bool, reason: String) {
        deviceLookupLock.lock()
        let before = !decodeReasons.isEmpty
        if wanted { decodeReasons.insert(reason) } else { decodeReasons.remove(reason) }
        let now = !decodeReasons.isEmpty
        let pads = allPadsLocked()
        let saved = (!before && now) ? lastReports : [:]
        deviceLookupLock.unlock()
        if before != now { applySteam2026IMU() }
        if before && !now { pads.forEach { $0.resetState() } }
        for (key, reports) in saved {
            for id in reports.keys.sorted() {
                guard let bytes = reports[id] else { continue }
                decodeReport(Data(bytes), key: key, replay: true)
            }
        }
    }

    // MARK: - Pads from another transport

    /// Keys for pads that reach the app through something other than
    /// IOHIDManager (Switch 2 controllers over Bluetooth LE); a range IOKit
    /// registry IDs never use.
    nonisolated static let externalKeyBase: UInt64 = 0xB1E0_0000_0000_0000
    private static var externalCounter: UInt64 = 0

    /// Lists a pad fed by another transport, with the profile its IDs name
    /// (the transport rule is not applied: these profiles say USB because
    /// that is the only HID road), and returns its key; nil when no profile
    /// knows the product. Decoding follows the same gate as every raw pad.
    @discardableResult
    func attachExternalPad(vendorID: Int32, productID: Int32, transport: String, productName: String) -> UInt64? {
        guard let profile = ControllerProfileDatabase.profile(forVendor: vendorID, product: productID) else { return nil }
        return attachExternalPad(profile: profile, vendorID: vendorID, productID: productID, transport: transport, productName: productName)
    }

    /// The same with the profile given: an Xbox 360 class pad over USB is
    /// known by its interface, not by its IDs.
    @discardableResult
    func attachExternalPad(profile: ControllerProfile, vendorID: Int32, productID: Int32, transport: String, productName: String) -> UInt64 {
        Self.externalCounter += 1
        let key = Self.externalKeyBase | Self.externalCounter
        let pad = RawHIDGamepad(testProfile: profile, vendorID: vendorID, productID: productID,
                                transport: transport, id: key, productName: productName)
        deviceLookupLock.lock()
        gamepadsByKey[key] = pad
        deviceLookupLock.unlock()
        connectedGamepads.append(pad)
        return key
    }

    /// One report from that transport, through the live dispatcher, on the
    /// report thread with every other raw pad's: a decode start replays the
    /// saved reports there, and on the main thread this report could land
    /// between the copy and the replay.
    func injectExternal(key: UInt64, reportID: UInt32, bytes: [UInt8]) {
        dispatchOnReportThread(key: key, reportID: reportID, bytes: bytes)
    }

    /// A report that came some other way than IOKit (a Bluetooth LE pad, the
    /// replay hook), through the live dispatcher on the report thread:
    /// queued behind the reports before it, or waited for (`wait`).
    nonisolated func dispatchOnReportThread(key: UInt64, reportID: UInt32, bytes: [UInt8], wait: Bool = false) {
        guard !bytes.isEmpty else { return }
        let deliver: @Sendable () -> Void = { [self] in
            var scratch = bytes
            scratch.withUnsafeMutableBufferPointer { buffer in
                guard let base = buffer.baseAddress else { return }
                self.dispatch(key: key, reportID: reportID, reportPointer: base, length: CFIndex(buffer.count))
            }
        }
        if wait { RawHIDReportThread.shared.sync(deliver) } else { RawHIDReportThread.shared.async(deliver) }
    }

    /// The pad left (the link closed, or the setting was turned off).
    func detachExternalPad(key: UInt64) {
        // Between two reports, behind any still queued (see injectExternal).
        RawHIDReportThread.shared.sync {
            deviceLookupLock.lock()
            let pad = gamepadsByKey.removeValue(forKey: key)
            lastReports.removeValue(forKey: key)
            dormantKeys.remove(key)
            deviceLookupLock.unlock()
            pad?.resetState()
            pad?.imu.reset()
        }
        connectedGamepads.removeAll { $0.id == key }
    }

    /// Every pad: each interface's own, the extra players, the GameCube ports.
    nonisolated private func allPadsLocked() -> [RawHIDGamepad] {
        Array(gamepadsByKey.values) + playerPads.values.flatMap(\.values) + gameCubePorts.values.flatMap(\.values)
    }
    /// Adapters with a port change already on its way to the main actor,
    /// so a burst of reports queues one update, not one per report.
    nonisolated(unsafe) private var gameCubePortSyncPending: Set<UInt64> = []

    private init() { }

    // MARK: - Public lifecycle

    /// Build the IOHIDManager and start observing the bus. Idempotent;
    /// safe to call from app startup.
    func start() {
        #if DEBUG
        if GameControllerService.ignoresRealPads { return }
        #endif
        #if DEBUG
        // A test run reads only its scripted pads, never the Mac's own.
        if TestCapture.inTestRun { return }
        #endif
        guard manager == nil else { return }
        // Switch 2 controllers over Bluetooth LE, when the setting is on.
        Switch2BluetoothService.shared.startIfEnabled()
        HIDDeviceRegistry.noteHandDevicesBefore17()

        let mgr = IOHIDManagerCreate(kCFAllocatorDefault,
                                     IOOptionBits(kIOHIDOptionsTypeNone))
        manager = mgr

        // Match against the two Generic Desktop usage values that all
        // HID gamepads identify with. Joystick = 0x04, Gamepad = 0x05.
        let joystickMatch: [String: Any] = [
            kIOHIDDeviceUsagePageKey as String: 0x01,
            kIOHIDDeviceUsageKey as String: 0x04,
        ]
        let gamepadMatch: [String: Any] = [
            kIOHIDDeviceUsagePageKey as String: 0x01,
            kIOHIDDeviceUsageKey as String: 0x05,
        ]
        // Multi-axis Controller (0x08): some wheels, yokes, and HOTAS
        // devices identify with this usage instead of Joystick/Gamepad
        // and would otherwise never trigger the attach callback.
        let multiAxisMatch: [String: Any] = [
            kIOHIDDeviceUsagePageKey as String: 0x01,
            kIOHIDDeviceUsageKey as String: 0x08,
        ]
        // Simulation Controls page (0x02): flight sticks, rudder pedals,
        // throttles, and some wheels declare their top-level collection
        // here (Flight Simulation Device, Automobile Simulation Device,
        // and so on) instead of on Generic Desktop.
        let simulationMatch: [String: Any] = [
            kIOHIDDeviceUsagePageKey as String: 0x02,
        ]
        // The 2026 Steam Controller's controller interface is vendor
        // defined, so it is matched by product; its keyboard and mouse
        // interfaces (lizard mode) are left alone at attach.
        let steam2026Matches: [[String: Any]] = Self.steamController2026Products.map {
            [kIOHIDVendorIDKey as String: 0x28DE, kIOHIDProductIDKey as String: Int($0)]
        }
        let matches: [[String: Any]] = [joystickMatch, gamepadMatch, multiAxisMatch, simulationMatch] + steam2026Matches
        IOHIDManagerSetDeviceMatchingMultiple(mgr, matches as CFArray)

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()

        // The manager and every device it finds live on the report thread,
        // like the Access controller reader; attach and removal still go to
        // the main actor. Set up there, so IOKit sees one thread.
        RawHIDReportThread.shared.sync { scheduleManagerOnReportThread(mgr, context: selfPtr) }

        // No IOHIDManagerOpen: it opened every matched device, including a
        // composite keyboard or mouse that also lists a gamepad collection,
        // and opening one of those raises the Input Monitoring prompt.
        // Attach callbacks arrive without it, and handleDeviceAttached opens
        // each device it reads on its own.

        // A controller GameController lists after this service opened it
        // (GameController can attach a moment later) is handed back to it,
        // so the same pad does not drive two slots.
        // After sleep a DualShock 3, a Switch 2 controller or the GameCube
        // adapter can be back in its silent state while still enumerated:
        // send their start-up commands again, and let go of the state held
        // from before the sleep.
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                // Every pad, the extra players and GameCube ports included,
                // and the saved reports from before the sleep.
                // Only the pads that wake silent are reset. Every other one
                // keeps its state and its saved reports: a throttle parked at
                // 70 percent or a latched switch sends nothing until it
                // moves, and read at rest after every wake.
                // Between two reports (see setDecodingWanted).
                RawHIDReportThread.shared.sync { self.resetSilentPadsAfterWake() }
                for pad in self.openDevices.values {
                    guard let device = pad.device else { continue }
                    self.sendStartupCommands(device, profile: pad.profile,
                                             vendorID: pad.vendorID, productID: pad.productID)
                }
            }
        }
        activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.retryInputMonitoringPads() }
        }
        gcObserver = NotificationCenter.default.addObserver(
            forName: .GCControllerDidConnect, object: nil, queue: .main
        ) { [weak self] note in
            // The app's own virtual controller connecting is no pad to yield to.
            if VirtualGamepad.isOwn(controllerName: (note.object as? GCController)?.vendorName) { return }
            let name = (note.object as? GCController).map { (($0.vendorName ?? "") + " " + $0.productCategory).lowercased() }
            MainActor.assumeIsolated { self?.yieldToGameController(connectedName: name) }
        }
    }

    /// True for a device macOS opens only with Input Monitoring: one it
    /// marks as needing it, or one with a keyboard or keypad collection.
    /// Devices already told about needing Input Monitoring this session.
    private static var inputMonitoringNoted: Set<UInt64> = []
    /// Pads left unread for want of Input Monitoring, read as soon as it is
    /// allowed (checked each time the app comes to the front), with no
    /// replug or relaunch. Main actor only.
    /// Published, so the device menus switch to their Input Monitoring item
    /// as soon as a pad starts waiting.
    @Published private var awaitingInputMonitoring: [UInt64: IOHIDDevice] = [:]
    /// The waiting pads that were connected by hand: read as such, and
    /// remembered, once Input Monitoring is on.
    private var awaitingByHand: Set<UInt64> = []

    /// True when one of these interfaces (one physical device's) is waiting
    /// for Input Monitoring, whatever kind of device the registry says it
    /// is: a pad whose first collection is a keyboard, or a Bluetooth 2026
    /// Steam Controller, so the menus can offer to ask for it.
    func isAwaitingInputMonitoring(anyOf devices: [IOHIDDevice]) -> Bool {
        guard !awaitingInputMonitoring.isEmpty else { return false }
        // By interface: the registry holds its own device objects for the
        // same interfaces, so comparing objects never matched.
        return devices.contains { d in Self.deviceKey(d).map { awaitingInputMonitoring[$0] != nil } ?? false }
    }

    /// Ask macOS for Input Monitoring: the system prompt the first time
    /// (macOS lists an app in the pane only once it has asked), the pane
    /// after that. Waiting pads are read when the app comes to the front.
    static func requestInputMonitoring() {
        if IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeUnknown {
            _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
        } else if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
            NSWorkspace.shared.open(url)
        }
    }
    private var activeObserver: NSObjectProtocol?

    /// Reads the pads that were waiting for Input Monitoring, once it is on.
    private func retryInputMonitoringPads() {
        guard !awaitingInputMonitoring.isEmpty,
              IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted else { return }
        let waiting = awaitingInputMonitoring
        let byHand = awaitingByHand
        awaitingInputMonitoring.removeAll()
        awaitingByHand.removeAll()
        for (key, device) in waiting {
            let forced = byHand.contains(key)
            if handleDeviceAttached(device, forced: forced), let info = readDeviceInfo(device) {
                if forced {
                    HIDDeviceRegistry.remember(device, true)
                    forcedKeys.insert(info.key)
                }
                ActivityLog.shared.info("Devices", "Input Monitoring is on: reading \(info.productName) now")
            }
        }
    }

    /// True when the device can be opened only with Input Monitoring and
    /// it is not granted.
    nonisolated static func blockedByInputMonitoring(_ device: IOHIDDevice) -> Bool {
        needsInputMonitoring(device) && IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) != kIOHIDAccessTypeGranted
    }

    nonisolated static func needsInputMonitoring(_ device: IOHIDDevice) -> Bool {
        if (IOHIDDeviceGetProperty(device, "RequiresTCCAuthorization" as CFString) as? NSNumber)?.boolValue == true {
            return true
        }
        let pairs = IOHIDDeviceGetProperty(device, kIOHIDDeviceUsagePairsKey as CFString) as? [[String: Any]] ?? []
        return pairs.contains { pair in
            let page = (pair[kIOHIDDeviceUsagePageKey as String] as? NSNumber)?.intValue
            let usage = (pair[kIOHIDDeviceUsageKey as String] as? NSNumber)?.intValue
            return page == 0x01 && (usage == 0x06 || usage == 0x07)
        }
    }

    /// Tear everything down. Mostly for tests; the singleton stays
    /// alive for the app's lifetime in production.
    ///
    /// Order matters: clear the lookup tables BEFORE closing devices
    /// so any callback already in flight on the HID thread can't
    /// resolve a gamepad and reach a soon-to-be-deallocated object.
    /// Closing the device while the callback holds a stale pointer is
    /// the classic use-after-free this dance avoids.
    func stop() {
        let devices = openDevices.values.compactMap(\.device)
        let buffers = Array(reportBuffers.values)
        let mgr = manager
        // On the report thread, between two reports: none is left reading a
        // buffer being freed or a device being closed.
        RawHIDReportThread.shared.sync { tearDownOnReportThread(devices: devices, buffers: buffers, manager: mgr) }
        if let gcObserver { NotificationCenter.default.removeObserver(gcObserver) }
        gcObserver = nil
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        wakeObserver = nil
        forcedKeys.removeAll()
        awaitingGameController.removeAll()

        reportBuffers.removeAll()
        reportBufferSizes.removeAll()
        openDevices.removeAll()
        connectedGamepads = []
        unidentifiedDevices = []
        manager = nil
    }

    /// Read the latest decoded state for a gamepad.
    func state(for gamepad: RawHIDGamepad) -> ControllerState {
        return gamepad.state
    }

    // MARK: - Device lifecycle

    // MARK: - Manual connection (InputConfig ▸ Devices)

    /// True when the HID interface behind this device object is open and
    /// being read, whichever IOHIDDevice object it was opened through.
    /// True when this interface was connected by hand (or remembered from a
    /// hand connection), not opened on its own through a profile.
    func wasConnectedByHand(_ device: IOHIDDevice) -> Bool {
        guard let key = openDevices.first(where: { $0.value.device === device })?.key ?? Self.deviceKey(device) else { return false }
        return forcedKeys.contains(key)
    }

    func isOpen(_ device: IOHIDDevice) -> Bool {
        if openDevices.values.contains(where: { $0.device === device }) { return true }
        guard let key = Self.deviceKey(device) else { return false }
        return openDevices[key] != nil
    }

    /// True when any of these interfaces (one physical device's, from
    /// `HIDDeviceRegistry.devices(for:)`) is being read. Per device, so one
    /// of two identical pads is not shown as connected because of the other.
    func isReading(anyOf devices: [IOHIDDevice]) -> Bool {
        devices.contains { isOpen($0) }
    }

    /// True when a gamepad with this vendor and product is being read,
    /// whichever interface object it was opened through. Matches every
    /// identical device; prefer `isReading(anyOf:)` for one device.
    func isReading(vendorID: Int32, productID: Int32) -> Bool {
        connectedGamepads.contains { $0.vendorID == vendorID && $0.productID == productID }
    }

    /// Connect a device the user picked from the Devices menu. Skips the
    /// "leave it to the GameController framework" wait, and when neither
    /// a profile nor the descriptor parser can describe the reports, reads
    /// them raw: every bit of the report becomes a button, so the scanner
    /// still finds whichever bit a control flips. A device GameController
    /// already lists is refused: reading it here too doubles every input.
    /// `insteadOfGameController` lifts that refusal for a pad the person
    /// chose to read here (see `readInsteadOfGameController`).
    @discardableResult
    func adopt(_ device: IOHIDDevice, remember: Bool = true, insteadOfGameController: Bool = false) -> Bool {
        guard let info = readDeviceInfo(device) else { return false }
        // The app's own virtual controller is never read as an input.
        if VirtualGamepad.isOwn(serial: IOHIDDeviceGetProperty(device, kIOHIDSerialNumberKey as CFString) as? String) { return false }
        if !insteadOfGameController, isListedByGameController(device) {
            ActivityLog.shared.info("Devices", "Not connecting \(info.productName) by hand: macOS GameController already reads it")
            return false
        }
        // A pad that also presents a keyboard can only be opened with Input
        // Monitoring; say that, once, instead of blaming another app.
        if Self.needsInputMonitoring(device),
           IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) != kIOHIDAccessTypeGranted {
            if !Self.inputMonitoringNoted.contains(info.key) {
                Self.inputMonitoringNoted.insert(info.key)
                ActivityLog.shared.info("Devices", "\(info.productName) also acts as a keyboard or mouse, so macOS lets InputConfig read it only with Input Monitoring (System Settings, Privacy & Security)")
            }
            awaitingInputMonitoring[info.key] = device
            awaitingByHand.insert(info.key)
            return false
        }
        if isOpen(device) {
            ActivityLog.shared.info("Devices", "\(info.productName) is already being read; nothing to connect")
            if remember { HIDDeviceRegistry.remember(device, true) }
            forcedKeys.insert(info.key)
            return false
        }
        let opened = handleDeviceAttached(device, forced: true)
        if opened {
            if remember {
                HIDDeviceRegistry.remember(device, true)
            }
            ActivityLog.shared.info("Devices", "Connected \(info.productName) (\(info.transport)) by hand")
        } else if !isOpen(device) {
            ActivityLog.shared.error("Devices", "Could not open \(info.productName); another app or driver may hold it")
        }
        return opened
    }

    // MARK: - Read directly instead of GameController

    /// Pads the person chose to read here although macOS GameController
    /// lists them, by `HIDDeviceRegistry.rememberKey`. For some third-party
    /// pads GameController passes along nothing, or less than the pad sends
    /// (a GameSir Nova Lite in its HID mode sends no presses). While such a
    /// pad is read here, GameController's copy of it reads as switched off
    /// (`readsDirectlyInstead(of:)`), so no press arrives twice. Empty
    /// unless someone picked Read Directly Instead in the Devices menu.
    nonisolated static let insteadOfGameControllerKey = "InputConfig.readInsteadOfGameController"
    @Published private(set) var insteadOfGameController: Set<String> =
        Set(UserDefaults.standard.stringArray(forKey: RawHIDGamepadService.insteadOfGameControllerKey) ?? [])

    /// Whether a pad from this vendor may be read here instead of through
    /// GameController: not one with GameController rules of its own (Xbox,
    /// PlayStation, Nintendo, Stadia, Luna), and not a Steam Controller,
    /// which has its own reader.
    static func mayReadInsteadOfGameController(vendorID: Int32, productID: Int32) -> Bool {
        !gameControllerVendors.contains(vendorID) && vendorID != 0x28DE
            && gameControllerKeywords(vendorID: vendorID, productID: productID) == nil
    }

    /// The same, for a device GameController lists right now.
    func mayReadInsteadOfGameController(_ device: IOHIDDevice) -> Bool {
        guard let info = readDeviceInfo(device) else { return false }
        return Self.mayReadInsteadOfGameController(vendorID: info.vendorID, productID: info.productID)
            && isListedByGameController(device)
    }

    /// Read this pad here instead of through GameController, and remember
    /// the choice. The choice is recorded first, so GameController's copy
    /// reads as off by the time the pad's own slot appears. True when the
    /// pad is read here now, or will be once Input Monitoring is on.
    @discardableResult
    func readInsteadOfGameController(_ device: IOHIDDevice) -> Bool {
        guard mayReadInsteadOfGameController(device), let info = readDeviceInfo(device),
              let key = HIDDeviceRegistry.rememberKey(for: device) else { return false }
        setInsteadOfGameController(key, true)
        let opened = adopt(device, insteadOfGameController: true)
        if opened {
            ActivityLog.shared.info("Devices", "Reading \(info.productName) directly instead of through macOS GameController; its GameController copy is switched off")
            return true
        }
        if isOpen(device) || awaitingInputMonitoring[info.key] != nil { return true }
        setInsteadOfGameController(key, false)
        return false
    }

    /// Whether a Scan that heard nothing should point at Read Directly
    /// Instead for a pad: one GameController lists, that may be read here,
    /// from which GameController has passed no press or stick move since
    /// it connected, after a wait long enough for a press to have come,
    /// and not one already offered since the app opened.
    nonisolated static func offersReadingDirectly(mayReadInstead: Bool, passedInput: Bool, alreadyOffered: Bool,
                                                  waited seconds: TimeInterval) -> Bool {
        mayReadInstead && !passedInput && !alreadyOffered && seconds >= 5
    }

    /// The connected pads GameController lists that may be read here
    /// instead and has passed nothing from since they connected, each once.
    func silentPadsReadableDirectly() -> [(device: IOHIDDevice, name: String, key: String)] {
        var found: [(device: IOHIDDevice, name: String, key: String)] = []
        for entry in HIDDeviceRegistry.shared.entries {
            for device in HIDDeviceRegistry.shared.devices(for: entry) {
                guard mayReadInsteadOfGameController(device), let controller = listedController(for: device),
                      !ControllerPowerService.shared.hasPassedInput(controller),
                      let key = HIDDeviceRegistry.rememberKey(for: device), !found.contains(where: { $0.key == key }) else { continue }
                found.append((device, entry.name, key))
            }
        }
        return found
    }

    /// Counts changes to the choices and to the pads open here, so a cached
    /// answer about GameController's copy is asked again.
    private(set) var insteadOfGameControllerRevision = 0

    private func setInsteadOfGameController(_ key: String, _ on: Bool) {
        insteadOfGameControllerRevision &+= 1
        if on { insteadOfGameController.insert(key) } else { insteadOfGameController.remove(key) }
        UserDefaults.standard.set(Array(insteadOfGameController).sorted(), forKey: Self.insteadOfGameControllerKey)
    }

    /// Reset Settings and Restore from Backup change the stored list; the
    /// set in memory follows.
    func reloadInsteadOfGameControllerFromDefaults() {
        let stored = Set(UserDefaults.standard.stringArray(forKey: Self.insteadOfGameControllerKey) ?? [])
        guard stored != insteadOfGameController else { return }
        insteadOfGameControllerRevision &+= 1
        insteadOfGameController = stored
    }

    /// Forgets the choice for this device, when it was made: called as the
    /// device stops being read by hand, so GameController's copy reads again.
    private func forgetInsteadOfGameController(_ device: IOHIDDevice) {
        guard !insteadOfGameController.isEmpty, let key = HIDDeviceRegistry.rememberKey(for: device),
              insteadOfGameController.contains(key) else { return }
        setInsteadOfGameController(key, false)
    }

    /// True when `controller` is GameController's copy of a pad read here
    /// instead: found the way `isListedByGameController` finds it, by the
    /// pad's HID product name.
    func readsDirectlyInstead(of controller: GCController) -> Bool {
        guard !insteadOfGameController.isEmpty else { return false }
        return openDevices.values.contains { pad in
            guard let device = pad.device, let key = HIDDeviceRegistry.rememberKey(for: device),
                  insteadOfGameController.contains(key) else { return false }
            return listedController(for: device) === controller
        }
    }

    /// Stop reading a device the user connected by hand and forget it.
    func release(_ device: IOHIDDevice) {
        forgetInsteadOfGameController(device)
        if let info = readDeviceInfo(device) {
            HIDDeviceRegistry.remember(device, false)
            ActivityLog.shared.info("Devices", "Disconnected \(info.productName)")
        }
        handleDeviceDetached(device)
    }

    /// Stop reading every open interface of one physical device (its
    /// interfaces from `HIDDeviceRegistry.devices(for:)`) and forget the
    /// manual connection. Other devices with the same vendor and product
    /// are left alone.
    func release(devices: [IOHIDDevice]) {
        var logged = false
        for device in devices {
            forgetInsteadOfGameController(device)
            HIDDeviceRegistry.remember(device, false)
            guard isOpen(device) else { continue }
            if !logged, let info = readDeviceInfo(device) {
                ActivityLog.shared.info("Devices", "Disconnected \(info.productName)")
                logged = true
            }
            handleDeviceDetached(device)
        }
    }

    /// Stop reading every open interface of this vendor/product and forget
    /// the manual connection. Affects every identical device; prefer
    /// `release(devices:)` for one device.
    func release(vendorID: Int32, productID: Int32) {
        for gamepad in openDevices.values where gamepad.vendorID == vendorID && gamepad.productID == productID {
            guard let device = gamepad.device else { continue }
            forgetInsteadOfGameController(device)
            HIDDeviceRegistry.remember(device, false)
            ActivityLog.shared.info("Devices", "Disconnected \(gamepad.productName)")
            handleDeviceDetached(device)
        }
        var set = HIDDeviceRegistry.rememberedPairs()
        set.remove(HIDDeviceRegistry.pairKey(vendorID: vendorID, productID: productID))
        UserDefaults.standard.set(Array(set).sorted(), forKey: HIDDeviceRegistry.rememberedKey)
    }

    /// Called by `HIDDeviceRegistry` when any HID device leaves. Devices
    /// outside this service's gamepad filter were opened through the
    /// registry's device object, so only the registry sees them go.
    func deviceWentAway(_ device: IOHIDDevice) {
        // A pad still waiting for Input Monitoring was never opened, so it
        // is pruned here before the open check sends the rest away.
        pruneAwaitingInputMonitoring(device)
        guard isOpen(device) else { return }
        handleDeviceDetached(device)
    }

    /// Forgets a departed device among those waiting for Input Monitoring,
    /// by its key as well as by object: the registry's device object for
    /// the same interface is not this service's.
    private func pruneAwaitingInputMonitoring(_ device: IOHIDDevice) {
        guard !awaitingInputMonitoring.isEmpty else { return }
        let key = Self.deviceKey(device)
        awaitingInputMonitoring = awaitingInputMonitoring.filter { $0.value !== device && $0.key != key }
    }

    /// Returns true when the device ended up open and reading.
    @discardableResult
    private func handleDeviceAttached(_ device: IOHIDDevice, forced: Bool = false,
                                      afterGameControllerWait: Bool = false) -> Bool {
        // The app's own virtual controller is never read as an input.
        if VirtualGamepad.isOwn(serial: IOHIDDeviceGetProperty(device, kIOHIDSerialNumberKey as CFString) as? String) { return false }
        guard let info = readDeviceInfo(device) else { return false }
        // A device the user connected by hand before is treated as forced
        // every time it comes back.
        let forced = forced || HIDDeviceRegistry.isRemembered(device)

        if openDevices[info.key] != nil {
            if forced { forcedKeys.insert(info.key) }
            return false
        }

        if !forced {
            if isListedByGameController(device) {
                awaitingGameController.remove(info.key)
                return false
            }
            // GameController often lists a controller a moment after IOKit
            // reports it. For vendors it supports, and any gamepad macOS
            // says GameController reads, wait briefly and look again before
            // reading the device here.
            let gameControllerSupports = Self.gameControllerSupports(device, vendorID: info.vendorID)
            if !afterGameControllerWait && (Self.gameControllerVendors.contains(info.vendorID) || gameControllerSupports) {
                awaitingGameController.insert(info.key)
                DispatchQueue.main.asyncAfter(deadline: .now() + grace(vendorID: info.vendorID, productID: info.productID, supported: gameControllerSupports)) { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.awaitingGameController.remove(info.key) != nil else { return }
                        if self.handleDeviceAttached(device, afterGameControllerWait: true) {
                            ActivityLog.shared.info("Devices", "Reading \(info.productName) directly: GameController does not list it")
                        }
                    }
                }
                return false
            }
            awaitingGameController.remove(info.key)
            // A gamepad GameController reads under another name than its
            // HID one (the name match above misses it): left to
            // GameController while it lists a controller, or every press
            // arrived twice, on two slots with two layouts (an 8BitDo's
            // back button as RB on the second). Connecting it from the
            // Devices menu still reads it here.
            if gameControllerSupports, !VirtualGamepad.realControllers().isEmpty {
                ActivityLog.shared.info("Devices", "Not reading \(info.productName) directly: macOS GameController supports it. Connect it from the Devices menu to read it here instead")
                return false
            }
        }

        // A Bluetooth pad that reconnects can attach before the removal of
        // its previous connection is delivered. The old interface at the
        // same location with the same identity is gone from the registry,
        // so close it now rather than leave a dead slot behind.
        for stale in openDevices.values where stale.id != info.key
            && stale.vendorID == info.vendorID && stale.productID == info.productID {
            guard let staleDevice = stale.device,
                  Self.location(of: staleDevice) == info.locationID,
                  !Self.isLive(staleDevice) else { continue }
            handleDeviceDetached(staleDevice)
        }

        // A Logitech wheel in Driving Force EX compatibility mode: switched to
        // its own mode, as Linux and SDL do. It re-attaches under its own
        // product ID moments later and is read then. Once per connection; if
        // it does not come back, it is read as it is.
        // Opening a wheel that also lists a keyboard collection would raise
        // the Input Monitoring prompt on plug-in (the gate below); such a
        // wheel stays in compatibility mode until the person connects it.
        if LogitechWheel.isWheel(vendor: info.vendorID, product: info.productID) {
            let bcd = (IOHIDDeviceGetProperty(device, kIOHIDVersionNumberKey as CFString) as? NSNumber)?.intValue ?? 0
            let command = LogitechWheel.nativeModeCommand(product: info.productID, bcdDevice: bcd)
            if Self.wheelSwitchDue(&wheelsSwitched, location: info.locationID, hasCommand: command != nil, now: Date()),
               let switchTo = command, !Self.blockedByInputMonitoring(device) {
                // A report can only be sent to an open device; it is closed
                // again at once, since the wheel re-attaches as a new one.
                var kr = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone))
                if kr == kIOReturnSuccess {
                    // The G923's switch goes on report 0x30 (hid-lg4ff.c "Report
                    // ID must be 0x30"); IOKit takes the ID at byte 0 for a
                    // numbered report. Which framing this wheel honors is not
                    // yet measured, so a refusal is retried without the ID
                    // byte and both results are logged.
                    var bytes = switchTo.reportID == 0 ? switchTo.bytes : [switchTo.reportID] + switchTo.bytes
                    kr = HIDWrite.setReport(device, kIOHIDReportTypeOutput, CFIndex(switchTo.reportID), &bytes, bytes.count)
                    if kr != kIOReturnSuccess, switchTo.reportID != 0 {
                        ActivityLog.shared.info("Devices", "\(info.productName): mode switch on report \(String(format: "0x%02X", switchTo.reportID)) with the ID byte refused (error \(kr)); trying without it")
                        var bare = switchTo.bytes
                        kr = HIDWrite.setReport(device, kIOHIDReportTypeOutput, CFIndex(switchTo.reportID), &bare, bare.count)
                    }
                    IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
                }
                ActivityLog.shared.info("Devices", kr == kIOReturnSuccess
                    ? "\(info.productName): a Logitech \(switchTo.name) in compatibility mode; switched it to its own mode"
                    : "\(info.productName): could not switch the \(switchTo.name) out of compatibility mode (error \(kr)); reading it as it is")
                if kr == kIOReturnSuccess {
                    // Stamped only now: a switch that could not be written
                    // is tried again at the next plug-in.
                    wheelsSwitched[info.locationID] = Date()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                        MainActor.assumeIsolated {
                            guard let self, Self.isLive(device) else { return }
                            _ = self.handleDeviceAttached(device, forced: forced, afterGameControllerWait: true)
                        }
                    }
                    return false
                }
            }
        }

        // First pass: hand-coded profile lookup, for the few controllers
        // whose reports the descriptor does not describe (8BitDo XInput,
        // GameCube adapter, Switch 2 Pro, DualShock 3).
        var profile = ControllerProfileDatabase.profile(
            forVendor: info.vendorID,
            product: info.productID,
            transport: info.transport
        )
        // A pad an existing preset was made on with the earlier numbering
        // keeps it (the descriptor passes below), so those rows still fire.
        if profile?.layout == .eightBitDo,
           HIDDeviceRegistry.keepsLegacyNumbering(vendorID: info.vendorID, productID: info.productID) {
            profile = nil
        }

        // The 2026 Steam Controller: only its controller interface, not the
        // keyboard and mouse it offers for lizard mode.
        if profile?.layout == .steamController2026 {
            // Over Bluetooth every collection can come as one device whose
            // first collection is the keyboard, so the usage pairs count too.
            let page = (IOHIDDeviceGetProperty(device, kIOHIDPrimaryUsagePageKey as CFString) as? NSNumber)?.intValue ?? 0
            let usage = (IOHIDDeviceGetProperty(device, kIOHIDPrimaryUsageKey as CFString) as? NSNumber)?.intValue ?? 0
            let pairs = (IOHIDDeviceGetProperty(device, kIOHIDDeviceUsagePairsKey as CFString) as? [[String: Any]]) ?? []
            let vendorPair = pairs.contains { (($0[kIOHIDDeviceUsagePageKey as String] as? NSNumber)?.intValue ?? 0) >= 0xFF00 }
            guard page >= 0xFF00 || vendorPair || (page == 0x01 && (usage == 0x04 || usage == 0x05)) else {
                ActivityLog.shared.info("Devices", "\(info.productName): skipped an interface that is only its keyboard or mouse (lizard mode)")
                return false
            }
            // The Puck's pogo-pin interface (vendor page 0xFF00, usage 2)
            // is the charging contact, not a controller; SDL and the kernel
            // skip it too.
            if Self.isSteamController2026Dongle(info.productID), page == 0xFF00, usage == 0x02 {
                ActivityLog.shared.info("Devices", "\(info.productName): skipped the Puck's charging contact interface")
                return false
            }
        }

        // A Logitech wheel: its own descriptor, with the separate pedal
        // fields added where it names only a combined axis, and steering
        // and pedals on the one wheel plan (LogitechWheel). Ahead of the
        // GameControllerDB, whose rows treat a wheel as a gamepad.
        if profile == nil, LogitechWheel.isWheel(vendor: info.vendorID, product: info.productID),
           let original = IOHIDDeviceGetProperty(device, kIOHIDReportDescriptorKey as CFString) as? Data,
           let parsed = HIDDescriptorParser.parseExtended(original) {
            let pedals = LogitechWheel.addSeparatePedals(parsed, descriptorLength: original.count,
                                                         vendor: info.vendorID, product: info.productID)
            let wheel = LogitechWheel.normalize(pedals, product: info.productID)
            var layout = wheel.legacyLayout
            layout.extended = wheel
            profile = ControllerProfile(
                identifier: "logitech-wheel-\(info.productID)",
                displayName: info.productName,
                vendorID: info.vendorID,
                productMatches: [.exact(info.productID)],
                layout: .generic(layout),
                physicalButtonNames: genericButtonNames(for: layout)
            )
        }
        // Contour jog and shuttle controllers and 3Dconnexion 6DoF mice:
        // their descriptors flag held positions and counters as relative
        // axes; MacroPadLayouts reads them as what they are.
        if profile == nil,
           let original = IOHIDDeviceGetProperty(device, kIOHIDReportDescriptorKey as CFString) as? Data,
           let parsed = HIDDescriptorParser.parseExtended(original),
           MacroPadLayouts.applies(vendorID: info.vendorID, productID: info.productID, parsed) {
            let plan = MacroPadLayouts.normalize(parsed, vendorID: info.vendorID, productID: info.productID)
            var layout = plan.legacyLayout
            layout.extended = plan
            profile = ControllerProfile(
                identifier: "macropad-\(info.vendorID)-\(info.productID)",
                displayName: info.productName,
                vendorID: info.vendorID,
                productMatches: [.exact(info.productID)],
                layout: .generic(layout),
                physicalButtonNames: genericButtonNames(for: layout)
            )
        }

        // A Thrustmaster base in native mode: steering and pedals on the
        // same plan as the Logitech wheels (ThrustmasterWheel).
        if profile == nil, ThrustmasterWheel.isWheel(vendor: info.vendorID, product: info.productID),
           let original = IOHIDDeviceGetProperty(device, kIOHIDReportDescriptorKey as CFString) as? Data,
           let parsed = HIDDescriptorParser.parseExtended(original) {
            let wheel = ThrustmasterWheel.normalize(parsed)
            var layout = wheel.legacyLayout
            layout.extended = wheel
            profile = ControllerProfile(
                identifier: "thrustmaster-wheel-\(info.productID)",
                displayName: info.productName,
                vendorID: info.vendorID,
                productMatches: [.exact(info.productID)],
                layout: .generic(layout),
                physicalButtonNames: genericButtonNames(for: layout)
            )
        }

        // An Xbox pad over Bluetooth that GameController does not list: the
        // hand written layout, which knows every firmware's report shape.
        if profile == nil, XboxBluetoothLayout.isXboxBluetooth(vendorID: info.vendorID, productID: info.productID),
           info.transport.localizedCaseInsensitiveContains("Bluetooth") {
            profile = XboxBluetoothLayout.profile(productID: info.productID, productName: info.productName)
            ActivityLog.shared.info("Devices", "\(info.productName): read with the Xbox Bluetooth layout")
        }

        // A third party PlayStation pad or stick: asked for its capability
        // report (feature 0x03), which names its protocol and kind, and read
        // with the DualShock 4 or third party DualSense layout when it
        // answers. A pad that does not answer goes on to the rows below.
        // The probe opens the device, so a stick that also lists a keyboard
        // collection is not probed without Input Monitoring (see the gate
        // below): opening it would raise the prompt on plug-in.
        if profile == nil, PlayStationCapabilityProbe.shouldProbe(vendorID: info.vendorID, productID: info.productID),
           !Self.blockedByInputMonitoring(device),
           let caps = PlayStationCapabilityProbe.probe(device, name: info.productName) {
            profile = PlayStationCapabilityProbe.profile(for: caps, vendorID: info.vendorID, productID: info.productID,
                                                         productName: info.productName)
        }

        // Second pass: SDL's GameControllerDB, which knows which of a
        // DirectInput pad's buttons is A, which axis is the right stick, and
        // so on, for pads whose descriptors only say "button 3".
        if profile == nil,
           let descriptor = IOHIDDeviceGetProperty(device, kIOHIDReportDescriptorKey as CFString) as? Data {
            let version = (IOHIDDeviceGetProperty(device, kIOHIDVersionNumberKey as CFString) as? NSNumber)?.int32Value
            profile = SDLGameControllerDB.profile(descriptor: descriptor,
                                                  vendorID: info.vendorID,
                                                  productID: info.productID,
                                                  version: version,
                                                  productName: info.productName)
            if profile != nil {
                ActivityLog.shared.info("Devices", "\(info.productName): button names from the SDL GameControllerDB")
            }
        }

        // Third pass: if nothing above matched, ask the HID descriptor
        // parser to synthesize a generic layout. This lets unknown gamepads
        // work without code changes: older retro pads, racing wheels, and
        // the long tail of obscure controllers users report.
        if profile == nil {
            if let descriptor = IOHIDDeviceGetProperty(device, kIOHIDReportDescriptorKey as CFString) as? Data,
               // A device connected by hand before 1.7 that 1.6 read bit by
               // bit stays that way (its presets use the bit numbers).
               !(forced && HIDDeviceRegistry.wasRememberedBefore17(device) && !HIDDescriptorParser.readableBefore17(descriptor)),
               let layout = HIDDescriptorParser.parse(descriptor) {
                profile = ControllerProfile(
                    identifier: "generic-hid-\(info.vendorID)-\(info.productID)",
                    displayName: info.productName,
                    vendorID: info.vendorID,
                    productMatches: [.exact(info.productID)],
                    layout: .generic(layout),
                    physicalButtonNames: genericButtonNames(for: layout)
                )
            }
        }

        // Last resort for a manual connection: no layout at all, so read
        // the report as a bit field. reportSize 1 lets any report length
        // through the decoder's guard; bits past the payload are skipped.
        if profile == nil && forced {
            let declared = (IOHIDDeviceGetProperty(device, kIOHIDMaxInputReportSizeKey as CFString) as? NSNumber)?.intValue ?? 8
            let bits = max(8, min(declared, 16)) * 8
            let raw = ControllerProfile.GenericLayout(
                buttonBitOffsets: Array(0..<bits),
                axisByteOffsets: [], axisByteWidths: [], axisIsSignedFlags: [],
                hatByteOffset: nil, triggerByteOffsets: [],
                reportSize: 1, hasReportID: false)
            profile = ControllerProfile(
                identifier: "raw-hid-\(info.vendorID)-\(info.productID)",
                displayName: info.productName,
                vendorID: info.vendorID,
                productMatches: [.exact(info.productID)],
                layout: .generic(raw),
                physicalButtonNames: (0..<bits).map { "Bit \($0)" }
            )
            ActivityLog.shared.warning("Devices", "\(info.productName) has no readable layout; reading its reports bit by bit")
        }

        if profile == nil {
            let undef = UnidentifiedDevice(
                id: info.key,
                vendorID: info.vendorID,
                productID: info.productID,
                productName: info.productName
            )
            // Cache the object->key mapping for unidentified devices too,
            // so detach can resolve the key and remove the published slot.
            // Without this, unplugged unidentified devices lingered forever.
            deviceLookupLock.lock()
            deviceToKey[ObjectIdentifier(device)] = info.key
            deviceLookupLock.unlock()
            if !unidentifiedDevices.contains(undef) {
                unidentifiedDevices.append(undef)
            }
            return false
        }

        // A device with a keyboard or keypad collection (some arcade sticks
        // and macro pads list one beside the gamepad) can be opened only
        // with Input Monitoring, which InputConfig asks for only when the
        // person clicks that pad in the Devices menu; opening it without
        // that would raise the prompt on its own. Its keys still reach
        // presets through the Accessibility event path.
        // Where the person already allowed Input Monitoring (1.5 read these
        // pads then), it is read as before. The check never prompts.
        if Self.needsInputMonitoring(device),
           IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) != kIOHIDAccessTypeGranted {
            ActivityLog.shared.info("Devices", "Not reading \(info.productName) directly: it also acts as a keyboard or mouse, which needs Input Monitoring")
            // Read as soon as Input Monitoring is allowed.
            awaitingInputMonitoring[info.key] = device
            return false
        }

        // Open the device. Pass kIOHIDOptionsTypeNone so other consumers
        // (including macOS background services) can keep reading the
        // same device. Empirically this is what we need for 8BitDo
        // controllers to work alongside system controller agents.
        let openResult = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone))
        guard openResult == kIOReturnSuccess else { return false }

        sendStartupCommands(device, profile: profile, vendorID: info.vendorID, productID: info.productID)

        // Player 1 of an SDL-matched multi-player adapter: the other
        // players' reports go to their own pads, so their controls are not
        // listed as player 1's extra buttons and axes, which never fired.
        // A descriptor-read adapter too: a player's array buttons were kept
        // on player 1, where they never fired.
        if let current = profile, current.identifier.hasPrefix("sdl-") || current.identifier.hasPrefix("generic-hid-"),
           case .generic(let mainLayout) = current.layout, var plan = mainLayout.extended,
           let descriptor = IOHIDDeviceGetProperty(device, kIOHIDReportDescriptorKey as CFString) as? Data {
            let playerIDs = Set(HIDDescriptorParser.playerLayouts(descriptor).map(\.reportID))
            if !playerIDs.isEmpty {
                plan.reports.removeAll { $0.reportID.map { playerIDs.contains($0) } ?? false }
                var generic = plan.legacyLayout
                generic.extended = plan
                let topButton = plan.buttonIndices.max() ?? -1
                profile = ControllerProfile(
                    identifier: current.identifier,
                    displayName: current.displayName,
                    vendorID: current.vendorID,
                    productMatches: current.productMatches,
                    layout: .generic(generic),
                    physicalButtonNames: current.identifier.hasPrefix("sdl-")
                        ? SDLGameControllerDB.buttonNames(count: topButton + 1, isXbox: current.vendorID == 0x045E) : current.physicalButtonNames)
            }
        }

        let gamepad = RawHIDGamepad(
            device: device,
            id: info.key,
            vendorID: info.vendorID,
            productID: info.productID,
            productName: info.productName,
            manufacturer: info.manufacturer,
            transport: info.transport,
            profile: profile
        )
        openDevices[info.key] = gamepad
        if !forced, Self.gameControllerSupports(device, vendorID: info.vendorID) { supportedOpenedAt[info.key] = Date() }
        if forced { forcedKeys.insert(info.key) }

        // Build a callback lookup table so the report handler can
        // resolve `sender → gamepad` in O(1) without touching @Published
        // state or hopping to the main actor.
        // A second (third...) player on the same interface gets a pad of
        // its own, read from its own report ID.
        var players: [Int: RawHIDGamepad] = [:]
        if case .generic(let mainLayout)? = profile?.layout,
           let descriptor = IOHIDDeviceGetProperty(device, kIOHIDReportDescriptorKey as CFString) as? Data {
            // At most 8 players: the ID below shifts 0x10 + n into the top
            // byte, which wraps past 240 players and collides with the main
            // pad. Any further player reports are ignored.
            let playerLayouts = Array(HIDDescriptorParser.playerLayouts(descriptor).prefix(8))
            let playerIDs = Set(playerLayouts.map(\.reportID))
            // A pad matched by its SDL GameControllerDB row: each other
            // player is read with player 1's mapped report under its own
            // ID, so its face buttons and right stick match player 1's. The
            // plain descriptor layout put them elsewhere and named them
            // "Button 0".
            let sdlPlan = (profile?.identifier.hasPrefix("sdl-") == true) ? mainLayout.extended : nil
            let sdlPrimary = sdlPlan?.reports.first { $0.reportID.map { !playerIDs.contains($0) } ?? false }
            for (n, player) in playerLayouts.enumerated() {
                let number = n + 2
                var layout = player.layout
                var names = genericButtonNames(count: player.layout.buttonBitOffsets.count)
                if let sdlPlan, var report = sdlPrimary, let primaryID = report.reportID,
                   HIDDescriptorParser.reportsShareLayout(descriptor, primaryID, player.reportID) {
                    report.reportID = player.reportID
                    let plan = HIDExtendedLayout(usesReportIDs: sdlPlan.usesReportIDs, reports: [report])
                    layout = plan.legacyLayout
                    layout.extended = plan
                    names = profile?.physicalButtonNames ?? names
                }
                players[player.reportID] = RawHIDGamepad(
                    device: device,
                    id: info.key ^ (UInt64(0x10 + n) << 56),
                    vendorID: info.vendorID,
                    productID: info.productID,
                    productName: "\(info.productName) (player \(number))",
                    manufacturer: info.manufacturer,
                    transport: info.transport,
                    profile: ControllerProfile(
                        identifier: "generic-hid-\(info.vendorID)-\(info.productID)-player\(number)",
                        displayName: "\(info.productName) (player \(number))",
                        vendorID: info.vendorID,
                        productMatches: [.exact(info.productID)],
                        layout: .generic(layout),
                        physicalButtonNames: names
                    )
                )
            }
            if !players.isEmpty {
                ActivityLog.shared.info("Devices", "\(info.productName): \(players.count + 1) players on one connection, each in its own slot")
            }

        }

        deviceLookupLock.lock()
        deviceToKey[ObjectIdentifier(device)] = info.key
        gamepadsByKey[info.key] = gamepad
        playerPads[info.key] = players.isEmpty ? nil : players
        deviceLookupLock.unlock()
        // Now that it is listed, a 2026 pad that arrived while a preset
        // runs gets its lizard-mode keep-alive (the start-up check ran
        // before it was listed and saw no pad).
        if gamepad.profile?.layout == .steamController2026 { ensureSteam2026LizardTimer() }

        // Query the device's declared max input report size. Fight
        // sticks and racing wheels can declare 128+ byte reports; a
        // fixed 64-byte buffer truncates them mid-decode and produces
        // wrong state. Fall back to our floor for devices that don't
        // declare the key.
        let declaredMax = (IOHIDDeviceGetProperty(device, kIOHIDMaxInputReportSizeKey as CFString) as? NSNumber)?.intValue ?? 0
        let bufferSize = max(minimumReportBufferSize, declaredMax)
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        buffer.initialize(repeating: 0, count: bufferSize)
        reportBuffers[info.key] = buffer
        reportBufferSizes[info.key] = bufferSize

        // A Puck slot waits for a controller before it is offered as one.
        // Marked before the device is scheduled: its reports now arrive on
        // the report thread at once, not after this function returns.
        let puckSlot = profile?.layout == .steamController2026 && Self.isSteamController2026Dongle(info.productID)
        if puckSlot {
            deviceLookupLock.lock()
            dormantKeys.insert(info.key)
            deviceLookupLock.unlock()
        }

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        // On the report thread, where its reports arrive: on the main run
        // loop each one woke the main thread, up to 1000 a second from an
        // idle XInput pad.
        RawHIDReportThread.shared.sync {
            IOHIDDeviceRegisterInputReportCallback(
                device,
                buffer,
                bufferSize,
                rawHIDInputReportCallback,
                selfPtr
            )
            IOHIDDeviceScheduleWithRunLoop(device,
                                           RawHIDReportThread.shared.loop,
                                           RawHIDReportThread.mode)
        }

        if !puckSlot { connectedGamepads.append(gamepad) }
        connectedGamepads.append(contentsOf: players.sorted { $0.key < $1.key }.map(\.value))
        unidentifiedDevices.removeAll { $0.id == info.key }
        return true
    }

    private func handleDeviceDetached(_ device: IOHIDDevice) {
        // A pad still waiting for Input Monitoring is no longer there to read.
        pruneAwaitingInputMonitoring(device)
        // Resolve the key from the cached table rather than re-reading it
        // from the dying device. IOKit frequently fails property reads for
        // an already-departed USB device, and the old early-return on that
        // failure leaked the report buffer, device handle, lookup entries, and
        // the published slot. Clear lookup tables FIRST so an in-flight HID
        // callback can't resolve a gamepad and dereference a soon-to-be-
        // released IOHIDDevice.
        //
        // The key names one interface connection, so only the entry for the
        // interface that is leaving is cleared: a reconnected pad or the
        // other port of a two-port adapter at the same location is kept.
        //
        // On the report thread, between two reports: a report decoded there
        // after the reset below held the leaving pad's buttons again.
        var key: UInt64?
        var portIDs: Set<UInt64> = []
        RawHIDReportThread.shared.sync { (key, portIDs) = forgetLeavingDevice(device) }

        guard let key else { return }

        // A Steam Controller 2026 rumble still running would keep writing
        // report 0x80 to the closed device until its end time.
        Self.steam2026Queue.async { [weak self] in
            guard let self, let entry = self.steam2026Rumble.removeValue(forKey: key) else { return }
            entry.timer.cancel()
        }

        forcedKeys.remove(key)
        awaitingGameController.remove(key)
        let closing = openDevices.removeValue(forKey: key)?.device
        let buf = reportBuffers.removeValue(forKey: key)
        // On the report thread too: a report in flight there still reads the
        // buffer, so it is freed only once the device is off that loop.
        RawHIDReportThread.shared.sync {
            if let closing {
                IOHIDDeviceUnscheduleFromRunLoop(closing,
                                                 RawHIDReportThread.shared.loop,
                                                 RawHIDReportThread.mode)
                IOHIDDeviceClose(closing, IOOptionBits(kIOHIDOptionsTypeNone))
            }
            buf?.deallocate()
        }
        reportBufferSizes.removeValue(forKey: key)
        connectedGamepads.removeAll { $0.id == key || portIDs.contains($0.id) }
        unidentifiedDevices.removeAll { $0.id == key }
    }

    /// Adds or removes the gamepads for ports 2 to 4 of a GameCube adapter
    /// to match which ports have a pad plugged in.
    private func syncGameCubePorts(key: UInt64, occupied: Set<Int>) {
        deviceLookupLock.lock()
        gameCubePortSyncPending.remove(key)
        var ports = gameCubePorts[key] ?? [:]
        deviceLookupLock.unlock()
        deviceLookupLock.lock()
        let listed = gamepadsByKey[key]
        deviceLookupLock.unlock()
        guard let adapter = openDevices[key] ?? listed else { return }

        var added: [RawHIDGamepad] = []
        var removedIDs: Set<UInt64> = []
        for port in 2...4 {
            if occupied.contains(port), ports[port] == nil {
                // A distinct ID per port; registry entry IDs never use the top byte.
                let portID = key ^ (UInt64(port) << 56)
                let portProfile = ControllerProfileDatabase.gameCubeAdapterPort(port)
                let pad: RawHIDGamepad
                if let device = adapter.device {
                    pad = RawHIDGamepad(
                        device: device,
                        id: portID,
                        vendorID: adapter.vendorID,
                        productID: adapter.productID,
                        productName: adapter.productName,
                        manufacturer: adapter.manufacturer,
                        transport: adapter.transport,
                        profile: portProfile
                    )
                } else {
                    // A synthetic adapter's ports are synthetic too.
                    pad = RawHIDGamepad(testProfile: portProfile, vendorID: adapter.vendorID,
                                        productID: adapter.productID, transport: adapter.transport,
                                        id: portID, productName: adapter.productName)
                }
                ports[port] = pad
                added.append(pad)
                ActivityLog.shared.info("Devices", "GameCube adapter: controller plugged into port \(port)")
            } else if !occupied.contains(port), let pad = ports.removeValue(forKey: port) {
                pad.resetState()
                removedIDs.insert(pad.id)
                ActivityLog.shared.info("Devices", "GameCube adapter: controller unplugged from port \(port)")
            }
        }

        deviceLookupLock.lock()
        gameCubePorts[key] = ports.isEmpty ? nil : ports
        deviceLookupLock.unlock()
        if !removedIDs.isEmpty { connectedGamepads.removeAll { removedIDs.contains($0.id) } }
        connectedGamepads.append(contentsOf: added)
    }

    /// Close every automatically opened gamepad that GameController now
    /// lists. Devices connected by hand stay open.
    private func yieldToGameController(connectedName: String? = nil) {
        // The one pad a newly listed controller can be: GameController lists
        // a pad it supports under a name of its own, so the newest such pad
        // opened here moments ago. Not when the controller is a first-party
        // pad, which is another device (an Xbox or PlayStation pad turned on
        // meanwhile closed a pad GameController never lists).
        let firstParty: Bool = {
            guard let name = connectedName else { return true }
            return ["xbox", "dualsense", "dualshock", "pro controller", "joy-con", "stadia", "luna", "access controller"]
                .contains { name.contains($0) }
        }()
        let lateCandidate = firstParty ? nil : supportedOpenedAt
            .filter { Date().timeIntervalSince($0.value) < 10 && !forcedKeys.contains($0.key) }
            .max { $0.value < $1.value }?.key
        for gamepad in openDevices.values {
            guard let device = gamepad.device else { continue }
            // A pad GameController supports by name that was connected by
            // hand during its grace wait (it seemed to do nothing) is handed
            // back too, and forgotten, or it was read twice from then on.
            let gameControllerPad = Self.gameControllerKeywords(vendorID: gamepad.vendorID,
                                                                productID: gamepad.productID) != nil
            guard !forcedKeys.contains(gamepad.id) || gameControllerPad else { continue }
            // A pad GameController supports but names its own way, opened
            // here moments ago because GameController was slow to list it:
            // the controller that just appeared is that pad.
            let listedLate = lateCandidate == gamepad.id
            guard listedLate || isListedByGameController(device) else { continue }
            supportedOpenedAt[gamepad.id] = nil
            if forcedKeys.contains(gamepad.id) { HIDDeviceRegistry.remember(device, false) }
            ActivityLog.shared.info("Devices", "GameController now reads \(gamepad.productName); stopped reading it directly")
            handleDeviceDetached(device)
        }
    }

    // MARK: - Report dispatch (non-isolated)

    /// Decode a raw HID input report and write the result into the
    /// matching `RawHIDGamepad`. Called from `rawHIDInputReportCallback`
    /// on the report thread (the devices are scheduled there, see
    /// `handleDeviceAttached`); deliberately non-isolated so we don't pay a
    /// Task creation cost for every report.
    nonisolated func dispatchReport(deviceRef: IOHIDDevice,
                                    reportID: UInt32,
                                    reportPointer: UnsafeMutablePointer<UInt8>,
                                    length: CFIndex) {
        deviceLookupLock.lock()
        let key = deviceToKey[ObjectIdentifier(deviceRef)]
        deviceLookupLock.unlock()
        guard let key else { return }
        dispatch(key: key, reportID: reportID, reportPointer: reportPointer, length: length)
    }

    /// The dispatcher proper, by interface key, so a synthetic pad with no
    /// IOHIDDevice (the replay hook) takes the same path as a real one.
    nonisolated func dispatch(key: UInt64,
                              reportID: UInt32,
                              reportPointer: UnsafeMutablePointer<UInt8>,
                              length: CFIndex) {
        deviceLookupLock.lock()
        let decoding = !decodeReasons.isEmpty
        let pad = gamepadsByKey[key]
        let known = pad != nil
        let isAdapter = pad.map {
            $0.vendorID == 0x057E && $0.productID == ControllerProfileDatabase.gameCubeAdapterProductID
        } ?? false
        // A report byte for byte the same as the interface's last one, for a
        // layout whose state is only its bytes, is done here: an idle XInput
        // pad sends its unchanged 20 bytes up to 1000 times a second, and
        // each one was copied into a Data, decoded into fresh button, axis
        // and hat dictionaries and merged under the pad's lock, about ten
        // allocations and three lock turns per report on the main thread
        // while the pad sat untouched. After the compare an unchanged report
        // costs the memcmp alone. The saved report is what a decode start
        // replays, so the state always matches it. With nothing decoding
        // the compare still runs, so a changed report can count as use for
        // the idle disconnect (a game reading the pad while the app sits).
        var unchanged = false
        let bytesOnly = pad.map { !isAdapter && playerPads[key] == nil && Self.stateIsOnlyBytes($0) } ?? false
        if bytesOnly, let last = lastReports[key]?[reportID], last.count == length {
            unchanged = last.withUnsafeBufferPointer { memcmp($0.baseAddress, reportPointer, length) == 0 }
        }
        // Copied in place, so a steady stream allocates nothing.
        if known, !unchanged {
            lastReports[key, default: [:]][reportID, default: []]
                .overwrite(with: UnsafeBufferPointer(start: reportPointer, count: length))
        }
        let steam2026 = pad.flatMap { pad in
            pad.profile?.layout == .steamController2026 ? pad : nil
        }
        deviceLookupLock.unlock()
        #if DEBUG
        if let pad, HIDCapture.target != nil, HIDCapture.matches(vendorID: pad.vendorID, productID: pad.productID) {
            HIDCapture.log("\(HIDCapture.elapsedMs) in \(String(format: "%02x", reportID)) \(HIDCapture.hex(Array(UnsafeBufferPointer(start: reportPointer, count: length))))")
        }
        #endif

        guard known, !unchanged else { return }
        let data = Data(bytes: reportPointer, count: length)
        // Nobody reading: skip the work, except the GameCube adapter's port
        // bookkeeping, which decides which ports show as pads. It decodes
        // nothing then.
        guard decoding else {
            if isAdapter { dispatchGameCubePorts(data, key: key, decode: false) }
            // A changed report while nothing decodes: the idle disconnect
            // learns of a pad in use, from a decode at most once a second.
            if bytesOnly, let pad, let profile = pad.profile {
                ControllerPowerService.shared.noteRawReport(key: key) {
                    HIDReportDecoder.decode(report: data, profile: profile)
                }
            }
            // A 2026 Steam Controller's state reports too, so a pad played
            // in a Steam game while nothing here decodes it counts as in use.
            if let pad = steam2026, let profile = pad.profile, let first = data.first, [0x42, 0x45, 0x47].contains(first) {
                ControllerPowerService.shared.noteRawReport(key: key) {
                    HIDReportDecoder.decode(report: data, profile: profile)
                }
            }
            // A Puck slot still notices a controller arriving or leaving.
            if let pad = steam2026, let profile = pad.profile, data.first != 0x42, data.first != 0x45, data.first != 0x47 {
                handleSteam2026Report(data, key: key, gamepad: pad, profile: profile)
            } else if steam2026 != nil, dormantSteam2026(key) {
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated { self?.setSteam2026Dormant(key, false) }
                }
            }
            return
        }
        decodeReport(data, key: key)
    }

    /// Layouts whose pad state is a function of the report bytes alone, so
    /// a repeat of the last report changes nothing and need not be decoded.
    /// Left out: Stream Decks and descriptor pads with relative axes (a
    /// repeated report is another turn), the 2026 Steam Controller (its
    /// reports carry the IMU and a Puck's arrivals) and the GameCube adapter
    /// (its ports are read from every report, and it is excluded by its
    /// IDs at the call site).
    /// A descriptor pad's relative axes are read from the pad, worked out
    /// once at attach: they were built again for every report, unchanged
    /// ones included, about six allocations each.
    nonisolated private static func stateIsOnlyBytes(_ pad: RawHIDGamepad) -> Bool {
        switch pad.profile?.layout {
        case .xinput, .dualShock3, .dualShock4, .dualSenseAlt, .xboxBluetooth, .eightBitDo, .switch2Pro, .switch2GameCube, .switch2JoyConLeft, .switch2JoyConRight: return true
        case .generic: return pad.relativeAxes.isEmpty
        default: return false
        }
    }

    /// Decode one report into its pad (or the player pad its ID belongs to).
    /// `replay`: a saved report decoded again when decoding starts, not
    /// something the user just did.
    nonisolated private func decodeReport(_ data: Data, key: UInt64, replay: Bool = false) {
        deviceLookupLock.lock()
        let gamepad = gamepadsByKey[key]
        let players = playerPads[key]
        // An Xbox pad over Bluetooth that has sent a report 0x02 keeps its
        // Xbox button there (the saved reports are per interface, and this
        // report is already among them).
        let sawGuidePacket = lastReports[key]?[0x02] != nil
        deviceLookupLock.unlock()
        guard let gamepad, let profile = gamepad.profile else { return }
        if profile.layout == .steamController2026 {
            handleSteam2026Report(data, key: key, gamepad: gamepad, profile: profile)
            return
        }
        // The rest lives in RawHIDReportApplier, shared with the bench.
        let applied = RawHIDReportApplier.apply(
            data: data, to: gamepad, profile: profile, players: players, replay: replay, steam2026: nil,
            sawGuidePacket: sawGuidePacket)
        guard applied else { return }

        if RawHIDReportApplier.isGameCubeAdapter(gamepad) {
            dispatchGameCubePorts(data, key: key, decode: true)
        }
    }

    /// Ports 2 to 4 of a GameCube adapter: decode each occupied port into
    /// its own gamepad, and ask the main actor to add or remove a port's
    /// gamepad when a pad is plugged in or pulled out.
    nonisolated private func dispatchGameCubePorts(_ data: Data, key: UInt64, decode: Bool) {
        guard data.first == 0x21, data.count >= 37 else { return }
        deviceLookupLock.lock()
        let ports = gameCubePorts[key] ?? [:]
        let pending = gameCubePortSyncPending.contains(key)
        deviceLookupLock.unlock()

        var occupied: Set<Int> = []
        var changed = false
        for port in 2...4 {
            let isOccupied = ControllerProfileDatabase.gameCubeAdapterPortOccupied(data, port: port)
            if isOccupied { occupied.insert(port) }
            if let pad = ports[port], let profile = pad.profile {
                if isOccupied {
                    if decode { pad.updateState(HIDReportDecoder.decode(report: data, profile: profile)) }
                } else {
                    changed = true
                }
            } else if isOccupied {
                changed = true
            }
        }
        guard changed, !pending else { return }
        deviceLookupLock.lock()
        gameCubePortSyncPending.insert(key)
        deviceLookupLock.unlock()
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                self?.syncGameCubePorts(key: key, occupied: occupied)
            }
        }
    }

    // MARK: - Helpers

    private struct DeviceInfo {
        /// IORegistry entry ID of the HID interface: see `deviceKey`.
        let key: UInt64
        let locationID: UInt64
        let vendorID: Int32
        let productID: Int32
        let productName: String
        let manufacturer: String?
        let transport: String
    }

    private func readDeviceInfo(_ device: IOHIDDevice) -> DeviceInfo? {
        guard let vidRef = IOHIDDeviceGetProperty(device, kIOHIDVendorIDKey as CFString) as? NSNumber,
              let pidRef = IOHIDDeviceGetProperty(device, kIOHIDProductIDKey as CFString) as? NSNumber,
              let locRef = IOHIDDeviceGetProperty(device, kIOHIDLocationIDKey as CFString) as? NSNumber,
              let key = Self.deviceKey(device) else {
            return nil
        }
        let mfr = IOHIDDeviceGetProperty(device, kIOHIDManufacturerKey as CFString) as? String
        // The name the Devices menu and the editor's lists give it.
        let name = HIDDeviceRegistry.deviceName(
            product: IOHIDDeviceGetProperty(device, kIOHIDProductKey as CFString) as? String,
            manufacturer: mfr, vendorID: vidRef.int32Value, productID: pidRef.int32Value)
        let transport = (IOHIDDeviceGetProperty(device, kIOHIDTransportKey as CFString) as? String)
            ?? "Unknown"

        return DeviceInfo(
            key: key,
            locationID: locRef.uint64Value,
            vendorID: vidRef.int32Value,
            productID: pidRef.int32Value,
            productName: name,
            manufacturer: mfr,
            transport: transport
        )
    }

    /// Friendly placeholder names for descriptor-synthesized profiles
    /// where we don't know which physical button is which. The
    /// binding editor displays these in the input scanner.
    private func genericButtonNames(count: Int) -> [String] {
        return (0..<max(count, 1)).map { "Button \($0)" }
    }

    /// Names for a descriptor pad's buttons, up to the highest number its
    /// plan uses: array buttons (a button box) included, none for a device
    /// with no buttons (a pedal set).
    private func genericButtonNames(for layout: ControllerProfile.GenericLayout) -> [String] {
        guard layout.extended != nil else { return genericButtonNames(count: layout.buttonBitOffsets.count) }
        let top = HIDExtendedLayoutRegistry.extended(for: layout).buttonIndices.max() ?? -1
        return (0..<(top + 1)).map { "Button \($0)" }
    }

    /// IORegistry entry ID of the HID interface service behind a device
    /// object. Identical for every IOHIDDevice made for that interface,
    /// unique per interface, and new each time the device connects.
    nonisolated static func deviceKey(_ device: IOHIDDevice) -> UInt64? {
        let service = IOHIDDeviceGetService(device)
        guard service != 0 else { return nil }
        var id: UInt64 = 0
        guard IORegistryEntryGetRegistryEntryID(service, &id) == KERN_SUCCESS, id != 0 else { return nil }
        return id
    }

    nonisolated static func location(of device: IOHIDDevice) -> UInt64? {
        (IOHIDDeviceGetProperty(device, kIOHIDLocationIDKey as CFString) as? NSNumber)?.uint64Value
    }

    /// False once the interface behind a device object has been removed
    /// from the IORegistry, even if its removal callback has not run yet.
    nonisolated static func isLive(_ device: IOHIDDevice) -> Bool {
        let service = IOHIDDeviceGetService(device)
        guard service != 0 else { return false }
        return IORegistryEntryInPlane(service, kIOServicePlane) != 0
    }

    /// Vendors whose controllers GameController reads on current macOS
    /// (Microsoft, Sony, Nintendo, Google, Amazon). Devices from these get
    /// a short wait for GameController before this service reads them.
    static let gameControllerVendors: Set<Int32> = [0x045E, 0x054C, 0x057E, 0x18D1, 0x1949]

    /// Whether macOS says GameController reads this device itself
    /// (GCController.supportsHIDDevice), asked only for an ordinary gamepad
    /// (HID usage Game Pad) from a vendor not handled above: those keep
    /// their own rules, with the pads read here on purpose (Xbox 360,
    /// DualShock 3), and wheels and joysticks are read here by design.
    static func gameControllerSupports(_ device: IOHIDDevice, vendorID: Int32) -> Bool {
        guard !gameControllerVendors.contains(vendorID) else { return false }
        let page = (IOHIDDeviceGetProperty(device, kIOHIDPrimaryUsagePageKey as CFString) as? NSNumber)?.intValue ?? 0
        let usage = (IOHIDDeviceGetProperty(device, kIOHIDPrimaryUsageKey as CFString) as? NSNumber)?.intValue ?? 0
        guard page == 0x01, usage == 0x05 else { return false }
        return GCController.supportsHIDDevice(device)
    }

    /// True when Apple's GameController framework currently lists a
    /// controller that is this device. Only an actual listing counts: a
    /// vendor-wide rule used to skip every Microsoft, Sony, Nintendo,
    /// Google, and Amazon device, which left the GameCube adapter, the
    /// Nintendo Switch Online pads, the PlayStation Access controller, and
    /// the Stadia controller in Bluetooth mode unread by anything.
    func isListedByGameController(_ device: IOHIDDevice) -> Bool {
        guard let vid = (IOHIDDeviceGetProperty(device, kIOHIDVendorIDKey as CFString) as? NSNumber)?.int32Value,
              let pid = (IOHIDDeviceGetProperty(device, kIOHIDProductIDKey as CFString) as? NSNumber)?.int32Value else {
            return false
        }
        let name = (IOHIDDeviceGetProperty(device, kIOHIDProductKey as CFString) as? String) ?? ""
        return Self.gameControllerLists(vendorID: vid, productID: pid, productName: name)
    }

    /// GameController does not expose vendor and product IDs, so a listing
    /// is matched by name: known controllers by the words GameController
    /// uses for them, anything else by an exact product name match.
    static func gameControllerLists(vendorID: Int32, productID: Int32, productName: String) -> Bool {
        listingController(vendorID: vendorID, productID: productID, productName: productName) != nil
    }

    /// The name GameController shows for this device, when it lists it. A
    /// slot pinned to the HID product name ("Wireless Controller" for a
    /// DualShock 4) matched every "... Wireless Controller" pad instead.
    func gameControllerName(for device: IOHIDDevice) -> String? {
        guard let vid = (IOHIDDeviceGetProperty(device, kIOHIDVendorIDKey as CFString) as? NSNumber)?.int32Value,
              let pid = (IOHIDDeviceGetProperty(device, kIOHIDProductIDKey as CFString) as? NSNumber)?.int32Value else {
            return nil
        }
        let name = (IOHIDDeviceGetProperty(device, kIOHIDProductKey as CFString) as? String) ?? ""
        return Self.listingController(vendorID: vid, productID: pid, productName: name)?.vendorName
    }

    private static func listingController(vendorID: Int32, productID: Int32, productName: String) -> GCController? {
        let controllers = VirtualGamepad.realControllers()
        guard !controllers.isEmpty else { return nil }
        func normalized(_ s: String) -> String {
            s.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let keywords = gameControllerKeywords(vendorID: vendorID, productID: productID)
        let name = normalized(productName)
        return controllers.first { controller in
            let vendorName = controller.vendorName ?? ""
            if let keywords {
                let haystack = normalized(vendorName + " " + controller.productCategory)
                return keywords.contains { haystack.contains($0) }
            }
            return !name.isEmpty && normalized(vendorName) == name
        }
    }

    /// Xbox One, Series, Elite and Adaptive controller product IDs (USB and
    /// Bluetooth).
    private static let xboxProductIDs: Set<Int32> = [
        0x02D1, 0x02DD, 0x02E0, 0x02E3, 0x02EA, 0x02FD, 0x02FF,
        0x0B00, 0x0B05, 0x0B0A, 0x0B0C, 0x0B12, 0x0B13, 0x0B20, 0x0B21, 0x0B22,
    ]

    /// Words GameController uses for a known controller, or nil to fall
    /// back to an exact name match. Kept specific per product so, for
    /// example, a listed Switch Pro Controller does not hide a Switch 2 Pro
    /// Controller or a Nintendo Switch Online pad.
    static func gameControllerKeywords(vendorID: Int32, productID: Int32) -> [String]? {
        switch (vendorID, productID) {
        case (0x057E, 0x2069): return ["switch 2", "pro controller 2"]
        case (0x057E, 0x2009): return ["switch pro", "pro controller"]
        case (0x057E, 0x2006), (0x057E, 0x2007), (0x057E, 0x200E): return ["joy-con"]
        case (0x054C, 0x0CE6), (0x054C, 0x0DF2): return ["dualsense"]
        case (0x054C, 0x05C4), (0x054C, 0x09CC), (0x054C, 0x0BA0): return ["dualshock 4"]
        case (0x054C, 0x0268): return ["dualshock 3"]
        case (0x054C, 0x0E5F): return ["access controller"]
        // Not the HID pads 1.5 always read beside a listed Xbox pad: the
        // Xbox 360 HID IDs and their wireless receiver.
        case (0x045E, 0x028E), (0x045E, 0x028F), (0x045E, 0x02A1): return nil
        // Only the Xbox One, Series, Elite and Adaptive pads. Any other
        // Microsoft device (a SideWinder joystick) matched as soon as any
        // Xbox pad was listed, and was hidden and closed.
        case (0x045E, let pid) where Self.xboxProductIDs.contains(pid): return ["xbox"]
        case (0x18D1, 0x9400): return ["stadia"]
        case (0x1949, _): return ["luna"]
        default: return nil
        }
    }
}

// MARK: - C callback bridge

/// Free function called by IOKit on the report thread when a HID
/// input report arrives. Hands off to the service's nonisolated
/// `dispatchReport` so decoding happens immediately without a
/// main-actor hop.
private func rawHIDInputReportCallback(context: UnsafeMutableRawPointer?,
                                       result: IOReturn,
                                       sender: UnsafeMutableRawPointer?,
                                       type: IOHIDReportType,
                                       reportID: UInt32,
                                       report: UnsafeMutablePointer<UInt8>,
                                       reportLength: CFIndex) {
    guard result == kIOReturnSuccess else { return }
    guard let context = context, let sender = sender else { return }
    let svc = Unmanaged<RawHIDGamepadService>.fromOpaque(context).takeUnretainedValue()
    let device = Unmanaged<IOHIDDevice>.fromOpaque(sender).takeUnretainedValue()
    svc.dispatchReport(deviceRef: device,
                       reportID: reportID,
                       reportPointer: report,
                       length: reportLength)
}

// MARK: - The report thread

/// The thread the raw HID manager and every raw pad are scheduled on, built
/// like the Access controller reader: a Thread running its own run loop.
/// On the main run loop each report woke the main thread, up to 1000 a
/// second from an XInput pad doing nothing, and a changed report was
/// decoded there; the report path is nonisolated and locked already.
/// Nothing on this thread waits for the main thread, so the main thread
/// may wait for it (`sync`).
final class RawHIDReportThread: @unchecked Sendable {
    static let shared = RawHIDReportThread()

    /// The run loop mode everything is scheduled in.
    static var mode: CFString { CFRunLoopMode.defaultMode.rawValue }

    /// Set once in init, before anyone can schedule on it.
    let loop: CFRunLoop

    private init() {
        final class Box: @unchecked Sendable { var loop: CFRunLoop? }
        let box = Box()
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread {
            let loop: CFRunLoop = CFRunLoopGetCurrent()
            // A source that never fires: with no device scheduled yet (no
            // pad, or a test run, which opens none) the run loop would
            // return at once.
            var context = CFRunLoopSourceContext()
            if let keepAlive = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &context) {
                CFRunLoopAddSource(loop, keepAlive, .defaultMode)
            }
            box.loop = loop
            ready.signal()
            while true { CFRunLoopRun() }
        }
        thread.name = "com.inputconfig.rawhid"
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()
        loop = box.loop!
    }

    /// Runs `body` on the report thread, between two reports, and waits
    /// for it; at once when already there.
    func sync(_ body: () -> Void) {
        if CFRunLoopGetCurrent() === loop { body(); return }
        withoutActuallyEscaping(body) { body in
            // The run loop lets go of its block some time after the block
            // returns, which can be after the wait below ends: the body is
            // held only by the box and dropped before the signal, so it has
            // not escaped when withoutActuallyEscaping checks (it trapped
            // with the body captured straight in the block).
            final class Hold: @unchecked Sendable { var body: (() -> Void)? }
            let hold = Hold()
            hold.body = body
            let done = DispatchSemaphore(value: 0)
            CFRunLoopPerformBlock(loop, Self.mode) {
                hold.body?()
                hold.body = nil
                done.signal()
            }
            CFRunLoopWakeUp(loop)
            done.wait()
        }
    }

    /// Queues `body` behind the reports already waiting.
    func async(_ body: @escaping @Sendable () -> Void) {
        CFRunLoopPerformBlock(loop, Self.mode, body)
        CFRunLoopWakeUp(loop)
    }
}

#if DEBUG
// MARK: - Synthetic pads (the bench and the replay hook)

extension RawHIDGamepadService {
    /// True while synthetic pads exist: HIDWrite and HIDRead swallow every
    /// report instead of reaching a real device.
    nonisolated(unsafe) static var debugReplayActive = false
    /// Synthetic keys live in a reserved range whose top byte registry entry
    /// IDs never use, so GameCube port IDs (key ^ port << 56) cannot collide.
    nonisolated static let debugSyntheticKeyBase: UInt64 = 0xFA5E_0000_0000_0000
    private static var debugSyntheticCounter: UInt64 = 0

    nonisolated static func isDebugSyntheticKey(_ key: UInt64) -> Bool {
        key >> 48 == debugSyntheticKeyBase >> 48
    }

    /// Lists a pad with no IOHIDDevice behind it, resolving its profile the
    /// way an attach does (the profile database, else the descriptor), and
    /// holds decoding on for it. Returns its key, or nil when no profile
    /// could be made. No start-up commands, no IOKit callback.
    @discardableResult
    func debugInstallSyntheticPad(vendorID: Int32, productID: Int32, transport: String,
                                  productName: String, descriptor: [UInt8]?) -> UInt64? {
        guard let profile = debugResolveProfile(vendorID: vendorID, productID: productID, transport: transport,
                                                productName: productName, descriptor: descriptor) else { return nil }
        Self.debugSyntheticCounter += 1
        let key = Self.debugSyntheticKeyBase | Self.debugSyntheticCounter
        let pad = RawHIDGamepad(testProfile: profile, vendorID: vendorID, productID: productID,
                                transport: transport, id: key, productName: productName)
        deviceLookupLock.lock()
        gamepadsByKey[key] = pad
        deviceLookupLock.unlock()
        connectedGamepads.append(pad)
        Self.debugReplayActive = true
        setDecodingWanted(true, reason: "replay")
        return key
    }

    /// Removes every synthetic pad, its ports and players, and lets go of
    /// the decoding hold.
    func debugRemoveSyntheticPads() {
        var ids: Set<UInt64> = []
        // On the report thread, behind any replayed report still queued
        // there, which then finds no pad.
        RawHIDReportThread.shared.sync { ids = takeSyntheticPads() }
        connectedGamepads.removeAll { ids.contains($0.id) }
        Self.debugReplayActive = false
        setDecodingWanted(false, reason: "replay")
    }

    /// Feeds one report to a synthetic pad through the live dispatcher
    /// (dedupe, decode gate, GameCube ports and all), on the calling
    /// thread. The bench compares it with the report thread's result.
    func debugInject(key: UInt64, reportID: UInt32, bytes: [UInt8]) {
        guard !bytes.isEmpty else { return }
        var scratch = bytes
        scratch.withUnsafeMutableBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            dispatch(key: key, reportID: reportID, reportPointer: base, length: CFIndex(buffer.count))
        }
    }

    /// A pad by key (a synthetic one, for the bench).
    func debugPad(key: UInt64) -> RawHIDGamepad? {
        deviceLookupLock.lock(); defer { deviceLookupLock.unlock() }
        return gamepadsByKey[key]
    }

    /// The profile passes of handleDeviceAttached for a device that is only
    /// bytes: the hand-coded database, a Logitech wheel's descriptor, the
    /// SDL GameControllerDB, then the plain descriptor parser.
    private func debugResolveProfile(vendorID: Int32, productID: Int32, transport: String,
                                     productName: String, descriptor: [UInt8]?) -> ControllerProfile? {
        if let profile = ControllerProfileDatabase.profile(forVendor: vendorID, product: productID, transport: transport) {
            return profile
        }
        // The Xbox Bluetooth layout needs no descriptor, as on a live attach.
        if XboxBluetoothLayout.isXboxBluetooth(vendorID: vendorID, productID: productID),
           transport.localizedCaseInsensitiveContains("Bluetooth") {
            return XboxBluetoothLayout.profile(productID: productID, productName: productName)
        }
        guard let descriptor, !descriptor.isEmpty else { return nil }
        let data = Data(descriptor)
        if LogitechWheel.isWheel(vendor: vendorID, product: productID),
           let parsed = HIDDescriptorParser.parseExtended(data) {
            let pedals = LogitechWheel.addSeparatePedals(parsed, descriptorLength: data.count,
                                                         vendor: vendorID, product: productID)
            let wheel = LogitechWheel.normalize(pedals, product: productID)
            var layout = wheel.legacyLayout
            layout.extended = wheel
            return ControllerProfile(
                identifier: "logitech-wheel-\(productID)",
                displayName: productName,
                vendorID: vendorID,
                productMatches: [.exact(productID)],
                layout: .generic(layout),
                physicalButtonNames: genericButtonNames(for: layout)
            )
        }
        if let parsed = HIDDescriptorParser.parseExtended(data), MacroPadLayouts.applies(vendorID: vendorID, productID: productID, parsed) {
            let plan = MacroPadLayouts.normalize(parsed, vendorID: vendorID, productID: productID)
            var layout = plan.legacyLayout
            layout.extended = plan
            return ControllerProfile(
                identifier: "macropad-\(vendorID)-\(productID)",
                displayName: productName,
                vendorID: vendorID,
                productMatches: [.exact(productID)],
                layout: .generic(layout),
                physicalButtonNames: genericButtonNames(for: layout)
            )
        }
        if ThrustmasterWheel.isWheel(vendor: vendorID, product: productID),
           let parsed = HIDDescriptorParser.parseExtended(data) {
            let wheel = ThrustmasterWheel.normalize(parsed)
            var layout = wheel.legacyLayout
            layout.extended = wheel
            return ControllerProfile(
                identifier: "thrustmaster-wheel-\(productID)",
                displayName: productName,
                vendorID: vendorID,
                productMatches: [.exact(productID)],
                layout: .generic(layout),
                physicalButtonNames: genericButtonNames(for: layout)
            )
        }
        if let profile = SDLGameControllerDB.profile(descriptor: data, vendorID: vendorID, productID: productID,
                                                     version: nil, productName: productName) {
            return profile
        }
        guard let layout = HIDDescriptorParser.parse(data) else { return nil }
        return ControllerProfile(
            identifier: "generic-hid-\(vendorID)-\(productID)",
            displayName: productName,
            vendorID: vendorID,
            productMatches: [.exact(productID)],
            layout: .generic(layout),
            physicalButtonNames: genericButtonNames(for: layout)
        )
    }
}
#endif

private extension Array where Element == UInt8 {
    /// Replace the contents, reusing the storage when the length matches.
    mutating func overwrite(with source: UnsafeBufferPointer<UInt8>) {
        guard count == source.count, let base = source.baseAddress else {
            self = Array(source)
            return
        }
        withUnsafeMutableBufferPointer { $0.baseAddress?.update(from: base, count: source.count) }
    }
}

// MARK: - Disconnect

extension RawHIDGamepadService {
    /// What a Disconnect did, worded for the chip that asked.
    enum DisconnectOutcome {
        case disconnected
        /// Nothing an app can do (a cable), or macOS refused: the line says
        /// what to do instead.
        case cannot(String)
    }

    /// Disconnects the controller GameController reads as `controller`: a
    /// Bluetooth pad drops its connection, as from System Settings; a wired
    /// one cannot be disconnected by an app, and the line says so.
    func disconnect(gameController controller: GCController) -> DisconnectOutcome {
        disconnectForIdle(gameController: controller).outcome
    }

    /// As `disconnect(gameController:)`, also saying which Bluetooth address
    /// it closed, so the idle disconnect records it without matching the
    /// controller's name among the paired devices again.
    func disconnectForIdle(gameController controller: GCController) -> (outcome: DisconnectOutcome, address: String?) {
        let name = controller.vendorName ?? String(localized: "The controller")
        let registry = HIDDeviceRegistry.shared
        // The physical device GameController lists as this controller.
        var interfaces: [IOHIDDevice] = []
        var transport: HIDDeviceRegistry.Transport?
        // By the pad's own identity first (its unique id or serial): a
        // match by model name closed the other pad of two of one model.
        let identity = SonyPadIdentity.of(controller: controller)
        let sameModel = VirtualGamepad.realControllers().filter { $0.vendorName == controller.vendorName }.count
        func find(_ mine: ([IOHIDDevice]) -> Bool) {
            for t in HIDDeviceRegistry.Transport.allCases {
                for entry in registry.entries(on: t) {
                    let devices = registry.devices(for: entry)
                    if mine(devices) {
                        interfaces = devices
                        transport = t
                        return
                    }
                }
            }
        }
        if let identity { find { $0.contains { SonyPadIdentity.of(device: $0).matches(identity) } } }
        // An identity whose parts the device side does not share found
        // nothing: with one pad of the model, GameController's own listing
        // still tells which device it is.
        if transport == nil, sameModel == 1 { find { $0.contains { listedController(for: $0) === controller } } }
        if transport == nil, sameModel > 1 {
            return (.cannot(String(localized: "\(name) could not be told apart from another controller of the same model, so it was left connected.")), nil)
        }
        if transport == .usb {
            return (.cannot(String(localized: "\(name) is connected by cable. Unplug it to disconnect it.")), nil)
        }
        return disconnectBluetooth(interfaces: interfaces, name: name)
    }

    /// Disconnects a pad this service reads: a Bluetooth one drops its
    /// connection; a wired one is no longer read (until it is plugged in
    /// again or connected from InputConfig > Devices).
    func disconnect(gamepad: RawHIDGamepad) -> DisconnectOutcome {
        disconnectForIdle(gamepad: gamepad).outcome
    }

    /// As `disconnect(gamepad:)`, also saying which Bluetooth address it
    /// closed (nil for a wired pad, or one found no other way than released).
    func disconnectForIdle(gamepad: RawHIDGamepad) -> (outcome: DisconnectOutcome, address: String?) {
        // A Switch 2 pad over Bluetooth LE is the BLE service's, as the idle
        // path has it: through the HID registry it failed with a wrong
        // Bluetooth permission message.
        if gamepad.transport == "Bluetooth LE", gamepad.id >> 48 == Self.externalKeyBase >> 48 {
            Switch2BluetoothService.shared.disconnect(key: gamepad.id)
            return (.disconnected, nil)
        }
        // One port of a GameCube adapter, or one player of a multi-player
        // pad, shares its device with the others: closing it dropped every
        // other player while saying only this one had gone.
        if !openDevices.values.contains(where: { $0 === gamepad }),
           let device = gamepad.device, openDevices.values.contains(where: { $0.device === device }) {
            return (.cannot(String(localized: "\(gamepad.displayName) is one port of an adapter. Unplug it from the adapter to disconnect it.")), nil)
        }
        let registry = HIDDeviceRegistry.shared
        let interfaces = HIDDeviceRegistry.Transport.allCases
            .flatMap { registry.entries(on: $0) }
            .map { registry.devices(for: $0) }
            .first { $0.contains { $0 === gamepad.device } } ?? [gamepad.device].compactMap { $0 }
        // Over Bluetooth the answer is the link's: a link macOS would not
        // close was released instead, so the pad stayed connected but unread
        // and the app said it had disconnected. Only a wired pad is released.
        if gamepad.transport.localizedCaseInsensitiveContains("bluetooth") {
            return disconnectBluetooth(interfaces: interfaces, name: gamepad.displayName)
        }
        release(devices: interfaces)
        return (.disconnected, nil)
    }

    private func listedController(for device: IOHIDDevice) -> GCController? {
        guard let vid = (IOHIDDeviceGetProperty(device, kIOHIDVendorIDKey as CFString) as? NSNumber)?.int32Value,
              let pid = (IOHIDDeviceGetProperty(device, kIOHIDProductIDKey as CFString) as? NSNumber)?.int32Value else {
            return nil
        }
        let name = (IOHIDDeviceGetProperty(device, kIOHIDProductKey as CFString) as? String) ?? ""
        return Self.listingController(vendorID: vid, productID: pid, productName: name)
    }

    /// Closes the Bluetooth link of the device with these HID interfaces:
    /// found by the address its HID serial number carries, else by its HID
    /// product string among the connected paired devices, and only when
    /// exactly one of them carries that name (two pads of one model would
    /// otherwise lose whichever came first). `name` is for the log and
    /// the message. The address returned is the one closed.
    private func disconnectBluetooth(interfaces: [IOHIDDevice], name: String) -> (outcome: DisconnectOutcome, address: String?) {
        var target: IOBluetoothDevice?
        for device in interfaces {
            guard let serial = IOHIDDeviceGetProperty(device, kIOHIDSerialNumberKey as CFString) as? String else { continue }
            let address = serial.replacingOccurrences(of: ":", with: "-")
            if address.count == 17, let bt = IOBluetoothDevice(addressString: address), bt.isConnected() {
                target = bt
                break
            }
        }
        if target == nil {
            let products = Set(interfaces.compactMap {
                (IOHIDDeviceGetProperty($0, kIOHIDProductKey as CFString) as? String)?.lowercased()
            }.filter { !$0.isEmpty })
            let paired = (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice]) ?? []
            let matches = paired.filter { $0.isConnected() && products.contains(($0.name ?? "").lowercased()) }
            if matches.count == 1 { target = matches[0] }
        }
        if let target, target.closeConnection() == kIOReturnSuccess {
            ActivityLog.shared.info("Devices", "Disconnected \(name)")
            return (.disconnected, target.addressString)
        }
        // Disconnecting is the one thing that uses Bluetooth directly, so
        // macOS may have asked about it first; a no there lands here.
        return (.cannot(String(localized: "macOS did not let InputConfig disconnect \(name). If you were asked about Bluetooth, allow InputConfig in System Settings > Privacy & Security > Bluetooth. Or turn the controller off, or disconnect it in System Settings > Bluetooth.")), nil)
    }
}

/// An IOHIDDevice handed from the report thread to main. IOKit passes each
/// device to the callback once; the report thread keeps no use of it after
/// the handoff, so main is its only user from then on.
struct HIDDeviceHandoff: @unchecked Sendable { let device: IOHIDDevice }

// MARK: - Bodies run on the report thread

/// Each is nonisolated on purpose. A closure written in main actor code and
/// handed to the standard library (filter, map, forEach) carries a run time
/// check that it is on the main thread, and traps on the report thread
/// (seen Nov 5: debugRemoveSyntheticPads). Written here, the closures are
/// nonisolated and the check is not emitted. Keep report thread bodies here.
extension RawHIDGamepadService {
    /// The manager on the report thread, with its attach and removal
    /// callbacks. Written here, not in start(): IOKit calls them on that
    /// thread, and callbacks written in main actor code trap there (V2a,
    /// Nov 5: any pad connected at launch or plugged in quit the app).
    nonisolated func scheduleManagerOnReportThread(_ mgr: IOHIDManager, context: UnsafeMutableRawPointer) {
        IOHIDManagerScheduleWithRunLoop(mgr,
                                        RawHIDReportThread.shared.loop,
                                        RawHIDReportThread.mode)

        IOHIDManagerRegisterDeviceMatchingCallback(mgr, { context, _, _, device in
            guard let context = context else { return }
            let svc = Unmanaged<RawHIDGamepadService>.fromOpaque(context).takeUnretainedValue()
            let handoff = HIDDeviceHandoff(device: device)
            Task { @MainActor in svc.handleDeviceAttached(handoff.device) }
        }, context)

        IOHIDManagerRegisterDeviceRemovalCallback(mgr, { context, _, _, device in
            guard let context = context else { return }
            let svc = Unmanaged<RawHIDGamepadService>.fromOpaque(context).takeUnretainedValue()
            let handoff = HIDDeviceHandoff(device: device)
            Task { @MainActor in svc.handleDeviceDetached(handoff.device) }
        }, context)
    }

    /// After a wake: the pads that wake silent forget their state and
    /// their saved reports.
    nonisolated func resetSilentPadsAfterWake() {
        deviceLookupLock.lock()
        let pads = allPadsLocked().filter { Self.wakesSilent($0) }
        for pad in pads { lastReports[pad.id] = nil }
        deviceLookupLock.unlock()
        pads.forEach { $0.resetState() }
    }

    /// stop(): clears the lookup tables, then closes and frees.
    nonisolated func tearDownOnReportThread(devices: [IOHIDDevice], buffers: [UnsafeMutablePointer<UInt8>],
                                            manager mgr: IOHIDManager?) {
        deviceLookupLock.lock()
        deviceToKey.removeAll()
        gamepadsByKey.removeAll()
        gameCubePorts.removeAll()
        gameCubePortSyncPending.removeAll()
        deviceLookupLock.unlock()

        for device in devices {
            IOHIDDeviceUnscheduleFromRunLoop(device,
                                             RawHIDReportThread.shared.loop,
                                             RawHIDReportThread.mode)
            IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
        }
        buffers.forEach { $0.deallocate() }

        if let mgr {
            IOHIDManagerClose(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
            IOHIDManagerUnscheduleFromRunLoop(mgr,
                                              RawHIDReportThread.shared.loop,
                                              RawHIDReportThread.mode)
        }
    }

    /// A device leaving: its pads back to rest, its tables cleared. Returns
    /// its key and the ids of its ports and extra players.
    nonisolated func forgetLeavingDevice(_ device: IOHIDDevice) -> (UInt64?, Set<UInt64>) {
        var portIDs: Set<UInt64> = []
        deviceLookupLock.lock()
        let cachedKey = deviceToKey.removeValue(forKey: ObjectIdentifier(device))
        let key = cachedKey ?? Self.deviceKey(device)
        if let key {
            // Back to rest before anything still holds them: the slot map is
            // rebuilt up to half a second later, and a pad unplugged mid-press
            // read as held until then (a hold fired, turbo kept clicking).
            let leaving = [gamepadsByKey[key]].compactMap { $0 }
                + Array((gameCubePorts[key] ?? [:]).values) + Array((playerPads[key] ?? [:]).values)
            leaving.forEach { $0.resetState(); $0.imu.reset() }
            gamepadsByKey.removeValue(forKey: key)
            portIDs = Set((gameCubePorts.removeValue(forKey: key) ?? [:]).values.map(\.id))
            portIDs.formUnion((playerPads.removeValue(forKey: key) ?? [:]).values.map(\.id))
            lastReports.removeValue(forKey: key)
            dormantKeys.remove(key)
            gameCubePortSyncPending.remove(key)
            // The same interface may be known under another device object
            // (this service's and the registry's); drop those too.
            for (object, value) in deviceToKey where value == key {
                deviceToKey.removeValue(forKey: object)
            }
        }
        deviceLookupLock.unlock()
        return (key, portIDs)
    }

    #if DEBUG
    /// Every synthetic pad, its ports and players, out of the tables.
    nonisolated func takeSyntheticPads() -> Set<UInt64> {
        var ids: Set<UInt64> = []
        deviceLookupLock.lock()
        let keys = gamepadsByKey.keys.filter { Self.isDebugSyntheticKey($0) }
        var pads: [RawHIDGamepad] = []
        for key in keys {
            ids.insert(key)
            if let pad = gamepadsByKey.removeValue(forKey: key) { pads.append(pad) }
            for pad in (gameCubePorts.removeValue(forKey: key) ?? [:]).values { ids.insert(pad.id); pads.append(pad) }
            for pad in (playerPads.removeValue(forKey: key) ?? [:]).values { ids.insert(pad.id); pads.append(pad) }
            lastReports.removeValue(forKey: key)
            dormantKeys.remove(key)
            gameCubePortSyncPending.remove(key)
        }
        deviceLookupLock.unlock()
        pads.forEach { $0.resetState(); $0.imu.reset() }
        return ids
    }
    #endif
}
