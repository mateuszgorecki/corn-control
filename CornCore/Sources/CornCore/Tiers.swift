import Foundation

/// How the agent reaches a browser's tabs, best first.
public enum Tier: Int, Hashable, Sendable, CustomStringConvertible {
    /// Apple Events from the browser's scripting dictionary.
    case appleEvents = 1
    /// The Accessibility tree of the focused window.
    case accessibility = 2
    /// No way to read the tabs: the browser is closed while paths matter.
    case close = 4

    public var description: String { "tier \(rawValue)" }
}

/// How far one tier works for a running browser.
public enum TierState: Hashable, Sendable {
    /// Not tried yet, or the first request is still waiting (e.g. on a permission prompt).
    case pending
    case working
    /// Not offered, denied, refused, or no answer; final for this process.
    case unavailable(String)

    public var isUnavailable: Bool { if case .unavailable = self { true } else { false } }
}

/// Health of one tier for one browser, from the outcome of each scan.
public struct TierTracker: Hashable, Sendable {
    /// One scan's outcome.
    public enum Outcome: Hashable, Sendable {
        /// The browser answered (even "no window").
        case answered
        /// The tier's permission is denied.
        case denied
        /// No answer within the tier's timeout.
        case timedOut
        /// The browser kept a blocked URL whatever the tier did.
        case refused
        /// The focused window showed no URL the tier could find (unknown UI).
        case unreadable
    }

    /// Consecutive timeouts after which the tier counts as unavailable.
    public static let timeoutLimit = 2
    /// Consecutive unreadable windows after which the tier counts as unavailable; a few are normal
    /// (a settings or downloads window has no address).
    public static let unreadableLimit = 10

    public let tier: Tier
    public private(set) var state: TierState
    public private(set) var timeouts = 0
    public private(set) var unreadable = 0

    public init(tier: Tier, state: TierState = .pending) {
        self.tier = tier
        self.state = state
    }

    /// The first request may wait on a permission prompt, so it gets a long timeout.
    public var firstContact: Bool { state == .pending && timeouts == 0 }

    public mutating func record(_ outcome: Outcome) {
        if state.isUnavailable { return }
        switch outcome {
        case .answered:
            state = .working
            timeouts = 0
            unreadable = 0
        case .denied:
            state = .unavailable(tier == .appleEvents ? "Automation denied" : "Accessibility denied")
        case .refused:
            state = .unavailable(tier == .appleEvents ? "the browser refused every block page" : "the browser kept the blocked URL and its tab")
        case .timedOut:
            timeouts += 1
            let what = tier == .appleEvents ? "Apple Events" : "Accessibility requests"
            if timeouts >= Self.timeoutLimit { state = .unavailable("no answer to \(timeouts) \(what) in a row") }
        case .unreadable:
            timeouts = 0
            unreadable += 1
            if unreadable >= Self.unreadableLimit { state = .unavailable("no URL in \(unreadable) focused windows in a row") }
        }
    }
}

/// Picks the tier for one browser from what it offers (capabilities), whether the agent may use
/// Accessibility (permission) and what failed before (history): tier 1, then tier 2, then tier 4.
public struct BrowserTiers: Hashable, Sendable {
    public private(set) var appleEvents: TierTracker
    public private(set) var accessibility = TierTracker(tier: .accessibility)

    /// `scriptable`: the scripting dictionary has a writable tab URL (and no test switch forces tier 2).
    public init(scriptable: Bool) {
        appleEvents = TierTracker(tier: .appleEvents, state: scriptable ? .pending : .unavailable("no tab URL in its scripting dictionary"))
    }

    /// The tier to use now. Accessibility is a live permission, so it is an input, not history.
    public func active(accessibilityTrusted: Bool) -> Tier {
        if !appleEvents.state.isUnavailable { return .appleEvents }
        if accessibilityTrusted, !accessibility.state.isUnavailable { return .accessibility }
        return .close
    }

    /// The tier that reads the browser as well while tier 1 is active but still waiting (its consent check or first
    /// Apple Event may sit on an Automation prompt): tier 2 when Accessibility is allowed and tier 2 still works.
    public func backup(accessibilityTrusted: Bool) -> Tier? {
        guard appleEvents.state == .pending, accessibilityTrusted, !accessibility.state.isUnavailable else { return nil }
        return .accessibility
    }

    /// The state the close planner sees: the active tier's, or `unavailable` with every reason.
    public func state(accessibilityTrusted: Bool) -> TierState {
        switch active(accessibilityTrusted: accessibilityTrusted) {
        case .appleEvents: return appleEvents.state
        case .accessibility: return accessibility.state
        case .close:
            var reasons: [String] = []
            if case let .unavailable(why) = appleEvents.state { reasons.append("tier 1: \(why)") }
            if case let .unavailable(why) = accessibility.state { reasons.append("tier 2: \(why)") }
            else if !accessibilityTrusted { reasons.append("tier 2: Accessibility not granted") }
            return .unavailable(reasons.joined(separator: "; "))
        }
    }

    /// The tracker of `tier` (tier 4 has none).
    public func tracker(_ tier: Tier) -> TierTracker? {
        switch tier {
        case .appleEvents: appleEvents
        case .accessibility: accessibility
        case .close: nil
        }
    }

    /// Tier 1 starts over as untried (Automation was allowed after it failed). Only for a browser whose
    /// dictionary offers tier 1: the caller knows, the tracker doesn't.
    public mutating func retryAppleEvents() {
        appleEvents = TierTracker(tier: .appleEvents)
    }

    public mutating func record(_ outcome: TierTracker.Outcome, for tier: Tier) {
        switch tier {
        case .appleEvents: appleEvents.record(outcome)
        case .accessibility: accessibility.record(outcome)
        case .close: break
        }
    }
}
