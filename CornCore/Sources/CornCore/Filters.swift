import Foundation

/// A subscribed DNS layer: list sources, the user's allowlist and extra domains, a lock and a switch.
/// Filters are enforced by the resolver only and have no schedule.
public struct Filter: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var enabled: Bool
    public var sources: [ListSource]
    /// Domains (with their subdomains) taken out of this filter's lists.
    public var allowlist: [String]
    /// Domains (with their subdomains) this filter blocks on top of its lists.
    public var extraDomains: [String]
    public var lock: Lock
    public var lockWindow: LockWindow?
    /// Upstream and SafeSearch for the resolver. Only the built-in Protection filter has them, and a filter
    /// with them can never be unlocked.
    public var resolver: ResolverSettings?

    public init(
        id: UUID = UUID(), name: String, enabled: Bool = true, sources: [ListSource] = [],
        allowlist: [String] = [], extraDomains: [String] = [], lock: Lock = .none, lockWindow: LockWindow? = nil,
        resolver: ResolverSettings? = nil
    ) {
        self.id = id
        self.name = name
        self.enabled = enabled
        self.sources = sources
        self.allowlist = allowlist
        self.extraDomains = extraDomains
        self.lock = lock
        self.lockWindow = lockWindow
        self.resolver = resolver
    }

    enum CodingKeys: String, CodingKey {
        case id, name, enabled, sources, allowlist, extraDomains, lock, lockWindow, resolver
    }

    /// Missing parts mean their defaults, so a hand-written filter needs only an ID and a name.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        sources = try c.decodeIfPresent([ListSource].self, forKey: .sources) ?? []
        allowlist = try c.decodeIfPresent([String].self, forKey: .allowlist) ?? []
        extraDomains = try c.decodeIfPresent([String].self, forKey: .extraDomains) ?? []
        lock = try c.decodeIfPresent(Lock.self, forKey: .lock) ?? .none
        lockWindow = try c.decodeIfPresent(LockWindow.self, forKey: .lockWindow)
        resolver = try c.decodeIfPresent(ResolverSettings.self, forKey: .resolver)
    }
}

/// One downloadable list.
public struct ListSource: Codable, Hashable, Sendable {
    public var url: String
    public var format: ListFormat

    public init(url: String, format: ListFormat) {
        self.url = url
        self.format = format
    }

    /// Why this source can't be fetched, or `nil`.
    public var problem: String? {
        guard let u = URL(string: url), let scheme = u.scheme?.lowercased(), scheme == "https" || scheme == "http",
              u.host?.isEmpty == false
        else { return "“\(url)” is not an http(s) address" }
        return nil
    }
}

/// What the Protection filter tells the resolver besides blocking names.
public struct ResolverSettings: Codable, Hashable, Sendable {
    /// dnscrypt-proxy resolver name of the filtering upstream.
    public var upstream: String
    /// Plain-DNS addresses used only to bootstrap the encrypted upstream.
    public var bootstrap: [String]
    /// Rewrites search engines to their SafeSearch hosts.
    public var safeSearch: Bool

    public init(upstream: String, bootstrap: [String], safeSearch: Bool) {
        self.upstream = upstream
        self.bootstrap = bootstrap
        self.safeSearch = safeSearch
    }
}

extension Filter {
    /// Built-in filters: the ones a fresh production store starts with.
    public static var presets: [Filter] { [adult, adsAndTrackers, malware, protection] }

    public static let adultID = UUID(uuidString: "C0C00000-0000-4000-8000-000000000001")!
    public static let adsID = UUID(uuidString: "C0C00000-0000-4000-8000-000000000002")!
    public static let malwareID = UUID(uuidString: "C0C00000-0000-4000-8000-000000000003")!
    public static let protectionID = UUID(uuidString: "C0C00000-0000-4000-8000-000000000004")!

    static let hagezi = "https://raw.githubusercontent.com/hagezi/dns-blocklists/main/wildcard/"

    public static var adult: Filter {
        Filter(id: adultID, name: "Adult", sources: [
            ListSource(url: hagezi + "nsfw-onlydomains.txt", format: .domains),
            ListSource(url: "https://raw.githubusercontent.com/StevenBlack/hosts/master/alternates/porn/hosts", format: .hosts),
        ])
    }

    public static var adsAndTrackers: Filter {
        Filter(id: adsID, name: "Ads & trackers", enabled: false,
               sources: [ListSource(url: hagezi + "pro-onlydomains.txt", format: .domains)])
    }

    public static var malware: Filter {
        Filter(id: malwareID, name: "Malware", enabled: false,
               sources: [ListSource(url: hagezi + "tif-onlydomains.txt", format: .domains)])
    }

    /// Resolver settings and bypass blocking: encrypted DNS servers, the canary domains that make browsers
    /// switch off their own DNS-over-HTTPS and the system relay, the filtering upstream and SafeSearch.
    public static var protection: Filter {
        Filter(
            id: protectionID, name: "Protection",
            sources: [ListSource(url: hagezi + "doh-onlydomains.txt", format: .domains)],
            extraDomains: ["use-application-dns.net", "mask.icloud.com", "mask-h2.icloud.com"],
            resolver: ResolverSettings(upstream: "cleanbrowsing-adult", bootstrap: ["185.228.168.10", "185.228.169.11"],
                                       safeSearch: true)
        )
    }

    /// The built-in filters `configuration` lacks: all of them for a store without filters, else the
    /// Protection filter if none holds resolver settings (it can't be deleted, so it was never installed).
    /// `switchedOn` false adds every one of them switched off (Linux: a start never changes DNS by itself).
    public static func missingPresets(in configuration: Configuration, switchedOn: Bool = true) -> [Filter] {
        let missing: [Filter]
        if configuration.filters.isEmpty {
            missing = presets
        } else if !configuration.filters.contains(where: { $0.resolver != nil || $0.id == protectionID }) {
            missing = [protection]
        } else {
            missing = []
        }
        return switchedOn ? missing : missing.map { var f = $0; f.enabled = false; return f }
    }

    /// Why this filter can't be saved, or `nil`.
    public var problem: String? {
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "a filter needs a name" }
        for s in sources {
            if let problem = s.problem { return "\(name): \(problem)" }
        }
        for d in allowlist + extraDomains where DomainName.normalize(d) == nil {
            return "\(name): “\(d)” is not a domain"
        }
        if let problem = resolver?.problem { return "\(name): \(problem)" }
        return nil
    }
}

extension ChangeClassifier {
    /// Switching on, adding sources or extra domains, removing allowlist entries and a stronger lock tighten
    /// a filter; anything else loosens it.
    public static func isTightening(from old: Filter, to new: Filter) -> Bool {
        if old.enabled && !new.enabled { return false }
        if !Set(new.sources).isSuperset(of: old.sources) { return false }
        if !Set(new.extraDomains).isSuperset(of: old.extraDomains) { return false }
        if !Set(new.allowlist).isSubset(of: old.allowlist) { return false }
        if !lockAtLeastAsStrong(new.lock, old.lock) { return false }
        if !lockWindowAtLeastAsStrict(new.lockWindow, old.lockWindow) { return false }
        return new.resolver == old.resolver
    }
}
