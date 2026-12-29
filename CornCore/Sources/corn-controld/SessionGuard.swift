import CornCore
import Foundation
#if canImport(Glibc)
import Glibc
#endif

/// What the Linux backstop never closes on top of the core's `ProtectedProcesses` (the daemon's own pid and
/// executables, PID 1, root and accounts below 500): whatever a rule says, closing these would take the session or
/// the machine down. Recognized by what the process is to the system, not by a list of names:
///
/// - system accounts as real or effective user: below 1000 (Linux's `SYS_UID_MAX` is 999; login managers and
///   their greeters run as root or as such an account) and `nobody`;
/// - PID 1 and every process running PID 1's executable (`systemd --user`);
/// - the processes listening on the session's sockets (`SessionSockets`: the compositor or X server, the session
///   bus) and every process above them up to PID 1, the shell or wrapper that runs the compositor included;
/// - the package manager while it runs (`packageManagers`).
///
/// Leading a session (`setsid`) spares nothing by itself: anyone can start a program that way. A rule that names a
/// shell can close a terminal's shell, which ends that terminal; the shell that runs the compositor stays.
/// A process it can't place (started after the table was read) is spared until the next pass.
struct SessionGuard {
    struct Process: Hashable {
        var pid: Int32
        var ppid: Int32
        var uid: UInt32
        var euid: UInt32
        var path: String?
    }

    var processes: [Int32: Process]
    /// Pids holding a session socket open for listening.
    var listeners: Set<Int32>
    /// PID 1's executable.
    var initPath: String?

    /// The highest system account ID (`SYS_UID_MAX` in `login.defs`).
    static let systemAccountMax: UInt32 = 999
    static let nobody: UInt32 = 65534

    static func isSystemAccount(_ uid: UInt32) -> Bool { uid <= systemAccountMax || uid == nobody }

    /// Package managers by their real path: closing one in the middle of a transaction can leave the system
    /// half updated. They run as root, which is spared anyway; the helpers among them run as the user.
    static let packageManagers: Set<String> = [
        "/usr/bin/pacman", "/usr/bin/paru", "/usr/bin/yay", "/usr/bin/pamac",
        "/usr/bin/apt", "/usr/bin/apt-get", "/usr/bin/dpkg", "/usr/bin/dnf", "/usr/bin/rpm", "/usr/bin/zypper",
        "/usr/bin/flatpak",
    ]

    init(processes: [Process], listeners: Set<Int32>, initPath: String?) {
        self.processes = Dictionary(processes.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        self.listeners = listeners
        self.initPath = initPath
        var above: Set<Int32> = []
        for pid in listeners {
            var current = self.processes[pid]?.ppid
            var steps = 0
            while let p = current, p > 1, steps < 4096, above.insert(p).inserted {
                current = self.processes[p]?.ppid
                steps += 1
            }
        }
        holdsSession = listeners.union(above)
    }

    /// The listeners and every process above them.
    private let holdsSession: Set<Int32>

    /// Whether the backstop must leave `p` alone.
    func spares(_ p: ProcessEntry) -> Bool {
        if p.pid <= 1 || Self.isSystemAccount(p.uid) || Self.isSystemAccount(p.euid) { return true }
        guard let known = processes[p.pid] else { return true }
        if holdsSession.contains(p.pid) { return true }
        if let initPath, known.path == initPath || p.path == initPath { return true }
        if Self.packageManagers.contains(p.path) || known.path.map(Self.packageManagers.contains) == true { return true }
        return false
    }
}

/// The session's sockets in `/proc/net/unix`: the Wayland display (`$XDG_RUNTIME_DIR/wayland-N`), the X server
/// (`/tmp/.X11-unix/XN`, also abstract) and the session bus (`$XDG_RUNTIME_DIR/bus`).
enum SessionSockets {
    /// `__SO_ACCEPTCON` in the flags column: a listening socket.
    private static let listening: UInt32 = 0x10000

    static func isSessionSocket(_ path: String) -> Bool {
        let p = path.hasPrefix("@") ? String(path.dropFirst()) : path
        if p.hasPrefix("/tmp/.X11-unix/X") { return Int(p.dropFirst("/tmp/.X11-unix/X".count)) != nil }
        guard p.hasPrefix("/run/user/") else { return false }
        let parts = p.split(separator: "/", omittingEmptySubsequences: true)
        guard parts.count == 4, UInt32(parts[2]) != nil else { return false }
        let name = parts[3]
        return name == "bus" || (name.hasPrefix("wayland-") && !name.hasSuffix(".lock"))
    }

    /// The inodes of the listening session sockets in the text of `/proc/net/unix`.
    static func listeningInodes(_ table: String) -> Set<UInt64> {
        var out: Set<UInt64> = []
        for line in table.split(separator: "\n").dropFirst() {
            let f = line.split(separator: " ", omittingEmptySubsequences: true)
            // Num RefCount Protocol Flags Type St Inode Path
            guard f.count >= 8, let flags = UInt32(f[3], radix: 16), flags & listening != 0,
                  let inode = UInt64(f[6]), isSessionSocket(f[7...].joined(separator: " "))
            else { continue }
            out.insert(inode)
        }
        return out
    }

    /// The inode of a `socket:[N]` fd link.
    static func inode(link: String) -> UInt64? {
        guard link.hasPrefix("socket:["), link.hasSuffix("]") else { return nil }
        return UInt64(link.dropFirst(8).dropLast())
    }

    /// The pids that hold one of `inodes` open.
    static func holders(of inodes: Set<UInt64>, proc: ProcFS) -> Set<Int32> {
        guard !inodes.isEmpty else { return [] }
        var out: Set<Int32> = []
        for pid in proc.pids() {
            let dir = "\(proc.root)/\(pid)/fd"
            for fd in (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? [] {
                if let link = ProcFS.readLink("\(dir)/\(fd)"), let inode = inode(link: link), inodes.contains(inode) {
                    out.insert(pid)
                    break
                }
            }
        }
        return out
    }
}

extension SessionGuard {
    /// The guard as `/proc` is now.
    static func read(_ proc: ProcFS) -> SessionGuard {
        var list: [Process] = []
        for pid in proc.pids() {
            guard let s = proc.procStat(pid), let ids = ProcFS.read("\(proc.root)/\(pid)/status").flatMap(ProcFS.parseUIDs(status:))
            else { continue }
            list.append(Process(pid: pid, ppid: s.ppid, uid: ids.real, euid: ids.effective,
                                path: proc.executable(pid)))
        }
        let inodes = ProcFS.read("\(proc.root)/net/unix").map(SessionSockets.listeningInodes) ?? []
        return SessionGuard(processes: list, listeners: SessionSockets.holders(of: inodes, proc: proc),
                            initPath: proc.executable(1))
    }
}

/// The guard for one backstop pass, read from `/proc` only when a rule catches a process (most passes catch
/// none). Touched on the daemon's queue only.
final class SessionGuardCache: @unchecked Sendable {
    private let proc: ProcFS
    private var current: SessionGuard?

    init(proc: ProcFS = ProcFS()) {
        self.proc = proc
    }

    /// Forgets the last reading; call at the start of every pass.
    func reset() { current = nil }

    func spares(_ p: ProcessEntry) -> Bool {
        if current == nil { current = SessionGuard.read(proc) }
        return current!.spares(p)
    }
}
