import CornCore
import CornXPC
import Foundation
import os

let log = Logger(subsystem: "pl.mateusz.corncontrol", category: "app")

/// What the app knows from `corn-controld`: the configuration, which blocks are active and how locked
/// they are. Every change is a request to the daemon; the app never decides whether it is allowed.
@MainActor @Observable
final class DaemonModel {
    let client: DaemonClient
    var configuration = Configuration()
    var status: StatusReport?
    /// The daemon's time at the last status, tied to the monotonic clock.
    private var anchor: DaemonTimeAnchor?
    /// The daemon's time now, carried on from the last status by the monotonic clock; refreshed on every poll
    /// (also while the menu bar item is open), so countdowns tick.
    private(set) var now = Date()
    /// Why the daemon can't be reached, `nil` while it answers.
    var unreachable: String?
    /// The daemon's answer to the last change made from the block list (refusals included).
    var message: Message?
    /// The daemon's answer to the last change made from the filter list.
    var filterMessage: Message?
    /// Called after each refresh while the daemon says it is uninstalled (the app unregisters the services).
    var onUninstalled: (@MainActor () -> Void)?
    /// This app's version, which the daemon's and the agent's are compared with.
    let appVersion = ComponentVersion.current
    /// The daemon or the agent still runs an older build than this app (an update they haven't switched to).
    private(set) var skew: UpdateSkew?
    /// When the app first saw the current skew (this Mac's clock, like the 2-minute patience it measures).
    private var skewSince: Date?
    /// The one calm line about the update in progress, `nil` while nothing is behind; refreshed at every poll.
    private(set) var updateLine: String?
    /// Whether the daemon was asked to check its executable (once per launch).
    private var nudged = false

    struct Message: Equatable {
        var text: String
        var isError: Bool
        /// The block or filter a lock refused a change to; the list offers to unlock it.
        var refused: LockTarget? = nil
    }

    /// `--dev DIR` in the launch arguments reaches a dev daemon, as in `cornctl`.
    static func endpoint(arguments: [String] = CommandLine.arguments) -> DaemonEndpoint {
        if let i = arguments.firstIndex(of: "--dev"), i + 1 < arguments.count {
            return .dev(directory: URL(fileURLWithPath: arguments[i + 1]))
        }
        return .production
    }

    init(endpoint: DaemonEndpoint = DaemonModel.endpoint()) {
        client = DaemonClient(endpoint: endpoint, timeout: 5)
        Task { await poll() }
    }

    /// The daemon's time now: the last status's time plus the monotonic time since (a change of this Mac's
    /// wall clock doesn't move it); this Mac's clock before any status came in.
    private func daemonTime() -> Date { anchor?.now(monotonic: DaemonTimeAnchor.monotonicNow()) ?? Date() }

    var activeBlocks: [BlockStatus] { status?.blocks.filter(\.isActive) ?? [] }

    func status(of id: UUID) -> BlockStatus? { status?.blocks.first { $0.id == id } }

    func block(_ id: UUID) -> Block? { configuration.blocks.first { $0.id == id } }

    func filter(_ id: UUID) -> Filter? { configuration.filters.first { $0.id == id } }

    func filterStatus(of id: UUID) -> FilterStatus? { status?.filters.first { $0.id == id } }

    /// The download state of one list source, `nil` when the daemon has none.
    func list(_ source: ListSource) -> ListStatus? { status?.resolver?.list(source) }

    /// When a loosening change to filter `name` applies (the resolver's cooldown), `nil` when none waits.
    func loosening(of name: String) -> Date? { status?.resolver?.waiting.first { $0.filter == name }?.at }

    private func poll() async {
        while true {
            await refresh()
            now = daemonTime()
            try? await Task.sleep(for: .seconds(2))
        }
    }

    /// Reloads status and configuration.
    func refresh() async {
        if case let .status(report) = await send(.status, quiet: true) {
            status = report
            anchor = DaemonTimeAnchor(at: report.at, monotonic: DaemonTimeAnchor.monotonicNow())
            noteSkew(report)
        }
        if case let .snapshot(state) = await send(.snapshot, quiet: true) { configuration = state.configuration }
        if case .done? = status?.uninstall { onUninstalled?() }
    }

    /// Tracks whether the daemon or the agent is behind this app; the first time the daemon is, asks it to check
    /// its executable now (only a check: a daemon before that request refuses it, and nothing else follows).
    private func noteSkew(_ report: StatusReport) {
        let now = Date()
        skew = UpdateSkew(app: appVersion, status: report)
        guard let skew else {
            skewSince = nil
            updateLine = nil
            return
        }
        let since = skewSince ?? now
        skewSince = since
        updateLine = skew.line(since: since, now: now)
        if !nudged, skew.lags.contains(where: { $0.part == "daemon" }) {
            nudged = true
            Task { await send(.checkForUpdate, quiet: true) }
        }
    }

    /// Sends one request off the main thread. A connection failure comes back as `.failed` and marks the
    /// daemon unreachable; a change refreshes the model.
    @discardableResult
    func send(_ request: DaemonRequest, quiet: Bool = false) async -> DaemonReply {
        let client = self.client
        let reply: DaemonReply
        do {
            reply = try await Task.detached { try client.send(request) }.value
            unreachable = nil
        } catch {
            let text = (error as? DaemonClientError)?.description ?? "\(error)"
            if !quiet { log.error("request failed: \(text, privacy: .public)") }
            unreachable = text
            return .failed(text)
        }
        if !quiet { await refresh() }
        return reply
    }

    /// Sends a change to one block or filter from its list and keeps the daemon's answer for display.
    func change(_ request: DaemonRequest, of target: LockTarget) async {
        let answer: Message
        switch await send(request) {
        case let .done(text): answer = Message(text: text, isError: false)
        case let .refused(text): answer = Message(text: "Refused: \(text)", isError: true, refused: target)
        case let .failed(text): answer = Message(text: text, isError: true)
        default: return
        }
        switch target {
        case .block: message = answer
        case .filter: filterMessage = answer
        }
    }

    // MARK: Locks of blocks and filters

    /// Whether `target` still exists.
    func exists(_ target: LockTarget) -> Bool { name(of: target) != nil }

    func name(of target: LockTarget) -> String? {
        switch target {
        case let .block(id): block(id)?.name
        case let .filter(id): filter(id)?.name
        }
    }

    /// The lock the user set on `target`.
    func lock(of target: LockTarget) -> Lock? {
        switch target {
        case let .block(id): block(id)?.lock
        case let .filter(id): filter(id)?.lock
        }
    }

    /// How locked `target` is now, as the daemon says.
    func lockStatus(of target: LockTarget) -> BlockStatus.LockStatus? {
        switch target {
        case let .block(id): status(of: id)?.lock
        case let .filter(id): filterStatus(of: id)?.lock
        }
    }

    /// Locks `target` again: ends its unlock (always allowed, it tightens).
    func lockAgain(_ target: LockTarget) async -> DaemonReply {
        switch target {
        case let .block(id): await send(.lock(block: id.uuidString))
        case let .filter(id): await send(.lockFilter(filter: id.uuidString))
        }
    }

    /// Starts an unlock of `target`, or answers its challenge with `text`.
    func unlock(_ target: LockTarget, text: String?) async -> DaemonReply {
        switch target {
        case let .block(id): await send(.unlock(block: id.uuidString, text: text))
        case let .filter(id): await send(.unlockFilter(filter: id.uuidString, text: text))
        }
    }
}

/// Something with a lock the app can unlock: a block or a filter.
enum LockTarget: Hashable, Identifiable {
    case block(UUID)
    case filter(UUID)

    var id: Self { self }
}

extension DaemonReply {
    /// The daemon's words for a refusal or failure, `nil` for any other answer.
    var problem: String? {
        switch self {
        case let .refused(text): "Refused: \(text)"
        case let .failed(text): text
        default: nil
        }
    }
}
