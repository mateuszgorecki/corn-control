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
    /// Why the daemon can't be reached, `nil` while it answers.
    var unreachable: String?
    /// The daemon's answer to the last change made from the list (refusals included).
    var message: Message?

    struct Message: Equatable {
        var text: String
        var isError: Bool
        /// The block a lock refused a change to; the list offers to unlock it.
        var refusedBlock: UUID? = nil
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

    var activeBlocks: [BlockStatus] { status?.blocks.filter(\.isActive) ?? [] }

    func status(of id: UUID) -> BlockStatus? { status?.blocks.first { $0.id == id } }

    func block(_ id: UUID) -> Block? { configuration.blocks.first { $0.id == id } }

    private func poll() async {
        while true {
            await refresh()
            try? await Task.sleep(for: .seconds(2))
        }
    }

    /// Reloads status and configuration.
    func refresh() async {
        if case let .status(report) = await send(.status, quiet: true) { status = report }
        if case let .snapshot(state) = await send(.snapshot, quiet: true) { configuration = state.configuration }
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

    /// Sends a change to one block from the list and keeps the daemon's answer for display.
    func change(_ request: DaemonRequest, block: UUID) async {
        switch await send(request) {
        case let .done(text): message = Message(text: text, isError: false)
        case let .refused(text): message = Message(text: "Refused: \(text)", isError: true, refusedBlock: block)
        case let .failed(text): message = Message(text: text, isError: true)
        default: break
        }
    }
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
