import Foundation

/// The local block page (`blocked.html?url=…&block=…`), as a `file://` URL in the agent bundle or served on `127.0.0.1`.
public struct BlockPage: Hashable, Sendable {
    public var base: URL

    public init(base: URL) { self.base = base }

    /// The block page showing `original` as the return address and `block` as the reason.
    public func url(for original: String, block: String) -> String {
        base.absoluteString + "?url=" + Self.encode(original) + "&block=" + Self.encode(block)
    }

    /// Whether `url` is this block page (with any query), so it is never redirected again.
    public func contains(_ url: String) -> Bool {
        let b = base.absoluteString
        return url == b || url.hasPrefix(b + "?") || url.hasPrefix(b + "#")
    }

    /// Percent-encodes everything but unreserved characters, so `&`, `=`, `+` and `#` survive as data.
    static func encode(_ s: String) -> String {
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return s.addingPercentEncoding(withAllowedCharacters: unreserved) ?? s
    }
}

extension EffectivePolicy {
    /// The first blocking block that catches `url` (its own exceptions respected), if any.
    public func blockingBlock(for url: String) -> Block? {
        blocks(catching: url).first { $0.isBlocking }?.block
    }

    /// The first blocking block whose app rules catch `app`, if any.
    public func blockingBlock(for app: AppIdentity) -> Block? {
        blocks(catching: app).first { $0.isBlocking }?.block
    }

    /// Whether any blocking block has web rules, so open browser tabs need to be read at all.
    public var hasBlockingWebRules: Bool {
        active.contains { $0.isBlocking && $0.block.web.contains { $0.isWebRule } }
    }
}

/// One browser tab the agent can read and point elsewhere: Apple Events or Accessibility in the agent,
/// a double in tests. Both calls throw `TabFailure` when the browser can't be reached at all.
public protocol TabHandle {
    /// The tab's URL; `nil` when it has none.
    func url() throws -> String?
    func setURL(_ url: String) throws
}

/// What happened to one blocked tab.
public enum RedirectResult: Hashable, Sendable {
    /// The tab left the blocked URL; `page` is the index of the block page that took.
    case redirected(to: String, page: Int)
    /// The tab no longer showed the blocked URL before anything was set.
    case moved
    /// No block page took: the browser kept the blocked URL for every one of them.
    case refused
}

/// Sends blocked tabs to the block page, trying the pages in order (the bundled `file://` page, then the
/// `127.0.0.1` one) and checking after each attempt that the tab really left the blocked URL.
public struct Redirector {
    /// Block pages in order of preference.
    public var pages: [BlockPage]
    public var policy: EffectivePolicy
    /// Waits for the browser to start loading before the URL is read back.
    public var settle: () -> Void

    public init(pages: [BlockPage], policy: EffectivePolicy, settle: @escaping () -> Void) {
        self.pages = pages
        self.policy = policy
        self.settle = settle
    }

    /// The block that catches `url`, or `nil` when it may stay (any block page, unblocked URLs).
    public func block(for url: String) -> Block? {
        if pages.contains(where: { $0.contains(url) }) { return nil }
        return policy.blockingBlock(for: url)
    }

    /// Whether a tab showing `url` (or nothing) is no longer blocked.
    func cleared(_ url: String?) -> Bool {
        guard let url else { return true }
        return block(for: url) == nil
    }

    /// Redirects a tab that showed `original`, starting at page `first` (a page this browser refused
    /// before is skipped next time). A setter that throws counts as a refusal of that page; only a
    /// `TabFailure` ends the attempt.
    public func redirect(_ tab: TabHandle, original: String, block: Block, first: Int = 0) throws -> RedirectResult {
        guard try tab.url() == original else { return .moved }
        for i in pages.indices where i >= first {
            let target = pages[i].url(for: original, block: block.name)
            do {
                try tab.setURL(target)
            } catch let failure as TabFailure {
                throw failure
            } catch {
                continue
            }
            settle()
            if cleared(try tab.url()) { return .redirected(to: target, page: i) }
        }
        return .refused
    }
}

/// Tier-1 health of one browser from the outcome of each scan.
public struct Tier1Tracker: Hashable, Sendable {
    /// One scan's outcome.
    public enum Outcome: Hashable, Sendable {
        /// The browser answered (even "no such window").
        case answered
        /// errAEEventNotPermitted: Automation is denied.
        case denied
        /// No answer within the event timeout.
        case timedOut
        /// The browser kept a blocked URL for every block page.
        case refused
    }

    /// Consecutive timeouts after which the browser counts as unreadable (and is closed while paths matter).
    public static let timeoutLimit = 2

    public private(set) var state: Tier1State
    public private(set) var timeouts = 0

    public init(state: Tier1State = .pending) { self.state = state }

    /// The first request may wait on the Automation prompt, so it gets a long timeout.
    public var firstContact: Bool { state == .pending && timeouts == 0 }

    public mutating func record(_ outcome: Outcome) {
        if case .unavailable = state { return }
        switch outcome {
        case .answered:
            state = .working
            timeouts = 0
        case .denied:
            state = .unavailable("Automation denied")
        case .refused:
            state = .unavailable("the browser refused every block page")
        case .timedOut:
            timeouts += 1
            if timeouts >= Self.timeoutLimit { state = .unavailable("no answer to \(timeouts) Apple Events in a row") }
        }
    }
}

/// How far tier 1 (Apple Events) works for a running browser.
public enum Tier1State: Hashable, Sendable {
    /// Not tried yet, or the first request is still waiting (e.g. on the Automation prompt).
    case pending
    case working
    /// No tab URL in the scripting dictionary, the script doesn't compile, or Automation was denied.
    case unavailable(String)
}

/// One running process as the agent sees it.
public struct RunningProcess: Hashable, Sendable {
    public var pid: Int32
    public var name: String
    public var identity: AppIdentity
    /// `nil` for apps that are not browsers.
    public var browser: Tier1State?

    public init(pid: Int32, name: String, identity: AppIdentity, browser: Tier1State? = nil) {
        self.pid = pid
        self.name = name
        self.identity = identity
        self.browser = browser
    }
}

/// Something the agent has to close, and why.
public struct CloseOrder: Hashable, Sendable {
    public enum Reason: Hashable, Sendable {
        /// The app is in an active block.
        case blockedApp(block: String)
        /// A browser the agent can't read while a block needs to see paths or exceptions.
        case unreadableBrowser(String)
    }

    public var pid: Int32
    public var name: String
    public var reason: Reason

    public init(pid: Int32, name: String, reason: Reason) {
        self.pid = pid
        self.name = name
        self.reason = reason
    }

    /// The line shown in the user notification.
    public var message: String {
        switch reason {
        case let .blockedApp(block): "\(name) is blocked by \(block)"
        case .unreadableBrowser: "\(name) is closed while a block with paths or exceptions is active"
        }
    }
}

/// Decides which running processes must be closed under a policy. The agent's own bundle is never closed.
public enum ClosePlanner {
    public static func orders(for processes: [RunningProcess], policy: EffectivePolicy, ownBundleID: String? = nil) -> [CloseOrder] {
        let closeUnreadable = policy.needsURLVisibility
        return processes.compactMap { p in
            if let own = ownBundleID, p.identity.bundleID == own { return nil }
            if let block = policy.blockingBlock(for: p.identity) {
                return CloseOrder(pid: p.pid, name: p.name, reason: .blockedApp(block: block.name))
            }
            if closeUnreadable, case let .unavailable(why) = p.browser {
                return CloseOrder(pid: p.pid, name: p.name, reason: .unreadableBrowser(why))
            }
            return nil
        }
    }
}

/// The system calls behind closing a process; the agent uses `NSRunningApplication`, tests a double.
@MainActor
public protocol ProcessControl {
    /// Asks the app to quit.
    func terminate(pid: Int32)
    func forceTerminate(pid: Int32)
    func isRunning(pid: Int32) -> Bool
}

/// Closes processes politely, then by force after `grace` seconds; each pid at most once at a time.
@MainActor
public final class Terminator {
    private let control: ProcessControl
    private let grace: TimeInterval
    private let after: (TimeInterval, @escaping @MainActor () -> Void) -> Void
    private var closing: Set<Int32> = []

    /// `after` schedules a closure on the main actor; tests pass one they fire by hand.
    public init(control: ProcessControl, grace: TimeInterval = 2,
                after: @escaping (TimeInterval, @escaping @MainActor () -> Void) -> Void) {
        self.control = control
        self.grace = grace
        self.after = after
    }

    /// Starts closing `pid`. Returns `false` when it is already being closed.
    @discardableResult
    public func close(pid: Int32) -> Bool {
        guard closing.insert(pid).inserted else { return false }
        control.terminate(pid: pid)
        after(grace) { [weak self] in
            guard let self else { return }
            closing.remove(pid)
            if control.isRunning(pid: pid) { control.forceTerminate(pid: pid) }
        }
        return true
    }
}

/// A tab error that says the whole browser can't be reached right now, as opposed to one rejected
/// assignment. It ends the scan; any other error from a setter counts as a refused block page.
public enum TabFailure: Error, Hashable, Sendable {
    /// The permission for this tier is denied.
    case denied(String)
    /// No answer within the tier's timeout.
    case timedOut(String)
    /// The process quit.
    case gone(String)
}
