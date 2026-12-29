#if os(Linux)
import CornCore
import CornSocket
import Foundation

// On Linux `cornctl` reaches corn-controld over its Unix socket (`CornSocket`) under the names the macOS
// XPC client has, so the commands are the same code.

/// Where a client finds the daemon.
struct DaemonEndpoint {
    var path: String

    static let production = DaemonEndpoint(path: DaemonSocket.production)

    /// The dev daemon serving the store in `directory`.
    static func dev(directory: URL) -> DaemonEndpoint { DaemonEndpoint(path: DaemonSocket.dev(directory: directory)) }
}

/// The socket client for `endpoint`.
struct DaemonClient: DaemonConnection {
    private let socket: SocketClient

    var serviceName: String { socket.serviceName }

    init(endpoint: DaemonEndpoint) {
        socket = SocketClient(path: endpoint.path)
    }

    func send(_ request: DaemonRequest) throws -> DaemonReply { try socket.send(request) }
}

/// App rules `list` must not present as enforced here (`LinuxAppRules`).
func linuxRuleNotes(_ block: Block) -> [String] {
    block.apps.compactMap { rule in
        LinuxAppRules.notEnforced(rule).map { "  not enforced on Linux: \(Describe.app(rule)) (\($0))" }
    }
}
#endif
