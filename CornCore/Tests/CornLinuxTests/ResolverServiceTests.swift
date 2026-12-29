import CornCore
@testable import corn_controld
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing

/// Downloads that end only when the test says so.
final class HeldDownloads: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [@Sendable (ListFetch) -> Void] = []

    func start(_ request: URLRequest, _ done: @escaping @Sendable (ListFetch) -> Void) { lock.withLock { pending.append(done) } }
    var count: Int { lock.withLock { pending.count } }
    func finishAll(_ result: ListFetch) { for done in lock.withLock({ pending }) { done(result) } }
}

/// A flag the service reads on its queue.
final class Flag: @unchecked Sendable {
    var on = false
}

/// The Linux `ResolverService` in dev mode (no system) over a temporary store, with held downloads.
struct ServiceWorld {
    let dir: URL
    let store: URL
    let queue = DispatchQueue(label: "corn-control.test.resolver")
    let downloads = HeldDownloads()
    let uninstalled = Flag()
    let service: ResolverService

    init(cleanUp: (() throws -> Void)? = nil) {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("corn-resolver-service-\(UUID().uuidString)")
        store = dir.appendingPathComponent("store")
        let filter = Filter(name: "Lists", sources: [ListSource(url: "https://lists.example/hosts.txt", format: .hosts)])
        let downloads = downloads, uninstalled = uninstalled
        service = ResolverService(queue: queue, paths: .linux(store: store), system: nil, cleanUp: cleanUp,
                                  instant: { (Date(timeIntervalSince1970: 1_800_000_000), 0) },
                                  uninstalled: { uninstalled.on }, download: { downloads.start($0, $1) }) { ([filter], []) }
    }

    func remove() { try? FileManager.default.removeItem(at: dir) }

    /// Runs `takeDown` and waits for its outcome.
    func takeDown() -> Bool {
        let done = DispatchSemaphore(value: 0)
        let removed = Flag()
        queue.sync { service.takeDown { removed.on = $0; done.signal() } }
        done.wait()
        return removed.on
    }

    func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: store.appendingPathComponent(path).path) }
}

@Suite struct ResolverServiceTests {
    @Test func aDownloadFromBeforeTheTeardownWritesNoListAfterIt() {
        let w = ServiceWorld()
        defer { w.remove() }
        w.queue.sync { w.service.sync() }
        #expect(w.downloads.count == 1)
        #expect(w.exists("resolver"))
        w.uninstalled.on = true
        #expect(w.takeDown())
        #expect(!w.exists("resolver") && !w.exists("lists"))
        // The download ends after the teardown (a failed one is recorded in the index too), then a tombstone pass runs.
        w.downloads.finishAll(.failed("timed out"))
        w.queue.sync {}
        w.queue.sync { w.service.sync() }
        #expect(!w.exists("lists/index.json"))
        #expect(!w.exists("lists"))
    }

    @Test func theUninstallWaitsWhileWhatIsOutsideTheStoreCantBeRemoved() {
        let fails = Flag()
        fails.on = true
        let w = ServiceWorld { if fails.on { throw ResolverFailure("systemctl clean failed") } }
        defer { w.remove() }
        w.queue.sync { w.service.sync() }
        w.uninstalled.on = true
        #expect(!w.takeDown())
        #expect(w.exists("resolver"), "the store's side stays until the cache is gone too")
        fails.on = false
        #expect(w.takeDown())
        #expect(!w.exists("resolver"))
    }
}
