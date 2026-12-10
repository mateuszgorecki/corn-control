import Foundation
import Testing
@testable import CornCore

/// The backstop holds against an agent killed again and again before it enforces (a dying agent's report is
/// not liveness), and sees a running browser whose bundle was deleted, moved or renamed (by its code identity).
@Suite struct KillLoopTests {
    let user: UInt32 = 501
    let ours = ProtectedProcesses(ownPID: 400,
                                  ownPaths: ProtectedProcesses.ownPaths(daemon: "/Applications/CornControl.app/Contents/MacOS/corn-controld"))
    let t0 = local(2026, 12, 1, 18, 0)  // Tuesday

    /// A path rule DNS can't enforce: browsers are closed while the agent is silent.
    let shorts = Block(name: "Shorts", web: ["video.example/shorts"])
    /// Tuesday 17:00–23:00 with 5 minutes per segment.
    let evening = Block(name: "Evening", mode: .scheduled, web: ["social.example"],
                        segments: [Segment(day: 1, startMinute: 17 * 60, endMinute: 23 * 60,
                                           breakRule: .allowance(minutes: 5, reset: .segment))])
    var tonight: AllowancePeriod { AllowancePeriod(blockID: evening.id, reset: .segment, start: local(2026, 12, 1, 17, 0)) }

    // A synthetic browser the agent reported, and an ordinary app.
    let web = "/Applications/Web.app/Contents/MacOS/Web"
    let notes = "/Applications/Notes.app/Contents/MacOS/Notes"
    let bundleIDs = ["/Applications/Web.app": "com.example.web", "/Applications/Notes.app": "com.example.notes"]
    func bundleID(_ path: String) -> String? { bundleIDs[path] }

    func controller() -> DaemonController {
        DaemonController(state: DaemonState(configuration: Configuration(blocks: [shorts, evening])),
                         engine: LockEngine(clock: warsaw), lastUsageReport: t0)
    }

    func report(_ c: inout DaemonController, seconds: TimeInterval = 0, at date: Date, browsers: [String]? = nil,
                final: Bool? = nil, enforcing: Bool? = nil) {
        let r = UsageReport(seconds: seconds > 0 ? [tonight: seconds] : [:], at: date, browsers: browsers,
                            final: final, enforcing: enforcing)
        guard case .snapshot = c.handle(.reportUsage(r), at: date) else {
            Issue.record("the report is recorded")
            return
        }
    }

    /// The pids the backstop signals at `now`.
    func closed(_ c: DaemonController, _ backstop: inout ProcessBackstop, _ processes: [ProcessEntry], at now: Date,
                codeIdentity: [Int32: CodeIdentity] = [:]) -> Set<Int32> {
        Set(backstop.step(processes: processes, policy: c.policy(at: now), browsers: c.browserBackstop(at: now),
                          bundleID: bundleID, codeIdentity: { codeIdentity[$0.pid] }, at: now).map(\.process.pid))
    }

    // MARK: Kill loop

    @Test func agentsKilledBeforeTheyEnforceTripTheBackstopAtTheLimit() {
        var c = controller()
        // The last agent that really enforced reports once.
        report(&c, at: t0, browsers: ["com.example.web"], enforcing: true)
        var backstop = ProcessBackstop(protected: ours)
        let browser = [ProcessEntry(pid: 10, uid: user, path: web), ProcessEntry(pid: 11, uid: user, path: notes)]
        // Then every 12 s launchd starts a new agent and it is killed 4 s later, before its first full tick: it
        // sends only its final report (some use, and the browser list it hasn't gathered yet). One generation
        // lives long enough for a regular report, still before its first tick.
        var used: TimeInterval = 0
        for generation in 0..<6 {
            let start = t0 + 8 + Double(generation) * 12
            if generation == 3 { report(&c, seconds: 1, at: start + 3, browsers: nil, enforcing: false); used += 1 }
            report(&c, seconds: 2, at: start + 6, browsers: [], final: true, enforcing: false)
            used += 2
        }
        #expect(c.lastUsageReport == t0 && c.agentHeardAt == t0)
        // The dying agents' use is recorded, their empty browser lists are not.
        #expect(c.state.usage[tonight] == used)
        #expect(c.reportedBrowsers == ["com.example.web"])
        #expect(closed(c, &backstop, browser, at: t0 + Metering.silenceLimit).isEmpty)
        let silent = t0 + Metering.silenceLimit + 1
        #expect(c.usageReportsMissing(at: silent) && c.status(at: silent).browsersClosed)
        #expect(c.status(at: silent).agentSilentSince == t0)
        #expect(closed(c, &backstop, browser, at: silent) == [10])
    }

    @Test func aFinalReportAfterRealEnforcementRecordsTheUseWithoutPostponingTheBackstop() {
        var c = controller()
        report(&c, seconds: 5, at: t0 + 5, browsers: ["com.example.web"], enforcing: true)
        // SIGTERM: the agent that enforced sends its last use while it exits; its browser list still counts.
        report(&c, seconds: 3, at: t0 + 8, browsers: ["com.example.web", "com.example.other"], final: true, enforcing: true)
        #expect(c.state.usage[tonight] == 8)
        #expect(c.lastUsageReport == t0 + 5)
        #expect(c.reportedBrowsers == ["com.example.web", "com.example.other"])
        #expect(!c.usageReportsMissing(at: t0 + 5 + Metering.silenceLimit))
        #expect(c.usageReportsMissing(at: t0 + 5 + Metering.silenceLimit + 1))
        // The next agent's first report after its first tick keeps the backstop off again.
        report(&c, at: t0 + 20, enforcing: true)
        #expect(c.lastUsageReport == t0 + 20)
    }

    @Test func anAgentThatEnforcesOrDoesNotSayIsAliveAsBefore() {
        var c = controller()
        // An older agent marks nothing: every report is liveness, its browsers count.
        report(&c, at: t0 + 30, browsers: ["com.example.web"])
        #expect(c.lastUsageReport == t0 + 30 && c.reportedBrowsers == ["com.example.web"])
        // A running agent's regular reports keep it alive past any number of silence limits.
        for i in 1...40 { report(&c, at: t0 + 30 + Double(i) * 5, enforcing: true) }
        #expect(!c.usageReportsMissing(at: t0 + 230 + Metering.silenceLimit))
    }

    @Test func agentsKilledWhileTheirFirstBrowserRequestIsPendingTripTheBackstopAtTheLimit() {
        var c = controller()
        report(&c, at: t0, browsers: ["com.example.web"], enforcing: true)
        var backstop = ProcessBackstop(protected: ours)
        let browser = [ProcessEntry(pid: 10, uid: user, path: web)]
        // Each new agent runs its ticks and its regular reports, but its first request to the browser waits (an
        // Automation prompt nobody answers, an Apple Event that takes its full minute): nothing was enforced, so
        // its reports say so, and it is killed before the request comes back.
        for generation in 0..<5 {
            let start = t0 + 2 + Double(generation) * 15
            var first = FirstEnforcement()
            for tick in 1...12 {
                let enforced = first.tick(hasWebRules: true, browsers: [.pending])
                #expect(!enforced)
                if tick % 5 == 0 { report(&c, at: start + Double(tick), browsers: ["com.example.web"], enforcing: first.done) }
            }
            report(&c, at: start + 13, browsers: ["com.example.web"], final: true, enforcing: first.done)
        }
        #expect(c.lastUsageReport == t0)
        #expect(closed(c, &backstop, browser, at: t0 + Metering.silenceLimit).isEmpty)
        #expect(closed(c, &backstop, browser, at: t0 + Metering.silenceLimit + 1) == [10])
    }

    @Test func theAgentHasEnforcedOnlyOnceEveryBrowserIsSettledOrFallsToTier4() {
        var first = FirstEnforcement()
        // A scan scheduled or waiting is not enforcement.
        let waiting = first.tick(hasWebRules: true, browsers: [.settled, .pending])
        #expect(!waiting && !first.done)
        // Answered, or no tier reads it (closed while a path rule is active).
        let settled = first.tick(hasWebRules: true, browsers: [.settled, .closing])
        #expect(settled && first.done)
        // Once done, a browser started later doesn't take it back.
        let again = first.tick(hasWebRules: true, browsers: [.pending])
        #expect(!again && first.done)
        // Without web rules no tab needs reading: the first full tick is enough, browsers or not.
        var plain = FirstEnforcement()
        let withoutWebRules = plain.tick(hasWebRules: false, browsers: [.pending])
        var none = FirstEnforcement()
        let withoutBrowsers = none.tick(hasWebRules: true, browsers: [])
        #expect(withoutWebRules && withoutBrowsers)
    }

    @Test func theNewFieldsAreOptionalOnTheWire() throws {
        let old = try DaemonWire.decode(UsageReport.self, from: Data(#"{"seconds": [], "at": 0}"#.utf8))
        #expect(old.final == nil && old.enforcing == nil && old.showsLiveness)
        let dying = UsageReport(seconds: [:], at: t0, final: true, enforcing: true)
        let decoded = try DaemonWire.decode(UsageReport.self, from: try DaemonWire.encode(dying))
        #expect(decoded == dying && !decoded.showsLiveness)
        #expect(!UsageReport(seconds: [:], at: t0, enforcing: false).showsLiveness)
    }

    /// A daemon that answers status and records every usage report.
    final class RecordingDaemon: DaemonConnection, @unchecked Sendable {
        let serviceName = "test.daemon"
        private let lock = NSLock()
        private var got: [UsageReport] = []
        var reports: [UsageReport] { lock.withLock { got } }

        func send(_ request: DaemonRequest) throws -> DaemonReply {
            switch request {
            case .status: return .status(StatusReport(at: Date(), blocks: []))
            case let .reportUsage(r):
                lock.withLock { got.append(r) }
                return .snapshot(DaemonState())
            default: return .failed("unexpected request")
            }
        }
    }

    @MainActor @Test(.timeLimit(.minutes(1)))
    func theAgentMarksItsFinalReportAndWhetherItHasEnforced() async {
        let daemon = RecordingDaemon()
        let feed = PolicyFeed(client: daemon, log: { _ in })
        func flush(final: Bool) async -> Bool {
            await withCheckedContinuation { done in feed.flush(final: final) { done.resume(returning: $0) } }
        }
        // Killed before its first tick: final, not enforcing, no browser list yet.
        #expect(await flush(final: true))
        feed.setBrowsers(["com.example.web"])
        feed.markEnforced()
        // A regular report (the update exit's flush too) after the first tick, from a fresh feed.
        let running = PolicyFeed(client: daemon, log: { _ in })
        running.setBrowsers(["com.example.web"])
        running.markEnforced()
        func flushRunning(final: Bool) async -> Bool {
            await withCheckedContinuation { done in running.flush(final: final) { done.resume(returning: $0) } }
        }
        #expect(await flushRunning(final: false))
        // SIGTERM latches at once: a report sent after it (a periodic one, or one already queued) is final too.
        running.flush(final: true) { _ in }
        #expect(await flushRunning(final: false))
        let r = daemon.reports
        #expect(r.count == 4)
        guard r.count == 4 else { return }
        #expect(r[0].final == true && r[0].enforcing == false && r[0].browsers == nil)
        #expect(r[1].final == nil && r[1].enforcing == true && r[1].browsers == ["com.example.web"] && r[1].showsLiveness)
        #expect(r[2].final == true && r[2].enforcing == true && !r[2].showsLiveness)
        #expect(r[3].final == true && !r[3].showsLiveness)
    }

    // MARK: Deleted bundles

    /// A browser whose bundle was deleted (listed by its process name), one whose bundle was renamed out of
    /// `.app` (as an APFS clone keeps it), and their code identities.
    let deleted = ProcessEntry(pid: 20, uid: 501, started: 1, path: StaleAgents.unlinkedPath(name: "Web"))
    let renamed = ProcessEntry(pid: 21, uid: 501, started: 1, path: "/private/var/folders/xx/X/clone/Web.app.bundle/Contents/MacOS/Web")
    let identities: [Int32: CodeIdentity] = [
        20: CodeIdentity(identifier: "com.example.web"),
        21: CodeIdentity(identifier: "com.example.web"),
    ]

    func silentController(notBrowsers: [String] = []) -> DaemonController {
        var c = controller()
        report(&c, at: t0, browsers: ["com.example.web"], enforcing: true)
        if !notBrowsers.isEmpty { c.state.configuration.notBrowsers = notBrowsers }
        return c
    }

    @Test func aBrowserWhoseBundleWasDeletedIsFoundAndClosedByItsCodeIdentity() {
        let c = silentController()
        var backstop = ProcessBackstop(protected: ours, grace: 3)
        let silent = t0 + Metering.silenceLimit + 1
        // Only while the agent is silent.
        #expect(closed(c, &backstop, [deleted, renamed], at: t0 + 30, codeIdentity: identities).isEmpty)
        let actions = backstop.step(processes: [deleted, renamed], policy: c.policy(at: silent), browsers: c.browserBackstop(at: silent),
                                    bundleID: bundleID, codeIdentity: { identities[$0.pid] }, at: silent)
        #expect(actions == [.terminate(deleted, block: "Shorts"), .terminate(renamed, block: "Shorts")])
        // Confirmed against a fresh read, killed after the grace period like any other.
        #expect(backstop.confirm(actions[0], current: deleted, policy: c.policy(at: silent), browsers: c.browserBackstop(at: silent),
                                 bundleID: bundleID, codeIdentity: { identities[$0.pid] }))
        #expect(closed(c, &backstop, [deleted], at: silent + 3, codeIdentity: identities) == [20])
    }

    @Test func aBrowserMovedIntoAnotherAppsBundleIsFoundByItsCodeIdentity() {
        let c = silentController()
        var backstop = ProcessBackstop(protected: ours)
        let silent = t0 + Metering.silenceLimit + 1
        // Inside an app that is not a browser and has a readable bundle ID: the wrapper's plist doesn't overrule
        // the code that runs.
        let wrapper = "/Users/someone/Wrapper.app"
        let wrapped = ProcessEntry(pid: 50, uid: user, started: 1, path: wrapper + "/Contents/Resources/Web/Contents/MacOS/Web")
        let ids = [wrapper: "com.example.notes"]
        let actions = backstop.step(processes: [wrapped], policy: c.policy(at: silent), browsers: c.browserBackstop(at: silent),
                                    bundleID: { ids[$0] }, codeIdentity: { $0.pid == 50 ? CodeIdentity(identifier: "com.example.web") : nil },
                                    at: silent)
        #expect(actions == [.terminate(wrapped, block: "Shorts")])
    }

    @Test func aDeletedSystemProcessOrNonBrowserIsNeverClosed() {
        let c = silentController(notBrowsers: ["com.example.marked"])
        var backstop = ProcessBackstop(protected: ours)
        let silent = t0 + Metering.silenceLimit + 1
        let gone = { (pid: Int32, uid: UInt32) in ProcessEntry(pid: pid, uid: uid, started: 1, path: StaleAgents.unlinkedPath(name: "Web")) }
        let cases: [(ProcessEntry, CodeIdentity?)] = [
            // A platform binary, whatever its identifier says.
            (gone(30, 501), CodeIdentity(identifier: "com.example.web", platform: true)),
            // A system account's process.
            (gone(31, 0), CodeIdentity(identifier: "com.example.web")),
            (gone(32, ProtectedProcesses.nobody), CodeIdentity(identifier: "com.example.web")),
            // A helper or an extension of the browser: an identifier of its own.
            (gone(33, 501), CodeIdentity(identifier: "com.example.web.helper.renderer")),
            (gone(34, 501), CodeIdentity(identifier: "com.example.web.extension")),
            // Not a browser the agent named, a built-in non-browser, the user's not-a-browser list, unsigned.
            (gone(35, 501), CodeIdentity(identifier: "com.example.notes")),
            (gone(36, 501), CodeIdentity(identifier: "com.apple.Terminal")),
            (gone(37, 501), CodeIdentity(identifier: "com.example.marked")),
            (gone(38, 501), nil),
            // An ordinary app, signed as itself.
            (ProcessEntry(pid: 39, uid: 501, path: notes), CodeIdentity(identifier: "com.example.notes")),
            // The daemon itself.
            (ProcessEntry(pid: 400, uid: 501, started: 1, path: StaleAgents.unlinkedPath(name: "corn-controld")),
             CodeIdentity(identifier: "com.example.web")),
        ]
        let table = Dictionary(uniqueKeysWithValues: cases.compactMap { p, id in id.map { (p.pid, $0) } })
        #expect(closed(c, &backstop, cases.map(\.0), at: silent, codeIdentity: table).isEmpty)
        // App rules never match a deleted executable by its process name.
        let named = Block(name: "Tool", apps: [.binary(path: StaleAgents.unlinkedPath(name: "Web"))])
        var withRule = c
        withRule.state.configuration.blocks.append(named)
        #expect(closed(withRule, &backstop, [gone(40, 501)], at: t0 + 10, codeIdentity: [:]).isEmpty)
    }
}
