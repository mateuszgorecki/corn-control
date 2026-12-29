import CornCore
import Foundation
#if canImport(Glibc)
import Glibc
#endif

/// Whether the user is there, for the allowance meter: the compositor's input idle (`ext-idle-notify`), the logind
/// session's lock and activity, and suspend. Idle while any of them says so; when the compositor can't say, the
/// user counts as active (counts more, never less) and `summary` says why.
public struct Presence: Equatable, Sendable {
    /// The compositor's word on input; `nil` while it can't be had (`unknownWhy`).
    public var input: InputIdle?
    public var unknownWhy: String? = "not asked yet"
    /// The compositor's notification ignores idle inhibitors (version 2), so only input counts.
    public var ignoresInhibitors = false
    /// From logind: the session's screen is locked, the session isn't the active one on its seat, the system is
    /// about to sleep.
    public var login = LoginState()

    public init() {}

    /// Seconds idle as the meter takes them (`UsageMeter.tick`): the idle limit while the user is away, else 0.
    public var idle: TimeInterval { away ? Metering.idleLimit : 0 }

    public var away: Bool { input == .idle || login.locked || !login.active || login.asleep }

    /// The line for `cornctl status`.
    public var summary: String {
        var source: String
        if input != nil {
            source = ignoresInhibitors ? "from the compositor's input (ext-idle-notify v2, inhibitors don't count)"
                : "from the compositor (ext-idle-notify v1: an idle inhibitor keeps the user active)"
        } else {
            source = "unknown, the user counts as active (\(unknownWhy ?? "no answer"))"
        }
        source += login.known ? "" : "; screen lock unknown (\(login.unknownWhy ?? "no answer from logind"))"
        let now = login.asleep ? "asleep" : login.locked ? "idle (screen locked)" : !login.active ? "idle (session not active)"
            : input == .idle ? "idle (no input for \(Int(Metering.idleLimit)) s)" : "active"
        return "\(now), idle time \(source)"
    }
}

/// What logind says about the user's graphical session.
public struct LoginState: Equatable, Sendable {
    public var locked = false
    public var active = true
    public var asleep = false
    /// logind answered for a session.
    public var known = false
    public var unknownWhy: String?

    public init(locked: Bool = false, active: Bool = true, asleep: Bool = false, known: Bool = false, unknownWhy: String? = nil) {
        self.locked = locked
        self.active = active
        self.asleep = asleep
        self.known = known
        self.unknownWhy = unknownWhy
    }

    /// Takes a signal of logind: `PropertiesChanged` of the session (its `LockedHint` and `Active`), or the
    /// manager's `PrepareForSleep`. Returns the properties the signal invalidated without their value (to read).
    public mutating func apply(_ signal: DBusSignal, session: String) -> [String] {
        switch (signal.interface, signal.member) {
        case ("org.freedesktop.login1.Manager", "PrepareForSleep"):
            if let sleeping = signal.arguments.first?.bool { asleep = sleeping }
            return []
        case ("org.freedesktop.DBus.Properties", "PropertiesChanged"):
            guard signal.path == session, signal.arguments.count >= 2, signal.arguments[0].string == "org.freedesktop.login1.Session"
            else { return [] }
            for entry in signal.arguments[1].items ?? [] {
                guard let pair = entry.items, pair.count == 2, let key = pair[0].string, let value = pair[1].bool else { continue }
                if key == "LockedHint" { locked = value }
                if key == "Active" { active = value }
            }
            let invalidated = (signal.arguments.count > 2 ? signal.arguments[2].items ?? [] : []).compactMap(\.string)
            return invalidated.filter { $0 == "LockedHint" || $0 == "Active" }
        default:
            return []
        }
    }
}

/// Where the compositor's Wayland socket is: the one the Hyprland instance in use names in its `hyprland.lock`
/// (the same compositor whose windows the agent reads), else `WAYLAND_DISPLAY`.
public enum WaylandSocket {
    public static func path(runtime: String, hyprlandFolder: String?, environment: [String: String],
                            read: (String) -> String?) -> String? {
        // `hyprland.lock`: Hyprland's pid, then its Wayland socket's name.
        if let folder = hyprlandFolder, let lock = read(folder + "/hyprland.lock") {
            let lines = lock.split(whereSeparator: \.isNewline).map(String.init)
            if lines.count >= 2, !lines[1].isEmpty, !lines[1].contains("/") { return runtime + "/" + lines[1] }
        }
        guard let display = environment["WAYLAND_DISPLAY"], !display.isEmpty else { return nil }
        return display.hasPrefix("/") ? display : runtime + "/" + display
    }
}

/// What `IdleWatch` reports.
public enum IdleReading: Equatable, Sendable {
    case input(InputIdle, ignoresInhibitors: Bool)
    case unknown(String)
}

/// Watches the compositor's input idle on a thread of its own: one long-lived connection, a notification after
/// `timeout` seconds without input, then only blocking reads. Connects again when the connection ends (a restarted
/// compositor), after 1 s, doubling up to 30 s while it keeps failing.
public final class IdleWatch: @unchecked Sendable {
    private let locate: @Sendable () -> String?
    private let timeout: TimeInterval
    private let pause: @Sendable (TimeInterval) -> Void

    public init(timeout: TimeInterval = Metering.idleLimit, locate: @escaping @Sendable () -> String?,
                pause: @escaping @Sendable (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }) {
        self.locate = locate
        self.timeout = timeout
        self.pause = pause
    }

    /// Starts the thread; `handler` gets every change, on that thread. `rounds` limits the connections (tests).
    public func start(rounds: Int = .max, _ handler: @escaping @Sendable (IdleReading) -> Void) {
        let thread = Thread { [self] in run(rounds: rounds, handler) }
        thread.name = "idle-notify"
        thread.start()
    }

    func run(rounds: Int, _ handler: @Sendable (IdleReading) -> Void) {
        var wait: TimeInterval = 1
        for _ in 0 ..< rounds {
            do {
                guard let path = locate() else { throw WaylandFailure("no Wayland socket found") }
                let fd = try HyprlandSockets.connect(path, timeout: 2)
                let notification = IdleNotification(fd: fd)
                try notification.start(timeout: timeout)
                // Asked anew, the user counts as active until the compositor says otherwise.
                handler(.input(.active, ignoresInhibitors: notification.ignoresInhibitors))
                wait = 1
                while true { handler(.input(try notification.next(), ignoresInhibitors: notification.ignoresInhibitors)) }
            } catch {
                handler(.unknown("\(error)"))
            }
            pause(wait)
            wait = min(wait * 2, 30)
        }
    }
}

/// Watches logind for the user's graphical session on a thread of its own (the system bus): its `LockedHint` and
/// `Active`, and `PrepareForSleep`. Signals only; the session is looked up again every `recheck` seconds (a new
/// login) and after a failure.
public final class LoginWatch: @unchecked Sendable {
    public var recheck: TimeInterval = 60

    public init() {}

    public func start(_ handler: @escaping @Sendable (LoginState) -> Void) {
        let thread = Thread { [self] in
            while true {
                let why = run(handler)
                handler(LoginState(known: false, unknownWhy: why))
                Thread.sleep(forTimeInterval: 30)
            }
        }
        thread.name = "logind"
        thread.start()
    }

    /// The system bus's address: `DBUS_SYSTEM_BUS_ADDRESS`, else its usual socket.
    static func systemAddress(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        environment["DBUS_SYSTEM_BUS_ADDRESS"].flatMap { $0.isEmpty ? nil : $0 } ?? "unix:path=/run/dbus/system_bus_socket"
    }

    private static let login = "org.freedesktop.login1"

    /// One connection's life; returns why it ended.
    private func run(_ handler: @Sendable (LoginState) -> Void) -> String {
        do {
            let bus = try DBusConnection.open(address: Self.systemAddress(), until: Date().addingTimeInterval(5))
            guard let session = try Self.displaySession(bus) else { return "no graphical session of the user in logind" }
            for rule in ["type='signal',sender='\(Self.login)',interface='org.freedesktop.DBus.Properties',member='PropertiesChanged',path='\(session)'",
                         "type='signal',sender='\(Self.login)',interface='org.freedesktop.login1.Manager',member='PrepareForSleep'"] {
                _ = try bus.call("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "AddMatch", [.string(rule)], timeout: 5)
            }
            var state = LoginState(known: true)
            state.locked = try Self.property(bus, session, "LockedHint") ?? false
            state.active = try Self.property(bus, session, "Active") ?? true
            handler(state)
            var checked = Date()
            while true {
                if let signal = try bus.nextSignal(timeout: recheck) {
                    let before = state
                    for name in state.apply(signal, session: session) {
                        let value = try Self.property(bus, session, name)
                        if name == "LockedHint" { state.locked = value ?? false }
                        if name == "Active" { state.active = value ?? true }
                    }
                    if state != before { handler(state) }
                }
                if Date().timeIntervalSince(checked) >= recheck {
                    checked = Date()
                    guard try Self.displaySession(bus) == session else { return "the user's graphical session changed" }
                }
            }
        } catch {
            return "\(error)"
        }
    }

    /// The object path of the user's graphical session (logind's `Display` of the user), `nil` without one.
    static func displaySession(_ bus: DBusCaller) throws -> String? {
        guard let user = try bus.call(login, "/org/freedesktop/login1", "org.freedesktop.login1.Manager", "GetUser",
                                      [.uint32(getuid())], timeout: 5).first?.string else { return nil }
        let display = try bus.call(login, user, "org.freedesktop.DBus.Properties", "Get",
                                   [.string("org.freedesktop.login1.User"), .string("Display")], timeout: 5).first
        guard let path = display?.items?.last?.string, path != "/" else { return nil }
        return path
    }

    static func property(_ bus: DBusCaller, _ session: String, _ name: String) throws -> Bool? {
        try bus.call(login, session, "org.freedesktop.DBus.Properties", "Get", [.string("org.freedesktop.login1.Session"), .string(name)],
                     timeout: 5).first?.bool
    }
}
