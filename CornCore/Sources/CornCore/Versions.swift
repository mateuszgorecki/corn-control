import Foundation

/// The version and build of the app, the daemon or the agent, as their Info.plist gives them.
public struct ComponentVersion: Codable, Hashable, Sendable {
    /// `CFBundleShortVersionString`, e.g. `0.2.3`.
    public var version: String
    /// `CFBundleVersion`: an integer that only grows with every release (Sparkle compares it).
    public var build: Int

    public init(version: String, build: Int) {
        self.version = version
        self.build = build
    }

    /// The version in an Info.plist dictionary; `nil` without both keys or with a build that isn't an integer.
    public init?(info: [String: Any]?) {
        guard let version = info?["CFBundleShortVersionString"] as? String,
              let build = (info?["CFBundleVersion"] as? String).flatMap({ Int($0) }) else { return nil }
        self.init(version: version, build: build)
    }

    /// This process's version (a tool reads the Info.plist inside its binary).
    public static var current: ComponentVersion? { ComponentVersion(info: Bundle.main.infoDictionary) }

    /// Whether this build came before `other`.
    public func isOlder(than other: ComponentVersion) -> Bool { build < other.build }

    /// E.g. `0.2.3 (5)`.
    public var summary: String { "\(version) (\(build))" }
}

/// The daemon or the agent still runs an older build than the app: an update is on disk and they haven't
/// switched to it yet. The app shows one calm line for it instead of errors about what the old build lacks.
public struct UpdateSkew: Equatable, Sendable {
    /// After this long the line also says why the switch hasn't happened.
    public static let patience: TimeInterval = 120

    /// One process behind the app.
    public struct Lag: Equatable, Sendable {
        public var part: String
        /// `nil` for a daemon too old to report its version, or an agent too old to send one.
        public var from: ComponentVersion?
        public var to: ComponentVersion

        /// E.g. `daemon 0.2.2 → 0.2.3`; builds are shown only when the versions are the same.
        public var text: String {
            guard let from else { return "\(part) older → \(to.version)" }
            if from.version == to.version { return "\(part) \(from.summary) → \(to.summary)" }
            return "\(part) \(from.version) → \(to.version)"
        }
    }

    public var lags: [Lag]
    /// Why the daemon stays for now, as it reported it.
    public var reason: String?

    /// The skew between the app's `app` version and what `status` reports; `nil` when nothing is behind (or the
    /// app doesn't know its own version). A daemon that reports no version predates versions, so it is behind;
    /// so is an agent that reported without one (`agentReported`), while an agent that hasn't reported yet is
    /// unknown and not called behind.
    public init?(app: ComponentVersion?, status: StatusReport) {
        guard let app else { return nil }
        var lags: [Lag] = []
        if status.daemonVersion.map({ $0.isOlder(than: app) }) ?? true {
            lags.append(Lag(part: "daemon", from: status.daemonVersion, to: app))
        }
        if let agent = status.agentVersion {
            if agent.isOlder(than: app) { lags.append(Lag(part: "agent", from: agent, to: app)) }
        } else if status.agentReported == true {
            lags.append(Lag(part: "agent", from: nil, to: app))
        }
        guard !lags.isEmpty else { return nil }
        self.lags = lags
        reason = status.updateWait
    }

    /// The app's line, `since` being when it first saw the skew: e.g. `Finishing the update… (daemon 0.2.2 →
    /// 0.2.3)`; past `patience` it adds the daemon's reason to stay, or that it hasn't switched yet.
    public func line(since: Date, now: Date) -> String {
        var line = "Finishing the update… (\(lags.map(\.text).joined(separator: ", ")))"
        guard now.timeIntervalSince(since) >= Self.patience else { return line }
        if let reason, lags.contains(where: { $0.part == "daemon" }) {
            line += " · staying for now: \(reason)"
        } else {
            line += " · \(lags.count == 1 ? "it hasn't" : "they haven't") switched yet"
        }
        return line
    }
}
