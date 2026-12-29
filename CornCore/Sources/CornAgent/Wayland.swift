import Foundation
#if canImport(Glibc)
import Glibc
#endif

/// The Wayland wire format, as far as the idle notification needs it (no `libwayland-client`: a handful of messages
/// on one socket). A message is the object's ID, a word with its size (high 16 bits) and opcode (low 16 bits), and
/// its arguments in 32-bit words; a string is its length with the closing NUL, then its bytes padded to a word.
public enum WaylandWire {
    public enum Argument: Equatable, Sendable {
        case uint(UInt32)
        case string(String)
    }

    /// One message from the compositor.
    public struct Message: Equatable, Sendable {
        public var object: UInt32
        public var opcode: UInt16
        public var payload: [UInt8]

        public init(object: UInt32, opcode: UInt16, payload: [UInt8]) {
            self.object = object
            self.opcode = opcode
            self.payload = payload
        }

        /// The 32-bit word at `offset` bytes into the payload.
        public func uint(at offset: Int) -> UInt32? {
            guard offset >= 0, offset + 4 <= payload.count else { return nil }
            return payload[offset ..< offset + 4].enumerated().reduce(0) { $0 | UInt32($1.element) << (8 * UInt32($1.offset)) }
        }

        /// The string at `offset`, and the offset after it.
        public func string(at offset: Int) -> (String, Int)? {
            guard let length = uint(at: offset).map(Int.init), length > 0, offset + 4 + length <= payload.count else { return nil }
            let bytes = payload[(offset + 4) ..< (offset + 4 + length - 1)]
            return (String(decoding: bytes, as: UTF8.self), offset + 4 + (length + 3) / 4 * 4)
        }
    }

    /// The bytes of a request.
    public static func request(object: UInt32, opcode: UInt16, _ arguments: [Argument]) -> [UInt8] {
        var body: [UInt8] = []
        for argument in arguments {
            switch argument {
            case let .uint(n): body += word(n)
            case let .string(s):
                let bytes = Array(s.utf8) + [0]
                body += word(UInt32(bytes.count)) + bytes + [UInt8](repeating: 0, count: (4 - bytes.count % 4) % 4)
            }
        }
        return word(object) + word(UInt32(8 + body.count) << 16 | UInt32(opcode)) + body
    }

    /// Takes the whole messages off the front of `buffer`; `nil` when a header is broken (a size below 8).
    public static func messages(_ buffer: inout [UInt8]) -> [Message]? {
        var out: [Message] = []
        var at = 0
        while buffer.count - at >= 8 {
            let header = Message(object: 0, opcode: 0, payload: Array(buffer[at ..< at + 8]))
            guard let object = header.uint(at: 0), let word = header.uint(at: 4) else { break }
            let size = Int(word >> 16)
            guard size >= 8 else { return nil }
            guard buffer.count - at >= size else { break }
            out.append(Message(object: object, opcode: UInt16(word & 0xffff), payload: Array(buffer[at + 8 ..< at + size])))
            at += size
        }
        buffer.removeFirst(at)
        return out
    }

    static func word(_ n: UInt32) -> [UInt8] { [UInt8(n & 0xff), UInt8(n >> 8 & 0xff), UInt8(n >> 16 & 0xff), UInt8(n >> 24)] }
}

/// What the compositor says about the user's input.
public enum InputIdle: Equatable, Sendable {
    /// Input within the idle limit.
    case active
    /// No input for the idle limit.
    case idle
}

/// Why idle time can't be had from the compositor.
public struct WaylandFailure: Error, Equatable, CustomStringConvertible {
    public var description: String
    public init(_ description: String) { self.description = description }
}

/// One connection to the compositor asking for `ext-idle-notify-v1`: binds the seat and the notifier, asks for one
/// notification with the idle limit and then only reads (no polling). Version 2's input notification ignores idle
/// inhibitors (a playing video), so only input counts, as on macOS; a compositor with version 1 only gives the
/// notification that honours them, which keeps the user active longer (`ignoresInhibitors` false).
public final class IdleNotification {
    private let fd: Int32
    private var buffer: [UInt8] = []
    private var pending: [WaylandWire.Message] = []
    /// The notifier's version is 2 or more: the notification ignores inhibitors.
    public private(set) var ignoresInhibitors = false

    // The client's object IDs, in the order they are created.
    static let display: UInt32 = 1, registry: UInt32 = 2, firstSync: UInt32 = 3, seat: UInt32 = 4, notifier: UInt32 = 5,
               notification: UInt32 = 6, secondSync: UInt32 = 7

    /// Takes over the connected socket `fd` (closed with this object).
    public init(fd: Int32) {
        self.fd = fd
    }

    deinit { close(fd) }

    /// Asks for a notification after `timeout` seconds without input; every reply comes within `limit` seconds.
    public func start(timeout: TimeInterval, limit: TimeInterval = 2) throws {
        setReceiveTimeout(limit)
        defer { setReceiveTimeout(0) }
        try send(WaylandWire.request(object: Self.display, opcode: 1, [.uint(Self.registry)])
            + WaylandWire.request(object: Self.display, opcode: 0, [.uint(Self.firstSync)]))
        var seat: (name: UInt32, version: UInt32)?
        var notifier: (name: UInt32, version: UInt32)?
        try readUntilDone(Self.firstSync) { m in
            guard m.object == Self.registry, m.opcode == 0, let name = m.uint(at: 0), let (interface, next) = m.string(at: 4),
                  let version = m.uint(at: next) else { return }
            if interface == "wl_seat", seat == nil { seat = (name, version) }
            if interface == "ext_idle_notifier_v1" { notifier = (name, version) }
        }
        guard let notifier else { throw WaylandFailure("the compositor has no ext-idle-notify") }
        guard let seat else { throw WaylandFailure("the compositor has no seat") }
        let version = min(notifier.version, 2)
        ignoresInhibitors = version >= 2
        let ms = UInt32(max(1, min(Double(UInt32.max), timeout * 1000)))
        try send(WaylandWire.request(object: Self.registry, opcode: 0, [.uint(seat.name), .string("wl_seat"), .uint(1), .uint(Self.seat)])
            + WaylandWire.request(object: Self.registry, opcode: 0,
                                  [.uint(notifier.name), .string("ext_idle_notifier_v1"), .uint(version), .uint(Self.notifier)])
            // get_input_idle_notification (2) ignores inhibitors; get_idle_notification (1) honours them.
            + WaylandWire.request(object: Self.notifier, opcode: version >= 2 ? 2 : 1, [.uint(Self.notification), .uint(ms), .uint(Self.seat)])
            + WaylandWire.request(object: Self.display, opcode: 0, [.uint(Self.secondSync)]))
        try readUntilDone(Self.secondSync) { m in
            if m.object == Self.notification { pending.append(m) }
        }
    }

    /// Waits for the next change of the user's input (blocks without a time limit); throws when the connection ends
    /// or the compositor reports an error.
    public func next() throws -> InputIdle {
        while true {
            let m = pending.isEmpty ? try read() : pending.removeFirst()
            if m.object == Self.notification {
                if m.opcode == 0 { return .idle }
                if m.opcode == 1 { return .active }
            }
        }
    }

    private func readUntilDone(_ callback: UInt32, _ each: (WaylandWire.Message) -> Void) throws {
        while true {
            let m = try read()
            if m.object == callback, m.opcode == 0 { return }
            each(m)
        }
    }

    /// Messages read and not handed out yet.
    private var parsed: [WaylandWire.Message] = []

    /// The next message; a `wl_display.error` is thrown.
    private func read() throws -> WaylandWire.Message {
        while parsed.isEmpty {
            var chunk = [UInt8](repeating: 0, count: 4096)
            let n = Glibc.read(fd, &chunk, chunk.count)
            if n < 0, errno == EINTR { continue }
            if n < 0, errno == EAGAIN || errno == EWOULDBLOCK { throw WaylandFailure("no answer from the compositor in time") }
            guard n > 0 else { throw WaylandFailure("the compositor closed the connection") }
            buffer += chunk[0 ..< n]
            guard let messages = WaylandWire.messages(&buffer) else { throw WaylandFailure("a broken message from the compositor") }
            parsed = messages
        }
        let m = parsed.removeFirst()
        if m.object == Self.display, m.opcode == 0 {
            throw WaylandFailure("the compositor reported an error \(m.uint(at: 4) ?? 0): \(m.string(at: 8)?.0 ?? "")")
        }
        return m
    }

    private func send(_ bytes: [UInt8]) throws {
        var done = 0
        while done < bytes.count {
            let n = bytes[done...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { throw WaylandFailure("can't write to the compositor") }
            done += n
        }
    }

    private func setReceiveTimeout(_ seconds: TimeInterval) {
        var tv = timeval(tv_sec: Int(seconds), tv_usec: Int((seconds - floor(seconds)) * 1e6))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }
}
