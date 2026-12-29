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
    /// Whether the resolver answers once its unit runs.
    var resolverWorks = true
    /// Commands that fail: the first words of the command line (`"nft -f"`, `"systemctl start"`).
    var failing: Set<String> = []
    var log: [String] = []
    let binary: String
    /// systemd-resolved's drop-in, read when it restarts; `resolvectl dns` shows what it read.
    var resolvedDropIn: URL?
    var resolvedGlobal = "10.0.2.3"

    init(binary: String) { self.binary = binary }

    var answers: Bool { lock.withLock { active.contains(ResolverNames.linux.label) && resolverWorks } }

    func run(_ path: String, _ args: [String]) -> (status: Int32, output: String) {
        lock.lock()
        defer { lock.unlock() }
        let tool = URL(fileURLWithPath: path).lastPathComponent
        let line = ([tool] + args).joined(separator: " ")
        log.append(line)
        if failing.contains(where: { line.hasPrefix($0) }) { return (1, "\(tool) failed on purpose") }
        if path == binary { return args == ["-version"] ? (0, "2.1.5\n") : (0, "") }
        switch (tool, args.first) {
        case ("systemctl", "is-active"):
            return active.contains(args[1]) ? (0, "active\n") : (3, "inactive\n")
        case ("systemctl", "show"):
            return (0, installed.contains(args.last!) ? "loaded\n" : "not-found\n")
        case ("systemctl", "start"), ("systemctl", "restart"):
            active.insert(args[1])
            if args[1] == LinuxResolverSystem.resolved {
                let pinned = resolvedDropIn.flatMap { try? String(contentsOf: $0, encoding: .utf8) }?.contains("DNS=127.0.0.1") == true
                resolvedGlobal = pinned ? "127.0.0.1" : "10.0.2.3"
            }
            return (0, "")
        case ("resolvectl", "dns"):
            return (0, "Global: \(resolvedGlobal)\nLink 2 (eth0): 10.0.2.3\n")
        case ("systemctl", "stop"):
            active.remove(args[1])
            return (0, "")
        case ("systemctl", _), ("resolvectl", _):
            return (0, "")
        case ("ss", _):
            return (0, portHolders)
        case ("nft", "list"):
            return table.map { (0, $0) } ?? (1, "Error: No such file or directory")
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

/// A temporary `/etc` and store, a fake host, and the system and guard over them.
struct LinuxWorld {
    let dir: URL
    let host: FakeHost
    let system: LinuxResolverSystem
    let paths: ResolverPaths
    let settings = ResolverSettings(upstream: "example-filter", bootstrap: ["192.0.2.53", "2001:db8::53"], safeSearch: false)

    init() throws {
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
        var p = ResolverPaths.linux(store: dir.appendingPathComponent("store"))
        p.binary = dir.appendingPathComponent("bin/dnscrypt-proxy")
        try FileManager.default.createDirectory(at: p.binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        #expect(FileManager.default.createFile(atPath: p.binary.path, contents: Data(), attributes: [.posixPermissions: 0o755]))
        paths = p
        let host = FakeHost(binary: p.binary.path)
        self.host = host
        system = LinuxResolverSystem(paths: p, root: dir.appendingPathComponent("root"), commands: host) { host.answers }
        host.resolvedDropIn = system.resolvedDropIn
    }

    func remove() { try? FileManager.default.removeItem(at: dir) }

    func newGuard() -> ResolverGuard { ResolverGuard(paths: paths, system: system) }

    var resolvConf: URL { system.resolvConf }

    func read(_ url: URL) -> String? { try? String(contentsOf: url, encoding: .utf8) }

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
        #expect(LinuxDNSFiles.isOurs(LinuxDNSFiles.resolvConf))
        #expect(!LinuxDNSFiles.isOurs("[Resolve]\nDNS=192.0.2.1\n"))
        #expect(LinuxDNSFiles.dropInName == "zz-corn-control.conf")
    }

    @Test func aResolvConfIsLocalWhenEveryServerIsLoopback() {
        #expect(LinuxDNSFiles.onlyLoopback("# stub\nnameserver 127.0.0.53\noptions edns0\n"))
        #expect(LinuxDNSFiles.onlyLoopback("nameserver 127.0.0.1\nnameserver ::1\n"))
        #expect(!LinuxDNSFiles.onlyLoopback("nameserver 127.0.0.53\nnameserver 192.0.2.1\n"))
        #expect(!LinuxDNSFiles.onlyLoopback("search example\n"))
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

    @Test func withoutResolvedTheResolvConfLinkIsReplacedAndPutBack() throws {
        let w = try LinuxWorld()
        defer { w.remove() }
        w.host.active.remove(LinuxResolverSystem.resolved)
        let target = w.dir.appendingPathComponent("root/run/NetworkManager/resolv.conf")
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "nameserver 192.0.2.1\n".write(to: target, atomically: true, encoding: .utf8)
        try FileManager.default.removeItem(at: w.resolvConf)
        try FileManager.default.createSymbolicLink(atPath: w.resolvConf.path, withDestinationPath: target.path)
        #expect(try w.system.pinDNS())
        #expect(w.read(w.system.resolvedDropIn) == nil, "no resolved, no drop-in for it")
        #expect(w.read(w.system.networkManagerDropIn) == LinuxDNSFiles.networkManager)
        #expect(w.read(w.resolvConf) == LinuxDNSFiles.resolvConf)
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: w.resolvConf.path)) == nil)
        #expect(w.read(target) == "nameserver 192.0.2.1\n", "the link's target is not touched")
        #expect(w.system.dnsPinned())
        try w.system.unpinDNS()
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: w.resolvConf.path) == target.path)
        #expect(w.read(w.system.networkManagerDropIn) == nil)
        #expect(!w.system.dnsPinned())
    }

    @Test func aPlainResolvConfComesBackWithItsContentsAndMode() throws {
        let w = try LinuxWorld()
        defer { w.remove() }
        w.host.active.remove(LinuxResolverSystem.resolved)
        try FileManager.default.removeItem(at: w.resolvConf)
        #expect(FileManager.default.createFile(atPath: w.resolvConf.path, contents: Data("nameserver 192.0.2.1\n".utf8),
                                               attributes: [.posixPermissions: 0o640]))
        #expect(try w.system.pinDNS())
        #expect(w.read(w.resolvConf) == LinuxDNSFiles.resolvConf)
        try w.system.unpinDNS()
        #expect(w.read(w.resolvConf) == "nameserver 192.0.2.1\n")
        #expect(try FileManager.default.attributesOfItem(atPath: w.resolvConf.path)[.posixPermissions] as? Int == 0o640)
    }

    @Test func aResolvConfSomeoneElseReplacedIsNotOverwrittenOnRestore() throws {
        let w = try LinuxWorld()
        defer { w.remove() }
        w.host.active.remove(LinuxResolverSystem.resolved)
        try FileManager.default.removeItem(at: w.resolvConf)
        try "nameserver 192.0.2.1\n".write(to: w.resolvConf, atomically: true, encoding: .utf8)
        #expect(try w.system.pinDNS())
        try "nameserver 192.0.2.7\n".write(to: w.resolvConf, atomically: true, encoding: .utf8)
        try w.system.unpinDNS()
        #expect(w.read(w.resolvConf) == "nameserver 192.0.2.7\n")
        #expect(!w.system.dnsPinned())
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
            ("systemctl restart systemd-resolved", true, false),
            ("nft -c", true, false),
            ("nft -f", true, false),
        ]
        for c in cases {
            let w = try LinuxWorld()
            defer { w.remove() }
            w.host.failing = [c.fail == "corn-control-dns" ? "dnscrypt-proxy -config" : c.fail]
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
            // The next pass, with the failure gone, finishes the job.
            w.host.failing = []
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
        // Stops after the table went: the resolved restart fails, as if the daemon were killed there.
        w.host.failing = ["systemctl restart systemd-resolved"]
        w.newGuard().reconcile(settings: nil, at: t0 + 5)
        #expect(w.host.table == nil)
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
