import Foundation
#if canImport(Security)
import Security
#endif
import Testing

@testable import CornCore

/// An update never trips the silent-agent backstop: a restarted daemon gives the agent the whole silence limit,
/// the agent reports to the new daemon and finishes its own update exit, an agent locked out by the update is
/// ended, and the backstop closes browsers only, never extensions or system parts bundled with them.
@Suite struct UpdateSilenceTests {
    let user: UInt32 = 501
    let t0 = local(2026, 12, 1, 10, 0)

    // MARK: The silence clock after a daemon start

    @Test func aDaemonThatJustStartedWaitsTheWholeLimitForTheAgent() {
        // The daemon starts at t0 (`lastUsageReport` is its start) with a block DNS can't enforce.
        let block = Block(name: "Shorts", web: ["video.example/shorts"])
        let c = DaemonController(state: DaemonState(configuration: Configuration(blocks: [block])),
                                 engine: LockEngine(clock: warsaw), lastUsageReport: t0,
                                 heartbeat: Heartbeat(at: t0 - 3600, agentHeardAt: t0 - 3600, browsers: ["com.example.web"]))
        // The agent last reported an hour ago, to the previous daemon: that is not this daemon's silence.
        #expect(!c.usageReportsMissing(at: t0 + Metering.silenceLimit))
        #expect(c.browserBackstop(at: t0 + Metering.silenceLimit) == nil)
        #expect(c.agentSilentSince(at: t0 + Metering.silenceLimit) == nil)
        // An agent that is really gone still trips it once the limit is over.
        #expect(c.usageReportsMissing(at: t0 + Metering.silenceLimit + 1))
        #expect(c.browserBackstop(at: t0 + Metering.silenceLimit + 1) != nil)
    }

    // MARK: The agent reports to a restarted daemon

    /// A daemon that runs, goes away (its executable is replaced) and comes back as a new process whose clock is
    /// a few seconds behind the old one's, so the first report stamped with the old daemon's time is refused.
    final class RestartingDaemon: DaemonConnection, @unchecked Sendable {
        enum Phase { case old, down, new }
        let serviceName = "test.daemon"
        private let lock = NSLock()
        private var phase = Phase.old
        /// Usage reports the new daemon got, and how many it recorded.
        private var newReports = 0
        private var newRecorded = 0
        let behind: TimeInterval = 5

        func switchTo(_ p: Phase) { lock.withLock { phase = p } }
        var reportsToNew: (sent: Int, recorded: Int) { lock.withLock { (newReports, newRecorded) } }

        func send(_ request: DaemonRequest) throws -> DaemonReply {
            let phase = lock.withLock { phase }
            let now = phase == .new ? Date() - behind : Date()
            switch (phase, request) {
            case (.down, _):
                throw CocoaError(.fileNoSuchFile)
            case (_, .status):
                return .status(StatusReport(at: now, blocks: []))
            case (_, .snapshot):
                return .snapshot(DaemonState())
            case let (.new, .reportUsage(r)):
                return lock.withLock {
                    newReports += 1
                    guard r.at <= now + Metering.futureTolerance else {
                        return .failed("the usage report is ahead of the daemon's time; it was not recorded")
                    }
                    newRecorded += 1
                    return .snapshot(DaemonState())
                }
            case (.old, .reportUsage):
                return .snapshot(DaemonState())
            default:
                return .failed("unexpected request")
            }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func theAgentReportsToTheNewDaemonWithinTwoReports() async throws {
        let daemon = RestartingDaemon()
        let interval: TimeInterval = 0.05
        let feed = PolicyFeed(client: daemon, log: { _ in }, interval: interval, reportInterval: interval * 2)
        feed.start()
        try await Task.sleep(for: .milliseconds(300))
        daemon.switchTo(.down)
        try await Task.sleep(for: .milliseconds(300))
        daemon.switchTo(.new)
        for _ in 0..<200 where daemon.reportsToNew.recorded == 0 { try await Task.sleep(for: .milliseconds(10)) }
        let reports = daemon.reportsToNew
        // The first one carries the old daemon's time and is refused; the agent reads the new daemon's time
        // and the next one is recorded.
        #expect(reports.recorded == 1)
        #expect(reports.sent <= 2)
    }

    // MARK: The agent's update exit

    /// Runs `AgentUpdateExiter` with flush outcomes given in turn and records what it did.
    @MainActor final class ExitRun {
        var outcomes: [Bool]
        var unreported = false
        var lockedOut = false
        var flushes = 0
        var scheduled: [(TimeInterval, @MainActor () -> Void)] = []
        var exited: String?
        var logged: [String] = []
        lazy var exiter = AgentUpdateExiter(
            flush: { [unowned self] done in
                flushes += 1
                done(outcomes.isEmpty ? false : outcomes.removeFirst())
            },
            unreported: { [unowned self] in unreported },
            lockedOut: { [unowned self] in lockedOut },
            schedule: { [unowned self] delay, work in scheduled.append((delay, work)) },
            exit: { [unowned self] in exited = $0 },
            log: { [unowned self] in logged.append($0) })

        init(_ outcomes: [Bool]) { self.outcomes = outcomes }

        /// Runs the retry scheduled last.
        func fireRetry() {
            let (_, work) = scheduled.removeLast()
            work()
        }
    }

    @MainActor @Test func aPendingUpdateExitIsRetriedOnItsOwnUntilItGoesThrough() throws {
        // The daemon is restarting: two reports don't reach it, the third is recorded.
        let run = ExitRun([false, false, true])
        run.exiter.start()
        #expect(run.exited == nil)
        #expect(run.scheduled.count == 1 && run.scheduled.first?.0 == AgentUpdateExit.retryInterval)
        // A check of the executable meanwhile doesn't start a second try.
        run.exiter.start()
        #expect(run.flushes == 1)
        run.fireRetry()
        #expect(run.exited == nil && run.flushes == 2 && run.scheduled.count == 1)
        run.fireRetry()
        #expect(run.exited == "a new agent is on disk: exiting so launchd starts it")
        #expect(run.flushes == 3)
        // The wait is logged once.
        #expect(run.logged.count == 1)
    }

    @MainActor @Test func anAgentTheDaemonRefusesForGoodExitsAtOnce() throws {
        let run = ExitRun([false])
        run.lockedOut = true
        run.exiter.start()
        #expect(run.exited?.hasPrefix("a new agent is on disk and the daemon refuses this one") == true)
        #expect(run.scheduled.isEmpty)
        // Locked out only matters when the report failed: a recorded one with use still coming reports again.
        let busy = ExitRun([true, true, true])
        busy.lockedOut = true
        busy.unreported = true
        busy.exiter.start()
        #expect(busy.flushes == AgentUpdateExit.attempts && busy.exited == nil && busy.scheduled.count == 1)
        busy.unreported = false
        busy.outcomes = [true]
        busy.fireRetry()
        #expect(busy.exited == "a new agent is on disk: exiting so launchd starts it")
    }

    @Test func aRefusedReportExitsOnlyWhenTheAgentIsLockedOut() {
        #expect(AgentUpdateExit.next(recorded: false, unreported: true, attempt: 1, lockedOut: true) == .exit)
        #expect(AgentUpdateExit.next(recorded: false, unreported: true, attempt: 1, lockedOut: false) == .wait)
        #expect(AgentUpdateExit.next(recorded: true, unreported: true, attempt: 1, lockedOut: true) == .reportAgain)
    }

    // MARK: An agent locked out by the update

    let agent = "/Applications/CornControl.app/Contents/Library/LoginItems/CornControlAgent.app/Contents/MacOS/CornControlAgent"

    func stale(_ quiet: TimeInterval, _ checker: inout StaleAgents, _ processes: [ProcessEntry], at now: Date,
               changed: Bool = true) -> [StaleAgents.Action] {
        checker.step(processes: processes, quietFor: quiet, at: now, codeChanged: { _ in changed })
    }

    @Test func theAgentPathFollowsTheDaemon() {
        #expect(StaleAgents.agentPath(daemon: "/Applications/CornControl.app/Contents/MacOS/corn-controld") == agent)
    }

    @Test func anAgentRunningFromAReplacedFileIsEndedOnceItIsQuiet() {
        var checker = StaleAgents(paths: [agent])
        let old = ProcessEntry(pid: 300, uid: user, started: 1, path: agent)
        let other = ProcessEntry(pid: 301, uid: user, started: 1, path: "/Applications/Fox.app/Contents/MacOS/fox")
        // While the agent reports, nobody is looked at.
        #expect(stale(StaleAgents.quiet - 1, &checker, [old, other], at: t0).isEmpty)
        // Quiet: seen once, ended at the next pass if it still runs from the replaced file.
        #expect(stale(StaleAgents.quiet, &checker, [old, other], at: t0).isEmpty)
        #expect(stale(StaleAgents.quiet + 2, &checker, [old, other], at: t0 + 2) == [.terminate(old)])
        #expect(stale(StaleAgents.quiet + 4, &checker, [old], at: t0 + 4).isEmpty)
        #expect(stale(StaleAgents.quiet + 6, &checker, [old], at: t0 + 6) == [.kill(old)])
    }

    @Test func anAgentWhoseCodeStillMatchesItsFileIsLeftAlone() {
        var checker = StaleAgents(paths: [agent])
        let running = ProcessEntry(pid: 300, uid: user, started: 1, path: agent)
        for pass in 0..<3 {
            let at = t0 + TimeInterval(pass * 2)
            // The file was touched or moved but holds the same code.
            #expect(stale(60, &checker, [running], at: at, changed: false).isEmpty)
        }
        // Another path, or a system account at our path, is never ours.
        let elsewhere = ProcessEntry(pid: 302, uid: user, started: 1, path: "/tmp/CornControlAgent")
        let root = ProcessEntry(pid: 303, uid: 0, started: 1, path: agent)
        _ = stale(60, &checker, [elsewhere, root], at: t0)
        #expect(stale(60, &checker, [elsewhere, root], at: t0 + 2).isEmpty)
        // The agent that launchd started from the new file is a new generation: it starts over.
        let replaced = ProcessEntry(pid: 300, uid: user, started: 1, path: agent)
        let fresh = ProcessEntry(pid: 300, uid: user, started: 9, path: agent)
        _ = stale(60, &checker, [replaced], at: t0)
        #expect(stale(60, &checker, [fresh], at: t0 + 2).isEmpty)
    }

    @Test func anAgentWhoseBundleAnUpdaterDeletedIsEndedToo() {
        // An updater moved in a new bundle it prepared earlier and deleted the old one: the old agent's path
        // can't be read any more, so the daemon lists it under its process name.
        var checker = StaleAgents(paths: [agent])
        let gone = ProcessEntry(pid: 310, uid: user, started: 1, path: StaleAgents.unlinkedPath(name: "CornControlAgent"))
        let stranger = ProcessEntry(pid: 311, uid: user, started: 1, path: StaleAgents.unlinkedPath(name: "fox"))
        let system = ProcessEntry(pid: 312, uid: 0, started: 1, path: StaleAgents.unlinkedPath(name: "CornControlAgent"))
        #expect(stale(StaleAgents.quiet, &checker, [gone, stranger, system], at: t0).isEmpty)
        #expect(stale(StaleAgents.quiet + 2, &checker, [gone, stranger, system], at: t0 + 2) == [.terminate(gone)])
        // Never a real path: an unlinked listing can't stand for a file someone put there.
        #expect(!StaleAgents.unlinkedPath(name: "CornControlAgent").hasPrefix("/"))
    }

    // The Security status codes are macOS-only; `RunningCodeLinuxTests` covers Linux's reading of a deleted file.
    #if canImport(Security)
    @Test func runningCodeCountsAMissingFileAsChanged() {
        #expect(RunningCode.changed(copied: errSecSuccess, validity: errSecCSStaticCodeChanged))
        #expect(RunningCode.changed(copied: RunningCode.fileNotFound, validity: nil))
        #expect(RunningCode.changed(copied: errSecCSStaticCodeNotFound, validity: nil))
        #expect(RunningCode.changed(copied: errSecSuccess, validity: RunningCode.fileNotFound))
        #expect(!RunningCode.changed(copied: errSecSuccess, validity: errSecSuccess))
        // A process that can't be read (gone, or no access) is not counted as changed.
        #expect(!RunningCode.changed(copied: errSecCSNoSuchCode, validity: nil))
        #expect(!RunningCode.changed(copied: errSecSuccess, validity: errSecCSUnsigned))
    }
    #endif

    // MARK: The backstop closes browsers only

    let safari = "/System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app"
    let chrome = "/Applications/Google Chrome.app"

    func backstopCloses(_ path: String, ids extra: [String: String] = [:], engines: [String: BrowserEngine] = [:]) -> Bool {
        let block = Block(name: "Adult websites", web: ["video.example"], exceptions: ["video.example/learn"])
        var c = DaemonController(state: DaemonState(configuration: Configuration(blocks: [block])),
                                 engine: LockEngine(clock: warsaw), lastUsageReport: t0)
        _ = c.handle(.reportUsage(UsageReport(seconds: [:], at: t0, browsers: ["com.apple.Safari", "com.google.Chrome"])), at: t0)
        let silent = t0 + Metering.silenceLimit + 1
        let backstop = ProcessBackstop(protected: ProtectedProcesses(ownPID: 400, ownPaths: []))
        let ids = [safari: "com.apple.Safari", chrome: "com.google.Chrome"].merging(extra) { $1 }
        return backstop.block(for: ProcessEntry(pid: 500, uid: user, path: path), policy: c.policy(at: silent),
                              browsers: c.browserBackstop(at: silent), bundleID: { ids[$0] }, engine: { engines[$0] }) != nil
    }

    @Test func theBackstopClosesTheBrowserAndItsHelpers() {
        #expect(backstopCloses(chrome + "/Contents/MacOS/Google Chrome"))
        #expect(backstopCloses(chrome + "/Contents/Frameworks/Google Chrome Framework.framework/Versions/143.0.7499.41/Helpers/"
            + "Google Chrome Helper (Renderer).app/Contents/MacOS/Google Chrome Helper (Renderer)"))
        #expect(backstopCloses(chrome + "/Contents/Frameworks/Google Chrome Framework.framework/Versions/143.0.7499.41/Helpers/"
            + "chrome_crashpad_handler"))
        // Safari itself, though the system ships it on the cryptex volume: killing the agent mustn't keep it open.
        #expect(backstopCloses(safari + "/Contents/MacOS/Safari"))
    }

    @Test func theBackstopNeverClosesExtensionsOrSystemPartsOfABrowser() {
        // The process the owner's backstop closed as "blocked by Adult websites".
        #expect(!backstopCloses(safari + "/Contents/PlugIns/CacheDeleteExtension.appex/Contents/MacOS/CacheDeleteExtension"))
        // Anything else inside a browser the system ships, below its main executable.
        #expect(!backstopCloses(safari + "/Contents/XPCServices/com.apple.Safari.History.xpc/Contents/MacOS/com.apple.Safari.History"))
        #expect(!backstopCloses(safari + "/Contents/Helpers/Some Helper.app/Contents/MacOS/Some Helper"))
        // App extensions, XPC services and plug-ins inside any browser.
        #expect(!backstopCloses(chrome + "/Contents/PlugIns/Share.appex/Contents/MacOS/Share"))
        #expect(!backstopCloses(chrome + "/Contents/XPCServices/Updater.xpc/Contents/MacOS/Updater"))
        #expect(!backstopCloses(chrome + "/Contents/PlugIns/Search.plugin/Contents/MacOS/Search"))
        // The system's own folders stay protected as before.
        #expect(!backstopCloses("/System/Library/CoreServices/Safari.app/Contents/MacOS/Safari"))
    }

    @Test func aBrowserInsideAnotherBrowsersExtensionIsStillClosed() {
        // A browser copied into an extension of a browser: the extension spares it from the outer one only.
        let inner = chrome + "/Contents/PlugIns/x.appex/Google Chrome.app"
        #expect(backstopCloses(inner + "/Contents/MacOS/Google Chrome", ids: [inner: "com.google.Chrome"]))
        // The same inside a bundle of an app that only looks like a Gecko browser (an empty XUL file).
        let outer = "/Users/me/Outer.app"
        let nested = outer + "/Contents/PlugIns/Container.bundle/Google Chrome.app"
        #expect(backstopCloses(nested + "/Contents/MacOS/Google Chrome", ids: [nested: "com.google.Chrome"],
                               engines: [outer: .gecko]))
        // A browser by its engine alone, nested in another browser's XPC service.
        let fox = chrome + "/Contents/XPCServices/Updater.xpc/Fox.app"
        #expect(backstopCloses(fox + "/Contents/MacOS/fox", engines: [fox: .gecko]))
        // The extension itself, with no browser inside it, stays spared.
        #expect(!backstopCloses(chrome + "/Contents/PlugIns/x.appex/Contents/MacOS/x", ids: [inner: "com.google.Chrome"]))
    }

    @Test func theBrowserRuleReadsThePathBelowTheBrowser() {
        #expect(BrowserBackstop.closes(chrome + "/Contents/MacOS/Google Chrome", inBrowser: chrome))
        #expect(!BrowserBackstop.closes("/Applications/Other.app/Contents/MacOS/Other", inBrowser: chrome))
        #expect(!BrowserBackstop.closes(safari + "/Contents/MacOS/Nested/Safari", inBrowser: safari))
        // A folder named like an extension above the browser doesn't count.
        let odd = "/Users/me/Apps.bundle/Fox.app"
        #expect(BrowserBackstop.closes(odd + "/Contents/MacOS/fox", inBrowser: odd))
    }

    // MARK: The app's update line with an agent from before versions

    @Test func anUnversionedAgentThatReportedIsBehindOneThatHasntIsUnknown() throws {
        let app = ComponentVersion(version: "0.2.4", build: 6)
        let fresh = StatusReport(at: t0, blocks: [], daemonVersion: app, agentVersion: nil, agentReported: false)
        #expect(UpdateSkew(app: app, status: fresh) == nil)
        let old = StatusReport(at: t0, blocks: [], daemonVersion: app, agentVersion: nil, agentReported: true)
        let skew = try #require(UpdateSkew(app: app, status: old))
        #expect(skew.line(since: t0, now: t0) == "Finishing the update… (agent older → 0.2.4)")
        // A daemon that doesn't say whether the agent reported: unknown, as before.
        let quiet = StatusReport(at: t0, blocks: [], daemonVersion: app, agentVersion: nil)
        #expect(UpdateSkew(app: app, status: quiet) == nil)
        #expect(try DaemonWire.decode(StatusReport.self, from: DaemonWire.encode(old)) == old)
    }
}

/// SIGTERM ends the agent after one bounded report, whatever the daemon does.
@MainActor struct TerminationExitTests {
    final class Calls: @unchecked Sendable {
        var exits: [String] = []
        var flushes = 0
        var deadline: (@Sendable () -> Void)?
        var delay: TimeInterval?
        var reported: (@MainActor @Sendable (Bool) -> Void)?
    }

    func exit(_ calls: Calls) -> TerminationExit {
        TerminationExit(flush: { done in calls.flushes += 1; calls.reported = done },
                        after: { delay, work in calls.delay = delay; calls.deadline = work },
                        exit: { calls.exits.append($0) })
    }

    @Test func aReportThatGoesThroughEndsTheAgentAtOnce() {
        let calls = Calls()
        let termination = exit(calls)
        termination.terminate()
        #expect(calls.flushes == 1 && calls.delay == 2 && calls.exits.isEmpty)
        calls.reported?(true)
        #expect(calls.exits == ["SIGTERM: the use counted so far is reported: exiting"])
        // The deadline that fires later doesn't exit twice.
        calls.deadline?()
        #expect(calls.exits.count == 1)
    }

    @Test func aDaemonThatDoesntAnswerHoldsTheAgentTwoSecondsAtMost() {
        let calls = Calls()
        let termination = exit(calls)
        termination.terminate()
        // A second SIGTERM starts nothing new.
        termination.terminate()
        #expect(calls.flushes == 1)
        calls.deadline?()
        #expect(calls.exits == ["SIGTERM: no answer to the last report within 2 s: exiting"])
        calls.reported?(false)
        #expect(calls.exits.count == 1)
    }

    @Test func aRefusedReportStillEndsTheAgent() {
        let calls = Calls()
        exit(calls).terminate()
        calls.reported?(false)
        #expect(calls.exits == ["SIGTERM: the use counted so far couldn't be reported: exiting"])
    }
}
