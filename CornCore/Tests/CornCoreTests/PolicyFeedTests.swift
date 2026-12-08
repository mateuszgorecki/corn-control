import Foundation
import Testing

@testable import CornCore

/// The agent's update report goes out on the feed's queue: the main queue, where the agent enforces and meters,
/// keeps running while the daemon is slow to answer.
@Suite struct PolicyFeedTests {
    /// A daemon that holds every usage report until `release` (at most `hold` seconds).
    final class SlowDaemon: DaemonConnection, @unchecked Sendable {
        let serviceName = "test.daemon"
        let hold: TimeInterval
        let arrived = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var holding = false

        init(hold: TimeInterval) { self.hold = hold }

        /// Blocks until a usage report arrived.
        func waitForReport() { arrived.wait() }

        /// A usage report is on its way and not answered yet.
        var isHolding: Bool { lock.withLock { holding } }

        func send(_ request: DaemonRequest) throws -> DaemonReply {
            switch request {
            case .status:
                return .status(StatusReport(at: Date(), blocks: []))
            case .reportUsage:
                lock.withLock { holding = true }
                arrived.signal()
                _ = release.wait(timeout: .now() + hold)
                lock.withLock { holding = false }
                return .snapshot(DaemonState())
            default:
                return .failed("unexpected request")
            }
        }
    }

    /// What the main queue saw.
    @MainActor final class Seen {
        var recorded: Bool?
        var ticksDuringReport = 0
    }

    @MainActor @Test(.timeLimit(.minutes(1)))
    func aFlushLeavesTheMainQueueRunningWhileTheReportIsDelayed() async throws {
        // Held for at most 5 s: a flush that blocked its caller would return only after that, with the report done.
        let daemon = SlowDaemon(hold: 5)
        let feed = PolicyFeed(client: daemon, log: { _ in })
        let seen = Seen()
        feed.flush { seen.recorded = $0 }
        await Task.detached { daemon.waitForReport() }.value
        // The agent's ticks run on the main queue while the daemon holds the report, and read the feed.
        for _ in 0..<3 {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        _ = feed.policy(at: feed.now())
                        _ = feed.hasUnreported()
                        if daemon.isHolding { seen.ticksDuringReport += 1 }
                    }
                    done.resume()
                }
            }
        }
        #expect(seen.ticksDuringReport == 3)
        #expect(seen.recorded == nil)
        // Once the daemon answers, the outcome reaches the main queue.
        daemon.release.signal()
        for _ in 0..<500 where seen.recorded == nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(seen.recorded == true)
        #expect(!feed.hasUnreported())
    }
}
