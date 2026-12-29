import CornCore
import Foundation

#if !canImport(CornXPC)
// Without XPC (Linux) there is no daemon to reach yet: the commands that read a configuration file work, and
// the ones that need the daemon say so.

/// Where a client finds the daemon.
struct DaemonEndpoint {
    static let production = DaemonEndpoint()

    static func dev(directory: URL) -> DaemonEndpoint { DaemonEndpoint() }
}

/// A client that has no daemon to ask.
struct DaemonClient: DaemonConnection {
    var serviceName: String { "corn-controld" }

    init(endpoint: DaemonEndpoint) {}

    func send(_ request: DaemonRequest) throws -> DaemonReply {
        throw Failure(description: "this needs the corn-control daemon, which isn't available on this platform yet "
            + "(`cornctl policy --config FILE` works without it)")
    }
}
#endif
