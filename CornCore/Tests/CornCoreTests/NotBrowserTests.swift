import Foundation
import Testing
@testable import CornCore

/// The user's not-a-browser list: the agent's browser cache honours it, and clients edit it under the lock rule.
@Suite struct NotBrowserTests {
    let t0 = local(2026, 12, 1, 10, 0)
    // Synthetic bundles: a full handler, an app recognized by its engine, and an ordinary app.
    let web = "/Applications/Web.app"
    let fox = "/Applications/Fox.app"
    let notes = "/Applications/Notes.app"
    let gecko = ["Contents/MacOS/fox", "Contents/MacOS/XUL"]
    let tabs = TabDictionary(access: .activeTab, tabClass: "bTab", visibleTab: "acTa", url: "URL ")

    func catalog() -> BrowserCatalog {
        var c = BrowserCatalog()
        c.update(handlers: .init(https: [web], http: [web], html: [web])) { _ in "com.example.web" }
        return c
    }

    /// Classifies `path`, counting how often the bundle's contents are read (a cache miss).
    func classify(_ c: inout BrowserCatalog, _ path: String, _ id: String?, reads: inout Int) -> BrowserCatalog.Verdict {
        let contents = path == fox ? gecko : []
        return c.verdict(path: path, bundleID: id, contents: { reads += 1; return contents }, tabs: { tabs }).verdict
    }

    @Test func aListedAppIsNoBrowserForTabsOrReportedIDs() {
        var c = catalog()
        var reads = 0
        c.use(notBrowsers: ["COM.example.Fox"])
        // Listed (in any case): no browser, so the agent reads no tabs, meters no tab and reports no ID.
        let listed = classify(&c, fox, "com.example.fox", reads: &reads)
        #expect(listed == .init(isBrowser: false, tabs: nil))
        #expect(c.isListed("com.example.FOX") && !c.isListed("com.example.web") && !c.isListed(nil))
        #expect(classify(&c, web, "com.example.web", reads: &reads) == .init(isBrowser: true, tabs: tabs))
        #expect(!classify(&c, notes, "com.example.notes", reads: &reads).isBrowser)
        #expect(c.browserIDs == ["com.example.web"])
        // A listed full handler is not reported either.
        c.use(notBrowsers: ["com.example.web", "com.example.fox"])
        _ = classify(&c, fox, "com.example.fox", reads: &reads)
        #expect(c.browserIDs.isEmpty)
    }

    @Test func theCacheDropsWhenTheListChanges() {
        var c = catalog()
        var reads = 0
        #expect(classify(&c, fox, "com.example.fox", reads: &reads).isBrowser)
        #expect(classify(&c, fox, "com.example.fox", reads: &reads).isBrowser)
        #expect(reads == 1)
        // The same list in another case, or no change, keeps the cache.
        var changed = c.use(notBrowsers: [])
        #expect(!changed)
        // Listing the app drops the cached verdict.
        changed = c.use(notBrowsers: ["com.example.fox"])
        #expect(changed)
        #expect(!classify(&c, fox, "com.example.fox", reads: &reads).isBrowser)
        #expect(reads == 2)
        #expect(c.browserIDs == ["com.example.web"])
        changed = c.use(notBrowsers: ["COM.EXAMPLE.FOX"])
        #expect(!changed)
        #expect(!classify(&c, fox, "com.example.fox", reads: &reads).isBrowser)
        #expect(reads == 2)
        // Taking it off makes it a browser again.
        changed = c.use(notBrowsers: [])
        #expect(changed)
        #expect(classify(&c, fox, "com.example.fox", reads: &reads).isBrowser)
        #expect(reads == 3)
        #expect(c.browserIDs == ["com.example.web", "com.example.fox"])
    }

    @Test func theCacheDropsWhenHandlersChange() {
        var c = catalog()
        var reads = 0
        #expect(classify(&c, web, "com.example.web", reads: &reads).isBrowser)
        c.update(handlers: .init(https: [web], http: [web], html: [web])) { _ in "com.example.web" }
        #expect(classify(&c, web, "com.example.web", reads: &reads).isBrowser)
        #expect(reads == 1)
        // The app no longer opens HTML documents: classified again, no browser.
        c.update(handlers: .init(https: [web], http: [web])) { _ in "com.example.web" }
        #expect(!classify(&c, web, "com.example.web", reads: &reads).isBrowser)
        #expect(reads == 2)
        #expect(c.browserIDs.isEmpty)
    }

    // MARK: - Editing the list

    func controller(locked: Bool, notBrowsers: [String] = []) -> DaemonController {
        let social = Block(name: "Social", web: ["social.example"], lock: locked ? .delay(minutes: 30) : .none)
        let open = Block(name: "Video", web: ["video.example"])
        return DaemonController(state: DaemonState(configuration: Configuration(blocks: [social, open], notBrowsers: notBrowsers)),
                                engine: LockEngine(clock: warsaw), lastUsageReport: t0)
    }

    @Test func addingIsRefusedUnderALockAndRemovingIsNot() {
        var c = controller(locked: true, notBrowsers: ["com.example.web"])
        guard case let .refused(message) = c.handle(.addNotBrowser("com.example.fox"), at: t0) else {
            Issue.record("adding a not-a-browser entry under a lock was not refused")
            return
        }
        #expect(message.contains("Social") && !message.contains("Video"))
        #expect(c.state.configuration.notBrowsers == ["com.example.web"])
        // An entry already there (in any case) changes nothing.
        #expect(c.handle(.addNotBrowser("COM.example.web"), at: t0) == .done("COM.example.web is already marked as not a browser"))
        // Removing tightens every block: allowed under the lock, case-insensitive.
        #expect(c.handle(.removeNotBrowser(" COM.EXAMPLE.WEB "), at: t0) == .done("COM.EXAMPLE.WEB counts as a browser again"))
        #expect(c.state.configuration.notBrowsers.isEmpty)
        #expect(c.handle(.removeNotBrowser("com.example.web"), at: t0) == .failed("com.example.web is not on the not-a-browser list"))
    }

    @Test func addingWithoutALockIsAllowed() {
        var c = controller(locked: false)
        #expect(c.handle(.addNotBrowser(" com.example.fox "), at: t0) == .done("marked com.example.fox as not a browser"))
        #expect(c.state.configuration.notBrowsers == ["com.example.fox"])
        #expect(c.handle(.addNotBrowser("  "), at: t0) == .failed("empty bundle ID"))
        #expect(c.state.configuration.notBrowsers == ["com.example.fox"])
        #expect(c.policy(at: t0).configuration.notBrowsers == ["com.example.fox"])
    }

    @Test func importingABlankEntryIsRefusedEndToEnd() throws {
        // As `cornctl import` sends it: a JSON file decoded, sent over the wire and handled by the daemon.
        let file = #"{"version": 1, "blocks": [], "notBrowsers": ["com.example.fox", " "]}"#
        let configuration = try JSONDecoder().decode(Configuration.self, from: Data(file.utf8))
        let request = try DaemonWire.decode(DaemonRequest.self, from: DaemonWire.encode(DaemonRequest.importConfiguration(configuration)))
        var c = controller(locked: false, notBrowsers: ["com.example.web"])
        let before = c.state
        #expect(c.handle(request, at: t0)
            == .failed("the imported configuration is invalid: the not-a-browser list has an empty bundle ID"))
        #expect(c.state == before)
    }
}
