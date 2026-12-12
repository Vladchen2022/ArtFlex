import Foundation

/// A nil pending snapshot means the committed tip is in use. A snapshot
/// with a nil mask is a real edit that switches to a procedural tip.
struct BrushTipDraft: Sendable {
    private(set) var pending: BrushTipDraftSnapshot?
    private var history = BrushTipDraftHistory()

    var canUndo: Bool { history.canUndo }
    var canRedo: Bool { history.canRedo }

    enum Edit {
        case replace(BrushTipDraftSnapshot)
        case undo
        case redo
    }

    mutating func apply(_ edit: Edit, baseline: BrushTipDraftSnapshot) -> Bool {
        let current = pending ?? baseline
        let next: BrushTipDraftSnapshot
        switch edit {
        case let .replace(snapshot):
            guard current != snapshot else { return false }
            history.record(current: current, next: snapshot)
            next = snapshot
        case .undo:
            guard let snapshot = history.undo(current: current) else { return false }
            next = snapshot
        case .redo:
            guard let snapshot = history.redo(current: current) else { return false }
            next = snapshot
        }
        pending = next == baseline ? nil : next
        return true
    }
}
