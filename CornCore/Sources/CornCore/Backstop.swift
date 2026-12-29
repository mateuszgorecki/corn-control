import Foundation

/// One running process as the daemon lists it (libproc): no AppKit, no session needed.
public struct ProcessEntry: Hashable, Sendable {
    public var pid: Int32
    /// Real user ID.
    public var uid: UInt32
    /// Effective user ID (differs from `uid` for setuid executables).
    public var euid: UInt32
    /// Start time in microseconds since 1970: with `pid`, tells one process from a later one with the same pid.
    public var started: UInt64
    /// Absolute path of the executable.
    public var path: String

    public init(pid: Int32, uid: UInt32, euid: UInt32? = nil, started: UInt64 = 0, path: String) {
        self.pid = pid
        self.uid = uid
        self.euid = euid ?? uid
        self.started = started
        self.path = path
    }

    /// One process for its whole life: a reused pid or an `exec` of another executable is another one.
    public struct Generation: Hashable, Sendable {
        public var pid: Int32
        public var started: UInt64
        public var path: String
    }

    public var generation: Generation { Generation(pid: pid, started: started, path: path) }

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
    /// `bundleID` reads a bundle's identifier (`BundleIDReader` in the daemon, a table in tests).
    public func identities(bundleID: (String) -> String?) -> [AppIdentity] {
        let bundles = bundlePaths
        if bundles.isEmpty { return [AppIdentity(bundleID: nil, path: path, executablePath: path)] }
        return bundles.map { AppIdentity(bundleID: bundleID($0), path: $0, executablePath: path) }
    }
}

/// What the kernel still knows about a running process's code after its bundle was deleted, moved or renamed:
/// read by pid (the daemon asks the kernel, not the disk), so it is there when the bundle on disk is not.
public struct CodeIdentity: Hashable, Sendable {
    /// The signing identifier (for an app, normally its bundle ID).
    public var identifier: String
    /// Signed as part of the system (a platform binary): never closed by its identity.
    public var platform: Bool

    public init(identifier: String, platform: Bool = false) {
        self.identifier = identifier
        self.platform = platform
    }
}

extension ProcessEntry {
    /// Whether the executable was deleted while the process runs: listed by its process name
    /// (`StaleAgents.unlinkedPath`), never with a real path.
    public var isUnlinked: Bool { !path.hasPrefix("/") }
}

/// What the daemon's backstop never closes, whatever the rules say. Our own processes are recognized by
/// what the user can't fake: in a team-signed build only by our team's code signature (`ProcessBackstop`),
/// in a dev build by exact executable paths of the build; never by a bundle ID read from an `Info.plist`.
public struct ProtectedProcesses: Hashable, Sendable {
    /// The daemon's own pid.
    public var ownPID: Int32
    /// Executables of our own by path: the daemon, the app, the agent and `cornctl` of a dev build. Empty in a
    /// team-signed build, where whoever can write to the install could put anything at these paths.
    public var ownPaths: Set<String>
    /// When set, only this user's processes may be closed (the dev daemon runs unprivileged).
    public var onlyUID: UInt32?
    /// The folders whose executables are the system's (`isSystem`): macOS's `systemRoots` unless a daemon passes
    /// its own. The Linux daemon passes none: its package manager installs apps in `/usr` too.
    public var systemFolders: [String]

    public init(ownPID: Int32, ownPaths: Set<String>, onlyUID: UInt32? = nil, systemFolders: [String] = Self.systemRoots) {
        self.ownPID = ownPID
        self.ownPaths = Set(ownPaths.map(Self.standardized))
        self.onlyUID = onlyUID
        self.systemFolders = systemFolders
    }

    /// Our executables when the daemon's executable is `daemon`: inside `CornControl.app/Contents/MacOS`
    /// the app around it, otherwise (a dev build) the `CornControl.app` next to it, and for an xcodebuild
    /// product in the checkout's `.build/xcode` the `swift build` products of `cornctl` in `CornCore/.build`.
    public static func ownPaths(daemon: String) -> Set<String> {
        let dir = (daemon as NSString).deletingLastPathComponent
        let app = appPath(daemon: daemon)
        var dev: [String] = []
        if !dir.hasSuffix(".app/Contents/MacOS"), let products = dir.range(of: "/.build/xcode/Build/Products/") {
            let checkout = String(dir[..<products.lowerBound])
            dev = ["debug", "release"].map { checkout + "/CornCore/.build/\($0)/cornctl" }
        }
        return Set(dev).union([
            daemon,
            app + "/Contents/MacOS/CornControl",
            app + "/Contents/MacOS/corn-controld",
            app + "/Contents/MacOS/cornctl",
            app + "/Contents/Helpers/cornctl",
            app + "/" + agentExecutable,
        ])
    }

    /// The agent's executable inside the app bundle.
    static let agentExecutable = "Contents/Library/LoginItems/CornControlAgent.app/Contents/MacOS/CornControlAgent"

    /// The app around the daemon at `daemon` (inside `CornControl.app/Contents/MacOS`), or in a dev build the
    /// `CornControl.app` next to it.
    static func appPath(daemon: String) -> String {
        let dir = (daemon as NSString).deletingLastPathComponent
        guard dir.hasSuffix(".app/Contents/MacOS") else { return dir + "/CornControl.app" }
        return ((dir as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent
    }

    /// The user ID `nobody` (-2).
    static let nobody = UInt32(bitPattern: -2)

    /// Folders only the system can write to (the sealed system volume and its cryptexes). Matched from
    /// the start of the path, so a `System/Library` folder in a home folder is not one of them.
    public static let systemRoots = [
        "/System/Library/", "/System/iOSSupport/", "/System/Cryptexes/OS/", "/System/Volumes/Preboot/Cryptexes/OS/",
        "/System/Cryptexes/App/System/Library/", "/System/Volumes/Preboot/Cryptexes/App/System/Library/",
        "/usr/", "/bin/", "/sbin/", "/Library/Apple/",
    ]

    /// Whether an account is the system's: below 500 (root and the `_` service accounts) or `nobody`.
    static func isSystemAccount(_ uid: UInt32) -> Bool { uid < 500 || uid == nobody }

    /// Whether the process belongs to the system: the kernel and launchd, a system account as real or
    /// effective user, and executables in the system's own folders. Apps the system ships in
    /// `/System/Applications` are not system processes; they can be blocked like any other app.
    public static func isSystem(_ p: ProcessEntry) -> Bool { isSystem(p, folders: systemRoots) }

    /// `isSystem` with `folders` as the system's folders.
    static func isSystem(_ p: ProcessEntry, folders: [String]) -> Bool {
        if p.pid <= 1 || isSystemAccount(p.uid) || isSystemAccount(p.euid) { return true }
        let path = standardized(p.path)
        if path.hasPrefix("/usr/local/") { return false }
        return folders.contains { path.hasPrefix($0) }
    }

    /// Whether the backstop must leave the process alone, before any signature is checked: the daemon itself,
    /// system processes, other users' (dev) and our executables by path (dev).
    public func protects(_ p: ProcessEntry) -> Bool {
        if p.pid == ownPID || Self.isSystem(p, folders: systemFolders) { return true }
        if let only = onlyUID, p.uid != only { return true }
        return ownPaths.contains(Self.standardized(p.path))
    }

    static func standardized(_ p: String) -> String { (p as NSString).standardizingPath }
}

extension EffectivePolicy {
    /// Whether any blocking block has app rules, so running processes need to be listed at all.
    public var hasBlockingAppRules: Bool {
        active.contains { $0.isBlocking && !$0.block.apps.isEmpty }
    }
}

/// Browsers as blocked apps while the agent is silent: no one reads their tabs then, so a block with a path
/// rule or an exception (which DNS can't enforce) would be lifted by stopping the agent. A browser is an app
/// whose bundle the agent last reported as one, or that embeds a browser engine
/// (`BrowserClassifier.engine`), never one of `BrowserClassifier.nonBrowsers` or the user's not-a-browser list.
public struct BrowserBackstop: Hashable, Sendable {
    /// The block browsers are closed for.
    public var block: Block
    /// Bundle IDs of the browsers the agent last reported.
    public var reportedIDs: Set<String>
    /// Bundle IDs the user marked as not a browser (`Configuration.notBrowsers`), lowercased.
    public var notBrowsers: Set<String>

    /// In force only while the agent is silent and a blocking block of `policy` needs to see paths or exceptions.
    public init?(agentSilent: Bool, policy: EffectivePolicy, reportedIDs: Set<String>, notBrowsers: [String] = []) {
        guard agentSilent, let block = policy.urlVisibilityBlock else { return nil }
        self.block = block
        self.reportedIDs = reportedIDs
        self.notBrowsers = Set(notBrowsers.map { $0.lowercased() })
    }

    /// Whether the backstop may close `path`, an executable inside the browser bundle at `bundle`: the browser
    /// itself and its helper apps, never an app extension, XPC service or plug-in inside it, and of a browser the
    /// system ships (under `/System`, e.g. Safari on the cryptex volume) only its main executable, never the
    /// system's extensions bundled with it.
    public static func closes(_ path: String, inBrowser bundle: String) -> Bool {
        guard path.hasPrefix(bundle + "/") else { return false }
        let inside = path.dropFirst(bundle.count + 1).split(separator: "/", omittingEmptySubsequences: true)
        if bundle.hasPrefix("/System/") {
            return inside.count == 3 && inside[0] == "Contents" && inside[1] == "MacOS"
        }
        return !inside.dropLast().contains { part in
            let name = part.lowercased()
            return excludedBundles.contains { name.hasSuffix($0) }
        }
    }

    /// Bundles inside a browser that are not the browser: app extensions, XPC services, plug-ins.
    static let excludedBundles = [".appex", ".xpc", ".plugin", ".bundle"]

    /// Whether a bundle with `bundleID` that embeds `engine` is a browser.
    public func isBrowser(bundleID: String?, engine: BrowserEngine?) -> Bool {
        if let id = bundleID?.lowercased(),
           notBrowsers.contains(id) || BrowserClassifier.nonBrowsers.contains(where: { $0.lowercased() == id }) {
            return false
        }
        if engine != nil { return true }
        guard let bundleID else { return false }
        return reportedIDs.contains(bundleID)
    }
}

/// The daemon's process backstop: closes processes the policy's blocking app rules catch, so a blocked
/// app is closed even when the agent is not running; while a `BrowserBackstop` is in force, browsers too. SIGTERM first, SIGKILL after `grace` seconds if the
/// same process is still there and still blocked. Pure: the daemon lists processes and sends the signals.
public struct ProcessBackstop: Sendable {
    /// A signal to send, and why. The daemon `confirm`s it against a fresh read of the pid right before.
    public enum Action: Hashable, Sendable {
        /// Ask the process to quit (SIGTERM).
        case terminate(ProcessEntry, block: String)
        /// It did not quit within the grace period (SIGKILL).
        case kill(ProcessEntry, block: String)

        public var process: ProcessEntry {
            switch self {
            case let .terminate(p, _), let .kill(p, _): p
            }
        }
    }

    public var protected: ProtectedProcesses
    public var grace: TimeInterval
    /// Whether the running process is code signed by our team (checked in the daemon, last and only for
    /// processes a rule catches); tests pass a table.
    public var signedByUs: @Sendable (ProcessEntry) -> Bool
    /// Processes already sent a signal, and when.
    private var signalled: [ProcessEntry.Generation: Date] = [:]

    public init(protected: ProtectedProcesses, grace: TimeInterval = 3,
                signedByUs: @escaping @Sendable (ProcessEntry) -> Bool = { _ in false }) {
        self.protected = protected
        self.grace = grace
        self.signedByUs = signedByUs
    }

    /// The backstop of the daemon running `daemon` as `pid`. In a team-signed build (`signedByUs` is our
    /// team's signature check) our own processes are spared only for that signature, apart from the daemon's
    /// own pid: a path inside the install proves nothing. A dev build (`signedByUs` is `nil`, ad-hoc signed)
    /// spares its own executables by exact path (`ProtectedProcesses.ownPaths(daemon:)`).
    public static func forDaemon(_ daemon: String, pid: Int32, onlyUID: UInt32? = nil, grace: TimeInterval = 3,
                                 signedByUs: (@Sendable (ProcessEntry) -> Bool)?) -> ProcessBackstop {
        let ownPaths = signedByUs == nil ? ProtectedProcesses.ownPaths(daemon: daemon) : []
        return ProcessBackstop(protected: ProtectedProcesses(ownPID: pid, ownPaths: ownPaths, onlyUID: onlyUID),
                               grace: grace, signedByUs: signedByUs ?? { _ in false })
    }

    /// The blocking block that catches the process, unless it is protected. With `browsers` in force, a
    /// process inside a browser bundle is caught by its block; `engine` reads the engine a bundle embeds.
    /// A browser the bundles around it don't give away (deleted, moved out of a `.app` or into another app's
    /// bundle, its `Info.plist` gone) is caught when the code identity of the running executable
    /// (`codeIdentity`, from the kernel) is exactly a browser's bundle ID: what an enclosing bundle's
    /// `Info.plist` says can't overrule the code that runs. Only the browser's main process (its helpers and
    /// extensions have identifiers of their own, and the helpers end with it), never a platform binary.
    public func block(for p: ProcessEntry, policy: EffectivePolicy, browsers: BrowserBackstop? = nil,
                      bundleID: (String) -> String?, engine: (String) -> BrowserEngine? = { _ in nil },
                      codeIdentity: (ProcessEntry) -> CodeIdentity? = { _ in nil }) -> Block? {
        if protected.protects(p) { return nil }
        let identities = p.identities(bundleID: bundleID)
        if !p.isUnlinked {
            for identity in identities {
                if let block = policy.blockingBlock(for: identity) { return signedByUs(p) ? nil : block }
            }
        }
        guard let browsers else { return nil }
        // A bare executable (no bundle) is never a browser by its path.
        if !p.bundlePaths.isEmpty {
            for identity in identities {
                if browsers.isBrowser(bundleID: identity.bundleID, engine: engine(identity.path)) {
                    // An extension or a system part inside a browser is not that browser, but it may still be
                    // inside another one further in (a browser copied into an extension), so look on.
                    guard BrowserBackstop.closes(p.path, inBrowser: identity.path) else { continue }
                    return signedByUs(p) ? nil : browsers.block
                }
            }
        }
        guard let code = codeIdentity(p), !code.platform, browsers.isBrowser(bundleID: code.identifier, engine: nil)
        else { return nil }
        return signedByUs(p) ? nil : browsers.block
    }

    /// What closing `p` counts as, read while it still runs: an app stop of the block whose app rules catch it,
    /// else a browser closed for the block that needs to see URLs (`browsers` in force: the agent is silent),
    /// which is not a stop; `nil` when nothing catches it.
    public func stop(for p: ProcessEntry, policy: EffectivePolicy, browsers: BrowserBackstop? = nil,
                     bundleID: (String) -> String?, engine: (String) -> BrowserEngine? = { _ in nil },
                     codeIdentity: (ProcessEntry) -> CodeIdentity? = { _ in nil }, at: Date) -> StopEvent? {
        guard let caught = block(for: p, policy: policy, browsers: browsers, bundleID: bundleID, engine: engine,
                                 codeIdentity: codeIdentity)
        else { return nil }
        let id = p.identities(bundleID: bundleID).lazy.compactMap(\.bundleID).first ?? codeIdentity(p)?.identifier
        let path = p.bundlePaths.first ?? p.path
        if browsers != nil, block(for: p, policy: policy, bundleID: bundleID, codeIdentity: codeIdentity) == nil {
            return .browserClosed(bundleID: id, path: path, block: caught.id, reason: .agentSilent, at: at)
        }
        return .app(bundleID: id, path: path, block: caught.id, at: at)
    }

    /// Whether processes need to be listed at all: a blocking block has app rules, or browsers are closed.
    public static func needsProcesses(policy: EffectivePolicy, browsers: BrowserBackstop?) -> Bool {
        policy.hasBlockingAppRules || browsers != nil
    }

    /// The signals to send now for `processes` under `policy` (the daemon's own, allowances suspended while
    /// the agent is silent) and `browsers`. A process is sent SIGTERM once, then SIGKILL every `grace`
    /// seconds while it stays; one that quit or is no longer blocked is forgotten.
    public mutating func step(processes: [ProcessEntry], policy: EffectivePolicy, browsers: BrowserBackstop? = nil,
                              bundleID: (String) -> String?, engine: (String) -> BrowserEngine? = { _ in nil },
                              codeIdentity: (ProcessEntry) -> CodeIdentity? = { _ in nil }, at now: Date) -> [Action] {
        guard Self.needsProcesses(policy: policy, browsers: browsers) else {
            signalled = [:]
            return []
        }
        var actions: [Action] = []
        var still: [ProcessEntry.Generation: Date] = [:]
        for p in processes {
            guard let block = block(for: p, policy: policy, browsers: browsers, bundleID: bundleID, engine: engine,
                                    codeIdentity: codeIdentity)
            else { continue }
            if let earlier = signalled[p.generation] {
                // A clock that went back must not postpone the SIGKILL.
                let waited = now.timeIntervalSince(earlier)
                if waited >= grace || waited < 0 {
                    actions.append(.kill(p, block: block.name))
                    still[p.generation] = now
                } else {
                    still[p.generation] = earlier
                }
            } else {
                actions.append(.terminate(p, block: block.name))
                still[p.generation] = now
            }
        }
        signalled = still
        return actions
    }

    /// Whether `action` may still be sent: `current` (the pid read again just before the signal) is the
    /// same process generation, and is still blocked and unprotected under `policy`.
    public func confirm(_ action: Action, current: ProcessEntry?, policy: EffectivePolicy, browsers: BrowserBackstop? = nil,
                        bundleID: (String) -> String?, engine: (String) -> BrowserEngine? = { _ in nil },
                        codeIdentity: (ProcessEntry) -> CodeIdentity? = { _ in nil }) -> Bool {
        guard let current, current.generation == action.process.generation else { return false }
        return block(for: current, policy: policy, browsers: browsers, bundleID: bundleID, engine: engine,
                     codeIdentity: codeIdentity) != nil
    }
}

/// Reads which browser engine a bundle embeds for the backstop (`BrowserClassifier.engine`), cached per
/// bundle while its `Contents/MacOS` and `Contents/Frameworks` folders are unchanged.
public struct BrowserEngineReader {
    struct Stamp: Hashable {
        var device: Int64, inode: UInt64, modified: Int64, modifiedNanos: Int64
    }

    private var cache: [String: (stamps: [Stamp?], engine: BrowserEngine?)] = [:]

    public init() {}

    /// The engine the bundle at `bundlePath` embeds, if any.
    public mutating func engine(of bundlePath: String) -> BrowserEngine? {
        let stamps = BrowserClassifier.engineFolders.map { Self.stamp(bundlePath + "/" + $0) }
        if let known = cache[bundlePath], known.stamps == stamps { return known.engine }
        let engine = BrowserClassifier.engine(contents: BrowserClassifier.contents(ofBundle: bundlePath))
        if cache.count > 2000 { cache = [:] }
        cache[bundlePath] = (stamps, engine)
        return engine
    }

    static func stamp(_ path: String) -> Stamp? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        return Stamp(device: Int64(st.st_dev), inode: UInt64(st.st_ino),
                     modified: Int64(st.st_mtimespec.tv_sec), modifiedNanos: Int64(st.st_mtimespec.tv_nsec))
    }
}

/// Reads bundle IDs from `Contents/Info.plist` for the backstop, as root from user-writable bundles: no
/// symlinks, regular files only, at most `maxSize` bytes, and a cached ID only while the file's identity
/// (device, inode, size, modification time) is unchanged, so a replaced bundle is read again.
public struct BundleIDReader {
    /// Real `Info.plist` files are far below this; a bigger one gives no ID.
    public static let maxSize = 1 << 20

    struct Stamp: Hashable {
        var device: Int64, inode: UInt64, size: Int64, modified: Int64, modifiedNanos: Int64
    }

    private var cache: [String: (stamp: Stamp, id: String?)] = [:]

    public init() {}

    /// The bundle's `CFBundleIdentifier`, `nil` when the file is missing, not a regular file, too big or
    /// not a property list with one.
    public mutating func bundleID(of bundlePath: String) -> String? {
        let fd = open(bundlePath + "/Contents/Info.plist", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            cache[bundlePath] = nil
            return nil
        }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        let stamp = Stamp(device: Int64(st.st_dev), inode: UInt64(st.st_ino), size: Int64(st.st_size),
                          modified: Int64(st.st_mtimespec.tv_sec), modifiedNanos: Int64(st.st_mtimespec.tv_nsec))
        if let known = cache[bundlePath], known.stamp == stamp { return known.id }
        let id = st.st_size <= Int64(Self.maxSize) ? Self.read(fd, size: Int(st.st_size)) : nil
        if cache.count > 2000 { cache = [:] }
        cache[bundlePath] = (stamp, id)
        return id
    }

    private static func read(_ fd: Int32, size: Int) -> String? {
        var data = Data(count: size)
        var done = 0
        while done < size {
            #if canImport(Darwin)
            let n = data.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress! + done, size - done) }
            #else
            let n = data.withUnsafeMutableBytes { Glibc.read(fd, $0.baseAddress! + done, size - done) }
            #endif
            if n <= 0 { break }
            done += n
        }
        guard done == size,
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return nil }
        return plist["CFBundleIdentifier"] as? String
    }
}
