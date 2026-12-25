enum RCN3Frame: Equatable, Sendable {
    case axes([UInt16])
    case buttons(mode: UInt8, key: UInt8)
}

private func crc(_ bytes: ArraySlice<UInt8>, seed: UInt16, polynomial: UInt16) -> UInt16 {
    var value = seed
    for byte in bytes {
        value ^= UInt16(byte)
        for _ in 0..<8 {
            value = (value & 1 == 1) ? (value >> 1) ^ polynomial : value >> 1
        }
    }
    return value
}

enum RCN3Request {
    enum Kind { case enable, axes, buttons }
    static func make(_ kind: Kind, sequence: UInt16) -> [UInt8] {
        let header: [UInt8] = [85, kind == .enable ? 14 : 13, 4]
        var result =
            header + [
                UInt8(crc(header[...], seed: 0x77, polynomial: 0x8c)), 10, 6,
                UInt8(sequence & 0xff), UInt8(sequence >> 8),
            ]
        switch kind {
        case .enable: result += [64, 6, 36, 1]
        case .axes: result += [64, 6, 1]
        case .buttons: result += [64, 6, 39]
        }
        let sum = crc(result[...], seed: 0x3692, polynomial: 0x8408)
        return result + [UInt8(sum & 0xff), UInt8(sum >> 8)]
    }
}

struct RCN3Decoder: Sendable {
    private var buffer: [UInt8] = []
    init() {}

    /// Call only at an actual stream boundary, never between ordinary USB reads.
    /// Recover a complete reply behind a truncated header, then discard any tail.
    mutating func finish() -> [RCN3Frame] {
        let remaining = Array(buffer.dropFirst())
        buffer.removeAll(keepingCapacity: true)
        let recovered = feed(remaining)
        buffer.removeAll(keepingCapacity: true)
        return recovered
    }

    mutating func feed(_ bytes: [UInt8]) -> [RCN3Frame] {
        var frames: [RCN3Frame] = []
        for byte in bytes {
            buffer.append(byte)
            while !buffer.isEmpty {
                guard buffer[0] == 85 else {
                    buffer.removeFirst()
                    continue
                }
                guard buffer.count >= 3 else { break }
                let length = Int(buffer[1])
                guard length == 38 || length == 58, buffer[2] == 4 else {
                    buffer.removeFirst()
                    continue
                }
                guard buffer.count >= 4 else { break }
                guard UInt8(crc(buffer[0..<3], seed: 0x77, polynomial: 0x8c)) == buffer[3] else {
                    buffer.removeFirst()
                    continue
                }
                if buffer.count >= 11 && (buffer[9] != 6 || buffer[10] != (length == 38 ? 1 : 39)) {
                    buffer.removeFirst()
                    continue
                }
                // Do not mistake bytes inside a fragmented outer reply for another packet.
                guard buffer.count >= length else { break }
                guard crc(buffer[0..<length], seed: 0x3692, polynomial: 0x8408) == 0 else {
                    buffer.removeFirst()
                    continue
                }
                if length == 38 {
                    var values: [UInt16] = []
                    for offset in [13, 16, 19, 22, 25] {
                        let low = UInt16(buffer[offset])
                        let high = UInt16(buffer[offset + 1])
                        values.append(low | (high << 8))
                    }
                    if values.prefix(4).allSatisfy({ (250...1800).contains($0) }) {
                        if !(250...1800).contains(values[4]) { values[4] = 1024 }
                        frames.append(.axes(values))
                    }
                } else {
                    frames.append(.buttons(mode: buffer[28], key: buffer[29]))
                }
                buffer.removeFirst(length)
            }
        }
        return frames
    }
}
