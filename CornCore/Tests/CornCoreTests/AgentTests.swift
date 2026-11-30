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
        #expect(ScriptingDictionary.tabAccess(sdef: data) == .currentTab)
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
        #expect(ScriptingDictionary.tabAccess(sdef: data) == .activeTab)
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
    }

    @Test func scriptNeverEmbedsAQuoteFromTheBundleID() {
        let src = TabScript.source(bundleID: "com.example\" to quit", access: .activeTab)
        #expect(src.contains("tell application id \"com.example to quit\""))
        #expect(src.contains("URL of active tab of window 1"))
        #expect(TabScript.source(bundleID: "com.example", access: .currentTab).contains("URL of current tab of window 1"))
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

    @Test func redirectCarriesReturnAddressAndBlockName() throws {
        let original = "https://www.video.example/shorts/abc?x=1&y=2#t"
        let target = try #require(policy.redirect(original, to: page))
        #expect(target.hasPrefix(page.base.absoluteString + "?url="))
        let items = try #require(URLComponents(string: target)?.queryItems)
        #expect(items.first { $0.name == "url" }?.value == original)
        #expect(items.first { $0.name == "block" }?.value == "Shorts")
        #expect(policy.redirect("https://www.video.example/watch?v=abc", to: page) == nil)
    }

    @Test func redirectRespectsExceptionsAndAllowance() throws {
        #expect(policy.redirect("https://social.example/feed", to: page) != nil)
        #expect(policy.redirect("https://social.example/messages/1", to: page) == nil)
        // Allowance left: metering, not blocking.
        #expect(policy.redirect("https://news.example/", to: page) == nil)
        #expect(policy.redirect("about:blank", to: page) == nil)
    }

    @Test func blockPageIsNeverRedirected() {
        let served = BlockPage(base: URL(string: "http://127.0.0.1:52123/blocked.html")!)
        let everything = EffectivePolicy(configuration: Configuration(blocks: [Block(name: "All", web: ["*"])]), at: .now)
        let target = served.url(for: "https://a.example/", block: "All")
        #expect(served.contains(target))
        #expect(everything.redirect(target, to: served) == nil)
        #expect(everything.redirect("http://127.0.0.1:52123/other", to: served) != nil)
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
