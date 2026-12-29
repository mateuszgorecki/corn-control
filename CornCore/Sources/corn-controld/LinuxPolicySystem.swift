import CornCore
import Foundation
#if canImport(Glibc)
import Glibc
#endif

/// The browser policy writer's system side on Linux. The daemon's sandbox (`ProtectSystem=strict`) keeps `/etc`
/// read-only and opens only the policy folders that exist when it starts; a folder that is missing is made outside
/// the sandbox by a one-command transient unit (`systemd-run install -d`) and then bound into the daemon's own mount
/// namespace (`systemctl bind`). Only folders of the fixed targets (`BrowserPolicies.linux`) are ever asked for.
/// Browsers read their policies when they start, so there is nothing to reload.
final class LinuxPolicySystem: PolicySystem, @unchecked Sendable {
    let flags: any FileFlags = NoFileFlags()
    let commands: any Commands
    /// `/` on the system; tests use a temporary folder.
    let root: URL
    /// Whether the daemon may write in a folder (`access(W_OK)`: false on the sandbox's read-only `/etc`).
    let writable: (URL) -> Bool

    static let unit = "corn-controld.service"
    static let systemdRun = "/usr/bin/systemd-run"

    init(root: URL = URL(fileURLWithPath: "/"), commands: any Commands = ProcessCommands(),
         writable: @escaping (URL) -> Bool = { access($0.path, W_OK) == 0 }) {
        self.root = root
        self.commands = commands
        self.writable = writable
    }

    func scriptInstall() -> String? {
        ArchScriptInstall.evidence(root: root) { FileManager.default.fileExists(atPath: $0) }
    }

    func reloadPreferences() {}

    func makeFolders(_ folders: [URL]) throws {
        try outside(["/usr/bin/install", "-d", "-m", "0755"] + folders.map(\.path))
    }

    /// A folder made after the daemon started (or removed and made again) is read-only in its sandbox until it is
    /// bound in.
    func makeWritable(_ folder: URL) throws {
        if writable(folder) { return }
        let r = commands.run(LinuxResolverSystem.systemctl, ["bind", Self.unit, folder.path])
        guard r.status == 0, writable(folder) else {
            throw PolicyFailure("can't write in \(folder.path): systemctl bind \(Self.unit) said \(r.output.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
    }

    func removeFolder(_ folder: URL) throws {
        try outside(["/usr/bin/rmdir", folder.path])
    }

    /// Runs one command as root outside the sandbox and waits for it.
    private func outside(_ command: [String]) throws {
        let r = commands.run(Self.systemdRun, ["--wait", "--quiet", "--collect", "--pipe", "--property=UMask=0022"] + command)
        guard r.status == 0 else {
            throw PolicyFailure("\(command.joined(separator: " ")) failed: \(r.output.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
    }
}
