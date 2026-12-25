import Darwin
import Foundation

/// A trusted caller supplies the device path, never a preset. All methods,
/// including close and destruction, must run on one serial owner queue.
final class RCN3SerialPort {
    enum PortError: Error {
        case system(Int32)
        case notTerminal
        case timeout
        case endOfFile
        case closed
    }

    private var descriptor: Int32 = -1
    private var saved: termios?
    private var locked = false

    init(path: String) throws {
        let fd = Darwin.open(path, O_RDWR | O_NOCTTY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw PortError.system(errno) }
        descriptor = fd
        do {
            guard isatty(fd) == 1 else { throw PortError.notTerminal }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw PortError.system(errno) }
            locked = true
            var original = termios()
            guard tcgetattr(fd, &original) == 0 else { throw PortError.system(errno) }
            saved = original
            var raw = original
            cfmakeraw(&raw)
            guard cfsetspeed(&raw, speed_t(B115200)) == 0 else { throw PortError.system(errno) }
            raw.c_cflag |= tcflag_t(CLOCAL | CREAD)
            raw.c_cflag &= ~tcflag_t(CRTSCTS)
            guard tcsetattr(fd, TCSANOW, &raw) == 0 else { throw PortError.system(errno) }
        } catch {
            close()
            throw error
        }
    }

    func close() {
        guard descriptor >= 0 else { return }
        let fd = descriptor
        descriptor = -1
        if var original = saved { _ = tcsetattr(fd, TCSANOW, &original) }
        saved = nil
        if locked {
            _ = flock(fd, LOCK_UN)
            locked = false
        }
        _ = Darwin.close(fd)
    }

    deinit { close() }

    private func ready(_ events: Int16, deadline: UInt64) throws -> Bool {
        guard descriptor >= 0 else { throw PortError.closed }
        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            let remaining =
                now >= deadline ? 0 : Int32(min((deadline - now + 999_999) / 1_000_000, UInt64(Int32.max)))
            var item = pollfd(fd: descriptor, events: events, revents: 0)
            let result = poll(&item, 1, remaining)
            if result == 0 { return false }
            if result < 0 {
                if errno == EINTR && DispatchTime.now().uptimeNanoseconds < deadline { continue }
                if errno == EINTR { return false }
                throw PortError.system(errno)
            }
            if item.revents & Int16(POLLNVAL) != 0 { throw PortError.closed }
            if item.revents & Int16(POLLERR) != 0 { throw PortError.system(EIO) }
            if item.revents & events != 0 { return true }
            if item.revents & Int16(POLLHUP) != 0 { throw PortError.endOfFile }
            if DispatchTime.now().uptimeNanoseconds >= deadline { return false }
        }
    }

    private func deadline(_ timeoutMS: Int32) -> UInt64 {
        DispatchTime.now().uptimeNanoseconds + UInt64(max(0, timeoutMS)) * 1_000_000
    }

    func write(_ bytes: [UInt8], timeoutMS: Int32 = 50) throws {
        guard descriptor >= 0 else { throw PortError.closed }
        let end = deadline(timeoutMS)
        var offset = 0
        while offset < bytes.count {
            guard try ready(Int16(POLLOUT), deadline: end) else { throw PortError.timeout }
            let count = bytes.withUnsafeBytes { raw in
                Darwin.write(descriptor, raw.baseAddress!.advanced(by: offset), raw.count - offset)
            }
            if count > 0 {
                offset += count
            } else if count == 0 {
                throw PortError.endOfFile
            } else if errno != EINTR && errno != EAGAIN {
                throw PortError.system(errno)
            }
            if offset < bytes.count && DispatchTime.now().uptimeNanoseconds >= end {
                throw PortError.timeout
            }
        }
    }

    func read(timeoutMS: Int32 = 15) throws -> [UInt8] {
        let end = deadline(timeoutMS)
        while try ready(Int16(POLLIN), deadline: end) {
            var bytes = [UInt8](repeating: 0, count: 4096)
            let count = Darwin.read(descriptor, &bytes, bytes.count)
            if count > 0 { return Array(bytes.prefix(count)) }
            if count == 0 { throw PortError.endOfFile }
            if errno != EINTR && errno != EAGAIN { throw PortError.system(errno) }
            if DispatchTime.now().uptimeNanoseconds >= end { return [] }
        }
        return []
    }
}
