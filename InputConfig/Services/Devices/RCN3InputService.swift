import Foundation

/// Only a running preset with a DJI group owns the serial port. A missing
/// remote always reads as neutral, even with another pad in slot zero.
@MainActor
final class RCN3InputService {
    static let slot = 9_998  // reserved next to GameControllerService.noSlot
    private let usb = RCN3USB()
    private let latest = Latest()

    // The reader publishes on its serial queue. The engine samples once per
    // poll without enqueuing a main-thread task for every USB packet.
    private final class Latest: @unchecked Sendable {
        private let lock = NSLock()
        private var value: RCN3Snapshot?

        func publish(_ snapshot: RCN3Snapshot?) {
            lock.withLock { value = snapshot }
        }

        func read() -> RCN3Snapshot? {
            lock.withLock { value }
        }
    }

    func start() {
        usb.start { [latest] in latest.publish($0) }
    }

    func stop() {
        usb.stop()
    }

    func read() -> ControllerState {
        Self.state(from: latest.read())
    }

    static func state(from snapshot: RCN3Snapshot?) -> ControllerState {
        var state = ControllerState()
        guard let snapshot, let axes = snapshot.axes else { return state }
        // GameControllerService uses negative Y for up and positive hat Y for up.
        state.axes = [0: Float(axes.lx), 1: -Float(axes.ly), 2: Float(axes.rx),
                      3: -Float(axes.ry), 4: Float(axes.lt), 5: Float(axes.rt)]
        for button in snapshot.buttons {
            switch button {
            case .a: state.buttons[0] = 1
            case .b: state.buttons[1] = 1
            case .x: state.buttons[2] = 1
            case .y: state.buttons[3] = 1
            case .rb: state.buttons[5] = 1
            case .left: state.hats[0] = (-1, 0)
            case .up: state.hats[0] = (0, 1)
            case .right: state.hats[0] = (1, 0)
            }
        }
        return state
    }
}
