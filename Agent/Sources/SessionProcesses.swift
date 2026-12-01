import CornCore
import Darwin

/// The current user's processes with their executable paths, through libproc (pane extensions aren't
/// `NSRunningApplication`s).
enum SessionProcesses {
    /// `PROC_PIDPATHINFO_MAXSIZE` (the C macro is not imported into Swift).
    private static let pathSize = 4 * Int(MAXPATHLEN)

    static func list() -> [SessionProcess] {
        let uid = UInt32(getuid())
        let bytes = proc_listpids(UInt32(PROC_UID_ONLY), uid, nil, 0)
        guard bytes > 0 else { return [] }
        // Room for processes started between the two calls.
        var pids = [pid_t](repeating: 0, count: Int(bytes) / MemoryLayout<pid_t>.size + 64)
        let filled = pids.withUnsafeMutableBytes { proc_listpids(UInt32(PROC_UID_ONLY), uid, $0.baseAddress, Int32($0.count)) }
        guard filled > 0 else { return [] }
        var path = [CChar](repeating: 0, count: pathSize)
        return pids.prefix(Int(filled) / MemoryLayout<pid_t>.size).compactMap { pid in
            guard pid > 0, proc_pidpath(pid, &path, UInt32(pathSize)) > 0 else { return nil }
            return SessionProcess(pid: pid, path: String(cString: path))
        }
    }
}

/// `ProcessControl` over signals, for processes that aren't apps.
struct SignalProcesses: ProcessControl {
    func terminate(pid: Int32) { kill(pid, SIGTERM) }
    func forceTerminate(pid: Int32) { kill(pid, SIGKILL) }
    func isRunning(pid: Int32) -> Bool { kill(pid, 0) == 0 }
}
