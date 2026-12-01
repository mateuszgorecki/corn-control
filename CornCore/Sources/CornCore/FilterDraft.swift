import Foundation

/// A filter as the app's editor holds it, turned into a `Filter` on save. It only checks the form; whether
/// a change is allowed is the daemon's decision. Resolver settings are carried over unchanged.
public struct FilterDraft: Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var enabled: Bool
    public var sources: [ListSource]
    public var allowlist: [String]
    public var extraDomains: [String]
    public var lock: LockDraft
    public let resolver: ResolverSettings?

    public init(_ f: Filter) {
        id = f.id
        name = f.name
        enabled = f.enabled
        sources = f.sources
        allowlist = f.allowlist
        extraDomains = f.extraDomains
        lock = LockDraft(f.lock, window: f.lockWindow)
        resolver = f.resolver
    }

    /// A new, empty filter.
    public init() { self.init(Filter(name: "")) }

    /// The filter carries resolver settings (the Protection filter): it can never be unlocked.
    public var isProtection: Bool { resolver != nil }

    /// Adds the domains of `text` (one per line, in resolver form) that aren't there yet to the allowlist or
    /// the extra domains; returns the problems of the rest.
    public mutating func addDomains(_ text: String, toAllowlist: Bool) -> [String] {
        var problems: [String] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let raw = line.trimmingCharacters(in: .whitespaces)
            if raw.isEmpty { continue }
            guard let domain = DomainName.normalize(raw) else {
                problems.append("“\(raw)” is not a domain")
                continue
            }
            if toAllowlist {
                if !allowlist.contains(domain) { allowlist.append(domain) }
            } else if !extraDomains.contains(domain) {
                extraDomains.append(domain)
            }
        }
        return problems
    }

    /// Adds one list source; returns why it can't be added, or `nil`.
    public mutating func addSource(_ url: String, format: ListFormat) -> String? {
        let source = ListSource(url: url.trimmingCharacters(in: .whitespacesAndNewlines), format: format)
        if let problem = source.problem { return problem }
        if !sources.contains(source) { sources.append(source) }
        return nil
    }

    /// What has to be fixed before the filter can be saved; empty when `filter` is non-nil.
    public var problems: [String] { build().problems }

    /// The filter, or `nil` while `problems` isn't empty.
    public var filter: Filter? {
        let (filter, problems) = build()
        return problems.isEmpty ? filter : nil
    }

    private func build() -> (filter: Filter, problems: [String]) {
        var problems: [String] = []
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let (lock, lockWindow) = self.lock.build(&problems)
        let filter = Filter(id: id, name: trimmed, enabled: enabled, sources: sources, allowlist: allowlist,
                            extraDomains: extraDomains, lock: lock, lockWindow: lockWindow, resolver: resolver)
        if let p = filter.problem { problems.insert(p, at: 0) }
        return (filter, problems)
    }
}
