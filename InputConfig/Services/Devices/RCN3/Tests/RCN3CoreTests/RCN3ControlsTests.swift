import Testing

@testable import RCN3Core

@Test func physicalButtons() {
    var c = RCN3Controls()
    for (key, button): (UInt8, RCN3Button) in [(2, .y), (4, .x), (96, .a)] {
        c.reset()
        c.update(mode: 16, key: key, at: 1)
        #expect(c.output(at: 1) == [button])
        c.update(mode: 16, key: 0, at: 2)
        #expect(c.output(at: 2).isEmpty)
    }
}

@Test func stableModeAndReconnect() {
    var c = RCN3Controls()
    c.update(mode: 16, key: 0, at: 0)
    c.update(mode: 32, key: 0, at: 10)
    c.update(mode: 32, key: 0, at: 129)
    #expect(c.output(at: 129).isEmpty)
    c.update(mode: 32, key: 0, at: 130)
    #expect(c.output(at: 130) == [.left])
    c.update(mode: 32, key: 0, at: 250)
    #expect(c.output(at: 270).isEmpty)
    c.update(mode: 0, key: 0, at: 280)
    c.update(mode: 0, key: 0, at: 500)
    #expect(c.output(at: 500).isEmpty)
}

@Test func holdEdgesAndNoPhantomOnLoss() {
    for release: UInt64 in [799, 800, 801] {
        var c = RCN3Controls()
        for t: UInt64 in stride(from: 0, through: 700, by: 100) {
            c.update(mode: 16, key: 128, at: t)
        }
        c.update(mode: 16, key: 128, at: 790)
        c.update(mode: 16, key: 0, at: release)
        #expect(c.output(at: release) == (release < 800 ? [.b] : [.rb]))
        c.update(mode: 16, key: 1, at: release + 10)
        #expect(!c.output(at: release + 10).contains(release < 800 ? .rb : .b))
    }
    var c = RCN3Controls()
    c.update(mode: 16, key: 128, at: 0)
    #expect(c.output(at: 150).isEmpty)
    c.update(mode: 16, key: 0, at: 151)
    #expect(c.output(at: 151).isEmpty)
}

@Test func holdReleasedAfterFiringDoesNotTap() {
    var c = RCN3Controls()
    for t: UInt64 in stride(from: 0, through: 800, by: 100) {
        c.update(mode: 16, key: 128, at: t)
    }
    #expect(c.output(at: 800) == [.rb])
    c.update(mode: 16, key: 0, at: 801)
    #expect(c.output(at: 801).isEmpty)
}

@Test func releaseInSameBatchAsHoldStillPublishesRB() {
    var c = RCN3Controls()
    for t: UInt64 in stride(from: 0, through: 800, by: 100) {
        c.update(mode: 16, key: 128, at: t)
    }
    // Multiple reports can arrive in one read. No snapshot was published yet.
    c.update(mode: 16, key: 0, at: 800)
    #expect(c.output(at: 800) == [.rb])
    c.update(mode: 16, key: 1, at: 810)
    #expect(c.output(at: 939) == [.rb])
    #expect(c.output(at: 940).isEmpty)
}
