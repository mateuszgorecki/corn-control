import Foundation

/// Runtime lock state of one block, stored apart from its configuration.
/// The `observed` stamps are in the daemon's observed time (`TrustedClock.observed`): a wait counts only
/// time the daemon saw pass, so neither a clock change nor time the machine was off shortens it.
public struct LockState: Codable, Hashable, Sendable {
    public var unlockRequestedAt: Date?
    /// Observed time when the unlock was requested.
    public var unlockRequestedObserved: TimeInterval?
    /// The text the user has to type for a random-text lock.
    public var challenge: String?
    /// Unlocked with no end: the block can be loosened until it is locked again (owner decision D181).
    public var unlocked: Bool
    /// The end of an unlock window from an older daemon; `tick` turns one still running into `unlocked`.
    public var unlockedUntil: Date?
    /// ...and its end in observed time, whichever ended first.
    public var unlockedUntilObserved: TimeInterval?

    public init(unlockRequestedAt: Date? = nil, unlockRequestedObserved: TimeInterval? = nil, challenge: String? = nil,
                unlocked: Bool = false, unlockedUntil: Date? = nil, unlockedUntilObserved: TimeInterval? = nil) {
        self.unlockRequestedAt = unlockRequestedAt
        self.unlockRequestedObserved = unlockRequestedObserved
        self.challenge = challenge
        self.unlocked = unlocked
        self.unlockedUntil = unlockedUntil
        self.unlockedUntilObserved = unlockedUntilObserved
    }

    /// State saved before `unlocked` existed decodes as not unlocked (an old window still counts, see `isUnlocked`).
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            unlockRequestedAt: try c.decodeIfPresent(Date.self, forKey: .unlockRequestedAt),
            unlockRequestedObserved: try c.decodeIfPresent(TimeInterval.self, forKey: .unlockRequestedObserved),
            challenge: try c.decodeIfPresent(String.self, forKey: .challenge),
            unlocked: try c.decodeIfPresent(Bool.self, forKey: .unlocked) ?? false,
            unlockedUntil: try c.decodeIfPresent(Date.self, forKey: .unlockedUntil),
            unlockedUntilObserved: try c.decodeIfPresent(TimeInterval.self, forKey: .unlockedUntilObserved))
    }

    /// Whether the block is unlocked at `now` and observed time `observed`: unlocked with no end, or an old
    /// window with both deadlines still ahead.
    func isUnlocked(at now: Date, observed: TimeInterval?) -> Bool {
        unlocked || oldWindowRuns(at: now, observed: observed)
    }

    func oldWindowRuns(at now: Date, observed: TimeInterval?) -> Bool {
        guard let until = unlockedUntil, now < until else { return false }
        guard let observed, let end = unlockedUntilObserved else { return true }
        return observed < end
    }
}

/// What the user has to do after asking to unlock.
public enum UnlockChallenge: Hashable, Sendable {
    case none
    case typeText(String, hidden: Bool, clearOnError: Bool)
    case wait(until: Date)
}

public enum UnlockError: Error, Hashable, Sendable {
    /// The lock window forbids unlocking now.
    case lockWindow
    /// The item can never be unlocked (the Protection filter).
    case permanent
    /// `submit` without a pending random-text challenge.
    case noChallenge
    case wrongText
}

public enum ChangeDecision: Hashable, Sendable {
    case allowed
    /// The change loosens a locked block.
    case needsUnlock
}

/// Something the lock rules guard: a block or a filter.
public protocol Lockable: Sendable {
    var id: UUID { get }
    var name: String { get }
    var lock: Lock { get }
    var lockWindow: LockWindow? { get }
    /// Never unlockable: loosening is always refused.
    var alwaysLocked: Bool { get }
    /// Switched on: a disabled item blocks nothing.
    var enabled: Bool { get }
}

extension Block: Lockable {
    public var alwaysLocked: Bool { false }
}

extension Filter: Lockable {
    public var alwaysLocked: Bool { resolver != nil }
}

/// Lock state machine. Pure: time and randomness are passed in.
public struct LockEngine: Sendable {
    public var clock: WeekClock
    /// The daemon's observed time now (`TrustedClock.observed`), set with every reading; `nil` when not
    /// tracked (then waits and unlocks count dates only).
    public var observed: TimeInterval?

    public init(clock: WeekClock = WeekClock(), observed: TimeInterval? = nil) {
        self.clock = clock
        self.observed = observed
    }

    /// Unlocks with no end: the block stays loosenable until `lockAgain` (owner decision D181).
    func unlock(_ state: inout LockState) {
        state = LockState(unlocked: true)
    }

    /// Whether a delay of `seconds` requested in `state` has run out, by date and by observed time.
    func delayElapsed(_ seconds: TimeInterval, state: LockState, at now: Date) -> Bool {
        guard let requested = state.unlockRequestedAt, now >= requested.addingTimeInterval(seconds) else { return false }
        guard let observed else { return true }
        guard let start = state.unlockRequestedObserved else { return false }
        return observed - start >= seconds
    }

    /// Whether loosening changes need an unlock right now.
    public func isLocked(_ block: some Lockable, state: LockState, at now: Date) -> Bool {
        if block.alwaysLocked { return true }
        if block.lock == .none && block.lockWindow == nil { return false }
        if state.isUnlocked(at: now, observed: observed) { return false }
        if block.lock == .none, let w = block.lockWindow { return !windowAllowsUnlock(w, at: now) }
        return true
    }

    /// Whether the window lets an unlock start at `now`. With reboot holds on `clock`, a window that forbade
    /// unlocking when the machine went down still forbids while the hold's held time hasn't left it.
    public func windowAllowsUnlock(_ w: LockWindow, at now: Date) -> Bool {
        guard Self.allows(w, minuteOfWeek: clock.minuteOfWeek(now)) else { return false }
        return !clock.holds.contains { hold in
            hold.held(at: now).map { forbidsThroughout(w, from: hold.since, to: $0) } ?? false
        }
    }

    static func allows(_ w: LockWindow, minuteOfWeek m: Int) -> Bool {
        let day = m / minutesPerDay, minute = m % minutesPerDay
        let inside = w.days.contains(day) && (w.startMinute <= w.endMinute
            ? (minute >= w.startMinute && minute < w.endMinute)
            : (minute >= w.startMinute || minute < w.endMinute))
        switch w.kind {
        case .lockedDuring: return !inside
        case .unlockableOnlyDuring: return inside
        }
    }

    /// Whether the window forbids unlocking at every minute from `start` to `end` (local minutes of the week,
    /// stepped one absolute minute at a time).
    func forbidsThroughout(_ w: LockWindow, from start: Date, to end: Date) -> Bool {
        let minutes = Int((end.timeIntervalSinceReferenceDate / 60).rounded(.down) - (start.timeIntervalSinceReferenceDate / 60).rounded(.down))
        guard minutes < minutesPerWeek else { return false }
        let first = clock.minuteOfWeek(start)
        return (0...minutes).allSatisfy { !Self.allows(w, minuteOfWeek: (first + $0) % minutesPerWeek) }
    }

    /// Starts an unlock. For a delay lock, calling it again keeps the original request time.
    public func requestUnlock<R: RandomNumberGenerator>(
        _ block: some Lockable, state: inout LockState, at now: Date, rng: inout R
    ) throws(UnlockError) -> UnlockChallenge {
        if block.alwaysLocked { throw .permanent }
        if let w = block.lockWindow, !windowAllowsUnlock(w, at: now) { throw .lockWindow }
        switch block.lock {
        case .none:
            unlock(&state)
            return .none
        case let .delay(minutes):
            let requested = state.unlockRequestedAt ?? now
            state.unlockRequestedAt = requested
            if state.unlockRequestedObserved == nil { state.unlockRequestedObserved = observed }
            return .wait(until: requested.addingTimeInterval(TimeInterval(minutes * 60)))
        case let .randomText(length, kind, hidden, clearOnError):
            let text = RandomText.make(length: length, kind: kind, rng: &rng)
            state.challenge = text
            state.unlockRequestedAt = now
            state.unlockRequestedObserved = observed
            return .typeText(text, hidden: hidden, clearOnError: clearOnError)
        }
    }

    public func requestUnlock(_ block: some Lockable, state: inout LockState, at now: Date) throws(UnlockError) -> UnlockChallenge {
        var rng = SystemRandomNumberGenerator()
        return try requestUnlock(block, state: &state, at: now, rng: &rng)
    }

    /// Checks typed text against the pending random-text challenge.
    public func submit(_ text: String, for block: some Lockable, state: inout LockState, at now: Date) throws(UnlockError) {
        if block.alwaysLocked { throw .permanent }
        guard let challenge = state.challenge else { throw .noChallenge }
        if let w = block.lockWindow, !windowAllowsUnlock(w, at: now) { throw .lockWindow }
        guard text == challenge else { throw .wrongText }
        state.challenge = nil
        unlock(&state)
    }

    /// Advances time-based locks. Call periodically; returns true when the block just became unlocked.
    /// A delay requested before observed time was tracked starts counting observed time now. An unlock window
    /// saved by an older daemon becomes an unlock with no end while it still runs, and is dropped once over.
    @discardableResult
    public func tick(_ block: some Lockable, state: inout LockState, at now: Date) -> Bool {
        if state.unlockedUntil != nil || state.unlockedUntilObserved != nil {
            if state.oldWindowRuns(at: now, observed: observed) { state.unlocked = true }
            state.unlockedUntil = nil
            state.unlockedUntilObserved = nil
        }
        guard case let .delay(minutes) = block.lock, state.unlockRequestedAt != nil else { return false }
        if state.unlockRequestedObserved == nil, observed != nil { state.unlockRequestedObserved = observed }
        guard delayElapsed(TimeInterval(minutes * 60), state: state, at: now) else { return false }
        if let w = block.lockWindow, !windowAllowsUnlock(w, at: now) { return false }
        unlock(&state)
        return true
    }

    /// Locks again: ends an unlock or cancels a pending request, so the block's configured lock holds again.
    /// Always allowed, since it only tightens.
    public func lockAgain(_ state: inout LockState) {
        state = LockState()
    }

    /// Tightening is always allowed; loosening a locked block needs an unlock.
    public func authorize(from old: Block, to new: Block, state: LockState, at now: Date) -> ChangeDecision {
        if !isLocked(old, state: state, at: now) { return .allowed }
        return ChangeClassifier.isTightening(from: old, to: new) ? .allowed : .needsUnlock
    }

    /// Tightening a filter is always allowed; loosening a locked one needs an unlock.
    public func authorize(from old: Filter, to new: Filter, state: LockState, at now: Date) -> ChangeDecision {
        if !isLocked(old, state: state, at: now) { return .allowed }
        return ChangeClassifier.isTightening(from: old, to: new) ? .allowed : .needsUnlock
    }

    /// Deleting an enabled block is loosening; deleting a disabled one is not (it blocks nothing),
    /// except for an always-locked item.
    public func authorizeDeletion(of block: some Lockable, state: LockState, at now: Date) -> ChangeDecision {
        if !block.enabled && !block.alwaysLocked { return .allowed }
        return isLocked(block, state: state, at: now) ? .needsUnlock : .allowed
    }
}

/// Decides whether an edit makes a block at least as strict as before.
public enum ChangeClassifier {
    public static func isTightening(from old: Block, to new: Block) -> Bool {
        loosenedParts(from: old, to: new).isEmpty
    }

    /// The parts of the block an edit loosens; empty when the edit is tightening.
    public static func loosenedParts(from old: Block, to new: Block) -> Set<BlockPart> {
        var parts = Set<BlockPart>()
        if old.enabled && !new.enabled { parts.insert(.enabled) }
        if !Set(new.web).isSuperset(of: old.web) { parts.insert(.sites) }
        if !Set(new.exceptions).isSubset(of: old.exceptions) { parts.insert(.exceptions) }
        if !Set(new.apps).isSuperset(of: old.apps) { parts.insert(.apps) }
        if !lockAtLeastAsStrong(new.lock, old.lock) || !lockWindowAtLeastAsStrict(new.lockWindow, old.lockWindow) {
            parts.insert(.lock)
        }
        // A disabled block blocked nothing, any schedule is stricter.
        if old.enabled && !scheduleAtLeastAsStrict(old: old, new: new) { parts.insert(.schedule) }
        return parts
    }

    /// Adding a "locked during" window is stricter; any other window change is not.
    static func lockWindowAtLeastAsStrict(_ new: LockWindow?, _ old: LockWindow?) -> Bool {
        new == old || (old == nil && new?.kind == .lockedDuring)
    }

    static func lockAtLeastAsStrong(_ new: Lock, _ old: Lock) -> Bool {
        switch (old, new) {
        case (.none, _): return true
        case let (.delay(a), .delay(b)): return b >= a
        case let (.randomText(l1, k1, h1, c1), .randomText(l2, k2, h2, c2)):
            let kindOK = k1 == k2 || k2 == .words
            return kindOK && l2 >= l1 && (h2 || !h1) && (c2 || !c1)
        default: return false
        }
    }

    /// Every minute the old block covered is still covered, with an allowance no more generous: no more
    /// minutes, and a period that started no later (a later start, from a split segment or a shorter reset,
    /// would forget use the old period still counts).
    static func scheduleAtLeastAsStrict(old: Block, new: Block) -> Bool {
        // An unchanged schedule compares equal minute by minute (if it lies in the week); skip the walk.
        if old.mode == new.mode && old.segments == new.segments && old.continuousBreak == new.continuousBreak {
            return old.mode == .continuous || old.segments.allSatisfy(\.isInWeek)
        }
        // A schedule outside the week can't be compared: never call it stricter.
        guard let oldRules = minuteRules(old), let newRules = minuteRules(new) else { return false }
        for m in 0..<minutesPerWeek {
            guard let o = oldRules[m] else { continue }
            guard let n = newRules[m] else { return false }
            if !ruleAtLeastAsStrict(n, o) { return false }
        }
        return true
    }

    static func ruleAtLeastAsStrict(_ new: MinuteRule, _ old: MinuteRule) -> Bool {
        switch (old.rule, new.rule) {
        case (_, .none): return true
        case (.none, .allowance): return false
        case let (.allowance(a, _), .allowance(b, _)): return b <= a && new.periodAge >= old.periodAge
        }
    }

    /// The break rule in force at one minute of the week, and how many minutes earlier its allowance
    /// period started (0 for no allowance).
    struct MinuteRule: Equatable {
        var rule: Break
        var periodAge: Int
    }

    /// The rule at each minute of the week, `nil` entries outside the schedule; `nil` when a segment lies
    /// outside the week.
    static func minuteRules(_ b: Block) -> [MinuteRule?]? {
        func age(_ rule: Break, minute m: Int, intoSegment k: Int?) -> Int {
            guard case let .allowance(_, reset) = rule else { return 0 }
            switch reset {
            case .segment: return k ?? m % minutesPerDay  // a continuous block's segment is the day
            case .day: return m % minutesPerDay
            case .week: return m
            }
        }
        if b.mode == .continuous {
            return (0..<minutesPerWeek).map { MinuteRule(rule: b.continuousBreak, periodAge: age(b.continuousBreak, minute: $0, intoSegment: nil)) }
        }
        guard b.segments.allSatisfy(\.isInWeek) else { return nil }
        var map = [MinuteRule?](repeating: nil, count: minutesPerWeek)
        for s in b.segments {
            var m = s.start
            // The first segment covering a minute wins, as in `Block.activation`.
            for k in 0..<s.duration {
                if map[m] == nil { map[m] = MinuteRule(rule: s.breakRule, periodAge: age(s.breakRule, minute: m, intoSegment: k)) }
                m = (m + 1) % minutesPerWeek
            }
        }
        return map
    }
}

/// Random text for unlock challenges.
public enum RandomText {
    static let characters = Array("abcdefghijkmnopqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789")
    static let words = """
        able acid aged also area army away baby back ball band bank base bath bear beat been beer bell belt best bill bird \
        blow blue boat body bomb bond bone book boom born boss both bowl bulk burn bush busy call calm came camp card care \
        cart case cash cast cell chat chip city club coal coat code cold come cook cool cope copy core cost crew crop dark \
        data date dawn days dead deal dean dear debt deep deny desk dial diet disc disk does done door dose down draw drew \
        drop drug dual duke dust duty each earn ease east easy edge else even ever exit face fact fail fair fall farm fast \
        fate fear feed feel feet fell felt file fill film find fine fire firm fish five flat flow food foot ford form fort \
        four free from fuel full fund gain game gate gave gear gene gift girl give glad goal goes gold golf gone good gray \
        grew grey grow gulf hair half hall hand hang hard harm hate have head hear heat held hell help here hero high hill \
        hire hold hole holy home hope host hour huge hung hunt hurt idea inch into iron item jack jane jean john join jump \
        jury just keen keep kent kept kick kind king knee knew know lack lady laid lake land lane last late lead left less \
        life lift like line link list live load loan lock logo long look lord lose loss lost love luck made mail main make \
        male many mark mass matt meal mean meat meet menu mere mike mile milk mill mind mine miss mode mood moon more most \
        move much must name navy near neck need news next nice nick nine none nose note okay once only onto open oral over
        """.split(whereSeparator: \.isWhitespace).map(String.init)

    public static func make<R: RandomNumberGenerator>(length: Int, kind: TextKind, rng: inout R) -> String {
        let n = max(1, length)
        switch kind {
        case .characters:
            return String((0..<n).map { _ in characters.randomElement(using: &rng)! })
        case .words:
            return (0..<n).map { _ in words.randomElement(using: &rng)! }.joined(separator: " ")
        }
    }
}
