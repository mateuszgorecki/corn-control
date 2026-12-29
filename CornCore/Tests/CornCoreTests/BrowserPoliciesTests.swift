import Foundation
import Testing

@testable import CornCore

/// The installer script at the repository root, which wrote these policies before the daemon.
private let scriptURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("corn-control-macos.sh")

/// The key paths a policy sets, joined with dots, and their values.
private func flatten(_ policy: DomainPolicy) -> [String: Any] {
    Dictionary(uniqueKeysWithValues: policy.settings.map { ($0.path.joined(separator: "."), $0.value.plist) })
}

/// Whether two property list values are equal (`NSObject.isEqual` doesn't compare Swift values on Linux).
private func sameValue(_ a: Any?, _ b: Any) -> Bool {
    #if canImport(Darwin)
    (a as? NSObject)?.isEqual(b) == true
    #else
    guard let a, let x = try? JSONSerialization.data(withJSONObject: [a], options: .sortedKeys),
          let y = try? JSONSerialization.data(withJSONObject: [b], options: .sortedKeys) else { return false }
    return x == y
    #endif
}

private func sameDictionary(_ a: [String: Any], _ b: [String: Any]) -> Bool {
    #if canImport(Darwin)
    NSDictionary(dictionary: a).isEqual(to: b)
    #else
    PolicyGuard.sameValues(a, b)
    #endif
}

private func plist(_ data: Data) -> [String: Any]? { PolicyGuard.dictionary(data) }

@Suite struct BrowserPoliciesTests {
    @Test func targetsEveryBrowserFamilyOnce() {
        #expect(BrowserPolicies.production.map(\.domain) == [
            "org.mozilla.firefox", "app.zen-browser.zen",
            "com.google.Chrome", "org.chromium.Chromium", "com.brave.Browser", "com.microsoft.Edge",
        ])
        #expect(Set(BrowserPolicies.test.map(\.domain)).isDisjoint(with: BrowserPolicies.production.map(\.domain)))
    }

    @Test func geckoAndChromiumKeysAreTheScriptsWithoutPageBlocklists() {
        let gecko = flatten(BrowserPolicies.gecko("org.mozilla.firefox"))
        #expect(Set(gecko.keys) == ["EnterprisePoliciesEnabled", "DNSOverHTTPS", "ExtensionSettings.*.blocked_permissions",
                                    "Proxy", "IPProtectionAvailable"])
        let chrome = flatten(BrowserPolicies.chromium("com.google.Chrome"))
        #expect(Set(chrome.keys) == ["DnsOverHttpsMode", "BuiltInDnsClientEnabled", "ForceGoogleSafeSearch", "ForceYouTubeRestrict",
                                     "ExtensionSettings.*.blocked_permissions", "ProxySettings"])
        let brave = flatten(BrowserPolicies.chromium("com.brave.Browser"))
        #expect(Set(brave.keys) == Set(chrome.keys).union(["BraveVPNDisabled", "TorDisabled"]))
        for policy in BrowserPolicies.production + BrowserPolicies.test {
            let keys = flatten(policy).keys
            #expect(!keys.contains { $0.hasPrefix("URLBlocklist") || $0.hasPrefix("WebsiteFilter") })
        }
    }

    /// Reads the script's `apply_policy` calls and compares every key path and value with ours.
    @Test(.enabled(if: FileManager.default.fileExists(atPath: scriptURL.path)))
    func keysAndValuesMatchTheScriptLineByLine() throws {
        let lines = try String(contentsOf: scriptURL, encoding: .utf8).components(separatedBy: "\n")
        func array(_ name: String) throws -> [String] {
            let line = try #require(lines.first { $0.hasPrefix("\(name)=(") })
            return line.dropFirst(name.count + 2).prefix { $0 != ")" }.split(separator: " ").map(String.init)
        }
        func unquote(_ s: Substring) -> String {
            s.count >= 2 && s.first == "'" && s.last == "'" ? String(s.dropFirst().dropLast()) : String(s)
        }
        // The two `apply_policy "$dom" \` calls, Gecko's first.
        var calls: [[String: String]] = []
        var current: [String: String]?
        for line in lines {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t == #"apply_policy "$dom" \"# { current = [:]; continue }
            guard current != nil else { continue }
            let body = t.hasSuffix("\\") ? String(t.dropLast()).trimmingCharacters(in: .whitespaces) : t
            let parts = body.split(separator: " ", maxSplits: 1)
            if parts.count == 2, !parts[0].hasPrefix("$") {
                current![unquote(parts[0])] = unquote(parts[1])
            }
            if !t.hasSuffix("\\") { calls.append(current!); current = nil }
        }
        try #require(calls.count == 2)
        let braveLine = try #require(lines.first { $0.contains("brave_extra=(B") })
        let braveTokens = braveLine.split(separator: "(", maxSplits: 1)[1].prefix { $0 != ")" }.split(separator: " ")
        var braveExtra: [String: String] = [:]
        for i in stride(from: 0, to: braveTokens.count - 1, by: 2) { braveExtra[String(braveTokens[i])] = String(braveTokens[i + 1]) }
        #expect(braveExtra.keys.sorted() == ["BraveVPNDisabled", "TorDisabled"])

        let pageBlocklists: Set<String> = ["WebsiteFilter.Block", "URLBlocklist"]
        func expectSame(_ policy: DomainPolicy, _ script: [String: String]) throws {
            let wanted = script.filter { !pageBlocklists.contains($0.key) }
            let ours = flatten(policy)
            #expect(Set(ours.keys) == Set(wanted.keys), "\(policy.domain)")
            for (key, json) in wanted {
                let value = try JSONSerialization.jsonObject(with: Data(json.utf8), options: .fragmentsAllowed)
                #expect(sameValue(ours[key], value), "\(policy.domain) \(key): \(json)")
            }
        }
        #expect(try array("GECKO_DOMAINS") == BrowserPolicies.geckoDomains)
        #expect(try array("CHROMIUM_DOMAINS") == BrowserPolicies.chromiumDomains)
        for d in BrowserPolicies.geckoDomains { try expectSame(BrowserPolicies.gecko(d), calls[0]) }
        for d in BrowserPolicies.chromiumDomains {
            try expectSame(BrowserPolicies.chromium(d), d == "com.brave.Browser" ? calls[1].merging(braveExtra) { a, _ in a } : calls[1])
        }
    }

    @Test func mergeKeepsKeysItDidntWrite() throws {
        let base: [String: Any] = [
            "HomepageLocation": "https://example.com",
            "DnsOverHttpsMode": "secure",
            "ForceYouTubeRestrict": 1,
            "ExtensionSettings": [
                "*": ["installation_mode": "allowed", "blocked_permissions": ["tabs"]],
                "abcdefghijklmnopabcdefghijklmnop": ["installation_mode": "force_installed"],
            ] as [String: Any],
            // A non-dictionary where a dictionary is needed is replaced.
            "ProxySettings": "fixed_servers",
        ]
        let merged = BrowserPolicies.chromium("com.google.Chrome").merged(into: base)
        #expect(merged["HomepageLocation"] as? String == "https://example.com")
        #expect(merged["DnsOverHttpsMode"] as? String == "off")
        #expect(merged["ForceYouTubeRestrict"] as? Int == 0)
        let ext = try #require(merged["ExtensionSettings"] as? [String: Any])
        #expect((ext["abcdefghijklmnopabcdefghijklmnop"] as? [String: String])?["installation_mode"] == "force_installed")
        let star = try #require(ext["*"] as? [String: Any])
        #expect(star["installation_mode"] as? String == "allowed")
        #expect(star["blocked_permissions"] as? [String] == ["proxy", "vpnProvider"])
        #expect(merged["ProxySettings"] as? [String: String] == ["ProxyMode": "direct"])
    }

    @Test func writesWhileProtectionIsOnRestoresWhenItGoesAndBacksOffForTheScript() {
        #expect(BrowserPolicies.action(protection: true, scriptInstall: nil) == .apply)
        #expect(BrowserPolicies.action(protection: false, scriptInstall: nil) == .restore)
        #expect(BrowserPolicies.action(protection: true, scriptInstall: "x exists") == .backOff("x exists"))
        #expect(BrowserPolicies.action(protection: false, scriptInstall: "x exists") == .backOff("x exists"))
    }
}

final class FakePolicySystem: PolicySystem, @unchecked Sendable {
    var script: String?
    var reloads = 0
    let fakeFlags = FakeFlags()
    var flags: any FileFlags { fakeFlags }
    func scriptInstall() -> String? { script }
    func reloadPreferences() { reloads += 1 }
}

@Suite struct PolicyGuardTests {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("corn-control-policies-\(UUID().uuidString)", isDirectory: true)
    var paths: PolicyPaths { PolicyPaths(store: dir.appendingPathComponent("store"), managed: dir.appendingPathComponent("Managed Preferences")) }
    let targets = [BrowserPolicies.gecko("test.gecko"), BrowserPolicies.chromium("test.chromium")]

    func makeGuard(_ system: FakePolicySystem) -> PolicyGuard { PolicyGuard(paths: paths, targets: targets, system: system) }

    func write(_ dict: [String: Any], to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: dict, format: .binary, options: 0).write(to: url)
    }

    func file(_ domain: String) -> [String: Any]? { (try? Data(contentsOf: paths.managedFile(domain))).flatMap(plist) }

    @Test func writesEveryTargetImmutableAndReloadsOnlyOnChange() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let system = FakePolicySystem()
        let g = makeGuard(system)
        g.reconcile(protection: true)
        #expect(g.state == .applied)
        #expect(system.reloads == 1)
        for policy in targets {
            let written = try #require(file(policy.domain))
            #expect(sameDictionary(written, policy.merged(into: [:])))
            #expect(system.fakeFlags.immutable.contains(paths.managedFile(policy.domain).path))
            #expect(FileManager.default.fileExists(atPath: paths.noOriginal(policy.domain).path))
        }
        let modified = try FileManager.default.attributesOfItem(atPath: paths.managedFile("test.gecko").path)[.modificationDate] as? Date
        g.reconcile(protection: true)
        #expect(system.reloads == 1)
        #expect(try FileManager.default.attributesOfItem(atPath: paths.managedFile("test.gecko").path)[.modificationDate] as? Date == modified)
    }

    @Test func writesNothingWhileTheScriptIsInstalled() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let system = FakePolicySystem()
        system.script = "/Library/LaunchDaemons/local.corn-control.dnscrypt-proxy.plist exists"
        try write(["DnsOverHttpsMode": "secure"], to: paths.managedFile("test.chromium"))
        let before = try Data(contentsOf: paths.managedFile("test.chromium"))
        let g = makeGuard(system)
        g.reconcile(protection: true)
        #expect(g.state == .scriptInstall(system.script!))
        #expect(try Data(contentsOf: paths.managedFile("test.chromium")) == before)
        #expect(!FileManager.default.fileExists(atPath: paths.managedFile("test.gecko").path))
        #expect(!FileManager.default.fileExists(atPath: paths.directory.path))
        #expect(system.fakeFlags.log.isEmpty)
        #expect(system.reloads == 0)
        // Nor does it restore anything it wrote before the script came.
        system.script = nil
        g.reconcile(protection: true)
        system.script = "launchd job local.corn-control.dnscrypt-proxy is loaded"
        let ours = try Data(contentsOf: paths.managedFile("test.chromium"))
        g.reconcile(protection: false)
        #expect(try Data(contentsOf: paths.managedFile("test.chromium")) == ours)
    }

    @Test func aClearedFileComesBackOnTheNextPassWithTheKeysItKept() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let system = FakePolicySystem()
        try write(["HomepageLocation": "https://example.com"], to: paths.managedFile("test.chromium"))
        let g = makeGuard(system)
        g.reconcile(protection: true)
        #expect(file("test.chromium")?["HomepageLocation"] as? String == "https://example.com")
        // The system clears the folder at boot.
        try FileManager.default.removeItem(at: paths.managed)
        g.reconcile(protection: true)
        #expect(g.state == .applied)
        #expect(system.reloads == 2)
        let back = try #require(file("test.chromium"))
        #expect(back["HomepageLocation"] as? String == "https://example.com")
        #expect(back["DnsOverHttpsMode"] as? String == "off")
        #expect(file("test.gecko")?["EnterprisePoliciesEnabled"] as? Bool == true)
        #expect(system.fakeFlags.immutable.contains(paths.managedFile("test.gecko").path))
        // A key of ours someone changed is put back too, a foreign key added since stays.
        try write(["DnsOverHttpsMode": "secure", "Extra": true], to: paths.managedFile("test.chromium"))
        g.reconcile(protection: true)
        #expect(file("test.chromium")?["DnsOverHttpsMode"] as? String == "off")
        #expect(file("test.chromium")?["Extra"] as? Bool == true)
    }

    @Test func restoresTheOriginalsOrRemovesTheFilesWhenProtectionGoes() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let system = FakePolicySystem()
        try write(["HomepageLocation": "https://example.com", "DnsOverHttpsMode": "secure"], to: paths.managedFile("test.chromium"))
        let original = try Data(contentsOf: paths.managedFile("test.chromium"))
        let g = makeGuard(system)
        g.reconcile(protection: true)
        // The original is kept once: a later pass doesn't replace it with the daemon's own file.
        g.reconcile(protection: true)
        #expect(try Data(contentsOf: paths.original("test.chromium")) == original)
        #expect(file("test.chromium")?["DnsOverHttpsMode"] as? String == "off")

        g.reconcile(protection: false)
        #expect(g.state == .off)
        #expect(system.reloads == 2)
        #expect(try Data(contentsOf: paths.managedFile("test.chromium")) == original)
        #expect(!FileManager.default.fileExists(atPath: paths.managedFile("test.gecko").path))
        #expect(!system.fakeFlags.immutable.contains(paths.managedFile("test.chromium").path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: paths.originals.path).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: paths.copy("test.gecko").path))
        // Nothing more to restore: no change, no reload.
        g.reconcile(protection: false)
        #expect(system.reloads == 2)
    }

    @Test func aRestoreRecreatesTheFolderTheSystemRemoved() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let system = FakePolicySystem()
        try write(["HomepageLocation": "https://example.com"], to: paths.managedFile("test.chromium"))
        let original = try Data(contentsOf: paths.managedFile("test.chromium"))
        let g = makeGuard(system)
        g.reconcile(protection: true)
        // macOS cleared the whole folder at boot, then Protection went away.
        try FileManager.default.removeItem(at: paths.managed)
        g.reconcile(protection: false)
        #expect(g.state == .off)
        #expect(try Data(contentsOf: paths.managedFile("test.chromium")) == original)
    }

    @Test func aDomainNoLongerTargetedGetsItsFileBack() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let system = FakePolicySystem()
        makeGuard(system).reconcile(protection: true)
        let fewer = PolicyGuard(paths: paths, targets: [targets[1]], system: system)
        fewer.reconcile(protection: true)
        #expect(fewer.state == .applied)
        #expect(!FileManager.default.fileExists(atPath: paths.managedFile("test.gecko").path))
        #expect(file("test.chromium") != nil)
        #expect(fewer.takenOver() == ["test.chromium"])
    }
}
