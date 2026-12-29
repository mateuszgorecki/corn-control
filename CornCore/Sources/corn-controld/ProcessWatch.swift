import CornCore
import Foundation
#if canImport(Glibc)
import Glibc
#endif

/// The browser part of the backstop: on macOS the daemon closes browsers while the agent is silent and a blocking
/// block needs to see URLs. Linux has no agent yet (stage 3), so it would close every browser all the time; it is
/// off here, and this is the one switch that turns it on.
enum LinuxBrowserBackstop {
    static let enabled = false
}

/// The Linux process backstop (the counterpart of `Daemon/Sources/ProcessWatch.swift`): every `interval` seconds,
/// on the service queue, lists processes from `/proc` and signals the ones the daemon's own policy blocks.
/// App rules match by path only: there are no bundle IDs to read, and some rules close nothing (`LinuxAppRules`).
final class ProcessWatch: @unchecked Sendable {
    private let queue: DispatchQueue
    private let interval: TimeInterval
    private let inputs: () -> (policy: EffectivePolicy, browsers: BrowserBackstop?)
    private let now: () -> Date
    private let stopped: (StopEvent) -> Void
    private var backstop: ProcessBackstop
    private let session: SessionGuardCache
    private let proc = ProcFS()
    private var timer: DispatchSourceTimer?

    init(queue: DispatchQueue, backstop: ProcessBackstop, session: SessionGuardCache, interval: TimeInterval = 2,
         now: @escaping () -> Date, stopped: @escaping (StopEvent) -> Void = { _ in },
         inputs: @escaping () -> (policy: EffectivePolicy, browsers: BrowserBackstop?)) {
        self.queue = queue
        self.backstop = backstop
        self.session = session
        self.interval = interval
        self.now = now
        self.stopped = stopped
        self.inputs = inputs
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
        let (configured, offered) = inputs()
        // Rules that close nothing here (a macOS app, a folder the whole system shares) are not enforced at all.
        let policy = LinuxAppRules.enforced(configured)
        let browsers = LinuxBrowserBackstop.enabled ? offered : nil
        session.reset()
        let processes = ProcessBackstop.needsProcesses(policy: policy, browsers: browsers) ? proc.all() : []
        let noBundleID: (String) -> String? = { _ in nil }
        let actions = backstop.step(processes: processes, policy: policy, browsers: browsers, bundleID: noBundleID, at: now())
        for action in actions {
            let p = action.process
            // A handle on the process before it is read again: if the read shows the same process, the signal
            // reaches that process even if it exits and its pid is reused right after.
            let handle = ProcessHandle(pid: p.pid)
            guard backstop.confirm(action, current: proc.entry(p.pid), policy: policy, browsers: browsers, bundleID: noBundleID)
            else { continue }
            switch action {
            case let .terminate(p, block):
                let stop = backstop.stop(for: p, policy: policy, browsers: browsers, bundleID: noBundleID, at: now())
                send(SIGTERM, handle, "closing \(Self.name(p.path)) (pid \(p.pid), \(p.path)): blocked by \(block)")
                if let stop { stopped(stop) }
            case let .kill(p, block):
                send(SIGKILL, handle, "force-killing \(Self.name(p.path)) (pid \(p.pid)): still running, blocked by \(block)")
            }
        }
    }

    private func send(_ signal: Int32, _ handle: ProcessHandle, _ message: String) {
        say(message)
        if let failure = handle.signal(signal) { say("signal \(signal) to pid \(handle.pid) failed: \(failure)") }
    }

    /// The executable's file name, for log lines.
    static func name(_ path: String) -> String { (path as NSString).lastPathComponent }
}

@_silgen_name("pidfd_open")
private func c_pidfd_open(_ pid: pid_t, _ flags: UInt32) -> Int32
@_silgen_name("pidfd_send_signal")
private func c_pidfd_send_signal(_ fd: Int32, _ signal: Int32, _ info: UnsafeMutableRawPointer?, _ flags: UInt32) -> Int32

/// A process to signal: a pidfd (glibc's `pidfd_open`, Linux 5.3) where the kernel has one, which always names the
/// process it was opened for; otherwise the pid, read again by the caller right before.
final class ProcessHandle {
    let pid: Int32
    private let fd: Int32

    init(pid: Int32) {
        self.pid = pid
        fd = c_pidfd_open(pid, 0)
    }

    deinit { if fd >= 0 { close(fd) } }

    /// Sends `signal`; a description of the failure, `nil` when it was sent or the process is already gone.
    func signal(_ signal: Int32) -> String? {
        let result = fd >= 0 ? c_pidfd_send_signal(fd, signal, nil, 0) : kill(pid, signal)
        if result == 0 || errno == ESRCH { return nil }
        return String(cString: strerror(errno))
    }
}

extension ProcessBackstop {
    /// The backstop of this daemon: its pid, its own executables by path (the daemon and `cornctl` next to it),
    /// and `onlyUID` to limit the dev daemon to its user's processes. No folder is the system's by path: the package
    /// manager installs apps in `/usr`, so they can be blocked; what a rule on a shared folder would catch is kept
    /// out by `LinuxAppRules`. Linux has no code signature to check, so the core's "signed by us" hook spares what
    /// the session can't lose instead (`SessionGuard`).
    static func linux(onlyUID: UInt32?, session: SessionGuardCache,
                      daemon: String = Bundle.main.executablePath ?? CommandLine.arguments[0]) -> ProcessBackstop {
        let daemon = URL(fileURLWithPath: daemon).resolvingSymlinksInPath().path
        var backstop = ProcessBackstop.forDaemon(daemon, pid: getpid(), onlyUID: onlyUID, signedByUs: nil)
        let folder = (daemon as NSString).deletingLastPathComponent
        backstop.protected.ownPaths.formUnion([daemon, folder + "/cornctl"])
        backstop.protected.systemFolders = []
        backstop.signedByUs = { session.spares($0) }
        return backstop
    }
}
