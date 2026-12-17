import Foundation

/// One tab sent away or closed, as the agent logs it: the URL as host and path (no query), the rule and
/// block behind it, and which tab it was.
public struct SweepNote: Hashable, Sendable, CustomStringConvertible {
    /// `NormalizedURL.logged` of the URL the tab showed.
    public var url: String
    /// The block's rule that matched it, quoted and redacted (`Block.loggedRule`), or `(none)`.
    public var rule: String
    public var block: String
    public var tab: String
    /// The tab was closed (tier 2), not sent to a block page.
    public var closed: Bool

    public var description: String {
        "\(url) by rule \(rule) of \"\(block)\", tab \(tab)"
    }
}

/// What a scan did to a browser's blocked tabs, kept as it goes: a tab that fails later never takes back the
/// stops of the tabs already sent away.
public struct TabSweep: Sendable {
    /// `(original, block page)` for every tab that left a blocked URL.
    public var redirected: [(original: String, target: String)] = []
    /// Blocked URLs whose tab was closed because no block page took (tier 2).
    public var closed: [String] = []
    /// One stop per tab sent away or closed, with the block that enforced it and when.
    public var stops: [StopEvent] = []
    /// One log note per tab sent away or closed.
    public var notes: [SweepNote] = []
    /// The first block page this browser accepted.
    public var acceptedPage: Int?
    /// The URL a tab kept when the browser refused every block page; the sweep ends there.
    public var refused: String?

    public init() {}

    /// The stops as the browser with `bundleID` reports them: each names that browser unless it names one.
    public func stops(in bundleID: String?) -> [StopEvent] {
        stops.map { stop in
            var stop = stop
            if stop.browser == nil, let bundleID, !bundleID.isEmpty { stop.browser = bundleID }
            return stop
        }
    }

    /// Notes a tab that left `original`, blocked by `block`, at `at`; `tab` is an opaque name of the tab.
    public mutating func left(_ original: String, to result: RedirectResult, block: Block, tab: String, at: Date) {
        switch result {
        case let .redirected(target, page):
            redirected.append((original, target))
            acceptedPage = page
        case .closed:
            closed.append(original)
        case .moved, .unreadable, .refused:
            return
        }
        notes.append(SweepNote(url: NormalizedURL.logged(original), rule: block.loggedRule(matching: original),
                               block: block.name, tab: tab, closed: result == .closed))
        if let stop = StopEvent.site(original, block: block.id, at: at, tab: tab) { stops.append(stop) }
    }
}

extension Redirector {
    /// Tier 1 over several tabs (`id` is an opaque name of each): redirects every tab still showing a blocked
    /// URL, starting each at the last page that took. Ends at the first refusal (`sweep.refused`); a
    /// `TabFailure` or browser error is thrown, and `sweep` keeps what was done before it.
    public func sweep(_ tabs: [(tab: TabHandle, id: String)], first: Int, now: () -> Date, into sweep: inout TabSweep) throws {
        var first = first
        for (tab, id) in tabs {
            guard case let .present(original) = try tab.read(), let block = block(for: original) else { continue }
            let result = try redirect(tab, original: original, block: block, first: first)
            if case .refused = result {
                sweep.refused = original
                return
            }
            sweep.left(original, to: result, block: block, tab: id, at: now())
            if let page = sweep.acceptedPage { first = page }
        }
    }
}
