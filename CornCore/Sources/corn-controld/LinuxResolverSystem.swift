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

/// What a DNS probe asks.
enum DNSQuestion: Sendable {
    /// A real name (`example.com`): only NOERROR or NXDOMAIN counts, so the upstream answers too.
    case resolves
    /// A name dnscrypt-proxy answers itself (`.test` is undelegated): any reply counts, also while the machine is offline.
    case anyReply
}

/// The resolver's system side on Linux: the shipped unit `corn-control-dns.service` (systemctl), the nftables table
/// `inet corn_control` (nft), and the systemd-resolved and NetworkManager drop-ins that pin system DNS where
/// `/etc/resolv.conf` sends programs to systemd-resolved. Never touches the distribution's `dnscrypt-proxy.service`,
/// ufw's or NetworkManager's rules, `/etc/resolv.conf`, or a drop-in it didn't write. Every call blocks: it runs on the
/// resolver guard's queue.
///
/// There is no pf to enable: nftables needs no switch, so `pfEnabled` is always true and no reference is ever held.
final class LinuxResolverSystem: ResolverSystem, @unchecked Sendable {
    let flags: any FileFlags = NoFileFlags()
    let commands: any Commands
    /// `/` on the system; tests use a temporary folder for `/etc`.
    let root: URL
    let paths: ResolverPaths
    /// Asks the DNS server at an address on port 53 (`DNSServerProbe`); tests use a fake.
    let ask: (_ server: String, _ question: DNSQuestion) -> Bool
    /// Why the last `pinDNS` left system DNS alone although the firewall may load (`protectionGap`).
    private var gap: String?

    static let systemctl = "/usr/bin/systemctl"
    static let nft = "/usr/bin/nft"
    static let ss = "/usr/bin/ss"
    static let resolvectl = "/usr/bin/resolvectl"
    static let resolved = "systemd-resolved.service"
    static let networkManager = "NetworkManager.service"

    init(paths: ResolverPaths, root: URL = URL(fileURLWithPath: "/"), commands: any Commands = ProcessCommands(),
         ask: @escaping (String, DNSQuestion) -> Bool = { DNSServerProbe.answers(server: $0, question: $1) }) {
        self.paths = paths
        self.root = root
        self.commands = commands
        self.ask = ask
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
    }

    /// Removes the unit's cache of the public resolver list (`CacheDirectory`, which only systemd may remove: the unit
    /// must be down) and checks it is gone, both the folder and the link to it a `DynamicUser` unit gets. Throws while
    /// any of it is left.
    func removeCache() throws {
        let label = paths.names.label
        let folder = paths.resolverCache.deletingLastPathComponent()
        let r = run(Self.systemctl, "clean", "--what=cache", label)
        guard r.status == 0 else { throw ResolverFailure("systemctl clean --what=cache \(label): \(r.output)") }
        let private_ = folder.deletingLastPathComponent().appendingPathComponent("private").appendingPathComponent(folder.lastPathComponent)
        for f in [folder, private_] where (try? FileManager.default.attributesOfItem(atPath: f.path)) != nil {
            throw ResolverFailure("\(f.path) is still there after systemctl clean")
        }
    }

    func resolverAnswers() -> Bool { ask("127.0.0.1", .resolves) }

    func resolverAlive() -> Bool? { ask("127.0.0.1", .anyReply) }

    // MARK: System DNS

    /// Pins systemd-resolved to the resolver, where `/etc/resolv.conf` sends programs to it: NetworkManager first (so it
    /// stops handing out DNS servers), then systemd-resolved, which must come back up with the drop-in. Done only when
    /// a query through what `/etc/resolv.conf` names gets a reply.
    ///
    /// Where system DNS can't be pinned (no systemd-resolved, or a resolv.conf that names other servers), nothing about
    /// it changes: the firewall may still load if it can't cut off the servers programs ask (only the resolver itself),
    /// and `protectionGap` says it is partial; otherwise this throws, after taking down a table of ours that would cut
    /// them off. A file of the same name that isn't ours stops it before anything changes.
    func pinDNS() throws -> Bool {
        gap = nil
        let resolvedActive = active(Self.resolved)
        // A systemd-resolved that is down although our drop-in is there was up when the daemon pinned it: it is started
        // again. One that was down before the daemon touched anything is left alone.
        let resolvedOurs = resolvedActive || ours(resolvedDropIn)
        let conf = (try? String(contentsOf: resolvConf, encoding: .utf8)) ?? ""
        let servers = LinuxDNSFiles.serversAsked(conf)
        guard resolvedOurs, LinuxDNSFiles.onlyLoopback(conf) else {
            let why = resolvedOurs
                ? "/etc/resolv.conf names \(servers.joined(separator: ", ")), not systemd-resolved"
                : "systemd-resolved is not running"
            // Pinning worked before (a plain resolv.conf came later): the drop-ins of ours go, so nothing of ours is left.
            let tookBack: Bool
            let failure: Error?
            do { tookBack = try takeBackDropIns(); failure = nil } catch { tookBack = true; failure = error }
            let loopbackOnly = servers.allSatisfy { $0 == "127.0.0.1" }
            if let failure, loopbackOnly { throw failure }
            if loopbackOnly {
                gap = "only the firewall is on: system DNS can't be pinned (\(why)); programs ask the resolver as long as /etc/resolv.conf says so"
                    + (tookBack ? "; took back the DNS drop-ins of corn-controld" : "")
                return false
            }
            let anchor = paths.names.anchor
            // The table goes also where systemd-resolved didn't come back up without the drop-ins: it would refuse
            // the servers it asks now. Both problems are reported.
            var firewall = ""
            if anchorPresent(anchor) {
                do { try unloadAnchor(anchor) } catch { firewall = "; the firewall is still up: \(error)" }
            }
            if let failure {
                throw ResolverFailure("DNS protection is off: system DNS can't be pinned (\(why)); \(failure)\(firewall)")
            }
            if !firewall.isEmpty { throw ResolverFailure("DNS protection is off: system DNS can't be pinned (\(why))\(firewall)") }
            let changed = tookBack ? "took back the DNS drop-ins of corn-controld" : "nothing about it was changed"
            throw ResolverFailure("DNS protection is off: system DNS can't be pinned (\(why)); \(changed), "
                                  + "and the firewall stays off, since it would cut off the DNS servers in use")
        }
        let nm = FileManager.default.fileExists(atPath: networkManagerDropIn.deletingLastPathComponent().path)
        for f in (nm ? [networkManagerDropIn] : []) + [resolvedDropIn] { try ensureOurs(f) }
        var changed = false
        if nm, try write(LinuxDNSFiles.networkManager, to: networkManagerDropIn) {
            changed = true
            reloadNetworkManager()
        }
        try makeReadableFolder(resolvedDropIn.deletingLastPathComponent())
        // Also when the file was there but resolved never read it (a restart that failed, or a daemon killed in
        // between), or resolved went down.
        if try write(LinuxDNSFiles.resolved, to: resolvedDropIn) || !resolvedActive || !resolvedUsesOnlyLocal() {
            changed = true
            try restartResolvedPinned()
        }
        if try clearLinks() { changed = true }
        if changed { run(Self.resolvectl, "flush-caches") }
        guard let server = servers.first, ask(server, .anyReply) else {
            throw ResolverFailure("system DNS doesn't answer (\(servers.first ?? "no server") in /etc/resolv.conf)")
        }
        return changed
    }

    func protectionGap() -> String? { gap }

    /// Removes the drop-ins the daemon wrote, and brings systemd-resolved back up without its own. One that doesn't
    /// come back up gets the drop-ins back and is started with them (the resolver still runs), and this throws, so
    /// taking down is tried again.
    func unpinDNS() throws {
        let nm = try removeOurs(networkManagerDropIn)
        if nm { reloadNetworkManager() }
        let resolvedActive = active(Self.resolved)
        if try removeOurs(resolvedDropIn) {
            guard bringBackResolved() else {
                if nm, (try? write(LinuxDNSFiles.networkManager, to: networkManagerDropIn)) != nil { reloadNetworkManager() }
                _ = try? write(LinuxDNSFiles.resolved, to: resolvedDropIn)
                run(Self.systemctl, "start", Self.resolved)
                throw ResolverFailure("systemd-resolved didn't come back up without the drop-in; put the drop-ins back")
            }
        } else if resolvedActive, resolvedUsesOnlyLocal() {
            // The file is gone but resolved still asks only 127.0.0.1 (a daemon killed in between); a restart costs
            // nothing where the user set that up himself.
            guard bringBackResolved() else { throw ResolverFailure("systemd-resolved didn't come back up after a restart") }
        }
        let up = active(Self.resolved)
        try giveBackLinks(resolvedUp: up)
        if up { run(Self.resolvectl, "flush-caches") }
    }

    /// Restarts systemd-resolved, and starts it once more if it isn't up after that; returns whether it is up.
    private func bringBackResolved() -> Bool {
        if run(Self.systemctl, "restart", Self.resolved).status == 0, active(Self.resolved) { return true }
        return run(Self.systemctl, "start", Self.resolved).status == 0 && active(Self.resolved)
    }

    func dnsPinned() -> Bool {
        [networkManagerDropIn, resolvedDropIn].contains { ours($0) } || FileManager.default.fileExists(atPath: clearedLinks.path)
    }

    // MARK: Links that take every domain

    /// The links whose DNS the daemon cleared while it pins system DNS, to give back when it lets go.
    var clearedLinks: URL { paths.directory.appendingPathComponent("cleared-links.json") }

    private func resolvectlOutput(_ what: String) -> String { run(Self.resolvectl, what).output }

    private func savedLinks() -> [LinkDNS] {
        (try? Data(contentsOf: clearedLinks)).flatMap { try? JSONDecoder().decode([LinkDNS].self, from: $0) } ?? []
    }

    /// Clears the DNS of links that take every domain (a VPN's, a kill switch's dummy link), which systemd-resolved
    /// would ask besides 127.0.0.1, and remembers what they had (also across a restart of the daemon). Links that are
    /// gone are forgotten. Returns whether any link was cleared.
    private func clearLinks() throws -> Bool {
        let dns = resolvectlOutput("dns")
        let found = ResolvectlLinks.everyDomain(dns: dns, domains: resolvectlOutput("domain"),
                                                defaultRoute: resolvectlOutput("default-route"))
        guard !found.isEmpty else { return false }
        let present = ResolvectlLinks.parse(dns)
        let kept = savedLinks().filter { s in present[s.index]?.name == s.name && !found.contains { $0.index == s.index } }
        try FileManager.default.createDirectory(at: clearedLinks.deletingLastPathComponent(), withIntermediateDirectories: true)
        try GuardedFile.write(try JSONEncoder().encode(kept + found), to: clearedLinks, flags: nil)
        for link in found {
            let r = run(Self.resolvectl, "revert", String(link.index))
            guard r.status == 0 else { throw ResolverFailure("resolvectl revert \(link.name): \(r.output)") }
        }
        return true
    }

    /// Gives the cleared links their DNS back where the same link is still there and nothing set its DNS again
    /// since (NetworkManager does for its own connections once its drop-in is gone), then forgets them. A link that
    /// went and came back (a VPN that reconnected) gets its DNS from whoever brings it up; with systemd-resolved
    /// down there is nothing to give back to, and they are only forgotten.
    private func giveBackLinks(resolvedUp: Bool = true) throws {
        guard FileManager.default.fileExists(atPath: clearedLinks.path) else { return }
        let present = resolvedUp ? ResolvectlLinks.parse(resolvectlOutput("dns")) : [:]
        for link in savedLinks() {
            guard let now = present[link.index], now.name == link.name, now.values.isEmpty else { continue }
            let index = String(link.index)
            _ = commands.run(Self.resolvectl, ["dns", index] + link.servers)
            _ = commands.run(Self.resolvectl, ["domain", index] + link.domains)
            if let route = link.defaultRoute { run(Self.resolvectl, "default-route", index, route ? "yes" : "no") }
        }
        try FileManager.default.removeItem(at: clearedLinks)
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
    /// daemon's UMask would leave it root only). An existing folder is left as it is.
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

    /// Restarts systemd-resolved with the drop-ins. One that doesn't come back up is started once more; if it still
    /// doesn't, the drop-ins are taken back and it is started without them, so the machine keeps the DNS it had, and
    /// this throws.
    /// A table of ours loaded earlier goes too: it would refuse the servers systemd-resolved asks again.
    private func restartResolvedPinned() throws {
        if bringBackResolved() { return }
        if (try? removeOurs(networkManagerDropIn)) == true { reloadNetworkManager() }
        _ = try? removeOurs(resolvedDropIn)
        let up = bringBackResolved()
        if up { try? giveBackLinks() }
        let without = up ? "started it without them" : "it doesn't start without them either"
        let anchor = paths.names.anchor
        var firewall = ""
        if anchorPresent(anchor) {
            do {
                try unloadAnchor(anchor)
                firewall = ", and took down the firewall"
            } catch {
                firewall = ", but the firewall is still up: \(error)"
            }
        }
        throw ResolverFailure("systemd-resolved didn't come back up with the drop-ins; took them back and \(without)\(firewall)")
    }

    /// Removes the drop-ins of ours where system DNS can't be pinned any more, and brings systemd-resolved back up
    /// without its own if it runs; returns whether there were any.
    private func takeBackDropIns() throws -> Bool {
        let nm = try removeOurs(networkManagerDropIn)
        if nm { reloadNetworkManager() }
        let resolved = try removeOurs(resolvedDropIn)
        if resolved, active(Self.resolved) {
            guard bringBackResolved() else { throw ResolverFailure("systemd-resolved didn't come back up without the drop-ins") }
        }
        if active(Self.resolved) { try giveBackLinks() }
        return nm || resolved
    }

    private func reloadNetworkManager() {
        if active(Self.networkManager) { run(Self.systemctl, "reload", Self.networkManager) }
    }

    // MARK: Firewall

    /// What `nft list table` shows: the table, its absence, or a failure that tells nothing about it.
    enum TableState: Equatable {
        case present(String)
        case absent
        case unknown(String)
    }

    func tableState(_ table: String) -> TableState {
        let r = run(Self.nft, "list", "table", "inet", table)
        if r.status == 0 { return .present(r.output) }
        return NFTable.saysAbsent(r.output) ? .absent : .unknown(r.output.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    func anchorLoaded(_ anchor: String) -> Bool {
        if case let .present(listing) = tableState(anchor) { return NFTable.isComplete(listing) }
        return false
    }

    /// True also when nft can't say (the table may be there): taking down then stays due.
    func anchorPresent(_ anchor: String) -> Bool { tableState(anchor) != .absent }

    func loadAnchor(_ anchor: String, rules: URL) throws {
        let check = run(Self.nft, "-c", "-f", rules.path)
        guard check.status == 0 else { throw ResolverFailure("nft rejected \(rules.path): \(check.output)") }
        let r = run(Self.nft, "-f", rules.path)
        guard r.status == 0 else { throw ResolverFailure("nft could not load the table inet \(anchor): \(r.output)") }
    }

    func unloadAnchor(_ anchor: String) throws {
        switch tableState(anchor) {
        case .absent: return
        case let .unknown(why): throw ResolverFailure("can't see whether the table inet \(anchor) is there: \(why)")
        case .present: break
        }
        let r = run(Self.nft, "delete", "table", "inet", anchor)
        guard tableState(anchor) == .absent else {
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

/// Asks a DNS server on port 53 over UDP, as `dig` would, without needing `dig`.
enum DNSServerProbe {
    /// A fresh name each time, so an answer the resolver cached doesn't count: only one from its upstream does.
    static var realName: String { "probe-\(UInt32.random(in: 0 ... .max)).example.com" }
    /// In an undelegated domain: dnscrypt-proxy answers it itself (`block_undelegated`), without an upstream.
    static let localName = "corn-control-probe.test"

    /// Whether the server at `server` (an IPv4 or IPv6 address) answers `question` within `timeout` seconds.
    static func answers(server: String, question: DNSQuestion, timeout: Int = 2) -> Bool {
        var storage = sockaddr_storage()
        let length: Int
        var v4 = in_addr(), v6 = in6_addr()
        if inet_pton(AF_INET, server, &v4) == 1 {
            var a = sockaddr_in()
            a.sin_family = sa_family_t(AF_INET)
            a.sin_port = in_port_t(53).bigEndian
            a.sin_addr = v4
            withUnsafeBytes(of: a) { src in withUnsafeMutableBytes(of: &storage) { $0.copyMemory(from: src) } }
            length = MemoryLayout<sockaddr_in>.size
        } else if inet_pton(AF_INET6, server, &v6) == 1 {
            var a = sockaddr_in6()
            a.sin6_family = sa_family_t(AF_INET6)
            a.sin6_port = in_port_t(53).bigEndian
            a.sin6_addr = v6
            withUnsafeBytes(of: a) { src in withUnsafeMutableBytes(of: &storage) { $0.copyMemory(from: src) } }
            length = MemoryLayout<sockaddr_in6>.size
        } else {
            return false
        }
        let fd = socket(Int32(storage.ss_family), Int32(SOCK_DGRAM.rawValue), 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var tv = timeval(tv_sec: timeout, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        let id = UInt16.random(in: 1 ... .max)
        let query = DNSQuery.packet(name: question == .resolves ? realName : localName, id: id)
        let sent = withUnsafePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(fd, query, query.count, 0, $0, socklen_t(length)) }
        }
        guard sent == query.count else { return false }
        var reply = [UInt8](repeating: 0, count: 1500)
        let n = recv(fd, &reply, reply.count, 0)
        guard n > 0 else { return false }
        let got = Array(reply.prefix(n))
        return question == .resolves ? DNSQuery.answered(got, id: id) : DNSQuery.replied(got, id: id)
    }
}
