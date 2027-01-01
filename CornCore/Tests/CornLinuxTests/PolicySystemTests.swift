import CornCore
@testable import corn_controld
import Foundation
import Testing

/// systemd as the policy writer sees it: transient units that make and remove folders (for real, in a temporary
/// root), and binds into the daemon's sandbox, where only folders bound in (or there when it started) are writable.
final class FakeSystemd: Commands, @unchecked Sendable {
    let lock = NSLock()
    var log: [String] = []
    /// Folders the sandbox opened when the daemon started (`ReadWritePaths`), and those bound in since.
    var writable: Set<String> = []
    /// Command lines that fail, by prefix.
    var failing: Set<String> = []

    func run(_ path: String, _ args: [String]) -> (status: Int32, output: String) {
        lock.lock()
        defer { lock.unlock() }
        let tool = URL(fileURLWithPath: path).lastPathComponent
        let line = ([tool] + args).joined(separator: " ")
        log.append(line)
        if failing.contains(where: { line.hasPrefix($0) }) { return (1, "failed on purpose") }
        let fm = FileManager.default
        switch tool {
        case "systemd-run":
            let command = Array(args.drop { $0.hasPrefix("--") })
            switch command.first {
            case "/usr/bin/install":
                for p in command.dropFirst(4) {
                    try? fm.createDirectory(atPath: p, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
                }
                return (0, "")
            case "/usr/bin/rmdir":
                return rmdir(command[1]) == 0 ? (0, "") : (1, "rmdir: failed to remove '\(command[1])'")
            default:
                return (127, "unknown command \(line)")
            }
        case "systemctl" where args.first == "bind":
            writable.insert(args[2])
            return (0, "")
        default:
            return (127, "unknown command \(line)")
        }
    }

    func canWrite(_ url: URL) -> Bool { lock.withLock { writable.contains(url.path) } }
}

struct LinuxPolicyWorld {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("corn-linux-policies-\(UUID().uuidString)", isDirectory: true)
    let systemd = FakeSystemd()
    let system: LinuxPolicySystem
    var root: URL { dir.appendingPathComponent("root", isDirectory: true) }
    var targets: [PolicyTarget] { BrowserPolicies.linux(root: root) }

    init() throws {
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("root/etc"), withIntermediateDirectories: true)
        let systemd = systemd
        system = LinuxPolicySystem(root: dir.appendingPathComponent("root"), commands: systemd) { systemd.canWrite($0) }
    }

    func remove() { try? FileManager.default.removeItem(at: dir) }

    func newGuard() -> PolicyGuard {
        PolicyGuard(paths: PolicyPaths(store: dir.appendingPathComponent("store"), fileExtension: "json"), files: targets, system: system)
    }

    func exists(_ url: URL) -> Bool { (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil }
}

@Suite struct LinuxPolicySystemTests {
    @Test func missingFoldersAreMadeOutsideTheSandboxThenBoundIn() throws {
        let w = try LinuxPolicyWorld()
        defer { w.remove() }
        let firefox = w.targets[0].file.deletingLastPathComponent()
        let g = w.newGuard()
        g.reconcile(protection: true)
        #expect(g.state == .applied, "\(g.state)")
        #expect(w.targets.allSatisfy { w.exists($0.file) })
        let etc = w.root.appendingPathComponent("etc").path
        #expect(w.systemd.log.first == "systemd-run --wait --quiet --collect --pipe --property=UMask=0022 /usr/bin/install -d -m 0755 "
            + "\(etc)/firefox \(etc)/firefox/policies")
        #expect(w.systemd.log.contains("systemctl bind corn-controld.service \(firefox.path)"))
        #expect(w.systemd.log.filter { $0.hasPrefix("systemctl bind") }.count == w.targets.count)
        // Nothing more on the next pass.
        w.systemd.log = []
        g.reconcile(protection: true)
        #expect(w.systemd.log.isEmpty)

        g.reconcile(protection: false)
        #expect(g.state == .off, "\(g.state)")
        #expect(try FileManager.default.contentsOfDirectory(atPath: etc).isEmpty)
        #expect(w.systemd.log.contains("systemd-run --wait --quiet --collect --pipe --property=UMask=0022 /usr/bin/rmdir \(etc)/firefox"))
    }

    @Test func aFolderThatWasThereAtStartNeedsNoBind() throws {
        let w = try LinuxPolicyWorld()
        defer { w.remove() }
        let brave = w.targets[4].file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: brave, withIntermediateDirectories: true)
        w.systemd.writable = [brave.path]
        let g = PolicyGuard(paths: PolicyPaths(store: w.dir.appendingPathComponent("store"), fileExtension: "json"),
                            files: [w.targets[4]], system: w.system)
        g.reconcile(protection: true)
        #expect(g.state == .applied)
        #expect(w.systemd.log.isEmpty)
        g.reconcile(protection: false)
        #expect(g.state == .off)
        #expect(w.exists(brave) && w.systemd.log.isEmpty, "not made by us, so not removed")
    }

    @Test func aBindThatFailsIsReportedAndNothingIsWritten() throws {
        let w = try LinuxPolicyWorld()
        defer { w.remove() }
        w.systemd.failing = ["systemctl bind"]
        let g = w.newGuard()
        g.reconcile(protection: true)
        guard case let .failed(why) = g.state else { Issue.record("\(g.state)"); return }
        #expect(why.contains("can't write in") && why.contains("systemctl bind corn-controld.service said failed on purpose"))
        #expect(!w.exists(w.targets[0].file))
        // Protection goes: the folders made meanwhile go too.
        g.reconcile(protection: false)
        #expect(g.state == .off, "\(g.state)")
        #expect(try FileManager.default.contentsOfDirectory(atPath: w.root.appendingPathComponent("etc").path).isEmpty)
    }

    @Test func aFolderThatCantBeRemovedKeepsTheRestorePending() throws {
        let w = try LinuxPolicyWorld()
        defer { w.remove() }
        let g = w.newGuard()
        g.reconcile(protection: true)
        w.systemd.failing = ["systemd-run --wait --quiet --collect --pipe --property=UMask=0022 /usr/bin/rmdir"]
        g.reconcile(protection: false)
        guard case let .failed(why) = g.state else { Issue.record("\(g.state)"); return }
        #expect(why.contains("which it made"))
        #expect(!g.createdFolders().isEmpty)
        w.systemd.failing = []
        g.reconcile(protection: false)
        #expect(g.state == .off)
        #expect(g.createdFolders().isEmpty)
    }

    @Test func theArchScriptMeansHandsOff() throws {
        let w = try LinuxPolicyWorld()
        defer { w.remove() }
        let unit = w.root.appendingPathComponent(String(ArchScriptInstall.evidenceFiles[1].dropFirst()))
        try FileManager.default.createDirectory(at: unit.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: unit)
        let g = w.newGuard()
        g.reconcile(protection: true)
        guard case let .scriptInstall(why) = g.state else { Issue.record("\(g.state)"); return }
        #expect(g.state.summary.hasPrefix("left to corn-control-arch.sh") && !why.isEmpty)
        #expect(w.systemd.log.isEmpty)
    }
}

@Suite struct ResolverServicePolicyTests {
    /// A filter that brings protection (resolver settings), the Linux targets under a temporary root, dev resolver.
    struct World {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("corn-service-policies-\(UUID().uuidString)")
        let queue = DispatchQueue(label: "corn-control.test.policies")
        let uninstalled = Flag()
        let policies: LinuxPolicyWorld
        let service: ResolverService

        init() throws {
            policies = try LinuxPolicyWorld()
            let filter = Filter(name: "Protection", resolver: ResolverSettings(upstream: "example", bootstrap: ["192.0.2.53"], safeSearch: false))
            let uninstalled = uninstalled
            service = ResolverService(queue: queue, paths: .linux(store: dir.appendingPathComponent("store")), system: nil,
                                      policies: PolicyGuard(paths: PolicyPaths(store: dir.appendingPathComponent("store"), fileExtension: "json"),
                                                            files: policies.targets, system: policies.system),
                                      instant: { (Date(timeIntervalSince1970: 1_800_000_000), 0) },
                                      uninstalled: { uninstalled.on }, download: { _, _ in }) { ([filter], []) }
        }

        func remove() {
            policies.remove()
            try? FileManager.default.removeItem(at: dir)
        }

        /// The status once the first guard pass has reported the policies: before it, "off". The pass runs on a queue
        /// of its own and writes files, so on a loaded machine it can take seconds; the wait only bounds a hang.
        func statusAfterAPass() -> String? {
            let until = Date().addingTimeInterval(60)
            while true {
                let status = queue.sync { service.status().policies }
                if status != PolicyGuard.State.off.summary || Date() >= until { return status }
                Thread.sleep(forTimeInterval: 0.01)
            }
        }

        func takeDown() -> Bool {
            let done = DispatchSemaphore(value: 0)
            let removed = Flag()
            queue.sync { service.takeDown { removed.on = $0; done.signal() } }
            done.wait()
            return removed.on
        }
    }

    @Test func protectionWritesThePoliciesStatusSaysSoAndTheUninstallTakesThemBack() throws {
        let w = try World()
        defer { w.remove() }
        w.queue.sync { w.service.sync() }
        #expect(w.statusAfterAPass() == "written")
        #expect(w.policies.targets.allSatisfy { w.policies.exists($0.file) })
        w.uninstalled.on = true
        w.policies.systemd.failing = ["systemd-run --wait --quiet --collect --pipe --property=UMask=0022 /usr/bin/rmdir"]
        #expect(!w.takeDown(), "a folder of ours is still there")
        #expect(w.queue.sync { w.service.status().policies }?.contains("which it made") == true)
        #expect(FileManager.default.fileExists(atPath: w.dir.appendingPathComponent("store/policies/folders.json").path))
        w.policies.systemd.failing = []
        #expect(w.takeDown())
        #expect(w.queue.sync { w.service.status().policies } == "off (Protection is not on)")
        #expect(try FileManager.default.contentsOfDirectory(atPath: w.policies.root.appendingPathComponent("etc").path).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: w.dir.appendingPathComponent("store/policies").path))
    }
}
