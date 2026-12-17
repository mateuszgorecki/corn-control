import Foundation
import Testing
@testable import CornCore

@Suite struct BrowserClassifierTests {
    let chromiumContents = [
        "Contents/MacOS/Example Browser",
        "Contents/Frameworks/Example Browser Framework.framework",
        "Contents/Frameworks/Example Browser Framework.framework/Helpers/Example Browser Helper.app",
        "Contents/Frameworks/Example Browser Framework.framework/Helpers/Example Browser Helper (Renderer).app",
    ]
    let electronContents = [
        "Contents/MacOS/Example Chat",
        "Contents/Frameworks/Electron Framework.framework",
        "Contents/Frameworks/Electron Framework.framework/Helpers/chrome_crashpad_handler",
        "Contents/Frameworks/Example Chat Helper (Renderer).app",
    ]
    let embeddedContents = [
        "Contents/Frameworks/Chromium Embedded Framework.framework",
        "Contents/Frameworks/Chromium Embedded Framework.framework/Helpers/Example Player Helper (Renderer).app",
    ]
    let geckoContents = ["Contents/MacOS/example-browser", "Contents/MacOS/XUL", "Contents/MacOS/libnss3.dylib"]

    @Test func handlerTripleMakesABrowser() {
        let all = AppBundleFacts(bundleID: "com.example.web", path: "/Applications/Web.app", opensHTTPS: true, opensHTTP: true, opensHTML: true)
        #expect(BrowserClassifier.isBrowser(all))
        // Link grabbers claim URLs but not HTML documents.
        let linkOnly = AppBundleFacts(bundleID: "com.example.links", path: "/Applications/Links.app", opensHTTPS: true, opensHTTP: true)
        #expect(!BrowserClassifier.isBrowser(linkOnly))
        let htmlOnly = AppBundleFacts(bundleID: "com.example.editor", path: "/Applications/Editor.app", opensHTML: true)
        #expect(!BrowserClassifier.isBrowser(htmlOnly))
    }

    @Test func nonBrowserListWins() {
        let terminal = AppBundleFacts(bundleID: "com.googlecode.iTerm2", path: "/Applications/iTerm.app", opensHTTPS: true, opensHTTP: true, opensHTML: true)
        #expect(!BrowserClassifier.isBrowser(terminal))
        let mail = AppBundleFacts(bundleID: "org.mozilla.thunderbird", path: "/Applications/Mail.app", contents: geckoContents)
        #expect(!BrowserClassifier.isBrowser(mail))
        let user = AppBundleFacts(bundleID: "com.example.web", path: "/Applications/Web.app", opensHTTPS: true, opensHTTP: true, opensHTML: true)
        #expect(!BrowserClassifier.isBrowser(user, notBrowsers: ["com.example.web"]))
    }

    @Test func engineFingerprint() {
        #expect(BrowserClassifier.engine(contents: chromiumContents) == .chromium)
        #expect(BrowserClassifier.engine(contents: ["Contents/Frameworks/X Framework.framework/Versions/1.0/Helpers/X Helper (Renderer).app"]) == .chromium)
        #expect(BrowserClassifier.engine(contents: geckoContents) == .gecko)
        #expect(BrowserClassifier.engine(contents: electronContents) == nil)
        #expect(BrowserClassifier.engine(contents: embeddedContents) == nil)
        #expect(BrowserClassifier.engine(contents: ["Contents/MacOS/Calculator"]) == nil)
        #expect(BrowserClassifier.engine(contents: ["Contents/Resources/XUL"]) == nil)
    }

    @Test func unregisteredEngineStillCounts() {
        let portable = AppBundleFacts(bundleID: "org.example.portable", path: "/tmp/Portable.app", contents: chromiumContents)
        #expect(BrowserClassifier.isBrowser(portable))
        let gecko = AppBundleFacts(bundleID: nil, path: "/tmp/Fox.app", contents: geckoContents)
        #expect(BrowserClassifier.isBrowser(gecko))
        let chat = AppBundleFacts(bundleID: "com.example.chat", path: "/Applications/Chat.app", opensHTTPS: true, contents: electronContents)
        #expect(!BrowserClassifier.isBrowser(chat))
    }
}

@Suite struct ScriptingDictionaryTests {
    func sdef(_ body: String) -> Data {
        Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE dictionary SYSTEM "file://localhost/System/Library/DTDs/sdef.dtd">
        <dictionary title="Example Terminology" xmlns:xi="http://www.w3.org/2003/XInclude">
          <xi:include href="file:///System/Library/ScriptingDefinitions/CocoaStandard.sdef"/>
          \(body)
        </dictionary>
        """.utf8)
    }

    @Test func webKitStyleCurrentTab() {
        let data = sdef("""
        <suite name="Example Suite" code="exmp">
          <class-extension extends="window">
            <property name="current tab" code="cTab" type="tab"/>
            <element type="tab"/>
          </class-extension>
          <class name="tab" code="bTab" plural="tabs">
            <property name="name" code="pnam" type="text" access="r"/>
            <property name="URL" code="pURL" type="text"/>
          </class>
        </suite>
        """)
        #expect(ScriptingDictionary.tabDictionary(sdef: data)
            == TabDictionary(access: .currentTab, windowClass: "cwin", tabClass: "bTab", visibleTab: "cTab", url: "pURL"))
    }

    @Test func chromiumStyleActiveTab() {
        let data = sdef("""
        <suite name="Example Suite" code="exmp">
          <class name="window" code="cwin" plural="windows">
            <property name="active tab" code="acTa" type="tab" access="r"/>
            <property name="active tab index" code="acTI" type="integer"/>
            <element type="tab"/>
          </class>
          <class name="tab" code="CrTb" plural="tabs">
            <property name="URL" code="URL " type="text"/>
            <property name="title" code="pnam" type="text" access="r"/>
          </class>
        </suite>
        """)
        // Trailing spaces are part of four-character codes.
        #expect(ScriptingDictionary.tabDictionary(sdef: data)
            == TabDictionary(access: .activeTab, windowClass: "cwin", tabClass: "CrTb", visibleTab: "acTa", url: "URL "))
    }

    @Test func noTabURLMeansNoTier1() {
        let noTabs = sdef("""
        <suite name="Standard" code="core">
          <class name="window" code="cwin"><property name="name" code="pnam" type="text"/></class>
          <class name="document" code="docu"><property name="URL" code="pURL" type="text"/></class>
        </suite>
        """)
        #expect(ScriptingDictionary.tabAccess(sdef: noTabs) == nil)
        let tabWithoutURL = sdef("""
        <suite name="Example" code="exmp">
          <class name="window" code="cwin"><property name="current tab" code="cTab" type="tab"/></class>
          <class name="tab" code="bTab"><property name="name" code="pnam" type="text"/></class>
        </suite>
        """)
        #expect(ScriptingDictionary.tabAccess(sdef: tabWithoutURL) == nil)
        // A tab URL that the window can't reach.
        let unreachable = sdef("""
        <suite name="Example" code="exmp">
          <class name="tab" code="bTab"><property name="URL" code="pURL" type="text"/></class>
        </suite>
        """)
        #expect(ScriptingDictionary.tabAccess(sdef: unreachable) == nil)
        #expect(ScriptingDictionary.tabAccess(sdef: Data("not xml".utf8)) == nil)
        // Without codes the agent can't build events.
        let noCodes = sdef("""
        <suite name="Example" code="exmp">
          <class name="window" code="cwin"><property name="current tab" type="tab"/></class>
          <class name="tab" code="bTab"><property name="URL" code="pURL" type="text"/></class>
        </suite>
        """)
        #expect(ScriptingDictionary.tabAccess(sdef: noCodes) == nil)
        // A read-only tab URL can't be set, so it is no tier 1 either.
        let readOnly = sdef("""
        <suite name="Example" code="exmp">
          <class name="window" code="cwin"><property name="current tab" code="cTab" type="tab"/></class>
          <class name="tab" code="bTab"><property name="URL" code="pURL" type="text" access="r"/></class>
        </suite>
        """)
        #expect(ScriptingDictionary.tabAccess(sdef: readOnly) == nil)
    }
}

@Suite struct EnforcementTests {
    let page = BlockPage(base: URL(fileURLWithPath: "/Applications/CornControl.app/Contents/Resources/blocked.html"))
    let shorts = Block(name: "Shorts", web: ["video.example/shorts"])
    let social = Block(name: "Social & co", web: ["social.example"], exceptions: ["social.example/messages"])
    let metered = Block(name: "Metered", web: ["news.example"], continuousBreak: .allowance(minutes: 10, reset: .day))
    let tools = Block(name: "Tools", apps: [.bundle(id: "com.example.Calculator", path: ""), .bundle(id: "", path: "/Applications/Editor.app")])

    var policy: EffectivePolicy {
        EffectivePolicy(configuration: Configuration(blocks: [shorts, social, metered, tools]), at: .now)
    }

    let served = BlockPage(base: URL(string: "http://127.0.0.1:52123/blocked.html")!)

    func redirector(_ policy: EffectivePolicy) -> Redirector {
        Redirector(pages: [page, served], policy: policy, settle: {})
    }

    @Test func blockPageCarriesReturnAddressAndBlockName() throws {
        let original = "https://www.video.example/shorts/abc?x=1&y=2#t"
        #expect(redirector(policy).block(for: original)?.name == "Shorts")
        let target = page.url(for: original, block: "Shorts")
        #expect(target.hasPrefix(page.base.absoluteString + "?url="))
        let items = try #require(URLComponents(string: target)?.queryItems)
        #expect(items.first { $0.name == "url" }?.value == original)
        #expect(items.first { $0.name == "block" }?.value == "Shorts")
        #expect(redirector(policy).block(for: "https://www.video.example/watch?v=abc") == nil)
    }

    @Test func redirectRespectsExceptionsAndAllowance() {
        let r = redirector(policy)
        #expect(r.block(for: "https://social.example/feed")?.name == "Social & co")
        #expect(r.block(for: "https://social.example/messages/1") == nil)
        // Allowance left: metering, not blocking.
        #expect(r.block(for: "https://news.example/") == nil)
        #expect(r.block(for: "about:blank") == nil)
    }

    @Test func blockPagesAreNeverRedirected() {
        let everything = redirector(EffectivePolicy(configuration: Configuration(blocks: [Block(name: "All", web: ["*"])]), at: .now))
        #expect(everything.block(for: served.url(for: "https://a.example/", block: "All")) == nil)
        #expect(everything.block(for: page.url(for: "https://a.example/", block: "All")) == nil)
        #expect(everything.block(for: "http://127.0.0.1:52123/other") != nil)
    }

    /// The fallback chain: the file page, then the localhost page, then refusal (which closes the browser).
    @Test func refusedFilePageFallsBackToLocalhost() throws {
        let r = redirector(policy)
        let shortsURL = "https://video.example/shorts/1"
        let block = try #require(r.block(for: shortsURL))

        let accepting = FakeTab(url: shortsURL, accepts: { _ in true })
        #expect(try r.redirect(accepting, original: shortsURL, block: block) == .redirected(to: page.url(for: shortsURL, block: "Shorts"), page: 0))

        let noFiles = FakeTab(url: shortsURL, accepts: { !$0.hasPrefix("file:") })
        #expect(try r.redirect(noFiles, original: shortsURL, block: block) == .redirected(to: served.url(for: shortsURL, block: "Shorts"), page: 1))
        #expect(noFiles.sets.count == 2)

        // A browser that refused the file page before starts at localhost.
        let again = FakeTab(url: shortsURL, accepts: { !$0.hasPrefix("file:") })
        #expect(try r.redirect(again, original: shortsURL, block: block, first: 1) == .redirected(to: served.url(for: shortsURL, block: "Shorts"), page: 1))
        #expect(again.sets.count == 1)

        let stubborn = FakeTab(url: shortsURL, accepts: { _ in false })
        #expect(try r.redirect(stubborn, original: shortsURL, block: block) == .refused)
        #expect(stubborn.sets.count == 2)

        let moved = FakeTab(url: "https://video.example/watch", accepts: { _ in true })
        #expect(try r.redirect(moved, original: shortsURL, block: block) == .moved)
        #expect(moved.sets.isEmpty)
    }

    /// A setter that throws is a refusal of that page, not an exit from the chain.
    @Test func throwingSetterFallsThroughLikeARefusal() throws {
        let r = redirector(policy)
        let shortsURL = "https://video.example/shorts/1"
        let block = try #require(r.block(for: shortsURL))

        let noFiles = FakeTab(url: shortsURL, accepts: { _ in true }, throwsOn: { $0.hasPrefix("file:") })
        #expect(try r.redirect(noFiles, original: shortsURL, block: block) == .redirected(to: served.url(for: shortsURL, block: "Shorts"), page: 1))
        #expect(noFiles.sets.count == 2)

        let readOnly = FakeTab(url: shortsURL, accepts: { _ in true }, throwsOn: { _ in true })
        #expect(try r.redirect(readOnly, original: shortsURL, block: block) == .refused)
        #expect(readOnly.sets.count == 2)

        // Losing the browser altogether still ends the scan with its own failure.
        let denied = FakeTab(url: shortsURL, accepts: { _ in true }, throwsOn: { _ in true }, error: TabFailure.denied("no"))
        #expect(throws: TabFailure.denied("no")) { try r.redirect(denied, original: shortsURL, block: block) }
        #expect(denied.sets.count == 1)
    }

    /// Tier 2 closes a tab that kept the blocked URL; a tab that survives that too means tier 4.
    @Test func tier2ClosesTheTabWhenNoPageTakes() throws {
        let r = redirector(policy)
        let shortsURL = "https://video.example/shorts/1"
        let block = try #require(r.block(for: shortsURL))

        let taking = FakeTab(url: shortsURL, accepts: { _ in true })
        #expect(try r.redirectOrClose(taking, original: shortsURL, block: block) == .redirected(to: page.url(for: shortsURL, block: "Shorts"), page: 0))
        #expect(!taking.closed)

        let closable = FakeTab(url: shortsURL, accepts: { _ in false }, next: "https://video.example/watch")
        #expect(try r.redirectOrClose(closable, original: shortsURL, block: block) == .closed)
        #expect(closable.sets.count == 2 && closable.closed)

        let throwing = FakeTab(url: shortsURL, accepts: { _ in true }, throwsOn: { _ in true }, next: nil)
        #expect(try r.redirectOrClose(throwing, original: shortsURL, block: block) == .closed)

        let stubborn = FakeTab(url: shortsURL, accepts: { _ in false }, next: shortsURL)
        #expect(try r.redirectOrClose(stubborn, original: shortsURL, block: block) == .refused)

        let unclosable = FakeTab(url: shortsURL, accepts: { _ in false }, closeThrows: true)
        #expect(try r.redirectOrClose(unclosable, original: shortsURL, block: block) == .refused)
    }

    @Test func trackerTimeoutsRefusalAndDenial() {
        var t = TierTracker(tier: .appleEvents)
        #expect(t.firstContact)
        t.record(.timedOut)
        #expect(t.state == .pending && !t.firstContact)
        t.record(.answered)
        #expect(t.state == .working && t.timeouts == 0)
        t.record(.timedOut)
        #expect(t.state == .working)
        t.record(.timedOut)
        #expect(t.state == .unavailable("no answer to 2 Apple Events in a row"))
        t.record(.answered)  // unavailable is final for this process
        #expect(t.state != .working)

        var refusing = TierTracker(tier: .appleEvents, state: .working)
        refusing.record(.refused)
        #expect(refusing.state == .unavailable("the browser refused every block page"))
        var denied = TierTracker(tier: .accessibility)
        denied.record(.denied)
        #expect(denied.state == .unavailable("Accessibility denied"))

        // A few windows without an address are normal; a run of them means an unknown UI.
        var ui = TierTracker(tier: .accessibility)
        for _ in 1 ..< TierTracker.unreadableLimit { ui.record(.unreadable) }
        ui.record(.answered)
        #expect(ui.state == .working && ui.unreadable == 0)
        for _ in 1 ... TierTracker.unreadableLimit { ui.record(.unreadable) }
        #expect(ui.state == .unavailable("no URL in 10 focused windows in a row"))
    }

    /// Every way tier 1 fails hands the browser to tier 2, every way tier 2 fails to tier 4.
    @Test func eachFailureKindMovesToTheNextTier() {
        let tier1Failures: [[TierTracker.Outcome]] = [[.denied], [.refused], [.timedOut, .timedOut]]
        for failure in tier1Failures {
            var b = BrowserTiers(scriptable: true)
            #expect(b.active(accessibilityTrusted: true) == .appleEvents)
            for o in failure { b.record(o, for: .appleEvents) }
            #expect(b.active(accessibilityTrusted: true) == .accessibility, "\(failure)")
            #expect(b.state(accessibilityTrusted: true) == .pending)
            // Without Accessibility the same browser goes straight to tier 4.
            #expect(b.active(accessibilityTrusted: false) == .close)
        }
        let tier2Failures: [[TierTracker.Outcome]] = [[.denied], [.refused], [.timedOut, .timedOut],
                                                     Array(repeating: .unreadable, count: TierTracker.unreadableLimit)]
        for failure in tier2Failures {
            var b = BrowserTiers(scriptable: false)
            #expect(b.active(accessibilityTrusted: true) == .accessibility)
            for o in failure { b.record(o, for: .accessibility) }
            #expect(b.active(accessibilityTrusted: true) == .close, "\(failure)")
            // Outcomes for a tier that isn't active anymore change nothing.
            b.record(.answered, for: .accessibility)
            #expect(b.active(accessibilityTrusted: true) == .close)
        }
    }

    @Test func tierChoiceFromCapabilitiesAndPermission() {
        // A scriptable browser stays on tier 1 whatever Accessibility says.
        var scriptable = BrowserTiers(scriptable: true)
        scriptable.record(.answered, for: .appleEvents)
        #expect(scriptable.active(accessibilityTrusted: false) == .appleEvents)
        #expect(scriptable.state(accessibilityTrusted: false) == .working)

        // A browser without a tab URL starts on tier 2; without the permission it is closed while
        // paths matter, and comes back to tier 2 once the permission is granted.
        let plain = BrowserTiers(scriptable: false)
        #expect(plain.active(accessibilityTrusted: true) == .accessibility)
        #expect(plain.state(accessibilityTrusted: false)
            == .unavailable("tier 1: no tab URL in its scripting dictionary; tier 2: Accessibility not granted"))
        let p = RunningProcess(pid: 3, name: "R", identity: AppIdentity(bundleID: "com.example.r", path: "/A/R.app"),
                               browser: plain.state(accessibilityTrusted: false))
        #expect(ClosePlanner.orders(for: [p], policy: policy).map(\.pid) == [3])
        let readable = RunningProcess(pid: 3, name: "R", identity: p.identity, browser: plain.state(accessibilityTrusted: true))
        #expect(ClosePlanner.orders(for: [readable], policy: policy).isEmpty)

        var both = BrowserTiers(scriptable: true)
        both.record(.denied, for: .appleEvents)
        both.record(.refused, for: .accessibility)
        #expect(both.state(accessibilityTrusted: true)
            == .unavailable("tier 1: Automation denied; tier 2: the browser kept the blocked URL and its tab"))
    }

    @Test func appMatchingByBundleIDAndPath() {
        let calc = AppIdentity(bundleID: "com.example.calculator", path: "/System/Applications/Calculator.app")
        #expect(policy.blockingBlock(for: calc)?.name == "Tools")
        let editor = AppIdentity(bundleID: "com.example.other", path: "/Applications/Editor.app/")
        #expect(policy.blockingBlock(for: editor)?.name == "Tools")
        #expect(policy.blockingBlock(for: AppIdentity(bundleID: "com.example.notes", path: "/Applications/Notes.app")) == nil)
    }

    @Test func closePlan() {
        let procs = [
            RunningProcess(pid: 1, name: "Calculator", identity: AppIdentity(bundleID: "com.example.Calculator", path: "/A/Calculator.app")),
            RunningProcess(pid: 2, name: "Readable", identity: AppIdentity(bundleID: "com.example.r", path: "/A/R.app"), browser: .working),
            RunningProcess(pid: 3, name: "Fox", identity: AppIdentity(bundleID: "com.example.fox", path: "/A/Fox.app"), browser: .unavailable("no tab URL")),
            RunningProcess(pid: 4, name: "New", identity: AppIdentity(bundleID: "com.example.new", path: "/A/New.app"), browser: .pending),
            RunningProcess(pid: 5, name: "Notes", identity: AppIdentity(bundleID: "com.example.notes", path: "/A/Notes.app")),
        ]
        let orders = ClosePlanner.orders(for: procs, policy: policy)
        #expect(orders.map(\.pid) == [1, 3])
        #expect(orders[0].message == "Calculator is blocked by Tools")

        // Domain-only blocks leave unreadable browsers to DNS.
        let domains = EffectivePolicy(configuration: Configuration(blocks: [Block(name: "D", web: ["a.example"])]), at: .now)
        #expect(ClosePlanner.orders(for: procs, policy: domains).isEmpty)
        // The agent never closes itself.
        let selfBlock = EffectivePolicy(configuration: Configuration(blocks: [Block(name: "S", apps: [.bundle(id: "com.example.agent", path: "")])]), at: .now)
        let me = RunningProcess(pid: 9, name: "Agent", identity: AppIdentity(bundleID: "com.example.agent", path: "/A/Agent.app"))
        #expect(ClosePlanner.orders(for: [me], policy: selfBlock, ownBundleID: "com.example.agent").isEmpty)
    }
}

@Suite struct AddressBarTests {
    @Test func hiddenSchemeGetsHTTPS() {
        #expect(AddressBar.url(from: "youtube.com/shorts/abc") == "https://youtube.com/shorts/abc")
        #expect(AddressBar.url(from: "  www.video.example  ") == "https://www.video.example")
        #expect(AddressBar.url(from: "video.example:443/shorts?x=1") == "https://video.example:443/shorts?x=1")
        #expect(AddressBar.url(from: "localhost:8080/a") == "https://localhost:8080/a")
        #expect(AddressBar.url(from: "192.168.1.1/admin") == "https://192.168.1.1/admin")
        #expect(AddressBar.url(from: "[::1]:8080/") == "https://[::1]:8080/")
    }

    @Test func schemesStay() {
        #expect(AddressBar.url(from: "https://video.example/shorts/1") == "https://video.example/shorts/1")
        #expect(AddressBar.url(from: "http://a.example") == "http://a.example")
        #expect(AddressBar.url(from: "about:blank") == "about:blank")
        #expect(AddressBar.url(from: "file:///tmp/blocked.html?url=x") == "file:///tmp/blocked.html?url=x")
    }

    @Test func searchTextAndEmptyBarAreNoURL() {
        #expect(AddressBar.url(from: "") == nil)
        #expect(AddressBar.url(from: "   ") == nil)
        #expect(AddressBar.url(from: "cats") == nil)
        #expect(AddressBar.url(from: "funny cat videos") == nil)
        #expect(AddressBar.url(from: "what is video.example") == nil)
        #expect(AddressBar.url(from: ".hidden") == nil)
    }

    @Test func parsedURLsMatchPathRules() {
        let policy = EffectivePolicy(configuration: Configuration(blocks: [Block(name: "Shorts", web: ["video.example/shorts"])]), at: .now)
        #expect(AddressBar.url(from: "video.example/shorts/abc").flatMap { policy.blockingBlock(for: $0) }?.name == "Shorts")
        #expect(AddressBar.url(from: "video.example/watch?v=abc").flatMap { policy.blockingBlock(for: $0) } == nil)
    }
}

@Suite struct FocusedTabReaderTests {
    static let shorts = "https://video.example/shorts/1"
    typealias Bar = WindowSnapshot.Bar

    /// The reading rule for one snapshot from a fresh reader: only positive evidence is `absent`.
    static let table: [(String, WindowSnapshot, TabReading)] = [
        // The focused window.
        ("no window, none listed", WindowSnapshot(window: nil, windowCount: 0), .absent),
        ("no window, windows listed", WindowSnapshot(window: nil, windowCount: 2), .unreadable),
        ("no window, list unreadable", WindowSnapshot(window: nil), .unreadable),
        // The web area's AXURL comes first.
        ("web area URL", WindowSnapshot(window: 1, webArea: .url(shorts), addressBar: Bar(focused: true, text: "typing")), .present(shorts)),
        ("web area URL, no bar", WindowSnapshot(window: 1, webArea: .url(shorts)), .present(shorts)),
        // No address bar.
        ("web area without URL, no bar", WindowSnapshot(window: 1, webArea: .withoutURL), .unreadable),
        ("web area without URL next to readable windows", WindowSnapshot(window: 1, webArea: .withoutURL, otherWindowReadable: true), .unreadable),
        ("settings window next to readable windows", WindowSnapshot(window: 2, otherWindowReadable: true), .absent),
        ("unknown window alone", WindowSnapshot(window: 2), .unreadable),
        ("half-searched window next to readable windows", WindowSnapshot(window: 2, webArea: .unsearched, otherWindowReadable: true), .unreadable),
        // An address bar that isn't focused.
        ("bar URL", WindowSnapshot(window: 1, webArea: .withoutURL, addressBar: Bar(focused: false, text: "video.example/watch")), .present("https://video.example/watch")),
        ("empty bar", WindowSnapshot(window: 1, addressBar: Bar(focused: false, text: "")), .absent),
        ("search text", WindowSnapshot(window: 1, webArea: .withoutURL, addressBar: Bar(focused: false, text: "funny cats")), .absent),
        ("bar value unavailable", WindowSnapshot(window: 1, webArea: .withoutURL, addressBar: Bar(focused: false, text: nil)), .unreadable),
        ("bar value unavailable, no web area", WindowSnapshot(window: 1, addressBar: Bar(focused: false, text: nil)), .unreadable),
        // A focused bar on a page not seen before.
        ("typing over a page", WindowSnapshot(window: 1, title: "New Tab", webArea: .withoutURL, addressBar: Bar(focused: true, text: "video.example/sh")), .unreadable),
        ("typing in a window without a page", WindowSnapshot(window: 1, title: "New Tab", addressBar: Bar(focused: true, text: "video.example/sh")), .absent),
        ("typing in a half-searched window", WindowSnapshot(window: 1, webArea: .unsearched, addressBar: Bar(focused: true, text: "")), .unreadable),
        // A bar whose focus can't be read may hold typed text, so it counts as focused.
        ("bar focus unknown over a page", WindowSnapshot(window: 1, title: "Page", webArea: .withoutURL, addressBar: Bar(focused: nil, text: "video.example/watch")), .unreadable),
        ("bar focus unknown in a window without a page", WindowSnapshot(window: 1, addressBar: Bar(focused: nil, text: "video.example/sh")), .absent),
    ]

    @Test(arguments: table.indices) func readingRule(_ i: Int) {
        let (name, snapshot, expected) = Self.table[i]
        var r = FocusedTabReader()
        #expect(r.read(snapshot) == expected, "\(name)")
    }

    /// A focused bar reads as the last URL seen only while the same window shows the same page.
    @Test func focusedBarKeepsTheLastURLOfThatPage() {
        var r = FocusedTabReader()
        let shorts = Self.shorts
        #expect(r.read(WindowSnapshot(window: 1, title: "Short", webArea: .withoutURL, addressBar: .init(focused: false, text: "video.example/shorts/1"))) == .present(shorts))
        #expect(r.read(WindowSnapshot(window: 1, title: "Short", webArea: .withoutURL, addressBar: .init(focused: true, text: "file:///blocked.html"))) == .present(shorts))
        #expect(r.read(WindowSnapshot(window: 1, title: "New Tab", webArea: .withoutURL, addressBar: .init(focused: true, text: ""))) == .unreadable)
        #expect(r.read(WindowSnapshot(window: 2, title: "Short", webArea: .withoutURL, addressBar: .init(focused: true, text: ""))) == .unreadable)
    }

    /// The agent's log names a URL by host and path only, and the rule that caught it.
    @Test func loggedURLsKeepNoQueryOrFragment() {
        #expect(NormalizedURL.logged("https://www.Video.example/shorts/AbC?si=secret&t=1#frag") == "video.example/shorts/AbC")
        #expect(NormalizedURL.logged("http://video.example") == "video.example/")
        #expect(NormalizedURL.logged("file:///Applications/X.app/blocked.html?url=a") == "a file: URL")
        let block = Block(name: "Video", web: ["other.example", "video.example/shorts"], exceptions: ["video.example/shorts/ok"])
        #expect(block.rule(matching: "https://video.example/shorts/1?x=2")?.pattern == "video.example/shorts")
        #expect(block.rule(matching: "https://video.example/") == nil)
        var sweep = TabSweep()
        sweep.left("https://video.example/shorts/1?x=2", to: .closed, block: block, tab: "9/focused", at: .now)
        #expect(sweep.notes == [SweepNote(url: "video.example/shorts/1", rule: "\"video.example/shorts\"", block: "Video", tab: "9/focused", closed: true)])
    }

    /// Rules can match a query, so the log names a rule without one: a query-bearing pattern keeps what comes
    /// before `?` or `#`, a whole-URL wildcard is not shown at all.
    @Test func loggedRulesKeepNoQuery() {
        #expect(WebRule("video.example/watch?v=private-id").logged == "video.example/watch?…")
        #expect(WebRule("https://video.example?v=private-id").logged == "https://video.example?…")
        #expect(WebRule("video.example/watch#t=private").logged == "video.example/watch?…")
        #expect(WebRule("*v=private-id*").logged == "a whole-URL pattern")
        #expect(WebRule("video.example/shorts").logged == "video.example/shorts")
        // Matching percent-decodes the path, so an encoded delimiter starts a query too.
        #expect(WebRule("video.example/watch%3Fv=private-id").logged == "video.example/watch?…")
        #expect(WebRule("video.example/watch%3fv=private-id").logged == "video.example/watch?…")
        #expect(WebRule("video.example/watch%23t=private").logged == "video.example/watch?…")
        #expect(WebRule("video.example/a%20b").logged == "video.example/a%20b")

        let encoded = "video.example/play%3Flist=private-list"
        let block = Block(name: "Video", web: ["video.example/watch?v=private-id", WebRule(encoded), "*list=private-list*"])
        #expect(block.rule(matching: "https://video.example/play?list=private-list")?.pattern == encoded)
        var sweep = TabSweep()
        sweep.left("https://video.example/watch?v=private-id", to: .redirected(to: "x", page: 0), block: block, tab: "9/2", at: .now)
        sweep.left("https://other.example/play?list=private-list", to: .redirected(to: "x", page: 0), block: block, tab: "9/3", at: .now)
        sweep.left("https://video.example/play?list=private-list", to: .redirected(to: "x", page: 0), block: block, tab: "9/4", at: .now)
        #expect(sweep.notes.map(\.rule) == ["\"video.example/watch?…\"", "\"a whole-URL pattern\"", "\"video.example/play?…\""])
        let logged = sweep.notes.map(\.description).joined(separator: "\n")
        #expect(!logged.contains("private"))
        #expect(block.loggedRule(matching: "https://video.example/watch?v=private-id") == "\"video.example/watch?…\"")
        #expect(block.loggedRule(matching: "https://video.example/") == "(none)")
    }

    /// Regression: an address bar whose `AXValue` can't be read is no empty bar, so a run of such
    /// windows moves the browser to tier 4 instead of resetting the counter every poll.
    @Test func unavailableBarValueCountsTowardTier4() {
        var r = FocusedTabReader()
        var tiers = BrowserTiers(scriptable: false)
        let snapshot = WindowSnapshot(window: 1, webArea: .withoutURL, addressBar: .init(focused: false, text: nil))
        for _ in 1 ... TierTracker.unreadableLimit {
            #expect(r.read(snapshot) == .unreadable)
            tiers.record(.unreadable, for: .accessibility)
        }
        #expect(tiers.active(accessibilityTrusted: true) == .close)
    }
}

/// The window walk of tier 2 over a fake accessibility tree.
@Suite struct WindowSearchTests {
    /// A tree of named nodes; `unreadable` nodes answer no child list.
    struct Tree: WindowTree {
        var roles: [String: String]
        var urls: [String: String] = [:]
        var children: [String: [String]]
        var unreadable: Set<String> = []

        func role(_ node: String) throws -> String? { roles[node] }
        func url(_ node: String) throws -> String? { urls[node] }
        func children(_ node: String) throws -> [String]? { unreadable.contains(node) ? nil : children[node] ?? [] }
        func parent(_ node: String) throws -> String? { children.first { $0.value.contains(node) }?.key }
        func same(_ a: String, _ b: String) -> Bool { a == b }
    }

    static let browser = Tree(roles: ["w": "AXWindow", "tb": "AXToolbar", "bar": "AXComboBox", "g": "AXGroup", "page": "AXWebArea"],
                              urls: ["page": "https://video.example/shorts/1"],
                              children: ["w": ["tb", "g"], "tb": ["bar"], "g": ["page"]])

    @Test func findsTheWebAreaURLAndTheToolbarBar() throws {
        let found = try WindowSearch(window: "w", in: Self.browser)
        #expect(found.webArea == .url("https://video.example/shorts/1"))
        #expect(found.addressBar == "bar")
        #expect(found.complete)
    }

    /// Regression: Chromium's address bar popup is a web area above the page in the tree; read first,
    /// it hid the blocked page (and, after a write, looked like the tab had moved on).
    @Test func browserUIWebAreaIsNoPage() throws {
        let chromium = Tree(roles: ["w": "AXWindow", "tb": "AXToolbar", "bar": "AXTextField", "g": "AXGroup", "popup": "AXWebArea",
                                    "h": "AXGroup", "page": "AXWebArea"],
                            urls: ["popup": "chrome://omnibox-popup.top-chrome/", "page": "https://video.example/shorts/1"],
                            children: ["w": ["tb", "popup", "g"], "tb": ["bar"], "g": ["h"], "h": ["page"]])
        #expect(try WindowSearch(window: "w", in: chromium).webArea == .url("https://video.example/shorts/1"))
        var popupOnly = chromium
        popupOnly.children["h"] = []
        let found = try WindowSearch(window: "w", in: popupOnly)
        #expect(found.webArea == .withoutURL && found.addressBar == "bar")
    }

    /// Regression: a new tab in Chromium shows an internal page with a focused empty bar. Its web area
    /// URL is the page, not browser UI, so it reads as present instead of unreadable (ten unreadable
    /// scans would move the browser to tier 4 and close it under a path rule).
    @Test func internalPageInATabIsThePage() throws {
        let newTab = Tree(roles: ["w": "AXWindow", "tb": "AXToolbar", "bar": "AXTextField", "g": "AXGroup", "page": "AXWebArea"],
                          urls: ["page": "chrome://new-tab-page/"],
                          children: ["w": ["tb", "g"], "tb": ["bar"], "g": ["page"]])
        let found = try WindowSearch(window: "w", in: newTab)
        #expect(found.webArea == .url("chrome://new-tab-page/"))
        var r = FocusedTabReader()
        let snapshot = WindowSnapshot(window: 1, title: "New Tab", webArea: found.webArea, addressBar: .init(focused: true, text: ""))
        #expect(r.read(snapshot) == .present("chrome://new-tab-page/"))
        #expect(!WindowSearch<String>.isBrowserUI("chrome://settings/") && WindowSearch<String>.isBrowserUI("chrome://omnibox-popup.top-chrome/"))
        // Gecko's tab-modal dialogs and welcome overlays are browser UI too.
        #expect(WindowSearch<String>.isBrowserUI("chrome://global/content/commonDialog.xhtml"))
        #expect(WindowSearch<String>.isBrowserUI("chrome://browser/content/spotlight.html"))
    }

    /// A window whose tree was read to the end and has no page: a settings window.
    @Test func readLeavesProveNoWebArea() throws {
        let settings = Tree(roles: ["w": "AXWindow", "g": "AXGroup", "b": "AXButton"], children: ["w": ["g"], "g": ["b"]])
        let found = try WindowSearch(window: "w", in: settings)
        #expect(found.webArea == .absent && found.addressBar == nil && found.complete)
    }

    /// Regression: a child list that can't be read is no exhausted tree. The window stays
    /// "unsearched", so tier 2 reads it as unreadable even when another window is readable, instead
    /// of "no page" (which reset the failure counters and could confirm a close that didn't happen).
    @Test func unreadableChildListIsNoProofOfAbsence() throws {
        var tree = Self.browser
        tree.unreadable = ["g"]
        var found = try WindowSearch(window: "w", in: tree)
        #expect(found.webArea == .unsearched && !found.complete)
        tree.unreadable = ["w"]
        found = try WindowSearch(window: "w", in: tree)
        #expect(found.webArea == .unsearched && found.addressBar == nil)
        var r = FocusedTabReader()
        #expect(r.read(WindowSnapshot(window: 1, webArea: found.webArea, otherWindowReadable: true)) == .unreadable)
    }
}

/// Tier 2 over an address-bar-only browser, through the real reader.
@Suite struct Tier2AddressBarTests {
    let page = BlockPage(base: URL(fileURLWithPath: "/Applications/CornControl.app/Contents/Resources/blocked.html"))
    let served = BlockPage(base: URL(string: "http://127.0.0.1:52123/blocked.html")!)
    let shorts = "https://video.example/shorts/1"

    var redirector: Redirector {
        let policy = EffectivePolicy(configuration: Configuration(blocks: [Block(name: "Shorts", web: ["video.example/shorts"])]), at: .now)
        return Redirector(pages: [page, served], policy: policy, settle: {})
    }

    var block: Block { Block(name: "Shorts", web: ["video.example/shorts"]) }

    /// ⌘W that the browser ignores leaves the bar focused on the same page: that is no close.
    @Test func ignoredCloseIsNoClose() throws {
        let tab = FakeWindowTab(text: "video.example/shorts/1", loads: false, obeysClose: false)
        #expect(try tab.read() == .present(shorts))
        #expect(try redirector.redirectOrClose(tab, original: shorts, block: block) == .refused)
        #expect(tab.sets.count == 2 && tab.closes == 1)
        // The next scan still sees the blocked page behind the focused bar.
        #expect(try tab.read() == .present(shorts))
    }

    /// A close counts only with proof: the tab behind shows another URL, or the last window is gone.
    @Test func closeThatTookIsAClose() throws {
        let tab = FakeWindowTab(text: "video.example/shorts/1", loads: false, obeysClose: true)
        #expect(try tab.read() == .present(shorts))
        #expect(try redirector.redirectOrClose(tab, original: shorts, block: block) == .closed)
        let last = FakeWindowTab(text: "video.example/shorts/1", loads: false, obeysClose: true,
                                 afterClose: WindowSnapshot(window: nil, windowCount: 0))
        #expect(try last.read() == .present(shorts))
        #expect(try redirector.redirectOrClose(last, original: shorts, block: block) == .closed)
        // A new tab with a focused empty bar over a page proves nothing.
        let newTab = FakeWindowTab(text: "video.example/shorts/1", loads: false, obeysClose: true,
                                   afterClose: WindowSnapshot(window: 7, title: "New Tab", webArea: .withoutURL, addressBar: .init(focused: true, text: "")))
        #expect(try newTab.read() == .present(shorts))
        #expect(try redirector.redirectOrClose(newTab, original: shorts, block: block) == .refused)
    }

    @Test func blockPageThatLoadsIsARedirect() throws {
        let tab = FakeWindowTab(text: "video.example/shorts/1", loads: true, obeysClose: true)
        #expect(try tab.read() == .present(shorts))
        #expect(try redirector.redirectOrClose(tab, original: shorts, block: block) == .redirected(to: page.url(for: shorts, block: "Shorts"), page: 0))
        #expect(tab.closes == 0)
    }

    /// Regression: the agent typed the block page into the bar, the browser didn't go there and the
    /// bar's `AXFocused` can't be read. The typed text is no loaded page, so there is no redirect.
    @Test func typedTextUnderUnknownFocusIsNoRedirect() throws {
        let tab = FakeWindowTab(text: "video.example/shorts/1", loads: false, obeysClose: false, focusAfterWrite: nil)
        #expect(try tab.read() == .present(shorts))
        #expect(try redirector.redirect(tab, original: shorts, block: block) == .refused)
        #expect(try tab.read() == .present(shorts))
        #expect(try redirector.redirectOrClose(tab, original: shorts, block: block) == .refused)
    }

    /// Nothing readable right after a write (a page still loading) is not proof the tab left the URL.
    @Test func unreadableReadbackAfterAWriteIsNotCleared() throws {
        let tab = FakeWindowTab(text: "video.example/shorts/1", loads: false, obeysClose: false, blankAfterWrite: true)
        #expect(try tab.read() == .present(shorts))
        #expect(try redirector.redirect(tab, original: shorts, block: block) == .refused)
        #expect(try tab.read() == .unreadable)
    }

    /// Regression: neither block page loads, ⌘W is ignored and the window stays unreadable. That is
    /// no proof of a close, so tier 2 reports a refusal (tier 4) instead of a closed tab.
    @Test func unreadableReadbackAfterACloseIsNoClose() throws {
        let tab = FakeWindowTab(text: "video.example/shorts/1", loads: false, obeysClose: false, blankAfterWrite: true)
        #expect(try tab.read() == .present(shorts))
        #expect(try redirector.redirectOrClose(tab, original: shorts, block: block) == .refused)
        #expect(tab.sets.count == 2 && tab.closes == 1)
    }

    /// A window that can't be read before the write is no move away from the blocked URL.
    @Test func unreadableBeforeTheWriteIsNoMove() throws {
        let tab = FakeWindowTab(text: "video.example/shorts/1", loads: false, obeysClose: false)
        tab.snapshot.addressBar = .init(focused: false, text: nil)
        #expect(try redirector.redirectOrClose(tab, original: shorts, block: block) == .unreadable)
        #expect(tab.sets.isEmpty && tab.closes == 0)
    }
}

/// One browser window as tier 2 sees it: an address bar and a web area without `AXURL`. A write
/// focuses the bar and types into it; `loads` makes the browser go there, `obeysClose` makes ⌘W show
/// `afterClose` (by default the tab behind it), `blankAfterWrite` makes the window unreadable after a write.
final class FakeWindowTab: ClosableTab {
    var snapshot: WindowSnapshot
    var reader = FocusedTabReader()
    var sets: [String] = []
    var closes = 0
    let loads: Bool
    let obeysClose: Bool
    let blankAfterWrite: Bool
    /// `AXFocused` of the bar after a write that didn't load (`nil`: it can't be read).
    let focusAfterWrite: Bool?

    let afterClose: WindowSnapshot

    init(text: String, loads: Bool, obeysClose: Bool, blankAfterWrite: Bool = false, focusAfterWrite: Bool? = true,
         afterClose: WindowSnapshot = WindowSnapshot(window: 7, title: "Watch", webArea: .withoutURL,
                                                     addressBar: .init(focused: false, text: "video.example/watch"))) {
        snapshot = WindowSnapshot(window: 7, title: "Page", webArea: .withoutURL, addressBar: .init(focused: false, text: text))
        self.loads = loads
        self.obeysClose = obeysClose
        self.blankAfterWrite = blankAfterWrite
        self.focusAfterWrite = focusAfterWrite
        self.afterClose = afterClose
    }

    func read() throws -> TabReading { reader.read(snapshot) }

    func setURL(_ url: String) throws {
        sets.append(url)
        if loads {
            snapshot.title = "Blocked"
            snapshot.addressBar = .init(focused: false, text: url)
        } else if blankAfterWrite {
            snapshot.title = "Loading"
            snapshot.addressBar = .init(focused: true, text: url)
        } else {
            snapshot.addressBar = .init(focused: focusAfterWrite, text: url)
        }
    }

    func close() throws {
        closes += 1
        guard obeysClose else { return }
        snapshot = afterClose
    }
}

/// A tab that keeps its URL unless `accepts` says the browser loads the new one; `throwsOn` makes the
/// setter throw `error` instead (a browser error, or a `TabFailure`). Closing it shows `next`.
final class FakeTab: ClosableTab {
    struct Rejected: Error {}

    var current: String?
    var sets: [String] = []
    var closed = false
    let accepts: (String) -> Bool
    let throwsOn: (String) -> Bool
    let error: Error
    let next: String?
    let closeThrows: Bool

    init(url: String?, accepts: @escaping (String) -> Bool, throwsOn: @escaping (String) -> Bool = { _ in false },
         error: Error = Rejected(), next: String? = nil, closeThrows: Bool = false) {
        current = url
        self.accepts = accepts
        self.throwsOn = throwsOn
        self.error = error
        self.next = next
        self.closeThrows = closeThrows
    }

    /// A tab read directly, as tier 1 does: no URL is no page.
    func read() throws -> TabReading { current.map(TabReading.present) ?? .absent }

    func setURL(_ url: String) throws {
        sets.append(url)
        if throwsOn(url) { throw error }
        if accepts(url) { current = url }
    }

    func close() throws {
        if closeThrows { throw Rejected() }
        closed = true
        current = next
    }
}

@MainActor
final class FakeProcesses: ProcessControl {
    var running: Set<Int32>
    var calls: [String] = []
    /// Whether a polite terminate actually quits the app.
    var obeys: Bool

    init(running: Set<Int32>, obeys: Bool) {
        self.running = running
        self.obeys = obeys
    }

    func terminate(pid: Int32) {
        calls.append("terminate \(pid)")
        if obeys { running.remove(pid) }
    }

    func forceTerminate(pid: Int32) {
        calls.append("force \(pid)")
        running.remove(pid)
    }

    func isRunning(pid: Int32) -> Bool { running.contains(pid) }
}

@MainActor
@Suite struct TerminatorTests {
    @Test func forceAfterGraceWhenTheAppIgnoresQuit() {
        let procs = FakeProcesses(running: [7], obeys: false)
        var pending: [(TimeInterval, @MainActor () -> Void)] = []
        let t = Terminator(control: procs, grace: 2) { delay, work in pending.append((delay, work)) }
        #expect(t.close(pid: 7))
        #expect(!t.close(pid: 7))  // already closing
        #expect(procs.calls == ["terminate 7"])
        #expect(pending.map(\.0) == [2])
        pending.removeFirst().1()
        #expect(procs.calls == ["terminate 7", "force 7"])
        #expect(!procs.isRunning(pid: 7))
    }

    @Test func noForceWhenTheAppQuits() {
        let procs = FakeProcesses(running: [8], obeys: true)
        var pending: [@MainActor () -> Void] = []
        let t = Terminator(control: procs) { _, work in pending.append(work) }
        t.close(pid: 8)
        pending.removeFirst()()
        #expect(procs.calls == ["terminate 8"])
    }

    /// The tier-4 path end to end through the seam: an unreadable browser under a path rule is closed.
    @Test func unreadableBrowserIsClosedWhileAPathRuleIsActive() {
        let policy = EffectivePolicy(configuration: Configuration(blocks: [Block(name: "Shorts", web: ["video.example/shorts"])]), at: .now)
        let fox = RunningProcess(pid: 42, name: "Fox", identity: AppIdentity(bundleID: "org.example.fox", path: "/A/Fox.app"),
                                 browser: .unavailable("no tab URL in its scripting dictionary"))
        let procs = FakeProcesses(running: [42], obeys: false)
        var pending: [@MainActor () -> Void] = []
        let t = Terminator(control: procs) { _, work in pending.append(work) }
        for order in ClosePlanner.orders(for: [fox], policy: policy) { t.close(pid: order.pid) }
        pending.forEach { $0() }
        #expect(procs.calls == ["terminate 42", "force 42"])
    }
}
