import Foundation

/// Human-readable text for the CLI and logs.
public enum Describe {
    public static let dayNames = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]

    public static func time(_ minuteOfDay: Int) -> String {
        String(format: "%02d:%02d", minuteOfDay / 60, minuteOfDay % 60)
    }

    public static func breakRule(_ b: Break) -> String {
        switch b {
        case .none: "no break"
        case let .allowance(m, reset): "allowance \(m) min per \(reset.rawValue)"
        }
    }

    public static func lock(_ l: Lock) -> String {
        switch l {
        case .none: "none"
        case let .delay(m): m % 60 == 0 ? "delay \(m / 60) h" : "delay \(m) min"
        case let .randomText(len, kind, hidden, clear):
            "random text \(len) \(kind == .words ? "words" : "characters")"
                + (hidden ? ", hidden" : "") + (clear ? ", cleared on error" : "")
        }
    }

    public static func lockWindow(_ w: LockWindow) -> String {
        let days = w.days.count == 7 ? "every day" : w.days.sorted().map { dayNames[$0] }.joined(separator: ",")
        let kind = w.kind == .lockedDuring ? "no unlocking" : "unlocking only"
        return "\(kind) \(days) \(time(w.startMinute))–\(time(w.endMinute))"
    }

    /// Segments grouped by identical time of day and break, e.g. `Mon–Fri 17:00–24:00 (allowance 5 min per segment)`.
    public static func segments(_ segs: [Segment]) -> [String] {
        struct Key: Hashable { var start: Int; var duration: Int; var br: Break }
        var groups: [Key: [Int]] = [:]
        var order: [Key] = []
        for s in segs {
            let k = Key(start: s.start % minutesPerDay, duration: s.duration, br: s.breakRule)
            if groups[k] == nil { order.append(k) }
            groups[k, default: []].append(s.start / minutesPerDay)
        }
        order.sort { ($0.start, $0.duration) < ($1.start, $1.duration) }
        return order.map { k in
            let end = k.start + k.duration
            let endText = end <= minutesPerDay ? time(end) : "+\(end / minutesPerDay)d \(time(end % minutesPerDay))"
            let br = k.br == .none ? "" : " (\(breakRule(k.br)))"
            return "\(days(groups[k]!)) \(time(k.start))–\(endText)\(br)"
        }
    }

    /// `[0,1,2,3,4]` → `Mon–Fri`, `[0,2,5,6]` → `Mon,Wed,Sat–Sun`.
    public static func days(_ list: [Int]) -> String {
        let d = Array(Set(list)).sorted()
        if d.count == 7 { return "Every day" }
        var parts: [String] = []
        var i = 0
        while i < d.count {
            var j = i
            while j + 1 < d.count && d[j + 1] == d[j] + 1 { j += 1 }
            parts.append(j - i >= 2 ? "\(dayNames[d[i]])–\(dayNames[d[j]])"
                         : (i...j).map { dayNames[d[$0]] }.joined(separator: ","))
            i = j + 1
        }
        return parts.joined(separator: ",")
    }

    public static func app(_ a: AppRule) -> String {
        switch a {
        case let .bundle(id, path): "\((path as NSString).lastPathComponent) (\(id))"
        case let .folder(path): "folder \(path)"
        case let .binary(path): "binary \(path)"
        }
    }

    public static func block(_ b: Block, maxSites: Int = 8) -> String {
        var lines = ["\(b.name)\(b.enabled ? "" : "  [disabled]")"]
        func list(_ title: String, _ items: [String]) {
            guard !items.isEmpty else { return }
            let shown = items.prefix(maxSites).joined(separator: ", ")
            let more = items.count > maxSites ? " … (+\(items.count - maxSites))" : ""
            lines.append("  \(title) (\(items.count)): \(shown)\(more)")
        }
        list("sites", b.web.map(\.pattern))
        list("exceptions", b.exceptions.map(\.pattern))
        list("apps", b.apps.map(app))
        switch b.mode {
        case .continuous:
            lines.append("  when: continuous" + (b.continuousBreak == .none ? "" : " (\(breakRule(b.continuousBreak)))"))
        case .scheduled:
            lines.append("  when:")
            lines += segments(b.segments).map { "    \($0)" }
        }
        lines.append("  lock: \(lock(b.lock))" + (b.lockWindow.map { "; \(lockWindow($0))" } ?? ""))
        return lines.joined(separator: "\n")
    }
}
