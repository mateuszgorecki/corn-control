import Foundation
#if canImport(Glibc)
import Glibc
#endif

/// The tray icon on one session-bus connection: registers the item with each watcher that comes, answers the
/// bar's calls (and refuses everyone else's), and tells the bar what changed. Runs on the tray's thread
/// (`TrayIcon`); tests drive it with a fake bus.
public final class TrayEndpoint {
    private let bus: any DBusServing
    /// The item's well-known name, `org.kde.StatusNotifierItem-<pid>-1`, which the watcher is given.
    public let serviceName: String
    private var service: TrayService
    private var tracker = WatcherTracker()
    private var callers = TrayCallers()
    private let open: (String?) -> Void
    private let log: (String) -> Void
    /// The bar's last activation token, given to the window opened next.
    private var token: String?
    /// Each call waits at most this long.
    static let timeout: TimeInterval = 2

    public init(bus: any DBusServing, serviceName: String, state: TrayState, open: @escaping (String?) -> Void, log: @escaping (String) -> Void) {
        self.bus = bus
        self.serviceName = serviceName
        service = TrayService(state: state)
        self.open = open
        self.log = log
    }

    public var state: TrayState { service.state }
    public var watcher: String? { tracker.owner }

    /// Looks for a watcher and registers with it when there is one; without one the item waits for one quietly.
    public func start() {
        let owner = try? bus.call("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "GetNameOwner",
                                  [.string(WatcherTracker.name)], timeout: Self.timeout).first?.string
        if tracker.started(owner: owner) { register() } else { log("tray: no StatusNotifierWatcher yet; the icon appears when a bar starts one") }
    }

    /// Handles what came in: a new watcher is registered with; a call is answered when the bar made it.
    public func handle(_ incoming: [DBusIncoming], now: TimeInterval) {
        for message in incoming {
            switch message {
            case let .signal(s):
                _ = callers.signal(s)
                if tracker.signal(s) {
                    register()
                } else if s.sender == "org.freedesktop.DBus", s.member == "NameOwnerChanged", tracker.owner == nil,
                          s.arguments.first?.string == WatcherTracker.name {
                    log("tray: the StatusNotifierWatcher left")
                }
            case let .call(c):
                guard callers.allows(c.sender, at: now, lookup: lookupCallers) else {
                    bus.answer(c, .error(name: DBusAnswer.accessDenied, text: "only the status bar may call the tray icon"))
                    continue
                }
                let outcome = service.handle(c)
                bus.answer(c, outcome.answer)
                if let given = outcome.token { token = given.isEmpty ? nil : given }
                if outcome.opens {
                    open(token)
                    token = nil
                }
            }
        }
    }

    /// Takes a new state and signals what changed.
    public func update(_ state: TrayState) {
        for s in service.update(state) { bus.emit(path: s.path, interface: s.interface, member: s.member, s.values) }
    }

    private func register() {
        guard let owner = tracker.owner else { return }
        do {
            _ = try bus.call(owner, WatcherTracker.path, WatcherTracker.name, "RegisterStatusNotifierItem", [.string(serviceName)],
                             timeout: Self.timeout)
            log("tray: registered with the StatusNotifierWatcher (\(owner))")
        } catch {
            log("tray: the StatusNotifierWatcher (\(owner)) didn't take the icon: \(error)")
        }
    }

    /// The owners of the watcher's and the hosts' names on the bus now.
    private func lookupCallers() -> [String: String] {
        guard let names = try? bus.call("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "ListNames", [],
                                        timeout: Self.timeout).first?.items?.compactMap(\.string)
        else { return [:] }
        var owners: [String: String] = [:]
        for name in TrayCallers.names(names) {
            if let owner = try? bus.call("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "GetNameOwner",
                                         [.string(name)], timeout: Self.timeout).first?.string {
                owners[name] = owner
            }
        }
        return owners
    }
}

/// The tray icon of `corn-control-agent`, on a thread and a session-bus connection of its own. The thread sleeps in
/// `poll` until the bus or a new state wakes it: nothing polls. Without a session bus the icon is off (tried again
/// every 30 s); without a watcher it waits for one.
public final class TrayIcon: @unchecked Sendable {
    private let address: String
    private let open: @Sendable (String?) -> Void
    private let log: @Sendable (String) -> Void
    private let lock = NSLock()
    private var pending: TrayState?
    private var sent: TrayState?
    private var wake: [Int32] = [-1, -1]

    /// `open` runs (on the tray's thread) when the bar asks to open the window, with the bar's activation token if
    /// it gave one.
    public init(address: String = DBusConnection.sessionAddress(), open: @escaping @Sendable (String?) -> Void,
                log: @escaping @Sendable (String) -> Void) {
        self.address = address
        self.open = open
        self.log = log
    }

    /// Starts the thread with `state` shown.
    public func start(_ state: TrayState) {
        guard pipe(&wake) == 0 else {
            log("tray: no pipe, so no tray icon")
            return
        }
        for fd in wake { _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) }
        lock.withLock {
            pending = state
            sent = state
        }
        let thread = Thread { [self] in run() }
        thread.name = "tray"
        thread.start()
    }

    /// Shows `state`; the thread is woken only when it differs from the last one given.
    public func update(_ state: TrayState) {
        let changed = lock.withLock {
            guard state != sent else { return false }
            sent = state
            pending = state
            return true
        }
        if changed, wake[1] >= 0 {
            var byte: UInt8 = 1
            _ = write(wake[1], &byte, 1)
        }
    }

    private func take() -> TrayState? {
        lock.withLock {
            defer { pending = nil }
            return pending
        }
    }

    private func drain() {
        var buffer = [UInt8](repeating: 0, count: 64)
        while read(wake[0], &buffer, buffer.count) > 0 {}
    }

    private func run() {
        // Named for `top -H` and /proc/PID/task/*/comm (PR_SET_NAME names the calling thread).
        _ = "tray".withCString { threadPrctl(15, UInt(bitPattern: $0), 0, 0, 0) }
        let name = "org.kde.StatusNotifierItem-\(getpid())-1"
        while true {
            do {
                let bus = try DBusConnection.open(address: address, until: Date().addingTimeInterval(5))
                guard try bus.requestName(name, timeout: 2) else { throw DBusFailure.rejected("\(name) is taken") }
                try bus.addMatch(WatcherTracker.match, timeout: 2)
                try bus.addMatch(TrayCallers.match, timeout: 2)
                let state = take() ?? lock.withLock { sent } ?? TrayState(reachable: nil)
                let endpoint = TrayEndpoint(bus: bus, serviceName: name, state: state, open: open, log: log)
                endpoint.start()
                while true {
                    if let next = take() { endpoint.update(next) }
                    let incoming = try bus.incoming()
                    if !incoming.isEmpty {
                        endpoint.handle(incoming, now: PolicyClock.monotonic())
                        continue
                    }
                    bus.wait(wake: wake[0], timeout: nil)
                    drain()
                }
            } catch {
                log("tray: no tray icon for now (\(error)); trying again in 30 s")
            }
            // Asleep until the retry, or woken early by a new state (which then waits for the connection).
            var fds = [pollfd(fd: wake[0], events: Int16(POLLIN), revents: 0)]
            let until = Date().addingTimeInterval(30)
            while until.timeIntervalSinceNow > 0 {
                _ = poll(&fds, 1, Int32(until.timeIntervalSinceNow * 1000) + 1)
                drain()
            }
        }
    }
}

@_silgen_name("prctl")
private func threadPrctl(_ option: Int32, _ arg2: UInt, _ arg3: UInt, _ arg4: UInt, _ arg5: UInt) -> Int32

/// A clock that only moves forward, for the tray's rate limits.
enum PolicyClock {
    static func monotonic() -> TimeInterval {
        var t = timespec()
        clock_gettime(CLOCK_MONOTONIC, &t)
        return TimeInterval(t.tv_sec) + TimeInterval(t.tv_nsec) / 1e9
    }
}

/// How the agent starts the window for "Open corn-control": `corn-control` next to the agent's own executable, else
/// on `PATH`; with `--dev DIR` for a dev agent; with the compositor's Wayland socket when the agent's environment
/// (a systemd user unit's) lacks one, and the bar's activation token. Under systemd the window runs in a scope of its
/// own (`systemd-run --user --scope`), so restarting the agent's unit doesn't take the window with it. The window is
/// a single instance, so starting it again raises the open one.
public struct WindowCommand: Hashable, Sendable {
    public var executable: String
    public var arguments: [String]
    public var environment: [String: String]

    public static func make(agentExecutable: String, devDirectory: String?, environment: [String: String], wayland: String?,
                            token: String?, isExecutable: (String) -> Bool) -> WindowCommand? {
        let path = (environment["PATH"] ?? "/usr/local/bin:/usr/bin").split(separator: ":").map(String.init)
        let beside = (agentExecutable as NSString).deletingLastPathComponent + "/corn-control"
        guard let window = ([beside] + path.map { $0 + "/corn-control" }).first(where: isExecutable) else { return nil }
        var env = environment
        if env["WAYLAND_DISPLAY"].map({ $0.isEmpty }) ?? true, let wayland { env["WAYLAND_DISPLAY"] = wayland }
        env["XDG_ACTIVATION_TOKEN"] = token
        env["DESKTOP_STARTUP_ID"] = nil
        // The agent unit's own invocation, not the window's.
        env["INVOCATION_ID"] = nil
        let arguments = [window] + (devDirectory.map { ["--dev", $0] } ?? [])
        if environment["INVOCATION_ID"] != nil, let run = path.map({ $0 + "/systemd-run" }).first(where: isExecutable) {
            return WindowCommand(executable: run, arguments: ["--user", "--scope", "--collect", "--quiet", "--"] + arguments,
                                 environment: env)
        }
        return WindowCommand(executable: window, arguments: Array(arguments.dropFirst()), environment: env)
    }
}
