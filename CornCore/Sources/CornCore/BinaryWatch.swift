import Foundation

/// What tells one executable file on disk from another: an update that replaces the app bundle gives the
/// path a new file (another inode, size or modification time).
public struct ExecutableStamp: Hashable, Sendable {
    public var device: UInt64
    public var inode: UInt64
    public var size: Int64
    /// Modification time in nanoseconds since 1970.
    public var modified: Int64

    public init(device: UInt64, inode: UInt64, size: Int64, modified: Int64) {
        self.device = device
        self.inode = inode
        self.size = size
        self.modified = modified
    }

    /// The stamp of the file at `path` (symlinks followed); `nil` when it can't be read.
    public static func read(path: String) -> ExecutableStamp? {
        var info = stat()
        guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return ExecutableStamp(device: UInt64(bitPattern: Int64(info.st_dev)), inode: UInt64(info.st_ino),
                               size: Int64(info.st_size),
                               modified: Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec))
    }
}

/// Decides when a process exits because an update replaced its executable on disk, so launchd's KeepAlive
/// starts the new one. It exits only once a different file has been read twice in a row (the replacement has
/// settled). A file it can't read never makes it exit, nor does a start whose own file couldn't be read: an
/// exit there would only start the same uncertainty again, in a loop.
public struct BinaryWatch: Sendable {
    /// How often the daemon and the agent read their executable's stamp.
    public static let interval: TimeInterval = 15

    /// The stamp of the file this process was started from; `nil` when it couldn't be read.
    public let running: ExecutableStamp?
    /// A different file read at the last check, waiting to be read once more.
    public private(set) var replacement: ExecutableStamp?

    public init(running: ExecutableStamp?) {
        self.running = running
    }

    /// Takes one reading of the file on disk; true when the process should exit for the new binary.
    public mutating func check(_ reading: ExecutableStamp?) -> Bool {
        guard let running, let reading, reading != running else {
            replacement = nil
            return false
        }
        defer { replacement = reading }
        return replacement == reading
    }
}

/// Reads this process's executable every `BinaryWatch.interval` seconds on `queue` and calls `onReplaced`
/// once an update has replaced it (and again at every later check while the process keeps running, so a
/// caller that can't exit yet retries).
public final class BinaryWatcher: @unchecked Sendable {
    private let queue: DispatchQueue
    private let path: String?
    private var watch: BinaryWatch
    private let onReplaced: @Sendable () -> Void
    private var timer: DispatchSourceTimer?

    /// `path` is the executable to watch, by default this process's own (read now, at the start).
    public init(queue: DispatchQueue, path: String? = Bundle.main.executablePath,
                onReplaced: @escaping @Sendable () -> Void) {
        self.queue = queue
        self.path = path
        self.onReplaced = onReplaced
        watch = BinaryWatch(running: path.flatMap(ExecutableStamp.read))
    }

    /// Whether the file this process started from could be read; without it nothing is ever watched.
    public var watching: Bool { watch.running != nil }

    public func start() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + BinaryWatch.interval, repeating: BinaryWatch.interval, leeway: .seconds(1))
        t.setEventHandler { [weak self] in
            guard let self else { return }
            if self.watch.check(self.path.flatMap(ExecutableStamp.read)) { self.onReplaced() }
        }
        t.resume()
        timer = t
    }
}

/// The daemon's way out for an update, as steps passed in: wait for the guard's writes in flight (so no file
/// is left without its immutable flag) and save what the guard holds only in memory, then save everything the new daemon reads, stamped with the time read
/// after the wait (the new daemon measures its restart from it, however long the wait was). Any save that fails
/// keeps the daemon running: it says why and tries again at the next check, so it never exits with state unsaved.
public enum UpdateHandoff {
    public enum Outcome: Equatable, Sendable {
        /// Everything is saved: exit now.
        case exit
        /// Stay up for now, for this reason.
        case stay(String)
    }

    /// `blocked` is a reason not to go now (e.g. a migration under way); `drain` waits for the guard's work in
    /// flight and saves its pending state (it throws when that save fails); `now` is trusted time, read once the drain is over; `saves` run in order with that time, each
    /// named for the message when it fails.
    public static func prepare(blocked: String?, drain: () throws -> Void, now: () -> Date,
                               saves: [(name: String, save: (Date) throws -> Void)]) -> Outcome {
        if let blocked { return .stay(blocked) }
        do { try drain() } catch { return .stay("can't hand over the resolver: \(error)") }
        let exitAt = now()
        for step in saves {
            do { try step.save(exitAt) } catch { return .stay("can't save \(step.name): \(error)") }
        }
        return .exit
    }
}

/// The agent's way out for an update: after each report sent for it (asynchronously, so enforcement and
/// metering go on), what to do next.
public enum AgentUpdateExit: Equatable, Sendable {
    /// The report was recorded and nothing counted since is unreported: exit now loses nothing.
    case exit
    /// The report was recorded but use was counted while it was on its way: report again at once.
    case reportAgain
    /// The report didn't reach the daemon (or use keeps coming): keep enforcing, try at the next check.
    case wait

    /// How many reports in a row one check sends before it waits for the next check.
    public static let attempts = 3

    /// The step after report number `attempt` of this check (from 1), which the daemon `recorded` or not, with
    /// `unreported` telling whether counted use is still unrecorded.
    public static func next(recorded: Bool, unreported: Bool, attempt: Int) -> AgentUpdateExit {
        guard recorded else { return .wait }
        if !unreported { return .exit }
        return attempt < attempts ? .reportAgain : .wait
    }
}
