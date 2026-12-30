@testable import CornAgent
@testable import CornCore
import Foundation
import Testing

/// A notification server: answers `GetCapabilities` and `Notify` and records them, or fails as told.
final class FakeNotificationBus: DBusLink, @unchecked Sendable {
    var connected = true
    var capabilities = ["body", "body-markup"]
    var failure: DBusFailure?
    var delay: TimeInterval = 0
    private(set) var calls: [(method: String, arguments: [DBusArgument])] = []
    private var next: UInt32 = 1

    func call(_ destination: String, _ path: String, _ interface: String, _ method: String, _ arguments: [DBusArgument],
              timeout: TimeInterval) throws -> [DBusValue] {
        if delay > 0 { Thread.sleep(forTimeInterval: delay) }
        calls.append((method, arguments))
        if let failure { throw failure }
        switch method {
        case "GetCapabilities": return [.array(capabilities.map { .string($0) })]
        case "Notify":
            defer { next += 1 }
            return [.uint32(next)]
        default: throw DBusFailure.rejected("no \(method)")
        }
    }

    /// The summaries and bodies posted.
    var posted: [(String, String)] {
        calls.filter { $0.method == "Notify" }.map { call in
            guard case let .string(summary) = call.arguments[3], case let .string(body) = call.arguments[4] else { return ("", "") }
            return (summary, body)
        }
    }
}

/// A poster that answers at once, from a list of results (success when it runs out).
final class FakePoster: NotificationPoster, @unchecked Sendable {
    var answers: [Result<UInt32, Error>] = []
    private(set) var posts: [(title: String, body: String)] = []

    func post(title: String, body: String, done: @escaping @Sendable (Result<UInt32, Error>) -> Void) {
        posts.append((title, body))
        done(answers.isEmpty ? .success(UInt32(posts.count)) : answers.removeFirst())
    }
}

@Suite struct NotificationTests {
    let utc: WeekClock = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return WeekClock(calendar: calendar)
    }()
    let noon = Date(timeIntervalSince1970: 1_799_150_400)  // 2027-01-05 12:00 UTC

    /// A block with 4 of its 10 minutes left today: "low" is due with the default lead of 5 minutes.
    let reading = Block(name: "Reading", web: ["site.test"], continuousBreak: .allowance(minutes: 10, reset: .day))

    func lowPolicy(at: Date? = nil) -> (EffectivePolicy, Block) {
        let block = reading
        let day = AllowancePeriod(blockID: block.id, reset: .day, start: Date(timeIntervalSince1970: 1_799_107_200))
        return (EffectivePolicy(configuration: Configuration(blocks: [block]), at: at ?? noon, usage: [day: 360], clock: utc), block)
    }

    func tempFile() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("corn-notices-\(UUID().uuidString)/notices.json")
    }

    @Test func blockNamesCarryNoMarkup() {
        #expect(NotificationText.title("<b>News</b> & more") == "‹b›News‹/b› ＆ more")
        #expect(NotificationText.body("<b>News</b> & 'x'", markup: true) == "&lt;b&gt;News&lt;/b&gt; &amp; &apos;x&apos;")
        #expect(NotificationText.body("<b>News</b>", markup: false) == "<b>News</b>")
    }

    @Test func aNotificationGoesToTheServerEscapedOnlyWhenItReadsMarkup() throws {
        let bus = FakeNotificationBus()
        let opens = Locked(0)
        let notifications = DesktopNotifications(open: { _ in opens.withLock { $0 += 1 }; return bus })
        #expect(try notifications.postNow(title: "A & B", body: "<i>x</i>") == 1)
        #expect(try notifications.postNow(title: "C", body: "y") == 2)
        #expect(bus.posted.map(\.0) == ["A ＆ B", "C"])
        #expect(bus.posted.map(\.1) == ["&lt;i&gt;x&lt;/i&gt;", "y"])
        // One connection and one capability question for both.
        #expect(opens.withLock { $0 } == 1)
        #expect(bus.calls.filter { $0.method == "GetCapabilities" }.count == 1)
        guard case let .string(app) = try #require(bus.calls.last).arguments[0] else { Issue.record("app name"); return }
        #expect(app == "CornControl")

        let plain = FakeNotificationBus()
        plain.capabilities = ["body"]
        #expect(try DesktopNotifications(open: { _ in plain }).postNow(title: "T", body: "<i>x</i>") == 1)
        #expect(plain.posted.map(\.1) == ["<i>x</i>"])
    }

    @Test func noNotificationServerIsAnErrorAndAHungOneNeverHoldsTheCaller() throws {
        let bus = FakeNotificationBus()
        bus.failure = .gone("org.freedesktop.DBus.Error.ServiceUnknown")
        let notifications = DesktopNotifications(open: { _ in bus })
        #expect(throws: DBusFailure.gone("org.freedesktop.DBus.Error.ServiceUnknown")) { try notifications.postNow(title: "T", body: "B") }
        // No session bus at all.
        let none = DesktopNotifications(open: { _ in throw DBusFailure.gone("can't connect") })
        #expect(throws: DBusFailure.self) { try none.postNow(title: "T", body: "B") }

        let slow = FakeNotificationBus()
        slow.delay = 0.5
        let done = DispatchSemaphore(value: 0)
        let started = Date()
        DesktopNotifications(open: { _ in slow }).post(title: "T", body: "B") { _ in done.signal() }
        #expect(Date().timeIntervalSince(started) < 0.1)
        #expect(done.wait(timeout: .now() + 5) == .success)
    }

    @Test func aBlockNoticeIsPostedOnceAlsoAcrossARestart() throws {
        let file = tempFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let (policy, block) = lowPolicy()
        let poster = FakePoster()
        let first = AgentNotices(file: file, leadMinutes: 5, poster: poster, log: { _ in }, hop: { $0() })
        first.post(policy: policy, clock: utc, now: noon)
        first.post(policy: lowPolicy(at: noon + 1).0, clock: utc, now: noon + 1)
        #expect(poster.posts.map(\.title) == ["Reading: 4 min left"])
        // The agent restarts: the key comes from the file.
        let again = AgentNotices(file: file, leadMinutes: 5, poster: poster, log: { _ in }, hop: { $0() })
        again.post(policy: lowPolicy(at: noon + 2).0, clock: utc, now: noon + 2)
        #expect(poster.posts.count == 1)
        #expect(again.posted.keys.contains { $0.hasPrefix("low/\(block.id.uuidString)") })
    }

    @Test func aRefusedNoticeIsRetriedLaterAndAtOnceWhenTheServerTakesAnother() throws {
        let file = tempFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let poster = FakePoster()
        poster.answers = [.failure(DBusFailure.gone("no server")), .failure(DBusFailure.gone("no server"))]
        var logged: [String] = []
        let notices = AgentNotices(file: file, leadMinutes: 5, poster: poster, log: { logged.append($0) }, hop: { $0() })
        notices.post(policy: lowPolicy().0, clock: utc, now: noon)
        #expect(poster.posts.count == 1)
        // Not before the retry wait (60 s), then again (refused a second time: 120 s now).
        notices.post(policy: lowPolicy(at: noon + 30).0, clock: utc, now: noon + 30)
        #expect(poster.posts.count == 1)
        notices.post(policy: lowPolicy(at: noon + 60).0, clock: utc, now: noon + 60)
        #expect(poster.posts.count == 2)
        #expect(logged.filter { $0.contains("not posted") }.count == 1)
        // The server is back and takes a close notice: the refused notice goes at the next tick.
        notices.close(CloseNotice.tab(browser: "zen-bin", page: "other.test/x", block: "Only"), now: noon + 70)
        notices.post(policy: lowPolicy(at: noon + 71).0, clock: utc, now: noon + 71)
        #expect(poster.posts.map(\.title) == ["Reading: 4 min left", "Reading: 4 min left", "Only closed a tab", "Reading: 4 min left"])
        #expect(notices.posted.count == 1)
    }

    @Test func closeNoticesNameTheBlockAndTheDomainOnlyAndDontFlood() throws {
        let tab = CloseNotice.tab(browser: "zen-bin", page: "https://site.test/news/today?id=7", block: "News")
        #expect(tab.title == "News closed a tab")
        #expect(tab.body == "site.test is blocked by News: its tab in zen-bin was closed.")
        #expect(!tab.body.contains("news/today") && !tab.body.contains("id=7"))
        let closed = CloseNotice.browserClosed(browser: "chromium", page: "other.test/a", block: "Only")
        #expect(closed.body == "other.test is blocked by Only, and its tab couldn't be closed, so chromium was.")
        let unreadable = CloseNotice.unreadable(browser: "chromium", block: "Deep <work>", missing: "started without --force-renderer-accessibility",
                                                engine: .chromium)
        #expect(unreadable.title == "Deep <work> closed chromium")
        #expect(unreadable.body == "Deep <work> has paths or exceptions, and the pages chromium shows can't be read, so it was closed. This browser "
            + "was started without accessibility settings (started without --force-renderer-accessibility). Start it with --force-renderer-accessibility "
            + "(see Linux/README.md).")
        // At the server, with the block's name escaped.
        let bus = FakeNotificationBus()
        #expect(try DesktopNotifications(open: { _ in bus }).postNow(title: unreadable.title, body: unreadable.body) == 1)
        #expect(bus.posted.first?.0 == "Deep ‹work› closed chromium")
        #expect(bus.posted.first?.1.hasPrefix("Deep &lt;work&gt; has paths or exceptions, and the pages chromium shows") == true)

        let poster = FakePoster()
        let notices = AgentNotices(file: tempFile(), leadMinutes: 5, poster: poster, log: { _ in }, hop: { $0() })
        let t = Date(timeIntervalSince1970: 1000)
        // A page that opens itself again: one notice in ten minutes.
        for i in 0 ..< 5 { notices.close(tab, now: t + Double(i) * 5) }
        #expect(poster.posts.count == 1)
        notices.close(tab, now: t + CloseNoticeLimit.repeatAfter)
        #expect(poster.posts.count == 2)
        // Many different ones: at most five a minute.
        for i in 0 ..< 7 { notices.close(CloseNotice.tab(browser: "zen-bin", page: "d\(i).test", block: "Only"), now: t + 2000 + Double(i)) }
        #expect(poster.posts.count == 2 + CloseNoticeLimit.perMinute)
    }

    @Test func postedNoticesLiveInTheStateFolderOrTheDevDirectory() {
        #expect(AgentNotices.file(devDirectory: nil, environment: ["HOME": "/home/u"]).path == "/home/u/.local/state/corn-control/notices.json")
        #expect(AgentNotices.file(devDirectory: nil, environment: ["HOME": "/home/u", "XDG_STATE_HOME": "/s"]).path == "/s/corn-control/notices.json")
        #expect(AgentNotices.file(devDirectory: URL(fileURLWithPath: "/dev-dir")).path == "/dev-dir/notices.json")
    }
}
