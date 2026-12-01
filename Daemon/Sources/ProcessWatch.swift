import CornCore
import Darwin
import Foundation

/// Running processes through libproc: works in a root daemon without a GUI session.
enum ProcessList {
    /// `PROC_PIDPATHINFO_MAXSIZE` (the C macro is not imported into Swift).
    private static let pathSize = 4 * Int(MAXPATHLEN)

    /// Every process whose executable path and owner can be read.
    static func all() -> [ProcessEntry] {
        let capacity = proc_listallpids(nil, 0)
        guard capacity > 0 else { return [] }
        // Room for processes started between the two calls.
        var pids = [pid_t](repeating: 0, count: Int(capacity) + 64)
        let count = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        guard count > 0 else { return [] }
        var path = [CChar](repeating: 0, count: pathSize)
        return pids.prefix(Int(count)).compactMap { pid in
            guard pid > 0, proc_pidpath(pid, &path, UInt32(pathSize)) > 0 else { return nil }
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
            return ProcessEntry(pid: pid, uid: info.pbi_ruid, path: String(cString: path))
        }
    }
}

/// The daemon's process backstop: every `interval` seconds, on the service queue, lists processes and
/// signals the ones the daemon's own policy blocks, so a blocked app is closed without the agent.
final class ProcessWatch: @unchecked Sendable {
    private let queue: DispatchQueue
    private let interval: TimeInterval
    private let policy: () -> EffectivePolicy
    private var backstop: ProcessBackstop
    private var timer: DispatchSourceTimer?
    /// Bundle IDs by bundle path; `nil` entries are bundles without one.
    private var bundleIDs: [String: String?] = [:]

    init(queue: DispatchQueue, protected: ProtectedProcesses, interval: TimeInterval = 2,
         policy: @escaping () -> EffectivePolicy) {
        self.queue = queue
        self.interval = interval
        self.policy = policy
        backstop = ProcessBackstop(protected: protected)
    }

    func start() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(250))
        t.setEventHandler { [weak self] in self?.check() }
        t.resume()
        timer = t
    }

    /// One pass. On `queue`.
    private func check() {
        let policy = policy()
        // Nothing to list while no blocking block has app rules.
        let processes = policy.hasBlockingAppRules ? ProcessList.all() : []
        let actions = backstop.step(processes: processes, policy: policy, bundleID: bundleID, at: Date())
        for action in actions {
            switch action {
            case let .terminate(pid, path, block):
                send(SIGTERM, to: pid, "closing \(Self.name(path)) (pid \(pid), \(path)): blocked by \(block)")
            case let .kill(pid, path, block):
                send(SIGKILL, to: pid, "force-killing \(Self.name(path)) (pid \(pid)): still running, blocked by \(block)")
            }
        }
        if bundleIDs.count > 2000 { bundleIDs = [:] }
    }

    private func send(_ signal: Int32, to pid: Int32, _ message: String) {
        say(message)
        if kill(pid, signal) != 0, errno != ESRCH {
            say("signal \(signal) to pid \(pid) failed: \(String(cString: strerror(errno)))")
        }
    }

    private func bundleID(_ bundlePath: String) -> String? {
        if let known = bundleIDs[bundlePath] { return known }
        let id = NSDictionary(contentsOfFile: bundlePath + "/Contents/Info.plist")?["CFBundleIdentifier"] as? String
        bundleIDs[bundlePath] = .some(id)
        return id
    }

    /// The executable's file name, for log lines.
    static func name(_ path: String) -> String { (path as NSString).lastPathComponent }
}

extension ProtectedProcesses {
    /// This daemon: its pid and executable, the bundle ID prefix of its own ID (`….daemon` → `…`).
    /// `onlyUID` limits the dev daemon to its user's processes.
    static func current(onlyUID: UInt32?) -> ProtectedProcesses {
        let own = Bundle.main.bundleIdentifier ?? "pl.mateusz.corncontrol.daemon"
        let prefix = own.hasSuffix(".daemon") ? String(own.dropLast(".daemon".count)) : own
        let path = Bundle.main.executablePath.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
        return ProtectedProcesses(ownPID: getpid(), ownPath: path, bundleIDPrefix: prefix, onlyUID: onlyUID)
    }
}
