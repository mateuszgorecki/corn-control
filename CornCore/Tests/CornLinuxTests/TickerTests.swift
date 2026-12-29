@testable import corn_controld
import Foundation
import Glibc
import Testing

@Suite struct TickerTests {
    @Test func resumeIsNoticedFromTheBootClock() {
        var wake = WakeDetector()
        let r1 = wake.observe(SleepClocks(boot: 100, monotonic: 90)); #expect(!r1)
        // Awake: both clocks move together.
        let r2 = wake.observe(SleepClocks(boot: 102, monotonic: 92)); #expect(!r2)
        let r3 = wake.observe(SleepClocks(boot: 104.2, monotonic: 94.0)); #expect(!r3)
        // Suspended for an hour: the boot clock ran on, the monotonic clock didn't.
        let r4 = wake.observe(SleepClocks(boot: 3706, monotonic: 96)); #expect(r4)
        let r5 = wake.observe(SleepClocks(boot: 3708, monotonic: 98)); #expect(!r5)
    }

    @Test func aClockChangeIsTheCancelledTimer() {
        #expect(MinuteTimer.reason(read: 8, errno: 0) == "minute")
        #expect(MinuteTimer.reason(read: -1, errno: ECANCELED) == "clock change")
        #expect(MinuteTimer.reason(read: -1, errno: EAGAIN) == nil)
    }

    @Test func theTimerIsSetForTrustedTimesNextMinute() {
        let wall = Date(timeIntervalSince1970: 1_000_000_000)
        // Trusted time equal to the wall clock, 20 s into a minute: 40 s ahead.
        let trusted = Date(timeIntervalSince1970: 1_799_999_940 + 20)
        #expect(abs(MinuteTimer.wallDeadline(trusted: trusted, wall: wall).timeIntervalSince(wall) - 40.05) < 0.001)
        // At the boundary itself: the next one.
        let boundary = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(abs(MinuteTimer.wallDeadline(trusted: boundary, wall: wall).timeIntervalSince(wall) - 60.05) < 0.001)
    }

    final class Box: @unchecked Sendable {
        let lock = NSLock()
        var reasons: [String] = []
        var clocks = SleepClocks(boot: 1000, monotonic: 1000)
        func add(_ r: String) { lock.withLock { reasons.append(r) } }
        var all: [String] { lock.withLock { reasons } }
    }

    func waitFor(_ reason: String, in box: Box, seconds: Double = 3) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if box.all.contains(reason) { return true }
            usleep(20000)
        }
        return false
    }

    /// The real ticker: a start tick, a wake tick when the boot clock jumps, a tick when `localtime` is replaced.
    @Test func theTickerTicksOnStartWakeAndTimeZoneChange() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("corn-tz-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let box = Box()
        let queue = DispatchQueue(label: "ticker-test")
        let ticker = Ticker(queue: queue, now: { Date() }, clocks: { box.lock.withLock { box.clocks } }, wakeCheck: 0.1,
                            timeZoneFolder: folder.path) { box.add($0) }
        ticker.start()
        #expect(waitFor("start", in: box))
        box.lock.withLock { box.clocks = SleepClocks(boot: 5000, monotonic: 1001) }
        #expect(waitFor("wake", in: box))
        try Data("UTC".utf8).write(to: folder.appendingPathComponent("unrelated"))
        usleep(200_000)
        #expect(!box.all.contains("time zone change"))
        try Data("TZif".utf8).write(to: folder.appendingPathComponent("localtime"))
        #expect(waitFor("time zone change", in: box))
        withExtendedLifetime(ticker) {}
    }

    /// Network time moves trusted time to 0.3 s before a minute boundary; the tick after it re-arms the timer for
    /// that boundary, which comes long before the one the timer was set for.
    @Test func aTickAfterNetworkTimeReArmsForTheCorrectedMinute() throws {
        final class Offset: @unchecked Sendable {
            let lock = NSLock()
            var seconds: TimeInterval = 0
        }
        let offset = Offset()
        func secondsIntoMinute(_ wanted: TimeInterval) -> TimeInterval {
            wanted - Date().timeIntervalSince1970.truncatingRemainder(dividingBy: 60)
        }
        // Trusted time 10 s into its minute: the first boundary is 50 s away.
        offset.seconds = secondsIntoMinute(10)
        let box = Box()
        let queue = DispatchQueue(label: "ticker-rearm-test")
        let ticker = Ticker(queue: queue, now: { Date().addingTimeInterval(offset.lock.withLock { offset.seconds }) },
                            timeZoneFolder: FileManager.default.temporaryDirectory.path) { box.add($0) }
        ticker.start()
        #expect(waitFor("start", in: box))
        queue.sync {
            offset.lock.withLock { offset.seconds = secondsIntoMinute(59.7) }
            ticker.fire("network time")
        }
        #expect(waitFor("minute", in: box, seconds: 2))
        withExtendedLifetime(ticker) {}
    }
}
