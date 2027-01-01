import Foundation

/// The system calls behind the browser policy writer. The production daemon implements it (root); tests use
/// a fake with temporary directories.
public protocol PolicySystem: AnyObject {
    /// What shows `corn-control-macos.sh` is installed, or `nil` (`ScriptInstall.evidence`).
    func scriptInstall() -> String?
    var flags: any FileFlags { get }
    /// Makes the preferences cache drop what it holds (`killall cfprefsd`), so browsers read the new files.
    func reloadPreferences()
    /// JSON targets: makes the missing `folders` (outermost first), each readable to everyone.
    func makeFolders(_ folders: [URL]) throws
    /// JSON targets: makes an existing `folder` writable to the daemon (Linux: binds it into the sandbox when it came
    /// after the daemon started).
    func makeWritable(_ folder: URL) throws
    /// JSON targets: removes the empty `folder`.
    func removeFolder(_ folder: URL) throws
}

extension PolicySystem {
    public func makeFolders(_ folders: [URL]) throws {
        for f in folders {
            try FileManager.default.createDirectory(at: f, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
        }
    }

    public func makeWritable(_ folder: URL) throws {}
    public func removeFolder(_ folder: URL) throws { try FileManager.default.removeItem(at: folder) }
}

/// Where the policies go and where the daemon keeps what it needs to put things back.
public struct PolicyPaths: Hashable, Sendable {
    /// The folder browsers read managed policies from; it wins over the user's own preferences.
    public static let managedPreferences = URL(fileURLWithPath: "/Library/Managed Preferences", isDirectory: true)

    public var managed: URL
    /// `<store>/policies`: the file last written per domain, the base when the system cleared it.
    public var directory: URL
    /// `<store>/policies/originals`: per domain the daemon took over, `<domain>.plist.orig` (the file that
    /// was there before) or `<domain>.none` (there was none).
    public var originals: URL
    /// `plist`, or `json` for JSON targets (`PolicyTarget`).
    public var fileExtension: String
    /// JSON targets: what the daemon is writing beside them.
    public var unfinished: UnfinishedFiles

    public init(store: URL, managed: URL = PolicyPaths.managedPreferences, fileExtension: String = "plist") {
        self.managed = managed
        self.fileExtension = fileExtension
        unfinished = UnfinishedFiles(store: store)
        directory = store.appendingPathComponent("policies", isDirectory: true)
        originals = directory.appendingPathComponent("originals", isDirectory: true)
    }

    public func managedFile(_ domain: String) -> URL { managed.appendingPathComponent("\(domain).plist") }
    public func copy(_ domain: String) -> URL { directory.appendingPathComponent("\(domain).\(fileExtension)") }
    public func original(_ domain: String) -> URL { originals.appendingPathComponent("\(domain).\(fileExtension).orig") }
    public func noOriginal(_ domain: String) -> URL { originals.appendingPathComponent("\(domain).none") }
    /// JSON targets: the user's own file under ours (what was there before, or what was written over ours since).
    public func userLayer(_ domain: String) -> URL { directory.appendingPathComponent("\(domain).user.json") }
    /// JSON targets: the path of the file the daemon took over, so it is restored also once it is no target.
    public func targetFile(_ domain: String) -> URL { originals.appendingPathComponent("\(domain).file") }
    /// JSON targets: the folders the daemon made, removed when empty once nothing is taken over.
    public var createdFolders: URL { directory.appendingPathComponent("folders.json") }
}

/// Keeps the browser policies in Managed Preferences while Protection is on: merges the keys into each
/// target's file (keeping every key it didn't write), keeps the file immutable (`chflags uchg`), and puts
/// it back on the next pass when something removed it (macOS may clear the folder at boot without MDM).
/// Before it first writes a domain it keeps the file that was there as `.orig` in the store; when
/// Protection goes away each file is restored from it, or removed if there was none. While
/// `corn-control-macos.sh` is installed it touches nothing.
public final class PolicyGuard {
    public enum State: Equatable, Sendable {
        case applied
        case off
        case scriptInstall(String)
        case failed(String)

        /// One line for the log.
        public var summary: String {
            switch self {
            case .applied: "written"
            case .off: "off (Protection is not on)"
            #if os(Linux)
            case let .scriptInstall(why): "left to corn-control-arch.sh (\(why))"
            #else
            case let .scriptInstall(why): "left to corn-control-macos.sh (\(why))"
            #endif
            case let .failed(why): "failed: \(why)"
            }
        }
    }

    public let paths: PolicyPaths
    public let targets: [DomainPolicy]
    /// JSON targets (Linux), one per policy in `targets`; empty for property lists in `paths.managed` (macOS).
    public let files: [PolicyTarget]
    let system: any PolicySystem
    public private(set) var state: State = .off

    /// Property lists, one per preference domain, in `paths.managed` (macOS).
    public init(paths: PolicyPaths, targets: [DomainPolicy], system: any PolicySystem) {
        self.paths = paths
        self.targets = targets
        files = []
        self.system = system
    }

    /// JSON files where each target says (Linux); `paths` should name the `json` extension.
    public init(paths: PolicyPaths, files: [PolicyTarget], system: any PolicySystem) {
        self.paths = paths
        targets = files.map(\.policy)
        self.files = files
        self.system = system
    }

    /// One pass. `protection`: an enforced filter with resolver settings is on.
    public func reconcile(protection: Bool) {
        var problems: [String] = []
        var changed: [String] = []
        let action = BrowserPolicies.action(protection: protection, scriptInstall: system.scriptInstall())
        switch action {
        case let .backOff(why):
            state = .scriptInstall(why)
            return
        case .apply:
            for policy in targets {
                do {
                    let wrote = try files.isEmpty ? apply(policy) : applyFile(files.first { $0.policy == policy }!)
                    if wrote { changed.append(policy.domain) }
                } catch {
                    problems.append("\(policy.domain): \(error)")
                }
            }
            // A domain taken over earlier that is no longer a target gets its file back.
            let targetDomains = Set(targets.map(\.domain))
            for domain in takenOver() where !targetDomains.contains(domain) {
                do { try restore(domain); changed.append(domain) } catch { problems.append("\(domain): \(error)") }
            }
        case .restore:
            for domain in takenOver() {
                do { try restore(domain); changed.append(domain) } catch { problems.append("\(domain): \(error)") }
            }
            // The folders the daemon made go once nothing of it is left in them.
            if !files.isEmpty, takenOver().isEmpty {
                do { if try removeCreatedFolders() { changed.append("folders") } } catch { problems.append("folders: \(error)") }
            }
        }
        if !changed.isEmpty {
            system.reloadPreferences()
            say("browser policies \(action == .apply ? "written" : "restored"): \(changed.sorted().joined(separator: ", "))")
        }
        if problems.isEmpty {
            state = action == .apply ? .applied : .off
        } else {
            state = .failed("can't keep the browser policies: \(problems.joined(separator: "; "))")
        }
    }

    /// Writes one domain's file when its contents differ from the merge; returns whether it wrote.
    private func apply(_ policy: DomainPolicy) throws -> Bool {
        let fm = FileManager.default
        let domain = policy.domain
        let dst = paths.managedFile(domain)
        let current = try? Data(contentsOf: dst)
        try fm.createDirectory(at: paths.originals, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if !isTakenOver(domain) {
            if let current {
                try AtomicFile.write(current, to: paths.original(domain), mode: 0o600)
            } else {
                try AtomicFile.write(Data(), to: paths.noOriginal(domain), mode: 0o600)
            }
        }
        let currentDict = current.flatMap(Self.dictionary)
        let base = currentDict ?? (try? Data(contentsOf: paths.copy(domain))).flatMap(Self.dictionary) ?? [:]
        let merged = policy.merged(into: base)
        let data = try PropertyListSerialization.data(fromPropertyList: merged, format: .xml, options: 0)
        if (try? Data(contentsOf: paths.copy(domain))) != data {
            try AtomicFile.write(data, to: paths.copy(domain), mode: 0o600)
        }
        #if canImport(Darwin)
        let unchanged = currentDict.map { NSDictionary(dictionary: $0).isEqual(to: merged) } ?? false
        #else
        let unchanged = currentDict.map { Self.sameValues($0, merged) } ?? false
        #endif
        if unchanged {
            try system.flags.setImmutable(dst, true)
            return false
        }
        if !fm.fileExists(atPath: paths.managed.path) {
            try fm.createDirectory(at: paths.managed, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        }
        try system.flags.setImmutable(dst, false)
        try AtomicFile.write(data, to: dst, mode: 0o644)
        try system.flags.setImmutable(dst, true)
        return true
    }

    /// Puts back the file that was there before the daemon took the domain over, or removes it.
    private func restore(_ domain: String) throws {
        if !files.isEmpty { return try restoreFile(domain) }
        let fm = FileManager.default
        let dst = paths.managedFile(domain)
        try system.flags.setImmutable(dst, false)
        if fm.fileExists(atPath: paths.original(domain).path) {
            // The system may have removed the folder itself.
            if !fm.fileExists(atPath: paths.managed.path) {
                try fm.createDirectory(at: paths.managed, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
            }
            try AtomicFile.write(try Data(contentsOf: paths.original(domain)), to: dst, mode: 0o644)
            try fm.removeItem(at: paths.original(domain))
        } else {
            if fm.fileExists(atPath: dst.path) { try fm.removeItem(at: dst) }
            try? fm.removeItem(at: paths.noOriginal(domain))
        }
        try? fm.removeItem(at: paths.copy(domain))
    }

    func isTakenOver(_ domain: String) -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: paths.original(domain).path) || fm.fileExists(atPath: paths.noOriginal(domain).path)
    }

    /// The domains with an `.orig` or `.none` in the store.
    func takenOver() -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: paths.originals.path)) ?? []
        let orig = ".\(paths.fileExtension).orig"
        let domains = names.compactMap { name -> String? in
            if name.hasSuffix(orig) { return String(name.dropLast(orig.count)) }
            if name.hasSuffix(".none") { return String(name.dropLast(".none".count)) }
            return nil
        }
        return Array(Set(domains)).sorted()
    }

    /// Whether two property list dictionaries hold the same values. Where `NSDictionary.isEqual` can't compare
    /// Swift values (Linux), they are compared as sorted JSON, which tells a boolean from a number; dates and data,
    /// which JSON doesn't hold, are compared as tagged values first.
    static func sameValues(_ a: [String: Any], _ b: [String: Any]) -> Bool {
        guard let x = try? JSONSerialization.data(withJSONObject: jsonSafe(a), options: .sortedKeys),
              let y = try? JSONSerialization.data(withJSONObject: jsonSafe(b), options: .sortedKeys) else { return false }
        return x == y
    }

    /// `value` with every date and data replaced by a one-key dictionary no property list key can clash with.
    private static func jsonSafe(_ value: Any) -> Any {
        switch value {
        case let d as [String: Any]: d.mapValues(jsonSafe)
        case let a as [Any]: a.map(jsonSafe)
        case let date as Date: ["\u{0}date": date.timeIntervalSinceReferenceDate]
        case let data as Data: ["\u{0}data": data.base64EncodedString()]
        default: value
        }
    }

    /// A property list file's top-level dictionary, or `nil` when it isn't one.
    static func dictionary(_ data: Data) -> [String: Any]? {
        (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
    }

    /// Log sink (the daemon sets it).
    public var log: (String) -> Void = { _ in }
    private func say(_ s: String) { log(s) }
}
