import CornCore
@testable import corn_controld
import Foundation
import Testing

/// `Linux/corn-control-release.sh` takes down what the daemon set up without the daemon, so it repeats what
/// `LinuxResolverSystem` and `PolicyGuard` write. Here those write it, under a temporary root, and the script (with
/// stand-ins for systemctl, nft and resolvectl first in PATH) must bring everything back.
@Suite(.enabled(if: getuid() != 0, "the script takes no test folder from root")) struct ReleaseScriptTests {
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
        var clearedLinks: URL { linux.system.clearedLinks }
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
            for folder in [tools, state, proxy.deletingLastPathComponent(), clockFile.deletingLastPathComponent()] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            }
            // The script's clock: only its own waiting moves it on, so a wait takes no time here.
            try "Timer List Version: v0.10\nnow at \(Self.startUptime)000000000 nsecs\n".write(to: clockFile, atomically: true, encoding: .utf8)
            try tool("sleep", """
                read -r _ _ now _ < <(grep '^now at' "$root/proc/timer_list"); wait=${1%.*}
                printf 'Timer List Version: v0.10\nnow at %s nsecs\n' "$((now + ${wait:-0} * 1000000000))" >"$root/proc/timer_list"
                """)
            // The question to 127.0.0.1:53 goes to the test, not to this computer's resolver.
            try tool("timeout", """
                if [[ "$*" != */dev/udp/* ]]; then exec /usr/bin/timeout "$@"; fi
                if [ -e "$state/answers" ]; then printf CC; else exit 1; fi
                """)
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
                  show)
                    read -r _ _ now _ < <(grep '^now at' "$root/proc/timer_list"); from=$(cat "$state/daemon-from" 2>/dev/null)
                    if [ -n "$from" ] && [ $((now / 1000000000)) -ge "$from" ]; then echo ActiveState=active; else echo ActiveState=inactive; fi
                    echo "ExecMainStartTimestampMonotonic=$((${from:-0} * 1000000))" ;;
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

        static let startUptime = 1000
        /// The clock that stands still while the computer sleeps.
        var clockFile: URL { root.appendingPathComponent("proc/timer_list") }
        /// Seconds the script has waited.
        func waited() throws -> Int {
            let text = try String(contentsOf: clockFile, encoding: .utf8)
            return try #require(text.split(separator: " ").compactMap { Int($0) }.first) / 1_000_000_000 - Self.startUptime
        }

        /// The daemon runs from `seconds` after the script starts (before it, if negative).
        func daemonRuns(from seconds: Int) throws {
            try "\(Self.startUptime + seconds)".write(to: state.appendingPathComponent("daemon-from"), atomically: true, encoding: .utf8)
        }

        /// Whether DNS is still sent to 127.0.0.1, whatever links wait for theirs.
        var dropInsThere: Bool {
            [linux.system.resolvedDropIn, linux.system.networkManagerDropIn].contains { FileManager.default.fileExists(atPath: $0.path) }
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
        // Empty and not the daemon's: it stays.
        try FileManager.default.createDirectory(at: w.linux.system.resolvedDropIn.deletingLastPathComponent(), withIntermediateDirectories: true)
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
        #expect(!failing.dropInsThere && !failing.tableThere)
        // Only that link is remembered, and the next run gives it its DNS.
        #expect(try JSONDecoder().decode([LinkDNS].self, from: Data(contentsOf: failing.clearedLinks)).map(\.name) == ["wgvpn"])
        try FileManager.default.removeItem(at: failing.state.appendingPathComponent("fails-5"))
        #expect(try failing.release("dns").status == 0)
        #expect(failing.link(5) == ["10.99.0.1 fd99::1", "~.", "yes"])
        #expect(!failing.linux.system.dnsPinned())
    }

    /// Names the kernel takes (at most 15 bytes, no space, slash or colon), with what JSON, bash and patterns treat
    /// specially.
    @Test func linksWithAnyNameTheKernelAllowsGetTheirDNSBack() throws {
        let names = ["wg{vpn", "wg}vpn", "a\"b\\c\\", "],{\"x\":[", "$(id)`*?'", "a)b(c", "wg-\u{17C}\u{F3}\u{142}", "wg\u{1F980}", "\u{1}a\u{1B}\u{7F}", "\\u0041", "-n"]
        let w = try World()
        defer { w.linux.remove() }
        for (i, name) in names.enumerated() {
            w.linux.host.links[10 + i] = (name: name, servers: ["10.90.0.\(i)", "fd90::\(i)%\(i)#dns.example"], domains: ["~.", "x\(i).example"], route: i % 2 == 0)
        }
        try w.protect()
        #expect(w.link(10) == ["", "", "no"])
        let (status, output) = try w.release("dns")
        #expect(status == 0, "\(output)")
        for (i, name) in names.enumerated() {
            #expect(w.link(10 + i) == ["10.90.0.\(i) fd90::\(i)%\(i)#dns.example", "~. x\(i).example", i % 2 == 0 ? "yes" : "no"], "\(name)")
        }
        #expect(w.link(5) == ["10.99.0.1 fd99::1", "~.", "yes"])
        #expect(!FileManager.default.fileExists(atPath: w.clearedLinks.path))
    }

    @Test func aLinkWhoseNameIsNotUTF8GetsItsDNSBack() throws {
        let w = try World()
        defer { w.linux.remove() }
        // What the daemon makes of the byte FF.
        w.linux.host.links[5]!.name = "wg\u{FFFD}vpn"
        try w.protect()
        try (Data("2 eth0\n5 wg".utf8) + [0xFF] + Data("vpn\n6 tun-a.b\n".utf8)).write(to: w.state.appendingPathComponent("links"))
        let (status, output) = try w.release("dns")
        #expect(status == 0, "\(output)")
        #expect(w.link(5) == ["10.99.0.1 fd99::1", "~.", "yes"])
        #expect(w.link(6) == ["10.98.0.1", "~. corp.example", "no"])
    }

    @Test func aRecordThatCannotBeReadIsNamedAndKept() throws {
        let w = try World()
        defer { w.linux.remove() }
        w.linux.host.links[5]!.name = "wg{vpn"
        try w.protect()
        let good = #"{"index":6,"name":"tun-a.b","servers":["10.98.0.1"],"domains":["~.","corp.example"],"defaultRoute":false}"#
        for bad in [#"{"index":5,"name":"wg{vpn","servers":7,"domains":["~."]}"#, #"{"name":"wg{vpn","servers":[],"domains":[]}"#,
                    #"{"index":5,"name":"wg{vpn","domains":["~."]}"#, #"{"servers":[1],"domains":["~."],"index":5,"name":"wg{vpn"}"#,
                    #"{"index":5,"name":"wg{vpn","servers":["\u12"],"domains":["~."]}"#] {
            try w.set(6, (name: "tun-a.b", servers: [], domains: [], route: false))
            try "[\(bad),\(good)]".write(to: w.clearedLinks, atomically: true, encoding: .utf8)
            let (status, output) = try w.release("dns")
            #expect(status != 0 && output.contains("can't read what DNS wg{vpn had: reconnect wg{vpn"), "\(output)")
            #expect(w.link(6) == ["10.98.0.1", "~. corp.example", "no"])
            #expect(try String(contentsOf: w.clearedLinks, encoding: .utf8) == "[\(bad)]")
        }
    }

    @Test(arguments: ["5", "null", "true"]) func aRecordWhoseNameIsNoStringIsNamedByItsNumberAndKept(name: String) throws {
        let w = try World()
        defer { w.linux.remove() }
        try w.protect()
        let bad = "{\"domains\":[\"~.\"],\"index\":5,\"name\":\(name),\"servers\":[\"10.99.0.1\"]}"
        try "[\(bad)]".write(to: w.clearedLinks, atomically: true, encoding: .utf8)
        let (status, output) = try w.release("dns")
        #expect(status != 0 && output.contains("can't read what DNS link 5 had: reconnect every VPN that is up (its record stays"), "\(output)")
        #expect(try String(contentsOf: w.clearedLinks, encoding: .utf8) == "[\(bad)]")
    }

    @Test func aListThatCannotBeReadStaysAndTheVPNsToReconnectAreNamed() throws {
        let first = #"{"defaultRoute":true,"domains":["~."],"index":5,"name":"wgvpn","servers":["10.99.0.1","fd99::1"]}"#
        for (list, said) in [("[\(first),{\"index\":6,\"name\":\"tun{b\",\"servers\":[\"10.9", "reconnect tun{b and any other VPN that is up"),
                             ("[\(first)", "reconnect every VPN that is up"), ("[\(first),]", "reconnect every VPN that is up"),
                             ("", "reconnect every VPN that is up"), ("\u{1}garbage}{\"", "reconnect every VPN that is up")] {
            let w = try World()
            defer { w.linux.remove() }
            try w.protect()
            try list.write(to: w.clearedLinks, atomically: true, encoding: .utf8)
            let (status, output) = try w.release("all")
            #expect(status != 0 && output.contains("can't read all of") && output.contains(said), "\(output)")
            #expect(try String(contentsOf: w.clearedLinks, encoding: .utf8) == list)
            #expect(w.link(5) == (list.contains(first) ? ["10.99.0.1 fd99::1", "~.", "yes"] : ["", "", "no"]))
            // The rest of the removal went on.
            #expect(!w.dropInsThere && !w.tableThere)
            #expect(try String(contentsOf: w.usersPolicies, encoding: .utf8) == World.users)
        }
    }

    @Test func withoutSystemdResolvedTheVPNsAreNamed() throws {
        let w = try World()
        defer { w.linux.remove() }
        try w.protect()
        try w.tool("systemctl", "[ \"$1\" != is-active ] || exit 3")
        let (status, output) = try w.release("dns")
        #expect(status != 0 && output.contains("reconnect wgvpn, tun-a.b and any other VPN that is up"), "\(output)")
        #expect(FileManager.default.fileExists(atPath: w.clearedLinks.path) && !w.dropInsThere)
    }

    @Test(arguments: [false, true]) func aRestoredPolicyOverwritesNobodysFile(link: Bool) throws {
        let w = try World()
        defer { w.linux.remove() }
        try w.protect()
        let folder = w.usersPolicies.deletingLastPathComponent()
        // The name the script once wrote through.
        let taken = folder.appendingPathComponent(".corn-control.tmp")
        let unrelated = w.root.appendingPathComponent("unrelated")
        try "unrelated\n".write(to: unrelated, atomically: true, encoding: .utf8)
        if link {
            try FileManager.default.createSymbolicLink(at: taken, withDestinationURL: unrelated)
        } else {
            try "someone's\n".write(to: taken, atomically: true, encoding: .utf8)
        }
        let (status, output) = try w.release("all")
        #expect(status == 0, "\(output)")
        #expect(try String(contentsOf: unrelated, encoding: .utf8) == "unrelated\n")
        #expect(try String(contentsOf: taken, encoding: .utf8) == (link ? "unrelated\n" : "someone's\n"))
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: taken.path)) == (link ? unrelated.path : nil))
        let attributes = try FileManager.default.attributesOfItem(atPath: w.usersPolicies.path)
        #expect(attributes[.type] as? FileAttributeType == .typeRegular && attributes[.posixPermissions] as? Int == 0o640)
        #expect(try String(contentsOf: w.usersPolicies, encoding: .utf8) == World.users)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() == [".corn-control.tmp", "policies.json"])
    }

    @Test func aPolicyWhosePlaceIsNotRecordedIsNamedAndKept() throws {
        let w = try World()
        defer { w.linux.remove() }
        try w.protect()
        let originals = w.store.appendingPathComponent("policies/originals")
        for name in ["firefox.file", "chromium.file"] { try FileManager.default.removeItem(at: originals.appendingPathComponent(name)) }
        let (status, output) = try w.release("all")
        #expect(status != 0)
        #expect(output.contains("\(originals.path)/firefox.json.orig belongs: put it back by hand"), "\(output)")
        #expect(output.contains("the daemon's browser policy for chromium is"))
        #expect(try String(contentsOf: originals.appendingPathComponent("firefox.json.orig"), encoding: .utf8) == World.users)
        // The others are put back all the same.
        #expect(try FileManager.default.contentsOfDirectory(atPath: originals.path).sorted() == ["chromium.none", "firefox.json.orig"])
        #expect(!FileManager.default.fileExists(atPath: w.root.appendingPathComponent("etc/zen").path))
    }

    @Test(arguments: ["[\"/etc/zen\", 5]", "", nil]) func policyFoldersThatCannotBeReadStayAndAreNamed(list: String?) throws {
        let w = try World()
        defer { w.linux.remove() }
        try w.protect()
        let folders = w.store.appendingPathComponent("policies/folders.json")
        // nil: a file nobody may read.
        if let list { try list.write(to: folders, atomically: true, encoding: .utf8) } else { #expect(chmod(folders.path, 0) == 0) }
        let (status, output) = try w.release("all")
        #expect(status != 0 && output.contains("can't read which policy folders the daemon made (\(folders.path)): they stay"), "\(output)")
        // The files are put back or gone, only the empty folders and the list stay.
        #expect(try String(contentsOf: w.usersPolicies, encoding: .utf8) == World.users)
        #expect(try FileManager.default.subpathsOfDirectory(atPath: w.root.appendingPathComponent("etc/zen").path) == ["policies"])
        #expect(FileManager.default.fileExists(atPath: folders.path))
        #expect(!w.dropInsThere && !w.tableThere)
    }

    /// What a daemon killed while it writes `file` leaves: the record, and the file as far as it came.
    private func leave(_ contents: String?, of file: URL, in w: World) throws -> URL {
        let id = UUID()
        let unfinished = file.deletingLastPathComponent().appendingPathComponent(NewFile.temporaryName(id))
        let records = UnfinishedFiles(store: w.store).directory
        try FileManager.default.createDirectory(at: records, withIntermediateDirectories: true)
        try unfinished.path.write(to: records.appendingPathComponent(id.uuidString), atomically: false, encoding: .utf8)
        try contents?.write(to: unfinished, atomically: false, encoding: .utf8)
        return unfinished
    }

    @Test func whatAKilledDaemonHadNotRenamedYetGoes() throws {
        let w = try World()
        defer { w.linux.remove() }
        try w.protect()
        let etc = w.root.appendingPathComponent("etc")
        #expect(!FileManager.default.fileExists(atPath: UnfinishedFiles(store: w.store).directory.path), "nothing is in progress")
        // Cut off, whole, empty, and killed before the file was made.
        _ = try leave("# Managed by corn", of: w.linux.system.resolvedDropIn, in: w)
        _ = try leave(LinuxDNSFiles.networkManager, of: w.linux.system.networkManagerDropIn, in: w)
        _ = try leave("", of: etc.appendingPathComponent("zen/policies/policies.json"), in: w)
        _ = try leave(nil, of: w.usersPolicies, in: w)
        try "/et".write(to: UnfinishedFiles(store: w.store).directory.appendingPathComponent(".\(UUID().uuidString).tmp"), atomically: false, encoding: .utf8)
        let (status, output) = try w.release("all")
        #expect(status == 0, "\(output)")
        #expect(try FileManager.default.subpathsOfDirectory(atPath: etc.path).filter { $0.hasSuffix(".tmp") } == [])
        // The daemon's folder is empty then, so it goes too.
        #expect(!FileManager.default.fileExists(atPath: etc.appendingPathComponent("zen").path))
        #expect(!FileManager.default.fileExists(atPath: UnfinishedFiles(store: w.store).directory.path))
    }

    /// The names a daemon from before the records used, and one like those it uses now.
    @Test(arguments: ["file", "empty", "symlink", "folder"]) func filesOfOthersStay(kind: String) throws {
        let w = try World()
        defer { w.linux.remove() }
        let fm = FileManager.default
        let folder = w.linux.system.resolvedDropIn.deletingLastPathComponent()
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let unrelated = w.root.appendingPathComponent("unrelated")
        try "unrelated\n".write(to: unrelated, atomically: true, encoding: .utf8)
        for file in [w.linux.system.resolvedDropIn, w.linux.system.networkManagerDropIn, w.usersPolicies] {
            for name in [".\(file.lastPathComponent).tmp", NewFile.temporaryName()] {
                let taken = file.deletingLastPathComponent().appendingPathComponent(name)
                switch kind {
                case "symlink": try fm.createSymbolicLink(at: taken, withDestinationURL: unrelated)
                case "folder":
                    try fm.createDirectory(at: taken, withIntermediateDirectories: false)
                    try "someone's\n".write(to: taken.appendingPathComponent("x"), atomically: true, encoding: .utf8)
                default: try (kind == "empty" ? "" : "someone's\n").write(to: taken, atomically: false, encoding: .utf8)
                }
            }
        }
        // The daemon itself leaves them too when it writes beside them.
        let untouched = try w.etc()
        try w.protect()
        #expect(Set(untouched.filter { $0.contains(".tmp") }).isSubset(of: try w.etc()))
        #expect(try w.release("all").status == 0)
        #expect(try w.etc() == untouched)

        // Also where the daemon never wrote anything, and the files under its own names are someone's.
        try "[Resolve]\nDNS=192.0.2.1\n".write(to: w.linux.system.resolvedDropIn, atomically: true, encoding: .utf8)
        try "[main]\n".write(to: w.linux.system.networkManagerDropIn, atomically: true, encoding: .utf8)
        try "2 eth0\n".write(to: w.state.appendingPathComponent("links"), atomically: true, encoding: .utf8)
        try "".write(to: w.state.appendingPathComponent("log"), atomically: true, encoding: .utf8)
        let before = try w.etc()
        #expect(try w.release("all").status == 0)
        #expect(try w.etc() == before)
        #expect(!w.log.contains("restart") && !w.log.contains("reload"))
        #expect(try String(contentsOf: unrelated, encoding: .utf8) == "unrelated\n")
    }

    /// A record that names something else, or a name that something else has by now: it stays and is named.
    @Test(arguments: ["symlink", "folder", "foreign", "outside", "link on the way"]) func aRecordOfNoUnfinishedFileRemovesNothing(kind: String) throws {
        let w = try World()
        defer { w.linux.remove() }
        let fm = FileManager.default
        let folder = w.linux.system.resolvedDropIn.deletingLastPathComponent()
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let unrelated = w.root.appendingPathComponent("unrelated")
        try fm.createDirectory(at: unrelated, withIntermediateDirectories: true)
        var named: URL
        switch kind {
        case "symlink":
            named = try leave(nil, of: w.linux.system.resolvedDropIn, in: w)
            try fm.createSymbolicLink(at: named, withDestinationURL: unrelated)
        case "folder":
            named = try leave(nil, of: w.linux.system.resolvedDropIn, in: w)
            try fm.createDirectory(at: named, withIntermediateDirectories: false)
        case "outside":
            named = try leave("someone's", of: unrelated.appendingPathComponent("x"), in: w)
        case "link on the way":
            try fm.createSymbolicLink(at: w.root.appendingPathComponent("etc/linked"), withDestinationURL: unrelated)
            named = try leave("someone's", of: w.root.appendingPathComponent("etc/linked/x"), in: w)
        default:
            named = folder.appendingPathComponent("foreign.conf")
            try "someone's".write(to: named, atomically: false, encoding: .utf8)
            let records = UnfinishedFiles(store: w.store).directory
            try fm.createDirectory(at: records, withIntermediateDirectories: true)
            try named.path.write(to: records.appendingPathComponent(UUID().uuidString), atomically: false, encoding: .utf8)
        }
        let (status, output) = try w.release("all")
        #expect(status != 0 && output.contains(named.path), "\(output)")
        #expect((try? fm.attributesOfItem(atPath: named.path)) != nil)
        #expect(try fm.contentsOfDirectory(atPath: UnfinishedFiles(store: w.store).directory.path).count == 1)
        // The daemon's own clean-up at its start tells them apart the same way, by the last name on the path.
        if kind != "outside", kind != "link on the way" {
            #expect(UnfinishedFiles(store: w.store).removeLeft() == [named.path])
            #expect((try? fm.attributesOfItem(atPath: named.path)) != nil)
        }
    }

    @Test func theDaemonRemovesWhatItLeftWhenItStartsAgain() throws {
        let w = try World()
        defer { w.linux.remove() }
        let left = try leave("# Managed", of: w.usersPolicies, in: w)
        _ = try leave(nil, of: w.usersPolicies, in: w)
        #expect(UnfinishedFiles(store: w.store).removeLeft() == [])
        #expect(!FileManager.default.fileExists(atPath: left.path))
        #expect(!FileManager.default.fileExists(atPath: UnfinishedFiles(store: w.store).directory.path))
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
        try w.daemonRuns(from: -900)
        #expect(try w.release("boot").status == 0)
        #expect(w.linux.system.dnsPinned() && w.tableThere)
        #expect(try w.waited() == 0)
    }

    /// Killed once while the system boots, it is back before the wait ends.
    @Test func atBootADaemonThatComesLateKeepsThePin() throws {
        let w = try World()
        defer { w.linux.remove() }
        try w.protect()
        try w.program(w.proxy, "")
        try w.daemonRuns(from: 20)
        #expect(try w.release("boot").status == 0)
        #expect(w.linux.system.dnsPinned() && w.tableThere)
        #expect(try w.waited() == 40)
    }

    /// A daemon started 5 s ago on a computer that slept for hours since it booted hasn't run for long: the script still
    /// waits for it to settle, and its own wait isn't over because of the sleep.
    @Test func atBootTheTimeAsleepDoesNotCount() throws {
        let w = try World()
        defer { w.linux.remove() }
        try w.protect()
        try w.program(w.proxy, "")
        try "\(World.startUptime + 20_000).00 0.00\n".write(to: w.root.appendingPathComponent("proc/uptime"), atomically: true, encoding: .utf8)
        try w.daemonRuns(from: -5)
        #expect(try w.release("boot").status == 0)
        #expect(w.linux.system.dnsPinned() && w.tableThere)
        #expect(try w.waited() == 15)
    }

    @Test(arguments: [false, true]) func atBootWithoutADaemonOrResolverThePinGoesAfterAWait(daemon: Bool) throws {
        let w = try World()
        defer { w.linux.remove() }
        try w.protect()
        // Either the daemon doesn't run, or it runs and dnscrypt-proxy is gone.
        if daemon { try w.daemonRuns(from: -900) } else { try w.program(w.proxy, "") }
        let (status, output) = try w.release("boot")
        #expect(status == 0 && output.contains("giving system DNS back"), "\(output)")
        #expect(!w.linux.system.dnsPinned() && !w.tableThere)
        #expect(w.link(5) == ["10.99.0.1 fd99::1", "~.", "yes"])
        #expect(try w.waited() == 45)
    }

    @Test func atBootAResolverThatAnswersKeepsThePinForAsLongAsItDoes() throws {
        let w = try World()
        defer { w.linux.remove() }
        try w.protect()
        try w.program(w.proxy, "")
        try "".write(to: w.state.appendingPathComponent("answers"), atomically: true, encoding: .utf8)
        #expect(try w.release("boot").status == 0)
        #expect(w.linux.system.dnsPinned() && w.tableThere)
        #expect(try w.waited() == 300)
    }

    /// The stand-ins and the clock are a test's: the variable can't point the script at the system itself.
    @Test func theTestFolderIsNeverTheSystem() throws {
        for root in ["/", "/usr/..", "/nonexistent-folder"] {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/bash")
            p.arguments = [Self.script.path, "boot"]
            p.environment = ["CORN_RELEASE_ROOT": root, "PATH": "/usr/bin:/bin"]
            p.standardError = FileHandle.nullDevice
            try p.run()
            p.waitUntilExit()
            #expect(p.terminationStatus == 2, "\(root)")
        }
    }
}

/// `corn-control-setup --check ROOT` names what would win over the package's programs.
@Suite struct SetupCheckTests {
    static let script = ReleaseScriptTests.script.deletingLastPathComponent().appendingPathComponent("corn-control-setup.sh")

    func check(_ files: [String: String]) throws -> (status: Int32, output: String) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("corn-setup-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for (path, contents) in files {
            let file = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try contents.write(to: file, atomically: true, encoding: .utf8)
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = [Self.script.path, "--check", root.path]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self).replacingOccurrences(of: root.path, with: ""))
    }

    @Test func aCleanSystemAndDropInsThatStartNothingElsePass() throws {
        let r = try check(["etc/systemd/system/corn-controld.service.d/env.conf": "[Service]\n# ExecStart=/x\nEnvironment=A=1\nExecStartPre=/usr/bin/true\n",
                           "etc/systemd/system/other.service.d/x.conf": "[Service]\nExecStart=/opt/x\n"])
        #expect(r.status == 0 && r.output.isEmpty, "\(r.output)")
    }

    /// What the owner (or whoever checks, when none is set) has for the agent in the own home folder.
    static let passwd = "root:x:0:0::/root:/bin/bash\nme:x:\(getuid()):100::/home/me:/bin/bash\nowner:x:4242:100::/home/owner:/bin/bash\n"

    @Test func theOwnersOwnUnitsAreLookedAt() throws {
        let unit = ".config/systemd/user/corn-control-agent.service"
        let store = ["etc/passwd": Self.passwd, "var/lib/corn-control/owner": "4242\n"]
        let byHand = try check(store.merging(["home/owner/\(unit)": "", "home/me/\(unit)": ""]) { a, _ in a })
        #expect(byHand.status == 1 && byHand.output.contains("  sudo rm /home/owner/\(unit)\n") && !byHand.output.contains("/home/me"), "\(byHand.output)")
        #expect(byHand.output.contains("  systemctl --user disable --now corn-control-agent\n"))
        for folder in ["corn-control-agent.service.d", "corn-control-.service.d", "corn-.service.d", "service.d"] {
            let file = "home/owner/.config/systemd/user/\(folder)/x.conf"
            let r = try check(store.merging([file: "[Service]\nExecStart=\nExecStart=/opt/other\n"]) { a, _ in a })
            #expect(r.status == 1 && r.output.contains("  /\(file)\n"), "\(r.output)")
        }
        if getuid() != 0 {
            let mine = try check(["etc/passwd": Self.passwd, "home/me/\(unit)": ""])
            #expect(mine.status == 1 && mine.output.contains("/home/me/\(unit)"), "\(mine.output)")
        }
    }

    @Test(arguments: ["etc/systemd/system/service.d/x.conf", "run/systemd/system/corn-.service.d/x.conf",
                      "etc/systemd/system/corn-control-.service.d/x.conf", "etc/systemd/user/service.d/x.conf",
                      "etc/systemd/system/corn-controld.service.d/override.conf", "run/systemd/system/corn-control-dns.service.d/50-x.conf",
                      "etc/systemd/system/corn-control-rescue.service.d/x.conf", "etc/systemd/user/corn-control-agent.service.d/override.conf",
                      "run/systemd/user/corn-control-agent.service.d/x.conf"])
    func aDropInThatStartsSomethingElseIsNamed(path: String) throws {
        let r = try check([path: "[Service]\nExecStart=\n ExecStart = /opt/other\n"])
        #expect(r.status == 1 && r.output.contains("  /\(path)\n") && r.output.contains("ExecStart"), "\(r.output)")
        #expect(!r.output.contains("installed by hand"))
    }

    @Test func anInstallationByHandIsNamedWithItsCommand() throws {
        let r = try check(["usr/local/bin/corn-controld": "", "etc/systemd/system/corn-controld.service": ""])
        #expect(r.status == 1 && r.output.contains("  sudo rm /usr/local/bin/corn-controld \\\n    /etc/systemd/system/corn-controld.service\n"), "\(r.output)")
        #expect(r.output.contains("  sudo systemctl disable --now corn-controld\n"))
    }
}
