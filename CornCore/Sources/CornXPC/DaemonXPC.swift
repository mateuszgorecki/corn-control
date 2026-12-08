import CornCore
import Foundation

/// The daemon's XPC interface. Requests and replies travel as JSON (`DaemonWire`) so the
/// Objective-C surface stays one method.
@objc(CornDaemonXPC) public protocol CornDaemonXPC {
    func handle(_ request: Data, withReply reply: @escaping @Sendable (Data) -> Void)
}

/// Where a client finds the daemon.
public struct DaemonEndpoint: Hashable, Sendable {
    public var serviceName: String
    /// The production daemon lives in the system domain and needs a privileged connection.
    public var privileged: Bool

    /// Mach service of the root LaunchDaemon.
    public static let production = DaemonEndpoint(serviceName: "pl.mateusz.corncontrol.daemon", privileged: true)

    /// Mach service of a dev daemon serving the store in `directory` (one per directory).
    public static func dev(directory: URL) -> DaemonEndpoint {
        DaemonEndpoint(serviceName: "pl.mateusz.corncontrol.daemon.dev." + fnv1a(devPath(directory)), privileged: false)
    }

    /// The canonical form of a dev directory, so `/tmp/x` and `/private/tmp/x/` name the same daemon.
    public static func devPath(_ directory: URL) -> String {
        directory.standardizedFileURL.resolvingSymlinksInPath().path
    }

    static func fnv1a(_ s: String) -> String {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in s.utf8 { h = (h ^ UInt64(byte)) &* 0x0000_0100_0000_01b3 }
        return String(h, radix: 16)
    }
}

public struct DaemonClientError: Error, CustomStringConvertible {
    public var description: String
}

/// Synchronous client for `cornctl` and the agent.
public struct DaemonClient: DaemonConnection {
    public var serviceName: String { endpoint.serviceName }
    public var endpoint: DaemonEndpoint
    public var timeout: TimeInterval

    public init(endpoint: DaemonEndpoint, timeout: TimeInterval = 10) {
        self.endpoint = endpoint
        self.timeout = timeout
    }

    public func send(_ request: DaemonRequest) throws -> DaemonReply {
        let connection = NSXPCConnection(machServiceName: endpoint.serviceName, options: endpoint.privileged ? .privileged : [])
        connection.remoteObjectInterface = NSXPCInterface(with: CornDaemonXPC.self)
        connection.resume()
        defer { connection.invalidate() }

        let box = ReplyBox()
        // Asynchronous proxy: `handle` returns at once and the timed wait below bounds the whole request.
        let proxy = connection.remoteObjectProxyWithErrorHandler { error in
            box.set(.failure(DaemonClientError(description: "can't reach corn-controld (\(endpoint.serviceName)): \(error.localizedDescription)")))
        }
        guard let daemon = proxy as? CornDaemonXPC else {
            throw DaemonClientError(description: "unexpected XPC proxy type")
        }
        daemon.handle(try DaemonWire.encode(request)) { data in box.set(.success(data)) }
        guard let result = box.wait(timeout: timeout) else {
            throw DaemonClientError(description: "corn-controld (\(endpoint.serviceName)) did not answer in \(Int(timeout)) s")
        }
        return try DaemonWire.decode(DaemonReply.self, from: result.get())
    }
}

/// Holds the first reply or error from XPC callbacks.
final class ReplyBox: @unchecked Sendable {
    private let lock = NSCondition()
    private var result: Result<Data, DaemonClientError>?

    func set(_ r: Result<Data, DaemonClientError>) {
        lock.lock()
        if result == nil { result = r }
        lock.signal()
        lock.unlock()
    }

    func wait(timeout: TimeInterval) -> Result<Data, DaemonClientError>? {
        lock.lock()
        defer { lock.unlock() }
        let deadline = Date().addingTimeInterval(timeout)
        while result == nil && lock.wait(until: deadline) {}
        return result
    }
}
