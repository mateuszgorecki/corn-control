// macOS only: these build, sign and run app bundles; `PlatformTests` covers `RunningCode` on Linux.
#if canImport(Security)
import Foundation
import Testing

@testable import CornCore

/// `RunningCode` on real processes: an agent bundle built and signed (ad hoc) here, running, and an update
/// that moves in a whole bundle prepared before the agent started, the way an updater installs one.
@Suite(.serialized) struct RunningCodeTests {
    /// Builds `name.app` in `dir` whose executable waits for a signal; `variant` makes its code differ.
    func bundle(_ name: String, in dir: URL, variant: Int) throws -> URL {
        let app = dir.appendingPathComponent(name + ".app")
        let macos = app.appendingPathComponent("Contents/MacOS")
        try FileManager.default.createDirectory(at: macos, withIntermediateDirectories: true)
        let source = dir.appendingPathComponent("agent\(variant).c")
        try "#include <unistd.h>\nint variant = \(variant);\nint main(void) { for (;;) pause(); }\n"
            .write(to: source, atomically: true, encoding: .utf8)
        try run("/usr/bin/cc", [source.path, "-o", macos.appendingPathComponent("agent").path])
        let plist: [String: String] = ["CFBundleIdentifier": "org.example.agent", "CFBundleExecutable": "agent"]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Contents/Info.plist"))
        try run("/usr/bin/codesign", ["-f", "-s", "-", app.path])
        return app
    }

    func run(_ tool: String, _ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        #expect(p.terminationStatus == 0, "\(tool) \(args)")
    }

    /// Starts the agent at `app`, runs `body` with its pid, and ends it.
    func running(_ app: URL, _ body: (Int32) throws -> Void) throws {
        let p = Process()
        p.executableURL = app.appendingPathComponent("Contents/MacOS/agent")
        try p.run()
        defer { p.terminate(); p.waitUntilExit() }
        Thread.sleep(forTimeInterval: 0.3)
        try body(p.processIdentifier)
    }

    func workFolder() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("corn-running-code-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.resolvingSymlinksInPath()
    }

    @Test func aWholeBundlePreparedEarlierAndMovedInWithTheOldOneDeletedCounts() throws {
        let dir = try workFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        // Prepared before the agent starts, so none of its files changes after the agent's start.
        let staged = try bundle("Staged", in: dir, variant: 2)
        let app = try bundle("CornControlAgent", in: dir, variant: 1)
        try running(app) { pid in
            #expect(!RunningCode.changedOnDisk(pid: pid))
            let old = dir.appendingPathComponent("Old.app")
            try FileManager.default.moveItem(at: app, to: old)
            try FileManager.default.moveItem(at: staged, to: app)
            try FileManager.default.removeItem(at: old)
            #expect(RunningCode.changedOnDisk(pid: pid))
        }
    }

    @Test func anExecutableMovedOverTheRunningOneCounts() throws {
        let dir = try workFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let other = try bundle("Other", in: dir, variant: 2)
        let app = try bundle("CornControlAgent", in: dir, variant: 1)
        try running(app) { pid in
            try FileManager.default.removeItem(at: app.appendingPathComponent("Contents/_CodeSignature"))
            try FileManager.default.moveItem(at: other.appendingPathComponent("Contents/_CodeSignature"),
                                             to: app.appendingPathComponent("Contents/_CodeSignature"))
            let exe = app.appendingPathComponent("Contents/MacOS/agent")
            _ = try FileManager.default.replaceItemAt(exe, withItemAt: other.appendingPathComponent("Contents/MacOS/agent"))
            #expect(RunningCode.changedOnDisk(pid: pid))
        }
    }

    @Test func aBundleMovedAsideAndKeptStillMatches() throws {
        // The process follows its moved file: its code matches, it isn't refused, and it no longer runs from
        // the agent's path, so `StaleAgents` leaves it to its own update exit.
        let dir = try workFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let staged = try bundle("Staged", in: dir, variant: 2)
        let app = try bundle("CornControlAgent", in: dir, variant: 1)
        try running(app) { pid in
            try FileManager.default.moveItem(at: app, to: dir.appendingPathComponent("Old.app"))
            try FileManager.default.moveItem(at: staged, to: app)
            #expect(!RunningCode.changedOnDisk(pid: pid))
        }
    }
}
#endif
