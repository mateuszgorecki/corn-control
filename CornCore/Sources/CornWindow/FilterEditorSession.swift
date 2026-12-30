import CornCore
import Foundation

/// One open filter editor, like `EditorSession` for a block: the draft as typed, and the daemon's answer to the last
/// save, delete or "Lock again". A refresh never touches the draft; what the editor offers is read from the state on
/// every refresh. Whether a change is allowed stays the daemon's decision.
public struct FilterEditorSession: Sendable {
    public var draft: FilterDraft
    /// The draft as the editor opened it: closing an editor whose draft differs throws work away.
    public let opened: FilterDraft
    public let isNew: Bool
    /// The daemon's refusal or failure of the last request, shown above the buttons.
    public var daemonError: String?
    /// The daemon refused the last save or delete because of the lock: the editor offers "Unlock…".
    public var refused = false
    /// A request is on its way: Save, Delete and "Lock again" wait, and the form takes no input.
    public var busy = false

    public init(new: Void = ()) {
        draft = FilterDraft()
        opened = draft
        isNew = true
    }

    public init(editing filter: Filter) {
        draft = FilterDraft(filter)
        opened = draft
        isNew = false
    }

    public var target: LockTarget { .filter(draft.id) }

    /// The form takes input: not while a request is on its way.
    public var editable: Bool { !busy }

    /// Cancel, Escape and closing the window ask before closing: the draft was changed, or text is typed in one of
    /// the boxes (`typed`) but not added yet.
    public func asksBeforeClosing(typed: [String]) -> Bool {
        draft != opened || typed.contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    // MARK: What the state says about the filter

    /// Stricter-only editing while the daemon says the saved filter is locked; `nil` for full editing.
    public func stricter(_ state: WindowState) -> FilterStricterOnly? {
        guard !isNew, let saved = state.filter(draft.id) else { return nil }
        guard saved.alwaysLocked || state.filterStatus(of: draft.id)?.lock.isLocked == true else { return nil }
        return FilterStricterOnly(saved: saved, draft: draft)
    }

    /// The line at the top of the editor.
    public enum Banner: Equatable, Sendable {
        /// "Locked — you can only make this filter stricter." with "Unlock…".
        case locked
        /// "Unlocked — you can loosen this filter until you lock it again." with "Lock again".
        case unlocked
        /// "Always locked — this filter holds the resolver settings, so it can only get stricter." (no button).
        case always
    }

    public func banner(_ state: WindowState) -> Banner? {
        if stricter(state) != nil { return draft.isProtection ? .always : .locked }
        if !isNew, state.filterStatus(of: draft.id)?.lock.canLockAgain == true { return .unlocked }
        return nil
    }

    /// The filter was deleted elsewhere while this editor was open.
    public func vanished(_ state: WindowState) -> Bool {
        !isNew && state.reach == .answering && state.filter(draft.id) == nil
    }

    // MARK: Controls

    /// Whether the editor offers `change` of the draft (always, unless the filter is locked).
    public func offers(_ state: WindowState, _ change: (inout FilterDraft) -> Void) -> Bool {
        stricter(state)?.offers(change) ?? true
    }

    /// The parts of the draft that loosen the locked filter ("This loosens a locked filter" next to each).
    public func loosened(_ state: WindowState) -> Set<FilterPart> { stricter(state)?.loosened ?? [] }

    /// Save is on: the draft builds, nothing is on its way, and it doesn't loosen a locked filter.
    public func canSave(_ state: WindowState) -> Bool {
        draft.filter != nil && !busy && stricter(state)?.loosens != true
    }

    /// Delete is shown for an existing filter without resolver settings, and on unless it is locked and on.
    public var showsDelete: Bool { !isNew && !draft.isProtection }

    public func canDelete(_ state: WindowState) -> Bool {
        showsDelete && !busy && (stricter(state)?.offersDeletion ?? true)
    }

    /// New allowlist entries loosen a filter, so a locked one takes none.
    public func addingAllowlistLocked(_ state: WindowState) -> Bool { stricter(state) != nil }

    public func offersRemoving(_ source: ListSource, _ state: WindowState) -> Bool {
        offers(state) { $0.sources.removeAll { $0 == source } }
    }

    public func offersRemoving(domain: String, allowlist: Bool, _ state: WindowState) -> Bool {
        offers(state) { d in if allowlist { d.allowlist.removeAll { $0 == domain } } else { d.extraDomains.removeAll { $0 == domain } } }
    }

    /// Whether `change` of the lock is offered (only stronger ones while locked).
    public func offersLock(_ state: WindowState, _ change: (inout LockDraft) -> Void) -> Bool {
        var lock = draft.lock
        change(&lock)
        if lock == draft.lock { return true }
        return offers(state) { $0.lock = lock }
    }

    public func textKindChoices(_ state: WindowState) -> [TextKind] {
        [TextKind.characters, .words].filter { k in offersLock(state) { $0.textKind = k } }
    }

    public func windowKindChoices(_ state: WindowState) -> [LockWindow.Kind] {
        [LockWindow.Kind.lockedDuring, .unlockableOnlyDuring].filter { k in offersLock(state) { $0.window.kind = k } }
    }

    public func offersWindowDay(_ d: Int, _ state: WindowState) -> Bool {
        offersLock(state) { if !$0.window.days.insert(d).inserted { $0.window.days.remove(d) } }
    }

    // MARK: Requests and answers

    /// The request of Save (`nil` while the draft doesn't build).
    public var saveRequest: DaemonRequest? { draft.filter.map { .saveFilter($0) } }

    public var deleteRequest: DaemonRequest { .deleteFilter(draft.id.uuidString) }

    public var lockAgainRequest: DaemonRequest { .lockFilter(filter: draft.id.uuidString) }

    /// Takes the answer to `sent`; returns whether the editor closes (a save or delete the daemon took).
    public mutating func answered(_ outcome: Outcome, to sent: EditorSession.Sent) -> Bool {
        busy = false
        let problem = Notice.problem(outcome)
        if case .lockAgain = sent {
            daemonError = problem
            refused = false
            return false
        }
        guard let problem else { return true }
        daemonError = problem
        // A filter that holds resolver settings can't be unlocked: no offer.
        if case .reply(.refused) = outcome { refused = !draft.isProtection } else { refused = false }
        return false
    }

    public var saveTitle: String { isNew ? "Create" : "Save" }

    public var title: String { isNew ? "New Filter" : "Edit Filter" }
}

/// Domains being added to the allowlist or the extra domains: the text typed (one per line) and the problems of the
/// last "Add".
public struct DomainInput: Equatable, Sendable {
    public var text = ""
    public var problems: [String] = []

    public init() {}

    public mutating func typed(_ text: String) {
        if text != self.text { problems = [] }
        self.text = text
    }

    public var canAdd: Bool { !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// Adds the box's domains to the draft; the box is emptied when every domain was taken.
    public mutating func add(to draft: inout FilterDraft, allowlist: Bool) {
        problems = draft.addDomains(text, toAllowlist: allowlist)
        if problems.isEmpty { text = "" }
    }
}

/// A list source being added: its URL as typed, its format, and why the last "Add" refused it.
public struct SourceInput: Equatable, Sendable {
    public var url = ""
    public var format = ListFormat.domains
    public var problem: String?

    public init() {}

    public mutating func typed(_ url: String) {
        if url != self.url { problem = nil }
        self.url = url
    }

    public var canAdd: Bool { !url.trimmingCharacters(in: .whitespaces).isEmpty }

    public mutating func add(to draft: inout FilterDraft) {
        problem = draft.addSource(url, format: format)
        if problem == nil { url = "" }
    }
}
