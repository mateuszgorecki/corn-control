import Foundation
import Testing
@testable import CornCore

@Suite struct BackstopTests {
    let user: UInt32 = 501
    let ours = ProtectedProcesses(ownPID: 400, ownPath: "/Applications/CornControl.app/Contents/MacOS/corn-controld",
                                  bundleIDPrefix: "pl.example.corn")
    let bundleIDs = [
        "/System/Applications/Calculator.app": "com.example.calculator",
        "/Applications/Game.app": "com.example.game",
        "/Applications/Game.app/Contents/Helpers/Game Helper.app": "com.example.game.helper",
        "/Applications/CornControl.app": "pl.example.corn",
        "/Applications/CornControl.app/Contents/Library/LoginItems/CornControlAgent.app": "pl.example.corn.agent",
        "/Users/someone/Build/CornControlAgent.app": "pl.example.corn.agent",
    ]
    func bundleID(_ path: String) -> String? { bundleIDs[path] }

    func entry(_ pid: Int32, _ path: String, uid: UInt32 = 501) -> ProcessEntry {
        ProcessEntry(pid: pid, uid: uid, path: path)
    }

    let calculator = "/System/Applications/Calculator.app/Contents/MacOS/Calculator"
    let gameHelper = "/Applications/Game.app/Contents/Helpers/Game Helper.app/Contents/MacOS/Game Helper"

    func policy(_ blocks: [Block], at date: Date = local(2026, 12, 1, 10, 0), usage: UsageLedger = [:],
                suspended: Bool = false) -> EffectivePolicy {
        EffectivePolicy(configuration: Configuration(blocks: blocks), at: date, usage: usage,
                        allowancesSuspended: suspended, clock: warsaw)
    }

    // MARK: Matching

    @Test func bundlePathsAreOutermostFirst() {
        #expect(entry(1, gameHelper).bundlePaths == ["/Applications/Game.app", "/Applications/Game.app/Contents/Helpers/Game Helper.app"])
        #expect(entry(1, "/opt/tools/bin/game").bundlePaths.isEmpty)
        let ids = entry(1, gameHelper).identities(bundleID: bundleID)
        #expect(ids.map(\.bundleID) == ["com.example.game", "com.example.game.helper"])
        #expect(ids.allSatisfy { $0.executablePath == gameHelper })
        #expect(entry(1, "/opt/tools/bin/game").identities(bundleID: bundleID)
            == [AppIdentity(bundleID: nil, path: "/opt/tools/bin/game", executablePath: "/opt/tools/bin/game")])
    }

    @Test func matchesBundleBinaryAndFolderRules() {
        let backstop = ProcessBackstop(protected: ours)
        let byID = policy([Block(name: "Calc", apps: [.bundle(id: "com.example.calculator", path: "")])])
        #expect(backstop.block(for: entry(10, calculator), policy: byID, bundleID: bundleID)?.name == "Calc")
        // The bundle path matches even when the bundle ID can't be read.
        let byPath = policy([Block(name: "Calc", apps: [.bundle(id: "x.y", path: "/System/Applications/Calculator.app")])])
        #expect(backstop.block(for: entry(10, calculator), policy: byPath, bundleID: { _ in nil })?.name == "Calc")
        // A rule for an app catches its helpers too.
        let game = policy([Block(name: "Games", apps: [.bundle(id: "com.example.game", path: "")])])
        #expect(backstop.block(for: entry(11, gameHelper), policy: game, bundleID: bundleID)?.name == "Games")
        let binary = policy([Block(name: "Tool", apps: [.binary(path: "/opt/tools/bin/game")])])
        #expect(backstop.block(for: entry(12, "/opt/tools/bin/game"), policy: binary, bundleID: bundleID)?.name == "Tool")
        #expect(backstop.block(for: entry(13, "/opt/tools/bin/other"), policy: binary, bundleID: bundleID) == nil)
        let folder = policy([Block(name: "Opt", apps: [.folder(path: "/opt/tools")])])
        #expect(backstop.block(for: entry(14, "/opt/tools/bin/other"), policy: folder, bundleID: bundleID)?.name == "Opt")
        #expect(backstop.block(for: entry(15, calculator), policy: folder, bundleID: bundleID) == nil)
        // `/usr/local` is the user's, not the system's.
        let local = policy([Block(name: "Local", apps: [.binary(path: "/usr/local/bin/game")])])
        #expect(backstop.block(for: entry(16, "/usr/local/bin/game"), policy: local, bundleID: bundleID)?.name == "Local")
    }

    // MARK: Never kill

    @Test func neverClosesSystemProcesses() {
        let backstop = ProcessBackstop(protected: ours)
        let everything = policy([Block(name: "All", apps: [.folder(path: "/")])])
        let system = [
            entry(0, "/kernel"), entry(1, "/sbin/launchd"),
            entry(20, "/Applications/Game.app/Contents/MacOS/Game", uid: 0),   // root
            entry(21, "/Applications/Game.app/Contents/MacOS/Game", uid: 88),  // a `_` service account
            entry(22, "/Applications/Game.app/Contents/MacOS/Game", uid: UInt32(bitPattern: -2)),  // nobody
            entry(23, "/usr/libexec/sharingd"), entry(24, "/usr/sbin/cfprefsd"), entry(25, "/bin/zsh"),
            entry(26, "/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder"),
            entry(27, "/System/Library/CoreServices/Dock.app/Contents/MacOS/Dock"),
            entry(28, "/System/Volumes/Preboot/Cryptexes/OS/System/Library/Frameworks/X.framework/x"),
            entry(29, "/Library/Apple/System/Library/CoreServices/XProtect.app/Contents/MacOS/XProtect"),
        ]
        for p in system {
            #expect(ProtectedProcesses.isSystem(p), "\(p.path) uid \(p.uid)")
            #expect(backstop.block(for: p, policy: everything, bundleID: bundleID) == nil, "\(p.path)")
        }
        // Apps the system ships outside its own folders can be blocked.
        #expect(!ProtectedProcesses.isSystem(entry(30, calculator)))
        #expect(backstop.block(for: entry(30, calculator), policy: everything, bundleID: bundleID)?.name == "All")
    }

    @Test func neverClosesTheDaemonTheAgentOrTheApp() {
        let backstop = ProcessBackstop(protected: ours)
        let everything = policy([Block(name: "All", apps: [.folder(path: "/")]),
                                 Block(name: "Ours", apps: [.bundle(id: "pl.example.corn.agent", path: ""),
                                                            .bundle(id: "pl.example.corn", path: "")])])
        let own = [
            entry(400, "/somewhere/else/corn-controld"),  // own pid
            entry(401, "/Applications/CornControl.app/Contents/MacOS/corn-controld"),  // own path, another pid
            entry(402, "/Applications/CornControl.app/Contents/MacOS/CornControl"),
            entry(403, "/Applications/CornControl.app/Contents/Library/LoginItems/CornControlAgent.app/Contents/MacOS/CornControlAgent"),
            entry(404, "/Users/someone/Build/CornControlAgent.app/Contents/MacOS/CornControlAgent"),  // a dev agent
        ]
        for p in own {
            #expect(backstop.block(for: p, policy: everything, bundleID: bundleID) == nil, "\(p.path)")
        }
        // An unrelated ID that only starts with the same letters is not ours.
        #expect(!ours.isOwn(bundleID: "pl.example.cornfield"))
        #expect(ours.isOwn(bundleID: "PL.example.corn.Agent"))
    }

    @Test func devDaemonClosesOnlyItsUsersProcesses() {
        var dev = ours
        dev.onlyUID = 502
        let backstop = ProcessBackstop(protected: dev)
        let calc = policy([Block(name: "Calc", apps: [.bundle(id: "com.example.calculator", path: "")])])
        #expect(backstop.block(for: entry(10, calculator, uid: 501), policy: calc, bundleID: bundleID) == nil)
        #expect(backstop.block(for: entry(11, calculator, uid: 502), policy: calc, bundleID: bundleID)?.name == "Calc")
    }

    // MARK: Signals

    @Test func terminatesThenKillsAfterTheGracePeriod() {
        var backstop = ProcessBackstop(protected: ours, grace: 3)
        let calc = policy([Block(name: "Calc", apps: [.bundle(id: "com.example.calculator", path: "")])])
        let t0 = local(2026, 12, 1, 10, 0)
        let procs = [entry(10, calculator), entry(11, "/Applications/Notes.app/Contents/MacOS/Notes")]
        #expect(backstop.step(processes: procs, policy: calc, bundleID: bundleID, at: t0)
            == [.terminate(pid: 10, path: calculator, block: "Calc")])
        #expect(backstop.step(processes: procs, policy: calc, bundleID: bundleID, at: t0 + 2).isEmpty)
        #expect(backstop.step(processes: procs, policy: calc, bundleID: bundleID, at: t0 + 3)
            == [.kill(pid: 10, path: calculator, block: "Calc")])
        #expect(backstop.step(processes: procs, policy: calc, bundleID: bundleID, at: t0 + 4).isEmpty)
        #expect(backstop.step(processes: procs, policy: calc, bundleID: bundleID, at: t0 + 6)
            == [.kill(pid: 10, path: calculator, block: "Calc")])
        // Gone, then relaunched with the same pid: a new process, asked politely first.
        #expect(backstop.step(processes: [], policy: calc, bundleID: bundleID, at: t0 + 7).isEmpty)
        #expect(backstop.step(processes: procs, policy: calc, bundleID: bundleID, at: t0 + 8)
            == [.terminate(pid: 10, path: calculator, block: "Calc")])
        // A reused pid with another executable is another process too.
        let reused = ProcessEntry(pid: 10, uid: user, path: "/System/Applications/Calculator.app/Contents/MacOS/Other")
        #expect(backstop.step(processes: [reused], policy: calc, bundleID: bundleID, at: t0 + 9)
            == [.terminate(pid: 10, path: reused.path, block: "Calc")])
        // A clock that went back doesn't postpone the SIGKILL.
        #expect(backstop.step(processes: [reused], policy: calc, bundleID: bundleID, at: t0 - 60)
            == [.kill(pid: 10, path: reused.path, block: "Calc")])
    }

    @Test func forgetsAProcessThatIsNoLongerBlocked() {
        var backstop = ProcessBackstop(protected: ours, grace: 3)
        let block = Block(name: "Calc", apps: [.bundle(id: "com.example.calculator", path: "")])
        var disabled = block
        disabled.enabled = false
        let t0 = local(2026, 12, 1, 10, 0)
        let procs = [entry(10, calculator)]
        #expect(backstop.step(processes: procs, policy: policy([block]), bundleID: bundleID, at: t0).count == 1)
        #expect(backstop.step(processes: procs, policy: policy([disabled]), bundleID: bundleID, at: t0 + 5).isEmpty)
        #expect(backstop.step(processes: procs, policy: policy([block]), bundleID: bundleID, at: t0 + 6)
            == [.terminate(pid: 10, path: calculator, block: "Calc")])
    }

    /// The backstop follows the daemon's policy: an allowance with time left keeps the app open, the same
    /// allowance closes it once the agent has been silent for `Metering.silenceLimit`.
    @Test func allowanceKeepsTheAppUntilTheAgentGoesSilent() {
        let calc = Block(name: "Calc", apps: [.bundle(id: "com.example.calculator", path: "")],
                         continuousBreak: .allowance(minutes: 30, reset: .day))
        let start = local(2026, 12, 1, 10, 0)
        let controller = DaemonController(state: DaemonState(configuration: Configuration(blocks: [calc])),
                                          engine: LockEngine(clock: warsaw), lastUsageReport: start)
        var backstop = ProcessBackstop(protected: ours)
        let procs = [entry(10, calculator)]
        let early = start + Metering.silenceLimit - 1
        #expect(backstop.step(processes: procs, policy: controller.policy(at: early), bundleID: bundleID, at: early).isEmpty)
        let late = start + Metering.silenceLimit + 1
        #expect(backstop.step(processes: procs, policy: controller.policy(at: late), bundleID: bundleID, at: late)
            == [.terminate(pid: 10, path: calculator, block: "Calc")])
    }

    @Test func listsProcessesOnlyWhenABlockingBlockHasAppRules() {
        let web = Block(name: "Web", web: ["video.example"])
        let metered = Block(name: "Calc", apps: [.bundle(id: "com.example.calculator", path: "")],
                            continuousBreak: .allowance(minutes: 30, reset: .day))
        #expect(!policy([web]).hasBlockingAppRules)
        #expect(!policy([metered]).hasBlockingAppRules)
        #expect(policy([metered], suspended: true).hasBlockingAppRules)
    }
}
