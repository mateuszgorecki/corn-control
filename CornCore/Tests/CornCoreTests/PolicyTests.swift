import Foundation
import Testing
@testable import CornCore

@Suite struct PolicyTests {
    let video = Block(name: "Video", mode: .scheduled, web: ["video.example"], exceptions: ["music.video.example"],
                      segments: [Segment(day: 1, startMinute: 17 * 60, endMinute: 1440, breakRule: .allowance(minutes: 5, reset: .segment)),
                                 Segment(day: 1, startMinute: 0, endMinute: 17 * 60)])
    let shorts = Block(name: "Shorts", web: ["video.example/shorts"])
    let games = Block(name: "Games", mode: .scheduled, apps: [.bundle(id: "com.example.game", path: "")],
                      segments: [Segment(day: 1, startMinute: 0, endMinute: 17 * 60)])

    var config: Configuration { Configuration(blocks: [video, shorts, games]) }

    @Test func blockingAndMetering() throws {
        let morning = EffectivePolicy(configuration: config, at: local(2026, 12, 1, 10, 0), clock: warsaw)
        #expect(morning.isBlocked(url: "https://video.example/watch"))
        #expect(!morning.isBlocked(url: "https://music.video.example/"))
        #expect(morning.isBlocked(app: AppIdentity(bundleID: "com.example.game", path: "/Applications/Game.app")))

        let evening = EffectivePolicy(configuration: config, at: local(2026, 12, 1, 18, 0), clock: warsaw)
        #expect(!evening.isBlocked(url: "https://video.example/watch"))
        #expect(evening.blocks(catching: "https://video.example/watch").map(\.block.name) == ["Video"])
        #expect(evening.isBlocked(url: "https://video.example/shorts/1"))  // other block still blocks
        #expect(!evening.isBlocked(app: AppIdentity(bundleID: "com.example.game", path: "/x")))

        let period = try #require(video.allowancePeriod(at: local(2026, 12, 1, 18, 0), clock: warsaw)).period
        let used = EffectivePolicy(configuration: config, at: local(2026, 12, 1, 18, 0), usage: [period: 300], clock: warsaw)
        #expect(used.isBlocked(url: "https://video.example/watch"))
        // The next day's segment is a new period.
        let nextDay = EffectivePolicy(configuration: config, at: local(2026, 12, 8, 18, 0), usage: [period: 300], clock: warsaw)
        #expect(!nextDay.isBlocked(url: "https://video.example/watch"))
    }

    @Test func dnsDomainsSkipPathsAndExceptedDomains() {
        let linked = Block(name: "L", web: ["linkedin.example", "plain.example", "*.xxx"], exceptions: ["linkedin.example/jobs"])
        let p = EffectivePolicy(configuration: Configuration(blocks: [linked, shorts]), at: .now)
        #expect(p.dnsDomains == ["plain.example"])
        #expect(p.needsURLVisibility)
        let onlyDomains = EffectivePolicy(configuration: Configuration(blocks: [Block(name: "d", web: ["a.example"])]), at: .now)
        #expect(!onlyDomains.needsURLVisibility)
    }

    @Test func describeGroupsDays() {
        #expect(Describe.days([0, 1, 2, 3, 4]) == "Mon–Fri")
        #expect(Describe.days([0, 2, 5, 6]) == "Mon,Wed,Sat,Sun")
        #expect(Describe.days([0, 1, 2, 4, 5, 6]) == "Mon–Wed,Fri–Sun")
        #expect(Describe.days(Array(0..<7)) == "Every day")
        let segs = (0..<5).map { Segment(day: $0, startMinute: 17 * 60, endMinute: 1440) }
        #expect(Describe.segments(segs) == ["Mon–Fri 17:00–24:00"])
    }
}
