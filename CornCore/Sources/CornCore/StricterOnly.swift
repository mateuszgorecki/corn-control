import Foundation

/// A part of a block an edit can loosen; the editor shows the warning next to it.
public enum BlockPart: String, CaseIterable, Hashable, Sendable {
    case enabled, sites, exceptions, apps, schedule, lock
}

extension BlockStatus.LockStatus {
    /// Whether loosening changes need an unlock now (locked, waiting, challenge or permanent).
    public var isLocked: Bool {
        switch self {
        case .none, .unlocked: false
        case .locked, .waiting, .challenge, .permanent: true
        }
    }

    /// Whether the app offers `Lock again`: unlocked with no end.
    public var canLockAgain: Bool {
        if case .unlocked(_, true?) = self { return true }
        return false
    }
}

/// The editor of a locked block: it offers only edits that keep the block at least as strict as the
/// daemon holds it (`ChangeClassifier`), and says which parts of the draft loosen it. Each part is judged
/// on its own against the saved block, so a half-typed field elsewhere never unlocks a control. The
/// daemon still decides on save.
public struct StricterOnly: Sendable {
    /// The block as the daemon holds it.
    public let saved: Block
    /// The draft being edited.
    public let draft: BlockDraft
    /// The parts of the draft that loosen the saved block; a part that doesn't build yet isn't listed.
    public let loosened: Set<BlockPart>
    /// Whether the whole draft builds and loosens the block (Save needs an unlock).
    public let loosens: Bool

    public init(saved: Block, draft: BlockDraft) {
        self.saved = saved
        self.draft = draft
        loosened = Set(BlockPart.allCases.filter { part in
            Self.only(part, of: draft, over: saved).block
                .map { ChangeClassifier.loosenedParts(from: saved, to: $0).contains(part) } ?? false
        })
        loosens = !loosened.isEmpty || draft.block.map { !ChangeClassifier.isTightening(from: saved, to: $0) } == true
    }

    /// Whether the editor offers `change`. Every part it touches must build on its own and either keep the
    /// saved block's strictness or, in a part that loosens already, be no weaker than the draft is now (a
    /// step back towards the saved block). A part that doesn't build (an empty time) offers nothing.
    public func offers(_ change: (inout BlockDraft) -> Void) -> Bool {
        var changed = draft
        change(&changed)
        for part in BlockPart.allCases where !Self.same(part, draft, changed) {
            guard let new = Self.only(part, of: changed, over: saved).block else { return false }
            if !ChangeClassifier.loosenedParts(from: saved, to: new).contains(part) { continue }
            guard let now = Self.only(part, of: draft, over: saved).block,
                  !ChangeClassifier.loosenedParts(from: now, to: new).contains(part) else { return false }
        }
        return true
    }

    /// Deleting is offered for a disabled block only (it blocks nothing), as `LockEngine.authorizeDeletion`.
    public var offersDeletion: Bool { !saved.enabled }

    /// The saved block as a draft with only `part` taken from `draft`.
    static func only(_ part: BlockPart, of draft: BlockDraft, over saved: Block) -> BlockDraft {
        var d = BlockDraft(saved)
        switch part {
        case .enabled: d.enabled = draft.enabled
        case .sites: d.web = draft.web
        case .exceptions: d.exceptions = draft.exceptions
        case .apps: d.apps = draft.apps
        case .schedule: (d.mode, d.continuousBreak, d.segments) = (draft.mode, draft.continuousBreak, draft.segments)
        case .lock: d.lock = draft.lock
        }
        return d
    }

    /// Whether `part` reads the same in both drafts.
    static func same(_ part: BlockPart, _ a: BlockDraft, _ b: BlockDraft) -> Bool {
        switch part {
        case .enabled: a.enabled == b.enabled
        case .sites: a.web == b.web
        case .exceptions: a.exceptions == b.exceptions
        case .apps: a.apps == b.apps
        case .schedule: a.mode == b.mode && a.continuousBreak == b.continuousBreak && a.segments == b.segments
        case .lock: a.lock == b.lock
        }
    }
}
