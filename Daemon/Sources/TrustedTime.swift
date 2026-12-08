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
        if let saved, let hold = clock.holds.last, hold.since >= saved.trusted {
            say("rebooted after \(Int(hold.skipped)) s off by the clock: what was in force at shutdown stays until "
                + "network time confirms the downtime")
        }
        save()
    }

    /// The reboot holds waiting for network time (`TrustedClock.holds`).
    var holds: [RebootHold] { lock.withLock { clock.holds } }

    /// Checks trusted time against network time `network` read at monotonic time `monotonic`, which ends the
    /// holds (`TrustedClock.confirm`); returns how far trusted time went back. Logs and saves the outcome.
    func confirm(network: Date, monotonic: TimeInterval) -> TimeInterval {
        let (back, tamper) = lock.withLock {
            let reading = Self.reading(boot: boot)
            let back = clock.confirm(network: network.addingTimeInterval(max(0, reading.monotonic - monotonic)), at: reading)
            return (back, clock.tamper)
        }
        if back > 0 {
            say("network time is \(Int(back)) s behind the clock after the reboot: the clock was set forward while the "
                + "machine was off; trusted time goes back to network time")
            if let tamper { say("clock tampering: \(tamper.summary)") }
        } else {
            say("network time confirmed the downtime of the last reboot")
        }
        save()
        return back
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
        do { try saveOrThrow() } catch {
            log.error("can't save the trusted clock: \(String(describing: error), privacy: .public)")
        }
    }

    /// Writes the clock to the store; throws when it can't.
    func saveOrThrow() throws {
        let snapshot = lock.withLock { clock }
        try store.saveClock(snapshot)
    }

    static func reading(boot: String?) -> TrustedClock.Reading {
        TrustedClock.Reading(wall: Date(), monotonic: monotonic(), boot: boot)
    }

    /// CLOCK_MONOTONIC_RAW keeps running through sleep and isn't touched by setting the date.
    static func monotonic() -> TimeInterval { Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9 }

    static func bootSession() -> String? {
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctlbyname("kern.bootsessionuuid", &buffer, &size, nil, 0) == 0 else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
    }
}
