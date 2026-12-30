#if os(Linux)
import Foundation

/// App rules on Linux, where there are no app bundles and no bundle IDs: `.binary` and `.folder` work by path, and
/// `.bundle(id:path:)` matches its path only (the backstop reads no bundle ID).
///
/// Some rules close nothing here, and `cornctl list` and the window say so:
/// - a rule imported from macOS, which names an `.app` bundle that never runs here;
/// - a `.folder` rule on a folder the whole system shares (`sharedFolders`, also reached through a symlink): it would
///   catch nearly everything the package manager installed. A rule for an app's own folder (`/usr/lib/<app>`,
///   `/opt/<app>`) and a `.binary` rule for any exact path work;
/// - a `.binary` rule for a script: what runs is its interpreter, so it matches nothing (`LinuxLaunchers`);
/// - a `.binary` rule for an interpreter or shell (`LinuxLaunchers.isInterpreter`): it would close every program
///   that runs on it.
public enum LinuxAppRules {
    /// Folders the whole system shares, lowercased (rules match paths without regard to case).
    public static let sharedFolders: Set<String> = [
        "/", "/bin", "/sbin", "/lib", "/lib32", "/lib64", "/libx32",
        "/usr", "/usr/bin", "/usr/sbin", "/usr/lib", "/usr/lib32", "/usr/lib64", "/usr/libx32", "/usr/libexec",
        "/usr/share", "/usr/games", "/usr/local", "/usr/local/bin", "/usr/local/sbin", "/usr/local/lib",
        "/usr/local/libexec", "/usr/local/share", "/usr/local/games",
        "/opt", "/etc", "/var", "/var/lib", "/srv", "/boot", "/run", "/dev", "/proc", "/sys",
    ]

    /// A path with every symlink in it resolved (the file system's answer; the path itself when it doesn't exist).
    public static func resolvingSymlinks(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }

    /// Whether `folder` is one of `sharedFolders`, as written or after `resolve`.
    public static func isSharedFolder(_ folder: String, resolve: (String) -> String = resolvingSymlinks) -> Bool {
        let written = ((folder as NSString).expandingTildeInPath as NSString).standardizingPath
        return [written, resolve(written)].contains { path in
            let p = path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
            return sharedFolders.contains(p.isEmpty ? "/" : p.lowercased())
        }
    }

    /// Why `rule` closes nothing on Linux, `nil` when it is enforced. `isScript` reads whether a file is a script.
    public static func notEnforced(_ rule: AppRule, resolve: (String) -> String = resolvingSymlinks,
                                   isScript: (String) -> Bool = { LinuxLaunchers.isScript($0) }) -> String? {
        switch rule {
        case let .bundle(_, path):
            let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
            return trimmed.isEmpty || trimmed.lowercased().hasSuffix(".app") ? "a macOS app rule" : nil
        case let .folder(path):
            return isSharedFolder(path, resolve: resolve) ? "a folder the whole system shares" : nil
        case let .binary(path):
            if LinuxLaunchers.isInterpreter(path) {
                return "an interpreter, which would close every program that runs on it"
            }
            return isScript(path) ? "a script, which never runs as a program of its own (closes nothing)" : nil
        }
    }

    /// `policy` with the rules that close nothing on Linux taken out of its blocks: what the backstop enforces.
    /// Scripts aren't read here: a rule for one matches no running program anyway.
    public static func enforced(_ policy: EffectivePolicy, resolve: (String) -> String = resolvingSymlinks) -> EffectivePolicy {
        var out = policy
        for i in out.active.indices where !out.active[i].block.apps.isEmpty {
            out.active[i].block.apps.removeAll { notEnforced($0, resolve: resolve, isScript: { _ in false }) != nil }
        }
        return out
    }
}
#endif
