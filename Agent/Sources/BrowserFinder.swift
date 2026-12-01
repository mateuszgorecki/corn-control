import AppKit
import CornCore
import UniformTypeIdentifiers

/// Gathers LaunchServices handlers and bundle contents, and caches which app bundles are browsers
/// and how tier 1 reaches their tabs.
@MainActor
final class BrowserFinder {
    struct Verdict {
        var isBrowser: Bool
        /// `nil` when the scripting dictionary exposes no tab URL.
        var tabs: TabDictionary?
    }

    private var handlers: (https: Set<String>, http: Set<String>, html: Set<String>) = ([], [], [])
    private var handlersAt: Date = .distantPast
    private var verdicts: [String: Verdict] = [:]

    /// Classifies the bundle at `url` (cached per path; handlers refresh every minute).
    func verdict(for url: URL, bundleID: String?) -> Verdict {
        refreshHandlers()
        let path = url.standardizedFileURL.path
        if let v = verdicts[path] { return v }
        let facts = AppBundleFacts(bundleID: bundleID, path: path,
                                   opensHTTPS: handlers.https.contains(path), opensHTTP: handlers.http.contains(path),
                                   opensHTML: handlers.html.contains(path), contents: BrowserClassifier.contents(ofBundle: path))
        let isBrowser = BrowserClassifier.isBrowser(facts)
        let v = Verdict(isBrowser: isBrowser, tabs: isBrowser ? Self.tabDictionary(of: url) : nil)
        verdicts[path] = v
        bundleIDs[path] = bundleID
        if isBrowser {
            let engine = BrowserClassifier.engine(contents: facts.contents).map { ", engine \($0.rawValue)" } ?? ""
            AgentLog.say("browser: \(bundleID ?? path)\(engine), tier 1: \(v.tabs?.access.rawValue ?? "none")")
        }
        return v
    }

    /// Bundle IDs of the browsers known now: every app LaunchServices registers for `https`, `http` and
    /// `public.html`, and every running app classified as a browser. The daemon closes them while the agent
    /// is silent and a block needs to see paths.
    func browserIDs() -> Set<String> {
        refreshHandlers()
        let classified = verdicts.compactMap { path, v in v.isBrowser ? bundleIDs[path] ?? nil : nil }
        return handlerBrowserIDs.union(classified)
    }

    private var handlerBrowserIDs: Set<String> = []
    /// The bundle ID each classified path had.
    private var bundleIDs: [String: String?] = [:]

    private func refreshHandlers() {
        guard Date().timeIntervalSince(handlersAt) > 60 else { return }
        handlersAt = Date()
        let ws = NSWorkspace.shared
        func paths(_ urls: [URL]) -> Set<String> { Set(urls.map { $0.standardizedFileURL.path }) }
        let new = (https: paths(ws.urlsForApplications(toOpen: URL(string: "https://example.com/")!)),
                   http: paths(ws.urlsForApplications(toOpen: URL(string: "http://example.com/")!)),
                   html: paths(ws.urlsForApplications(toOpen: UTType.html)))
        if new != handlers {
            verdicts = [:]
            bundleIDs = [:]
        }
        handlers = new
        handlerBrowserIDs = Set(new.https.intersection(new.http).intersection(new.html).compactMap { path in
            let id = Bundle(path: path)?.bundleIdentifier
            let facts = AppBundleFacts(bundleID: id, path: path, opensHTTPS: true, opensHTTP: true, opensHTML: true)
            return BrowserClassifier.isBrowser(facts) ? id : nil
        })
    }

    /// Tier-1 capability from the dictionary named by `OSAScriptingDefinition` in the app's Info.plist.
    static func tabDictionary(of app: URL) -> TabDictionary? {
        guard let bundle = Bundle(url: app),
              let name = bundle.object(forInfoDictionaryKey: "OSAScriptingDefinition") as? String,
              let sdef = bundle.url(forResource: (name as NSString).deletingPathExtension,
                                    withExtension: (name as NSString).pathExtension.isEmpty ? "sdef" : (name as NSString).pathExtension),
              let data = try? Data(contentsOf: sdef)
        else { return nil }
        return ScriptingDictionary.tabDictionary(sdef: data)
    }
}
