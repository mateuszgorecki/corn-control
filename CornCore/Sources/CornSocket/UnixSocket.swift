import CornCore
import Foundation
#if canImport(Glibc)
import Glibc
#endif

/// Where the daemon's socket lives.
public enum DaemonSocket {
    /// The production daemon's socket (its folder is created by systemd's `RuntimeDirectory=`).
    public static let production = "/run/corn-control/daemon.sock"

    /// The socket of a dev daemon serving the store in `directory`: inside the store, so both sides find it from
    /// the same `--dev DIR`.
    public static func dev(directory: URL) -> String {
        directory.standardizedFileURL.resolvingSymlinksInPath().appendingPathComponent("daemon.sock").path
    }
}

/// The kernel's record of who is on the other end of a Unix socket (`SO_PEERCRED`), taken when it connected.
/// Not something the client can claim: the kernel fills it in.
public struct PeerCredentials: Hashable, Sendable {
    public var pid: Int32
    public var uid: UInt32
    public var gid: UInt32
    /// When the server accepted the connection, in nanoseconds since boot (`CLOCK_BOOTTIME`, the clock process
    /// start times count on); `nil` when not recorded. A process that holds `pid` but started later is not the peer.
    public var acceptedAt: UInt64?

    public init(pid: Int32, uid: UInt32, gid: UInt32, acceptedAt: UInt64? = nil) {
        self.pid = pid
        self.uid = uid
        self.gid = gid
        self.acceptedAt = acceptedAt
    }

    /// Nanoseconds since boot now (`CLOCK_BOOTTIME`).
    public static func bootTime() -> UInt64 {
        var now = timespec()
        clock_gettime(CLOCK_BOOTTIME, &now)
        return UInt64(now.tv_sec) * 1_000_000_000 + UInt64(now.tv_nsec)
    }
}

public struct SocketError: Error, CustomStringConvertible {
    public var description: String

    public init(_ description: String) {
        self.description = description
    }

    /// `what` failed with the current `errno`.
    static func errno(_ what: String) -> SocketError {
        SocketError("\(what): \(String(cString: strerror(Glibc.errno)))")
    }
}

enum UnixSocket {
    /// `sockaddr_un.sun_path` holds this many bytes, the terminating NUL included.
    static let pathCapacity = MemoryLayout.size(ofValue: sockaddr_un().sun_path)

    /// A stream socket, close-on-exec, non-blocking.
    static func make() throws -> Int32 {
        let fd = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue) | Int32(SOCK_CLOEXEC.rawValue) | Int32(SOCK_NONBLOCK.rawValue), 0)
        guard fd >= 0 else { throw SocketError.errno("can't create a socket") }
        return fd
    }

    /// Calls `body` with the address of `path`; throws when the path doesn't fit.
    static func withAddress<T>(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> T) throws -> T {
        let bytes = Array(path.utf8)
        guard !bytes.isEmpty, bytes.count < pathCapacity else {
            throw SocketError("the socket path \(path) is longer than \(pathCapacity - 1) bytes")
        }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
    }

    /// `struct ucred` from `<sys/socket.h>` (it needs `_GNU_SOURCE`, so it is spelled out here).
    private struct UCred {
        var pid: Int32 = 0
        var uid: UInt32 = 0
        var gid: UInt32 = 0
    }

    /// Who connected on `fd`, from the kernel.
    static func peer(_ fd: Int32) -> PeerCredentials? {
        var cred = UCred()
        var size = socklen_t(MemoryLayout<UCred>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &cred, &size) == 0, size == socklen_t(MemoryLayout<UCred>.size)
        else { return nil }
        return PeerCredentials(pid: cred.pid, uid: cred.uid, gid: cred.gid, acceptedAt: PeerCredentials.bootTime())
    }

    /// Waits until `fd` is ready for `events` or `deadline` passes; false on timeout.
    static func wait(_ fd: Int32, _ events: Int16, until deadline: DispatchTime) throws -> Bool {
        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline.uptimeNanoseconds else { return false }
            let ms = Int32(min(Int(Int32.max), Int((deadline.uptimeNanoseconds - now) / 1_000_000) + 1))
            var p = pollfd(fd: fd, events: events, revents: 0)
            let n = poll(&p, 1, ms)
            if n > 0 { return true }
            if n < 0, Glibc.errno != EINTR { throw SocketError.errno("poll failed") }
        }
    }
}
