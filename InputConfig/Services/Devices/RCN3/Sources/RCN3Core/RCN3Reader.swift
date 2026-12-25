import Darwin
import Foundation

/// Single-owner, non-Sendable reader. Open, poll and close on the same worker.
/// No shared mutable port handle is exposed to the caller.
final class RCN3Reader {
    private let port: RCN3SerialPort
    private var session: RCN3Session
    private var token: UInt64 = 0
    private var sequence: UInt16 = 0x34eb
    private var lastPoll: UInt64?
    private var lastButton: UInt64?
    private var needsAxes = false
    private var closed = false

    private static func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds / 1_000_000 }

    init(path: String) throws {
        port = try RCN3SerialPort(path: path)
        session = RCN3Session()
        token = session.start(at: Self.now())
        do {
            try port.write(RCN3Request.make(.enable, sequence: sequence))
            sequence &+= 1
        } catch {
            close()
            throw error
        }
    }

    func poll() throws -> RCN3Snapshot {
        guard !closed else { throw RCN3SerialPort.PortError.closed }
        if let last = lastPoll {
            let elapsed = Self.now() - last
            if elapsed < 3 { usleep(useconds_t((3 - elapsed) * 1000)) }
        }
        var now = Self.now()
        let state = session.connectionState(at: now)
        if state == .lost {
            let expired = session.snapshot(at: now)
            close()
            return expired
        }
        // Slow scheduling must never starve axis reports and trip the 400 ms timeout.
        let buttons = state == .connected && !needsAxes && (lastButton.map { now - $0 >= 18 } ?? true)
        do {
            try port.write(RCN3Request.make(buttons ? .buttons : .axes, sequence: sequence))
            sequence &+= 1
            needsAxes = buttons
            lastPoll = now
            if buttons { lastButton = now }
            let bytes = try port.read(timeoutMS: 15)
            now = Self.now()
            session.feed(bytes, generation: token, at: now)
            let snapshot = session.snapshot(at: now)
            if snapshot.state == .lost {
                close()
            }
            return snapshot
        } catch {
            close()
            throw error
        }
    }

    func close() {
        guard !closed else { return }
        session.stop()
        port.close()
        closed = true
    }

    deinit { close() }
}
