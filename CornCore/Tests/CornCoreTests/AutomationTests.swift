import Foundation
import Testing
@testable import CornCore

@Suite struct AutomationTests {
    @Test func statusesMapToConsent() {
        #expect(AutomationConsent(status: 0) == .allowed)
        #expect(AutomationConsent(status: -1743) == .denied)
        #expect(AutomationConsent(status: -1744) == .notAsked)
        #expect(AutomationConsent(status: -600) == .notRunning)
        #expect(AutomationConsent(status: -1712) == .failed(-1712))
        #expect(AutomationConsent.notAsked.label == "not asked")
        #expect(AutomationConsent.failed(-50).label == "unknown (error -50)")
    }

    @Test func theFirstEventAsksOncePerBrowser() {
        var requests = AutomationRequests()
        #expect(requests.firstContact("com.example.web", consent: .notAsked) == .send)
        // A second process of the same browser, the prompt still unanswered: tier 1 isn't tried again.
        #expect(requests.firstContact("com.example.web", consent: .notAsked) == .skip("Automation asked once already and not answered"))
        // Another browser asks for itself.
        #expect(requests.firstContact("com.example.other", consent: .notAsked) == .send)
        #expect(requests.asked == ["com.example.web", "com.example.other"])
    }

    @Test func deniedIsNeverSentAndAllowedAlwaysIs() {
        var requests = AutomationRequests()
        #expect(requests.firstContact("com.example.web", consent: .denied) == .skip("Automation denied"))
        #expect(requests.firstContact("com.example.web", consent: .allowed) == .send)
        #expect(requests.firstContact("com.example.web", consent: .allowed) == .send)
        // Unknown answers leave it to the event, as before the check existed.
        #expect(requests.firstContact("com.example.web", consent: .notRunning) == .send)
        #expect(requests.firstContact("com.example.web", consent: .failed(-50)) == .send)
        #expect(requests.asked.isEmpty)
    }

    @Test func tierOneIsRetriedOnlyWhenConsentBecomesAllowed() {
        #expect(AutomationRequests.retry(last: .denied, now: .allowed))
        #expect(AutomationRequests.retry(last: .notAsked, now: .allowed))
        // Allowed all along: tier 1 failed for another reason, so no retry (and no loop).
        #expect(!AutomationRequests.retry(last: .allowed, now: .allowed))
        #expect(!AutomationRequests.retry(last: .denied, now: .denied))
        #expect(!AutomationRequests.retry(last: nil, now: .allowed))
    }

    @Test func retryStartsTierOneOverAndKeepsTierTwo() {
        var tiers = BrowserTiers(scriptable: true)
        tiers.record(.denied, for: .appleEvents)
        tiers.record(.timedOut, for: .accessibility)
        #expect(tiers.active(accessibilityTrusted: true) == .accessibility)
        tiers.retryAppleEvents()
        #expect(tiers.appleEvents.state == .pending)
        #expect(tiers.appleEvents.firstContact)
        #expect(tiers.accessibility.timeouts == 1)
        #expect(tiers.active(accessibilityTrusted: true) == .appleEvents)
    }

    @Test func rowsActAndNameTheSettingsEntry() {
        let allowed = AutomationRow(bundleID: "com.example.web", name: "Web", pid: 1, consent: .allowed)
        #expect(allowed.action == .none)
        #expect(allowed.hint == nil)
        let notAsked = AutomationRow(bundleID: "com.example.web", name: "Web", pid: 1, consent: .notAsked)
        #expect(notAsked.action == .ask)
        let denied = AutomationRow(bundleID: "com.example.web", name: "Web", pid: 1, consent: .denied)
        #expect(denied.action == .openSettings)
        #expect(denied.hint?.contains("open CornControl and switch on Web") == true)
        #expect(AutomationRow(bundleID: "x", name: "X", pid: 1, consent: .failed(-50)).action == .openSettings)
        #expect(AutomationRow(bundleID: "x", name: "X", pid: 1, consent: .notRunning).action == .none)
        #expect(AutomationSettings.url.absoluteString == "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")
    }

    @Test func rowsListEachBrowserOnceByNameWithoutNotBrowsers() {
        let running: [(bundleID: String, name: String, pid: Int32)] = [
            ("com.example.zeta", "Zeta", 30),
            ("com.example.alpha", "alpha", 10),
            ("com.example.alpha", "alpha", 11),
            ("com.example.player", "Player", 20),
        ]
        var asked: [Int32] = []
        let rows = AutomationRow.rows(running: running, notBrowsers: ["COM.EXAMPLE.PLAYER"]) { pid in
            asked.append(pid)
            return pid == 30 ? .denied : .allowed
        }
        #expect(rows.map(\.name) == ["alpha", "Zeta"])
        #expect(rows.map(\.pid) == [10, 30])
        #expect(rows.map(\.consent) == [.allowed, .denied])
        #expect(asked.sorted() == [10, 30])
    }
}
