import Foundation

/// The agent's cache of which app bundles are browsers, keyed by bundle path. Every verdict is dropped
/// when the LaunchServices handlers or the user's not-a-browser list (`Configuration.notBrowsers`) change,
/// so an app the user lists stops counting as a browser for tab reading, metering and reported IDs.
public struct BrowserCatalog: Sendable {
    /// One app bundle's classification.
    public struct Verdict: Hashable, Sendable {
        public var isBrowser: Bool
        /// `nil` for a non-browser, and when the scripting dictionary exposes no tab URL.
        public var tabs: TabDictionary?

        public init(isBrowser: Bool, tabs: TabDictionary? = nil) {
            self.isBrowser = isBrowser
            self.tabs = tabs
        }
    }

    /// Paths of the app bundles LaunchServices registers per content type.
    public struct Handlers: Equatable, Sendable {
        public var https: Set<String>
        public var http: Set<String>
        public var html: Set<String>

        public init(https: Set<String> = [], http: Set<String> = [], html: Set<String> = []) {
            self.https = https
            self.http = http
            self.html = html
        }
    }

    public private(set) var handlers = Handlers()
    /// The user's not-a-browser list, lowercased.
    public private(set) var notBrowsers: Set<String> = []
    private var verdicts: [String: Verdict] = [:]
    /// The bundle ID each classified path had.
    private var bundleIDs: [String: String?] = [:]
    /// The bundle ID of each path that handles `https`, `http` and `public.html`.
    private var fullHandlers: [String: String?] = [:]

    public init() {}

    /// Uses `new` from now on, reading each full handler's bundle ID with `bundleID`; drops every verdict
    /// when the handlers changed.
    public mutating func update(handlers new: Handlers, bundleID: (String) -> String?) {
        if new != handlers { dropVerdicts() }
        handlers = new
        let full = new.https.intersection(new.http).intersection(new.html)
        fullHandlers = Dictionary(uniqueKeysWithValues: full.map { ($0, bundleID($0)) })
    }

    /// Uses the user's not-a-browser list from now on; returns whether it changed (every verdict is dropped then).
    @discardableResult
    public mutating func use(notBrowsers list: [String]) -> Bool {
        let new = Set(list.map { $0.lowercased() })
        guard new != notBrowsers else { return false }
        notBrowsers = new
        dropVerdicts()
        return true
    }

    /// Whether the user's list names `bundleID` (case-insensitive).
    public func isListed(_ bundleID: String?) -> Bool {
        bundleID.map { notBrowsers.contains($0.lowercased()) } ?? false
    }

    /// The verdict for the bundle at `path`: the cached one, or a new one from its engine folders (`contents`)
    /// and, for a browser only, its tab dictionary (`tabs`). `facts` is set only when the verdict is new.
    public mutating func verdict(path: String, bundleID: String?, contents: () -> [String],
                                 tabs: () -> TabDictionary?) -> (verdict: Verdict, facts: AppBundleFacts?) {
        if let v = verdicts[path] { return (v, nil) }
        let facts = AppBundleFacts(bundleID: bundleID, path: path,
                                   opensHTTPS: handlers.https.contains(path), opensHTTP: handlers.http.contains(path),
                                   opensHTML: handlers.html.contains(path), contents: contents())
        let isBrowser = BrowserClassifier.isBrowser(facts, notBrowsers: notBrowsers)
        let v = Verdict(isBrowser: isBrowser, tabs: isBrowser ? tabs() : nil)
        verdicts[path] = v
        bundleIDs[path] = bundleID
        return (v, facts)
    }

    /// Bundle IDs of the browsers known now: every full handler and every classified browser, without the
    /// built-in and the user's non-browsers.
    public var browserIDs: Set<String> {
        var ids = Set<String>()
        for (path, id) in fullHandlers {
            guard let id else { continue }
            let facts = AppBundleFacts(bundleID: id, path: path, opensHTTPS: true, opensHTTP: true, opensHTML: true)
            if BrowserClassifier.isBrowser(facts, notBrowsers: notBrowsers) { ids.insert(id) }
        }
        for (path, v) in verdicts where v.isBrowser {
            if let id = bundleIDs[path] ?? nil { ids.insert(id) }
        }
        return ids
    }

    private mutating func dropVerdicts() {
        verdicts = [:]
        bundleIDs = [:]
    }
}
