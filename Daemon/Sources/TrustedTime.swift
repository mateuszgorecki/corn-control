import CornCore
import Darwin
import Foundation

/// The daemon's single source of time: a `TrustedClock` fed by the system clocks and saved in the store.
/// Safe to call from any queue.
final class TrustedTime: @unchecked Sendable {
    private let lock = NSLock()
    private var clock: TrustedClock
    private let store: Store
    /// The boot session, read once: it can't change while the process runs.
    private let boot = TrustedTime.bootSession()

    init(store: Store) {
        self.store = store
        let saved = store.loadClock()
        clock = TrustedClock(Self.reading(boot: boot), saved: saved)
        if let tamper = clock.tamper { say("ignoring the system clock: \(tamper.summary)") }
        save()
    }

    /// Trusted time now.
    @Sendable func now() -> Date { instant().date }

    /// Trusted time and observed time (`TrustedClock.observed`, what waits count) from one reading.
    /// Logs when the system clock starts or stops being ignored.
    @Sendable func instant() -> (date: Date, observed: TimeInterval) {
        let (date, observed, before, after) = lock.withLock {
            let before = clock.tamper
            let date = clock.observe(Self.reading(boot: boot))
            return (date, clock.observed, before, clock.tamper)
        }
        if before == nil, let after {
            say("clock tampering: \(after.summary)")
            save()
        } else if before != nil && after == nil {
            say("the system clock agrees with trusted time again")
            save()
        }
        return (date, observed)
    }

    /// The tamper state for `status`; `nil` while the system clock is trusted.
    var tamper: ClockTamper? { lock.withLock { clock.tamper } }

    /// Writes the clock to the store, so a restart or a reboot continues from it.
    func save() {
        let snapshot = lock.withLock { clock }
        do { try store.saveClock(snapshot) } catch {
            log.error("can't save the trusted clock: \(String(describing: error), privacy: .public)")
        }
    }

    static func reading(boot: String?) -> TrustedClock.Reading {
        // CLOCK_MONOTONIC_RAW keeps running through sleep and isn't touched by setting the date.
        TrustedClock.Reading(wall: Date(), monotonic: Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9, boot: boot)
    }

    static func bootSession() -> String? {
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctlbyname("kern.bootsessionuuid", &buffer, &size, nil, 0) == 0 else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
    }
}
