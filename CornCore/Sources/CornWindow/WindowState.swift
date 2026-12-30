import CornCore
import Foundation

/// What came back for one request: the daemon's reply, or why the daemon couldn't be asked (the connection failed).
public enum Outcome: Equatable, Sendable {
    case reply(DaemonReply)
    case unreachable(String)
}

/// Whether the window can talk to `corn-controld`.
public enum Reach: Equatable, Sendable {
    /// Not asked yet.
    case unknown
    case answering
    /// The daemon isn't running or doesn't answer.
    case unreachable(String)
    /// The daemon answers, but not to this user.
    case notAllowed(String)
}

/// What a lock guards: a block or a filter.
public enum LockTarget: Hashable, Sendable {
    case block(UUID)
    case filter(UUID)

    public var id: UUID {
        switch self {
        case let .block(id), let .filter(id): id
        }
    }

    /// The request that starts an unlock, or answers its challenge with `text`.
    public func unlockRequest(text: String?) -> DaemonRequest {
        switch self {
        case let .block(id): .unlock(block: id.uuidString, text: text)
        case let .filter(id): .unlockFilter(filter: id.uuidString, text: text)
        }
    }

    /// The request of "Lock again".
    public var lockAgainRequest: DaemonRequest {
        switch self {
        case let .block(id): .lock(block: id.uuidString)
        case let .filter(id): .lockFilter(filter: id.uuidString)
        }
    }
}

/// What the unlock dialog shows of the block or filter it unlocks.
public struct LockSubject: Equatable, Sendable {
    public var name: String
    public var lock: Lock
    public var lockWindow: LockWindow?
    /// The daemon's word on the lock, `nil` before its status.
    public var status: BlockStatus.LockStatus?
}

/// One line of text the window shows under the list or in a dialog: the daemon's answer to a change.
public struct Notice: Equatable, Sendable {
    public var text: String
    public var isError: Bool
    /// The block or filter a lock refused the change to: the list offers "Unlock…" next to the notice.
    public var refused: LockTarget?

    public init(text: String, isError: Bool, refused: LockTarget? = nil) {
        self.text = text
        self.isError = isError
        self.refused = refused
    }

    /// The notice for the answer to a change of `target` (`nil`: a reply that is no answer to a change).
    public static func answer(_ outcome: Outcome, target: LockTarget?) -> Notice? {
        switch outcome {
        case let .reply(.done(text)): Notice(text: text, isError: false)
        case let .reply(.refused(text)): Notice(text: "Refused: \(text)", isError: true, refused: target)
        case let .reply(.failed(text)), let .unreachable(text): Notice(text: text, isError: true)
        case .reply: nil
        }
    }

    /// The words for a refusal or failure, `nil` for any other outcome (as the macOS window shows them).
    public static func problem(_ outcome: Outcome) -> String? {
        switch outcome {
        case let .reply(.refused(text)): "Refused: \(text)"
        case let .reply(.failed(text)), let .unreachable(text): text
        default: nil
        }
    }
}

/// Everything the Linux window knows from `corn-controld`: the configuration, which blocks are active and how each
/// is locked, whether the daemon answers, and its answer to the last change from the list. Every change is a request
/// to the daemon; nothing here decides whether it is allowed.
public struct WindowState: Sendable {
    public var configuration = Configuration()
    public var status: StatusReport?
    public var reach = Reach.unknown
    /// The daemon's answer to the last change made from the block list.
    public var notice: Notice?
    /// The daemon's answer to the last change made from the filter list ("Refresh Lists" included).
    public var filterNotice: Notice?
    /// The daemon's time at the last status, tied to the monotonic clock.
    var anchor: DaemonTimeAnchor?

    public init() {}

    /// Takes the replies of one refresh (status, then snapshot; `nil` when the snapshot wasn't asked for) at
    /// `monotonic` (`DaemonTimeAnchor.monotonicNow()`).
    public mutating func refreshed(status: Outcome, snapshot: Outcome?, monotonic: TimeInterval) {
        for outcome in [status] + (snapshot.map { [$0] } ?? []) {
            switch outcome {
            case let .unreachable(text):
                reach = Self.denied(text) ? .notAllowed(text) : .unreachable(text)
                return
            case let .reply(.refused(text)):
                // The daemon refuses every request of a user it doesn't serve.
                reach = .notAllowed(text)
                return
            case let .reply(.status(report)):
                self.status = report
                anchor = DaemonTimeAnchor(at: report.at, monotonic: monotonic)
                reach = .answering
            case let .reply(.snapshot(state)):
                configuration = state.configuration
            case let .reply(.failed(text)):
                reach = .unreachable(text)
                return
            case .reply:
                break
            }
        }
    }

    /// Takes the outcome of a change made from a list (a switch, "Lock again", "Refresh Lists"): its notice under
    /// the list `target` is in (`nil`: no list's), and the reach.
    public mutating func answered(_ outcome: Outcome, target: LockTarget?) {
        if case let .unreachable(text) = outcome { reach = Self.denied(text) ? .notAllowed(text) : .unreachable(text) }
        guard let target, let notice = Notice.answer(outcome, target: target) else { return }
        switch target {
        case .block: self.notice = notice
        case .filter: filterNotice = notice
        }
    }

    /// Takes the answer to "Refresh Lists", shown under the filter list.
    public mutating func listsRefreshed(_ outcome: Outcome) {
        if case let .unreachable(text) = outcome { reach = Self.denied(text) ? .notAllowed(text) : .unreachable(text) }
        if let notice = Notice.answer(outcome, target: nil) { filterNotice = notice }
    }

    /// A connection the system refused for want of permission (the socket's mode), not for want of a daemon.
    static func denied(_ text: String) -> Bool {
        text.contains("Permission denied") || text.contains("Operation not permitted")
    }

    /// The daemon's time at monotonic reading `monotonic`: the last status's time carried on; `fallback` (this
    /// machine's clock) before any status came in.
    public func now(monotonic: TimeInterval, fallback: Date) -> Date { anchor?.now(monotonic: monotonic) ?? fallback }

    public func block(_ id: UUID) -> Block? { configuration.blocks.first { $0.id == id } }

    public func status(of id: UUID) -> BlockStatus? { status?.blocks.first { $0.id == id } }

    /// The rows of the block list, in the configuration's order.
    public func rows(now: Date, calendar: Calendar = .current) -> [BlockRow] {
        configuration.blocks.map { BlockRow($0, status: status(of: $0.id), now: now, calendar: calendar) }
    }

    /// Whether the list shows its empty state: the daemon answered and there is no block.
    public var isEmpty: Bool { reach == .answering && configuration.blocks.isEmpty }

    /// The block the notice's "Unlock…" is for, while that block still exists.
    public var unlockOffer: LockTarget? {
        guard let target = notice?.refused, case let .block(id) = target, block(id) != nil else { return nil }
        return target
    }

    // MARK: Filters

    public func filter(_ id: UUID) -> Filter? { configuration.filters.first { $0.id == id } }

    public func filterStatus(of id: UUID) -> FilterStatus? { status?.filters.first { $0.id == id } }

    /// The rows of the filter list, in the configuration's order.
    public func filterRows(now: Date, calendar: Calendar = .current) -> [FilterRow] {
        configuration.filters.map { f in
            FilterRow(f, status: filterStatus(of: f.id), lists: f.sources.map { ($0, list($0)) }, waiting: loosening(of: f.name),
                      now: now, calendar: calendar)
        }
    }

    /// Whether the filter list shows its empty state: the daemon answered and there is no filter.
    public var filtersEmpty: Bool { reach == .answering && configuration.filters.isEmpty }

    /// The download state of a list source, `nil` while it was never tried.
    public func list(_ source: ListSource) -> ListStatus? { status?.resolver?.list(source) }

    /// When a loosening change of the filter named `name` applies, while one waits out its cooldown.
    public func loosening(of name: String) -> Date? { status?.resolver?.waiting.first { $0.filter == name }?.at }

    /// The filter the filter notice's "Unlock…" is for, while it exists and can be unlocked.
    public var filterUnlockOffer: LockTarget? {
        guard let target = filterNotice?.refused, case let .filter(id) = target, let f = filter(id), !f.alwaysLocked else { return nil }
        return target
    }

    /// The block or filter `target` names, as the unlock dialog shows it; `nil` once it is gone.
    public func subject(_ target: LockTarget) -> LockSubject? {
        switch target {
        case let .block(id):
            block(id).map { LockSubject(name: $0.name, lock: $0.lock, lockWindow: $0.lockWindow, status: status(of: id)?.lock) }
        case let .filter(id):
            filter(id).map { LockSubject(name: $0.name, lock: $0.lock, lockWindow: $0.lockWindow, status: filterStatus(of: id)?.lock) }
        }
    }

    /// The line about the daemon, `nil` while it answers.
    public var daemonLine: String? {
        switch reach {
        case .unknown: "Asking corn-controld…"
        case .answering: nil
        case let .unreachable(why): "corn-controld can't be reached: \(why). The window keeps trying."
        case let .notAllowed(why): "This user may not use corn-controld: \(why)"
        }
    }

    /// The line about the agent, `nil` while it reports use (or the daemon doesn't say).
    public var agentLine: String? {
        guard reach == .answering, let status else { return nil }
        if status.agentReported == false {
            return "The agent isn't reporting use: no report since corn-controld started, so allowances count as used up."
        }
        if let since = status.agentSilentSince {
            let line = "The agent isn't reporting use: silent since \(since.formatted(date: .abbreviated, time: .shortened)), "
                + "so allowances count as used up"
            return line + (status.browsersClosed ? "; browsers are closed while a block with paths or exceptions is active." : ".")
        }
        return nil
    }
}

/// What "Unlock…" / "Lock again" in a row does.
public enum LockAction: Equatable, Sendable {
    /// Opens the unlock dialog.
    case unlock
    /// Ends an unlock with no end (always allowed, it tightens).
    case lockAgain
}

/// One row of the block list: what it shows and which of its controls are on.
public struct BlockRow: Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var summary: String
    /// What the block does now and what happens next (empty before the daemon's status).
    public var activity: String
    public var lock: String
    /// The switch's position: the block is on.
    public var enabled: Bool
    /// The switch can be used: a locked block that is on can't be switched off until it is unlocked.
    public var switchable: Bool
    public var lockAction: LockAction?

    public init(_ block: Block, status: BlockStatus?, now: Date, calendar: Calendar = .current) {
        id = block.id
        name = block.name
        summary = BlockText.summary(block)
        activity = status.map { BlockText.activity($0, now: now, calendar: calendar, separator: "\n") } ?? ""
        lock = status.map { StatusText.lock($0.lock, now: now, calendar: calendar) } ?? ""
        enabled = block.enabled
        switchable = !(block.enabled && status?.lock.isLocked == true)
        if status?.lock.canLockAgain == true {
            lockAction = .lockAgain
        } else if block.lock != .none || block.lockWindow != nil {
            lockAction = .unlock
        } else {
            lockAction = nil
        }
    }

    /// The request the switch sends when moved to `on`.
    public func switchRequest(_ on: Bool) -> DaemonRequest { .setEnabled(block: id.uuidString, enabled: on) }

    /// The request of "Lock again".
    public var lockAgainRequest: DaemonRequest { .lock(block: id.uuidString) }
}

/// One list source of a filter's row: its host and file, and its last download.
public struct ListLine: Equatable, Sendable {
    public var label: String
    public var url: String
    /// "12,345 entries · refreshed …", or "not fetched yet".
    public var text: String
    /// The last download failed.
    public var failed: Bool
}

/// One row of the filter list: what it shows and which of its controls are on.
public struct FilterRow: Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var summary: String
    /// Why the switch and unlock aren't offered, for a filter that holds resolver settings.
    public var alwaysLocked: String?
    /// "Loosening change applies at 17:00", while one waits.
    public var waiting: String?
    public var lists: [ListLine]
    public var lock: String
    public var enabled: Bool
    /// "on" or "off".
    public var state: String { enabled ? "on" : "off" }
    /// The switch can be used: a locked filter that is on can't be switched off until it is unlocked.
    public var switchable: Bool
    public var lockAction: LockAction?

    public init(_ filter: Filter, status: FilterStatus?, lists: [(ListSource, ListStatus?)], waiting: Date?, now: Date,
                calendar: Calendar = .current) {
        id = filter.id
        name = filter.name
        summary = FilterText.summary(filter)
        alwaysLocked = filter.alwaysLocked ? FilterText.alwaysLocked : nil
        self.waiting = waiting.map(FilterText.loosening)
        self.lists = lists.map { source, list in
            ListLine(label: FilterText.label(source), url: source.url, text: list?.summary ?? "not fetched yet", failed: list?.error != nil)
        }
        lock = status.map { StatusText.lock($0.lock, now: now, calendar: calendar) } ?? ""
        enabled = filter.enabled
        let locked = filter.alwaysLocked || status?.lock.isLocked == true
        switchable = !(filter.enabled && locked)
        if status?.lock.canLockAgain == true {
            lockAction = .lockAgain
        } else if !filter.alwaysLocked && (filter.lock != .none || filter.lockWindow != nil) {
            lockAction = .unlock
        } else {
            lockAction = nil
        }
    }

    /// The request the switch sends when moved to `on`.
    public func switchRequest(_ on: Bool) -> DaemonRequest { .setFilterEnabled(filter: id.uuidString, enabled: on) }

    /// The request of "Lock again".
    public var lockAgainRequest: DaemonRequest { .lockFilter(filter: id.uuidString) }
}

/// What the header switches between, as on macOS.
public enum WindowSection: String, CaseIterable, Sendable {
    case blocks = "Blocks"
    case filters = "Filters"
    case statistics = "Statistics"

    /// The name of the page in the window's stack.
    public var page: String { rawValue.lowercased() }

    /// The keyboard shortcut that shows the section: Ctrl+1, Ctrl+2, Ctrl+3.
    public var shortcut: String { "<Control>\(Self.allCases.firstIndex(of: self)! + 1)" }

    /// What "New" makes in the section, `nil` where it makes nothing.
    public var newTitle: String? {
        switch self {
        case .blocks: "New Block"
        case .filters: "New Filter"
        case .statistics: nil
        }
    }
}
