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

    @Test func refusalAndTimeoutsMakeTier1Unavailable() {
        var t = Tier1Tracker()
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

        var refusing = Tier1Tracker(state: .working)
        refusing.record(.refused)
        #expect(refusing.state == .unavailable("the browser refused every block page"))
        var denied = Tier1Tracker()
        denied.record(.denied)
        #expect(denied.state == .unavailable("Automation denied"))

        // The planner then closes it while a path rule is active.
        let p = RunningProcess(pid: 3, name: "R", identity: AppIdentity(bundleID: "com.example.r", path: "/A/R.app"), browser: refusing.state)
        #expect(ClosePlanner.orders(for: [p], policy: policy).map(\.pid) == [3])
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

/// A tab that keeps its URL unless `accepts` says the browser loads the new one; `throwsOn` makes the
/// setter throw `error` instead (a browser error, or a `TabFailure`).
final class FakeTab: TabHandle {
    struct Rejected: Error {}

    var current: String?
    var sets: [String] = []
    let accepts: (String) -> Bool
    let throwsOn: (String) -> Bool
    let error: Error

    init(url: String?, accepts: @escaping (String) -> Bool, throwsOn: @escaping (String) -> Bool = { _ in false }, error: Error = Rejected()) {
        current = url
        self.accepts = accepts
        self.throwsOn = throwsOn
        self.error = error
    }

    func url() throws -> String? { current }

    func setURL(_ url: String) throws {
        sets.append(url)
        if throwsOn(url) { throw error }
        if accepts(url) { current = url }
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
