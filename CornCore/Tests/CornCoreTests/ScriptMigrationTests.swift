import Foundation
import Testing

@testable import CornCore

private let settings = Filter.protection.resolver!
private let daemonLabel = ResolverNames.production.label
private let daemonAnchor = ResolverNames.production.anchor

/// A machine with the script installed, all in a temporary folder: launchd jobs, pf anchors and port 53
/// in memory, files on disk. Records every call that changes something.
final class FakeMigrationSystem: MigrationSystem, @unchecked Sendable {
    let layout: ScriptLayout
    var calls: [String] = []
    var loaded: Set<String> = Set(ScriptInstall.labels)
    var anchors: Set<String> = [ScriptLayout.anchor]
    /// The job listening on 127.0.0.1:53.
    var port53: String? = ScriptLayout.resolverLabel
    /// The daemon's resolver answers once it has port 53.
    var oursAnswers = true
    var warmUpFails = false
    /// Runs during the warm-up (something else changing the machine meanwhile).
    var duringWarmUp: () throws -> Void = {}
    var version: String?
    /// Observed seconds; `pause` advances them.
    var clock: TimeInterval = 1000
    /// What was in place when the script's resolver was booted out.
    var preparedAtHandover: (binary: Bool, config: Bool, cache: Bool)?
    var paths: ResolverPaths!
    let fakeFlags = FakeFlags()
    var flags: any FileFlags { fakeFlags }
    var isRoot = true

    init(layout: ScriptLayout) { self.layout = layout }

    func scriptInstall() -> String? {
        ScriptInstall.evidence(layout: layout, fileExists: { FileManager.default.fileExists(atPath: $0) },
                               labelLoaded: loaded.contains, anchorPresent: anchors.contains)
    }
    func reloadPreferences() { calls.append("reload preferences") }
    func warmUp(binary: URL, config: URL, port: Int, timeout: TimeInterval) throws -> TimeInterval {
        calls.append("warm-up \(port)")
        #expect(FileManager.default.fileExists(atPath: config.path))
        try duringWarmUp()
        if warmUpFails { throw ResolverFailure("no answer on 127.0.0.1:\(port)") }
        return 4
    }
    func pause(_ seconds: TimeInterval) { clock += seconds }
    func binaryVersion(_ binary: URL) -> String? { version }
    func installBinary(_ binary: URL) throws -> String {
        calls.append("install")
        version = "2.1.21"
        return "2.1.21"
    }
    func checkConfig(binary: URL, config: URL) throws { calls.append("check") }
    func serviceLoaded(_ label: String) -> Bool { loaded.contains(label) }
    func loadService(_ label: String, plist: URL) throws {
        calls.append("load \(label)")
        #expect(FileManager.default.fileExists(atPath: plist.path), "\(plist.path)")
        loaded.insert(label)
        if label == daemonLabel || label == ScriptLayout.resolverLabel, port53 == nil { port53 = label }
    }
    func restartService(_ label: String) throws { calls.append("restart \(label)") }
    func reloadService(_ label: String) throws { calls.append("reload \(label)") }
    func unloadService(_ label: String) throws {
        calls.append("unload \(label)")
        if label == ScriptLayout.resolverLabel {
            let fm = FileManager.default
            preparedAtHandover = (version != nil, fm.fileExists(atPath: paths.config.path), fm.fileExists(atPath: paths.resolverCache.path))
        }
        loaded.remove(label)
        if port53 == label { port53 = nil }
    }
    func resolverAnswers() -> Bool {
        guard let port53 else { return false }
        return port53 == ScriptLayout.resolverLabel || oursAnswers
    }
    func pinDNS() throws -> Bool { false }
    func unpinDNS() throws { calls.append("unpin") }
    func anchorLoaded(_ anchor: String) -> Bool { anchors.contains(anchor) }
    func anchorPresent(_ anchor: String) -> Bool { anchors.contains(anchor) }
    func loadAnchor(_ anchor: String, rules: URL) throws { calls.append("anchor \(anchor)"); anchors.insert(anchor) }
    func unloadAnchor(_ anchor: String) throws { calls.append("unanchor \(anchor)"); anchors.remove(anchor) }
    func pfEnabled() -> Bool { true }
    func enablePF() throws -> PFReference { PFReference(token: "1", pid: 1, process: "pfctl") }
    func pfReferences() -> [PFReference]? { [] }
    func bootTime() -> Int? { 1_700_000_000 }
    func releasePF(token: String) throws {}
}

/// The script installed in a temporary root, a daemon store and a Managed Preferences folder beside it.
struct ScriptMachine {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("corn-control-migration-\(UUID().uuidString)", isDirectory: true)
    var layout: ScriptLayout { ScriptLayout(root: dir.appendingPathComponent("root", isDirectory: true)) }
    var store: URL { dir.appendingPathComponent("store", isDirectory: true) }
    var policyPaths: PolicyPaths { PolicyPaths(store: store, managed: dir.appendingPathComponent("Managed Preferences", isDirectory: true)) }
    let targets = [BrowserPolicies.gecko("org.mozilla.firefox"), BrowserPolicies.chromium("com.google.Chrome")]
    /// Chrome's file from before the script.
    let chromeOriginal: [String: Any] = ["HomepageLocation": "https://example.com/"]

    func write(_ text: String, _ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    func writePlist(_ dict: [String: Any], _ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0).write(to: url)
    }

    /// Lays out what the script installs (synthetic contents), unlocked.
    func install() throws {
        let l = layout
        for label in ScriptInstall.labels { try write("<plist/>", l.plist(label)) }
        for name in ["dnscrypt-proxy", "corn-control-guard", "corn-control-update-blocklist", "corn-control-lock", "corn-control-unlock"] {
            try write("#!/bin/sh\n", l.bin.appendingPathComponent(name))
        }
        try write("listen_addresses = ['127.0.0.1:53']\n", l.config)
        try write("# Extra domains\nuse-application-dns.net\nmask.icloud.com\nmask-h2.icloud.com\nextra.example # mine\n", l.extraBlocked)
        try write("# One domain per line\nallowed.example\n", l.allowedNames)
        try write("synthetic resolver list\n", l.resolverCache)
        try write("synthetic signature\n", l.resolverCacheSignature)
        try write("# files made immutable by corn-control-lock\n\(l.config.path)\n\(l.plist(ScriptLayout.resolverLabel).path)\n",
                  l.lockedFilesList)
        // Chrome had a file before the script; Firefox didn't.
        let chromeScript = chromeOriginal.merging(["DnsOverHttpsMode": "off", "URLBlocklist": ["youtube.com/shorts"]]) { $1 }
        let firefoxScript: [String: Any] = ["EnterprisePoliciesEnabled": true, "WebsiteFilter": ["Block": ["*://*.youtube.com/shorts*"]]]
        try writePlist(chromeOriginal, l.managedCopies.appendingPathComponent("com.google.Chrome.plist.orig"))
        try writePlist(chromeScript, l.managedCopies.appendingPathComponent("com.google.Chrome.plist"))
        try writePlist(firefoxScript, l.managedCopies.appendingPathComponent("org.mozilla.firefox.plist"))
        try writePlist(chromeScript, policyPaths.managedFile("com.google.Chrome"))
        try writePlist(firefoxScript, policyPaths.managedFile("org.mozilla.firefox"))
        try FileManager.default.createDirectory(at: l.links, withIntermediateDirectories: true)
        for command in ScriptLayout.commands {
            try FileManager.default.createSymbolicLink(atPath: l.link(command).path, withDestinationPath: l.bin.appendingPathComponent(command).path)
        }
        try write("someone else's\n", l.links.appendingPathComponent("other-tool"))
    }

    func managed(_ domain: String) -> [String: Any]? {
        (try? Data(contentsOf: policyPaths.managedFile(domain))).flatMap(PolicyGuard.dictionary)
    }

    func migration(_ system: FakeMigrationSystem) -> (ScriptMigration, ResolverGuard) {
        let paths = ResolverPaths(store: store)
        system.paths = paths
        let resolver = ResolverGuard(paths: paths, system: system)
        let policies = PolicyGuard(paths: policyPaths, targets: targets, system: system)
        let m = ScriptMigration(layout: layout, system: system, resolver: resolver, policies: policies) { system.clock }
        return (m, resolver)
    }
}

@Suite struct ScriptMigrationTests {
    @Test func theStepsRunInOrderAndLeaveOnlyTheDaemon() throws {
        let machine = ScriptMachine()
        defer { try? FileManager.default.removeItem(at: machine.dir) }
        try machine.install()
        let system = FakeMigrationSystem(layout: machine.layout)
        let (migration, resolver) = machine.migration(system)
        // The daemon waits while the script is there, and writes no policy.
        resolver.reconcile(settings: settings, at: Date())
        #expect(resolver.state == .scriptInstall("launchd job local.corn-control.dnscrypt-proxy is loaded"))

        let report = try migration.run(settings: settings, at: Date())

        let order = ["install", "check", "warm-up 10053",
                     "unload local.corn-control.guard", "unload local.corn-control.update",
                     "unload local.corn-control.dnscrypt-proxy", "load \(daemonLabel)",
                     "anchor \(daemonAnchor)", "unanchor corn_control"]
        let positions = order.map { step in system.calls.firstIndex(of: step) }
        #expect(!positions.contains(nil), "\(system.calls)")
        #expect(positions.compactMap { $0 } == positions.compactMap { $0 }.sorted(), "\(system.calls)")
        // The binary, the config and the script's resolver list were in place before the script's
        // resolver went; names resolved again at once.
        #expect(system.preparedAtHandover?.binary == true && system.preparedAtHandover?.config == true
            && system.preparedAtHandover?.cache == true)
        #expect(report == ScriptMigration.Report(warmUp: 4, handover: 0))
        #expect(!system.calls.contains("load local.corn-control.dnscrypt-proxy"))

        // The clean end state.
        #expect(system.scriptInstall() == nil)
        #expect(resolver.state == .running)
        #expect(system.loaded == [daemonLabel] && system.port53 == daemonLabel)
        #expect(system.anchors == [daemonAnchor])
        let fm = FileManager.default
        #expect(!fm.fileExists(atPath: machine.layout.prefix.path))
        for label in ScriptInstall.labels { #expect(!fm.fileExists(atPath: machine.layout.plist(label).path)) }
        for command in ScriptLayout.commands { #expect((try? fm.destinationOfSymbolicLink(atPath: machine.layout.link(command).path)) == nil) }
        #expect(fm.fileExists(atPath: machine.layout.links.appendingPathComponent("other-tool").path))
        #expect(try String(contentsOf: resolver.paths.resolverCache, encoding: .utf8) == "synthetic resolver list\n")
        #expect(!fm.fileExists(atPath: resolver.paths.warmUpConfig.path))
    }

    @Test func thePoliciesKeepTheFilesFromBeforeTheScriptAsOriginals() throws {
        let machine = ScriptMachine()
        defer { try? FileManager.default.removeItem(at: machine.dir) }
        try machine.install()
        let system = FakeMigrationSystem(layout: machine.layout)
        let (migration, _) = machine.migration(system)
        let before = try Data(contentsOf: machine.layout.managedCopies.appendingPathComponent("com.google.Chrome.plist.orig"))
        _ = try migration.run(settings: settings, at: Date())
        let paths = machine.policyPaths
        // Chrome's original is the file from before the script, not the script's; Firefox had none.
        #expect(try Data(contentsOf: paths.original("com.google.Chrome")) == before)
        #expect(FileManager.default.fileExists(atPath: paths.noOriginal("org.mozilla.firefox").path))
        // The daemon's keys over the original, without the script's page blocklists.
        let chrome = try #require(machine.managed("com.google.Chrome"))
        #expect(chrome["HomepageLocation"] as? String == "https://example.com/")
        #expect(chrome["DnsOverHttpsMode"] as? String == "off")
        #expect(chrome["URLBlocklist"] == nil)
        let firefox = try #require(machine.managed("org.mozilla.firefox"))
        #expect(firefox["WebsiteFilter"] == nil && firefox["EnterprisePoliciesEnabled"] as? Bool == true)
        #expect(system.fakeFlags.immutable.contains(paths.managedFile("com.google.Chrome").path))
    }

    @Test func aResolverThatStaysSilentIsRolledBack() throws {
        let machine = ScriptMachine()
        defer { try? FileManager.default.removeItem(at: machine.dir) }
        try machine.install()
        let system = FakeMigrationSystem(layout: machine.layout)
        system.oursAnswers = false
        let (migration, resolver) = machine.migration(system)
        let start = system.clock
        #expect {
            _ = try migration.run(settings: settings, at: Date())
        } throws: { error in
            "\(error)" == "the daemon's resolver didn't answer within 60 s; rolled back, the script's resolver serves DNS again"
        }
        #expect(system.clock - start >= 60)
        // Ours out, the script's resolver back on port 53, then its guard and update.
        #expect(Array(system.calls.suffix(4)) == ["unload \(daemonLabel)", "load local.corn-control.dnscrypt-proxy",
                                                  "load local.corn-control.guard", "load local.corn-control.update"])
        #expect(system.loaded == Set(ScriptInstall.labels) && system.port53 == ScriptLayout.resolverLabel)
        #expect(system.resolverAnswers())
        // pf, the policies and the script's files are untouched.
        #expect(system.anchors == [ScriptLayout.anchor])
        #expect(machine.managed("com.google.Chrome")?["URLBlocklist"] != nil)
        #expect(FileManager.default.fileExists(atPath: machine.layout.config.path))
        // The daemon keeps waiting for the script.
        resolver.reconcile(settings: settings, at: Date())
        if case .scriptInstall = resolver.state {} else { Issue.record("state \(resolver.state)") }
    }

    @Test func aFailedWarmUpChangesNothing() throws {
        let machine = ScriptMachine()
        defer { try? FileManager.default.removeItem(at: machine.dir) }
        try machine.install()
        let system = FakeMigrationSystem(layout: machine.layout)
        system.warmUpFails = true
        let (migration, _) = machine.migration(system)
        #expect(throws: ResolverFailure.self) { _ = try migration.run(settings: settings, at: Date()) }
        #expect(system.calls == ["install", "check", "warm-up 10053"])
        #expect(system.loaded == Set(ScriptInstall.labels) && system.anchors == [ScriptLayout.anchor])
    }

    @Test func aSecondRunFinishesWhatAFailedEndLeft() throws {
        let machine = ScriptMachine()
        defer { try? FileManager.default.removeItem(at: machine.dir) }
        try machine.install()
        let system = FakeMigrationSystem(layout: machine.layout)
        let (migration, resolver) = machine.migration(system)
        // The script's files can't be removed the first time (an immutable file in its tree).
        let stuck = machine.layout.etc.appendingPathComponent("stuck")
        try machine.write("x", stuck)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: machine.layout.etc.path)
        #expect {
            _ = try migration.run(settings: settings, at: Date())
        } throws: { error in
            // The script's files are still there, so the daemon's guard won't finish: a new run will.
            "\(error)".hasSuffix("; " + ScriptMigration.finishedByMigrate)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: machine.layout.etc.path)
        #expect(system.scriptInstall() != nil)
        // Our resolver serves DNS meanwhile; nothing brought the script's back.
        #expect(system.port53 == daemonLabel && system.resolverAnswers())
        system.calls = []
        _ = try migration.run(settings: settings, at: Date())
        #expect(!system.calls.contains { $0.hasPrefix("load ") })
        #expect(system.scriptInstall() == nil && resolver.state == .running)
    }

    @Test func aFailureOnceTheScriptIsGoneIsLeftToTheGuard() throws {
        let machine = ScriptMachine()
        defer { try? FileManager.default.removeItem(at: machine.dir) }
        try machine.install()
        let system = FakeMigrationSystem(layout: machine.layout)
        let (migration, resolver) = machine.migration(system)
        // The daemon can't keep its policy files yet: a file where its folder goes.
        let blocker = machine.policyPaths.directory
        try machine.write("in the way", blocker)
        #expect {
            _ = try migration.run(settings: settings, at: Date())
        } throws: { error in
            let text = "\(error)"
            return text.hasPrefix("can't keep the browser policies") && text.hasSuffix("; " + ScriptMigration.retriedByTheGuard)
                && !text.contains("cornctl migrate")
        }
        // Nothing of the script is left, so a new migration has nothing to take over.
        #expect(system.scriptInstall() == nil && system.port53 == daemonLabel)
        let readiness = MigrationReadiness(scriptEvidence: system.scriptInstall(), lockEvidence: nil, root: true,
                                           protectionEnforced: true, protectionWaiting: false, adultOn: true,
                                           listsWithoutCopy: [], migrating: false)
        #expect(readiness.refusal == "corn-control-macos.sh is not installed; there is nothing to take over")
        // The guard's next passes do what the message says.
        try FileManager.default.removeItem(at: blocker)
        migration.policies.reconcile(protection: true)
        resolver.reconcile(settings: settings, at: Date())
        #expect(migration.policies.state == .applied && resolver.state == .running)
        #expect(machine.managed("com.google.Chrome")?["DnsOverHttpsMode"] as? String == "off")
    }

    @Test func aScriptLockedDuringThePreparationIsLeftAlone() throws {
        let machine = ScriptMachine()
        defer { try? FileManager.default.removeItem(at: machine.dir) }
        try machine.install()
        let system = FakeMigrationSystem(layout: machine.layout)
        let config = machine.layout.config
        system.duringWarmUp = { try system.fakeFlags.setImmutable(config, true) }
        let (migration, _) = machine.migration(system)
        #expect {
            _ = try migration.run(settings: settings, at: Date())
        } throws: { error in
            "\(error)" == "corn-control-macos.sh is locked (\(config.path) is immutable); run `sudo corn-control-unlock` first "
                + "(30 minutes), then migrate; nothing was changed, the script's resolver serves DNS"
        }
        // Nothing of the script was touched: no job stopped, no anchor, no policy, no file.
        #expect(system.calls == ["install", "check", "warm-up 10053"])
        #expect(system.loaded == Set(ScriptInstall.labels) && system.port53 == ScriptLayout.resolverLabel)
        #expect(system.anchors == [ScriptLayout.anchor])
        #expect(machine.managed("com.google.Chrome")?["URLBlocklist"] != nil)
        #expect(FileManager.default.fileExists(atPath: config.path))
        #expect(system.fakeFlags.immutable.contains(config.path))
    }

    @Test func aLockedScriptIsFoundByItsMarkerOrAnImmutableFile() throws {
        let machine = ScriptMachine()
        defer { try? FileManager.default.removeItem(at: machine.dir) }
        try machine.install()
        let flags = FakeFlags()
        let l = machine.layout
        #expect(ScriptMigration.lockEvidence(l, flags: flags) == nil)
        try flags.setImmutable(l.config, true)
        #expect(ScriptMigration.lockEvidence(l, flags: flags) == "\(l.config.path) is immutable")
        try flags.setImmutable(l.config, false)
        try flags.setImmutable(l.lockedFilesList, true)
        #expect(ScriptMigration.lockEvidence(l, flags: flags) == "\(l.lockedFilesList.path) is immutable")
        try machine.write("", l.lockMarker)
        #expect(ScriptMigration.lockEvidence(l, flags: flags) == "\(l.lockMarker.path) exists")
    }

    @Test func refusesWithTheReason() {
        let ready = MigrationReadiness(scriptEvidence: "launchd job local.corn-control.guard is loaded", lockEvidence: nil, root: true,
                                       protectionEnforced: true, protectionWaiting: false, adultOn: true, listsWithoutCopy: [],
                                       migrating: false)
        #expect(ready.refusal == nil)
        var r = ready
        r.lockEvidence = "/usr/local/corn-control/etc/locked exists"
        #expect(r.refusal == "corn-control-macos.sh is locked (/usr/local/corn-control/etc/locked exists); "
            + "run `sudo corn-control-unlock` first (30 minutes), then migrate")
        r = ready
        r.scriptEvidence = nil
        #expect(r.refusal == "corn-control-macos.sh is not installed; there is nothing to take over")
        r = ready
        r.root = false
        #expect(r.refusal == "the daemon is not running as root")
        r = ready
        r.protectionEnforced = false
        #expect(r.refusal?.hasPrefix("the Protection filter is not on") == true)
        r = ready
        r.protectionWaiting = true
        #expect(r.refusal?.hasPrefix("a change of the Protection filter is waiting") == true)
        r = ready
        r.adultOn = false
        #expect(r.refusal?.hasPrefix("the Adult filter is not on") == true)
        r = ready
        r.listsWithoutCopy = ["https://lists.example/a.txt"]
        #expect(r.refusal == "these lists have no good copy yet: https://lists.example/a.txt; try again once they are downloaded")
        r = ready
        r.migrating = true
        #expect(r.refusal == "a migration is running already")
    }

    @Test func theScriptIsFoundByAnyJobFileOrItsAnchor() {
        let none = { (_: String) in false }
        #expect(ScriptInstall.evidence(fileExists: none, labelLoaded: none, anchorPresent: none) == nil)
        #expect(ScriptInstall.evidence(fileExists: none, labelLoaded: { $0 == "local.corn-control.guard" })
            == "launchd job local.corn-control.guard is loaded")
        #expect(ScriptInstall.evidence(fileExists: { $0 == "/usr/local/corn-control/etc/locked" }, labelLoaded: none)
            == "/usr/local/corn-control/etc/locked exists")
        #expect(ScriptInstall.evidence(fileExists: { $0 == "/Library/LaunchDaemons/local.corn-control.update.plist" }, labelLoaded: none)
            == "/Library/LaunchDaemons/local.corn-control.update.plist exists")
        #expect(ScriptInstall.evidence(fileExists: none, labelLoaded: none, anchorPresent: { $0 == "corn_control" })
            == "the pf anchor corn_control is loaded")
    }
}

@Suite struct ScriptImportTests {
    let script = ScriptImport.parse(extraBlocked: "# Extra\nuse-application-dns.net\nmask.icloud.com\nExtra.Example # mine\n\nnot a domain\n",
                                    allowedNames: "# One per line\nallowed.example\nallowed.example\n",
                                    blockedPages: ["youtube.com/shorts"])
    let config = Configuration(filters: Filter.presets)

    @Test func readsTheNamesWithoutCommentsOrDuplicates() {
        #expect(script.extraDomains == ["use-application-dns.net", "mask.icloud.com", "extra.example"])
        #expect(script.allowedNames == ["allowed.example"])
        #expect(script.skipped == ["not a domain"])
    }

    @Test func readsTheScriptsFilesAndItsBlockedPages() throws {
        let machine = ScriptMachine()
        defer { try? FileManager.default.removeItem(at: machine.dir) }
        try machine.install()
        let read = ScriptImport.read(machine.layout)
        #expect(read.extraDomains.last == "extra.example" && read.allowedNames == ["allowed.example"])
        #expect(read.blockedPages == ["youtube.com/shorts"])
        #expect(ScriptImport.read(ScriptLayout(root: machine.dir.appendingPathComponent("nothing"))) == ScriptImport())
    }

    @Test func namesGoToTheAdultFilterAndThePageBecomesALockedBlock() throws {
        let id = UUID()
        let new = script.applied(to: config, id: id)
        let adult = try #require(new.filters.first { $0.id == Filter.adultID })
        // The canary domains are Protection's already; nothing goes into Protection.
        #expect(adult.extraDomains == ["extra.example"])
        #expect(adult.allowlist == ["allowed.example"])
        #expect(new.filters.first { $0.id == Filter.protectionID } == Filter.protection)
        #expect(new.blocks == [Block(id: id, name: "From the script", mode: .continuous, web: ["youtube.com/shorts"],
                                     lock: .delay(minutes: 30))])
        // Applied twice, nothing is added twice.
        #expect(script.applied(to: new) == new)
        // A locked Adult filter keeps its allowlist.
        #expect(script.applied(to: config, allowlist: false, id: id).filters.first { $0.id == Filter.adultID }?.allowlist == [])
    }

    @Test func noBlockIsAddedWhenOneBlocksThePageAtAllTimes() {
        var c = config
        c.blocks = [Block(name: "Video", web: ["youtube.com"])]
        #expect(script.applied(to: c).blocks == c.blocks)
        c.blocks = [Block(name: "Shorts", web: ["youtube.com/shorts"])]
        #expect(script.applied(to: c).blocks == c.blocks)
    }

    @Test(arguments: [
        Block(name: "Off", enabled: false, web: ["youtube.com"]),
        Block(name: "Evenings", mode: .scheduled, web: ["youtube.com"], segments: [Segment(day: 0, startMinute: 18 * 60, endMinute: 22 * 60)]),
        Block(name: "Allowance", web: ["youtube.com"], continuousBreak: .allowance(minutes: 10, reset: .day)),
        Block(name: "Except", web: ["youtube.com"], exceptions: ["youtube.com/shorts"]),
    ])
    func aBlockThatLetsThePageThroughSometimesDoesntCount(existing: Block) {
        var c = config
        c.blocks = [existing]
        let new = script.applied(to: c)
        #expect(new.blocks.count == 2)
        #expect(new.blocks.last?.name == "From the script" && new.blocks.last?.lock == .delay(minutes: 30))
    }

    @Test func theBlockGetsAFreeName() {
        var c = config
        c.blocks = [Block(name: "From the script", enabled: false)]
        #expect(script.applied(to: c).blocks.last?.name == "From the script 2")
    }
}
