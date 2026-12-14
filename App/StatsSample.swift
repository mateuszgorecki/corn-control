#if DEBUG
import CornCore
import Foundation

/// A synthetic report the Statistics view shows instead of the daemon's with `--stats-sample` (debug builds,
/// for UI tests): two blocks stopped in every hour of today, so each bar holds two blocks, with long site
/// names, and recent stops that kept only the newest half, as when older stops fell out of them.
enum StatsSample {
    static let argument = "--stats-sample"
    static let sites = UUID(uuidString: "5A000000-0000-4000-8000-000000000001")!
    static let apps = UUID(uuidString: "5A000000-0000-4000-8000-000000000002")!
    /// Recent stops the sample keeps: today's from 12:00 on (three an hour).
    static let kept = 36

    static var isOn: Bool { CommandLine.arguments.contains(argument) }

    static func report(days: Int, now: Date = Date()) -> StatsReport {
        let clock = WeekClock()
        let config = Configuration(blocks: [Block(id: sites, name: "Sample sites"), Block(id: apps, name: "Sample apps")])
        let today = clock.calendar.startOfDay(for: now)
        var s = BlockStats()
        if let yesterday = clock.calendar.date(byAdding: .day, value: -1, to: today) {
            s.record(StopEvent(at: yesterday + 12 * 3600, block: sites, kind: .site, target: "yesterday.example",
                               browser: "com.apple.Safari"), clock: clock)
        }
        for h in 0..<24 {
            let hour = today + Double(h) * 3600
            for (m, host) in [(5, "a-rather-long-synthetic-site-name.example"),
                              (35, "another-quite-long-synthetic-site-name-\(h % 2).example")] {
                s.record(StopEvent(at: hour + Double(m) * 60, block: sites, kind: .site, target: host,
                                   browser: "com.apple.Safari"), clock: clock)
            }
            s.record(StopEvent(at: hour + 20 * 60, block: apps, kind: .app, target: "com.example.synthetic-long-app-identifier"),
                     clock: clock)
        }
        var r = s.report(days: days, at: now, configuration: config, clock: clock)
        r.recent = Array(r.recent.prefix(kept))
        return r
    }
}
#endif
