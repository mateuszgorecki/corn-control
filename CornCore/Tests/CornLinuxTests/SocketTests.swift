import CornCore
@testable import CornSocket
@testable import corn_controld
import Foundation
import Glibc
import Testing

/// The socket end to end: a real server on a socket in a temporary folder, real and raw clients.
@Suite(.serialized) struct SocketTests {
    let folder: URL

    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("corn-socket-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    var path: String { folder.appendingPathComponent("daemon.sock").path }

    /// A server that answers every request with `.done` naming it, refusing `refuse` peers.
    func server(timeout: TimeInterval = 5, maxFrame: Int = Frame.maxSize, maxPerUser: Int = 16, refuse: Bool = false) throws -> SocketServer {
        let s = try SocketServer(
            path: path, limits: .init(timeout: timeout, maxFrame: maxFrame, maxPerUser: maxPerUser),
            admit: { _ in refuse ? try? DaemonWire.encode(DaemonReply.refused("not you")) : nil },
            failure: { (try? DaemonWire.encode(DaemonReply.failed($0))) ?? Data() },
            handle: { data, _, reply in
                let answer: DaemonReply = (try? DaemonWire.decode(DaemonRequest.self, from: data)).map { .done("\($0)") }
                    ?? .failed("bad request")
                reply((try? DaemonWire.encode(answer)) ?? Data())
            })
        s.start()
        return s
    }

    /// A connected raw socket.
    func raw() throws -> Int32 {
        let fd = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
        let r = try UnixSocket.withAddress(path) { connect(fd, $0, $1) }
        #expect(r == 0)
        return fd
    }

    func readReply(_ fd: Int32) throws -> DaemonReply? {
        var reader = FrameReader()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = recv(fd, &buffer, buffer.count, 0)
            if n <= 0 { return nil }
            if let payload = try reader.append(buffer[..<n]) { return try DaemonWire.decode(DaemonReply.self, from: payload) }
        }
    }

    @Test func aRequestGetsItsReply() throws {
        let s = try server()
        let reply = try SocketClient(path: path).send(.status)
        #expect(reply == .done("status"))
        withExtendedLifetime(s) {}
    }

    @Test func aRequestSplitIntoPiecesIsAnswered() throws {
        let s = try server()
        let fd = try raw()
        defer { close(fd) }
        let frame = try Frame.encode(DaemonWire.encode(DaemonRequest.snapshot))
        for byte in frame {
            _ = [byte].withUnsafeBytes { send(fd, $0.baseAddress, 1, 0) }
            usleep(2000)
        }
        #expect(try readReply(fd) == .done("snapshot"))
        withExtendedLifetime(s) {}
    }

    @Test func anOversizedRequestIsRefusedWithoutReadingIt() throws {
        let s = try server(maxFrame: 64)
        let fd = try raw()
        defer { close(fd) }
        _ = [UInt8]([0, 1, 0, 0]).withUnsafeBytes { send(fd, $0.baseAddress, 4, 0) }
        guard case let .failed(why) = try readReply(fd) else { Issue.record("no failure reply"); return }
        #expect(why.contains("over the limit"))
        withExtendedLifetime(s) {}
    }

    @Test func aMalformedRequestIsAnsweredAsSuch() throws {
        let s = try server()
        #expect(try SocketClient(path: path).exchange(Data("{not json".utf8)) == DaemonWire.encode(DaemonReply.failed("bad request")))
        withExtendedLifetime(s) {}
    }

    @Test func aSilentClientDoesNotHoldUpOthersAndIsDropped() throws {
        let s = try server(timeout: 0.5)
        let silent = try raw()
        defer { close(silent) }
        let partial = try raw()
        defer { close(partial) }
        _ = [UInt8]([0, 0, 0, 50, 1, 2]).withUnsafeBytes { send(partial, $0.baseAddress, 6, 0) }
        let started = Date()
        #expect(try SocketClient(path: path).send(.status) == .done("status"))
        #expect(Date().timeIntervalSince(started) < 0.4)
        // Both are closed at their deadline: a read sees the end.
        var byte: UInt8 = 0
        #expect(recv(silent, &byte, 1, 0) == 0)
        #expect(recv(partial, &byte, 1, 0) == 0)
        #expect(s.activeConnections == 0)
    }

    @Test func rootAlwaysFindsASlotAndOneUserTakesFew() {
        let limits = SocketServer.Limits(maxClients: 6, maxPerUser: 3, reservedForRoot: 2)
        #expect(limits.admits(uid: 1000, open: 2, mine: 2))
        #expect(!limits.admits(uid: 1000, open: 3, mine: 3))
        #expect(limits.admits(uid: 1001, open: 3, mine: 0))
        // The last two slots are root's.
        #expect(!limits.admits(uid: 1001, open: 4, mine: 1))
        #expect(limits.admits(uid: 0, open: 5, mine: 3))
        #expect(!limits.admits(uid: 0, open: 6, mine: 6))
    }

    @Test func oneUsersIdleClientsDontUseUpTheSlots() throws {
        let s = try server(maxPerUser: 2)
        let first = try raw()
        let second = try raw()
        defer { close(second) }
        let end = Date().addingTimeInterval(2)
        while s.activeConnections < 2, Date() < end { usleep(10000) }
        #expect(s.activeConnections == 2)
        // A third connection of the same user is closed at once, not held until a deadline.
        let third = try raw()
        defer { close(third) }
        var timeout = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(third, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var byte: UInt8 = 0
        #expect(recv(third, &byte, 1, 0) == 0)
        #expect(s.activeConnections == 2)
        // Once one idle client goes, the user is served again.
        close(first)
        let freed = Date().addingTimeInterval(2)
        while s.activeConnections > 1, Date() < freed { usleep(10000) }
        #expect(try SocketClient(path: path).send(.status) == .done("status"))
    }

    @Test func aRefusedPeerIsToldWhy() throws {
        let s = try server(refuse: true)
        #expect(try SocketClient(path: path).send(.status) == .refused("not you"))
        withExtendedLifetime(s) {}
    }

    @Test func aClientGivesUpOnASilentDaemon() throws {
        // A listening socket nobody serves: the connection is queued, the request is never answered.
        let fd = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
        defer { close(fd) }
        _ = try UnixSocket.withAddress(path) { bind(fd, $0, $1) }
        listen(fd, 4)
        let started = Date()
        #expect(throws: SocketError.self) { try SocketClient(path: path, timeout: 0.3).send(.status) }
        #expect(Date().timeIntervalSince(started) < 2)
    }

    @Test func aLiveSocketIsNotTakenOverButAStaleOneIs() throws {
        let s = try server()
        #expect(throws: SocketError.self) { try SocketServer(path: path, admit: { _ in nil }, failure: { _ in Data() }, handle: { _, _, _ in }) }
        withExtendedLifetime(s) {}
        // A socket file left by a daemon that died is replaced.
        let fd = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
        let stale = folder.appendingPathComponent("stale.sock").path
        _ = try UnixSocket.withAddress(stale) { bind(fd, $0, $1) }
        close(fd)
        _ = try SocketServer(path: stale, admit: { _ in nil }, failure: { _ in Data() }, handle: { _, _, _ in })
    }

    @Test func theDaemonAnswersAMalformedRequestTakesFiltersAndRefusesTheMigration() throws {
        let store = Store(directory: folder.appendingPathComponent("store"))
        let service = try DaemonService(store: store, access: { PeerPolicy(daemonUID: getuid(), owner: nil, agent: .anyClient) },
                                        time: TrustedTime(store: store), presets: true)
        let s = try SocketServer(path: path, admit: { service.admit($0) }, failure: { _ in Data() },
                                 handle: { service.handle($0, from: $1, reply: $2) })
        s.start()
        let client = SocketClient(path: path)
        guard case let .failed(why) = try DaemonWire.decode(DaemonReply.self, from: client.exchange(Data("[]".utf8))) else {
            Issue.record("no failure for a malformed request"); return
        }
        #expect(why.hasPrefix("bad request"))
        guard case let .failed(migration) = try client.send(.migrateFromScript) else { Issue.record("the migration pretended to work"); return }
        #expect(migration.contains("macOS only"))
        // A store without filters got the built-in ones, as on macOS but all off, and filter requests are served.
        guard case let .snapshot(state) = try client.send(.snapshot) else { Issue.record("no snapshot"); return }
        #expect(state.configuration.filters.map(\.id) == Filter.presets.map(\.id))
        #expect(state.configuration.filters.allSatisfy { !$0.enabled })
        #expect(Filter.presets.contains { $0.enabled }, "the presets themselves stay as macOS starts them")
        guard case .done = try client.send(.setFilterEnabled(filter: Filter.adsID.uuidString, enabled: true)) else {
            Issue.record("a filter request was refused"); return
        }
        guard case .status = try client.send(.status) else { Issue.record("no status"); return }
    }

    @Test func theDaemonLeavesAStoreWithFiltersAsItIs() throws {
        let store = Store(directory: folder.appendingPathComponent("store"))
        var adult = Filter.adult
        adult.enabled = true
        let saved = DaemonState(configuration: Configuration(filters: [adult, Filter.protection]))
        try store.save(saved)
        _ = try DaemonService(store: store, access: { PeerPolicy(daemonUID: getuid(), owner: nil, agent: .anyClient) },
                              time: TrustedTime(store: store), presets: true)
        #expect(try store.load().configuration == saved.configuration)
    }
}
