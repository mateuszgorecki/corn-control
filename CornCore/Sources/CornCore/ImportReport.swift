import Foundation

/// What importing a configuration does on this computer, for `cornctl import` and the Linux window: what comes over,
/// what goes away, which filters it switches on, and which app rules and not-a-browser entries need an app chosen
/// here. It decides nothing: whether the locks allow the import is the daemon's answer.
public struct ImportReport: Equatable, Sendable {
    /// The blocks or the filters of the file against the ones here (matched by ID), by name.
    public struct Changes: Equatable, Sendable {
        public var added: [String] = []
        public var changed: [String] = []
        public var unchanged: [String] = []
        /// Here now and not in the file.
        public var removed: [String] = []

        init<Item: Identifiable & Equatable>(_ new: [Item], over current: [Item], name: (Item) -> String) {
            let old = Dictionary(current.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            for item in new {
                switch old[item.id] {
                case nil: added.append(name(item))
                case item?: unchanged.append(name(item))
                default: changed.append(name(item))
                }
            }
            let kept = Set(new.map(\.id))
            removed = current.filter { !kept.contains($0.id) }.map(name)
        }

        /// "3: new Social, Games; changed News; going away Old; 1 unchanged".
        func line(_ title: String) -> String {
            let parts = [("new", added), ("changed", changed), ("going away", removed)]
                .filter { !$0.1.isEmpty }.map { "\($0.0): \($0.1.joined(separator: ", "))" }
                + (unchanged.isEmpty ? [] : ["unchanged: \(unchanged.count)"])
            let count = added.count + changed.count + unchanged.count
            return "\(title): \(count)" + (parts.isEmpty ? "" : " (\(parts.joined(separator: "; ")))")
        }
    }

    /// An app rule that closes nothing here.
    public struct AppNote: Equatable, Sendable {
        public var block: UUID
        public var blockName: String
        public var rule: AppRule
        public var why: String
    }

    /// A not-a-browser entry that matches nothing here.
    public struct EntryNote: Equatable, Sendable {
        public var entry: String
        public var why: String
    }

    public var blocks: Changes
    public var filters: Changes
    /// The file has no filters, so the ones here stay as they are.
    public var keepsFilters: Bool
    /// The filters that are on after the import.
    public var filtersOn: [String]
    /// The ones of them that are off, or not here, before it.
    public var switchedOn: [String]
    /// The filter that is on and runs the resolver (Protection), before and after: without one nothing is filtered.
    private let protectionBefore: String?
    private let protectionAfter: String?
    public var apps: [AppNote]
    public var notBrowsers: [EntryNote]
    let system: AppSystem

    public init(_ new: Configuration, over current: Configuration, local: LocalApps = .here) {
        system = local.system
        keepsFilters = new.filters.isEmpty
        let after = keepsFilters ? current.filters : new.filters
        blocks = Changes(new.blocks, over: current.blocks, name: \.name)
        filters = Changes(after, over: current.filters, name: \.name)
        let on = after.filter(\.enabled)
        let before = Set(current.filters.filter(\.enabled).map(\.id))
        filtersOn = on.map(\.name)
        switchedOn = on.filter { !before.contains($0.id) }.map(\.name)
        protectionBefore = current.filters.first { $0.enabled && $0.resolver != nil }?.name
        protectionAfter = on.first { $0.resolver != nil }?.name
        apps = new.blocks.flatMap { b in
            b.apps.compactMap { rule in local.note(rule).map { AppNote(block: b.id, blockName: b.name, rule: rule, why: $0) } }
        }
        notBrowsers = new.notBrowsers.compactMap { entry in
            local.note(notBrowser: entry).map { EntryNote(entry: entry, why: $0) }
        }
    }

    /// What comes over and what goes away.
    public var changeLines: [String] {
        [blocks.line("blocks"), keepsFilters ? "filters: none in the file, the ones here stay" : filters.line("filters")]
    }

    /// What the import does to this computer's DNS, `nil` when no filter is on after it. `done` once it was imported.
    public func dnsLine(done: Bool) -> String? {
        guard !filtersOn.isEmpty else { return nil }
        let names = filtersOn.joined(separator: ", ")
        guard let protection = protectionAfter else {
            return "DNS isn't filtered on this computer: \(names) \(filtersOn.count == 1 ? "is" : "are") on, but the filter that runs the "
                + "resolver (Protection) is off"
        }
        if switchedOn.isEmpty { return "DNS stays filtered on this computer: \(names)" }
        let change = "the import \(done ? "switched" : "switches") on \(switchedOn.joined(separator: ", "))"
        if protectionBefore != nil { return "DNS stays filtered on this computer; \(change)" }
        return "DNS \(done ? "is now" : "will be") filtered on this computer: \(change); \(protection) can't be switched off again, "
            + "only uninstalling takes it down"
    }

    /// The app rules and not-a-browser entries that need a choice, under a heading each.
    public var choiceLines: [String] {
        let window = system == .linux ? "the corn-control window (Choose App…)" : "the corn-control app"
        var lines: [String] = []
        if !apps.isEmpty {
            lines.append("app rules that close nothing here; they are kept, choose each one's app in \(window):")
            lines += apps.map { "  \($0.blockName): \(Describe.app($0.rule)): \($0.why)" }
        }
        if !notBrowsers.isEmpty {
            lines.append("not-a-browser entries that match nothing here; they are kept, choose each one's app in \(window):")
            lines += notBrowsers.map { "  \($0.entry): \($0.why)" }
        }
        return lines
    }

    /// The whole report for a terminal.
    public func lines(done: Bool) -> [String] { changeLines + (dnsLine(done: done).map { [$0] } ?? []) + choiceLines }
}
