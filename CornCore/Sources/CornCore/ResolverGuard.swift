import Foundation

/// The system calls behind the daemon's resolver: launchd, pf, the network services' DNS settings, the
/// dnscrypt-proxy binary and file flags. The production daemon implements it; tests use a fake.
public protocol ResolverSystem: AnyObject {
    /// What shows `corn-control-macos.sh`'s resolver is installed, or `nil` (`ScriptInstall.evidence`).
    func scriptInstall() -> String?
    /// The version an installed binary reports, or `nil` when there is none or it doesn't run.
    func binaryVersion(_ binary: URL) -> String?
    /// Downloads, verifies and installs the binary (root-owned); returns its version.
    func installBinary(_ binary: URL) throws -> String
    /// Lets the binary check its config (`-check`); throws with its complaint.
    func checkConfig(binary: URL, config: URL) throws
    func serviceLoaded(_ label: String) -> Bool
    func loadService(_ label: String, plist: URL) throws
    func restartService(_ label: String) throws
    /// Makes the running service read its list files again (SIGHUP), without a restart.
    func reloadService(_ label: String) throws
    func unloadService(_ label: String) throws
    /// Whether the resolver on 127.0.0.1:53 answers a query at all (a blocked answer counts; see
    /// `DNSProbe.answered`).
    func resolverAnswers() -> Bool
    /// Points every network service's DNS at 127.0.0.1; returns whether anything changed.
    @discardableResult func pinDNS() throws -> Bool
    /// Gives every network service pinned to 127.0.0.1 back its automatic DNS.
    func unpinDNS() throws
    /// Whether the main ruleset references the anchor and the anchor holds rules.
    func anchorLoaded(_ anchor: String) -> Bool
    /// Whether the main ruleset references the anchor or the anchor holds rules.
    func anchorPresent(_ anchor: String) -> Bool
    /// Loads the rules into the anchor, referencing it from the main ruleset as needed (filter rules only).
    func loadAnchor(_ anchor: String, rules: URL) throws
    /// Empties the anchor and drops its reference from the main ruleset.
    func unloadAnchor(_ anchor: String) throws
    func pfEnabled() -> Bool
    /// Enables pf with an enable reference (`pfctl -E`); returns its token and the pid pf recorded for it.
    func enablePF() throws -> PFReference
    /// pf's enable references (`pfctl -s References`), or `nil` when they can't be read.
    func pfReferences() -> [PFReference]?
    /// When the system booted (seconds since 1970), or `nil` when that can't be read.
    func bootTime() -> Int?
    /// Releases an enable reference (`pfctl -X`); pf goes off when no reference is left.
    func releasePF(token: String) throws
    var flags: any FileFlags { get }
    /// Whether DNS settings of the daemon are in place even without its service (Linux: a drop-in left by a crash or
    /// a reboot), so taking down removes them anyway.
    func dnsPinned() -> Bool
    /// Whether anything answers on 127.0.0.1:53 at all, also while the machine is offline (Linux: a name the resolver
    /// answers itself). `nil` where the system can't tell: a resolver that doesn't answer is then left as it is.
    func resolverAlive() -> Bool?
    /// Why protection is only partly in place although every step succeeded (Linux: system DNS can't be pinned, only
    /// the firewall is on), or `nil`.
    func protectionGap() -> String?
}

extension ResolverSystem {
    /// macOS: the DNS settings are only ever taken down with the service.
    public func dnsPinned() -> Bool { false }
    /// macOS: a resolver that stops answering is not told from a machine that is offline.
    public func resolverAlive() -> Bool? { nil }
    /// macOS: every step that succeeds is in place.
    public func protectionGap() -> String? { nil }
}

/// Keeps the daemon's resolver in step with the enforced resolver settings: writes the config, the pf
/// rules and the launchd plist; with a system (root), also installs the binary, runs the service, points
/// the system's DNS at it and loads pf once it answers, makes it reread its list files when they change
/// (SIGHUP; a restart if that fails), restarts it when its config changes, and keeps the files immutable.
/// A reload or restart that fails stays due until one succeeds. Without a system (dev mode) it only writes the files.
///
/// pf and the DNS settings are removed only when no enforced filter carries resolver settings any more,
/// which the lock rules and the cooldown decide. While `corn-control-macos.sh`'s resolver is installed
/// nothing is started and pf is left alone.
public final class ResolverGuard {
    public let paths: ResolverPaths
    let system: (any ResolverSystem)?
    public private(set) var state: ResolverStatus.State
    /// A failed binary install is tried again after this long.
    public var installRetry: TimeInterval = 10 * 60
    private var lastInstallAttempt: Date?
    private var installError: String?

    public init(paths: ResolverPaths, system: (any ResolverSystem)?) {
        self.paths = paths
        self.system = system
        state = system == nil ? .filesOnly : .starting
    }

    /// One pass. `reload` says a list file the service reads changed.
    public func reconcile(settings: ResolverSettings?, reload: Bool = false, at now: Date) {
        if reload { reloadPending = true }
        // An enable reference whose save failed is saved again first, whatever else this pass does or
        // fails at, so it reaches the disk as soon as the disk takes it.
        if system != nil, heldUnsaved {
            do { try saveHeld() } catch { say("can't keep pf's enable reference on disk yet: \(error)") }
        }
        if let system, let why = system.scriptInstall() {
            state = .scriptInstall(why)
            return
        }
        guard let settings else {
            removeAll()
            state = .noProtection
            return
        }
        if let problem = settings.problem {
            state = .failed("the resolver settings can't be used: \(problem)")
            return
        }
        do {
            try writeFiles(settings)
        } catch {
            state = .failed("can't write the resolver's files: \(error)")
            return
        }
        guard let system else {
            state = .filesOnly
            return
        }
        do {
            try run(system, at: now)
        } catch {
            state = .failed("\(error)")
        }
    }

    /// Writes the config, the plist and the pf rules. A new config makes a restart due, and new rules a
    /// reload of the anchor, as soon as the file is on disk, so a later step that throws can't lose them.
    func writeFiles(_ settings: ResolverSettings) throws {
        let flags = system?.flags
        try FileManager.default.createDirectory(at: paths.directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o755])
        try GuardedFile.write(Data(DnscryptConfig.render(settings, paths: paths).utf8), to: paths.config, flags: flags) {
            restartPending = true
        }
        let rules: String
        switch paths.platform {
        case .macOS:
            try GuardedFile.write(Data(ResolverJob.plist(paths: paths).utf8), to: paths.plist, flags: flags)
            rules = PFAnchor.render(bootstrap: settings.bootstrap)
        case .linux:
            // The unit is shipped, not written; the firewall is the nftables table.
            rules = NFTable.render(table: paths.names.anchor, bootstrap: settings.bootstrap)
        }
        try GuardedFile.write(Data(rules.utf8), to: paths.anchorRules, flags: flags) {
            anchorChanged = true
        }
    }

    /// Set when the pf rules changed and are not loaded yet.
    private var anchorChanged = false
    /// The config changed (or a restart failed) and the running service hasn't been restarted with it.
    public private(set) var restartPending = false
    /// A list file changed and the running service hasn't reread it.
    public private(set) var reloadPending = false

    // MARK: Migration from the script

    /// What the migration does before the handover, while the script's resolver still serves DNS: writes
    /// the files, installs the binary (downloaded and verified) when it is missing, makes them immutable
    /// and lets the binary check the config. Starts nothing; throws with what failed.
    public func prepare(settings: ResolverSettings) throws {
        guard let system else { throw ResolverFailure("dev mode runs no resolver") }
        if let problem = settings.problem { throw ResolverFailure("the resolver settings can't be used: \(problem)") }
        do { try writeFiles(settings) } catch { throw ResolverFailure("can't write the resolver's files: \(error)") }
        if system.binaryVersion(paths.binary) == nil {
            do {
                let version = try system.installBinary(paths.binary)
                installError = nil
                say("installed dnscrypt-proxy \(version)")
            } catch {
                throw ResolverFailure("can't install dnscrypt-proxy: \(error)")
            }
        }
        for f in paths.lockedFiles { try system.flags.setImmutable(f, true) }
        try system.checkConfig(binary: paths.binary, config: paths.config)
    }

    /// Bootstraps the prepared service (port 53 must be free), unless it is loaded already.
    public func startService() throws {
        guard let system else { throw ResolverFailure("dev mode runs no resolver") }
        if system.serviceLoaded(paths.names.label) { return }
        try system.loadService(paths.names.label, plist: paths.plist)
        restartPending = false
        reloadPending = false
    }

    /// Loads the daemon's pf rules into its anchor.
    public func loadAnchor() throws {
        guard let system else { throw ResolverFailure("dev mode runs no resolver") }
        try system.loadAnchor(paths.names.anchor, rules: paths.anchorRules)
        anchorChanged = false
        say("loaded the pf anchor \(paths.names.anchor)")
    }

    private func run(_ system: any ResolverSystem, at now: Date) throws {
        if system.binaryVersion(paths.binary) == nil {
            if let last = lastInstallAttempt, now.timeIntervalSince(last) < installRetry, let installError {
                state = .failed(installError)
                return
            }
            lastInstallAttempt = now
            do {
                let version = try system.installBinary(paths.binary)
                installError = nil
                say("installed dnscrypt-proxy \(version)")
            } catch {
                installError = "can't install dnscrypt-proxy: \(error)"
                state = .failed(installError!)
                return
            }
        }
        for f in paths.lockedFiles { try system.flags.setImmutable(f, true) }
        let label = paths.names.label
        let loaded = system.serviceLoaded(label)
        if !loaded || restartPending { try system.checkConfig(binary: paths.binary, config: paths.config) }
        if !loaded {
            try system.loadService(label, plist: paths.plist)
            restartPending = false
            reloadPending = false
        } else if restartPending {
            try system.restartService(label)
            restartPending = false
            reloadPending = false
            // It answers again in a moment; the next pass checks.
            if state != .running { state = .starting }
            return
        } else if reloadPending {
            do {
                try system.reloadService(label)
            } catch {
                say("can't make dnscrypt-proxy reread its lists (\(error)); restarting it")
                restartPending = true
                try system.restartService(label)
                restartPending = false
                reloadPending = false
                if state != .running { state = .starting }
                return
            }
            reloadPending = false
        }
        var offline = false
        if !system.resolverAnswers() {
            let alive = system.resolverAlive()
            // Its unit was up the whole pass, yet nothing answers even a name it answers itself: hung, not offline.
            if loaded, alive == false {
                offlinePasses = 0
                deadPasses += 1
                guard deadPasses >= restartAfterDeadPasses else {
                    state = .failed("the resolver doesn't answer on 127.0.0.1:53")
                    return
                }
                deadPasses = 0
                say("nothing answered on 127.0.0.1:53 in \(restartAfterDeadPasses) passes in a row; restarting dnscrypt-proxy")
                try system.restartService(label)
                state = .failed("the resolver stopped answering on 127.0.0.1:53; restarted it")
                return
            }
            deadPasses = 0
            guard alive == true else {
                offlinePasses = 0
                if state != .running { state = .starting }
                return
            }
            // It answers names of its own but gets nothing from its upstream: no way out (offline, or a VPN's kill
            // switch). Nothing is restarted, and what is in place is still checked and repaired below; status says
            // why names don't resolve. Protection that was never in place waits for the upstream: a machine whose
            // DNS works isn't pointed at a resolver that has never resolved anything.
            offlinePasses += 1
            guard wasInPlace || system.dnsPinned() else {
                state = offlinePasses >= noWayOutAfterPasses ? .failed(Self.notSetUpYet) : .starting
                return
            }
            offline = true
        }
        deadPasses = 0
        if !offline { offlinePasses = 0 }
        if try system.pinDNS() { say("pointed the network services' DNS at 127.0.0.1") }
        if anchorChanged || !system.anchorLoaded(paths.names.anchor) {
            try system.loadAnchor(paths.names.anchor, rules: paths.anchorRules)
            anchorChanged = false
            say("loaded the pf anchor \(paths.names.anchor)")
        }
        // Only a pf that is off gets an enable reference of ours, kept on disk until the resolver goes;
        // one that is on was enabled by someone else and stays theirs to turn off.
        var held = try heldReferences(system)
        if !system.pfEnabled() {
            held.append(PFEnableReference(try system.enablePF(), boot: system.bootTime()))
            hold(held)
            say("enabled pf")
        }
        do {
            try saveHeld()
        } catch {
            // The reference stays in memory (pf is on through it, so no second one is taken) and the
            // next pass saves it again.
            state = .failed("can't keep pf's enable reference on disk: \(error)")
            return
        }
        wasInPlace = true
        let gap = system.protectionGap()
        if offline, offlinePasses >= noWayOutAfterPasses {
            state = .failed(Self.noWayOut + (gap.map { "; \($0)" } ?? ""))
        } else if let gap {
            state = .failed(gap)
        } else if !offline {
            state = .running
        } else if state != .running {
            state = .starting
        }
    }

    /// Passes in a row in which the resolver's unit was up but nothing answered on 127.0.0.1:53 (`resolverAlive`).
    private var deadPasses = 0
    /// After this many such passes the resolver is restarted.
    public var restartAfterDeadPasses = 3
    /// Passes in a row in which the resolver answered its own names but not one its upstream must answer.
    private var offlinePasses = 0
    /// After this many such passes status says there is no way out.
    public var noWayOutAfterPasses = 2
    /// The status while the resolver reaches no upstream.
    public static let noWayOut = "the resolver gets no answer from its upstream: no way out to the internet (offline, "
        + "or a VPN's kill switch); names don't resolve until it is back, and blocked ones stay blocked"
    /// The status while the resolver reaches no upstream and protection was never in place.
    public static let notSetUpYet = "the resolver gets no answer from its upstream: no way out to the internet (offline, "
        + "or a VPN's kill switch); system DNS and the firewall are left as they are until it answers"
    /// A pass has put system DNS and the firewall in place since they were last taken down, so passes without an
    /// upstream repair them.
    private var wasInPlace = false

    /// Saves what the guard holds only in memory (a pf enable reference whose save failed), so the daemon that
    /// starts next reads it from disk and can release it; throws while the disk doesn't take it. The daemon
    /// calls it on the guard's queue before it exits for an update.
    public func handOver() throws {
        guard system != nil else { return }
        do { try saveHeld() } catch {
            throw ResolverFailure("can't keep pf's enable reference on disk: \(error)")
        }
    }

    /// Whether nothing of the resolver is up: the service isn't loaded, the anchor is gone and no pf enable
    /// reference is held. Always true without a system (dev mode).
    public var isDown: Bool {
        guard let system else { return true }
        guard let held = try? heldReferences(system) else { return false }
        return held.isEmpty && !system.serviceLoaded(paths.names.label) && !system.anchorPresent(paths.names.anchor)
            && !system.dnsPinned()
    }

    /// Takes down pf, the DNS settings and the service (no enforced filter has resolver settings).
    private func removeAll() {
        guard let system else { return }
        wasInPlace = false
        let label = paths.names.label, anchor = paths.names.anchor
        // The enable references go first, so an anchor that can't be removed doesn't keep pf on.
        releaseHeld(system)
        do {
            if system.anchorPresent(anchor) {
                try system.unloadAnchor(anchor)
                say("removed the pf anchor \(anchor)")
            }
            let loaded = system.serviceLoaded(label)
            if loaded || system.dnsPinned() {
                try system.unpinDNS()
            }
            if loaded {
                try system.unloadService(label)
                say("stopped dnscrypt-proxy")
            }
        } catch {
            say("can't take the resolver down: \(error)")
        }
    }

    /// The daemon's pf enable references as last read or changed; `nil` until first needed.
    private var held: [PFEnableReference]?
    /// `held` differs from the file (it changed, and the write hasn't happened or failed).
    private var heldUnsaved = false

    /// The references the daemon holds, read from disk once. Those from an earlier boot are dropped
    /// unreleased: their tokens mean nothing now and could match someone else's.
    private func heldReferences(_ system: any ResolverSystem) throws -> [PFEnableReference] {
        if let held { return held }
        let stored = try PFEnableReferences.read(paths.pfTokens)
        let boot = system.bootTime()
        let current = stored.filter { $0.isFrom(boot: boot) }
        held = current
        if current.count != stored.count {
            heldUnsaved = true
            say("dropped \(stored.count - current.count) pf enable reference(s) from an earlier boot")
        }
        return current
    }

    private func hold(_ references: [PFEnableReference]) {
        held = references
        heldUnsaved = true
    }

    private func saveHeld() throws {
        guard heldUnsaved, let held else { return }
        try PFEnableReferences.write(held, to: paths.pfTokens)
        heldUnsaved = false
    }

    /// Releases the references the daemon holds (`pfctl -X`), but only those pf lists with the same token
    /// and process; any other is not ours any more and is dropped untouched. A release that fails, or
    /// a listing that can't be read, keeps the reference for the next pass (and the next daemon).
    private func releaseHeld(_ system: any ResolverSystem) {
        do {
            var held = try heldReferences(system)
            if !held.isEmpty {
                if let live = system.pfReferences() {
                    held = held.filter { ref in
                        guard ref.isListed(in: live) else {
                            say("pf no longer lists enable reference \(ref.token) as ours; dropped without releasing it")
                            return false
                        }
                        do {
                            try system.releasePF(token: ref.token)
                            say("released pf enable reference \(ref.token)")
                            return false
                        } catch {
                            say("can't release pf enable reference \(ref.token) (\(error)); trying again later")
                            return true
                        }
                    }
                    hold(held)
                } else {
                    say("can't read pf's enable references; releasing ours waits")
                }
            }
            try saveHeld()
        } catch {
            say("can't keep pf's enable references on disk: \(error)")
        }
    }

    /// Log sink (the daemon sets it).
    public var log: (String) -> Void = { _ in }
    private func say(_ s: String) { log(s) }
}

/// Why a resolver step failed.
public struct ResolverFailure: Error, CustomStringConvertible, Equatable {
    public var description: String
    public init(_ description: String) { self.description = description }
}

/// Reading `dig` output.
public enum DNSProbe {
    /// Whether `dig` (without `+short`) got a usable answer from the resolver: a reply with status NOERROR
    /// or NXDOMAIN, which a blocked name gets too. No reply, or SERVFAIL (no upstream reachable), is not.
    public static func answered(_ digOutput: String) -> Bool {
        guard let header = digOutput.split(whereSeparator: \.isNewline).first(where: { $0.contains("->>HEADER<<-") }) else {
            return false
        }
        return header.contains("status: NOERROR") || header.contains("status: NXDOMAIN")
    }
}
