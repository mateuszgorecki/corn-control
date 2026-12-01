import Foundation

/// What LaunchServices and the bundle on disk say about one app. The agent gathers it; the decision is pure.
public struct AppBundleFacts: Hashable, Sendable {
    public var bundleID: String?
    /// Path of the `.app` bundle.
    public var path: String
    /// Registered in LaunchServices to open `https` URLs.
    public var opensHTTPS: Bool
    /// Registered to open `http` URLs.
    public var opensHTTP: Bool
    /// Registered to open `public.html` documents.
    public var opensHTML: Bool
    /// Bundle-relative paths of the entries that fingerprint an engine: everything in `Contents/MacOS`,
    /// `Contents/Frameworks` and each framework's `Helpers` folder, e.g. `Contents/MacOS/XUL`.
    public var contents: [String]

    public init(bundleID: String?, path: String, opensHTTPS: Bool = false, opensHTTP: Bool = false, opensHTML: Bool = false, contents: [String] = []) {
        self.bundleID = bundleID
        self.path = path
        self.opensHTTPS = opensHTTPS
        self.opensHTTP = opensHTTP
        self.opensHTML = opensHTML
        self.contents = contents
    }
}

/// A browser engine recognized from files inside a bundle.
public enum BrowserEngine: String, Hashable, Sendable {
    /// A Chromium browser: a framework that carries its own renderer helper app.
    case chromium
    /// A Gecko browser: `Contents/MacOS/XUL`.
    case gecko
}

/// Decides which apps are browsers, without a list of browser names.
public enum BrowserClassifier {
    /// Apps that claim web URLs or HTML but are not browsers (terminals, editors, mail clients on a browser engine).
    public static let nonBrowsers: Set<String> = [
        "com.apple.Terminal",
        "com.googlecode.iterm2",
        "dev.warp.Warp-Stable",
        "net.kovidgoyal.kitty",
        "com.github.wez.wezterm",
        "org.alacritty",
        "com.mitchellh.ghostty",
        "com.apple.dt.Xcode",
        "com.apple.TextEdit",
        "org.mozilla.thunderbird",
        "pl.mateusz.corncontrol",
        "pl.mateusz.corncontrol.agent",
    ]

    /// The engine a bundle embeds, if any. Electron and embedded-framework apps keep their helpers outside
    /// a framework, so they are not mistaken for Chromium browsers.
    public static func engine(contents: [String]) -> BrowserEngine? {
        for entry in contents {
            let parts = entry.split(separator: "/").map(String.init)
            if parts == ["Contents", "MacOS", "XUL"] { return .gecko }
            // Contents/Frameworks/<Name> Framework.framework[/Versions/<v>]/Helpers/<Name> Helper (Renderer).app
            guard parts.count >= 5, parts[0] == "Contents", parts[1] == "Frameworks",
                  parts[2].hasSuffix(".framework"), parts[parts.count - 2] == "Helpers",
                  parts[parts.count - 1].hasSuffix(" Helper (Renderer).app")
            else { continue }
            let framework = parts[2].lowercased()
            if framework.hasPrefix("electron") || framework.hasPrefix("chromium embedded") { continue }
            return .chromium
        }
        return nil
    }

    /// The bundle folders whose entries fingerprint an engine.
    public static let engineFolders = ["Contents/MacOS", "Contents/Frameworks"]

    /// Bundle-relative entries of `Contents/MacOS`, `Contents/Frameworks` and each framework's `Helpers`
    /// (at most `limit` per folder), for `engine(contents:)`.
    public static func contents(ofBundle bundlePath: String, limit: Int = 1000) -> [String] {
        let fm = FileManager.default
        func names(_ path: String) -> [String] { Array(((try? fm.contentsOfDirectory(atPath: path)) ?? []).prefix(limit)) }
        var out: [String] = []
        for sub in engineFolders {
            let dir = bundlePath + "/" + sub
            for name in names(dir) {
                out.append("\(sub)/\(name)")
                guard name.hasSuffix(".framework") else { continue }
                for helpers in ["Helpers", "Versions/Current/Helpers"] {
                    for h in names(dir + "/" + name + "/" + helpers) { out.append("\(sub)/\(name)/\(helpers)/\(h)") }
                }
            }
        }
        return out
    }

    /// An app is a browser when it opens `https`, `http` and `public.html`, or embeds a browser engine,
    /// and neither the built-in list nor the user says it isn't one.
    public static func isBrowser(_ facts: AppBundleFacts, notBrowsers userList: Set<String> = []) -> Bool {
        if let id = facts.bundleID?.lowercased(),
           nonBrowsers.contains(where: { $0.lowercased() == id }) || userList.contains(where: { $0.lowercased() == id }) {
            return false
        }
        if facts.opensHTTPS && facts.opensHTTP && facts.opensHTML { return true }
        return engine(contents: facts.contents) != nil
    }
}
