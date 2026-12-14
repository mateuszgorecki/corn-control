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

    /// Whether any active block, blocking or counting an allowance, has web rules: tabs are read to
    /// block them or to meter them.
    public var hasWebRules: Bool {
        active.contains { $0.block.web.contains { $0.isWebRule } }
    }
}

/// One browser tab the agent can read and point elsewhere: Apple Events or Accessibility in the agent,
/// a double in tests. Both calls throw `TabFailure` when the browser can't be reached at all.
public protocol TabHandle {
    /// What the tab shows now; see `TabReading` for what counts as `absent`.
    func read() throws -> TabReading
    func setURL(_ url: String) throws
}

/// What happened to one blocked tab.
public enum RedirectResult: Hashable, Sendable {
    /// The tab left the blocked URL; `page` is the index of the block page that took.
    case redirected(to: String, page: Int)
    /// The tab no longer showed the blocked URL before anything was set.
    case moved
    /// The tab couldn't be read before anything was set; counts as an unreadable scan.
    case unreadable
    /// No block page took, so the tab was closed (tier 2).
    case closed
    /// No block page took: the browser kept the blocked URL for every one of them (and its tab).
    case refused
}

/// A tab tier 2 can also close (`⌘W` to its process).
public protocol ClosableTab: TabHandle {
    func close() throws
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

    /// Whether a tab read back after a write or a close demonstrably left the blocked URL: another
    /// URL that may stay, or no page at all. An unreadable tab has not left it.
    func cleared(_ reading: TabReading) -> Bool {
        switch reading {
        case let .present(url): block(for: url) == nil
        case .absent: true
        case .unreadable: false
        }
    }

    /// Redirects a tab that showed `original`, starting at page `first` (a page this browser refused
    /// before is skipped next time). A setter that throws counts as a refusal of that page; only a
    /// `TabFailure` ends the attempt.
    public func redirect(_ tab: TabHandle, original: String, block: Block, first: Int = 0) throws -> RedirectResult {
        switch try tab.read() {
        case .present(original): break
        case .unreadable: return .unreadable
        case .present, .absent: return .moved
        }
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
            if cleared(try tab.read()) { return .redirected(to: target, page: i) }
        }
        return .refused
    }

    /// Tier 2: `redirect`, and when no block page takes, closes the tab. Only a window that then
    /// demonstrably shows another URL or no page counts as `.closed`; still `original` or unreadable is
    /// `.refused`, which means the browser needs tier 4.
    public func redirectOrClose(_ tab: ClosableTab, original: String, block: Block, first: Int = 0) throws -> RedirectResult {
        let result = try redirect(tab, original: original, block: block, first: first)
        guard result == .refused else { return result }
        do {
            try tab.close()
        } catch let failure as TabFailure {
            throw failure
        } catch {
            return .refused
        }
        settle()
        switch try tab.read() {
        case .present(original), .unreadable: return .refused
        case .present, .absent: return .closed
        }
    }
}

/// One running process as the agent sees it.
public struct RunningProcess: Hashable, Sendable {
    public var pid: Int32
    public var name: String
    public var identity: AppIdentity
    /// `nil` for apps that are not browsers; otherwise the state of the tier that reads its tabs
    /// (`unavailable` when none does, see `BrowserTiers.state`).
    public var browser: TierState?

    public init(pid: Int32, name: String, identity: AppIdentity, browser: TierState? = nil) {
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

    /// What the close counts as in the statistics, for the process `identity` under `policy`: an app stop of
    /// the block that blocks it, or a closed browser of the block that needs to see URLs (not a stop).
    public func stop(identity: AppIdentity, policy: EffectivePolicy, at: Date) -> StopEvent? {
        switch reason {
        case .blockedApp:
            return policy.blockingBlock(for: identity).map { .app(bundleID: identity.bundleID, path: identity.path, block: $0.id, at: at) }
        case .unreadableBrowser:
            return policy.urlVisibilityBlock.map {
                .browserClosed(bundleID: identity.bundleID, path: identity.path, block: $0.id, reason: .unreadable, at: at)
            }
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
