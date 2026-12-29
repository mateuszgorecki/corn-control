#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import Testing

@testable import CornCore

private let store = URL(fileURLWithPath: "/var/corn-test/store", isDirectory: true)
private let settings = ResolverSettings(upstream: "filtering-upstream", bootstrap: ["192.0.2.10", "2001:db8::53"], safeSearch: true)

@Suite struct ResolverSetupTests {
    let paths = ResolverPaths(store: store)

    @Test func configListensLocallyAndBootstrapsOnlyThroughTheGivenAddresses() {
        let toml = DnscryptConfig.render(settings, paths: paths)
        #expect(toml.contains("listen_addresses = ['127.0.0.1:53']"))
        #expect(toml.contains(#"server_names = ["filtering-upstream"]"#))
        #expect(toml.contains(#"bootstrap_resolvers = ["192.0.2.10:53", "[2001:db8::53]:53"]"#))
        #expect(toml.contains(#"netprobe_address = "192.0.2.10:53""#))
        #expect(toml.contains("ignore_system_dns = true"))
        // dnscrypt-proxy reads one blocked-names file: the merged one.
        #expect(toml.contains(#"blocked_names_file = "/var/corn-test/store/resolver/resolver-blocked-names.txt""#))
        #expect(toml.contains(#"allowed_names_file = "/var/corn-test/store/resolver/allowed-names.txt""#))
        #expect(toml.contains(#"cloaking_rules = "/var/corn-test/store/resolver/cloaking-rules.txt""#))
        #expect(toml.contains(#"cache_file = "/var/corn-test/store/resolver/public-resolvers.md""#))
        #expect(DnscryptConfig.toml("a\"b\\c\n") == #""a\"b\\c\u000A""#)
    }

    @Test func anchorLetsDNSOnlyReachTheBootstrapAddresses() {
        let rules = PFAnchor.render(bootstrap: ["192.0.2.10", "not an address; pass all", "2001:db8::53"])
        #expect(rules.contains("table <dns_ok> const { 192.0.2.10, 2001:db8::53 }"))
        #expect(!rules.contains("pass all"))
        #expect(rules.contains("pass out quick proto { tcp, udp } to <dns_ok> port { 53, 853 }"))
        #expect(rules.contains("block return out quick on ! lo0 proto { tcp, udp } to any port { 53, 853 }"))
        #expect(rules.contains("block return out quick proto { tcp, udp } to <doh> port { 443, 853 }"))
        // pfctl on macOS can't split a table over lines.
        #expect(rules.split(separator: "\n").filter { $0.hasPrefix("table <doh>") }.first?.contains("2a07:e340::4 }") == true)
    }

    @Test func anchorReferenceIsFoundByItsExactName() {
        let rules = "scrub-anchor \"com.apple/*\" all fragment reassemble\nanchor \"com.apple/*\" all\nanchor \"corn_controld_test\" all\n"
        #expect(PFAnchor.isReferenced("corn_controld_test", in: rules))
        #expect(!PFAnchor.isReferenced("corn_controld", in: rules))
        #expect(PFAnchor.isReferenced("corn_controld", in: rules + "anchor \"corn_controld\" all\n"))
    }

    @Test func theAnchorReferenceReplacesOnlyTheFilterRulesKeepingNATTablesAndOptions() {
        let rules = "anchor \"com.apple/*\" all\nscrub-anchor \"com.apple/*\" all fragment reassemble\nanchor \"someone_else\" all\n"
            + "block drop in quick from <bad_hosts> to any\n"
        let load = PFAnchor.addingReference(to: rules, anchor: "corn_controld")
        // -R loads only the normalization and filter rules: NAT rules, tables (here <bad_hosts>), options,
        // dummynet rules and other anchors are not part of the load, so pf keeps them; -m resets no option.
        #expect(load.arguments == ["-q", "-m", "-R", "-f", "-"])
        #expect(load.ruleset == """
            scrub-anchor "com.apple/*" all fragment reassemble
            anchor "com.apple/*" all
            anchor "someone_else" all
            block drop in quick from <bad_hosts> to any
            anchor "corn_controld"

            """)
        // Taking it out again gives back exactly the rules that were there.
        let back = PFAnchor.removingReference(from: load.ruleset.replacingOccurrences(of: "\"corn_controld\"", with: "\"corn_controld\" all"),
                                              anchor: "corn_controld")
        #expect(back.arguments == ["-q", "-m", "-R", "-f", "-"])
        #expect(back.ruleset == PFAnchor.addingReference(to: rules, anchor: "x").ruleset.replacingOccurrences(of: "anchor \"x\"\n", with: ""))
        // A similar name stays.
        #expect(PFAnchor.removingReference(from: "anchor \"corn_controld_test\" all\n", anchor: "corn_controld").ruleset
            == "anchor \"corn_controld_test\" all\n")
    }

    @Test func withNoFilterRulesOnlyTheReferenceIsLoadedNeverPfConf() {
        // Empty filter rules (a NAT-only ruleset, or nothing loaded at all) still get a filter-only load:
        // NAT, tables, options, dummynet and the com.apple anchors stay untouched.
        let load = PFAnchor.addingReference(to: "\n", anchor: "corn_controld")
        #expect(load.arguments == ["-q", "-m", "-R", "-f", "-"])
        #expect(load.ruleset == "anchor \"corn_controld\"\n")
        #expect(PFAnchor.removingReference(from: "anchor \"corn_controld\" all\n", anchor: "corn_controld").ruleset == "")
    }

    @Test func theEnableTokenIsReadFromPfctl() {
        #expect(PFAnchor.enableToken(fromOutput: "No ALTQ support in kernel\npf enabled\nToken : 4242424242424242\n") == "4242424242424242")
        #expect(PFAnchor.enableToken(fromOutput: "pf enabled\n") == nil)
        #expect(PFAnchor.enableToken(fromOutput: "Token : not-a-number\n") == nil)
    }

    @Test func pfsReferenceListingIsReadAndAnUnknownFormatIsNotNone() {
        let listing = """
            TOKENS:
            PID      Process Name                 TOKEN                    TIMESTAMP
            4321     pfctl                        18446741874686297088     0 days 00:01:02
            88       Some Helper                  42                       12 days 03:04:05
            """
        #expect(PFReference.listed(in: listing) == [PFReference(token: "18446741874686297088", pid: 4321, process: "pfctl"),
                                                    PFReference(token: "42", pid: 88, process: "Some Helper")])
        // Verbatim stdout of `pfctl -s References` on macOS 26 (stderr's ALTQ lines don't reach it).
        let real = """
            TOKENS:
            PID      Process Name                 TOKEN                    TIMESTAMP
            375      pfctl                        18126039699733677039     0 days 01:20:53
            """
        #expect(PFReference.listed(in: real) == [PFReference(token: "18126039699733677039", pid: 375, process: "pfctl")])
        // A row without a process name still reads.
        #expect(PFReference.listed(in: "7        42  0 days 00:00:01\n") == [PFReference(token: "42", pid: 7, process: "")])
        #expect(PFReference.listed(in: "No pf_enabled references\n") == [])
        #expect(PFReference.listed(in: "") == [])
        #expect(PFReference.listed(in: "TOKENS:\n4321 pfctl 42 since yesterday\n") == nil)
    }

    @Test func theReferenceFileKeepsTokenPidAndBoot() {
        let refs = [PFEnableReference(PFReference(token: "42", pid: 4321, process: "pfctl"), boot: 1_700_000_000),
                    PFEnableReference(PFReference(token: "43", pid: 4322, process: "Some Helper"), boot: nil),
                    PFEnableReference(PFReference(token: "44", pid: 4323, process: ""), boot: nil)]
        let text = PFEnableReferences.render(refs)
        #expect(text == "42 4321 1700000000 pfctl\n43 4322 - Some Helper\n44 4323 -\n")
        #expect(PFEnableReferences.parse(text) == refs)
        #expect(PFEnableReferences.parse("42\nx 1 2\n42 4321 soon\n") == [])
    }

    @Test func onlyAnExplicitlyDisabledJobIsEnabled() {
        let out = "disabled services = {\n\t\"com.example.a\" => disabled\n\t\"pl.mateusz.corncontrol.dnscrypt-proxy\" => enabled\n\t\"com.example.old\" => true\n}\n"
        #expect(LaunchdOverrides.isDisabled("com.example.a", in: out))
        #expect(LaunchdOverrides.isDisabled("com.example.old", in: out))
        #expect(!LaunchdOverrides.isDisabled("pl.mateusz.corncontrol.dnscrypt-proxy", in: out))
        #expect(!LaunchdOverrides.isDisabled("pl.mateusz.corncontrol.dnscrypt-proxy.test", in: out))
    }

    @Test func plistRunsTheBinaryWithTheConfig() throws {
        let data = Data(ResolverJob.plist(paths: ResolverPaths(store: store, names: .test)).utf8)
        let plist = try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        #expect(plist["Label"] as? String == "pl.mateusz.corncontrol.dnscrypt-proxy.test")
        #expect(plist["ProgramArguments"] as? [String]
            == ["/var/corn-test/store/bin/dnscrypt-proxy", "-config", "/var/corn-test/store/resolver/dnscrypt-proxy.toml"])
        #expect(plist["KeepAlive"] as? Bool == true)
        #expect(plist["RunAtLoad"] as? Bool == true)
        #expect(ResolverPaths(store: store, names: .test).anchorRules.lastPathComponent == "corn_controld_test.pf")
    }

    @Test func resolverSettingsAreCheckedBeforeTheyReachPfOrTheConfig() {
        #expect(settings.problem == nil)
        #expect(Filter.protection.resolver?.problem == nil)
        #expect(ResolverSettings(upstream: "x'] ; y", bootstrap: ["192.0.2.1"], safeSearch: false).problem != nil)
        #expect(ResolverSettings(upstream: "ok", bootstrap: [], safeSearch: false).problem != nil)
        #expect(ResolverSettings(upstream: "ok", bootstrap: ["192.0.2.1 }\npass out all"], safeSearch: false).problem != nil)
        var f = Filter.protection
        f.resolver?.bootstrap = ["example.com"]
        #expect(f.problem == "Protection: “example.com” is not an IP address")
    }

    @Test func networksetupOutputIsRead() {
        let list = "An asterisk (*) denotes that a network service is disabled.\nWi-Fi\n*Thunderbolt Bridge\nUSB 10/100 LAN\n"
        #expect(NetworkServices.names(fromList: list) == ["Wi-Fi", "Thunderbolt Bridge", "USB 10/100 LAN"])
        #expect(NetworkServices.servers(fromGetDNS: "There aren't any DNS Servers set on Wi-Fi.\n").isEmpty)
        #expect(NetworkServices.servers(fromGetDNS: "127.0.0.1\n(Please note: Thunderbolt Bridge is currently disabled)\n") == ["127.0.0.1"])
        #expect(DnscryptReleaseCheck.signedFile("timestamp:1\tfile:dnscrypt-proxy-macos_arm64-2.1.21.zip\thashed")
            == "dnscrypt-proxy-macos_arm64-2.1.21.zip")
    }

    @Test func daemonArgumentsAllowTheTestSwitchesInDebugBuildsOnly() throws {
        #expect(try DaemonArguments.parse([], debug: false).mode == .production)
        #expect(throws: DaemonArguments.Failure.self) { try DaemonArguments.parse(["--dev", "/d", "--cooldown", "5"], debug: false) }
        #expect(throws: DaemonArguments.Failure.self) { try DaemonArguments.parse(["--dev", "/d", "--system"], debug: false) }
        #expect(throws: DaemonArguments.Failure.self) { try DaemonArguments.parse(["--dev", "/d", "--watch-binary"], debug: false) }
        let watching = try DaemonArguments.parse(["--dev", "/d", "--watch-binary"], debug: true)
        #expect(watching.watchBinary && watching.switches == ["--watch-binary"])
        #expect(throws: DaemonArguments.Failure.self) { try DaemonArguments.parse(["--dev", "/d", "--guard-delay", "5"], debug: false) }
        #expect(throws: DaemonArguments.Failure.self) { try DaemonArguments.parse(["--dev", "/d", "--guard-delay", "0"], debug: true) }
        let held = try DaemonArguments.parse(["--dev", "/d", "--watch-binary", "--guard-delay", "35"], debug: true)
        #expect(held.guardDelay == 35)
        #expect(try DaemonArguments.parse(["--dev-serve", "/d"] + held.switches, debug: true).guardDelay == 35)
        #expect(throws: DaemonArguments.Failure.self) { try DaemonArguments.parse(["--dev", "/d", "--cooldown", "-1"], debug: true) }
        #expect(throws: DaemonArguments.Failure.self) { try DaemonArguments.parse(["--cooldown", "5"], debug: true) }
        let a = try DaemonArguments.parse(["--dev", "/d", "--no-backstop", "--cooldown", "5", "--system"], debug: true)
        #expect(a.mode == .devLauncher(directory: "/d") && !a.backstop && a.cooldown == 5 && a.system)
        // The launcher hands its switches on to the daemon unchanged.
        let served = try DaemonArguments.parse(["--dev-serve", "/d"] + a.switches, debug: true)
        #expect(served.mode == .devServe(directory: "/d") && !served.backstop && served.cooldown == 5 && served.system)
        #expect(try DaemonArguments.parse(["--dev", "/d", "--no-backstop"], debug: false).switches == ["--no-backstop"])
    }
}

@Suite struct ResolverCooldownTests {
    let t0 = Date(timeIntervalSince1970: 1_000_000)
    let cooldown: TimeInterval = 30 * 60
    let list = ListSource(url: "https://lists.example/a.txt", format: .domains)
    let other = ListSource(url: "https://lists.example/b.txt", format: .domains)
    var adult: Filter { Filter(id: UUID(uuidString: "C0000000-0000-4000-8000-000000000001")!, name: "Adult", sources: [list], extraDomains: ["one.example"]) }

    func started(_ filters: [Filter]) -> ResolverCooldown {
        var c = ResolverCooldown()
        c.update(desired: filters, at: t0, cooldown: cooldown)
        return c
    }

    @Test func theFirstUpdateTakesTheFiltersAsTheyAre() {
        let c = started([adult])
        #expect(c.enforced == [adult])
        #expect(c.pending.isEmpty)
    }

    @Test func tighteningAppliesAtOnce() {
        var c = started([adult])
        var tighter = adult
        tighter.sources.append(other)
        tighter.extraDomains.append("two.example")
        tighter.name = "Renamed"
        c.update(desired: [tighter], at: t0 + 1, cooldown: cooldown)
        #expect(c.enforced == [tighter])
        #expect(c.pending.isEmpty)
        // A new filter that is on, too.
        let added = Filter(name: "New", extraDomains: ["new.example"])
        c.update(desired: [tighter, added], at: t0 + 2, cooldown: cooldown)
        #expect(c.enforced == [tighter, added])
    }

    @Test func switchingOffWaitsOutTheCooldown() {
        var c = started([adult])
        var off = adult
        off.enabled = false
        c.update(desired: [off], at: t0 + 60, cooldown: cooldown)
        #expect(c.enforced == [adult])
        #expect(c.appliesAt(cooldown: cooldown) == [adult.id: t0 + 60 + cooldown])
        c.update(desired: [off], at: t0 + 60 + cooldown - 1, cooldown: cooldown)
        #expect(c.enforced == [adult])
        c.update(desired: [off], at: t0 + 60 + cooldown, cooldown: cooldown)
        #expect(c.enforced == [off])
        #expect(c.pending.isEmpty)
    }

    @Test func switchingBackOnCancelsTheWait() {
        var c = started([adult])
        var off = adult
        off.enabled = false
        c.update(desired: [off], at: t0 + 60, cooldown: cooldown)
        c.update(desired: [adult], at: t0 + 120, cooldown: cooldown)
        #expect(c.enforced == [adult])
        #expect(c.pending.isEmpty)
        // Switching off again starts a new wait.
        c.update(desired: [off], at: t0 + 600, cooldown: cooldown)
        c.update(desired: [off], at: t0 + 60 + cooldown, cooldown: cooldown)
        #expect(c.enforced == [adult])
        c.update(desired: [off], at: t0 + 600 + cooldown, cooldown: cooldown)
        #expect(c.enforced == [off])
    }

    @Test func allowlistingWaitsButTheTighteningPartOfTheSameChangeDoesNot() {
        var c = started([adult])
        var mixed = adult
        mixed.allowlist = ["fine.example"]
        mixed.extraDomains = ["two.example"]  // one.example dropped, two.example added
        c.update(desired: [mixed], at: t0 + 10, cooldown: cooldown)
        let enforced = c.enforced?.first
        #expect(enforced?.allowlist == [])
        #expect(enforced?.extraDomains == ["two.example", "one.example"])
        #expect(enforced?.sources == [list])
        c.update(desired: [mixed], at: t0 + 10 + cooldown, cooldown: cooldown)
        #expect(c.enforced == [mixed])
    }

    @Test func furtherLooseningRestartsTheWaitAndTighteningThePendingChangeKeepsIt() {
        var c = started([adult])
        var fewer = adult
        fewer.extraDomains = []
        c.update(desired: [fewer], at: t0 + 10, cooldown: cooldown)
        // Tighten the waiting change: the wait keeps its start.
        var fewerPlus = fewer
        fewerPlus.extraDomains = ["three.example"]
        c.update(desired: [fewerPlus], at: t0 + 20, cooldown: cooldown)
        #expect(c.pending[adult.id]?.since == t0 + 10)
        // Loosen it further: the wait starts again.
        var none = fewerPlus
        none.sources = []
        c.update(desired: [none], at: t0 + 30, cooldown: cooldown)
        #expect(c.pending[adult.id]?.since == t0 + 30)
        c.update(desired: [none], at: t0 + 10 + cooldown, cooldown: cooldown)
        #expect(c.enforced?.first?.sources == [list])
        c.update(desired: [none], at: t0 + 30 + cooldown, cooldown: cooldown)
        #expect(c.enforced == [none])
    }

    @Test func deletingAFilterWaitsUnlessItWasOff() {
        let off = Filter(name: "Off", enabled: false, extraDomains: ["off.example"])
        var c = started([adult, off])
        c.update(desired: [], at: t0 + 10, cooldown: cooldown)
        #expect(c.enforced == [adult])
        c.update(desired: [], at: t0 + 10 + cooldown, cooldown: cooldown)
        #expect(c.enforced == [])
    }

    @Test func changingTheResolverSettingsWaits() {
        var p = Filter.protection
        p.sources = []
        var c = started([p])
        var moved = p
        moved.resolver?.upstream = "elsewhere"
        c.update(desired: [moved], at: t0 + 10, cooldown: cooldown)
        #expect(c.enforced?.first?.resolver?.upstream == "cleanbrowsing-adult")
        c.update(desired: [moved], at: t0 + 10 + cooldown, cooldown: cooldown)
        #expect(c.enforced?.first?.resolver?.upstream == "elsewhere")
    }

    @Test func aRestartedDaemonKeepsTheWait() throws {
        var c = started([adult])
        var off = adult
        off.enabled = false
        c.update(desired: [off], at: t0 + 10, cooldown: cooldown)
        var restored = try JSONDecoder().decode(ResolverCooldown.self, from: JSONEncoder().encode(c))
        #expect(restored == c)
        restored.update(desired: [off], at: t0 + 20, cooldown: cooldown)
        #expect(restored.enforced == [adult])
        restored.update(desired: [off], at: t0 + 10 + cooldown, cooldown: cooldown)
        #expect(restored.enforced == [off])
    }
}

/// Records every system call; answers from its fields.
final class FakeResolverSystem: ResolverSystem, @unchecked Sendable {
    var calls: [String] = []
    var script: String?
    var version: String?
    var installFails = false
    var loaded = false
    var answers = false
    var anchor = false
    var pinned = false
    let fakeFlags = FakeFlags()
    var flags: any FileFlags { fakeFlags }

    func scriptInstall() -> String? { script }
    func binaryVersion(_ binary: URL) -> String? { version }
    func installBinary(_ binary: URL) throws -> String {
        calls.append("install")
        if installFails { throw Minisign.Failure(description: "bad signature") }
        version = "2.1.21"
        return "2.1.21"
    }
    var configRejected = false
    func checkConfig(binary: URL, config: URL) throws {
        calls.append("check")
        if configRejected { throw Minisign.Failure(description: "bad config") }
    }
    func serviceLoaded(_ label: String) -> Bool { loaded }
    func loadService(_ label: String, plist: URL) throws { calls.append("load \(label)"); loaded = true }
    var restartFails = false
    var reloadFails = false
    func restartService(_ label: String) throws {
        calls.append("restart")
        if restartFails { throw Minisign.Failure(description: "kickstart failed") }
    }
    func reloadService(_ label: String) throws {
        calls.append("reload")
        if reloadFails { throw Minisign.Failure(description: "kill failed") }
    }
    func unloadService(_ label: String) throws { calls.append("unload"); loaded = false }
    func resolverAnswers() -> Bool { answers }
    func pinDNS() throws -> Bool {
        defer { pinned = true }
        if !pinned { calls.append("pin") }
        return !pinned
    }
    func unpinDNS() throws { calls.append("unpin"); pinned = false }
    func anchorLoaded(_ name: String) -> Bool { anchor }
    func anchorPresent(_ name: String) -> Bool { anchor }
    func loadAnchor(_ name: String, rules: URL) throws { calls.append("anchor \(name)"); anchor = true }
    var unanchorFails = false
    func unloadAnchor(_ name: String) throws {
        calls.append("unanchor")
        if unanchorFails { throw Minisign.Failure(description: "pfctl -F rules failed") }
        anchor = false
    }
    /// pf is on (enabled by someone else) unless a test says otherwise.
    var pfOn = true
    /// Enable references held, as pf lists them.
    var references: [PFReference] = []
    /// `pfctl -s References` can't be read.
    var referencesUnreadable = false
    /// `pfctl -X` fails for a reason other than an unknown token.
    var releaseFails = false
    var boot: Int? = 1_700_000_000
    private var nextToken = 1000
    func pfEnabled() -> Bool { pfOn }
    func enablePF() throws -> PFReference {
        nextToken += 1
        calls.append("enable")
        let reference = PFReference(token: "\(nextToken)", pid: Int32(nextToken + 4000), process: "pfctl")
        references.append(reference)
        pfOn = true
        return reference
    }
    func pfReferences() -> [PFReference]? { referencesUnreadable ? nil : references }
    func bootTime() -> Int? { boot }
    func releasePF(token: String) throws {
        calls.append("release \(token)")
        if releaseFails { throw Minisign.Failure(description: "can't open /dev/pf") }
        guard let i = references.firstIndex(where: { $0.token == token }) else { throw Minisign.Failure(description: "pf: token invalid") }
        references.remove(at: i)
        if references.isEmpty { pfOn = false }
    }
}

/// Keeps the immutable flag in memory and refuses writes to flagged files the way the kernel would.
final class FakeFlags: FileFlags, @unchecked Sendable {
    var immutable: Set<String> = []
    var log: [String] = []
    /// Setting uchg on a file with this name throws.
    var failing: String?
    func setImmutable(_ url: URL, _ on: Bool) throws {
        log.append("\(on ? "uchg" : "nouchg") \(url.lastPathComponent)")
        if on, url.lastPathComponent == failing { throw Minisign.Failure(description: "uchg refused") }
        if on { immutable.insert(url.path) } else { immutable.remove(url.path) }
    }
    func isImmutable(_ url: URL) -> Bool { immutable.contains(url.path) }
}

@Suite struct ResolverGuardTests {
    func temporaryStore() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("corn-control-test-\(UUID().uuidString)", isDirectory: true)
    }

    @Test func devModeOnlyWritesTheFiles() throws {
        let dir = temporaryStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let g = ResolverGuard(paths: ResolverPaths(store: dir), system: nil)
        g.reconcile(settings: settings, at: Date())
        #expect(g.state == .filesOnly)
        let names = try FileManager.default.contentsOfDirectory(atPath: g.paths.directory.path).sorted()
        #expect(names == ["corn_controld.pf", "dnscrypt-proxy.toml", "pl.mateusz.corncontrol.dnscrypt-proxy.plist"])
        #expect(try String(contentsOf: g.paths.anchorRules, encoding: .utf8) == PFAnchor.render(bootstrap: settings.bootstrap))
        g.reconcile(settings: nil, at: Date())
        #expect(g.state == .noProtection)
    }

    @Test func theScriptInstallKeepsTheDaemonOffTheSystem() {
        let dir = temporaryStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let system = FakeResolverSystem()
        system.script = "launchd job local.corn-control.dnscrypt-proxy is loaded"
        system.anchor = true
        system.loaded = true
        let g = ResolverGuard(paths: ResolverPaths(store: dir), system: system)
        g.reconcile(settings: settings, at: Date())
        g.reconcile(settings: nil, at: Date())
        #expect(g.state == .scriptInstall("launchd job local.corn-control.dnscrypt-proxy is loaded"))
        #expect(system.calls.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: g.paths.config.path))
    }

    @Test func pfAndDNSWaitUntilTheResolverAnswers() throws {
        let dir = temporaryStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let system = FakeResolverSystem()
        let g = ResolverGuard(paths: ResolverPaths(store: dir), system: system)
        g.reconcile(settings: settings, at: Date())
        #expect(system.calls == ["install", "check", "load pl.mateusz.corncontrol.dnscrypt-proxy"])
        #expect(g.state == .starting)
        system.answers = true
        g.reconcile(settings: settings, at: Date())
        #expect(system.calls.suffix(2) == ["pin", "anchor corn_controld"])
        #expect(g.state == .running)
        // Nothing changed: nothing to do.
        let before = system.calls
        g.reconcile(settings: settings, at: Date())
        #expect(system.calls == before)
        // The config, the rules, the plist, the binary and the files the service reads are immutable.
        for f in g.paths.lockedFiles { #expect(system.fakeFlags.immutable.contains(f.path), "\(f.lastPathComponent)") }
    }

    @Test func aChangedListFileIsRereadWithoutARestartAndAChangedConfigRestarts() {
        let dir = temporaryStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let system = FakeResolverSystem()
        system.answers = true
        let g = ResolverGuard(paths: ResolverPaths(store: dir), system: system)
        g.reconcile(settings: settings, at: Date())
        system.calls = []
        g.reconcile(settings: settings, reload: true, at: Date())
        #expect(system.calls == ["reload"])
        #expect(g.state == .running)
        // New bootstrap addresses rewrite the config and the rules: restart, then the rules are reloaded.
        var moved = settings
        moved.bootstrap = ["192.0.2.99"]
        system.calls = []
        g.reconcile(settings: moved, at: Date())
        g.reconcile(settings: moved, at: Date())
        #expect(system.calls == ["check", "restart", "anchor corn_controld"])
        // A config the binary rejects is never loaded.
        moved.bootstrap = ["192.0.2.100"]
        system.configRejected = true
        system.calls = []
        g.reconcile(settings: moved, at: Date())
        #expect(system.calls == ["check"])
        #expect(g.state == .failed("bad config"))
        // It stays due: the next pass checks again, and restarts once the config passes.
        system.calls = []
        g.reconcile(settings: moved, at: Date())
        #expect(system.calls == ["check"])
        system.configRejected = false
        g.reconcile(settings: moved, at: Date())
        #expect(system.calls == ["check", "check", "restart"])
    }

    @Test func aFailedRestartOrReloadStaysDueUntilItWorks() {
        let dir = temporaryStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let system = FakeResolverSystem()
        system.answers = true
        let g = ResolverGuard(paths: ResolverPaths(store: dir), system: system)
        g.reconcile(settings: settings, at: Date())
        // A failed restart is tried again by a later pass with nothing new to report.
        var moved = settings
        moved.bootstrap = ["192.0.2.99"]
        system.restartFails = true
        system.calls = []
        g.reconcile(settings: moved, at: Date())
        #expect(g.state == .failed("kickstart failed"))
        #expect(g.restartPending)
        system.restartFails = false
        g.reconcile(settings: moved, at: Date())
        #expect(system.calls == ["check", "restart", "check", "restart"])
        #expect(!g.restartPending)
        // A reload that can't be signalled falls back to a restart; if that fails too, the restart stays due.
        system.reloadFails = true
        system.restartFails = true
        system.calls = []
        g.reconcile(settings: moved, reload: true, at: Date())
        #expect(system.calls == ["reload", "restart"])
        #expect(g.restartPending)
        system.restartFails = false
        g.reconcile(settings: moved, at: Date())
        #expect(system.calls == ["reload", "restart", "check", "restart"])
        #expect(!g.restartPending && !g.reloadPending)
        // Nor does a failed reload get forgotten when the restart works at once.
        system.calls = []
        g.reconcile(settings: moved, reload: true, at: Date())
        #expect(system.calls == ["reload", "restart"])
        #expect(!g.restartPending && !g.reloadPending)
    }

    @Test(arguments: ["dnscrypt-proxy.toml", "pl.mateusz.corncontrol.dnscrypt-proxy.plist", "corn_controld.pf"])
    func aWriteThatFailsAfterANewConfigKeepsTheRestartDue(failing: String) {
        let dir = temporaryStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let system = FakeResolverSystem()
        system.answers = true
        let g = ResolverGuard(paths: ResolverPaths(store: dir), system: system)
        g.reconcile(settings: settings, at: Date())
        #expect(g.state == .running)
        // The new config is on disk, then a later step of the same write throws (the config's own uchg,
        // the plist's or the rules').
        var moved = settings
        moved.bootstrap = ["192.0.2.99"]
        system.fakeFlags.failing = failing
        system.calls = []
        g.reconcile(settings: moved, at: Date())
        #expect(g.state == .failed("can't write the resolver's files: uchg refused"))
        #expect(g.restartPending)
        #expect(system.calls.isEmpty)
        // The next pass finds the config already on disk, yet still restarts, then loads the new rules.
        system.fakeFlags.failing = nil
        g.reconcile(settings: moved, at: Date())
        g.reconcile(settings: moved, at: Date())
        #expect(system.calls == ["check", "restart", "anchor corn_controld"])
        #expect(!g.restartPending && g.state == .running)
    }

    @Test func aBlockedProbeAnswerCountsAsAResolverThatAnswers() {
        let blocked = """
            ; <<>> DiG 9.10.6 <<>> +time=2 +tries=1 @127.0.0.1 apple.com A
            ;; global options: +cmd
            ;; Got answer:
            ;; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 4242
            ;; flags: qr rd ra; QUERY: 1, ANSWER: 1, AUTHORITY: 0, ADDITIONAL: 0

            ;; ANSWER SECTION:
            apple.com.		10	IN	HINFO	"This query has been locally blocked" "by dnscrypt-proxy"
            """
        #expect(DNSProbe.answered(blocked))
        #expect(DNSProbe.answered(blocked.replacingOccurrences(of: "NOERROR", with: "NXDOMAIN")))
        #expect(!DNSProbe.answered(blocked.replacingOccurrences(of: "NOERROR", with: "SERVFAIL")))
        #expect(!DNSProbe.answered(";; connection timed out; no servers could be reached\n"))
        #expect(!DNSProbe.answered(";; communications error to 127.0.0.1#53: connection refused\n"))
    }

    @Test func pfAndTheServiceGoOnlyWhenNoEnforcedFilterHasResolverSettings() {
        let dir = temporaryStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let system = FakeResolverSystem()
        system.answers = true
        let g = ResolverGuard(paths: ResolverPaths(store: dir), system: system)
        g.reconcile(settings: settings, at: Date())
        // The service not answering for a moment never takes pf down.
        system.answers = false
        g.reconcile(settings: settings, at: Date())
        #expect(system.anchor && system.loaded)
        system.calls = []
        g.reconcile(settings: nil, at: Date())
        #expect(system.calls == ["unanchor", "unpin", "unload"])
        #expect(g.state == .noProtection)
    }

    @Test func aPfThatWasOffIsEnabledByOurReferenceAndOffAgainWhenTheResolverGoes() throws {
        let dir = temporaryStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let system = FakeResolverSystem()
        system.answers = true
        system.pfOn = false
        let g = ResolverGuard(paths: ResolverPaths(store: dir), system: system)
        g.reconcile(settings: settings, at: Date())
        #expect(system.calls.suffix(2) == ["anchor corn_controld", "enable"])
        #expect(try tokens(g) == ["1001"])
        #expect(try String(contentsOf: g.paths.pfTokens, encoding: .utf8) == "1001 5001 1700000000 pfctl\n")
        g.reconcile(settings: settings, at: Date())
        #expect(system.calls.filter { $0 == "enable" }.count == 1)
        // pf switched off by hand: a new reference, both kept.
        system.pfOn = false
        system.references = []
        g.reconcile(settings: settings, at: Date())
        #expect(try tokens(g) == ["1001", "1002"])
        // A new daemon (same store) takes the resolver down: the anchor goes, the reference pf still lists
        // is released, the one it dropped is forgotten without -X, and pf is off as it was.
        let next = ResolverGuard(paths: ResolverPaths(store: dir), system: system)
        system.calls = []
        next.reconcile(settings: nil, at: Date())
        #expect(system.calls == ["release 1002", "unanchor", "unpin", "unload"])
        #expect(!system.pfOn && !system.anchor)
        #expect(!FileManager.default.fileExists(atPath: g.paths.pfTokens.path))
        // Nothing left to release on the next pass.
        system.calls = []
        next.reconcile(settings: nil, at: Date())
        #expect(system.calls.isEmpty)
    }

    func tokens(_ g: ResolverGuard) throws -> [String] { try PFEnableReferences.read(g.paths.pfTokens).map(\.token) }

    /// Writes the resolver's files (a pass before it answers), then makes its directory read-only, so
    /// saving the references file fails while reading it still works.
    func blockReferenceFile(_ g: ResolverGuard, _ system: FakeResolverSystem) throws {
        system.answers = false
        g.reconcile(settings: settings, at: Date())
        system.answers = true
        try setWritable(g, false)
    }

    func setWritable(_ g: ResolverGuard, _ on: Bool) throws {
        try FileManager.default.setAttributes([.posixPermissions: on ? 0o755 : 0o555], ofItemAtPath: g.paths.directory.path)
    }

    @Test func aReferenceWhoseSaveFailedIsKeptAndSavedLater() throws {
        let dir = temporaryStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let system = FakeResolverSystem()
        system.answers = true
        system.pfOn = false
        let g = ResolverGuard(paths: ResolverPaths(store: dir), system: system)
        try blockReferenceFile(g, system)
        defer { try? setWritable(g, true) }
        g.reconcile(settings: settings, at: Date())
        guard case .failed(let why) = g.state else { Issue.record("state \(g.state)"); return }
        #expect(why.hasPrefix("can't keep pf's enable reference on disk"))
        #expect(system.pfOn && system.references.map(\.token) == ["1001"])
        // Still failing: no second reference, the same one waits.
        g.reconcile(settings: settings, at: Date())
        #expect(system.calls.filter { $0 == "enable" }.count == 1)
        // The next pass that can write saves it, so a later daemon can release it.
        try setWritable(g, true)
        g.reconcile(settings: settings, at: Date())
        #expect(g.state == .running)
        #expect(try tokens(g) == ["1001"])
        system.calls = []
        ResolverGuard(paths: ResolverPaths(store: dir), system: system).reconcile(settings: nil, at: Date())
        #expect(system.calls.contains("release 1001") && !system.pfOn)
    }

    @Test func anUpdateExitSavesAPendingReferenceOnTheGuardsQueueOrStays() throws {
        let dir = temporaryStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let system = FakeResolverSystem()
        system.answers = true
        system.pfOn = false
        let g = ResolverGuard(paths: ResolverPaths(store: dir), system: system)
        try blockReferenceFile(g, system)
        defer { try? setWritable(g, true) }
        // The last pass before the exit enables pf but can't save the reference.
        g.reconcile(settings: settings, at: Date())
        #expect(system.references.map(\.token) == ["1001"] && !FileManager.default.fileExists(atPath: g.paths.pfTokens.path))
        let guardQueue = DispatchQueue(label: "test.guard")
        var saved: [String] = []
        func handOff() -> UpdateHandoff.Outcome {
            UpdateHandoff.prepare(blocked: nil, drain: { try guardQueue.sync { try g.handOver() } }, now: { Date() },
                                  saves: [("the state", { _ in saved.append("state") })])
        }
        // While the disk refuses it, the daemon stays and saves nothing else.
        guard case let .stay(why) = handOff() else { Issue.record("exited with the reference unsaved"); return }
        #expect(why.hasPrefix("can't hand over the resolver: can't keep pf's enable reference on disk"))
        #expect(saved.isEmpty)
        // The next try, with the disk writable, saves it and exits.
        try setWritable(g, true)
        #expect(handOff() == .exit)
        #expect(saved == ["state"])
        #expect(try tokens(g) == ["1001"])
        // Nothing pending: handing over again changes nothing.
        try g.handOver()
        // The new daemon's guard reads it from disk: no second reference, and it is released when the resolver goes.
        let next = ResolverGuard(paths: ResolverPaths(store: dir), system: system)
        system.calls = []
        next.reconcile(settings: settings, at: Date())
        #expect(next.state == .running && !system.calls.contains("enable"))
        next.reconcile(settings: nil, at: Date())
        #expect(system.calls.contains("release 1001") && !system.pfOn)
    }

    @Test func aReferenceWhoseSaveFailedIsSavedOnceTheDiskTakesItEvenWhileDNSIsDown() throws {
        let dir = temporaryStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let system = FakeResolverSystem()
        system.answers = true
        system.pfOn = false
        let g = ResolverGuard(paths: ResolverPaths(store: dir), system: system)
        try blockReferenceFile(g, system)
        defer { try? setWritable(g, true) }
        g.reconcile(settings: settings, at: Date())
        #expect(system.references.count == 1 && !FileManager.default.fileExists(atPath: g.paths.pfTokens.path))
        // The resolver stops answering and the disk takes writes again: the pass returns early, yet saves.
        system.answers = false
        try setWritable(g, true)
        g.reconcile(settings: settings, at: Date())
        #expect(g.state == .starting)
        #expect(try tokens(g) == ["1001"])
        // So a daemon that restarts now can still release it.
        system.calls = []
        ResolverGuard(paths: ResolverPaths(store: dir), system: system).reconcile(settings: nil, at: Date())
        #expect(system.calls.contains("release 1001") && !system.pfOn)
    }

    @Test func anAnchorThatCantBeRemovedDoesntKeepOurReference() throws {
        let dir = temporaryStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let system = FakeResolverSystem()
        system.answers = true
        system.pfOn = false
        let g = ResolverGuard(paths: ResolverPaths(store: dir), system: system)
        g.reconcile(settings: settings, at: Date())
        system.unanchorFails = true
        system.calls = []
        g.reconcile(settings: nil, at: Date())
        #expect(system.calls == ["release 1001", "unanchor"])
        #expect(!system.pfOn && !FileManager.default.fileExists(atPath: g.paths.pfTokens.path))
    }

    @Test func aReferenceThatWasNeverSavedIsStillReleasedWhenTheResolverGoes() throws {
        let dir = temporaryStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let system = FakeResolverSystem()
        system.answers = true
        system.pfOn = false
        let g = ResolverGuard(paths: ResolverPaths(store: dir), system: system)
        try blockReferenceFile(g, system)
        defer { try? setWritable(g, true) }
        g.reconcile(settings: settings, at: Date())
        #expect(system.references.count == 1 && !FileManager.default.fileExists(atPath: g.paths.pfTokens.path))
        system.calls = []
        g.reconcile(settings: nil, at: Date())
        #expect(system.calls == ["release 1001", "unanchor", "unpin", "unload"])
        #expect(!system.pfOn)
    }

    @Test func aFailedReleaseIsKeptAndTriedAgainAlsoByANewDaemon() throws {
        let dir = temporaryStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let system = FakeResolverSystem()
        system.answers = true
        system.pfOn = false
        let g = ResolverGuard(paths: ResolverPaths(store: dir), system: system)
        g.reconcile(settings: settings, at: Date())
        system.releaseFails = true
        system.calls = []
        g.reconcile(settings: nil, at: Date())
        #expect(system.calls == ["release 1001", "unanchor", "unpin", "unload"])
        #expect(try system.pfOn && tokens(g) == ["1001"])
        // The next pass tries again.
        system.calls = []
        g.reconcile(settings: nil, at: Date())
        #expect(system.calls == ["release 1001"])
        // While pf's listing can't be read, nothing is released and nothing forgotten.
        system.releaseFails = false
        system.referencesUnreadable = true
        system.calls = []
        g.reconcile(settings: nil, at: Date())
        #expect(try system.calls.isEmpty && tokens(g) == ["1001"])
        // A restarted daemon finds it on disk and releases it.
        system.referencesUnreadable = false
        ResolverGuard(paths: ResolverPaths(store: dir), system: system).reconcile(settings: nil, at: Date())
        #expect(system.calls == ["release 1001"])
        #expect(!system.pfOn && !FileManager.default.fileExists(atPath: g.paths.pfTokens.path))
    }

    @Test func aStoredTokenThatIsNoLongerOursIsNeverReleased() throws {
        let dir = temporaryStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let system = FakeResolverSystem()
        system.answers = true
        system.pfOn = false
        let g = ResolverGuard(paths: ResolverPaths(store: dir), system: system)
        g.reconcile(settings: settings, at: Date())
        // pf dropped ours and another process's reference got the same token value.
        for someoneElses in [PFReference(token: "1001", pid: 777, process: "pfctl"),
                             // Even the same pid, under another process name, is not ours.
                             PFReference(token: "1001", pid: 5001, process: "otherd")] {
            try PFEnableReferences.write([PFEnableReference(PFReference(token: "1001", pid: 5001, process: "pfctl"), boot: system.boot)],
                                         to: g.paths.pfTokens)
            system.references = [someoneElses]
            system.calls = []
            ResolverGuard(paths: ResolverPaths(store: dir), system: system).reconcile(settings: nil, at: Date())
            #expect(!system.calls.contains { $0.hasPrefix("release") })
            #expect(system.references == [someoneElses] && system.pfOn)
            #expect(!FileManager.default.fileExists(atPath: g.paths.pfTokens.path))
        }
    }

    @Test func tokensFromAnEarlierBootAreDroppedUnreleased() throws {
        let dir = temporaryStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let system = FakeResolverSystem()
        system.answers = true
        system.pfOn = false
        let g = ResolverGuard(paths: ResolverPaths(store: dir), system: system)
        g.reconcile(settings: settings, at: Date())
        // After a reboot even a listed token with the same pid is someone else's.
        system.boot = 1_800_000_000
        system.calls = []
        let next = ResolverGuard(paths: ResolverPaths(store: dir), system: system)
        next.reconcile(settings: nil, at: Date())
        #expect(!system.calls.contains { $0.hasPrefix("release") })
        #expect(!FileManager.default.fileExists(atPath: g.paths.pfTokens.path))
        // With the resolver running, a stale file is cleaned up too and the new reference is the only one.
        try PFEnableReferences.write([PFEnableReference(PFReference(token: "9", pid: 9, process: "pfctl"), boot: 1_700_000_000)], to: g.paths.pfTokens)
        system.pfOn = false
        system.references = []
        ResolverGuard(paths: ResolverPaths(store: dir), system: system).reconcile(settings: settings, at: Date())
        #expect(try tokens(g) == ["1002"])
    }

    @Test func aPfSomeoneElseEnabledIsNeitherReferencedNorTurnedOff() {
        let dir = temporaryStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let system = FakeResolverSystem()
        system.answers = true
        let g = ResolverGuard(paths: ResolverPaths(store: dir), system: system)
        g.reconcile(settings: settings, at: Date())
        #expect(!system.calls.contains("enable"))
        g.reconcile(settings: nil, at: Date())
        #expect(!system.calls.contains { $0.hasPrefix("release") })
        #expect(system.pfOn && !system.anchor)
    }

    @Test func aFailedInstallIsReportedAndTriedAgainLater() {
        let dir = temporaryStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let system = FakeResolverSystem()
        system.installFails = true
        let g = ResolverGuard(paths: ResolverPaths(store: dir), system: system)
        let now = Date()
        g.reconcile(settings: settings, at: now)
        g.reconcile(settings: settings, at: now + 60)
        #expect(system.calls == ["install"])
        #expect(g.state == .failed("can't install dnscrypt-proxy: bad signature"))
        g.reconcile(settings: settings, at: now + g.installRetry)
        #expect(system.calls == ["install", "install"])
    }

    @Test func unusableSettingsStartNothing() {
        let dir = temporaryStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let system = FakeResolverSystem()
        let g = ResolverGuard(paths: ResolverPaths(store: dir), system: system)
        g.reconcile(settings: ResolverSettings(upstream: "ok", bootstrap: [], safeSearch: false), at: Date())
        #expect(system.calls.isEmpty)
        if case .failed = g.state {} else { Issue.record("expected a failure, got \(g.state)") }
    }

    @Test func immutableFilesAreUnlockedOnlyForTheirWrite() throws {
        let dir = temporaryStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let flags = FakeFlags()
        let writer = ResolverWriter(directory: dir, flags: flags)
        try writer.write(ResolverFiles.render(filters: [], lists: { _ in nil }, blockDomains: ["a.example"]))
        // Only the files the service reads are locked.
        #expect(flags.immutable == Set(ResolverFiles.servedFiles.map { dir.appendingPathComponent($0).path }))
        flags.log = []
        try writer.write(ResolverFiles.render(filters: [], lists: { _ in nil }, blockDomains: ["b.example"]))
        #expect(flags.log == ["uchg allowed-names.txt", "uchg cloaking-rules.txt",
                              "nouchg resolver-blocked-names.txt", "uchg resolver-blocked-names.txt"])
    }
}

@Suite struct MinisignTests {
    func hex(_ bytes: [UInt8]) -> String { bytes.map { String(format: "%02x", $0) }.joined() }

    @Test func blake2bMatchesTheReferenceVectors() {
        #expect(hex(BLAKE2b.hash(Data())) == "786a02f742015903c6c6fd852552d272912f4740e15847618a86e217f71f5419d25e1031afee585313896444934eb04b903a685b1448b755d56f701afe9be2ce")
        #expect(hex(BLAKE2b.hash(Data("abc".utf8))) == "ba80a53f981c4d0d6a2797b69f12f6e94c212f14685ac4b74b12bb6fdbffa2d17d87c5392aab792dc252d5de4533cc9518d38aa8dbf1925ab92386edd4009923")
        // Exactly one block, and one byte more: the last-block rule.
        #expect(hex(BLAKE2b.hash(Data(repeating: 0, count: 128))) != hex(BLAKE2b.hash(Data(repeating: 0, count: 129))))
        #expect(hex(BLAKE2b.hash(Data("The quick brown fox jumps over the lazy dog".utf8))) == "a8add4bdddfd93e4877d2746e62817b116364a1fa7bc148d95090bc7333b3673f82401cf7aa2e4cb1ecd90296e3f14cb5413f8ed77be73045b13914cdcd6a918")
    }

    /// A minisign signature made with a throwaway key (synthetic, the same format as the release files).
    func sign(_ data: Data, comment: String, hashed: Bool, key: Curve25519.Signing.PrivateKey, keyID: [UInt8]) throws -> (sig: String, pub: String) {
        let message = hashed ? Data(BLAKE2b.hash(data)) : data
        let s = try key.signature(for: message)
        let sigLine = (Data((hashed ? "ED" : "Ed").utf8) + Data(keyID) + s).base64EncodedString()
        let global = try key.signature(for: s + Data(comment.utf8)).base64EncodedString()
        let pub = (Data("Ed".utf8) + Data(keyID) + key.publicKey.rawRepresentation).base64EncodedString()
        return ("untrusted comment: test\n\(sigLine)\ntrusted comment: \(comment)\n\(global)\n", pub)
    }

    @Test func signaturesAreCheckedOverTheFileAndTheTrustedComment() throws {
        let key = Curve25519.Signing.PrivateKey()
        let id: [UInt8] = [1, 2, 3, 4, 5, 6, 7, 8]
        let data = Data("synthetic release".utf8)
        for hashed in [true, false] {
            let (sig, pub) = try sign(data, comment: "timestamp:1\tfile:x.zip\thashed", hashed: hashed, key: key, keyID: id)
            #expect(try Minisign.verify(data, signature: sig, publicKey: pub) == "timestamp:1\tfile:x.zip\thashed")
            #expect(throws: Minisign.Failure.self) { try Minisign.verify(Data("tampered".utf8), signature: sig, publicKey: pub) }
            let forged = sig.replacingOccurrences(of: "file:x.zip", with: "file:y.zip")
            #expect(throws: Minisign.Failure.self) { try Minisign.verify(data, signature: forged, publicKey: pub) }
        }
        // Another key, or the right key ID with another key's signature.
        let (sig, _) = try sign(data, comment: "c", hashed: true, key: key, keyID: id)
        let (_, otherPub) = try sign(data, comment: "c", hashed: true, key: Curve25519.Signing.PrivateKey(), keyID: id)
        #expect(throws: Minisign.Failure.self) { try Minisign.verify(data, signature: sig, publicKey: otherPub) }
        #expect(throws: Minisign.Failure.self) { try Minisign.verify(data, signature: sig, publicKey: Minisign.dnscryptReleaseKey) }
    }

    /// The real release, when `CORN_DNSCRYPT_ZIP` names a downloaded zip with its `.minisig` beside it.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CORN_DNSCRYPT_ZIP"] != nil))
    func theOfficialReleaseVerifies() throws {
        let zip = URL(fileURLWithPath: ProcessInfo.processInfo.environment["CORN_DNSCRYPT_ZIP"]!)
        let sig = try String(contentsOf: zip.appendingPathExtension("minisig"), encoding: .utf8)
        let comment = try Minisign.verify(try Data(contentsOf: zip), signature: sig, publicKey: Minisign.dnscryptReleaseKey)
        #expect(DnscryptReleaseCheck.signedFile(comment) == zip.lastPathComponent)
    }
}
