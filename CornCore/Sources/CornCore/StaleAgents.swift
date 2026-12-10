import Foundation

/// Our agent still running from an executable an update replaced. The production daemon checks every XPC
/// connection against our team's code requirement, and that check reads the code on disk: a process whose file
/// was replaced no longer matches it, so every request it sends is refused. Such an agent can never report again,
/// and one from before `AgentUpdateExiter` waits for a recorded report before its update exit, so it would stay
/// silent for good. The daemon ends it and launchd's KeepAlive starts the new agent.
///
/// Looked for only while the agent hasn't reported for `quiet` seconds, among processes at the agent's path
/// whose file changed after they started (`replaced`, cheap), and ended only when its code no longer matches the
/// file (`codeChanged`, the signature check) at two passes in a row. SIGTERM first, SIGKILL after `grace`.
public struct StaleAgents: Sendable {
    /// How long the agent has to be without a report before its process is looked at (two report intervals).
    public static let quiet: TimeInterval = 10

    /// A signal to send to a stale agent.
    public enum Action: Hashable, Sendable {
        case terminate(ProcessEntry)
        case kill(ProcessEntry)

        public var process: ProcessEntry {
            switch self {
            case let .terminate(p), let .kill(p): p
            }
        }
    }

    /// The agent's executable in our install.
    public let paths: Set<String>
    public var grace: TimeInterval
    /// Stale agents seen at the last pass, and when they were signalled (`nil` before the first signal).
    private var seen: [ProcessEntry.Generation: Date?] = [:]

    public init(paths: Set<String>, grace: TimeInterval = 3) {
        self.paths = Set(paths.map { ($0 as NSString).standardizingPath })
        self.grace = grace
    }

    /// The agent's executable for the daemon at `daemon` (inside `CornControl.app/Contents/MacOS`).
    public static func agentPath(daemon: String) -> String {
        ProtectedProcesses.appPath(daemon: daemon) + "/" + ProtectedProcesses.agentExecutable
    }

    /// The signals to send now. `quietFor` is how long the agent has gone without a report.
    public mutating func step(processes: [ProcessEntry], quietFor: TimeInterval, at now: Date,
                              replaced: (ProcessEntry) -> Bool, codeChanged: (ProcessEntry) -> Bool) -> [Action] {
        guard quietFor >= Self.quiet else {
            seen = [:]
            return []
        }
        var actions: [Action] = []
        var still: [ProcessEntry.Generation: Date?] = [:]
        for p in processes where isAgent(p) && replaced(p) && codeChanged(p) {
            guard let earlier = seen[p.generation] else {
                // The first sighting: a replacement still being written could look the same for a moment.
                still[p.generation] = .some(nil)
                continue
            }
            if let signalled = earlier {
                let waited = now.timeIntervalSince(signalled)
                if waited >= grace || waited < 0 {
                    actions.append(.kill(p))
                    still[p.generation] = now
                } else {
                    still[p.generation] = signalled
                }
            } else {
                actions.append(.terminate(p))
                still[p.generation] = now
            }
        }
        seen = still
        return actions
    }

    /// Whether `p` runs the agent of our install as a user (never a system account).
    public func isAgent(_ p: ProcessEntry) -> Bool {
        !ProtectedProcesses.isSystem(p) && paths.contains((p.path as NSString).standardizingPath)
    }
}
