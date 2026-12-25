import Testing

@testable import RCN3Core

private func checksum(_ bytes: [UInt8], seed: UInt16, polynomial: UInt16) -> UInt16 {
    var value = seed
    for byte in bytes {
        value ^= UInt16(byte)
        for _ in 0..<8 {
            value = value & 1 == 1 ? value >> 1 ^ polynomial : value >> 1
        }
    }
    return value
}

private func fixture(buttons: Bool = false, dial: UInt16 = 1024) -> [UInt8] {
    var bytes = [UInt8](repeating: 0, count: buttons ? 56 : 36)
    bytes[0] = 85
    bytes[1] = UInt8(bytes.count + 2)
    bytes[2] = 4
    bytes[3] = UInt8(checksum(Array(bytes[0..<3]), seed: 0x77, polynomial: 0x8c))
    bytes[9] = 6
    bytes[10] = buttons ? 39 : 1
    if buttons {
        bytes[28] = 16
        bytes[29] = 128
    } else {
        for (i, value) in [UInt16(364), 1024, 1684, 1024, dial].enumerated() {
            bytes[13 + i * 3] = UInt8(value & 255)
            bytes[14 + i * 3] = UInt8(value >> 8)
        }
    }
    let sum = checksum(bytes, seed: 0x3692, polynomial: 0x8408)
    return bytes + [UInt8(sum & 255), UInt8(sum >> 8)]
}

@Test func requests() {
    #expect(
        RCN3Request.make(.buttons, sequence: .max) == [
            0x55, 0x0d, 0x04, 0x33, 0x0a, 0x06, 0xff, 0xff, 0x40, 0x06, 0x27, 0xdc, 0x02,
        ])
    #expect(
        RCN3Request.make(.enable, sequence: 0x34eb) == [
            0x55, 0x0e, 0x04, 0x66, 0x0a, 0x06, 0xeb, 0x34, 0x40, 0x06, 0x24, 0x01, 0xd9, 0xec,
        ])
    #expect(
        RCN3Request.make(.axes, sequence: 0x34ec) == [
            0x55, 0x0d, 0x04, 0x33, 0x0a, 0x06, 0xec, 0x34, 0x40, 0x06, 0x01, 0xa8, 0x14,
        ])
}

@Test func splitAndRecovery() {
    for buttons in [false, true] {
        let bytes = fixture(buttons: buttons)
        let expected: RCN3Frame = buttons ? .buttons(mode: 16, key: 128) : .axes([364, 1024, 1684, 1024, 1024])
        for split in 0...bytes.count {
            var decoder = RCN3Decoder()
            let first = decoder.feed(Array(bytes[..<split]))
            let second = decoder.feed(Array(bytes[split...]))
            #expect(first + second == [expected])
        }
        for index in bytes.indices {
            var damaged = bytes
            damaged[index] ^= 1
            var decoder = RCN3Decoder()
            #expect(decoder.feed(damaged + bytes) == [expected])
        }
        var decoder = RCN3Decoder()
        #expect(decoder.feed([9, 8, 7] + bytes + bytes) == [expected, expected])
    }
}

@Test func invalidDialIsNeutral() {
    var decoder = RCN3Decoder()
    #expect(decoder.feed(fixture(dial: 65535)) == [.axes([364, 1024, 1684, 1024, 1024])])
}

@Test func truncatedButtonsCannotHideNextAxes() {
    for size in 1..<58 {
        var decoder = RCN3Decoder()
        let input = Array(fixture(buttons: true).prefix(size)) + fixture()
        let expected = RCN3Frame.axes([364, 1024, 1684, 1024, 1024])
        let first = decoder.feed(input)
        let tail = decoder.finish()
        #expect(first + tail == [expected])
        var live = RCN3Decoder()
        #expect(live.feed(input + fixture()) == [expected, expected])
    }
}

@Test func everySingleBitErrorIsRejected() {
    for original in [fixture(), fixture(buttons: true)] {
        for i in original.indices {
            for bit in 0..<8 {
                var decoder = RCN3Decoder()
                var damaged = original
                damaged[i] ^= 1 << bit
                #expect(decoder.feed(damaged).isEmpty)
                #expect(decoder.feed(original).count == 1)
            }
        }
    }
}

@Test func validButtonPacketTakesPriorityOverEmbeddedFrame() {
    var packet = fixture(buttons: true)
    packet.replaceSubrange(12..<50, with: fixture())
    let sum = checksum(Array(packet.prefix(56)), seed: 0x3692, polynomial: 0x8408)
    packet[56] = UInt8(truncatingIfNeeded: sum)
    packet[57] = UInt8(sum >> 8)
    var decoder = RCN3Decoder()
    #expect(decoder.feed(Array(packet.prefix(50))).isEmpty)
    #expect(decoder.feed(Array(packet.suffix(8))) == [.buttons(mode: packet[28], key: packet[29])])
}
