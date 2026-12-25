import Darwin
import Foundation
import Testing

@testable import RCN3Core

private let usbAxisFrame: [UInt8] = [
    0x55, 0x26, 0x04, 0xd1, 0, 0, 0, 0, 0, 0x06, 0x01, 0, 0, 0x6c, 0x01, 0,
    0, 0x04, 0, 0x94, 0x06, 0, 0, 0x04, 0, 0, 0x04, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0x0e,
]

private final class USBTestState: @unchecked Sendable {
    private let lock = NSLock()
    private var paths: [String] = []
    private var events: [Bool] = []
    private var scans = 0

    func setPaths(_ value: [String]) {
        lock.lock()
        defer { lock.unlock() }
        paths = value
    }

    func discover() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        scans += 1
        return paths
    }

    func record(_ snapshot: RCN3Snapshot?) {
        recordActivity(snapshot?.axes != nil)
    }

    func recordActivity(_ active: Bool) {
        lock.withLock { events.append(active) }
    }

    func read() -> ([Bool], Int) {
        lock.lock()
        defer { lock.unlock() }
        return (events, scans)
    }
}

/// A nonblocking PTY peer periodically emits a known RC-N3 axis frame and
/// drains requests. The slave is opened exclusively by RCN3USB.
private final class USBTestPeer {
    let path: String
    private let queue = DispatchQueue(label: "RCN3Bridge.test.peer")
    private let master: Int32
    private let slave: Int32
    private let timer: DispatchSourceTimer
    private var stopped = false

    // Keep the PTY open and drain requests even when replies stop.
    private final class Replies: @unchecked Sendable {
        private let lock = NSLock()
        private var enabled = true
        func set(_ value: Bool) { lock.withLock { enabled = value } }
        var active: Bool { lock.withLock { enabled } }
    }
    private let replies = Replies()
    func respond(_ enabled: Bool) { replies.set(enabled) }

    init() throws {
        var master: Int32 = -1
        var slave: Int32 = -1
        var name = [CChar](repeating: 0, count: 1024)
        try #require(openpty(&master, &slave, &name, nil, nil) == 0)
        self.master = master
        self.slave = slave
        path = String(decoding: name.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        try #require(fcntl(master, F_SETFL, O_NONBLOCK) == 0)
        timer = DispatchSource.makeTimerSource(queue: queue)
        let fd = master
        timer.schedule(deadline: .now() + .milliseconds(20), repeating: .milliseconds(20))
        timer.setEventHandler { [replies] in
            var buffer = [UInt8](repeating: 0, count: 2048)
            while Darwin.read(fd, &buffer, buffer.count) > 0 {}
            guard replies.active else { return }
            _ = usbAxisFrame.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        }
        timer.resume()
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        queue.sync {
            timer.cancel()
            _ = Darwin.close(master)
            _ = Darwin.close(slave)
        }
    }

    deinit { stop() }
}

private func eventually(
    timeout: TimeInterval = 3,
    _ condition: @escaping @Sendable () -> Bool
) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return condition()
}

@Test func bridgeUSBConnectsReconnectsAndStops() async throws {
    let state = USBTestState()
    let bridge = RCN3USB(discover: { state.discover() }, retry: 0.05)
    bridge.start { state.record($0) }
    defer { bridge.stop() }

    #expect(await eventually { state.read().1 >= 2 })
    #expect(state.read().0 == [false])

    let first = try USBTestPeer()
    state.setPaths([first.path])
    #expect(await eventually { state.read().0.contains(true) })

    // Disconnect a real PTY while the reader owns its slave.
    state.setPaths([])
    first.stop()
    #expect(
        await eventually {
            let events = state.read().0
            guard let lastConnected = events.lastIndex(of: true) else { return false }
            return events.dropFirst(lastConnected + 1).contains(false)
        })

    let second = try USBTestPeer()
    defer { second.stop() }
    let oldCount = state.read().0.count
    state.setPaths([second.path])
    #expect(await eventually { state.read().0.dropFirst(oldCount).contains(true) })

    bridge.stop()
    let stoppedEvents = state.read().0
    #expect(stoppedEvents.last == false)
    // The port can be taken immediately after stop returns.
    let port = try RCN3SerialPort(path: second.path)
    port.close()
    try await Task.sleep(for: .milliseconds(200))
    #expect(state.read().0 == stoppedEvents)

    // A restart is a fresh generation and old scheduled retries stay invalid.
    bridge.start { state.record($0) }
    let countAtRestart = state.read().0.count
    #expect(await eventually { state.read().0.dropFirst(countAtRestart).contains(true) })
    bridge.stop()
}

@Test func bridgeUSBStopInsideCallback() {
    let state = USBTestState()
    let bridge = RCN3USB(discover: { state.discover() }, retry: 0.05)
    bridge.start { snapshot in
        state.record(snapshot)
        bridge.stop()
    }
    #expect(state.read().0 == [false, false])
}

@Test func silentFirstPortDoesNotBlockSecondPort() async throws {
    let silent = try USBTestPeer()
    defer { silent.stop() }
    silent.respond(false)
    let working = try USBTestPeer()
    defer { working.stop() }
    let state = USBTestState()
    state.setPaths([silent.path, working.path])
    let bridge = RCN3USB(discover: { state.discover() }, retry: 0.05)
    bridge.start { state.record($0) }
    defer { bridge.stop() }
    try #require(await eventually { state.read().0.last == true })
    // The first port must have been released while the second is in use.
    let available = try RCN3SerialPort(path: silent.path)
    available.close()
    #expect(throws: (any Error).self) { try RCN3SerialPort(path: working.path) }
}

@Test func silenceReleasesInputAndSamePortRecovers() async throws {
    let peer = try USBTestPeer()
    defer { peer.stop() }
    let state = USBTestState()
    state.setPaths([peer.path])
    let usb = RCN3USB(discover: { state.discover() }, retry: 0.05)
    usb.start { state.record($0) }
    defer { usb.stop() }
    try #require(await eventually { state.read().0.last == true })
    peer.respond(false)
    try #require(await eventually { state.read().0.last == false })
    peer.respond(true)
    #expect(await eventually { state.read().0.last == true })
}
