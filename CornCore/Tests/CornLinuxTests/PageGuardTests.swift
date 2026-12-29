import CornAgent
import Foundation
import Testing

/// A compositor with fixed windows that logs what it is asked, in one list with the guard's read-backs.
final class FakeCompositor: Compositor, @unchecked Sendable {
    let name = "Fake"
    let list: [CompositorWindow]
    let log: Log
    var refuse = false

    final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func add(_ s: String) { lock.withLock { items.append(s) } }
        var all: [String] { lock.withLock { items } }
    }

    init(_ list: [CompositorWindow], log: Log) {
        self.list = list
        self.log = log
    }

    func activeWindow() throws -> CompositorWindow? { nil }
    func windows() throws -> [CompositorWindow] {
        log.add("list")
        return list
    }

    func sendShortcut(_ mods: String, _ key: String, to address: String) throws {
        log.add("\(mods)+\(key) \(address)")
        if refuse { throw HyprlandError("refused") }
    }
}

@Suite struct PageGuardTests {
    let frame = AccessibleRef(bus: ":1.7", path: "/frame")
    let blockedURL = "https://site.example/news/today"
    let pid: Int32 = 40

    func reading(_ url: String?) -> WindowReading {
        WindowReading(frame: frame, title: "News — Browser", pages: [PageReading(document: AccessibleRef(bus: ":1.7", path: "/doc"), url: url)])
    }

    /// The other program's window has the same title; the browser's other window has another one.
    func windows() -> [CompositorWindow] {
        [CompositorWindow(address: "0xa1", pid: 99, className: "foot", title: "News — Browser"),
         CompositorWindow(address: "0xb2", pid: pid, className: "zen", title: "Other — Browser"),
         CompositorWindow(address: "0xc3", pid: pid, className: "zen", title: "News — Browser")]
    }

    /// A guard whose read-backs give `readings` in turn (the last one repeats) and log themselves.
    func guardian(_ compositor: Compositor?, log: FakeCompositor.Log, readings: [WindowReading?]) -> PageGuard {
        var left = readings[...]
        var g = PageGuard(compositor: compositor, reread: { _ in
            log.add("read")
            return left.count > 1 ? left.popFirst()! : left.first!
        }, blocked: { $0.hasPrefix("https://site.example/news") })
        g.pause = {}
        g.wait = 0.05
        return g
    }

    @Test func ctrlWGoesOnlyToTheWindowThatShowsThePageAndIsReadBack() throws {
        let log = FakeCompositor.Log()
        let g = guardian(FakeCompositor(windows(), log: log), log: log, readings: [reading(blockedURL), reading("https://site.example/ok")])
        #expect(try g.act(window: reading(blockedURL), pid: pid) == .closedTab(window: "0xc3"))
        #expect(log.all == ["list", "read", "CTRL+W 0xc3", "read"])
    }

    @Test func aWindowThatMovedOnGetsNoKey() throws {
        let log = FakeCompositor.Log()
        let g = guardian(FakeCompositor(windows(), log: log), log: log, readings: [reading("https://site.example/ok")])
        #expect(try g.act(window: reading(blockedURL), pid: pid) == .moved)
        #expect(!log.all.contains { $0.hasPrefix("CTRL") })
        // A window that closed in the meantime counts as moved on too.
        let gone = guardian(FakeCompositor(windows(), log: log), log: log, readings: [nil])
        #expect(try gone.act(window: reading(blockedURL), pid: pid) == .moved)
    }

    @Test func aWindowThatCantBeReadAgainClosesTheBrowserWithoutAKey() throws {
        let log = FakeCompositor.Log()
        let g = guardian(FakeCompositor(windows(), log: log), log: log, readings: [reading(nil)])
        guard case .closeBrowser = try g.act(window: reading(blockedURL), pid: pid) else {
            Issue.record("expected the browser closed")
            return
        }
        #expect(!log.all.contains { $0.hasPrefix("CTRL") })
    }

    @Test func aPageStillThereAfterCtrlWClosesTheBrowser() throws {
        let log = FakeCompositor.Log()
        let g = guardian(FakeCompositor(windows(), log: log), log: log, readings: [reading(blockedURL)])
        guard case let .closeBrowser(why) = try g.act(window: reading(blockedURL), pid: pid) else {
            Issue.record("expected the browser closed")
            return
        }
        #expect(why.contains("after Ctrl+W"))
        #expect(log.all.filter { $0.hasPrefix("CTRL") } == ["CTRL+W 0xc3"])
    }

    @Test func untilTheCompositorShowsTheTitleNothingIsSent() throws {
        let log = FakeCompositor.Log()
        let others = windows().filter { $0.title != "News — Browser" || $0.pid != pid }
        let g = guardian(FakeCompositor(others, log: log), log: log, readings: [reading(blockedURL)])
        guard case .notYet = try g.act(window: reading(blockedURL), pid: pid) else {
            Issue.record("expected to wait")
            return
        }
        #expect(log.all == ["list"])
    }

    @Test func twoWindowsWithTheTitleCloseTheBrowser() throws {
        let log = FakeCompositor.Log()
        let twins = windows() + [CompositorWindow(address: "0xd4", pid: pid, className: "zen", title: "News — Browser")]
        let g = guardian(FakeCompositor(twins, log: log), log: log, readings: [reading(blockedURL)])
        guard case .closeBrowser = try g.act(window: reading(blockedURL), pid: pid) else {
            Issue.record("expected the browser closed")
            return
        }
        #expect(log.all == ["list"])
    }

    @Test func noCompositorOrARefusedKeyClosesTheBrowser() throws {
        let log = FakeCompositor.Log()
        guard case .closeBrowser = try guardian(nil, log: log, readings: [reading(blockedURL)]).act(window: reading(blockedURL), pid: pid) else {
            Issue.record("expected the browser closed")
            return
        }
        let refusing = FakeCompositor(windows(), log: log)
        refusing.refuse = true
        guard case .closeBrowser = try guardian(refusing, log: log, readings: [reading(blockedURL)]).act(window: reading(blockedURL), pid: pid) else {
            Issue.record("expected the browser closed")
            return
        }
    }
}
