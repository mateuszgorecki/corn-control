import Foundation

#if os(Linux)
extension stat {
    /// The modification time under the name Darwin gives it, so the code that reads it stays the same.
    var st_mtimespec: timespec { st_mtim }
}
#endif

/// The clock the core reads for time that must keep running through sleep.
///
/// On macOS `CLOCK_MONOTONIC` and `CLOCK_MONOTONIC_RAW` do. On Linux both stop during suspend: only
/// `CLOCK_BOOTTIME` counts the time asleep, so every reading here uses it there.
enum SleepInclusiveClock {
    /// The clock to read when `monotonic` is the one that counts sleep on macOS.
    static func id(_ monotonic: clockid_t) -> clockid_t {
        #if os(Linux)
        CLOCK_BOOTTIME
        #else
        monotonic
        #endif
    }

    /// Nanoseconds on that clock.
    static func nanoseconds(_ monotonic: clockid_t) -> UInt64 {
        #if os(Linux)
        var now = timespec()
        clock_gettime(id(monotonic), &now)
        return UInt64(now.tv_sec) * 1_000_000_000 + UInt64(now.tv_nsec)
        #else
        clock_gettime_nsec_np(monotonic)
        #endif
    }
}
