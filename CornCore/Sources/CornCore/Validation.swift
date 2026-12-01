import Foundation

extension Configuration {
    /// Why the daemon can't accept this configuration; empty when it can.
    /// Overlapping segments are refused because the block's rule at a minute would depend on segment order.
    public var problems: [String] {
        var problems: [String] = []
        var seen = Set<UUID>()
        for b in blocks where !seen.insert(b.id).inserted {
            problems.append("block ID \(b.id.uuidString) is used more than once")
        }
        // Blocks and filters share the lock state, keyed by ID.
        for f in filters where !seen.insert(f.id).inserted {
            problems.append("filter ID \(f.id.uuidString) is used more than once")
        }
        var names = Set<String>()
        for f in filters where !names.insert(f.name.lowercased()).inserted {
            problems.append("more than one filter is named \(f.name)")
        }
        problems += filters.compactMap(\.problem)
        if filters.filter({ $0.resolver != nil }).count > 1 { problems.append("only one filter can hold resolver settings") }
        for b in blocks {
            if !b.segments.allSatisfy(\.isInWeek) {
                problems.append("\(b.name) has a segment outside the week")
            } else if !b.overlappingSegments.isEmpty {
                problems.append("\(b.name) has overlapping segments")
            }
        }
        if notBrowsers.contains(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
            problems.append("the not-a-browser list has an empty bundle ID")
        }
        return problems
    }
}
