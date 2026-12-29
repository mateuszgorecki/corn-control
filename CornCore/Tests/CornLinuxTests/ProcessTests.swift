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
        // Named `sleep`: the system's coreutils may be one program that picks its tool by its own name.
        let copy = folder.appendingPathComponent("sleep")
        let binary = try #require(FileManager.default.contents(atPath: "/usr/bin/sleep"))
        #expect(FileManager.default.createFile(atPath: copy.path, contents: binary, attributes: [.posixPermissions: 0o755]))
        let child = Process()
        child.executableURL = copy
        child.arguments = ["10"]
        try child.run()
        defer { kill(child.processIdentifier, SIGKILL) }
        usleep(100_000)
        let proc = ProcFS()
        let real = copy.resolvingSymlinksInPath().path
        let entry = try #require(proc.entry(child.processIdentifier))
        #expect(entry.path == real)
        #expect(entry.uid == getuid())
        #expect(entry.euid == geteuid())
        #expect(proc.procStat(child.processIdentifier)?.name == "sleep")
        try FileManager.default.removeItem(at: copy)
        let after = try #require(proc.entry(child.processIdentifier))
        #expect(after.path == real)
        #expect(after.generation == entry.generation)
        #expect(proc.all().contains { $0.pid == child.processIdentifier })
    }

    @Test func aProcessThatIsGoneHasNoEntry() {
        #expect(ProcFS().entry(Int32.max - 1) == nil)
        #expect(ProcFS().entry(0) == nil)
    }
}

@Suite struct SessionGuardTests {
    typealias P = SessionGuard.Process

    /// A graphical session: a display manager's helper (root) starts the session's shell, which runs the compositor,
    /// which starts a terminal and an app; `systemd --user` runs the session bus.
    let table: [P] = [
        P(pid: 1, ppid: 0, session: 1, uid: 0, euid: 0, path: "/usr/lib/systemd/systemd"),
        P(pid: 300, ppid: 1, session: 300, uid: 0, euid: 0, path: "/usr/bin/sddm"),
        P(pid: 310, ppid: 300, session: 310, uid: 964, euid: 964, path: "/opt/greeter/greeter"),
        P(pid: 400, ppid: 1, session: 400, uid: 1000, euid: 1000, path: "/usr/lib/systemd/systemd"),
        P(pid: 410, ppid: 400, session: 400, uid: 1000, euid: 1000, path: "/opt/bus/bus-daemon"),
        P(pid: 500, ppid: 300, session: 500, uid: 1000, euid: 1000, path: "/home/u/.local/bin/zsh"),
        P(pid: 510, ppid: 500, session: 500, uid: 1000, euid: 1000, path: "/home/u/.local/bin/session-wrapper"),
        P(pid: 520, ppid: 510, session: 500, uid: 1000, euid: 1000, path: "/home/u/.local/bin/compositor"),
        P(pid: 600, ppid: 520, session: 500, uid: 1000, euid: 1000, path: "/home/u/.local/bin/terminal"),
        P(pid: 610, ppid: 600, session: 610, uid: 1000, euid: 1000, path: "/home/u/.local/bin/zsh"),
        P(pid: 620, ppid: 610, session: 610, uid: 1000, euid: 1000, path: "/home/u/games/game"),
        P(pid: 700, ppid: 520, session: 500, uid: 1000, euid: 1000, path: "/opt/chat/chat"),
        P(pid: 710, ppid: 400, session: 400, uid: 65534, euid: 65534, path: "/opt/x/helper"),
    ]

    func entry(_ pid: Int32) -> ProcessEntry {
        let p = table.first { $0.pid == pid }!
        return ProcessEntry(pid: pid, uid: p.uid, euid: p.euid, path: p.path!)
    }

    @Test func theSessionIsSparedTheAppsAreNot() {
        let guard_ = SessionGuard(processes: table, listeners: [520, 410], initPath: "/usr/lib/systemd/systemd")
        // PID 1, `systemd --user`, the login manager and its greeter (system accounts), the session's shell (a
        // session leader), the wrapper and the compositor (above or holding the display), the session bus.
        for pid: Int32 in [1, 300, 310, 400, 410, 500, 510, 520, 610, 710] {
            #expect(guard_.spares(entry(pid)), "pid \(pid)")
        }
        for pid: Int32 in [600, 620, 700] {
            #expect(!guard_.spares(entry(pid)), "pid \(pid)")
        }
        // A process the table doesn't know yet waits for the next pass.
        #expect(guard_.spares(ProcessEntry(pid: 9999, uid: 1000, path: "/home/u/games/game")))
    }

    /// Through the core's backstop, as the daemon wires it: a rule for everything closes only the apps.
    @Test func aRuleForEverythingClosesOnlyTheApps() {
        let guard_ = SessionGuard(processes: table, listeners: [520, 410], initPath: "/usr/lib/systemd/systemd")
        var backstop = ProcessBackstop.forDaemon("/usr/local/bin/corn-controld", pid: 77, signedByUs: nil)
        backstop.signedByUs = { guard_.spares($0) }
        let config = Configuration(blocks: [Block(name: "All", apps: [.folder(path: "/")])])
        let policy = EffectivePolicy(configuration: config, at: Date(), usage: [:], allowancesSuspended: true, clock: WeekClock())
        let caught = table.map { entry($0.pid) }.filter { backstop.block(for: $0, policy: policy, bundleID: { _ in nil }) != nil }
        #expect(caught.map(\.pid) == [600, 620, 700])
        // The daemon's own pid never.
        #expect(backstop.block(for: ProcessEntry(pid: 77, uid: 1000, path: "/home/u/x"), policy: policy, bundleID: { _ in nil }) == nil)
    }

    @Test func sessionSocketsAreFoundInTheUnixTable() {
        #expect(SessionSockets.isSessionSocket("/run/user/1000/wayland-0"))
        #expect(SessionSockets.isSessionSocket("/run/user/1000/wayland-1"))
        #expect(!SessionSockets.isSessionSocket("/run/user/1000/wayland-0.lock"))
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
        #expect(SessionSockets.listeningInodes(table) == [1001, 1003, 1004])
        #expect(SessionSockets.inode(link: "socket:[1001]") == 1001)
        #expect(SessionSockets.inode(link: "/dev/null") == nil)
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
