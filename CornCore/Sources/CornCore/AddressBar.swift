import Foundation

/// Reading a browser's address bar text as a URL (tier 2, when the web area has no `AXURL`).
public enum AddressBar {
    /// The URL in `text`, with `https://` added when the bar hides the scheme (`example.com/a`);
    /// `nil` for an empty bar or search text.
    public static func url(from text: String) -> String? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, !t.contains(where: \.isWhitespace) else { return nil }
        if hasScheme(t) { return t }
        let host = t.prefix { !"/?#".contains($0) }
        let name = host.hasPrefix("[") ? host : host.split(separator: ":", maxSplits: 1).first ?? host
        guard name.hasPrefix("[") || name.contains(".") || name.lowercased() == "localhost" else { return nil }
        guard !name.hasPrefix(".") else { return nil }
        return "https://" + t
    }

    /// `scheme:` at the start, unless what follows the colon is a port (`localhost:8080`, `a.example:443/x`).
    static func hasScheme(_ t: String) -> Bool {
        guard let colon = t.firstIndex(of: ":") else { return false }
        let scheme = t[..<colon]
        guard let first = scheme.first, first.isLetter,
              scheme.allSatisfy({ $0.isLetter || $0.isNumber || "+.-".contains($0) })
        else { return false }
        let rest = t[t.index(after: colon)...]
        let digits = rest.prefix { $0.isNumber }
        let isPort = !digits.isEmpty && (rest.count == digits.count || "/?#".contains(rest[rest.index(rest.startIndex, offsetBy: digits.count)]))
        return !isPort
    }
}
