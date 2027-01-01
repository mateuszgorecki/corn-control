import CornCore
@testable import corn_controld
import Foundation
import Testing

/// A pretend Linux host for `LinuxResolverSystem`: systemd units, the nftables table and what listens on port 53,
/// with every command recorded. `/etc` is a temporary folder.
final class FakeHost: Commands, @unchecked Sendable {
    let lock = NSLock()
    var active: Set<String> = [LinuxResolverSystem.resolved, LinuxResolverSystem.networkManager]
    var installed: Set<String> = [ResolverNames.linux.label]
    var table: String?
    var portHolders = ""
    /// Whether the resolver answers once its unit runs (false: hung, its unit still up).
    var resolverWorks = true
    /// Whether the resolver reaches its upstream (false: the machine is offline; it still answers names of its own).
    var online = true
    /// Whether systemd-resolved's stub answers while it runs.
    var stubWorks = true
    /// How many starts or restarts of systemd-resolved fail from now on, leaving it down.
    var resolvedStartFailures = 0
    /// systemd-resolved doesn't start while the daemon's drop-in is in place.
    var resolvedFailsWithDropIn = false
    /// What a failing `nft list` prints; `nil`: it works.
    var nftListError: String?
    /// The resolver unit's cache folder, which `systemctl clean` removes.
    var cache: URL?
    /// Commands that fail: the first words of the command line (`"nft -f"`, `"systemctl start"`). A start or restart
    /// that fails leaves the unit down.
    var failing: Set<String> = []
    /// The servers asked, in order.
    var asked: [String] = []
    /// How many questions needed the upstream (a fresh name each).
    var freshNames = 0
    /// Seconds since boot, for how often the upstream is asked.
    var uptime: TimeInterval = 1000
    /// Links that go away just as the daemon clears them.
    var goneOnRevert: Set<Int> = []
    var log: [String] = []
    let binary: String
    /// systemd-resolved's drop-in, read when it restarts; `resolvectl dns` shows what it read.
    var resolvedDropIn: URL?
    var resolvedGlobal = "10.0.2.3"
    /// systemd-resolved's links by index: their own servers, domains and default route.
    var links: [Int: (name: String, servers: [String], domains: [String], route: Bool)] = [2: ("eth0", ["10.0.2.3"], [], true)]

    init(binary: String) { self.binary = binary }

    var answers: Bool { ask("127.0.0.1", .resolves) }

    /// The resolver on 127.0.0.1, and systemd-resolved's stub on 127.0.0.53.
    func ask(_ server: String, _ question: DNSQuestion) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        asked.append(server)
        if question == .resolves { freshNames += 1 }
        let resolver = active.contains(ResolverNames.linux.label) && resolverWorks
        switch server {
        case "127.0.0.1": return question == .anyReply ? resolver : resolver && online
        case "127.0.0.53": return active.contains(LinuxResolverSystem.resolved) && stubWorks
        default: return false
        }
    }

    func run(_ path: String, _ args: [String]) -> (status: Int32, output: String) {
        lock.lock()
        defer { lock.unlock() }
        let tool = URL(fileURLWithPath: path).lastPathComponent
        let line = ([tool] + args).joined(separator: " ")
        log.append(line)
        let starts = tool == "systemctl" && (args.first == "start" || args.first == "restart")
        if failing.contains(where: { line.hasPrefix($0) }) {
            if starts { active.remove(args[1]) }
            return (1, "\(tool) failed on purpose")
        }
        if tool == "resolvectl", !active.contains(LinuxResolverSystem.resolved) { return (1, "Unit dbus-org.freedesktop.resolve1.service not found.") }
        if path == binary { return args == ["-version"] ? (0, "2.1.5\n") : (0, "") }
        switch (tool, args.first) {
        case ("systemctl", "is-active"):
            return active.contains(args[1]) ? (0, "active\n") : (3, "inactive\n")
        case ("systemctl", "show"):
            return (0, installed.contains(args.last!) ? "loaded\n" : "not-found\n")
        case ("systemctl", "start"), ("systemctl", "restart"):
            if args[1] == LinuxResolverSystem.resolved {
                let pinned = resolvedDropIn.flatMap { try? String(contentsOf: $0, encoding: .utf8) }?.contains("DNS=127.0.0.1") == true
                if resolvedStartFailures > 0 || (pinned && resolvedFailsWithDropIn) {
                    resolvedStartFailures = max(0, resolvedStartFailures - 1)
                    active.remove(args[1])
                    return (1, "Job for systemd-resolved.service failed")
                }
                resolvedGlobal = pinned ? "127.0.0.1" : "10.0.2.3"
            }
            active.insert(args[1])
            return (0, "")
        case ("systemctl", "clean"):
            if active.contains(args.last!) { return (1, "Failed to clean runtime resources of unit: unit is running") }
            if let cache { try? FileManager.default.removeItem(at: cache) }
            return (0, "")
        case ("resolvectl", "dns") where args.count > 1:
            links[Int(args[1])!]?.servers = Array(args.dropFirst(2))
            return (0, "")
        case ("resolvectl", "domain") where args.count > 1:
            links[Int(args[1])!]?.domains = Array(args.dropFirst(2))
            return (0, "")
        case ("resolvectl", "default-route") where args.count > 1:
            links[Int(args[1])!]?.route = args[2] == "yes"
            return (0, "")
        case ("resolvectl", "revert"):
            let index = Int(args[1])!
            if goneOnRevert.contains(index) { links[index] = nil }
            guard let link = links[index] else { return (1, "Failed to revert interface configuration: Link \(index) not known") }
            links[index] = (link.name, [], [], false)
            return (0, "")
        case ("resolvectl", "dns"):
            return (0, "Global: \(resolvedGlobal)\n" + linkLines { $0.servers.joined(separator: " ") })
        case ("resolvectl", "domain"):
            return (0, "Global: ~.\n" + linkLines { $0.domains.joined(separator: " ") })
        case ("resolvectl", "default-route"):
            return (0, linkLines { $0.route ? "yes" : "no" })
        case ("systemctl", "stop"):
            active.remove(args[1])
            return (0, "")
        case ("systemctl", _), ("resolvectl", _):
            return (0, "")
        case ("ss", _):
            return (0, portHolders)
        case ("nft", "list"):
            if let nftListError { return (1, nftListError) }
            return table.map { (0, $0) } ?? (1, "Error: No such file or directory\nlist table inet corn_control\n")
        case ("nft", "-c"):
            return (0, "")
        case ("nft", "-f"):
            table = (try? String(contentsOfFile: args[1], encoding: .utf8)).map { "table inet corn_control {\n hook output\n\($0)" }
            return (0, "")
        case ("nft", "delete"):
            table = nil
            return (0, "")
        default:
            return (127, "unknown command \(line)")
        }
    }
}

extension FakeHost {
    /// One `Link N (NAME): …` line per link, in index order, as resolvectl prints them.
    func linkLines(_ value: ((name: String, servers: [String], domains: [String], route: Bool)) -> String) -> String {
        links.keys.sorted().map { "Link \($0) (\(links[$0]!.name)): \(value(links[$0]!))\n" }.joined()
    }

    /// A VPN's link as a VPN app's NetworkManager connection leaves it: both its servers, every domain, the default route.
    static let vpnLink = (name: "wgvpn", servers: ["10.99.0.1", "fd99::1"], domains: ["~."], route: true)
}

/// A temporary `/etc` and store, a fake host, and the system and guard over them.
struct LinuxWorld {
    let dir: URL
    let host: FakeHost
    let system: LinuxResolverSystem
    let paths: ResolverPaths
    let settings = ResolverSettings(upstream: "example-filter", bootstrap: ["192.0.2.53", "2001:db8::53"], safeSearch: false)

    init(store: String = "store") throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("corn-linux-resolver-\(UUID().uuidString)")
        let etc = dir.appendingPathComponent("root/etc")
        for sub in ["systemd", "NetworkManager/conf.d"] {
            try FileManager.default.createDirectory(at: etc.appendingPathComponent(sub), withIntermediateDirectories: true)
        }
        // The usual systemd-resolved setup: the stub file through a symlink.
        let stub = dir.appendingPathComponent("root/run/systemd/resolve/stub-resolv.conf")
        try FileManager.default.createDirectory(at: stub.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "nameserver 127.0.0.53\noptions edns0 trust-ad\n".write(to: stub, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: etc.appendingPathComponent("resolv.conf").path, withDestinationPath: stub.path)
        var p = ResolverPaths.linux(store: dir.appendingPathComponent(store))
        p.binary = dir.appendingPathComponent("bin/dnscrypt-proxy")
        p.resolverCache = dir.appendingPathComponent("root/var/cache/corn-control-dns/public-resolvers.md")
        try FileManager.default.createDirectory(at: p.resolverCache.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "cached list".write(to: p.resolverCache, atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: p.binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        #expect(FileManager.default.createFile(atPath: p.binary.path, contents: Data(), attributes: [.posixPermissions: 0o755]))
        paths = p
        let host = FakeHost(binary: p.binary.path)
        self.host = host
        system = LinuxResolverSystem(paths: p, root: dir.appendingPathComponent("root"), commands: host,
                                     uptime: { host.uptime }, networkLinks: { host.linkLines { _ in "" } }) { host.ask($0, $1) }
        host.resolvedDropIn = system.resolvedDropIn
        host.cache = p.resolverCache.deletingLastPathComponent()
    }

    func remove() { try? FileManager.default.removeItem(at: dir) }

    func newGuard() -> ResolverGuard { ResolverGuard(paths: paths, system: system) }

    var resolvConf: URL { system.resolvConf }

    func read(_ url: URL) -> String? { try? String(contentsOf: url, encoding: .utf8) }

    /// Replaces the stub link in `/etc/resolv.conf` with a plain file.
    func plainResolvConf(_ contents: String) throws {
        try FileManager.default.removeItem(at: resolvConf)
        try contents.write(to: resolvConf, atomically: true, encoding: .utf8)
    }

    /// The listing of a complete table of ours.
    static let completeTable = "table inet corn_control {\n hook output\n comment \"\(NFTable.marker)\"\n}\n"

    /// The commands that change something, in order.
    var changes: [String] {
        host.log.filter { line in
            ["systemctl start", "systemctl restart", "systemctl stop", "systemctl reload", "nft -f", "nft delete"]
                .contains { line.hasPrefix($0) }
        }
    }
}

@Suite struct LinuxResolverFilesTests {
    @Test func theTableRefusesDNSAroundTheResolverLikeTheMacOSAnchor() {
        let t = NFTable.render(table: "corn_control", bootstrap: ["192.0.2.53", "2001:db8::53", "not an address"])
        #expect(t.hasPrefix("# Managed by corn-controld"))
        // Replaced as a whole in one transaction.
        #expect(t.contains("table inet corn_control\ndelete table inet corn_control\ntable inet corn_control {"))
        #expect(t.contains("set dns_ok4 {\n\t\ttype ipv4_addr\n\t\telements = { 192.0.2.53 }\n\t}"))
        #expect(t.contains("set dns_ok6 {\n\t\ttype ipv6_addr\n\t\telements = { 2001:db8::53 }\n\t}"))
        #expect(!t.contains("not an address"))
        #expect(t.contains("elements = { 1.1.1.1, 1.0.0.1,"))
        #expect(t.contains("2606:4700:4700::1111"))
        #expect(t.contains("type filter hook output priority filter; policy accept;"))
        let rules = t.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.contains("dport") }
        #expect(rules == [
            "ip daddr @dns_ok4 meta l4proto { tcp, udp } th dport { 53, 853 } accept",
            "ip6 daddr @dns_ok6 meta l4proto { tcp, udp } th dport { 53, 853 } accept",
            "oifname != \"lo\" meta l4proto { tcp, udp } th dport { 53, 853 } reject comment \"\(NFTable.marker)\"",
            "ip daddr @doh4 meta l4proto { tcp, udp } th dport { 443, 853 } reject",
            "ip6 daddr @doh6 meta l4proto { tcp, udp } th dport { 443, 853 } reject",
        ])
    }

    @Test func aSetWithoutAddressesHasNoElementsLine() {
        let t = NFTable.render(table: "corn_control", bootstrap: ["192.0.2.53"])
        #expect(t.contains("set dns_ok6 {\n\t\ttype ipv6_addr\n\t}"))
    }

    @Test func onlyATableWithItsRefusingRuleCountsAsLoaded() {
        let full = "table inet corn_control {\n\tchain output {\n\t\ttype filter hook output priority filter; policy accept;\n"
            + "\t\toifname != \"lo\" meta l4proto { tcp, udp } th dport { 53, 853 } reject comment \"\(NFTable.marker)\"\n\t}\n}\n"
        #expect(NFTable.isComplete(full))
        #expect(!NFTable.isComplete("table inet corn_control {\n\tchain output {\n\t\ttype filter hook output priority filter; policy accept;\n\t}\n}\n"))
        #expect(!NFTable.isComplete(""))
    }

    @Test func theDropInsPinTheLocalResolverAndResetEarlierLists() {
        let r = LinuxDNSFiles.resolved.split(separator: "\n").map(String.init)
        #expect(r.first == LinuxDNSFiles.header)
        #expect(r.dropFirst() == ["[Resolve]", "DNS=", "DNS=127.0.0.1", "Domains=", "Domains=~.", "FallbackDNS=", "DNSOverTLS=no", "DNSSEC=no"])
        let nm = LinuxDNSFiles.networkManager.split(separator: "\n").map(String.init)
        #expect(nm.dropFirst() == ["[main]", "dns=none", "systemd-resolved=false"])
        #expect(LinuxDNSFiles.isOurs(LinuxDNSFiles.resolved) && LinuxDNSFiles.isOurs(LinuxDNSFiles.networkManager))
        #expect(!LinuxDNSFiles.isOurs("[Resolve]\nDNS=192.0.2.1\n"))
        #expect(LinuxDNSFiles.dropInName == "zz-corn-control.conf")
    }

    @Test func aResolvConfIsLocalWhenEveryServerIsLoopback() {
        #expect(LinuxDNSFiles.onlyLoopback("# stub\nnameserver 127.0.0.53\noptions edns0\n"))
        #expect(LinuxDNSFiles.onlyLoopback("nameserver 127.0.0.1\nnameserver ::1\n"))
        #expect(!LinuxDNSFiles.onlyLoopback("nameserver 127.0.0.53\nnameserver 192.0.2.1\n"))
        // No nameserver: glibc asks 127.0.0.1 (also an empty file in the middle of being rewritten in place).
        #expect(LinuxDNSFiles.onlyLoopback("search example\n") && LinuxDNSFiles.onlyLoopback(""))
        #expect(LinuxDNSFiles.serversAsked("") == ["127.0.0.1"])
        #expect(LinuxDNSFiles.serversAsked("nameserver 127.0.0.53\n") == ["127.0.0.53"])
        #expect(LinuxDNSFiles.nameservers("# x\nnameserver 192.0.2.1\nsearch lan\nnameserver ::1\nnameserver\n") == ["192.0.2.1", "::1"])
    }

    @Test func onlyNftsNoSuchTableCountsAsAbsent() {
        #expect(NFTable.saysAbsent("Error: No such file or directory\nlist table inet corn_control\n"))
        #expect(!NFTable.saysAbsent("Error: Could not process rule: Operation not permitted"))
        #expect(!NFTable.saysAbsent("The operation couldn’t be completed. (No such executable)"))
        #expect(!NFTable.saysAbsent(""))
    }

    @Test func portHoldersAreThoseThatTake127001Port53() {
        let ss = """
            udp   UNCONN 0      0         127.0.0.53%lo:53         0.0.0.0:*    users:(("systemd-resolve",pid=301,fd=19))
            udp   UNCONN 0      0            127.0.0.54:53         0.0.0.0:*    users:(("systemd-resolve",pid=301,fd=21))
            udp   UNCONN 0      0             127.0.0.1:53         0.0.0.0:*    users:(("dnsmasq",pid=812,fd=4))
            tcp   LISTEN 0      4096            0.0.0.0:53         0.0.0.0:*    users:(("named",pid=900,fd=30),("named",pid=900,fd=31))
            tcp   LISTEN 0      4096               [::]:53            [::]:*
            tcp   LISTEN 0      4096          192.0.2.1:53         0.0.0.0:*    users:(("other",pid=1,fd=1))
            udp   UNCONN 0      0             127.0.0.1:5353       0.0.0.0:*    users:(("avahi",pid=2,fd=1))
            """
        #expect(PortHolders.onLoopback53(ss) == [
            "dnsmasq (pid 812) on udp 127.0.0.1:53", "named (pid 900) on tcp 0.0.0.0:53", "tcp [::]:53",
        ])
        #expect(PortHolders.onLoopback53("").isEmpty)
    }

    @Test func theProbeAsksForAnARecordAndCountsBlockedAnswers() {
        let q = DNSQuery.packet(name: "example.com", id: 0x1234)
        #expect(q == [0x12, 0x34, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0, 7] + Array("example".utf8) + [3] + Array("com".utf8) + [0, 0, 1, 0, 1])
        let header: (UInt8, UInt8) -> [UInt8] = { flags, rcode in [0x12, 0x34, flags, rcode, 0, 1, 0, 0, 0, 0, 0, 0] }
        #expect(DNSQuery.answered(header(0x81, 0x80), id: 0x1234))
        #expect(DNSQuery.answered(header(0x81, 0x83), id: 0x1234), "NXDOMAIN, as a blocked name gets")
        #expect(!DNSQuery.answered(header(0x81, 0x82), id: 0x1234), "SERVFAIL: no upstream")
        #expect(!DNSQuery.answered(header(0x01, 0x00), id: 0x1234), "a query, not a reply")
        #expect(!DNSQuery.answered(header(0x81, 0x80), id: 0x1235), "another query's reply")
        #expect(!DNSQuery.answered([0x12], id: 0x1234))
        // Any reply at all shows something serves DNS there, even without an upstream.
        #expect(DNSQuery.replied(header(0x81, 0x82), id: 0x1234))
        #expect(DNSQuery.replied(header(0x81, 0x83), id: 0x1234))
        #expect(!DNSQuery.replied(header(0x01, 0x00), id: 0x1234))
        #expect(!DNSQuery.replied(header(0x81, 0x80), id: 0x1235))
        #expect(!DNSQuery.replied([0x12, 0x34], id: 0x1234))
    }

    @Test func linuxPathsUseTheDistributionsBinaryAndKeepTheStoreRest() {
        let store = URL(fileURLWithPath: "/var/lib/corn-control")
        let p = ResolverPaths.linux(store: store)
        #expect(p.binary.path == "/usr/bin/dnscrypt-proxy")
        #expect(p.anchorRules.path == "/var/lib/corn-control/resolver/corn_control.nft")
        #expect(p.config.path == "/var/lib/corn-control/resolver/dnscrypt-proxy.toml")
        #expect(p.resolverCache.path == "/var/cache/corn-control-dns/public-resolvers.md")
        #expect(p.names == ResolverNames(label: "corn-control-dns.service", anchor: "corn_control"))
        // An uninstall removes the store's resolver side, never the distribution's /usr/bin.
        let items = Uninstall.storeItems(store, resolver: p).map(\.path)
        #expect(!items.contains("/usr/bin"))
        #expect(items.contains("/var/lib/corn-control/resolver"))
        #expect(DnscryptConfig.render(ResolverSettings(upstream: "x", bootstrap: ["192.0.2.53"], safeSearch: false), paths: p)
            .contains("cache_file = \"/var/cache/corn-control-dns/public-resolvers.md\""))
    }

    @Test func resolvedsGlobalServersAreRead() {
        let out = "Global: 127.0.0.1\nLink 2 (ens3): 10.0.2.3\nLink 3 (wg0): 10.64.0.1\n"
        #expect(ResolvectlDNS.global(out) == ["127.0.0.1"])
        #expect(ResolvectlDNS.usesOnlyLocal(out))
        #expect(!ResolvectlDNS.usesOnlyLocal("Global: 127.0.0.1 192.0.2.1\n"))
        #expect(!ResolvectlDNS.usesOnlyLocal("Global:\nLink 2 (ens3): 127.0.0.1\n"))
        #expect(!ResolvectlDNS.usesOnlyLocal(""))
    }

    @Test func linksThatTakeEveryDomainAreReadWithWhatTheyHave() {
        let dns = "Global: 127.0.0.1\nLink 2 (ens3): 10.0.2.3\nLink 5 (wgvpn): 10.99.0.1 fd99::1#vpn.example\nLink 6 (kswitch0): ::1\nLink 7 (wg1):\n"
        let domains = "Global: ~.\nLink 2 (ens3): lan\nLink 5 (wgvpn): ~. corp.example\nLink 6 (kswitch0): ~.\nLink 7 (wg1): ~.\n"
        let routes = "Link 2 (ens3): yes\nLink 5 (wgvpn): yes\nLink 6 (kswitch0): no\nLink 7 (wg1): yes\n"
        #expect(ResolvectlLinks.everyDomain(dns: dns, domains: domains, defaultRoute: routes).map(\.name) == ["wgvpn", "kswitch0"])
        let vpn = ResolvectlLinks.everyDomain(dns: dns, domains: domains, defaultRoute: routes)[0]
        #expect(vpn == LinkDNS(index: 5, name: "wgvpn", servers: ["10.99.0.1", "fd99::1#vpn.example"], domains: ["~.", "corp.example"], defaultRoute: true))
        #expect(ResolvectlLinks.everyDomain(dns: dns, domains: domains, defaultRoute: "")[1].defaultRoute == nil)
        #expect(ResolvectlLinks.parse(dns)[7]! == (name: "wg1", values: []))
    }

    @Test func theArchScriptsInstallIsRecognised() {
        let root = URL(fileURLWithPath: "/r")
        #expect(ArchScriptInstall.evidence(root: root) { $0 == "/r/etc/corn-control/corn-control.nft" } == "/r/etc/corn-control/corn-control.nft exists")
        #expect(ArchScriptInstall.evidence(root: root) { _ in false } == nil)
    }
}

@Suite struct LinuxResolverSystemTests {
    @Test func pinningWritesBothDropInsAndLeavesTheStubResolvConf() throws {
        let w = try LinuxWorld()
        defer { w.remove() }
        #expect(try w.system.pinDNS())
        #expect(w.read(w.system.resolvedDropIn) == LinuxDNSFiles.resolved)
        #expect(w.read(w.system.networkManagerDropIn) == LinuxDNSFiles.networkManager)
        #expect(w.changes == ["systemctl reload NetworkManager.service", "systemctl restart systemd-resolved.service"])
        let folder = w.system.resolvedDropIn.deletingLastPathComponent().path
        #expect((try FileManager.default.attributesOfItem(atPath: folder)[.posixPermissions] as? Int) == 0o755,
                "systemd-resolved reads the folder as a user of its own")
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: w.resolvConf.path)) != nil, "the stub link stays")
        #expect(w.system.dnsPinned())
        // A second pass changes nothing.
        w.host.log = []
        #expect(try !w.system.pinDNS())
        #expect(w.changes.isEmpty)
    }

    @Test func aUsersFileOfTheSameNameStopsPinningBeforeAnythingChanges() throws {
        let w = try LinuxWorld()
        defer { w.remove() }
        try FileManager.default.createDirectory(at: w.system.resolvedDropIn.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "[Resolve]\nDNS=192.0.2.9\n".write(to: w.system.resolvedDropIn, atomically: true, encoding: .utf8)
        #expect(throws: ResolverFailure.self) { try w.system.pinDNS() }
        #expect(w.read(w.system.networkManagerDropIn) == nil)
        #expect(w.read(w.system.resolvedDropIn) == "[Resolve]\nDNS=192.0.2.9\n")
        #expect(w.changes.isEmpty)
        // Unpinning leaves it too.
        try w.system.unpinDNS()
        #expect(w.read(w.system.resolvedDropIn) == "[Resolve]\nDNS=192.0.2.9\n")
    }

    @Test func anExistingDropInFolderKeepsItsMode() throws {
        let w = try LinuxWorld()
        defer { w.remove() }
        let folder = w.system.resolvedDropIn.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o775])
        #expect(try w.system.pinDNS())
        #expect((try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int) == 0o775)
    }

    @Test func aResolvedThatDoesntComeBackIsStartedOnceMore() throws {
        let w = try LinuxWorld()
        defer { w.remove() }
        w.host.resolvedStartFailures = 1
        #expect(try w.system.pinDNS())
        #expect(w.host.active.contains(LinuxResolverSystem.resolved))
        #expect(w.changes.suffix(2) == ["systemctl restart systemd-resolved.service", "systemctl start systemd-resolved.service"])
        #expect(w.read(w.system.resolvedDropIn) == LinuxDNSFiles.resolved)
    }

    @Test func aResolvedThatWontRunWithTheDropInsGetsThemTakenBack() throws {
        let w = try LinuxWorld()
        defer { w.remove() }
        w.host.resolvedFailsWithDropIn = true
        #expect { try w.system.pinDNS() } throws: { "\($0)".contains("took them back and started it without them") }
        #expect(!w.system.dnsPinned())
        #expect(w.host.active.contains(LinuxResolverSystem.resolved), "resolved runs again, without the drop-ins")
        #expect(w.host.resolvedGlobal == "10.0.2.3")
    }

    @Test func pinnedMeansTheServerInResolvConfAnswers() throws {
        let w = try LinuxWorld()
        defer { w.remove() }
        w.host.stubWorks = false
        #expect { try w.system.pinDNS() } throws: { "\($0)".contains("system DNS doesn't answer (127.0.0.53") }
        #expect(w.host.asked.last == "127.0.0.53")
        w.host.stubWorks = true
        #expect(try !w.system.pinDNS())
    }

    @Test func aResolvedThatWasDownBeforeIsLeftAloneAndNothingIsWritten() throws {
        let w = try LinuxWorld()
        defer { w.remove() }
        w.host.active.remove(LinuxResolverSystem.resolved)
        w.host.table = LinuxWorld.completeTable
        #expect { try w.system.pinDNS() } throws: {
            "\($0)".contains("DNS protection is off") && "\($0)".contains("systemd-resolved is not running")
        }
        #expect(!w.host.active.contains(LinuxResolverSystem.resolved))
        #expect(w.read(w.system.networkManagerDropIn) == nil && w.read(w.system.resolvedDropIn) == nil)
        #expect(w.changes == ["nft delete table inet corn_control"], "a table of ours would cut off the DNS in use")
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: w.resolvConf.path)) != nil, "resolv.conf stays")
    }

    @Test func aPlainResolvConfWithOtherServersChangesNothing() throws {
        let w = try LinuxWorld()
        defer { w.remove() }
        try w.plainResolvConf("nameserver 192.0.2.1\n")
        #expect { try w.system.pinDNS() } throws: { "\($0)".contains("/etc/resolv.conf names 192.0.2.1, not systemd-resolved") }
        #expect(w.read(w.system.networkManagerDropIn) == nil && w.read(w.system.resolvedDropIn) == nil)
        #expect(w.read(w.resolvConf) == "nameserver 192.0.2.1\n")
        #expect(w.changes.isEmpty)
        #expect(w.system.protectionGap() == nil)
    }

    @Test func withoutResolvedButAResolvConfOfTheResolverOnlyTheFirewallIsAGap() throws {
        let w = try LinuxWorld()
        defer { w.remove() }
        w.host.active.remove(LinuxResolverSystem.resolved)
        try w.plainResolvConf("nameserver 127.0.0.1\n")
        #expect(try !w.system.pinDNS())
        #expect(w.system.protectionGap()?.contains("only the firewall is on") == true)
        #expect(w.changes.isEmpty)
        #expect(!w.system.dnsPinned())
    }

    @Test func aFailingNftListingIsNotAnAbsentTable() throws {
        let w = try LinuxWorld()
        defer { w.remove() }
        w.host.table = LinuxWorld.completeTable
        w.host.nftListError = "Error: Could not process rule: Operation not permitted"
        #expect(w.system.anchorPresent("corn_control"))
        #expect(!w.system.anchorLoaded("corn_control"))
        #expect { try w.system.unloadAnchor("corn_control") } throws: { "\($0)".contains("can't see whether the table") }
        #expect(w.host.table != nil)
        w.host.nftListError = nil
        try w.system.unloadAnchor("corn_control")
        #expect(!w.system.anchorPresent("corn_control"))
    }

    @Test func theCacheIsRemovedOnlyOnceTheUnitIsDownAndThenChecked() throws {
        let w = try LinuxWorld()
        defer { w.remove() }
        let folder = w.paths.resolverCache.deletingLastPathComponent()
        w.host.active.insert(ResolverNames.linux.label)
        #expect { try w.system.removeCache() } throws: { "\($0)".contains("systemctl clean") }
        #expect(FileManager.default.fileExists(atPath: folder.path))
        try w.system.unloadService(ResolverNames.linux.label)
        #expect(FileManager.default.fileExists(atPath: folder.path), "stopping keeps the cache")
        // A clean that reports success but leaves the folder is not taken at its word.
        w.host.cache = nil
        #expect { try w.system.removeCache() } throws: { "\($0)".contains("still there") }
        w.host.cache = folder
        try w.system.removeCache()
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }

    @Test func somethingElseOnPort53StartsNothing() throws {
        let w = try LinuxWorld()
        defer { w.remove() }
        w.host.portHolders = "udp UNCONN 0 0 127.0.0.1:53 0.0.0.0:* users:((\"dnscrypt-proxy\",pid=77,fd=3))\n"
        #expect {
            try w.system.loadService(ResolverNames.linux.label, plist: w.paths.plist)
        } throws: { "\($0)".contains("dnscrypt-proxy (pid 77) on udp 127.0.0.1:53") && "\($0)".contains("nothing was changed") }
        #expect(w.changes.isEmpty)
    }

    @Test func aMissingUnitIsSaid() throws {
        let w = try LinuxWorld()
        defer { w.remove() }
        w.host.installed = []
        #expect { try w.system.loadService(ResolverNames.linux.label, plist: w.paths.plist) } throws: { "\($0)".contains("not installed") }
        #expect(w.changes.isEmpty)
    }

    @Test func nftFailingIsReported() throws {
        let w = try LinuxWorld()
        defer { w.remove() }
        let rules = w.dir.appendingPathComponent("t.nft")
        try "table inet corn_control {}\n".write(to: rules, atomically: true, encoding: .utf8)
        w.host.failing = ["nft -c"]
        #expect { try w.system.loadAnchor("corn_control", rules: rules) } throws: { "\($0)".contains("nft rejected") }
        w.host.failing = ["nft -f"]
        #expect { try w.system.loadAnchor("corn_control", rules: rules) } throws: { "\($0)".contains("could not load") }
        #expect(!w.system.anchorPresent("corn_control"))
    }

    @Test func noPfButNothingHeldEither() throws {
        let w = try LinuxWorld()
        defer { w.remove() }
        #expect(w.system.pfEnabled())
        #expect(w.system.pfReferences() == [])
        #expect(throws: ResolverFailure.self) { try w.system.installBinary(w.paths.binary) }
    }
}

/// `ResolverGuard` driving the Linux system: the order of the steps, a failure at each, and the way back.
@Suite struct LinuxResolverGuardTests {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func theResolverAnswersBeforeSystemDNSAndTheFirewallChange() throws {
        let w = try LinuxWorld()
        defer { w.remove() }
        let g = w.newGuard()
        g.reconcile(settings: w.settings, at: t0)
        #expect(g.state == .running)
        #expect(w.changes == [
            "systemctl start corn-control-dns.service",
            "systemctl reload NetworkManager.service", "systemctl restart systemd-resolved.service",
            "nft -f \(w.paths.anchorRules.path)",
        ])
        let start = try #require(w.host.log.firstIndex(of: "systemctl start corn-control-dns.service"))
        let check = try #require(w.host.log.firstIndex { $0.hasSuffix("-check") })
        #expect(check < start, "the config is checked before the unit starts")
        #expect(w.read(w.paths.anchorRules) == NFTable.render(table: "corn_control", bootstrap: w.settings.bootstrap))
        #expect(w.read(w.paths.plist) == nil, "the unit is shipped, no job file is written")
        // A quiet pass changes nothing.
        w.host.log = []
        g.reconcile(settings: w.settings, at: t0 + 30)
        #expect(w.changes.isEmpty)
    }

    @Test func aResolverThatDoesntAnswerLeavesSystemDNSAndTheFirewallAlone() throws {
        let w = try LinuxWorld()
        defer { w.remove() }
        w.host.resolverWorks = false
        let g = w.newGuard()
        g.reconcile(settings: w.settings, at: t0)
        #expect(g.state == .starting)
        #expect(w.changes == ["systemctl start corn-control-dns.service"])
        #expect(!w.system.dnsPinned())
        #expect(w.host.table == nil)
    }

    @Test func eachFailingStepStopsBeforeTheNextAndLeavesWorkingDNS() throws {
        // Each failure: the step that fails, and what must not have happened after it.
        let cases: [(fail: String, pinned: Bool, table: Bool)] = [
            ("corn-control-dns", false, false),   // -check rejects the config
            ("ss", false, false),
            ("systemctl start corn-control-dns", false, false),
            ("resolved", false, false),           // won't run with the drop-ins: they are taken back
            ("nft -c", true, false),
            ("nft -f", true, false),
        ]
        for c in cases {
            let w = try LinuxWorld()
            defer { w.remove() }
            if c.fail == "resolved" {
                w.host.resolvedFailsWithDropIn = true
            } else {
                w.host.failing = [c.fail == "corn-control-dns" ? "dnscrypt-proxy -config" : c.fail]
            }
            let g = w.newGuard()
            g.reconcile(settings: w.settings, at: t0)
            guard case .failed = g.state else {
                Issue.record("\(c.fail): \(g.state)")
                continue
            }
            #expect(w.system.dnsPinned() == c.pinned, "\(c.fail)")
            #expect((w.host.table != nil) == c.table, "\(c.fail)")
            // Pinned only ever while the resolver answers: names still resolve.
            if c.pinned { #expect(w.host.answers, "\(c.fail)") }
            #expect(w.host.active.contains(LinuxResolverSystem.resolved), "\(c.fail)")
            // The next pass, with the failure gone, finishes the job.
            w.host.failing = []
            w.host.resolvedFailsWithDropIn = false
            g.reconcile(settings: w.settings, at: t0 + 30)
            #expect(g.state == .running, "\(c.fail)")
            #expect(w.host.table != nil && w.system.dnsPinned(), "\(c.fail)")
        }
    }

    @Test func aFlushedRulesetAndADeletedDropInComeBackAtTheNextPass() throws {
        let w = try LinuxWorld()
        defer { w.remove() }
        let g = w.newGuard()
        g.reconcile(settings: w.settings, at: t0)
        w.host.table = nil
        try FileManager.default.removeItem(at: w.system.resolvedDropIn)
        g.reconcile(settings: w.settings, at: t0 + 30)
        #expect(g.state == .running)
        #expect(w.host.table != nil)
        #expect(w.read(w.system.resolvedDropIn) == LinuxDNSFiles.resolved)
        // An emptied chain (the table without its rule) counts as gone too.
        w.host.table = "table inet corn_control {\n}\n"
        w.host.log = []
        g.reconcile(settings: w.settings, at: t0 + 60)
        #expect(w.changes == ["nft -f \(w.paths.anchorRules.path)"])
    }

    @Test func aStoppedResolverIsStartedAgain() throws {
        let w = try LinuxWorld()
        defer { w.remove() }
        let g = w.newGuard()
        g.reconcile(settings: w.settings, at: t0)
        w.host.active.remove(ResolverNames.linux.label)
        w.host.log = []
        g.reconcile(settings: w.settings, at: t0 + 30)
        #expect(w.changes == ["systemctl start corn-control-dns.service"])
        #expect(g.state == .running)
    }

    @Test func aResolvedThatWontRunWithTheDropInsIsNeverReportedRunning() throws {
        let w = try LinuxWorld()
        defer { w.remove() }
        w.host.resolvedFailsWithDropIn = true
        let g = w.newGuard()
        for i in 0..<3 {
            g.reconcile(settings: w.settings, at: t0 + Double(30 * i))
            #expect(g.state != .running, "pass \(i)")
            #expect(w.host.active.contains(LinuxResolverSystem.resolved), "pass \(i)")
            #expect(!w.system.dnsPinned() && w.host.table == nil, "pass \(i)")
        }
    }

    @Test func takingBackTheDropInsTakesDownAFirewallLoadedEarlier() throws {
        let w = try LinuxWorld()
        defer { w.remove() }
        let g = w.newGuard()
        g.reconcile(settings: w.settings, at: t0)
        #expect(g.state == .running && w.host.table != nil)
        // The drop-in is deleted, and systemd-resolved won't come back with the one put back.
        try FileManager.default.removeItem(at: w.system.resolvedDropIn)
        w.host.resolvedFailsWithDropIn = true
        g.reconcile(settings: w.settings, at: t0 + 30)
        #expect(g.state != .running)
        #expect(w.host.active.contains(LinuxResolverSystem.resolved) && w.host.resolvedGlobal == "10.0.2.3")
        #expect(!w.system.dnsPinned())
        #expect(w.host.table == nil, "the table would refuse the servers systemd-resolved asks again")
        if case let .failed(why) = g.state { #expect(why.contains("took down the firewall")) }
    }

    @Test func aPlainResolvConfAfterPinningTakesTheDropInsBack() throws {
        let w = try LinuxWorld()
        defer { w.remove() }
        let g = w.newGuard()
        g.reconcile(settings: w.settings, at: t0)
        #expect(w.system.dnsPinned())
        try w.plainResolvConf("nameserver 192.0.2.1\n")
        w.host.log = []
        g.reconcile(settings: w.settings, at: t0 + 30)
        #expect(!w.system.dnsPinned())
        #expect(w.read(w.system.networkManagerDropIn) == nil && w.read(w.system.resolvedDropIn) == nil)
        #expect(w.host.resolvedGlobal == "10.0.2.3", "resolved restarted without them")
        #expect(w.host.table == nil)
        #expect(w.read(w.resolvConf) == "nameserver 192.0.2.1\n")
        guard case let .failed(why) = g.state else { Issue.record("\(g.state)"); return }
        #expect(why.contains("took back the DNS drop-ins") && !why.contains("nothing about it was changed"))
    }

    @Test func aResolvedThatWontStartWhenTheDropInsAreTakenBackStillLosesTheFirewall() throws {
        let w = try LinuxWorld()
        defer { w.remove() }
        let g = w.newGuard()
        g.reconcile(settings: w.settings, at: t0)
        #expect(g.state == .running && w.host.table != nil)
        try w.plainResolvConf("nameserver 192.0.2.1\n")
        // Neither a restart nor a start of systemd-resolved works from here on.
        w.host.resolvedStartFailures = 10
        g.reconcile(settings: w.settings, at: t0 + 30)
        #expect(!w.system.dnsPinned(), "the drop-ins are gone")
        #expect(w.host.table == nil, "the table would refuse the server the machine uses now")
        guard case let .failed(why) = g.state else { Issue.record("\(g.state)"); return }
        #expect(why.contains("systemd-resolved didn't come back up without the drop-ins"))
    }

    @Test func aFirewallThatWontComeDownIsReportedTogetherWithAResolvedThatWontStart() throws {
        let w = try LinuxWorld()
        defer { w.remove() }
        let g = w.newGuard()
        g.reconcile(settings: w.settings, at: t0)
        try w.plainResolvConf("nameserver 192.0.2.1\n")
        w.host.resolvedStartFailures = 10
        w.host.failing = ["nft delete"]
        g.reconcile(settings: w.settings, at: t0 + 30)
        guard case let .failed(why) = g.state else { Issue.record("\(g.state)"); return }
        #expect(why.contains("systemd-resolved didn't come back up without the drop-ins") && why.contains("the firewall is still up"))
    }

    @Test func aResolvedThatGoesDownWhilePinnedIsStartedAgain() throws {
        let w = try LinuxWorld()
        defer { w.remove() }
        let g = w.newGuard()
        g.reconcile(settings: w.settings, at: t0)
        w.host.active.remove(LinuxResolverSystem.resolved)
        w.host.log = []
        g.reconcile(settings: w.settings, at: t0 + 30)
        #expect(w.changes == ["systemctl restart systemd-resolved.service"])
        #expect(g.state == .running)
    }

    @Test func aHungResolverIsRestartedAfterThreePassesAndIsNotReportedRunning() throws {
        let w = try LinuxWorld()
        defer { w.remove() }
        let g = w.newGuard()
        g.reconcile(settings: w.settings, at: t0)
        #expect(g.state == .running)
        w.host.resolverWorks = false
        w.host.log = []
        for i in 1...2 {
            g.reconcile(settings: w.settings, at: t0 + Double(30 * i))
            #expect(g.state == .failed("the resolver doesn't answer on 127.0.0.1:53"), "pass \(i)")
            #expect(w.changes.isEmpty, "pass \(i)")
        }
        g.reconcile(settings: w.settings, at: t0 + 90)
        #expect(w.changes == ["systemctl restart corn-control-dns.service"])
        #expect(g.state != .running)
        // System DNS stays pinned and the firewall on: protection fails closed while the resolver is repaired.
        #expect(w.system.dnsPinned() && w.host.table != nil)
        w.host.resolverWorks = true
        g.reconcile(settings: w.settings, at: t0 + 120)
        #expect(g.state == .running)
    }

    @Test func beingOfflineIsNoReasonToRestartAndStatusSaysThereIsNoWayOut() throws {
        let w = try LinuxWorld()
        defer { w.remove() }
        let g = w.newGuard()
        g.reconcile(settings: w.settings, at: t0)
        w.host.online = false
        w.host.links[2] = nil
        w.host.log = []
        g.reconcile(settings: w.settings, at: t0 + 30)
        #expect(g.state == .running, "one pass without an upstream may be a blip")
        for i in 2...6 {
            g.reconcile(settings: w.settings, at: t0 + Double(30 * i))
            #expect(g.state == .failed(ResolverGuard.noWayOut), "pass \(i)")
        }
        #expect(ResolverStatus(state: g.state).summary.contains("no way out"))
        #expect(w.changes.isEmpty)
        #expect(w.system.dnsPinned() && w.host.table != nil)
        w.host.online = true
        g.reconcile(settings: w.settings, at: t0 + 210)
        #expect(g.state == .running)
    }

    @Test func anEmptyResolvConfInTheMiddleOfARewriteKeepsThePin() throws {
        let w = try LinuxWorld()
        defer { w.remove() }
        let g = w.newGuard()
        try w.plainResolvConf("nameserver 127.0.0.53\n")
        g.reconcile(settings: w.settings, at: t0)
        #expect(g.state == .running)
        // Rewritten in place: truncated first, and a pass reads it empty.
        try Data().write(to: w.resolvConf)
        w.host.log = []
        g.reconcile(settings: w.settings, at: t0 + 30)
        #expect(w.changes.isEmpty, "nothing is taken back")
        #expect(w.read(w.system.resolvedDropIn) != nil && w.read(w.system.networkManagerDropIn) != nil && w.host.table != nil)
        #expect(g.state == .running)
        try "nameserver 127.0.0.53\n".write(to: w.resolvConf, atomically: false, encoding: .utf8)
        g.reconcile(settings: w.settings, at: t0 + 60)
        #expect(w.changes.isEmpty && g.state == .running)
    }

    @Test func aVPNsLinkForEveryDomainIsClearedWhilePinnedAndGivenBackAfterwards() throws {
        let w = try LinuxWorld()
        defer { w.remove() }
        w.host.links[5] = FakeHost.vpnLink
        let g = w.newGuard()
        g.reconcile(settings: w.settings, at: t0)
        #expect(g.state == .running)
        #expect(w.host.links[5]!.servers.isEmpty && w.host.links[5]!.domains.isEmpty, "resolved would ask it besides 127.0.0.1")
        #expect(w.host.links[2]!.servers == ["10.0.2.3"], "a link without ~. keeps its servers")
        // The VPN app pushes them again (a reconnect): cleared at the next pass.
        w.host.links[5] = FakeHost.vpnLink
        g.reconcile(settings: w.settings, at: t0 + 30)
        #expect(w.host.links[5]!.servers.isEmpty)
        g.reconcile(settings: nil, at: t0 + 60)
        #expect(g.isDown && !w.system.dnsPinned())
        #expect(w.host.links[5]! == FakeHost.vpnLink, "its servers, every domain and the default route are back")
        #expect(w.read(w.system.clearedLinks) == nil)
    }

    @Test func clearedLinksAreRememberedAcrossARestartOfTheDaemon() throws {
        let w = try LinuxWorld()
        defer { w.remove() }
        w.host.links[5] = FakeHost.vpnLink
        w.newGuard().reconcile(settings: w.settings, at: t0)
        #expect(w.host.links[5]!.servers.isEmpty)
        // The drop-ins went (a daemon killed while taking down); what was cleared is still due back.
        try FileManager.default.removeItem(at: w.system.resolvedDropIn)
        try FileManager.default.removeItem(at: w.system.networkManagerDropIn)
        #expect(w.system.dnsPinned())
        let g = w.newGuard()
        g.reconcile(settings: nil, at: t0 + 30)
        #expect(g.isDown && w.host.links[5]! == FakeHost.vpnLink)
    }

    @Test func clearedLinksDontKeepTakingDownDueForeverWhileResolvedIsDown() throws {
        let w = try LinuxWorld()
        defer { w.remove() }
        w.host.links[5] = FakeHost.vpnLink
        let g = w.newGuard()
        g.reconcile(settings: w.settings, at: t0)
        // The drop-ins went, and systemd-resolved was stopped and won't start.
        try FileManager.default.removeItem(at: w.system.resolvedDropIn)
        try FileManager.default.removeItem(at: w.system.networkManagerDropIn)
        w.host.active.remove(LinuxResolverSystem.resolved)
        w.host.failing = ["systemctl start systemd-resolved", "systemctl restart systemd-resolved"]
        for i in 1..<LinuxResolverSystem.giveUpGivingBackAfter {
            g.reconcile(settings: nil, at: t0 + Double(30 * i))
            #expect(!g.isDown && w.read(w.system.clearedLinks) != nil, "systemd-resolved may come back, pass \(i)")
        }
        g.reconcile(settings: nil, at: t0 + 90)
        #expect(g.isDown && w.read(w.system.clearedLinks) == nil)
    }

    @Test func aLinkThatCantBeClearedStopsNeitherTheOthersNorTheFirewall() throws {
        let w = try LinuxWorld()
        defer { w.remove() }
        let other = (name: "wgother", servers: ["10.98.0.1"], domains: ["~."], route: true)
        w.host.links[5] = FakeHost.vpnLink
        w.host.links[6] = other
        w.host.failing = ["resolvectl revert 5"]
        let g = w.newGuard()
        g.reconcile(settings: w.settings, at: t0)
        #expect(w.host.links[6]!.servers.isEmpty, "the link after the failing one is cleared")
        #expect(w.host.table != nil, "the firewall refuses the servers of the one that isn't")
        guard case let .failed(why) = g.state else { Issue.record("\(g.state)"); return }
        #expect(why.contains("can't clear the DNS servers of wgvpn,") && why.contains("resolvectl revert wgvpn: resolvectl failed on purpose"))
        w.host.failing = []
        g.reconcile(settings: w.settings, at: t0 + 30)
        #expect(g.state == .running && w.host.links[5]!.servers.isEmpty)
        g.reconcile(settings: nil, at: t0 + 60)
        #expect(g.isDown && w.host.links[5]! == FakeHost.vpnLink && w.host.links[6]! == other)
    }

    @Test func aLinkThatGoesWhileItIsClearedIsNoFailure() throws {
        let w = try LinuxWorld()
        defer { w.remove() }
        w.host.links[5] = FakeHost.vpnLink
        w.host.goneOnRevert = [5]
        let g = w.newGuard()
        g.reconcile(settings: w.settings, at: t0)
        #expect(g.state == .running && w.host.table != nil)
    }

    @Test func aLinkThatCantBeRememberedKeepsItsDNSAndTheFirewallLoads() throws {
        let w = try LinuxWorld()
        defer { w.remove() }
        w.host.links[5] = FakeHost.vpnLink
        // A folder where the file goes: it can't be written.
        try FileManager.default.createDirectory(at: w.system.clearedLinks.appendingPathComponent("x"), withIntermediateDirectories: true)
        let g = w.newGuard()
        g.reconcile(settings: w.settings, at: t0)
        #expect(w.host.links[5]! == FakeHost.vpnLink && w.host.table != nil)
        guard case let .failed(why) = g.state else { Issue.record("\(g.state)"); return }
        #expect(why.contains("can't clear the DNS servers of wgvpn") && why.contains("cleared-links.json"))
    }

    @Test func aFailedStepOfGivingBackIsTriedAgainByTheNextPassOrTheNextDaemon() throws {
        for step in ["resolvectl dns 5", "resolvectl domain 5", "resolvectl default-route 5", "resolvectl dns", "resolvectl domain"] {
            for restarted in [false, true] {
                let w = try LinuxWorld()
                defer { w.remove() }
                w.host.links[5] = FakeHost.vpnLink
                let g = w.newGuard()
                g.reconcile(settings: w.settings, at: t0)
                #expect(w.host.links[5]!.servers.isEmpty)
                w.host.failing = [step]
                g.reconcile(settings: nil, at: t0 + 30)
                #expect(!g.isDown && w.read(w.system.clearedLinks) != nil, "\(step): taking down stays due")
                w.host.failing = []
                let next = restarted ? w.newGuard() : g
                next.reconcile(settings: nil, at: t0 + 60)
                #expect(w.host.links[5]! == FakeHost.vpnLink, "\(step)")
                #expect(next.isDown && w.read(w.system.clearedLinks) == nil, "\(step)")
            }
        }
    }

    @Test func aLinkThatNeverTakesItsDNSBackDoesntHoldTheUninstall() throws {
        let w = try LinuxWorld()
        defer { w.remove() }
        w.host.links[5] = FakeHost.vpnLink
        w.host.links[6] = (name: "wgother", servers: ["10.98.0.1"], domains: ["~."], route: true)
        let g = w.newGuard()
        g.reconcile(settings: w.settings, at: t0)
        w.host.failing = ["resolvectl domain 5"]
        var passes = 0
        while !g.isDown, passes < 10 {
            passes += 1
            g.reconcile(settings: nil, at: t0 + Double(30 * passes))
            #expect(w.host.links[6]!.domains == ["~."], "the other link has its DNS back at the first pass")
        }
        #expect(passes == LinuxResolverSystem.giveUpGivingBackAfter)
    }

    @Test func aFailedGivingBackCountsAlsoWhenTheLinksLeftCantBeSaved() throws {
        let w = try LinuxWorld()
        defer { w.remove() }
        w.host.links[5] = FakeHost.vpnLink
        w.host.links[6] = (name: "wgother", servers: ["10.98.0.1"], domains: ["~."], route: true)
        let g = w.newGuard()
        g.reconcile(settings: w.settings, at: t0)
        // One link takes its DNS back, so the list changes, but its new version can't be written: a folder that can't be
        // removed is in the place of the temporary file (as root nothing stops the write, so there is nothing to see).
        try #require(getuid() != 0)
        let inTheWay = w.system.clearedLinks.deletingLastPathComponent().appendingPathComponent(".cleared-links.json.tmp/locked")
        try FileManager.default.createDirectory(at: inTheWay.appendingPathComponent("x"), withIntermediateDirectories: true)
        try #require(chmod(inTheWay.path, 0o555) == 0)
        defer { chmod(inTheWay.path, 0o755) }
        w.host.failing = ["resolvectl domain 5"]
        var passes = 0
        while !g.isDown, passes < 10 {
            passes += 1
            g.reconcile(settings: nil, at: t0 + Double(30 * passes))
        }
        #expect(g.isDown && passes == LinuxResolverSystem.giveUpGivingBackAfter)
        #expect(w.host.links[6]!.domains == ["~."], "the other link has its DNS back")
    }

    @Test func aLinkThatNeverTakesItsDNSBackWhileProtectionWaitsIsLoggedEveryFiveMinutes() throws {
        let w = try LinuxWorld()
        defer { w.remove() }
        var lines: [String] = []
        w.system.log = { lines.append($0) }
        w.host.links[5] = FakeHost.vpnLink
        let g = w.newGuard()
        g.reconcile(settings: w.settings, at: t0)
        #expect(w.host.links[5]!.servers.isEmpty)
        // Another program's servers in /etc/resolv.conf: the daemon lets go of system DNS, but the link won't take its own.
        try w.plainResolvConf("nameserver 192.0.2.1\n")
        w.host.failing = ["resolvectl domain 5"]
        func passes(_ n: Int) -> Int {
            lines = []
            for _ in 0..<n {
                w.host.uptime += 30
                g.reconcile(settings: w.settings, at: t0 + w.host.uptime)
            }
            return lines.filter { $0.contains("can't give links their DNS back yet") && $0.contains("wgvpn") }.count
        }
        #expect(passes(10) == 1)
        #expect(passes(10) == 1)
        #expect(FileManager.default.fileExists(atPath: w.system.clearedLinks.path), "it is still tried")
        w.host.failing = []
        #expect(passes(2) == 0 && w.host.links[5]! == FakeHost.vpnLink)
    }

    @Test func aResolverStartedInThisPassThatDoesntAnswerYetIsNotOffline() throws {
        let w = try LinuxWorld()
        defer { w.remove() }
        let g = w.newGuard()
        g.reconcile(settings: w.settings, at: t0)
        // It ends right after every start: each pass starts it and gets no answer, not even for a name of its own.
        w.host.resolverWorks = false
        w.host.table = nil
        for i in 1...4 {
            w.host.active.remove(ResolverNames.linux.label)
            g.reconcile(settings: w.settings, at: t0 + Double(30 * i))
            // Offline would mean: the firewall loaded again, and a status that blames the way out.
            #expect(w.host.table == nil && g.state != .failed(ResolverGuard.noWayOut), "pass \(i)")
        }
        w.host.resolverWorks = true
        g.reconcile(settings: w.settings, at: t0 + 150)
        #expect(w.host.table != nil && g.state == .running)
    }

    @Test func aRestartedResolverIsAskedAFreshNameAtTheNextPass() throws {
        let w = try LinuxWorld()
        defer { w.remove() }
        let g = w.newGuard()
        g.reconcile(settings: w.settings, at: t0)
        g.reconcile(settings: w.settings, at: t0 + 30)
        #expect(w.host.freshNames == 1)
        // Other settings restart it; whether it reaches its (new) upstream isn't known.
        let other = ResolverSettings(upstream: "example-other", bootstrap: ["192.0.2.54"], safeSearch: false)
        g.reconcile(settings: other, at: t0 + 60)
        #expect(w.changes.contains("systemctl restart \(ResolverNames.linux.label)"))
        g.reconcile(settings: other, at: t0 + 90)
        #expect(w.host.freshNames == 2)
        g.reconcile(settings: other, at: t0 + 120)
        #expect(w.host.freshNames == 2)
    }

    @Test func aLinkThatGoesOrIsSetByOthersWhileGivingBackFailsIsForgotten() throws {
        for gone in [true, false] {
            let w = try LinuxWorld()
            defer { w.remove() }
            w.host.links[5] = FakeHost.vpnLink
            let g = w.newGuard()
            g.reconcile(settings: w.settings, at: t0)
            w.host.failing = ["resolvectl domain 5"]
            g.reconcile(settings: nil, at: t0 + 30)
            #expect(!g.isDown)
            w.host.links[5] = gone ? nil : (name: "wgvpn", servers: ["10.99.0.1", "fd99::1"], domains: ["corp.example"], route: false)
            g.reconcile(settings: nil, at: t0 + 60)
            #expect(g.isDown, "gone: \(gone)")
            #expect(w.host.links[5]?.domains == (gone ? nil : ["corp.example"]))
        }
    }

    @Test func anotherLinkWithTheSameIndexGetsNoDNSOfTheClearedOne() throws {
        let w = try LinuxWorld()
        defer { w.remove() }
        w.host.links[5] = FakeHost.vpnLink
        let g = w.newGuard()
        g.reconcile(settings: w.settings, at: t0)
        w.host.links[5] = (name: "usb0", servers: [], domains: [], route: false)
        g.reconcile(settings: nil, at: t0 + 30)
        #expect(g.isDown)
        #expect(w.host.links[5]! == (name: "usb0", servers: [], domains: [], route: false))
    }

    @Test func linksClearedInDifferentPassesAllGetTheirDNSBack() throws {
        let w = try LinuxWorld()
        defer { w.remove() }
        let other = (name: "wgother", servers: ["10.98.0.1"], domains: ["~.", "corp.example"], route: false)
        w.host.links[5] = FakeHost.vpnLink
        let g = w.newGuard()
        g.reconcile(settings: w.settings, at: t0)
        w.host.links[6] = other
        g.reconcile(settings: w.settings, at: t0 + 30)
        #expect(w.host.links[5]!.servers.isEmpty && w.host.links[6]!.servers.isEmpty)
        g.reconcile(settings: nil, at: t0 + 60)
        #expect(g.isDown && w.host.links[5]! == FakeHost.vpnLink && w.host.links[6]! == other)
    }

    @Test func withNoWayOutThePinTheLinksAndTheFirewallAreStillRepaired() throws {
        let w = try LinuxWorld()
        defer { w.remove() }
        let g = w.newGuard()
        g.reconcile(settings: w.settings, at: t0)
        w.host.online = false
        for i in 1...4 {
            w.host.table = nil
            w.host.links[5] = FakeHost.vpnLink
            try FileManager.default.removeItem(at: w.system.resolvedDropIn)
            try FileManager.default.removeItem(at: w.system.networkManagerDropIn)
            g.reconcile(settings: w.settings, at: t0 + Double(30 * i))
            #expect(w.host.table != nil && w.host.links[5]!.servers.isEmpty, "pass \(i)")
            #expect(w.read(w.system.resolvedDropIn) != nil && w.read(w.system.networkManagerDropIn) != nil, "pass \(i)")
            #expect(w.host.resolvedGlobal == "127.0.0.1", "pass \(i)")
            #expect(g.state == (i == 1 ? .running : .failed(ResolverGuard.noWayOut)), "pass \(i)")
        }
        // A repair that fails is said, not hidden behind the missing way out.
        w.host.table = nil
        w.host.failing = ["nft -f"]
        g.reconcile(settings: w.settings, at: t0 + 150)
        guard case let .failed(why) = g.state else { Issue.record("\(g.state)"); return }
        #expect(why.contains("nft could not load the table"))
    }

    @Test func afterARebootWithNoWayOutTheFirewallComesBack() throws {
        let w = try LinuxWorld()
        defer { w.remove() }
        w.newGuard().reconcile(settings: w.settings, at: t0)
        w.host.table = nil
        w.host.active.remove(ResolverNames.linux.label)
        w.host.online = false
        // The restarted daemon's system has asked nothing yet.
        w.host.uptime += 600
        let g = w.newGuard()
        g.reconcile(settings: w.settings, at: t0 + 60)
        #expect(w.host.table != nil && g.state == .starting)
        g.reconcile(settings: w.settings, at: t0 + 90)
        #expect(g.state == .failed(ResolverGuard.noWayOut))
    }

    @Test func protectionThatWasNeverInPlaceWaitsForTheUpstream() throws {
        let w = try LinuxWorld()
        defer { w.remove() }
        w.host.online = false
        let g = w.newGuard()
        for i in 0..<3 { g.reconcile(settings: w.settings, at: t0 + Double(30 * i)) }
        #expect(!w.system.dnsPinned() && w.host.table == nil)
        #expect(g.state == .failed(ResolverGuard.notSetUpYet))
        w.host.online = true
        g.reconcile(settings: w.settings, at: t0 + 90)
        #expect(g.state == .running && w.system.dnsPinned() && w.host.table != nil)
    }

    @Test func theUpstreamIsAskedAFreshNameEveryFiveMinutesWhileAllIsWell() throws {
        let w = try LinuxWorld()
        defer { w.remove() }
        let g = w.newGuard()
        func pass() -> Int {
            let before = w.host.freshNames
            g.reconcile(settings: w.settings, at: t0 + w.host.uptime)
            w.host.uptime += 30
            return w.host.freshNames - before
        }
        #expect((0...20).map { _ in pass() } == [1] + Array(repeating: 0, count: 9) + [1] + Array(repeating: 0, count: 9) + [1])
        #expect(g.state == .running)
        // At once where it is needed: a link came, then no answer (every pass until there is one again).
        w.host.links[5] = FakeHost.vpnLink
        #expect(pass() == 1 && pass() == 0)
        w.host.links[5] = nil
        w.host.online = false
        #expect((0..<3).map { _ in pass() } == [1, 1, 1])
        #expect(g.state == .failed(ResolverGuard.noWayOut))
        w.host.online = true
        #expect((0..<3).map { _ in pass() } == [1, 0, 0])
        #expect(g.state == .running)
        // A new start of the resolver, too: whether it reaches its upstream isn't known.
        w.host.active.remove(ResolverNames.linux.label)
        #expect(pass() == 1 && pass() == 0)
    }

    @Test func aFreshNameIsNewEachTimeAndTheLinksReadTheSameWhileNothingChanges() {
        #expect(Set((0..<20).map { _ in DNSServerProbe.realName }).count > 1)
        #expect(NetworkLinks.now().contains("lo ") && NetworkLinks.now() == NetworkLinks.now())
        #expect(NetworkLinks.uptime() > 0)
    }

    @Test func aLinkThatGotItsDNSAgainOrWentIsLeftAlone() throws {
        let w = try LinuxWorld()
        defer { w.remove() }
        w.host.links[5] = FakeHost.vpnLink
        w.host.links[6] = (name: "kswitch0", servers: ["::1"], domains: ["~."], route: true)
        let g = w.newGuard()
        g.reconcile(settings: w.settings, at: t0)
        #expect(w.host.links[5]!.servers.isEmpty && w.host.links[6]!.servers.isEmpty)
        // NetworkManager hands the VPN new servers once its drop-in is gone; the kill switch's link went.
        w.host.links[5]!.servers = ["10.99.0.5"]
        w.host.links[6] = nil
        g.reconcile(settings: nil, at: t0 + 30)
        #expect(g.isDown)
        #expect(w.host.links[5]!.servers == ["10.99.0.5"] && w.host.links[6] == nil)
    }

    @Test func aFailingNftListingKeepsTakingDownDue() throws {
        let w = try LinuxWorld()
        defer { w.remove() }
        let g = w.newGuard()
        g.reconcile(settings: w.settings, at: t0)
        w.host.nftListError = "Error: Could not process rule: Operation not permitted"
        g.reconcile(settings: nil, at: t0 + 30)
        #expect(!g.isDown)
        #expect(w.host.table != nil)
        // Nothing after the table went either: the resolver and the drop-ins stay, so the table can't cut off DNS.
        #expect(w.system.dnsPinned() && w.host.active.contains(ResolverNames.linux.label))
        w.host.nftListError = nil
        g.reconcile(settings: nil, at: t0 + 60)
        #expect(g.isDown)
        #expect(w.host.table == nil && !w.system.dnsPinned())
    }

    @Test func withoutResolvedTheFirewallLoadsWhereItCutsNothingOffAndStatusSaysSo() throws {
        let w = try LinuxWorld()
        defer { w.remove() }
        w.host.active.remove(LinuxResolverSystem.resolved)
        try w.plainResolvConf("nameserver 127.0.0.1\n")
        let g = w.newGuard()
        g.reconcile(settings: w.settings, at: t0)
        guard case let .failed(why) = g.state else { Issue.record("\(g.state)"); return }
        #expect(why.contains("only the firewall is on"))
        #expect(w.host.table != nil)
        #expect(!w.system.dnsPinned())
        #expect(w.changes == ["systemctl start corn-control-dns.service", "nft -f \(w.paths.anchorRules.path)"])
    }

    @Test func withoutResolvedAndOtherServersNothingLoadsAndStatusSaysWhy() throws {
        let w = try LinuxWorld()
        defer { w.remove() }
        w.host.active.remove(LinuxResolverSystem.resolved)
        try w.plainResolvConf("nameserver 192.0.2.1\n")
        let g = w.newGuard()
        g.reconcile(settings: w.settings, at: t0)
        guard case let .failed(why) = g.state else { Issue.record("\(g.state)"); return }
        #expect(why.contains("DNS protection is off"))
        #expect(w.host.table == nil && !w.system.dnsPinned())
        #expect(w.changes == ["systemctl start corn-control-dns.service"])
    }

    @Test func turningOffTakesTheFirewallDownFirstThenDNSThenTheUnit() throws {
        let w = try LinuxWorld()
        defer { w.remove() }
        let g = w.newGuard()
        g.reconcile(settings: w.settings, at: t0)
        w.host.log = []
        g.reconcile(settings: nil, at: t0 + 30)
        #expect(g.state == .noProtection)
        #expect(w.changes == [
            "nft delete table inet corn_control",
            "systemctl reload NetworkManager.service", "systemctl restart systemd-resolved.service",
            "systemctl stop corn-control-dns.service",
        ])
        #expect(g.isDown)
        #expect(w.read(w.system.resolvedDropIn) == nil && w.read(w.system.networkManagerDropIn) == nil)
    }

    @Test func dropInsLeftByARebootAreRemovedThoughTheUnitIsDown() throws {
        let w = try LinuxWorld()
        defer { w.remove() }
        let g = w.newGuard()
        g.reconcile(settings: w.settings, at: t0)
        // A reboot: the table and the unit are gone, the drop-ins in /etc stay.
        w.host.table = nil
        w.host.active.remove(ResolverNames.linux.label)
        let after = w.newGuard()
        #expect(!after.isDown)
        after.reconcile(settings: nil, at: t0 + 60)
        #expect(after.isDown)
        #expect(!w.system.dnsPinned())
    }

    @Test func aRestartInTheMiddleOfSetupEndsRunning() throws {
        // The daemon is gone after each step in turn (every later command fails), and a new guard (the restarted
        // daemon) finishes from there, also where a drop-in was written but never read.
        let later: [Set<String>] = [
            ["systemctl reload NetworkManager", "systemctl restart systemd-resolved", "nft"],
            ["systemctl restart systemd-resolved", "nft"],
            ["nft"],
            ["nft -f"],
        ]
        for (step, failing) in later.enumerated() {
            let w = try LinuxWorld()
            defer { w.remove() }
            w.host.failing = failing
            w.newGuard().reconcile(settings: w.settings, at: t0)
            w.host.failing = []
            let g = w.newGuard()
            g.reconcile(settings: w.settings, at: t0 + 5)
            #expect(g.state == .running, "\(step)")
            #expect(w.host.table != nil && w.system.dnsPinned(), "\(step)")
        }
    }

    @Test func aRestartInTheMiddleOfTakingDownEndsDown() throws {
        let w = try LinuxWorld()
        defer { w.remove() }
        w.newGuard().reconcile(settings: w.settings, at: t0)
        // Stops after the table went: resolved doesn't come back without the drop-ins, which go back, and the resolver
        // stays up, so DNS keeps working until the next try.
        w.host.failing = ["systemctl restart systemd-resolved", "systemctl start systemd-resolved"]
        let first = w.newGuard()
        first.reconcile(settings: nil, at: t0 + 5)
        #expect(w.host.table == nil)
        #expect(w.system.dnsPinned() && w.host.active.contains(ResolverNames.linux.label))
        #expect(!first.isDown)
        w.host.failing = []
        let g = w.newGuard()
        g.reconcile(settings: nil, at: t0 + 10)
        #expect(g.isDown)
        #expect(!w.system.dnsPinned())
    }

    @Test func theArchScriptsInstallKeepsTheGuardAway() throws {
        let w = try LinuxWorld()
        defer { w.remove() }
        let evidence = w.dir.appendingPathComponent("root/etc/corn-control/corn-control.nft")
        try FileManager.default.createDirectory(at: evidence.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "".write(to: evidence, atomically: true, encoding: .utf8)
        let g = w.newGuard()
        g.reconcile(settings: w.settings, at: t0)
        guard case .scriptInstall = g.state else { Issue.record("\(g.state)"); return }
        #expect(w.changes.isEmpty)
        #expect(ResolverStatus(state: g.state).summary.contains("corn-control-arch.sh"))
    }
}
