import Foundation
import ArtFlexPolicies

/// macOS editor lifetime owner. Model geometry stays in Core; native draft presentations live here.
/// The workspace facade forwards to this storage so replacement cannot leave a second live copy.
@MainActor
final class WorkspaceEditingSessions {
    var onStateChange: (() -> Void)?
    let preparation = DocumentPreparationCoordinator()
    let selectionPreview = LatestPreviewCoordinator<SelectionShape?>()
    let texture = TextureFillEditingSession()
    let transform = TransformEditingSession()
    let color = AdjustmentPreviewSession<ColorAdjustmentSession>()
    let curves = AdjustmentPreviewSession<CurveAdjustmentSession>()
    let bucket = DocumentPreparationCoordinator()
    let gradient = GradientSessionController()
    private(set) var generation: UInt64 = 0
    struct LayerPickContext {
        let id: UUID
        let document: ArtDocument
        let contentRevision: UInt64
    }
    var layerPickContext: LayerPickContext?
    var activeMaskEditingLayerID: LayerID? { willSet { onStateChange?() } }
    var lastLayerMaskStrokeSample: CanvasStrokeSample?
    var maskStrokeHistoryAccepted = false
    var isPreparingDocumentEdit: Bool = false { willSet { onStateChange?() } }
    var editableLayerDraft: EditableLayerDraft? { willSet { onStateChange?() } didSet { if oldValue !== editableLayerDraft { oldValue?.cancel() } } }
    var selectionRefinementDraft: SelectionRefinementDraft? { willSet { onStateChange?() } }
    var selectionPreviewRequest: UUID = UUID()
    var canvasCropState: CanvasCropInteractionState = CanvasCropInteractionState() { willSet { onStateChange?() } }
    var patternPlacementPhase: PatternPlacementPhase = PatternPlacementPhase.idle { willSet { onStateChange?() } }
    var isApplyingPatternPlacementCommit: Bool = false { willSet { onStateChange?() } }
    var straightLineState: StraightLineInteractionState = StraightLineInteractionState() { willSet { onStateChange?() } }
    var polygonSelectionState: PolygonSelectionInteractionState = PolygonSelectionInteractionState() { willSet { onStateChange?() } }
    var lasso = LassoSamples()

    init() {
        let changed: () -> Void = { [weak self] in self?.onStateChange?() }
        gradient.onStateChange = changed
        texture.onChange = changed
        transform.onChange = changed
        bucket.onActivityChange = changed
    }

    /// History restores document state, not transient input targets. Never keep
    /// a target whose surface disappeared or whose layer is no longer active.
    func reconcileMaskTarget(with document: ArtDocument) {
        guard let id = activeMaskEditingLayerID else { return }
        guard id != document.activeLayerID || document.layer(id)?.mask == nil else { return }
        clearMaskTarget()
    }

    private func clearMaskTarget() {
        activeMaskEditingLayerID = nil
        lastLayerMaskStrokeSample = nil
        maskStrokeHistoryAccepted = false
    }

    var hasModalDraft: Bool {
        isPreparingDocumentEdit || editableLayerDraft != nil || selectionRefinementDraft != nil || texture.settings != nil
    }

    var persistenceActivity: PersistenceEditingActivity {
        var value: PersistenceEditingActivity = []
        if hasModalDraft { value.insert(.gesture) }
        if isApplyingPatternPlacementCommit || gradient.isCommitting || transform.applying || bucket.isRunning || preparation.isRunning {
            value.insert(.pixelCommit)
        }
        if transform.active { value.insert(.transform) }
        if patternPlacementPhase.draft != nil { value.insert(.pattern) }
        if gradient.linear.phase != .idle || gradient.sector.phase != .idle { value.insert(.gradient) }
        if canvasCropState.bounds != nil { value.insert(.crop) }
        if texture.gesture != nil || !lasso.raw.isEmpty || polygonSelectionState.phase == .building { value.insert(.gesture) }
        if color.value != nil || curves.value != nil { value.insert(.adjustment) }
        if straightLineState.phase == .pending { value.insert(.pendingLine) }
        return value
    }

    func disposeForReplacement() {
        generation &+= 1
        layerPickContext = nil
        clearMaskTarget()
        preparation.cancel(); isPreparingDocumentEdit = false
        selectionPreview.cancel(); selectionPreviewRequest = UUID(); selectionRefinementDraft = nil
        texture.reset()
        editableLayerDraft = nil
        gradient.cancel()
        color.reset()
        curves.reset()
        transform.reset()
        bucket.cancel()
        patternPlacementPhase = .idle
        isApplyingPatternPlacementCommit = false
        canvasCropState.cancel()
        straightLineState = .init()
        polygonSelectionState = .init()
        lasso = LassoSamples()
    }
}
