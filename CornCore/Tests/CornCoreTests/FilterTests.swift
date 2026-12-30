import Foundation
import Testing
@testable import CornCore

@Suite struct ListParserTests {
    @Test func hostsKeepsBlockingAddressesOnly() {
        let text = """
            # comment
            127.0.0.1 localhost
            ::1 localhost
            0.0.0.0 0.0.0.0
            0.0.0.0 ads.example   # trailing comment
            127.0.0.1\ttracker.example  pixel.example
            192.168.1.1 router.example
            0.0.0.0 ADS.example
            0.0.0.0 broadcasthost
            fe80::1%lo0 localhost
            """
        #expect(ListParser.parse(text, format: .hosts) == ["ads.example", "tracker.example", "pixel.example"])
    }

    @Test func domainsNormalizeWildcardsAndInternationalNames() {
        let text = """
            # Title: synthetic list
            one.example
            *.two.example
            Bücher.example.
            münchen.example
            single
            bad_.exa mple
            one.example
            0.0.0.0 three.example
            -dash.example
            *.example
            """
        #expect(ListParser.parse(text, format: .domains)
            == ["one.example", "two.example", "xn--bcher-kva.example", "xn--mnchen-3ya.example", "three.example"])
    }

    @Test func adguardKeepsWholeDomainRulesOnly() {
        let text = """
            [Adblock Plus]
            ! Title: synthetic
            ||ads.example^
            ||imp.example^$important
            ||third.example^$third-party
            @@||allowed.example^
            ||path.example/banner^
            example.org##.ad
            /regex/
            ||wild*.example^
            ||end.example^|
            ||ads.example^
            """
        #expect(ListParser.parse(text, format: .adguard) == ["ads.example", "imp.example", "wild*.example", "end.example"])
    }

    @Test func domainNames() {
        #expect(DomainName.normalize("Bücher.de") == "xn--bcher-kva.de")
        #expect(DomainName.normalize("*.reddit.com") == "reddit.com")
        #expect(DomainName.normalize("com") == nil)
        #expect(DomainName.normalize("a..b") == nil)
        #expect(DomainName.normalize("ads.*") == nil)
        #expect(DomainName.normalize(String(repeating: "a", count: 64) + ".example") == nil)
        #expect(Punycode.encode("bücher") == "bcher-kva")
        #expect(Punycode.encode("例え") == "r8jz45g")
    }
}

@Suite struct ResolverFilesTests {
    let listA = ListSource(url: "http://127.0.0.1/a.txt", format: .domains)
    let listB = ListSource(url: "http://127.0.0.1/b.txt", format: .hosts)

    func lines(_ text: String) -> [String] {
        text.split(separator: "\n").map(String.init).filter { !$0.hasPrefix("#") }
    }

    @Test func blockedNamesComeFromFiltersThatAreOn() {
        let on = Filter(name: "On", sources: [listA], extraDomains: ["Extra.example"])
        let off = Filter(name: "Off", enabled: false, sources: [listB])
        let lists = [listA: ["a.example", "b.example"], listB: ["off.example"]]
        let files = ResolverFiles.render(filters: [on, off], lists: { lists[$0] }, blockDomains: ["reddit.com", "Bücher.de"])
        #expect(lines(files.blockedNames) == ["a.example", "b.example", "extra.example"])
        #expect(lines(files.blockDomains) == ["reddit.com", "xn--bcher-kva.de"])
        #expect(lines(files.allowedNames).isEmpty)
        #expect(files.blockedNames.hasPrefix("# Managed by corn-controld"))
    }

    @Test func allowlistStaysInsideItsFilter() {
        let lists = [listA: ["example.com", "ads.example.net", "x.ads.example.net"], listB: ["other.example"]]
        // `sub.example.com` sits under a list entry: only the global allowlist can let it through.
        let f = Filter(name: "Ads", sources: [listA], allowlist: ["ads.example.net", "sub.example.com", "free.example.com"])
        let files = ResolverFiles.render(filters: [f], lists: { lists[$0] }, blockDomains: [])
        #expect(lines(files.blockedNames) == ["example.com"])
        #expect(lines(files.allowedNames) == ["free.example.com", "sub.example.com"])

        // Another filter blocking a parent, a child or the name itself, or a block domain, keeps it out.
        let g = Filter(name: "Adult", sources: [listB], extraDomains: ["deep.sub.example.com"])
        let both = ResolverFiles.render(filters: [f, g], lists: { lists[$0] }, blockDomains: ["free.example.com"])
        #expect(lines(both.allowedNames).isEmpty)
        #expect(lines(both.blockedNames) == ["deep.sub.example.com", "example.com", "other.example"])
        let wild = Filter(name: "Wild", extraDomains: ["s*.example.com"])
        #expect(lines(ResolverFiles.render(filters: [f, wild], lists: { lists[$0] }, blockDomains: []).allowedNames).isEmpty)
    }

    @Test func wildcardAllowlistNeverOverridesAnotherFilterOrABlock() {
        let a = Filter(name: "A", sources: [listA], allowlist: ["s*.example.com"])
        let lists = [listA: ["example.com"], listB: ["secret.example.com"]]
        // Alone, the wildcard needs the global allowlist (its own list blocks the parent).
        #expect(lines(ResolverFiles.render(filters: [a], lists: { lists[$0] }, blockDomains: ["unrelated.example"]).allowedNames)
            == ["s*.example.com"])
        let b = Filter(name: "B", sources: [listB])
        let withB = ResolverFiles.render(filters: [a, b], lists: { lists[$0] }, blockDomains: [])
        #expect(lines(withB.allowedNames).isEmpty)
        #expect(lines(withB.blockedNames).contains("secret.example.com"))
        let withBlock = ResolverFiles.render(filters: [a], lists: { lists[$0] }, blockDomains: ["secret.example.com"])
        #expect(lines(withBlock.allowedNames).isEmpty)
        // A wildcard allowlist entry drops the literal entries it covers from its own filter.
        let own = Filter(name: "Own", sources: [listB], allowlist: ["s*.example.com"])
        #expect(lines(ResolverFiles.render(filters: [own], lists: { lists[$0] }, blockDomains: []).blockedNames).isEmpty)
    }

    @Test func literalAllowlistLetsThroughAWildcardListEntry() {
        let lists = [listA: ["ad*.example.com"], listB: ["ads.example.com"]]
        let f = Filter(name: "Ads", sources: [listA], allowlist: ["ads.example.com", "other.example.org"])
        let files = ResolverFiles.render(filters: [f], lists: { lists[$0] }, blockDomains: [])
        #expect(lines(files.blockedNames) == ["ad*.example.com"])
        #expect(lines(files.allowedNames) == ["ads.example.com"])
        // Not when another filter blocks the same name.
        let g = Filter(name: "Other", sources: [listB])
        #expect(lines(ResolverFiles.render(filters: [f, g], lists: { lists[$0] }, blockDomains: []).allowedNames).isEmpty)
    }

    @Test func blockDomainsSkipDomainsAnExceptionCanReach() {
        func domains(_ web: [WebRule], _ exceptions: [WebRule]) -> Set<String> {
            EffectivePolicy(configuration: Configuration(blocks: [Block(name: "B", web: web, exceptions: exceptions)]),
                            at: local(2026, 12, 1, 18, 0), clock: warsaw).dnsDomains
        }
        // An exception on a parent domain reaches the subdomain rule.
        #expect(domains(["sub.example.com", "other.example"], ["example.com/ok"]) == ["other.example"])
        // A wildcard exception may reach any domain.
        #expect(domains(["sub.example.com", "other.example"], ["*/ok"]).isEmpty)
        #expect(domains(["sub.example.com"], ["*item=42*"]).isEmpty)
        // A wildcard exception whose fixed part can't reach the domain leaves it in.
        #expect(domains(["sub.example.com", "other.example"], ["*.other.example/ok"]) == ["sub.example.com"])
        // Unrelated exceptions leave it in; one on a subdomain keeps it out, as before.
        #expect(domains(["example.com"], ["elsewhere.example/ok"]) == ["example.com"])
        #expect(domains(["example.com"], ["a.example.com/ok"]).isEmpty)
        // International names are compared in punycode, whichever side spells them out.
        #expect(domains(["bücher.example", "other.example"], ["xn--bcher-kva.example/ok"]) == ["other.example"])
        #expect(domains(["xn--bcher-kva.example", "other.example"], ["shop.bücher.example/ok"]) == ["other.example"])
        #expect(domains(["BÜCHER.example"], ["bücher.example/ok"]).isEmpty)
        // A wildcard label with international letters overlaps more, never less.
        #expect(domains(["xn--bcher-kva.example"], ["*ücher.example/ok"]).isEmpty)
    }

    @Test func safeSearchFollowsProtection() {
        var p = Filter.protection
        p.sources = []
        #expect(ResolverFiles.render(filters: [p], lists: { _ in nil }, blockDomains: []).cloakingRules
            .contains("forcesafesearch.google.com"))
        p.enabled = false
        #expect(lines(ResolverFiles.render(filters: [p], lists: { _ in nil }, blockDomains: []).cloakingRules).isEmpty)
    }

    @Test func blockDomainsAreThePureDomainsOfBlockingBlocks() {
        let config = Configuration(blocks: [
            Block(name: "Social", web: ["reddit.com", "x.com/home", "news.example"], exceptions: ["news.example/ok"]),
            Block(name: "Off", enabled: false, web: ["off.example"]),
            Block(name: "Allowance", web: ["video.example"], continuousBreak: .allowance(minutes: 10, reset: .day)),
        ])
        let now = local(2026, 12, 1, 18, 0)
        let counting = EffectivePolicy(configuration: config, at: now, clock: warsaw)
        let files = ResolverFiles.render(filters: [], lists: { _ in nil }, blockDomains: counting.dnsDomains)
        #expect(lines(files.blockDomains) == ["reddit.com"])
        // With the agent silent, allowances count as used up and their domains go to DNS too.
        let silent = EffectivePolicy(configuration: config, at: now, allowancesSuspended: true, clock: warsaw)
        #expect(silent.dnsDomains == ["reddit.com", "video.example"])
    }

    @Test func writerReplacesFilesAtomicallyAndOnlyWhenChanged() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("corn-control-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let writer = ResolverWriter(directory: dir.appendingPathComponent("resolver"))
        var files = ResolverFiles.render(filters: [Filter(name: "F", extraDomains: ["a.example"])], lists: { _ in nil }, blockDomains: [])
        #expect(try writer.write(files).count == 5)
        #expect(try writer.write(files).isEmpty)
        files = ResolverFiles.render(filters: [Filter(name: "F", extraDomains: ["a.example"])], lists: { _ in nil }, blockDomains: ["b.example"])
        // A block domain changes its own list and the one file the resolver reads.
        #expect(try writer.write(files) == [ResolverFiles.blockDomainsFile, ResolverFiles.servedBlockedNamesFile])
        let url = writer.directory.appendingPathComponent(ResolverFiles.blockDomainsFile)
        #expect(try String(contentsOf: url, encoding: .utf8).hasSuffix("b.example\n"))
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect((attrs[.posixPermissions] as? Int) == 0o644)
        // No temporary file is left behind.
        #expect(try FileManager.default.contentsOfDirectory(atPath: writer.directory.path).sorted()
            == ["allowed-names.txt", "block-domains.txt", "blocked-names.txt", "cloaking-rules.txt", "resolver-blocked-names.txt"])
    }

    @Test func theResolverReadsFilterNamesAndBlockDomainsFromOneFile() {
        let files = ResolverFiles.render(filters: [Filter(name: "F", extraDomains: ["a.example"]), Filter(name: "Off", enabled: false, extraDomains: ["off.example"])],
                                         lists: { _ in nil }, blockDomains: ["b.example", "a.example"])
        #expect(lines(files.servedBlockedNames) == ["a.example", "b.example"])
        #expect(lines(files.blockedNames) == ["a.example"])
        #expect(lines(files.blockDomains) == ["a.example", "b.example"])
        #expect(ResolverFiles.servedFiles == ["resolver-blocked-names.txt", "allowed-names.txt", "cloaking-rules.txt"])
    }

    @Test func atomicWriteFailureLeavesTheOldFile() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("corn-control-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("blocked-names.txt")
        try AtomicFile.write(Data("old\n".utf8), to: url, mode: 0o644)
        // The target path is a non-empty directory: the rename fails and the temporary file goes away.
        let blocker = dir.appendingPathComponent("dir")
        try FileManager.default.createDirectory(at: blocker.appendingPathComponent("x"), withIntermediateDirectories: true)
        #expect(throws: AtomicFileError.self) { try AtomicFile.write(Data("new\n".utf8), to: blocker, mode: 0o644) }
        #expect(try String(contentsOf: url, encoding: .utf8) == "old\n")
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent(".dir.tmp").path))
    }
}

@Suite struct ListCacheTests {
    let source = ListSource(url: "http://127.0.0.1/list.txt", format: .domains)
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    func body(_ names: [String]) -> ListFetch {
        .body(Data(names.joined(separator: "\n").utf8), etag: "\"v1\"", lastModified: "Tue, 01 Dec 2026 10:00:00 GMT")
    }

    @Test func keepsTheLastGoodCopy() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("corn-control-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        var cache = ListCache(directory: dir)
        #expect(cache.isDue(source, at: t0))
        #expect(cache.entries(source) == nil)

        let names = (1...10).map { "d\($0).example" }
        #expect(cache.apply(body(names), for: source, at: t0) == .updated(names))
        #expect(cache.records[source]?.etag == "\"v1\"")
        #expect(!cache.isDue(source, at: t0.addingTimeInterval(3600)))

        let failures: [ListFetch] = [
            .failed("HTTP 500"),
            .body(Data("<html>not a list</html>".utf8), etag: nil, lastModified: nil),
            body(["d1.example", "d2.example"]),  // under half: truncated
        ]
        for (i, f) in failures.enumerated() {
            guard case .kept = cache.apply(f, for: source, at: t0.addingTimeInterval(TimeInterval(i))) else {
                Issue.record("failure \(i) replaced the good copy"); continue
            }
            #expect(cache.entries(source) == names)
        }
        #expect(cache.records[source]?.error != nil)
        // A failed attempt waits for the retry interval, then the source is due again.
        #expect(!cache.isDue(source, at: t0.addingTimeInterval(60)))

        // A new process reads the same last good copy back.
        var reloaded = ListCache(directory: dir)
        reloaded.load()
        #expect(reloaded.entries(source) == names)
        #expect(reloaded.records[source]?.entries == 10)

        #expect(reloaded.apply(.notModified, for: source, at: t0.addingTimeInterval(86_400)) == .unchanged)
        #expect(reloaded.records[source]?.error == nil)
        #expect(reloaded.records[source]?.fetchedAt == t0.addingTimeInterval(86_400))
        #expect(reloaded.isDue(source, at: t0.addingTimeInterval(2 * 86_400)))
    }

    @Test func aRealShrinkIsAcceptedOnceItStaysTheSame() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("corn-control-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        var cache = ListCache(directory: dir)
        let names = (1...10).map { "d\($0).example" }
        #expect(cache.apply(body(names), for: source, at: t0) == .updated(names))
        let small = body(["d1.example", "d2.example"])
        guard case .kept = cache.apply(small, for: source, at: t0.addingTimeInterval(100)) else { Issue.record("first shrink"); return }
        guard case .kept = cache.apply(small, for: source, at: t0.addingTimeInterval(1800)) else { Issue.record("too soon"); return }
        // A different shrunk download starts the wait again.
        guard case .kept = cache.apply(body(["d3.example"]), for: source, at: t0.addingTimeInterval(1900)) else {
            Issue.record("other shrink"); return
        }
        guard case .kept = cache.apply(small, for: source, at: t0.addingTimeInterval(4000)) else { Issue.record("restarted"); return }
        #expect(cache.apply(small, for: source, at: t0.addingTimeInterval(4000 + 3600)) == .updated(["d1.example", "d2.example"]))
        #expect(cache.records[source]?.entries == 2)
    }

    @Test func oversizedDownloadsAreRefusedUnparsed() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("corn-control-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        var cache = ListCache(directory: dir)
        let huge = Data(count: ListCache.maxSize + 1)
        #expect(cache.apply(.body(huge, etag: nil, lastModified: nil), for: source, at: t0) == .kept("the download is larger than 64 MiB"))
    }

    @Test func storageFailuresStayCoherent() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("corn-control-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        var cache = ListCache(directory: dir)
        let names = (1...4).map { "d\($0).example" }
        // index.json can't be written (a non-empty directory sits at its path): the new copy still counts.
        try FileManager.default.createDirectory(at: cache.indexURL.appendingPathComponent("x"), withIntermediateDirectories: true)
        #expect(cache.apply(body(names), for: source, at: t0) == .updated(names))
        #expect(cache.indexError != nil)
        #expect(cache.entries(source) == names)
        try FileManager.default.removeItem(at: cache.indexURL)
        #expect(cache.apply(.notModified, for: source, at: t0.addingTimeInterval(60)) == .unchanged)
        #expect(cache.indexError == nil)

        // The copy can't be written: the last good one and its record stay.
        try FileManager.default.removeItem(at: cache.copyURL(source))
        try FileManager.default.createDirectory(at: cache.copyURL(source).appendingPathComponent("x"), withIntermediateDirectories: true)
        guard case .kept = cache.apply(body(names + ["d5.example"]), for: source, at: t0.addingTimeInterval(120)) else {
            Issue.record("a copy that can't be written was accepted"); return
        }
        #expect(cache.records[source]?.entries == 4)
        #expect(cache.records[source]?.fetchedAt == t0.addingTimeInterval(60))
    }

    @Test func notModifiedWithoutACopyIsAFailure() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("corn-control-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        var cache = ListCache(directory: dir)
        guard case .kept = cache.apply(.notModified, for: source, at: t0) else { Issue.record("304 without a copy"); return }
        #expect(cache.entries(source) == nil)
    }
}

@Suite struct FilterLockTests {
    let t0 = local(2026, 12, 1, 18, 0)
    let list = ListSource(url: "https://lists.example/a.txt", format: .domains)

    @Test func tighteningAndLoosening() {
        let old = Filter(name: "Ads", sources: [list], allowlist: ["ok.example"], extraDomains: ["more.example"], lock: .delay(minutes: 5))
        func tightens(_ change: (inout Filter) -> Void) -> Bool {
            var new = old
            change(&new)
            return ChangeClassifier.isTightening(from: old, to: new)
        }
        #expect(tightens { $0.extraDomains.append("new.example") })
        #expect(tightens { $0.allowlist = [] })
        #expect(tightens { $0.sources.append(ListSource(url: "https://lists.example/b.txt", format: .hosts)) })
        #expect(tightens { $0.lock = .delay(minutes: 10) })
        #expect(tightens { $0.name = "Renamed" })
        #expect(!tightens { $0.enabled = false })
        #expect(!tightens { $0.allowlist.append("free.example") })
        #expect(!tightens { $0.extraDomains = [] })
        #expect(!tightens { $0.sources = [] })
        #expect(!tightens { $0.sources[0].format = .hosts })
        #expect(!tightens { $0.lock = .none })
        var off = old
        off.enabled = false
        #expect(ChangeClassifier.isTightening(from: off, to: old))
    }

    func controller(_ filters: [Filter]) -> DaemonController {
        DaemonController(state: DaemonState(configuration: Configuration(filters: filters)),
                         engine: LockEngine(clock: warsaw), lastUsageReport: t0)
    }

    @Test func lockedFilterThroughRequests() {
        let f = Filter(name: "Adult", enabled: false, sources: [list], lock: .delay(minutes: 30))
        var c = controller([f])
        #expect(c.handle(.setFilterEnabled(filter: "adult", enabled: true), at: t0) == .done("switched Adult on"))
        guard case .refused = c.handle(.setFilterEnabled(filter: "Adult", enabled: false), at: t0) else {
            Issue.record("switching off a locked filter"); return
        }
        var allow = c.state.configuration.filters[0]
        allow.allowlist = ["ok.example"]
        guard case .refused = c.handle(.saveFilter(allow), at: t0) else { Issue.record("allowlisting a locked filter"); return }
        var extra = c.state.configuration.filters[0]
        extra.extraDomains = ["more.example"]
        #expect(c.handle(.saveFilter(extra), at: t0) == .done("saved filter Adult"))
        guard case .refused = c.handle(.deleteFilter("Adult"), at: t0) else { Issue.record("deleting a locked filter"); return }

        guard case .done = c.handle(.unlockFilter(filter: "Adult", text: nil), at: t0) else { Issue.record("unlock"); return }
        #expect(c.status(at: t0).filters[0].lock == .waiting(until: t0.addingTimeInterval(30 * 60)))
        // The minute tick keeps the filter's pending unlock and ends it after the delay.
        c.tick(at: t0.addingTimeInterval(60))
        #expect(c.state.lockState(f.id).unlockRequestedAt == t0)
        let after = t0.addingTimeInterval(30 * 60)
        #expect(c.handle(.setFilterEnabled(filter: "Adult", enabled: false), at: after) == .done("switched Adult off"))
        #expect(c.handle(.setFilterEnabled(filter: "Nope", enabled: false), at: after) == .failed("no filter named Nope"))
    }

    @Test func protectionStaysLocked() {
        var c = controller([Filter.protection])
        #expect(c.handle(.unlockFilter(filter: "Protection", text: nil), at: t0)
            == .refused("Protection stays locked and can't be unlocked"))
        guard case .refused = c.handle(.setFilterEnabled(filter: "Protection", enabled: false), at: t0) else {
            Issue.record("switching off Protection"); return
        }
        guard case .refused = c.handle(.deleteFilter("Protection"), at: t0) else { Issue.record("deleting Protection"); return }
        var safe = c.state.configuration.filters[0]
        safe.resolver?.safeSearch = false
        guard case .refused = c.handle(.saveFilter(safe), at: t0) else { Issue.record("SafeSearch off"); return }
        var more = c.state.configuration.filters[0]
        more.extraDomains.append("bypass.example")
        #expect(c.handle(.saveFilter(more), at: t0) == .done("saved filter Protection"))
        #expect(c.status(at: t0).filters[0].lock == .permanent)
        var second = Filter.protection
        second.id = UUID()
        second.name = "Second"
        #expect(c.handle(.saveFilter(second), at: t0) == .failed("only one filter can hold resolver settings"))
    }

    @Test func importKeepsFiltersOrSendsThemThroughTheLocks() {
        let locked = Filter(name: "Adult", sources: [list], lock: .delay(minutes: 30))
        var c = controller([locked])
        let blocks = Configuration(blocks: [Block(name: "Social", web: ["reddit.com"])])
        #expect(c.handle(.importConfiguration(blocks), at: t0) == .done("imported 1 block"))
        #expect(c.state.configuration.filters == [locked])

        var off = locked
        off.enabled = false
        guard case .refused = c.handle(.importConfiguration(Configuration(blocks: blocks.blocks, filters: [off])), at: t0) else {
            Issue.record("import switching off a locked filter"); return
        }
        let other = Filter(name: "Other", extraDomains: ["x.example"])
        guard case .refused = c.handle(.importConfiguration(Configuration(filters: [other])), at: t0) else {
            Issue.record("import dropping a locked filter"); return
        }
        #expect(c.handle(.importConfiguration(Configuration(filters: [locked, other])), at: t0) == .done("imported 0 blocks"))
        #expect(c.state.configuration.filters.map(\.name) == ["Adult", "Other"])
    }

    @Test func filtersAreValidatedAndDecodedWithDefaults() throws {
        var c = controller([])
        #expect(c.handle(.saveFilter(Filter(name: "Bad", sources: [ListSource(url: "file:///etc/hosts", format: .hosts)])), at: t0)
            == .failed("Bad: “file:///etc/hosts” is not an http(s) address"))
        #expect(c.handle(.saveFilter(Filter(name: "Bad", extraDomains: ["com"])), at: t0) == .failed("Bad: “com” is not a domain"))
        let block = Block(name: "B")
        #expect(Configuration(blocks: [block], filters: [Filter(id: block.id, name: "F")]).problems
            == ["filter ID \(block.id.uuidString) is used more than once"])

        let json = """
            {"version": 1, "blocks": [], "filters": [{"id": "5E5E0000-0000-4000-8000-0000000000AA", "name": "Fixture",
             "sources": [{"url": "http://127.0.0.1:8000/hosts.txt", "format": "hosts"}]}]}
            """
        let config = try JSONDecoder().decode(Configuration.self, from: Data(json.utf8))
        #expect(config.filters[0].enabled && config.filters[0].lock == .none && config.filters[0].allowlist.isEmpty)
        let old = try JSONDecoder().decode(Configuration.self, from: Data(#"{"version": 1, "blocks": []}"#.utf8))
        #expect(old.filters.isEmpty)
        #expect(Filter.presets.map(\.name) == ["Adult", "Ads & trackers", "Malware", "Protection"])
        #expect(Configuration(filters: Filter.presets).problems.isEmpty)
        #expect(Filter.missingPresets(in: Configuration()) == Filter.presets)
        // A store an interrupted start left with only some presets gets Protection.
        #expect(Filter.missingPresets(in: Configuration(filters: [Filter.adult])) == [Filter.protection])
        #expect(Filter.missingPresets(in: Configuration(filters: [Filter.adult, Filter.protection])).isEmpty)
    }

    @Test func onLinuxEveryPresetIsAddedSwitchedOffAndAStoreWithAllOfThemIsUnchanged() {
        // macOS (the default) starts Adult and Protection on; Linux gets the same filters, all off.
        #expect(Filter.missingPresets(in: Configuration()).filter(\.enabled).map(\.name) == ["Adult", "Protection"])
        let off = Filter.missingPresets(in: Configuration(), switchedOn: false)
        #expect(off.map(\.id) == Filter.presets.map(\.id))
        #expect(off.allSatisfy { !$0.enabled })
        #expect(off.map { var f = $0; f.enabled = true; return f } == Filter.presets.map { var f = $0; f.enabled = true; return f })
        // A store with filters but no Protection gets it, on macOS switched on and on Linux switched off, so nothing
        // pins DNS that nobody switched on (at a start or after `uninstall --cancel`).
        for filters in [[Filter.adult], [Filter(name: "Mine")]] {
            #expect(Filter.missingPresets(in: Configuration(filters: filters)).map(\.enabled) == [true])
            let added = Filter.missingPresets(in: Configuration(filters: filters), switchedOn: false)
            #expect(added.map(\.id) == [Filter.protectionID])
            #expect(added.map(\.enabled) == [false])
        }
        // A store that has Protection gets nothing on either system.
        #expect(Filter.missingPresets(in: Configuration(filters: [Filter.adult, Filter.protection]), switchedOn: false).isEmpty)
        #expect(DaemonController().presetsToAdd(switchedOn: false) == off)
        #expect(DaemonController().presetsToAdd == Filter.presets)
    }
}

@Suite struct FilterDraftTests {
    @Test func aFilterReadIntoADraftComesBackUnchanged() {
        let f = Filter(
            name: "Custom", enabled: false,
            sources: [ListSource(url: "https://lists.example/a.txt", format: .hosts)],
            allowlist: ["ok.example"], extraDomains: ["more.example"],
            lock: .randomText(length: 12, kind: .words, hidden: true, clearOnError: false),
            lockWindow: LockWindow(kind: .lockedDuring, startMinute: 60, endMinute: 120, days: [0, 6])
        )
        #expect(FilterDraft(f).filter == f)
        #expect(FilterDraft(.protection).filter == .protection)
        #expect(FilterDraft(.protection).isProtection)
        #expect(!FilterDraft(.adsAndTrackers).isProtection)
    }

    @Test func domainsAndSourcesAreAddedInResolverForm() {
        var d = FilterDraft()
        d.name = " Mine "
        #expect(d.addDomains("Allowed.Example\n\nbad name\n*.allowed.example\nallowed.example.", toAllowlist: true)
            == ["“bad name” is not a domain"])
        #expect(d.allowlist == ["allowed.example"])
        #expect(d.addDomains("extra.example\nlocalhost", toAllowlist: false) == ["“localhost” is not a domain"])
        #expect(d.extraDomains == ["extra.example"])
        #expect(d.addSource("ftp://lists.example/x", format: .domains) == "“ftp://lists.example/x” is not an http(s) address")
        #expect(d.addSource(" https://lists.example/x ", format: .domains) == nil)
        #expect(d.addSource("https://lists.example/x", format: .domains) == nil)
        #expect(d.sources == [ListSource(url: "https://lists.example/x", format: .domains)])
        d.lock.kind = .delay
        d.lock.delayMinutes = "30"
        let f = d.filter
        #expect(f?.name == "Mine")
        #expect(f?.lock == .delay(minutes: 30))
        #expect(f?.lockWindow == nil)
    }

    @Test func aLockTheDaemonAcceptedNeverBlocksAnUnrelatedEdit() {
        let long = Filter(name: "Long", sources: [ListSource(url: "https://lists.example/a.txt", format: .domains)],
                          lock: .delay(minutes: 20_160))
        var d = FilterDraft(long)
        #expect(d.addDomains("more.example", toAllowlist: false).isEmpty)
        #expect(d.problems.isEmpty)
        #expect(d.filter?.lock == .delay(minutes: 20_160))
        #expect(d.filter?.extraDomains == ["more.example"])
        // Protection with such a lock (its lock controls are hidden) saves too.
        var protection = Filter.protection
        protection.lock = .randomText(length: 900, kind: .characters, hidden: false, clearOnError: true)
        #expect(FilterDraft(protection).filter == protection)
        // A changed lock is checked against the editor's ranges.
        d.lock.delayMinutes = "20161"
        #expect(d.problems == ["delay must be a number from 1 to 10080"])
        d.lock.delayMinutes = "20160"
        #expect(d.problems.isEmpty)
    }

    @Test func aLockWindowTheDaemonAcceptedNeverBlocksAnUnrelatedEdit() {
        // Protection hides its window controls, so a window the editor would refuse must save as it is.
        var protection = Filter.protection
        protection.lockWindow = LockWindow(kind: .unlockableOnlyDuring, startMinute: 2_000, endMinute: 60, days: [])
        // The daemon accepts it (validation is configuration-wide, so refusing it would block every later save).
        #expect(Configuration(filters: [protection]).problems.isEmpty)
        var d = FilterDraft(protection)
        #expect(d.problems.isEmpty)
        #expect(d.filter == protection)
        #expect(d.addDomains("more.example", toAllowlist: false).isEmpty)
        #expect(d.filter?.lockWindow == protection.lockWindow)
        // A changed window is checked against the editor's rules.
        d.lock.window.kind = .lockedDuring
        #expect(d.problems == ["the lock window needs at least one day", "lock window start must be a time like 09:30"])
        d.lock.window.days = [0]
        d.lock.window.from = "22:00"
        #expect(d.problems.isEmpty)
        #expect(d.filter?.lockWindow == LockWindow(kind: .lockedDuring, startMinute: 22 * 60, endMinute: 60, days: [0]))
    }

    @Test func formProblems() {
        var d = FilterDraft()
        d.lock.kind = .delay
        d.lock.delayMinutes = "0"
        #expect(d.problems == ["a filter needs a name", "delay must be a number from 1 to 10080"])
        #expect(d.filter == nil)
    }
}

@Suite struct ListStatusTests {
    @Test func statusCarriesListDownloadsAndOlderRepliesDecode() throws {
        let source = ListSource(url: "https://lists.example/a.txt", format: .domains)
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        let status = ResolverStatus(state: .filesOnly, lists: [ListStatus(source: source, fetchedAt: at, attemptedAt: at,
                                                                          entries: 1234, error: nil)])
        let back = try DaemonWire.decode(ResolverStatus.self, from: DaemonWire.encode(status))
        #expect(back == status)
        #expect(back.list(source)?.entries == 1234)
        #expect(back.list(ListSource(url: "https://lists.example/b.txt", format: .domains)) == nil)

        let old = try DaemonWire.decode(ResolverStatus.self, from: Data(#"{"state":{"filesOnly":{}},"waiting":[]}"#.utf8))
        #expect(old.lists.isEmpty)
    }

    @Test func summarySaysWhatTheCacheKnows() {
        let source = ListSource(url: "https://lists.example/a.txt", format: .domains)
        var record = ListRecord(source: source)
        record.attemptedAt = Date()
        record.error = "HTTP 404"
        #expect(ListStatus(record).summary == "no copy yet · last attempt failed: HTTP 404")
        record.fetchedAt = Date()
        record.entries = 1
        record.error = nil
        #expect(ListStatus(record).summary.hasPrefix("1 entry · refreshed "))
    }
}
