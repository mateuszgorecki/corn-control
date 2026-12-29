// Ported from Daemon/Sources/NetworkTimeCheck.swift (URLSession lives in FoundationNetworking on Linux).
import CornCore
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Asks network time (`NetworkTime`) while the trusted clock holds what a reboot would otherwise end, and
/// hands each answer to `TrustedTime.confirm`. Tries again with a growing wait while no source answers
/// (offline boots keep the holds, the stricter fallback). All its state is touched on `queue`.
final class NetworkTimeCheck: @unchecked Sendable {
    private let queue: DispatchQueue
    private let time: TrustedTime
    /// Called on `queue` after a confirmation with how far trusted time went back.
    private let confirmed: (TimeInterval) -> Void
    private let session: URLSession
    private var failures = 0
    private var running = false

    init(queue: DispatchQueue, time: TrustedTime, confirmed: @escaping (TimeInterval) -> Void) {
        self.queue = queue
        self.time = time
        self.confirmed = confirmed
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.urlCache = nil
        config.httpShouldSetCookies = false
        config.timeoutIntervalForRequest = NetworkTime.timeout
        config.timeoutIntervalForResource = NetworkTime.timeout
        session = URLSession(configuration: config)
    }

    /// Starts asking if there are holds; does nothing while a round runs or is waiting.
    func start() {
        queue.async {
            guard !self.running, !self.time.holds.isEmpty else { return }
            self.running = true
            self.ask(NetworkTime.sources[...])
        }
    }

    /// Asks the first of `sources`, then the next one if it doesn't answer with a date. On `queue`.
    private func ask(_ sources: ArraySlice<URL>) {
        guard !time.holds.isEmpty else { running = false; return }
        guard let url = sources.first else {
            failures += 1
            let wait = NetworkTime.retryDelay(after: failures)
            if failures == 1 { say("no network time yet; asking again every \(Int(wait)) s or more while offline") }
            queue.asyncAfter(deadline: .now() + wait) { self.ask(NetworkTime.sources[...]) }
            return
        }
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        session.dataTask(with: request) { [self] _, response, error in
            let monotonic = TrustedTime.monotonic()
            let http = response as? HTTPURLResponse
            let date = NetworkTime.date(header: http?.value(forHTTPHeaderField: "Date"), age: http?.value(forHTTPHeaderField: "Age"))
            queue.async { [self] in
                guard let date else {
                    logInfo("network time: no date from \(url.host ?? "?"): \(String(describing: error))")
                    ask(sources.dropFirst())
                    return
                }
                running = false
                failures = 0
                guard !time.holds.isEmpty else { return }
                confirmed(time.confirm(network: date, monotonic: monotonic))
            }
        }.resume()
    }
}
