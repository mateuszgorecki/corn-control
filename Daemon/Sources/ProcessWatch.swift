import CornCore
import Darwin
import Foundation
import Security

/// Running processes through libproc: works in a root daemon without a GUI session.
enum ProcessList {
    /// `PROC_PIDPATHINFO_MAXSIZE` (the C macro is not imported into Swift).
    private static let pathSize = 4 * Int(MAXPATHLEN)

    /// Every process whose executable path and credentials can be read; with `unlinked`, also those whose
    /// executable was deleted (listed with `StaleAgents.unlinkedPath` of their process name).
    static func all(unlinked: Bool = false) -> [ProcessEntry] {
        let capacity = proc_listallpids(nil, 0)
        guard capacity > 0 else { return [] }
        // Room for processes started between the two calls.
        var pids = [pid_t](repeating: 0, count: Int(capacity) + 64)
        let count = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        guard count > 0 else { return [] }
        return pids.prefix(Int(count)).compactMap { entry($0, unlinked: unlinked) }
    }

    /// Every process whose executable was deleted while it runs (an updater moved a new bundle over its own and
    /// deleted the old one), listed with `StaleAgents.unlinkedPath` of its process name.
    static func unlinked() -> [ProcessEntry] {
        let capacity = proc_listallpids(nil, 0)
        guard capacity > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(capacity) + 64)
        let count = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        guard count > 0 else { return [] }
        return pids.prefix(Int(count)).compactMap { entry($0, unlinked: true) }.filter { !$0.path.hasPrefix("/") }
    }

    /// One process as it is now, `nil` when it is gone or can't be read. With `unlinked`, a process whose
    /// executable was deleted is listed with `StaleAgents.unlinkedPath` of its process name.
    static func entry(_ pid: pid_t, unlinked: Bool = false) -> ProcessEntry? {
        guard pid > 0 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        var path = [CChar](repeating: 0, count: pathSize)
        let read: String
        if proc_pidpath(pid, &path, UInt32(pathSize)) > 0 {
            read = String(cString: path)
        } else if unlinked, errno == ENOENT {
            let name = withUnsafeBytes(of: info.pbi_name) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            guard !name.isEmpty else { return nil }
            read = StaleAgents.unlinkedPath(name: name)
        } else {
            return nil
        }
        // Read again after the path: an `exec` in between changes neither, but a pid reused in between does.
        var again = proc_bsdinfo()
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &again, size) == size,
              again.pbi_start_tvsec == info.pbi_start_tvsec, again.pbi_start_tvusec == info.pbi_start_tvusec
        else { return nil }
        return ProcessEntry(pid: pid, uid: info.pbi_ruid, euid: info.pbi_uid,
                            started: info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec,
                            path: read)
    }
}

/// The code identity of a running process from the kernel (`csops`), which keeps the code directory of every
/// process it runs: unlike the Security framework, which looks for the code on disk, it still answers once the
/// executable was deleted or moved.
enum KernelCodeIdentity {
    @_silgen_name("csops")
    private static func csops(_ pid: pid_t, _ ops: UInt32, _ address: UnsafeMutableRawPointer?, _ size: Int) -> Int32

    /// `CS_OPS_STATUS`, `CS_OPS_IDENTITY` and `CS_PLATFORM_BINARY` from `<sys/codesign.h>` (not in the SDK).
    private static let opsStatus: UInt32 = 0
    private static let opsIdentity: UInt32 = 11
    private static let platformBinary: UInt32 = 0x0400_0000

    /// The identity of `p`, `nil` when it is unsigned, gone, or its pid now belongs to another process.
    static func read(_ p: ProcessEntry) -> CodeIdentity? {
        var status: UInt32 = 0
        guard csops(p.pid, opsStatus, &status, MemoryLayout<UInt32>.size) == 0 else { return nil }
        // A blob: magic and length (8 bytes), then the identifier, NUL-terminated.
        var blob = [UInt8](repeating: 0, count: 1032)
        guard csops(p.pid, opsIdentity, &blob, blob.count) == 0 else { return nil }
        let identifier = String(decoding: blob.dropFirst(8).prefix { $0 != 0 }, as: UTF8.self)
        // Read again after the identity: a pid reused in between is another process.
        guard !identifier.isEmpty, ProcessList.entry(p.pid, unlinked: true)?.generation == p.generation else { return nil }
        return CodeIdentity(identifier: identifier, platform: status & platformBinary != 0)
    }
}

/// Code-signature check of a running process against our team's requirement.
enum TeamSignature {
    /// `nil` when the daemon has no team (dev, ad-hoc). With a team whose requirement can't be built nothing
    /// counts as signed by us (and nothing is protected by path either).
    static func checker(team: String?) -> (@Sendable (ProcessEntry) -> Bool)? {
        guard let team, ClientCheck.isTeamID(team) else { return nil }
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(ClientCheck.clientRequirement(team: team) as CFString, [], &requirement) == errSecSuccess,
              let requirement
        else { return { _ in false } }
        let box = RequirementBox(requirement)
        return { p in
            var code: SecCode?
            let attributes = [kSecGuestAttributePid: NSNumber(value: p.pid)] as CFDictionary
            guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess, let code else { return false }
            return SecCodeCheckValidity(code, [], box.requirement) == errSecSuccess
        }
    }

    private final class RequirementBox: @unchecked Sendable {
        let requirement: SecRequirement
        init(_ r: SecRequirement) { requirement = r }
    }
}

/// The daemon's process backstop: every `interval` seconds, on the service queue, lists processes and
/// signals the ones the daemon's own policy blocks, so a blocked app is closed without the agent.
final class ProcessWatch: @unchecked Sendable {
    private let queue: DispatchQueue
    private let interval: TimeInterval
    private let inputs: () -> (policy: EffectivePolicy, browsers: BrowserBackstop?)
    private let now: () -> Date
    /// Told about each process the backstop starts closing, for the statistics.
    private let stopped: (StopEvent) -> Void
    private var backstop: ProcessBackstop
    private var timer: DispatchSourceTimer?
    private var bundleIDs = BundleIDReader()
    private var engines = BrowserEngineReader()
    /// Ends our agent while it runs from a file an update replaced (production only: see `StaleAgents`).
    private var staleAgents: StaleAgents?
    /// How long the agent has gone without a report.
    private let agentQuietFor: () -> TimeInterval

    /// `inputs` gives the policy and the browsers to close at each pass.
    init(queue: DispatchQueue, backstop: ProcessBackstop, interval: TimeInterval = 2, now: @escaping () -> Date,
         stopped: @escaping (StopEvent) -> Void = { _ in }, staleAgents: StaleAgents? = nil,
         agentQuietFor: @escaping () -> TimeInterval = { 0 },
         inputs: @escaping () -> (policy: EffectivePolicy, browsers: BrowserBackstop?)) {
        self.staleAgents = staleAgents
        self.agentQuietFor = agentQuietFor
        self.queue = queue
        self.stopped = stopped
        self.now = now
        self.interval = interval
        self.inputs = inputs
        self.backstop = backstop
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
        let (policy, browsers) = inputs()
        // Nothing to list while no blocking block has app rules and browsers are left alone. While browsers are
        // closed, a browser whose bundle was deleted while it runs is listed too (by its code identity).
        let unlinked = browsers != nil
        var processes = ProcessBackstop.needsProcesses(policy: policy, browsers: browsers) ? ProcessList.all(unlinked: unlinked) : []
        // Before the browsers: an agent ended here is started again by launchd and reports within seconds.
        endStaleAgents(&processes, unlinkedListed: unlinked)
        let actions = backstop.step(processes: processes, policy: policy, browsers: browsers,
                                    bundleID: { bundleIDs.bundleID(of: $0) }, engine: { engines.engine(of: $0) },
                                    codeIdentity: KernelCodeIdentity.read, at: now())
        for action in actions {
            let p = action.process
            // The pid read again right before the signal: same process, still blocked, not protected.
            guard backstop.confirm(action, current: ProcessList.entry(p.pid, unlinked: true), policy: policy, browsers: browsers,
                                   bundleID: { bundleIDs.bundleID(of: $0) }, engine: { engines.engine(of: $0) },
                                   codeIdentity: KernelCodeIdentity.read)
            else { continue }
            switch action {
            case let .terminate(p, block):
                // What the stop is counted as, read while the process still runs: one that quits at once can't be
                // read afterwards (a deleted bundle's code identity goes with it).
                let blocking = backstop.block(for: p, policy: policy, browsers: browsers, bundleID: { bundleIDs.bundleID(of: $0) },
                                              engine: { engines.engine(of: $0) }, codeIdentity: KernelCodeIdentity.read)
                let bundleID = p.identities(bundleID: { bundleIDs.bundleID(of: $0) }).lazy.compactMap(\.bundleID).first
                    ?? KernelCodeIdentity.read(p)?.identifier
                send(SIGTERM, to: p.pid, "closing \(Self.name(p.path)) (pid \(p.pid), \(p.path)): blocked by \(block)")
                // One attempt per process: the SIGKILL that may follow is the same one.
                if let blocking {
                    stopped(.app(bundleID: bundleID, path: p.bundlePaths.first ?? p.path, block: blocking.id, at: now()))
                }
            case let .kill(p, block):
                send(SIGKILL, to: p.pid, "force-killing \(Self.name(p.path)) (pid \(p.pid)): still running, blocked by \(block)")
            }
        }
    }

    /// Ends the agent while it runs from a file an update replaced and can't reach the daemon. `processes` is
    /// listed here when the pass didn't list them; `unlinkedListed` tells whether it holds unlinked ones. On `queue`.
    private func endStaleAgents(_ processes: inout [ProcessEntry], unlinkedListed: Bool) {
        guard var stale = staleAgents else { return }
        let quiet = agentQuietFor()
        var candidates: [ProcessEntry] = []
        if quiet >= StaleAgents.quiet {
            if processes.isEmpty { processes = ProcessList.all(unlinked: unlinkedListed) }
            candidates = unlinkedListed ? processes : processes + ProcessList.unlinked()
        }
        let actions = stale.step(processes: candidates, quietFor: quiet, at: now(),
                                 codeChanged: { RunningCode.changedOnDisk(pid: $0.pid) })
        staleAgents = stale
        for action in actions {
            let p = action.process
            guard ProcessList.entry(p.pid, unlinked: true)?.generation == p.generation else { continue }
            switch action {
            case .terminate:
                send(SIGTERM, to: p.pid, "the agent (pid \(p.pid)) runs from a file an update replaced, so the daemon "
                    + "refuses its reports: ending it so launchd starts the new one")
            case .kill:
                send(SIGKILL, to: p.pid, "force-killing the agent (pid \(p.pid)) that runs from a replaced file")
            }
        }
    }

    private func send(_ signal: Int32, to pid: Int32, _ message: String) {
        say(message)
        if kill(pid, signal) != 0, errno != ESRCH {
            say("signal \(signal) to pid \(pid) failed: \(String(cString: strerror(errno)))")
        }
    }

    /// The executable's file name, for log lines.
    static func name(_ path: String) -> String { (path as NSString).lastPathComponent }
}

extension ProcessBackstop {
    /// The backstop of this daemon: its pid, our team's signature in a team-signed build (its install by path
    /// in a dev build), and `onlyUID` to limit the dev daemon to its user's processes.
    static func current(onlyUID: UInt32?) -> ProcessBackstop {
        let daemon = Bundle.main.executablePath.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
            ?? CommandLine.arguments[0]
        let signedByUs = TeamSignature.checker(team: CodeSigning.ownTeamID())
        var backstop = ProcessBackstop.forDaemon(daemon, pid: getpid(), onlyUID: onlyUID, signedByUs: signedByUs)
        // The kernel reports executables by their real path (`CornCore/.build/debug` is a symlink).
        let paths = backstop.protected.ownPaths
        backstop.protected.ownPaths.formUnion(paths.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path })
        say(signedByUs == nil
            ? "backstop: dev build, our own executables are spared by path"
            : "backstop: team-signed build, our own executables are spared only for our team's signature")
        return backstop
    }
}
