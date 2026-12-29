#if os(Linux)
import Foundation
import Testing

/// Copies a program that a test then runs. The copy is written by a `cp` child process, never through a descriptor
/// of the test process: a parallel test that forks while such a descriptor is open hands its child a writable
/// descriptor of the file, and the kernel then refuses to run the copy ("Text file busy") for as long as that child
/// keeps it. A `cp` child's descriptor dies with `cp`, before this returns.
enum ExecutableCopy {
    static func make(from source: String, to destination: URL) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/cp")
        p.arguments = ["--", source, destination.path]
        try p.run()
        p.waitUntilExit()
        try #require(p.terminationStatus == 0, "cp \(source) \(destination.path)")
        try #require(chmod(destination.path, 0o755) == 0)
    }
}
#endif
