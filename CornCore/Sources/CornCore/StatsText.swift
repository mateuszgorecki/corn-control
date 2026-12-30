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
        let daily = r.daily.filter {
            $0.siteStops + $0.appStops > 0 || $0.allowanceSeconds > 0 || ($0.browserCloses ?? 0) > 0 || $0.allowanceUsedUpAt != nil
        }
        if !daily.isEmpty {
            out.append("")
            out.append("per day:")
            for d in daily {
                let name = names[d.block] ?? "deleted block"
                let usedUp = d.allowanceUsedUpAt.map { ", \(allowanceUsedUp($0))" } ?? ""
                out.append("  \(d.day)  \(name): \(stops(d.siteStops + d.appStops)) · "
                    + "allowance used \(minutes(d.allowanceSeconds))\(usedUp)")
                if let closes = browserClosed(d, appName: { $0 }) { out.append("  \(d.day)  \(name): \(closes)") }
            }
        }
        out.append("")
        if r.recent.isEmpty {
            out.append("no stopped attempts in this span")
        } else {
            out.append("recent stops (newest first):")
            for e in r.recent.prefix(recentLines) {
                out.append("  \(e.at.formatted(date: .abbreviated, time: .shortened))  \(names[e.block] ?? "deleted block")  "
                    + "\(e.kind == .site ? "site" : "app") \(e.target)\(e.browser.map { " · \($0)" } ?? "")")
            }
            if r.recent.count > recentLines { out.append("  … \(r.recent.count - recentLines) more (--json lists them all)") }
        }
        return out
    }

    /// "Browser closed: couldn't read it · 3 (Safari 2, Zen 1)" for a day with closed browsers, else `nil`;
    /// `appName` names a bundle ID.
    public static func browserClosed(_ d: StatsReport.DayTotals, appName: (String) -> String) -> String? {
        guard let n = d.browserCloses, n > 0 else { return nil }
        let browsers = d.topClosedBrowsers.map { "\(appName($0.name)) \($0.count)" }
        return "Browser closed: couldn't read it · \(n)" + (browsers.isEmpty ? "" : " (\(browsers.joined(separator: ", ")))")
    }

    /// What a group of closed browsers is called.
    public static let browserClosedGroup = "Browser closed: couldn't read it"

    /// A collapsed group: "Adult websites · 3 · 17:31" (its name, its stops, the newest one's `time`); `names`
    /// names blocks.
    public static func group(_ g: StopGroups.Group, names: [UUID: String], time: (Date) -> String) -> String {
        "\(groupName(g.key, names: names)) · \(g.count) · \(time(g.newest))"
    }

    public static func groupName(_ key: StopGroups.Key, names: [UUID: String]) -> String {
        switch key {
        case let .block(id): names[id] ?? "deleted block"
        case .browserClosed: browserClosedGroup
        }
    }

    /// One stop of an expanded group: "x.com · Safari" for a site in a known browser, else the domain, the app,
    /// or the closed browser; `appName` names a bundle ID.
    public static func stop(_ e: StopEvent, appName: (String) -> String) -> String {
        switch e.kind {
        case .site: e.browser.map { "\(e.target) · \(appName($0))" } ?? e.target
        case .app, .browserClosed: appName(e.target)
        }
    }

    /// A chart tooltip: "Adult websites · 7 stops", then "Sites: a.example 3, b.example 2" and "Apps: …" when
    /// there are any, and a line saying so when they come from only some of the stops; `appName` names a
    /// bundle ID.
    public static func detail(_ d: StatsChart.Detail, appName: (String) -> String) -> [String] {
        var out = ["\(d.label) · \(stops(d.stops))"]
        if !d.sites.isEmpty { out.append("Sites: " + d.sites.map { "\($0.name) \($0.count)" }.joined(separator: ", ")) }
        if !d.apps.isEmpty { out.append("Apps: " + d.apps.map { "\(appName($0.name)) \($0.count)" }.joined(separator: ", ")) }
        switch d.listed {
        case nil: break
        case 0: out.append("No sites or apps: these stops are older than the recent stops kept")
        case let n?: out.append("From the \(n) most recent of these stops only")
        }
        return out
    }

    /// "allowance used up at 13:23" (the time in the current time zone).
    public static func allowanceUsedUp(_ at: Date) -> String {
        "allowance used up at \(at.formatted(date: .omitted, time: .shortened))"
    }

    /// One block's numbers in the window: "3 stops · 2 sites · 1 app · 12 min of allowance".
    public static func summary(_ b: StatsReport.BlockTotals) -> String {
        func n(_ count: Int, _ word: String) -> String { "\(count) \(word)\(count == 1 ? "" : "s")" }
        var parts = [n(b.stops, "stop"), n(b.siteStops, "site"), n(b.appStops, "app")]
        if b.allowanceSeconds > 0 { parts.append("\(Int(b.allowanceSeconds / 60)) min of allowance") }
        return parts.joined(separator: " · ")
    }

    static func stops(_ n: Int) -> String { "\(n) stop\(n == 1 ? "" : "s")" }

    /// Whole minutes, rounded down (a few seconds of use are 0 min).
    static func minutes(_ seconds: TimeInterval) -> String { "\(Int(seconds / 60)) min" }
}
