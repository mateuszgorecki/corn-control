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
