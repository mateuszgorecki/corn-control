import Foundation

/// `cornctl stats` as text.
public enum StatsText {
    /// How many recent stops the text lists.
    public static let recentLines = 20

    public static func lines(_ r: StatsReport) -> [String] {
        let names = Dictionary(r.blocks.map { ($0.block, $0.name) }, uniquingKeysWith: { a, _ in a })
        var out = [r.days == 1 ? "statistics for today" : "statistics for the last \(r.days) days"]
        if r.blocks.isEmpty { out.append("no blocks") }
        for b in r.blocks {
            out.append("")
            out.append("\(b.name): \(stops(b.stops)) (\(b.siteStops) site\(b.siteStops == 1 ? "" : "s"), "
                + "\(b.appStops) app\(b.appStops == 1 ? "" : "s")) · allowance used \(minutes(b.allowanceSeconds))")
            let sites = b.topSites().map { "\($0.name) \($0.count)" }
            if !sites.isEmpty { out.append("  top sites: \(sites.joined(separator: ", "))") }
            let apps = b.topApps().map { "\($0.name) \($0.count)" }
            if !apps.isEmpty { out.append("  top apps: \(apps.joined(separator: ", "))") }
            let hours = b.hours.enumerated().filter { $0.element > 0 }.map { String(format: "%02d:00 %d", $0.offset, $0.element) }
            if !hours.isEmpty { out.append("  by hour: \(hours.joined(separator: ", "))") }
        }
        let daily = r.daily.filter { $0.siteStops + $0.appStops > 0 || $0.allowanceSeconds > 0 }
        if !daily.isEmpty {
            out.append("")
            out.append("per day:")
            for d in daily {
                out.append("  \(d.day)  \(names[d.block] ?? "deleted block"): \(stops(d.siteStops + d.appStops)) · "
                    + "allowance used \(minutes(d.allowanceSeconds))")
            }
        }
        out.append("")
        if r.recent.isEmpty {
            out.append("no stopped attempts in this span")
        } else {
            out.append("recent stops (newest first):")
            for e in r.recent.prefix(recentLines) {
                out.append("  \(e.at.formatted(date: .abbreviated, time: .shortened))  \(names[e.block] ?? "deleted block")  "
                    + "\(e.kind == .site ? "site" : "app") \(e.target)")
            }
            if r.recent.count > recentLines { out.append("  … \(r.recent.count - recentLines) more (--json lists them all)") }
        }
        return out
    }

    static func stops(_ n: Int) -> String { "\(n) stop\(n == 1 ? "" : "s")" }

    /// Whole minutes, rounded down (a few seconds of use are 0 min).
    static func minutes(_ seconds: TimeInterval) -> String { "\(Int(seconds / 60)) min" }
}
