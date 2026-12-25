enum RCN3Button: Hashable, Sendable {
    case a, b, x, y, rb, left, up, right
}

/// Each update reflects one valid button report. Timestamps must be monotonic.
struct RCN3Controls: Sendable {
    private var last: UInt64?
    private var mode: UInt8?
    private var candidate: UInt8?
    private var candidateSince: UInt64 = 0
    private var modePulse: (button: RCN3Button, until: UInt64)?
    private var key: UInt8 = 0
    private var pressSince: UInt64?
    private var holdPublished = false
    private var releasePulse: (button: RCN3Button, until: UInt64)?

    init() {}

    mutating func reset() { self = Self() }

    private mutating func expire(at ms: UInt64) {
        if let last, ms < last || ms - last >= 150 {
            reset()
        }
        if let pulse = modePulse, ms >= pulse.until { modePulse = nil }
        if let pulse = releasePulse, ms >= pulse.until { releasePulse = nil }
    }

    private func mappedMode(_ mode: UInt8) -> RCN3Button? {
        switch mode {
        case 32: return .left
        case 16: return .up
        case 0: return .right
        default: return nil
        }
    }

    mutating func update(mode newMode: UInt8, key newKey: UInt8, at ms: UInt64) {
        expire(at: ms)
        last = ms
        if let target = mappedMode(newMode) {
            if mode == nil {
                mode = newMode
                candidate = newMode
                candidateSince = ms
            } else {
                if candidate != newMode {
                    candidate = newMode
                    candidateSince = ms
                }
                if mode != newMode && ms - candidateSince >= 120 {
                    mode = newMode
                    modePulse = (target, ms &+ 140)
                }
            }
        } else {
            candidate = nil
        }

        if newKey == 128 {
            if pressSince == nil {
                pressSince = ms
                holdPublished = false
                releasePulse = nil
            }
        } else if let start = pressSince {
            if holdPublished {
                releasePulse = nil
            } else if ms - start >= 800 {
                releasePulse = (.rb, ms &+ 140)
            } else {
                releasePulse = (.b, ms &+ 140)
            }
            pressSince = nil
            holdPublished = false
        }
        key = newKey
    }

    mutating func output(at ms: UInt64) -> Set<RCN3Button> {
        expire(at: ms)
        if let start = pressSince, ms >= start, ms - start >= 800 {
            holdPublished = true
        }
        var result: Set<RCN3Button> = []
        switch key {
        case 2: result.insert(.y)
        case 4: result.insert(.x)
        case 96: result.insert(.a)
        default: break
        }
        if holdPublished && pressSince != nil { result.insert(.rb) }
        if let pulse = modePulse { result.insert(pulse.button) }
        if let pulse = releasePulse { result.insert(pulse.button) }
        return result
    }
}
