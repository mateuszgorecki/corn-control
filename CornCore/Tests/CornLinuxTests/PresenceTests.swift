@testable import CornAgent
import CornCore
import Foundation
import Testing
#if canImport(Glibc)
import Glibc
#endif

/// A compositor on the other end of a socket: answers the registry with `globals`, records every request, and
/// after the client's second sync sends `then` (event opcodes of the notification) and closes.
final class FakeWaylandCompositor: @unchecked Sendable {
    let fd: Int32
    let globals: [(name: UInt32, interface: String, version: UInt32)]
    let then: [UInt16]
    private let lock = NSLock()
    private var recorded: [WaylandWire.Message] = []
    var requests: [WaylandWire.Message] { lock.withLock { recorded } }

    init(fd: Int32, globals: [(UInt32, String, UInt32)], then: [UInt16]) {
        self.fd = fd
        self.globals = globals.map { (name: $0.0, interface: $0.1, version: $0.2) }
        self.then = then
    }

    func send(_ object: UInt32, _ opcode: UInt16, _ args: [WaylandWire.Argument]) {
        let bytes = WaylandWire.request(object: object, opcode: opcode, args)
        _ = bytes.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    }

    /// Serves on a thread until the client's second sync, then sends `then` and closes.
    func serve() {
        Thread.detachNewThread { [self] in
            var buffer: [UInt8] = []
            var syncs = 0
            var chunk = [UInt8](repeating: 0, count: 4096)
            loop: while true {
                let n = read(fd, &chunk, chunk.count)
                guard n > 0 else { break }
                buffer += chunk[0 ..< n]
                for m in WaylandWire.messages(&buffer) ?? [] {
                    lock.withLock { recorded.append(m) }
                    if m.object == 1, m.opcode == 1 {
                        for g in globals { send(m.uint(at: 0)!, 0, [.uint(g.name), .string(g.interface), .uint(g.version)]) }
                    }
                    if m.object == 1, m.opcode == 0 {
                        syncs += 1
                        // A seat's capabilities before the done, as a real compositor sends them.
                        if syncs == 2 { send(IdleNotification.seat, 0, [.uint(3)]) }
                        send(m.uint(at: 0)!, 0, [.uint(1)])
                        if syncs == 2 || globals.allSatisfy({ $0.interface != "ext_idle_notifier_v1" }) {
                            for opcode in then { send(IdleNotification.notification, opcode, []) }
                            break loop
                        }
                    }
                }
            }
            close(fd)
        }
    }
}

func socketPair() -> (Int32, Int32) {
    var fds: [Int32] = [0, 0]
    #expect(socketpair(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0, &fds) == 0)
    return (fds[0], fds[1])
}

@Suite struct PresenceTests {
    @Test func theWireFormatPadsStringsToWordsAndTakesOnlyWholeMessages() throws {
        let bytes = WaylandWire.request(object: 2, opcode: 0, [.uint(7), .string("wl_seat"), .uint(1), .uint(4)])
        // Header 8, name 4, string 4 + 8 ("wl_seat" and NUL), version 4, id 4.
        #expect(bytes.count == 32)
        #expect(Array(bytes[4 ..< 8]) == [0, 0, 32, 0])
        var buffer = bytes + Array(bytes[0 ..< 10])
        let messages = try #require(WaylandWire.messages(&buffer))
        #expect(messages.count == 1)
        #expect(buffer.count == 10)
        #expect(messages[0].uint(at: 0) == 7)
        let (interface, next) = try #require(messages[0].string(at: 4))
        #expect(interface == "wl_seat" && next == 16)
        #expect(messages[0].uint(at: next + 4) == 4)
        // A size below the header is broken.
        var broken: [UInt8] = [1, 0, 0, 0, 0, 0, 4, 0]
        #expect(WaylandWire.messages(&broken) == nil)
    }

    @Test func theNotificationIgnoresInhibitorsWhenTheCompositorOffersVersion2() throws {
        let (client, server) = socketPair()
        let fake = FakeWaylandCompositor(fd: server, globals: [(1, "wl_compositor", 6), (9, "wl_seat", 9), (12, "ext_idle_notifier_v1", 2)],
                                  then: [0, 1])
        fake.serve()
        let notification = IdleNotification(fd: client)
        try notification.start(timeout: Metering.idleLimit)
        #expect(notification.ignoresInhibitors)
        #expect(try notification.next() == .idle)
        #expect(try notification.next() == .active)
        #expect(throws: WaylandFailure("the compositor closed the connection")) { try notification.next() }
        let asked = try #require(fake.requests.first { $0.object == IdleNotification.notifier })
        // get_input_idle_notification(new id, 180 000 ms, the seat).
        #expect(asked.opcode == 2)
        #expect([asked.uint(at: 0), asked.uint(at: 4), asked.uint(at: 8)] == [IdleNotification.notification, 180_000, IdleNotification.seat])
        let binds = fake.requests.filter { $0.object == IdleNotification.registry }
        #expect(binds.map { $0.uint(at: 0) } == [9, 12])
    }

    @Test func aVersion1NotifierGivesTheNotificationThatHonoursInhibitors() throws {
        let (client, server) = socketPair()
        let fake = FakeWaylandCompositor(fd: server, globals: [(9, "wl_seat", 9), (12, "ext_idle_notifier_v1", 1)], then: [0])
        fake.serve()
        let notification = IdleNotification(fd: client)
        try notification.start(timeout: 180)
        #expect(!notification.ignoresInhibitors)
        #expect(try notification.next() == .idle)
        #expect(fake.requests.first { $0.object == IdleNotification.notifier }?.opcode == 1)
    }

    @Test func aCompositorWithoutTheProtocolSaysSo() throws {
        let (client, server) = socketPair()
        FakeWaylandCompositor(fd: server, globals: [(9, "wl_seat", 9)], then: []).serve()
        #expect(throws: WaylandFailure("the compositor has no ext-idle-notify")) { try IdleNotification(fd: client).start(timeout: 180) }
    }

    @Test func aCompositorThatDoesntAnswerGivesUpAtTheLimit() throws {
        let (client, server) = socketPair()
        defer { close(server) }
        let started = Date()
        #expect(throws: WaylandFailure("no answer from the compositor in time")) {
            try IdleNotification(fd: client).start(timeout: 180, limit: 0.2)
        }
        #expect(Date().timeIntervalSince(started) < 1)
    }

    @Test func theWatchReportsActiveAtTheStartThenTheCompositorsWordAndUnknownWhenItGoes() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("corn-wl-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("wayland-1").path
        let listener = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
        defer { close(listener) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in for (i, b) in path.utf8.enumerated() { raw[i] = b } }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        #expect(bound == 0 && listen(listener, 1) == 0)
        Thread.detachNewThread {
            let fd = accept(listener, nil, nil)
            guard fd >= 0 else { return }
            FakeWaylandCompositor(fd: fd, globals: [(9, "wl_seat", 9), (12, "ext_idle_notifier_v1", 2)], then: [0, 1]).serve()
        }
        let readings = Locked<[IdleReading]>([])
        let pauses = Locked<[TimeInterval]>([])
        let watch = IdleWatch(locate: { path }, pause: { t in pauses.withLock { $0.append(t) } })
        watch.run(rounds: 2) { r in readings.withLock { $0.append(r) } }
        let got = readings.withLock { $0 }
        #expect(Array(got.prefix(4)) == [.input(.active, ignoresInhibitors: true), .input(.idle, ignoresInhibitors: true),
                                         .input(.active, ignoresInhibitors: true), .unknown("the compositor closed the connection")])
        // The second round finds no compositor answering (nobody accepts any more): unknown, and it waits longer.
        #expect(got.count == 5)
        if case .unknown = got.last {} else { Issue.record("the second round should be unknown") }
        #expect(pauses.withLock { $0 } == [1, 2])
    }

    @Test func theSocketIsTheOneTheHyprlandInstanceNamesElseWaylandDisplay() {
        let files = ["/run/user/5/hypr/abc/hyprland.lock": "1234\nwayland-1\n"]
        #expect(WaylandSocket.path(runtime: "/run/user/5", hyprlandFolder: "/run/user/5/hypr/abc", environment: ["WAYLAND_DISPLAY": "wayland-9"],
                                   read: { files[$0] }) == "/run/user/5/wayland-1")
        #expect(WaylandSocket.path(runtime: "/run/user/5", hyprlandFolder: nil, environment: ["WAYLAND_DISPLAY": "wayland-9"],
                                   read: { files[$0] }) == "/run/user/5/wayland-9")
        #expect(WaylandSocket.path(runtime: "/run/user/5", hyprlandFolder: nil, environment: ["WAYLAND_DISPLAY": "/tmp/w"], read: { _ in nil }) == "/tmp/w")
        // A name with a slash in the lock file is not taken.
        #expect(WaylandSocket.path(runtime: "/run/user/5", hyprlandFolder: "/h", environment: [:], read: { _ in "1\n../x/w\n" }) == nil)
    }

    @Test func theUserIsAwayWhenIdleLockedInactiveOrAsleepAndActiveWhenIdleIsUnknown() {
        var p = Presence()
        // Not known: counts as active, and says so.
        #expect(p.idle == 0)
        #expect(p.summary.hasPrefix("active, idle time unknown, the user counts as active"))
        p.input = .active
        p.ignoresInhibitors = true
        p.unknownWhy = nil
        p.login = LoginState(known: true)
        #expect(p.idle == 0)
        #expect(p.summary == "active, idle time from the compositor's input (ext-idle-notify v2, inhibitors don't count)")
        p.input = .idle
        #expect(p.idle == Metering.idleLimit)
        #expect(p.summary.hasPrefix("idle (no input for 180 s)"))
        p.input = .active
        p.login.locked = true
        #expect(p.idle == Metering.idleLimit)
        p.login.locked = false
        p.login.active = false
        #expect(p.idle == Metering.idleLimit)
        p.login.active = true
        p.login.asleep = true
        #expect(p.idle == Metering.idleLimit)
        // A locked screen counts as idle also when the compositor can't say.
        p = Presence()
        p.login = LoginState(locked: true, known: true)
        #expect(p.idle == Metering.idleLimit)
    }

    @Test func idleStopsTheMeterAndInputStartsItAgain() {
        // What the agent hands the meter: the user away stops the allowance, back counts again.
        let block = Block(name: "Allowance", web: ["site.test"], continuousBreak: .allowance(minutes: 30, reset: .day))
        let policy = EffectivePolicy(configuration: Configuration(blocks: [block]), at: Date(timeIntervalSince1970: 1_800_000_000),
                                     clock: WeekClock(calendar: Calendar(identifier: .gregorian)))
        var meter = UsageMeter()
        var p = Presence()
        p.input = .active
        #expect(meter.tick(elapsed: 1, idle: p.idle, app: nil, url: "https://site.test/", policy: policy) == [block.id])
        p.input = .idle
        #expect(meter.tick(elapsed: 1, idle: p.idle, app: nil, url: "https://site.test/", policy: policy).isEmpty)
        p.input = .active
        #expect(meter.tick(elapsed: 1, idle: p.idle, app: nil, url: "https://site.test/", policy: policy) == [block.id])
    }

    @Test func logindSignalsLockTheSessionAndPutItToSleep() {
        let session = "/org/freedesktop/login1/session/_32"
        let logind = ":1.5"
        var state = LoginState(known: true)
        let lock = DBusSignal(sender: logind, path: session, interface: "org.freedesktop.DBus.Properties", member: "PropertiesChanged", arguments: [
            .string("org.freedesktop.login1.Session"),
            .array([.structure([.string("LockedHint"), .variant(.bool(true))])]),
            .array([.string("Active")]),
        ])
        #expect(state.apply(lock, session: session, owner: logind) == ["Active"])
        #expect(state.locked)
        // Another session's change is not ours.
        var other = lock
        other.path = "/org/freedesktop/login1/session/_33"
        var unlocked = LoginState(known: true)
        #expect(unlocked.apply(other, session: session, owner: logind).isEmpty)
        #expect(!unlocked.locked)
        let sleep = LoginWatchTests.sleep(true, from: logind)
        _ = state.apply(sleep, session: session, owner: logind)
        #expect(state.asleep)
        _ = state.apply(LoginWatchTests.sleep(false, from: logind), session: session, owner: logind)
        #expect(!state.asleep)
    }

    @Test func logindsSignalsCountOnlyFromTheConnectionThatOwnsItsName() {
        let session = "/org/freedesktop/login1/session/_32"
        var state = LoginState(known: true)
        // The same signals from another program on the bus, sent straight to the agent: nothing changes.
        let lock = DBusSignal(sender: ":1.66", path: session, interface: "org.freedesktop.DBus.Properties", member: "PropertiesChanged", arguments: [
            .string("org.freedesktop.login1.Session"), .array([.structure([.string("LockedHint"), .variant(.bool(true))])]), .array([.string("Active")]),
        ])
        #expect(state.apply(lock, session: session, owner: ":1.5").isEmpty)
        #expect(state.apply(LoginWatchTests.sleep(true, from: ":1.66"), session: session, owner: ":1.5").isEmpty)
        #expect(state == LoginState(known: true))
        // Nor while no logind runs.
        #expect(state.apply(LoginWatchTests.sleep(true, from: ":1.66"), session: session, owner: nil).isEmpty)
        #expect(state.apply(LoginWatchTests.sleep(true, from: ""), session: session, owner: "").isEmpty)
        #expect(!state.asleep)
    }

    @Test func theStatusShowsWhetherTheUserIsThere() throws {
        var status = StatusReport(at: Date(timeIntervalSince1970: 0), blocks: [], agentReported: true)
        status.agentBrowsers = []
        status.agentPresence = "idle (screen locked), idle time from the compositor's input"
        #expect(status.agentLines == ["agent: running, 0 browsers", "  user: idle (screen locked), idle time from the compositor's input"])
        var report = UsageReport(seconds: [:], at: Date(timeIntervalSince1970: 1))
        report.presence = "active"
        #expect(try JSONDecoder().decode(UsageReport.self, from: JSONEncoder().encode(report)).presence == "active")
    }
}

/// logind and the bus on a system bus: answers the calls `LoginWatch` makes from its fields, and hands out
/// `script` as signals (`nil`: none came in time); ends the connection when the script runs out.
final class FakeLoginBus: DBusSignalSource, @unchecked Sendable {
    var owner: String? = ":1.5"
    var locked = false
    var active = true
    var preparing = false
    var script: [DBusSignal?] = []
    private(set) var rules: [String] = []
    /// The timeout of every wait for a signal, and what each wait takes on `clock` before its signal comes.
    private(set) var waits: [TimeInterval] = []
    var took: TimeInterval = 0
    /// When logind's whole state was read, on `clock`.
    private(set) var reads: [Date] = []
    let clock = Locked<Date>(Date(timeIntervalSince1970: 1_000_000))

    func call(_ destination: String, _ path: String, _ interface: String, _ method: String, _ arguments: [DBusArgument],
              timeout: TimeInterval) throws -> [DBusValue] {
        func argument(_ i: Int) -> String? {
            guard arguments.count > i, case let .string(s) = arguments[i] else { return nil }
            return s
        }
        switch (method, argument(0), argument(1)) {
        case ("AddMatch", let rule?, _):
            rules.append(rule)
            return []
        case ("GetNameOwner", "org.freedesktop.login1", _):
            guard let owner else { throw DBusFailure.gone("org.freedesktop.DBus.Error.NameHasNoOwner") }
            return [.string(owner)]
        case ("GetUser", _, _): return [.objectPath("/org/freedesktop/login1/user/_1000")]
        case ("Get", "org.freedesktop.login1.User", "Display"):
            return [.variant(.structure([.string("2"), .objectPath(LoginWatchTests.session)]))]
        case ("Get", "org.freedesktop.login1.Session", "LockedHint"): return [.variant(.bool(locked))]
        case ("Get", "org.freedesktop.login1.Session", "Active"): return [.variant(.bool(active))]
        case ("Get", "org.freedesktop.login1.Manager", "PreparingForSleep"):
            reads.append(clock.withLock { $0 })
            return [.variant(.bool(preparing))]
        default: throw DBusFailure.rejected("no \(method)")
        }
    }

    func nextSignal(timeout: TimeInterval) throws -> DBusSignal? {
        guard !script.isEmpty else { throw DBusFailure.gone("the end of the script") }
        waits.append(timeout)
        let signal = script.removeFirst()
        clock.withLock { $0 += signal == nil ? timeout : took }
        return signal
    }
}

@Suite struct LoginWatchTests {
    static let session = "/org/freedesktop/login1/session/_32"

    static func sleep(_ sleeping: Bool, from sender: String) -> DBusSignal {
        DBusSignal(sender: sender, path: "/org/freedesktop/login1", interface: "org.freedesktop.login1.Manager", member: "PrepareForSleep",
                   arguments: [.bool(sleeping)])
    }

    static func ownerChanged(to new: String, from sender: String = "org.freedesktop.DBus") -> DBusSignal {
        DBusSignal(sender: sender, path: "/org/freedesktop/DBus", interface: "org.freedesktop.DBus", member: "NameOwnerChanged",
                   arguments: [.string("org.freedesktop.login1"), .string(":1.5"), .string(new)])
    }

    /// Runs the watch over `bus` until its script ends; the states it handed out.
    func states(_ bus: FakeLoginBus, recheck: TimeInterval = 3600) -> [LoginState] {
        let got = Locked<[LoginState]>([])
        let watch = LoginWatch()
        watch.recheck = recheck
        watch.now = { bus.clock.withLock { $0 } }
        #expect(watch.watch(bus) { state in got.withLock { $0.append(state) } } == "gone: the end of the script")
        return got.withLock { $0 }
    }

    @Test func signalsFromAnyoneButLogindsOwnerChangeNothingAndARestartedLogindIsFollowed() {
        let bus = FakeLoginBus()
        bus.script = [
            // Another program sends logind's sleep straight to the agent, and claims to be logind's new owner.
            Self.sleep(true, from: ":1.66"),
            Self.ownerChanged(to: ":1.66", from: ":1.66"),
            nil,
            // logind itself is still heard, and the other program still isn't.
            Self.sleep(true, from: ":1.5"),
            Self.sleep(false, from: ":1.66"),
            Self.sleep(false, from: ":1.5"),
            // logind restarts under a new name: the old one no longer counts, the new one does.
            Self.ownerChanged(to: ":1.7"),
            Self.sleep(true, from: ":1.5"),
            Self.sleep(true, from: ":1.7"),
        ]
        let got = states(bus)
        #expect(got.map(\.asleep) == [false, true, false, true])
        #expect(got.allSatisfy { $0.known })
        #expect(bus.rules.contains { $0.contains("member='NameOwnerChanged',arg0='org.freedesktop.login1'") })
    }

    @Test func aMissedWakeHoldsOnlyUntilTheNextLookAtLogind() {
        // The system went to sleep, and the signal that it woke never came: the next look reads logind's state.
        let bus = FakeLoginBus()
        bus.script = [Self.sleep(true, from: ":1.5"), nil]
        let got = states(bus, recheck: 0)
        #expect(got.map(\.asleep) == [false, true, false])
        // And a logind that left can't keep the user asleep.
        let gone = FakeLoginBus()
        gone.script = [Self.sleep(true, from: ":1.5"), Self.ownerChanged(to: "")]
        #expect(states(gone).map(\.asleep) == [false, true, false])
    }

    @Test func signalsDontPushTheNextLookAtLogindBack() {
        // A signal every 20 s: the waits shrink to the deadline, logind is read again at 60 s, then the count restarts.
        let bus = FakeLoginBus()
        bus.took = 20
        let noise = DBusSignal(sender: ":1.66", path: Self.session, interface: "org.freedesktop.DBus.Properties", member: "PropertiesChanged",
                               arguments: [])
        bus.script = [noise, noise, noise, noise]
        let start = bus.clock.withLock { $0 }
        _ = states(bus, recheck: 60)
        #expect(bus.waits == [60, 40, 20, 60])
        #expect(bus.reads.map { $0.timeIntervalSince(start) } == [0, 60])
    }
}
