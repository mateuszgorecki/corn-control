import CornCore
import Foundation
#if canImport(Glibc)
import Glibc
#endif

/// Calls `action` at every minute boundary, after a resume from suspend and when the clock or time zone changes
/// (the Linux counterpart of `Daemon/Sources/Ticker.swift`).
///
/// - Minutes: a `timerfd` on the wall clock set for the next boundary, with `TFD_TIMER_CANCEL_ON_SET`, so setting
///   the clock wakes it at once (the read fails with `ECANCELED`).
/// - Resume: no logind needed. `CLOCK_BOOTTIME` counts suspend and `CLOCK_MONOTONIC` doesn't, so the gap between
///   them grows by the time asleep; it is compared every `wakeCheck` seconds (`WakeDetector`).
/// - Time zone: inotify on `/etc` for `localtime` being written, replaced or removed.
final class Ticker: @unchecked Sendable {
    private let queue: DispatchQueue
    private let action: @Sendable (String) -> Void
    private let now: @Sendable () -> Date
    private let clocks: @Sendable () -> SleepClocks
    private let wakeCheck: TimeInterval
    private let timeZoneFolder: String
    private var minute: DispatchSourceRead?
    private var timerFD: Int32 = -1
    private var wakeTimer: DispatchSourceTimer?
    private var wake = WakeDetector()
    private var zone: DispatchSourceRead?

    /// `now` gives the time whose minutes the ticks follow (the daemon's trusted time); `clocks` and
    /// `timeZoneFolder` are the system's except in tests.
    init(queue: DispatchQueue, now: @escaping @Sendable () -> Date, clocks: @escaping @Sendable () -> SleepClocks = SleepClocks.read,
         wakeCheck: TimeInterval = 2, timeZoneFolder: String = "/etc", action: @escaping @Sendable (String) -> Void) {
        self.queue = queue
        self.now = now
        self.clocks = clocks
        self.wakeCheck = wakeCheck
        self.timeZoneFolder = timeZoneFolder
        self.action = action
    }

    func start() {
        queue.async { [self] in
            startMinutes()
            startWakeCheck()
            startTimeZoneWatch()
            fire("start")
        }
    }

    /// Runs the action and sets the timer for the next minute boundary of trusted time as it is now: also after
    /// network time corrected trusted time, whose minutes then no longer fall where the timer was set. On `queue`.
    func fire(_ reason: String) {
        action(reason)
        arm()
    }

    // MARK: Minutes and clock changes

    private func startMinutes() {
        let fd = c_timerfd_create(CLOCK_REALTIME, MinuteTimer.createFlags)
        guard fd >= 0 else {
            logError("timerfd_create failed (\(String(cString: strerror(errno)))): ticking every minute without it")
            return
        }
        timerFD = fd
        let s = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        s.setEventHandler { [weak self] in
            guard let self else { return }
            var expirations: UInt64 = 0
            let n = read(fd, &expirations, 8)
            if let reason = MinuteTimer.reason(read: n, errno: errno) { fire(reason) }
        }
        s.setCancelHandler { close(fd) }
        s.resume()
        minute = s
    }

    /// Sets the timer for the next minute boundary of trusted time, a little past it so the minute has surely turned.
    private func arm() {
        let wall = MinuteTimer.wallDeadline(trusted: now(), wall: Date())
        guard timerFD >= 0 else {
            // Without a timerfd, a plain wall-clock dispatch timer (no clock-change wake-up).
            queue.asyncAfter(wallDeadline: .now() + max(0, wall.timeIntervalSinceNow)) { [weak self] in self?.fire("minute") }
            return
        }
        let seconds = wall.timeIntervalSince1970
        var spec = itimerspec()
        spec.it_value.tv_sec = Int(seconds.rounded(.down))
        spec.it_value.tv_nsec = Int((seconds - seconds.rounded(.down)) * 1e9)
        if c_timerfd_settime(timerFD, MinuteTimer.flags, &spec, nil) != 0 {
            logError("timerfd_settime failed: \(String(cString: strerror(errno)))")
        }
    }

    // MARK: Resume

    private func startWakeCheck() {
        _ = wake.observe(clocks())
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + wakeCheck, repeating: wakeCheck, leeway: .milliseconds(250))
        t.setEventHandler { [weak self] in
            guard let self else { return }
            if wake.observe(clocks()) { fire("wake") }
        }
        t.resume()
        wakeTimer = t
    }

    // MARK: Time zone

    private func startTimeZoneWatch() {
        let fd = inotify_init1(Int32(IN_NONBLOCK | IN_CLOEXEC))
        guard fd >= 0 else { return }
        let mask = UInt32(IN_CREATE | IN_DELETE | IN_CLOSE_WRITE | IN_MOVED_TO | IN_MOVED_FROM | IN_ATTRIB)
        guard inotify_add_watch(fd, timeZoneFolder, mask) >= 0 else {
            close(fd)
            logError("can't watch \(timeZoneFolder) for time zone changes: they are picked up at the next minute")
            return
        }
        let s = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        s.setEventHandler { [weak self] in
            if TimeZoneEvents.drain(fd) { self?.fire("time zone change") }
        }
        s.setCancelHandler { close(fd) }
        s.resume()
        zone = s
    }
}

// `<sys/timerfd.h>` is not in Swift's Glibc module: the two glibc functions, bound by name.
@_silgen_name("timerfd_create")
private func c_timerfd_create(_ clock: clockid_t, _ flags: Int32) -> Int32
@_silgen_name("timerfd_settime")
private func c_timerfd_settime(_ fd: Int32, _ flags: Int32, _ new: UnsafePointer<itimerspec>, _ old: UnsafeMutablePointer<itimerspec>?) -> Int32

/// The two Linux clocks whose difference is the time spent in suspend.
struct SleepClocks: Sendable {
    var boot: TimeInterval
    var monotonic: TimeInterval

    @Sendable static func read() -> SleepClocks {
        SleepClocks(boot: seconds(CLOCK_BOOTTIME), monotonic: seconds(CLOCK_MONOTONIC))
    }

    private static func seconds(_ clock: clockid_t) -> TimeInterval {
        var t = timespec()
        clock_gettime(clock, &t)
        return Double(t.tv_sec) + Double(t.tv_nsec) / 1e9
    }
}

/// Notices a resume: `CLOCK_BOOTTIME` minus `CLOCK_MONOTONIC` grew since the last reading.
struct WakeDetector {
    /// A growth this large is a suspend (the two clocks otherwise move together to the microsecond).
    static let threshold: TimeInterval = 1

    private var offset: TimeInterval?

    /// Takes a reading; true when the machine was asleep since the last one.
    mutating func observe(_ c: SleepClocks) -> Bool {
        let now = c.boot - c.monotonic
        defer { offset = now }
        guard let before = offset else { return false }
        return now - before >= Self.threshold
    }
}

/// The minute timer's arithmetic (pure).
enum MinuteTimer {
    /// `TFD_TIMER_ABSTIME | TFD_TIMER_CANCEL_ON_SET`: an absolute wall-clock time that is cancelled, waking the
    /// reader, whenever the clock is set.
    static let flags: Int32 = 1 | 2
    /// `TFD_NONBLOCK | TFD_CLOEXEC` (the values of `O_NONBLOCK` and `O_CLOEXEC`).
    static let createFlags = Int32(O_NONBLOCK | O_CLOEXEC)

    /// The wall-clock time at which trusted time `trusted` reaches its next minute boundary (plus 50 ms), when
    /// the wall clock reads `wall` now. Trusted and wall time differ while the clock is distrusted.
    static func wallDeadline(trusted: Date, wall: Date) -> Date {
        let t = trusted.timeIntervalSince1970
        let next = (t / 60).rounded(.down) * 60 + 60
        return wall.addingTimeInterval(next - t + 0.05)
    }

    /// What a read of the timer means: `n` bytes read, else `error`. `nil` when there is nothing to do.
    static func reason(read n: Int, errno error: Int32) -> String? {
        if n == 8 { return "minute" }
        if n < 0, error == ECANCELED { return "clock change" }
        return nil
    }
}

/// Reads inotify events on `/etc`; true when one is about `localtime`.
enum TimeZoneEvents {
    static func drain(_ fd: Int32) -> Bool {
        var buffer = [UInt8](repeating: 0, count: 4096)
        var relevant = false
        while true {
            let n = read(fd, &buffer, buffer.count)
            if n <= 0 { return relevant }
            relevant = relevant || names(in: Array(buffer[..<n])).contains("localtime")
        }
    }

    /// The file names in a buffer of inotify events.
    static func names(in buffer: [UInt8]) -> [String] {
        var out: [String] = []
        var offset = 0
        let header = MemoryLayout<inotify_event>.size
        while offset + header <= buffer.count {
            let event = buffer.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: inotify_event.self) }
            let length = Int(event.len)
            let start = offset + header
            if length > 0, start + length <= buffer.count {
                out.append(String(decoding: buffer[start ..< start + length].prefix { $0 != 0 }, as: UTF8.self))
            }
            offset = start + length
        }
        return out
    }
}
