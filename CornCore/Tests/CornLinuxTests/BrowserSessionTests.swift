@testable import CornAgent
import CornCore
import Foundation
#if canImport(Glibc)
import Glibc
#endif
import Testing

/// The accessibility bus as one browser (`:1.7`, pid `pid`) and the registry answer it, from a `FakeTree`; every
/// call is logged with its time limit and may take `delay` seconds (giving up at its limit, as libdbus does).
final class FakeBus: DBusLink, @unchecked Sendable {
    let tree: FakeTree
    let pid: UInt32
    /// Other applications the registry lists before the browser.
    var others = 0
    var delay: TimeInterval = 0
    var connected = true
    private(set) var calls: [(method: String, timeout: TimeInterval)] = []
    static let root = "/org/a11y/atspi/accessible/root"

    init(_ tree: FakeTree, pid: UInt32) {
        self.tree = tree
        self.pid = pid
    }

    func call(_ destination: String, _ path: String, _ interface: String, _ method: String, _ arguments: [DBusArgument],
              timeout: TimeInterval) throws -> [DBusValue] {
        calls.append((method, timeout))
        if delay > 0 {
            Thread.sleep(forTimeInterval: min(delay, timeout))
            if delay > timeout { throw DBusFailure.timedOut("\(interface).\(method)") }
        }
        func ref(_ r: AccessibleRef) -> DBusValue { .structure([.string(r.bus), .objectPath(r.path)]) }
        let node = path == Self.root ? FakeTree.ref("app") : AccessibleRef(bus: destination, path: path)
        switch (destination, method) {
        case ("org.a11y.atspi.Registry", "GetChildren"):
            let apps = (0 ..< others).map { AccessibleRef(bus: ":2.\($0)", path: Self.root) } + [AccessibleRef(bus: ":1.7", path: Self.root)]
            return [.array(apps.map(ref))]
        case ("org.freedesktop.DBus", "GetConnectionUnixProcessID"):
            guard case let .string(name) = arguments.first else { return [] }
            return [.uint32(name == ":1.7" ? pid : 1)]
        case (_, "GetChildren"): return [.array(try tree.children(node).map(ref))]
        case (_, "GetRole"): return [.uint32(try tree.role(node))]
        case (_, "GetState"): return [.array(try tree.states(node).words.map { .uint32($0) })]
        case (_, "GetAttributes"):
            return [.array(try tree.documentAttributes(node).map { .structure([.string($0.key), .string($0.value)]) })]
        case (_, "Get"):
            guard arguments.count == 2, case let .string(property) = arguments[1] else { return [] }
            if property == "Name" { return [.variant(.string(try tree.name(node)))] }
            let up = try tree.parent(node) ?? AccessibleRef(bus: destination, path: "/org/a11y/atspi/null")
            return [.variant(ref(up))]
        case (_, "GetMatches"):
            guard case let .matchRule(states, _, _, _) = arguments.first, case let .int32(limit) = arguments[2] else { return [] }
            guard let docs = try tree.documents(in: node, showing: states.contains { $0 != 0 }, limit: limit) else {
                throw DBusFailure.rejected("org.freedesktop.DBus.Error.UnknownMethod: GetMatches")
            }
            return [.array(docs.map(ref))]
        default:
            throw DBusFailure.rejected("org.freedesktop.DBus.Error.UnknownMethod: \(method)")
        }
    }
}

@Suite struct BrowserSessionTests {
    let policy: EffectivePolicy = {
        let config = Configuration(blocks: [Block(name: "News", web: ["site.example/news"])])
        return EffectivePolicy(configuration: config, at: Date(), usage: [:], allowancesSuspended: true, clock: WeekClock())
    }()

    func session(_ bus: FakeBus) -> BrowserSession {
        BrowserSession(process: BrowserProcess(pid: 77, started: 1, executable: "/opt/fox/fox", engine: .gecko, missingSettings: nil),
                       open: { _ in bus })
    }

    /// A window too large for the search (no `Collection`): a showing page first, then more objects than the
    /// budget, then a second showing page the search never reaches.
    func hugeWindow(first: String) -> [String: FakeTree.Node] {
        let fill = (0 ..< TabReader.budget + 10).map { "p\($0)" }
        var nodes: [String: FakeTree.Node] = [
            "app": .init(role: 75, children: ["frame"]),
            "frame": .init(role: AccessibleRole.frame, states: [showing], name: "Huge", children: ["first"] + fill + ["late"]),
            "first": .init(role: docWeb, states: [showing], attributes: ["DocURL": first]),
            "late": .init(role: docWeb, states: [showing], attributes: ["DocURL": "https://site.example/news/late"]),
        ]
        for id in fill { nodes[id] = .init(role: panel) }
        return nodes
    }

    @Test func aWindowSearchedOnlyInPartIsUnreadableEvenWithAnAllowedPage() throws {
        let bus = FakeBus(FakeTree(hugeWindow(first: "https://site.example/ok"), collection: false), pid: 77)
        let result = session(bus).scanNow(policy: policy, compositor: nil, now: { Date() })
        #expect(result.windows.count == 1 && !result.windows[0].complete && !result.windows[0].readable)
        #expect(result.outcome == .unreadable && result.detail == "a window too large to search")
        #expect(result.notes.isEmpty && result.closeBrowser == nil)
    }

    @Test func aBlockedPageFoundInAWindowSearchedOnlyInPartIsActedOn() throws {
        let bus = FakeBus(FakeTree(hugeWindow(first: "https://site.example/news/front"), collection: false), pid: 77)
        let result = session(bus).scanNow(policy: policy, compositor: nil, now: { Date() })
        #expect(result.outcome == .unreadable)
        // Without a compositor the only way left is closing the browser.
        #expect(result.notes.map(\.url) == ["site.example/news/front"])
        #expect(result.closeBrowser == "no compositor to send Ctrl+W to its window")
    }

    @Test func aWholeWindowWithAnAllowedPageIsRead() throws {
        let bus = FakeBus(FakeTree(geckoWindow()), pid: 77)
        let result = session(bus).scanNow(policy: policy, compositor: nil, now: { Date() })
        #expect(result.outcome == .answered && result.detail == nil && result.notes.isEmpty)
    }

    @Test func connectingAndFindingTheBrowserCountTowardsTheReadsLimit() throws {
        // Opening the connection takes most of the limit, then each lookup of another application's pid is slow.
        let bus = FakeBus(FakeTree(geckoWindow()), pid: 77)
        bus.others = 20
        bus.delay = 0.05
        var given: Date?
        let browser = BrowserSession(process: BrowserProcess(pid: 77, started: 1, executable: "/opt/fox/fox", engine: .gecko, missingSettings: nil),
                                     open: { deadline in
                                         given = deadline
                                         Thread.sleep(forTimeInterval: 0.2)
                                         return bus
                                     })
        browser.limit = 0.4
        let started = Date()
        let result = browser.scanNow(policy: policy, compositor: nil, now: { Date() })
        let took = Date().timeIntervalSince(started)
        #expect(result.outcome == .timedOut)
        #expect(took < 0.6)
        let deadline = try #require(given)
        #expect(deadline.timeIntervalSince(started) <= 0.4 + 0.01)
        // No call waits longer than what was left of the read.
        #expect(bus.calls.allSatisfy { $0.timeout <= 0.2 + 0.01 })
        #expect(bus.calls.count < 21)
    }

    @Test func aRegistryLookupStopsAtTheDeadline() throws {
        let bus = FakeBus(FakeTree(geckoWindow()), pid: 77)
        bus.others = 10
        bus.delay = 0.05
        do {
            _ = try AccessibilityBus.application(of: 77, on: bus, until: Date().addingTimeInterval(0.17), callLimit: 0.75)
            Issue.record("the lookup outlived its deadline")
        } catch let DBusFailure.timedOut(why) {
            #expect(!why.isEmpty)
        }
        #expect(bus.calls.count <= 5)
        bus.delay = 0
        #expect(try AccessibilityBus.application(of: 77, on: bus, until: Date().addingTimeInterval(1), callLimit: 0.75) == ":1.7")
        #expect(try AccessibilityBus.application(of: 78, on: bus, until: Date().addingTimeInterval(1), callLimit: 0.75) == nil)
    }

    @Test func aBusThatNeverAnswersTheConnectionGivesUpAtTheDeadline() throws {
        // A real socket that accepts connections and never says a word: libdbus's handshake and registration
        // must not wait past the deadline.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("corn-bus-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("bus").path
        let fd = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
        #expect(fd >= 0)
        defer { close(fd) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            for (i, byte) in path.utf8.enumerated() { raw[i] = byte }
        }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        #expect(bound == 0 && listen(fd, 4) == 0)
        let started = Date()
        #expect(throws: DBusFailure.self) { try DBusConnection.open(address: "unix:path=\(path)", until: started.addingTimeInterval(0.3)) }
        #expect(Date().timeIntervalSince(started) < 1.5)
    }

    @Test func connectionsToTheSameBusMayBeUnderWaySideBySide() throws {
        // A socket that accepts and never answers: both handshakes are under way at once, and both end by the
        // deadline for that reason (no handshake), not because one was refused as still hanging.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("corn-bus-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("bus").path
        let fd = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
        defer { close(fd) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in for (i, b) in path.utf8.enumerated() { raw[i] = b } }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        #expect(bound == 0 && listen(fd, 8) == 0)
        let errors = Locked<[String]>([])
        DispatchQueue.concurrentPerform(iterations: 4) { _ in
            do { _ = try DBusConnection.open(address: "unix:path=\(path)", until: Date().addingTimeInterval(0.5)) } catch {
                errors.withLock { $0.append("\(error)") }
            }
        }
        let got = errors.withLock { $0 }
        #expect(got.count == 4)
        #expect(!got.contains { $0.contains("still hangs") })
    }

    @Test func aBusWhoseSocketDoesntTakeTheConnectionGivesUpAtTheDeadline() throws {
        // A socket that never accepts, its listen queue full: libdbus's connect itself blocks.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("corn-bus-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("bus").path
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            for (i, byte) in path.utf8.enumerated() { raw[i] = byte }
        }
        func connecting(_ fd: Int32) -> Int32 {
            withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
            }
        }
        let listener = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        #expect(bound == 0 && listen(listener, 0) == 0)
        var fillers: [Int32] = []
        defer { for fd in fillers { close(fd) } }
        for _ in 0 ..< 8 {
            let fd = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue) | Int32(SOCK_NONBLOCK.rawValue), 0)
            fillers.append(fd)
            if connecting(fd) != 0 { break }
        }
        let started = Date()
        #expect(throws: DBusFailure.self) { try DBusConnection.open(address: "unix:path=\(path)", until: started.addingTimeInterval(0.3)) }
        #expect(Date().timeIntervalSince(started) < 1)
        // While that connect still hangs, the next one gives up at once.
        let again = Date()
        #expect(throws: DBusFailure.timedOut("an earlier connection to the bus at unix:path=\(path) still hangs")) {
            try DBusConnection.open(address: "unix:path=\(path)", until: again.addingTimeInterval(5))
        }
        #expect(Date().timeIntervalSince(again) < 0.5)
        // Closing the socket ends the hung connect.
        close(listener)
    }

    @Test func anAddressStaysRefusedUntilTheLastOfItsHungConnectsEnds() throws {
        // Two connects under way side by side both hang past their deadline; one ends, the other still hangs.
        let address = "unix:path=/nonexistent/corn-\(UUID().uuidString)"
        let release = [DispatchSemaphore(value: 0), DispatchSemaphore(value: 0)]
        let ended = DispatchSemaphore(value: 0)
        let which = Locked(0)
        let opening: DBusConnection.Opener = { _ in
            let i = which.withLock { n in defer { n += 1 }; return n }
            release[i].wait()
            defer { ended.signal() }
            return (nil, "refused")
        }
        let errors = Locked<[String]>([])
        let group = DispatchGroup()
        // Both connects must be under way before either gives up (one that starts later finds the address refused,
        // rightly): each runs on a thread of its own, both released at once, and the deadline counts from then. A
        // queue's worker could start late on a busy machine.
        let ready = DispatchSemaphore(value: 0), go = DispatchSemaphore(value: 0)
        let deadline = Locked(Date.distantFuture)
        for _ in 0 ..< 2 {
            group.enter()
            Thread.detachNewThread {
                ready.signal()
                go.wait()
                do { _ = try DBusConnection.connect(address, until: deadline.withLock { $0 }, opening: opening) } catch {
                    errors.withLock { $0.append("\(error)") }
                }
                group.leave()
            }
        }
        ready.wait()
        ready.wait()
        deadline.withLock { $0 = Date().addingTimeInterval(0.5) }
        go.signal()
        go.signal()
        group.wait()
        #expect(errors.withLock { $0 } == Array(repeating: "no answer: no connection to the bus at \(address) in time", count: 2))
        release[0].signal()
        #expect(ended.wait(timeout: .now() + 5) == .success)
        Thread.sleep(forTimeInterval: 0.1)
        #expect(throws: DBusFailure.timedOut("an earlier connection to the bus at \(address) still hangs")) {
            try DBusConnection.connect(address, until: Date().addingTimeInterval(5), opening: { _ in (nil, "refused") })
        }
        // The last one ends: the address is tried again.
        release[1].signal()
        #expect(ended.wait(timeout: .now() + 5) == .success)
        Thread.sleep(forTimeInterval: 0.1)
        #expect(throws: DBusFailure.gone("refused")) {
            try DBusConnection.connect(address, until: Date().addingTimeInterval(5), opening: { _ in (nil, "refused") })
        }
    }

    @Test func theSessionBusAddressComesFromTheEnvironmentOrTheUserSession() {
        #expect(DBusConnection.sessionAddress(["DBUS_SESSION_BUS_ADDRESS": "unix:path=/x/bus", "XDG_RUNTIME_DIR": "/run/user/5"]) == "unix:path=/x/bus")
        #expect(DBusConnection.sessionAddress(["XDG_RUNTIME_DIR": "/run/user/5"]) == "unix:path=/run/user/5/bus")
    }
}
