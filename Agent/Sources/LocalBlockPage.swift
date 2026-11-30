import Foundation
import Network

/// Serves `blocked.html` on `127.0.0.1` for browsers that refuse a scripted `file://` URL.
/// Answers `GET /blocked.html[?…]` only; everything else gets 404. Loopback only, no other files.
final class LocalBlockPage: @unchecked Sendable {
    private let listener: NWListener
    private let html: Data
    private let queue = DispatchQueue(label: "pl.mateusz.corncontrol.agent.blockpage")

    /// The page's URL once listening.
    private(set) var base: URL?

    init?(html: Data) {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        params.acceptLocalOnly = true
        guard let l = try? NWListener(using: params) else { return nil }
        listener = l
        self.html = html
    }

    /// Starts listening and waits up to two seconds for the port.
    func start() -> URL? {
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready, .failed, .cancelled: ready.signal()
            default: break
            }
        }
        listener.newConnectionHandler = { [self] connection in serve(connection) }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 2) == .success, let port = listener.port?.rawValue else { return nil }
        base = URL(string: "http://127.0.0.1:\(port)/blocked.html")
        return base
    }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [self] data, _, _, _ in
            let line = data.flatMap { String(data: $0.prefix(2048), encoding: .utf8) }?.split(separator: "\r\n").first ?? ""
            let parts = line.split(separator: " ")
            let ok = parts.count >= 2 && parts[0] == "GET" && (parts[1] == "/blocked.html" || parts[1].hasPrefix("/blocked.html?"))
            let body = ok ? html : Data("not found\n".utf8)
            let head = "HTTP/1.1 \(ok ? "200 OK" : "404 Not Found")\r\n"
                + "Content-Type: \(ok ? "text/html" : "text/plain"); charset=utf-8\r\n"
                + "Content-Length: \(body.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in connection.cancel() })
        }
    }
}
