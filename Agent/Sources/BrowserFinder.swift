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
                                   opensHTML: handlers.html.contains(path), contents: Self.contents(of: url))
        let isBrowser = BrowserClassifier.isBrowser(facts)
        let v = Verdict(isBrowser: isBrowser, tabs: isBrowser ? Self.tabDictionary(of: url) : nil)
        verdicts[path] = v
        if isBrowser {
            let engine = BrowserClassifier.engine(contents: facts.contents).map { ", engine \($0.rawValue)" } ?? ""
            AgentLog.say("browser: \(bundleID ?? path)\(engine), tier 1: \(v.tabs?.access.rawValue ?? "none")")
        }
        return v
    }

    private func refreshHandlers() {
        guard Date().timeIntervalSince(handlersAt) > 60 else { return }
        handlersAt = Date()
        let ws = NSWorkspace.shared
        func paths(_ urls: [URL]) -> Set<String> { Set(urls.map { $0.standardizedFileURL.path }) }
        let new = (https: paths(ws.urlsForApplications(toOpen: URL(string: "https://example.com/")!)),
                   http: paths(ws.urlsForApplications(toOpen: URL(string: "http://example.com/")!)),
                   html: paths(ws.urlsForApplications(toOpen: UTType.html)))
        if new != handlers { verdicts = [:] }
        handlers = new
    }

    /// Bundle-relative entries of `Contents/MacOS`, `Contents/Frameworks` and each framework's `Helpers`.
    static func contents(of app: URL) -> [String] {
        let fm = FileManager.default
        var out: [String] = []
        for sub in ["Contents/MacOS", "Contents/Frameworks"] {
            let dir = app.appendingPathComponent(sub)
            for name in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] {
                out.append("\(sub)/\(name)")
                guard name.hasSuffix(".framework") else { continue }
                let fw = dir.appendingPathComponent(name)
                for helpers in ["Helpers", "Versions/Current/Helpers"] {
                    for h in (try? fm.contentsOfDirectory(atPath: fw.appendingPathComponent(helpers).path)) ?? [] {
                        out.append("\(sub)/\(name)/\(helpers)/\(h)")
                    }
                }
            }
        }
        return out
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
