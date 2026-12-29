import CornCore
import CornSocket
import Foundation
#if canImport(Glibc)
import Glibc
#endif

/// Who may talk to the Linux daemon, and send what.
///
/// Every connection is judged by the kernel's credentials of the peer (`SO_PEERCRED`), which the client can't
/// fake: root, the daemon's own user (the dev daemon) and the one owner set at install are served, anyone else is
/// refused. Requests only the agent sends (`isAgentOnly`, usage reports) are taken only from the installed agent
/// (`AgentPeer`).
///
/// Compared with macOS, where the daemon checks the code signature of every client against our team: here any
/// program the owner runs may send what `cornctl` sends. That gives it nothing the owner can't do with `cornctl`,
/// since the lock rules apply to every request.
struct PeerPolicy: Sendable {
    /// How agent-only requests are checked.
    enum AgentCheck: Sendable {
        /// Any served client (the dev daemon, as on macOS).
        case anyClient
        /// Only a process running one of these installed executables (`AgentPeer`).
        case installed(Set<String>)
    }

    /// The daemon's own user (root in production).
    var daemonUID: UInt32
    /// The owner set at install (`OwnerFile`), `nil` when none is set.
    var owner: UInt32?
    var agent: AgentCheck

    /// Why `peer` is not served, `nil` when it is.
    func refusal(for peer: PeerCredentials) -> String? {
        if peer.uid == 0 || peer.uid == daemonUID || peer.uid == owner { return nil }
        if daemonUID != 0 { return "this dev corn-controld answers only its own user (uid \(daemonUID)) and root" }
        guard let owner else {
            return "corn-controld has no owner yet and answers only root (`sudo corn-controld --set-owner USER`)"
        }
        return "corn-controld answers only root and its owner (uid \(owner)), not uid \(peer.uid)"
    }

    /// Why `request` from `peer` (already served) is refused, `nil` when it is taken. `process` reads what the
    /// kernel says about a pid.
    func refusal(for request: DaemonRequest, from peer: PeerCredentials, process: (Int32) -> AgentPeer?) -> String? {
        guard request.isAgentOnly, case let .installed(paths) = agent else { return nil }
        guard let found = process(peer.pid) else { return "usage reports are taken only from corn-control's installed agent (pid \(peer.pid) can't be read)" }
        return found.refusal(paths: paths, acceptedAt: peer.acceptedAt).map { "usage reports are taken only from corn-control's installed agent: \($0)" }
    }
}

extension DaemonRequest {
    /// Requests only the agent sends.
    var isAgentOnly: Bool {
        if case .reportUsage = self { return true }
        return false
    }
}

/// What the kernel says about the process on the other end of a connection, for the agent check: a root-owned
/// executable at the installed path, started before the connection was accepted (a process that took over the pid
/// later is not the peer), not traced, and running no code from a file the user could have written (`LD_PRELOAD`,
/// `LD_AUDIT` or a library path into the home folder, a `memfd`).
///
/// What this leaves open: a process that connects and then `exec`s the real agent keeps its socket but from then on
/// runs the agent's code, not its own; the agent makes itself undumpable, so the owner can't attach to it or write
/// its memory once it runs; and the pid of a client that exits between `connect` and `accept` would have to come
/// round to the agent within that moment.
struct AgentPeer: Hashable, Sendable {
    var executable: InstalledFile?
    /// Start time in nanoseconds since boot.
    var started: UInt64
    /// `TracerPid` from `/proc/PID/status`; `nil` when it can't be read.
    var tracer: Int32?
    /// The files mapped executable, by path (`[vdso]` and the like left out), each as the kernel describes it;
    /// `nil` for one that can't be described (deleted, a `memfd`).
    var code: [String: InstalledFile?]

    /// Why this process is not the installed agent at one of `paths`, `nil` when it is.
    func refusal(paths: Set<String>, acceptedAt: UInt64?) -> String? {
        guard let executable, paths.contains(executable.path) else { return "it runs \(executable?.path ?? "an unreadable executable")" }
        guard executable.isRootOwned else { return "\(executable.path) is not a root-owned file only root may write" }
        guard let acceptedAt else { return "the connection's time is unknown" }
        guard started <= acceptedAt else { return "the process started after the connection (its pid was reused)" }
        guard tracer == 0 else { return tracer == nil ? "its tracer can't be read" : "it is traced by pid \(tracer!)" }
        if let (path, _) = code.sorted(by: { $0.key < $1.key }).first(where: { !($0.value?.isRootOwned ?? false) }) {
            return "it runs code from \(path), which is not a root-owned file only root may write"
        }
        return nil
    }

    /// Reads `pid` from `/proc`; `nil` when it is gone, or it changed (exited, `exec`ed) while it was read.
    static func read(_ pid: Int32, proc: ProcFS = ProcFS()) -> AgentPeer? {
        guard let before = startTime(pid) else { return nil }
        let executable = InstalledFile.executable(of: pid)
        let status = ProcFS.read("/proc/\(pid)/status") ?? ""
        let tracer = status.split(separator: "\n").first { $0.hasPrefix("TracerPid:") }
            .flatMap { Int32($0.dropFirst("TracerPid:".count).trimmingCharacters(in: .whitespaces)) }
        guard let maps = ProcFS.read("/proc/\(pid)/maps") else { return nil }
        var code: [String: InstalledFile?] = [:]
        for path in executableMappings(maps) where code[path] == nil {
            code[path] = path.hasSuffix(" (deleted)") ? .some(nil) : .some(InstalledFile.read(path))
        }
        guard startTime(pid) == before else { return nil }
        return AgentPeer(executable: executable, started: before, tracer: tracer, code: code)
    }

    /// The paths of the executable mappings in the text of `/proc/PID/maps`; anonymous ones and the kernel's
    /// (`[vdso]`) are left out.
    static func executableMappings(_ maps: String) -> [String] {
        maps.split(separator: "\n").compactMap { line in
            let fields = line.split(separator: " ", maxSplits: 5, omittingEmptySubsequences: true)
            guard fields.count == 6, fields[1].contains("x") else { return nil }
            let path = fields[5].trimmingCharacters(in: .whitespaces)
            return path.isEmpty || path.hasPrefix("[") ? nil : path
        }
    }

    /// The start time of `pid` in nanoseconds since boot (`/proc/PID/stat`, field 22, in clock ticks).
    static func startTime(_ pid: Int32) -> UInt64? {
        guard let text = ProcFS.read("/proc/\(pid)/stat"), let close = text.lastIndex(of: ")") else { return nil }
        let fields = text[text.index(after: close)...].split(separator: " ")
        guard fields.count >= 20, let ticks = UInt64(fields[19]) else { return nil }
        let hz = UInt64(max(1, sysconf(Int32(_SC_CLK_TCK))))
        return ticks * (1_000_000_000 / hz)
    }
}

/// A file as the kernel describes it, for the checks that need it to be root's.
struct InstalledFile: Hashable, Sendable {
    var path: String
    var owner: UInt32
    var mode: UInt32
    var regular: Bool

    /// A regular file owned by root that no one else may write.
    var isRootOwned: Bool { regular && owner == 0 && mode & 0o022 == 0 }

    /// The file at `path`, not following a final symlink.
    static func read(_ path: String) -> InstalledFile? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        return InstalledFile(path: path, owner: st.st_uid, mode: UInt32(st.st_mode) & 0o7777,
                             regular: (st.st_mode & S_IFMT) == S_IFREG)
    }

    /// The executable `pid` runs, by its real path.
    static func executable(of pid: Int32) -> InstalledFile? {
        guard let path = ProcFS().executable(pid) else { return nil }
        return read(path)
    }
}

/// The owner file in the store: the one user besides root the production daemon serves, set at install by root
/// (`corn-controld --set-owner USER`). Taken only from a root-owned file no one else may write, in the root-only store.
enum OwnerFile {
    static let name = "owner"

    /// The owner in `contents` of `file`, `nil` when the file isn't root's or doesn't hold a user ID other than root.
    static func parse(_ contents: String, file: InstalledFile) -> UInt32? {
        guard file.isRootOwned, let uid = UInt32(contents.trimmingCharacters(in: .whitespacesAndNewlines)), uid != 0
        else { return nil }
        return uid
    }

    /// The owner of the store at `directory`.
    static func read(directory: URL) -> UInt32? {
        let path = directory.appendingPathComponent(name).path
        guard let file = InstalledFile.read(path), file.regular, let text = ProcFS.read(path) else { return nil }
        return parse(text, file: file)
    }

    /// Writes the owner (root only).
    static func write(_ uid: UInt32, directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let url = directory.appendingPathComponent(name)
        let tmp = directory.appendingPathComponent(".\(name).tmp")
        try? FileManager.default.removeItem(at: tmp)
        guard FileManager.default.createFile(atPath: tmp.path, contents: Data("\(uid)\n".utf8),
                                             attributes: [.posixPermissions: 0o644])
        else { throw SocketError("can't write \(tmp.path)") }
        guard rename(tmp.path, url.path) == 0 else { throw SocketError("can't write \(url.path): \(String(cString: strerror(errno)))") }
    }

    /// The user ID of `user` (a name or a number).
    static func uid(of user: String) -> UInt32? {
        if let n = UInt32(user) { return n }
        guard let pw = getpwnam(user) else { return nil }
        return pw.pointee.pw_uid
    }
}
