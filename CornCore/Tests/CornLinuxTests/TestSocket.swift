import Foundation
import Glibc

/// Unix sockets for tests. A socket's path has to fit in `sun_path` (108 bytes), which a long `TMPDIR` alone may
/// fill, so they live in a short folder under /tmp, and a path that doesn't fit is an error, not a write past the end.
enum TestSocket {
    struct Failure: Error { var description: String }

    /// A new folder `/tmp/corn-XXXXXX`; the test removes it.
    static func folder() throws -> URL {
        var template = Array("/tmp/corn-XXXXXX".utf8CString)
        guard mkdtemp(&template) != nil else { throw Failure(description: "no temporary folder in /tmp") }
        return URL(fileURLWithPath: String(decoding: template.dropLast().map { UInt8(bitPattern: $0) }, as: UTF8.self), isDirectory: true)
    }

    static func address(_ path: String) throws -> sockaddr_un {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { throw Failure(description: "socket path too long: \(path)") }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        return address
    }

    /// Calls `connect` or `bind` with the address of `path`.
    static func call(_ path: String, _ f: (UnsafePointer<sockaddr>, socklen_t) -> Int32) throws -> Int32 {
        var address = try address(path)
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { f($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
    }

    /// Whether something at `path` takes a connection now.
    static func answers(at path: String) throws -> Bool {
        let fd = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
        defer { close(fd) }
        return try call(path) { connect(fd, $0, $1) } == 0
    }

    /// A socket that listens at `path`, and accepts only when the test does.
    static func listen(at path: String, backlog: Int32) throws -> Int32 {
        let fd = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
        guard fd >= 0, try call(path, { bind(fd, $0, $1) }) == 0, Glibc.listen(fd, backlog) == 0 else {
            throw Failure(description: "can't listen at \(path): \(String(cString: strerror(errno)))")
        }
        return fd
    }
}
