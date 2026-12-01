import CornCore
import CornXPC
import Foundation
import os

let log = Logger(subsystem: "pl.mateusz.corncontrol", category: "daemon")

/// Logs to the unified log and to stdout (the dev daemon's log file).
func say(_ message: String) {
    log.notice("\(message, privacy: .public)")
    print(message)
}

/// Owns the state: serves XPC requests, ticks the schedule and persists every change.
/// All state is touched on `queue` only.
final class DaemonService: NSObject, CornDaemonXPC, NSXPCListenerDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label: "pl.mateusz.corncontrol.daemon.state")
    private var controller: DaemonController
    private let store: Store
    private let clients: ClientCheck
    private var lastActive: [UUID: String] = [:]
    /// Whether the last status saw the agent silent, so the change is logged once.
    private var reportsMissing = false

    init(store: Store, clients: ClientCheck) throws {
        self.store = store
        self.clients = clients
        // The agent gets `Metering.silenceLimit` from now to send its first usage report.
        controller = DaemonController(state: try store.load(), engine: LockEngine(clock: .system()), lastUsageReport: Date())
    }

    // MARK: XPC

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        switch clients {
        case .anyone: break
        case let .requirement(req): connection.setCodeSigningRequirement(req)
        case .nobody:
            log.error("refused XPC client pid \(connection.processIdentifier): daemon has no Team ID")
            return false
        }
        connection.exportedInterface = NSXPCInterface(with: CornDaemonXPC.self)
        connection.exportedObject = self
        connection.resume()
        return true
    }

    func handle(_ request: Data, withReply reply: @escaping @Sendable (Data) -> Void) {
        queue.async {
            let answer: DaemonReply
            do {
                answer = self.apply(try DaemonWire.decode(DaemonRequest.self, from: request))
            } catch {
                answer = .failed("bad request: \(error)")
            }
            reply((try? DaemonWire.encode(answer)) ?? Data())
        }
    }

    /// Runs one request; a change that can't be saved is rolled back.
    private func apply(_ request: DaemonRequest) -> DaemonReply {
        refreshClock()
        var rng = SystemRandomNumberGenerator()
        let (answer, changed) = controller.handle(request, at: Date(), rng: &rng) { state in
            do { try store.save(state) } catch {
                log.error("save failed: \(String(describing: error), privacy: .public)")
                throw error
            }
        }
        if case .reportUsage = request {
            if reportsMissing { say("usage reports from the agent resumed") }
            reportsMissing = false
        }
        guard changed else { return answer }
        if case .done = answer { say("change: \(request.summary)") }
        report()
        return answer
    }

    /// Picks up the current system time zone (cheap; also covers a missed change notification).
    private func refreshClock() {
        let clock = WeekClock.system()
        if clock.calendar.timeZone != controller.engine.clock.calendar.timeZone {
            say("time zone is now \(clock.calendar.timeZone.identifier)")
        }
        controller.engine.clock = clock
    }

    /// The policy the daemon enforces now: its own ledger, allowances suspended while the agent is silent.
    /// Call on `queue`.
    func policy() -> EffectivePolicy {
        dispatchPrecondition(condition: .onQueue(queue))
        let now = Date()
        // Log the agent going silent when it happens, not only at the next minute tick.
        if controller.usageReportsMissing(at: now) && !reportsMissing { report() }
        return controller.policy(at: now)
    }

    // MARK: Schedule

    /// Advances locks and recomputes which blocks are active. Call on `queue`.
    func tick(reason: String) {
        dispatchPrecondition(condition: .onQueue(queue))
        refreshClock()
        let now = Date()
        let advanced = controller.tick(at: now)
        if advanced { say("lock state advanced (\(reason))") }
        if controller.pruneUsage(at: now) || advanced {
            do { try store.save(controller.state) } catch {
                log.error("save after tick failed: \(String(describing: error), privacy: .public)")
            }
        }
        report(reason: reason)
    }

    /// Logs blocks whose activity changed since the last report.
    private func report(reason: String? = nil) {
        let status = controller.status(at: Date())
        if status.usageReportsMissing && !reportsMissing {
            say("no usage reports from the agent for \(Int(Metering.silenceLimit)) s: allowances count as used up")
        }
        reportsMissing = status.usageReportsMissing
        let now = Dictionary(status.blocks.map { ($0.id, $0.activity.kind) }, uniquingKeysWith: { a, _ in a })
        for b in status.blocks where lastActive[b.id] != b.activity.kind {
            say("\(b.name): \(b.activity.kind)" + (reason.map { " (\($0))" } ?? ""))
        }
        lastActive = now
    }
}

extension DaemonRequest {
    /// Short log line without the full imported configuration.
    var summary: String {
        switch self {
        case let .importConfiguration(c): "import of \(c.blocks.count) blocks"
        case let .unlock(block, text): "unlock \(block)" + (text == nil ? "" : " (answer)")
        case let .saveBlock(block): "save \(block.name)"
        case let .deleteBlock(block): "delete \(block)"
        default: "\(self)"
        }
    }
}

extension BlockStatus.Activity {
    /// The activity without the remaining allowance, for change logs.
    var kind: String {
        switch self {
        case .disabled: "disabled"
        case .inactive: "inactive"
        case .blocking: "blocking"
        case .metering: "counting allowance"
        case .allowanceUsedUp: "allowance used up"
        }
    }
}
