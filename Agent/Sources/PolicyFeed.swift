import CornCore
import CornXPC
import Foundation

/// Fetches the daemon's state every few seconds and answers the effective policy at any moment.
/// The last state is kept while the daemon is unreachable, so time-based changes still apply.
final class PolicyFeed: @unchecked Sendable {
    private let client: DaemonClient
    private let queue = DispatchQueue(label: "pl.mateusz.corncontrol.agent.policy")
    private let lock = NSLock()
    private var state: DaemonState?
    private var reachable: Bool?
    private var timer: DispatchSourceTimer?

    init(endpoint: DaemonEndpoint, interval: TimeInterval = 2) {
        client = DaemonClient(endpoint: endpoint, timeout: 5)
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: interval, leeway: .milliseconds(200))
        t.setEventHandler { [weak self] in self?.fetch() }
        timer = t
    }

    func start() { timer?.resume() }

    /// The policy at `date` from the last known daemon state; `nil` before the first answer.
    func policy(at date: Date) -> EffectivePolicy? {
        guard let state = lock.withLock({ state }) else { return nil }
        return EffectivePolicy(configuration: state.configuration, at: date, usage: state.usage, clock: .system())
    }

    private func fetch() {
        do {
            guard case let .snapshot(s) = try client.send(.snapshot) else { throw UnexpectedReply() }
            let changed = lock.withLock { () -> Bool in
                defer { state = s }
                return state != s
            }
            if reachable != true { AgentLog.say("connected to \(client.endpoint.serviceName)") }
            if changed { AgentLog.say("policy source updated: \(s.configuration.blocks.count) blocks") }
            reachable = true
        } catch {
            if reachable != false { AgentLog.say("daemon unreachable, keeping the last policy: \(error)") }
            reachable = false
        }
    }

    struct UnexpectedReply: Error, CustomStringConvertible {
        var description: String { "unexpected reply to a snapshot request" }
    }
}
