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

    static let agentPath = "/usr/local/bin/corn-control-agent"
    static func file(_ path: String, owner: UInt32 = 0, mode: UInt32 = 0o755) -> InstalledFile {
        InstalledFile(path: path, owner: owner, mode: mode, regular: true)
    }
    /// The installed agent as the kernel shows it: started at 100, untraced, running root's code only.
    static let realAgent = AgentPeer(executable: file(agentPath), started: 100, tracer: 0,
                                     code: [agentPath: file(agentPath), "/usr/lib/libdbus-1.so.3.38.3": file("/usr/lib/libdbus-1.so.3.38.3")])
    func accepted(_ uid: UInt32, at time: UInt64 = 200) -> PeerCredentials {
        var p = peer(uid)
        p.acceptedAt = time
        return p
    }

    @Test func agentOnlyRequestsNeedTheInstalledAgent() {
        let agent = PeerPolicy(daemonUID: 0, owner: 1000, agent: .installed([Self.agentPath]))
        let real = Self.realAgent
        #expect(agent.refusal(for: report, from: accepted(1000), atConnect: real, process: { _ in real }) == nil)
        // Ordinary requests don't ask.
        #expect(agent.refusal(for: .status, from: accepted(1000), atConnect: nil, process: { _ in nil }) == nil)
        // A pid that can't be read, or no installed agent at all, is refused, root included.
        #expect(agent.refusal(for: report, from: accepted(1000), atConnect: real, process: { _ in nil })?.contains("installed agent") == true)
        #expect(production.refusal(for: report, from: accepted(0), atConnect: real, process: { _ in real }) != nil)
        // The dev daemon takes them from any client it serves, as on macOS.
        #expect(PeerPolicy(daemonUID: 1500, owner: nil, agent: .anyClient).refusal(for: report, from: peer(1500), atConnect: nil,
                                                                                   process: { _ in nil }) == nil)
    }

    @Test func theAgentMustBeThePeerWhenItConnectsAsWellAsAtItsRequest() {
        let agent = PeerPolicy(daemonUID: 0, owner: 1000, agent: .installed([Self.agentPath]))
        let real = Self.realAgent
        // A program that connected, forked, and had its pid `exec` the agent before the request: the read at
        // connect shows the program.
        var program = real
        program.executable = Self.file("/home/u/fake-agent", owner: 1000)
        program.code = ["/home/u/fake-agent": Self.file("/home/u/fake-agent", owner: 1000)]
        #expect(agent.refusal(for: report, from: accepted(1000), atConnect: program, process: { _ in real })?
            .contains("when it connected, it runs /home/u/fake-agent") == true)
        // Not read at connect.
        #expect(agent.refusal(for: report, from: accepted(1000), atConnect: nil, process: { _ in real })?.contains("when it connected") == true)
        // The agent at connect, something else at the request.
        #expect(agent.refusal(for: report, from: accepted(1000), atConnect: real, process: { _ in program }) != nil)
        // The agent both times, but not the same process or file.
        var later = real
        later.started = 150
        #expect(agent.refusal(for: report, from: accepted(1000), atConnect: real, process: { _ in later })?.contains("changed") == true)
        later = real
        later.executable = Self.file(Self.agentPath, mode: 0o700)
        #expect(agent.refusal(for: report, from: accepted(1000), atConnect: real, process: { _ in later })?.contains("changed") == true)
    }

    @Test func aReadAtConnectIsTakenOnceAndDroppedWhenOld() {
        let reads = PeerReads(keep: 1000)
        let first = accepted(1000, at: 100)
        let second = accepted(1000, at: 900)
        reads.record(first, Self.realAgent, now: 900)
        reads.record(second, nil, now: 950)
        #expect(reads.take(first) == Self.realAgent)
        #expect(reads.take(first) == nil)
        reads.record(first, Self.realAgent, now: 1000)
        // A connection that never sent its request is forgotten after `keep`.
        reads.record(accepted(1000, at: 2050), Self.realAgent, now: 2050)
        #expect(reads.count == 1 && reads.take(first) == nil && reads.take(second) == nil)
    }

    @Test func theAgentPeerIsTheRootOwnedAgentRunningItsOwnCode() {
        let paths: Set = [Self.agentPath]
        #expect(Self.realAgent.refusal(paths: paths, acceptedAt: 200) == nil)
        var other = Self.realAgent
        // A copy elsewhere, or the agent's file made writable or the user's.
        other.executable = Self.file("/home/u/corn-control-agent", owner: 1000)
        #expect(other.refusal(paths: paths, acceptedAt: 200)?.contains("/home/u/corn-control-agent") == true)
        other.executable = Self.file(Self.agentPath, mode: 0o777)
        #expect(other.refusal(paths: paths, acceptedAt: 200)?.contains("root-owned") == true)
        other.executable = Self.file(Self.agentPath, owner: 1000)
        #expect(other.refusal(paths: paths, acceptedAt: 200) != nil)
        other.executable = nil
        #expect(other.refusal(paths: paths, acceptedAt: 200) != nil)
        // A process that took the pid over after the connection was accepted is not the peer.
        #expect(Self.realAgent.refusal(paths: paths, acceptedAt: 99)?.contains("pid was reused") == true)
        #expect(Self.realAgent.refusal(paths: paths, acceptedAt: nil) != nil)
        // Traced, or its tracer unreadable.
        other = Self.realAgent
        other.tracer = 777
        #expect(other.refusal(paths: paths, acceptedAt: 200)?.contains("traced by pid 777") == true)
        other.tracer = nil
        #expect(other.refusal(paths: paths, acceptedAt: 200) != nil)
        // Code from a file the user could write (LD_PRELOAD into the home folder), a deleted file or a memfd.
        other = Self.realAgent
        other.code["/home/u/.cache/hook.so"] = Self.file("/home/u/.cache/hook.so", owner: 1000)
        #expect(other.refusal(paths: paths, acceptedAt: 200)?.contains("/home/u/.cache/hook.so") == true)
        other = Self.realAgent
        other.code["/memfd:x (deleted)"] = .some(nil)
        #expect(other.refusal(paths: paths, acceptedAt: 200)?.contains("memfd") == true)
    }

    @Test func executableMappingsAreTheFilesMappedWithExecute() {
        let maps = """
        55d0c0000000-55d0c0100000 r--p 00000000 08:02 131 /usr/local/bin/corn-control-agent
        55d0c0100000-55d0c0800000 r-xp 00100000 08:02 131 /usr/local/bin/corn-control-agent
        7f0000000000-7f0000100000 r-xp 00000000 08:02 77 /usr/lib/libc.so.6
        7f0000200000-7f0000300000 rw-p 00000000 00:00 0
        7f0000300000-7f0000301000 r-xp 00000000 00:01 9 /memfd:x (deleted)
        7f0000400000-7f0000401000 r-xp 00000000 08:02 99 /home/u/my lib.so
        7ffd00000000-7ffd00002000 r-xp 00000000 00:00 0 [vdso]
        """
        #expect(AgentPeer.executableMappings(maps) == ["/usr/local/bin/corn-control-agent", "/usr/lib/libc.so.6", "/memfd:x (deleted)", "/home/u/my lib.so"])
    }

    @Test func aRunningProcessIsReadFromProc() throws {
        // This test process: its start time is before now and its executable is read.
        let me = getpid()
        let peer = try #require(AgentPeer.read(me))
        #expect(peer.executable != nil)
        #expect(peer.tracer != nil)
        #expect(!peer.code.isEmpty)
        let now = PeerCredentials.bootTime()
        #expect(peer.started <= now)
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
