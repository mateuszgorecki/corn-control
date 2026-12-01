import AppKit
import CornCore
import UniformTypeIdentifiers

/// Gathers LaunchServices handlers and bundle contents for the agent's `BrowserCatalog`, which caches
/// which app bundles are browsers and how tier 1 reaches their tabs.
@MainActor
final class BrowserFinder {
    typealias Verdict = BrowserCatalog.Verdict

    private var catalog = BrowserCatalog()
    private var handlersAt: Date = .distantPast

    /// Classifies the bundle at `url` (cached per path; handlers refresh every minute).
    func verdict(for url: URL, bundleID: String?) -> Verdict {
        refreshHandlers()
        let path = url.standardizedFileURL.path
        let (v, facts) = catalog.verdict(path: path, bundleID: bundleID, contents: { BrowserClassifier.contents(ofBundle: path) },
                                         tabs: { Self.tabDictionary(of: url) })
        if let facts, v.isBrowser {
            let engine = BrowserClassifier.engine(contents: facts.contents).map { ", engine \($0.rawValue)" } ?? ""
            AgentLog.say("browser: \(bundleID ?? path)\(engine), tier 1: \(v.tabs?.access.rawValue ?? "none")")
        }
        return v
    }

    /// Uses the user's not-a-browser list from now on; returns whether it changed (the cache is dropped then).
    func use(notBrowsers list: [String]) -> Bool {
        let changed = catalog.use(notBrowsers: list)
        if changed { AgentLog.say("not-a-browser list: \(catalog.notBrowsers.sorted().joined(separator: ", "))") }
        return changed
    }

    /// Whether the user's not-a-browser list names `bundleID`.
    func isListed(_ bundleID: String?) -> Bool { catalog.isListed(bundleID) }

    /// Bundle IDs of the browsers known now: every app LaunchServices registers for `https`, `http` and
    /// `public.html`, and every running app classified as a browser, without the not-a-browser lists. The
    /// daemon closes them while the agent is silent and a block needs to see paths.
    func browserIDs() -> Set<String> {
        refreshHandlers()
        return catalog.browserIDs
    }

    private func refreshHandlers() {
        guard Date().timeIntervalSince(handlersAt) > 60 else { return }
        handlersAt = Date()
        let ws = NSWorkspace.shared
        func paths(_ urls: [URL]) -> Set<String> { Set(urls.map { $0.standardizedFileURL.path }) }
        let new = BrowserCatalog.Handlers(https: paths(ws.urlsForApplications(toOpen: URL(string: "https://example.com/")!)),
                                          http: paths(ws.urlsForApplications(toOpen: URL(string: "http://example.com/")!)),
                                          html: paths(ws.urlsForApplications(toOpen: UTType.html)))
        catalog.update(handlers: new) { Bundle(path: $0)?.bundleIdentifier }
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
