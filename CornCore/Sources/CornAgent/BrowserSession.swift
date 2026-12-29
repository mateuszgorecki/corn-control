import CornCore
import Foundation

/// One tab the agent made go away (or tried to), as it is logged: host and path, never a query string.
public struct PageNote: Hashable, Sendable {
    public var url: String
    public var rule: String
    public var block: String
    public var action: PageAction
    /// From the start of the read that found the page to the end of the action.
    public var took: TimeInterval
}

/// What one read of a browser found and did.
public struct BrowserScan: Sendable {
    /// `nil` when the read says nothing about the browser (it left the bus: it quit).
    public var outcome: TierTracker.Outcome?
    public var detail: String?
    public var windows: [WindowReading] = []
    public var notes: [PageNote] = []
    public var stops: [StopEvent] = []
    /// A blocked page wouldn't go: the browser must be closed (why).
    public var closeBrowser: String?
    /// How long the read took (without the actions).
    public var readTime: TimeInterval = 0
    /// A blocked page waits for its window (`PageAction.notYet`): read again soon.
    public var again = false

    public init(outcome: TierTracker.Outcome?, detail: String? = nil) {
        self.outcome = outcome
        self.detail = detail
    }
}

/// Reads one browser process's windows over a private connection to the accessibility bus, on a queue of its own:
/// a browser that hangs holds up only its own next read. Every read has a hard time limit (`readLimit`), which
/// covers connecting to the bus and finding the browser on it as well.
public final class BrowserSession: @unchecked Sendable {
    public let process: BrowserProcess
    private let queue: DispatchQueue
    /// Opens a connection to the accessibility bus that is ready by the deadline given.
    private let open: (Date) throws -> DBusLink
    /// Touched on `queue` only.
    private var bus: DBusLink?
    private var app: String?
    /// Reads in a row that found a window's blocked page but couldn't act yet (`PageAction.notYet`), by window.
    private var waiting: [AccessibleRef: Int] = [:]

    /// The longest a whole read may take, and a single request within it.
    public static let readLimit: TimeInterval = 2
    public static let callLimit: TimeInterval = 0.75
    /// This session's limit for a whole read (`readLimit`; tests shorten it).
    var limit = BrowserSession.readLimit

    public init(process: BrowserProcess, open: @escaping (Date) throws -> DBusLink = AccessibilityBus.open(until:)) {
        self.process = process
        self.open = open
        queue = DispatchQueue(label: "pl.mateusz.corncontrol.agent.browser.\(process.pid)")
    }

    /// Reads the browser's windows, makes every blocked page it shows go away (`PageGuard`), and calls `done` on
    /// the main queue. `now` stamps the stops (the daemon's time).
    public func scan(policy: EffectivePolicy, compositor: Compositor?, now: @escaping @Sendable () -> Date,
                     done: @escaping @Sendable (BrowserScan) -> Void) {
        queue.async { [self] in
            let result = scanNow(policy: policy, compositor: compositor, now: now)
            DispatchQueue.main.async { done(result) }
        }
    }

    /// Runs `body` with the browser's tree on this session's queue (the agent's `--dump`).
    public func withTree<T>(_ body: (AccessibleRef, AtspiTree) throws -> T) throws -> T {
        try queue.sync {
            let deadline = Date().addingTimeInterval(30)
            let (bus, app) = try connect(until: deadline)
            let tree = AtspiTree(bus: bus, callLimit: Self.callLimit)
            tree.begin(until: deadline)
            return try body(.root(of: app), tree)
        }
    }

    /// The connection and the browser's bus name, looked up once and again after a failure, by `deadline`.
    private func connect(until deadline: Date) throws -> (DBusLink, String) {
        if let bus, bus.connected, let app { return (bus, app) }
        let b = try bus.flatMap { $0.connected ? $0 : nil } ?? open(deadline)
        bus = b
        guard let name = try AccessibilityBus.application(of: process.pid, on: b, until: deadline, callLimit: Self.callLimit) else {
            throw NotRegistered()
        }
        app = name
        return (b, name)
    }

    struct NotRegistered: Error {}

    /// One read and what it did, on `queue`.
    func scanNow(policy: EffectivePolicy, compositor: Compositor?, now: @escaping @Sendable () -> Date) -> BrowserScan {
        let started = Date()
        do {
            let (bus, app) = try connect(until: started.addingTimeInterval(limit))
            let tree = AtspiTree(bus: bus, callLimit: Self.callLimit)
            tree.begin(until: started.addingTimeInterval(limit))
            var result = BrowserScan(outcome: .answered)
            let windows = try TabReader.windows(app: .root(of: app), engine: process.engine, in: tree)
            result.windows = windows
            result.readTime = Date().timeIntervalSince(started)
            if let why = try unreadable(windows, compositor: compositor, tree: tree) {
                result.outcome = .unreadable
                result.detail = why
            }
            let guardian = PageGuard(compositor: compositor, reread: { frame in
                tree.begin(limit: self.limit)
                return try TabReader.reread(frame, engine: self.process.engine, in: tree)
            }, blocked: { policy.blockingBlock(for: $0) != nil })
            let waited = waiting
            waiting = [:]
            for window in windows {
                guard let page = window.pages.first(where: { $0.url.map { policy.blockingBlock(for: $0) != nil } ?? false }),
                      let url = page.url, let block = policy.blockingBlock(for: url) else { continue }
                var action = try guardian.act(window: window, pid: process.pid)
                if case let .notYet(why) = action {
                    let count = (waited[window.frame] ?? 0) + 1
                    if count < PageGuard.patience {
                        waiting[window.frame] = count
                        result.again = true
                        continue
                    }
                    action = .closeBrowser("\(why), \(count) reads in a row")
                }
                result.notes.append(PageNote(url: NormalizedURL.logged(url), rule: block.loggedRule(matching: url), block: block.name,
                                             action: action, took: Date().timeIntervalSince(started)))
                switch action {
                case .moved, .notYet:
                    continue
                case let .closedTab(address):
                    if let stop = StopEvent.site(url, block: block.id, at: now(), tab: "\(process.pid)/\(address)", browser: process.executable) {
                        result.stops.append(stop)
                    }
                case let .closeBrowser(why):
                    if let stop = StopEvent.site(url, block: block.id, at: now(), tab: "\(process.pid)", browser: process.executable) {
                        result.stops.append(stop)
                    }
                    result.closeBrowser = why
                    return result
                }
            }
            return result
        } catch is NotRegistered {
            return BrowserScan(outcome: .unreadable, detail: "not on the accessibility bus")
        } catch let failure as DBusFailure {
            switch failure {
            case let .timedOut(why): return BrowserScan(outcome: .timedOut, detail: why)
            case let .gone(why):
                bus = nil
                app = nil
                return BrowserScan(outcome: nil, detail: why)
            case let .rejected(why):
                app = nil
                return BrowserScan(outcome: .unreadable, detail: why)
            }
        } catch {
            return BrowserScan(outcome: .unreadable, detail: "\(error)")
        }
    }

    /// Why the windows read don't show what the browser shows, `nil` when they do: a window whose page address
    /// can't be read or that wasn't searched to the end (even if it showed pages: one may hide behind the limit),
    /// windows without any document at all, or no window while the compositor lists one of this process. A
    /// blocked page found in a window counts all the same: `scanNow` acts on it.
    func unreadable(_ windows: [WindowReading], compositor: Compositor?, tree: AccessibleTree? = nil) throws -> String? {
        if windows.isEmpty {
            let listed = (try? compositor?.windows().contains { $0.pid == process.pid }) ?? nil
            return listed == false ? nil : "no window on the accessibility bus"
        }
        if let w = windows.first(where: { !$0.readable }) {
            guard w.complete else { return "a window too large to search" }
            // Which attributes the document has instead (names only: never what they hold).
            let keys = w.pages.first { $0.url == nil }.flatMap { try? tree?.documentAttributes($0.document).keys.sorted() }
            return "a page without a readable address" + (keys.map { " (its document has \($0.isEmpty ? "no attributes" : $0.joined(separator: ", ")))" } ?? "")
        }
        if windows.allSatisfy({ $0.pages.isEmpty && $0.hiddenPages == 0 }) { return "no page in any window" }
        return nil
    }
}
