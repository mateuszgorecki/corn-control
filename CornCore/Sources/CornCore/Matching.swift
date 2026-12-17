import Foundation

/// A URL reduced to what web rules look at: lowercase host without `www.` and port,
/// and the percent-decoded path plus query (fragment dropped).
public struct NormalizedURL: Hashable, Sendable {
    public var host: String
    /// Starts with `/`.
    public var rest: String

    public var full: String { host + rest }

    /// Returns `nil` for anything that is not `http(s)` (browser pages, `file://`, the block page).
    public init?(_ string: String) {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let comps = URLComponents(string: trimmed),
              let scheme = comps.scheme?.lowercased(), scheme == "http" || scheme == "https",
              var host = comps.host?.lowercased(), !host.isEmpty
        else { return nil }
        if host.hasSuffix(".") { host.removeLast() }
        host = Self.stripWWW(host)
        var rest = comps.percentEncodedPath.removingPercentEncoding ?? comps.percentEncodedPath
        if rest.isEmpty { rest = "/" }
        if let q = comps.percentEncodedQuery {
            rest += "?" + (q.removingPercentEncoding ?? q)
        }
        self.host = host
        self.rest = rest.lowercased()
    }

    static func stripWWW(_ host: String) -> String {
        host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    /// `url` as the agent's log names it: host without `www.` plus path, never the query or fragment;
    /// only the scheme for anything that is not `http(s)`.
    public static func logged(_ url: String) -> String {
        guard let comps = URLComponents(string: url.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = comps.scheme?.lowercased()
        else { return "an unparsable URL" }
        guard scheme == "http" || scheme == "https", var host = comps.host?.lowercased(), !host.isEmpty else {
            return "a \(scheme): URL"
        }
        if host.hasSuffix(".") { host.removeLast() }
        return stripWWW(host) + (comps.percentEncodedPath.isEmpty ? "/" : comps.percentEncodedPath)
    }
}

extension WebRule {
    /// Whether the rule applies only to whole domains, so it can also be enforced by DNS.
    public var domainOnly: Bool {
        let p = parts
        return p.path == nil && !p.host.contains("*") && !p.host.isEmpty
    }

    /// The domain a domain-only rule covers.
    public var domain: String? { domainOnly ? parts.host : nil }

    /// The host part of the pattern, wildcards kept (for a whole-URL wildcard, the whole pattern).
    var hostPattern: String { parts.host }

    /// Whether this rule can ever match an `http(s)` URL (`file://*` entries can't).
    public var isWebRule: Bool {
        let p = pattern.trimmingCharacters(in: .whitespaces).lowercased()
        return !p.isEmpty && !p.hasPrefix("file:")
    }

    /// Pattern semantics:
    /// - `reddit.com` matches the domain and its subdomains, any path;
    /// - `youtube.com/shorts` matches that path prefix on a segment boundary;
    /// - `*` matches any string; `*.xxx` a whole TLD; `*unicorn*` any URL containing the word; `*.*` everything.
    public func matches(_ url: NormalizedURL) -> Bool {
        let p = parts
        guard !p.host.isEmpty else { return false }
        let hostMatches: Bool
        if p.host.contains("*") {
            hostMatches = glob(p.host, url.host) || glob("*." + p.host, url.host)
            if isURLWide, glob(p.host, url.full) { return true }
        } else {
            hostMatches = url.host == p.host || url.host.hasSuffix("." + p.host)
        }
        guard hostMatches else { return false }
        guard let path = p.path else { return true }
        if path.hasSuffix("/") || path.hasSuffix("*") { return glob(path + "*", url.rest) }
        return glob(path, url.rest) || glob(path + "/*", url.rest) || glob(path + "?*", url.rest)
    }

    /// Whether the pattern is a wildcard over the whole URL (`*item=42*`): no path, a starred host ending in `*`.
    /// Such a pattern is matched against host plus percent-decoded path and query, so it isn't a domain.
    public var isURLWide: Bool {
        let p = parts
        return p.path == nil && p.host.contains("*") && p.host.hasSuffix("*")
    }

    /// The pattern as the agent's log names it: never a query or fragment. A query-bearing pattern keeps
    /// what comes before `?` or `#`, written out or percent-encoded (`%3F`, `%23`: matching decodes the
    /// path); a whole-URL wildcard (`*item=42*`) may be all query, so it is not shown.
    public var logged: String {
        if isURLWide { return "a whole-URL pattern" }
        let p = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        let cuts = ["?", "#", "%3f", "%23"].compactMap { p.range(of: $0, options: .caseInsensitive)?.lowerBound }
        guard let cut = cuts.min() else { return p }
        return String(p[..<cut]) + "?…"
    }

    public func matches(_ urlString: String) -> Bool {
        NormalizedURL(urlString).map(matches) ?? false
    }

    private var parts: (host: String, path: String?) {
        var p = pattern.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let r = p.range(of: "://") { p = String(p[r.upperBound...]) }
        let host: String
        var path: String?
        if let slash = p.firstIndex(of: "/") {
            host = String(p[..<slash])
            path = String(p[slash...]).removingPercentEncoding ?? String(p[slash...])
            if path == "/" { path = nil }
        } else if let q = p.firstIndex(of: "?") {
            host = String(p[..<q])
            path = "/" + String(p[q...])
        } else {
            host = p
        }
        var h = NormalizedURL.stripWWW(host)
        if let colon = h.lastIndex(of: ":"), !h.contains("*") { h = String(h[..<colon]) }
        return (h, path)
    }
}

/// Glob match where `*` is any (possibly empty) string. Whole-string match.
func glob(_ pattern: String, _ text: String) -> Bool {
    let p = Array(pattern.utf8), t = Array(text.utf8)
    var pi = 0, ti = 0
    var star = -1, mark = 0
    while ti < t.count {
        if pi < p.count, p[pi] != UInt8(ascii: "*"), p[pi] == t[ti] {
            pi += 1; ti += 1
        } else if pi < p.count, p[pi] == UInt8(ascii: "*") {
            star = pi; mark = ti; pi += 1
        } else if star >= 0 {
            pi = star + 1; mark += 1; ti = mark
        } else {
            return false
        }
    }
    while pi < p.count, p[pi] == UInt8(ascii: "*") { pi += 1 }
    return pi == p.count
}

extension Block {
    /// Whether this block's rules catch the URL and its own exceptions don't let it through.
    public func catches(_ url: NormalizedURL) -> Bool {
        web.contains { $0.matches(url) } && !exceptions.contains { $0.matches(url) }
    }

    /// The first of this block's web rules that matches `url` (exceptions not consulted), for the log.
    public func rule(matching url: String) -> WebRule? {
        guard let u = NormalizedURL(url) else { return nil }
        return web.first { $0.matches(u) }
    }

    /// `rule(matching:)` as the agent's log names it (`WebRule.logged`), or `(none)`.
    public func loggedRule(matching url: String) -> String {
        rule(matching: url).map { "\"\($0.logged)\"" } ?? "(none)"
    }
}

/// What the agent knows about a running app.
public struct AppIdentity: Hashable, Sendable {
    public var bundleID: String?
    /// Path of the `.app` bundle, or of the executable for bare binaries.
    public var path: String
    public var executablePath: String?

    public init(bundleID: String?, path: String, executablePath: String? = nil) {
        self.bundleID = bundleID
        self.path = path
        self.executablePath = executablePath
    }
}

extension AppRule {
    public func matches(_ app: AppIdentity) -> Bool {
        switch self {
        case let .bundle(id, path):
            if let b = app.bundleID, b.caseInsensitiveCompare(id) == .orderedSame { return true }
            return !path.isEmpty && Self.samePath(app.path, path)
        case let .folder(folder):
            let f = Self.standardized(folder)
            let prefix = f.hasSuffix("/") ? f : f + "/"
            return [app.path, app.executablePath].compactMap { $0 }
                .contains { Self.standardized($0).lowercased().hasPrefix(prefix.lowercased()) }
        case let .binary(path):
            return [app.path, app.executablePath].compactMap { $0 }.contains { Self.samePath($0, path) }
        }
    }

    private static func standardized(_ p: String) -> String {
        var s = (p as NSString).expandingTildeInPath
        s = (s as NSString).standardizingPath
        return s
    }

    private static func samePath(_ a: String, _ b: String) -> Bool {
        standardized(a).caseInsensitiveCompare(standardized(b)) == .orderedSame
    }
}
