import CornCore
import Foundation
import Testing

/// A window's accessibility tree as `Agent/Tests/browser-front.swift … windows` prints it, trimmed:
/// one node per line, two spaces of indent per level, `Role[/Subrole]` first, then `url=…`,
/// `value="…"` and the flags `FOCUSED` (the element's own `AXFocused`) and `APPFOCUS` (the app's
/// `AXFocusedUIElement`). A role `?` can't be read. A line starting with `~` is a node whose `AXParent` is the line above it at
/// the lower indent but which that parent doesn't list as a child (a web area hosted out of process).
struct RecordedWindow: WindowTree {
    struct Entry {
        var role: String
        var url: String?
        var value: String?
        var focused = false
        var parent: Int?
        var listed = true
    }

    var nodes: [Entry] = []
    var appFocus: Int?

    init(_ dump: String) {
        var stack: [(depth: Int, index: Int)] = []
        for raw in dump.split(separator: "\n") where !raw.trimmingCharacters(in: .whitespaces).isEmpty {
            let indent = raw.prefix { $0 == " " }.count
            var line = raw.dropFirst(indent)
            let listed = line.first != "~"
            if !listed { line = line.dropFirst() }
            let depth = indent / 2
            while let top = stack.last, top.depth >= depth { stack.removeLast() }
            let role = String(line.prefix { $0 != " " && $0 != "/" })
            var node = Entry(role: role, parent: stack.last?.index, listed: listed)
            if let r = line.range(of: "url=") { node.url = String(line[r.upperBound...].prefix { $0 != " " }) }
            if let r = line.range(of: "value=\"") { node.value = String(line[r.upperBound...].prefix { $0 != "\"" }) }
            node.focused = line.contains(" FOCUSED")
            if line.contains(" APPFOCUS") { appFocus = nodes.count }
            stack.append((depth, nodes.count))
            nodes.append(node)
        }
    }

    func role(_ n: Int) throws -> String? { nodes[n].role == "?" ? nil : nodes[n].role }
    func url(_ n: Int) throws -> String? { nodes[n].url }
    func children(_ n: Int) throws -> [Int]? { nodes.indices.filter { nodes[$0].parent == n && nodes[$0].listed } }
    func parent(_ n: Int) throws -> Int? { nodes[n].parent }
    func same(_ a: Int, _ b: Int) -> Bool { a == b }

    /// The snapshot the agent's `AXTab.snapshot` takes of this window (window 0); `beside` says that
    /// another window of the app has a web area or an address bar.
    func snapshot(title: String? = nil, beside readable: Bool = false) throws -> WindowSnapshot {
        let found = try WindowSearch(window: 0, in: self)
        var s = WindowSnapshot(window: 1, title: title, webArea: try found.webArea(window: 0, focused: { appFocus }, in: self))
        if s.webArea == .absent, s.addressBar == nil { s.otherWindowReadable = readable }
        if let bar = found.addressBar { s.addressBar = .init(focused: nodes[bar].focused, text: nodes[bar].value) }
        return s
    }

    func read(beside readable: Bool = false) throws -> TabReading {
        var reader = FocusedTabReader()
        return reader.read(try snapshot(beside: readable))
    }
}

/// Tier 2 over Yab's windows (a Chromium Embedded browser with its own sidebar UI and no address
/// text field), from trees recorded in Yab 0.51.0.
@Suite struct YabWindowTests {
    /// The main window, sidebar layout, a page loaded since the tab was last selected.
    static let page = """
    AXWindow/AXStandardWindow title="Example Domain"
      AXGroup/AXHostingView
        AXGroup/AXHostingView
          AXButton/AXCloseButton
          AXButton desc="Hide Sidebar"
          AXButton desc="video.example"
          AXUnknown
            AXUnknown
              AXScrollArea
                AXGroup/AXHostingView
                  AXButton desc="New tab"
                AXGroup/AXHostingView
                  AXUnknown desc="Example Domain"
                  AXButton
        AXGroup/AXHostingView
          AXGroup/AXHostingView
          AXGroup
            AXScrollArea
              AXWebArea title="Example Domain" value="" url=https://video.example/shorts/1 FOCUSED
    """

    /// The same window after another tab was selected and back: the content scroll area lists no
    /// children, and nothing else in the window holds the URL (the toolbar button shows the host).
    static let switched = """
    AXWindow/AXStandardWindow title="Example Domain"
      AXGroup/AXHostingView
        AXGroup/AXHostingView
          AXButton/AXCloseButton
          AXButton desc="Hide Sidebar"
          AXButton desc="video.example"
          AXUnknown
            AXUnknown
              AXScrollArea
                AXGroup/AXHostingView
                  AXUnknown desc="Example Domain"
                  AXButton
        AXGroup/AXHostingView
          AXGroup/AXHostingView
          AXGroup
            AXScrollArea
    """

    @Test func loadedPageReadsItsURL() throws {
        #expect(try RecordedWindow(Self.page).read() == .present("https://video.example/shorts/1"))
    }

    /// Fail closed: with no web area, no address field and no focused page, the window stays
    /// unreadable, so a run of them still moves Yab to tier 4 while a path rule is on. The empty content
    /// scroll area is no proof of "no page", so another readable window doesn't make it a settings
    /// window either.
    @Test func switchedTabWithoutAnyTraceStaysUnreadable() throws {
        let window = RecordedWindow(Self.switched)
        #expect(try WindowSearch(window: 0, in: window).webArea == .unsearched)
        #expect(try window.read() == .unreadable)
        #expect(try window.read(beside: true) == .unreadable)
    }

    /// The owner's case: after a tab switch the page's web area is no child of the content area, but it
    /// is the app's focused element and its parents lead to the window, so tier 2 reads it there.
    @Test func focusedPageOutsideTheChildListIsRead() throws {
        let recorded = Self.switched + "\n" + """
                      ~AXWebArea title="Example Domain" value="" url=https://video.example/shorts/1 FOCUSED APPFOCUS
        """
        let window = RecordedWindow(recorded)
        #expect(try WindowSearch(window: 0, in: window).webArea == .unsearched)
        #expect(try window.read() == .present("https://video.example/shorts/1"))
    }

    /// Focus on a link inside a frame of the page: the page is the outermost web area, not the frame.
    @Test func focusInsideAFrameReadsThePage() throws {
        let recorded = Self.switched + "\n" + """
                      ~AXWebArea url=https://video.example/shorts/1
                        AXGroup
                          AXWebArea url=https://ads.example/frame
                            AXLink APPFOCUS
        """
        #expect(try RecordedWindow(recorded).read() == .present("https://video.example/shorts/1"))
    }

    /// Regression: an ancestor whose role can't be read may be the real page above a frame, so the
    /// frame's URL is no proof of the page and the window stays unreadable.
    @Test func unknownAncestorRoleStopsTheRecovery() throws {
        let recorded = Self.switched + "\n" + """
                      ~?
                        AXGroup
                          AXWebArea url=https://ads.example/frame
                            AXLink APPFOCUS
        """
        #expect(try RecordedWindow(recorded).read(beside: true) == .unreadable)
    }

    /// Regression: a role the walk can't read may hide the page, so the window is no settings window
    /// beside a readable one; before, the unknown role read as "nothing here", the recovery's give-up
    /// read as `absent`, and the scan answered instead of counting toward tier 4.
    @Test func unknownRoleInTheWalkIsNoProofOfAnEmptyWindow() throws {
        let recorded = """
        AXWindow/AXStandardWindow
          ?
            ~AXWebArea url=https://allowed.example/frame
              AXLink APPFOCUS
        """
        let window = RecordedWindow(recorded)
        let found = try WindowSearch(window: 0, in: window)
        #expect(!found.complete && found.webArea == .unsearched)
        #expect(try window.read(beside: true) == .unreadable)
        let leaf = RecordedWindow("AXWindow/AXStandardWindow\n  ?")
        #expect(try WindowSearch(window: 0, in: leaf).webArea == .unsearched)
        #expect(try leaf.read(beside: true) == .unreadable)
    }

    /// Regression: the walk reads the whole window, but the focused element's chain to it passes a role
    /// that can't be read; that uncertainty is kept instead of the walk's `absent`.
    @Test func unknownRoleOnTheFocusedChainKeepsTheWindowUnreadable() throws {
        let recorded = """
        AXWindow/AXStandardWindow
          AXGroup
            ~?
              AXWebArea url=https://allowed.example/frame
                AXLink APPFOCUS
        """
        let window = RecordedWindow(recorded)
        #expect(try WindowSearch(window: 0, in: window).webArea == .absent)
        #expect(try window.read(beside: true) == .unreadable)
    }

    /// Regression: a node whose role can't be read may be the page's own web area, so a frame listed
    /// below it is no proof of the page URL, and a field below it is no address bar proving an empty
    /// window. Both windows stay unreadable.
    @Test func evidenceBelowAnUnknownRoleIsNotTrusted() throws {
        let frame = RecordedWindow("""
        AXWindow/AXStandardWindow
          ?
            AXWebArea url=https://allowed.example/frame
              AXLink APPFOCUS
        """)
        #expect(try WindowSearch(window: 0, in: frame).webArea == .unsearched)
        #expect(try frame.read() == .unreadable)
        #expect(try frame.read(beside: true) == .unreadable)
        let field = RecordedWindow("""
        AXWindow/AXStandardWindow
          ?
            AXTextField value=""
        """)
        let found = try WindowSearch(window: 0, in: field)
        #expect(found.webArea == .unsearched && found.addressBar == nil)
        #expect(try field.read(beside: true) == .unreadable)
    }

    /// An unknown role on the focused element's chain in another window says nothing about the window
    /// being read: a settings window without a search field (empty only through "no web area" beside
    /// a readable window) still reads empty.
    @Test func unknownRoleInAnotherWindowKeepsTheSettingsWindowEmpty() throws {
        let recorded = """
        AXWindow/AXStandardWindow title="General"
          AXGroup/AXHostingView
            AXScrollArea
              AXTable desc="Settings pages"
          AXGroup/AXHostingView
            AXButton desc="Check Now"
        AXWindow/AXStandardWindow title="Other"
          ?
            AXWebArea url=https://allowed.example/frame
              AXLink APPFOCUS
        """
        #expect(try RecordedWindow(recorded).read(beside: true) == .absent)
    }

    /// A focused element whose parents go on past `ancestorBudget` may still sit in this window.
    @Test func endlessFocusChainIsUncertain() throws {
        let depth = WindowSearch<Int>.ancestorBudget + 1
        var lines = ["AXWindow/AXStandardWindow", "  AXGroup"]
        lines.append(String(repeating: " ", count: 4) + "~AXGroup")
        for level in 1 ..< depth { lines.append(String(repeating: " ", count: 4 + 2 * level) + "AXGroup") }
        lines.append(String(repeating: " ", count: 4 + 2 * depth) + "AXLink APPFOCUS")
        let window = RecordedWindow(lines.joined(separator: "\n"))
        #expect(try WindowSearch(window: 0, in: window).webArea == .absent)
        #expect(try window.read(beside: true) == .unreadable)
    }

    /// Focus in a browser overlay (Chromium's address bar popup) is no page.
    @Test func focusedBrowserUIIsNoPage() throws {
        let recorded = Self.switched + "\n" + """
                      ~AXWebArea url=chrome://omnibox-popup.top-chrome/
                        AXList APPFOCUS
        """
        #expect(try RecordedWindow(recorded).read(beside: true) == .unreadable)
    }

    /// A focused page in another window, a focused page without a URL, or focus in Yab's own UI proves
    /// nothing about the focused window.
    @Test func focusThatIsNoPageOfThisWindowIsIgnored() throws {
        let elsewhere = RecordedWindow(Self.switched + "\n" + """
        AXWindow/AXStandardWindow title="Other"
          AXWebArea url=https://video.example/watch APPFOCUS
        """)
        #expect(try elsewhere.read() == .unreadable)
        let noURL = RecordedWindow(Self.switched + "\n" + """
                      ~AXWebArea title="Loading" APPFOCUS
        """)
        #expect(try noURL.read() == .unreadable)
        var sidebar = RecordedWindow(Self.switched)
        sidebar.appFocus = sidebar.nodes.firstIndex { $0.role == "AXButton" }
        #expect(try sidebar.read() == .unreadable)
    }

    /// The walk's URL wins over the focused element: the fallback is only for windows the walk can't read.
    @Test func walkedPageWinsOverFocus() throws {
        let recorded = Self.page + "\n" + """
                      ~AXWebArea url=https://video.example/watch APPFOCUS
        """
        #expect(try RecordedWindow(recorded).read() == .present("https://video.example/shorts/1"))
    }

    /// A page that is still loading has no web area yet: unreadable for a scan or two.
    @Test func loadingPageIsUnreadable() throws {
        let loading = """
        AXWindow/AXStandardWindow title="video.example/watch"
          AXGroup/AXHostingView
            AXGroup/AXHostingView
              AXButton/AXCloseButton
              AXScrollArea
                AXUnknown desc="Example Domain"
                AXButton
                AXUnknown desc="video.example/watch"
                AXButton
            AXGroup/AXHostingView
              AXGroup/AXHostingView
              AXGroup
                AXScrollArea
        """
        #expect(try RecordedWindow(loading).read() == .unreadable)
    }

    /// A new window, a new tab, or a window whose last tab was closed: Yab's command bar is the focused
    /// empty field and there is no web area, which proves an empty window.
    @Test func emptyWindowWithTheCommandBarIsEmpty() throws {
        let empty = """
        AXWindow/AXStandardWindow title="Yab"
          AXGroup/AXHostingView
            AXGroup/AXHostingView
            AXGroup/AXHostingView
            AXTextField value="" FOCUSED
            AXButton desc="Open in New Tab, ↩"
            AXButton desc="Actions, ⌘K"
            AXScrollArea
              AXStaticText value="Quick Actions"
              AXStaticText value="New document"
        """
        #expect(try RecordedWindow(empty).read() == .absent)
    }

    /// The command bar over a page (⌘T, or typing a new address) leaves the page's web area in the tree,
    /// so the page under it is still read.
    @Test func commandBarOverAPageReadsThePage() throws {
        let overPage = Self.page + "\n" + """
            AXTextField value="https://video.example/watch" FOCUSED
            AXButton desc="Open in New Tab, ↩"
        """
        #expect(try RecordedWindow(overPage).read() == .present("https://video.example/shorts/1"))
    }

    /// Regression (the owner's case): Yab showed a Short, then another page of the same site whose web
    /// area isn't exposed after the tab switch, under the same window title, and the user typed the site's
    /// home into the command bar. Tier 2 read the remembered Short, the path rule matched it, and the block
    /// page was typed into the command bar instead of the home page. A remembered URL is now metered but
    /// never redirected (it counts as unreadable); a Short the window shows is still redirected.
    @Test func rememberedShortBehindTheCommandBarIsNotRedirected() throws {
        let shorts = "https://video.example/shorts/1"
        let policy = EffectivePolicy(configuration: Configuration(blocks: [
            Block(name: "Shorts", web: ["video.example/shorts"]),
        ]), at: .now)
        let redirector = Redirector(pages: [BlockPage(base: URL(string: "http://127.0.0.1:9/blocked.html")!)], policy: policy, settle: {})
        var reader = FocusedTabReader()

        let short = reader.read(try RecordedWindow(Self.page).snapshot(title: "Video"))
        #expect(short == .present(shorts) && !reader.remembered)
        guard case let .redirect(block) = redirector.step(for: short, remembered: reader.remembered) else {
            Issue.record("a Short the window shows is redirected"); return
        }
        #expect(block.name == "Shorts")

        let typingHome = Self.switched + "\n" + """
            AXTextField value="video.example" FOCUSED
            AXButton desc="Open in New Tab, ↩"
        """
        let reading = reader.read(try RecordedWindow(typingHome).snapshot(title: "Video"))
        // What the window shows is unknown; the reader stands in the remembered Short, which the rule matches.
        #expect(reading == .present(shorts) && reader.remembered)
        #expect(policy.blockingBlock(for: shorts)?.name == "Shorts")
        let held = redirector.step(for: reading, remembered: reader.remembered)
        #expect(held == .holdBack(block) && held.outcome == .unreadable)

        // The home page itself, once the window shows it, is no rule's business.
        let home = Self.page.replacingOccurrences(of: "/shorts/1", with: "/")
        let shown = reader.read(try RecordedWindow(home).snapshot(title: "Video"))
        #expect(shown == .present("https://video.example/") && !reader.remembered)
        #expect(redirector.step(for: shown, remembered: reader.remembered) == .leave)
    }

    /// Regression (no loosening): a page read while allowance was left, then the address bar focused without
    /// navigating while the allowance runs out under the same title. Tier 2 only remembers the now-blocked
    /// page, so it doesn't redirect, but every such scan is unreadable: a bar that stays focused moves the
    /// browser to tier 4 (closed while the path rule blocks) instead of leaving the page for ever.
    @Test func allowanceRunningOutBehindAFocusedBarEndsAtTier4() throws {
        let shorts = "https://video.example/shorts/1"
        let configuration = Configuration(blocks: [
            Block(name: "Shorts", web: ["video.example/shorts"], continuousBreak: .allowance(minutes: 5, reset: .day)),
        ])
        let now = Date.now
        let page = BlockPage(base: URL(string: "http://127.0.0.1:9/blocked.html")!)
        let left = EffectivePolicy(configuration: configuration, at: now)
        guard case let .metering(period, _) = left.active.first?.state else { Issue.record("the allowance is left"); return }
        let usedUp = EffectivePolicy(configuration: configuration, at: now, usage: [period: 5 * 60])
        var reader = FocusedTabReader()
        var tiers = BrowserTiers(scriptable: false)

        // The Short, read while allowance is left: metered, not blocked.
        let read = reader.read(try RecordedWindow(Self.page).snapshot(title: "Video"))
        let metering = Redirector(pages: [page], policy: left, settle: {}).step(for: read, remembered: reader.remembered)
        #expect(read == .present(shorts) && metering == .leave)
        tiers.record(metering.outcome, for: .accessibility)
        #expect(tiers.active(accessibilityTrusted: true) == .accessibility)

        // The bar is focused and stays so while the allowance is used up: same window, same title, no URL shown.
        let blocking = Redirector(pages: [page], policy: usedUp, settle: {})
        let focused = Self.switched + "\n" + """
            AXTextField value="" FOCUSED
        """
        for scan in 1...TierTracker.unreadableLimit {
            #expect(tiers.active(accessibilityTrusted: true) == .accessibility, "scan \(scan)")
            let reading = reader.read(try RecordedWindow(focused).snapshot(title: "Video"))
            let step = blocking.step(for: reading, remembered: reader.remembered)
            #expect(reading == .present(shorts) && reader.remembered)
            guard case let .holdBack(block) = step else { Issue.record("scan \(scan) holds the remembered page back"); return }
            #expect(block.name == "Shorts" && step.outcome == .unreadable)
            tiers.record(step.outcome, for: .accessibility)
        }
        #expect(tiers.active(accessibilityTrusted: true) == .close)
        let browser = RunningProcess(pid: 42, name: "Yab", identity: AppIdentity(bundleID: "com.example.yab", path: "/Applications/Yab.app"),
                                     browser: tiers.state(accessibilityTrusted: true))
        #expect(ClosePlanner.orders(for: [browser], policy: usedUp).map(\.pid) == [42])
    }

    /// The settings window: a table and an unfocused, empty search field, no web area.
    @Test func settingsWindowIsEmpty() throws {
        let settings = """
        AXWindow/AXStandardWindow title="General"
          AXSplitGroup
            AXGroup/AXHostingView
              AXTextField value=""
              AXScrollArea
                AXTable desc="Settings pages" FOCUSED
                  AXRow/AXTableRow SELECTED
                    AXCell FOCUSED SELECTED
            AXSplitter value="180"
            AXGroup/AXHostingView
              AXScrollArea
                AXGroup
                  AXButton desc="Check Now"
        """
        #expect(try RecordedWindow(settings).read() == .absent)
        #expect(try RecordedWindow(settings).read(beside: true) == .absent)
    }

    /// The little window Yab opens for a link from another app.
    @Test func littleWindowReadsItsPage() throws {
        let little = """
        AXWindow/AXStandardWindow
          AXGroup/AXHostingView
            AXButton/AXCloseButton
            AXStaticText value="video.example"
            AXButton desc="Open, ⌘O"
            AXGroup
              AXScrollArea
                AXWebArea title="Example Domain" value="" url=https://video.example/shorts/1 FOCUSED
            AXImage
        """
        #expect(try RecordedWindow(little).read() == .present("https://video.example/shorts/1"))
    }

    /// A host that doesn't resolve (the DNS filter's own blocks) shows Chromium's error page, which is a
    /// page: the scan answers instead of counting toward tier 4.
    @Test func errorPageIsAPage() throws {
        let error = """
        AXWindow/AXStandardWindow title="blocked.example"
          AXGroup/AXHostingView
            AXGroup/AXHostingView
              AXStaticText value="Nothing answers at this address"
              AXButton desc="Try Again, ⌘R"
              AXGroup
                AXScrollArea
                  AXWebArea title="blocked.example" value="" url=chrome-error://chromewebdata/ FOCUSED
        """
        #expect(try RecordedWindow(error).read() == .present("chrome-error://chromewebdata/"))
    }

    /// Yab's scripting dictionary has the Chromium shape (`active tab`, a writable tab `URL`), so Yab
    /// is on tier 1 wherever Automation is allowed. Codes as in Yab 0.51.0; the rest is trimmed.
    @Test func yabDictionaryIsTier1() {
        let sdef = Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE dictionary SYSTEM "file://localhost/System/Library/DTDs/sdef.dtd">
        <dictionary title="Example Terminology">
          <suite name="Example Suite" code="exmp">
            <class name="window" code="cwin" plural="windows">
              <property name="active tab" code="acTa" type="tab" access="r"/>
              <element type="tab"/>
            </class>
            <class name="tab" code="tAbB" plural="tabs">
              <property name="URL" code="URL " type="text"/>
            </class>
            <class name="space" code="sPaC" plural="spaces"/>
          </suite>
        </dictionary>
        """.utf8)
        #expect(ScriptingDictionary.tabDictionary(sdef: sdef)
            == TabDictionary(access: .activeTab, windowClass: "cwin", tabClass: "tAbB", visibleTab: "acTa", url: "URL "))
    }
}
