import Foundation

/// The texts of one filter's row in a window's filter list, shared by the macOS and Linux windows.
public enum FilterText {
    /// The line under the name: lists, allowed and extra domains, resolver settings and lock, e.g.
    /// `2 lists · 1 allowed · lock: none`.
    public static func summary(_ filter: Filter) -> String {
        var parts = ["\(filter.sources.count) list\(filter.sources.count == 1 ? "" : "s")"]
        if !filter.allowlist.isEmpty { parts.append("\(filter.allowlist.count) allowed") }
        if !filter.extraDomains.isEmpty {
            parts.append("\(filter.extraDomains.count) extra domain\(filter.extraDomains.count == 1 ? "" : "s")")
        }
        if let r = filter.resolver { parts.append("upstream \(r.upstream), SafeSearch \(r.safeSearch ? "on" : "off")") }
        if !filter.alwaysLocked { parts.append("lock: \(Describe.lock(filter.lock))") }
        return parts.joined(separator: " · ")
    }

    /// A list's host and file name, e.g. `lists.example/ads.txt`.
    public static func label(_ source: ListSource) -> String {
        guard let u = URL(string: source.url), let host = u.host else { return source.url }
        return u.lastPathComponent.isEmpty || u.lastPathComponent == "/" ? host : "\(host)/\(u.lastPathComponent)"
    }

    /// Why a filter that holds resolver settings can't be switched off or unlocked.
    public static let alwaysLocked = "Always locked: it keeps the resolver's encrypted upstream and SafeSearch in place, "
        + "so it can't be switched off, loosened or unlocked."

    /// "Loosening change applies at 17:00".
    public static func loosening(_ at: Date) -> String {
        "Loosening change applies at \(at.formatted(date: .omitted, time: .shortened))"
    }
}
