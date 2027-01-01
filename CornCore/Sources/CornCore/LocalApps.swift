import Foundation

/// The systems a configuration can come from; the two name apps in different ways.
public enum AppSystem: String, Hashable, Sendable {
    case macOS
    case linux

    public static var current: AppSystem {
        #if os(Linux)
        .linux
        #else
        .macOS
        #endif
    }
}

/// Which app rules and not-a-browser entries name nothing on this computer, as after an import from the other system:
/// macOS names apps by bundle ID and `.app`, Linux by the program's path. Nothing here guesses which program is meant;
/// the rule is kept as it is and the user chooses.
public struct LocalApps: Sendable {
    public var system: AppSystem
    /// Whether a path exists here (also when it can't be looked at).
    public var exists: @Sendable (String) -> Bool
    /// Why this system closes nothing for a rule whose app is here (`LinuxAppRules.notEnforced`).
    public var notEnforced: @Sendable (AppRule) -> String?
    /// Whether an installed program or `.desktop` file has this name (Linux).
    public var isInstalled: @Sendable (String) -> Bool

    public init(system: AppSystem, exists: @escaping @Sendable (String) -> Bool,
                notEnforced: @escaping @Sendable (AppRule) -> String? = { _ in nil },
                isInstalled: @escaping @Sendable (String) -> Bool = { _ in false }) {
        self.system = system
        self.exists = exists
        self.notEnforced = notEnforced
        self.isInstalled = isInstalled
    }

    /// This computer.
    public static var here: LocalApps {
        #if os(Linux)
        LocalApps(system: .linux, exists: isThere, notEnforced: { LinuxAppRules.notEnforced($0) }, isInstalled: hasProgram)
        #else
        LocalApps(system: .macOS, exists: isThere)
        #endif
    }

    /// Why `rule` closes nothing here now, `nil` when it can close something.
    public func note(_ rule: AppRule) -> String? {
        if system == .linux, Self.isMacApp(rule, exists: exists) { return Self.macApp }
        if let why = notEnforced(rule) { return why }
        switch rule {
        // macOS finds the app by its bundle ID wherever it is, also once it is installed.
        case .bundle: return nil
        case let .folder(path), let .binary(path):
            return exists(path) ? nil : Self.missing
        }
    }

    /// Why a not-a-browser entry matches nothing here, `nil` when it can match.
    public func note(notBrowser entry: String) -> String? {
        let isPath = entry.contains("/")
        switch system {
        case .linux:
            if isPath { return Self.isMacPath(entry) && !exists(entry) ? Self.macApp : exists(entry) ? nil : Self.missing }
            // A file name alone matches a program wherever it is; only one shaped like a bundle ID is told.
            guard entry.contains("."), !entry.lowercased().hasSuffix(".desktop"), !isInstalled(entry) else { return nil }
            return "a macOS bundle ID"
        case .macOS:
            return isPath || entry.lowercased().hasSuffix(".desktop") || !entry.contains(".") ? "a Linux program, not a bundle ID" : nil
        }
    }

    /// What a list or an editor puts before `why` (`note`): a rule this system never enforces, or one whose program
    /// isn't here now.
    public static func heading(_ why: String) -> String { why == missing ? "closes nothing now" : "not enforced on Linux" }

    static let macApp = "a macOS app rule"
    static let missing = "not on this computer"

    /// Whether a rule names a macOS app: a bundle, or a path only macOS has that isn't here.
    static func isMacApp(_ rule: AppRule, exists: (String) -> Bool) -> Bool {
        switch rule {
        case let .bundle(_, path): isBundlePath(path)
        case let .folder(path), let .binary(path): isMacPath(path) && !exists(path)
        }
    }

    /// Whether a `.bundle` rule's path is an `.app` (or empty: the bundle ID alone names the app).
    static func isBundlePath(_ path: String) -> Bool {
        let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
        return trimmed.isEmpty || trimmed.lowercased().hasSuffix(".app")
    }

    /// Whether a path lies where macOS keeps apps and users, or in an app bundle.
    static func isMacPath(_ path: String) -> Bool {
        let p = path.lowercased() + "/"
        return p.contains(".app/")
            || ["/applications/", "/system/", "/library/", "/users/", "/volumes/", "/private/", "~/applications/", "~/library/"]
            .contains(where: p.hasPrefix)
    }

    /// Only a path the file system says isn't there is missing; one in a folder this user may not read counts as there.
    private static func isThere(_ path: String) -> Bool {
        var info = stat()
        if stat((path as NSString).expandingTildeInPath, &info) == 0 { return true }
        return errno != ENOENT && errno != ENOTDIR
    }

    #if os(Linux)
    private static func hasProgram(_ name: String) -> Bool {
        let fm = FileManager.default
        let environment = ProcessInfo.processInfo.environment
        let programs = (environment["PATH"] ?? "/usr/local/bin:/usr/bin").split(separator: ":").map(String.init)
        let entries = [NSHomeDirectory() + "/.local/share", "/usr/local/share", "/usr/share"].map { $0 + "/applications" }
        // As `LinuxBrowsers.listed` compares them: without regard to case, a desktop file with or without its ending.
        let wanted = name.lowercased()
        func holds(_ folder: String, _ file: String) -> Bool {
            (try? fm.contentsOfDirectory(atPath: folder))?.contains { $0.lowercased() == file } ?? false
        }
        return programs.contains { holds($0, wanted) } || entries.contains { holds($0, wanted + ".desktop") }
    }
    #endif
}
