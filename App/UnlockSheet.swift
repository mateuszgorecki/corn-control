import CornCore
import SwiftUI

/// Asks the daemon to unlock one block and walks through what it wants: type a random text (paste
/// refused), or wait out a delay with a countdown. Whether the block unlocks is the daemon's answer.
struct UnlockSheet: View {
    let model: DaemonModel
    let blockID: UUID
    @State private var challenge: String?
    @State private var input = ""
    @State private var answer: DaemonModel.Message?
    @State private var started = false
    @Environment(\.dismiss) private var dismiss

    private var block: Block? { model.block(blockID) }
    private var lockStatus: BlockStatus.LockStatus? { model.status(of: blockID)?.lock }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Unlock \(block?.name ?? "block")").font(.title2)
            if let block { Text("Lock: \(Describe.lock(block.lock))").foregroundStyle(.secondary) }
            if !started {
                ProgressView()
            } else if let challenge {
                challengeView(challenge)
            } else {
                stateView
            }
            if let answer {
                Text(answer.text)
                    .foregroundStyle(answer.isError ? .red : .primary)
                    .accessibilityIdentifier("unlock.answer")
            }
            HStack {
                Spacer()
                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("unlock.close")
            }
        }
        .padding(20)
        .frame(width: 480)
        .task { await start() }
    }

    private func start() async {
        let reply = await model.send(.unlock(block: blockID.uuidString, text: nil))
        switch reply {
        case let .challenge(_, text): challenge = text
        case let .done(text): answer = DaemonModel.Message(text: text, isError: false)
        default: answer = reply.problem.map { DaemonModel.Message(text: $0, isError: true) }
        }
        started = true
    }

    // MARK: Random text

    private var hidden: Bool {
        if case let .randomText(_, _, hidden, _) = block?.lock { return hidden }
        return false
    }

    private var clearOnError: Bool {
        if case let .randomText(_, _, _, clear) = block?.lock { return clear }
        return true
    }

    @ViewBuilder private func challengeView(_ text: String) -> some View {
        Text("Type this text exactly (pasting is disabled):")
        // A long challenge scrolls inside a bounded region so the field and buttons stay on screen.
        ScrollView {
            Text(text)
                .font(.body.monospaced())
                .textSelection(.disabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("unlock.challenge")
        }
        .frame(maxHeight: Self.challengeHeight)
        .fixedSize(horizontal: false, vertical: true)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
        .accessibilityIdentifier("unlock.challengeScroll")
        UnpasteableTextField(
            text: $input, hidden: hidden, identifier: "unlock.input",
            onRefused: { answer = DaemonModel.Message(text: "Pasting is disabled; type the text.", isError: true) },
            onSubmit: { Task { await submit() } }
        )
        .frame(height: 24)
        if hidden {
            Text("Hidden while you type: \(input.count) of \(text.count) characters")
                .font(.caption).foregroundStyle(.secondary)
                .accessibilityIdentifier("unlock.typedCount")
        }
        Button("Unlock") { Task { await submit() } }
            .keyboardShortcut(.defaultAction)
            .disabled(input.isEmpty)
            .accessibilityIdentifier("unlock.submit")
    }

    private func submit() async {
        let reply = await model.send(.unlock(block: blockID.uuidString, text: input))
        if case let .done(text) = reply {
            challenge = nil
            answer = DaemonModel.Message(text: text, isError: false)
        } else {
            if clearOnError { input = "" }
            answer = reply.problem.map { DaemonModel.Message(text: $0, isError: true) }
        }
    }

    // MARK: Delay and the rest

    @ViewBuilder private var stateView: some View {
        switch lockStatus {
        case let .waiting(until):
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Text("You can loosen \(block?.name ?? "the block") in \(Self.countdown(until.timeIntervalSince(context.date)))")
                    .font(.title3.monospacedDigit())
                    .accessibilityIdentifier("unlock.countdown")
            }
            Text("from \(until.formatted(date: .omitted, time: .standard))").foregroundStyle(.secondary)
        case let .unlocked(until):
            Text(until.map { "Unlocked until \($0.formatted(date: .omitted, time: .shortened)): you can loosen it now." }
                 ?? "Unlockable now (lock window): you can loosen it now.")
                .accessibilityIdentifier("unlock.unlocked")
        default:
            EmptyView()
        }
    }

    /// Tallest the challenge region gets before it scrolls.
    static let challengeHeight: CGFloat = 240

    static func countdown(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds.rounded(.up)))
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}
