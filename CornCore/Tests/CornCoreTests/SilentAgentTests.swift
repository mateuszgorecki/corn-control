import Foundation
import Testing
@testable import CornCore

/// While the agent is silent, the daemon closes browsers for blocks DNS can't enforce, and the status
/// tells when the agent went silent and when the daemon was not running.
@Suite struct SilentAgentTests {
    let user: UInt32 = 501
    let ours = ProtectedProcesses(ownPID: 400,
                                  ownPaths: ProtectedProcesses.ownPaths(daemon: "/Applications/CornControl.app/Contents/MacOS/corn-controld"))
    let t0 = local(2026, 12, 1, 10, 0)

    // Synthetic bundles: a Gecko browser, a Chromium browser and its renderer helper, a browser recognized
    // only by the ID the agent reported, an Electron app, a mail client on Gecko and an ordinary app.
    let gecko = "/Applications/Fox.app/Contents/MacOS/fox"
    let chromium = "/Applications/Chrome-like.app/Contents/MacOS/Chrome-like"
    let renderer = "/Applications/Chrome-like.app/Contents/Frameworks/Chrome-like Framework.framework/Helpers/Chrome-like Helper (Renderer).app/Contents/MacOS/Chrome-like Helper (Renderer)"
    let webKit = "/Applications/Web.app/Contents/MacOS/Web"
    let electron = "/Applications/Chat.app/Contents/MacOS/Chat"
    let mail = "/Applications/Mail-like.app/Contents/MacOS/mail"
    let notes = "/Applications/Notes.app/Contents/MacOS/Notes"
    let bundleIDs = [
        "/Applications/Fox.app": "com.example.fox",
        "/Applications/Chrome-like.app": "com.example.chrome",
        "/Applications/Web.app": "com.example.web",
        "/Applications/Chat.app": "com.example.chat",
        "/Applications/Mail-like.app": "org.mozilla.thunderbird",
        "/Applications/Notes.app": "com.example.notes",
    ]
    let engines: [String: BrowserEngine] = [
        "/Applications/Fox.app": .gecko,
        "/Applications/Chrome-like.app": .chromium,
        "/Applications/Mail-like.app": .gecko,
    ]
    func bundleID(_ path: String) -> String? { bundleIDs[path] }
    func engine(_ path: String) -> BrowserEngine? { engines[path] }

    var processes: [ProcessEntry] {
        [gecko, chromium, renderer, webKit, electron, mail, notes].enumerated().map {
            ProcessEntry(pid: Int32(10 + $0.offset), uid: user, path: $0.element)
        }
    }

    let paths = Block(name: "Shorts", web: ["video.example/shorts"])
    let exception = Block(name: "Video", web: ["video.example"], exceptions: ["video.example/learn"])
    let domainOnly = Block(name: "Social", web: ["social.example"])

    func controller(_ blocks: [Block], reported: [String]? = ["com.example.web"]) -> DaemonController {
        var c = DaemonController(state: DaemonState(configuration: Configuration(blocks: blocks)),
                                 engine: LockEngine(clock: warsaw), lastUsageReport: t0)
        _ = c.handle(.reportUsage(UsageReport(seconds: [:], at: t0, browsers: reported)), at: t0)
        return c
    }

    /// The pids the backstop signals at `now`.
    func closed(_ c: DaemonController, _ backstop: inout ProcessBackstop, at now: Date,
                processes: [ProcessEntry]? = nil) -> Set<Int32> {
        Set(backstop.step(processes: processes ?? self.processes, policy: c.policy(at: now), browsers: c.browserBackstop(at: now),
                          bundleID: bundleID, engine: engine, at: now).map(\.process.pid))
    }

    let browserPIDs: Set<Int32> = [10, 11, 12, 13]

    // MARK: When browsers are closed

    @Test func browsersAreClosedOnlyWhenTheAgentIsSilentAndAPathOrExceptionRuleIsActive() {
        let silent = t0 + Metering.silenceLimit + 1
        for block in [paths, exception] {
            let c = controller([block])
            var backstop = ProcessBackstop(protected: ours)
            #expect(closed(c, &backstop, at: t0 + Metering.silenceLimit).isEmpty, "\(block.name): agent not silent yet")
            #expect(closed(c, &backstop, at: silent) == browserPIDs, "\(block.name)")
            #expect(c.status(at: silent).browsersClosed)
        }
        // Rules DNS enforces on its own, a disabled block and a block outside its schedule close nothing.
        var disabled = paths
        disabled.enabled = false
        let later = Block(name: "Evening", mode: .scheduled, web: ["video.example/shorts"],
                          segments: [Segment(start: 20 * 60, end: 22 * 60)])
        for blocks in [[domainOnly], [disabled], [later], []] {
            let c = controller(blocks)
            var backstop = ProcessBackstop(protected: ours)
            #expect(closed(c, &backstop, at: silent).isEmpty, "\(blocks.map(\.name))")
            #expect(c.browserBackstop(at: silent) == nil)
            #expect(!c.status(at: silent).browsersClosed)
        }
        // App rules still close their apps alone.
        let notesBlock = Block(name: "Notes", web: ["social.example"], apps: [.bundle(id: "com.example.notes", path: "")])
        var backstop = ProcessBackstop(protected: ours)
        #expect(closed(controller([notesBlock]), &backstop, at: silent) == [16])
    }

    @Test func nothingIsClosedWhileReportsArrive() {
        var c = controller([paths, exception])
        var backstop = ProcessBackstop(protected: ours)
        // Reports every 5 s for ten minutes: nothing is closed, at any moment in between.
        var now = t0
        while now < t0 + 600 {
            now += 5
            _ = c.handle(.reportUsage(UsageReport(seconds: [:], at: now)), at: now)
            for at in [now, now + 2.5, now + 4.9] {
                #expect(closed(c, &backstop, at: at).isEmpty)
                #expect(c.agentSilentSince(at: at) == nil)
            }
        }
        // Silent: closed; reports resume: left alone again.
        let silent = now + Metering.silenceLimit + 1
        #expect(closed(c, &backstop, at: silent) == browserPIDs)
        _ = c.handle(.reportUsage(UsageReport(seconds: [:], at: silent + 1)), at: silent + 1)
        #expect(closed(c, &backstop, at: silent + 2).isEmpty)
        #expect(!c.status(at: silent + 2).browsersClosed)
    }

    @Test func browsersComeFromTheEngineOrTheReportedIDs() {
        let silent = t0 + Metering.silenceLimit + 1
        // Without the agent's list, a browser without a known engine is not recognized.
        var backstop = ProcessBackstop(protected: ours)
        #expect(closed(controller([paths], reported: nil), &backstop, at: silent) == [10, 11, 12])
        // A report without a list keeps the last one.
        var c = controller([paths])
        _ = c.handle(.reportUsage(UsageReport(seconds: [:], at: t0 + 5)), at: t0 + 5)
        #expect(c.reportedBrowsers == ["com.example.web"])
        // A bare executable is never a browser, even with a reported name.
        let browsers = BrowserBackstop(agentSilent: true, policy: c.policy(at: silent), reportedIDs: ["fox"])
        let bare = ProcessEntry(pid: 30, uid: user, path: "/opt/tools/fox")
        #expect(ProcessBackstop(protected: ours).block(for: bare, policy: c.policy(at: silent), browsers: browsers,
                                                       bundleID: { _ in "fox" }, engine: { _ in .gecko }) == nil)
    }

    @Test func protectedProcessesAreNeverClosed() {
        let c = controller([paths])
        let silent = t0 + Metering.silenceLimit + 1
        // Our own app and agent, the daemon itself, system processes and system accounts, even when they
        // look like a browser (engine or reported ID).
        let protected = [
            ProcessEntry(pid: 50, uid: user, path: "/Applications/CornControl.app/Contents/MacOS/CornControl"),
            ProcessEntry(pid: 51, uid: user, path: "/Applications/CornControl.app/Contents/Library/LoginItems/CornControlAgent.app/Contents/MacOS/CornControlAgent"),
            ProcessEntry(pid: 400, uid: 0, path: "/Applications/Fox.app/Contents/MacOS/fox"),
            ProcessEntry(pid: 52, uid: user, path: "/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder"),
            ProcessEntry(pid: 53, uid: 0, path: gecko),
            ProcessEntry(pid: 54, uid: user, euid: 0, path: gecko),
            ProcessEntry(pid: 1, uid: user, path: gecko),
        ]
        let everything: [String: BrowserEngine] = [
            "/Applications/CornControl.app": .chromium,
            "/Applications/CornControl.app/Contents/Library/LoginItems/CornControlAgent.app": .chromium,
            "/System/Library/CoreServices/Finder.app": .gecko,
            "/Applications/Fox.app": .gecko,
        ]
        let browsers = c.browserBackstop(at: silent)
        #expect(browsers != nil)
        var backstop = ProcessBackstop(protected: ours)
        let actions = backstop.step(processes: protected, policy: c.policy(at: silent), browsers: browsers,
                                    bundleID: { _ in "com.example.web" }, engine: { everything[$0] }, at: silent)
        #expect(actions.isEmpty)
        // A team-signed build spares only our signature; the dev daemon only another user's processes.
        let signed = ProcessBackstop(protected: ProtectedProcesses(ownPID: 400, ownPaths: []), signedByUs: { $0.pid == 10 })
        #expect(signed.block(for: processes[0], policy: c.policy(at: silent), browsers: browsers,
                             bundleID: bundleID, engine: engine) == nil)
        let dev = ProcessBackstop(protected: ProtectedProcesses(ownPID: 400, ownPaths: [], onlyUID: 502))
        #expect(dev.block(for: processes[0], policy: c.policy(at: silent), browsers: browsers,
                          bundleID: bundleID, engine: engine) == nil)
        // Apps on a browser engine that are not browsers (the built-in list) are left alone too.
        var all = ProcessBackstop(protected: ours)
        #expect(!closed(c, &all, at: silent).contains(15))
    }

    @Test func anAppTheUserMarkedAsNotABrowserIsNeverClosed() {
        let silent = t0 + Metering.silenceLimit + 1
        // One app recognized by its engine, one by the ID the agent reported; case doesn't matter.
        var c = DaemonController(state: DaemonState(configuration: Configuration(blocks: [paths],
                                                                                 notBrowsers: ["COM.example.Fox", "com.example.web"])),
                                 engine: LockEngine(clock: warsaw), lastUsageReport: t0)
        _ = c.handle(.reportUsage(UsageReport(seconds: [:], at: t0, browsers: ["com.example.web", "com.example.fox"])), at: t0)
        var backstop = ProcessBackstop(protected: ours)
        #expect(c.browserBackstop(at: silent) != nil)
        #expect(closed(c, &backstop, at: silent) == [11, 12])
        // Still spared on the SIGKILL pass and at confirmation.
        #expect(closed(c, &backstop, at: silent + 5) == [11, 12])
        let fox = processes[0]
        #expect(!backstop.confirm(.kill(fox, block: paths.name), current: fox, policy: c.policy(at: silent),
                                  browsers: c.browserBackstop(at: silent), bundleID: bundleID, engine: engine))
        // Taking the app off the list closes it again.
        let configuration = Configuration(blocks: c.state.configuration.blocks)
        _ = c.handle(.importConfiguration(configuration), at: silent)
        #expect(c.state.configuration.notBrowsers.isEmpty)
        var again = ProcessBackstop(protected: ours)
        #expect(closed(c, &again, at: silent + 10) == browserPIDs)
    }

    @Test func markingAnAppAsNotABrowserNeedsEveryLockedBlockUnlocked() {
        let locked = Block(name: "Shorts", web: ["video.example/shorts"], lock: .delay(minutes: 30))
        let open = Block(name: "Social", web: ["social.example"])
        var c = DaemonController(state: DaemonState(configuration: Configuration(blocks: [locked, open],
                                                                                 notBrowsers: ["com.example.web"])),
                                 engine: LockEngine(clock: warsaw), lastUsageReport: t0)
        // Adding an entry (in any case) loosens the locked block; the open one doesn't stand in the way.
        var more = c.state.configuration
        more.notBrowsers = ["com.example.web", "com.example.fox"]
        guard case let .refused(message) = c.handle(.importConfiguration(more), at: t0) else {
            Issue.record("adding a not-a-browser entry under a lock was not refused")
            return
        }
        #expect(message.contains("Shorts") && !message.contains("Social"))
        #expect(c.state.configuration.notBrowsers == ["com.example.web"])
        // The same entry in another case, or one taken off, tightens or keeps: allowed under the lock.
        more.notBrowsers = ["COM.EXAMPLE.WEB"]
        #expect(c.handle(.importConfiguration(more), at: t0) == .done("imported 2 blocks"))
        more.notBrowsers = []
        #expect(c.handle(.importConfiguration(more), at: t0) == .done("imported 2 blocks"))
        // Without a locked block it is allowed.
        var unlocked = Configuration(blocks: [open], notBrowsers: ["com.example.fox"])
        var free = DaemonController(state: DaemonState(configuration: Configuration(blocks: [open])),
                                    engine: LockEngine(clock: warsaw), lastUsageReport: t0)
        #expect(free.handle(.importConfiguration(unlocked), at: t0) == .done("imported 1 block"))
        #expect(free.state.configuration.notBrowsers == ["com.example.fox"])
        // An empty entry is refused.
        unlocked.notBrowsers = [" "]
        #expect(unlocked.problems == ["the not-a-browser list has an empty bundle ID"])
    }

    @Test func theNotABrowserListIsOptionalOnDisk() throws {
        // A configuration without the list decodes with none and is written without it.
        let old = try JSONDecoder().decode(Configuration.self, from: Data(#"{"version": 1, "blocks": []}"#.utf8))
        #expect(old.notBrowsers.isEmpty)
        #expect(try !String(decoding: JSONEncoder().encode(old), as: UTF8.self).contains("notBrowsers"))
        let marked = Configuration(notBrowsers: ["com.example.notes"])
        #expect(try JSONDecoder().decode(Configuration.self, from: JSONEncoder().encode(marked)) == marked)
    }

    @Test func atMost500ReportedBrowsersAreKept() {
        let ids = (0..<600).map { String(format: "com.example.app%03d", $0) }
        let c = controller([paths], reported: ids)
        #expect(c.reportedBrowsers == Set(ids.prefix(DaemonController.maxBrowsers)))
        #expect(DaemonController.maxBrowsers == 500)
        // The same cap applies to the list a heartbeat carries across a restart.
        let restarted = DaemonController(heartbeat: Heartbeat(at: t0, browsers: ids))
        #expect(restarted.reportedBrowsers.count == 500)
        #expect(restarted.heartbeat(at: t0).browsers.count == 500)
    }

    // MARK: Status across a restart

    @Test func theOutageGapIsRecordedAcrossARestart() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("corn-silent-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = Store(directory: dir)
        // First run: the agent reports at 10:00:05, then goes silent; the last heartbeat is at 10:02.
        var first = DaemonController(state: DaemonState(configuration: Configuration(blocks: [paths])),
                                     engine: LockEngine(clock: warsaw), lastUsageReport: t0,
                                     heartbeat: Heartbeat.started(at: t0, saved: store.loadHeartbeat()))
        #expect(first.outages.isEmpty)
        _ = first.handle(.reportUsage(UsageReport(seconds: [:], at: t0 + 5, browsers: ["com.example.web"])), at: t0 + 5)
        try store.saveHeartbeat(first.heartbeat(at: t0 + 120))
        #expect(first.status(at: t0 + 120).agentSilentSince == t0 + 5)

        // Not running for 13 minutes, then started again at 10:15.
        let restart = t0 + 900
        let beat = Heartbeat.started(at: restart, saved: store.loadHeartbeat())
        try store.saveHeartbeat(beat)
        let second = DaemonController(state: DaemonState(configuration: Configuration(blocks: [paths])),
                                      engine: LockEngine(clock: warsaw), lastUsageReport: restart, heartbeat: beat)
        let outage = DaemonOutage(from: t0 + 120, to: restart)
        #expect(second.outages == [outage])
        let status = second.status(at: restart + Metering.silenceLimit + 1)
        #expect(status.outages == [outage])
        // The agent's silence still dates from its last report before the restart, and its browsers are known.
        #expect(status.agentSilentSince == t0 + 5)
        #expect(status.browsersClosed)
        #expect(second.reportedBrowsers == ["com.example.web"])
        #expect(status.silenceLines.count == 2)
        #expect(status.silenceLines[1].hasPrefix("the daemon was not running from "))
        // The status survives the wire.
        #expect(try DaemonWire.decode(StatusReport.self, from: DaemonWire.encode(status)) == status)

        // A quick restart (KeepAlive) is no outage; the record survives it.
        let quick = Heartbeat.started(at: restart + 20, saved: beat)
        #expect(quick.outages == [outage])
        // A heartbeat from the future (the clock went back) adds none.
        #expect(Heartbeat.started(at: t0, saved: beat).outages == [outage])
        // Only the latest outages are kept.
        var many = beat
        for i in 1...(Heartbeat.kept + 3) { many = Heartbeat.started(at: restart + Double(i) * 3600, saved: many) }
        #expect(many.outages.count == Heartbeat.kept)
        #expect(many.outages.last?.to == restart + Double(Heartbeat.kept + 3) * 3600)
    }

    @Test func olderMessagesStillDecode() throws {
        // An agent that doesn't name browsers, a daemon that reports no silence or outages.
        let report = try DaemonWire.decode(UsageReport.self, from: Data(#"{"seconds": [], "at": 0}"#.utf8))
        #expect(report.browsers == nil)
        let status = try DaemonWire.decode(StatusReport.self, from: Data(#"{"at": 0, "blocks": [], "usageReportsMissing": true, "filters": []}"#.utf8))
        #expect(status.agentSilentSince == nil && !status.browsersClosed && status.outages.isEmpty)
        #expect(Store(directory: URL(fileURLWithPath: "/nonexistent-corn")).loadHeartbeat() == nil)
    }

    // MARK: Engines on disk

    @Test func enginesAreReadFromTheBundleOnDisk() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("corn-engines-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fm = FileManager.default
        func make(_ path: String) throws {
            let url = dir.appendingPathComponent(path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            fm.createFile(atPath: url.path, contents: Data())
        }
        try make("Fox.app/Contents/MacOS/XUL")
        try make("Chrome-like.app/Contents/Frameworks/C Framework.framework/Versions/1/Helpers/C Helper (Renderer).app/x")
        try fm.createSymbolicLink(atPath: dir.appendingPathComponent("Chrome-like.app/Contents/Frameworks/C Framework.framework/Versions/Current").path,
                                  withDestinationPath: "1")
        try make("Chat.app/Contents/Frameworks/Electron Framework.framework/Helpers/Chat Helper (Renderer).app/x")
        try make("Notes.app/Contents/MacOS/Notes")
        var reader = BrowserEngineReader()
        #expect(reader.engine(of: dir.appendingPathComponent("Fox.app").path) == .gecko)
        #expect(reader.engine(of: dir.appendingPathComponent("Chrome-like.app").path) == .chromium)
        #expect(reader.engine(of: dir.appendingPathComponent("Chat.app").path) == nil)
        let notes = dir.appendingPathComponent("Notes.app").path
        #expect(reader.engine(of: notes) == nil)
        // An engine added later is seen: the folder changed.
        try make("Notes.app/Contents/MacOS/XUL")
        #expect(reader.engine(of: notes) == .gecko)
    }
}
