import CornCore
import CornSocket
@testable import corn_controld
import Foundation
import Testing

@Suite struct AccessTests {
    let production = PeerPolicy(daemonUID: 0, owner: 1000, agent: .installed([]))
    func peer(_ uid: UInt32, pid: Int32 = 4242) -> PeerCredentials { PeerCredentials(pid: pid, uid: uid, gid: uid) }
    let report = DaemonRequest.reportUsage(UsageReport(seconds: [:], at: Date(timeIntervalSince1970: 1_000_000)))

    @Test func rootAndTheOwnerAreServedAnyoneElseIsNot() {
        #expect(production.refusal(for: peer(0)) == nil)
        #expect(production.refusal(for: peer(1000)) == nil)
        let other = production.refusal(for: peer(1001))
        #expect(other?.contains("uid 1000") == true)
        #expect(other?.contains("1001") == true)
        // Without an owner only root is served.
        var noOwner = production
        noOwner.owner = nil
        #expect(noOwner.refusal(for: peer(0)) == nil)
        #expect(noOwner.refusal(for: peer(1000))?.contains("--set-owner") == true)
        // The dev daemon serves its own user and root.
        let dev = PeerPolicy(daemonUID: 1500, owner: nil, agent: .anyClient)
        #expect(dev.refusal(for: peer(1500)) == nil)
        #expect(dev.refusal(for: peer(0)) == nil)
        #expect(dev.refusal(for: peer(1000)) != nil)
    }

    @Test func agentOnlyRequestsNeedTheInstalledAgent() {
        let anything: (Int32) -> InstalledFile? = { _ in InstalledFile(path: "/usr/lib/corn-control/agent", owner: 0, mode: 0o755, regular: true) }
        // Until there is a Linux agent, production refuses them from everyone, root included.
        #expect(production.refusal(for: report, from: peer(1000), executable: anything)?.contains("doesn't have yet") == true)
        #expect(production.refusal(for: report, from: peer(0), executable: anything) != nil)
        // Ordinary requests don't ask.
        #expect(production.refusal(for: .status, from: peer(1000), executable: { _ in nil }) == nil)
        // With an installed agent: its executable, owned by root, not writable by others.
        let agent = PeerPolicy(daemonUID: 0, owner: 1000, agent: .installed(["/usr/lib/corn-control/agent"]))
        #expect(agent.refusal(for: report, from: peer(1000), executable: anything) == nil)
        let copy: (Int32) -> InstalledFile? = { _ in InstalledFile(path: "/home/u/agent", owner: 1000, mode: 0o755, regular: true) }
        #expect(agent.refusal(for: report, from: peer(1000), executable: copy) != nil)
        let writable: (Int32) -> InstalledFile? = { _ in InstalledFile(path: "/usr/lib/corn-control/agent", owner: 0, mode: 0o777, regular: true) }
        #expect(agent.refusal(for: report, from: peer(1000), executable: writable) != nil)
        let userOwned: (Int32) -> InstalledFile? = { _ in InstalledFile(path: "/usr/lib/corn-control/agent", owner: 1000, mode: 0o755, regular: true) }
        #expect(agent.refusal(for: report, from: peer(1000), executable: userOwned) != nil)
        #expect(agent.refusal(for: report, from: peer(1000), executable: { _ in nil }) != nil)
        // The dev daemon takes them from any client it serves, as on macOS.
        #expect(PeerPolicy(daemonUID: 1500, owner: nil, agent: .anyClient).refusal(for: report, from: peer(1500), executable: { _ in nil }) == nil)
    }

    @Test func theOwnerIsTakenOnlyFromRootsFile() {
        let root = InstalledFile(path: "/var/lib/corn-control/owner", owner: 0, mode: 0o644, regular: true)
        #expect(OwnerFile.parse("1000\n", file: root) == 1000)
        #expect(OwnerFile.parse(" 1000 ", file: root) == 1000)
        #expect(OwnerFile.parse("0", file: root) == nil)
        #expect(OwnerFile.parse("someone", file: root) == nil)
        #expect(OwnerFile.parse("1000", file: InstalledFile(path: root.path, owner: 1000, mode: 0o644, regular: true)) == nil)
        #expect(OwnerFile.parse("1000", file: InstalledFile(path: root.path, owner: 0, mode: 0o666, regular: true)) == nil)
        #expect(OwnerFile.parse("1000", file: InstalledFile(path: root.path, owner: 0, mode: 0o644, regular: false)) == nil)
    }
}
