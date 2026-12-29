import CornCore
import Foundation
#if canImport(Glibc)
import Glibc
#endif

/// Synchronous client of the daemon's Unix socket for `cornctl` (and, from stage 3, the agent): one request per
/// connection, the whole exchange bounded by `timeout`.
public struct SocketClient: DaemonConnection {
    public var path: String
    public var timeout: TimeInterval
    public var limit: Int

    public var serviceName: String { path }

    public init(path: String, timeout: TimeInterval = 10, limit: Int = Frame.maxSize) {
        self.path = path
        self.timeout = timeout
        self.limit = limit
    }

    public func send(_ request: DaemonRequest) throws -> DaemonReply {
        let reply = try exchange(DaemonWire.encode(request))
        do { return try DaemonWire.decode(DaemonReply.self, from: reply) } catch {
            throw SocketError("corn-controld (\(path)) sent a reply this cornctl can't read: \(error)")
        }
    }

    /// Sends one framed payload and returns the payload of the reply.
    public func exchange(_ payload: Data) throws -> Data {
        let deadline = DispatchTime.now() + timeout
        let fd = try UnixSocket.make()
        defer { close(fd) }
        try connect(fd, deadline: deadline)
        let frame = try Frame.encode(payload, limit: limit)
        // The daemon may refuse before reading the request (a user it doesn't serve) and close: a failed write
        // still reads the reply it left.
        _ = try? write(frame, to: fd, deadline: deadline)
        return try read(fd, deadline: deadline)
    }

    private func connect(_ fd: Int32, deadline: DispatchTime) throws {
        let result = try UnixSocket.withAddress(path) { Glibc.connect(fd, $0, $1) }
        if result == 0 { return }
        switch errno {
        case EAGAIN, EINPROGRESS:
            // The daemon's backlog is full: wait for room until the deadline.
            guard try UnixSocket.wait(fd, Int16(POLLOUT), until: deadline) else { throw timedOut("accept the connection") }
            var error: Int32 = 0
            var size = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &size)
            guard error == 0 else { throw SocketError("can't reach corn-controld at \(path): \(String(cString: strerror(error)))") }
        case ENOENT, ECONNREFUSED:
            throw SocketError("can't reach corn-controld at \(path): it isn't running (\(String(cString: strerror(errno))))")
        default:
            throw SocketError.errno("can't reach corn-controld at \(path)")
        }
    }

    private func write(_ data: Data, to fd: Int32, deadline: DispatchTime) throws {
        var sent = 0
        while sent < data.count {
            let n = data.withUnsafeBytes { Glibc.send(fd, $0.baseAddress! + sent, data.count - sent, Int32(MSG_NOSIGNAL)) }
            if n > 0 {
                sent += n
            } else if n < 0, errno == EAGAIN || errno == EINTR {
                guard try UnixSocket.wait(fd, Int16(POLLOUT), until: deadline) else { throw timedOut("take the request") }
            } else {
                throw SocketError.errno("can't send the request to corn-controld")
            }
        }
    }

    private func read(_ fd: Int32, deadline: DispatchTime) throws -> Data {
        var reader = FrameReader(limit: limit)
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = recv(fd, &buffer, buffer.count, 0)
            if n > 0 {
                if let payload = try reader.append(buffer[..<n]) { return payload }
            } else if n == 0 {
                throw SocketError("corn-controld (\(path)) closed the connection without an answer")
            } else if errno == EAGAIN || errno == EINTR {
                guard try UnixSocket.wait(fd, Int16(POLLIN), until: deadline) else { throw timedOut("answer") }
            } else {
                throw SocketError.errno("can't read corn-controld's answer")
            }
        }
    }

    private func timedOut(_ what: String) -> SocketError {
        SocketError("corn-controld (\(path)) did not \(what) in \(Int(timeout)) s")
    }
}
