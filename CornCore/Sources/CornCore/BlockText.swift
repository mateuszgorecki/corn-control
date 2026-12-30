import Foundation

/// The texts of one block's row in a window's block list, shared by the macOS and Linux windows.
public enum BlockText {
    /// The second line under the name: sites, apps, schedule and lock, e.g. `2 sites · continuous · lock: none`.
    public static func summary(_ block: Block) -> String {
        var parts: [String] = []
        if !block.web.isEmpty { parts.append("\(block.web.count) site\(block.web.count == 1 ? "" : "s")") }
        if !block.apps.isEmpty { parts.append("\(block.apps.count) app\(block.apps.count == 1 ? "" : "s")") }
        parts.append(block.mode == .continuous ? "continuous" : Describe.segments(block.segments).joined(separator: "; "))
        parts.append("lock: \(Describe.lock(block.lock))")
        return parts.joined(separator: " · ")
    }

    /// What the block does now and what happens next, one line each. While an update is `updating` the daemon,
    /// a status without the next change (a daemon from before it) says so instead.
    public static func activity(_ s: BlockStatus, now: Date, calendar: Calendar = .current, updating: Bool = false,
                                separator: String = "\n") -> String {
        var lines = StatusText.activity(s, now: now, calendar: calendar)
        if updating, s.next == nil, s.activity != .disabled { lines.append("next change: finishing the update…") }
        return lines.joined(separator: separator)
    }

    /// A countdown as `m:ss`, rounded up to the second; nothing left reads `0:00`.
    public static func countdown(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds.rounded(.up)))
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}
