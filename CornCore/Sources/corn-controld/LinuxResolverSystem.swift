import CornCore
import Foundation
#if canImport(Glibc)
import Glibc
#endif

/// Runs a program to completion: its exit status and its output (stdout and stderr). Tests use a fake.
protocol Commands: Sendable {
    func run(_ path: String, _ args: [String]) -> (status: Int32, output: String)
}

/// The real programs.
struct ProcessCommands: Commands {
    func run(_ path: String, _ args: [String]) -> (status: Int32, output: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return (-1, "\(error)") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}

/// No file flags on Linux yet (`chattr +i` is a later stage's decision).
struct NoFileFlags: FileFlags {
    func setImmutable(_ url: URL, _ on: Bool) throws {}
    func isImmutable(_ url: URL) -> Bool { false }
}

/// The resolver's system side on Linux: the shipped unit `corn-control-dns.service` (systemctl), the nftables table
/// `inet corn_control` (nft), systemd-resolved and NetworkManager drop-ins, and a pinned `/etc/resolv.conf` where
/// programs would not ask a local resolver otherwise. Never touches the distribution's `dnscrypt-proxy.service`, ufw's
/// or NetworkManager's rules, or a drop-in it didn't write. Every call blocks: it runs on the resolver guard's queue.
///
/// There is no pf to enable: nftables needs no switch, so `pfEnabled` is always true and no reference is ever held.
final class LinuxResolverSystem: ResolverSystem, @unchecked Sendable {
    let flags: any FileFlags = NoFileFlags()
    let commands: any Commands
    /// `/` on the system; tests use a temporary folder for `/etc`.
    let root: URL
    let paths: ResolverPaths
    /// Whether the resolver on 127.0.0.1:53 answers (`DNSQuery`); tests use a fake.
    let probe: () -> Bool

    static let systemctl = "/usr/bin/systemctl"
    static let nft = "/usr/bin/nft"
    static let ss = "/usr/bin/ss"
    static let resolvectl = "/usr/bin/resolvectl"
    static let resolved = "systemd-resolved.service"
    static let networkManager = "NetworkManager.service"

    init(paths: ResolverPaths, root: URL = URL(fileURLWithPath: "/"), commands: any Commands = ProcessCommands(),
         probe: @escaping () -> Bool = { LoopbackProbe.answers() }) {
        self.paths = paths
        self.root = root
        self.commands = commands
        self.probe = probe
    }

    private func etc(_ path: String) -> URL { root.appendingPathComponent("etc").appendingPathComponent(path) }
    var resolvedDropIn: URL { etc("systemd/resolved.conf.d/\(LinuxDNSFiles.dropInName)") }
    var networkManagerDropIn: URL { etc("NetworkManager/conf.d/\(LinuxDNSFiles.dropInName)") }
    var resolvConf: URL { etc("resolv.conf") }

    @discardableResult
    private func run(_ path: String, _ args: String...) -> (status: Int32, output: String) { commands.run(path, args) }

    private func active(_ unit: String) -> Bool { SystemdUnit.isActive(run(Self.systemctl, "is-active", unit).output) }

    // MARK: The script

    func scriptInstall() -> String? {
        ArchScriptInstall.evidence(root: root) { FileManager.default.fileExists(atPath: $0) }
    }

    // MARK: Binary

    func binaryVersion(_ binary: URL) -> String? {
        guard FileManager.default.isExecutableFile(atPath: binary.path) else { return nil }
        let r = run(binary.path, "-version")
        let v = r.output.trimmingCharacters(in: .whitespacesAndNewlines)
        return r.status == 0 && !v.isEmpty && v.first!.isNumber ? v : nil
    }

    func installBinary(_ binary: URL) throws -> String {
        throw ResolverFailure("\(binary.path) is missing: install the distribution's dnscrypt-proxy package")
    }

    func checkConfig(binary: URL, config: URL) throws {
        let r = run(binary.path, "-config", config.path, "-check")
        guard r.status == 0 else { throw ResolverFailure("dnscrypt-proxy rejected its config: \(r.output)") }
    }

    // MARK: The unit

    func serviceLoaded(_ label: String) -> Bool { active(label) }

    /// Starts the shipped unit, unless it isn't installed or something else listens where it would (then nothing
    /// changes, and the error says what holds the port).
    func loadService(_ label: String, plist: URL) throws {
        let state = run(Self.systemctl, "show", "--property=LoadState", "--value", label).output
        guard state.trimmingCharacters(in: .whitespacesAndNewlines) == "loaded" else {
            throw ResolverFailure("\(label) is not installed (Linux/corn-control-dns.service)")
        }
        let ss = run(Self.ss, "-H", "-l", "-n", "-p", "-t", "-u", "sport = :53")
        guard ss.status == 0 else { throw ResolverFailure("can't see what listens on port 53: \(ss.output)") }
        let holders = PortHolders.onLoopback53(ss.output)
        if !holders.isEmpty {
            throw ResolverFailure("127.0.0.1:53 is taken by \(holders.joined(separator: ", ")); nothing was changed")
        }
        run(Self.systemctl, "reset-failed", label)
        let r = run(Self.systemctl, "start", label)
        guard r.status == 0 else { throw ResolverFailure("systemctl start \(label): \(r.output)") }
    }

    func restartService(_ label: String) throws {
        let r = run(Self.systemctl, "restart", label)
        guard r.status == 0 else { throw ResolverFailure("systemctl restart \(label): \(r.output)") }
    }

    func reloadService(_ label: String) throws {
        let r = run(Self.systemctl, "kill", "--kill-whom=main", "--signal=SIGHUP", label)
        guard r.status == 0 else { throw ResolverFailure("systemctl kill -s HUP \(label): \(r.output)") }
    }

    func unloadService(_ label: String) throws {
        let r = run(Self.systemctl, "stop", label)
        run(Self.systemctl, "reset-failed", label)
        guard r.status == 0 || !active(label) else { throw ResolverFailure("systemctl stop \(label): \(r.output)") }
        // Its cache of the public resolver list (`CacheDirectory`) goes with it.
        run(Self.systemctl, "clean", "--what=cache", label)
    }

    func resolverAnswers() -> Bool { probe() }

    // MARK: System DNS

    /// NetworkManager first (so it stops writing DNS anywhere), then systemd-resolved, then `/etc/resolv.conf` where
    /// it doesn't name a local resolver. A file of the same name that isn't ours stops it before anything changes.
    func pinDNS() throws -> Bool {
        let nm = FileManager.default.fileExists(atPath: networkManagerDropIn.deletingLastPathComponent().path)
        let resolved = active(Self.resolved)
        for f in (nm ? [networkManagerDropIn] : []) + (resolved ? [resolvedDropIn] : []) { try ensureOurs(f) }
        var changed = false
        if nm, try write(LinuxDNSFiles.networkManager, to: networkManagerDropIn) {
            changed = true
            reloadNetworkManager()
        }
        if resolved {
            try makeReadableFolder(resolvedDropIn.deletingLastPathComponent())
            // Also when the file was there but resolved never read it (a restart that failed, or a daemon killed
            // in between).
            if try write(LinuxDNSFiles.resolved, to: resolvedDropIn) || !resolvedUsesOnlyLocal() {
                changed = true
                try restartResolved()
            }
        }
        if try pinResolvConf() { changed = true }
        if changed && resolved { run(Self.resolvectl, "flush-caches") }
        return changed
    }

    /// Removes the drop-ins the daemon wrote and puts back the `/etc/resolv.conf` it replaced.
    func unpinDNS() throws {
        if try removeOurs(networkManagerDropIn) { reloadNetworkManager() }
        // Also when the file is gone but resolved still asks only 127.0.0.1 (a restart that failed, or a daemon killed
        // in between); a restart costs nothing where the user set that up himself.
        if try removeOurs(resolvedDropIn) || resolvedUsesOnlyLocal(), active(Self.resolved) { try restartResolved() }
        try restoreResolvConf()
        if active(Self.resolved) { run(Self.resolvectl, "flush-caches") }
    }

    func dnsPinned() -> Bool {
        [networkManagerDropIn, resolvedDropIn].contains { ours($0) } || FileManager.default.fileExists(atPath: paths.savedResolvConf.path)
    }

    private func ours(_ url: URL) -> Bool {
        (try? String(contentsOf: url, encoding: .utf8)).map(LinuxDNSFiles.isOurs) ?? false
    }

    private func ensureOurs(_ url: URL) throws {
        var isLink = false
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) { isLink = attrs[.type] as? FileAttributeType == .typeSymbolicLink }
        guard isLink || FileManager.default.fileExists(atPath: url.path) else { return }
        guard !isLink, ours(url) else {
            throw ResolverFailure("\(url.path) exists and was not written by corn-controld; nothing was changed")
        }
    }

    /// Makes `folder` if it is missing, readable to everyone (systemd-resolved reads it as a user of its own; the
    /// daemon's UMask would leave it root only).
    private func makeReadableFolder(_ folder: URL) throws {
        guard !FileManager.default.fileExists(atPath: folder.path) else { return }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
    }

    private func write(_ contents: String, to url: URL) throws -> Bool {
        try GuardedFile.write(Data(contents.utf8), to: url, flags: nil)
    }

    /// Removes `url` if the daemon wrote it; returns whether it did.
    private func removeOurs(_ url: URL) throws -> Bool {
        guard ours(url) else { return false }
        try FileManager.default.removeItem(at: url)
        return true
    }

    private func resolvedUsesOnlyLocal() -> Bool { ResolvectlDNS.usesOnlyLocal(run(Self.resolvectl, "dns").output) }

    private func restartResolved() throws {
        let r = run(Self.systemctl, "restart", Self.resolved)
        guard r.status == 0 else { throw ResolverFailure("systemctl restart \(Self.resolved): \(r.output)") }
    }

    private func reloadNetworkManager() {
        if active(Self.networkManager) { run(Self.systemctl, "reload", Self.networkManager) }
    }

    /// Replaces `/etc/resolv.conf` when it doesn't name only local resolvers, remembering what was there (a symlink's
    /// target, or a file's contents) first.
    private func pinResolvConf() throws -> Bool {
        let fm = FileManager.default
        let current = try? String(contentsOf: resolvConf, encoding: .utf8)
        if let current, LinuxDNSFiles.isOurs(current) || LinuxDNSFiles.onlyLoopback(current) { return false }
        if !fm.fileExists(atPath: paths.savedResolvConf.path) {
            var saved = SavedResolvConf()
            if let link = try? fm.destinationOfSymbolicLink(atPath: resolvConf.path) {
                saved.link = link
            } else if let current {
                saved.contents = current
                saved.mode = (try? fm.attributesOfItem(atPath: resolvConf.path)[.posixPermissions] as? Int) ?? 0o644
            }
            try fm.createDirectory(at: paths.savedResolvConf.deletingLastPathComponent(), withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o755])
            try AtomicFile.write(try JSONEncoder().encode(saved), to: paths.savedResolvConf, mode: 0o600)
        }
        // A symlink is replaced by the file: the rename takes the link's place, not its target's.
        try AtomicFile.write(Data(LinuxDNSFiles.resolvConf.utf8), to: resolvConf, mode: 0o644)
        return true
    }

    /// Puts back the remembered `/etc/resolv.conf`, but only over the file the daemon wrote (someone else's newer
    /// file stays), then forgets it.
    private func restoreResolvConf() throws {
        let fm = FileManager.default
        guard let data = fm.contents(atPath: paths.savedResolvConf.path) else { return }
        if ours(resolvConf) {
            let saved = (try? JSONDecoder().decode(SavedResolvConf.self, from: data)) ?? SavedResolvConf()
            let staged = resolvConf.deletingLastPathComponent().appendingPathComponent(".resolv.conf.corn-control")
            try? fm.removeItem(at: staged)
            if let link = saved.link {
                try fm.createSymbolicLink(atPath: staged.path, withDestinationPath: link)
                guard rename(staged.path, resolvConf.path) == 0 else {
                    throw ResolverFailure("can't put back \(resolvConf.path): \(String(cString: strerror(errno)))")
                }
            } else if let contents = saved.contents {
                try AtomicFile.write(Data(contents.utf8), to: resolvConf, mode: saved.mode ?? 0o644)
            } else {
                // There was none.
                try fm.removeItem(at: resolvConf)
            }
        }
        try fm.removeItem(at: paths.savedResolvConf)
    }

    // MARK: Firewall

    private func listTable(_ table: String) -> (status: Int32, output: String) { run(Self.nft, "list", "table", "inet", table) }

    func anchorLoaded(_ anchor: String) -> Bool {
        let r = listTable(anchor)
        return r.status == 0 && NFTable.isComplete(r.output)
    }

    func anchorPresent(_ anchor: String) -> Bool { listTable(anchor).status == 0 }

    func loadAnchor(_ anchor: String, rules: URL) throws {
        let check = run(Self.nft, "-c", "-f", rules.path)
        guard check.status == 0 else { throw ResolverFailure("nft rejected \(rules.path): \(check.output)") }
        let r = run(Self.nft, "-f", rules.path)
        guard r.status == 0 else { throw ResolverFailure("nft could not load the table inet \(anchor): \(r.output)") }
    }

    func unloadAnchor(_ anchor: String) throws {
        guard anchorPresent(anchor) else { return }
        let r = run(Self.nft, "delete", "table", "inet", anchor)
        guard r.status == 0 || !anchorPresent(anchor) else {
            throw ResolverFailure("nft could not delete the table inet \(anchor): \(r.output)")
        }
    }

    // MARK: pf only

    func pfEnabled() -> Bool { true }
    func enablePF() throws -> PFReference { throw ResolverFailure("there is no pf on Linux") }
    func pfReferences() -> [PFReference]? { [] }
    func bootTime() -> Int? { nil }
    func releasePF(token: String) throws {}
}

/// Asks 127.0.0.1:53 for an A record over UDP, as `dig` would.
enum LoopbackProbe {
    static let name = "example.com"

    static func answers(timeout: TimeInterval = 2) -> Bool {
        let fd = socket(AF_INET, Int32(SOCK_DGRAM.rawValue), 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var tv = timeval(tv_sec: Int(timeout), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(53).bigEndian
        addr.sin_addr.s_addr = in_addr_t(0x7F00_0001).bigEndian
        let id = UInt16.random(in: 1 ... .max)
        let query = DNSQuery.packet(name: name, id: id)
        let sent = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                sendto(fd, query, query.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard sent == query.count else { return false }
        var reply = [UInt8](repeating: 0, count: 1500)
        let n = recv(fd, &reply, reply.count, 0)
        guard n > 0 else { return false }
        return DNSQuery.answered(Array(reply.prefix(n)), id: id)
    }
}
