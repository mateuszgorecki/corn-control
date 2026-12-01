import CornCore
import Foundation

/// The real system calls behind the resolver (root): launchctl, pfctl, networksetup, dig, chflags and the
/// dnscrypt-proxy download. Every call blocks, so it runs on the resolver guard's own queue.
final class SystemResolver: MigrationSystem, @unchecked Sendable {
    let flags: any FileFlags = SystemFileFlags()

    var isRoot: Bool { getuid() == 0 }

    func pause(_ seconds: TimeInterval) { Thread.sleep(forTimeInterval: seconds) }

    func warmUp(binary: URL, config: URL, port: Int, timeout: TimeInterval) throws -> TimeInterval {
        // Its output goes to a log beside the config, kept for a look when it fails.
        let log = config.deletingPathExtension().appendingPathExtension("log")
        guard FileManager.default.createFile(atPath: log.path, contents: nil) else { throw SystemError("can't create \(log.path)") }
        let out = try FileHandle(forWritingTo: log)
        defer { try? out.close() }
        let p = Process()
        p.executableURL = binary
        p.arguments = ["-config", config.path]
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = out
        p.standardError = out
        try p.run()
        defer {
            if p.isRunning {
                p.terminate()
                p.waitUntilExit()
            }
        }
        let tail = { String(((try? String(contentsOf: log, encoding: .utf8)) ?? "").suffix(400)) }
        let start = ProcessInfo.processInfo.systemUptime
        while ProcessInfo.processInfo.systemUptime - start < timeout {
            guard p.isRunning else { throw SystemError("dnscrypt-proxy stopped: \(tail())") }
            let dig = run("/usr/bin/dig", "+time=2", "+tries=1", "-p", "\(port)", "@127.0.0.1", "apple.com", "A").output
            if DNSProbe.answered(dig) { return ProcessInfo.processInfo.systemUptime - start }
            Thread.sleep(forTimeInterval: 0.5)
        }
        throw SystemError("no answer within \(Int(timeout)) s: \(tail())")
    }

    func reloadPreferences() {
        // cfprefsd caches preference files; once it's gone (launchd restarts it) the new policies are read.
        _ = run("/usr/bin/killall", "cfprefsd", errors: false)
    }

    func scriptInstall() -> String? {
        ScriptInstall.evidence(fileExists: { FileManager.default.fileExists(atPath: $0) },
                               labelLoaded: { run("/bin/launchctl", "print", "system/\($0)").status == 0 },
                               anchorPresent: { self.anchorPresent($0) })
    }

    func binaryVersion(_ binary: URL) -> String? {
        guard FileManager.default.isExecutableFile(atPath: binary.path) else { return nil }
        let r = run(binary.path, "-version")
        let v = r.output.trimmingCharacters(in: .whitespacesAndNewlines)
        return r.status == 0 && DnscryptRelease.isVersion(v) ? v : nil
    }

    func installBinary(_ binary: URL) throws -> String {
        try DnscryptRelease.install(to: binary, flags: flags)
    }

    func checkConfig(binary: URL, config: URL) throws {
        let r = run(binary.path, "-config", config.path, "-check")
        guard r.status == 0 else { throw SystemError("dnscrypt-proxy rejected its config: \(r.output)") }
    }

    func serviceLoaded(_ label: String) -> Bool {
        run("/bin/launchctl", "print", "system/\(label)").status == 0
    }

    func loadService(_ label: String, plist: URL) throws {
        // Only an explicitly disabled job needs enabling; otherwise no override is recorded in launchd.
        if LaunchdOverrides.isDisabled(label, in: run("/bin/launchctl", "print-disabled", "system").output) {
            _ = run("/bin/launchctl", "enable", "system/\(label)")
        }
        // A bootout of an earlier copy finishes asynchronously, so try for a few seconds.
        for _ in 0 ..< 10 {
            if run("/bin/launchctl", "bootstrap", "system", plist.path).status == 0 { return }
            Thread.sleep(forTimeInterval: 1)
        }
        throw SystemError("launchctl could not load \(label)")
    }

    func restartService(_ label: String) throws {
        let r = run("/bin/launchctl", "kickstart", "-k", "system/\(label)")
        guard r.status == 0 else { throw SystemError("launchctl kickstart \(label): \(r.output)") }
    }

    func reloadService(_ label: String) throws {
        let r = run("/bin/launchctl", "kill", "SIGHUP", "system/\(label)")
        guard r.status == 0 else { throw SystemError("launchctl kill SIGHUP \(label): \(r.output)") }
    }

    func unloadService(_ label: String) throws {
        let r = run("/bin/launchctl", "bootout", "system/\(label)")
        guard r.status == 0 || !serviceLoaded(label) else { throw SystemError("launchctl bootout \(label): \(r.output)") }
    }

    func resolverAnswers() -> Bool {
        // Any real reply counts, a blocked one too: the probe name may well be blocked by a filter or a block.
        DNSProbe.answered(run("/usr/bin/dig", "+time=2", "+tries=1", "@127.0.0.1", "apple.com", "A").output)
    }

    func pinDNS() throws -> Bool {
        var changed = false
        for service in NetworkServices.names(fromList: run("/usr/sbin/networksetup", "-listallnetworkservices").output) {
            let current = NetworkServices.servers(fromGetDNS: run("/usr/sbin/networksetup", "-getdnsservers", service).output)
            if current == ["127.0.0.1"] { continue }
            let r = run("/usr/sbin/networksetup", "-setdnsservers", service, "127.0.0.1")
            guard r.status == 0 else { throw SystemError("networksetup -setdnsservers \(service): \(r.output)") }
            changed = true
        }
        if changed { flushDNSCache() }
        return changed
    }

    func unpinDNS() throws {
        for service in NetworkServices.names(fromList: run("/usr/sbin/networksetup", "-listallnetworkservices").output) {
            let current = NetworkServices.servers(fromGetDNS: run("/usr/sbin/networksetup", "-getdnsservers", service).output)
            if current == ["127.0.0.1"] { _ = run("/usr/sbin/networksetup", "-setdnsservers", service, "Empty") }
        }
        flushDNSCache()
    }

    func anchorLoaded(_ anchor: String) -> Bool {
        PFAnchor.isReferenced(anchor, in: run("/sbin/pfctl", "-s", "rules", errors: false).output) && anchorHoldsRules(anchor)
    }

    func anchorPresent(_ anchor: String) -> Bool {
        PFAnchor.isReferenced(anchor, in: run("/sbin/pfctl", "-s", "rules", errors: false).output) || anchorHoldsRules(anchor)
    }

    private func anchorHoldsRules(_ anchor: String) -> Bool {
        !run("/sbin/pfctl", "-a", anchor, "-s", "rules", errors: false).output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func loadAnchor(_ anchor: String, rules: URL) throws {
        let check = run("/sbin/pfctl", "-q", "-n", "-a", anchor, "-f", rules.path)
        guard check.status == 0 else { throw SystemError("pf rejected \(rules.path): \(check.output)") }
        let main = try activeFilterRules()
        if !PFAnchor.isReferenced(anchor, in: main) {
            // Only the filter rules are reloaded, the active ones plus our reference, so anchors others
            // added at run time stay referenced and NAT, tables, options and dummynet stay as they are.
            try load(PFAnchor.addingReference(to: main, anchor: anchor), "pf rejected the main ruleset with our anchor")
        }
        let r = run("/sbin/pfctl", "-q", "-a", anchor, "-f", rules.path)
        guard r.status == 0 else { throw SystemError("could not load the pf anchor \(anchor): \(r.output)") }
    }

    func unloadAnchor(_ anchor: String) throws {
        // Our anchor's rules and tables, nothing global (no states, counters or options).
        for what in ["rules", "Tables"] {
            let r = run("/sbin/pfctl", "-q", "-a", anchor, "-F", what)
            guard r.status == 0 else { throw SystemError("could not flush the pf anchor \(anchor) (\(what)): \(r.output)") }
        }
        let main = try activeFilterRules()
        if PFAnchor.isReferenced(anchor, in: main) {
            try load(PFAnchor.removingReference(from: main, anchor: anchor), "pf rejected the main ruleset without our anchor")
        }
    }

    func pfEnabled() -> Bool {
        run("/sbin/pfctl", "-s", "info", errors: false).output.contains("Status: Enabled")
    }

    func enablePF() throws -> PFReference {
        let r = launch("/sbin/pfctl", ["-E"])
        guard pfEnabled() else { throw SystemError("could not enable pf: \(r.output)") }
        guard let token = PFAnchor.enableToken(fromOutput: r.output) else {
            throw SystemError("pfctl -E reported no enable token: \(r.output)")
        }
        // pf records the process that asked for the reference: that pfctl. What it lists wins.
        return pfReferences()?.first { $0.token == token } ?? PFReference(token: token, pid: r.pid, process: "pfctl")
    }

    func pfReferences() -> [PFReference]? {
        let r = run("/sbin/pfctl", "-s", "References", errors: false)
        guard r.status == 0 else { return nil }
        return PFReference.listed(in: r.output)
    }

    func bootTime() -> Int? {
        var boot = timeval()
        var size = MemoryLayout<timeval>.size
        guard sysctlbyname("kern.boottime", &boot, &size, nil, 0) == 0, boot.tv_sec > 0 else { return nil }
        return Int(boot.tv_sec)
    }

    func releasePF(token: String) throws {
        let r = run("/sbin/pfctl", "-X", token)
        guard r.status == 0 else { throw SystemError("pfctl -X \(token): \(r.output)") }
    }

    /// `pfctl -s rules`; throws when pf can't be read, so a load never starts from an empty guess.
    private func activeFilterRules() throws -> String {
        let r = run("/sbin/pfctl", "-s", "rules", errors: false)
        guard r.status == 0 else { throw SystemError("can't read pf's filter rules") }
        return r.output
    }

    private func load(_ load: PFLoad, _ what: String) throws {
        let r = run("/sbin/pfctl", load.arguments, input: load.ruleset)
        guard r.status == 0 else { throw SystemError("\(what): \(r.output)") }
    }

    private func flushDNSCache() {
        _ = run("/usr/bin/dscacheutil", "-flushcache")
        _ = run("/usr/bin/killall", "-HUP", "mDNSResponder")
    }
}

/// `chflags uchg` / `nouchg` through the system call.
struct SystemFileFlags: FileFlags {
    /// `UF_IMMUTABLE` from <sys/stat.h>.
    static let userImmutable: UInt32 = 0x0000_0002

    func setImmutable(_ url: URL, _ on: Bool) throws {
        var st = stat()
        guard lstat(url.path, &st) == 0 else {
            if errno == ENOENT { return }
            throw SystemError("can't stat \(url.path): \(String(cString: strerror(errno)))")
        }
        let flags = on ? st.st_flags | Self.userImmutable : st.st_flags & ~Self.userImmutable
        guard flags != st.st_flags else { return }
        guard chflags(url.path, flags) == 0 else {
            throw SystemError("can't \(on ? "set" : "clear") uchg on \(url.path): \(String(cString: strerror(errno)))")
        }
    }

    func isImmutable(_ url: URL) -> Bool {
        var st = stat()
        return lstat(url.path, &st) == 0 && st.st_flags & Self.userImmutable != 0
    }
}

struct SystemError: Error, CustomStringConvertible {
    var description: String
    init(_ d: String) { description = d }
}

/// Runs a program to completion; returns its exit status and its output (stdout, and stderr unless
/// `errors` is false).
@discardableResult
func run(_ path: String, _ args: String..., input: String? = nil, errors: Bool = true) -> (status: Int32, output: String) {
    run(path, args, input: input, errors: errors)
}

@discardableResult
func run(_ path: String, _ args: [String], input: String? = nil, errors: Bool = true) -> (status: Int32, output: String) {
    let r = launch(path, args, input: input, errors: errors)
    return (r.status, r.output)
}

/// `run`, also returning the process's pid (0 when it didn't start).
func launch(_ path: String, _ args: [String], input: String? = nil, errors: Bool = true) -> (status: Int32, output: String, pid: Int32) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = errors ? pipe : FileHandle.nullDevice
    let stdin = Pipe()
    p.standardInput = input == nil ? FileHandle.nullDevice : stdin
    do { try p.run() } catch { return (-1, "\(error)", 0) }
    if let input {
        stdin.fileHandleForWriting.write(Data(input.utf8))
        try? stdin.fileHandleForWriting.close()
    }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(decoding: data, as: UTF8.self), p.processIdentifier)
}

/// The dnscrypt-proxy binary from the official GitHub release: the latest version, its zip and minisign
/// signature, checked against the release key, the signed file name and the binary's own version.
enum DnscryptRelease {
    static let releases = "https://github.com/DNSCrypt/dnscrypt-proxy/releases"

    static func isVersion(_ s: String) -> Bool {
        s.range(of: #"^[0-9]+(\.[0-9]+)+$"#, options: .regularExpression) != nil
    }

    static var arch: String {
        #if arch(arm64)
            "arm64"
        #else
            "x86_64"
        #endif
    }

    static func install(to binary: URL, flags: any FileFlags) throws -> String {
        // The latest release redirects to its tag.
        guard let latest = fetch(URL(string: releases + "/latest")!).response?.url?.lastPathComponent, isVersion(latest) else {
            throw SystemError("could not find the latest dnscrypt-proxy release on GitHub")
        }
        let name = "dnscrypt-proxy-macos_\(arch)-\(latest).zip"
        let base = URL(string: "\(releases)/download/\(latest)/")!
        guard let zip = fetch(base.appendingPathComponent(name)).data else { throw SystemError("downloading \(name) failed") }
        guard let sig = fetch(base.appendingPathComponent(name + ".minisig")).data else {
            throw SystemError("downloading \(name).minisig failed")
        }
        let comment = try Minisign.verify(zip, signature: String(decoding: sig, as: UTF8.self), publicKey: Minisign.dnscryptReleaseKey)
        guard DnscryptReleaseCheck.signedFile(comment) == name else {
            throw SystemError("the signature is for another file (\(comment))")
        }

        let work = FileManager.default.temporaryDirectory.appendingPathComponent("corn-controld-dnscrypt-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: work) }
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let zipURL = work.appendingPathComponent(name)
        try zip.write(to: zipURL)
        let unpacked = work.appendingPathComponent("unpacked")
        let r = run("/usr/bin/ditto", "-x", "-k", zipURL.path, unpacked.path)
        guard r.status == 0 else { throw SystemError("can't unpack \(name): \(r.output)") }
        guard let found = FileManager.default.enumerator(at: unpacked, includingPropertiesForKeys: nil)?
            .compactMap({ $0 as? URL }).first(where: { $0.lastPathComponent == "dnscrypt-proxy" })
        else { throw SystemError("\(name) has no dnscrypt-proxy binary") }
        let version = run(found.path, "-version").output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard version == latest else { throw SystemError("the downloaded dnscrypt-proxy reports \(version), not \(latest)") }

        try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o755])
        let staged = binary.deletingLastPathComponent().appendingPathComponent(".dnscrypt-proxy.new")
        try? FileManager.default.removeItem(at: staged)
        try FileManager.default.copyItem(at: found, to: staged)
        guard chown(staged.path, 0, 0) == 0, chmod(staged.path, 0o755) == 0 else {
            throw SystemError("can't make \(staged.path) root-owned: \(String(cString: strerror(errno)))")
        }
        try flags.setImmutable(binary, false)
        guard rename(staged.path, binary.path) == 0 else {
            throw SystemError("can't install \(binary.path): \(String(cString: strerror(errno)))")
        }
        try flags.setImmutable(binary, true)
        return latest
    }

    /// A blocking GET (HEAD-free: the redirect target is all `latest` needs).
    static func fetch(_ url: URL) -> (data: Data?, response: URLResponse?) {
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var out: (Data?, URLResponse?) = (nil, nil)
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        request.setValue("corn-controld", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: request) { data, response, _ in
            if let http = response as? HTTPURLResponse, (200 ..< 300).contains(http.statusCode) { out = (data, response) }
            done.signal()
        }.resume()
        done.wait()
        return out
    }
}
