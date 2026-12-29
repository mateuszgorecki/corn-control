import Foundation
#if canImport(Glibc)
import Glibc
#endif

/// The daemon's side of the Unix socket. Every connection carries one framed request and gets one framed reply.
/// All socket work runs on a private queue, non-blocking, each connection with its own deadline: a client that
/// is slow, silent, sends too much or sends garbage costs one slot until its deadline and never holds up the
/// daemon or the other clients; one user's clients take at most `maxPerUser` slots, and root always finds one. The handler is called with whole requests only.
public final class SocketServer: @unchecked Sendable {
    public struct Limits: Sendable {
        /// How long a client has to send its whole request, and again how long it has to take the whole reply.
        public var timeout: TimeInterval
        /// The largest request taken.
        public var maxFrame: Int
        /// Connections served at once; more are closed at once.
        public var maxClients: Int
        /// Connections one user other than root holds at once.
        public var maxPerUser: Int
        /// Of `maxClients`, the connections only root may take: idle clients of other users never lock root out.
        public var reservedForRoot: Int

        public init(timeout: TimeInterval = 5, maxFrame: Int = Frame.maxSize, maxClients: Int = 64, maxPerUser: Int = 16,
                    reservedForRoot: Int = 8) {
            self.timeout = timeout
            self.maxFrame = maxFrame
            self.maxClients = maxClients
            self.maxPerUser = maxPerUser
            self.reservedForRoot = reservedForRoot
        }

        /// Whether a new connection from `uid` is taken while `open` connections are served, `mine` of them `uid`'s.
        public func admits(uid: UInt32, open: Int, mine: Int) -> Bool {
            if uid == 0 { return open < maxClients }
            return open < maxClients - reservedForRoot && mine < maxPerUser
        }
    }

    /// Decides on a connection when it is accepted: `nil` serves it, a payload is sent as the whole answer
    /// (a refusal) without reading the request.
    public typealias Admit = @Sendable (PeerCredentials) -> Data?
    /// Answers one request; `reply` may be called on any queue, once.
    public typealias Handle = @Sendable (Data, PeerCredentials, @escaping @Sendable (Data) -> Void) -> Void

    public let path: String
    let limits: Limits
    private let admit: Admit
    private let handle: Handle
    /// The payload sent for a request that is too large, or a reply that is.
    fileprivate let failure: @Sendable (String) -> Data
    private let fd: Int32
    let queue = DispatchQueue(label: "pl.mateusz.corncontrol.socket")
    private var source: DispatchSourceRead?
    private var connections: [ObjectIdentifier: Connection] = [:]

    /// Binds `path` (mode 666: who may talk is decided per connection from the kernel's credentials). A stale
    /// socket file is replaced; a live one (another daemon answering there) is an error.
    public init(path: String, limits: Limits = Limits(), admit: @escaping Admit,
                failure: @escaping @Sendable (String) -> Data, handle: @escaping Handle) throws {
        self.path = path
        self.limits = limits
        self.admit = admit
        self.failure = failure
        self.handle = handle
        try Self.removeStale(path)
        let fd = try UnixSocket.make()
        let bound = try UnixSocket.withAddress(path) { bind(fd, $0, $1) }
        guard bound == 0 else {
            let e = SocketError.errno("can't bind \(path)")
            close(fd)
            throw e
        }
        guard chmod(path, 0o666) == 0, listen(fd, 64) == 0 else {
            let e = SocketError.errno("can't listen on \(path)")
            close(fd)
            throw e
        }
        self.fd = fd
    }

    /// Starts accepting connections.
    public func start() {
        let s = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        s.setEventHandler { [weak self] in self?.acceptAll() }
        s.setCancelHandler { [fd] in close(fd) }
        s.resume()
        source = s
    }

    /// Connections being served now (for tests).
    public var activeConnections: Int { queue.sync { connections.count } }

    private static func removeStale(_ path: String) throws {
        var st = stat()
        guard lstat(path, &st) == 0 else { return }
        guard (st.st_mode & S_IFMT) == S_IFSOCK else { throw SocketError("\(path) exists and is not a socket") }
        if (try? SocketClient(path: path, timeout: 1).probe()) == true {
            throw SocketError("another daemon is answering on \(path)")
        }
        unlink(path)
    }

    private func acceptAll() {
        while true {
            // `accept4` needs `_GNU_SOURCE`, which Swift's Glibc module doesn't set: the flags are set after.
            let client = accept(fd, nil, nil)
            if client < 0 {
                if errno == EINTR || errno == ECONNABORTED { continue }
                return
            }
            _ = fcntl(client, F_SETFD, FD_CLOEXEC)
            _ = fcntl(client, F_SETFL, fcntl(client, F_GETFL) | O_NONBLOCK)
            guard let peer = UnixSocket.peer(client),
                  limits.admits(uid: peer.uid, open: connections.count, mine: connections.values.count(where: { $0.peer.uid == peer.uid }))
            else {
                close(client)
                continue
            }
            let c = Connection(fd: client, peer: peer, server: self)
            connections[ObjectIdentifier(c)] = c
            if let refusal = admit(peer) {
                c.start(reading: false)
                c.respond(refusal)
            } else {
                c.start(reading: true)
            }
        }
    }

    fileprivate func received(_ payload: Data, on c: Connection) {
        let peer = c.peer
        handle(payload, peer) { [weak self, c] reply in self?.queue.async { c.respond(reply) } }
    }

    fileprivate func ended(_ c: Connection) { connections[ObjectIdentifier(c)] = nil }

    deinit {
        if let source { source.cancel() } else { close(fd) }
        unlink(path)
    }
}

/// One client, from accept to close. Touched on the server's queue only.
private final class Connection: @unchecked Sendable {
    let fd: Int32
    let peer: PeerCredentials
    /// Weak: a server that is gone leaves its connections to their deadlines.
    private weak var server: SocketServer?
    private let queue: DispatchQueue
    private let limits: SocketServer.Limits
    private let failure: @Sendable (String) -> Data
    private var reader: FrameReader
    private var reply: Data?
    private var sent = 0
    private var readSource: DispatchSourceRead?
    private var writeSource: DispatchSourceWrite?
    private var timer: DispatchSourceTimer?
    /// Sources on `fd` not cancelled yet: the descriptor is closed only once none is left.
    private var liveSources = 0
    private var finished = false
    private var closed = false

    init(fd: Int32, peer: PeerCredentials, server: SocketServer) {
        self.fd = fd
        self.peer = peer
        self.server = server
        queue = server.queue
        limits = server.limits
        failure = server.failure
        reader = FrameReader(limit: server.limits.maxFrame)
    }

    func start(reading: Bool) {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.setEventHandler { [self] in finish() }
        t.schedule(deadline: .now() + limits.timeout)
        t.resume()
        timer = t
        guard reading else { return }
        let s = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        track(s)
        s.setEventHandler { [self] in readAvailable() }
        s.resume()
        readSource = s
    }

    private func track(_ s: DispatchSourceProtocol) {
        liveSources += 1
        s.setCancelHandler { [self] in
            liveSources -= 1
            closeIfDone()
        }
    }

    private func readAvailable() {
        var buffer = [UInt8](repeating: 0, count: 65536)
        while !finished, reply == nil {
            let n = recv(fd, &buffer, buffer.count, Int32(MSG_DONTWAIT))
            if n > 0 {
                do {
                    if let payload = try reader.append(buffer[..<n]) {
                        stopReading()
                        guard let server else { return finish() }
                        server.received(payload, on: self)
                        return
                    }
                } catch {
                    respond(failure("bad request: \(error)"))
                    return
                }
            } else if n < 0, errno == EINTR {
                continue
            } else if n < 0, errno == EAGAIN {
                return
            } else {
                // Closed before a whole request, or a read error: nothing to answer.
                return finish()
            }
        }
    }

    private func stopReading() {
        readSource?.cancel()
        readSource = nil
    }

    /// Sends `payload` as the whole answer, then closes; the client gets a fresh deadline to take it.
    func respond(_ payload: Data) {
        guard !finished, reply == nil else { return }
        stopReading()
        // Replies are bounded by the protocol's limit, not by the (possibly smaller) limit on requests.
        reply = (try? Frame.encode(payload))
            ?? (try? Frame.encode(failure("the reply is larger than \(Frame.maxSize) bytes"))) ?? Data()
        timer?.schedule(deadline: .now() + limits.timeout)
        flush()
    }

    private func flush() {
        guard let reply else { return }
        while sent < reply.count {
            let n = reply.withUnsafeBytes { send(fd, $0.baseAddress! + sent, reply.count - sent, Int32(MSG_NOSIGNAL | MSG_DONTWAIT)) }
            if n > 0 {
                sent += n
            } else if n < 0, errno == EINTR {
                continue
            } else if n < 0, errno == EAGAIN {
                if writeSource == nil {
                    let s = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: queue)
                    track(s)
                    s.setEventHandler { [self] in flush() }
                    s.resume()
                    writeSource = s
                }
                return
            } else {
                break
            }
        }
        finish()
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        timer?.cancel()
        readSource?.cancel()
        writeSource?.cancel()
        server?.ended(self)
        closeIfDone()
    }

    private func closeIfDone() {
        guard finished, liveSources == 0, !closed else { return }
        closed = true
        close(fd)
    }
}

extension SocketClient {
    /// Whether something accepts connections at `path`.
    func probe() throws -> Bool {
        let fd = try UnixSocket.make()
        defer { close(fd) }
        let r = try UnixSocket.withAddress(path) { connect(fd, $0, $1) }
        return r == 0 || errno == EAGAIN
    }
}
