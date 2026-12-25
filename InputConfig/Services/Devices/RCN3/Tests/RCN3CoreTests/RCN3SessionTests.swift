import Testing

@testable import RCN3Core

private let axisBytes: [UInt8] = [
    0x55, 0x26, 0x04, 0xd1, 0, 0, 0, 0, 0, 0x06, 0x01, 0, 0, 0x6c, 0x01, 0,
    0, 0x04, 0, 0x94, 0x06, 0, 0, 0x04, 0, 0, 0x04, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0x0e,
]
private let buttonBytes: [UInt8] = [
    0x55, 0x3a, 0x04, 0x70, 0, 0, 0, 0, 0, 0x06, 0x27, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x10,
    0x80,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x15, 0xbd,
]

@Test func probingTimeoutAndRestart() {
    var s = RCN3Session()
    let first = s.start(at: 0)
    s.feed(buttonBytes + [9, 8, 7], generation: first, at: 900)
    #expect(s.snapshot(at: 999).state == .probing)
    s.feed(axisBytes, generation: first, at: 1000)
    #expect(s.snapshot(at: 1000).state == .lost)
    let second = s.start(at: 1001)
    #expect(first != second)
    s.feed(axisBytes, generation: first, at: 1002)
    #expect(s.snapshot(at: 1002).state == .probing)
    s.feed(axisBytes, generation: second, at: 1003)
    #expect(s.snapshot(at: 1003).state == .connected)
}

@Test func axesTimeoutIndependentFromButtons() {
    var s = RCN3Session()
    let token = s.start(at: 0)
    s.feed(axisBytes, generation: token, at: 10)
    s.feed(buttonBytes, generation: token, at: 350)
    #expect(s.snapshot(at: 409).state == .connected)
    let expired = s.snapshot(at: 410)
    #expect(expired.state == .lost && expired.axes == nil && expired.buttons.isEmpty)
    s.feed(axisBytes, generation: token, at: 411)
    #expect(s.snapshot(at: 411).state == .lost)
}

@Test func orderedFeedsAndPartialReset() {
    var s = RCN3Session()
    let first = s.start(at: 0)
    s.feed(buttonBytes + Array(axisBytes.prefix(20)), generation: first, at: 10)
    #expect(s.snapshot(at: 10).buttons.isEmpty)
    s.feed(Array(axisBytes.dropFirst(20)) + buttonBytes, generation: first, at: 11)
    #expect(s.snapshot(at: 11).state == .connected)
    s.stop()
    #expect(s.snapshot(at: 12).state == .stopped)
    let second = s.start(at: 13)
    s.feed(Array(axisBytes.dropFirst(20)), generation: second, at: 14)
    #expect(s.snapshot(at: 14).state == .probing)
    s.feed(axisBytes, generation: second, at: 15)
    #expect(s.snapshot(at: 15).state == .connected)
}
