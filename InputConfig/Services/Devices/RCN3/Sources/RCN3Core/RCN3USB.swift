import Foundation

/// Owns the serial reader on a private queue. Callbacks run on that queue in
/// order and must return promptly. A nil callback means no valid input.
/// stop() releases the port before returning. Calling start/stop from a
/// callback is supported. Late scheduled work is ignored after stop/restart.
final class RCN3USB: @unchecked Sendable {
    private let queue = DispatchQueue(label: "RCN3Bridge.usb", qos: .userInitiated)
    private let queueKey = DispatchSpecificKey<UInt8>()
    private let discover: @Sendable () throws -> [String]
    private let retry: TimeInterval
    // All mutable state below belongs to queue.
    private var generation: UInt64 = 0
    private var active = false
    private var receive: (@Sendable (RCN3Snapshot?) -> Void)?
    private var candidates: [String] = []
    private var nextCandidate = 0
    private var reader: RCN3Reader?
    private var connected = false

    init(discover: @escaping @Sendable () throws -> [String] = RCN3Discovery.paths, retry: TimeInterval = 0.5) {
        self.discover = discover
        self.retry = max(0.01, retry)
        queue.setSpecific(key: queueKey, value: 1)
    }

    private func onQueue(_ action: () -> Void) {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            action()
        } else {
            queue.sync(execute: action)
        }
    }

    func start(_ receive: @escaping @Sendable (RCN3Snapshot?) -> Void) {
        onQueue {
            guard !active else { return }
            generation &+= 1
            let token = generation
            active = true
            self.receive = receive
            candidates = []
            nextCandidate = 0
            connected = false
            receive(nil)
            schedule(token, delay: 0)
        }
    }

    func stop() {
        onQueue {
            guard active else { return }
            active = false
            generation &+= 1
            reader?.close()
            reader = nil
            candidates = []
            connected = false
            let callback = receive
            receive = nil
            callback?(nil)
        }
    }

    private func schedule(_ token: UInt64, delay: TimeInterval) {
        guard active && token == generation else { return }
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.tick(token)
        }
    }

    private func tick(_ token: UInt64) {
        guard active && token == generation else { return }
        if reader == nil {
            if nextCandidate >= candidates.count {
                do {
                    candidates = try discover()
                } catch {
                    candidates = []
                }
                nextCandidate = 0
                guard !candidates.isEmpty else {
                    schedule(token, delay: retry)
                    return
                }
            }

            let path = candidates[nextCandidate]
            nextCandidate += 1
            do {
                reader = try RCN3Reader(path: path)
            } catch {
                if nextCandidate >= candidates.count {
                    candidates = []
                    schedule(token, delay: retry)
                } else {
                    schedule(token, delay: 0)
                }
                return
            }
        }

        guard let current = reader else { return }
        do {
            let frame = try current.poll()
            guard active && token == generation else { return }
            if frame.state == .connected {
                connected = true
                receive?(frame)
            } else if frame.state == .lost || frame.state == .stopped {
                disconnect()
            }
        } catch {
            disconnect()
        }

        guard active && token == generation else { return }
        if reader == nil && nextCandidate >= candidates.count {
            candidates = []
            schedule(token, delay: retry)
        } else {
            schedule(token, delay: 0)
        }
    }

    private func disconnect() {
        reader?.close()
        reader = nil
        if connected {
            connected = false
            receive?(nil)
        }
    }

    deinit { stop() }
}
