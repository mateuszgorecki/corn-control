import Foundation
import Testing
@testable import CornCore

@Suite struct BackstopTests {
    let user: UInt32 = 501
    let ours = ProtectedProcesses(ownPID: 400,
                                  ownPaths: ProtectedProcesses.ownPaths(daemon: "/Applications/CornControl.app/Contents/MacOS/corn-controld"))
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
        // System folder names elsewhere are not the system's: a home folder can't claim them.
        for path in ["/Users/someone/System/Library/Game.app/Contents/MacOS/Game",
                     "/Users/someone/System/iOSSupport/Game.app/Contents/MacOS/Game",
                     "/Applications/x/usr/bin/game", "/System/Volumes/Data/Users/someone/Game.app/Contents/MacOS/Game",
                     "/System/Library/../../Users/someone/Game.app/Contents/MacOS/Game"] {
            #expect(!ProtectedProcesses.isSystem(entry(31, path)), "\(path)")
            #expect(backstop.block(for: entry(31, path), policy: everything, bundleID: bundleID)?.name == "All", "\(path)")
        }
        // A setuid-root executable started by the user runs as root: never closed.
        let setuid = ProcessEntry(pid: 32, uid: 501, euid: 0, path: "/opt/tools/bin/helper")
        #expect(ProtectedProcesses.isSystem(setuid))
        #expect(backstop.block(for: setuid, policy: everything, bundleID: bundleID) == nil)
        #expect(ProtectedProcesses.isSystem(ProcessEntry(pid: 33, uid: 0, euid: 501, path: "/opt/tools/bin/helper")))
        // Apps the system ships outside its own folders can be blocked.
        #expect(!ProtectedProcesses.isSystem(entry(30, calculator)))
        #expect(backstop.block(for: entry(30, calculator), policy: everything, bundleID: bundleID)?.name == "All")
    }

    /// The executables of a dev build, which is ad-hoc signed, are spared by their exact paths.
    @Test func devBuildSparesItsOwnExecutablesByPath() {
        let everything = policy([Block(name: "All", apps: [.folder(path: "/")])])
        let installed = ProcessBackstop.forDaemon("/Applications/CornControl.app/Contents/MacOS/corn-controld", pid: 400,
                                                  signedByUs: nil)
        let own = [
            entry(400, "/somewhere/else/corn-controld"),  // own pid
            entry(401, "/Applications/CornControl.app/Contents/MacOS/corn-controld"),  // own path, another pid
            entry(402, "/Applications/CornControl.app/Contents/MacOS/CornControl"),
            entry(403, "/Applications/CornControl.app/Contents/Library/LoginItems/CornControlAgent.app/Contents/MacOS/CornControlAgent"),
            entry(404, "/Applications/CornControl.app/Contents/MacOS/cornctl"),
            entry(405, "/Applications/CornControl.app/Contents/Helpers/cornctl"),
        ]
        for p in own {
            #expect(installed.block(for: p, policy: everything, bundleID: bundleID) == nil, "\(p.path)")
        }
        // A dev daemon protects the app built next to it and, built in the checkout, `cornctl` from `swift build`.
        let checkout = "/Users/someone/corn-control"
        let dev = ProcessBackstop.forDaemon(checkout + "/.build/xcode/Build/Products/Debug/corn-controld", pid: 400,
                                            signedByUs: nil)
        for path in [
            checkout + "/.build/xcode/Build/Products/Debug/CornControl.app/Contents/Library/LoginItems/CornControlAgent.app/Contents/MacOS/CornControlAgent",
            checkout + "/CornCore/.build/debug/cornctl",
            checkout + "/CornCore/.build/release/cornctl",
        ] {
            #expect(dev.block(for: entry(410, path), policy: everything, bundleID: bundleID) == nil, "\(path)")
        }
        #expect(dev.block(for: entry(411, checkout + "/CornCore/.build/debug/other"), policy: everything, bundleID: bundleID)?.name == "All")
        #expect(ProtectedProcesses.ownPaths(daemon: "/Users/someone/Build/Debug/corn-controld")
            .allSatisfy { !$0.contains("CornCore/.build") })
    }

    /// In a team-signed build only our team's signature on the running executable spares it (and the daemon's
    /// own pid): a foreign executable put at a path inside the install is closed like any other.
    @Test func teamSignedBuildSparesOnlyOurSignature() {
        let everything = policy([Block(name: "All", apps: [.folder(path: "/")])])
        let apps = policy([Block(name: "Apps", apps: [.folder(path: "/Applications")])])
        let signed: Set<Int32> = [401, 402, 403, 404, 406]
        let backstop = ProcessBackstop.forDaemon("/Applications/CornControl.app/Contents/MacOS/corn-controld", pid: 400,
                                                 signedByUs: { signed.contains($0.pid) })
        #expect(backstop.protected.ownPaths.isEmpty)
        let ours = [
            entry(400, "/Applications/CornControl.app/Contents/MacOS/corn-controld"),  // own pid
            entry(401, "/Applications/CornControl.app/Contents/MacOS/corn-controld"),
            entry(402, "/Applications/CornControl.app/Contents/MacOS/CornControl"),
            entry(403, "/Applications/CornControl.app/Contents/Library/LoginItems/CornControlAgent.app/Contents/MacOS/CornControlAgent"),
            entry(404, "/Applications/CornControl.app/Contents/Helpers/cornctl"),
            entry(406, "/Users/someone/Tools/cornctl"),  // ours wherever it lives
        ]
        for p in ours {
            #expect(backstop.block(for: p, policy: everything, bundleID: bundleID) == nil, "\(p.path)")
        }
        // Foreign executables at our paths: not signed by us, so a matching rule closes them.
        for path in [
            "/Applications/CornControl.app/Contents/Helpers/cornctl",
            "/Applications/CornControl.app/Contents/MacOS/cornctl",
            "/Applications/CornControl.app/Contents/MacOS/corn-controld",
            "/Applications/CornControl.app/Contents/Library/LoginItems/CornControlAgent.app/Contents/MacOS/CornControlAgent",
        ] {
            #expect(backstop.block(for: entry(420, path), policy: apps, bundleID: bundleID)?.name == "Apps", "\(path)")
        }
        #expect(backstop.block(for: entry(407, "/Users/someone/Tools/cornctl"), policy: everything, bundleID: bundleID)?.name == "All")
        // A process the signature check doesn't recognize is signalled only after a fresh read confirms it.
        var stepping = backstop
        let foreign = entry(420, "/Applications/CornControl.app/Contents/Helpers/cornctl")
        let actions = stepping.step(processes: [foreign], policy: apps, bundleID: bundleID, at: local(2026, 12, 1, 10, 0))
        #expect(actions == [.terminate(foreign, block: "Apps")])
        #expect(stepping.confirm(actions[0], current: foreign, policy: apps, bundleID: bundleID))
    }

    /// A wrapper bundle whose `Info.plist` claims our bundle ID protects nothing: neither the blocked app
    /// inside it nor a copy of our agent outside our install.
    @Test func aBundleClaimingOurIDIsNotProtected() {
        let ids = [
            "/Users/someone/Wrapper.app": "pl.mateusz.corncontrol",
            "/Users/someone/Wrapper.app/Contents/Game.app": "com.example.game",
            "/Users/someone/Fake.app": "pl.mateusz.corncontrol.agent",
        ]
        let backstop = ProcessBackstop(protected: ours)
        let game = policy([Block(name: "Games", apps: [.bundle(id: "com.example.game", path: "")])])
        let wrapped = entry(30, "/Users/someone/Wrapper.app/Contents/Game.app/Contents/MacOS/Game")
        #expect(backstop.block(for: wrapped, policy: game, bundleID: { ids[$0] })?.name == "Games")
        let folder = policy([Block(name: "Home", apps: [.folder(path: "/Users/someone")])])
        #expect(backstop.block(for: entry(31, "/Users/someone/Fake.app/Contents/MacOS/CornControlAgent"),
                               policy: folder, bundleID: { ids[$0] })?.name == "Home")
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
        let first = ProcessEntry(pid: 10, uid: user, started: 1000, path: calculator)
        let procs = [first, entry(11, "/Applications/Notes.app/Contents/MacOS/Notes")]
        #expect(backstop.step(processes: procs, policy: calc, bundleID: bundleID, at: t0) == [.terminate(first, block: "Calc")])
        #expect(backstop.step(processes: procs, policy: calc, bundleID: bundleID, at: t0 + 2).isEmpty)
        #expect(backstop.step(processes: procs, policy: calc, bundleID: bundleID, at: t0 + 3) == [.kill(first, block: "Calc")])
        #expect(backstop.step(processes: procs, policy: calc, bundleID: bundleID, at: t0 + 4).isEmpty)
        #expect(backstop.step(processes: procs, policy: calc, bundleID: bundleID, at: t0 + 6) == [.kill(first, block: "Calc")])
        // Gone, then relaunched: same pid and path, later start, so a new process asked politely first.
        let relaunched = ProcessEntry(pid: 10, uid: user, started: 9000, path: calculator)
        #expect(backstop.step(processes: [relaunched], policy: calc, bundleID: bundleID, at: t0 + 7)
            == [.terminate(relaunched, block: "Calc")])
        // The same start with another executable (an `exec`) is another process too.
        let execed = ProcessEntry(pid: 10, uid: user, started: 9000, path: "/System/Applications/Calculator.app/Contents/MacOS/Other")
        #expect(backstop.step(processes: [execed], policy: calc, bundleID: bundleID, at: t0 + 8) == [.terminate(execed, block: "Calc")])
        // A clock that went back doesn't postpone the SIGKILL.
        #expect(backstop.step(processes: [execed], policy: calc, bundleID: bundleID, at: t0 - 60) == [.kill(execed, block: "Calc")])
    }

    /// Right before a signal the daemon reads the pid again; the action goes out only to the same process,
    /// still blocked and not protected.
    @Test func confirmsAgainstTheProcessAsItIsNow() {
        var backstop = ProcessBackstop(protected: ours)
        let calc = policy([Block(name: "Calc", apps: [.bundle(id: "com.example.calculator", path: "")])])
        let p = ProcessEntry(pid: 10, uid: user, started: 1000, path: calculator)
        let action = backstop.step(processes: [p], policy: calc, bundleID: bundleID, at: local(2026, 12, 1, 10, 0))[0]
        #expect(backstop.confirm(action, current: p, policy: calc, bundleID: bundleID))
        // Gone.
        #expect(!backstop.confirm(action, current: nil, policy: calc, bundleID: bundleID))
        // The pid now belongs to another process.
        var reused = p
        reused.started = 2000
        #expect(!backstop.confirm(action, current: reused, policy: calc, bundleID: bundleID))
        // It exec'd a protected system executable.
        var execed = p
        execed.path = "/bin/sleep"
        #expect(!backstop.confirm(action, current: execed, policy: calc, bundleID: bundleID))
        // It gained root through setuid.
        var root = p
        root.euid = 0
        #expect(!backstop.confirm(action, current: root, policy: calc, bundleID: bundleID))
        // The block went away in between.
        #expect(!backstop.confirm(action, current: p, policy: policy([]), bundleID: bundleID))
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
            == [.terminate(entry(10, calculator), block: "Calc")])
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
            == [.terminate(entry(10, calculator), block: "Calc")])
    }

    // MARK: Bundle IDs

    func writePlist(_ bundle: URL, id: String, padding: Int = 0) throws {
        let dir = bundle.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var plist: [String: Any] = ["CFBundleIdentifier": id]
        if padding > 0 { plist["Padding"] = String(repeating: "x", count: padding) }
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: dir.appendingPathComponent("Info.plist"))
    }

    /// A bundle replaced at the same path (an allowed app swapped for a blocked one) is read again.
    @Test func bundleIDsAreReadAgainWhenTheBundleIsReplaced() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("backstop-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let app = root.appendingPathComponent("Utility.app")
        try writePlist(app, id: "com.example.utility")
        var reader = BundleIDReader()
        #expect(reader.bundleID(of: app.path) == "com.example.utility")
        #expect(reader.bundleID(of: app.path) == "com.example.utility")
        // Replace the whole bundle, the same size and possibly the same second.
        let staged = root.appendingPathComponent("staged.app")
        try writePlist(staged, id: "com.example.blocked")
        try FileManager.default.removeItem(at: app)
        try FileManager.default.moveItem(at: staged, to: app)
        #expect(reader.bundleID(of: app.path) == "com.example.blocked")
        try FileManager.default.removeItem(at: app)
        #expect(reader.bundleID(of: app.path) == nil)
    }

    /// The root daemon reads user-writable `Info.plist` files: only regular files, no symlinks, capped size.
    @Test func bundleIDsComeOnlyFromSmallRegularFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("backstop-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        var reader = BundleIDReader()
        let big = root.appendingPathComponent("Big.app")
        try writePlist(big, id: "com.example.big", padding: BundleIDReader.maxSize)
        #expect(reader.bundleID(of: big.path) == nil)
        let small = root.appendingPathComponent("Small.app")
        try writePlist(small, id: "com.example.small", padding: 1000)
        #expect(reader.bundleID(of: small.path) == "com.example.small")
        let linked = root.appendingPathComponent("Linked.app/Contents")
        try FileManager.default.createDirectory(at: linked, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: linked.appendingPathComponent("Info.plist"),
                                                   withDestinationURL: small.appendingPathComponent("Contents/Info.plist"))
        #expect(reader.bundleID(of: root.appendingPathComponent("Linked.app").path) == nil)
        let fifo = root.appendingPathComponent("Fifo.app/Contents")
        try FileManager.default.createDirectory(at: fifo, withIntermediateDirectories: true)
        #expect(mkfifo(fifo.appendingPathComponent("Info.plist").path, 0o600) == 0)
        #expect(reader.bundleID(of: root.appendingPathComponent("Fifo.app").path) == nil)  // and doesn't hang
        #expect(reader.bundleID(of: root.appendingPathComponent("Missing.app").path) == nil)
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
