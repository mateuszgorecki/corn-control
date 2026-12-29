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
/// refused. Requests only the agent sends (`isAgentOnly`, usage reports) are taken only from a process whose
/// executable is a root-owned installed file the user can't write.
///
/// Compared with macOS, where the daemon checks the code signature of every client against our team: here any
/// program the owner runs may send what `cornctl` sends. That gives it nothing the owner can't do with `cornctl`,
/// since the lock rules apply to every request. The agent check stops a script of the owner's from faking usage
/// reports (which would keep allowances running), but not one that takes over the real agent process (`ptrace`
/// by the same user, where the kernel allows it), which the macOS hardened runtime prevents; and the executable is
/// read from `/proc` after the connection was made, so a client that `exec`s the real agent keeps its socket but
/// then runs the agent's code, not its own.
struct PeerPolicy: Sendable {
    /// How agent-only requests are checked.
    enum AgentCheck: Sendable {
        /// Any served client (the dev daemon, as on macOS).
        case anyClient
        /// Only these installed executables; empty until there is a Linux agent, so they are all refused.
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

    /// Why `request` from `peer` (already served) is refused, `nil` when it is taken. `executable` reads the
    /// executable of a pid.
    func refusal(for request: DaemonRequest, from peer: PeerCredentials,
                 executable: (Int32) -> InstalledFile?) -> String? {
        guard request.isAgentOnly, case let .installed(paths) = agent else { return nil }
        if paths.isEmpty { return "usage reports are taken only from corn-control's agent, which Linux doesn't have yet" }
        guard let file = executable(peer.pid), paths.contains(file.path), file.isRootOwned else {
            return "usage reports are taken only from corn-control's installed agent"
        }
        return nil
    }
}

extension DaemonRequest {
    /// Requests only the agent sends.
    var isAgentOnly: Bool {
        if case .reportUsage = self { return true }
        return false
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
