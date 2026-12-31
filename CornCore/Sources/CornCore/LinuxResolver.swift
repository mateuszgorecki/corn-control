import Foundation

// The Linux side of the daemon's resolver, as plain text in and out: the nftables table, the systemd-resolved and
// NetworkManager drop-ins, `/etc/resolv.conf` and what the tools print. `corn-controld`'s
// `LinuxResolverSystem` runs the commands; `ResolverGuard` decides when.

extension ResolverNames {
    /// The resolver's systemd unit (shipped as `Linux/corn-control-dns.service`) and the nftables table (`inet`).
    public static let linux = ResolverNames(label: "corn-control-dns.service", anchor: "corn_control")
}

extension ResolverPaths {
    /// The distribution's dnscrypt-proxy (a package dependency): the daemon downloads no binary on Linux.
    public static let linuxBinary = URL(fileURLWithPath: "/usr/bin/dnscrypt-proxy")
    /// The resolver unit's `CacheDirectory`, where dnscrypt-proxy keeps the public resolver list (the store is root
    /// only and read-only to the resolver).
    public static let linuxResolverCache = URL(fileURLWithPath: "/var/cache/corn-control-dns/public-resolvers.md")

    /// The Linux layout: the files in `<store>/resolver` as on macOS, the nftables rules in `corn_control.nft`,
    /// the distribution's binary, and the cache in the unit's cache folder. There is no job file: the unit is shipped.
    public static func linux(store: URL, names: ResolverNames = .linux) -> ResolverPaths {
        var p = ResolverPaths(store: store, names: names)
        p.platform = .linux
        p.binary = linuxBinary
        p.anchorRules = p.directory.appendingPathComponent("\(names.anchor).nft")
        p.resolverCache = linuxResolverCache
        return p
    }
}

/// The nftables table the daemon loads: the macOS pf anchor's rules in a table of its own, on the output hook.
public enum NFTable {
    /// The comment on the rule that refuses DNS around the resolver; a table without it is not (fully) ours.
    public static let marker = "corn-control: DNS only through the local resolver"

    /// Plain DNS (53) and DoT (853) may only reach the bootstrap addresses; everything else on those ports leaving
    /// through anything but loopback is refused, and so are well-known DoH/DoT servers. The file replaces the table
    /// in one transaction (`nft -f`): the first two lines make sure there is one to delete.
    public static func render(table: String, bootstrap: [String]) -> String {
        let v4 = bootstrap.filter { IPAddress.family($0) == .v4 }
        let v6 = bootstrap.filter { IPAddress.family($0) == .v6 }
        let doh4 = PFAnchor.publicResolvers.filter { IPAddress.family($0) == .v4 }
        let doh6 = PFAnchor.publicResolvers.filter { IPAddress.family($0) == .v6 }
        func set(_ name: String, _ type: String, _ elements: [String]) -> String {
            let body = elements.isEmpty ? "" : "\n\t\telements = { \(elements.joined(separator: ", ")) }"
            return "\tset \(name) {\n\t\ttype \(type)\(body)\n\t}\n"
        }
        return """
            # Managed by corn-controld; edits are overwritten. Replaces the table inet \(table) as a whole.
            table inet \(table)
            delete table inet \(table)
            table inet \(table) {
            \(set("dns_ok4", "ipv4_addr", v4))\(set("dns_ok6", "ipv6_addr", v6))\(set("doh4", "ipv4_addr", doh4))\(set("doh6", "ipv6_addr", doh6))\tchain output {
            \t\ttype filter hook output priority filter; policy accept;
            \t\tip daddr @dns_ok4 meta l4proto { tcp, udp } th dport { 53, 853 } accept
            \t\tip6 daddr @dns_ok6 meta l4proto { tcp, udp } th dport { 53, 853 } accept
            \t\toifname != "lo" meta l4proto { tcp, udp } th dport { 53, 853 } reject comment "\(marker)"
            \t\tip daddr @doh4 meta l4proto { tcp, udp } th dport { 443, 853 } reject
            \t\tip6 daddr @doh6 meta l4proto { tcp, udp } th dport { 443, 853 } reject
            \t}
            }

            """
    }

    /// Whether `nft list table inet TABLE` output shows the table with its refusing rule (a flushed chain or an
    /// emptied table doesn't).
    public static func isComplete(_ listing: String) -> Bool {
        listing.contains("hook output") && listing.contains("comment \"\(marker)\"")
    }

    /// Whether a failed `nft list table` says the table doesn't exist (ENOENT); any other failure (nft missing, no
    /// permission, a broken netlink socket) tells nothing about the table.
    public static func saysAbsent(_ failedListing: String) -> Bool {
        failedListing.contains("No such file or directory")
    }
}

/// The configuration drop-ins, recognised by their first line, and reading `/etc/resolv.conf`.
public enum LinuxDNSFiles {
    public static let header = "# Managed by corn-controld; removed when DNS protection is off."
    /// Named to come last, so its settings win over the user's own drop-ins.
    public static let dropInName = "zz-corn-control.conf"

    /// systemd-resolved: only the local resolver, for every domain, no fallback, and no DoT or DNSSEC it can't do.
    /// The empty assignments reset what earlier files added to the lists.
    public static let resolved = """
        \(header)
        [Resolve]
        DNS=
        DNS=127.0.0.1
        Domains=
        Domains=~.
        FallbackDNS=
        DNSOverTLS=no
        DNSSEC=no

        """

    /// NetworkManager: connections and VPNs keep their DNS servers to themselves.
    public static let networkManager = """
        \(header)
        [main]
        dns=none
        systemd-resolved=false

        """

    /// Whether `contents` is a file the daemon wrote.
    public static func isOurs(_ contents: String) -> Bool {
        contents.hasPrefix(header + "\n")
    }

    /// The `nameserver` addresses of a resolv.conf, in order.
    public static func nameservers(_ resolvConf: String) -> [String] {
        resolvConf.split(whereSeparator: \.isNewline).compactMap { line -> String? in
            let f = line.split(whereSeparator: \.isWhitespace)
            return f.count >= 2 && f[0] == "nameserver" ? String(f[1]) : nil
        }
    }

    /// The servers programs ask with this resolv.conf: its `nameserver` addresses, or 127.0.0.1 where it names none
    /// (glibc's default; also an empty file in the middle of being rewritten in place, or a missing one).
    public static func serversAsked(_ resolvConf: String) -> [String] {
        let servers = nameservers(resolvConf)
        return servers.isEmpty ? ["127.0.0.1"] : servers
    }

    /// Whether every server programs ask with this resolv.conf is a loopback address (systemd-resolved's stub, or
    /// ours): then they ask a local resolver.
    public static func onlyLoopback(_ resolvConf: String) -> Bool {
        serversAsked(resolvConf).allSatisfy { $0.hasPrefix("127.") || $0 == "::1" }
    }
}

/// A link's own DNS in systemd-resolved: what the daemon clears while it pins system DNS and gives back afterwards.
public struct LinkDNS: Codable, Hashable, Sendable {
    public var index: Int
    public var name: String
    /// As `resolvectl dns` prints them (`ADDRESS[:PORT][%IFNAME][#NAME]`), which `resolvectl dns LINK …` takes back.
    public var servers: [String]
    public var domains: [String]
    /// `nil` where `resolvectl default-route` didn't say.
    public var defaultRoute: Bool?

    public init(index: Int, name: String, servers: [String], domains: [String], defaultRoute: Bool?) {
        self.index = index
        self.name = name
        self.servers = servers
        self.domains = domains
        self.defaultRoute = defaultRoute
    }
}

/// Reading the per-link lines of `resolvectl dns`, `resolvectl domain` and `resolvectl default-route`.
public enum ResolvectlLinks {
    /// Each `Link N (NAME): VALUES…` line by link index: its name and values (none for an empty line).
    public static func parse(_ output: String) -> [Int: (name: String, values: [String])] {
        var links: [Int: (name: String, values: [String])] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            let t = line.trimmingCharacters(in: .whitespaces)
            guard t.hasPrefix("Link "), let open = t.firstIndex(of: "("), let close = t.range(of: "):") else { continue }
            guard let index = Int(t[t.index(t.startIndex, offsetBy: 5)..<open].trimmingCharacters(in: .whitespaces)),
                  open < close.lowerBound else { continue }
            let name = String(t[t.index(after: open)..<close.lowerBound])
            links[index] = (name, t[close.upperBound...].split(whereSeparator: \.isWhitespace).map(String.init))
        }
        return links
    }

    /// The links with servers of their own that take every domain (`~.`): systemd-resolved asks them alongside the
    /// global 127.0.0.1, where the firewall refuses them, so a name without an answer waits for them to fail.
    public static func everyDomain(dns: String, domains: String, defaultRoute: String) -> [LinkDNS] {
        let servers = parse(dns), routes = parse(defaultRoute)
        return parse(domains).compactMap { index, link -> LinkDNS? in
            guard link.values.contains("~."), let s = servers[index], !s.values.isEmpty else { return nil }
            let route = routes[index]?.values.first.flatMap { $0 == "yes" ? true : $0 == "no" ? false : nil }
            return LinkDNS(index: index, name: link.name, servers: s.values, domains: link.values, defaultRoute: route)
        }.sorted { $0.index < $1.index }
    }
}

/// Reading `resolvectl dns`.
public enum ResolvectlDNS {
    /// The global DNS servers systemd-resolved uses now (`Global: …`), without ports or interfaces.
    public static func global(_ output: String) -> [String] {
        for line in output.split(whereSeparator: \.isNewline) {
            let t = line.trimmingCharacters(in: .whitespaces)
            guard t.hasPrefix("Global:") else { continue }
            return t.dropFirst("Global:".count).split(whereSeparator: \.isWhitespace).map(String.init)
        }
        return []
    }

    /// Whether systemd-resolved asks the local resolver and nothing else.
    public static func usesOnlyLocal(_ output: String) -> Bool { global(output) == ["127.0.0.1"] }
}

/// Reading `ss -H -l -n -p -t -u 'sport = :53'`.
public enum PortHolders {
    /// The processes listening where they take 127.0.0.1:53 (that address, or every IPv4 or IPv6 address); others,
    /// such as systemd-resolved's 127.0.0.53, don't count. Each as `name (pid N) on ADDRESS`, or the address alone
    /// when `ss` shows no process.
    public static func onLoopback53(_ ss: String) -> [String] {
        ss.split(whereSeparator: \.isNewline).compactMap { line -> String? in
            let f = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard f.count >= 5 else { return nil }
            let local = f[4]
            guard let colon = local.lastIndex(of: ":"), local[local.index(after: colon)...] == "53" else { return nil }
            var host = String(local[..<colon])
            if let pct = host.firstIndex(of: "%") { host = String(host[..<pct]) }
            guard ["127.0.0.1", "0.0.0.0", "*", "[::]", "[::ffff:127.0.0.1]"].contains(host) else { return nil }
            let users = f.dropFirst(5).first { $0.hasPrefix("users:") }
            guard let users, let name = users.split(separator: "\"").dropFirst().first else { return "\(f[0]) \(local)" }
            let pid = users.range(of: #"pid=([0-9]+)"#, options: .regularExpression).map { String(users[$0].dropFirst(4)) }
            return "\(name)" + (pid.map { " (pid \($0))" } ?? "") + " on \(f[0]) \(local)"
        }
    }
}

/// A DNS query of its own, so the daemon needs no `dig` to see whether the resolver answers.
public enum DNSQuery {
    /// A standard query (recursion desired) for the A record of `name`.
    public static func packet(name: String, id: UInt16) -> [UInt8] {
        var p: [UInt8] = [UInt8(id >> 8), UInt8(id & 0xFF), 0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 0]
        for label in name.split(separator: ".") {
            let bytes = Array(label.utf8.prefix(63))
            p.append(UInt8(bytes.count))
            p += bytes
        }
        p += [0, 0, 1, 0, 1]
        return p
    }

    /// Whether `reply` answers query `id` with NOERROR or NXDOMAIN, which a blocked name gets too (`DNSProbe`).
    public static func answered(_ reply: [UInt8], id: UInt16) -> Bool {
        guard reply.count >= 12, reply[0] == UInt8(id >> 8), reply[1] == UInt8(id & 0xFF), reply[2] & 0x80 != 0 else {
            return false
        }
        let rcode = reply[3] & 0x0F
        return rcode == 0 || rcode == 3
    }

    /// Whether `reply` is a reply to query `id` at all, whatever its status: something serves DNS there, even if it
    /// can't reach an upstream (SERVFAIL).
    public static func replied(_ reply: [UInt8], id: UInt16) -> Bool {
        reply.count >= 12 && reply[0] == UInt8(id >> 8) && reply[1] == UInt8(id & 0xFF) && reply[2] & 0x80 != 0
    }
}

/// Reading `systemctl`.
public enum SystemdUnit {
    /// Whether `systemctl is-active` output shows the unit up or coming up.
    public static func isActive(_ output: String) -> Bool {
        ["active", "activating", "reloading"].contains(output.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

/// `corn-control-arch.sh`, the script that set up a resolver and the same nftables table before the daemon did.
public enum ArchScriptInstall {
    public static let evidenceFiles = [
        "/etc/corn-control/corn-control.nft", "/etc/systemd/system/corn-control-firewall.service",
        "/etc/systemd/system/corn-control-guard.service", "/usr/local/sbin/corn-control-guard",
    ]

    /// What shows the script is installed under `root`, or `nil`.
    public static func evidence(root: URL, fileExists: (String) -> Bool) -> String? {
        evidenceFiles.map { root.appendingPathComponent(String($0.dropFirst())).path }.first(where: fileExists).map { "\($0) exists" }
    }
}
