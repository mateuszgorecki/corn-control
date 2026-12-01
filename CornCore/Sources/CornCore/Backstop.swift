import Foundation

/// One running process as the daemon lists it (libproc): no AppKit, no session needed.
public struct ProcessEntry: Hashable, Sendable {
    public var pid: Int32
    /// Real user ID of the process.
    public var uid: UInt32
    /// Absolute path of the executable.
    public var path: String

    public init(pid: Int32, uid: UInt32, path: String) {
        self.pid = pid
        self.uid = uid
        self.path = path
    }

    /// The `.app` bundles enclosing the executable, outermost first
    /// (`/A.app/Contents/Helpers/B.app/Contents/MacOS/b` → `/A.app`, `/A.app/Contents/Helpers/B.app`).
    public var bundlePaths: [String] {
        var out: [String] = []
        var prefix = ""
        for part in path.split(separator: "/", omittingEmptySubsequences: true).dropLast() {
            prefix += "/" + part
            if part.lowercased().hasSuffix(".app") { out.append(prefix) }
        }
        return out
    }

    /// Who the process is for app rules: one identity per enclosing bundle (outermost first, so a rule for
    /// an app also catches its helpers), or the bare executable when there is no bundle.
    /// `bundleID` reads a bundle's identifier (its `Info.plist` in the daemon, a table in tests).
    public func identities(bundleID: (String) -> String?) -> [AppIdentity] {
        let bundles = bundlePaths
        if bundles.isEmpty { return [AppIdentity(bundleID: nil, path: path, executablePath: path)] }
        return bundles.map { AppIdentity(bundleID: bundleID($0), path: $0, executablePath: path) }
    }
}

/// What the daemon's backstop never closes, whatever the rules say.
public struct ProtectedProcesses: Hashable, Sendable {
    /// The daemon's own pid.
    public var ownPID: Int32
    /// The daemon's own executable.
    public var ownPath: String?
    /// The bundle ID prefix of the app, the agent and the daemon (`pl.mateusz.corncontrol`): any process
    /// inside a bundle with this ID or one below it is ours.
    public var bundleIDPrefix: String
    /// When set, only this user's processes may be closed (the dev daemon runs unprivileged).
    public var onlyUID: UInt32?

    public init(ownPID: Int32, ownPath: String?, bundleIDPrefix: String, onlyUID: UInt32? = nil) {
        self.ownPID = ownPID
        self.ownPath = ownPath
        self.bundleIDPrefix = bundleIDPrefix
        self.onlyUID = onlyUID
    }

    /// The user ID `nobody` (-2).
    static let nobody = UInt32(bitPattern: -2)

    /// Whether the process belongs to the system: the kernel and launchd, accounts below 500 (root and the
    /// `_` service accounts), `nobody`, and executables in the system's own folders. Apps the system ships
    /// in `/System/Applications` are not system processes; they can be blocked like any other app.
    public static func isSystem(_ p: ProcessEntry) -> Bool {
        if p.pid <= 1 || p.uid < 500 || p.uid == nobody { return true }
        let path = p.path
        if path.hasPrefix("/usr/") && !path.hasPrefix("/usr/local/") { return true }
        if ["/bin/", "/sbin/", "/Library/Apple/"].contains(where: path.hasPrefix) { return true }
        // Also inside cryptexes (`/System/Volumes/Preboot/Cryptexes/OS/System/Library/…`).
        return path.contains("/System/Library/") || path.contains("/System/iOSSupport/")
    }

    /// Whether `bundleID` is ours: the prefix itself or an ID below it.
    public func isOwn(bundleID: String?) -> Bool {
        guard let id = bundleID?.lowercased(), !bundleIDPrefix.isEmpty else { return false }
        let prefix = bundleIDPrefix.lowercased()
        return id == prefix || id.hasPrefix(prefix + ".")
    }

    /// Whether the backstop must leave the process alone. `identities` are the process's
    /// (`ProcessEntry.identities`), so the bundle IDs are read only once.
    public func protects(_ p: ProcessEntry, identities: [AppIdentity]) -> Bool {
        if p.pid == ownPID || Self.isSystem(p) { return true }
        if let only = onlyUID, p.uid != only { return true }
        if let own = ownPath, Self.samePath(own, p.path) { return true }
        return identities.contains { isOwn(bundleID: $0.bundleID) }
    }

    private static func samePath(_ a: String, _ b: String) -> Bool {
        (a as NSString).standardizingPath == (b as NSString).standardizingPath
    }
}

extension EffectivePolicy {
    /// Whether any blocking block has app rules, so running processes need to be listed at all.
    public var hasBlockingAppRules: Bool {
        active.contains { $0.isBlocking && !$0.block.apps.isEmpty }
    }
}

/// The daemon's process backstop: closes processes the policy's blocking app rules catch, so a blocked
/// app is closed even when the agent is not running. SIGTERM first, SIGKILL after `grace` seconds if the
/// same process is still there and still blocked. Pure: the daemon lists processes and sends the signals.
public struct ProcessBackstop: Sendable {
    /// A signal to send, and why.
    public enum Action: Hashable, Sendable {
        /// Ask the process to quit (SIGTERM).
        case terminate(pid: Int32, path: String, block: String)
        /// It did not quit within the grace period (SIGKILL).
        case kill(pid: Int32, path: String, block: String)
    }

    public var protected: ProtectedProcesses
    public var grace: TimeInterval
    /// Processes already sent a signal: their path (a reused pid is a new process) and when.
    private var signalled: [Int32: (path: String, at: Date)] = [:]

    public init(protected: ProtectedProcesses, grace: TimeInterval = 3) {
        self.protected = protected
        self.grace = grace
    }

    /// The blocking block that catches the process, unless it is protected.
    public func block(for p: ProcessEntry, policy: EffectivePolicy, bundleID: (String) -> String?) -> Block? {
        let identities = p.identities(bundleID: bundleID)
        if protected.protects(p, identities: identities) { return nil }
        for identity in identities {
            if let block = policy.blockingBlock(for: identity) { return block }
        }
        return nil
    }

    /// The signals to send now for `processes` under `policy` (the daemon's own, allowances suspended while
    /// the agent is silent). A process is sent SIGTERM once, then SIGKILL every `grace` seconds while it
    /// stays; one that quit or is no longer blocked is forgotten.
    public mutating func step(processes: [ProcessEntry], policy: EffectivePolicy,
                              bundleID: (String) -> String?, at now: Date) -> [Action] {
        guard policy.hasBlockingAppRules else {
            signalled = [:]
            return []
        }
        var actions: [Action] = []
        var still: [Int32: (path: String, at: Date)] = [:]
        for p in processes {
            guard let block = block(for: p, policy: policy, bundleID: bundleID) else { continue }
            if let earlier = signalled[p.pid], earlier.path == p.path {
                // A clock that went back must not postpone the SIGKILL.
                let waited = now.timeIntervalSince(earlier.at)
                if waited >= grace || waited < 0 {
                    actions.append(.kill(pid: p.pid, path: p.path, block: block.name))
                    still[p.pid] = (p.path, now)
                } else {
                    still[p.pid] = earlier
                }
            } else {
                actions.append(.terminate(pid: p.pid, path: p.path, block: block.name))
                still[p.pid] = (p.path, now)
            }
        }
        signalled = still
        return actions
    }
}
