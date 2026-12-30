import CornAgent
import CornCore
import CornSocket
import Foundation
#if canImport(Glibc)
import Glibc
#endif

/// `corn-control-agent` on Linux: runs in the user's graphical session (`Linux/corn-control-agent.service`, a
/// systemd user unit) and enforces web rules in browsers. The macOS agent is `Agent/Sources`; both share their rules
/// through `CornCore`.
///
///     corn-control-agent              talks to the production daemon (/run/corn-control/daemon.sock)
///     corn-control-agent --dev DIR    talks to the dev daemon serving DIR (`corn-controld --dev DIR`)
///     corn-control-agent --dump       prints the browsers it sees and the windows and pages it reads, then exits

/// Logs a line to stdout, which the journal takes (there is no `os.Logger` on Linux).
func say(_ message: String) {
    FileHandle.standardOutput.write(Data((message + "\n").utf8))
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("corn-control-agent: \(message)\n".utf8))
    exit(2)
}

@_silgen_name("prctl")
private func c_prctl(_ option: Int32, _ arg2: UInt, _ arg3: UInt, _ arg4: UInt, _ arg5: UInt) -> Int32
/// `PR_SET_DUMPABLE` (`linux/prctl.h`), which Swift's Glibc module doesn't carry.
private let setDumpable: Int32 = 4

signal(SIGPIPE, SIG_IGN)
// Other processes of the user can't read the agent's memory or attach a debugger to it.
if c_prctl(setDumpable, 0, 0, 0, 0) != 0 { say("can't make the agent undumpable: other processes of the user may attach to it") }

var arguments = Array(CommandLine.arguments.dropFirst())
var socket = DaemonSocket.production
var devDirectory: URL?
var dump = false
while let a = arguments.first {
    arguments.removeFirst()
    switch a {
    case "--dev":
        guard let dir = arguments.first else { fail("usage: corn-control-agent [--dev DIR] [--dump]") }
        arguments.removeFirst()
        devDirectory = URL(fileURLWithPath: dir, isDirectory: true)
        socket = DaemonSocket.dev(directory: devDirectory!)
    case "--dump":
        dump = true
    default:
        fail("unknown argument \(a); usage: corn-control-agent [--dev DIR] [--dump]")
    }
}

if dump {
    Dump.run()
    exit(0)
}

let feed = PolicyFeed(client: SocketClient(path: socket, timeout: 5), log: { say($0) }, version: ComponentVersion.current)
let hyprland = HyprlandSockets()
// Hyprland is looked up for every request, so one that starts or restarts later is found.
// Notices warn this many minutes before a block starts and when that much allowance is left (as on macOS; 5 unless
// `CORN_NOTICE_LEAD_MINUTES` in the agent's environment says 1 to 120).
let lead = Int(ProcessInfo.processInfo.environment["CORN_NOTICE_LEAD_MINUTES"] ?? "").flatMap { (1...120).contains($0) ? $0 : nil }
let agent = LinuxAgent(feed: feed, compositor: hyprland, noticeFile: AgentNotices.file(devDirectory: devDirectory),
                       noticeLeadMinutes: lead ?? NoticeTiming.defaultLeadMinutes, devDirectory: devDirectory)
let terminate = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
signal(SIGTERM, SIG_IGN)
terminate.setEventHandler {
    say("terminating: sending the last report")
    feed.flush(final: true) { _ in exit(0) }
    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { exit(0) }
}
terminate.resume()
MainActor.assumeIsolated { agent.start() }
withExtendedLifetime((agent, terminate)) { dispatchMain() }
