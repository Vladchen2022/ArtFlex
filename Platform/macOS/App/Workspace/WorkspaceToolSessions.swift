import Foundation
import Metal

/// Color and curves each own a separate lane. Coalesce slider updates into
/// one redraw and never let an obsolete callback release a newer request.
@MainActor
final class AdjustmentPreviewSession<Value> {
    var value: Value?
    private(set) var token: UInt64 = 0
    private(set) var rendering = false
    private(set) var needsResubmit = false

    func begin(eligible: Bool = true) -> UInt64? {
        if rendering {
            needsResubmit = true
            return nil
        }
        guard eligible else { return nil }
        token &+= 1
        rendering = true
        needsResubmit = false
        return token
    }

    enum Completion { case publish, resubmit }
    func finish(_ request: UInt64) -> Completion? {
        guard rendering, request == token else { return nil }
        rendering = false
        defer { needsResubmit = false }
        return needsResubmit ? .resubmit : .publish
    }

    func invalidate() {
        token &+= 1
        rendering = false
        needsResubmit = false
    }

    func reset() {
        invalidate()
        value = nil
    }
}

@MainActor
final class TransformEditingSession {
    var onChange: (() -> Void)?
    struct Draft {
        var state = TransformInteractionState()
        var offset = CanvasPoint(x: 0, y: 0)
        var preview = FreeTransformPreview.identity
        var mesh: MeshWarpGrid?
        var indices: Set<Int> = []
        var dragging = false
        var mode: FreeTransformInteractionMode?
        var draggedIndices: Set<Int>?
        var usesImplicitSelection = false
        var implicitShape: SelectionShape?
    }

    var draft = Draft() { willSet { onChange?() } }
    private(set) var requestID: UUID? {
        willSet { if (requestID == nil) != (newValue == nil) { onChange?() } }
    }
    var applying: Bool { requestID != nil }
    var active: Bool { draft.state.isActive }

    func beginCommit() -> UUID {
        let id = UUID()
        requestID = id
        return id
    }

    func finishWaiting(_ id: UUID) -> Bool {
        guard requestID == id else { return false }
        requestID = nil
        return true
    }

    func rejectCommit() {
        requestID = nil
        draft.state.destinationAfterApply = nil
    }

    func reset() {
        requestID = nil
        draft = Draft()
    }
}

@MainActor
final class TextureFillEditingSession {
    var onChange: (() -> Void)?
    let previews = LatestPreviewCoordinator<WorkspaceUncheckedBox<MTLTexture>>()
    var gesture: TextureFillGestureState?
    var recent: RecentTextureFill?
    var computing = false { willSet { if computing != newValue { onChange?() } } }
    var error: String? { willSet { if error != newValue { onChange?() } } }
    var settings: TextureFillTipSettings? { willSet { onChange?() } }
    var initial: RecentTextureFill?
    var original: MTLTexture?
    var adjustable = false { willSet { if adjustable != newValue { onChange?() } } }

    func discardAdjustment() {
        previews.cancel()
        computing = false
        initial = nil
        recent = nil
        if settings != nil { settings = nil }
        error = nil
        original = nil
        adjustable = false
    }

    func reset() {
        discardAdjustment()
        gesture = nil
    }
}
