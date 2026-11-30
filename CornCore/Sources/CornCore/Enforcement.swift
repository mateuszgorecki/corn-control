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

    /// Where a tab showing `url` must go instead, or `nil` when it may stay.
    public func redirect(_ url: String, to page: BlockPage) -> String? {
        guard !page.contains(url), let block = blockingBlock(for: url) else { return nil }
        return page.url(for: url, block: block.name)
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
