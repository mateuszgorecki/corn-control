import Foundation

/// A part of a filter an edit can loosen; the editor shows the warning next to it.
public enum FilterPart: String, CaseIterable, Hashable, Sendable {
    case enabled, lists, allowlist, extraDomains, lock
}

/// The editor of a locked filter, like `StricterOnly` for a block: it offers only edits that keep the filter at
/// least as strict as the daemon holds it (`ChangeClassifier.isTightening`), and says which parts of the draft
/// loosen it, each judged on its own against the saved filter. The daemon still decides on save.
public struct FilterStricterOnly: Sendable {
    /// The filter as the daemon holds it.
    public let saved: Filter
    public let draft: FilterDraft
    /// The parts of the draft that loosen the saved filter; a part that doesn't build yet isn't listed.
    public let loosened: Set<FilterPart>
    /// Whether the whole draft builds and loosens the filter (Save needs an unlock).
    public let loosens: Bool

    public init(saved: Filter, draft: FilterDraft) {
        self.saved = saved
        self.draft = draft
        loosened = Set(FilterPart.allCases.filter { part in
            Self.only(part, of: draft, over: saved).filter.map { !ChangeClassifier.isTightening(from: saved, to: $0) } ?? false
        })
        loosens = !loosened.isEmpty || draft.filter.map { !ChangeClassifier.isTightening(from: saved, to: $0) } == true
    }

    /// Whether the editor offers `change`: every part it touches builds on its own and keeps the saved filter's
    /// strictness, or, in a part that loosens already, is no weaker than the draft is now.
    public func offers(_ change: (inout FilterDraft) -> Void) -> Bool {
        var changed = draft
        change(&changed)
        for part in FilterPart.allCases where !Self.same(part, draft, changed) {
            guard let new = Self.only(part, of: changed, over: saved).filter else { return false }
            if ChangeClassifier.isTightening(from: saved, to: new) { continue }
            guard let now = Self.only(part, of: draft, over: saved).filter,
                  ChangeClassifier.isTightening(from: now, to: new) else { return false }
        }
        return true
    }

    /// Deleting is offered for a filter that is off and holds no resolver settings, as `LockEngine.authorizeDeletion`.
    public var offersDeletion: Bool { !saved.enabled && !saved.alwaysLocked }

    /// The saved filter as a draft with only `part` taken from `draft`.
    static func only(_ part: FilterPart, of draft: FilterDraft, over saved: Filter) -> FilterDraft {
        var d = FilterDraft(saved)
        switch part {
        case .enabled: d.enabled = draft.enabled
        case .lists: d.sources = draft.sources
        case .allowlist: d.allowlist = draft.allowlist
        case .extraDomains: d.extraDomains = draft.extraDomains
        case .lock: d.lock = draft.lock
        }
        return d
    }

    static func same(_ part: FilterPart, _ a: FilterDraft, _ b: FilterDraft) -> Bool {
        switch part {
        case .enabled: a.enabled == b.enabled
        case .lists: a.sources == b.sources
        case .allowlist: a.allowlist == b.allowlist
        case .extraDomains: a.extraDomains == b.extraDomains
        case .lock: a.lock == b.lock
        }
    }
}
