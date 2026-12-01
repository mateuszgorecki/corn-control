import Foundation

extension WebRule {
    /// Why the pattern can't be a web rule, or `nil` when it can. Shown by the editor and refused by the daemon.
    public var problem: String? {
        let p = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        if p.isEmpty { return "empty rule" }
        if p.lowercased().hasPrefix("file:") { return "“\(p)” is not a web address" }
        // A whole-URL wildcard is matched against the decoded URL, so domain rules don't apply to it.
        if isURLWide { return nil }
        var rest = p.lowercased()
        if let r = rest.range(of: "://") { rest = String(rest[r.upperBound...]) }
        let host = rest.prefix { $0 != "/" && $0 != "?" }
        if host.isEmpty { return "“\(p)” has no domain" }
        // Paths may hold spaces (they match percent-decoded URLs); a domain can't.
        if host.contains(where: \.isWhitespace) { return "“\(p)” has a space in its domain" }
        let allowed = host.allSatisfy { $0.isLetter || $0.isNumber || ".-*:_".contains($0) }
        if !allowed || host.hasPrefix(".") || host.contains("..") { return "“\(p)” is not a valid domain" }
        return nil
    }

    /// One rule per non-empty line (multi-line paste), trimmed, without repeats.
    public static func rules(fromLines text: String) -> [WebRule] {
        var seen = Set<String>()
        var rules: [WebRule] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let rule = line.trimmingCharacters(in: .whitespaces)
            if !rule.isEmpty && seen.insert(rule).inserted { rules.append(WebRule(rule)) }
        }
        return rules
    }
}

extension Segment {
    /// A segment on `day` (0 = Monday) from `from` to `to`, minutes of the day. `to <= from` ends on the next
    /// day (an overnight segment); `to == from` is a whole day. `to` may be 1440.
    public static func onDay(_ day: Int, from: Int, to: Int, breakRule: Break = .none) -> Segment {
        let start = day * minutesPerDay + from
        let length = to > from ? to - from : minutesPerDay - from + to
        return Segment(start: start % minutesPerWeek, end: (start + length) % minutesPerWeek, breakRule: breakRule)
    }

    /// Day the segment starts on, 0 = Monday.
    public var day: Int { start / minutesPerDay }

    /// Minute of the day the segment starts.
    public var fromMinute: Int { start % minutesPerDay }

    /// Minute of the day the segment ends, `1440` for midnight; overnight segments give next-day minutes.
    public var toMinute: Int {
        let e = fromMinute + duration
        return e <= minutesPerDay ? e : e % minutesPerDay
    }
}

/// `HH:MM` time of day for the editor.
public enum TimeOfDay {
    /// Minutes of the day for `HH:MM` (`24:00` is 1440), or `nil`.
    public static func parse(_ text: String) -> Int? {
        let parts = text.trimmingCharacters(in: .whitespaces).split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, let h = Int(parts[0]), let m = Int(parts[1]), (0...59).contains(m), (0...24).contains(h)
        else { return nil }
        let total = h * 60 + m
        return total <= minutesPerDay ? total : nil
    }
}
