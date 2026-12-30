import CornCore
@testable import CornWindow
import Foundation
import Testing

/// Synthetic filters and the daemon's words about them.
enum FilterFixture {
    static let ads = ListSource(url: "https://lists.test/ads.txt", format: .domains)
    static let more = ListSource(url: "https://lists.test/more.txt", format: .hosts)

    static func filter(_ name: String, enabled: Bool = true, lock: Lock = .none, sources: [ListSource] = [ads],
                       allowlist: [String] = ["ok.test"], resolver: ResolverSettings? = nil) -> Filter {
        Filter(name: name, enabled: enabled, sources: sources, allowlist: allowlist, extraDomains: [], lock: lock, resolver: resolver)
    }

    static func state(_ filters: [(Filter, BlockStatus.LockStatus)], lists: [ListStatus] = [],
                      waiting: [ResolverStatus.Waiting] = []) -> WindowState {
        var s = WindowState()
        let report = StatusReport(at: Fixture.t0, blocks: [],
                                  filters: filters.map { FilterStatus(id: $0.0.id, name: $0.0.name, enabled: $0.0.enabled, lock: $0.1) },
                                  resolver: ResolverStatus(state: .running, waiting: waiting, lists: lists), agentReported: true)
        s.refreshed(status: .reply(.status(report)),
                    snapshot: .reply(.snapshot(DaemonState(configuration: Configuration(blocks: [], filters: filters.map(\.0))))),
                    monotonic: 100)
        return s
    }
}

@Suite struct FilterRowTests {
    @Test func rowsShowListsLocksAndWhatTheirControlsDo() {
        let open = FilterFixture.filter("Open", sources: [FilterFixture.ads, FilterFixture.more])
        let locked = FilterFixture.filter("Locked", lock: .delay(minutes: 15))
        let unlocked = FilterFixture.filter("Unlocked", lock: .delay(minutes: 15))
        let protection = Filter.protection
        let fetched = Fixture.t0.addingTimeInterval(-3600)
        let state = FilterFixture.state([(open, .none), (locked, .locked), (unlocked, .unlocked(until: nil, untilLockedAgain: true)),
                                         (protection, .permanent)],
                                        lists: [ListStatus(source: FilterFixture.ads, fetchedAt: fetched, entries: 1234),
                                                ListStatus(source: FilterFixture.more, attemptedAt: fetched, error: "HTTP 404")],
                                        waiting: [ResolverStatus.Waiting(filter: "Open", at: Fixture.t0.addingTimeInterval(600))])
        let rows = state.filterRows(now: Fixture.t0, calendar: Fixture.utc)
        #expect(rows.map(\.name) == ["Open", "Locked", "Unlocked", protection.name])
        #expect(rows[0].summary == "2 lists · 1 allowed · lock: none")
        #expect(rows[0].lists.map(\.label) == ["lists.test/ads.txt", "lists.test/more.txt"])
        #expect(rows[0].lists[0].text.hasPrefix("1,234 entries · refreshed ") && !rows[0].lists[0].failed)
        #expect(rows[0].lists[1].text == "no copy yet · last attempt failed: HTTP 404" && rows[0].lists[1].failed)
        #expect(rows[0].waiting?.hasPrefix("Loosening change applies at ") == true)
        #expect(rows[0].switchable && rows[0].lockAction == nil && rows[0].state == "on" && rows[0].lock == "no lock")
        #expect(!rows[1].switchable && rows[1].lockAction == .unlock && rows[1].lock == "locked")
        #expect(rows[2].switchable && rows[2].lockAction == .lockAgain)
        // The Protection filter: never switchable, never unlockable, says why.
        #expect(!rows[3].switchable && rows[3].lockAction == nil && rows[3].alwaysLocked == FilterText.alwaysLocked)
        #expect(rows[3].lock == "always locked" && rows[1].alwaysLocked == nil)
        #expect(rows[1].switchRequest(false) == .setFilterEnabled(filter: locked.id.uuidString, enabled: false))
        #expect(rows[2].lockAgainRequest == .lockFilter(filter: unlocked.id.uuidString))
        #expect(rows[1].lists[0].text == "1,234 entries · refreshed " + fetched.formatted(date: .abbreviated, time: .shortened))
    }

    @Test func filterRefusalsOfferAnUnlockUnderTheFilterListOnly() {
        let locked = FilterFixture.filter("Ads", lock: .delay(minutes: 15))
        var state = FilterFixture.state([(locked, .locked), (Filter.protection, .permanent)])
        state.answered(.reply(.refused("Ads is locked")), target: .filter(locked.id))
        #expect(state.filterNotice == Notice(text: "Refused: Ads is locked", isError: true, refused: .filter(locked.id)))
        #expect(state.filterUnlockOffer == .filter(locked.id) && state.notice == nil && state.unlockOffer == nil)
        // The Protection filter can't be unlocked: no offer.
        state.answered(.reply(.refused("Protection stays locked")), target: .filter(Filter.protection.id))
        #expect(state.filterUnlockOffer == nil)
        state.listsRefreshed(.reply(.done("refreshing 2 lists")))
        #expect(state.filterNotice == Notice(text: "refreshing 2 lists", isError: false))
        #expect(state.subject(.filter(locked.id)) == LockSubject(name: "Ads", lock: .delay(minutes: 15), lockWindow: nil, status: .locked))
        #expect(state.subject(.filter(UUID())) == nil)
    }

    @Test func sectionsAreReachedByCtrlAndANumber() {
        #expect(WindowSection.allCases.map(\.shortcut) == ["<Control>1", "<Control>2", "<Control>3"])
        #expect(WindowSection.allCases.map(\.page) == ["blocks", "filters", "statistics"])
        #expect(WindowSection.filters.newTitle == "New Filter" && WindowSection.statistics.newTitle == nil)
    }

    @Test func theFilterTextsAreTheMacOSOnes() {
        var f = FilterFixture.filter("X", sources: [], allowlist: [])
        f.extraDomains = ["a.test"]
        #expect(FilterText.summary(f) == "0 lists · 1 extra domain · lock: none")
        #expect(FilterText.summary(Filter.protection).contains("SafeSearch on"))
        #expect(FilterText.label(ListSource(url: "https://host.test/", format: .domains)) == "host.test")
        #expect(FilterText.label(ListSource(url: "not a url", format: .domains)) == "not a url")
    }
}

@Suite struct FilterEditorSessionTests {
    @Test func aNewFilterIsBuiltFromTheFormAndSaved() {
        var editor = FilterEditorSession()
        let state = FilterFixture.state([])
        #expect(editor.title == "New Filter" && editor.saveTitle == "Create" && !editor.showsDelete)
        #expect(!editor.canSave(state) && editor.saveRequest == nil)
        editor.draft.name = "Social"
        var url = SourceInput()
        url.typed("ftp://nope")
        url.add(to: &editor.draft)
        #expect(url.problem != nil && url.url == "ftp://nope")
        url.typed("https://lists.test/social.txt")
        #expect(url.problem == nil)
        url.add(to: &editor.draft)
        #expect(url.url == "" && editor.draft.sources.map(\.url) == ["https://lists.test/social.txt"])
        var extra = DomainInput()
        extra.typed("bad domain\nsocial.test")
        extra.add(to: &editor.draft, allowlist: false)
        #expect(editor.draft.extraDomains == ["social.test"] && extra.problems == ["“bad domain” is not a domain"] && extra.text != "")
        #expect(editor.asksBeforeClosing(typed: []))
        #expect(editor.canSave(state))
        guard case let .saveFilter(f)? = editor.saveRequest else { Issue.record("no save"); return }
        #expect(f.name == "Social" && f.extraDomains == ["social.test"])
    }

    @Test func aLockedFilterOffersOnlyStricterEdits() {
        let saved = FilterFixture.filter("Ads", lock: .delay(minutes: 15), sources: [FilterFixture.ads, FilterFixture.more])
        let state = FilterFixture.state([(saved, .locked)])
        var editor = FilterEditorSession(editing: saved)
        #expect(editor.banner(state) == .locked && editor.addingAllowlistLocked(state))
        // Tighter: add a list or an extra domain, remove an allowed domain, switch on, a longer delay.
        #expect(editor.offers(state) { $0.sources.append(ListSource(url: "https://x.test/l", format: .domains)) })
        #expect(editor.offersRemoving(domain: "ok.test", allowlist: true, state))
        #expect(editor.offersLock(state) { $0.delayMinutes = "30" })
        // Looser: remove a list, switch off, a shorter delay, no lock.
        #expect(!editor.offersRemoving(FilterFixture.ads, state))
        #expect(!editor.offers(state) { $0.enabled = false })
        #expect(!editor.offersLock(state) { $0.delayMinutes = "5" })
        #expect(!editor.offersLock(state) { $0.kind = .none })
        // On and locked: no Delete.
        #expect(!editor.canDelete(state))
        // A loosening the form let through (typed) is flagged and blocks Save.
        editor.draft.lock.delayMinutes = "5"
        #expect(editor.loosened(state) == [.lock] && !editor.canSave(state))
        editor.draft.lock.delayMinutes = "15"
        editor.draft.allowlist = []
        #expect(editor.loosened(state).isEmpty && editor.canSave(state))
        // Unlocked: everything is offered, with "Lock again".
        let open = FilterFixture.state([(saved, .unlocked(until: nil, untilLockedAgain: true))])
        #expect(editor.banner(open) == .unlocked && editor.offersRemoving(FilterFixture.ads, open) && editor.canDelete(open))
        #expect(editor.lockAgainRequest == .lockFilter(filter: saved.id.uuidString))
    }

    @Test func theProtectionFilterIsAlwaysLockedAndCantBeDeletedOrUnlocked() {
        let state = FilterFixture.state([(Filter.protection, .permanent)])
        var editor = FilterEditorSession(editing: Filter.protection)
        #expect(editor.banner(state) == .always && !editor.showsDelete && !editor.canDelete(state))
        let closes = editor.answered(.reply(.refused("Protection stays locked; this change loosens it")), to: .save)
        #expect(!closes && !editor.refused && editor.daemonError == "Refused: Protection stays locked; this change loosens it")
    }

    @Test func answersCloseOrKeepTheEditorLikeTheBlockEditor() {
        let saved = FilterFixture.filter("Ads", lock: .delay(minutes: 15))
        let state = FilterFixture.state([(saved, .locked)])
        var editor = FilterEditorSession(editing: saved)
        editor.busy = true
        #expect(!editor.editable && !editor.canSave(state))
        let refused = editor.answered(.reply(.refused("Ads is locked")), to: .save)
        #expect(!refused)
        #expect(editor.refused && !editor.busy && editor.daemonError == "Refused: Ads is locked")
        let gone = editor.answered(.unreachable("gone"), to: .delete)
        #expect(!gone && !editor.refused)
        let again = editor.answered(.reply(.done("locked again")), to: .lockAgain)
        #expect(!again && editor.daemonError == nil)
        let saved2 = editor.answered(.reply(.done("saved filter Ads")), to: .save)
        #expect(saved2)
        #expect(editor.deleteRequest == .deleteFilter(saved.id.uuidString))
        // Deleted elsewhere: the editor says so.
        #expect(editor.vanished(FilterFixture.state([])) && !editor.vanished(state))
        #expect(!editor.asksBeforeClosing(typed: [" \n"]) && editor.asksBeforeClosing(typed: ["x.test"]))
    }
}

@Suite struct NotBrowsersSessionTests {
    let reader = DesktopApp(id: "org.example.Reader.desktop", name: "Reader", icon: nil, executable: "/opt/reader/reader-bin")

    @Test func anAppChosenIsStoredAsWhatTheAgentAndDaemonMatch() {
        let entry = NotBrowsersSession.entry(for: reader)
        #expect(entry == "/opt/reader/reader-bin")
        // The agent and the daemon match a process by its real executable path, whatever desktop ID they found.
        #expect(LinuxBrowsers.listed(executable: reader.executable, desktopID: nil, notBrowsers: [entry]))
        #expect(LinuxBrowsers.listed(executable: reader.executable, desktopID: "other.desktop", notBrowsers: [entry]))
        #expect(NotBrowsersSession.offered([reader], listed: [entry]).isEmpty)
        #expect(NotBrowsersSession.offered([reader], listed: ["org.example.Reader"]).isEmpty)
        #expect(NotBrowsersSession.offered([reader], listed: ["other"]) == [reader])
        #expect(NotBrowsersSession.appName("reader-bin", apps: [reader]) == "Reader")
        #expect(NotBrowsersSession.appName("nothing", apps: [reader]) == nil)
    }

    @Test func typedEntriesAreSentAndTheAnswerShown() {
        var s = NotBrowsersSession()
        #expect(s.addRequest == nil)
        s.typed = "  reader-bin \n"
        #expect(s.addRequest == .addNotBrowser("reader-bin"))
        s.answered(.reply(.refused("a block is locked")), typedEntry: true)
        #expect(s.answer == Notice(text: "Refused: a block is locked", isError: true) && s.typed != "")
        s.answered(.reply(.done("reader-bin is marked as not a browser")), typedEntry: true)
        #expect(s.typed == "" && s.answer?.isError == false)
        #expect(NotBrowsersSession.removeRequest("x") == .removeNotBrowser("x"))
        var state = WindowState()
        state.configuration.notBrowsers = ["a", "b"]
        #expect(NotBrowsersSession.entries(state) == ["a", "b"])
    }
}
