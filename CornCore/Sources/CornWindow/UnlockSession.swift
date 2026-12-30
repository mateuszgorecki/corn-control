import CornCore
import Foundation

/// One open unlock dialog: asks the daemon to unlock a block or filter and walks through what it wants, a random text typed
/// (never pasted) or a delay waited out with a countdown. Whether it unlocks is the daemon's answer.
public struct UnlockSession: Sendable {
    public let target: LockTarget
    /// The daemon's challenge text while one waits for an answer.
    public private(set) var challenge: String?
    /// The first answer came in.
    public private(set) var started = false
    /// What is typed in the field.
    public var input = ""
    /// The daemon's last answer, or the refusal of a paste.
    public var answer: Notice?
    /// The answer is on its way.
    public var busy = false

    public init(target: LockTarget) { self.target = target }

    /// What the field says when a paste or a drop was refused.
    public static let pasteRefused = "Pasting is disabled; type the text."

    /// The request that starts the unlock (sent when the dialog opens).
    public var startRequest: DaemonRequest { target.unlockRequest(text: nil) }

    /// Takes the answer to the start: a challenge to type, or the daemon's words (a delay started, a lock window,
    /// a refusal).
    public mutating func startAnswered(_ outcome: Outcome) {
        started = true
        busy = false
        switch outcome {
        case let .reply(.challenge(_, text)): challenge = text
        case let .reply(.done(text)): answer = Notice(text: text, isError: false)
        default: answer = Notice.problem(outcome).map { Notice(text: $0, isError: true) }
        }
    }

    /// "Unlock" is on: a challenge waits, something is typed and no answer is on its way.
    public var canSubmit: Bool { challenge != nil && !input.isEmpty && !busy }

    /// The request of "Unlock", `nil` while it is off.
    public var submitRequest: DaemonRequest? { canSubmit ? target.unlockRequest(text: input) : nil }

    /// Takes the answer to the typed text; `lock` is the block's or filter's lock (whether a wrong entry clears the field).
    public mutating func submitAnswered(_ outcome: Outcome, lock: Lock?) {
        busy = false
        if case let .reply(.done(text)) = outcome {
            challenge = nil
            input = ""
            answer = Notice(text: text, isError: false)
            return
        }
        if Self.clearsOnError(lock) { input = "" }
        answer = Notice.problem(outcome).map { Notice(text: $0, isError: true) }
    }

    /// A paste, a drop or a middle click was refused.
    public mutating func pasteRefused() { answer = Notice(text: Self.pasteRefused, isError: true) }

    /// The field hides what is typed.
    public static func hidden(_ lock: Lock?) -> Bool {
        if case let .randomText(_, _, hidden, _) = lock { return hidden }
        return false
    }

    static func clearsOnError(_ lock: Lock?) -> Bool {
        if case let .randomText(_, _, _, clear) = lock { return clear }
        return true
    }

    /// "Hidden while you type: 3 of 20 characters", for a hidden field.
    public func typedCount(_ lock: Lock?) -> String? {
        guard Self.hidden(lock), let challenge else { return nil }
        return "Hidden while you type: \(input.count) of \(challenge.count) characters"
    }

    /// The line under the title: the lock and its lock window.
    public static func lockLine(_ subject: LockSubject?) -> String? {
        guard let subject else { return nil }
        var line = "Lock: \(Describe.lock(subject.lock))"
        if let window = subject.lockWindow { line += " · lock window: \(Describe.lockWindow(window))" }
        return line
    }

    /// The line while no challenge waits: the delay's countdown, or that the block is unlocked; `nil` otherwise.
    public func stateLine(name: String, status: BlockStatus.LockStatus?, now: Date, calendar: Calendar = .current) -> String? {
        guard started, challenge == nil else { return nil }
        switch status {
        case let .waiting(until):
            return "You can loosen \(name) in \(BlockText.countdown(until.timeIntervalSince(now))) (at \(StatusText.clock(until, now: now, calendar: calendar)))"
        case .unlocked(_, true?):
            return "Unlocked: you can loosen it now, until you lock it again."
        case let .unlocked(until, _):
            return until.map { "Unlocked until \(StatusText.clock($0, now: now, calendar: calendar)): you can loosen it now." }
                ?? "Unlockable now (lock window): you can loosen it now."
        default:
            return nil
        }
    }

    /// The line while waiting for the first answer.
    public var startingLine: String? { started ? nil : "Asking corn-controld…" }
}
