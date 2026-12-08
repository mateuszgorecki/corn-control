import Foundation

/// The `cornctl` command on PATH: a symlink `/usr/local/bin/cornctl` to the copy inside the app
/// (`Contents/Helpers/cornctl`), kept by the root daemon and removed by its uninstall.
///
/// A link is ours only when it points at this install's own `cornctl` (`target`), or at the destination the
/// `record` file says the daemon itself wrote last (the app was moved since): such a link is repaired or removed.
/// Anything else at that path (a file, a folder, a link to any other place, another app's `cornctl` included)
/// belongs to someone else and is never changed or removed. A removal checks the path again right before it
/// and unlinks a symlink only, never a folder.
public struct CommandLink: Sendable {
    /// Where the tool sits inside the app bundle.
    public static let helperPath = "Contents/Helpers/cornctl"
    /// The link's path below the filesystem root.
    public static let linkPath = "usr/local/bin/cornctl"
    /// The record's name in the daemon's store.
    public static let recordName = "cornctl-link.txt"

    /// The link, `/usr/local/bin/cornctl` below the root.
    public let link: URL
    /// The bundled `cornctl` the link points at.
    public let target: URL
    /// The file holding the destination of the last link the daemon made, `nil` for a reader without one (the app).
    public let record: URL?
    /// Runs right before a removal's final check (tests swap the path here).
    var willRemove: (@Sendable () -> Void)?

    /// `root` is the filesystem root (`/`; a temporary folder in tests); `target` the bundled `cornctl`.
    public init(root: URL = URL(fileURLWithPath: "/", isDirectory: true), target: URL, record: URL? = nil) {
        link = root.appendingPathComponent(Self.linkPath)
        self.target = target
        self.record = record
    }

    /// The link for the app bundle at `app`.
    public init(root: URL = URL(fileURLWithPath: "/", isDirectory: true), app: URL, record: URL? = nil) {
        self.init(root: root, target: app.appendingPathComponent(Self.helperPath), record: record)
    }

    /// The app bundle around the executable at `executable` (`….app/Contents/MacOS/name`), `nil` outside one.
    public static func app(aroundExecutable executable: URL) -> URL? {
        let macOS = executable.deletingLastPathComponent()
        let app = macOS.deletingLastPathComponent().deletingLastPathComponent()
        guard app.pathExtension == "app", macOS.lastPathComponent == "MacOS",
              macOS.deletingLastPathComponent().lastPathComponent == "Contents"
        else { return nil }
        return app
    }

    /// What is at the link's path; the daemon reports it in `StatusReport.commandLink`.
    public enum State: Codable, Hashable, Sendable {
        /// Our link, pointing at `target`.
        case linked
        /// Nothing.
        case missing
        /// The link the daemon made, pointing at an earlier place of the app: `keep()` repairs it.
        case stale(destination: String)
        /// A file, folder or link the daemon didn't make: left alone.
        case foreign

        /// One line for the app: whether `cornctl` works in Terminal, or why not.
        public var summary: String {
            switch self {
            case .linked: "cornctl is available in Terminal"
            case .missing: "cornctl isn't in Terminal yet: the daemon links it into /usr/local/bin while it runs"
            case .stale: "cornctl in /usr/local/bin points at an earlier copy of the app: the daemon fixes it while it runs"
            case .foreign: "cornctl isn't linked: /usr/local/bin/cornctl is another file, which corn-control leaves alone"
            }
        }

        /// The app's line for the state the daemon `reported`: `nil` (no answer yet, or a daemon that keeps no
        /// link, like the dev daemon) reads as unknown rather than as missing.
        public static func line(reported: State?) -> String {
            reported?.summary ?? "cornctl in Terminal: unknown until the daemon reports it"
        }
    }

    /// The destination the record says the daemon wrote, `nil` without one.
    var recorded: String? {
        guard let record, let text = try? String(contentsOf: record, encoding: .utf8) else { return nil }
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return line.isEmpty ? nil : line
    }

    /// The symlink's destination at the link's path, without following it; `nil` when nothing is there,
    /// `.some(nil)` for anything that isn't a symlink.
    private func readLink() -> String?? {
        var info = stat()
        guard lstat(link.path, &info) == 0 else { return nil }
        guard info.st_mode & S_IFMT == S_IFLNK else { return .some(nil) }
        return .some(try? FileManager.default.destinationOfSymbolicLink(atPath: link.path))
    }

    /// Reads what is at the link's path, without following it.
    public func inspect() -> State {
        guard let found = readLink() else { return .missing }
        guard let destination = found else { return .foreign }
        if destination == target.path { return .linked }
        return destination == recorded ? .stale(destination: destination) : .foreign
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
    /// repairs the link it made earlier, and leaves anything else alone. The record is written before the link,
    /// so a link the daemon made is always one it can recognize. Throws when the file system refuses.
    @discardableResult
    public func keep() throws -> Outcome {
        switch inspect() {
        case .linked: return .unchanged
        case .foreign: return .refused
        case .missing:
            try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o755])
            try writeRecord()
            try makeLink()
            return .created
        case let .stale(destination):
            guard try unlinkIfPointing(at: destination) else { return .refused }
            try writeRecord()
            try makeLink()
            return .repaired(from: destination)
        }
    }

    /// Removes the link when it is ours (at `target` or the recorded place), and then the record; returns whether
    /// it removed one. Anything else at that path stays.
    @discardableResult
    public func remove() throws -> Bool {
        let removed: Bool
        switch inspect() {
        case .linked: removed = try unlinkIfPointing(at: target.path)
        case let .stale(destination): removed = try unlinkIfPointing(at: destination)
        case .missing, .foreign: removed = false
        }
        if let record, removed || inspect() == .missing { try? FileManager.default.removeItem(at: record) }
        return removed
    }

    /// Unlinks the path if, checked right now, it is a symlink to `destination` (`unlink(2)`: never a folder,
    /// never recursive). Returns false, removing nothing, when something else is there.
    private func unlinkIfPointing(at destination: String) throws -> Bool {
        willRemove?()
        guard case let .some(.some(found)) = readLink(), found == destination else { return false }
        guard unlink(link.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return true
    }

    /// Creates the symlink with `symlink(2)`, which fails rather than replace anything put there meanwhile.
    private func makeLink() throws {
        guard symlink(target.path, link.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    private func writeRecord() throws {
        guard let record else { return }
        try Data((target.path + "\n").utf8).write(to: record, options: .atomic)
    }
}
