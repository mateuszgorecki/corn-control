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
        for b in blocks {
            let range = 0..<minutesPerWeek
            if b.segments.contains(where: { !range.contains($0.start) || !range.contains($0.end) }) {
                problems.append("\(b.name) has a segment outside the week")
            } else if !b.overlappingSegments.isEmpty {
                problems.append("\(b.name) has overlapping segments")
            }
        }
        return problems
    }
}
