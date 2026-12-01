import CornCore
import Foundation

/// Keeps the resolver's files in step with the filters, their lists and the blocks blocking now: fetches
/// list sources when due (conditional requests, last good copy kept on failure) and rewrites the files in
/// `<store>/resolver` when their contents change. Everything runs on `queue`.
final class ResolverService: @unchecked Sendable {
    /// How often the block domains and due lists are checked.
    static let interval: TimeInterval = 2

    private let queue: DispatchQueue
    private var cache: ListCache
    private let writer: ResolverWriter
    /// The filters and the pure domains of blocking blocks, read from the daemon's state on `queue`.
    private let inputs: () -> (filters: [Filter], blockDomains: Set<String>)
    /// Parsed entries of the last good copy per source that is on.
    private var entries: [ListSource: [String]] = [:]
    private var inFlight: Set<ListSource> = []
    /// What the files on disk were rendered from; `nil` forces a render.
    private var rendered: (filters: [Filter], blockDomains: Set<String>)?
    private let session: URLSession
    private var timer: DispatchSourceTimer?

    init(queue: DispatchQueue, store: Directory, inputs: @escaping () -> (filters: [Filter], blockDomains: Set<String>)) {
        self.queue = queue
        self.inputs = inputs
        cache = ListCache(directory: store.lists)
        cache.load()
        writer = ResolverWriter(directory: store.resolver)
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 300
        session = URLSession(configuration: config)
    }

    /// Where the lists and the resolver files live under the daemon's store.
    struct Directory {
        var lists: URL
        var resolver: URL

        init(store: URL) {
            lists = store.appendingPathComponent("lists", isDirectory: true)
            resolver = store.appendingPathComponent("resolver", isDirectory: true)
        }
    }

    func start() {
        queue.async { [self] in
            sync()
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + Self.interval, repeating: Self.interval, leeway: .milliseconds(200))
            t.setEventHandler { [weak self] in self?.sync() }
            t.resume()
            timer = t
        }
    }

    /// Fetches due sources (every source that is on when `refreshAll`) and rewrites the files if the filters,
    /// a list or the block domains changed. Call on `queue`.
    func sync(refreshAll: Bool = false) {
        dispatchPrecondition(condition: .onQueue(queue))
        let now = Date()
        let (filters, blockDomains) = inputs()
        let sources = Set(filters.filter(\.enabled).flatMap(\.sources))
        for s in sources where !inFlight.contains(s) && (refreshAll || cache.isDue(s, at: now)) { fetch(s) }
        // Keep only the lists of filters that are on in memory.
        let dropped = entries.keys.filter { !sources.contains($0) }
        for s in dropped { entries[s] = nil }

        if let r = rendered, r.filters == filters, r.blockDomains == blockDomains { return }
        render(filters: filters, blockDomains: blockDomains)
    }

    private func render(filters: [Filter], blockDomains: Set<String>) {
        let files = ResolverFiles.render(filters: filters, lists: { [self] s in
            if let e = entries[s] { return e }
            guard let e = cache.entries(s) else { return nil }
            entries[s] = e
            return e
        }, blockDomains: blockDomains)
        do {
            let written = try writer.write(files)
            if !written.isEmpty { say("resolver files written: \(written.joined(separator: ", "))") }
            rendered = (filters, blockDomains)
        } catch {
            say("can't write the resolver files in \(writer.directory.path): \(error)")
            rendered = nil
        }
    }

    private func fetch(_ source: ListSource) {
        guard let url = URL(string: source.url) else { return }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        if let r = cache.records[source], r.fetchedAt != nil, FileManager.default.fileExists(atPath: cache.copyURL(source).path) {
            if let etag = r.etag { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
            if let modified = r.lastModified { request.setValue(modified, forHTTPHeaderField: "If-Modified-Since") }
        }
        inFlight.insert(source)
        let task = session.dataTask(with: request)
        task.delegate = CappedDownload(limit: ListCache.maxSize) { [weak self] result in
            guard let self else { return }
            self.queue.async { self.finish(source, result) }
        }
        task.resume()
    }

    private func finish(_ source: ListSource, _ result: ListFetch) {
        inFlight.remove(source)
        let outcome = cache.apply(result, for: source, at: Date())
        if let problem = cache.indexError { say(problem) }
        switch outcome {
        case let .updated(list):
            say("list \(source.url): \(list.count) entries")
            entries[source] = list
            rendered = nil
            sync()
        case .unchanged:
            say("list \(source.url): not modified")
        case let .kept(why):
            say("list \(source.url): \(why); keeping the last good copy")
        }
    }
}

/// Collects one download and cancels it once it passes `limit` bytes, so a huge or endless list never
/// fills memory.
final class CappedDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let limit: Int
    private let done: @Sendable (ListFetch) -> Void
    private var data = Data()
    private var tooLarge = false

    init(limit: Int, done: @escaping @Sendable (ListFetch) -> Void) {
        self.limit = limit
        self.done = done
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if response.expectedContentLength > Int64(limit) {
            tooLarge = true
            completionHandler(.cancel)
        } else {
            completionHandler(.allow)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        guard !tooLarge else { return }
        if data.count + chunk.count > limit {
            tooLarge = true
            data = Data()
            dataTask.cancel()
        } else {
            data.append(chunk)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        if tooLarge {
            done(.failed("the download is larger than \(limit >> 20) MiB"))
        } else if let error {
            done(.failed(error.localizedDescription))
        } else if let http = task.response as? HTTPURLResponse {
            switch http.statusCode {
            case 304: done(.notModified)
            case 200..<300:
                done(.body(data, etag: http.value(forHTTPHeaderField: "ETag"),
                           lastModified: http.value(forHTTPHeaderField: "Last-Modified")))
            default: done(.failed("HTTP \(http.statusCode)"))
            }
        } else {
            done(.failed("no HTTP response"))
        }
    }
}
