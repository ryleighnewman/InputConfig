import Darwin
import Testing

@testable import RCN3Core

private let readerAxes: [UInt8] = [
    0x55, 0x26, 0x04, 0xd1, 0, 0, 0, 0, 0, 0x06, 0x01, 0, 0, 0x6c, 0x01, 0,
    0, 0x04, 0, 0x94, 0x06, 0, 0, 0x04, 0, 0, 0x04, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0x0e,
]
private func readExact(_ fd: Int32, count: Int) throws -> [UInt8] {
    var bytes: [UInt8] = []
    while bytes.count < count {
        var item = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        try #require(poll(&item, 1, 200) == 1)
        var buffer = [UInt8](repeating: 0, count: count - bytes.count)
        let n = Darwin.read(fd, &buffer, buffer.count)
        try #require(n > 0)
        bytes += buffer.prefix(n)
    }
    return bytes
}

@Test func readerPtyHandshakeAndSplitResponse() throws {
    var master: Int32 = -1
    var slave: Int32 = -1
    try #require(openpty(&master, &slave, nil, nil, nil) == 0)
    defer {
        _ = Darwin.close(master)
        _ = Darwin.close(slave)
    }
    var bytes = [CChar](repeating: 0, count: 1024)
    try #require(ttyname_r(slave, &bytes, bytes.count) == 0)
    let name = String(decoding: bytes.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    let reader = try RCN3Reader(path: name)
    #expect(try readExact(master, count: 14) == RCN3Request.make(.enable, sequence: 0x34eb))

    let part1 = Array(readerAxes.prefix(20))
    #expect(part1.withUnsafeBytes { Darwin.write(master, $0.baseAddress, $0.count) } == part1.count)
    #expect(try reader.poll().state == .probing)
    #expect(try readExact(master, count: 13) == RCN3Request.make(.axes, sequence: 0x34ec))

    let part2 = Array(readerAxes.dropFirst(20))
    #expect(part2.withUnsafeBytes { Darwin.write(master, $0.baseAddress, $0.count) } == part2.count)
    #expect(try reader.poll().state == .connected)
    #expect(try readExact(master, count: 13) == RCN3Request.make(.axes, sequence: 0x34ed))

    #expect(try reader.poll().state == .connected)
    #expect(try readExact(master, count: 13) == RCN3Request.make(.buttons, sequence: 0x34ee))
    // Simulate a host that could not poll again before the button interval elapsed.
    usleep(25_000)
    #expect(try reader.poll().state == .connected)
    #expect(try readExact(master, count: 13) == RCN3Request.make(.axes, sequence: 0x34ef))
    reader.close()
    reader.close()
    #expect(throws: RCN3SerialPort.PortError.self) { try reader.poll() }
}
