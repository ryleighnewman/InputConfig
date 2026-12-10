import Foundation
import CoreBluetooth

/// Valve's BLE notifications carry deltas. Keep the stick and left pad
/// separately, since BLE can report both even though the helper multiplexes them.
struct SteamControllerBluetoothReports {
    struct Snapshot: Equatable {
        var state: SteamControllerState
        var stick: (Int16, Int16)
        var leftPad: (Int16, Int16)

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.state == rhs.state && lhs.stick == rhs.stick && lhs.leftPad == rhs.leftPad
        }
    }

    private(set) var state = SteamControllerState()
    private(set) var stick: (Int16, Int16) = (0, 0)
    private(set) var leftPad: (Int16, Int16) = (0, 0)

    var snapshot: Snapshot { Snapshot(state: state, stick: stick, leftPad: leftPad) }

    private var fragments = Data()
    private var nextSequence: UInt8 = 0

    /// Returns true for a complete input update. Status and heartbeat packets
    /// leave the last input intact, as do missing or malformed fragments.
    mutating func receive(_ notification: Data) -> Bool {
        guard let header = notification.first, notification.count >= 2,
              notification.count <= 19, header & 0xB0 == 0x80 else {
            nextSequence = 0
            return false
        }
        let sequence = header & 0x0F
        let last = header & 0x40 != 0
        if sequence == 0 { fragments.removeAll(keepingCapacity: true) }
        guard sequence == 0 || sequence == nextSequence else {
            nextSequence = 0
            return false
        }
        guard last || (sequence < 15 && notification.count == 19) else {
            nextSequence = 0
            return false
        }
        fragments.append(contentsOf: notification.dropFirst())
        nextSequence = last ? 0 : sequence + 1
        guard last, fragments.count >= 2 else { return false }

        let flags = word(at: 0)
        guard flags & 0x000F == 0x04, flags & 0x03B0 != 0 else { return false }
        let hasButtons = flags & 0x0010 != 0
        let hasTriggers = flags & 0x0020 != 0
        let hasExtraButtons = flags & 0x0040 != 0
        let hasStick = flags & 0x0080 != 0
        let hasLeftPad = flags & 0x0100 != 0
        let hasRightPad = flags & 0x0200 != 0
        var length = 2
        if hasButtons { length += 3 }
        if hasTriggers { length += 2 }
        if hasExtraButtons { length += 3 }
        if hasStick { length += 4 }
        if hasLeftPad { length += 4 }
        if hasRightPad { length += 4 }
        guard fragments.count >= length else { return false }

        var offset = 2
        if hasButtons {
            // BLE puts ABXY in the first byte, which is also the low byte
            // of InputConfig's hardware masks.
            state.buttons = UInt32(word(at: offset)) | (UInt32(fragments[offset + 2]) << 16)
            offset += 3
        }
        if hasTriggers {
            state.leftTrigger = fragments[offset]
            state.rightTrigger = fragments[offset + 1]
            offset += 2
        }
        if hasExtraButtons { offset += 3 }
        if hasStick {
            stick = position(at: offset)
            offset += 4
        }
        if hasLeftPad {
            leftPad = position(at: offset)
            offset += 4
        }
        if hasRightPad {
            (state.rightX, state.rightY) = position(at: offset)
        }
        if state.buttons & SteamControllerButton.leftPadTouch.hardwareMask != 0 {
            (state.leftX, state.leftY) = leftPad
        } else {
            leftPad = (0, 0)
            (state.leftX, state.leftY) = stick
        }
        if state.buttons & SteamControllerButton.rightPadTouch.hardwareMask == 0 {
            (state.rightX, state.rightY) = (0, 0)
        }
        state.connected = true
        return true
    }

    private func word(at offset: Int) -> UInt16 {
        UInt16(fragments[offset]) | (UInt16(fragments[offset + 1]) << 8)
    }

    private func position(at offset: Int) -> (Int16, Int16) {
        (Int16(bitPattern: word(at: offset)), Int16(bitPattern: word(at: offset + 2)))
    }
}

/// Reads the original Steam Controller's vendor service after macOS has
/// connected it in Bluetooth mode. The app already has one slot for this model.
@MainActor
final class SteamControllerBluetoothService: NSObject, @preconcurrency CBCentralManagerDelegate, @preconcurrency CBPeripheralDelegate {
    static let shared = SteamControllerBluetoothService()
    static let enabledKey = "InputConfig.steamControllerBluetooth"

    private static let serviceUUID = CBUUID(string: "100F6C32-1735-4313-B402-38567131E5F3")
    private static let inputUUID = CBUUID(string: "100F6C33-1735-4313-B402-38567131E5F3")
    private static let commandUUID = CBUUID(string: "100F6C34-1735-4313-B402-38567131E5F3")
    private static let log = "Steam Controller BLE"

    private var central: CBCentralManager?
    private var controller: CBPeripheral?
    private var input: CBCharacteristic?
    private var command: CBCharacteristic?
    private var discoveryTimer: Timer?
    private var reports = SteamControllerBluetoothReports()
    private var enabled = false
    private var lizardOff = false
    private var pendingWrites = 0
    private var receivedNotification = false

    func setEnabled(_ enabled: Bool) {
        #if DEBUG
        guard !TestCapture.inTestRun else { return }
        #endif
        guard self.enabled != enabled else { return }
        self.enabled = enabled
        if enabled {
            if input?.isNotifying == true {
                SteamControllerService.shared.updateBluetooth(reports.snapshot)
                updateLizardMode()
            } else if let central {
                centralManagerDidUpdateState(central)
            } else {
                central = CBCentralManager(delegate: self, queue: .main)
            }
        } else {
            discoveryTimer?.invalidate()
            discoveryTimer = nil
            SteamControllerService.shared.updateBluetooth(nil)
            updateLizardMode()
            if pendingWrites == 0 { disconnect() }
        }
    }

    private func lookForController() {
        guard enabled, let central, central.state == .poweredOn, controller == nil else { return }
        if let peripheral = central.retrieveConnectedPeripherals(withServices: [Self.serviceUUID]).first {
            discoveryTimer?.invalidate()
            discoveryTimer = nil
            controller = peripheral
            peripheral.delegate = self
            central.connect(peripheral, options: nil)
        } else {
            scheduleDiscovery()
        }
    }

    private func scheduleDiscovery() {
        if discoveryTimer == nil {
            // The controller may be switched on after InputConfig launches.
            discoveryTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.lookForController() }
            }
        }
    }

    private func disconnect() {
        if let controller { central?.cancelPeripheralConnection(controller) }
        clearConnection()
    }

    private func clearConnection() {
        controller?.delegate = nil
        controller = nil
        input = nil
        command = nil
        lizardOff = false
        pendingWrites = 0
        receivedNotification = false
        reports = SteamControllerBluetoothReports()
        SteamControllerService.shared.updateBluetooth(nil)
    }

    private func connectionFailed(_ message: String) {
        ActivityLog.shared.warning(Self.log, message)
        disconnect()
        if enabled, central?.state == .poweredOn { scheduleDiscovery() }
    }

    func updateLizardMode() {
        guard let controller, let command, input?.isNotifying == true else { return }
        let off = enabled && SteamControllerService.shared.lizardModeOffRequested
        guard off != lizardOff else { return }
        lizardOff = off
        // BLE uses the same digital mappings commands as the helper, with a
        // single-fragment header. The right pad setting follows the BLE reader.
        let mappings = off ? SteamController2015Commands.clearDigitalMappings
                           : SteamController2015Commands.defaultDigitalMappings
        pendingWrites += 2
        controller.writeValue(Data([0xC0, mappings[0], mappings[1]]), for: command, type: .withResponse)
        controller.writeValue(Data([0xC0, 0x87, 0x03, 0x08, off ? 0x07 : 0x00, 0x00]),
                              for: command, type: .withResponse)
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central.state == .poweredOn else {
            discoveryTimer?.invalidate()
            discoveryTimer = nil
            clearConnection()
            if enabled && central.state == .unauthorized {
                ActivityLog.shared.warning(Self.log, "Allow Bluetooth for InputConfig in System Settings → Privacy & Security.")
            }
            return
        }
        lookForController()
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard peripheral === controller, enabled else { return }
        peripheral.discoverServices([Self.serviceUUID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard peripheral === controller else { return }
        connectionFailed(error?.localizedDescription ?? "Could not connect to the Steam Controller.")
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard peripheral === controller else { return }
        clearConnection()
        ActivityLog.shared.info(Self.log, "Disconnected.")
        lookForController()
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard peripheral === controller, enabled else { return }
        guard let service = peripheral.services?.first(where: { $0.uuid == Self.serviceUUID }), error == nil else {
            connectionFailed(error?.localizedDescription ?? "Steam Controller service unavailable.")
            return
        }
        peripheral.discoverCharacteristics([Self.inputUUID, Self.commandUUID], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard peripheral === controller, enabled else { return }
        guard error == nil, let input = service.characteristics?.first(where: { $0.uuid == Self.inputUUID }),
              let command = service.characteristics?.first(where: { $0.uuid == Self.commandUUID }) else {
            connectionFailed(error?.localizedDescription ?? "Steam Controller report characteristics unavailable.")
            return
        }
        self.input = input
        self.command = command
        peripheral.setNotifyValue(true, for: input)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === controller, enabled, characteristic.uuid == Self.inputUUID else { return }
        guard error == nil, characteristic.isNotifying else {
            connectionFailed(error?.localizedDescription ?? "Could not subscribe to Steam Controller reports.")
            return
        }
        SteamControllerService.shared.updateBluetooth(reports.snapshot)
        updateLizardMode()
        ActivityLog.shared.info(Self.log, "Subscribed to input reports.")
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === controller, enabled, characteristic.uuid == Self.inputUUID,
              error == nil, let value = characteristic.value else { return }
        if !receivedNotification {
            receivedNotification = true
            let bytes = value.map { String(format: "%02x", $0) }.joined(separator: " ")
            ActivityLog.shared.info(Self.log, "First Bluetooth notification [\(bytes)]")
        }
        #if DEBUG
        let first = !reports.state.connected
        let previousButtons = reports.state.buttons
        #endif
        guard reports.receive(value) else { return }
        SteamControllerService.shared.updateBluetooth(reports.snapshot)
        #if DEBUG
        if first || previousButtons != reports.state.buttons {
            let buttons = SteamControllerButton.allCases.filter { reports.state.buttons & $0.hardwareMask != 0 }
            let names = buttons.map(\.displayName).joined(separator: ", ")
            let bytes = value.map { String(format: "%02x", $0) }.joined(separator: " ")
            ActivityLog.shared.event(Self.log, "Buttons: \(names.isEmpty ? "released" : names) [\(bytes)]")
        }
        #endif
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === controller, characteristic === command, pendingWrites > 0 else { return }
        pendingWrites -= 1
        if let error { ActivityLog.shared.warning(Self.log, "Lizard mode command failed: \(error.localizedDescription)") }
        if !enabled && pendingWrites == 0 { disconnect() }
    }
}
