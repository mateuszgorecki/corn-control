import Foundation

/// The system calls the migration needs on top of the resolver's and the policy writer's.
public protocol MigrationSystem: ResolverSystem, PolicySystem {
    /// Whether the daemon runs as root.
    var isRoot: Bool { get }
    /// Runs the binary with `config` (listening on 127.0.0.1:`port`) until it answers a query, then stops
    /// it; returns how long it took to answer. Throws when it doesn't answer within `timeout` seconds.
    func warmUp(binary: URL, config: URL, port: Int, timeout: TimeInterval) throws -> TimeInterval
    /// Waits (the handover polls the new resolver).
    func pause(_ seconds: TimeInterval)
}

/// What the daemon knows when `cornctl migrate` asks; `refusal` says why it can't start.
public struct MigrationReadiness: Equatable, Sendable {
    /// What shows the script is installed (`ScriptInstall.evidence`), or `nil`.
    public var scriptEvidence: String?
    /// What shows the script is locked (`ScriptMigration.lockEvidence`), or `nil`.
    public var lockEvidence: String?
    public var root: Bool
    /// The configured and the enforced filters both have Protection (a filter with resolver settings) on.
    public var protectionEnforced: Bool
    /// A change of the Protection filter waits out its cooldown.
    public var protectionWaiting: Bool
    /// The Adult filter, which holds the script's adult lists, is configured and on.
    public var adultOn: Bool
    /// List sources of filters that are on without a good copy yet.
    public var listsWithoutCopy: [String]
    /// A migration is running already.
    public var migrating: Bool

    public init(scriptEvidence: String?, lockEvidence: String?, root: Bool, protectionEnforced: Bool,
                protectionWaiting: Bool, adultOn: Bool, listsWithoutCopy: [String], migrating: Bool) {
        self.scriptEvidence = scriptEvidence
        self.lockEvidence = lockEvidence
        self.root = root
        self.protectionEnforced = protectionEnforced
        self.protectionWaiting = protectionWaiting
        self.adultOn = adultOn
        self.listsWithoutCopy = listsWithoutCopy
        self.migrating = migrating
    }

    /// Why the migration can't start now, or `nil`.
    /// Why a locked script can't be taken over, and what to do (`evidence`: `ScriptMigration.lockEvidence`).
    public static func lockedRefusal(_ evidence: String) -> String {
        "corn-control-macos.sh is locked (\(evidence)); run `sudo corn-control-unlock` first (30 minutes), then migrate"
    }

    public var refusal: String? {
        if migrating { return "a migration is running already" }
        guard scriptEvidence != nil else { return "corn-control-macos.sh is not installed; there is nothing to take over" }
        if let lockEvidence {
            return Self.lockedRefusal(lockEvidence)
        }
        if !root { return "the daemon is not running as root" }
        if !protectionEnforced { return "the Protection filter is not on, so the daemon would filter less than the script" }
        if protectionWaiting { return "a change of the Protection filter is waiting out its cooldown; migrate once it applies" }
        if !adultOn { return "the Adult filter is not on, so the daemon would filter less than the script" }
        if !listsWithoutCopy.isEmpty {
            return "these lists have no good copy yet: \(listsWithoutCopy.joined(separator: ", ")); try again once they are downloaded"
        }
        return nil
    }
}

/// What the migration takes over from the script's own lists: the domains the user added to its extra
/// blocked names, its allowed names and the pages it blocked by browser policy.
public struct ScriptImport: Equatable, Sendable {
    /// Go into the Adult filter's extra domains (the canary domains are Protection's already).
    public var extraDomains: [String]
    /// Go into the Adult filter's allowlist, never into Protection.
    public var allowedNames: [String]
    /// Pages the script blocked by policy (`youtube.com/shorts`), in web rule syntax.
    public var blockedPages: [String]
    /// Lines that are not domains, left out.
    public var skipped: [String]

    /// The block the script's pages become when no block covers them at all times yet.
    public static let blockName = "From the script"
    /// Its lock: as long as the script's own unlock wait.
    public static let blockLock = Lock.delay(minutes: 30)

    public init(extraDomains: [String] = [], allowedNames: [String] = [], blockedPages: [String] = [], skipped: [String] = []) {
        self.extraDomains = extraDomains
        self.allowedNames = allowedNames
        self.blockedPages = blockedPages
        self.skipped = skipped
    }

    /// Reads the script's files; a missing one holds nothing.
    public static func read(_ layout: ScriptLayout) -> ScriptImport {
        let text = { (url: URL) in (try? String(contentsOf: url, encoding: .utf8)) ?? "" }
        var pages: [String] = []
        let copies = (try? FileManager.default.contentsOfDirectory(atPath: layout.managedCopies.path)) ?? []
        for name in copies.sorted() where name.hasSuffix(".plist") {
            let url = layout.managedCopies.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: url),
                  let dict = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
                  let list = dict["URLBlocklist"] as? [String] else { continue }
            for p in list where !pages.contains(p) { pages.append(p) }
        }
        return parse(extraBlocked: text(layout.extraBlocked), allowedNames: text(layout.allowedNames), blockedPages: pages)
    }

    /// The domains of both files (one per line, `#` comments) in resolver form, without duplicates.
    public static func parse(extraBlocked: String, allowedNames: String, blockedPages: [String] = []) -> ScriptImport {
        var skipped: [String] = []
        let extra = names(extraBlocked, skipped: &skipped)
        let allowed = names(allowedNames, skipped: &skipped)
        return ScriptImport(extraDomains: extra, allowedNames: allowed, blockedPages: blockedPages, skipped: skipped)
    }

    static func names(_ text: String, skipped: inout [String]) -> [String] {
        var out: [String] = []
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            guard let d = DomainName.normalize(trimmed) else { skipped.append(trimmed); continue }
            if !out.contains(d) { out.append(d) }
        }
        return out
    }

    /// `configuration` with the import: new extra domains (and, with `allowlist`, allowed names) in the
    /// Adult filter, and a continuous block "From the script" with a 30-minute delay lock for the pages no
    /// enabled block already blocks at all times. `id` names that block. Nothing is added twice.
    public func applied(to configuration: Configuration, allowlist: Bool = true, id: UUID = UUID()) -> Configuration {
        var config = configuration
        if let i = config.filters.firstIndex(where: { $0.id == Filter.adultID }) {
            let protection = Set(config.filters.filter { $0.resolver != nil }.flatMap(\.extraDomains))
            var adult = config.filters[i]
            for d in extraDomains where !protection.contains(d) && !adult.extraDomains.contains(d) { adult.extraDomains.append(d) }
            if allowlist {
                for d in allowedNames where !adult.allowlist.contains(d) { adult.allowlist.append(d) }
            }
            config.filters[i] = adult
        }
        let pages = blockedPages.filter { page in !config.blocks.contains { $0.blocksAtAllTimes(page) } }
        if !pages.isEmpty {
            var name = Self.blockName
            var n = 2
            while config.blocks.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
                name = "\(Self.blockName) \(n)"
                n += 1
            }
            config.blocks.append(Block(id: id, name: name, mode: .continuous, web: pages.map { WebRule($0) }, lock: Self.blockLock))
        }
        return config
    }
}

extension Block {
    /// Whether the block, as configured, blocks `page` (a host with a path) all week without a break,
    /// on the host, `www.` and other subdomains, with no exception letting it through.
    public func blocksAtAllTimes(_ page: String) -> Bool {
        guard enabled else { return false }
        switch mode {
        case .continuous:
            guard continuousBreak == .none else { return false }
        case .scheduled:
            guard coverage.allSatisfy({ $0 }), segments.allSatisfy({ $0.breakRule == .none }) else { return false }
        }
        let urls = ["https://\(page)", "https://www.\(page)/x", "https://m.\(page)/x"].compactMap(NormalizedURL.init)
        guard !urls.isEmpty else { return false }
        return urls.allSatisfy { u in web.contains { $0.matches(u) } && !exceptions.contains { $0.matches(u) } }
    }
}

/// Takes over from `corn-control-macos.sh` without a DNS gap beyond one short handover, in this order:
///
/// 1. (the caller) refuse while it is locked or the daemon would filter less (`MigrationReadiness`), then
///    import its names and pages (`ScriptImport`);
/// 2. prepare while the script's resolver still serves DNS: the binary, the files and `-check`, the
///    script's public resolver list, and a warm-up of the new resolver on another loopback port;
/// 3. stop the script's guard (it would start the old resolver again) and its list update;
/// 4. hand over port 53: boot out the script's resolver, bootstrap the daemon's and wait for it to answer;
///    when it doesn't, boot it out and bring the script's jobs back (rollback);
/// 5. load the daemon's pf anchor, then unload the script's; DNS stays on 127.0.0.1;
/// 6. put back the policy files that were there before the script, so the daemon keeps those (not the
///    script's) as its originals, remove the script's files, then let the daemon write its policies and
///    bring its resolver to `running`.
public final class ScriptMigration {
    public let layout: ScriptLayout
    let system: any MigrationSystem
    let resolver: ResolverGuard
    let policies: PolicyGuard
    let observed: () -> TimeInterval
    /// How long the new resolver gets to answer on port 53 before the rollback.
    public var handoverTimeout: TimeInterval = 60
    /// How long the warm-up gets to answer.
    public var warmUpTimeout: TimeInterval = 90
    /// The loopback port of the warm-up run.
    public var warmUpPort = 10053
    /// The step it starts (for status).
    public var progress: (String) -> Void = { _ in }
    public var log: (String) -> Void = { _ in }

    /// What a migration that went through measured.
    public struct Report: Equatable, Sendable {
        /// Until the warm-up run answered.
        public var warmUp: TimeInterval
        /// From the script's resolver booted out until the daemon's answered: names don't resolve then.
        public var handover: TimeInterval
    }

    /// `observed`: the daemon's observed (monotonic) seconds, which the handover's wait counts.
    public init(layout: ScriptLayout, system: any MigrationSystem, resolver: ResolverGuard, policies: PolicyGuard,
                observed: @escaping () -> TimeInterval) {
        self.layout = layout
        self.system = system
        self.resolver = resolver
        self.policies = policies
        self.observed = observed
    }

    /// What shows the script is locked: its lock marker, or a file `corn-control-lock` makes immutable
    /// still flagged. `nil` when it is unlocked (or was never locked).
    public static func lockEvidence(_ layout: ScriptLayout, flags: any FileFlags) -> String? {
        let fm = FileManager.default
        if fm.fileExists(atPath: layout.lockMarker.path) { return "\(layout.lockMarker.path) exists" }
        if flags.isImmutable(layout.lockedFilesList) { return "\(layout.lockedFilesList.path) is immutable" }
        let list = (try? String(contentsOf: layout.lockedFilesList, encoding: .utf8)) ?? ""
        for line in list.split(whereSeparator: \.isNewline) {
            let path = line.trimmingCharacters(in: .whitespaces)
            if path.isEmpty || path.hasPrefix("#") { continue }
            if flags.isImmutable(URL(fileURLWithPath: path)) { return "\(path) is immutable" }
        }
        return nil
    }

    /// Steps 2 to 6 (see the type). Throws with why it stopped; a failure up to the handover (also the
    /// script locked meanwhile) has changed nothing or rolled back, so the script's resolver serves DNS.
    public func run(settings: ResolverSettings, at now: Date) throws -> Report {
        // 2. Prepare, while the script's resolver still serves DNS.
        progress("preparing the daemon's resolver")
        do {
            try resolver.prepare(settings: settings)
            try copyResolverCache()
        } catch {
            throw ResolverFailure("\(error); nothing was changed, the script's resolver serves DNS")
        }
        progress("warming up the new resolver on 127.0.0.1:\(warmUpPort)")
        let warm: TimeInterval
        do {
            defer { try? FileManager.default.removeItem(at: resolver.paths.warmUpConfig) }
            try AtomicFile.write(Data(DnscryptConfig.render(settings, paths: resolver.paths, port: warmUpPort).utf8),
                                 to: resolver.paths.warmUpConfig, mode: 0o644)
            warm = try system.warmUp(binary: resolver.paths.binary, config: resolver.paths.warmUpConfig, port: warmUpPort,
                                     timeout: warmUpTimeout)
        } catch {
            throw ResolverFailure("the warm-up got no answer (\(error)); nothing was changed, the script's resolver serves DNS")
        }
        say("migration: the warm-up answered after \(Self.seconds(warm))")

        // The script may have been locked during the preparation: nothing of it has changed yet.
        if let lock = Self.lockEvidence(layout, flags: system.flags) {
            throw ResolverFailure(MigrationReadiness.lockedRefusal(lock) + "; nothing was changed, the script's resolver serves DNS")
        }

        // 3 and 4. Stop the guard and the update, then hand over port 53; roll back on any failure.
        var stopped: [String] = []
        let handover: TimeInterval
        do {
            progress("stopping the script's guard and list update")
            for label in [ScriptLayout.guardLabel, ScriptLayout.updateLabel] where system.serviceLoaded(label) {
                try system.unloadService(label)
                stopped.append(label)
            }
            progress("handing over port 53")
            let start = observed()
            if system.serviceLoaded(ScriptLayout.resolverLabel) {
                try system.unloadService(ScriptLayout.resolverLabel)
                stopped.insert(ScriptLayout.resolverLabel, at: 0)
            }
            try resolver.startService()
            while !system.resolverAnswers() {
                if observed() - start >= handoverTimeout {
                    throw ResolverFailure("the daemon's resolver didn't answer within \(Int(handoverTimeout)) s")
                }
                system.pause(1)
            }
            handover = observed() - start
        } catch {
            throw ResolverFailure("\(error); \(rollBack(stopped))")
        }
        say("migration: the daemon's resolver answers; names didn't resolve for \(Self.seconds(handover))")

        // 5 and 6. From here the daemon's resolver serves DNS; a failure leaves it so. While the script's
        // files are there the daemon's guard leaves things alone and a new `cornctl migrate` carries on;
        // once they are gone its guard retries the rest on every pass.
        var removed = false
        do {
            progress("swapping the pf anchors")
            try resolver.loadAnchor()
            if system.anchorPresent(ScriptLayout.anchor) {
                try system.unloadAnchor(ScriptLayout.anchor)
                say("removed the script's pf anchor \(ScriptLayout.anchor)")
            }
            try system.pinDNS()
            progress("taking over the browser policies and removing the script's files")
            try restoreScriptPolicies()
            try removeScriptFiles()
            removed = true
            if let why = system.scriptInstall() { throw ResolverFailure("the script's install is still there: \(why)") }
            policies.reconcile(protection: true)
            if case let .failed(why) = policies.state { throw ResolverFailure(why) }
            resolver.reconcile(settings: settings, at: now)
            guard resolver.state == .running else {
                throw ResolverFailure("the daemon's resolver is \(ResolverStatus(state: resolver.state).summary)")
            }
        } catch {
            throw ResolverFailure("\(error); " + (removed ? Self.retriedByTheGuard : Self.finishedByMigrate))
        }
        return Report(warmUp: warm, handover: handover)
    }

    /// After a failure once the script's files are gone (`cornctl migrate` would find nothing to take over).
    static let retriedByTheGuard = "the script is removed and the daemon's resolver serves DNS; the daemon tries the pf anchor, "
        + "the DNS settings, the browser policies and the resolver again every 30 s. Check that `cornctl status` "
        + "reaches running; if it doesn't, the daemon's log says what keeps failing"
    /// After a failure while the script's files are still there (the daemon's guard leaves them alone).
    static let finishedByMigrate = "the daemon's resolver serves DNS and the script's files are still there; "
        + "`cornctl migrate` finishes from here"

    /// Boots out the daemon's resolver and brings the script's jobs back: its resolver from its plist,
    /// which is still on disk, then the jobs that were stopped. Returns what to tell the user.
    private func rollBack(_ stopped: [String]) -> String {
        var problems: [String] = []
        let ours = resolver.paths.names.label
        if system.serviceLoaded(ours) {
            do { try system.unloadService(ours) } catch { problems.append("can't stop the daemon's resolver: \(error)") }
        }
        var labels = stopped
        if !labels.contains(ScriptLayout.resolverLabel) { labels.insert(ScriptLayout.resolverLabel, at: 0) }
        for label in labels where !system.serviceLoaded(label) {
            do { try system.loadService(label, plist: layout.plist(label)) } catch {
                problems.append("can't start \(label) again: \(error)")
            }
        }
        if problems.isEmpty {
            say("migration rolled back: the script's resolver serves DNS again")
            return "rolled back, the script's resolver serves DNS again"
        }
        say("migration rollback incomplete: \(problems.joined(separator: "; "))")
        return "the rollback failed (\(problems.joined(separator: "; "))); DNS may not work until it is fixed by hand"
    }

    /// Gives the daemon's resolver the script's cached public resolver list (with its signature), so it
    /// doesn't need to fetch it first.
    private func copyResolverCache() throws {
        let fm = FileManager.default
        let pairs = [(layout.resolverCache, resolver.paths.resolverCache),
                     (layout.resolverCacheSignature, resolver.paths.resolverCache.appendingPathExtension("minisig"))]
        guard fm.fileExists(atPath: layout.resolverCache.path), !fm.fileExists(atPath: resolver.paths.resolverCache.path) else { return }
        for (from, to) in pairs where fm.fileExists(atPath: from.path) {
            try AtomicFile.write(try Data(contentsOf: from), to: to, mode: 0o644)
        }
    }

    /// The domains the script wrote a policy file for (its copies in `etc/managed`).
    func scriptPolicyDomains() -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: layout.managedCopies.path)) ?? []
        let domains = names.compactMap { name -> String? in
            if name.hasSuffix(".plist.orig") { return String(name.dropLast(".plist.orig".count)) }
            if name.hasSuffix(".plist") { return String(name.dropLast(".plist".count)) }
            return nil
        }
        return Array(Set(domains)).sorted()
    }

    /// Puts back in Managed Preferences what was there before the script (its `.orig` copy) or removes
    /// the script's file, so the daemon's first write keeps the right original and the script's page
    /// blocklists go with its file.
    private func restoreScriptPolicies() throws {
        let fm = FileManager.default
        let domains = scriptPolicyDomains()
        for domain in domains {
            let dst = policies.paths.managedFile(domain)
            let orig = layout.managedCopies.appendingPathComponent("\(domain).plist.orig")
            try system.flags.setImmutable(dst, false)
            if fm.fileExists(atPath: orig.path) {
                if !fm.fileExists(atPath: policies.paths.managed.path) {
                    try fm.createDirectory(at: policies.paths.managed, withIntermediateDirectories: true,
                                           attributes: [.posixPermissions: 0o755])
                }
                try AtomicFile.write(try Data(contentsOf: orig), to: dst, mode: 0o644)
            } else if fm.fileExists(atPath: dst.path) {
                try fm.removeItem(at: dst)
            }
        }
        if !domains.isEmpty {
            system.reloadPreferences()
            say("put back the policy files from before the script: \(domains.joined(separator: ", "))")
        }
    }

    /// Removes the script's launchd plists, its tree and the links to its commands.
    private func removeScriptFiles() throws {
        let fm = FileManager.default
        for label in ScriptInstall.labels {
            let plist = layout.plist(label)
            try system.flags.setImmutable(plist, false)
            if fm.fileExists(atPath: plist.path) { try fm.removeItem(at: plist) }
        }
        for command in ScriptLayout.commands {
            let link = layout.link(command)
            if let target = try? fm.destinationOfSymbolicLink(atPath: link.path), target.hasPrefix(layout.prefix.path) {
                try fm.removeItem(at: link)
            }
        }
        if fm.fileExists(atPath: layout.prefix.path) {
            let files = fm.enumerator(at: layout.prefix, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []
            for f in files { try system.flags.setImmutable(f, false) }
            try fm.removeItem(at: layout.prefix)
        }
        say("removed corn-control-macos.sh's files")
    }

    static func seconds(_ t: TimeInterval) -> String { String(format: "%.1f s", t) }

    private func say(_ s: String) { log(s) }
}
