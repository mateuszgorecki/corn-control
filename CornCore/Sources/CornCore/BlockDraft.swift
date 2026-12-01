import Foundation

/// A block as the app's editor holds it: numbers and times as typed text, turned into a `Block` on save.
/// It only checks the form; whether a change is allowed is the daemon's decision.
public struct BlockDraft: Hashable, Sendable {
    public enum LockKind: String, CaseIterable, Hashable, Sendable {
        case none, randomText, delay
    }

    public var id: UUID
    public var name: String
    public var enabled: Bool
    public var web: [WebRule]
    public var exceptions: [WebRule]
    public var apps: [AppRule]
    public var mode: BlockMode
    public var continuousBreak: BreakDraft
    public var segments: [SegmentDraft]
    public var lockKind: LockKind
    public var textLength: String
    public var textKind: TextKind
    public var hidden: Bool
    public var clearOnError: Bool
    public var delayMinutes: String
    public var hasLockWindow: Bool
    public var window: LockWindowDraft

    public init(_ b: Block) {
        id = b.id
        name = b.name
        enabled = b.enabled
        web = b.web
        exceptions = b.exceptions
        apps = b.apps
        mode = b.mode
        continuousBreak = BreakDraft(b.continuousBreak)
        segments = b.segments.map(SegmentDraft.init)
        textLength = "20"
        textKind = .characters
        hidden = false
        clearOnError = true
        delayMinutes = "15"
        switch b.lock {
        case .none:
            lockKind = .none
        case let .randomText(length, kind, hidden, clearOnError):
            lockKind = .randomText
            textLength = String(length)
            textKind = kind
            self.hidden = hidden
            self.clearOnError = clearOnError
        case let .delay(minutes):
            lockKind = .delay
            delayMinutes = String(minutes)
        }
        hasLockWindow = b.lockWindow != nil
        window = LockWindowDraft(b.lockWindow ?? LockWindow(kind: .lockedDuring, startMinute: 9 * 60, endMinute: 17 * 60))
    }

    /// A new, empty block.
    public init() { self.init(Block(name: "")) }

    /// Adds the valid rules of `text` (one per line) that aren't there yet; returns the problems of the rest.
    public mutating func addRules(_ text: String, exceptions toExceptions: Bool = false) -> [String] {
        var problems: [String] = []
        for rule in WebRule.rules(fromLines: text) {
            if let p = rule.problem { problems.append(p); continue }
            if toExceptions {
                if !exceptions.contains(rule) { exceptions.append(rule) }
            } else if !web.contains(rule) {
                web.append(rule)
            }
        }
        return problems
    }

    /// What has to be fixed before the block can be saved; empty when `block` is non-nil.
    public var problems: [String] {
        build().problems
    }

    /// The block, or `nil` while `problems` isn't empty.
    public var block: Block? {
        let (block, problems) = build()
        return problems.isEmpty ? block : nil
    }

    private func build() -> (block: Block, problems: [String]) {
        var problems: [String] = []
        func number(_ text: String, _ what: String, _ range: ClosedRange<Int>) -> Int {
            if let n = Int(text.trimmingCharacters(in: .whitespaces)), range.contains(n) { return n }
            problems.append("\(what) must be a number from \(range.lowerBound) to \(range.upperBound)")
            return range.lowerBound
        }
        func time(_ text: String, _ what: String) -> Int {
            if let m = TimeOfDay.parse(text) { return m }
            problems.append("\(what) must be a time like 09:30")
            return 0
        }
        func breakRule(_ d: BreakDraft, _ what: String) -> Break {
            guard d.allowance else { return .none }
            return .allowance(minutes: number(d.minutes, "\(what): allowance minutes", 0...minutesPerDay), reset: d.reset)
        }

        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { problems.append("the block needs a name") }
        problems += (web + exceptions).compactMap(\.problem)

        var segs: [Segment] = []
        if mode == .scheduled {
            for (i, d) in segments.enumerated() {
                let what = "segment \(i + 1)"
                let built = Segment.onDay(d.day, from: time(d.from, "\(what): start"), to: time(d.to, "\(what): end"),
                                          breakRule: breakRule(d.breakRule, what))
                if let o = d.original, o.day == built.day, o.fromMinute == built.fromMinute, o.toMinute == built.toMinute {
                    // Same times: keep the stored endpoints (a segment may span several days), new break rule.
                    segs.append(Segment(start: o.start, end: o.end, breakRule: built.breakRule))
                } else {
                    segs.append(built)
                }
            }
        }

        let lock: Lock
        switch lockKind {
        case .none: lock = .none
        case .randomText:
            lock = .randomText(length: number(textLength, "text length", 1...500), kind: textKind,
                               hidden: hidden, clearOnError: clearOnError)
        case .delay: lock = .delay(minutes: number(delayMinutes, "delay", 1...10_080))
        }

        var lockWindow: LockWindow?
        if hasLockWindow {
            if window.days.isEmpty { problems.append("the lock window needs at least one day") }
            lockWindow = LockWindow(kind: window.kind, startMinute: time(window.from, "lock window start"),
                                    endMinute: time(window.to, "lock window end"), days: window.days)
        }

        let block = Block(
            id: id, name: trimmed, enabled: enabled, mode: mode, web: web, exceptions: exceptions, apps: apps,
            segments: segs, continuousBreak: mode == .continuous ? breakRule(continuousBreak, "break") : .none,
            lock: lock, lockWindow: lockWindow
        )
        let overlapping = block.overlappingSegments
        if problems.isEmpty && !overlapping.isEmpty {
            problems.append("segments \(overlapping.map { String($0 + 1) }.joined(separator: ", ")) overlap")
        }
        return (block, problems)
    }
}

/// A break rule with its minutes as text.
public struct BreakDraft: Hashable, Sendable {
    public var allowance: Bool
    public var minutes: String
    public var reset: AllowanceReset

    public init(_ b: Break) {
        switch b {
        case .none: (allowance, minutes, reset) = (false, "10", .day)
        case let .allowance(m, r): (allowance, minutes, reset) = (true, String(m), r)
        }
    }
}

/// One schedule segment: a day, `HH:MM` start and end (an end at or before the start is the next day).
public struct SegmentDraft: Hashable, Sendable, Identifiable {
    public var id = UUID()
    public var day: Int
    public var from: String
    public var to: String
    public var breakRule: BreakDraft
    /// The stored segment this row came from.
    public var original: Segment?

    public init(_ s: Segment) {
        day = s.day
        from = Describe.time(s.fromMinute)
        to = Describe.time(s.toMinute)
        breakRule = BreakDraft(s.breakRule)
        original = s
    }

    public init(day: Int, from: String = "09:00", to: String = "17:00") {
        self.day = day
        self.from = from
        self.to = to
        breakRule = BreakDraft(.none)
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
