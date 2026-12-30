import CDBus
import Foundation

/// A value in a D-Bus reply, as far as AT-SPI needs them.
public indirect enum DBusValue: Hashable, Sendable {
    case string(String)
    case objectPath(String)
    case bool(Bool)
    case int32(Int32)
    case uint32(UInt32)
    case int64(Int64)
    case uint64(UInt64)
    case double(Double)
    case array([DBusValue])
    /// A struct, or a dict entry (key, value).
    case structure([DBusValue])
    case variant(DBusValue)
    case other

    public var string: String? {
        switch self {
        case let .string(s), let .objectPath(s): s
        case let .variant(v): v.string
        default: nil
        }
    }

    public var uint32: UInt32? {
        switch self {
        case let .uint32(n): n
        case let .int32(n): UInt32(bitPattern: n)
        case let .variant(v): v.uint32
        default: nil
        }
    }

    public var int32: Int32? {
        switch self {
        case let .int32(n): n
        case let .uint32(n): Int32(bitPattern: n)
        case let .variant(v): v.int32
        default: nil
        }
    }

    public var bool: Bool? {
        switch self {
        case let .bool(b): b
        case let .variant(v): v.bool
        default: nil
        }
    }

    public var items: [DBusValue]? {
        switch self {
        case let .array(a), let .structure(a): a
        case let .variant(v): v.items
        default: nil
        }
    }

    /// An `a{ss}` (or `a{sv}` of strings) as a dictionary.
    public var stringDictionary: [String: String]? {
        guard let entries = items else { return nil }
        var out: [String: String] = [:]
        for entry in entries {
            guard let pair = entry.items, pair.count == 2, let k = pair[0].string else { return nil }
            out[k] = pair[1].string ?? ""
        }
        return out
    }
}

/// An argument of a D-Bus call.
public enum DBusArgument: Sendable {
    case string(String)
    case int32(Int32)
    case bool(Bool)
    /// A string in a variant (`Properties.Set`).
    case variantString(String)
    case variantBool(Bool)
    case uint32(UInt32)
    /// An array of strings (`as`).
    case strings([String])
    /// An empty dictionary of the entry signature given (`{sv}`).
    case emptyDictionary(String)
    /// An AT-SPI `Collection` match rule, `(aiia{ss}iaiiasib)`: states and roles as bit sets (words of 32 bits)
    /// with their match types; no attributes or interfaces asked for; not inverted.
    case matchRule(states: [Int32], stateMatch: Int32, roles: [Int32], roleMatch: Int32)
}

/// Why a D-Bus call gave no answer.
public enum DBusFailure: Error, Hashable, Sendable, CustomStringConvertible {
    /// No reply within the call's time limit.
    case timedOut(String)
    /// The peer left the bus, or the connection is closed.
    case gone(String)
    /// The peer answered with an error (no such object, method or interface), or a reply of another type.
    case rejected(String)

    public var description: String {
        switch self {
        case let .timedOut(s): "no answer: \(s)"
        case let .gone(s): "gone: \(s)"
        case let .rejected(s): "rejected: \(s)"
        }
    }
}

/// A D-Bus method call that waits at most `timeout` seconds (`DBusConnection`; tests answer from a fake).
public protocol DBusCaller: AnyObject {
    func call(_ destination: String, _ path: String, _ interface: String, _ method: String,
              _ arguments: [DBusArgument], timeout: TimeInterval) throws -> [DBusValue]
}

/// A connection that can tell whether it is still up (`DBusConnection`; tests answer from a fake).
public protocol DBusLink: DBusCaller {
    var connected: Bool { get }
}

/// A connection that also receives signals (`DBusConnection`; tests answer from a fake).
public protocol DBusSignalSource: DBusCaller {
    func nextSignal(timeout: TimeInterval) throws -> DBusSignal?
}

/// A signal received on a connection.
public struct DBusSignal: Hashable, Sendable {
    /// The unique name of the connection that sent it, as the bus stamped it (`org.freedesktop.DBus` for the bus
    /// itself): the only part of a signal a peer can't make up. Any peer may send a signal of any path, interface
    /// and member straight to a connection, match rules or not.
    public var sender: String
    public var path: String
    public var interface: String
    public var member: String
    public var arguments: [DBusValue]

    public init(sender: String, path: String, interface: String, member: String, arguments: [DBusValue]) {
        self.sender = sender
        self.path = path
        self.interface = interface
        self.member = member
        self.arguments = arguments
    }
}

/// One private connection to a D-Bus bus (libdbus, safe to use from any thread, but each connection here is used
/// from one queue). Every call blocks for at most its time limit.
public final class DBusConnection: DBusLink, DBusSignalSource, @unchecked Sendable {
    let raw: OpaquePointer
    private static let threads: Void = { _ = dbus_threads_init_default() }()

    private init(raw: OpaquePointer) {
        self.raw = raw
        dbus_connection_set_exit_on_disconnect(raw, 0)
    }

    deinit {
        dbus_connection_close(raw)
        dbus_connection_unref(raw)
    }

    /// A new private connection to the bus at `address`, registered on it (`Hello`); connecting, authenticating
    /// and registering end by `deadline` (`DBusFailure.timedOut` otherwise), unlike libdbus's own registration,
    /// which waits its default of 25 seconds.
    public static func open(address: String, until deadline: Date) throws -> DBusConnection {
        _ = threads
        let connection = DBusConnection(raw: try connect(address, until: deadline))
        let c = connection.raw
        // libdbus waits for the handshake inside a call without any limit, so it is driven here in short steps.
        while dbus_connection_get_is_authenticated(c) == 0 {
            let left = deadline.timeIntervalSinceNow
            guard left > 0 else { throw DBusFailure.timedOut("no handshake from the bus at \(address) in time") }
            guard dbus_connection_read_write(c, Int32(max(1, min(50, left * 1000)))) != 0, connection.connected else {
                throw DBusFailure.gone("the bus at \(address) closed the connection during the handshake")
            }
        }
        let left = deadline.timeIntervalSinceNow
        guard left > 0 else { throw DBusFailure.timedOut("the read took longer than its limit") }
        guard let name = try connection.call("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "Hello",
                                             timeout: left).first?.string,
              dbus_bus_set_unique_name(c, name) != 0
        else { throw DBusFailure.rejected("can't register on \(address)") }
        return connection
    }

    /// Per address, the socket connections given up at their deadline that still hang on their threads (`connect`).
    private static let stuck = Locked<[String: Int]>([:])

    /// libdbus's own connection to an address and why it failed (`dbus_connection_open_private`).
    typealias Opener = @Sendable (String) -> (OpaquePointer?, String?)

    static let libdbusOpen: Opener = { address in
        var error = DBusError()
        dbus_error_init(&error)
        defer { dbus_error_free(&error) }
        let raw = dbus_connection_open_private(address, &error)
        return (raw, raw == nil ? DBusConnection.text(error, "can't connect") : nil)
    }

    /// libdbus's own connection to `address` (`dbus_connection_open_private`), by `deadline`. libdbus connects a Unix
    /// socket blocking, without a time limit: a bus whose listen queue is full holds the caller as long as it likes.
    /// So the connection is made on a thread of its own, and given up at the deadline; that thread ends with the
    /// connect (the connection it gets then is closed). While any given up still hangs on an address, no other is
    /// started there; connections under way side by side (browsers read at once) are fine.
    static func connect(_ address: String, until deadline: Date, opening: @escaping Opener = libdbusOpen) throws -> OpaquePointer {
        try connect(address, deadline: { deadline }, opening: opening)
    }

    /// `connect(_:until:opening:)` with the deadline asked once the connecting thread has started (tests hold it).
    static func connect(_ address: String, deadline: () -> Date, opening: @escaping Opener) throws -> OpaquePointer {
        guard stuck.withLock({ $0[address, default: 0] }) == 0 else {
            throw DBusFailure.timedOut("an earlier connection to the bus at \(address) still hangs")
        }
        final class Attempt: @unchecked Sendable {
            let lock = NSLock()
            let done = DispatchSemaphore(value: 0)
            var raw: OpaquePointer?
            var failure: String?
            var abandoned = false
        }
        let attempt = Attempt()
        Thread.detachNewThread {
            let (raw, failure) = opening(address)
            let late = attempt.lock.withLock {
                attempt.raw = raw
                attempt.failure = failure ?? (raw == nil ? "can't connect" : nil)
                return attempt.abandoned
            }
            if late {
                stuck.withLock { counts in
                    let left = counts[address, default: 1] - 1
                    counts[address] = left > 0 ? left : nil
                }
                if let raw {
                    dbus_connection_close(raw)
                    dbus_connection_unref(raw)
                }
            }
            attempt.done.signal()
        }
        let left = max(0, deadline().timeIntervalSinceNow)
        if attempt.done.wait(timeout: .now() + left) == .timedOut {
            let finished = attempt.lock.withLock {
                if attempt.raw == nil, attempt.failure == nil {
                    attempt.abandoned = true
                    stuck.withLock { $0[address, default: 0] += 1 }
                    return false
                }
                return true
            }
            if !finished { throw DBusFailure.timedOut("no connection to the bus at \(address) in time") }
        }
        let (raw, failure) = attempt.lock.withLock { (attempt.raw, attempt.failure) }
        guard let raw else { throw DBusFailure.gone(failure ?? "can't connect") }
        return raw
    }

    /// The session bus's address: `DBUS_SESSION_BUS_ADDRESS`, else the systemd user session's socket.
    public static func sessionAddress(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        if let address = environment["DBUS_SESSION_BUS_ADDRESS"], !address.isEmpty { return address }
        return "unix:path=\(environment["XDG_RUNTIME_DIR"] ?? "/run/user/\(getuid())")/bus"
    }

    /// Whether the connection is still up.
    public var connected: Bool { dbus_connection_get_is_connected(raw) != 0 }

    /// Calls `method` and returns the reply's arguments; waits at most `timeout` seconds.
    public func call(_ destination: String, _ path: String, _ interface: String, _ method: String,
                     _ arguments: [DBusArgument] = [], timeout: TimeInterval) throws -> [DBusValue] {
        guard connected else { throw DBusFailure.gone("connection closed") }
        guard let message = dbus_message_new_method_call(destination, path, interface, method) else {
            throw DBusFailure.rejected("can't build \(interface).\(method)")
        }
        defer { dbus_message_unref(message) }
        var iter = DBusMessageIter()
        dbus_message_iter_init_append(message, &iter)
        for argument in arguments { Self.append(argument, to: &iter) }
        var error = DBusError()
        dbus_error_init(&error)
        defer { dbus_error_free(&error) }
        let ms = Int32(max(1, min(Double(Int32.max), timeout * 1000)))
        guard let reply = dbus_connection_send_with_reply_and_block(raw, message, ms, &error) else {
            let name = error.name.map { String(cString: $0) } ?? ""
            let text = Self.text(error, "no reply")
            switch name {
            case "org.freedesktop.DBus.Error.NoReply", "org.freedesktop.DBus.Error.Timeout", "org.freedesktop.DBus.Error.TimedOut":
                throw DBusFailure.timedOut("\(interface).\(method) within \(ms) ms")
            case "org.freedesktop.DBus.Error.ServiceUnknown", "org.freedesktop.DBus.Error.NameHasNoOwner",
                 "org.freedesktop.DBus.Error.Disconnected", "org.freedesktop.DBus.Error.NoServer":
                throw DBusFailure.gone(text)
            default:
                throw connected ? DBusFailure.rejected(name.isEmpty ? text : "\(name): \(text)") : DBusFailure.gone(text)
            }
        }
        defer { dbus_message_unref(reply) }
        var out: [DBusValue] = []
        var r = DBusMessageIter()
        guard dbus_message_iter_init(reply, &r) != 0 else { return [] }
        repeat { out.append(Self.read(&r)) } while dbus_message_iter_next(&r) != 0
        return out
    }

    /// The next signal that arrives within `timeout` seconds (the match rules added decide which come), `nil`
    /// when none did; other messages are dropped. Throws when the connection closes.
    public func nextSignal(timeout: TimeInterval) throws -> DBusSignal? {
        let end = Date().addingTimeInterval(timeout)
        while true {
            while let message = dbus_connection_pop_message(raw) {
                defer { dbus_message_unref(message) }
                guard dbus_message_get_type(message) == 4 else { continue } // DBUS_MESSAGE_TYPE_SIGNAL
                let string = { (p: UnsafePointer<CChar>?) in p.map { String(cString: $0) } ?? "" }
                var args: [DBusValue] = []
                var r = DBusMessageIter()
                if dbus_message_iter_init(message, &r) != 0 {
                    repeat { args.append(Self.read(&r)) } while dbus_message_iter_next(&r) != 0
                }
                return DBusSignal(sender: string(dbus_message_get_sender(message)), path: string(dbus_message_get_path(message)),
                                  interface: string(dbus_message_get_interface(message)),
                                  member: string(dbus_message_get_member(message)), arguments: args)
            }
            guard connected else { throw DBusFailure.gone("connection closed") }
            let left = end.timeIntervalSinceNow
            guard left > 0 else { return nil }
            guard dbus_connection_read_write(raw, Int32(max(1, min(Double(Int32.max), left * 1000)))) != 0 else {
                throw DBusFailure.gone("connection closed")
            }
        }
    }

    static func text(_ error: DBusError, _ fallback: String) -> String {
        error.message.map { String(cString: $0) } ?? fallback
    }

    static func type(_ c: Character) -> Int32 { Int32(c.asciiValue!) }

    private static func append(_ argument: DBusArgument, to iter: inout DBusMessageIter) {
        switch argument {
        case let .string(s):
            s.withCString { p in
                var ptr: UnsafePointer<CChar>? = p
                _ = dbus_message_iter_append_basic(&iter, type("s"), &ptr)
            }
        case let .int32(n):
            var v = n
            _ = dbus_message_iter_append_basic(&iter, type("i"), &v)
        case let .bool(b):
            var v: dbus_bool_t = b ? 1 : 0
            _ = dbus_message_iter_append_basic(&iter, type("b"), &v)
        case let .variantString(s):
            var sub = DBusMessageIter()
            _ = dbus_message_iter_open_container(&iter, type("v"), "s", &sub)
            append(.string(s), to: &sub)
            _ = dbus_message_iter_close_container(&iter, &sub)
        case let .variantBool(b):
            var sub = DBusMessageIter()
            _ = dbus_message_iter_open_container(&iter, type("v"), "b", &sub)
            append(.bool(b), to: &sub)
            _ = dbus_message_iter_close_container(&iter, &sub)
        case let .uint32(n):
            var v = n
            _ = dbus_message_iter_append_basic(&iter, type("u"), &v)
        case let .strings(items):
            appendArray("s", items.map { .string($0) }, to: &iter)
        case let .emptyDictionary(signature):
            appendArray(signature, [], to: &iter)
        case let .matchRule(states, stateMatch, roles, roleMatch):
            var rule = DBusMessageIter()
            _ = dbus_message_iter_open_container(&iter, type("r"), nil, &rule)
            appendArray("i", states.map { .int32($0) }, to: &rule)
            append(.int32(stateMatch), to: &rule)
            // No attributes and no interfaces, matched with ALL (1): every object has all of none. INVALID (0)
            // would match nothing.
            appendArray("{ss}", [], to: &rule)
            append(.int32(1), to: &rule)
            appendArray("i", roles.map { .int32($0) }, to: &rule)
            append(.int32(roleMatch), to: &rule)
            appendArray("s", [], to: &rule)
            append(.int32(1), to: &rule)
            append(.bool(false), to: &rule)
            _ = dbus_message_iter_close_container(&iter, &rule)
        }
    }

    private static func appendArray(_ signature: String, _ items: [DBusArgument], to iter: inout DBusMessageIter) {
        var array = DBusMessageIter()
        _ = dbus_message_iter_open_container(&iter, type("a"), signature, &array)
        for item in items { append(item, to: &array) }
        _ = dbus_message_iter_close_container(&iter, &array)
    }

    static func read(_ iter: inout DBusMessageIter) -> DBusValue {
        let t = dbus_message_iter_get_arg_type(&iter)
        switch t {
        case type("s"), type("o"), type("g"):
            var p: UnsafePointer<CChar>?
            dbus_message_iter_get_basic(&iter, &p)
            let s = p.map { String(cString: $0) } ?? ""
            return t == type("o") ? .objectPath(s) : .string(s)
        case type("b"):
            var v: dbus_bool_t = 0
            dbus_message_iter_get_basic(&iter, &v)
            return .bool(v != 0)
        case type("i"):
            var v: Int32 = 0
            dbus_message_iter_get_basic(&iter, &v)
            return .int32(v)
        case type("u"):
            var v: UInt32 = 0
            dbus_message_iter_get_basic(&iter, &v)
            return .uint32(v)
        case type("x"):
            var v: Int64 = 0
            dbus_message_iter_get_basic(&iter, &v)
            return .int64(v)
        case type("t"):
            var v: UInt64 = 0
            dbus_message_iter_get_basic(&iter, &v)
            return .uint64(v)
        case type("d"):
            var v: Double = 0
            dbus_message_iter_get_basic(&iter, &v)
            return .double(v)
        case type("a"), type("r"), type("("), type("e"), type("{"), type("v"):
            var sub = DBusMessageIter()
            dbus_message_iter_recurse(&iter, &sub)
            var items: [DBusValue] = []
            if dbus_message_iter_get_arg_type(&sub) != 0 {
                repeat { items.append(read(&sub)) } while dbus_message_iter_next(&sub) != 0
            }
            if t == type("v") { return .variant(items.first ?? .other) }
            return t == type("a") ? .array(items) : .structure(items)
        default:
            return .other
        }
    }
}

/// A value behind a lock.
final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) { self.value = value }

    func withLock<T>(_ body: (inout Value) throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body(&value)
    }
}
