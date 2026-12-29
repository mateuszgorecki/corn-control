import Foundation

/// The accessibility bus of the session (AT-SPI), reached over D-Bus without `libatspi`: libatspi keeps one shared
/// connection and global caches that are not safe across threads, while every browser here gets a private
/// connection on a queue of its own, so a browser that hangs holds up only its own reads.
public enum AccessibilityBus {
    /// The bus address the session's `org.a11y.Bus` gives out.
    public static func address(timeout: TimeInterval = 2) throws -> String {
        let session = try DBusConnection.session()
        let reply = try session.call("org.a11y.Bus", "/org/a11y/bus", "org.a11y.Bus", "GetAddress", timeout: timeout)
        guard let address = reply.first?.string, !address.isEmpty else { throw DBusFailure.rejected("org.a11y.Bus gave no address") }
        return address
    }

    /// The applications registered on the bus (their bus names) with their process IDs.
    public static func applications(_ bus: DBusConnection, timeout: TimeInterval = 1) throws -> [(bus: String, pid: Int32)] {
        let reply = try bus.call("org.a11y.atspi.Registry", "/org/a11y/atspi/accessible/root", "org.a11y.atspi.Accessible",
                                 "GetChildren", timeout: timeout)
        var out: [(String, Int32)] = []
        for item in reply.first?.items ?? [] {
            guard let name = item.items?.first?.string, !name.isEmpty else { continue }
            guard let pid = try? bus.call("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus",
                                          "GetConnectionUnixProcessID", [.string(name)], timeout: timeout).first?.uint32
            else { continue }
            out.append((name, Int32(bitPattern: pid)))
        }
        return out
    }
}

/// `AccessibleTree` over one browser's private connection. Each call waits at most `callLimit`; a whole read
/// (`begin(limit:)`) stops with `DBusFailure.timedOut` once its time is up, so a slow browser can't keep the reader
/// busy beyond that either.
public final class AtspiTree: AccessibleTree, @unchecked Sendable {
    private let bus: DBusConnection
    public var callLimit: TimeInterval
    private var deadline = Date.distantFuture

    public init(bus: DBusConnection, callLimit: TimeInterval = 0.5) {
        self.bus = bus
        self.callLimit = callLimit
    }

    /// Starts a read that may take at most `limit` seconds in all.
    public func begin(limit: TimeInterval) { deadline = Date().addingTimeInterval(limit) }

    private func call(_ node: AccessibleRef, _ interface: String, _ method: String, _ arguments: [DBusArgument] = []) throws -> [DBusValue] {
        let left = deadline.timeIntervalSinceNow
        guard left > 0 else { throw DBusFailure.timedOut("the read took longer than its limit") }
        return try bus.call(node.bus, node.path, interface, method, arguments, timeout: min(callLimit, left))
    }

    public func role(_ node: AccessibleRef) throws -> UInt32 {
        guard let role = try call(node, "org.a11y.atspi.Accessible", "GetRole").first?.uint32 else {
            throw DBusFailure.rejected("GetRole gave no number")
        }
        return role
    }

    public func states(_ node: AccessibleRef) throws -> AccessibleStates {
        let words = try call(node, "org.a11y.atspi.Accessible", "GetState").first?.items?.compactMap(\.uint32) ?? []
        return AccessibleStates(words: words)
    }

    public func children(_ node: AccessibleRef) throws -> [AccessibleRef] {
        let list = try call(node, "org.a11y.atspi.Accessible", "GetChildren").first?.items ?? []
        return list.compactMap { item in
            guard let pair = item.items, pair.count == 2, let bus = pair[0].string, let path = pair[1].string,
                  path != "/org/a11y/atspi/null" else { return nil }
            return AccessibleRef(bus: bus.isEmpty ? node.bus : bus, path: path)
        }
    }

    public func name(_ node: AccessibleRef) throws -> String {
        try call(node, "org.freedesktop.DBus.Properties", "Get", [.string("org.a11y.atspi.Accessible"), .string("Name")]).first?.string ?? ""
    }

    public func parent(_ node: AccessibleRef) throws -> AccessibleRef? {
        let value = try call(node, "org.freedesktop.DBus.Properties", "Get", [.string("org.a11y.atspi.Accessible"), .string("Parent")]).first
        guard let pair = value?.items, pair.count == 2, let bus = pair[0].string, let path = pair[1].string,
              path != "/org/a11y/atspi/null" else { return nil }
        return AccessibleRef(bus: bus.isEmpty ? node.bus : bus, path: path)
    }

    public func documents(in frame: AccessibleRef, showing: Bool, limit: Int32) throws -> [AccessibleRef]? {
        let rule = DBusArgument.matchRule(states: AccessibleStates.bits(showing ? [AccessibleStates.showing] : []),
                                          stateMatch: CollectionMatch.all,
                                          roles: AccessibleStates.bits([AccessibleRole.documentWeb], words: 4),
                                          roleMatch: CollectionMatch.any)
        let list: [DBusValue]
        do {
            // Canonical order (1), every object below the frame searched.
            list = try call(frame, "org.a11y.atspi.Collection", "GetMatches", [rule, .uint32(1), .int32(limit), .bool(true)]).first?.items ?? []
        } catch let DBusFailure.rejected(why) where why.contains("UnknownMethod") || why.contains("UnknownInterface") || why.contains("NotSupported") {
            return nil
        }
        return list.compactMap { item in
            guard let pair = item.items, pair.count == 2, let bus = pair[0].string, let path = pair[1].string,
                  path != "/org/a11y/atspi/null" else { return nil }
            return AccessibleRef(bus: bus.isEmpty ? frame.bus : bus, path: path)
        }
    }

    public func documentAttributes(_ node: AccessibleRef) throws -> [String: String] {
        try call(node, "org.a11y.atspi.Document", "GetAttributes").first?.stringDictionary ?? [:]
    }
}
