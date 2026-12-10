/// When the agent has enforced once, so its reports may keep the daemon's backstop off
/// (`UsageReport.enforcing`). Scheduling a tab scan is not enforcing: a browser's first request may wait for an
/// Automation prompt or an Apple Event for up to a minute, and the browser stays open meanwhile. So while a block
/// has web rules, every browser the agent tracks has to be settled first: a scan of it was answered and its result
/// applied, or no tier reads it and it falls to tier 4 (closed while a path rule is active). Once done, it
/// stays done for the agent's life: a browser started later doesn't take liveness back.
public struct FirstEnforcement: Hashable, Sendable {
    /// Where one tracked browser stands.
    public enum Browser: Hashable, Sendable {
        /// No scan of it has finished yet (a consent check or its first request is under way).
        case pending
        /// A scan was answered and its result applied.
        case settled
        /// No tier reads it: tier 4, the fail-closed fallback.
        case closing
    }

    /// The agent has enforced once.
    public private(set) var done = false

    public init() {}

    /// Notes the end of a full tick under a policy with or without web rules and the browsers tracked then;
    /// returns true when the agent has just enforced for the first time.
    public mutating func tick(hasWebRules: Bool, browsers: [Browser]) -> Bool {
        guard !done else { return false }
        guard !hasWebRules || !browsers.contains(.pending) else { return false }
        done = true
        return true
    }
}
