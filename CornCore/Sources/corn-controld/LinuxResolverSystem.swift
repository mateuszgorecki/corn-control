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
    /// Time since boot, sleep included; tests use a fake.
    let uptime: () -> TimeInterval
    /// The network links as they are now (`NetworkLinks.now`); tests use a fake.
    let networkLinks: () -> String
    /// Where its log lines go; tests read them.
    var log: (String) -> Void = { say($0) }
    /// Why the last `pinDNS` left something undone although the firewall may load (`protectionGap`).
    private var gap: String?
    /// The last time the upstream answered a fresh name, and the links then; `nil` when the next pass must ask.
    private var upstreamAnswered: (at: TimeInterval, links: String)?
    /// While all is well the upstream is asked a fresh name only this often.
    static let upstreamInterval: TimeInterval = 5 * 60
    /// Takings down in a row that couldn't give every cleared link its DNS back.
    private var giveBackFailures = 0
    /// After this many the links left are forgotten, so an uninstall can't hang on them.
    static let giveUpGivingBackAfter = 3
    /// When a failed giving back was last logged while DNS protection waits (`takeBackDropIns` runs at every pass).
    private var giveBackLogged: TimeInterval?
    /// A link that never takes its DNS back is logged there only this often.
    static let giveBackLogInterval: TimeInterval = 5 * 60

    static let systemctl = "/usr/bin/systemctl"
    static let nft = "/usr/bin/nft"
    static let ss = "/usr/bin/ss"
    static let resolvectl = "/usr/bin/resolvectl"
    static let resolved = "systemd-resolved.service"
    static let networkManager = "NetworkManager.service"

    init(paths: ResolverPaths, root: URL = URL(fileURLWithPath: "/"), commands: any Commands = ProcessCommands(),
         uptime: @escaping () -> TimeInterval = NetworkLinks.uptime, networkLinks: @escaping () -> String = NetworkLinks.now,
         ask: @escaping (String, DNSQuestion) -> Bool = { DNSServerProbe.answers(server: $0, question: $1) }) {
        self.paths = paths
        self.root = root
        self.commands = commands
        self.uptime = uptime
        self.networkLinks = networkLinks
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
        upstreamAnswered = nil
        run(Self.systemctl, "reset-failed", label)
        let r = run(Self.systemctl, "start", label)
        guard r.status == 0 else { throw ResolverFailure("systemctl start \(label): \(r.output)") }
    }

    func restartService(_ label: String) throws {
        upstreamAnswered = nil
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

    /// Whether the resolver answers and reaches its upstream. Every question about the upstream is a fresh name that
    /// leaves the machine, so it is asked only on the first pass, after a failure or a (re)start of the resolver, when
    /// the network links changed, and otherwise every `upstreamInterval`; in between a name the resolver answers
    /// itself shows it is up.
    func resolverAnswers() -> Bool {
        let links = networkLinks(), now = uptime()
        if let last = upstreamAnswered, last.links == links, now - last.at < Self.upstreamInterval {
            if ask("127.0.0.1", .anyReply) { return true }
            upstreamAnswered = nil
            return false
        }
        let answered = ask("127.0.0.1", .resolves)
        upstreamAnswered = answered ? (now, links) : nil
        return answered
    }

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
        if clearLinks() { changed = true }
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
        // What can't be given back leaves the file there, so taking down stays due (`dnsPinned`) and the next pass tries
        // again, but not forever: an uninstall must end.
        let failures = tryGivingBackLinks()
        if failures.isEmpty {
            giveBackFailures = 0
        } else {
            giveBackFailures += 1
            let last = giveBackFailures >= Self.giveUpGivingBackAfter
            log("can't give links their DNS back (\(failures.joined(separator: "; "))); "
                + (last ? "gave up: reconnect the VPN to get its DNS back" : "trying again"))
            if last {
                try FileManager.default.removeItem(at: clearedLinks)
                giveBackFailures = 0
            }
        }
        if active(Self.resolved) { run(Self.resolvectl, "flush-caches") }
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
    /// gone are forgotten. Every link is tried; one that can't be cleared stops neither the others nor the firewall,
    /// is reported (`protectionGap`) and tried again at the next pass. Returns whether any link was cleared.
    private func clearLinks() -> Bool {
        giveBackFailures = 0
        let dns = resolvectlOutput("dns")
        let found = ResolvectlLinks.everyDomain(dns: dns, domains: resolvectlOutput("domain"),
                                                defaultRoute: resolvectlOutput("default-route"))
        guard !found.isEmpty else { return false }
        let present = ResolvectlLinks.parse(dns)
        let kept = savedLinks().filter { s in present[s.index]?.name == s.name && !found.contains { $0.index == s.index } }
        do {
            try saveLinks(kept + found)
        } catch {
            // Not remembered, not cleared: they would never get their DNS back.
            gap = Self.cantClear(found.map(\.name), "can't write \(clearedLinks.path): \(error)")
            return false
        }
        var failed: [(link: LinkDNS, why: String)] = []
        for link in found {
            let r = run(Self.resolvectl, "revert", String(link.index))
            if r.status != 0 { failed.append((link, r.output.trimmingCharacters(in: .whitespacesAndNewlines))) }
        }
        let cleared = failed.count < found.count
        // A link that went in the meantime has nothing left to clear.
        if !failed.isEmpty, let now = presentLinks() { failed.removeAll { now[$0.link.index]?.name != $0.link.name } }
        if !failed.isEmpty {
            gap = Self.cantClear(failed.map(\.link.name), failed.map { "resolvectl revert \($0.link.name): \($0.why)" }.joined(separator: "; "))
        }
        return cleared
    }

    private static func cantClear(_ names: [String], _ why: String) -> String {
        "can't clear the DNS servers of \(names.joined(separator: ", ")), so systemd-resolved still asks them besides the "
            + "resolver (the firewall refuses them on ports 53 and 853); trying again (\(why))"
    }

    private func saveLinks(_ links: [LinkDNS]) throws {
        try FileManager.default.createDirectory(at: clearedLinks.deletingLastPathComponent(), withIntermediateDirectories: true)
        try GuardedFile.write(try JSONEncoder().encode(links), to: clearedLinks, flags: nil)
    }

    /// systemd-resolved's links and their own servers, or `nil` when it can't be asked.
    private func presentLinks() -> [Int: (name: String, values: [String])]? {
        let r = run(Self.resolvectl, "dns")
        return r.status == 0 ? ResolvectlLinks.parse(r.output) : nil
    }

    /// Gives the cleared links their DNS back. A link is forgotten once it has everything back, is gone (a VPN that
    /// reconnected has a new link, which gets its DNS from whoever brings it up), or was set by someone else since
    /// (NetworkManager does for its own connections once its drop-in is gone). A link with a step that failed, or whose
    /// giving back was cut short, stays in the file for the next try, here or in the next daemon. Returns the links
    /// left, each with why.
    private func giveBackLinks() throws -> [String] {
        guard FileManager.default.fileExists(atPath: clearedLinks.path) else { return [] }
        let saved = savedLinks()
        var left: [LinkDNS] = [], why: [String] = []
        // Checked first: asking a systemd-resolved that was stopped may start it (D-Bus activation).
        if !active(Self.resolved) {
            left = saved
            why = saved.map { "\($0.name): systemd-resolved is not running" }
        } else if let present = presentLinks(), case let domains = run(Self.resolvectl, "domain"), domains.status == 0,
                  case let routes = run(Self.resolvectl, "default-route"), routes.status == 0 {
            let domainsNow = ResolvectlLinks.parse(domains.output), routesNow = ResolvectlLinks.parse(routes.output)
            for link in saved {
                guard let now = present[link.index], now.name == link.name else { continue }
                let steps = Self.stepsBack(link, servers: now.values, domains: domainsNow[link.index]?.values ?? [],
                                           defaultRoute: routesNow[link.index]?.values.first)
                for step in steps {
                    let r = commands.run(Self.resolvectl, step)
                    guard r.status != 0 else { continue }
                    if let now = presentLinks(), now[link.index]?.name != link.name { break }
                    left.append(link)
                    why.append("resolvectl \(step[0]) \(link.name): \(r.output.trimmingCharacters(in: .whitespacesAndNewlines))")
                    break
                }
            }
        } else {
            left = saved
            why = saved.map { "\($0.name): systemd-resolved can't be asked" }
        }
        if left.isEmpty {
            try FileManager.default.removeItem(at: clearedLinks)
        } else {
            try saveLinks(left)
        }
        return why
    }

    /// `giveBackLinks`, with a list of links that can't be read or saved as one more reason, so it counts as a failed
    /// try too and an uninstall ends.
    private func tryGivingBackLinks() -> [String] {
        do { return try giveBackLinks() } catch { return ["\(clearedLinks.path): \(error)"] }
    }

    /// The `resolvectl` commands that bring `link` from what it has now to what it had: none where it has everything,
    /// or anything we wouldn't have left there (then someone else set it). Our own steps go servers, domains, default
    /// route, so ours cut short leave the first ones done and the rest empty.
    static func stepsBack(_ link: LinkDNS, servers: [String], domains: [String], defaultRoute: String?) -> [[String]] {
        let index = String(link.index)
        let serversBack = Set(servers) == Set(link.servers), domainsBack = Set(domains) == Set(link.domains)
        guard servers.isEmpty || serversBack, domains.isEmpty || domainsBack else { return [] }
        var steps: [[String]] = []
        if !serversBack { steps.append(["dns", index] + link.servers) }
        if !domainsBack { steps.append(["domain", index] + link.domains) }
        if let route = link.defaultRoute, !steps.isEmpty || defaultRoute != (route ? "yes" : "no") {
            steps.append(["default-route", index, route ? "yes" : "no"])
        }
        return steps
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
        let data = Data(contents.utf8)
        if (try? Data(contentsOf: url)) == data { return false }
        try UnfinishedFiles(store: paths.directory.deletingLastPathComponent()).replace(url, with: data, mode: 0o644)
        return true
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
        if up { _ = try? giveBackLinks() }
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
        if active(Self.resolved) {
            let failures = tryGivingBackLinks(), now = uptime()
            if failures.isEmpty {
                giveBackLogged = nil
            } else if giveBackLogged.map({ now - $0 >= Self.giveBackLogInterval }) ?? true {
                giveBackLogged = now
                log("can't give links their DNS back yet (\(failures.joined(separator: "; "))); trying again")
            }
        }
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

/// The machine's network links, to notice a VPN, a kill switch or another network between two passes.
enum NetworkLinks {
    /// Every interface with its index, whether it is up and running, and its addresses, in a fixed order. The same
    /// text means the same links.
    static func now() -> String {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return "" }
        defer { freeifaddrs(first) }
        var lines: Set<String> = []
        var next = first
        while let entry = next?.pointee {
            next = entry.ifa_next
            let up = entry.ifa_flags & UInt32(IFF_UP | IFF_RUNNING)
            var line = "\(String(cString: entry.ifa_name)) \(if_nametoindex(entry.ifa_name)) \(up)"
            if let address = entry.ifa_addr, [AF_INET, AF_INET6].contains(Int32(address.pointee.sa_family)) {
                let length = address.pointee.sa_family == sa_family_t(AF_INET) ? MemoryLayout<sockaddr_in>.size : MemoryLayout<sockaddr_in6>.size
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(address, socklen_t(length), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                    line += " " + String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
                }
            }
            lines.insert(line)
        }
        return lines.sorted().joined(separator: "\n")
    }

    /// Seconds since boot, sleep included, so a machine that wakes up asks its upstream again.
    static func uptime() -> TimeInterval {
        var t = timespec()
        clock_gettime(CLOCK_BOOTTIME, &t)
        return TimeInterval(t.tv_sec) + TimeInterval(t.tv_nsec) / 1e9
    }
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
