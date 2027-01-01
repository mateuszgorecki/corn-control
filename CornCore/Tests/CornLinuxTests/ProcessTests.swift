import CornCore
@testable import corn_controld
import Foundation
import Glibc
import Testing

@Suite struct ProcFSTests {
    /// A `stat` line with the 52 fields of a current kernel; `name` goes in the parentheses.
    func statLine(pid: Int32, name: String, ppid: Int32 = 1, session: Int32 = 7, start: UInt64 = 123_456) -> String {
        var fields = ["S", "\(ppid)", "\(session)", "\(session)", "0", "-1", "4194560"]
        fields += Array(repeating: "0", count: 12) + ["\(start)"] + Array(repeating: "0", count: 30)
        return "\(pid) (\(name)) " + fields.joined(separator: " ") + "\n"
    }

    @Test func statIsReadAfterTheLastParenthesis() {
        for name in ["sleep", "my game", "a) b (c", "x) S 99 99 99 (", ")", "((("] {
            let s = ProcFS.parseStat(statLine(pid: 4242, name: name, ppid: 17, session: 4000, start: 987_654))
            #expect(s == ProcStat(pid: 4242, name: name, ppid: 17, session: 4000, startTicks: 987_654), "\(name)")
        }
        #expect(ProcFS.parseStat("") == nil)
        #expect(ProcFS.parseStat("12 (cut) S 1 2") == nil)
    }

    @Test func realAndEffectiveUserComeFromStatus() {
        let status = "Name:\tx\nUmask:\t0022\nState:\tS (sleeping)\nUid:\t1000\t0\t0\t0\nGid:\t1000\t1000\t1000\t1000\n"
        #expect(ProcFS.parseUIDs(status: status)! == (1000, 0))
        #expect(ProcFS.parseUIDs(status: "Name:\tx\n") == nil)
    }

    @Test func aDeletedExecutableKeepsItsPath() {
        #expect(ProcFS.executablePath(link: "/opt/game/run (deleted)", unlinked: true) == "/opt/game/run")
        // A file whose name merely ends like that, still on disk, is that file.
        #expect(ProcFS.executablePath(link: "/opt/game/run (deleted)", unlinked: false) == "/opt/game/run (deleted)")
        #expect(ProcFS.executablePath(link: "/opt/my game/run", unlinked: false) == "/opt/my game/run")
    }

    @Test func startTimeAndBootTime() {
        #expect(ProcFS.parseBootTime("cpu 1 2 3\nbtime 1700000000\nprocesses 5\n") == 1_700_000_000)
        #expect(ProcFS.started(ticks: 250, bootTime: 1_700_000_000, hz: 100) == 1_700_000_002_500_000)
    }

    /// The real `/proc`: a copied binary started from a folder whose name has spaces and parentheses, then deleted.
    @Test func aRunningCopyIsListedByItsPathAlsoAfterItIsDeleted() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("corn proc (\(UUID().uuidString.prefix(6)))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        // Named `cat`: the system's coreutils may be one program that picks its tool by its own name.
        let copy = folder.appendingPathComponent("cat")
        try ExecutableCopy.make(from: "/usr/bin/cat", to: copy)
        let child = Process()
        let input = Pipe(), output = Pipe()
        child.executableURL = copy
        child.standardInput = input
        child.standardOutput = output
        try child.run()
        defer { kill(child.processIdentifier, SIGKILL) }
        // Its echo says it is up: such a coreutils looks at its own path when it starts, and ends when that file is
        // deleted by then.
        try input.fileHandleForWriting.write(contentsOf: Data("x".utf8))
        #expect(output.fileHandleForReading.availableData == Data("x".utf8))
        let proc = ProcFS()
        let real = copy.resolvingSymlinksInPath().path
        let entry = try #require(proc.entry(child.processIdentifier))
        #expect(entry.path == real)
        #expect(entry.uid == getuid())
        #expect(entry.euid == geteuid())
        #expect(proc.procStat(child.processIdentifier)?.name == "cat")
        try FileManager.default.removeItem(at: copy)
        let after = try #require(proc.entry(child.processIdentifier))
        #expect(after.path == real)
        #expect(after.generation == entry.generation)
        #expect(proc.all().contains { $0.pid == child.processIdentifier })
    }

    /// A fake `/proc` for pid 4242 whose `status` is a FIFO: the test's writer opens it once `entry` has read `stat`
    /// and starts reading `status`, so `swap` runs between the two reads of `stat`, exactly when a pid is reused.
    func entryWithStatChange(_ swap: Bool) throws -> ProcessEntry? {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("corn-fakeproc-\(UUID().uuidString.prefix(6))")
        let dir = root.appendingPathComponent("4242")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let stat = dir.appendingPathComponent("stat")
        try Data(statLine(pid: 4242, name: "game", start: 1000).utf8).write(to: stat)
        let target = root.appendingPathComponent("game")
        try Data("x".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(atPath: dir.appendingPathComponent("exe").path, withDestinationPath: target.path)
        let status = dir.appendingPathComponent("status").path
        #expect(mkfifo(status, 0o600) == 0)
        let reused = statLine(pid: 4242, name: "other", start: 2000)
        let writer = Thread {
            let end = Date().addingTimeInterval(5)
            var fd: Int32 = -1
            // Opening a FIFO for writing without blocking succeeds only once a reader has it open.
            while fd < 0, Date() < end {
                fd = open(status, O_WRONLY | O_NONBLOCK)
                if fd < 0 { usleep(1000) }
            }
            guard fd >= 0 else { return }
            if swap { try? Data(reused.utf8).write(to: stat, options: .atomic) }
            let text = "Name:\tgame\nUid:\t1000\t1000\t1000\t1000\n"
            _ = text.withCString { write(fd, $0, strlen($0)) }
            close(fd)
        }
        writer.start()
        return ProcFS(root: root.path).entry(4242)
    }

    @Test func aPidReusedBetweenTheReadsHasNoEntry() throws {
        let same = try entryWithStatChange(false)
        #expect(same?.path.hasSuffix("/game") == true)
        #expect(same?.uid == 1000)
        #expect(try entryWithStatChange(true) == nil)
    }

    @Test func aProcessThatIsGoneHasNoEntry() {
        #expect(ProcFS().entry(Int32.max - 1) == nil)
        #expect(ProcFS().entry(0) == nil)
    }
}

@Suite struct SessionGuardTests {
    typealias P = SessionGuard.Process

    /// A graphical session: a display manager's helper (root) starts the session's shell, which runs the compositor,
    /// which starts a terminal and apps; `systemd --user` runs the session bus. The terminal's shell leads its own
    /// session, as does a game started with `setsid` (its parent gone, so PID 1's child).
    let table: [P] = [
        P(pid: 1, ppid: 0, uid: 0, euid: 0, path: "/usr/lib/systemd/systemd"),
        P(pid: 300, ppid: 1, uid: 0, euid: 0, path: "/usr/bin/sddm"),
        P(pid: 310, ppid: 300, uid: 964, euid: 964, path: "/opt/greeter/greeter"),
        P(pid: 400, ppid: 1, uid: 1000, euid: 1000, path: "/usr/lib/systemd/systemd"),
        P(pid: 410, ppid: 400, uid: 1000, euid: 1000, path: "/opt/bus/bus-daemon"),
        P(pid: 500, ppid: 300, uid: 1000, euid: 1000, path: "/home/u/.local/bin/zsh"),
        P(pid: 510, ppid: 500, uid: 1000, euid: 1000, path: "/home/u/.local/bin/session-wrapper"),
        P(pid: 520, ppid: 510, uid: 1000, euid: 1000, path: "/home/u/.local/bin/compositor"),
        P(pid: 600, ppid: 520, uid: 1000, euid: 1000, path: "/home/u/.local/bin/terminal"),
        P(pid: 610, ppid: 600, uid: 1000, euid: 1000, path: "/home/u/.local/bin/zsh"),
        P(pid: 620, ppid: 610, uid: 1000, euid: 1000, path: "/home/u/games/game"),
        P(pid: 630, ppid: 1, uid: 1000, euid: 1000, path: "/home/u/games/game"),
        P(pid: 640, ppid: 610, uid: 1000, euid: 1000, path: "/usr/bin/paru"),
        P(pid: 650, ppid: 520, uid: 1000, euid: 1000, path: "/usr/lib/examplegame/game"),
        P(pid: 660, ppid: 520, uid: 1000, euid: 1000, path: "/usr/bin/foot"),
        P(pid: 700, ppid: 520, uid: 1000, euid: 1000, path: "/opt/chat/chat"),
        P(pid: 710, ppid: 400, uid: 65534, euid: 65534, path: "/opt/x/helper"),
    ]

    func entry(_ pid: Int32) -> ProcessEntry {
        let p = table.first { $0.pid == pid }!
        return ProcessEntry(pid: pid, uid: p.uid, euid: p.euid, path: p.path!)
    }

    var session: SessionGuard { SessionGuard(processes: table, listeners: [520, 410], initPath: "/usr/lib/systemd/systemd") }

    @Test func theSessionIsSparedTheAppsAreNot() {
        let guard_ = session
        // PID 1, `systemd --user`, the login manager and its greeter (system accounts), the session's shell, the
        // wrapper and the compositor (above or holding the display), the session bus, the package manager.
        for pid: Int32 in [1, 300, 310, 400, 410, 500, 510, 520, 640, 710] {
            #expect(guard_.spares(entry(pid)), "pid \(pid)")
        }
        // Leading a session spares nothing: the terminal's shell and a game started with `setsid` can be closed.
        for pid: Int32 in [600, 610, 620, 630, 650, 660, 700] {
            #expect(!guard_.spares(entry(pid)), "pid \(pid)")
        }
        // A process the table doesn't know yet waits for the next pass.
        #expect(guard_.spares(ProcessEntry(pid: 9999, uid: 1000, path: "/home/u/games/game")))
    }

    /// The daemon's backstop for `rules`, with the session guard of `table` and the Linux rules filter.
    func caught(by rules: [AppRule], resolve: (String) -> String = { $0 }) -> [Int32] {
        let guard_ = session
        var backstop = ProcessBackstop.linux(onlyUID: nil, session: SessionGuardCache(), daemon: "/usr/local/bin/corn-controld")
        backstop.protected.ownPID = 77
        backstop.signedByUs = { guard_.spares($0) }
        let config = Configuration(blocks: [Block(name: "Rules", apps: rules)])
        let configured = EffectivePolicy(configuration: config, at: Date(), usage: [:], allowancesSuspended: true, clock: WeekClock())
        let policy = LinuxAppRules.enforced(configured, resolve: resolve)
        return table.map { entry($0.pid) }.filter { backstop.block(for: $0, policy: policy, bundleID: { _ in nil }) != nil }.map(\.pid)
    }

    /// Through the core's backstop, as the daemon wires it: rules for apps under `/usr` and for an app's own folder
    /// close those apps, a session leader too, and never the session or the package manager.
    @Test func rulesCloseAppsUnderUsrButNotTheSession() {
        let rules: [AppRule] = [.folder(path: "/home/u"), .folder(path: "/usr/lib/examplegame"), .binary(path: "/usr/bin/foot"),
                                .binary(path: "/usr/bin/paru"), .binary(path: "/usr/lib/systemd/systemd")]
        #expect(caught(by: rules) == [600, 610, 620, 630, 650, 660])
        var backstop = ProcessBackstop.linux(onlyUID: nil, session: SessionGuardCache(), daemon: "/usr/local/bin/corn-controld")
        backstop.signedByUs = { _ in false }
        let config = Configuration(blocks: [Block(name: "Ours", apps: [.folder(path: "/home/u/bin")])])
        let policy = EffectivePolicy(configuration: config, at: Date(), usage: [:], allowancesSuspended: true, clock: WeekClock())
        // The daemon's own pid and `cornctl` next to it never.
        #expect(backstop.block(for: ProcessEntry(pid: getpid(), uid: 1000, path: "/home/u/bin/x"), policy: policy, bundleID: { _ in nil }) == nil)
        let own = Configuration(blocks: [Block(name: "Ours", apps: [.binary(path: "/usr/local/bin/cornctl")])])
        let ownPolicy = EffectivePolicy(configuration: own, at: Date(), usage: [:], allowancesSuspended: true, clock: WeekClock())
        #expect(backstop.block(for: ProcessEntry(pid: 90, uid: 1000, path: "/usr/local/bin/cornctl"), policy: ownPolicy, bundleID: { _ in nil }) == nil)
    }

    /// A rule on a folder the whole system shares closes nothing, as written, in another case or through a symlink.
    @Test func aRuleOnASharedFolderClosesNothing() {
        let links = ["/home/u/sys": "/usr/bin", "/bin": "/usr/bin"]
        let resolve: (String) -> String = { links[$0] ?? $0 }
        for folder in ["/", "/usr", "/usr/bin", "/usr/bin/", "/USR/Lib", "/usr/lib/../share", "/bin", "/opt", "/home/u/sys"] {
            #expect(caught(by: [.folder(path: folder)], resolve: resolve) == [], "\(folder)")
            #expect(LinuxAppRules.notEnforced(.folder(path: folder), resolve: resolve) != nil, "\(folder)")
        }
        #expect(LinuxAppRules.notEnforced(.folder(path: "/usr/lib/examplegame/"), resolve: resolve) == nil)
        #expect(LinuxAppRules.notEnforced(.binary(path: "/usr/bin/foot"), resolve: resolve) == nil)
        #expect(LinuxAppRules.notEnforced(.bundle(id: "com.example.game", path: "/Applications/Game.app")) == "a macOS app rule")
        // Through the file system: a symlink in a temporary folder that points at `/usr/bin`.
        let link = FileManager.default.temporaryDirectory.appendingPathComponent("corn-sys-\(UUID().uuidString.prefix(6))")
        #expect((try? FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "/usr/bin")) != nil)
        defer { try? FileManager.default.removeItem(at: link) }
        #expect(LinuxAppRules.isSharedFolder(link.path))
        #expect(!LinuxAppRules.isSharedFolder(link.path + "-missing"))
    }

    @Test func sessionSocketsAreFoundInTheUnixTable() {
        #expect(SessionSockets.isSessionSocket("/run/user/1000/wayland-0"))
        #expect(SessionSockets.isSessionSocket("/run/user/1000/wayland-1"))
        #expect(!SessionSockets.isSessionSocket("/run/user/1000/wayland-0.lock"))
        // A Gecko browser's own Wayland proxy doesn't make the browser part of the session.
        #expect(!SessionSockets.isSessionSocket("/run/user/1000/wayland-proxy-28110"))
        #expect(SessionSockets.isSessionSocket("/run/user/1000/bus"))
        #expect(SessionSockets.isSessionSocket("/tmp/.X11-unix/X0"))
        #expect(SessionSockets.isSessionSocket("@/tmp/.X11-unix/X1"))
        #expect(!SessionSockets.isSessionSocket("/run/user/1000/pipewire-0"))
        #expect(!SessionSockets.isSessionSocket("/home/u/run/user/1000/bus"))
        #expect(!SessionSockets.isSessionSocket("/run/user/x/bus"))
        let table = """
            Num       RefCount Protocol Flags    Type St Inode Path
            0000000000000000: 00000002 00000000 00010000 0001 01 1001 /run/user/1000/wayland-0
            0000000000000000: 00000003 00000000 00000000 0001 03 1002 /run/user/1000/wayland-0
            0000000000000000: 00000002 00000000 00010000 0001 01 1003 @/tmp/.X11-unix/X0
            0000000000000000: 00000002 00000000 00010000 0001 01 1004 /run/user/1000/bus
            0000000000000000: 00000002 00000000 00010000 0001 01 1005 /run/user/1000/pipewire-0
            0000000000000000: 00000002 00000000 00010000 0001 01 1006
            """
        #expect(SessionSockets.listeningInodes(table) == .init(session: [1001, 1003, 1004], runtime: [1005]))
        #expect(SessionSockets.inode(link: "socket:[1001]") == 1001)
        #expect(SessionSockets.inode(link: "/dev/null") == nil)
    }

    /// A compositor whose Wayland socket has another name counts when it also drives a display; a nested one in a
    /// window, or an app listening in the runtime folder, doesn't.
    @Test func aCompositorWithAnotherSocketNameIsRecognisedByItsDisplay() {
        let table = """
            Num       RefCount Protocol Flags    Type St Inode Path
            0000000000000000: 00000002 00000000 00010000 0001 01 2001 /run/user/1000/compositor-0
            0000000000000000: 00000002 00000000 00010000 0001 01 2002 /run/user/1000/wayland-0
            0000000000000000: 00000002 00000000 00010000 0001 01 2003 /run/user/1000/app/inner.sock
            0000000000000000: 00000002 00000000 00010000 0001 01 2004 /run/user/1000/compositor-0.lock
            """
        let listening = SessionSockets.listeningInodes(table)
        #expect(listening == .init(session: [2002], runtime: [2001]))
        #expect(SessionSockets.holdsSession(links: ["socket:[2001]", "/dev/dri/card1"], listening: listening))
        #expect(SessionSockets.holdsSession(links: ["/dev/dri/card0", "socket:[2001]"], listening: listening))
        #expect(!SessionSockets.holdsSession(links: ["socket:[2001]", "/dev/dri/renderD128"], listening: listening))
        #expect(!SessionSockets.holdsSession(links: ["socket:[2001]"], listening: listening))
        #expect(!SessionSockets.holdsSession(links: ["/dev/dri/card0", "socket:[9999]"], listening: listening))
        #expect(SessionSockets.holdsSession(links: ["socket:[2002]"], listening: listening))
        #expect(!SessionSockets.isDisplayDevice(link: "/dev/dri/card0-HDMI-A-1"))
        #expect(SessionSockets.runtimeSocketName("/run/user/1000/compositor-0") == "compositor-0")
        #expect(SessionSockets.runtimeSocketName("/run/user/1000/compositor-0.lock") == nil)
    }

    @Test func systemAccounts() {
        #expect(SessionGuard.isSystemAccount(0))
        #expect(SessionGuard.isSystemAccount(964))
        #expect(SessionGuard.isSystemAccount(65534))
        #expect(!SessionGuard.isSystemAccount(1000))
    }

    /// The real `/proc`: the guard reads and places this test process.
    @Test func theGuardReadsTheRealProcessTable() {
        let g = SessionGuard.read(ProcFS())
        #expect(g.processes[getpid()] != nil)
        #expect(g.initPath != nil || getuid() != 0)
    }
}
