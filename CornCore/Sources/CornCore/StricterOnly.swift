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
}

/// The editor of a locked block: it offers only edits that keep the block at least as strict as the
/// daemon holds it (`ChangeClassifier`), and says which parts of the draft loosen it. The daemon still
/// decides on save.
public struct StricterOnly: Sendable {
    /// The block as the daemon holds it.
    public let saved: Block
    /// The draft being edited.
    public let draft: BlockDraft
    /// The parts the draft loosens now; empty while the draft doesn't build (a half-typed time).
    public let loosened: Set<BlockPart>

    public init(saved: Block, draft: BlockDraft) {
        self.saved = saved
        self.draft = draft
        loosened = draft.block.map { ChangeClassifier.loosenedParts(from: saved, to: $0) } ?? []
    }

    /// Whether the draft can be saved without an unlock.
    public var loosens: Bool { !loosened.isEmpty }

    /// Whether the editor offers `change`: it loosens no part the draft doesn't loosen already. A change
    /// that leaves the draft unbuildable is offered; the live check judges it once it builds.
    public func offers(_ change: (inout BlockDraft) -> Void) -> Bool {
        var changed = draft
        change(&changed)
        guard let new = changed.block else { return true }
        return ChangeClassifier.loosenedParts(from: saved, to: new).isSubset(of: loosened)
    }

    /// Deleting is offered for a disabled block only (it blocks nothing), as `LockEngine.authorizeDeletion`.
    public var offersDeletion: Bool { !saved.enabled }
}
