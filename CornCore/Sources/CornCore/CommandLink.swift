import Foundation

/// The `cornctl` command on PATH: a symlink `/usr/local/bin/cornctl` to the copy inside the app
/// (`Contents/Helpers/cornctl`), kept by the root daemon and removed by its uninstall.
///
/// A link counts as its own when it points at the `cornctl` inside some app bundle (`….app/Contents/Helpers/cornctl`):
/// such a link that points at another copy, or at one that is gone, is repaired. Anything else at that path (a
/// file, a folder, a link to somewhere else) belongs to someone else and is never changed or removed.
public struct CommandLink: Sendable {
    /// Where the tool sits inside the app bundle.
    public static let helperPath = "Contents/Helpers/cornctl"
    /// The link's path below the filesystem root.
    public static let linkPath = "usr/local/bin/cornctl"

    /// The link, `/usr/local/bin/cornctl` below the root.
    public let link: URL
    /// The bundled `cornctl` the link points at.
    public let target: URL

    /// `root` is the filesystem root (`/`; a temporary folder in tests); `target` the bundled `cornctl`.
    public init(root: URL = URL(fileURLWithPath: "/", isDirectory: true), target: URL) {
        link = root.appendingPathComponent(Self.linkPath)
        self.target = target
    }

    /// The link for the app bundle at `app`.
    public init(root: URL = URL(fileURLWithPath: "/", isDirectory: true), app: URL) {
        self.init(root: root, target: app.appendingPathComponent(Self.helperPath))
    }

    /// The app bundle around the executable at `executable` (`….app/Contents/MacOS/name`), `nil` outside one.
    public static func app(aroundExecutable executable: URL) -> URL? {
        let app = executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let macOS = executable.deletingLastPathComponent()
        guard app.pathExtension == "app", macOS.lastPathComponent == "MacOS",
              macOS.deletingLastPathComponent().lastPathComponent == "Contents"
        else { return nil }
        return app
    }

    /// Whether a link pointing at `destination` is one of ours: the `cornctl` inside some app bundle.
    public static func isOwn(destination: String) -> Bool {
        let parts = destination.split(separator: "/")
        guard let bundle = parts.dropLast(3).last, bundle.count > 4, bundle.hasSuffix(".app") else { return false }
        return parts.suffix(3).joined(separator: "/") == helperPath
    }

    /// What is at the link's path.
    public enum State: Equatable, Sendable {
        /// Our link, pointing at `target`.
        case linked
        /// Nothing.
        case missing
        /// Our link, pointing at another copy (or one that is gone): `keep()` repairs it.
        case stale(destination: String)
        /// A file, folder or link that isn't ours: left alone.
        case foreign

        /// One line for the app: whether `cornctl` works in Terminal, or why not.
        public var summary: String {
            switch self {
            case .linked: "cornctl is available in Terminal"
            case .missing: "cornctl isn't in Terminal yet: the daemon links it into /usr/local/bin while it runs"
            case .stale: "cornctl in /usr/local/bin points at another copy of the app: the daemon fixes it while it runs"
            case .foreign: "cornctl isn't linked: /usr/local/bin/cornctl is another file, which corn-control leaves alone"
            }
        }
    }

    /// Reads what is at the link's path, without following it.
    public func inspect() -> State {
        let fm = FileManager.default
        guard (try? fm.attributesOfItem(atPath: link.path)) != nil else { return .missing }
        guard let destination = try? fm.destinationOfSymbolicLink(atPath: link.path) else { return .foreign }
        if destination == target.path { return .linked }
        return Self.isOwn(destination: destination) ? .stale(destination: destination) : .foreign
    }

    /// What `keep()` did.
    public enum Outcome: Equatable, Sendable {
        case unchanged
        case created
        /// Replaced our link that pointed at `from`.
        case repaired(from: String)
        /// Left something that isn't ours alone.
        case refused

        /// One line for the daemon's log.
        public func summary(_ link: CommandLink) -> String {
            switch self {
            case .unchanged: "\(link.link.path) points at \(link.target.path)"
            case .created: "linked \(link.link.path) to \(link.target.path)"
            case let .repaired(from): "relinked \(link.link.path) from \(from) to \(link.target.path)"
            case .refused: "\(link.link.path) is a file or link corn-control didn't make; leaving it alone"
            }
        }
    }

    /// Makes the link point at `target`: creates the folder when missing and the link when there is none,
    /// repairs our own link that points elsewhere, and leaves anything else alone. Throws when the file
    /// system refuses.
    @discardableResult
    public func keep() throws -> Outcome {
        let fm = FileManager.default
        switch inspect() {
        case .linked: return .unchanged
        case .foreign: return .refused
        case .missing:
            try fm.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o755])
            try fm.createSymbolicLink(atPath: link.path, withDestinationPath: target.path)
            return .created
        case let .stale(destination):
            try fm.removeItem(atPath: link.path)
            try fm.createSymbolicLink(atPath: link.path, withDestinationPath: target.path)
            return .repaired(from: destination)
        }
    }

    /// Removes the link when it is ours (whichever copy it points at); returns whether it removed one.
    /// Anything else at that path stays.
    @discardableResult
    public func remove() throws -> Bool {
        switch inspect() {
        case .linked, .stale:
            try FileManager.default.removeItem(atPath: link.path)
            return true
        case .missing, .foreign:
            return false
        }
    }
}
