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
        var state = LoginState(known: true)
        let lock = DBusSignal(path: session, interface: "org.freedesktop.DBus.Properties", member: "PropertiesChanged", arguments: [
            .string("org.freedesktop.login1.Session"),
            .array([.structure([.string("LockedHint"), .variant(.bool(true))])]),
            .array([.string("Active")]),
        ])
        #expect(state.apply(lock, session: session) == ["Active"])
        #expect(state.locked)
        // Another session's change is not ours.
        var other = lock
        other.path = "/org/freedesktop/login1/session/_33"
        var unlocked = LoginState(known: true)
        #expect(unlocked.apply(other, session: session).isEmpty)
        #expect(!unlocked.locked)
        let sleep = DBusSignal(path: "/org/freedesktop/login1", interface: "org.freedesktop.login1.Manager", member: "PrepareForSleep",
                               arguments: [.bool(true)])
        _ = state.apply(sleep, session: session)
        #expect(state.asleep)
        var wake = sleep
        wake.arguments = [.bool(false)]
        _ = state.apply(wake, session: session)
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
