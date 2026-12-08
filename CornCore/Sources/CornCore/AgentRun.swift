/// Whether launchd runs a job in the user's session, as `launchctl print gui/<uid>/<label>` tells it.
/// `SMAppService` only says a service is allowed (`enabled`); after the user approves the agent in
/// System Settings, macOS may leave it unstarted until the next login, so the app asks launchd too.
public enum JobRun: Equatable, Sendable {
    /// launchd runs the job's process (`pid` when launchctl printed one).
    case running(pid: Int?)
    /// launchd has the job in this session, but no process for it.
    case stopped
    /// launchd doesn't have the job in this session: nothing will start it before the next login.
    case notLoaded
    /// launchctl failed in another way; its words.
    case unknown(String)

    /// launchctl's exit status for a service the domain doesn't have (`Could not find service`).
    public static let notFoundStatus: Int32 = 113

    /// Reads `launchctl print` for one job. Only top-level fields count (`state = …`, `pid = …`, one tab
    /// deep): nested dictionaries such as endpoints may carry their own `state`.
    public init(printStatus: Int32, output: String) {
        guard printStatus == 0 else {
            if printStatus == Self.notFoundStatus || output.contains("Could not find service") {
                self = .notLoaded
            } else {
                let words = output.split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
                self = .unknown(words.isEmpty ? "launchctl exited with \(printStatus)" : words)
            }
            return
        }
        var state: String?
        var pid: Int?
        for line in output.split(separator: "\n", omittingEmptySubsequences: true) {
            guard line.hasPrefix("\t"), !line.dropFirst().hasPrefix("\t") else { continue }
            let field = line.dropFirst()
            guard let eq = field.range(of: " = ") else { continue }
            let key = field[..<eq.lowerBound], value = field[eq.upperBound...]
            if key == "state" { state = String(value) }
            if key == "pid" { pid = Int(value) }
        }
        switch state {
        case "running": self = .running(pid: pid)
        case nil: self = .unknown("launchctl printed no state")
        default: self = .stopped
        }
    }

    /// Whether the job's process runs.
    public var isRunning: Bool { if case .running = self { true } else { false } }
}

/// One way the app gets an allowed but unstarted agent going.
public enum AgentStart: String, Equatable, Hashable, Sendable {
    /// `SMAppService.unregister()` then `register()` of the agent alone: launchd has no job for an agent
    /// macOS approved but left out of the session, and a plain `register()` of an enabled service does nothing.
    /// (`launchctl bootstrap` can't stand in: a `BundleProgram` plist loads only through SMAppService.)
    case reregister
    /// `launchctl kickstart gui/<uid>/<label>`: launchd has the job but no process.
    case kickstart

    /// The way to try for an agent in `service` state that launchd sees as `run`, given the ways already
    /// tried since it last ran; `nil` when there is nothing to do or nothing left to try (then the user
    /// has to log out and back in).
    public static func next(service: ServiceState, run: JobRun, tried: Set<AgentStart>) -> AgentStart? {
        guard service == .enabled else { return nil }
        let step: AgentStart
        switch run {
        case .running, .unknown: return nil
        case .notLoaded: step = .reregister
        case .stopped: step = .kickstart
        }
        return tried.contains(step) ? nil : step
    }
}

extension ServiceState {
    /// The agent's line for the app: its `SMAppService` state, and while that is `enabled`, whether
    /// launchd actually runs it (`run` is `nil` until launchd answered: then it says so, never "running").
    public func agentLine(run: JobRun?) -> String {
        guard self == .enabled else { return summary }
        guard let run else { return "allowed; checking whether it runs" }
        switch run {
        case .running: return "running"
        case .stopped: return "allowed, but not running"
        case .notLoaded: return "allowed, but not started in this session"
        case let .unknown(why): return "allowed; can't tell whether it runs (\(why))"
        }
    }
}
