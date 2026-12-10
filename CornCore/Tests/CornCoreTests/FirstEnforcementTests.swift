import Foundation
import Testing
@testable import CornCore

/// A browser whose tier 1 still waits (an unanswered Automation prompt after an update) is enforced and settled
/// through a tier-2 read, and only a real read settles it; the agent's browser state maps onto `FirstEnforcement`.
@Suite struct FirstEnforcementTests {
    /// One tracked browser as the agent keeps it: its tiers and whether a scan settled it.
    struct Tracked {
        var tiers = BrowserTiers(scriptable: true)
        var settled = false

        /// Applies a finished scan the way the agent does (`Agent.finished`).
        mutating func finished(_ outcome: TierTracker.Outcome?, frontRead: Bool, on tier: Tier, backup: Bool) {
            if FirstEnforcement.settles(outcome, frontRead: frontRead, backup: backup) { settled = true }
            if let outcome { tiers.record(outcome, for: tier) }
        }

        func state(trusted: Bool) -> FirstEnforcement.Browser {
            FirstEnforcement.browser(settled: settled, tiers: tiers, accessibilityTrusted: trusted)
        }
    }

    @Test func aBrowserWaitingOnItsAutomationPromptIsSettledByATier2Read() {
        var b = Tracked()
        // Tier 1 waits (consent check or first Apple Event under way): tier 2 reads it as well.
        #expect(b.tiers.active(accessibilityTrusted: true) == .appleEvents)
        #expect(b.tiers.backup(accessibilityTrusted: true) == .accessibility)
        #expect(b.state(trusted: true) == .pending)
        b.finished(.answered, frontRead: true, on: .accessibility, backup: true)
        #expect(b.state(trusted: true) == .settled)
        // Tier 1 stays the browser's tier: answering the prompt later moves it on as before.
        #expect(b.tiers.active(accessibilityTrusted: true) == .appleEvents)
        var first = FirstEnforcement()
        let enforced = first.tick(hasWebRules: true, browsers: [b.state(trusted: true)])
        #expect(enforced)
        b.finished(.answered, frontRead: true, on: .appleEvents, backup: false)
        #expect(b.tiers.appleEvents.state == .working && b.tiers.backup(accessibilityTrusted: true) == nil)
    }

    @Test func anUnreadableOrUncertainTier2ReadLeavesItPending() {
        var b = Tracked()
        // The focused window showed no URL and no proof of an empty window.
        b.finished(.unreadable, frontRead: false, on: .accessibility, backup: true)
        #expect(b.state(trusted: true) == .pending)
        // An answer that didn't read the front tab (an unexpected Accessibility error).
        b.finished(.answered, frontRead: false, on: .accessibility, backup: true)
        #expect(b.state(trusted: true) == .pending)
        // Gone or denied mid-scan: no outcome.
        b.finished(nil, frontRead: false, on: .accessibility, backup: true)
        #expect(b.state(trusted: true) == .pending)
        var first = FirstEnforcement()
        let enforced = first.tick(hasWebRules: true, browsers: [b.state(trusted: true)])
        #expect(!enforced)
        // Tier 2 stops being read once it fails for good; tier 1 still waits, so it stays pending.
        for _ in 0..<TierTracker.unreadableLimit { b.finished(.unreadable, frontRead: false, on: .accessibility, backup: true) }
        #expect(b.tiers.backup(accessibilityTrusted: true) == nil && b.state(trusted: true) == .pending)
    }

    @Test func noBackupWithoutAccessibilityOrOnceTier1HasAnswered() {
        let waiting = BrowserTiers(scriptable: true)
        #expect(waiting.backup(accessibilityTrusted: false) == nil)
        // Without a tier 1 the browser is on tier 2 (or tier 4) itself, not on a backup.
        let plain = BrowserTiers(scriptable: false)
        #expect(plain.backup(accessibilityTrusted: true) == nil)
        var denied = BrowserTiers(scriptable: true)
        denied.record(.denied, for: .appleEvents)
        #expect(denied.backup(accessibilityTrusted: true) == nil)
        var timingOut = BrowserTiers(scriptable: true)
        timingOut.record(.timedOut, for: .appleEvents)
        // One timeout is not final: tier 1 still waits, so tier 2 still reads.
        #expect(timingOut.backup(accessibilityTrusted: true) == .accessibility)
    }

    @Test func theAgentsBrowserStateMapsOntoFirstEnforcement() {
        // On the tier the browser uses, any answer settles (its tracker moves a failing browser on).
        #expect(FirstEnforcement.settles(.answered, frontRead: false, backup: false))
        #expect(FirstEnforcement.settles(.answered, frontRead: true, backup: true))
        for failed: TierTracker.Outcome? in [nil, .denied, .timedOut, .refused, .unreadable] {
            #expect(!FirstEnforcement.settles(failed, frontRead: true, backup: false))
            #expect(!FirstEnforcement.settles(failed, frontRead: true, backup: true))
        }
        // No tier reads it: tier 4.
        var closing = BrowserTiers(scriptable: false)
        #expect(FirstEnforcement.browser(settled: false, tiers: closing, accessibilityTrusted: false) == .closing)
        for _ in 0..<TierTracker.unreadableLimit { closing.record(.unreadable, for: .accessibility) }
        #expect(FirstEnforcement.browser(settled: false, tiers: closing, accessibilityTrusted: true) == .closing)
        // Waiting on tier 1, or on tier 2 without an answer yet.
        #expect(FirstEnforcement.browser(settled: false, tiers: BrowserTiers(scriptable: true), accessibilityTrusted: false) == .pending)
        #expect(FirstEnforcement.browser(settled: false, tiers: BrowserTiers(scriptable: false), accessibilityTrusted: true) == .pending)
        #expect(FirstEnforcement.browser(settled: true, tiers: BrowserTiers(scriptable: true), accessibilityTrusted: false) == .settled)
    }
}
