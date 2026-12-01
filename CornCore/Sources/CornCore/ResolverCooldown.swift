import Foundation

/// The filters the resolver enforces, which lag behind the configured ones for loosening: a change that
/// blocks less (switching a filter off, deleting it, allowlisting, dropping a list or an extra domain,
/// changing the resolver settings) applies only once it has waited `cooldown`; anything that blocks more
/// applies at once. While a loosening change waits, its tightening parts already apply.
public struct ResolverCooldown: Codable, Hashable, Sendable {
    /// How long a loosening change waits in production.
    public static let standard: TimeInterval = 30 * 60

    /// What the resolver enforces now; `nil` before the first update.
    public private(set) var enforced: [Filter]?
    /// Loosening changes waiting, per filter ID.
    public private(set) var pending: [UUID: Pending]

    public struct Pending: Codable, Hashable, Sendable {
        /// When the wait started.
        public var since: Date
        /// The daemon's observed time when it started (`TrustedClock.observed`); `nil` if not tracked.
        public var observedSince: TimeInterval?
        /// What the filter will block once it applies (`nil`: nothing).
        public var target: Effect?
    }

    /// What a filter makes the resolver do; `nil` stands for a filter that is off or gone.
    public struct Effect: Codable, Hashable, Sendable {
        public var sources: Set<ListSource>
        public var extraDomains: Set<String>
        public var allowlist: Set<String>
        public var resolver: ResolverSettings?

        init?(_ f: Filter?) {
            guard let f, f.enabled else { return nil }
            sources = Set(f.sources)
            extraDomains = Set(f.extraDomains)
            allowlist = Set(f.allowlist)
            resolver = f.resolver
        }

        /// What blocks everything either blocks: both lists, both extra domains, only shared allowlist
        /// entries, the enforced resolver settings unless there were none.
        static func meet(_ enforced: Effect?, _ wanted: Effect?) -> Effect? {
            guard var e = enforced else { return wanted }
            guard let w = wanted else { return e }
            e.sources.formUnion(w.sources)
            e.extraDomains.formUnion(w.extraDomains)
            e.allowlist.formIntersection(w.allowlist)
            if e.resolver == nil { e.resolver = w.resolver }
            return e
        }

        /// Whether `x` blocks at least what `y` blocks (other resolver settings never count as stricter).
        static func atLeastAsStrict(_ x: Effect?, _ y: Effect?) -> Bool {
            guard let y else { return true }
            guard let x else { return false }
            return x.sources.isSuperset(of: y.sources) && x.extraDomains.isSuperset(of: y.extraDomains)
                && x.allowlist.isSubset(of: y.allowlist) && (y.resolver == nil || x.resolver == y.resolver)
        }
    }

    public init() {
        pending = [:]
    }

    /// Moves toward `desired` at `now`; returns whether `enforced` or `pending` changed. With `observed`
    /// (the daemon's observed time), a wait ends only once `cooldown` has passed both by date and in
    /// observed time, so neither a clock change nor time the machine was off shortens it.
    @discardableResult
    public mutating func update(desired: [Filter], at now: Date, observed: TimeInterval? = nil, cooldown: TimeInterval) -> Bool {
        let before = self
        guard let current = enforced else {
            enforced = desired
            return true
        }
        let old = Dictionary(current.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var next: [Filter] = []
        var waiting: [UUID: Pending] = [:]
        let gone = current.filter { f in !desired.contains { $0.id == f.id } }
        // Filters still configured, in their order, then deleted ones still waiting.
        let items: [(id: UUID, wanted: Filter?)] = desired.map { ($0.id, $0) } + gone.map { ($0.id, nil) }
        for (id, wanted) in items {
            let have = old[id]
            let e = Effect(have), w = Effect(wanted)
            if Effect.atLeastAsStrict(w, e) {
                if let wanted { next.append(wanted) }
                continue
            }
            var since = now, observedSince = observed
            if let p = pending[id], Effect.atLeastAsStrict(w, p.target) {
                since = p.since
                // A wait from before observed time was tracked starts counting it now.
                observedSince = p.observedSince ?? observed
            }
            let observedDone = observed.map { o in observedSince.map { o - $0 >= cooldown } ?? false } ?? true
            if now.timeIntervalSince(since) >= cooldown && observedDone {
                if let wanted { next.append(wanted) }
                continue
            }
            waiting[id] = Pending(since: since, observedSince: observedSince, target: w)
            next.append(Self.filter(Effect.meet(e, w), like: wanted ?? have!, enforced: have))
        }
        enforced = next
        pending = waiting
        return self != before
    }

    /// When each waiting change applies.
    public func appliesAt(cooldown: TimeInterval) -> [UUID: Date] {
        pending.mapValues { $0.since.addingTimeInterval(cooldown) }
    }

    /// `base` (identity, name and lock) blocking what `effect` blocks, lists and domains in a stable order.
    static func filter(_ effect: Effect?, like base: Filter, enforced: Filter?) -> Filter {
        var f = base
        guard let effect else {
            f.enabled = false
            return f
        }
        let older = enforced ?? base
        f.enabled = true
        f.sources = ordered(effect.sources, base.sources + older.sources)
        f.extraDomains = ordered(effect.extraDomains, base.extraDomains + older.extraDomains)
        f.allowlist = ordered(effect.allowlist, base.allowlist + older.allowlist)
        f.resolver = effect.resolver
        return f
    }

    static func ordered<T: Hashable>(_ set: Set<T>, _ order: [T]) -> [T] {
        var seen = Set<T>()
        return order.filter { set.contains($0) && seen.insert($0).inserted }
    }
}
