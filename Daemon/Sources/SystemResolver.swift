import CornCore
import Foundation

/// The real system calls behind the resolver (root): launchctl, pfctl, networksetup, dig, chflags and the
/// dnscrypt-proxy download. Every call blocks, so it runs on the resolver guard's own queue.
final class SystemResolver: ResolverSystem, @unchecked Sendable {
    let flags: any FileFlags = SystemFileFlags()

    func scriptInstall() -> String? {
        ScriptInstall.evidence(fileExists: { FileManager.default.fileExists(atPath: $0) },
                               labelLoaded: { run("/bin/launchctl", "print", "system/\($0)").status == 0 })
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
        let main = run("/sbin/pfctl", "-s", "rules").output
        guard PFAnchor.isReferenced(anchor, in: main) else { return false }
        guard !run("/sbin/pfctl", "-a", anchor, "-s", "rules").output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        return run("/sbin/pfctl", "-s", "info").output.contains("Status: Enabled")
    }

    func loadAnchor(_ anchor: String, rules: URL) throws {
        let check = run("/sbin/pfctl", "-q", "-n", "-a", anchor, "-f", rules.path)
        guard check.status == 0 else { throw SystemError("pf rejected \(rules.path): \(check.output)") }
        let main = run("/sbin/pfctl", "-s", "rules", errors: false)
        guard main.status == 0 else { throw SystemError("can't read pf's filter rules") }
        if !PFAnchor.isReferenced(anchor, in: main.output) {
            // The active filter rules (or /etc/pf.conf when nothing is loaded) with our anchor appended, so
            // anchors others added at runtime stay referenced and NAT, tables and options stay as they are.
            let nat = run("/sbin/pfctl", "-s", "nat", errors: false)
            guard nat.status == 0 else { throw SystemError("can't read pf's NAT rules") }
            let load = PFAnchor.mainLoad(rules: main.output, nat: nat.output,
                                         pfConf: (try? String(contentsOfFile: "/etc/pf.conf", encoding: .utf8)) ?? "",
                                         appending: anchor)
            let r = run("/sbin/pfctl", load.arguments, input: load.ruleset)
            guard r.status == 0 else { throw SystemError("pf rejected the main ruleset with our anchor: \(r.output)") }
        }
        let r = run("/sbin/pfctl", "-q", "-a", anchor, "-f", rules.path)
        guard r.status == 0 else { throw SystemError("could not load the pf anchor \(anchor): \(r.output)") }
        if !run("/sbin/pfctl", "-s", "info").output.contains("Status: Enabled") {
            _ = run("/sbin/pfctl", "-E")
            guard run("/sbin/pfctl", "-s", "info").output.contains("Status: Enabled") else { throw SystemError("could not enable pf") }
        }
    }

    func unloadAnchor(_ anchor: String) throws {
        let r = run("/sbin/pfctl", "-q", "-a", anchor, "-F", "all")
        guard r.status == 0 else { throw SystemError("could not flush the pf anchor \(anchor): \(r.output)") }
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
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = errors ? pipe : FileHandle.nullDevice
    let stdin = Pipe()
    p.standardInput = input == nil ? FileHandle.nullDevice : stdin
    do { try p.run() } catch { return (-1, "\(error)") }
    if let input {
        stdin.fileHandleForWriting.write(Data(input.utf8))
        try? stdin.fileHandleForWriting.close()
    }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(decoding: data, as: UTF8.self))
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
