import Foundation

/// Seconds of use already counted per allowance period.
public typealias UsageLedger = [AllowancePeriod: TimeInterval]

/// One block in force right now.
public struct ActiveBlock: Hashable, Sendable {
    public enum State: Hashable, Sendable {
        /// Rules block.
        case blocking
        /// Allowance left: rules count time instead of blocking.
        case metering(period: AllowancePeriod, remaining: TimeInterval)
    }

    public var block: Block
    public var state: State

    public var isBlocking: Bool { state == .blocking }
}

/// What the agent and daemon enforce at one moment.
public struct EffectivePolicy: Sendable {
    /// The configuration this policy was worked out from, so a reader never pairs it with another one.
    public let configuration: Configuration
    public var at: Date
    public var active: [ActiveBlock]

    /// `allowancesSuspended` makes every allowance count as used up (the daemon fails closed while the agent
    /// sends no usage reports).
    public init(configuration: Configuration, at date: Date, usage: UsageLedger = [:], allowancesSuspended: Bool = false,
                clock: WeekClock = WeekClock()) {
        self.configuration = configuration
        at = date
        active = configuration.blocks.compactMap { block in
            guard block.activation(at: date, clock: clock) != nil else { return nil }
            // With reboot holds a block may be in more than one period: the one with least left counts.
            let periods = block.allowancePeriods(at: date, clock: clock).reversed().map { p in
                (period: p.period, remaining: TimeInterval(p.minutes * 60) - (usage[p.period] ?? 0))
            }
            if !allowancesSuspended, let (period, remaining) = periods.min(by: { $0.remaining < $1.remaining }) {
                // Less than the meter's one-second resolution left counts as used up.
                if remaining >= 1 { return ActiveBlock(block: block, state: .metering(period: period, remaining: remaining)) }
            }
            return ActiveBlock(block: block, state: .blocking)
        }
    }

    /// Active blocks whose rules catch the URL (blocking or metering).
    public func blocks(catching url: String) -> [ActiveBlock] {
        guard let u = NormalizedURL(url) else { return [] }
        return active.filter { !$0.block.web.isEmpty && $0.block.catches(u) }
    }

    public func isBlocked(url: String) -> Bool {
        blocks(catching: url).contains { $0.isBlocking }
    }

    public func blocks(catching app: AppIdentity) -> [ActiveBlock] {
        active.filter { $0.block.apps.contains { $0.matches(app) } }
    }

    public func isBlocked(app: AppIdentity) -> Bool {
        blocks(catching: app).contains { $0.isBlocking }
    }

    /// Whether any blocking rule needs to see paths or exceptions, so browsers the agent can't read must be closed.
    public var needsURLVisibility: Bool { urlVisibilityBlock != nil }

    /// The first blocking block with a path rule or an exception (DNS can't enforce it), if any.
    public var urlVisibilityBlock: Block? {
        active.first { a in
            a.isBlocking && (a.block.web.contains { !$0.domainOnly } || !a.block.exceptions.isEmpty)
        }?.block
    }

    /// Domains that can safely be blocked in DNS: domain-only rules of blocking blocks with no exception
    /// that could let through any URL on that domain (DNS can't see paths). An exception on the domain, a
    /// subdomain or a parent domain, and any wildcard exception that might reach it (`*/ok`), keep it out.
    public var dnsDomains: Set<String> {
        var out = Set<String>()
        for a in active where a.isBlocking {
            let exceptionHosts = a.block.exceptions.map { DomainName.comparable($0.hostPattern) }
            for rule in a.block.web {
                guard let d = rule.domain else { continue }
                let name = DomainName.comparable(d)
                if exceptionHosts.contains(where: { DomainName.mayOverlap($0, name) }) { continue }
                out.insert(d)
            }
        }
        return out
    }
}
