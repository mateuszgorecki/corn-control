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

/// Watches this process's executable and calls `onReplaced` once an update has replaced it (and again at every
/// later check while the process keeps running, so a caller that can't exit yet retries). A file-system event on
/// the executable's folder, or on the path to it (a whole bundle moved), reads the file at once, and a
/// different file is read again `settle` seconds later; a poll every `BinaryWatch.interval` seconds stays as
/// the fallback. Events only ever start a check: the exit still needs two equal readings of a different file,
/// and a watcher that can't get events polls as before.
public final class BinaryWatcher: @unchecked Sendable {
    /// How long after a reading of a different file the second one is taken (the replacement settles).
    public static let settle: TimeInterval = 1

    private let queue: DispatchQueue
    private let path: String?
    private var watch: BinaryWatch
    private let onReplaced: @Sendable (TimeInterval) -> Void
    private var timer: DispatchSourceTimer?
    #if canImport(CoreServices)
    private var stream: FSEventStreamRef?
    #else
    private var inotify: InotifyWatch?
    #endif
    /// When (monotonic, ns) a different file was first read; `nil` while the running one is on disk.
    private var noticed: UInt64?
    private var followUp = false

    /// `path` is the executable to watch, by default this process's own (read now, at the start). `onReplaced`
    /// runs on `queue` with the seconds since the replacement was first noticed.
    public init(queue: DispatchQueue, path: String? = Bundle.main.executablePath,
                onReplaced: @escaping @Sendable (TimeInterval) -> Void) {
        self.queue = queue
        self.path = path
        self.onReplaced = onReplaced
        watch = BinaryWatch(running: path.flatMap(ExecutableStamp.read))
    }

    deinit {
        timer?.cancel()
        #if canImport(CoreServices)
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
        #endif
    }

    /// Whether the file this process started from could be read; without it nothing is ever watched.
    public var watching: Bool { watch.running != nil }

    /// Whether file-system events reach the watcher (otherwise it only polls).
    public var hasEvents: Bool {
        #if canImport(CoreServices)
        stream != nil
        #else
        inotify != nil
        #endif
    }

    /// Whether a different file is on disk (read at the last check). Call on `queue`.
    public var replaced: Bool { watch.replacement != nil }

    /// Starts the poll and the file-system events. Call once.
    public func start() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + BinaryWatch.interval, repeating: BinaryWatch.interval, leeway: .seconds(1))
        t.setEventHandler { [weak self] in self?.check() }
        t.resume()
        timer = t
        startEvents()
    }

    /// Reads the executable now (a file event, the app's request), on `queue`.
    public func checkNow() { queue.async { [weak self] in self?.check() } }

    private func check() {
        let replace = watch.check(path.flatMap(ExecutableStamp.read))
        guard watch.replacement != nil else {
            noticed = nil
            return
        }
        let now = DispatchTime.now().uptimeNanoseconds
        if noticed == nil { noticed = now }
        if replace {
            onReplaced(Double(now - (noticed ?? now)) / 1e9)
        } else if !followUp {
            // The second reading, once the replacement had time to settle.
            followUp = true
            queue.asyncAfter(deadline: .now() + Self.settle) { [weak self] in
                guard let self else { return }
                followUp = false
                check()
            }
        }
    }

    #if !canImport(CoreServices)
    /// Events on the executable's folder (symlinks resolved) and on the path to it, through inotify.
    private func startEvents() {
        guard let path, let real = realpath((path as NSString).deletingLastPathComponent, nil) else { return }
        let folder = String(cString: real)
        free(real)
        inotify = InotifyWatch(folder: folder, queue: queue) { [weak self] in self?.checkNow() }
    }
    #else
    /// Events on the executable's folder (symlinks resolved, as FSEvents reports real paths) and on the path to it.
    private func startEvents() {
        guard let path, let real = realpath((path as NSString).deletingLastPathComponent, nil) else { return }
        let folder = String(cString: real)
        free(real)
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil,
                                           release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info else { return }
            Unmanaged<BinaryWatcher>.fromOpaque(info).takeUnretainedValue().checkNow()
        }
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagFileEvents
            | kFSEventStreamCreateFlagNoDefer)
        guard let stream = FSEventStreamCreate(nil, callback, &context, [folder] as CFArray,
                                               FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.2, flags) else { return }
        FSEventStreamSetDispatchQueue(stream, queue)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return
        }
        self.stream = stream
    }
    #endif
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
    /// Exit now: the report was recorded and nothing counted since is unreported, or the daemon refuses this
    /// process for good (`lockedOut`), so nothing more can be reported and the new agent will.
    case exit
    /// The report was recorded but use was counted while it was on its way: report again at once.
    case reportAgain
    /// The report didn't reach the daemon (or use keeps coming): keep enforcing, try again in `retryInterval`.
    case wait

    /// How many reports in a row one try sends before it waits.
    public static let attempts = 3
    /// How long the agent waits before it tries again on its own (a restarting daemon answers within it).
    public static let retryInterval: TimeInterval = 3

    /// The step after report number `attempt` of this try (from 1), which the daemon `recorded` or not, with
    /// `unreported` telling whether counted use is still unrecorded. `lockedOut` is true when this process's code
    /// no longer matches its file on disk: the daemon checks every connection against our code signature, which
    /// reads the file, so it refuses every request of this process from now on.
    public static func next(recorded: Bool, unreported: Bool, attempt: Int, lockedOut: Bool = false) -> AgentUpdateExit {
        guard recorded else { return lockedOut ? .exit : .wait }
        if !unreported { return .exit }
        return attempt < attempts ? .reportAgain : .wait
    }
}

/// Runs the agent's update exit: sends the counted use (`flush`), decides with `AgentUpdateExit`, and tries again
/// every `AgentUpdateExit.retryInterval` seconds on its own until the exit goes through, so a report refused or
/// lost while the daemon restarts doesn't leave the agent waiting for the next check of its executable.
@MainActor public final class AgentUpdateExiter {
    /// Sends a report and calls back on the main actor with whether the daemon recorded it.
    public typealias Flush = (@escaping @MainActor @Sendable (Bool) -> Void) -> Void

    private let flush: Flush
    private let unreported: () -> Bool
    private let lockedOut: () -> Bool
    private let schedule: (TimeInterval, @escaping @MainActor () -> Void) -> Void
    private let exit: (String) -> Void
    private let log: (String) -> Void
    private var flushing = false
    private var retryPending = false
    private var waitLogged = false

    /// `unreported` and `lockedOut` are read on the main actor right after each report; `schedule` runs a retry
    /// later on the main actor; `exit` ends the process with the reason as its last log line.
    public init(flush: @escaping Flush, unreported: @escaping () -> Bool, lockedOut: @escaping () -> Bool,
                schedule: @escaping (TimeInterval, @escaping @MainActor () -> Void) -> Void,
                exit: @escaping (String) -> Void, log: @escaping (String) -> Void) {
        self.flush = flush
        self.unreported = unreported
        self.lockedOut = lockedOut
        self.schedule = schedule
        self.exit = exit
        self.log = log
    }

    /// An update replaced the executable (called again at every later check): starts a try unless one runs or
    /// is scheduled.
    public func start() {
        guard !flushing, !retryPending else { return }
        attempt(1)
    }

    private func attempt(_ n: Int) {
        flushing = true
        flush { [self] recorded in
            flushing = false
            let locked = !recorded && lockedOut()
            switch AgentUpdateExit.next(recorded: recorded, unreported: unreported(), attempt: n, lockedOut: locked) {
            case .exit:
                exit(locked
                    ? "a new agent is on disk and the daemon refuses this one (its code no longer matches the file): "
                        + "exiting so launchd starts the new one"
                    : "a new agent is on disk: exiting so launchd starts it")
            case .reportAgain:
                // Use counted while the report was on its way: report that too.
                attempt(n + 1)
            case .wait:
                if !waitLogged {
                    log("a new agent is on disk; staying until the use counted so far is reported "
                        + "(trying again every \(Int(AgentUpdateExit.retryInterval)) s)")
                }
                waitLogged = true
                retryPending = true
                schedule(AgentUpdateExit.retryInterval) { [self] in
                    retryPending = false
                    start()
                }
            }
        }
    }
}
