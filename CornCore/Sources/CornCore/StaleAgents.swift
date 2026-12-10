import Foundation

/// Our agent still running from an executable an update replaced. The production daemon checks every XPC
/// connection against our team's code requirement, and that check reads the code on disk: a process whose file
/// was replaced no longer matches it, so every request it sends is refused. Such an agent can never report again,
/// and one from before `AgentUpdateExiter` waits for a recorded report before its update exit, so it would stay
/// silent for good. The daemon ends it and launchd's KeepAlive starts the new agent.
///
/// Looked for only while the agent hasn't reported for `quiet` seconds, among processes at the agent's path or,
/// once an updater deleted the old bundle (the path of such a process can't be read any more), with the agent's
/// executable name (`unlinkedPath`); ended only when its code no longer matches anything on disk
/// (`codeChanged`, `RunningCode`) at two passes in a row. When the file changed doesn't matter: an updater
/// moves in a whole bundle it prepared earlier. SIGTERM first, SIGKILL after `grace`.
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
    /// The agent's executable name, for a process whose executable was deleted.
    public let name: String
    public var grace: TimeInterval
    /// Stale agents seen at the last pass, and when they were signalled (`nil` before the first signal).
    private var seen: [ProcessEntry.Generation: Date?] = [:]

    public init(paths: Set<String>, grace: TimeInterval = 3) {
        self.paths = Set(paths.map { ($0 as NSString).standardizingPath })
        name = (paths.first.map { ($0 as NSString).lastPathComponent }) ?? ""
        self.grace = grace
    }

    /// The path the daemon lists a process with whose executable was deleted, named `name` (its process name):
    /// never a real path, as it isn't absolute.
    public static func unlinkedPath(name: String) -> String { "(deleted)/" + name }

    /// The agent's executable for the daemon at `daemon` (inside `CornControl.app/Contents/MacOS`).
    public static func agentPath(daemon: String) -> String {
        ProtectedProcesses.appPath(daemon: daemon) + "/" + ProtectedProcesses.agentExecutable
    }

    /// The signals to send now. `quietFor` is how long the agent has gone without a report.
    public mutating func step(processes: [ProcessEntry], quietFor: TimeInterval, at now: Date,
                              codeChanged: (ProcessEntry) -> Bool) -> [Action] {
        guard quietFor >= Self.quiet else {
            seen = [:]
            return []
        }
        var actions: [Action] = []
        var still: [ProcessEntry.Generation: Date?] = [:]
        for p in processes where isAgent(p) && codeChanged(p) {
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

    /// Whether `p` runs the agent of our install as a user (never a system account), or ran it from a bundle
    /// since deleted.
    public func isAgent(_ p: ProcessEntry) -> Bool {
        guard !ProtectedProcesses.isSystem(p) else { return false }
        return (!name.isEmpty && p.path == Self.unlinkedPath(name: name)) || paths.contains((p.path as NSString).standardizingPath)
    }
}
