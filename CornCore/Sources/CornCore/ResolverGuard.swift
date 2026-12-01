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
    func unloadService(_ label: String) throws
    /// Whether the resolver on 127.0.0.1:53 answers a query.
    func resolverAnswers() -> Bool
    /// Points every network service's DNS at 127.0.0.1; returns whether anything changed.
    @discardableResult func pinDNS() throws -> Bool
    /// Gives every network service pinned to 127.0.0.1 back its automatic DNS.
    func unpinDNS() throws
    /// Whether the main ruleset references the anchor, the anchor holds rules and pf is on.
    func anchorLoaded(_ anchor: String) -> Bool
    /// Loads the rules into the anchor (referencing it from the main ruleset and enabling pf as needed).
    func loadAnchor(_ anchor: String, rules: URL) throws
    func unloadAnchor(_ anchor: String) throws
    var flags: any FileFlags { get }
}

/// Keeps the daemon's resolver in step with the enforced resolver settings: writes the config, the pf
/// rules and the launchd plist; with a system (root), also installs the binary, runs the service, points
/// the system's DNS at it and loads pf once it answers, restarts it when a file it reads changes, and keeps
/// the files immutable. Without a system (dev mode) it only writes the files.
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

    /// One pass. `restart` asks for a restart of a running service (a file it reads changed).
    public func reconcile(settings: ResolverSettings?, restart: Bool = false, at now: Date) {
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
        let changed: Bool
        do {
            changed = try writeFiles(settings)
        } catch {
            state = .failed("can't write the resolver's files: \(error)")
            return
        }
        guard let system else {
            state = .filesOnly
            return
        }
        do {
            try run(system, changed: changed, restart: restart, at: now)
        } catch {
            state = .failed("\(error)")
        }
    }

    /// Writes the config, the plist and the pf rules; returns whether the config or the rules changed.
    func writeFiles(_ settings: ResolverSettings) throws -> Bool {
        let flags = system?.flags
        try FileManager.default.createDirectory(at: paths.directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o755])
        let config = try GuardedFile.write(Data(DnscryptConfig.render(settings, paths: paths).utf8), to: paths.config, flags: flags)
        try GuardedFile.write(Data(ResolverJob.plist(paths: paths).utf8), to: paths.plist, flags: flags)
        let rules = try GuardedFile.write(Data(PFAnchor.render(bootstrap: settings.bootstrap).utf8), to: paths.anchorRules, flags: flags)
        anchorChanged = anchorChanged || rules
        return config
    }

    /// Set when the pf rules changed and are not loaded yet.
    private var anchorChanged = false

    private func run(_ system: any ResolverSystem, changed: Bool, restart: Bool, at now: Date) throws {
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
        if !loaded || changed { try system.checkConfig(binary: paths.binary, config: paths.config) }
        if !loaded {
            try system.loadService(label, plist: paths.plist)
        } else if changed || restart {
            try system.restartService(label)
            // It answers again in a moment; the next pass checks.
            if state != .running { state = .starting }
            return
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
        state = .running
    }

    /// Takes down pf, the DNS settings and the service (no enforced filter has resolver settings).
    private func removeAll() {
        guard let system else { return }
        let label = paths.names.label, anchor = paths.names.anchor
        do {
            if system.anchorLoaded(anchor) {
                try system.unloadAnchor(anchor)
                say("removed the pf anchor \(anchor)")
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
