import Foundation
import Testing
@testable import CornCore

/// Deterministic RNG for challenge text.
struct SeededRNG: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

@Suite struct LockTests {
    let engine = LockEngine(clock: warsaw, unlockedDuration: 15 * 60)

    @Test func noLockIsNeverLocked() {
        #expect(!engine.isLocked(Block(name: "x"), state: LockState(), at: .now))
    }

    @Test func delayLock() throws {
        let b = Block(name: "x", lock: .delay(minutes: 60))
        var s = LockState()
        let t0 = local(2026, 12, 1, 18, 0)
        #expect(engine.isLocked(b, state: s, at: t0))
        let c = try engine.requestUnlock(b, state: &s, at: t0)
        #expect(c == .wait(until: t0.addingTimeInterval(3600)))
        // Asking again doesn't restart the countdown.
        _ = try engine.requestUnlock(b, state: &s, at: t0.addingTimeInterval(1800))
        #expect(s.unlockRequestedAt == t0)
        #expect(!engine.tick(b, state: &s, at: t0.addingTimeInterval(3599)))
        #expect(engine.tick(b, state: &s, at: t0.addingTimeInterval(3600)))
        #expect(!engine.isLocked(b, state: s, at: t0.addingTimeInterval(3601)))
        // Relocks after the unlocked period.
        engine.tick(b, state: &s, at: t0.addingTimeInterval(3600 + 15 * 60))
        #expect(engine.isLocked(b, state: s, at: t0.addingTimeInterval(3600 + 15 * 60)))
    }

    @Test func randomTextLock() throws {
        let b = Block(name: "x", lock: .randomText(length: 12, kind: .characters, hidden: true, clearOnError: true))
        var s = LockState()
        var rng = SeededRNG(state: 1)
        let t = local(2026, 12, 1, 18, 0)
        guard case let .typeText(text, hidden, clear) = try engine.requestUnlock(b, state: &s, at: t, rng: &rng) else {
            Issue.record("expected text challenge"); return
        }
        #expect(text.count == 12 && hidden && clear)
        #expect(throws: UnlockError.wrongText) { try engine.submit("nope", for: b, state: &s, at: t) }
        try engine.submit(text, for: b, state: &s, at: t)
        #expect(!engine.isLocked(b, state: s, at: t))
        #expect(throws: UnlockError.noChallenge) { try engine.submit(text, for: b, state: &s, at: t) }
    }

    @Test func randomWords() {
        var rng = SeededRNG(state: 7)
        let text = RandomText.make(length: 5, kind: .words, rng: &rng)
        #expect(text.split(separator: " ").count == 5)
    }

    @Test func lockWindowBlocksUnlocking() {
        var b = Block(name: "x", lock: .delay(minutes: 1))
        b.lockWindow = LockWindow(kind: .lockedDuring, startMinute: 9 * 60, endMinute: 17 * 60)
        var s = LockState()
        #expect(throws: UnlockError.lockWindow) { try engine.requestUnlock(b, state: &s, at: local(2026, 12, 1, 10, 0)) }
        #expect(throws: Never.self) { try engine.requestUnlock(b, state: &s, at: local(2026, 12, 1, 18, 0)) }

        var only = Block(name: "y")
        only.lockWindow = LockWindow(kind: .unlockableOnlyDuring, startMinute: 20 * 60, endMinute: 21 * 60, days: [5])  // Sat
        #expect(engine.isLocked(only, state: LockState(), at: local(2026, 12, 5, 19, 0)))
        #expect(!engine.isLocked(only, state: LockState(), at: local(2026, 12, 5, 20, 30)))
        #expect(engine.isLocked(only, state: LockState(), at: local(2026, 12, 6, 20, 30)))
    }

    @Test func tighteningIsAllowedWhileLocked() {
        let old = Block(name: "x", mode: .scheduled, web: ["a.com"], exceptions: ["a.com/ok"],
                        segments: [Segment(day: 0, startMinute: 600, endMinute: 900, breakRule: .allowance(minutes: 10, reset: .day))],
                        lock: .delay(minutes: 60))
        let t = local(2026, 12, 1, 12, 0)
        func decide(_ change: (inout Block) -> Void) -> ChangeDecision {
            var n = old
            change(&n)
            return engine.authorize(from: old, to: n, state: LockState(), at: t)
        }
        #expect(decide { $0.web.append("b.com") } == .allowed)
        #expect(decide { $0.exceptions = [] } == .allowed)
        #expect(decide { $0.segments[0].end = 1000 } == .allowed)
        #expect(decide { $0.segments[0].breakRule = .none } == .allowed)
        #expect(decide { $0.segments[0].breakRule = .allowance(minutes: 5, reset: .day) } == .allowed)
        #expect(decide { $0.mode = .continuous } == .allowed)
        #expect(decide { $0.lock = .delay(minutes: 120) } == .allowed)
        #expect(decide { $0.name = "renamed" } == .allowed)

        #expect(decide { $0.web = [] } == .needsUnlock)
        #expect(decide { $0.exceptions.append("a.com/more") } == .needsUnlock)
        #expect(decide { $0.segments[0].end = 800 } == .needsUnlock)
        #expect(decide { $0.segments[0].breakRule = .allowance(minutes: 20, reset: .day) } == .needsUnlock)
        #expect(decide { $0.segments[0].breakRule = .allowance(minutes: 10, reset: .segment) } == .needsUnlock)
        #expect(decide { $0.enabled = false } == .needsUnlock)
        #expect(decide { $0.lock = .delay(minutes: 30) } == .needsUnlock)
        #expect(decide { $0.lock = .none } == .needsUnlock)
        #expect(engine.authorizeDeletion(of: old, state: LockState(), at: t) == .needsUnlock)
    }

    /// A disabled block blocks nothing, so deleting it loosens nothing, whatever its lock.
    @Test func deletingDisabledLockedItemsIsAllowed() {
        let t = local(2026, 12, 1, 12, 0)
        var window = Block(name: "w", web: ["a.com"])
        window.lockWindow = LockWindow(kind: .lockedDuring, startMinute: 9 * 60, endMinute: 17 * 60)
        let locks: [Block] = [
            Block(name: "d", web: ["a.com"], lock: .delay(minutes: 30)),
            Block(name: "r", web: ["a.com"], lock: .randomText(length: 8, kind: .characters, hidden: false, clearOnError: false)),
            window,
        ]
        for var b in locks {
            #expect(engine.isLocked(b, state: LockState(), at: t))
            #expect(engine.authorizeDeletion(of: b, state: LockState(), at: t) == .needsUnlock)
            b.enabled = false
            #expect(engine.authorizeDeletion(of: b, state: LockState(), at: t) == .allowed)
        }
        let filter = Filter(name: "f", enabled: false, extraDomains: ["a.com"], lock: .delay(minutes: 30))
        #expect(engine.authorizeDeletion(of: filter, state: LockState(), at: t) == .allowed)
        var protection = Filter.protection
        protection.enabled = false
        #expect(engine.authorizeDeletion(of: protection, state: LockState(), at: t) == .needsUnlock)
    }

    @Test func unlockedBlockAcceptsAnything() {
        let old = Block(name: "x", web: ["a.com"], lock: .delay(minutes: 1))
        var n = old
        n.web = []
        let t = local(2026, 12, 1, 12, 0)
        let s = LockState(unlockedUntil: t.addingTimeInterval(60))
        #expect(engine.authorize(from: old, to: n, state: s, at: t) == .allowed)
    }
}
