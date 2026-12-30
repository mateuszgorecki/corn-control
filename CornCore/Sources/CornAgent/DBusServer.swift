import CDBus
import Foundation
#if canImport(Glibc)
import Glibc
#endif

/// A value the agent sends on D-Bus, with its type: replies, properties and signals of the objects it serves.
public indirect enum DBusOut: Hashable, Sendable {
    case string(String)
    case objectPath(String)
    case bool(Bool)
    case int32(Int32)
    case uint32(UInt32)
    case byte(UInt8)
    case variant(DBusOut)
    /// An array of `element` (a type signature, so an empty array still has one).
    case array(element: String, [DBusOut])
    case structure([DBusOut])
    /// A dictionary entry, inside an array of `{kv}`.
    case entry(DBusOut, DBusOut)

    /// The value's type signature.
    public var signature: String {
        switch self {
        case .string: "s"
        case .objectPath: "o"
        case .bool: "b"
        case .int32: "i"
        case .uint32: "u"
        case .byte: "y"
        case .variant: "v"
        case let .array(element, _): "a" + element
        case let .structure(items): "(" + items.map(\.signature).joined() + ")"
        case let .entry(k, v): "{" + k.signature + v.signature + "}"
        }
    }

    /// An `a{sv}` of `properties`, sorted by name.
    public static func properties(_ properties: [String: DBusOut]) -> DBusOut {
        .array(element: "{sv}", properties.keys.sorted().map { .entry(.string($0), .variant(properties[$0]!)) })
    }
}

/// A method call that came in to an object the agent serves.
public struct DBusCall: Hashable, Sendable {
    /// The caller's unique name, as the bus stamped it.
    public var sender: String
    public var path: String
    public var interface: String
    public var member: String
    public var arguments: [DBusValue]
    /// The call's serial, which the reply names.
    public var serial: UInt32
    /// The caller asked for no reply.
    public var noReply: Bool

    public init(sender: String, path: String, interface: String, member: String, arguments: [DBusValue] = [], serial: UInt32 = 1,
                noReply: Bool = false) {
        self.sender = sender
        self.path = path
        self.interface = interface
        self.member = member
        self.arguments = arguments
        self.serial = serial
        self.noReply = noReply
    }
}

/// What came in on a connection that serves objects.
public enum DBusIncoming: Hashable, Sendable {
    case call(DBusCall)
    case signal(DBusSignal)
}

/// The answer to a method call.
public enum DBusAnswer: Hashable, Sendable {
    case values([DBusOut])
    case error(name: String, text: String)

    public static let accessDenied = "org.freedesktop.DBus.Error.AccessDenied"
    public static let unknownMethod = "org.freedesktop.DBus.Error.UnknownMethod"
    public static let unknownObject = "org.freedesktop.DBus.Error.UnknownObject"
    public static let unknownProperty = "org.freedesktop.DBus.Error.UnknownProperty"
    public static let invalidArgs = "org.freedesktop.DBus.Error.InvalidArgs"
}

/// A connection that serves objects: it takes calls, answers them and sends signals (`DBusConnection`; tests use a
/// fake).
public protocol DBusServing: DBusCaller {
    /// The connection's unique name on the bus.
    var uniqueName: String { get }
    func answer(_ call: DBusCall, _ answer: DBusAnswer)
    func emit(path: String, interface: String, member: String, _ values: [DBusOut])
}

extension DBusConnection: DBusServing {
    public var uniqueName: String { dbus_bus_get_unique_name(raw).map { String(cString: $0) } ?? "" }

    /// The connection's socket, to wait on with `poll`.
    public var fileDescriptor: Int32? {
        var fd: Int32 = -1
        return dbus_connection_get_unix_fd(raw, &fd) != 0 ? fd : nil
    }

    /// Asks the bus for `name`, not queued behind another owner; true when the connection owns it now.
    public func requestName(_ name: String, timeout: TimeInterval) throws -> Bool {
        let reply = try call("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "RequestName",
                             [.string(name), .uint32(4)], timeout: timeout) // DBUS_NAME_FLAG_DO_NOT_QUEUE
        // 1: primary owner, 4: already the owner.
        return [1, 4].contains(reply.first?.uint32 ?? 0)
    }

    /// Asks the bus to send the signals `rule` matches.
    public func addMatch(_ rule: String, timeout: TimeInterval) throws {
        _ = try call("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "AddMatch", [.string(rule)], timeout: timeout)
    }

    /// The unique name owning `name`, `nil` when none does.
    public func owner(of name: String, timeout: TimeInterval) throws -> String? {
        do {
            return try call("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "GetNameOwner", [.string(name)],
                            timeout: timeout).first?.string
        } catch DBusFailure.gone {
            // NameHasNoOwner
            guard connected else { throw DBusFailure.gone("connection closed") }
            return nil
        }
    }

    /// Every name on the bus.
    public func names(timeout: TimeInterval) throws -> [String] {
        try call("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "ListNames", timeout: timeout)
            .first?.items?.compactMap(\.string) ?? []
    }

    /// The calls and signals that came in, without waiting: what was read already, then what the socket holds.
    /// Throws when the connection closed.
    public func incoming() throws -> [DBusIncoming] {
        guard dbus_connection_read_write(raw, 0) != 0 || connected else { throw DBusFailure.gone("connection closed") }
        var out: [DBusIncoming] = []
        while let message = dbus_connection_pop_message(raw) {
            defer { dbus_message_unref(message) }
            let string = { (p: UnsafePointer<CChar>?) in p.map { String(cString: $0) } ?? "" }
            var args: [DBusValue] = []
            var r = DBusMessageIter()
            if dbus_message_iter_init(message, &r) != 0 {
                repeat { args.append(Self.read(&r)) } while dbus_message_iter_next(&r) != 0
            }
            let sender = string(dbus_message_get_sender(message)), path = string(dbus_message_get_path(message))
            let interface = string(dbus_message_get_interface(message)), member = string(dbus_message_get_member(message))
            switch dbus_message_get_type(message) {
            case 1: // DBUS_MESSAGE_TYPE_METHOD_CALL
                out.append(.call(DBusCall(sender: sender, path: path, interface: interface, member: member, arguments: args,
                                          serial: dbus_message_get_serial(message), noReply: dbus_message_get_no_reply(message) != 0)))
            case 4: // DBUS_MESSAGE_TYPE_SIGNAL
                out.append(.signal(DBusSignal(sender: sender, path: path, interface: interface, member: member, arguments: args)))
            default:
                continue
            }
        }
        if !connected { throw DBusFailure.gone("connection closed") }
        return out
    }

    /// Waits until the socket has something to read or `wake` (a pipe's read end) is written to, at most `timeout`
    /// seconds (forever when `nil`). Messages libdbus read already are taken by `incoming` first, so this is only
    /// called with none waiting.
    public func wait(wake: Int32, timeout: TimeInterval?) {
        guard let fd = fileDescriptor else { return }
        var fds = [pollfd(fd: fd, events: Int16(POLLIN), revents: 0), pollfd(fd: wake, events: Int16(POLLIN), revents: 0)]
        if dbus_connection_has_messages_to_send(raw) != 0 { fds[0].events |= Int16(POLLOUT) }
        _ = poll(&fds, 2, timeout.map { Int32(max(0, min(Double(Int32.max), $0 * 1000))) } ?? -1)
    }

    public func answer(_ call: DBusCall, _ answer: DBusAnswer) {
        guard !call.noReply else { return }
        let message: OpaquePointer?
        switch answer {
        case let .values(values):
            message = dbus_message_new(2) // DBUS_MESSAGE_TYPE_METHOD_RETURN
            if let message {
                var iter = DBusMessageIter()
                dbus_message_iter_init_append(message, &iter)
                for v in values { Self.appendOut(v, to: &iter) }
            }
        case let .error(name, text):
            message = dbus_message_new(3) // DBUS_MESSAGE_TYPE_ERROR
            if let message {
                _ = dbus_message_set_error_name(message, name)
                var iter = DBusMessageIter()
                dbus_message_iter_init_append(message, &iter)
                Self.appendOut(.string(text), to: &iter)
            }
        }
        guard let message else { return }
        defer { dbus_message_unref(message) }
        _ = dbus_message_set_reply_serial(message, call.serial)
        _ = dbus_message_set_destination(message, call.sender)
        dbus_message_set_no_reply(message, 1)
        _ = dbus_connection_send(raw, message, nil)
        dbus_connection_flush(raw)
    }

    public func emit(path: String, interface: String, member: String, _ values: [DBusOut]) {
        guard let message = dbus_message_new_signal(path, interface, member) else { return }
        defer { dbus_message_unref(message) }
        var iter = DBusMessageIter()
        dbus_message_iter_init_append(message, &iter)
        for v in values { Self.appendOut(v, to: &iter) }
        _ = dbus_connection_send(raw, message, nil)
        dbus_connection_flush(raw)
    }

    static func appendOut(_ value: DBusOut, to iter: inout DBusMessageIter) {
        func container(_ t: Character, _ signature: String?, _ items: [DBusOut]) {
            var sub = DBusMessageIter()
            if let signature {
                _ = signature.withCString { dbus_message_iter_open_container(&iter, type(t), $0, &sub) }
            } else {
                _ = dbus_message_iter_open_container(&iter, type(t), nil, &sub)
            }
            for item in items { appendOut(item, to: &sub) }
            _ = dbus_message_iter_close_container(&iter, &sub)
        }
        switch value {
        case let .string(s), let .objectPath(s):
            let t: Character = if case .objectPath = value { "o" } else { "s" }
            s.withCString { p in
                var ptr: UnsafePointer<CChar>? = p
                _ = dbus_message_iter_append_basic(&iter, type(t), &ptr)
            }
        case let .bool(b):
            var v: dbus_bool_t = b ? 1 : 0
            _ = dbus_message_iter_append_basic(&iter, type("b"), &v)
        case let .int32(n):
            var v = n
            _ = dbus_message_iter_append_basic(&iter, type("i"), &v)
        case let .uint32(n):
            var v = n
            _ = dbus_message_iter_append_basic(&iter, type("u"), &v)
        case let .byte(n):
            var v = n
            _ = dbus_message_iter_append_basic(&iter, type("y"), &v)
        case let .variant(inner): container("v", inner.signature, [inner])
        case let .array(element, items): container("a", element, items)
        case let .structure(items): container("r", nil, items)
        case let .entry(k, v): container("e", nil, [k, v])
        }
    }
}
