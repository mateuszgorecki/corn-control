import Foundation

/// A block as the app's editor holds it: numbers and times as typed text, turned into a `Block` on save.
/// It only checks the form; whether a change is allowed is the daemon's decision.
public struct BlockDraft: Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var enabled: Bool
    public var web: [WebRule]
    public var exceptions: [WebRule]
    public var apps: [AppRule]
    public var mode: BlockMode
    public var continuousBreak: BreakDraft
    public var segments: [SegmentDraft]
    public var lock: LockDraft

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
        lock = LockDraft(b.lock, window: b.lockWindow)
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
            DraftField.number(text, what, range, &problems)
        }
        func time(_ text: String, _ what: String) -> Int { DraftField.time(text, what, &problems) }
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
                let from = time(d.from, "\(what): start"), to = time(d.to, "\(what): end")
                let rule = breakRule(d.breakRule, what)
                if from == minutesPerDay { problems.append("\(what): start must be before 24:00"); continue }
                guard (0...7).contains(d.endsAfterDays) else {
                    problems.append("\(what): the end day must be 0 to 7 days after the start"); continue
                }
                let length = d.length(from: from, to: to)
                if length > minutesPerWeek { problems.append("\(what) is longer than a week"); continue }
                let start = (d.day * minutesPerDay + from) % minutesPerWeek
                segs.append(Segment(start: start, end: (start + length) % minutesPerWeek, breakRule: rule))
            }
        }

        let (lock, lockWindow) = self.lock.build(&problems)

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

/// One schedule segment: a start day, `HH:MM` start and end, and how many days later it ends.
/// A row read from a segment gives that segment back unchanged, however many days it spans.
public struct SegmentDraft: Hashable, Sendable, Identifiable {
    public var id = UUID()
    /// Day the segment starts on, 0 = Monday.
    public var day: Int
    public var from: String
    public var to: String
    /// Days from the start day to the end day, `0...7`. With `0`, an end at or before the start is the next day.
    public var endsAfterDays: Int
    public var breakRule: BreakDraft

    public init(_ s: Segment) {
        day = s.day
        from = Describe.time(s.fromMinute)
        // Ends at midnight read as 24:00 of the day before, like a day's own "17:00–24:00".
        let end = s.fromMinute + s.duration
        let midnight = end % minutesPerDay == 0
        endsAfterDays = end / minutesPerDay - (midnight ? 1 : 0)
        to = Describe.time(midnight ? minutesPerDay : end % minutesPerDay)
        breakRule = BreakDraft(s.breakRule)
    }

    public init(day: Int, from: String = "09:00", to: String = "17:00", endsAfterDays: Int = 0) {
        self.day = day
        self.from = from
        self.to = to
        self.endsAfterDays = endsAfterDays
        breakRule = BreakDraft(.none)
    }

    /// Minutes from start to end for parsed times; more than a week means the row is invalid.
    func length(from: Int, to: Int) -> Int {
        let days = endsAfterDays == 0 && to <= from ? 1 : endsAfterDays
        return days * minutesPerDay + to - from
    }
}
