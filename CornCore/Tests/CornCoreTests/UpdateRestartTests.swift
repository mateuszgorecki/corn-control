import Foundation
import Testing

@testable import CornCore

/// The daemon and the agent exit for a replaced executable, and the daemon's restart for it is no outage.
@Suite struct UpdateRestartTests {
    let old = ExecutableStamp(device: 1, inode: 100, size: 4096, modified: 1_000)
    let new = ExecutableStamp(device: 1, inode: 200, size: 5120, modified: 2_000)

    /// What `check` answers for each reading in turn, from a watch started on `running`.
    func answers(running: ExecutableStamp?, _ readings: [ExecutableStamp?]) -> [Bool] {
        var watch = BinaryWatch(running: running)
        return readings.map { watch.check($0) }
    }

    @Test func anUnchangedFileNeverExits() {
        #expect(answers(running: old, [old, old, old, old, old]) == [false, false, false, false, false])
    }

    @Test func aReplacedFileExitsOnceItReadsTheSameTwice() {
        var watch = BinaryWatch(running: old)
        let first = watch.check(new)
        #expect(!first)
        #expect(watch.replacement == new)
        #expect(answers(running: old, [new, new]) == [false, true])
    }

    @Test func aFileStillChangingWaits() {
        let partial = ExecutableStamp(device: 1, inode: 200, size: 1024, modified: 1_500)
        #expect(answers(running: old, [partial, new, new]) == [false, false, true])
        // Back to the old file before the second reading: nothing to do.
        #expect(answers(running: old, [new, old, new]) == [false, false, false])
    }

    @Test func anUnreadableFileNeverExits() {
        // Gone or unreadable in the middle of a replacement: wait, and start over once it is back.
        #expect(answers(running: old, [new, nil, new, new]) == [false, false, false, true])
        var watch = BinaryWatch(running: old)
        _ = watch.check(new)
        _ = watch.check(nil)
        #expect(watch.replacement == nil)
        // Unreadable for good: never an exit, however often it is read.
        #expect(answers(running: old, Array(repeating: nil, count: 10)) == Array(repeating: false, count: 10))
        // A process that couldn't read its own file at start never exits, so it can't loop through restarts.
        #expect(answers(running: nil, [new, new, new, old, old, nil]) == Array(repeating: false, count: 6))
    }

    @Test func stampsFollowTheFileOnDisk() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("corn-binary-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("corn-controld").path
        try Data("version 1".utf8).write(to: URL(fileURLWithPath: path))
        let first = try #require(ExecutableStamp.read(path: path))
        #expect(ExecutableStamp.read(path: path) == first)
        // An update moves a new file into place, as a bundle replacement does.
        let staged = dir.appendingPathComponent("staged").path
        try Data("version 2".utf8).write(to: URL(fileURLWithPath: staged))
        #expect(rename(staged, path) == 0)
        let second = try #require(ExecutableStamp.read(path: path))
        #expect(second != first)
        #expect(answers(running: first, [ExecutableStamp.read(path: path), ExecutableStamp.read(path: path)]) == [false, true])
        // Missing files and folders are unreadable.
        #expect(ExecutableStamp.read(path: dir.appendingPathComponent("missing").path) == nil)
        #expect(ExecutableStamp.read(path: dir.path) == nil)
    }

    // MARK: The watcher on a real file

    /// Calls the watcher's callback reports, from its queue.
    final class Calls: @unchecked Sendable {
        private var times: [TimeInterval] = []
        private let lock = NSLock()
        func add(_ t: TimeInterval) { lock.withLock { times.append(t) } }
        var all: [TimeInterval] { lock.withLock { times } }
    }

    /// Waits up to `seconds` for `done`.
    func wait(_ seconds: TimeInterval, until done: () -> Bool) async {
        let end = Date() + seconds
        while !done(), Date() < end { try? await Task.sleep(for: .milliseconds(50)) }
    }

    @Test func aReplacementIsNoticedAtOnceNotAtThePoll() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("corn-watch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("corn-controld").path
        try Data("version 1".utf8).write(to: URL(fileURLWithPath: path))
        let calls = Calls()
        let watcher = BinaryWatcher(queue: DispatchQueue(label: "test.watch"), path: path) { calls.add($0) }
        #expect(watcher.watching)
        watcher.start()
        #expect(watcher.hasEvents)
        // Activity in the folder that leaves the executable alone never calls it.
        try Data("other".utf8).write(to: dir.appendingPathComponent("unrelated"))
        try await Task.sleep(for: .seconds(2))
        #expect(calls.all.isEmpty)
        // An update moves a new file into place: called within seconds, long before the 15 s poll.
        let staged = dir.appendingPathComponent("staged").path
        try Data("version 2".utf8).write(to: URL(fileURLWithPath: staged))
        let moved = Date()
        #expect(rename(staged, path) == 0)
        await wait(10) { !calls.all.isEmpty }
        let first = try #require(calls.all.first)
        #expect(Date().timeIntervalSince(moved) < 5)
        // Two readings `settle` apart: the time it reports runs from the first one.
        #expect(first >= BinaryWatcher.settle * 0.9 && first < 5)
    }

    @Test func aNudgeOnlyChecks() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("corn-nudge-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("corn-controld").path
        try Data("version 1".utf8).write(to: URL(fileURLWithPath: path))
        let calls = Calls()
        // Not started: no events, no poll; only the nudge reads the file.
        let watcher = BinaryWatcher(queue: DispatchQueue(label: "test.nudge"), path: path) { calls.add($0) }
        // The file unchanged: a nudge does nothing, however often it comes.
        for _ in 0..<5 { watcher.checkNow() }
        try await Task.sleep(for: .seconds(BinaryWatcher.settle + 0.5))
        #expect(calls.all.isEmpty)
        // Replaced: one nudge takes the first reading and the second follows after `settle`.
        try Data("version 2, longer".utf8).write(to: URL(fileURLWithPath: path + ".new"))
        #expect(rename(path + ".new", path) == 0)
        watcher.checkNow()
        await wait(5) { !calls.all.isEmpty }
        #expect(calls.all.count == 1)
    }

    // MARK: Outages

    let t0 = Date(timeIntervalSince1970: 1_796_000_000)

    @Test func aRestartForAnUpdateIsNoOutage() throws {
        let earlier = DaemonOutage(from: t0 - 7200, to: t0 - 3600)
        // The daemon marks its exit for an update in the last heartbeat.
        let exiting = Heartbeat(at: t0, outages: [earlier], updateExit: t0)
        let decoded = try JSONDecoder().decode(Heartbeat.self, from: JSONEncoder().encode(exiting))
        #expect(decoded == exiting)
        // A slow first launch of the new binary (past the ordinary threshold) is no outage, and the mark is cleared.
        let started = Heartbeat.started(at: t0 + 90, saved: decoded)
        #expect(started.outages == [earlier])
        #expect(started.updateExit == nil)
        #expect(started.at == t0 + 90)
        // The same gap without the mark is one.
        let crash = Heartbeat.started(at: t0 + 90, saved: Heartbeat(at: t0, outages: [earlier]))
        #expect(crash.outages == [earlier, DaemonOutage(from: t0, to: t0 + 90)])
        // A new binary that didn't come back within the grace was an outage after all.
        let late = Heartbeat.started(at: t0 + Heartbeat.updateRestartGrace + 1, saved: exiting)
        #expect(late.outages.last == DaemonOutage(from: t0, to: t0 + Heartbeat.updateRestartGrace + 1))
        // The mark covers one start only: a later gap counts again.
        let again = Heartbeat.started(at: t0 + 90 + 60, saved: started)
        #expect(again.outages.count == 2)
        // A heartbeat written before the mark existed still decodes.
        let older = try JSONDecoder().decode(Heartbeat.self, from: Data(#"{"at": 0}"#.utf8))
        #expect(older.updateExit == nil)
    }
}

/// The daemon's update exit waits for the guard's writes and stays up when a save fails.
@Suite struct UpdateHandoffTests {
    struct Failure: Error, CustomStringConvertible { var description = "disk full" }

    @Test func everythingSavedAfterTheGuardDrainedExits() {
        var steps: [String] = []
        let at = Date(timeIntervalSince1970: 1_796_000_000)
        var stamps: [Date] = []
        let outcome = UpdateHandoff.prepare(blocked: nil, drain: { steps.append("drain") }, now: {
            steps.append("now")
            return at
        }, saves: [
            ("the clock", { stamps.append($0); steps.append("clock") }), ("the state", { stamps.append($0); steps.append("state") }),
            ("the heartbeat", { stamps.append($0); steps.append("heartbeat") }),
        ])
        #expect(outcome == .exit)
        // The time is read once, after the drain, and every save gets it.
        #expect(steps == ["drain", "now", "clock", "state", "heartbeat"])
        #expect(stamps == [at, at, at])
    }

    @Test func aFailedSaveStaysUp() {
        var steps: [String] = []
        let outcome = UpdateHandoff.prepare(blocked: nil, drain: { steps.append("drain") }, now: { Date() }, saves: [
            ("the clock", { _ in steps.append("clock") }), ("the state", { _ in throw Failure() }),
            ("the heartbeat", { _ in steps.append("heartbeat") }),
        ])
        #expect(outcome == .stay("can't save the state: disk full"))
        // Nothing after the failed save is written: no update-exit heartbeat for a daemon that stays.
        #expect(steps == ["drain", "clock"])
    }

    @Test func aBlockedExitTouchesNothing() {
        var steps: [String] = []
        let outcome = UpdateHandoff.prepare(blocked: "a migration is under way", drain: { steps.append("drain") },
                                            now: { steps.append("now"); return Date() },
                                            saves: [("the state", { _ in steps.append("state") })])
        #expect(outcome == .stay("a migration is under way"))
        #expect(steps.isEmpty)
    }

    @Test func drainingWaitsForTheGuardsWriteInFlight() {
        // A guarded write on its own serial queue: lift the flag, write, set the flag again.
        let guardQueue = DispatchQueue(label: "test.guard")
        let flag = Mutex(true)
        let started = DispatchSemaphore(value: 0)
        guardQueue.async {
            flag.set(false)
            started.signal()
            Thread.sleep(forTimeInterval: 0.2)
            flag.set(true)
        }
        started.wait()
        var flaggedAtSave: Bool?
        let outcome = UpdateHandoff.prepare(blocked: nil, drain: { guardQueue.sync {} }, now: { Date() },
                                            saves: [("the state", { _ in flaggedAtSave = flag.get() })])
        #expect(outcome == .exit)
        #expect(flaggedAtSave == true)
    }

    final class Mutex<T>: @unchecked Sendable {
        private var value: T
        private let lock = NSLock()
        init(_ value: T) { self.value = value }
        func get() -> T { lock.withLock { value } }
        func set(_ v: T) { lock.withLock { value = v } }
    }
}

@Suite struct AgentUpdateExitTests {
    @Test func theAgentExitsOnlyWithNothingUnreported() {
        #expect(AgentUpdateExit.next(recorded: true, unreported: false, attempt: 1) == .exit)
        #expect(AgentUpdateExit.next(recorded: true, unreported: true, attempt: 1) == .reportAgain)
        #expect(AgentUpdateExit.next(recorded: true, unreported: true, attempt: AgentUpdateExit.attempts) == .wait)
        // A report that didn't reach the daemon never exits, unless the daemon refuses this agent for good
        // (`UpdateSilenceTests`).
        #expect(AgentUpdateExit.next(recorded: false, unreported: false, attempt: 1) == .wait)
        #expect(AgentUpdateExit.next(recorded: false, unreported: true, attempt: 1) == .wait)
    }
}
