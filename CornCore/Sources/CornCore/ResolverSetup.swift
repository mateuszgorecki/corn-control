import Foundation

/// Names the daemon's resolver setup goes by in launchd and pf. The root test mode uses its own, so a live
/// test never touches a production install.
public struct ResolverNames: Hashable, Sendable {
    /// launchd label of the dnscrypt-proxy job.
    public var label: String
    /// pf anchor holding the DNS rules.
    public var anchor: String

    public static let production = ResolverNames(label: "pl.mateusz.corncontrol.dnscrypt-proxy", anchor: "corn_controld")
    public static let test = ResolverNames(label: "pl.mateusz.corncontrol.dnscrypt-proxy.test", anchor: "corn_controld_test")

    public init(label: String, anchor: String) {
        self.label = label
        self.anchor = anchor
    }
}

/// Which system the resolver's files are written for: pf rules and a launchd plist, or an nftables table (the
/// systemd unit is shipped, not written).
public enum ResolverPlatform: Hashable, Sendable {
    case macOS
    case linux
}

/// Where the resolver's binary, generated files and runtime files live under the daemon's store.
public struct ResolverPaths: Hashable, Sendable {
    public var names: ResolverNames
    /// `.macOS` unless set (`ResolverPaths.linux`).
    public var platform: ResolverPlatform = .macOS
    /// `<store>/resolver`: the list files, the config, the pf rules and the launchd plist.
    public var directory: URL
    public var binary: URL
    public var config: URL
    public var anchorRules: URL
    public var plist: URL
    public var log: URL
    /// dnscrypt-proxy's own cache of the public resolver list (written by it, never locked).
    public var resolverCache: URL
    /// The filters the resolver enforces while a loosening change waits out its cooldown.
    public var cooldownState: URL
    /// The pf enable references the daemon took (`pfctl -E`), one per line (`PFEnableReferences`), so
    /// a later daemon can release them (`pfctl -X`) when the resolver goes.
    public var pfTokens: URL
    /// The config of the migration's warm-up run (another loopback port), removed after it.
    public var warmUpConfig: URL

    public init(store: URL, names: ResolverNames = .production) {
        self.names = names
        directory = store.appendingPathComponent("resolver", isDirectory: true)
        binary = store.appendingPathComponent("bin/dnscrypt-proxy")
        config = directory.appendingPathComponent("dnscrypt-proxy.toml")
        anchorRules = directory.appendingPathComponent("\(names.anchor).pf")
        plist = directory.appendingPathComponent("\(names.label).plist")
        log = directory.appendingPathComponent("dnscrypt-proxy.log")
        resolverCache = directory.appendingPathComponent("public-resolvers.md")
        cooldownState = store.appendingPathComponent("resolver-cooldown.json")
        pfTokens = directory.appendingPathComponent("pf-enable-tokens.txt")
        warmUpConfig = directory.appendingPathComponent("dnscrypt-proxy-warmup.toml")
    }

    /// A resolver list file the service reads.
    public func file(_ name: String) -> URL { directory.appendingPathComponent(name) }

    /// Every generated file that is kept immutable (`chflags uchg`) while the daemon runs a resolver.
    public var lockedFiles: [URL] {
        [config, anchorRules, plist, binary] + ResolverFiles.servedFiles.map(file)
    }
}

extension ResolverSettings {
    /// Why these settings can't drive the resolver, or `nil`. The bootstrap addresses go into pf rules and
    /// the upstream into the config, so both are checked strictly.
    public var problem: String? {
        if upstream.isEmpty || !upstream.unicodeScalars.allSatisfy({ $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "-_.".unicodeScalars.contains($0)) }) {
            return "“\(upstream)” is not a resolver name"
        }
        if bootstrap.isEmpty { return "the resolver needs at least one bootstrap address" }
        for a in bootstrap where IPAddress.family(a) == nil { return "“\(a)” is not an IP address" }
        return nil
    }
}

/// IP address literals.
public enum IPAddress {
    public enum Family: Sendable { case v4, v6 }

    /// The family of an IPv4 or IPv6 literal, or `nil` for anything else.
    public static func family(_ s: String) -> Family? {
        var v4 = in_addr()
        if inet_pton(AF_INET, s, &v4) == 1 { return .v4 }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, s, &v6) == 1 { return .v6 }
        return nil
    }

    /// `host:port`, with IPv6 addresses in brackets.
    public static func endpoint(_ address: String, port: Int) -> String {
        family(address) == .v6 ? "[\(address)]:\(port)" : "\(address):\(port)"
    }
}

/// The dnscrypt-proxy configuration the daemon generates.
public enum DnscryptConfig {
    /// Signed list of public resolvers dnscrypt-proxy picks the upstream from (its maintainers' key).
    static let resolverListURLs = [
        "https://raw.githubusercontent.com/DNSCrypt/dnscrypt-resolvers/master/v3/public-resolvers.md",
        "https://download.dnscrypt.info/resolvers-list/v3/public-resolvers.md",
    ]
    static let resolverListKey = "RWQf6LRCGA9i53mlYecO4IzT51TGPpvWucNSCh1CBM0QTaLn73Y7GFO3"

    /// The config for `settings`: listen on 127.0.0.1:53, the encrypted upstream only, bootstrap and
    /// connectivity probe through the bootstrap addresses (the only plain DNS pf lets out), and the
    /// resolver files of `paths`.
    /// `port` other than 53 is for the migration's warm-up, which runs next to the script's resolver.
    public static func render(_ settings: ResolverSettings, paths: ResolverPaths, port: Int = 53) -> String {
        let bootstrap = settings.bootstrap.map { toml(IPAddress.endpoint($0, port: 53)) }.joined(separator: ", ")
        return """
            # Managed by corn-controld; edits are overwritten.
            listen_addresses = ['127.0.0.1:\(port)']
            max_clients = 250

            server_names = [\(toml(settings.upstream))]
            ipv4_servers = true
            ipv6_servers = false
            dnscrypt_servers = true
            doh_servers = true

            # The upstream is a filtering resolver, so these must be relaxed.
            require_dnssec = false
            require_nolog = false
            require_nofilter = false

            bootstrap_resolvers = [\(bootstrap)]
            ignore_system_dns = true
            netprobe_address = \(toml(IPAddress.endpoint(settings.bootstrap.first ?? "", port: 53)))
            netprobe_timeout = 60

            block_ipv6 = false
            block_unqualified = true
            block_undelegated = true
            cache = true

            cloaking_rules = \(toml(paths.file(ResolverFiles.cloakingRulesFile).path))
            cloak_ttl = 600

            [blocked_names]
              blocked_names_file = \(toml(paths.file(ResolverFiles.servedBlockedNamesFile).path))

            [allowed_names]
              allowed_names_file = \(toml(paths.file(ResolverFiles.allowedNamesFile).path))

            [sources]
              [sources.public-resolvers]
                urls = [\(resolverListURLs.map(toml).joined(separator: ", "))]
                cache_file = \(toml(paths.resolverCache.path))
                minisign_key = \(toml(resolverListKey))
                refresh_delay = 73

            """
    }

    /// A TOML basic string.
    static func toml(_ s: String) -> String {
        var out = "\""
        for u in s.unicodeScalars {
            switch u {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case _ where u.value < 0x20 || u.value == 0x7F: out += String(format: "\\u%04X", u.value)
            default: out.unicodeScalars.append(u)
            }
        }
        return out + "\""
    }
}

/// The pf rules the daemon loads into its own anchor.
public enum PFAnchor {
    /// Well-known public DoH/DoT resolvers (browsers and apps with built-in encrypted DNS).
    static let publicResolvers = [
        "1.1.1.1", "1.0.0.1", "1.1.1.2", "1.0.0.2", "1.1.1.3", "1.0.0.3",
        "8.8.8.8", "8.8.4.4",
        "9.9.9.9", "149.112.112.112", "9.9.9.10", "149.112.112.10", "9.9.9.11", "149.112.112.11",
        "208.67.222.222", "208.67.220.220", "208.67.222.123", "208.67.220.123",
        "94.140.14.14", "94.140.15.15", "94.140.14.140", "94.140.14.141",
        "194.242.2.2", "194.242.2.3", "194.242.2.4", "194.242.2.9",
        "76.76.2.0", "76.76.10.0",
        "45.90.28.0", "45.90.30.0",
        "2606:4700:4700::1111", "2606:4700:4700::1001",
        "2606:4700:4700::1112", "2606:4700:4700::1002",
        "2606:4700:4700::1113", "2606:4700:4700::1003",
        "2001:4860:4860::8888", "2001:4860:4860::8844",
        "2620:fe::fe", "2620:fe::9", "2620:fe::10", "2620:fe::11",
        "2620:119:35::35", "2620:119:53::53",
        "2a10:50c0::ad1:ff", "2a10:50c0::ad2:ff",
        "2a07:e340::2", "2a07:e340::3", "2a07:e340::4",
    ]

    /// Plain DNS (53) and DoT (853) may only reach the bootstrap addresses; everything else on those ports
    /// leaving through a real interface is refused, and so are well-known DoH/DoT servers. Only valid IP
    /// literals are written (macOS's pfctl wants each table on one line).
    public static func render(bootstrap: [String]) -> String {
        let allowed = bootstrap.filter { IPAddress.family($0) != nil }
        return """
            # Managed by corn-controld; edits are overwritten. Loaded into its own anchor.
            table <dns_ok> const { \(allowed.joined(separator: ", ")) }
            table <doh> const { \(publicResolvers.joined(separator: ", ")) }

            pass out quick proto { tcp, udp } to <dns_ok> port { 53, 853 }
            block return out quick on ! lo0 proto { tcp, udp } to any port { 53, 853 }
            block return out quick proto { tcp, udp } to <doh> port { 443, 853 }

            """
    }
}

/// A `pfctl` call that loads a ruleset from standard input.
public struct PFLoad: Equatable, Sendable {
    /// The arguments, `-f -` included.
    public var arguments: [String]
    public var ruleset: String
}

extension PFAnchor {
    /// Loads the main ruleset's normalization and filter rules only (`-R`), so pf's NAT rules, tables,
    /// options, dummynet rules and other anchors stay exactly as they are; `-m` resets no option.
    static let filterOnly = ["-q", "-m", "-R", "-f", "-"]

    /// Makes the main ruleset reference `anchor` too: the active filter rules (`pfctl -s rules` output,
    /// possibly empty) plus the reference. `/etc/pf.conf` is never loaded.
    public static func addingReference(to rules: String, anchor: String) -> PFLoad {
        PFLoad(arguments: filterOnly, ruleset: ordered(lines(rules)) + "anchor \"\(anchor)\"\n")
    }

    /// The active filter rules without the reference to `anchor`, everything else as it is.
    public static func removingReference(from rules: String, anchor: String) -> PFLoad {
        PFLoad(arguments: filterOnly, ruleset: ordered(lines(rules).filter { !isReference($0, to: anchor) }))
    }

    /// The token `pfctl -E` reports for its enable reference (`Token : 1234…`), or `nil`.
    public static func enableToken(fromOutput output: String) -> String? {
        for line in output.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if parts.count == 2, parts[0] == "Token", !parts[1].isEmpty, parts[1].allSatisfy(\.isNumber) { return parts[1] }
        }
        return nil
    }

    static func lines(_ s: String) -> [String] {
        s.split(whereSeparator: \.isNewline).map(String.init).filter { !$0.isEmpty }
    }

    /// pf wants normalization before filtering.
    static func ordered(_ rules: [String]) -> String {
        (rules.filter { $0.hasPrefix("scrub") } + rules.filter { !$0.hasPrefix("scrub") }).map { $0 + "\n" }.joined()
    }

    static func isReference(_ line: String, to anchor: String) -> Bool {
        line == "anchor \"\(anchor)\"" || line.hasPrefix("anchor \"\(anchor)\" ")
    }

    /// Whether the main ruleset (`pfctl -s rules` output) references exactly this anchor.
    public static func isReferenced(_ anchor: String, in rules: String) -> Bool {
        lines(rules).contains { isReference($0, to: anchor) }
    }
}

/// The launchd job that runs dnscrypt-proxy (a LaunchDaemon the daemon bootstraps itself).
public enum ResolverJob {
    public static func plist(paths: ResolverPaths) -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <!-- Managed by corn-controld; edits are overwritten. -->
        <plist version="1.0">
        <dict>
          <key>Label</key><string>\(xml(paths.names.label))</string>
          <key>ProgramArguments</key>
          <array>
            <string>\(xml(paths.binary.path))</string>
            <string>-config</string>
            <string>\(xml(paths.config.path))</string>
          </array>
          <key>RunAtLoad</key><true/>
          <key>KeepAlive</key><true/>
          <key>StandardOutPath</key><string>\(xml(paths.log.path))</string>
          <key>StandardErrorPath</key><string>\(xml(paths.log.path))</string>
        </dict>
        </plist>

        """
    }

    static func xml(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }
}

/// The install of `corn-control-macos.sh`. While any of it is present the daemon runs no resolver of its
/// own, leaves pf alone and writes no browser policy; `cornctl migrate` takes it over (`ScriptMigration`).
public enum ScriptInstall {
    /// The script's resolver job.
    public static let label = ScriptLayout.resolverLabel
    /// Its launchd jobs: the resolver, the guard that puts things back, the daily list update.
    public static let labels = [ScriptLayout.resolverLabel, ScriptLayout.guardLabel, ScriptLayout.updateLabel]
    /// The files that show it is installed (on the real system).
    public static var files: [String] { ScriptLayout.production.evidenceFiles.map(\.path) }

    /// What shows the script's install is there (one of its launchd jobs loaded, one of its files, or its
    /// pf anchor), or `nil`.
    public static func evidence(layout: ScriptLayout = .production, fileExists: (String) -> Bool, labelLoaded: (String) -> Bool,
                                anchorPresent: (String) -> Bool = { _ in false }) -> String? {
        if let l = labels.first(where: labelLoaded) { return "launchd job \(l) is loaded" }
        if let f = layout.evidenceFiles.first(where: { fileExists($0.path) }) { return "\(f.path) exists" }
        if anchorPresent(ScriptLayout.anchor) { return "the pf anchor \(ScriptLayout.anchor) is loaded" }
        return nil
    }
}

/// Where `corn-control-macos.sh` put its files, under `root` (`/` on the real system; tests use a
/// temporary folder).
public struct ScriptLayout: Hashable, Sendable {
    public static let resolverLabel = "local.corn-control.dnscrypt-proxy"
    public static let guardLabel = "local.corn-control.guard"
    public static let updateLabel = "local.corn-control.update"
    /// Its pf anchor.
    public static let anchor = "corn_control"
    /// The commands it linked into `/usr/local/bin`.
    public static let commands = ["corn-control-lock", "corn-control-unlock", "corn-control-update-blocklist"]

    public static let production = ScriptLayout(root: URL(fileURLWithPath: "/", isDirectory: true))

    /// `/usr/local/corn-control`: everything of the script but its launchd plists, links and policies.
    public var prefix: URL
    public var launchDaemons: URL
    /// Where the script linked its commands.
    public var links: URL

    public init(root: URL) {
        prefix = root.appendingPathComponent("usr/local/corn-control", isDirectory: true)
        launchDaemons = root.appendingPathComponent("Library/LaunchDaemons", isDirectory: true)
        links = root.appendingPathComponent("usr/local/bin", isDirectory: true)
    }

    public var bin: URL { prefix.appendingPathComponent("bin", isDirectory: true) }
    public var etc: URL { prefix.appendingPathComponent("etc", isDirectory: true) }
    public var binary: URL { bin.appendingPathComponent("dnscrypt-proxy") }
    public var config: URL { etc.appendingPathComponent("dnscrypt-proxy.toml") }
    /// Present while the script is locked (`corn-control-lock`).
    public var lockMarker: URL { etc.appendingPathComponent("locked") }
    /// The files `corn-control-lock` makes immutable, one path per line (`#` comments).
    public var lockedFilesList: URL { etc.appendingPathComponent("locked-files") }
    /// The user's extra blocked domains (with the script's canary domains).
    public var extraBlocked: URL { etc.appendingPathComponent("extra-blocked.txt") }
    public var allowedNames: URL { etc.appendingPathComponent("allowed-names.txt") }
    /// The script's copies of the policy files it wrote (`<domain>.plist`) and of the files that were there
    /// before (`<domain>.plist.orig`).
    public var managedCopies: URL { etc.appendingPathComponent("managed", isDirectory: true) }
    /// dnscrypt-proxy's cache of the public resolver list, and its signature.
    public var resolverCache: URL { prefix.appendingPathComponent("var/public-resolvers.md") }
    public var resolverCacheSignature: URL { prefix.appendingPathComponent("var/public-resolvers.md.minisig") }

    public func plist(_ label: String) -> URL { launchDaemons.appendingPathComponent("\(label).plist") }
    public func link(_ command: String) -> URL { links.appendingPathComponent(command) }

    /// Files whose presence shows the script is installed.
    public var evidenceFiles: [URL] {
        ScriptInstall.labels.map(plist) + [
            binary, bin.appendingPathComponent("corn-control-guard"), bin.appendingPathComponent("corn-control-update-blocklist"),
            config, lockMarker, lockedFilesList,
        ]
    }
}

/// Reading `networksetup` output.
public enum NetworkServices {
    /// Service names from `networksetup -listallnetworkservices`: the first line is a note, disabled
    /// services start with `*`.
    public static func names(fromList output: String) -> [String] {
        output.split(whereSeparator: \.isNewline).dropFirst().map { line in
            line.hasPrefix("*") ? String(line.dropFirst()) : String(line)
        }.filter { !$0.isEmpty }
    }

    /// DNS servers from `networksetup -getdnsservers SERVICE`: none when it says there aren't any, and the
    /// note a disabled service adds (a line in parentheses) is left out.
    public static func servers(fromGetDNS output: String) -> [String] {
        let lines = output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        if lines.contains(where: { $0.hasPrefix("There aren't any DNS Servers") }) { return [] }
        return lines.filter { !$0.isEmpty && !$0.hasPrefix("(") }
    }
}

/// What a dnscrypt-proxy release signature vouches for.
public enum DnscryptReleaseCheck {
    /// The `file:` field of a minisign trusted comment (`timestamp:…<TAB>file:NAME<TAB>hashed`).
    public static func signedFile(_ trustedComment: String) -> String? {
        trustedComment.split(separator: "\t").first { $0.hasPrefix("file:") }.map { String($0.dropFirst(5)) }
    }
}

/// Reading `launchctl print-disabled` output.
public enum LaunchdOverrides {
    /// Whether the job carries a "disabled" override (`"label" => disabled`, or `=> true` on older systems).
    public static func isDisabled(_ label: String, in output: String) -> Bool {
        output.split(whereSeparator: \.isNewline).contains { line in
            let t = line.trimmingCharacters(in: .whitespaces)
            return t == "\"\(label)\" => disabled" || t == "\"\(label)\" => true"
        }
    }
}
