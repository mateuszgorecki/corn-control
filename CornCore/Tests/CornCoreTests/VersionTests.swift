import Foundation
import Testing

@testable import CornCore

/// The versions the daemon and the agent report, and the app's line while they are behind it.
@Suite struct VersionTests {
    let v022 = ComponentVersion(version: "0.2.2", build: 4)
    let v023 = ComponentVersion(version: "0.2.3", build: 5)
    let t0 = Date(timeIntervalSince1970: 1_796_000_000)

    func status(daemon: ComponentVersion?, agent: ComponentVersion? = nil, wait: String? = nil) -> StatusReport {
        StatusReport(at: t0, blocks: [], daemonVersion: daemon, agentVersion: agent, updateWait: wait)
    }

    @Test func versionsComeFromTheInfoPlist() {
        #expect(ComponentVersion(info: ["CFBundleShortVersionString": "0.2.3", "CFBundleVersion": "5"]) == v023)
        #expect(ComponentVersion(info: ["CFBundleShortVersionString": "0.2.3"]) == nil)
        #expect(ComponentVersion(info: ["CFBundleShortVersionString": "0.2.3", "CFBundleVersion": "5.1"]) == nil)
        #expect(ComponentVersion(info: nil) == nil)
    }

    @Test func theBuildDecidesWhichIsOlder() {
        #expect(v022.isOlder(than: v023))
        #expect(!v023.isOlder(than: v022))
        #expect(!v023.isOlder(than: v023))
        // Same marketing version, a later build: still older.
        #expect(ComponentVersion(version: "0.2.3", build: 4).isOlder(than: v023))
    }

    @Test func nothingBehindNoLine() {
        #expect(UpdateSkew(app: v023, status: status(daemon: v023, agent: v023)) == nil)
        // A daemon newer than the app (the app not relaunched yet) is no update to finish.
        #expect(UpdateSkew(app: v022, status: status(daemon: v023, agent: v023)) == nil)
        // An app that doesn't know its own version can't tell.
        #expect(UpdateSkew(app: nil, status: status(daemon: nil)) == nil)
        // An agent that hasn't reported to this daemon is unknown, not behind (one that reported without a version
        // is: `UpdateSilenceTests`).
        #expect(UpdateSkew(app: v023, status: status(daemon: v023, agent: nil)) == nil)
    }

    @Test func anOlderDaemonIsFinishingTheUpdate() throws {
        let skew = try #require(UpdateSkew(app: v023, status: status(daemon: v022, agent: v023)))
        #expect(skew.line(since: t0, now: t0 + 5) == "Finishing the update… (daemon 0.2.2 → 0.2.3)")
        // A daemon from before versions reports none: it is behind.
        let old = try #require(UpdateSkew(app: v023, status: status(daemon: nil)))
        #expect(old.line(since: t0, now: t0) == "Finishing the update… (daemon older → 0.2.3)")
        // Builds are shown when the versions read the same.
        let rebuilt = try #require(UpdateSkew(app: v023, status: status(daemon: ComponentVersion(version: "0.2.3", build: 4))))
        #expect(rebuilt.line(since: t0, now: t0) == "Finishing the update… (daemon 0.2.3 (4) → 0.2.3 (5))")
        // Both behind.
        let both = try #require(UpdateSkew(app: v023, status: status(daemon: v022, agent: v022)))
        #expect(both.line(since: t0, now: t0) == "Finishing the update… (daemon 0.2.2 → 0.2.3, agent 0.2.2 → 0.2.3)")
    }

    @Test func pastTwoMinutesTheLineSaysWhy() throws {
        let staying = try #require(UpdateSkew(app: v023, status: status(daemon: v022, wait: "a migration is under way")))
        #expect(staying.line(since: t0, now: t0 + UpdateSkew.patience - 1) == "Finishing the update… (daemon 0.2.2 → 0.2.3)")
        #expect(staying.line(since: t0, now: t0 + UpdateSkew.patience)
            == "Finishing the update… (daemon 0.2.2 → 0.2.3) · staying for now: a migration is under way")
        let silent = try #require(UpdateSkew(app: v023, status: status(daemon: v022)))
        #expect(silent.line(since: t0, now: t0 + 300) == "Finishing the update… (daemon 0.2.2 → 0.2.3) · it hasn't switched yet")
        // Only the agent behind: the daemon's reason isn't the agent's.
        let agent = try #require(UpdateSkew(app: v023, status: status(daemon: v023, agent: v022, wait: "stale")))
        #expect(agent.line(since: t0, now: t0 + 300) == "Finishing the update… (agent 0.2.2 → 0.2.3) · it hasn't switched yet")
        let both = try #require(UpdateSkew(app: v023, status: status(daemon: v022, agent: v022)))
        #expect(both.line(since: t0, now: t0 + 300).hasSuffix(" · they haven't switched yet"))
    }

    @Test func oldAndNewPeersStillUnderstandEachOther() throws {
        // A status from a daemon before versions decodes without them.
        let old = try DaemonWire.decode(StatusReport.self, from: Data(
            #"{"at": 0, "blocks": [], "usageReportsMissing": false, "filters": []}"#.utf8))
        #expect(old.daemonVersion == nil && old.agentVersion == nil && old.updateWait == nil)
        // A new status round-trips.
        let new = status(daemon: v023, agent: v022, wait: "can't save the state")
        #expect(try DaemonWire.decode(StatusReport.self, from: DaemonWire.encode(new)) == new)
        // A usage report from an agent before versions has none; a new one keeps it.
        let report = try DaemonWire.decode(UsageReport.self, from: Data(#"{"seconds": [], "at": 0}"#.utf8))
        #expect(report.agent == nil)
        let versioned = UsageReport(seconds: [:], at: t0, agent: v023)
        #expect(try DaemonWire.decode(UsageReport.self, from: DaemonWire.encode(versioned)).agent == v023)
        // The nudge round-trips; the controller alone, which watches no file, refuses it harmlessly.
        #expect(try DaemonWire.decode(DaemonRequest.self, from: DaemonWire.encode(DaemonRequest.checkForUpdate)) == .checkForUpdate)
    }
}
