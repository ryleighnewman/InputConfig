import Testing

@testable import RCN3Core

@Test func axisRoutingAndLimits() throws {
    let a = try #require(RCN3Axes(raw: [364, 1684, 694, 1354, 364]))
    #expect(a.lx == 0.5)
    #expect(a.ly == -0.5)
    #expect(a.rx == -1)
    #expect(a.ry == 1)
    #expect(a.lt == 1 && a.rt == 0)
    #expect(RCN3Axes(raw: [1024, 1024, 1024, 1024]) == nil)
    #expect(RCN3Axes(raw: [249, 1024, 1024, 1024, 1024]) == nil)
    #expect(RCN3Axes(raw: [1801, 1024, 1024, 1024, 1024]) == nil)
    let invalid = try #require(RCN3Axes(raw: [1024, 1024, 1024, 1024, 65535]))
    #expect(invalid.lt == 0 && invalid.rt == 0)
    let right = try #require(RCN3Axes(raw: [1024, 1024, 1024, 1024, 1684]))
    #expect(right.lt == 0 && right.rt == 1)
}

@Test func allStickPositionsAreMonotonicAndIndependent() throws {
    for index in 0..<4 {
        var previous = -2.0
        for position in 364...1684 {
            var raw: [UInt16] = Array(repeating: 1024, count: 5)
            raw[index] = UInt16(position)
            let a = try #require(RCN3Axes(raw: raw))
            let values = [a.rx, a.ry, a.ly, a.lx]
            #expect(values[index] >= previous)
            #expect(values.enumerated().allSatisfy { $0.offset == index || $0.element == 0 })
            #expect(a.lt == 0 && a.rt == 0)
            previous = values[index]
        }
        #expect(previous == 1)
    }
}

@Test func dialNeverActivatesBothTriggers() throws {
    for position in 250...1800 {
        let a = try #require(RCN3Axes(raw: [1024, 1024, 1024, 1024, UInt16(position)]))
        #expect(a.lt >= 0 && a.rt >= 0 && a.lt * a.rt == 0)
        #expect(a.lt <= 1 && a.rt <= 1)
    }
}
