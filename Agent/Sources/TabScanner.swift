import AppKit
import CornCore

/// What one scan of a browser's tabs (tier 1 or 2) found and did.
struct ScanResult: Sendable {
    /// `nil` when the scan didn't reach the browser in a way that says anything (it quit meanwhile).
    var outcome: TierTracker.Outcome?
    var detail: String?
    /// The tabs sent away or closed and their stops, kept also when the scan failed later.
    var sweep = TabSweep()
    /// The URL the front tab of the front window showed when it was read (for metering).
    var frontURL: String?
    /// Whether the front tab was read at all (`frontURL` is `nil` for an empty tab too).
    var frontRead = false
    /// What tier 1's front tab URL getter answered: "a https: URL" (the scheme only), "empty text",
    /// "missing value" or an error number.
    var frontAnswer: String?

    /// Records a tier-1 front tab reading: a URL or a confirmed empty front counts as read, an
    /// unreadable one doesn't.
    mutating func take(_ reading: TabReading) {
        switch reading {
        case let .present(url): (frontURL, frontRead) = (url, true)
        case .absent: (frontURL, frontRead) = (nil, true)
        case .unreadable: detail = "front tab unreadable"
        }
    }
}

/// Tier 1 for one running browser process. Apple Events go to its PID (never to a bundle ID, so a second
/// instance is a separate target and nothing gets launched), each with a bounded wait, on a queue of its
/// own so a stalled browser never delays another one.
final class BrowserSession: @unchecked Sendable {
    let pid: pid_t
    let dictionary: TabDictionary
    private let queue: DispatchQueue

    /// Wait for one event; the first contact may sit on the Automation prompt.
    static let eventTimeout: TimeInterval = 2
    static let firstContactTimeout: TimeInterval = 60

    init(pid: pid_t, dictionary: TabDictionary) {
        self.pid = pid
        self.dictionary = dictionary
        queue = DispatchQueue(label: "pl.mateusz.corncontrol.agent.browser.\(pid)")
    }

    /// Reads the Automation consent to this process without prompting, and calls `done` on the main actor.
    func checkConsent(done: @escaping @MainActor @Sendable (AutomationConsent) -> Void) {
        queue.async { [pid] in
            let consent = AutomationConsent.of(pid: pid)
            DispatchQueue.main.async { MainActor.assumeIsolated { done(consent) } }
        }
    }

    /// Reads the front tab (or all tabs), sends blocked ones to the first block page that takes,
    /// and calls `done` on the main actor.
    /// `now` stamps the stops (the daemon's time).
    func scan(allTabs: Bool, firstContact: Bool, policy: EffectivePolicy, pages: [BlockPage], firstPage: Int,
              now: @escaping @Sendable () -> Date, done: @escaping @MainActor @Sendable (ScanResult) -> Void) {
        queue.async { [self] in
            let events = Events(pid: pid, codes: dictionary, timeout: firstContact ? Self.firstContactTimeout : Self.eventTimeout)
            let redirector = Redirector(pages: pages, policy: policy, settle: { usleep(300_000) })
            let result = Self.scanNow(events, allTabs: allTabs, redirector: redirector, firstPage: firstPage, now: now)
            DispatchQueue.main.async { MainActor.assumeIsolated { done(result) } }
        }
    }

    private static func scanNow(_ events: Events, allTabs: Bool, redirector: Redirector, firstPage: Int,
                                now: () -> Date) -> ScanResult {
        var result = ScanResult(outcome: .answered)
        // A failure ends the scan but keeps the tabs already sent away.
        func failed(_ outcome: TierTracker.Outcome?, _ detail: String) -> ScanResult {
            var r = ScanResult(outcome: outcome, detail: detail)
            r.sweep = result.sweep
            return r
        }
        do {
            var tabs: [(tab: TabHandle, id: String)] = []
            if allTabs {
                for (w, urls) in try events.allURLs().enumerated() {
                    for (t, url) in urls.enumerated() where url.map({ redirector.block(for: $0) != nil }) ?? false {
                        tabs.append((EventTab(events: events, specifier: events.tab(t + 1, ofWindow: w + 1)),
                                     "\(events.pid)/\(w + 1)/\(t + 1)"))
                    }
                }
                let source = FrontEvents(events: events)
                if let front = try? FrontTab.read(source) { result.take(front) }
                result.frontAnswer = source.answer
            } else {
                let source = FrontEvents(events: events)
                defer { result.frontAnswer = source.answer }
                let front = try FrontTab.read(source)
                result.take(front)
                if case let .present(url) = front, redirector.block(for: url) != nil {
                    tabs.append((EventTab(events: events, specifier: events.visibleTab()), "\(events.pid)/1/front"))
                }
            }
            try redirector.sweep(tabs, first: firstPage, now: now, into: &result.sweep)
            if let original = result.sweep.refused { return failed(.refused, "kept \(NormalizedURL.logged(original))") }
        } catch let failure as TabFailure {
            switch failure {
            case let .denied(why): return failed(.denied, why)
            case let .timedOut(why): return failed(.timedOut, why)
            case let .gone(why): return failed(nil, why)
            }
        } catch {
            // The browser answered but rejected a request (a tab closed meanwhile): the front tab keeps
            // what was read of it, if anything; a failed front read stays unread.
            result.detail = "\(error)"
        }
        return result
    }
}

/// A tab reached through an object specifier.
struct EventTab: TabHandle {
    let events: Events
    let specifier: NSAppleEventDescriptor

    func url() throws -> String? { try events.get(events.property(events.codes.url, of: specifier)).stringValue }
    /// Tier 1 reads the tab itself, so a tab without a URL (a new empty tab) shows no page.
    func read() throws -> TabReading { try url().map(TabReading.present) ?? .absent }
    func setURL(_ url: String) throws { try events.set(events.property(events.codes.url, of: specifier), to: url) }
}

/// The front tab reads of `FrontTab.read` over one browser's events; keeps what the URL getter answered.
final class FrontEvents: FrontTabSource {
    let events: Events
    private(set) var answer: String?

    init(events: Events) { self.events = events }

    func frontURL() throws -> String? {
        do {
            let reply = try events.get(events.property(events.codes.url, of: events.visibleTab()))
            let url = reply.stringValue
            answer = switch (reply.descriptorType == code("msng"), url) {
            case (true, _): "missing value"
            case (_, nil): "no text"
            case let (_, u?) where u.isEmpty: "empty text"
            case let (_, u?): "a \(u.split(separator: ":", maxSplits: 1).first.map { "\($0):" } ?? "") URL"
            }
            return url
        } catch let error as EventError {
            answer = "error \(error.number)"
            throw error
        }
    }
    func windowCount() throws -> Int { try events.windowCount() }
    func frontTabExists() throws -> Bool { try events.get(events.visibleTab()).descriptorType == code("obj ") }
}

/// Builds and sends `core` events to one process with the codes from its scripting dictionary.
struct Events {
    let pid: pid_t
    let codes: TabDictionary
    let timeout: TimeInterval

    /// `<visible tab> of window 1`
    func visibleTab() -> NSAppleEventDescriptor { property(codes.visibleTab, of: window(.index(1))) }

    /// `tab t of window w`
    func tab(_ t: Int, ofWindow w: Int) -> NSAppleEventDescriptor { element(codes.tabClass, .index(t), of: window(.index(w))) }

    /// `URL of every tab of every window`, one list per window.
    func allURLs() throws -> [[String?]] {
        let every = property(codes.url, of: element(codes.tabClass, .all, of: window(.all)))
        let reply = try get(every)
        return (0 ..< reply.numberOfItems).map { w in
            guard let tabs = reply.atIndex(w + 1) else { return [] }
            return (0 ..< tabs.numberOfItems).map { tabs.atIndex($0 + 1)?.stringValue }
        }
    }

    /// `every window`, counted; a reply that isn't a list is a rejection, never "no window".
    func windowCount() throws -> Int {
        let reply = try get(window(.all))
        guard reply.descriptorType == code("list") else { throw EventError(number: 0, message: "window list not a list") }
        return reply.numberOfItems
    }

    func get(_ specifier: NSAppleEventDescriptor) throws -> NSAppleEventDescriptor {
        let event = make("core", "getd")
        event.setParam(specifier, forKeyword: code("----"))
        return try send(event)
    }

    func set(_ specifier: NSAppleEventDescriptor, to value: String) throws {
        let event = make("core", "setd")
        event.setParam(specifier, forKeyword: code("----"))
        event.setParam(NSAppleEventDescriptor(string: value), forKeyword: code("data"))
        _ = try send(event)
    }

    enum Index { case index(Int), all }

    private func window(_ i: Index) -> NSAppleEventDescriptor { element(codes.windowClass, i, of: .null()) }

    func property(_ p: String, of container: NSAppleEventDescriptor) -> NSAppleEventDescriptor {
        specifier(want: "prop", form: "prop", selector: NSAppleEventDescriptor(typeCode: code(p)), from: container)
    }

    private func element(_ cls: String, _ i: Index, of container: NSAppleEventDescriptor) -> NSAppleEventDescriptor {
        let selector: NSAppleEventDescriptor
        switch i {
        case let .index(n): selector = NSAppleEventDescriptor(int32: Int32(n))
        case .all:
            var all = code("all ")
            selector = NSAppleEventDescriptor(descriptorType: code("abso"), bytes: &all, length: 4)!
        }
        return specifier(want: cls, form: "indx", selector: selector, from: container)
    }

    private func specifier(want: String, form: String, selector: NSAppleEventDescriptor, from: NSAppleEventDescriptor) -> NSAppleEventDescriptor {
        let record = NSAppleEventDescriptor.record()
        record.setDescriptor(NSAppleEventDescriptor(typeCode: code(want)), forKeyword: code("want"))
        record.setDescriptor(NSAppleEventDescriptor(enumCode: code(form)), forKeyword: code("form"))
        record.setDescriptor(selector, forKeyword: code("seld"))
        record.setDescriptor(from, forKeyword: code("from"))
        return record.coerce(toDescriptorType: code("obj ")) ?? record
    }

    private func make(_ suite: String, _ id: String) -> NSAppleEventDescriptor {
        NSAppleEventDescriptor(eventClass: code(suite), eventID: code(id),
                               targetDescriptor: NSAppleEventDescriptor(processIdentifier: pid),
                               returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
    }

    private func send(_ event: NSAppleEventDescriptor) throws -> NSAppleEventDescriptor {
        let reply: NSAppleEventDescriptor
        do {
            reply = try event.sendEvent(options: [.waitForReply, .canInteract], timeout: timeout)
        } catch {
            throw EventError(number: (error as NSError).code, message: error.localizedDescription).failure
        }
        if let n = reply.paramDescriptor(forKeyword: code("errn"))?.int32Value, n != 0 {
            throw EventError(number: Int(n), message: reply.paramDescriptor(forKeyword: code("errs"))?.stringValue ?? "error \(n)").failure
        }
        return reply.paramDescriptor(forKeyword: code("----")) ?? .null()
    }
}

func code(_ s: String) -> UInt32 {
    s.utf8.reduce(0) { $0 << 8 | UInt32($1) }
}
