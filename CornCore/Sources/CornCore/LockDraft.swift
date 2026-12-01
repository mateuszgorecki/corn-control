import Foundation

/// A lock and its optional lock window as an editor holds them, numbers and times as typed text. Shared
/// by the block and filter editors.
public struct LockDraft: Hashable, Sendable {
    public enum Kind: String, CaseIterable, Hashable, Sendable {
        case none, randomText, delay
    }

    public var kind: Kind
    public var textLength: String
    public var textKind: TextKind
    public var hidden: Bool
    public var clearOnError: Bool
    public var delayMinutes: String
    public var hasLockWindow: Bool
    public var window: LockWindowDraft
    /// The lock the draft was read from. Kept as it is while the fields still say the same, so a lock the
    /// daemon accepted (e.g. a delay longer than the editor offers) never blocks an unrelated edit.
    private let original: Lock
    /// The lock window the draft was read from, kept the same way: the daemon accepts windows the editor
    /// would refuse (e.g. no days), and Protection's editor hides the window controls.
    private let originalWindow: LockWindow?

    public init(_ lock: Lock, window lockWindow: LockWindow?) {
        kind = .none
        textLength = "20"
        textKind = .characters
        hidden = false
        clearOnError = true
        delayMinutes = "15"
        original = lock
        originalWindow = lockWindow
        switch lock {
        case .none:
            break
        case let .randomText(length, textKind, hidden, clearOnError):
            kind = .randomText
            textLength = String(length)
            self.textKind = textKind
            self.hidden = hidden
            self.clearOnError = clearOnError
        case let .delay(minutes):
            kind = .delay
            delayMinutes = String(minutes)
        }
        hasLockWindow = lockWindow != nil
        window = LockWindowDraft(lockWindow ?? LockWindow(kind: .lockedDuring, startMinute: 9 * 60, endMinute: 17 * 60))
    }

    /// The lock as typed, `nil` when a number doesn't read; no range checks.
    private var typed: Lock? {
        func int(_ text: String) -> Int? { Int(text.trimmingCharacters(in: .whitespaces)) }
        switch kind {
        case .none: return Lock.none
        case .randomText:
            return int(textLength).map { .randomText(length: $0, kind: textKind, hidden: hidden, clearOnError: clearOnError) }
        case .delay: return int(delayMinutes).map { .delay(minutes: $0) }
        }
    }

    /// The lock and lock window; what can't be read is added to `problems`. The original lock and window
    /// are kept unchecked while they are unchanged; a changed one must be in the editor's ranges.
    func build(_ problems: inout [String]) -> (Lock, LockWindow?) {
        let lock: Lock
        switch kind {
        case _ where typed == original: lock = original
        case .none: lock = .none
        case .randomText:
            lock = .randomText(length: DraftField.number(textLength, "text length", 1...500, &problems), kind: textKind,
                               hidden: hidden, clearOnError: clearOnError)
        case .delay: lock = .delay(minutes: DraftField.number(delayMinutes, "delay", 1...10_080, &problems))
        }
        guard hasLockWindow else { return (lock, nil) }
        if let originalWindow, window == LockWindowDraft(originalWindow) { return (lock, originalWindow) }
        if window.days.isEmpty { problems.append("the lock window needs at least one day") }
        let from = DraftField.time(window.from, "lock window start", &problems)
        let to = DraftField.time(window.to, "lock window end", &problems)
        return (lock, LockWindow(kind: window.kind, startMinute: from, endMinute: to, days: window.days))
    }
}

/// A lock window with its times as text.
public struct LockWindowDraft: Hashable, Sendable {
    public var kind: LockWindow.Kind
    public var from: String
    public var to: String
    public var days: Set<Int>

    public init(_ w: LockWindow) {
        kind = w.kind
        from = Describe.time(w.startMinute)
        to = Describe.time(w.endMinute)
        days = w.days
    }
}

/// Reading typed numbers and times, with the problem worded for the editor.
enum DraftField {
    static func number(_ text: String, _ what: String, _ range: ClosedRange<Int>, _ problems: inout [String]) -> Int {
        if let n = Int(text.trimmingCharacters(in: .whitespaces)), range.contains(n) { return n }
        problems.append("\(what) must be a number from \(range.lowerBound) to \(range.upperBound)")
        return range.lowerBound
    }

    static func time(_ text: String, _ what: String, _ problems: inout [String]) -> Int {
        if let m = TimeOfDay.parse(text) { return m }
        problems.append("\(what) must be a time like 09:30")
        return 0
    }
}
