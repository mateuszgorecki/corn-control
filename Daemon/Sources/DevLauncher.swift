import CornXPC
import Foundation

/// `corn-controld --dev DIR [switches]`: runs the daemon as the current user with its store in DIR.
///
/// A Mach service can only be looked up when launchd owns it, so this process writes a
/// LaunchAgent plist into DIR, bootstraps it into the user's session (no root, nothing in
/// `~/Library`; as root, the system domain), follows the daemon's log and removes the job again on Ctrl-C
/// or SIGTERM.
enum DevLauncher {
    /// `switches` are passed on to the daemon (`DaemonArguments.switches`).
    static func run(directory: URL, switches: [String] = []) throws -> Never {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let endpoint = DaemonEndpoint.dev(directory: directory)
        let label = endpoint.serviceName
        let dir = DaemonEndpoint.devPath(directory)
        let logPath = dir + "/daemon.log"
        let plistPath = dir + "/\(label).plist"
        guard let executable = Bundle.main.executablePath else { throw LaunchError("can't find my own executable") }

        var plist: [String: Any] = [
            "Label": label,
            "ProgramArguments": [executable, "--dev-serve", dir] + switches,
            "MachServices": [label: true],
            "RunAtLoad": true,
            "StandardOutPath": logPath,
            "StandardErrorPath": logPath,
        ]
        // A daemon that exits for a replaced binary needs launchd to start the new one, as in production.
        if switches.contains("--watch-binary") { plist["KeepAlive"] = true }
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: URL(fileURLWithPath: plistPath), options: .atomic)
        FileManager.default.createFile(atPath: logPath, contents: nil)

        let uid = getuid()
        var domain = uid == 0 ? "system" : "gui/\(uid)"
        launchctl("bootout", "\(domain)/\(label)")  // a leftover from a killed launcher
        if launchctl("bootstrap", domain, plistPath) != 0 {
            guard uid != 0 else { throw LaunchError("launchctl bootstrap failed") }
            domain = "user/\(uid)"
            launchctl("bootout", "\(domain)/\(label)")
            guard launchctl("bootstrap", domain, plistPath) == 0 else { throw LaunchError("launchctl bootstrap failed") }
        }
        print("corn-controld (dev): service \(label) in \(domain), store \(dir)")
        print("log: \(logPath); Ctrl-C stops the daemon")

        let follower = LogFollower(path: logPath)
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        var sources: [DispatchSourceSignal] = []
        for sig in [SIGINT, SIGTERM] {
            let s = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            s.setEventHandler {
                launchctl("bootout", "\(domain)/\(label)")
                follower.drain()
                print("corn-controld (dev): stopped")
                exit(0)
            }
            s.resume()
            sources.append(s)
        }
        withExtendedLifetime(sources) { dispatchMain() }
    }

    struct LaunchError: Error, CustomStringConvertible {
        var description: String
        init(_ d: String) { description = d }
    }

    @discardableResult
    static func launchctl(_ args: String...) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return -1 }
        p.waitUntilExit()
        return p.terminationStatus
    }
}

/// Copies new lines of the dev daemon's log to stdout.
final class LogFollower: @unchecked Sendable {
    private let handle: FileHandle?
    private let timer: DispatchSourceTimer

    init(path: String) {
        handle = FileHandle(forReadingAtPath: path)
        timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .milliseconds(500))
        timer.setEventHandler { [weak self] in self?.drain() }
        timer.resume()
    }

    func drain() {
        guard let data = handle?.readDataToEndOfFile(), !data.isEmpty else { return }
        FileHandle.standardOutput.write(data)
    }
}
