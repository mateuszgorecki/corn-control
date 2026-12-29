import CornAgent
import CornCore
@testable import corn_controld
import Foundation
import Testing

@Suite struct BrowserProcessTests {
    @Test func geckoNeedsTheAccessibilityVariableAndChromiumTheSwitch() {
        #expect(AccessibilitySettings.missing(engine: .gecko, environment: ["GNOME_ACCESSIBILITY": "1"], arguments: ["/opt/fox/fox"]) == nil)
        #expect(AccessibilitySettings.missing(engine: .gecko, environment: [:], arguments: ["/opt/fox/fox"]) == "started without GNOME_ACCESSIBILITY=1")
        // An environment it can't read says nothing.
        #expect(AccessibilitySettings.missing(engine: .gecko, environment: nil, arguments: ["/opt/fox/fox"]) == nil)
        // Chromium rewrites its command line into one string: the switch counts in any word.
        #expect(AccessibilitySettings.missing(engine: .chromium, environment: nil,
                                              arguments: ["/usr/lib/chromium/chromium --force-renderer-accessibility --flag"]) == nil)
        #expect(AccessibilitySettings.missing(engine: .chromium, environment: ["ACCESSIBILITY_ENABLED": "1"],
                                              arguments: ["/usr/lib/chromium/chromium"]) == "started without --force-renderer-accessibility")
        #expect(AccessibilitySettings.missing(engine: nil, environment: [:], arguments: ["/usr/bin/browser"]) == nil)
    }

    @Test func theEnvironmentIsReadFromNulSeparatedPairs() {
        let data = Data("A=1\0EMPTY=\0WITH=eq=uals\0junk\0".utf8)
        #expect(AccessibilitySettings.environment(data) == ["A": "1", "EMPTY": "", "WITH": "eq=uals"])
    }

    @Test func theStartTimeComesAfterACommandNameWithSpacesAndParentheses() {
        let fields = ["S", "1", "7", "7", "0", "-1", "4194560"] + Array(repeating: "0", count: 12) + ["98765"] + Array(repeating: "0", count: 30)
        #expect(ProcessStart.parse("40 (Web Content) (x)) " + fields.joined(separator: " ")) == 98765)
        #expect(ProcessStart.parse("40 (short) S 1") == nil)
        #expect(ProcessStart.parse("garbage") == nil)
    }

    @Test func theDaemonsBackstopClosesOnlyBrowsersMainProcesses() throws {
        let config = Configuration(blocks: [Block(name: "News", web: ["site.example/news"])])
        let policy = EffectivePolicy(configuration: config, at: Date(), usage: [:], allowancesSuspended: true, clock: WeekClock())
        let offered = try #require(BrowserBackstop(agentSilent: true, policy: policy, reportedIDs: ["/opt/reported/browser"]))
        let engines: Set<String> = ["/opt/fox/libxul.so", "/usr/lib/thunderbird/libxul.so", "/usr/lib/chromium/resources.pak",
                                    "/usr/lib/chromium/chrome_100_percent.pak", "/opt/editor/resources.pak",
                                    "/opt/editor/chrome_100_percent.pak", "/opt/editor/resources/app.asar"]
        let args: [Int32: [String]] = [
            10: ["/opt/fox/fox"], 11: ["/opt/fox/fox -contentproc -isForBrowser 12 tab"], 20: ["/usr/lib/chromium/chromium"],
            21: ["/usr/lib/chromium/chromium", "--type=renderer"], 22: ["/usr/lib/chromium/chrome_crashpad_handler", "--monitor-self"],
            30: ["/usr/lib/thunderbird/thunderbird"], 40: ["/opt/editor/editor"], 50: ["/opt/reported/browser"], 60: ["/usr/bin/foot"],
        ]
        let paths: [Int32: String] = [10: "/opt/fox/fox", 11: "/opt/fox/fox", 20: "/usr/lib/chromium/chromium",
                                      21: "/usr/lib/chromium/chromium", 22: "/usr/lib/chromium/chrome_crashpad_handler",
                                      30: "/usr/lib/thunderbird/thunderbird", 40: "/opt/editor/editor", 50: "/opt/reported/browser",
                                      60: "/usr/bin/foot"]
        let processes = paths.map { ProcessEntry(pid: $0.key, uid: 1000, path: $0.value) }
        var watch = LinuxBrowserBackstop()
        watch.exists = { engines.contains($0) }
        watch.arguments = { args[$0] ?? [] }
        let (browsers, mains) = watch.prepare(offered, processes: processes, notBrowsers: [])
        #expect(Set(mains.keys) == [10, 20, 50])
        #expect(mains[20] == CodeIdentity(identifier: "/usr/lib/chromium/chromium"))
        #expect(browsers.reportedIDs == ["/opt/fox/fox", "/usr/lib/chromium/chromium", "/opt/reported/browser"])

        // The user's not-a-browser list wins.
        let (_, listed) = watch.prepare(offered, processes: processes, notBrowsers: ["fox"])
        #expect(Set(listed.keys) == [20, 50])
    }
}
