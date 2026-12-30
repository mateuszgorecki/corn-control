import CornCore
import Foundation

/// One open block editor: the draft as typed, and the daemon's answer to the last save, delete or "Lock again".
/// The draft is the editor's alone: a refresh of `WindowState` never touches it, so an edit in progress isn't lost
/// or overwritten. What the editor offers is read from the state on every refresh (a lock or unlock switches it
/// without reopening). Whether a change is allowed stays the daemon's decision.
public struct EditorSession: Sendable {
    public var draft: BlockDraft
    /// The draft as the editor opened it: closing an editor whose draft differs throws work away.
    public let opened: BlockDraft
    public let isNew: Bool
    /// The daemon's refusal or failure of the last request, shown above the buttons.
    public var daemonError: String?
    /// The daemon refused the last save or delete because of the lock: the editor offers "Unlock…".
    public var refused = false
    /// A request is on its way: Save, Delete and "Lock again" wait.
    public var busy = false

    public init(new: Void = ()) {
        draft = BlockDraft()
        opened = draft
        isNew = true
    }

    public init(editing block: Block) {
        draft = BlockDraft(block)
        opened = draft
        isNew = false
    }

    /// The form takes input: not while a request is on its way, so what it sends is what the form shows (a draft
    /// changed meanwhile would be thrown away when a save closes the editor). The answer makes it editable again.
    public var editable: Bool { !busy }

    /// Cancel and Escape ask before closing: the draft was changed, or rules are typed in a box (`typed`) but not
    /// added yet.
    public func asksBeforeClosing(typed: [RuleInput]) -> Bool {
        draft != opened || typed.contains { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    // MARK: What the state says about the block

    /// Stricter-only editing while the daemon says the saved block is locked; `nil` for full editing.
    public func stricter(_ state: WindowState) -> StricterOnly? {
        guard !isNew, state.status(of: draft.id)?.lock.isLocked == true, let saved = state.block(draft.id) else { return nil }
        return StricterOnly(saved: saved, draft: draft)
    }

    /// The line at the top of the editor.
    public enum Banner: Equatable, Sendable {
        /// "Locked — you can only make this block stricter." with "Unlock…".
        case locked
        /// "Unlocked — you can loosen this block until you lock it again." with "Lock again".
        case unlocked
    }

    public func banner(_ state: WindowState) -> Banner? {
        if stricter(state) != nil { return .locked }
        if !isNew, state.status(of: draft.id)?.lock.canLockAgain == true { return .unlocked }
        return nil
    }

    /// The block was deleted elsewhere while this editor was open (only an existing block can be).
    public func vanished(_ state: WindowState) -> Bool {
        !isNew && state.reach == .answering && state.block(draft.id) == nil
    }

    // MARK: Controls

    /// Whether the editor offers `change` of the draft (always, unless the block is locked).
    public func offers(_ state: WindowState, _ change: (inout BlockDraft) -> Void) -> Bool {
        stricter(state)?.offers(change) ?? true
    }

    /// The parts of the draft that loosen the locked block ("This loosens a locked block" next to each).
    public func loosened(_ state: WindowState) -> Set<BlockPart> { stricter(state)?.loosened ?? [] }

    /// Save is on: the draft builds, nothing is on its way, and it doesn't loosen a locked block.
    public func canSave(_ state: WindowState) -> Bool {
        draft.block != nil && !busy && stricter(state)?.loosens != true
    }

    /// Delete is shown for an existing block and on unless the block is locked and on (`StricterOnly.offersDeletion`).
    public func canDelete(_ state: WindowState) -> Bool {
        !isNew && !busy && (stricter(state)?.offersDeletion ?? true)
    }

    /// New exceptions loosen a block, so a locked one takes none.
    public func addingExceptionsLocked(_ state: WindowState) -> Bool { stricter(state) != nil }

    /// Removing a site (`exceptions` false) or an exception is offered.
    public func offersRemoving(_ rule: WebRule, exceptions: Bool, _ state: WindowState) -> Bool {
        offers(state) { d in if exceptions { d.exceptions.removeAll { $0 == rule } } else { d.web.removeAll { $0 == rule } } }
    }

    public func offersRemoving(_ app: AppRule, _ state: WindowState) -> Bool {
        offers(state) { $0.apps.removeAll { $0 == app } }
    }

    /// The modes offered (the chosen one always is).
    public func offersMode(_ mode: BlockMode, _ state: WindowState) -> Bool {
        draft.mode == mode || offers(state) { $0.mode = mode }
    }

    /// The start days offered for segment `i` (0 = Monday), the chosen one always.
    public func dayChoices(segment i: Int, _ state: WindowState) -> [Int] {
        (0 ..< 7).filter { d in draft.segments[i].day == d || offers(state) { $0.segments[i].day = d } }
    }

    /// The end days offered for segment `i`, as days after its start.
    public func endDayChoices(segment i: Int, _ state: WindowState) -> [Int] {
        (0 ... 7).filter { n in draft.segments[i].endsAfterDays == n || offers(state) { $0.segments[i].endsAfterDays = n } }
    }

    public func offersRemovingSegment(_ i: Int, _ state: WindowState) -> Bool {
        let id = draft.segments[i].id
        return offers(state) { $0.segments.removeAll { $0.id == id } }
    }

    /// Where a break rule sits: the continuous block's, or segment `i`'s.
    public enum BreakSlot: Hashable, Sendable {
        case continuous
        case segment(Int)
    }

    public func breakRule(_ slot: BreakSlot) -> BreakDraft {
        switch slot {
        case .continuous: draft.continuousBreak
        case let .segment(i): draft.segments[i].breakRule
        }
    }

    public static func set(_ rule: BreakDraft, at slot: BreakSlot, in draft: inout BlockDraft) {
        switch slot {
        case .continuous: draft.continuousBreak = rule
        case let .segment(i): draft.segments[i].breakRule = rule
        }
    }

    /// Whether `change` of the break rule at `slot` is offered.
    public func offersBreak(_ slot: BreakSlot, _ state: WindowState, _ change: (inout BreakDraft) -> Void) -> Bool {
        var rule = breakRule(slot)
        change(&rule)
        if rule == breakRule(slot) { return true }
        return offers(state) { Self.set(rule, at: slot, in: &$0) }
    }

    /// The allowance resets offered at `slot`, the chosen one always.
    public func resetChoices(_ slot: BreakSlot, _ state: WindowState) -> [AllowanceReset] {
        [AllowanceReset.segment, .day, .week].filter { r in offersBreak(slot, state) { $0.reset = r } }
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

    /// Whether switching day `d` of the lock window on or off is offered.
    public func offersWindowDay(_ d: Int, _ state: WindowState) -> Bool {
        offersLock(state) { if !$0.window.days.insert(d).inserted { $0.window.days.remove(d) } }
    }

    // MARK: Apps on Linux

    /// What the editor says under each app rule that closes nothing on Linux (as `cornctl list` says it).
    public static func appNote(_ rule: AppRule, resolve: (String) -> String = LinuxAppRules.resolvingSymlinks,
                               isScript: (String) -> Bool = { LinuxLaunchers.isScript($0) }) -> String? {
        LinuxAppRules.notEnforced(rule, resolve: resolve, isScript: isScript).map { "not enforced on Linux: \($0)" }
    }

    /// Adds `rule` unless it is there already.
    public mutating func add(_ rule: AppRule) {
        if !draft.apps.contains(rule) { draft.apps.append(rule) }
    }

    // MARK: Requests and answers

    /// The request of Save (`nil` while the draft doesn't build).
    public var saveRequest: DaemonRequest? { draft.block.map { .saveBlock($0) } }

    public var deleteRequest: DaemonRequest { .deleteBlock(draft.id.uuidString) }

    public var lockAgainRequest: DaemonRequest { .lock(block: draft.id.uuidString) }

    /// What a request does to the editor.
    public enum Sent: Sendable { case save, delete, lockAgain }

    /// Takes the answer to `sent`; returns whether the editor closes (a save or delete the daemon took).
    public mutating func answered(_ outcome: Outcome, to sent: Sent) -> Bool {
        busy = false
        let problem = Notice.problem(outcome)
        if case .lockAgain = sent {
            daemonError = problem
            refused = false
            return false
        }
        guard let problem else { return true }
        daemonError = problem
        if case .reply(.refused) = outcome { refused = true } else { refused = false }
        return false
    }

    /// The title of the save button.
    public var saveTitle: String { isNew ? "Create" : "Save" }

    /// The editor's title.
    public var title: String { isNew ? "New Block" : "Edit Block" }
}

/// Site rules or exceptions being added: the text typed in the box (one rule per line) and the problems of the last
/// "Add".
public struct RuleInput: Equatable, Sendable {
    public var text = ""
    public var problems: [String] = []

    public init() {}

    /// The box's text changed: the last "Add"'s problems go.
    public mutating func typed(_ text: String) {
        if text != self.text { problems = [] }
        self.text = text
    }

    /// "Add" is on: there is at least one rule in the box.
    public var canAdd: Bool { !WebRule.rules(fromLines: text).isEmpty }

    /// Adds the box's rules to the draft; the box is emptied when every rule was taken.
    public mutating func add(to draft: inout BlockDraft, exceptions: Bool) {
        problems = draft.addRules(text, exceptions: exceptions)
        if problems.isEmpty { text = "" }
    }

    /// Problems of what is typed now, plus those of the last "Add", each once.
    public var shown: [String] {
        var seen = Set<String>()
        return (WebRule.rules(fromLines: text).compactMap(\.problem) + problems).filter { seen.insert($0).inserted }
    }
}

/// Names of days and end days in the schedule's choices.
public enum DayNames {
    public static let full = ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"]

    /// Label of the end-day choice `after` days past `start`: "same day", or the day's name.
    public static func endDay(start: Int, after: Int) -> String {
        switch after {
        case 0: "same day"
        case 7: "\(full[(start + 7) % 7]) next week"
        default: full[(start + after) % 7]
        }
    }

    /// Monday-based day of `date` (0 = Monday), the day a new segment starts on.
    public static func today(_ date: Date, calendar: Calendar = .current) -> Int {
        (calendar.component(.weekday, from: date) + 5) % 7
    }
}
