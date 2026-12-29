import Foundation
import Testing

@testable import CornCore

/// A policy system that makes and removes folders for real and records it.
final class FolderPolicySystem: PolicySystem, @unchecked Sendable {
    var script: String?
    var made: [[String]] = []
    var removed: [String] = []
    var makeFails = false
    let fakeFlags = FakeFlags()
    var flags: any FileFlags { fakeFlags }
    func scriptInstall() -> String? { script }
    func reloadPreferences() {}

    func makeFolders(_ folders: [URL]) throws {
        made.append(folders.map(\.path))
        if makeFails { throw PolicyFailure("refused on purpose") }
        for f in folders {
            try FileManager.default.createDirectory(at: f, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
        }
    }

    func removeFolder(_ folder: URL) throws {
        removed.append(folder.path)
        try FileManager.default.removeItem(at: folder)
    }
}

/// The Linux JSON targets under a temporary root.
struct PolicyWorld {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("corn-policy-files-\(UUID().uuidString)", isDirectory: true)
    var root: URL { dir.appendingPathComponent("root", isDirectory: true) }
    var etc: URL { root.appendingPathComponent("etc", isDirectory: true) }
    var paths: PolicyPaths { PolicyPaths(store: dir.appendingPathComponent("store"), fileExtension: "json") }
    var targets: [PolicyTarget] { BrowserPolicies.linux(root: root) }
    let system = FolderPolicySystem()

    init() throws {
        try FileManager.default.createDirectory(at: etc, withIntermediateDirectories: true)
    }

    func remove() { try? FileManager.default.removeItem(at: dir) }

    func makeGuard(_ only: [String]? = nil) -> PolicyGuard {
        PolicyGuard(paths: paths, files: targets.filter { only?.contains($0.policy.domain) ?? true }, system: system)
    }

    func file(_ name: String) -> URL { targets.first { $0.policy.domain == name }!.file }
    var shippedFirefox: URL { root.appendingPathComponent("usr/lib/firefox/distribution/policies.json") }

    func write(_ text: String, to url: URL, mode: Int = 0o644) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }

    func text(_ url: URL) -> String? { try? String(contentsOf: url, encoding: .utf8) }
    func json(_ url: URL) -> [String: Any]? { (try? Data(contentsOf: url)).flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] } }
    func policies(_ name: String) -> [String: Any]? { json(file(name))?["policies"] as? [String: Any] }
    func mode(_ url: URL) -> Int? { (try? FileManager.default.attributesOfItem(atPath: url.path))?[.posixPermissions] as? Int }
    func exists(_ url: URL) -> Bool { (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil }

    /// Every path under `etc`, with the mode of each, so a whole tree can be compared before and after.
    func tree() -> [String] {
        let fm = FileManager.default
        let all = (fm.enumerator(atPath: etc.path)?.allObjects as? [String]) ?? []
        return all.sorted().map { p in
            let u = etc.appendingPathComponent(p)
            return "\(p) \(String(mode(u) ?? 0, radix: 8)) \(((try? Data(contentsOf: u)) ?? Data()).base64EncodedString())"
        }
    }
}

private func matches(_ s: String?, _ pattern: String) -> Bool { s?.range(of: pattern, options: .regularExpression) != nil }

@Suite struct PolicyFilesTests {
    @Test func theTargetsAreEveryBrowsersSystemFile() throws {
        let w = try PolicyWorld()
        defer { w.remove() }
        let rel = w.targets.map { String($0.file.path.dropFirst(w.root.path.count)) }
        #expect(rel == [
            "/etc/firefox/policies/policies.json", "/etc/zen/policies/policies.json",
            "/etc/opt/chrome/policies/managed/corn-control.json", "/etc/chromium/policies/managed/corn-control.json",
            "/etc/brave/policies/managed/corn-control.json", "/etc/opt/edge/policies/managed/corn-control.json",
        ])
        #expect(w.targets[1].shipped.map { String($0.path.dropFirst(w.root.path.count)) }
            == ["/opt/zen-browser-bin/distribution/policies.json", "/usr/lib/zen-browser/distribution/policies.json"])
        #expect(w.targets.allSatisfy { $0.root == w.etc })
    }

    @Test func eachFamilyGetsItsKeysInJSON() throws {
        let w = try PolicyWorld()
        defer { w.remove() }
        let g = w.makeGuard()
        g.reconcile(protection: true)
        #expect(g.state == .applied)
        for name in ["firefox", "zen"] {
            let text = w.text(w.file(name))
            let p = try #require(w.policies(name))
            #expect(Set(p.keys) == ["DNSOverHTTPS", "ExtensionSettings", "Proxy", "IPProtectionAvailable"], "no EnterprisePoliciesEnabled")
            #expect(Set(try #require(w.json(w.file(name))).keys) == ["policies"])
            #expect(matches(text, #""Enabled" *: *false"#) && matches(text, #""Locked" *: *true"#))
            #expect(matches(text, #""IPProtectionAvailable" *: *false"#))
            #expect(matches(text, #""blocked_permissions" *: *\[\s*"proxy"\s*\]"#))
            #expect(matches(text, #""Mode" *: *"none""#))
            #expect(text?.hasSuffix("}\n") == true)
        }
        for name in ["chrome", "chromium", "brave", "edge"] {
            let text = w.text(w.file(name))
            let keys = Set(try #require(w.json(w.file(name))).keys)
            let common: Set = ["DnsOverHttpsMode", "BuiltInDnsClientEnabled", "ForceGoogleSafeSearch", "ForceYouTubeRestrict",
                               "ExtensionSettings", "ProxySettings"]
            #expect(keys == (name == "brave" ? common.union(["BraveVPNDisabled", "TorDisabled"]) : common))
            #expect(matches(text, #""BuiltInDnsClientEnabled" *: *false"#), "a boolean, not 0")
            #expect(matches(text, #""ForceYouTubeRestrict" *: *0"#))
            #expect(matches(text, #""blocked_permissions" *: *\[\s*"proxy",\s*"vpnProvider"\s*\]"#))
        }
        // Readable to every user: the file and the folders made for it.
        for t in w.targets {
            #expect(w.mode(t.file) == 0o644)
            #expect(w.mode(t.file.deletingLastPathComponent()) == 0o755)
        }
        #expect(w.mode(w.etc.appendingPathComponent("opt")) == 0o755)
    }

    @Test func theShippedFileGoesUnderTheUsersAndOursOnTop() throws {
        let w = try PolicyWorld()
        defer { w.remove() }
        try w.write("""
            {"policies": {"ExtensionSettings": {"forced@example.org": {"installation_mode": "force_installed",
              "install_url": "https://example.org/forced.xpi"}, "*": {"installation_mode": "allowed"}},
              "DisableTelemetry": true, "Homepage": {"URL": "https://shipped.example", "Locked": true},
              "DNSOverHTTPS": {"Enabled": true, "ProviderURL": "https://doh.example"}}}
            """, to: w.shippedFirefox)
        try w.write(#"{"policies": {"Homepage": {"URL": "https://user.example"}, "Proxy": {"Mode": "manual"}}}"#, to: w.file("firefox"))
        w.makeGuard(["firefox"]).reconcile(protection: true)
        let p = try #require(w.policies("firefox"))
        let ext = try #require(p["ExtensionSettings"] as? [String: Any])
        #expect((ext["forced@example.org"] as? [String: Any])?["installation_mode"] as? String == "force_installed", "the shipped extension stays")
        let star = try #require(ext["*"] as? [String: Any])
        #expect(star["installation_mode"] as? String == "allowed")
        #expect(star["blocked_permissions"] as? [String] == ["proxy"])
        #expect(p["DisableTelemetry"] as? Bool == true)
        let home = try #require(p["Homepage"] as? [String: Any])
        #expect(home["URL"] as? String == "https://user.example", "the user's file wins over the shipped one")
        #expect(home["Locked"] as? Bool == true)
        let doh = try #require(p["DNSOverHTTPS"] as? [String: Any])
        #expect(doh["Enabled"] as? Bool == false && doh["Locked"] as? Bool == true, "ours wins over both")
        #expect(doh["ProviderURL"] == nil, "a dictionary we set is set whole, as on macOS")
        #expect((p["Proxy"] as? [String: Any])?["Mode"] as? String == "none")
    }

    @Test func aChangedShippedFileIsPickedUpOnALaterPass() throws {
        let w = try PolicyWorld()
        defer { w.remove() }
        try w.write(#"{"policies": {"ExtensionSettings": {"old@example.org": {"installation_mode": "force_installed"}}}}"#, to: w.shippedFirefox)
        try w.write(#"{"policies": {"Homepage": {"URL": "https://user.example"}}}"#, to: w.file("firefox"))
        let g = w.makeGuard(["firefox"])
        g.reconcile(protection: true)
        #expect((w.policies("firefox")?["ExtensionSettings"] as? [String: Any])?["old@example.org"] != nil)
        // A package hook rewrites the shipped file after an update.
        try w.write(#"{"policies": {"ExtensionSettings": {"new@example.org": {"installation_mode": "force_installed"}}}}"#, to: w.shippedFirefox)
        g.reconcile(protection: true)
        let ext = try #require(w.policies("firefox")?["ExtensionSettings"] as? [String: Any])
        #expect(ext["new@example.org"] != nil && ext["old@example.org"] == nil)
        #expect(ext["*"] != nil)
        #expect((w.policies("firefox")?["Homepage"] as? [String: Any])?["URL"] as? String == "https://user.example")
        // Zen's second install folder counts when the first has none.
        let zenShipped = w.root.appendingPathComponent("usr/lib/zen-browser/distribution/policies.json")
        try w.write(#"{"policies": {"DisableAppUpdate": true}}"#, to: zenShipped)
        w.makeGuard(["zen"]).reconcile(protection: true)
        #expect(w.policies("zen")?["DisableAppUpdate"] as? Bool == true)
    }

    @Test func aRestoreGivesBackTheUsersFileByteForByteWithItsMode() throws {
        let w = try PolicyWorld()
        defer { w.remove() }
        let original = "{ \"policies\":{\"Homepage\" : {\"URL\":\"https://user.example\"} } }  \n"
        try w.write(original, to: w.file("firefox"), mode: 0o640)
        let before = w.tree()
        let g = w.makeGuard()
        g.reconcile(protection: true)
        g.reconcile(protection: true)
        #expect(w.text(w.file("firefox")) != original)
        #expect(w.mode(w.file("firefox")) == 0o644)
        g.reconcile(protection: false)
        #expect(g.state == .off)
        #expect(w.text(w.file("firefox")) == original)
        #expect(w.mode(w.file("firefox")) == 0o640)
        #expect(w.tree() == before, "every file and folder as it was")
        #expect(try FileManager.default.contentsOfDirectory(atPath: w.paths.originals.path).isEmpty)
        #expect(!w.exists(w.paths.userLayer("firefox")) && !w.exists(w.paths.copy("firefox")) && !w.exists(w.paths.createdFolders))
    }

    @Test func withoutAnOriginalTheFileAndTheFoldersMadeForItGo() throws {
        let w = try PolicyWorld()
        defer { w.remove() }
        // A folder that was there keeps its mode and the file of another program in it.
        let chromium = w.file("chromium").deletingLastPathComponent()
        try FileManager.default.createDirectory(at: chromium, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o750], ofItemAtPath: chromium.path)
        try w.write(#"{"HomepageLocation": "https://example.org"}"#, to: chromium.appendingPathComponent("other.json"))
        let before = w.tree()
        let g = w.makeGuard()
        g.reconcile(protection: true)
        #expect(w.mode(chromium) == 0o750)
        #expect(w.system.made.flatMap { $0 }.allSatisfy { !$0.hasPrefix(w.etc.appendingPathComponent("chromium").path) })
        // Chrome and Edge share /etc/opt, made once.
        #expect(w.system.made.flatMap { $0 }.filter { $0 == w.etc.appendingPathComponent("opt").path }.count == 1)
        g.reconcile(protection: false)
        #expect(g.state == .off)
        #expect(w.tree() == before)
        #expect(w.system.removed.contains(w.etc.appendingPathComponent("opt").path))
        #expect(!w.exists(w.paths.createdFolders))
    }

    @Test func aFolderMadeForUsThatHoldsSomethingElseStays() throws {
        let w = try PolicyWorld()
        defer { w.remove() }
        let g = w.makeGuard(["brave"])
        g.reconcile(protection: true)
        let managed = w.file("brave").deletingLastPathComponent()
        try w.write("{}", to: managed.appendingPathComponent("vendor.json"))
        g.reconcile(protection: false)
        #expect(g.state == .off)
        #expect(!w.exists(w.file("brave")))
        #expect(w.text(managed.appendingPathComponent("vendor.json")) == "{}")
        #expect(!w.exists(w.paths.createdFolders), "forgotten: it isn't ours to remove any more")
    }

    @Test func theFoldersAreWrittenDownBeforeTheyAreMade() throws {
        let w = try PolicyWorld()
        defer { w.remove() }
        w.system.makeFails = true
        let g = w.makeGuard(["edge"])
        g.reconcile(protection: true)
        #expect(g.state != .applied)
        #expect(g.createdFolders() == ["opt", "opt/edge", "opt/edge/policies", "opt/edge/policies/managed"].map { w.etc.appendingPathComponent($0).path })
        // Made by hand meanwhile (as if the helper made them and the daemon was killed), they still go.
        try FileManager.default.createDirectory(at: w.file("edge").deletingLastPathComponent(), withIntermediateDirectories: true)
        g.reconcile(protection: false)
        #expect(g.state == .off)
        #expect(!w.exists(w.etc.appendingPathComponent("opt")))
    }

    @Test func aDeletedOrChangedFileIsPutBackKeepingForeignKeys() throws {
        let w = try PolicyWorld()
        defer { w.remove() }
        let g = w.makeGuard()
        g.reconcile(protection: true)
        let written = w.text(w.file("brave"))
        try FileManager.default.removeItem(at: w.file("brave"))
        g.reconcile(protection: true)
        #expect(g.state == .applied)
        #expect(w.text(w.file("brave")) == written)
        try w.write(#"{"policies": {"DNSOverHTTPS": {"Enabled": true}, "Extra": {"On": true}}}"#, to: w.file("zen"))
        g.reconcile(protection: true)
        let p = try #require(w.policies("zen"))
        #expect((p["DNSOverHTTPS"] as? [String: Any])?["Enabled"] as? Bool == false)
        #expect((p["Extra"] as? [String: Any])?["On"] as? Bool == true)
        #expect(p["Proxy"] != nil)
        // A pass with nothing to change writes nothing.
        let modified = try FileManager.default.attributesOfItem(atPath: w.file("zen").path)[.modificationDate] as? Date
        g.reconcile(protection: true)
        #expect(try FileManager.default.attributesOfItem(atPath: w.file("zen").path)[.modificationDate] as? Date == modified)
    }

    @Test func aUsersFileThatIsntJSONOrCantBeReadIsLeftAndReported() throws {
        let w = try PolicyWorld()
        defer { w.remove() }
        try w.write("{ \"policies\": { oops", to: w.file("firefox"))
        // A folder where the file should be can't be read as one.
        try FileManager.default.createDirectory(at: w.file("edge"), withIntermediateDirectories: true)
        let g = w.makeGuard()
        g.reconcile(protection: true)
        guard case let .failed(why) = g.state else { Issue.record("\(g.state)"); return }
        #expect(why.contains("\(w.file("firefox").path) is not a JSON object") && why.contains("can't read \(w.file("edge").path)"))
        #expect(w.text(w.file("firefox")) == "{ \"policies\": { oops")
        #expect(!g.isTakenOver("firefox") && !g.isTakenOver("edge"))
        #expect(w.policies("zen") != nil, "the other targets are written")
        g.reconcile(protection: false)
        #expect(g.state == .off)
        #expect(w.text(w.file("firefox")) == "{ \"policies\": { oops")
    }

    @Test func nothingIsWrittenThroughALink() throws {
        let w = try PolicyWorld()
        defer { w.remove() }
        let outside = w.dir.appendingPathComponent("outside.json")
        try w.write(#"{"policies": {}}"#, to: outside)
        try FileManager.default.createDirectory(at: w.file("firefox").deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: w.file("firefox"), withDestinationURL: outside)
        // A folder on the way that leads elsewhere.
        let elsewhere = w.dir.appendingPathComponent("elsewhere", isDirectory: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: w.etc.appendingPathComponent("brave"), withDestinationURL: elsewhere)
        let g = w.makeGuard()
        g.reconcile(protection: true)
        guard case let .failed(why) = g.state else { Issue.record("\(g.state)"); return }
        #expect(why.contains("\(w.file("firefox").path) is a link") && why.contains("\(w.etc.appendingPathComponent("brave").path) is a link"))
        #expect(w.text(outside) == #"{"policies": {}}"#)
        #expect(try FileManager.default.contentsOfDirectory(atPath: elsewhere.path).isEmpty)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: w.file("firefox").path) == outside.path)
        #expect(w.policies("chrome") == nil && w.json(w.file("chrome")) != nil)
    }

    @Test func aFileThatAlreadyEqualsOurContentStillKeepsItsKeysOverALaterShippedChange() throws {
        let w = try PolicyWorld()
        defer { w.remove() }
        try w.write(#"{"policies": {"DisableTelemetry": true}}"#, to: w.shippedFirefox)
        let first = w.makeGuard(["firefox"])
        first.reconcile(protection: true)
        let rendered = try #require(w.text(w.file("firefox")))
        first.reconcile(protection: false)
        #expect(w.text(w.file("firefox")) == nil)
        // The user's file is byte for byte what the daemon would write now.
        try w.write(rendered, to: w.file("firefox"))
        let g = w.makeGuard(["firefox"])
        g.reconcile(protection: true)
        #expect(g.isTakenOver("firefox"))
        #expect(w.exists(w.paths.userLayer("firefox")), "recorded although nothing needed writing")
        try w.write(#"{"policies": {"DisableTelemetry": false, "Homepage": {"URL": "https://shipped.example"}}}"#, to: w.shippedFirefox)
        g.reconcile(protection: true)
        let p = try #require(w.policies("firefox"))
        #expect(p["DisableTelemetry"] as? Bool == true, "the user's key keeps its place over the shipped one")
        #expect((p["Homepage"] as? [String: Any])?["URL"] as? String == "https://shipped.example")
        g.reconcile(protection: false)
        #expect(w.text(w.file("firefox")) == rendered)
    }

    @Test func aLinkInPlaceOfTheFileIsReplacedOnRestoreAndNothingIsWrittenThroughIt() throws {
        let w = try PolicyWorld()
        defer { w.remove() }
        let outside = w.dir.appendingPathComponent("outside.json")
        try w.write(#"{"policies": {"Homepage": {"URL": "https://outside.example"}}}"#, to: outside)
        try w.write(#"{"policies": {"Homepage": {"URL": "https://user.example"}}}"#, to: w.file("firefox"))
        let g = w.makeGuard(["firefox", "zen"])
        g.reconcile(protection: true)
        // Someone swaps both files for links out of the folder.
        for name in ["firefox", "zen"] {
            try FileManager.default.removeItem(at: w.file(name))
            try FileManager.default.createSymbolicLink(at: w.file(name), withDestinationURL: outside)
        }
        g.reconcile(protection: false)
        #expect(g.state == .off)
        #expect(w.text(outside) == #"{"policies": {"Homepage": {"URL": "https://outside.example"}}}"#, "nothing written through the link")
        #expect(w.text(w.file("firefox")) == #"{"policies": {"Homepage": {"URL": "https://user.example"}}}"#, "the original is back in place of the link")
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: w.file("firefox").path)) == nil)
        #expect(!w.exists(w.file("zen")) && (try? FileManager.default.destinationOfSymbolicLink(atPath: w.file("zen").path)) == nil,
                "no original: the link goes, the target of it stays")
    }

    @Test func aLinkOnTheWayStopsTheRestoreAndItIsReported() throws {
        let w = try PolicyWorld()
        defer { w.remove() }
        try w.write(#"{"policies": {"Homepage": {"URL": "https://user.example"}}}"#, to: w.file("firefox"))
        let g = w.makeGuard(["firefox"])
        g.reconcile(protection: true)
        let folder = w.file("firefox").deletingLastPathComponent()
        let elsewhere = w.dir.appendingPathComponent("elsewhere", isDirectory: true)
        try FileManager.default.moveItem(at: folder, to: elsewhere)
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: elsewhere)
        let before = try Data(contentsOf: elsewhere.appendingPathComponent("policies.json"))
        g.reconcile(protection: false)
        guard case let .failed(why) = g.state else { Issue.record("\(g.state)"); return }
        #expect(why.contains("\(folder.path) is a link"))
        #expect(try Data(contentsOf: elsewhere.appendingPathComponent("policies.json")) == before, "nothing written through the link")
        #expect(g.isTakenOver("firefox"), "the original is kept for when the link is gone")
        try FileManager.default.removeItem(at: folder)
        try FileManager.default.moveItem(at: elsewhere, to: folder)
        g.reconcile(protection: false)
        #expect(g.state == .off)
        #expect(w.text(w.file("firefox")) == #"{"policies": {"Homepage": {"URL": "https://user.example"}}}"#)
    }

    @Test func theArchScriptKeepsTheGuardAway() throws {
        let w = try PolicyWorld()
        defer { w.remove() }
        w.system.script = "/etc/systemd/system/corn-control-dnscrypt.service exists"
        let g = w.makeGuard()
        g.reconcile(protection: true)
        #expect(g.state == .scriptInstall(w.system.script!))
        #expect(w.tree().isEmpty)
        #expect(!w.exists(w.paths.directory))
    }
}

@Suite struct PolicyValueTests {
    @Test func datesAndDataCompareByValue() {
        let date = Date(timeIntervalSinceReferenceDate: 1000)
        let a: [String: Any] = ["When": date, "Blob": Data([1, 2, 3]), "Deep": ["List": [date, true, 1]]]
        let same: [String: Any] = ["When": Date(timeIntervalSinceReferenceDate: 1000), "Blob": Data([1, 2, 3]), "Deep": ["List": [date, true, 1]]]
        #expect(PolicyGuard.sameValues(a, same))
        #expect(!PolicyGuard.sameValues(a, ["When": Date(timeIntervalSinceReferenceDate: 1001), "Blob": Data([1, 2, 3]), "Deep": ["List": [date, true, 1]]]))
        #expect(!PolicyGuard.sameValues(a, ["When": date, "Blob": Data([1, 2]), "Deep": ["List": [date, true, 1]]]))
        #expect(!PolicyGuard.sameValues(["A": true], ["A": 1]), "a boolean is no number")
    }

    @Test func aPropertyListWithADateIsNotRewrittenEveryPass() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("corn-policy-date-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = PolicyPaths(store: dir.appendingPathComponent("store"), managed: dir.appendingPathComponent("Managed Preferences"))
        let file = paths.managedFile("test.chromium")
        try FileManager.default.createDirectory(at: paths.managed, withIntermediateDirectories: true)
        let foreign: [String: Any] = ["Since": Date(timeIntervalSinceReferenceDate: 1000), "Token": Data([7, 7])]
        try PropertyListSerialization.data(fromPropertyList: foreign, format: .xml, options: 0).write(to: file)
        let system = FakePolicySystem()
        let g = PolicyGuard(paths: paths, targets: [BrowserPolicies.chromium("test.chromium")], system: system)
        g.reconcile(protection: true)
        #expect(g.state == .applied && system.reloads == 1)
        g.reconcile(protection: true)
        #expect(system.reloads == 1, "the same values, so nothing is written")
        #expect(PolicyGuard.dictionary(try Data(contentsOf: file))?["Since"] as? Date == Date(timeIntervalSinceReferenceDate: 1000))
    }
}
