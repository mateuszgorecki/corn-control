import Foundation

/// The daemon's decisions without the system: applies requests to `DaemonState` through the lock rules
/// and advances time-based locks. Time and randomness are passed in.
public struct DaemonController: Sendable {
    public private(set) var state: DaemonState
    public var engine: LockEngine

    public init(state: DaemonState = DaemonState(), engine: LockEngine = LockEngine()) {
        self.state = state
        self.engine = engine
    }

    public var clock: WeekClock { engine.clock }

    /// The effective policy at `now`, with the stored usage ledger.
    public func policy(at now: Date) -> EffectivePolicy {
        EffectivePolicy(configuration: state.configuration, at: now, usage: state.usage, clock: clock)
    }

    /// Advances delay locks and expires unlocks; drops lock state of blocks that no longer exist.
    /// Returns whether the state changed.
    @discardableResult
    public mutating func tick(at now: Date) -> Bool {
        let before = state.locks
        var locks: [UUID: LockState] = [:]
        for block in state.configuration.blocks {
            var s = state.lockState(block.id)
            engine.tick(block, state: &s, at: now)
            if s != LockState() { locks[block.id] = s }
        }
        state.locks = locks
        return locks != before
    }

    public func status(at now: Date) -> StatusReport {
        let active = Dictionary(policy(at: now).active.map { ($0.block.id, $0) }, uniquingKeysWith: { a, _ in a })
        let blocks = state.configuration.blocks.map { b in
            let activity: BlockStatus.Activity
            if !b.enabled {
                activity = .disabled
            } else if let a = active[b.id] {
                switch a.state {
                case .blocking: activity = .blocking
                case let .metering(_, remaining): activity = .metering(remaining: remaining)
                }
            } else {
                activity = .inactive
            }
            return BlockStatus(id: b.id, name: b.name, activity: activity, lock: lockStatus(b, at: now))
        }
        return StatusReport(at: now, blocks: blocks)
    }

    func lockStatus(_ b: Block, at now: Date) -> BlockStatus.LockStatus {
        if b.lock == .none && b.lockWindow == nil { return .none }
        let s = state.lockState(b.id)
        if !engine.isLocked(b, state: s, at: now) { return .unlocked(until: s.unlockedUntil) }
        if s.challenge != nil { return .challenge }
        if case let .delay(minutes) = b.lock, let requested = s.unlockRequestedAt {
            return .waiting(until: requested.addingTimeInterval(TimeInterval(minutes * 60)))
        }
        return .locked
    }

    public mutating func handle(_ request: DaemonRequest, at now: Date) -> DaemonReply {
        var rng = SystemRandomNumberGenerator()
        return handle(request, at: now, rng: &rng)
    }

    /// Applies one request. Locks are advanced to `now` first, so an elapsed delay counts at once.
    public mutating func handle<R: RandomNumberGenerator>(_ request: DaemonRequest, at now: Date, rng: inout R) -> DaemonReply {
        tick(at: now)
        switch request {
        case .status:
            return .status(status(at: now))
        case .snapshot:
            return .snapshot(state)
        case let .addSite(ref, rule):
            let rule = rule.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rule.isEmpty else { return .failed("empty rule") }
            return edit(ref, at: now) { b in
                if b.web.contains(WebRule(rule)) { return "\(b.name) already has \(rule)" }
                b.web.append(WebRule(rule))
                return "added \(rule) to \(b.name)"
            }
        case let .removeSite(ref, rule):
            let rule = rule.trimmingCharacters(in: .whitespacesAndNewlines)
            return edit(ref, at: now) { b in
                guard b.web.contains(WebRule(rule)) else { return nil }
                b.web.removeAll { $0 == WebRule(rule) }
                return "removed \(rule) from \(b.name)"
            } missing: { "\($0.name) has no site \(rule)" }
        case let .setEnabled(ref, enabled):
            return edit(ref, at: now) { b in
                if b.enabled == enabled { return "\(b.name) is already \(enabled ? "enabled" : "disabled")" }
                b.enabled = enabled
                return "\(enabled ? "enabled" : "disabled") \(b.name)"
            }
        case let .unlock(ref, text):
            return unlock(ref, text: text, at: now, rng: &rng)
        case let .importConfiguration(new):
            return importConfiguration(new, at: now)
        }
    }

    // MARK: - Requests

    enum Lookup {
        case found(Int)
        case failed(DaemonReply)
    }

    /// Finds a block by UUID or case-insensitive name.
    func find(_ ref: String) -> Lookup {
        let blocks = state.configuration.blocks
        if let id = UUID(uuidString: ref), let i = blocks.firstIndex(where: { $0.id == id }) { return .found(i) }
        let hits = blocks.indices.filter { blocks[$0].name.caseInsensitiveCompare(ref) == .orderedSame }
        switch hits.count {
        case 1: return .found(hits[0])
        case 0: return .failed(.failed("no block named \(ref)"))
        default: return .failed(.failed("more than one block is named \(ref); use its ID"))
        }
    }

    /// Applies `change` to one block if the lock rules allow it. `change` returns the message,
    /// or `nil` when the request doesn't apply (then `missing` gives the error).
    mutating func edit(
        _ ref: String, at now: Date,
        _ change: (inout Block) -> String?,
        missing: (Block) -> String = { "nothing to change in \($0.name)" }
    ) -> DaemonReply {
        let i: Int
        switch find(ref) {
        case let .found(index): i = index
        case let .failed(reply): return reply
        }
        let old = state.configuration.blocks[i]
        var new = old
        guard let message = change(&new) else { return .failed(missing(old)) }
        if new == old { return .done(message) }
        switch engine.authorize(from: old, to: new, state: state.lockState(old.id), at: now) {
        case .allowed:
            state.configuration.blocks[i] = new
            return .done(message)
        case .needsUnlock:
            return .refused("\(old.name) is locked and this change loosens it; run `cornctl unlock \(old.name)` first")
        }
    }

    mutating func unlock<R: RandomNumberGenerator>(_ ref: String, text: String?, at now: Date, rng: inout R) -> DaemonReply {
        let i: Int
        switch find(ref) {
        case let .found(index): i = index
        case let .failed(reply): return reply
        }
        let block = state.configuration.blocks[i]
        if block.lock == .none && block.lockWindow == nil { return .done("\(block.name) has no lock") }
        var s = state.lockState(block.id)
        defer { state.locks[block.id] = s == LockState() ? nil : s }
        do {
            if let text {
                try engine.submit(text, for: block, state: &s, at: now)
                return .done("\(block.name) unlocked until \(Self.time(s.unlockedUntil))")
            }
            if !engine.isLocked(block, state: s, at: now) {
                return .done("\(block.name) is already unlocked" + (s.unlockedUntil.map { " until \(Self.time($0))" } ?? ""))
            }
            switch try engine.requestUnlock(block, state: &s, at: now, rng: &rng) {
            case .none:
                return .done("\(block.name) unlocked until \(Self.time(s.unlockedUntil))")
            case let .wait(until):
                if engine.tick(block, state: &s, at: now) {
                    return .done("\(block.name) unlocked until \(Self.time(s.unlockedUntil))")
                }
                return .done("unlock requested; \(block.name) can be loosened from \(Self.time(until))")
            case let .typeText(challenge, _, _):
                return .challenge(block: block.name, text: challenge)
            }
        } catch {
            switch error {
            case .lockWindow: return .refused("\(block.name) can't be unlocked at this time (lock window)")
            case .noChallenge: return .failed("no challenge pending for \(block.name); run `cornctl unlock \(block.name)` first")
            case .wrongText: return .refused("wrong text for \(block.name)")
            }
        }
    }

    /// Replaces the configuration if no locked block gets looser or disappears.
    mutating func importConfiguration(_ new: Configuration, at now: Date) -> DaemonReply {
        let ids = new.blocks.map(\.id)
        guard Set(ids).count == ids.count else { return .failed("the imported configuration repeats a block ID") }
        var blocked: [String] = []
        for old in state.configuration.blocks {
            let lock = state.lockState(old.id)
            let decision = new.blocks.first(where: { $0.id == old.id }).map {
                engine.authorize(from: old, to: $0, state: lock, at: now)
            } ?? engine.authorizeDeletion(of: old, state: lock, at: now)
            if decision == .needsUnlock { blocked.append(old.name) }
        }
        guard blocked.isEmpty else {
            return .refused("the import loosens locked blocks: \(blocked.joined(separator: ", ")); unlock them first")
        }
        state.configuration = new
        let kept = Set(ids)
        state.locks = state.locks.filter { kept.contains($0.key) }
        return .done("imported \(new.blocks.count) block\(new.blocks.count == 1 ? "" : "s")")
    }

    static func time(_ date: Date?) -> String {
        guard let date else { return "now" }
        return date.formatted(date: .omitted, time: .shortened)
    }
}
