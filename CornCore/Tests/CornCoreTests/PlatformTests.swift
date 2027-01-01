import Foundation
import Testing

@testable import CornCore

/// The pieces that differ between macOS and Linux.
@Suite struct PlatformTests {
    @Test func theSleepInclusiveClockIsTheOneThatCountsSleep() {
        #if os(Linux)
        // `CLOCK_MONOTONIC` and `CLOCK_MONOTONIC_RAW` stop during suspend here; only `CLOCK_BOOTTIME` runs through it.
        #expect(SleepInclusiveClock.id(CLOCK_MONOTONIC) == CLOCK_BOOTTIME)
        #expect(SleepInclusiveClock.id(CLOCK_MONOTONIC_RAW) == CLOCK_BOOTTIME)
        #else
        #expect(SleepInclusiveClock.id(CLOCK_MONOTONIC) == CLOCK_MONOTONIC)
        #expect(SleepInclusiveClock.id(CLOCK_MONOTONIC_RAW) == CLOCK_MONOTONIC_RAW)
        #endif
    }

    #if os(Linux)
    @Test func theClocksTheCoreReadsAreTheSleepInclusiveOne() {
        // The daemon's time anchor and the status clock read `CLOCK_BOOTTIME` here: all three readings agree with
        // it, which they wouldn't with a clock that stops in suspend once the machine has slept at all.
        func boot() -> Double {
            var now = timespec()
            clock_gettime(CLOCK_BOOTTIME, &now)
            return Double(now.tv_sec) + Double(now.tv_nsec) / 1e9
        }
        let before = boot()
        let feed = PolicyFeed.monotonic()
        let status = DaemonTimeAnchor.monotonicNow()
        let after = boot()
        #expect(before <= feed && feed <= status && status <= after)
    }
    #endif

    @Test func aStampReadsTheModificationTimeInNanoseconds() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("corn-stamp-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        try Data("x".utf8).write(to: URL(fileURLWithPath: path))
        let when = Date(timeIntervalSince1970: 1_700_000_000.5)
        try FileManager.default.setAttributes([.modificationDate: when], ofItemAtPath: path)
        let stamp = try #require(ExecutableStamp.read(path: path))
        #expect(stamp.modified == 1_700_000_000_500_000_000)
        #expect(stamp.size == 1)
    }

    #if os(Linux)
    /// A process whose file is replaced or removed reads as changed through `/proc/<pid>/exe`.
    func running(_ file: URL, _ body: (Int32) throws -> Void) throws {
        let p = Process()
        p.executableURL = file
        p.arguments = ["30"]
        try p.run()
        defer { kill(p.processIdentifier, SIGKILL); p.waitUntilExit() }
        Thread.sleep(forTimeInterval: 0.2)
        try body(p.processIdentifier)
    }

    func copyOfSleep(in dir: URL) throws -> URL {
        // Named `sleep`: a multicall build of the tools picks what to do from its name.
        let copy = dir.appendingPathComponent("sleep")
        try ExecutableCopy.make(from: URL(fileURLWithPath: "/usr/bin/sleep").resolvingSymlinksInPath().path, to: copy)
        return copy
    }

    @Test func aReplacedExecutableCountsAsChangedOnDisk() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("corn-running-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = try copyOfSleep(in: dir)
        let other = dir.appendingPathComponent("other")
        try ExecutableCopy.make(from: file.path, to: other)
        try running(file) { pid in
            #expect(!RunningCode.changedOnDisk(pid: pid))
            #expect(rename(other.path, file.path) == 0)
            #expect(RunningCode.changedOnDisk(pid: pid))
        }
    }

    @Test func aDeletedExecutableCountsAsChangedOnDisk() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("corn-running-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = try copyOfSleep(in: dir)
        try running(file) { pid in
            try FileManager.default.removeItem(at: file)
            #expect(RunningCode.changedOnDisk(pid: pid))
        }
    }

    @Test func anExecutableMovedAsideAndKeptStillMatches() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("corn-running-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = try copyOfSleep(in: dir)
        try running(file) { pid in
            try FileManager.default.moveItem(at: file, to: dir.appendingPathComponent("old"))
            #expect(!RunningCode.changedOnDisk(pid: pid))
        }
    }

    @Test func aProcessThatCantBeReadIsNotChanged() {
        #expect(!RunningCode.changedOnDisk(pid: 0x7fff_fff0))
        #expect(!RunningCode.ownChangedOnDisk())
        #expect(RunningCode.changed(exeLink: "/opt/corn/agent (deleted)"))
        #expect(!RunningCode.changed(exeLink: "/opt/corn/agent"))
    }

    @Test func aBundleSwappedAboveTheExecutableIsNoticedAtOnce() async throws {
        // The folder the executable lives in is moved away and a prepared one moved in, the old one deleted.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("corn-swap-\(UUID().uuidString)")
        let bundle = root.appendingPathComponent("App/bin")
        let staged = root.appendingPathComponent("Staged/bin")
        for dir in [bundle, staged] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        defer { try? FileManager.default.removeItem(at: root) }
        let path = bundle.appendingPathComponent("corn-controld").path
        try Data("version 1".utf8).write(to: URL(fileURLWithPath: path))
        try Data("version 2, longer".utf8).write(to: staged.appendingPathComponent("corn-controld"))
        let calls = Locked<[TimeInterval]>([])
        let watcher = BinaryWatcher(queue: DispatchQueue(label: "test.swap"), path: path) { elapsed in calls.withLock { $0.append(elapsed) } }
        watcher.start()
        #expect(watcher.hasEvents)
        let app = root.appendingPathComponent("App")
        try FileManager.default.moveItem(at: app, to: root.appendingPathComponent("Old"))
        try FileManager.default.moveItem(at: root.appendingPathComponent("Staged"), to: app)
        try FileManager.default.removeItem(at: root.appendingPathComponent("Old"))
        let end = Date() + 5
        while calls.withLock({ $0.isEmpty }), Date() < end { try await Task.sleep(for: .milliseconds(50)) }
        #expect(!calls.withLock { $0.isEmpty })
    }

    @Test func otherActivityInAFolderAboveIsNotAnEvent() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("corn-quiet-\(UUID().uuidString)")
        let bundle = root.appendingPathComponent("App")
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let fired = Locked(0)
        let watch = try #require(InotifyWatch(folder: bundle.path, queue: DispatchQueue(label: "test.quiet")) { fired.withLock { $0 += 1 } })
        try Data("x".utf8).write(to: root.appendingPathComponent("unrelated"))
        try FileManager.default.createDirectory(at: root.appendingPathComponent("other"), withIntermediateDirectories: true)
        try await Task.sleep(for: .seconds(InotifyWatch.latency + 0.5))
        #expect(fired.withLock { $0 } == 0)
        // Moved in, so it is a single event: a file written in place gives several (created, written, closed), which on
        // a loaded machine may lie further apart than the latency and then rightly count as two bursts.
        try FileManager.default.moveItem(at: root.appendingPathComponent("unrelated"), to: bundle.appendingPathComponent("inside"))
        let end = Date() + 10
        while fired.withLock({ $0 }) == 0, Date() < end { try await Task.sleep(for: .milliseconds(50)) }
        try await Task.sleep(for: .seconds(InotifyWatch.latency + 0.5))
        #expect(fired.withLock { $0 } == 1)
        withExtendedLifetime(watch) {}
    }
    #endif
}

/// A value shared between the test and the queue it watches on.
final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func withLock<R>(_ body: (inout Value) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}
