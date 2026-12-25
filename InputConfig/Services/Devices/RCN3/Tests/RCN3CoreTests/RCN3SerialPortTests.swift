import Darwin
import Testing

@testable import RCN3Core

@Test func serialRoundTripAndRestore() throws {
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
    let path = name
    var before = termios()
    #expect(tcgetattr(slave, &before) == 0)
    let port = try RCN3SerialPort(path: path)
    #expect(throws: RCN3SerialPort.PortError.self) { try RCN3SerialPort(path: path) }
    #expect(try port.read(timeoutMS: 1).isEmpty)
    let input: [UInt8] = [1, 2, 3]
    #expect(input.withUnsafeBytes { Darwin.write(master, $0.baseAddress, $0.count) } == 3)
    #expect(try port.read(timeoutMS: 100) == input)
    try port.write([4, 5, 6])
    var output = [UInt8](repeating: 0, count: 3)
    var readable = pollfd(fd: master, events: Int16(POLLIN), revents: 0)
    try #require(poll(&readable, 1, 200) == 1)
    #expect(Darwin.read(master, &output, 3) == 3)
    #expect(output == [4, 5, 6])
    port.close()
    port.close()
    var after = termios()
    #expect(tcgetattr(slave, &after) == 0)
    #expect(after.c_iflag == before.c_iflag)
    #expect(after.c_oflag == before.c_oflag)
    #expect(after.c_cflag == before.c_cflag)
    // Darwin sets PENDIN when restoring canonical input. It is transient tty state.
    let settings = ~tcflag_t(PENDIN)
    #expect((after.c_lflag & settings) == (before.c_lflag & settings))
    #expect(after.c_ispeed == before.c_ispeed)
    #expect(after.c_ospeed == before.c_ospeed)
    #expect(throws: RCN3SerialPort.PortError.self) { try port.read() }
}

@Test func repeatedCloseReleasesPortAndHangupIsReported() throws {
    var master: Int32 = -1
    var slave: Int32 = -1
    var path = [CChar](repeating: 0, count: 1024)
    try #require(openpty(&master, &slave, &path, nil, nil) == 0)
    defer {
        if master >= 0 { _ = Darwin.close(master) }
        _ = Darwin.close(slave)
    }
    let name = String(decoding: path.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    for _ in 0..<100 {
        let p = try RCN3SerialPort(path: name)
        p.close()
        p.close()
    }
    let port = try RCN3SerialPort(path: name)
    defer { port.close() }
    try #require(Darwin.close(master) == 0)
    master = -1
    #expect(throws: RCN3SerialPort.PortError.self) { try port.read(timeoutMS: 100) }
}
