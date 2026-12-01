import Foundation
import IOKit
import IOKit.pwr_mgt

/// Calls `action` at every minute boundary, after wake and when the clock or time zone changes.
final class Ticker: @unchecked Sendable {
    private let queue: DispatchQueue
    private let action: @Sendable (String) -> Void
    private let now: @Sendable () -> Date
    private var timer: DispatchSourceTimer?
    private var observers: [NSObjectProtocol] = []
    private var power: PowerWatcher?

    /// `now` gives the time whose minutes the ticks follow (the daemon's trusted time).
    init(queue: DispatchQueue, now: @escaping @Sendable () -> Date, action: @escaping @Sendable (String) -> Void) {
        self.queue = queue
        self.now = now
        self.action = action
    }

    func start() {
        queue.async { self.fire("start") }
        for name in [Notification.Name.NSSystemClockDidChange, .NSSystemTimeZoneDidChange] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [self] _ in
                queue.async { self.fire(name == .NSSystemClockDidChange ? "clock change" : "time zone change") }
            })
        }
        power = PowerWatcher(queue: queue) { [self] in fire("wake") }
    }

    /// Runs the action and re-arms the timer for the next minute boundary. On `queue`.
    private func fire(_ reason: String) {
        action(reason)
        arm()
    }

    private func arm() {
        timer?.cancel()
        let now = now().timeIntervalSince1970
        let next = (now / 60).rounded(.down) * 60 + 60
        let t = DispatchSource.makeTimerSource(queue: queue)
        // Wall-clock deadline (it counts through sleep), a little past the boundary so the minute has surely
        // turned. A clock change fires and re-arms it.
        t.schedule(wallDeadline: .now() + (next - now) + 0.05, leeway: .milliseconds(100))
        t.setEventHandler { [weak self] in self?.fire("minute") }
        t.resume()
        timer = t
    }
}

/// System sleep/wake notifications through IOKit (works in a daemon without a window server session).
final class PowerWatcher: @unchecked Sendable {
    private var rootPort: io_connect_t = 0
    private var notifier: io_object_t = 0
    private var port: IONotificationPortRef?
    private let onWake: () -> Void

    // IOMessage.h values (the C macros are not imported into Swift).
    private static let canSystemSleep: UInt32 = 0xE000_0270
    private static let systemWillSleep: UInt32 = 0xE000_0280
    private static let systemHasPoweredOn: UInt32 = 0xE000_0300

    init?(queue: DispatchQueue, onWake: @escaping () -> Void) {
        self.onWake = onWake
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        rootPort = IORegisterForSystemPower(refcon, &port, { refcon, _, type, argument in
            guard let refcon else { return }
            Unmanaged<PowerWatcher>.fromOpaque(refcon).takeUnretainedValue().received(type, argument)
        }, &notifier)
        guard rootPort != 0, let port else {
            log.error("IORegisterForSystemPower failed; wake won't trigger a recompute")
            return nil
        }
        IONotificationPortSetDispatchQueue(port, queue)
    }

    private func received(_ type: UInt32, _ argument: UnsafeMutableRawPointer?) {
        switch type {
        case Self.canSystemSleep, Self.systemWillSleep:
            IOAllowPowerChange(rootPort, Int(bitPattern: argument))
        case Self.systemHasPoweredOn:
            onWake()
        default:
            break
        }
    }
}
