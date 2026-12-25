enum RCN3SessionState: Equatable, Sendable {
    case stopped, probing, connected, lost
}

struct RCN3Snapshot: Equatable, Sendable {
    let state: RCN3SessionState
    let axes: RCN3Axes?
    let buttons: Set<RCN3Button>
}

struct RCN3Session: Sendable {
    private var generation: UInt64 = 0
    private var state: RCN3SessionState = .stopped
    private var decoder = RCN3Decoder()
    private var controls = RCN3Controls()
    private var axes: RCN3Axes?
    private var deadlineOrigin: UInt64 = 0

    @discardableResult
    mutating func start(at ms: UInt64) -> UInt64 {
        precondition(generation < UInt64.max, "Session generation exhausted")
        generation += 1
        decoder = RCN3Decoder()
        controls.reset()
        axes = nil
        state = .probing
        deadlineOrigin = ms
        return generation
    }

    mutating func stop() {
        decoder = RCN3Decoder()
        controls.reset()
        axes = nil
        state = .stopped
    }

    private mutating func expire(at ms: UInt64) {
        guard state == .probing || state == .connected else { return }
        let limit: UInt64 = state == .probing ? 1000 : 400
        if ms < deadlineOrigin || ms - deadlineOrigin >= limit {
            state = .lost
            axes = nil
            controls.reset()
            decoder = RCN3Decoder()
        }
    }

    mutating func feed(_ bytes: [UInt8], generation token: UInt64, at ms: UInt64) {
        guard token == generation else { return }
        expire(at: ms)
        guard state == .probing || state == .connected else { return }
        for frame in decoder.feed(bytes) {
            switch frame {
            case .axes(let raw):
                guard let value = RCN3Axes(raw: raw) else { continue }
                axes = value
                state = .connected
                deadlineOrigin = ms
            case .buttons(let mode, let key):
                guard state == .connected else { continue }
                controls.update(mode: mode, key: key, at: ms)
            }
        }
    }

    // Check health before polling without consuming an unreported hold.
    mutating func connectionState(at ms: UInt64) -> RCN3SessionState {
        expire(at: ms)
        return state
    }

    mutating func snapshot(at ms: UInt64) -> RCN3Snapshot {
        expire(at: ms)
        return RCN3Snapshot(
            state: state, axes: axes,
            buttons: state == .connected ? controls.output(at: ms) : [])
    }
}
