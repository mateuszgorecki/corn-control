import Foundation

/// The agent's exit on SIGTERM (`launchctl kickstart -k`, a logout, the daemon ending a stale agent): it tries
/// once to report the use counted so far, and exits when that is done or after `limit` seconds, whichever comes
/// first, so neither a daemon that doesn't answer nor a busy main thread can hold it. The deadline runs on its
/// own queue (`after`), never on the main one.
public final class TerminationExit: @unchecked Sendable {
    /// How long the report may take before the agent exits anyway.
    public static let limit: TimeInterval = 2

    private let limit: TimeInterval
    private let flush: (@escaping @MainActor @Sendable (Bool) -> Void) -> Void
    private let after: (TimeInterval, @escaping @Sendable () -> Void) -> Void
    private let exit: @Sendable (String) -> Void
    private let lock = NSLock()
    private var started = false
    private var exited = false

    /// `flush` reports the counted use and calls back with whether the daemon recorded it; `after` runs a
    /// closure after a delay; `exit` logs its reason and ends the process.
    public init(limit: TimeInterval = TerminationExit.limit,
                flush: @escaping (@escaping @MainActor @Sendable (Bool) -> Void) -> Void,
                after: @escaping (TimeInterval, @escaping @Sendable () -> Void) -> Void,
                exit: @escaping @Sendable (String) -> Void) {
        self.limit = limit
        self.flush = flush
        self.after = after
        self.exit = exit
    }

    /// Starts the exit; a second SIGTERM changes nothing.
    public func terminate() {
        let first = lock.withLock {
            defer { started = true }
            return !started
        }
        guard first else { return }
        let limit = limit
        after(limit) { [self] in finish("SIGTERM: no answer to the last report within \(Int(limit)) s: exiting") }
        flush { [self] recorded in
            finish(recorded ? "SIGTERM: the use counted so far is reported: exiting"
                : "SIGTERM: the use counted so far couldn't be reported: exiting")
        }
    }

    private func finish(_ reason: String) {
        let first = lock.withLock {
            defer { exited = true }
            return !exited
        }
        if first { exit(reason) }
    }
}
