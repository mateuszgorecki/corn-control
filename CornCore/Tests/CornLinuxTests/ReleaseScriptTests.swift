import CornCore
@testable import corn_controld
import Foundation
import Testing

/// `Linux/corn-control-release.sh` takes down what the daemon set up without the daemon, so it repeats what
/// `LinuxResolverSystem` and `PolicyGuard` write. Here those write it, under a temporary root, and the script (with
/// stand-ins for systemctl, nft and resolvectl first in PATH) must bring everything back.
@Suite struct ReleaseScriptTests {
    static let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Linux/corn-control-release.sh")

    struct World {
        let linux: LinuxWorld
        let policies: PolicyGuard
        let resolver: ResolverGuard
        var root: URL { linux.dir.appendingPathComponent("root") }
        var tools: URL { linux.dir.appendingPathComponent("tools") }
        var state: URL { linux.dir.appendingPathComponent("state") }
        var store: URL { root.appendingPathComponent("var/lib/corn-control") }
        var usersPolicies: URL { root.appendingPathComponent("etc/firefox/policies/policies.json") }
        var proxy: URL { root.appendingPathComponent("usr/bin/dnscrypt-proxy") }
        static let users = "{\"policies\": {\"DisableTelemetry\": true}}\n"

        init() throws {
            linux = try LinuxWorld(store: "root/var/lib/corn-control")
            let root = linux.dir.appendingPathComponent("root")
            let users = root.appendingPathComponent("etc/firefox/policies/policies.json")
            try FileManager.default.createDirectory(at: users.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Self.users.write(to: users, atomically: true, encoding: .utf8)
            #expect(chmod(users.path, 0o640) == 0)
            policies = PolicyGuard(paths: PolicyPaths(store: linux.dir.appendingPathComponent("root/var/lib/corn-control"), fileExtension: "json"),
                                   files: BrowserPolicies.linux(root: root),
                                   system: LinuxPolicySystem(root: root, commands: FakeSystemd()) { _ in true })
            resolver = linux.newGuard()
            linux.host.links[5] = FakeHost.vpnLink
            linux.host.links[6] = (name: "tun-a.b", servers: ["10.98.0.1"], domains: ["~.", "corp.example"], route: false)
            for folder in [tools, state, proxy.deletingLastPathComponent()] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            }
            try tool("nft", """
                case "$1" in
                  list) [ -e "$state/table" ] ;;
                  delete) rm "$state/table" ;;
                esac
                """)
            try tool("systemctl", """
                case "$1" in
                  is-active) unit=${!#}; if [ -e "$state/$unit" ]; then echo active; else echo inactive; exit 3; fi ;;
                  stop) rm -f "$state/${!#}" ;;
                  start | restart) touch "$state/${!#}" ;;
                  show) cat "$state/show" ;;
                esac
                """)
            // `resolvectl WHAT` prints every link's line; `resolvectl WHAT INDEX VALUE...` sets one.
            try tool("resolvectl", """
                what=$1; index=${2:-}
                [ "$what" != flush-caches ] || exit 0
                if [ -n "$index" ]; then
                  if [ -e "$state/fails-$index" ]; then exit 1; fi
                  shift 2; echo "$*" >"$state/$what.$index"; exit
                fi
                if grep -qs '^DNS=127' "$root/etc/systemd/resolved.conf.d/zz-corn-control.conf"; then global=127.0.0.1; else global=10.0.2.3; fi
                if [ "$what" = dns ]; then echo "Global: $global"; fi
                while read -r index name; do echo "Link $index ($name): $(cat "$state/$what.$index")"; done <"$state/links"
                """)
        }

        func tool(_ name: String, _ body: String) throws {
            try program(tools.appendingPathComponent(name), "state='\(state.path)'; root='\(root.path)'\necho \"\(name) $*\" >>\"$state/log\"\n\(body)")
        }

        /// A bash script at `file` that can be run at once (`ExecutableCopy` says why it is copied there).
        func program(_ file: URL, _ body: String) throws {
            let source = linux.dir.appendingPathComponent("source")
            try "#!/bin/bash\n\(body)\n".write(to: source, atomically: true, encoding: .utf8)
            try ExecutableCopy.make(from: source.path, to: file)
        }

        /// The daemon at work: DNS pinned, the links cleared, the policies written; then the stand-ins get the
        /// system's state from the fake host.
        func protect() throws {
            resolver.reconcile(settings: linux.settings, at: Date(timeIntervalSince1970: 1_800_000_000))
            policies.reconcile(protection: true)
            #expect(resolver.state == .running && policies.state == .applied)
            #expect(linux.system.dnsPinned() && linux.host.links[5]!.servers.isEmpty)
            #expect(try String(contentsOf: usersPolicies, encoding: .utf8) != Self.users)
            try "{}".write(to: store.appendingPathComponent("state.json"), atomically: true, encoding: .utf8)
            try "".write(to: state.appendingPathComponent("table"), atomically: true, encoding: .utf8)
            for unit in linux.host.active { try "".write(to: state.appendingPathComponent(unit), atomically: true, encoding: .utf8) }
            var names = ""
            for (index, link) in linux.host.links.sorted(by: { $0.key < $1.key }) {
                names += "\(index) \(link.name)\n"
                try set(index, link)
            }
            try names.write(to: state.appendingPathComponent("links"), atomically: true, encoding: .utf8)
        }

        func set(_ index: Int, _ link: (name: String, servers: [String], domains: [String], route: Bool)) throws {
            for (what, value) in [("dns", link.servers.joined(separator: " ")), ("domain", link.domains.joined(separator: " ")),
                                  ("default-route", link.route ? "yes" : "no")] {
                try (value + "\n").write(to: state.appendingPathComponent("\(what).\(index)"), atomically: true, encoding: .utf8)
            }
        }

        func link(_ index: Int) -> [String] {
            ["dns", "domain", "default-route"].map {
                ((try? String(contentsOf: state.appendingPathComponent("\($0).\(index)"), encoding: .utf8)) ?? "?")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        var log: String { (try? String(contentsOf: state.appendingPathComponent("log"), encoding: .utf8)) ?? "" }
        var tableThere: Bool { FileManager.default.fileExists(atPath: state.appendingPathComponent("table").path) }

        func release(_ what: String) throws -> (status: Int32, output: String) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/bash")
            p.arguments = [ReleaseScriptTests.script.path, what]
            p.environment = ["CORN_RELEASE_ROOT": root.path, "PATH": "\(tools.path):/usr/bin:/bin"]
            let output = linux.dir.appendingPathComponent("output")
            #expect(FileManager.default.createFile(atPath: output.path, contents: nil))
            let handle = try FileHandle(forWritingTo: output)
            p.standardOutput = handle
            p.standardError = handle
            try p.run()
            p.waitUntilExit()
            return (p.terminationStatus, (try? String(contentsOf: output, encoding: .utf8)) ?? "")
        }

        /// Every path under `/etc` with its mode and contents.
        func etc() throws -> [String] {
            let etc = root.appendingPathComponent("etc")
            return try FileManager.default.subpathsOfDirectory(atPath: etc.path).sorted().map { path in
                let attributes = try FileManager.default.attributesOfItem(atPath: etc.appendingPathComponent(path).path)
                let contents = (try? String(contentsOf: etc.appendingPathComponent(path), encoding: .utf8)) ?? "-"
                return "\(path) \(attributes[.posixPermissions] ?? 0) \(contents)"
            }
        }
    }

    @Test func aRemovalBringsBackEverythingTheDaemonChanged() throws {
        let w = try World()
        defer { w.linux.remove() }
        let before = try w.etc()
        try w.protect()
        let (status, output) = try w.release("all")
        #expect(status == 0, "\(output)")
        #expect(try w.etc() == before)
        #expect(!w.tableThere)
        #expect(w.link(5) == ["10.99.0.1 fd99::1", "~.", "yes"])
        #expect(w.link(6) == ["10.98.0.1", "~. corp.example", "no"])
        #expect(!FileManager.default.fileExists(atPath: w.state.appendingPathComponent(ResolverNames.linux.label).path))
        // What stays: the configuration, and nothing that would make the next daemon take something down.
        #expect(FileManager.default.fileExists(atPath: w.store.appendingPathComponent("state.json").path))
        #expect(!w.linux.system.dnsPinned())
        #expect(!FileManager.default.fileExists(atPath: w.store.appendingPathComponent("policies").path))
        // Once more changes nothing.
        #expect(try w.release("all").status == 0)
        #expect(try w.etc() == before)
    }

    @Test func aLinkSetBySomeoneElseOrGoneIsLeftAloneAndOneThatFailsIsSaid() throws {
        let w = try World()
        defer { w.linux.remove() }
        try w.protect()
        try w.set(5, (name: "wgvpn", servers: ["10.99.0.7"], domains: [], route: false))
        try "2 eth0\n5 wgvpn\n6 usb0\n".write(to: w.state.appendingPathComponent("links"), atomically: true, encoding: .utf8)
        #expect(try w.release("dns").status == 0)
        #expect(w.link(5) == ["10.99.0.7", "", "no"] && w.link(6) == ["", "", "no"])

        let failing = try World()
        defer { failing.linux.remove() }
        try failing.protect()
        try "".write(to: failing.state.appendingPathComponent("fails-5"), atomically: true, encoding: .utf8)
        let (status, output) = try failing.release("dns")
        #expect(status != 0 && output.contains("can't give wgvpn its DNS back: reconnect it"))
        #expect(failing.link(6) == ["10.98.0.1", "~. corp.example", "no"], "the other link has its DNS back")
        #expect(!failing.linux.system.dnsPinned())
    }

    @Test func filesOfOthersStay() throws {
        let w = try World()
        defer { w.linux.remove() }
        let folder = w.linux.system.resolvedDropIn.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "[Resolve]\nDNS=192.0.2.1\n".write(to: w.linux.system.resolvedDropIn, atomically: true, encoding: .utf8)
        try "[main]\n".write(to: w.linux.system.networkManagerDropIn, atomically: true, encoding: .utf8)
        try "2 eth0\n".write(to: w.state.appendingPathComponent("links"), atomically: true, encoding: .utf8)
        let before = try w.etc()
        #expect(try w.release("all").status == 0)
        #expect(try w.etc() == before)
        #expect(!w.log.contains("restart") && !w.log.contains("reload"))
    }

    @Test func thePinGoesWithoutDnscryptProxyAndStaysWithIt() throws {
        let w = try World()
        defer { w.linux.remove() }
        try w.protect()
        try w.program(w.proxy, "")
        #expect(try w.release("no-resolver").status == 0)
        #expect(w.linux.system.dnsPinned() && w.tableThere)
        try FileManager.default.removeItem(at: w.proxy)
        #expect(try w.release("no-resolver").status == 0)
        #expect(!w.linux.system.dnsPinned() && !w.tableThere)
        #expect(FileManager.default.fileExists(atPath: w.store.appendingPathComponent("policies").path), "only DNS is given back")
    }

    @Test func atBootADaemonThatRunsKeepsThePin() throws {
        let w = try World()
        defer { w.linux.remove() }
        try w.protect()
        try w.program(w.proxy, "")
        try "ActiveState=active\nExecMainStartTimestampMonotonic=1\n"
            .write(to: w.state.appendingPathComponent("show"), atomically: true, encoding: .utf8)
        #expect(try w.release("boot").status == 0)
        #expect(w.linux.system.dnsPinned() && w.tableThere)
    }
}
