#if os(Linux)
import Foundation

/// App rules on Linux, where there are no app bundles and no bundle IDs: `.binary` and `.folder` work by path, and
/// `.bundle(id:path:)` matches its path only (the backstop reads no bundle ID). A rule imported from macOS names
/// an `.app` bundle, which never runs here, so it never matches.
public enum LinuxAppRules {
    /// The rules of `apps` that can't match anything on Linux: bundle rules for a macOS `.app` or without a path.
    public static func unenforced(_ apps: [AppRule]) -> [AppRule] {
        apps.filter {
            guard case let .bundle(_, path) = $0 else { return false }
            let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
            return trimmed.isEmpty || trimmed.lowercased().hasSuffix(".app")
        }
    }
}
#endif
