import CornCore
import Foundation

/// Keeps the resolver's files in step with the filters, their lists and the blocks blocking now: fetches
/// list sources when due (conditional requests, last good copy kept on failure) and rewrites the files in
/// `<store>/resolver` when their contents change. A filter change that loosens what the resolver blocks
/// waits out the cooldown first (`ResolverCooldown`). The resolver itself (config, service, pf) is kept up
/// by a `ResolverGuard` on its own queue, since its system calls block, and so are the browser policies
/// (`PolicyGuard`, after each guard pass). Everything else runs on `queue`.
final class ResolverService: @unchecked Sendable {
    /// How often the block domains, due lists and waiting changes are checked.
    static let interval: TimeInterval = 2
    /// How often the guard checks the service, pf and the DNS settings without a change.
    static let guardInterval: TimeInterval = 30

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

    private let paths: ResolverPaths
    private var cooldown: ResolverCooldown
    private let cooldownLength: TimeInterval
    private let resolverGuard: ResolverGuard
    /// Writes the browser policies; `nil` in dev mode (no system).
    private let policyGuard: PolicyGuard?
    private let guardQueue = DispatchQueue(label: "pl.mateusz.corncontrol.daemon.resolver")
    /// The guard's state, read on `queue` for status replies.
    private var guardState: ResolverStatus.State
    private var lastGuardPass: Date?
    /// The daemon's trusted and observed time; safe to call from any queue.
    private let instant: @Sendable () -> (date: Date, observed: TimeInterval)

    /// `system` nil: dev mode, only files are written and no browser policy. `policies`: the preference
    /// domains written while Protection is on. `cooldown`: how long a loosening change waits.
    init(queue: DispatchQueue, store: URL, names: ResolverNames = .production, system: (any ResolverSystem & PolicySystem)?,
         policies: [DomainPolicy] = BrowserPolicies.production, cooldown: TimeInterval = ResolverCooldown.standard,
         instant: @escaping @Sendable () -> (date: Date, observed: TimeInterval),
         inputs: @escaping () -> (filters: [Filter], blockDomains: Set<String>)) {
        self.queue = queue
        self.instant = instant
        self.inputs = inputs
        let dir = Directory(store: store)
        cache = ListCache(directory: dir.lists)
        cache.load()
        paths = ResolverPaths(store: store, names: names)
        writer = ResolverWriter(directory: dir.resolver, flags: system?.flags)
        cooldownLength = cooldown
        self.cooldown = Self.loadCooldown(paths.cooldownState)
        resolverGuard = ResolverGuard(paths: paths, system: system)
        resolverGuard.log = { say($0) }
        policyGuard = system.map { PolicyGuard(paths: PolicyPaths(store: store), targets: policies, system: $0) }
        policyGuard?.log = { say($0) }
        guardState = resolverGuard.state
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 300
        session = URLSession(configuration: config)
    }

    private func now() -> Date { instant().date }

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

    /// The resolver's state, the loosening changes waiting and the downloads of the configured lists. Call
    /// on `queue`.
    func status() -> ResolverStatus {
        dispatchPrecondition(condition: .onQueue(queue))
        let names = Dictionary((cooldown.enforced ?? []).map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
        let waiting = cooldown.appliesAt(cooldown: cooldownLength)
            .map { ResolverStatus.Waiting(filter: names[$0.key] ?? $0.key.uuidString, at: $0.value) }
            .sorted { ($0.at, $0.filter) < ($1.at, $1.filter) }
        let configured = Set(inputs().filters.flatMap(\.sources))
        let lists = cache.records.values.filter { configured.contains($0.source) }.map(ListStatus.init)
            .sorted { ($0.source.url, $0.source.format.rawValue) < ($1.source.url, $1.source.format.rawValue) }
        return ResolverStatus(state: guardState, waiting: waiting, lists: lists)
    }

    /// Fetches due sources (every source that is on when `refreshAll`) and rewrites the files if the
    /// enforced filters, a list or the block domains changed. Call on `queue`.
    func sync(refreshAll: Bool = false) {
        dispatchPrecondition(condition: .onQueue(queue))
        let (now, observed) = instant()
        let (desired, blockDomains) = inputs()
        if cooldown.update(desired: desired, at: now, observed: observed, cooldown: cooldownLength) { saveCooldown() }
        let filters = cooldown.enforced ?? desired
        // Lists of filters still enforced (a switched-off filter's lists stay until its cooldown ends).
        let sources = Set(filters.filter(\.enabled).flatMap(\.sources))
        for s in sources where !inFlight.contains(s) && (refreshAll || cache.isDue(s, at: now)) { fetch(s) }
        // Keep only the lists of filters that are on in memory.
        let dropped = entries.keys.filter { !sources.contains($0) }
        for s in dropped { entries[s] = nil }

        if let r = rendered, r.filters == filters, r.blockDomains == blockDomains {
            if lastGuardPass.map({ now.timeIntervalSince($0) >= Self.guardInterval }) ?? true { pass(filters, reload: false) }
            return
        }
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
            pass(filters, reload: written.contains(where: ResolverFiles.servedFiles.contains))
        } catch {
            say("can't write the resolver files in \(writer.directory.path): \(error)")
            rendered = nil
        }
    }

    /// Hands the enforced resolver settings to the guard. A pass asked for while one runs is folded into
    /// one that runs after it. Call on `queue`.
    private func pass(_ filters: [Filter], reload: Bool) {
        pass(settings: filters.first { $0.enabled && $0.resolver != nil }?.resolver, reload: reload)
    }

    private func pass(settings: ResolverSettings?, reload: Bool) {
        lastGuardPass = now()
        if guardBusy {
            queuedPass = (settings, reload || (queuedPass?.reload ?? false))
            return
        }
        guardBusy = true
        guardQueue.async { [self] in
            let before = resolverGuard.state
            resolverGuard.reconcile(settings: settings, reload: reload, at: now())
            let state = resolverGuard.state
            if state != before { say("resolver: \(ResolverStatus(state: state).summary)") }
            // Protection on (its filter enforced, cooldown included) means the policies are kept; the
            // 30-second pass also puts back files the system cleared at boot.
            if let policyGuard {
                let before = policyGuard.state
                policyGuard.reconcile(protection: settings != nil)
                if policyGuard.state != before { say("browser policies: \(policyGuard.state.summary)") }
            }
            queue.async { [self] in
                guardState = state
                guardBusy = false
                if let next = queuedPass {
                    queuedPass = nil
                    pass(settings: next.settings, reload: next.reload)
                }
            }
        }
    }

    private var guardBusy = false
    private var queuedPass: (settings: ResolverSettings?, reload: Bool)?

    private static func loadCooldown(_ url: URL) -> ResolverCooldown {
        guard let data = try? Data(contentsOf: url) else { return ResolverCooldown() }
        do {
            return try JSONDecoder().decode(ResolverCooldown.self, from: data)
        } catch {
            say("can't read \(url.path) (\(error)); the configured filters apply as they are")
            return ResolverCooldown()
        }
    }

    private func saveCooldown() {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try AtomicFile.write(try encoder.encode(cooldown), to: paths.cooldownState, mode: 0o600)
        } catch {
            say("can't save \(paths.cooldownState.path): \(error)")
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
        let outcome = cache.apply(result, for: source, at: now())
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
