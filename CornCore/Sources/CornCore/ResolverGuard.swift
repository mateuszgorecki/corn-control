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
    /// Enables pf with an enable reference (`pfctl -E`); returns the reference's token.
    func enablePF() throws -> String
    /// Releases an enable reference (`pfctl -X`); pf goes off when no reference is left.
    func releasePF(token: String) throws
    var flags: any FileFlags { get }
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
        try GuardedFile.write(Data(ResolverJob.plist(paths: paths).utf8), to: paths.plist, flags: flags)
        try GuardedFile.write(Data(PFAnchor.render(bootstrap: settings.bootstrap).utf8), to: paths.anchorRules, flags: flags) {
            anchorChanged = true
        }
    }

    /// Set when the pf rules changed and are not loaded yet.
    private var anchorChanged = false
    /// The config changed (or a restart failed) and the running service hasn't been restarted with it.
    public private(set) var restartPending = false
    /// A list file changed and the running service hasn't reread it.
    public private(set) var reloadPending = false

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
        guard system.resolverAnswers() else {
            if state != .running { state = .starting }
            return
        }
        if try system.pinDNS() { say("pointed the network services' DNS at 127.0.0.1") }
        if anchorChanged || !system.anchorLoaded(paths.names.anchor) {
            try system.loadAnchor(paths.names.anchor, rules: paths.anchorRules)
            anchorChanged = false
            say("loaded the pf anchor \(paths.names.anchor)")
        }
        // Only a pf that is off gets an enable reference of ours, kept on disk until the resolver goes;
        // one that is on was enabled by someone else and stays theirs to turn off.
        if !system.pfEnabled() {
            let token = try system.enablePF()
            try PFEnableTokens.add(token, to: paths.pfTokens)
            say("enabled pf")
        }
        state = .running
    }

    /// Takes down pf, the DNS settings and the service (no enforced filter has resolver settings).
    private func removeAll() {
        guard let system else { return }
        let label = paths.names.label, anchor = paths.names.anchor
        do {
            if system.anchorPresent(anchor) {
                try system.unloadAnchor(anchor)
                say("removed the pf anchor \(anchor)")
            }
            let tokens = PFEnableTokens.read(paths.pfTokens)
            if !tokens.isEmpty {
                for token in tokens {
                    // A reference pf no longer knows (e.g. pf was disabled by hand since) is gone anyway.
                    do { try system.releasePF(token: token) } catch { say("pf enable reference \(token): \(error)") }
                }
                try FileManager.default.removeItem(at: paths.pfTokens)
                say("released pf's enable reference")
            }
            if system.serviceLoaded(label) {
                try system.unpinDNS()
                try system.unloadService(label)
                say("stopped dnscrypt-proxy")
            }
        } catch {
            say("can't take the resolver down: \(error)")
        }
    }

    /// Log sink (the daemon sets it).
    public var log: (String) -> Void = { _ in }
    private func say(_ s: String) { log(s) }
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

/// The tokens of the daemon's pf enable references, one per line.
public enum PFEnableTokens {
    public static func read(_ url: URL) -> [String] {
        ((try? String(contentsOf: url, encoding: .utf8)) ?? "").split(whereSeparator: \.isNewline).map(String.init)
    }

    public static func add(_ token: String, to url: URL) throws {
        try AtomicFile.write(Data((read(url) + [token]).map { $0 + "\n" }.joined().utf8), to: url, mode: 0o600)
    }
}
