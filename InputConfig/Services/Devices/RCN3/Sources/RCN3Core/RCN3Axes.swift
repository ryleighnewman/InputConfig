/// Normalized RC-N3 values before InputConfig deadzones.
struct RCN3Axes: Equatable, Sendable {
    let lx, ly, rx, ry, lt, rt: Double

    init?(raw: [UInt16]) {
        guard raw.count == 5, raw.prefix(4).allSatisfy({ (250...1800).contains($0) }) else {
            return nil
        }
        func normalized(_ value: UInt16) -> Double {
            min(1, max(-1, (Double(value) - 1024) / 660))
        }
        lx = normalized(raw[3])
        ly = normalized(raw[2])
        rx = normalized(raw[0])
        ry = normalized(raw[1])
        let dial = (250...1800).contains(raw[4]) ? normalized(raw[4]) : 0
        lt = max(-dial, 0)
        rt = max(dial, 0)
    }
}
