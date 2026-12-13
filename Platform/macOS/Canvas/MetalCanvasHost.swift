import MetalKit
import SwiftUI
import os
@preconcurrency import Metal

/// AppKit raises an Objective-C exception for unsupported pressure/subtype reads.
/// A native tablet or pressure event has pressure, but no mouse subtype.
struct CanvasPressureReading {
    let raw: Float
    let mouseSubtype: NSEvent.EventSubtype?
    var isTabletLike: Bool { mouseSubtype == nil || mouseSubtype == .tabletPoint }

    init?(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown, .leftMouseDragged, .leftMouseUp:
            mouseSubtype = event.subtype
        case .tabletPoint, .pressure:
            mouseSubtype = nil
        default:
            return nil
        }
        raw = event.pressure
    }
}

func resolveBrushInputPressure(
    rawPressure: Float,
    isTabletLikeEvent: Bool,
    eventSubtypeIsTabletPoint: Bool,
    sawTabletAuxiliaryEvent: Bool,
    lastPressure: Float?,
    strokeInputSampleCount: Int,
    minimumTabletPressure: Float,
    debugForceConstantPressure: Bool
) -> Float {
    let normalizedPressure: Float
    let shouldTrustRawPressure = isTabletLikeEvent || !sawTabletAuxiliaryEvent

    if rawPressure > 0, shouldTrustRawPressure {
        let clamped = min(max(rawPressure, 0), 1)
        let shouldBypassPressureWarmup =
            isTabletLikeEvent &&
            strokeInputSampleCount < 6
        if shouldBypassPressureWarmup {
            normalizedPressure = clamped
        } else if let lastPressure {
            let delta = abs(clamped - lastPressure)
            let previousWeight: Float
            switch delta {
            case ..<0.04:
                previousWeight = 0.82
            case ..<0.12:
                previousWeight = 0.58
            default:
                previousWeight = 0.25
            }
            normalizedPressure = (lastPressure * previousWeight) + (clamped * (1 - previousWeight))
        } else {
            normalizedPressure = clamped
        }
    } else if eventSubtypeIsTabletPoint || sawTabletAuxiliaryEvent {
        normalizedPressure = lastPressure ?? minimumTabletPressure
    } else {
        normalizedPressure = 1
    }

    return debugForceConstantPressure ? 1 : normalizedPressure
}

func resolveAuxiliaryBrushPressureUpdate(
    rawPressure: Float,
    lastPressure: Float?,
    strokeInputSampleCount: Int,
    minimumTabletPressure: Float,
    debugForceConstantPressure: Bool
) -> Float? {
    // AppKit can deliver tabletPoint/pressureChange between positional drag events.
    // Those callbacks update pressure state only; treating them as extra positions
    // duplicates or rewinds the stroke path on some tablet drivers.
    guard rawPressure > 0 else {
        return lastPressure
    }
    return resolveBrushInputPressure(
        rawPressure: rawPressure,
        isTabletLikeEvent: true,
        eventSubtypeIsTabletPoint: true,
        sawTabletAuxiliaryEvent: true,
        lastPressure: lastPressure,
        strokeInputSampleCount: strokeInputSampleCount,
        minimumTabletPressure: minimumTabletPressure,
        debugForceConstantPressure: debugForceConstantPressure
    )
}

private func emitSelectionTraceHost(_ message: String) {
    appendSelectionTrace(message)
}

func shouldPrioritizeCanvasKeyHandlerBeforeToolShortcut(
    activeTool: ToolKind,
    event: NSEvent,
    modifiers: NSEvent.ModifierFlags
) -> Bool {
    guard modifiers.isDisjoint(with: [.command, .option, .control]) else { return false }
    if activeTool == .blockReference {
        return true
    }
    guard activeTool == .brightnessAdjust else { return false }
    guard let key = event.charactersIgnoringModifiers?.lowercased(), key.count == 1 else { return false }
    return key == "b" || key == "e"
}

enum EyedropperSamplingGestureMode: Equatable {
    case inactive
    case dedicatedTool
    case temporaryOverride

    func shouldSample(with modifiers: NSEvent.ModifierFlags) -> Bool {
        switch self {
        case .inactive:
            return false
        case .dedicatedTool:
            return true
        case .temporaryOverride:
            return modifiers.contains(.option)
        }
    }
}

func eyedropperSamplingGestureModeForMouseDown(
    activeTool: ToolKind,
    allowsTemporaryOverride: Bool,
    modifiers: NSEvent.ModifierFlags
) -> EyedropperSamplingGestureMode {
    if activeTool == .eyedropper {
        return .dedicatedTool
    }
    if allowsTemporaryOverride, modifiers.contains(.option) {
        return .temporaryOverride
    }
    return .inactive
}

func shouldBeginOutsideCanvasBrushStroke(
    activeTool: ToolKind,
    isPanModeActive: Bool,
    modifiers: NSEvent.ModifierFlags,
    startsOutsideCanvas: Bool
) -> Bool {
    activeTool == .brush &&
        !isPanModeActive &&
        !modifiers.contains(.option) &&
        startsOutsideCanvas
}

@MainActor
final class OutsideCanvasBrushInputRelay: ObservableObject {
    weak var captureView: StrokeCaptureMTKView?
    var isCapturing: Bool { captureView?.isOutsideCanvasBrushStrokeActive == true }

    func begin(with event: NSEvent) {
        captureView?.beginOutsideCanvasBrushStroke(with: event)
    }

    func append(events: [NSEvent]) {
        captureView?.appendOutsideCanvasBrushStroke(events: events)
    }

    func end(with event: NSEvent) {
        captureView?.endOutsideCanvasBrushStroke(with: event)
    }

    func cancel() {
        captureView?.cancelOutsideCanvasBrushStroke()
    }
}

struct MetalCanvasHost: NSViewRepresentable {
    let sceneSnapshot: CanvasSceneSnapshot
    let externalRedrawRevision: UInt64
    let transformSelectionShape: SelectionShape?
    let metalContext: MetalDeviceContext
    let layerSurfaceStore: StageOneLayerSurfaceStore
    let activeTool: ToolKind
    let viewportRotationDegrees: Double
    let strokeResetToken: Int
    let brushSize: Float
    let viewportRenderScale: Double
    let displaySamplingMode: CanvasDisplaySamplingMode
    let drawsTransparencyCheckerboard: Bool
    let isPanModeActive: Bool
    let isTransformingSelection: Bool
    let isFreeTransformDragging: Bool
    let activeFreeTransformInteractionMode: FreeTransformInteractionMode?
    let transformPreview: FreeTransformPreview
    let freeTransformToolMode: FreeTransformToolMode
    let meshWarpGrid: MeshWarpGrid?
    let linearGradientPreview: LinearGradientPreview?
    let sectorGradientPreview: SectorGradientPreview?
    let patternPlacementPhase: PatternPlacementPhase
    let gradientPreviewColor: RGBAColor
    let gradientSettings: GradientSettings
    let gradientPaintJitterAmount: Float
    let gradientPaintContrastAmount: Float
    let gradientDistortionAmount: Float
    let onStrokeBegan: () -> Void
    let onStrokeInput: ([CanvasStrokeSample]) -> Void
    let onStrokeEnded: () -> Void
    let onFlushPendingBrushWork: (MTLCommandBuffer) -> BrushFlushMetrics?
    let canDrainPendingBrushCommitsInteractively: (Bool) -> Bool
    let onDrainPendingBrushCommitsInteractively: (Bool) -> Void
    let onRenderingFailure: (String) -> Void
    let resolveBrushDisplayTexture: (LayerID) -> MTLTexture?
    let resolvePatternPlacementTexture: (UUID) -> MTLTexture?
    let onEyedropperSample: (CanvasPoint) -> Void
    let onBucketFill: (CanvasPoint) -> Void
    let onCanvasClick: (CanvasPoint, NSEvent.ModifierFlags, Int) -> Void
    let onCanvasHover: (CanvasPoint) -> Void
    let onCanvasExited: () -> Void
    let onStraightLineDragBegan: (CanvasPoint) -> Void
    let onStraightLineDragChanged: ([CanvasPoint]) -> Void
    let onStraightLineDragEnded: (CanvasPoint) -> Void
    let onSelectionBegan: (CanvasPoint, NSEvent.ModifierFlags) -> Void
    let onSelectionChanged: (CanvasPoint, NSEvent.ModifierFlags) -> Void
    let onSelectionChangedBatch: ([CanvasPoint], NSEvent.ModifierFlags) -> Void
    let onSelectionEnded: (CanvasPoint, NSEvent.ModifierFlags) -> Void
    let onSelectionMouseDown: (CanvasPoint, NSEvent.ModifierFlags) -> SelectionMouseDownAction
    let onMoveSelectionPreview: (Double, Double) -> Void
    let onCommitSelectionMove: () -> Void
    let onTransformBegan: (CanvasPoint, FreeTransformInteractionMode, NSEvent.ModifierFlags) -> Void
    let onTransformChanged: (CanvasPoint, NSEvent.ModifierFlags) -> Void
    let onTransformEnded: (CanvasPoint, NSEvent.ModifierFlags) -> Void
    let onTransformOffsetChanged: (CanvasPoint) -> Void
    let onCanvasRotationChanged: (Double) -> Void
    let onViewportPan: (Double, Double) -> Void
    let onViewportZoom: (Double, CanvasPoint) -> Void
    let onPanModeChanged: (Bool) -> Void
    let onToolShortcut: (String, NSEvent.ModifierFlags) -> Void
    let onKeyDown: (NSEvent) -> Bool
    let onKeyUp: (NSEvent) -> Bool
    let onModifierFlagsChanged: (NSEvent.ModifierFlags) -> Bool
    let onGradientDragBegan: (CanvasPoint, NSEvent.ModifierFlags) -> Void
    let onGradientDragChanged: (CanvasPoint, NSEvent.ModifierFlags) -> Void
    let onGradientDragEnded: (CanvasPoint, NSEvent.ModifierFlags) -> Void
    let onPatternPlacementBegan: (CanvasPoint, Bool) -> Void
    let onPatternPlacementChanged: (CanvasPoint) -> Void
    let onPatternPlacementEnded: (CanvasPoint) -> Void
    let onApplyPatternPlacement: () -> Void
    let onEnterGradientEditing: () -> Void
    let onCancelCanvasTool: () -> Void
    let onApplyGradientSession: () -> Void
    let onClearSelection: () -> Void
    let onRequestSelectionRefinement: ((SelectionRefinementKind) -> Void)?
    let onApplyTransform: () -> Void
    let onCancelTransform: () -> Void
    let isLuminosityPreviewEnabled: Bool
    let onAdjustBrushSize: (Float) -> Void
    let outsideCanvasBrushInputRelay: OutsideCanvasBrushInputRelay?
    var paintingReferenceScene: BlockReferenceScene? = nil
    var blocksEditingInput = false
    var proofProfile: ManagedRGBProfile? = nil
    var onProofFailure: () -> Void = {}
    var onPointerGestureChanged: (Bool) -> Void = { _ in }
    var hasMomentaryTool: () -> Bool = { false }
    var onCanvasFocusLost: () -> Void = {}
    var makeLayerPicker: ((CanvasPoint) -> CanvasLayerPickerModel)?
    private let brushFeelLogger = Logger(subsystem: "ArtFlex", category: "BrushFeel")

    func makeCoordinator() -> MetalCanvasCoordinator {
        MetalCanvasCoordinator(
            metalContext: metalContext,
            layerSurfaceStore: layerSurfaceStore,
            activeTool: activeTool,
            externalRedrawRevision: externalRedrawRevision,
            transformSelectionShape: transformSelectionShape,
            transformPreview: transformPreview,
            freeTransformToolMode: freeTransformToolMode,
            meshWarpGrid: meshWarpGrid,
            linearGradientPreview: linearGradientPreview,
            sectorGradientPreview: sectorGradientPreview,
            patternPlacementPhase: patternPlacementPhase,
            gradientPreviewColor: gradientPreviewColor,
            gradientSettings: gradientSettings,
            gradientPaintJitterAmount: gradientPaintJitterAmount,
            gradientPaintContrastAmount: gradientPaintContrastAmount,
            gradientDistortionAmount: gradientDistortionAmount,
            displaySamplingMode: displaySamplingMode,
            drawsTransparencyCheckerboard: drawsTransparencyCheckerboard,
            onCanvasRotationChanged: onCanvasRotationChanged,
            onViewportPan: onViewportPan,
            onViewportZoom: onViewportZoom,
            onStrokeBegan: onStrokeBegan,
            onStrokeInput: onStrokeInput,
            onStrokeEnded: onStrokeEnded,
            onFlushPendingBrushWork: onFlushPendingBrushWork,
            canDrainPendingBrushCommitsInteractively: canDrainPendingBrushCommitsInteractively,
            onDrainPendingBrushCommitsInteractively: onDrainPendingBrushCommitsInteractively,
            onRenderingFailure: onRenderingFailure,
            resolveBrushDisplayTexture: resolveBrushDisplayTexture,
            resolvePatternPlacementTexture: resolvePatternPlacementTexture,
            onEyedropperSample: onEyedropperSample,
            onBucketFill: onBucketFill,
            onCanvasClick: onCanvasClick,
            onCanvasHover: onCanvasHover,
            onCanvasExited: onCanvasExited,
            onStraightLineDragBegan: onStraightLineDragBegan,
            onStraightLineDragChanged: onStraightLineDragChanged,
            onStraightLineDragEnded: onStraightLineDragEnded,
            onSelectionBegan: onSelectionBegan,
            onSelectionChanged: onSelectionChanged,
            onSelectionChangedBatch: onSelectionChangedBatch,
            onSelectionEnded: onSelectionEnded,
            onSelectionMouseDown: onSelectionMouseDown,
            onMoveSelectionPreview: onMoveSelectionPreview,
            onCommitSelectionMove: onCommitSelectionMove,
            onTransformBegan: onTransformBegan,
            onTransformChanged: onTransformChanged,
            onTransformEnded: onTransformEnded,
            onTransformOffsetChanged: onTransformOffsetChanged,
            onPanModeChanged: onPanModeChanged,
            onToolShortcut: onToolShortcut,
            onGradientDragBegan: onGradientDragBegan,
            onGradientDragChanged: onGradientDragChanged,
            onGradientDragEnded: onGradientDragEnded,
            onPatternPlacementBegan: onPatternPlacementBegan,
            onPatternPlacementChanged: onPatternPlacementChanged,
            onPatternPlacementEnded: onPatternPlacementEnded,
            onApplyPatternPlacement: onApplyPatternPlacement,
            onEnterGradientEditing: onEnterGradientEditing,
            onCancelCanvasTool: onCancelCanvasTool,
            onApplyGradientSession: onApplyGradientSession,
            onClearSelection: onClearSelection,
            onApplyTransform: onApplyTransform,
            onCancelTransform: onCancelTransform,
            onAdjustBrushSize: onAdjustBrushSize
        )
    }

    func makeNSView(context: Context) -> MTKView {
        let view = StrokeCaptureMTKView()
        view.device = metalContext.device
        view.delegate = context.coordinator
        view.strokeDelegate = context.coordinator
        configureColorDisplay(view)
        view.clearColor = MTLClearColor(red: 1, green: 1, blue: 1, alpha: 1)
        view.preferredFramesPerSecond = 120
        view.autoResizeDrawable = false
        view.enableSetNeedsDisplay = true
        view.isPaused = true
        view.framebufferOnly = false
        view.blocksEditingInput = blocksEditingInput
        view.keyDownEventHandler = onKeyDown
        view.keyUpEventHandler = onKeyUp
        view.modifierFlagsChangedEventHandler = onModifierFlagsChanged
        view.pointerGestureChangedHandler = onPointerGestureChanged
        view.hasMomentaryTool = hasMomentaryTool
        view.canvasFocusLostHandler = onCanvasFocusLost
        view.makeLayerPicker = makeLayerPicker
        view.contextMenuSelectionShape = isTransformingSelection ? nil : sceneSnapshot.selectionShape
        view.selectionRefinementRequestHandler = onRequestSelectionRefinement
        view.wantsLayer = true
        configureColorDisplay(view)
        context.coordinator.proofProfile = proofProfile
        context.coordinator.onProofFailure = onProofFailure
        view.viewportRenderScale = viewportRenderScale
        view.displaySamplingMode = displaySamplingMode
        outsideCanvasBrushInputRelay?.captureView = view
        view.layer?.backgroundColor = CGColor(
            red: 1,
            green: 1,
            blue: 1,
            alpha: 1
        )
        return view
    }

    private func configureColorDisplay(_ view: MTKView) {
        let floating = sceneSnapshot.renderSnapshot.document.colorStandard.pixelFormat == .rgba16Float || proofProfile != nil
        let format: MTLPixelFormat = floating ? .rgba16Float : .bgra8Unorm_srgb
        if view.colorPixelFormat != format { view.colorPixelFormat = format }
        if let layer = view.layer as? CAMetalLayer {
            layer.colorspace = CGColorSpace(name: floating ? CGColorSpace.extendedLinearSRGB : CGColorSpace.sRGB)
            layer.wantsExtendedDynamicRangeContent = false
        }
    }

    func updateNSView(_ nsView: MTKView, context: Context) {
        configureColorDisplay(nsView)
        context.coordinator.onProofFailure = onProofFailure
        if context.coordinator.proofProfile != proofProfile {
            context.coordinator.proofProfile = proofProfile
            nsView.needsDisplay = true
        }
        let updateStartNs = DispatchTime.now().uptimeNanoseconds
        let wasTransforming = context.coordinator.isTransformingSelection
        let previousSnapshot = context.coordinator.sceneSnapshot
        let previousActiveTool = context.coordinator.activeTool
        let previousExternalRedrawRevision = context.coordinator.previousExternalRedrawRevision
        let previousIsTransforming = context.coordinator.isTransformingSelection
        let previousTransformPreview = context.coordinator.transformPreview
        let previousFreeTransformToolMode = context.coordinator.freeTransformToolMode
        let previousMeshWarpGrid = context.coordinator.meshWarpGrid
        let previousDisplaySamplingMode = context.coordinator.displaySamplingMode
        let previousDrawsTransparencyCheckerboard = context.coordinator.drawsTransparencyCheckerboard
        let previousPaintingReferenceScene = context.coordinator.paintingReferenceScene
        context.coordinator.paintingReferenceScene = paintingReferenceScene
        context.coordinator.sceneSnapshot = sceneSnapshot
        context.coordinator.transformSelectionShape = transformSelectionShape
        context.coordinator.activeTool = activeTool
        context.coordinator.previousExternalRedrawRevision = externalRedrawRevision
        context.coordinator.isTransformingSelection = isTransformingSelection
        context.coordinator.isFreeTransformDragging = isFreeTransformDragging
        context.coordinator.activeFreeTransformInteractionMode = activeFreeTransformInteractionMode
        context.coordinator.transformPreview = transformPreview
        context.coordinator.freeTransformToolMode = freeTransformToolMode
        context.coordinator.meshWarpGrid = meshWarpGrid
        context.coordinator.linearGradientPreview = linearGradientPreview
        context.coordinator.sectorGradientPreview = sectorGradientPreview
        context.coordinator.patternPlacementPhase = patternPlacementPhase
        context.coordinator.gradientPreviewColor = gradientPreviewColor
        context.coordinator.gradientSettings = gradientSettings
        context.coordinator.gradientPaintJitterAmount = gradientPaintJitterAmount
        context.coordinator.gradientPaintContrastAmount = gradientPaintContrastAmount
        context.coordinator.gradientDistortionAmount = gradientDistortionAmount
        context.coordinator.displaySamplingMode = displaySamplingMode
        context.coordinator.drawsTransparencyCheckerboard = drawsTransparencyCheckerboard
        let previousLuminosityPreview = context.coordinator.isLuminosityPreviewEnabled
        context.coordinator.isLuminosityPreviewEnabled = isLuminosityPreviewEnabled
        if let view = nsView as? StrokeCaptureMTKView {
            view.blocksEditingInput = blocksEditingInput
            outsideCanvasBrushInputRelay?.captureView = view
            view.contextMenuSelectionShape = isTransformingSelection ? nil : sceneSnapshot.selectionShape
            view.selectionRefinementRequestHandler = onRequestSelectionRefinement
            let previousCanvasSize = view.canvasSize
            let previousViewportRotation = view.viewportRotationDegrees
            let previousPanMode = view.isPanModeActive
            let previousPatternPlacementPhase = view.patternPlacementPhase
            let previousStrokeResetToken = view.strokeResetToken
            let previousBrushSize = view.brushSize
            let previousCanvasContentRevision = previousSnapshot?.renderSnapshot.canvasContentRevision
            let previousViewportRevision = previousSnapshot?.renderSnapshot.viewportRevision
            let previousSelectionRevision = previousSnapshot?.selectionRevision
            let previousSelectionShape = previousSnapshot?.selectionShape
            let previousLinearGradientPreview = context.coordinator.previousLinearGradientPreview
            let previousSectorGradientPreview = context.coordinator.previousSectorGradientPreview
            let previousGradientPreviewColor = context.coordinator.previousGradientPreviewColor
            let previousGradientPaintJitterAmount = context.coordinator.previousGradientPaintJitterAmount
            let previousGradientPaintContrastAmount = context.coordinator.previousGradientPaintContrastAmount
            let previousGradientDistortionAmount = context.coordinator.previousGradientDistortionAmount

            let requiresCanvasRedraw =
                previousCanvasContentRevision != sceneSnapshot.renderSnapshot.canvasContentRevision ||
                previousViewportRevision != sceneSnapshot.renderSnapshot.viewportRevision ||
                previousSelectionRevision != sceneSnapshot.selectionRevision ||
                previousSelectionShape?.kind != sceneSnapshot.selectionShape?.kind ||
                previousSelectionShape?.bounds != sceneSnapshot.selectionShape?.bounds ||
                previousActiveTool != activeTool ||
                previousExternalRedrawRevision != externalRedrawRevision ||
                previousIsTransforming != isTransformingSelection ||
                previousTransformPreview != transformPreview ||
                previousFreeTransformToolMode != freeTransformToolMode ||
                previousMeshWarpGrid != meshWarpGrid ||
                previousPatternPlacementPhase != patternPlacementPhase ||
                previousLinearGradientPreview != linearGradientPreview ||
                previousSectorGradientPreview != sectorGradientPreview ||
                previousGradientPreviewColor != gradientPreviewColor ||
                context.coordinator.previousGradientSettings != gradientSettings ||
                previousGradientPaintJitterAmount != gradientPaintJitterAmount ||
                previousGradientPaintContrastAmount != gradientPaintContrastAmount ||
                previousGradientDistortionAmount != gradientDistortionAmount ||
                previousDisplaySamplingMode != displaySamplingMode ||
                previousDrawsTransparencyCheckerboard != drawsTransparencyCheckerboard ||
                previousPaintingReferenceScene != paintingReferenceScene ||
                previousLuminosityPreview != isLuminosityPreviewEnabled ||
                previousCanvasSize != sceneSnapshot.renderSnapshot.document.canvasSize ||
                previousViewportRotation != viewportRotationDegrees ||
                previousPanMode != isPanModeActive ||
                previousStrokeResetToken != strokeResetToken

            view.transformPreviewDelegate = context.coordinator

            if previousBrushSize != brushSize && !requiresCanvasRedraw {
                view.brushSize = brushSize
                if RuntimeDiagnostics.brushHotPathLoggingEnabled {
                    let updateDurationMs = Double(DispatchTime.now().uptimeNanoseconds - updateStartNs) / 1_000_000
                    brushFeelLogger.debug("[brush-size] updateNSViewFastPath=true")
                    brushFeelLogger.debug("[brush-size] updateNSViewFastPathMs=\(updateDurationMs, privacy: .public)")
                }
                return
            }

            context.coordinator.updatePreparedTransformSessionIfNeeded()

            view.canvasSize = sceneSnapshot.renderSnapshot.document.canvasSize
            view.activeTool = activeTool
            view.viewportRotationDegrees = viewportRotationDegrees
            view.isPanModeActive = isPanModeActive
            view.patternPlacementPhase = patternPlacementPhase
            view.keyDownEventHandler = onKeyDown
            view.keyUpEventHandler = onKeyUp
            view.modifierFlagsChangedEventHandler = onModifierFlagsChanged
            view.pointerGestureChangedHandler = onPointerGestureChanged
            view.hasMomentaryTool = hasMomentaryTool
            view.canvasFocusLostHandler = onCanvasFocusLost
            view.makeLayerPicker = makeLayerPicker
            if view.strokeResetToken != strokeResetToken {
                view.strokeResetToken = strokeResetToken
                view.resetInteractionState()
            }
            view.brushSize = brushSize
            view.viewportRenderScale = viewportRenderScale
            view.displaySamplingMode = displaySamplingMode

            if wasTransforming && !isTransformingSelection {
                view.isPaused = true
                view.enableSetNeedsDisplay = true
            }

            context.coordinator.previousLinearGradientPreview = linearGradientPreview
            context.coordinator.previousSectorGradientPreview = sectorGradientPreview
            context.coordinator.previousGradientPreviewColor = gradientPreviewColor
            context.coordinator.previousGradientSettings = gradientSettings
            context.coordinator.previousGradientPaintJitterAmount = gradientPaintJitterAmount
            context.coordinator.previousGradientPaintContrastAmount = gradientPaintContrastAmount
            context.coordinator.previousGradientDistortionAmount = gradientDistortionAmount

            if RuntimeDiagnostics.brushHotPathLoggingEnabled {
                let updateDurationMs = Double(DispatchTime.now().uptimeNanoseconds - updateStartNs) / 1_000_000
                brushFeelLogger.debug("[brush-feel] updateNSViewMs=\(updateDurationMs, privacy: .public)")
                brushFeelLogger.debug("[brush-feel] updateNSViewDuringActiveBrush=\(view.isBrushLikeStrokeActive, privacy: .public)")
                brushFeelLogger.debug("[brush-feel] sceneSnapshotDeepCompare=false")
            }
            if !requiresCanvasRedraw {
                return
            }
        }
        // This MTKView is event-driven. Mark it dirty instead of drawing
        // synchronously from SwiftUI's update pass so AppKit can coalesce
        // multiple state publications into one presentation frame.
        nsView.setNeedsDisplay(nsView.bounds)
    }
}

@MainActor
protocol TransformPreviewDelegate: AnyObject {
    func freeTransformInteractionMode(for point: CanvasPoint, in view: StrokeCaptureMTKView) -> FreeTransformInteractionMode
    func strokeCaptureView(_ view: StrokeCaptureMTKView, shouldBeginTransformAt point: CanvasPoint) -> Bool
    func strokeCaptureView(_ view: StrokeCaptureMTKView, didUpdateTransformPreviewTo point: CanvasPoint)
    func strokeCaptureViewDidCancelTransformPreview(_ view: StrokeCaptureMTKView)
    func strokeCaptureViewSetFallbackStartPoint(_ view: StrokeCaptureMTKView, point: CanvasPoint)
}

// ViewModel 告诉 View，mouseDown 时应该进入哪种模式
enum SelectionMouseDownAction {
    case beginDrawing   // 开始画新选区
    case beginMoving    // 开始移动已有选区
    case idle           // 只清除选区，不做其他事
}

@MainActor
protocol StrokeCaptureDelegate: AnyObject {
    func strokeCaptureViewDidBeginStroke(_ view: StrokeCaptureMTKView)
    func strokeCaptureView(_ view: StrokeCaptureMTKView, didProduce samples: [CanvasStrokeSample])
    func strokeCaptureViewDidEndStroke(_ view: StrokeCaptureMTKView)
    func strokeCaptureView(_ view: StrokeCaptureMTKView, didSampleColorAt point: CanvasPoint)
    func strokeCaptureView(_ view: StrokeCaptureMTKView, didRequestBucketFillAt point: CanvasPoint)
    func strokeCaptureView(_ view: StrokeCaptureMTKView, didClickCanvasAt point: CanvasPoint, modifiers: NSEvent.ModifierFlags, clickCount: Int)
    func strokeCaptureView(_ view: StrokeCaptureMTKView, didHoverCanvasAt point: CanvasPoint)
    func strokeCaptureViewDidExitCanvas(_ view: StrokeCaptureMTKView)
    func strokeCaptureView(_ view: StrokeCaptureMTKView, didBeginStraightLineDragAt point: CanvasPoint)
    func strokeCaptureView(_ view: StrokeCaptureMTKView, didChangeStraightLineDragAlong points: [CanvasPoint])
    func strokeCaptureView(_ view: StrokeCaptureMTKView, didEndStraightLineDragAt point: CanvasPoint)
    func strokeCaptureView(_ view: StrokeCaptureMTKView, didBeginSelectionAt point: CanvasPoint, modifiers: NSEvent.ModifierFlags)
    func strokeCaptureView(_ view: StrokeCaptureMTKView, didChangeSelectionAt point: CanvasPoint, modifiers: NSEvent.ModifierFlags)
    func strokeCaptureView(_ view: StrokeCaptureMTKView, didChangeSelectionAlong points: [CanvasPoint], modifiers: NSEvent.ModifierFlags)
    func strokeCaptureView(_ view: StrokeCaptureMTKView, didEndSelectionAt point: CanvasPoint, modifiers: NSEvent.ModifierFlags)
    func strokeCaptureView(_ view: StrokeCaptureMTKView, selectionToolMouseDownAt point: CanvasPoint, modifiers: NSEvent.ModifierFlags) -> SelectionMouseDownAction
    func strokeCaptureView(_ view: StrokeCaptureMTKView, didMoveSelectionPreviewBy deltaX: Double, deltaY: Double)
    func strokeCaptureViewDidCommitSelectionMove(_ view: StrokeCaptureMTKView)
    func strokeCaptureView(_ view: StrokeCaptureMTKView, didBeginTransformAt point: CanvasPoint, mode: FreeTransformInteractionMode, modifiers: NSEvent.ModifierFlags)
    func strokeCaptureView(_ view: StrokeCaptureMTKView, didChangeTransformAt point: CanvasPoint, modifiers: NSEvent.ModifierFlags)
    func strokeCaptureView(_ view: StrokeCaptureMTKView, didEndTransformAt point: CanvasPoint, modifiers: NSEvent.ModifierFlags)
    func strokeCaptureView(_ view: StrokeCaptureMTKView, didRotateCanvasTo angleDegrees: Double)
    func strokeCaptureView(_ view: StrokeCaptureMTKView, didPanBy deltaX: Double, deltaY: Double)
    func strokeCaptureView(_ view: StrokeCaptureMTKView, didMagnifyBy multiplier: Double, anchoredAt point: CanvasPoint)
    func strokeCaptureView(_ view: StrokeCaptureMTKView, didRotateViewportBy deltaDegrees: Double)
    func strokeCaptureView(_ view: StrokeCaptureMTKView, didChangePanMode isActive: Bool)
    func strokeCaptureView(_ view: StrokeCaptureMTKView, didRequestToolShortcutKey key: String, modifiers: NSEvent.ModifierFlags)
    func strokeCaptureView(_ view: StrokeCaptureMTKView, didBeginGradientDragAt point: CanvasPoint, modifiers: NSEvent.ModifierFlags)
    func strokeCaptureView(_ view: StrokeCaptureMTKView, didChangeGradientDragAt point: CanvasPoint, modifiers: NSEvent.ModifierFlags)
    func strokeCaptureView(_ view: StrokeCaptureMTKView, didEndGradientDragAt point: CanvasPoint, modifiers: NSEvent.ModifierFlags)
    func strokeCaptureView(
        _ view: StrokeCaptureMTKView,
        didBeginPatternPlacementAt point: CanvasPoint,
        placeIntoNewLayer: Bool
    )
    func strokeCaptureView(_ view: StrokeCaptureMTKView, didChangePatternPlacementAt point: CanvasPoint)
    func strokeCaptureView(_ view: StrokeCaptureMTKView, didEndPatternPlacementAt point: CanvasPoint)
    func strokeCaptureViewDidRequestApplyPatternPlacement(_ view: StrokeCaptureMTKView)
    func strokeCaptureViewDidRequestEnterGradientEditing(_ view: StrokeCaptureMTKView)
    func strokeCaptureViewDidRequestCanvasToolCancel(_ view: StrokeCaptureMTKView)
    func strokeCaptureViewDidRequestApplyGradientSession(_ view: StrokeCaptureMTKView)
    func strokeCaptureViewDidRequestClearSelection(_ view: StrokeCaptureMTKView)
    func strokeCaptureViewDidRequestApplyTransform(_ view: StrokeCaptureMTKView)
    func strokeCaptureViewDidRequestCancelTransform(_ view: StrokeCaptureMTKView)
    func strokeCaptureViewDidSyncTransformOffset(_ view: StrokeCaptureMTKView)
    func strokeCaptureView(_ view: StrokeCaptureMTKView, didRequestBrushSizeAdjustment delta: Float)
}

private final class DisabledLayerAction: NSObject, CAAction {
    func run(forKey event: String, object anObject: Any, arguments dict: [AnyHashable: Any]?) {}
}

func makeCursorIndicatorDisabledActions() -> [String: CAAction] {
    return [
        "path": DisabledLayerAction(),
        "position": DisabledLayerAction(),
        "bounds": DisabledLayerAction(),
        "hidden": DisabledLayerAction(),
        "transform": DisabledLayerAction(),
        "opacity": DisabledLayerAction()
    ]
}

func latestBrushHoverLocation(
    originalLocation: CGPoint,
    batchedLocations: [CGPoint]
) -> CGPoint {
    batchedLocations.last ?? originalLocation
}

struct CanvasSampleMapping: Equatable {
    var normalizedX: Double
    var normalizedY: Double
    var canvasPoint: CanvasPoint
}

func mapViewLocationToCanvasSample(
    viewLocation: CGPoint,
    viewBounds: CGRect,
    canvasSize: CanvasSize,
    clampsToDocumentBounds: Bool
) -> CanvasSampleMapping {
    guard viewBounds.width > 0, viewBounds.height > 0 else {
        return CanvasSampleMapping(
            normalizedX: 0,
            normalizedY: 0,
            canvasPoint: .init(x: 0, y: 0)
        )
    }

    let rawNormalizedX = Double(viewLocation.x / viewBounds.width)
    let rawNormalizedY = Double(viewLocation.y / viewBounds.height)
    let resolvedNormalizedX = clampsToDocumentBounds
        ? min(max(rawNormalizedX, 0), 1)
        : rawNormalizedX
    let resolvedNormalizedY = clampsToDocumentBounds
        ? min(max(rawNormalizedY, 0), 1)
        : rawNormalizedY

    return CanvasSampleMapping(
        normalizedX: resolvedNormalizedX,
        normalizedY: resolvedNormalizedY,
        canvasPoint: CanvasPoint(
            x: resolvedNormalizedX * Double(canvasSize.width),
            y: (1 - resolvedNormalizedY) * Double(canvasSize.height)
        )
    )
}

enum PendingBrushInputKind: Equatable {
    case begin
    case samples([CanvasStrokeSample])
    case end
}

struct PendingBrushInputBatch: Equatable {
    var kind: PendingBrushInputKind
    var enqueuedAt: UInt64
}

struct PendingBrushInputQueue {
    private(set) var batches: [PendingBrushInputBatch] = []
    private var pendingSamples: [CanvasStrokeSample] = []
    private var pendingSamplesEnqueuedAt: UInt64?

    var isEmpty: Bool { batches.isEmpty && pendingSamples.isEmpty }

    mutating func enqueue(_ kind: PendingBrushInputKind, at timestamp: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        switch kind {
        case .samples(let samples):
            guard !samples.isEmpty else { return }
            if pendingSamplesEnqueuedAt == nil {
                pendingSamplesEnqueuedAt = timestamp
            }
            pendingSamples.append(contentsOf: samples)

        case .begin, .end:
            materializePendingSamples()
            batches.append(PendingBrushInputBatch(kind: kind, enqueuedAt: timestamp))
        }
    }

    mutating func flush() -> [PendingBrushInputBatch] {
        materializePendingSamples()
        let pending = batches
        batches.removeAll(keepingCapacity: true)
        return pending
    }

    private mutating func materializePendingSamples() {
        guard !pendingSamples.isEmpty else { return }
        batches.append(
            PendingBrushInputBatch(
                kind: .samples(pendingSamples),
                enqueuedAt: pendingSamplesEnqueuedAt ?? DispatchTime.now().uptimeNanoseconds
            )
        )
        pendingSamples.removeAll(keepingCapacity: true)
        pendingSamplesEnqueuedAt = nil
    }
}

enum BrushCursorMode: Equatable {
    case arrow
    case crosshair
    case eyedropper
}

enum BrushSizePreviewState: Equatable {
    case local
    case model
    case synced
}

func resolveBrushSizePreview(
    displayBrushSize: Float,
    modelBrushSize: Float,
    isAdjustingBrushSizePreview: Bool,
    previewExpiresAtNs: UInt64,
    nowUptimeNs: UInt64
) -> (displayBrushSize: Float, isAdjustingBrushSizePreview: Bool, previewExpiresAtNs: UInt64, state: BrushSizePreviewState) {
    guard isAdjustingBrushSizePreview else {
        return (
            displayBrushSize: modelBrushSize,
            isAdjustingBrushSizePreview: false,
            previewExpiresAtNs: 0,
            state: .model
        )
    }

    let modelCaughtUp = abs(displayBrushSize - modelBrushSize) < 0.01
    let previewExpired = nowUptimeNs >= previewExpiresAtNs
    if modelCaughtUp || previewExpired {
        return (
            displayBrushSize: modelBrushSize,
            isAdjustingBrushSizePreview: false,
            previewExpiresAtNs: 0,
            state: modelCaughtUp ? .synced : .model
        )
    }

    return (
        displayBrushSize: displayBrushSize,
        isAdjustingBrushSizePreview: true,
        previewExpiresAtNs: previewExpiresAtNs,
        state: .local
    )
}

func preferredBrushCursorMode(
    activeTool: ToolKind,
    isEyedropperCursorActive: Bool,
    hasHoverLocation: Bool
) -> BrushCursorMode? {
    guard hasHoverLocation else { return nil }
    if isEyedropperCursorActive {
        return .eyedropper
    }
    if activeTool == .brush || activeTool == .eraser || activeTool == .smudge
        || activeTool == .brightnessAdjust || activeTool == .colorVitalization ||
        activeTool == .canvasCrop || activeTool == .canvasRotate || activeTool == .straightLine ||
        activeTool == .linearGradient || activeTool == .sectorGradient || activeTool == .polygonSelection || activeTool == .perspective || activeTool == .blockReference ||
        activeTool == .rectangleSelection || activeTool == .ellipseSelection || activeTool == .lassoSelection || activeTool == .smartSelection {
        return .crosshair
    }
    return .arrow
}

func shouldShowBrushOutlineIndicator(
    activeTool: ToolKind,
    hasHoverLocation: Bool,
    isAdjustingBrushSizePreview: Bool,
    isBrushOutlineForcedVisible: Bool,
    suppressesBrushOutline: Bool,
    isBrushStrokeActive: Bool,
    showsBrushOutlineDuringStroke: Bool,
    hasContinuousStrokeGrace: Bool
) -> Bool {
    guard (activeTool == .brush || activeTool == .eraser || activeTool == .smudge
        || activeTool == .brightnessAdjust || activeTool == .colorVitalization),
        hasHoverLocation else {
        return false
    }
    if isAdjustingBrushSizePreview { return true }
    if isBrushOutlineForcedVisible { return true }
    if suppressesBrushOutline { return false }
    if isBrushStrokeActive && !showsBrushOutlineDuringStroke { return false }
    if hasContinuousStrokeGrace { return false }
    return true
}

func shouldShowBrushTipIndicator(
    activeTool: ToolKind,
    hasHoverLocation: Bool
) -> Bool {
    guard activeTool == .brush || activeTool == .eraser || activeTool == .smudge
        || activeTool == .brightnessAdjust || activeTool == .colorVitalization else {
        return false
    }
    return hasHoverLocation
}

func shouldOfferSelectionRefinementContextMenu(
    selectionShape: SelectionShape?,
    at point: CanvasPoint
) -> Bool {
    selectionShape?.contains(point) == true
}

func shouldOfferSelectionFeatherContextMenu(
    selectionShape: SelectionShape?,
    at point: CanvasPoint
) -> Bool {
    shouldOfferSelectionRefinementContextMenu(selectionShape: selectionShape, at: point)
}

private let canvasRotationCenterDeadZonePoints = 24.0
private let canvasRotationSensitivityReferenceRadiusPoints = 300.0
private let canvasRotationMaximumSensitivity = 0.65

func canvasRotationDragSensitivity(startDistanceFromCenter: Double) -> Double {
    let effectiveRadius = max(startDistanceFromCenter - canvasRotationCenterDeadZonePoints, 0)
    return min(
        effectiveRadius / canvasRotationSensitivityReferenceRadiusPoints,
        canvasRotationMaximumSensitivity
    )
}

func canvasRotationDragDeltaDegrees(
    startAngleDegrees: Double,
    currentAngleDegrees: Double,
    startDistanceFromCenter: Double
) -> Double {
    let startRadians = startAngleDegrees * .pi / 180
    let currentRadians = currentAngleDegrees * .pi / 180
    let shortestDeltaDegrees = normalizedAngleDelta(
        from: startRadians,
        to: currentRadians
    ) * 180 / .pi
    return shortestDeltaDegrees * canvasRotationDragSensitivity(
        startDistanceFromCenter: startDistanceFromCenter
    )
}

func freeTransformCanStartImmediately(
    signature: TransformPreviewPreparedSignature?,
    hasPreparedSession: Bool
) -> Bool {
    if hasPreparedSession {
        return true
    }
    return signature?.mode == .wholeLayer
}

func freeTransformShouldSkipSessionRebuild(
    isTransformingSelection: Bool,
    isFreeTransformDragging: Bool,
    activeInteractionMode: FreeTransformInteractionMode?
) -> Bool {
    isTransformingSelection && isFreeTransformDragging && activeInteractionMode == .move
}

func freeTransformActiveLayerPreviewStrategy(
    hasActivePreview: Bool,
    sessionMode: TransformPreviewMode?,
    hasBaseTexture: Bool,
    plannedMode: TransformPreviewMode?
) -> FreeTransformActiveLayerPreviewStrategy {
    guard hasActivePreview else { return .showOriginalLayer }

    if let sessionMode {
        if sessionMode == .selection, hasBaseTexture {
            return .showBaseTexture
        }
        return .hideOriginalLayer
    }

    if plannedMode == .wholeLayer {
        return .hideOriginalLayer
    }

    return .showOriginalLayer
}

enum FreeTransformActiveLayerPreviewStrategy: Equatable {
    case showOriginalLayer
    case showBaseTexture
    case hideOriginalLayer
}

final class StrokeCaptureMTKView: MTKView {
    private struct BrushInputDebugRecord {
        var index: Int
        var eventType: NSEvent.EventType
        var eventSubtype: NSEvent.EventSubtype?
        var timestamp: TimeInterval
        var location: CanvasPoint
        var rawPressure: Float
        var filteredPressure: Float
        var dx: Double
        var dy: Double
        var dt: TimeInterval
        var distanceFromPrevious: Double
    }

    weak var strokeDelegate: StrokeCaptureDelegate?
    weak var transformPreviewDelegate: TransformPreviewDelegate?
    var blocksEditingInput = false
    var keyDownEventHandler: ((NSEvent) -> Bool)?
    var keyUpEventHandler: ((NSEvent) -> Bool)?
    var modifierFlagsChangedEventHandler: ((NSEvent.ModifierFlags) -> Bool)?
    var pointerGestureChangedHandler: ((Bool) -> Void)?
    var hasMomentaryTool: (() -> Bool)?
    var canvasFocusLostHandler: (() -> Void)?
    var makeLayerPicker: ((CanvasPoint) -> CanvasLayerPickerModel)?
    private var layerPickerPopover: CanvasLayerPickerPopover?
    private var isLayerPickGesture = false
    private var layerPickMenuPoint: (view: CGPoint, canvas: CanvasPoint)?
    var contextMenuSelectionShape: SelectionShape?
    var selectionRefinementRequestHandler: ((SelectionRefinementKind) -> Void)?
    var canvasSize: CanvasSize = .stageOneDefault
    var activeTool: ToolKind = .brush {
        didSet {
            if !isBrushLikeToolActive() {
                cancelBrushOutlineReveal()
                isBrushOutlineForcedVisible = false
                suppressesBrushOutline = false
            }
            updateCursorAppearance()
            updateCursorIndicator()
        }
    }
    var viewportRotationDegrees: Double = 0
    var viewportRenderScale: Double = 1 {
        didSet {
            updateDrawableResolution()
            updateCursorIndicator()
        }
    }
    var displaySamplingMode: CanvasDisplaySamplingMode = .linear {
        didSet { updateLayerSamplingFilter() }
    }
    var isPanModeActive = false {
        didSet { updateCursorAppearance() }
    }
    var patternPlacementPhase: PatternPlacementPhase = .idle
    var strokeResetToken = 0
    var brushSize: Float = 24 {
        didSet {
            let now = DispatchTime.now().uptimeNanoseconds
            let resolvedPreview = resolveBrushSizePreview(
                displayBrushSize: displayBrushSize,
                modelBrushSize: brushSize,
                isAdjustingBrushSizePreview: isAdjustingBrushSizePreview,
                previewExpiresAtNs: brushSizePreviewExpiresAtNs,
                nowUptimeNs: now
            )
            displayBrushSize = resolvedPreview.displayBrushSize
            if isAdjustingBrushSizePreview && !resolvedPreview.isAdjustingBrushSizePreview {
                cancelBrushSizePreviewSettle()
            }
            isAdjustingBrushSizePreview = resolvedPreview.isAdjustingBrushSizePreview
            brushSizePreviewExpiresAtNs = resolvedPreview.previewExpiresAtNs
            if RuntimeDiagnostics.brushHotPathLoggingEnabled {
                brushStrokeLogger.debug("[brush-size] previewState=\(String(describing: resolvedPreview.state), privacy: .public)")
                brushStrokeLogger.debug("[brush-size] displayBrushSize=\(self.displayBrushSize, privacy: .public)")
                brushStrokeLogger.debug("[brush-size] modelBrushSize=\(self.brushSize, privacy: .public)")
            }
            updateCursorIndicator()
        }
    }
    // 当前选区交互模式，由 ViewModel 在 mouseDown 响应后通过 updateNSView 同步回来
    var selectionInteractionMode: SelectionMouseDownAction = .idle

    private var lastSample: CanvasStrokeSample?
    /// 入力スムージング用 EMA（指数移動平均）の現在位置。
    /// 実際のカーソル位置を α で追従し、急な加速による起始直線を消す。
    private var smoothedPosition: CanvasPoint?
    private var selectionMoveLastPoint: CanvasPoint?
    private var lastPanLocation: CGPoint?
    private var lastPressure: Float?
    private var strokePacketIndex = 0
    private var strokeInputSampleCount = 0
    private var isBrushStrokeActive = false
    private var sawTabletAuxiliaryEvent = false
    private var pendingTransformBeginPoint: CanvasPoint?
    private var pendingTransformLatestPoint: CanvasPoint?
    private var pendingTransformInteractionMode: FreeTransformInteractionMode?
    private var activeFreeTransformDragPoint: CanvasPoint?
    private var activeFreeTransformDragMode: FreeTransformInteractionMode?
    private var isGradientDragActive = false
    private var eyedropperSamplingGestureMode: EyedropperSamplingGestureMode = .inactive
    fileprivate private(set) var isOutsideCanvasBrushStrokeActive = false
    private var previousMouseCoalescingEnabled: Bool?
    private var brushDebugRecords: [BrushInputDebugRecord] = []
    private let minimumTabletPressure: Float = 0.02
    private var trackingAreaRef: NSTrackingArea?
    private let cursorIndicatorContrastLayer = CAShapeLayer()
    private let cursorIndicatorLayer = CAShapeLayer()
    private let cursorTipLayer = CAShapeLayer()
    private var hoverLocation: CGPoint?
    private var activeModifierFlags: NSEvent.ModifierFlags = []
    private var pendingBrushInputQueue = PendingBrushInputQueue()
    // Queue contents can be empty between frames while the pointer is still down.
    private var hasCapturedStroke = false
    private var continuousStrokeRenderGraceWorkItem: DispatchWorkItem?
    private var brushOutlineRevealWorkItem: DispatchWorkItem?
    private var brushSizePreviewSettleWorkItem: DispatchWorkItem?
    private(set) var displayBrushSize: Float = 24
    private var isAdjustingBrushSizePreview = false
    private var brushSizePreviewExpiresAtNs: UInt64 = 0
    private var isBrushOutlineForcedVisible = false
    private var suppressesBrushOutline = false
    private let selectionTraceLogger = Logger(subsystem: "ArtFlex", category: "SelectionTrace")
    private let brushStrokeLogger = Logger(subsystem: "ArtFlex", category: "BrushStroke")
    private let transformStrokeLogger = Logger(subsystem: "ArtFlex", category: "TransformStroke")
    private var canvasRotationBaseDegrees: Double?
    private var canvasRotationPreviousAngleDegrees: Double?
    private var canvasRotationStartDistanceFromCenter: Double?
    private var canvasRotationAccumulatedDeltaDegrees = 0.0
    private static let eyedropperCursor: NSCursor = {
        let configuration = NSImage.SymbolConfiguration(pointSize: 18, weight: .regular)
        if let image = NSImage(
            systemSymbolName: "eyedropper",
            accessibilityDescription: "Eyedropper"
        )?.withSymbolConfiguration(configuration) {
            return NSCursor(image: image, hotSpot: NSPoint(x: 1, y: image.size.height - 1))
        }
        return .crosshair
    }()

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard !isPanModeActive else { return nil }
        let point = canvasPoint(from: event)
        let menu = NSMenu(title: "画布")
        if !blocksEditingInput, makeLayerPicker != nil {
            layerPickMenuPoint = (convert(event.locationInWindow, from: nil), point)
            let item = NSMenuItem(title: "查找此处图层（Cmd+Option+点击）", action: #selector(requestLayerPicker(_:)), keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        guard selectionRefinementRequestHandler != nil, shouldOfferSelectionRefinementContextMenu(
            selectionShape: contextMenuSelectionShape,
            at: point
        ) else {
            return menu.items.isEmpty ? nil : menu
        }
        if !menu.items.isEmpty { menu.addItem(.separator()) }
        let invertItem = NSMenuItem(
            title: "反选",
            action: #selector(requestSelectionInvert(_:)),
            keyEquivalent: ""
        )
        invertItem.target = self
        menu.addItem(invertItem)
        menu.addItem(.separator())

        let expandItem = NSMenuItem(
            title: "扩展选区…",
            action: #selector(requestSelectionExpand(_:)),
            keyEquivalent: ""
        )
        expandItem.target = self
        menu.addItem(expandItem)

        let contractItem = NSMenuItem(
            title: "收缩选区…",
            action: #selector(requestSelectionContract(_:)),
            keyEquivalent: ""
        )
        contractItem.target = self
        menu.addItem(contractItem)

        let featherItem = NSMenuItem(
            title: "羽化选区…",
            action: #selector(requestSelectionFeather(_:)),
            keyEquivalent: ""
        )
        featherItem.target = self
        menu.addItem(featherItem)
        return menu
    }

    @objc private func requestLayerPicker(_ sender: Any?) {
        guard let location = layerPickMenuPoint, let makeLayerPicker else { return }
        layerPickerPopover?.close()
        let popover = CanvasLayerPickerPopover(model: makeLayerPicker(location.canvas))
        layerPickerPopover = popover
        popover.show(at: location.view, in: self)
    }

    @objc private func requestSelectionInvert(_ sender: NSMenuItem) {
        _ = sender
        selectionRefinementRequestHandler?(.invert)
    }

    @objc private func requestSelectionExpand(_ sender: NSMenuItem) {
        _ = sender
        selectionRefinementRequestHandler?(.expand)
    }

    @objc private func requestSelectionContract(_ sender: NSMenuItem) {
        _ = sender
        selectionRefinementRequestHandler?(.contract)
    }

    @objc private func requestSelectionFeather(_ sender: NSMenuItem) {
        _ = sender
        selectionRefinementRequestHandler?(.feather)
    }

    private let debugForceConstantPressure = false
    private let debugBypassStartupPressureSmoothing = false
    private let debugLogFirstRawSamples = true
    private let strokeRenderGraceDelay: TimeInterval = 0.15
    private let brushOutlineIdleRevealDelay: TimeInterval = 0.10
    private let brushSizePreviewSettleDelay: TimeInterval = 0.16
    private let showsBrushOutlineDuringStroke = false

    var isBrushLikeStrokeActive: Bool {
        activeTool == .brush || activeTool == .eraser || activeTool == .smudge
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        if window == nil {
            layerPickerPopover?.close(); layerPickerPopover = nil
            finishCanvasInputOnFocusLoss()
        }
        if let window {
            NotificationCenter.default.addObserver(self, selector: #selector(canvasWindowResigned(_:)),
                name: NSWindow.didResignKeyNotification, object: window)
        }
        if cursorIndicatorContrastLayer.superlayer == nil {
            cursorIndicatorContrastLayer.fillColor = NSColor.clear.cgColor
            cursorIndicatorContrastLayer.strokeColor = NSColor.black.withAlphaComponent(0.88).cgColor
            cursorIndicatorContrastLayer.lineWidth = 2
            cursorIndicatorContrastLayer.actions = makeCursorIndicatorDisabledActions()
            layer?.addSublayer(cursorIndicatorContrastLayer)
        }
        if cursorIndicatorLayer.superlayer == nil {
            cursorIndicatorLayer.fillColor = NSColor.clear.cgColor
            cursorIndicatorLayer.strokeColor = NSColor.white.withAlphaComponent(0.96).cgColor
            cursorIndicatorLayer.lineWidth = 1
            cursorIndicatorLayer.actions = makeCursorIndicatorDisabledActions()
            layer?.addSublayer(cursorIndicatorLayer)
        }
        if cursorTipLayer.superlayer == nil {
            cursorTipLayer.fillColor = NSColor.black.withAlphaComponent(0.92).cgColor
            cursorTipLayer.strokeColor = NSColor.white.withAlphaComponent(0.96).cgColor
            cursorTipLayer.lineWidth = 1
            cursorTipLayer.actions = makeCursorIndicatorDisabledActions()
            layer?.addSublayer(cursorTipLayer)
        }
        displayBrushSize = brushSize
        window?.acceptsMouseMovedEvents = true
        window?.makeFirstResponder(self)
        updateDrawableResolution()
        updateLayerSamplingFilter()
        updateCursorAppearance()
    }

    override func layout() {
        super.layout()
        updateDrawableResolution()
    }

    private func updateDrawableResolution() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        let backingScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let renderScale = min(max(viewportRenderScale, 1), 32)
        var targetWidth = bounds.width * backingScale * renderScale
        var targetHeight = bounds.height * backingScale * renderScale
        let maxDimension: CGFloat = 6_144
        let maxPixelCount: CGFloat = 12_000_000
        let dimensionScale = min(
            1,
            maxDimension / max(targetWidth, targetHeight, 1)
        )
        let pixelScale = min(
            1,
            sqrt(maxPixelCount / max(targetWidth * targetHeight, 1))
        )
        let limitScale = min(dimensionScale, pixelScale)
        targetWidth = max((targetWidth * limitScale).rounded(.down), 1)
        targetHeight = max((targetHeight * limitScale).rounded(.down), 1)
        let resolved = CGSize(width: targetWidth, height: targetHeight)
        guard abs(drawableSize.width - resolved.width) > 1 ||
                abs(drawableSize.height - resolved.height) > 1 else {
            return
        }
        drawableSize = resolved
        setNeedsDisplay(bounds)
    }

    private func updateLayerSamplingFilter() {
        let filter: CALayerContentsFilter = displaySamplingMode == .nearest ? .nearest : .linear
        layer?.magnificationFilter = filter
        layer?.minificationFilter = filter
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingAreaRef {
            removeTrackingArea(trackingAreaRef)
        }
        let trackingArea = NSTrackingArea(
            rect: bounds,
            options: [.activeInKeyWindow, .mouseEnteredAndExited, .mouseMoved, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(trackingArea)
        trackingAreaRef = trackingArea
    }

    override func scrollWheel(with event: NSEvent) {
        guard !isBrushStrokeActive else {
            super.scrollWheel(with: event)
            return
        }
        let scale = event.hasPreciseScrollingDeltas ? 1.0 : 8.0
        strokeDelegate?.strokeCaptureView(
            self,
            didPanBy: event.scrollingDeltaX * scale,
            deltaY: event.scrollingDeltaY * scale
        )
    }

    override func magnify(with event: NSEvent) {
        guard !isBrushStrokeActive else { return }
        let multiplier = min(max(1 + event.magnification, 0.1), 10)
        strokeDelegate?.strokeCaptureView(
            self,
            didMagnifyBy: multiplier,
            anchoredAt: canvasPoint(from: event)
        )
    }

    override func rotate(with event: NSEvent) {
        guard !isBrushStrokeActive else { return }
        strokeDelegate?.strokeCaptureView(self, didRotateViewportBy: -Double(event.rotation))
    }

    override func otherMouseDown(with event: NSEvent) {
        guard event.buttonNumber == 2 else {
            super.otherMouseDown(with: event)
            return
        }
        lastPanLocation = convert(event.locationInWindow, from: nil)
        NSCursor.closedHand.set()
    }

    override func otherMouseDragged(with event: NSEvent) {
        guard event.buttonNumber == 2 else {
            super.otherMouseDragged(with: event)
            return
        }
        let current = convert(event.locationInWindow, from: nil)
        if let lastPanLocation {
            strokeDelegate?.strokeCaptureView(
                self,
                didPanBy: current.x - lastPanLocation.x,
                deltaY: -(current.y - lastPanLocation.y)
            )
        }
        lastPanLocation = current
    }

    override func otherMouseUp(with event: NSEvent) {
        guard event.buttonNumber == 2 else {
            super.otherMouseUp(with: event)
            return
        }
        lastPanLocation = nil
        updateCursorAppearance()
    }

    override func mouseDown(with event: NSEvent) {
        // A popover or another application may have consumed mouseUp.
        if hasCapturedStroke { finishCapturedStroke(); pointerGestureChangedHandler?(false) }
        isLayerPickGesture = false // A transient popover may consume the preceding mouse-up.
        guard !blocksEditingInput else { return }
        if event.modifierFlags.intersection([.command, .control, .option, .shift]) == [.command, .option],
           let makeLayerPicker {
            isLayerPickGesture = true
            layerPickerPopover?.close()
            let popover = CanvasLayerPickerPopover(model: makeLayerPicker(canvasPoint(from: event)))
            layerPickerPopover = popover
            popover.show(at: convert(event.locationInWindow, from: nil), in: self)
            return
        }
        pointerGestureChangedHandler?(true)
        let diagnosticsEnabled = RuntimeDiagnostics.brushHotPathLoggingEnabled
        let handlerStartNs = diagnosticsEnabled ? DispatchTime.now().uptimeNanoseconds : 0
        activeModifierFlags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        window?.makeFirstResponder(self)
        if isBrushLikeToolActive() {
            cancelBrushSizePreviewSettle()
            isAdjustingBrushSizePreview = false
            brushSizePreviewExpiresAtNs = 0
            suppressBrushOutlineForActiveInput()
        }
        hoverLocation = convert(event.locationInWindow, from: nil)
        updateCursorIndicator()
        if diagnosticsEnabled {
            brushStrokeLogger.debug(
                "[brush-feel] eventTimestampToCursorUpdateMs=\((ProcessInfo.processInfo.systemUptime - event.timestamp) * 1_000, privacy: .public)"
            )
        }
        updateCursorAppearance()
        if isPanModeActive {
            return
        }

        if activeTool == .canvasCrop {
            return
        }

        if patternPlacementPhase != .idle {
            strokeDelegate?.strokeCaptureView(
                self,
                didBeginPatternPlacementAt: canvasPoint(from: event),
                placeIntoNewLayer: activeModifierFlags.contains(.shift)
            )
            setNeedsDisplay(bounds)
            return
        }

        let requestedEyedropperGestureMode = eyedropperSamplingGestureModeForMouseDown(
            activeTool: activeTool,
            allowsTemporaryOverride: allowsTemporaryEyedropperOverride,
            modifiers: activeModifierFlags
        )
        if requestedEyedropperGestureMode != .inactive {
            eyedropperSamplingGestureMode = requestedEyedropperGestureMode
            sampleEyedropperColorIfInsideCanvas(from: event)
            setNeedsDisplay(bounds)
            return
        }

        if activeTool == .bucket {
            strokeDelegate?.strokeCaptureView(self, didRequestBucketFillAt: canvasPoint(from: event))
            setNeedsDisplay(bounds)
            return
        }

        if activeTool == .polygonSelection {
            let point = canvasPoint(from: event)
            let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let action = strokeDelegate?.strokeCaptureView(
                self,
                selectionToolMouseDownAt: point,
                modifiers: modifiers
            ) ?? .idle
            selectionInteractionMode = action
            selectionMoveLastPoint = (action == .beginMoving) ? point : nil
            setNeedsDisplay(bounds)
            return
        }

        if activeTool == .canvasRotate {
            let location = convert(event.locationInWindow, from: nil)
            canvasRotationBaseDegrees = viewportRotationDegrees
            canvasRotationPreviousAngleDegrees = canvasRotationAngleDegrees(for: location)
            canvasRotationStartDistanceFromCenter = canvasRotationDistanceFromCenter(for: location)
            canvasRotationAccumulatedDeltaDegrees = 0
            setNeedsDisplay(bounds)
            return
        }

        if activeTool == .linearGradient || activeTool == .sectorGradient {
            isGradientDragActive = true
            strokeDelegate?.strokeCaptureView(
                self,
                didBeginGradientDragAt: canvasPoint(from: event),
                modifiers: event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            )
            beginContinuousTransformRendering()
            setNeedsDisplay(bounds)
            return
        }

        if activeTool == .straightLine {
            strokeDelegate?.strokeCaptureView(
                self,
                didBeginStraightLineDragAt: canvasPoint(from: event)
            )
            setNeedsDisplay(bounds)
            return
        }

        if activeTool == .freeTransform {
            let point = canvasPoint(from: event)
            let mode = transformPreviewDelegate?.freeTransformInteractionMode(for: point, in: self) ?? .move
            let sessionStarted = transformPreviewDelegate?.strokeCaptureView(self, shouldBeginTransformAt: point) ?? false
            transformStrokeLogger.debug(
                "[transform] sessionReadyAtDragStart=\(sessionStarted, privacy: .public)"
            )
            if sessionStarted {
                beginContinuousTransformRendering()
                activeFreeTransformDragPoint = point
                activeFreeTransformDragMode = mode
                strokeDelegate?.strokeCaptureView(
                    self,
                    didBeginTransformAt: point,
                    mode: mode,
                    modifiers: activeModifierFlags
                )
            } else {
                pendingTransformBeginPoint = point
                pendingTransformLatestPoint = point
                pendingTransformInteractionMode = mode
            }
            return
        }
        if activeTool == .smartSelection {
            strokeDelegate?.strokeCaptureView(
                self,
                didClickCanvasAt: canvasPoint(from: event),
                modifiers: event.modifierFlags.intersection(.deviceIndependentFlagsMask),
                clickCount: event.clickCount
            )
            setNeedsDisplay(bounds)
            return
        }

        if activeTool == .rectangleSelection || activeTool == .ellipseSelection || activeTool == .lassoSelection || activeTool == .lassoFill || activeTool == .textureFill {
            let point = canvasPoint(from: event)
            let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            // 同步询问 ViewModel 应该进入哪种模式
            // ViewModel 在 handleSelectionMouseDown 内部已经调用了 beginSelection，这里只需记录模式
            let action = strokeDelegate?.strokeCaptureView(
                self,
                selectionToolMouseDownAt: point,
                modifiers: modifiers
            ) ?? .beginDrawing
            selectionInteractionMode = action
            selectionMoveLastPoint = (action == .beginMoving) ? point : nil
            setNeedsDisplay(bounds)
            return
        }

        beginDemandDrivenStrokeRendering()
        beginBrushStrokeDiagnostics()
        strokePacketIndex = 0
        strokeInputSampleCount = 0
        let rawSample = sample(from: event)
        smoothedPosition = nil                    // 新しい筆触：スムージング状態リセット
        let s = smoothed(rawSample)
        lastSample = s
        enqueuePendingBrushBegin()
        emitCoalescedStrokeSamples([s])
        strokePacketIndex += 1
        if diagnosticsEnabled {
            let handlerDurationMs = Double(DispatchTime.now().uptimeNanoseconds - handlerStartNs) / 1_000_000
            brushStrokeLogger.debug(
                "[brush-feel] eventTimestampToHandlerStartMs=\((ProcessInfo.processInfo.systemUptime - event.timestamp) * 1_000, privacy: .public)"
            )
            brushStrokeLogger.debug("[brush-feel] mouseDownBeginMs=\(handlerDurationMs, privacy: .public)")
        }
        setNeedsDisplay(bounds)
    }

    override func mouseDragged(with event: NSEvent) {
        guard !isLayerPickGesture else { return }
        guard !blocksEditingInput else { return }
        let diagnosticsEnabled = RuntimeDiagnostics.brushHotPathLoggingEnabled
        let handlerStartNs = diagnosticsEnabled ? DispatchTime.now().uptimeNanoseconds : 0
        activeModifierFlags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        updateCursorAppearance()

        if patternPlacementPhase != .idle {
            strokeDelegate?.strokeCaptureView(self, didChangePatternPlacementAt: canvasPoint(from: event))
            setNeedsDisplay(bounds)
            return
        }

        if eyedropperSamplingGestureMode != .inactive {
            if eyedropperSamplingGestureMode.shouldSample(with: activeModifierFlags) {
                sampleEyedropperColorIfInsideCanvas(from: event)
            }
            setNeedsDisplay(bounds)
            return
        }

        if activeTool == .polygonSelection {
            switch selectionInteractionMode {
            case .beginMoving:
                let point = canvasPoint(from: event)
                if let last = selectionMoveLastPoint {
                    strokeDelegate?.strokeCaptureView(
                        self,
                        didMoveSelectionPreviewBy: point.x - last.x,
                        deltaY: point.y - last.y
                    )
                }
                selectionMoveLastPoint = point
                setNeedsDisplay(bounds)
                return
            case .beginDrawing, .idle:
                strokeDelegate?.strokeCaptureView(self, didHoverCanvasAt: canvasPoint(from: event))
                setNeedsDisplay(bounds)
                return
            }
        }

        if activeTool == .canvasRotate {
            let currentLocation = convert(event.locationInWindow, from: nil)
            if let baseDegrees = canvasRotationBaseDegrees,
               let previousAngleDegrees = canvasRotationPreviousAngleDegrees,
               let startDistanceFromCenter = canvasRotationStartDistanceFromCenter {
                let currentAngleDegrees = canvasRotationAngleDegrees(for: currentLocation)
                canvasRotationAccumulatedDeltaDegrees += canvasRotationDragDeltaDegrees(
                    startAngleDegrees: previousAngleDegrees,
                    currentAngleDegrees: currentAngleDegrees,
                    startDistanceFromCenter: startDistanceFromCenter
                )
                canvasRotationPreviousAngleDegrees = currentAngleDegrees
                strokeDelegate?.strokeCaptureView(
                    self,
                    didRotateCanvasTo: baseDegrees + canvasRotationAccumulatedDeltaDegrees
                )
            }
            setNeedsDisplay(bounds)
            return
        }

        if activeTool == .linearGradient || activeTool == .sectorGradient {
            strokeDelegate?.strokeCaptureView(
                self,
                didChangeGradientDragAt: canvasPoint(from: event),
                modifiers: event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            )
            setNeedsDisplay(bounds)
            return
        }

        if activeTool == .straightLine {
            strokeDelegate?.strokeCaptureView(
                self,
                didChangeStraightLineDragAlong: [canvasPoint(from: event)]
            )
            setNeedsDisplay(bounds)
            return
        }
        if activeTool == .smartSelection {
            setNeedsDisplay(bounds)
            return
        }

        if activeTool == .rectangleSelection || activeTool == .ellipseSelection || activeTool == .lassoSelection || activeTool == .lassoFill || activeTool == .textureFill {
            switch selectionInteractionMode {
            case .beginMoving:
                let point = canvasPoint(from: event)
                if let last = selectionMoveLastPoint {
                    strokeDelegate?.strokeCaptureView(
                        self,
                        didMoveSelectionPreviewBy: point.x - last.x,
                        deltaY: point.y - last.y
                    )
                }
                selectionMoveLastPoint = point
                setNeedsDisplay(bounds)
                return
            case .beginDrawing:
                let points = selectionPoints(from: event)
                let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                if RuntimeDiagnostics.selectionTraceLoggingEnabled,
                   activeTool == .lassoSelection || activeTool == .lassoFill || activeTool == .textureFill {
                    let message = "[sampleBatch] draggedEvents=\(points.count) finalCanvas=(\(points.last?.x ?? 0),\(points.last?.y ?? 0))"
                    selectionTraceLogger.debug("\(message, privacy: .public)")
                    emitSelectionTraceHost(message)
                }
                if points.count > 1 {
                    strokeDelegate?.strokeCaptureView(
                        self,
                        didChangeSelectionAlong: points,
                        modifiers: modifiers
                    )
                    setNeedsDisplay(bounds)
                    return
                }
                for point in points {
                    strokeDelegate?.strokeCaptureView(
                        self,
                        didChangeSelectionAt: point,
                        modifiers: modifiers
                    )
                }
                setNeedsDisplay(bounds)
                return
            case .idle:
                setNeedsDisplay(bounds)
                return
            }
        }

        if activeTool == .freeTransform {
            let point = canvasPoint(from: event)
            if let pendingStart = pendingTransformBeginPoint {
                pendingTransformLatestPoint = point
                let sessionStarted = transformPreviewDelegate?.strokeCaptureView(
                    self,
                    shouldBeginTransformAt: pendingStart
                ) ?? false
                if sessionStarted {
                    let pendingMode = pendingTransformInteractionMode ?? .move
                    transformStrokeLogger.debug("[transform] startedWithPendingBegin=true")
                    pendingTransformBeginPoint = nil
                    pendingTransformLatestPoint = nil
                    pendingTransformInteractionMode = nil
                    beginContinuousTransformRendering()
                    activeFreeTransformDragPoint = point
                    activeFreeTransformDragMode = pendingMode
                    strokeDelegate?.strokeCaptureView(
                        self,
                        didBeginTransformAt: pendingStart,
                        mode: pendingMode,
                        modifiers: activeModifierFlags
                    )
                    strokeDelegate?.strokeCaptureView(
                        self,
                        didChangeTransformAt: point,
                        modifiers: activeModifierFlags
                    )
                    transformPreviewDelegate?.strokeCaptureView(self, didUpdateTransformPreviewTo: point)
                }
                setNeedsDisplay(bounds)
                return
            }

            activeFreeTransformDragPoint = point
            if activeFreeTransformDragMode == nil {
                activeFreeTransformDragMode = pendingTransformInteractionMode ?? .move
            }
            strokeDelegate?.strokeCaptureView(
                self,
                didChangeTransformAt: point,
                modifiers: activeModifierFlags
            )
            transformPreviewDelegate?.strokeCaptureView(self, didUpdateTransformPreviewTo: point)
            setNeedsDisplay(bounds)
            return
        }

        if activeTool == .eyedropper || activeTool == .bucket {
            return
        }

        if isPanModeActive {
            return
        }

        if activeTool == .canvasCrop {
            return
        }

        hoverLocation = convert(event.locationInWindow, from: nil)
        updateCursorIndicator()
        if diagnosticsEnabled {
            brushStrokeLogger.debug("[brush-feel] eventTimestampToCursorUpdateMs=\((ProcessInfo.processInfo.systemUptime - event.timestamp) * 1_000, privacy: .public)")
        }
        guard hasCapturedStroke else { return }
        let current = smoothed(sample(from: event))
        emitCoalescedStrokeSamples([current])
        lastSample = current
        strokePacketIndex += 1
        if diagnosticsEnabled {
            let handlerDurationMs = Double(DispatchTime.now().uptimeNanoseconds - handlerStartNs) / 1_000_000
            brushStrokeLogger.debug("[brush-feel] brushDragUsesCurrentEventOnly=true")
            brushStrokeLogger.debug("[brush-feel] drainedBrushEventsCount=1")
            brushStrokeLogger.debug("[brush-feel] cursorTipEnabled=true")
            brushStrokeLogger.debug("[brush-feel] mouseDraggedHandlerMs=\(handlerDurationMs, privacy: .public)")
        }
        setNeedsDisplay(bounds)
    }

    override func mouseUp(with event: NSEvent) {
        if isLayerPickGesture { isLayerPickGesture = false; return }
        defer { pointerGestureChangedHandler?(false) }
        if hasCapturedStroke {
            if !blocksEditingInput && !isPanModeActive {
                activeModifierFlags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                hoverLocation = convert(event.locationInWindow, from: nil)
                updateCursorIndicator()
                updateCursorAppearance()
                emitCoalescedStrokeSamples([smoothed(sample(from: event))])
            }
            finishCapturedStroke()
            return
        }
        guard !blocksEditingInput else { return }
        activeModifierFlags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        hoverLocation = convert(event.locationInWindow, from: nil)
        updateCursorIndicator()
        updateCursorAppearance()

        if eyedropperSamplingGestureMode != .inactive {
            if eyedropperSamplingGestureMode.shouldSample(with: activeModifierFlags) {
                sampleEyedropperColorIfInsideCanvas(from: event)
            }
            eyedropperSamplingGestureMode = .inactive
            lastSample = nil
            lastPressure = nil
            setNeedsDisplay(bounds)
            return
        }

        if patternPlacementPhase != .idle {
            strokeDelegate?.strokeCaptureView(self, didEndPatternPlacementAt: canvasPoint(from: event))
            lastSample = nil
            lastPressure = nil
            setNeedsDisplay(bounds)
            return
        }

        if activeTool == .polygonSelection {
            switch selectionInteractionMode {
            case .beginMoving:
                selectionMoveLastPoint = nil
                selectionInteractionMode = .idle
                strokeDelegate?.strokeCaptureViewDidCommitSelectionMove(self)
            case .beginDrawing, .idle:
                selectionInteractionMode = .idle
                strokeDelegate?.strokeCaptureView(
                    self,
                    didClickCanvasAt: canvasPoint(from: event),
                    modifiers: event.modifierFlags.intersection(.deviceIndependentFlagsMask),
                    clickCount: event.clickCount
                )
            }
            lastSample = nil
            lastPressure = nil
            setNeedsDisplay(bounds)
            return
        }

        if activeTool == .canvasRotate {
            canvasRotationBaseDegrees = nil
            canvasRotationPreviousAngleDegrees = nil
            canvasRotationStartDistanceFromCenter = nil
            canvasRotationAccumulatedDeltaDegrees = 0
            lastSample = nil
            lastPressure = nil
            setNeedsDisplay(bounds)
            return
        }

        if activeTool == .linearGradient || activeTool == .sectorGradient {
            isGradientDragActive = false
            strokeDelegate?.strokeCaptureView(
                self,
                didEndGradientDragAt: canvasPoint(from: event),
                modifiers: event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            )
            endContinuousTransformRendering()
            lastSample = nil
            lastPressure = nil
            setNeedsDisplay(bounds)
            return
        }

        if activeTool == .straightLine {
            strokeDelegate?.strokeCaptureView(
                self,
                didEndStraightLineDragAt: canvasPoint(from: event)
            )
            if !bounds.contains(convert(event.locationInWindow, from: nil)) {
                strokeDelegate?.strokeCaptureViewDidExitCanvas(self)
            }
            lastSample = nil
            lastPressure = nil
            setNeedsDisplay(bounds)
            return
        }
        if activeTool == .smartSelection {
            lastSample = nil
            lastPressure = nil
            setNeedsDisplay(bounds)
            return
        }

        if activeTool == .rectangleSelection || activeTool == .ellipseSelection || activeTool == .lassoSelection || activeTool == .lassoFill || activeTool == .textureFill {
            switch selectionInteractionMode {
            case .beginMoving:
                selectionMoveLastPoint = nil
                selectionInteractionMode = .idle
                strokeDelegate?.strokeCaptureViewDidCommitSelectionMove(self)
            case .beginDrawing:
                selectionInteractionMode = .idle
                strokeDelegate?.strokeCaptureView(
                    self,
                    didEndSelectionAt: canvasPoint(from: event),
                    modifiers: event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                )
            case .idle:
                selectionInteractionMode = .idle
            }
            lastSample = nil
            lastPressure = nil
            setNeedsDisplay(bounds)
            return
        }

        if activeTool == .freeTransform {
            let point = canvasPoint(from: event)
            if pendingTransformBeginPoint != nil {
                pendingTransformBeginPoint = nil
                pendingTransformLatestPoint = nil
                pendingTransformInteractionMode = nil
                transformPreviewDelegate?.strokeCaptureViewDidCancelTransformPreview(self)
            } else {
                transformPreviewDelegate?.strokeCaptureViewDidCancelTransformPreview(self)
                strokeDelegate?.strokeCaptureView(
                    self,
                    didEndTransformAt: point,
                    modifiers: activeModifierFlags
                )
                // mouseUp: ViewModel에 현재 offset 동기화 (SwiftUI overlay 업데이트)
                strokeDelegate?.strokeCaptureViewDidSyncTransformOffset(self)
            }
            activeFreeTransformDragPoint = nil
            activeFreeTransformDragMode = nil
            endContinuousTransformRendering()
            lastSample = nil
            lastPressure = nil
            return
        }

        if activeTool == .eyedropper || activeTool == .bucket {
            lastSample = nil
            lastPressure = nil
            setNeedsDisplay(bounds)
            return
        }

        if isPanModeActive {
            lastPanLocation = nil
            return
        }

        // A delayed mouseUp after focus loss has no matching stroke.
    }

    override func keyDown(with event: NSEvent) {
        if blocksEditingInput { _ = keyDownEventHandler?(event); return }
        guard !MenuKeyboardOwnership.shared.isTracking else {
            super.keyDown(with: event)
            return
        }
        let normalizedModifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        activeModifierFlags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        updateCursorAppearance()

        // Enter：提交 freeTransform
        if (event.keyCode == 36 || event.keyCode == 76) && activeTool == .freeTransform {
            endContinuousTransformRendering()
            strokeDelegate?.strokeCaptureViewDidRequestApplyTransform(self)
            return
        }

        if (event.keyCode == 36 || event.keyCode == 76) && patternPlacementPhase.isAdjusting {
            strokeDelegate?.strokeCaptureViewDidRequestApplyPatternPlacement(self)
            return
        }

        if (event.keyCode == 36 || event.keyCode == 76) &&
            activeTool == .sectorGradient {
            strokeDelegate?.strokeCaptureViewDidRequestApplyGradientSession(self)
            return
        }

        // ESC：取消 freeTransform 或其他工具
        if event.keyCode == 53 {
            if patternPlacementPhase != .idle {
                strokeDelegate?.strokeCaptureViewDidRequestCanvasToolCancel(self)
                return
            }
            if activeTool == .freeTransform {
                endContinuousTransformRendering()
                strokeDelegate?.strokeCaptureViewDidRequestCancelTransform(self)
                return
            }
            if activeTool == .canvasCrop {
                strokeDelegate?.strokeCaptureViewDidRequestCanvasToolCancel(self)
                return
            }
            if activeTool == .straightLine || activeTool == .linearGradient || activeTool == .sectorGradient || activeTool == .polygonSelection || activeTool == .perspective || activeTool == .blockReference {
                strokeDelegate?.strokeCaptureViewDidRequestCanvasToolCancel(self)
                return
            }
            strokeDelegate?.strokeCaptureViewDidRequestClearSelection(self)
            return
        }

        if event.keyCode == 49 {
            if !isPanModeActive {
                isPanModeActive = true
                strokeDelegate?.strokeCaptureView(self, didChangePanMode: true)
            }
            return
        }

        if let direction = brushSizeShortcutDirection(for: event) {
            previewAdjustBrushSize(by: direction)
            strokeDelegate?.strokeCaptureView(self, didRequestBrushSizeAdjustment: direction)
            return
        }

        // The workspace handles configurable and held shortcuts before the
        // legacy static tool map. A key-up must pair with the original key-down.
        if keyDownEventHandler?(event) == true { return }

        if let shortcutKey = event.charactersIgnoringModifiers?.uppercased(),
           shortcutKey.count == 1,
           ToolSidebarGroup.group(forShortcutKey: shortcutKey) != nil,
           normalizedModifiers.isDisjoint(with: [.command, .option, .control]) {
            strokeDelegate?.strokeCaptureView(
                self,
                didRequestToolShortcutKey: shortcutKey,
                modifiers: normalizedModifiers
            )
            return
        }

        if normalizedModifiers.contains(.command) && event.charactersIgnoringModifiers?.lowercased() == "d" {
            strokeDelegate?.strokeCaptureViewDidRequestClearSelection(self)
            return
        }

        super.keyDown(with: event)
    }

    @objc private func canvasWindowResigned(_ notification: Notification) { finishCanvasInputOnFocusLoss() }

    private func finishCanvasInputOnFocusLoss() {
        let momentary = hasMomentaryTool?() == true
        finishCapturedStroke()
        guard momentary else { pointerGestureChangedHandler?(false); return }
        canvasRotationBaseDegrees = nil; canvasRotationPreviousAngleDegrees = nil
        canvasRotationStartDistanceFromCenter = nil; canvasRotationAccumulatedDeltaDegrees = 0
        pointerGestureChangedHandler?(false)
        canvasFocusLostHandler?()
    }

    override func mouseMoved(with event: NSEvent) {
        activeModifierFlags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        hoverLocation = convert(event.locationInWindow, from: nil)
        updateCursorIndicator()
        updateCursorAppearance()
        let point = canvasPoint(from: event)
        strokeDelegate?.strokeCaptureView(self, didHoverCanvasAt: point)
        if activeTool == .straightLine || activeTool == .polygonSelection {
            setNeedsDisplay(bounds)
        }
    }

    override func tabletPoint(with event: NSEvent) {
        activeModifierFlags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        hoverLocation = convert(event.locationInWindow, from: nil)
        updateCursorIndicator()
        updateCursorAppearance()
        if handleAuxiliaryBrushInputEvent(event, source: "tabletPoint") {
            return
        }
        strokeDelegate?.strokeCaptureView(self, didHoverCanvasAt: canvasPoint(from: event))
        super.tabletPoint(with: event)
    }

    override func pressureChange(with event: NSEvent) {
        activeModifierFlags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        hoverLocation = convert(event.locationInWindow, from: nil)
        updateCursorIndicator()
        updateCursorAppearance()
        if handleAuxiliaryBrushInputEvent(event, source: "pressureChange") {
            return
        }
        strokeDelegate?.strokeCaptureView(self, didHoverCanvasAt: canvasPoint(from: event))
        super.pressureChange(with: event)
    }

    override func mouseEntered(with event: NSEvent) {
        guard !blocksEditingInput else { return }
        activeModifierFlags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        hoverLocation = convert(event.locationInWindow, from: nil)
        if window?.firstResponder !== self {
            window?.makeFirstResponder(self)
        }
        updateCursorIndicator()
        updateCursorAppearance()
        strokeDelegate?.strokeCaptureView(self, didHoverCanvasAt: canvasPoint(from: event))
    }

    override func mouseExited(with event: NSEvent) {
        cancelBrushOutlineReveal()
        cancelBrushSizePreviewSettle()
        isAdjustingBrushSizePreview = false
        brushSizePreviewExpiresAtNs = 0
        isBrushOutlineForcedVisible = false
        suppressesBrushOutline = false
        hoverLocation = nil
        updateCursorIndicator()
        NSCursor.arrow.set()
        strokeDelegate?.strokeCaptureViewDidExitCanvas(self)
    }

    override func keyUp(with event: NSEvent) {
        activeModifierFlags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        updateCursorAppearance()
        if event.keyCode == 49 {
            if isPanModeActive {
                isPanModeActive = false
                strokeDelegate?.strokeCaptureView(self, didChangePanMode: false)
            }
            return
        }

        if keyUpEventHandler?(event) == true {
            return
        }

        super.keyUp(with: event)
    }

    override func flagsChanged(with event: NSEvent) {
        let previousModifiers = activeModifierFlags
        activeModifierFlags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        updateCursorAppearance()
        let shiftDidRise = !previousModifiers.contains(.shift) && activeModifierFlags.contains(.shift)
        if shiftDidRise, !isGradientDragActive, (activeTool == .linearGradient || activeTool == .sectorGradient) {
            strokeDelegate?.strokeCaptureViewDidRequestEnterGradientEditing(self)
        }
        if activeTool == .freeTransform,
           let activePoint = activeFreeTransformDragPoint,
           case .scale = activeFreeTransformDragMode,
           pendingTransformBeginPoint == nil {
            strokeDelegate?.strokeCaptureView(
                self,
                didChangeTransformAt: activePoint,
                modifiers: activeModifierFlags
            )
        }
        if modifierFlagsChangedEventHandler?(event.modifierFlags) == true {
            return
        }
        super.flagsChanged(with: event)
    }

    private func canvasPoint(from event: NSEvent) -> CanvasPoint {
        let location = convert(event.locationInWindow, from: nil)
        let sampleMapping = mapViewLocationToCanvasSample(
            viewLocation: location,
            viewBounds: bounds,
            canvasSize: canvasSize,
            clampsToDocumentBounds: !isBrushLikeToolActive()
        )
        if RuntimeDiagnostics.selectionTraceLoggingEnabled,
           activeTool == .lassoSelection || activeTool == .lassoFill || activeTool == .textureFill {
            let message =
                """
                [sample] event=\(event.type.rawValue) \
                rawView=(\(location.x),\(location.y)) \
                normalized=(\(sampleMapping.normalizedX),\(sampleMapping.normalizedY)) \
                canvas=(\(sampleMapping.canvasPoint.x),\(sampleMapping.canvasPoint.y))
                """
            selectionTraceLogger.debug("\(message, privacy: .public)")
            emitSelectionTraceHost(message)
        }
        return sampleMapping.canvasPoint
    }

    private func sample(from event: NSEvent) -> CanvasStrokeSample {
        let point = canvasPoint(from: event)
        guard let reading = CanvasPressureReading(event) else {
            return CanvasStrokeSample(location: point, pressure: lastPressure ?? 1)
        }
        let effectivePressure = resolveBrushInputPressure(
            rawPressure: reading.raw,
            isTabletLikeEvent: reading.isTabletLike,
            eventSubtypeIsTabletPoint: reading.mouseSubtype == .tabletPoint,
            sawTabletAuxiliaryEvent: sawTabletAuxiliaryEvent,
            lastPressure: lastPressure,
            strokeInputSampleCount: strokeInputSampleCount,
            minimumTabletPressure: minimumTabletPressure,
            debugForceConstantPressure: debugForceConstantPressure
        )
        lastPressure = effectivePressure

        let sample = CanvasStrokeSample(
            location: point,
            pressure: effectivePressure
        )
        recordBrushInputDebugSample(
            event: event,
            reading: reading,
            filteredPressure: effectivePressure,
            sample: sample
        )
        return sample
    }

    private func sampleEyedropperColorIfInsideCanvas(from event: NSEvent) {
        let location = convert(event.locationInWindow, from: nil)
        guard bounds.contains(location) else { return }
        let mapping = mapViewLocationToCanvasSample(
            viewLocation: location,
            viewBounds: bounds,
            canvasSize: canvasSize,
            clampsToDocumentBounds: true
        )
        strokeDelegate?.strokeCaptureView(self, didSampleColorAt: mapping.canvasPoint)
    }

    private func isBrushLikeToolActive() -> Bool {
        activeTool == .brush || activeTool == .eraser || activeTool == .smudge
            || activeTool == .brightnessAdjust || activeTool == .colorVitalization
    }

    private func beginBrushStrokeDiagnostics() {
        guard isBrushLikeToolActive() else { return }
        isBrushStrokeActive = true
        sawTabletAuxiliaryEvent = false
        brushDebugRecords = []
        // AppKit's default coalescing drops intermediate drag positions. Keep the
        // raw geometry and let PendingBrushInputQueue batch it once per display
        // frame; this preserves curved edges without returning to per-event GPU work.
        previousMouseCoalescingEnabled = NSEvent.isMouseCoalescingEnabled
        NSEvent.isMouseCoalescingEnabled = false
    }

    private func endBrushStrokeDiagnostics() {
        guard isBrushStrokeActive else { return }

        let diagnosticsEnabled = RuntimeDiagnostics.brushHotPathLoggingEnabled
        let firstSlice = diagnosticsEnabled ? Array(brushDebugRecords.prefix(8)) : []
        let middleSlice: [BrushInputDebugRecord]
        if diagnosticsEnabled, brushDebugRecords.count >= 16 {
            let start = max((brushDebugRecords.count / 2) - 4, 0)
            middleSlice = Array(brushDebugRecords[start..<min(start + 8, brushDebugRecords.count)])
        } else if diagnosticsEnabled, brushDebugRecords.count > 8 {
            middleSlice = Array(brushDebugRecords.suffix(8))
        } else {
            middleSlice = firstSlice
        }

        func mean<T: BinaryFloatingPoint>(_ values: [T]) -> Double {
            guard !values.isEmpty else { return 0 }
            return values.reduce(0) { $0 + Double($1) } / Double(values.count)
        }

        if diagnosticsEnabled, debugLogFirstRawSamples, !firstSlice.isEmpty {
            let startMeanDT = mean(firstSlice.dropFirst().map(\.dt))
            let startMeanDistance = mean(firstSlice.dropFirst().map(\.distanceFromPrevious))
            let middleMeanDT = mean(middleSlice.dropFirst().map(\.dt))
            let middleMeanDistance = mean(middleSlice.dropFirst().map(\.distanceFromPrevious))
            brushStrokeLogger.debug(
                "[inputSummary] startMeanDT=\(startMeanDT, privacy: .public) startMeanDistance=\(startMeanDistance, privacy: .public) middleMeanDT=\(middleMeanDT, privacy: .public) middleMeanDistance=\(middleMeanDistance, privacy: .public)"
            )
            if !sawTabletAuxiliaryEvent {
                brushStrokeLogger.debug("[tablet] no tabletPoint/pressureChange events received during stroke")
            }
        }

        if let previousMouseCoalescingEnabled {
            NSEvent.isMouseCoalescingEnabled = previousMouseCoalescingEnabled
        }
        previousMouseCoalescingEnabled = nil

        isBrushStrokeActive = false
        sawTabletAuxiliaryEvent = false
        brushDebugRecords = []
    }

    private func recordBrushInputDebugSample(
        event: NSEvent,
        reading: CanvasPressureReading,
        filteredPressure: Float,
        sample: CanvasStrokeSample
    ) {
        guard isBrushStrokeActive, isBrushLikeToolActive() else { return }
        defer { strokeInputSampleCount += 1 }
        guard RuntimeDiagnostics.brushHotPathLoggingEnabled else { return }

        let previous = brushDebugRecords.last
        let dx = previous.map { sample.location.x - $0.location.x } ?? 0
        let dy = previous.map { sample.location.y - $0.location.y } ?? 0
        let dt = previous.map { event.timestamp - $0.timestamp } ?? 0
        let distance = previous.map { _ in sqrt((dx * dx) + (dy * dy)) } ?? 0

        let record = BrushInputDebugRecord(
            index: strokeInputSampleCount,
            eventType: event.type,
            eventSubtype: reading.mouseSubtype,
            timestamp: event.timestamp,
            location: sample.location,
            rawPressure: reading.raw,
            filteredPressure: filteredPressure,
            dx: dx,
            dy: dy,
            dt: dt,
            distanceFromPrevious: distance
        )
        brushDebugRecords.append(record)

        if debugLogFirstRawSamples, record.index < 8 {
            brushStrokeLogger.debug(
                "[rawSample] index=\(record.index, privacy: .public) type=\(String(describing: record.eventType), privacy: .public) subtype=\(String(describing: record.eventSubtype), privacy: .public) timestamp=\(record.timestamp, privacy: .public) x=\(record.location.x, privacy: .public) y=\(record.location.y, privacy: .public) rawPressure=\(record.rawPressure, privacy: .public) filteredPressure=\(record.filteredPressure, privacy: .public) dx=\(record.dx, privacy: .public) dy=\(record.dy, privacy: .public) dt=\(record.dt, privacy: .public) distance=\(record.distanceFromPrevious, privacy: .public) deviceID=n/a"
            )
        }
    }

    private func handleAuxiliaryBrushInputEvent(_ event: NSEvent, source: StaticString) -> Bool {
        guard isBrushStrokeActive, isBrushLikeToolActive(), !isPanModeActive,
              let reading = CanvasPressureReading(event) else {
            return false
        }

        sawTabletAuxiliaryEvent = true
        lastPressure = resolveAuxiliaryBrushPressureUpdate(
            rawPressure: reading.raw,
            lastPressure: lastPressure,
            strokeInputSampleCount: strokeInputSampleCount,
            minimumTabletPressure: minimumTabletPressure,
            debugForceConstantPressure: debugForceConstantPressure
        )
        if RuntimeDiagnostics.brushHotPathLoggingEnabled {
            brushStrokeLogger.debug(
                "[auxEvent] source=\(source, privacy: .public) type=\(String(describing: event.type), privacy: .public) subtype=\(String(describing: reading.mouseSubtype), privacy: .public) timestamp=\(event.timestamp, privacy: .public) rawPressure=\(reading.raw, privacy: .public) deviceID=n/a"
            )
        }
        return true
    }
    private func canvasRotationAngleDegrees(for location: CGPoint) -> Double {
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        return atan2(location.y - center.y, location.x - center.x) * 180 / .pi
    }

    private func canvasRotationDistanceFromCenter(for location: CGPoint) -> Double {
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        return hypot(location.x - center.x, location.y - center.y)
    }

    private func selectionPoints(from event: NSEvent) -> [CanvasPoint] {
        guard activeTool == .lassoSelection || activeTool == .lassoFill || activeTool == .textureFill else {
            return [canvasPoint(from: event)]
        }

        var events: [NSEvent] = [event]
        let mask = NSEvent.EventTypeMask.leftMouseDragged

        while let queuedEvent = window?.nextEvent(
            matching: mask,
            until: Date.distantPast,
            inMode: .eventTracking,
            dequeue: true
        ) {
            events.append(queuedEvent)
        }

        if events.count == 1 {
            while let queuedEvent = window?.nextEvent(
                matching: mask,
                until: Date.distantPast,
                inMode: .default,
                dequeue: true
            ) {
                events.append(queuedEvent)
            }
        }

        return events.map(canvasPoint(from:))
    }

    private func brushInputEvents(from event: NSEvent) -> [NSEvent] {
        [event]
    }

    /// 入力スムージング用 EMA。
    /// α が小さいほど遅延が大きく滑らか、大きいほど即応する。
    /// 0.5 = 適度な追従感（起始直線を消しつつ遅延は最小限）。
    private let isBrushPositionSmoothingEnabled = false
    private let smoothingAlpha: Double = 1.0

    /// raw サンプルに EMA を適用して平滑化座標を返す。
    /// 筆触開始時は smoothedPosition をリセットすること。
    private func smoothed(_ raw: CanvasStrokeSample) -> CanvasStrokeSample {
        guard isBrushPositionSmoothingEnabled else {
            smoothedPosition = raw.location
            return raw
        }
        let pos: CanvasPoint
        if let prev = smoothedPosition {
            pos = CanvasPoint(
                x: prev.x + smoothingAlpha * (raw.location.x - prev.x),
                y: prev.y + smoothingAlpha * (raw.location.y - prev.y)
            )
        } else {
            pos = raw.location
        }
        smoothedPosition = pos
        return CanvasStrokeSample(location: pos, pressure: raw.pressure)
    }

    /// 把一批 coalesced samples 过滤重复点后发送给 delegate。
    /// Renderer 侧的 look-ahead 缓冲负责管理渲染时机，这里只做去重，不做数量限制。
    private func emitCoalescedStrokeSamples(_ samples: [CanvasStrokeSample]) {
        guard !samples.isEmpty else { return }
        // 去掉极近重复点：距离 < 0.5px 且压力变化 < 0.01 时跳过
        var filtered: [CanvasStrokeSample] = [samples[0]]
        for i in 1..<samples.count {
            let prev = filtered[filtered.count - 1]
            let curr = samples[i]
            let dx = curr.location.x - prev.location.x
            let dy = curr.location.y - prev.location.y
            if dx * dx + dy * dy < 0.25, abs(curr.pressure - prev.pressure) < 0.01 {
                continue
            }
            filtered.append(curr)
        }
        pendingBrushInputQueue.enqueue(.samples(filtered))
    }

    private func enqueuePendingBrushBegin() {
        hasCapturedStroke = true
        pendingBrushInputQueue.enqueue(.begin)
    }

    // Converted once at flush so DispatchTime and presentation host clocks are not mixed.
    private(set) var pendingPresentationInputTime: TimeInterval?
    func consumePresentationInputTime() -> TimeInterval? {
        defer { pendingPresentationInputTime = nil }
        return pendingPresentationInputTime
    }

    @discardableResult
    func flushPendingBrushInputQueue() -> Int {
        let batches = pendingBrushInputQueue.flush()
        guard !batches.isEmpty else { return 0 }
        let diagnosticsEnabled = RuntimeDiagnostics.brushHotPathLoggingEnabled
        let flushStartNs = diagnosticsEnabled ? DispatchTime.now().uptimeNanoseconds : 0
        let oldestEnqueueNs = batches.first?.enqueuedAt ?? flushStartNs
        if PerformanceAuditStore.shared.isRecordingEnabled {
            let now = DispatchTime.now().uptimeNanoseconds
            let age = Double(now >= oldestEnqueueNs ? now - oldestEnqueueNs : 0) / 1_000_000_000
            let timestamp = CACurrentMediaTime() - age
            pendingPresentationInputTime = min(pendingPresentationInputTime ?? timestamp, timestamp)
            PerformanceAuditStore.shared.recordDuration("Canvas.inputQueueWait", ms: age * 1_000)
            PerformanceAuditStore.shared.recordInt("Canvas.inputBatchCount", value: batches.count)
        } else { pendingPresentationInputTime = nil }
        var flushedSampleBatchCount = 0

        for batch in batches {
            switch batch.kind {
            case .begin:
                strokeDelegate?.strokeCaptureViewDidBeginStroke(self)
            case .samples(let samples):
                if diagnosticsEnabled {
                    let didProduceStartNs = DispatchTime.now().uptimeNanoseconds
                    strokeDelegate?.strokeCaptureView(self, didProduce: samples)
                    let didProduceDurationMs = Double(DispatchTime.now().uptimeNanoseconds - didProduceStartNs) / 1_000_000
                    brushStrokeLogger.debug("[brush-feel] didProduceSyncMs=\(didProduceDurationMs, privacy: .public)")
                } else {
                    strokeDelegate?.strokeCaptureView(self, didProduce: samples)
                }
                flushedSampleBatchCount += 1
            case .end:
                strokeDelegate?.strokeCaptureViewDidEndStroke(self)
            }
        }

        if diagnosticsEnabled {
            let enqueueToFlushMs = Double(flushStartNs - oldestEnqueueNs) / 1_000_000
            brushStrokeLogger.debug("[brush-feel] flushPacketsThisFrame=\(flushedSampleBatchCount, privacy: .public)")
            brushStrokeLogger.debug("[brush-feel] enqueueToFlushMs=\(enqueueToFlushMs, privacy: .public)")
        }
        return flushedSampleBatchCount
    }

    private func beginContinuousTransformRendering() {
        enableSetNeedsDisplay = false
        isPaused = false
    }

    private func endContinuousTransformRendering() {
        isPaused = true
        enableSetNeedsDisplay = true
        setNeedsDisplay(bounds)
    }

    func beginDemandDrivenStrokeRendering() {
        continuousStrokeRenderGraceWorkItem?.cancel()
        continuousStrokeRenderGraceWorkItem = nil
        // Brush input already invalidates the view for every event. Keeping MTKView
        // in its continuous loop here can enqueue display frames faster than the
        // drawable is presented, which eventually blocks `currentDrawable` on the
        // main thread and makes later pointer events arrive tens of milliseconds
        // late. Demand-driven MTKView drawing coalesces repeated invalidations into
        // the next display refresh while the pending input queue preserves every
        // stroke sample.
        enableSetNeedsDisplay = true
        isPaused = true
        setNeedsDisplay(bounds)
    }

    private func endContinuousStrokeRendering() {
        continuousStrokeRenderGraceWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.isPaused = true
            self.enableSetNeedsDisplay = true
            self.setNeedsDisplay(self.bounds)
            if RuntimeDiagnostics.brushHotPathLoggingEnabled {
                self.brushStrokeLogger.debug("[brush-feel] renderGraceHit=false")
            }
        }
        continuousStrokeRenderGraceWorkItem = workItem
        if RuntimeDiagnostics.brushHotPathLoggingEnabled {
            brushStrokeLogger.debug("[brush-feel] renderGraceHit=true")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + strokeRenderGraceDelay, execute: workItem)
    }

    func resetInteractionState() {
        layerPickerPopover?.close()
        layerPickerPopover = nil
        isLayerPickGesture = false
        continuousStrokeRenderGraceWorkItem?.cancel()
        continuousStrokeRenderGraceWorkItem = nil
        cancelBrushOutlineReveal()
        cancelBrushSizePreviewSettle()
        isAdjustingBrushSizePreview = false
        brushSizePreviewExpiresAtNs = 0
        isBrushOutlineForcedVisible = false
        suppressesBrushOutline = false
        endBrushStrokeDiagnostics()
        lastSample = nil
        smoothedPosition = nil
        lastPanLocation = nil
        lastPressure = nil
        selectionInteractionMode = .idle
        selectionMoveLastPoint = nil
        pendingTransformBeginPoint = nil
        pendingTransformLatestPoint = nil
        pendingTransformInteractionMode = nil
        isGradientDragActive = false
        eyedropperSamplingGestureMode = .inactive
        isOutsideCanvasBrushStrokeActive = false
        activeFreeTransformDragPoint = nil
        activeFreeTransformDragMode = nil
        isPaused = true
        enableSetNeedsDisplay = true
        setNeedsDisplay(bounds)
        updateCursorAppearance()
    }

    func beginOutsideCanvasBrushStroke(with event: NSEvent) {
        guard !blocksEditingInput, activeTool == .brush, !isPanModeActive, !hasCapturedStroke else { return }
        activeModifierFlags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard !activeModifierFlags.contains(.option) else { return }
        pointerGestureChangedHandler?(true)

        window?.makeFirstResponder(self)
        cancelBrushSizePreviewSettle()
        isAdjustingBrushSizePreview = false
        brushSizePreviewExpiresAtNs = 0
        suppressBrushOutlineForActiveInput()
        hoverLocation = convert(event.locationInWindow, from: nil)
        updateCursorIndicator()
        updateCursorAppearance()

        beginDemandDrivenStrokeRendering()
        beginBrushStrokeDiagnostics()
        strokePacketIndex = 0
        strokeInputSampleCount = 0
        smoothedPosition = nil
        let firstSample = smoothed(sample(from: event))
        lastSample = firstSample
        isOutsideCanvasBrushStrokeActive = true
        enqueuePendingBrushBegin()
        emitCoalescedStrokeSamples([firstSample])
        strokePacketIndex += 1
        setNeedsDisplay(bounds)
    }

    func appendOutsideCanvasBrushStroke(events: [NSEvent]) {
        guard isOutsideCanvasBrushStrokeActive, !blocksEditingInput, !isPanModeActive, !events.isEmpty else { return }
        if let lastEvent = events.last {
            activeModifierFlags = lastEvent.modifierFlags.intersection(.deviceIndependentFlagsMask)
            hoverLocation = convert(lastEvent.locationInWindow, from: nil)
            updateCursorIndicator()
            updateCursorAppearance()
        }
        let samples = events.map { smoothed(sample(from: $0)) }
        emitCoalescedStrokeSamples(samples)
        lastSample = samples.last
        strokePacketIndex += 1
        setNeedsDisplay(bounds)
    }

    func endOutsideCanvasBrushStroke(with event: NSEvent) {
        guard isOutsideCanvasBrushStrokeActive else { return }
        appendOutsideCanvasBrushStroke(events: [event])
        finishOutsideCanvasBrushStroke()
    }

    func cancelOutsideCanvasBrushStroke() {
        guard isOutsideCanvasBrushStrokeActive else { return }
        finishOutsideCanvasBrushStroke()
    }

    private func finishOutsideCanvasBrushStroke() {
        finishCapturedStroke()
        pointerGestureChangedHandler?(false)
    }

    private func finishCapturedStroke() {
        guard hasCapturedStroke else { return }
        hasCapturedStroke = false
        pendingBrushInputQueue.enqueue(.end)
        _ = flushPendingBrushInputQueue()
        endContinuousStrokeRendering()
        endBrushStrokeDiagnostics()
        scheduleBrushOutlineRevealAfterIdle()
        isOutsideCanvasBrushStrokeActive = false
        strokePacketIndex = 0
        strokeInputSampleCount = 0
        lastSample = nil
        smoothedPosition = nil
        lastPressure = nil
        setNeedsDisplay(bounds)
    }

    private func updateCursorIndicator() {
        let diagnosticsEnabled = RuntimeDiagnostics.brushHotPathLoggingEnabled
        let updateStartNs = diagnosticsEnabled ? DispatchTime.now().uptimeNanoseconds : 0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        guard let hoverLocation else {
            cursorIndicatorContrastLayer.isHidden = true
            cursorIndicatorLayer.isHidden = true
            cursorTipLayer.isHidden = true
            if diagnosticsEnabled {
                let updateDurationMs = Double(DispatchTime.now().uptimeNanoseconds - updateStartNs) / 1_000_000
                brushStrokeLogger.debug("[brush-feel] cursorIndicatorUpdateMs=\(updateDurationMs, privacy: .public)")
                brushStrokeLogger.debug("[brush-feel] cursorImplicitAnimationDisabled=true")
                brushStrokeLogger.debug("[brush-feel] cursorTipEnabled=false")
            }
            return
        }

        let showBrushTip = shouldShowBrushTip
        let showBrushOutline = shouldShowBrushOutline
        let screenScaleCompensation = 1 / max(CGFloat(viewportRenderScale), 0.01)

        cursorTipLayer.isHidden = !showBrushTip
        cursorTipLayer.lineWidth = screenScaleCompensation
        let tipDiameter = 3 * screenScaleCompensation
        if showBrushTip {
            cursorTipLayer.path = CGPath(
                ellipseIn: CGRect(
                    x: hoverLocation.x - (tipDiameter / 2),
                    y: hoverLocation.y - (tipDiameter / 2),
                    width: tipDiameter,
                    height: tipDiameter
                ),
                transform: nil
            )
        }

        cursorIndicatorContrastLayer.isHidden = !showBrushOutline
        cursorIndicatorLayer.isHidden = !showBrushOutline
        cursorIndicatorContrastLayer.lineWidth = 2 * screenScaleCompensation
        cursorIndicatorLayer.lineWidth = screenScaleCompensation
        if showBrushOutline {
            let diameter = max(CGFloat(displayBrushSize) * (bounds.width / CGFloat(max(canvasSize.width, 1))), 2)
            let outlinePath = CGPath(
                ellipseIn: CGRect(
                    x: hoverLocation.x - (diameter / 2),
                    y: hoverLocation.y - (diameter / 2),
                    width: diameter,
                    height: diameter
                ),
                transform: nil
            )
            cursorIndicatorContrastLayer.path = outlinePath
            cursorIndicatorLayer.path = outlinePath
        }
        if diagnosticsEnabled {
            let updateDurationMs = Double(DispatchTime.now().uptimeNanoseconds - updateStartNs) / 1_000_000
            brushStrokeLogger.debug("[brush-feel] cursorIndicatorUpdateMs=\(updateDurationMs, privacy: .public)")
            brushStrokeLogger.debug("[brush-feel] cursorImplicitAnimationDisabled=true")
            brushStrokeLogger.debug("[brush-feel] cursorTipEnabled=\(showBrushTip, privacy: .public)")
            brushStrokeLogger.debug("[brush-size] outlineShownForSizePreview=\(self.isAdjustingBrushSizePreview && showBrushOutline, privacy: .public)")
        }
    }

    private var shouldShowBrushOutline: Bool {
        shouldShowBrushOutlineIndicator(
            activeTool: activeTool,
            hasHoverLocation: hoverLocation != nil,
            isAdjustingBrushSizePreview: isAdjustingBrushSizePreview,
            isBrushOutlineForcedVisible: isBrushOutlineForcedVisible,
            suppressesBrushOutline: suppressesBrushOutline,
            isBrushStrokeActive: isBrushStrokeActive,
            showsBrushOutlineDuringStroke: showsBrushOutlineDuringStroke,
            hasContinuousStrokeGrace: continuousStrokeRenderGraceWorkItem != nil
        )
    }

    private var shouldShowBrushTip: Bool {
        shouldShowBrushTipIndicator(
            activeTool: activeTool,
            hasHoverLocation: hoverLocation != nil
        )
    }

    private var isEyedropperCursorActive: Bool {
        activeTool == .eyedropper || (allowsTemporaryEyedropperOverride && activeModifierFlags.contains(.option))
    }

    private var allowsTemporaryEyedropperOverride: Bool {
        switch activeTool {
        case .brush, .eraser, .smudge, .straightLine, .linearGradient, .sectorGradient,
             .brightnessAdjust, .colorVitalization:
            return true
        case .eyedropper, .bucket, .polygonSelection, .lassoFill, .textureFill,
             .rectangleSelection, .ellipseSelection, .lassoSelection, .smartSelection, .canvasRotate,
             .canvasCrop, .freeTransform, .perspective, .blockReference:
            return false
        }
    }

    private func updateCursorAppearance() {
        if isPanModeActive {
            NSCursor.openHand.set()
            return
        }
        guard let cursorMode = preferredBrushCursorMode(
            activeTool: activeTool,
            isEyedropperCursorActive: isEyedropperCursorActive,
            hasHoverLocation: hoverLocation != nil
        ) else {
            return
        }
        switch cursorMode {
        case .eyedropper:
            Self.eyedropperCursor.set()
        case .crosshair:
            NSCursor.crosshair.set()
        case .arrow:
            NSCursor.arrow.set()
        }
    }

    private func cancelBrushOutlineReveal() {
        brushOutlineRevealWorkItem?.cancel()
        brushOutlineRevealWorkItem = nil
    }

    private func cancelBrushSizePreviewSettle() {
        brushSizePreviewSettleWorkItem?.cancel()
        brushSizePreviewSettleWorkItem = nil
    }

    private func suppressBrushOutlineForActiveInput() {
        cancelBrushOutlineReveal()
        isBrushOutlineForcedVisible = false
        suppressesBrushOutline = true
    }

    private func scheduleBrushOutlineRevealAfterIdle() {
        guard isBrushLikeToolActive() else { return }
        cancelBrushOutlineReveal()
        let delay = max(brushOutlineIdleRevealDelay, strokeRenderGraceDelay)
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            guard self.isBrushLikeToolActive(), self.hoverLocation != nil else { return }
            guard !self.isBrushStrokeActive, self.continuousStrokeRenderGraceWorkItem == nil else { return }
            self.suppressesBrushOutline = false
            self.isBrushOutlineForcedVisible = false
            self.updateCursorIndicator()
        }
        brushOutlineRevealWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    private func scheduleBrushSizePreviewSettle() {
        cancelBrushSizePreviewSettle()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let now = DispatchTime.now().uptimeNanoseconds
            guard now >= self.brushSizePreviewExpiresAtNs else {
                self.scheduleBrushSizePreviewSettle()
                return
            }
            self.isAdjustingBrushSizePreview = false
            self.isBrushOutlineForcedVisible = false
            if !self.isBrushStrokeActive, self.continuousStrokeRenderGraceWorkItem == nil {
                self.suppressesBrushOutline = false
            }
            self.updateCursorIndicator()
        }
        brushSizePreviewSettleWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + brushSizePreviewSettleDelay, execute: workItem)
    }

    private func forceBrushOutlineForSizePreview() {
        guard isBrushLikeToolActive() else { return }
        cancelBrushOutlineReveal()
        suppressesBrushOutline = false
        isBrushOutlineForcedVisible = true
        updateCursorIndicator()
    }

    func previewAdjustBrushSize(by delta: Float) {
        guard isBrushLikeToolActive() else { return }
        let currentSize = isAdjustingBrushSizePreview ? displayBrushSize : brushSize
        let direction: Float = delta == 0 ? 0 : (delta > 0 ? 1 : -1)
        let step = BrushSizeShortcut.step(for: currentSize)
        displayBrushSize = max(1, currentSize + (direction * step))
        isAdjustingBrushSizePreview = true
        brushSizePreviewExpiresAtNs = DispatchTime.now().uptimeNanoseconds + UInt64(brushSizePreviewSettleDelay * 1_000_000_000)
        forceBrushOutlineForSizePreview()
        updateCursorIndicator()
        updateCursorAppearance()
        scheduleBrushSizePreviewSettle()
        if RuntimeDiagnostics.brushHotPathLoggingEnabled {
            brushStrokeLogger.debug("[brush-size] localPreviewApplied=true")
            brushStrokeLogger.debug("[brush-size] displayBrushSize=\(self.displayBrushSize, privacy: .public)")
            brushStrokeLogger.debug("[brush-size] modelBrushSize=\(self.brushSize, privacy: .public)")
            brushStrokeLogger.debug("[brush-size] previewState=local")
        }
    }

}

@MainActor
final class MetalCanvasCoordinator: NSObject, MTKViewDelegate, StrokeCaptureDelegate {
    var proofProfile: ManagedRGBProfile? { didSet { if oldValue != proofProfile { proofRenderer = nil; proofCreationFailed = false } } }
    private var proofRenderer: ColorProofRenderer?
    private var proofCreationFailed = false
    var onProofFailure: () -> Void = {}
    var paintingReferenceScene: BlockReferenceScene?
    private var paintingReferenceUnderlay: BlockReferenceCanvasUnderlay?
    private let paintingReferenceLayerID = LayerID()
    private let paintingReferenceSurfaceID = LayerSurfaceID()
    private let metalContext: MetalDeviceContext
    private let layerSurfaceStore: StageOneLayerSurfaceStore
    private lazy var transformLayerCompositor = try? TransformGPUCompositor(device: metalContext.device)
    private let canvasPresenter: StageOneCanvasPresenter?
    private let regionalComposite = CanvasRegionalComposite()
    private let canvasPresenterInitializationError: Error?
    private let transformPreviewBuilder: TransformPreviewSessionBuilder
    private let linearGradientRenderer: LinearGradientRenderer
    private let sectorGradientRenderer: SectorGradientRenderer
    private let patternPlacementRenderer: PatternPlacementRenderer
    var activeTool: ToolKind
    var previousExternalRedrawRevision: UInt64 = 0
    var transformSelectionShape: SelectionShape?
    private let onStrokeBegan: () -> Void
    private let onStrokeInput: ([CanvasStrokeSample]) -> Void
    private let onStrokeEnded: () -> Void
    private let onFlushPendingBrushWork: (MTLCommandBuffer) -> BrushFlushMetrics?
    private let canDrainPendingBrushCommitsInteractively: (Bool) -> Bool
    private let onDrainPendingBrushCommitsInteractively: (Bool) -> Void
    private let onRenderingFailure: (String) -> Void
    private var hasReportedCompositionFailure = false
    private let resolveBrushDisplayTexture: (LayerID) -> MTLTexture?
    private let resolvePatternPlacementTexture: (UUID) -> MTLTexture?
    private let onEyedropperSample: (CanvasPoint) -> Void
    private let onBucketFill: (CanvasPoint) -> Void
    private let onCanvasClick: (CanvasPoint, NSEvent.ModifierFlags, Int) -> Void
    private let onCanvasHover: (CanvasPoint) -> Void
    private let onCanvasExited: () -> Void
    private let onStraightLineDragBegan: (CanvasPoint) -> Void
    private let onStraightLineDragChanged: ([CanvasPoint]) -> Void
    private let onStraightLineDragEnded: (CanvasPoint) -> Void
    private let onSelectionBegan: (CanvasPoint, NSEvent.ModifierFlags) -> Void
    private let onSelectionChanged: (CanvasPoint, NSEvent.ModifierFlags) -> Void
    private let onSelectionChangedBatch: ([CanvasPoint], NSEvent.ModifierFlags) -> Void
    private let onSelectionEnded: (CanvasPoint, NSEvent.ModifierFlags) -> Void
    private let onSelectionMouseDown: (CanvasPoint, NSEvent.ModifierFlags) -> SelectionMouseDownAction
    private let onMoveSelectionPreview: (Double, Double) -> Void
    private let onCommitSelectionMove: () -> Void
    private let onTransformBegan: (CanvasPoint, FreeTransformInteractionMode, NSEvent.ModifierFlags) -> Void
    private let onTransformChanged: (CanvasPoint, NSEvent.ModifierFlags) -> Void
    private let onTransformEnded: (CanvasPoint, NSEvent.ModifierFlags) -> Void
    private let onTransformOffsetChanged: (CanvasPoint) -> Void
    private let onCanvasRotationChanged: (Double) -> Void
    private let onViewportPan: (Double, Double) -> Void
    private let onViewportZoom: (Double, CanvasPoint) -> Void
    private let onPanModeChanged: (Bool) -> Void
    private let onToolShortcut: (String, NSEvent.ModifierFlags) -> Void
    private let onGradientDragBegan: (CanvasPoint, NSEvent.ModifierFlags) -> Void
    private let onGradientDragChanged: (CanvasPoint, NSEvent.ModifierFlags) -> Void
    private let onGradientDragEnded: (CanvasPoint, NSEvent.ModifierFlags) -> Void
    private let onPatternPlacementBegan: (CanvasPoint, Bool) -> Void
    private let onPatternPlacementChanged: (CanvasPoint) -> Void
    private let onPatternPlacementEnded: (CanvasPoint) -> Void
    private let onApplyPatternPlacement: () -> Void
    private let onEnterGradientEditing: () -> Void
    private let onCancelCanvasTool: () -> Void
    private let onApplyGradientSession: () -> Void
    private let onClearSelection: () -> Void
    private let onApplyTransform: () -> Void
    private let onCancelTransform: () -> Void
    private let onAdjustBrushSize: (Float) -> Void
    private let brushFeelLogger = Logger(subsystem: "ArtFlex", category: "BrushFeel")

    var sceneSnapshot: CanvasSceneSnapshot?
    var isTransformingSelection = false
    var isFreeTransformDragging = false
    var activeFreeTransformInteractionMode: FreeTransformInteractionMode?
    fileprivate var transformPreviewSession: TransformPreviewSession?
    fileprivate var preparedTransformSession: TransformPreviewSession?
    fileprivate var preparedTransformSignature: TransformPreviewPreparedSignature?
    fileprivate var transformPreviewStartPoint: CanvasPoint?
    fileprivate var transformPreviewDragBaseOffset = CanvasPoint(x: 0, y: 0)
    fileprivate var isPrepBuildingSession = false
    // freeTransform 전체 레이어 이동용 offset (makeSession 없이 GPU encodePreview에 직접 전달)
    fileprivate var freeTransformDragOffset = CanvasPoint(x: 0, y: 0)
    fileprivate var freeTransformDragBase = CanvasPoint(x: 0, y: 0)
    fileprivate var liveTransformPreview: FreeTransformPreview?
    fileprivate var liveTransformMode: FreeTransformInteractionMode?
    fileprivate var liveTransformDragStartPoint: CanvasPoint?
    fileprivate var liveTransformStartPreview = FreeTransformPreview.identity
    fileprivate var isLiveTransformDragging = false
    var linearGradientPreview: LinearGradientPreview?
    var sectorGradientPreview: SectorGradientPreview?
    var patternPlacementPhase: PatternPlacementPhase = .idle
    var gradientPreviewColor: RGBAColor = .black
    var gradientSettings = GradientSettings.currentColorToTransparent(.black)
    var gradientPaintJitterAmount: Float = 0
    var gradientPaintContrastAmount: Float = 0
    var gradientDistortionAmount: Float = 0
    var displaySamplingMode: CanvasDisplaySamplingMode
    var drawsTransparencyCheckerboard: Bool
    var previousLinearGradientPreview: LinearGradientPreview?
    var previousSectorGradientPreview: SectorGradientPreview?
    var previousGradientPreviewColor: RGBAColor = .black
    var previousGradientSettings = GradientSettings.currentColorToTransparent(.black)
    var previousGradientPaintJitterAmount: Float = 0
    var previousGradientPaintContrastAmount: Float = 0
    var previousGradientDistortionAmount: Float = 0
    var transformPreview = FreeTransformPreview.identity
    var freeTransformToolMode: FreeTransformToolMode
    var meshWarpGrid: MeshWarpGrid?
    var isLuminosityPreviewEnabled = false
    private let labLuminosityPostProcessor: LABLuminosityPostProcessor?
    private let labLuminosityPostProcessorError: Error?
    private var cachedLuminosityTempTexture: MTLTexture?
    private let selectionTraceLogger = Logger(subsystem: "ArtFlex", category: "SelectionTrace")
    private let transformLogger = Logger(subsystem: "ArtFlex", category: "Transform")
    private var previewTimingFrameCounter = 0
    private var didLogNoRebuildDuringActiveMove = false
    private var lastIdlePreparedAvailability: Bool?
    private var lastLoggedWholeLayerCanScaleRotate: Bool?
    private var lastLoggedWholeLayerUsesInteractionBoundsForHitTesting: Bool?
    private var liveMoveLogCount = 0
    private var hasScheduledInteractiveBrushCommitDrain = false

    init(
        metalContext: MetalDeviceContext,
        layerSurfaceStore: StageOneLayerSurfaceStore,
        activeTool: ToolKind,
        externalRedrawRevision: UInt64,
        transformSelectionShape: SelectionShape?,
        transformPreview: FreeTransformPreview,
        freeTransformToolMode: FreeTransformToolMode,
        meshWarpGrid: MeshWarpGrid?,
        linearGradientPreview: LinearGradientPreview?,
        sectorGradientPreview: SectorGradientPreview?,
        patternPlacementPhase: PatternPlacementPhase,
        gradientPreviewColor: RGBAColor,
        gradientSettings: GradientSettings,
        gradientPaintJitterAmount: Float,
        gradientPaintContrastAmount: Float,
        gradientDistortionAmount: Float,
        displaySamplingMode: CanvasDisplaySamplingMode,
        drawsTransparencyCheckerboard: Bool,
        onCanvasRotationChanged: @escaping (Double) -> Void,
        onViewportPan: @escaping (Double, Double) -> Void,
        onViewportZoom: @escaping (Double, CanvasPoint) -> Void,
        onStrokeBegan: @escaping () -> Void,
        onStrokeInput: @escaping ([CanvasStrokeSample]) -> Void,
        onStrokeEnded: @escaping () -> Void,
        onFlushPendingBrushWork: @escaping (MTLCommandBuffer) -> BrushFlushMetrics?,
        canDrainPendingBrushCommitsInteractively: @escaping (Bool) -> Bool,
        onDrainPendingBrushCommitsInteractively: @escaping (Bool) -> Void,
        onRenderingFailure: @escaping (String) -> Void,
        resolveBrushDisplayTexture: @escaping (LayerID) -> MTLTexture?,
        resolvePatternPlacementTexture: @escaping (UUID) -> MTLTexture?,
        onEyedropperSample: @escaping (CanvasPoint) -> Void,
        onBucketFill: @escaping (CanvasPoint) -> Void,
        onCanvasClick: @escaping (CanvasPoint, NSEvent.ModifierFlags, Int) -> Void,
        onCanvasHover: @escaping (CanvasPoint) -> Void,
        onCanvasExited: @escaping () -> Void,
        onStraightLineDragBegan: @escaping (CanvasPoint) -> Void,
        onStraightLineDragChanged: @escaping ([CanvasPoint]) -> Void,
        onStraightLineDragEnded: @escaping (CanvasPoint) -> Void,
        onSelectionBegan: @escaping (CanvasPoint, NSEvent.ModifierFlags) -> Void,
        onSelectionChanged: @escaping (CanvasPoint, NSEvent.ModifierFlags) -> Void,
        onSelectionChangedBatch: @escaping ([CanvasPoint], NSEvent.ModifierFlags) -> Void,
        onSelectionEnded: @escaping (CanvasPoint, NSEvent.ModifierFlags) -> Void,
        onSelectionMouseDown: @escaping (CanvasPoint, NSEvent.ModifierFlags) -> SelectionMouseDownAction,
        onMoveSelectionPreview: @escaping (Double, Double) -> Void,
        onCommitSelectionMove: @escaping () -> Void,
        onTransformBegan: @escaping (CanvasPoint, FreeTransformInteractionMode, NSEvent.ModifierFlags) -> Void,
        onTransformChanged: @escaping (CanvasPoint, NSEvent.ModifierFlags) -> Void,
        onTransformEnded: @escaping (CanvasPoint, NSEvent.ModifierFlags) -> Void,
        onTransformOffsetChanged: @escaping (CanvasPoint) -> Void,
        onPanModeChanged: @escaping (Bool) -> Void,
        onToolShortcut: @escaping (String, NSEvent.ModifierFlags) -> Void,
        onGradientDragBegan: @escaping (CanvasPoint, NSEvent.ModifierFlags) -> Void,
        onGradientDragChanged: @escaping (CanvasPoint, NSEvent.ModifierFlags) -> Void,
        onGradientDragEnded: @escaping (CanvasPoint, NSEvent.ModifierFlags) -> Void,
        onPatternPlacementBegan: @escaping (CanvasPoint, Bool) -> Void,
        onPatternPlacementChanged: @escaping (CanvasPoint) -> Void,
        onPatternPlacementEnded: @escaping (CanvasPoint) -> Void,
        onApplyPatternPlacement: @escaping () -> Void,
        onEnterGradientEditing: @escaping () -> Void,
        onCancelCanvasTool: @escaping () -> Void,
        onApplyGradientSession: @escaping () -> Void,
        onClearSelection: @escaping () -> Void,
        onApplyTransform: @escaping () -> Void,
        onCancelTransform: @escaping () -> Void,
        onAdjustBrushSize: @escaping (Float) -> Void
    ) {
        self.metalContext = metalContext
        self.layerSurfaceStore = layerSurfaceStore
        do {
            self.canvasPresenter = try StageOneCanvasPresenter(device: metalContext.device)
            self.canvasPresenterInitializationError = nil
        } catch {
            self.canvasPresenter = nil
            self.canvasPresenterInitializationError = error
        }
        self.transformPreviewBuilder = TransformPreviewSessionBuilder(device: metalContext.device)
        self.linearGradientRenderer = LinearGradientRenderer(device: metalContext.device)
        self.sectorGradientRenderer = SectorGradientRenderer(device: metalContext.device)
        do {
            self.patternPlacementRenderer = try PatternPlacementRenderer(device: metalContext.device)
        } catch {
            fatalError("Failed to initialize PatternPlacementRenderer: \(error.localizedDescription)")
        }
        do {
            self.labLuminosityPostProcessor = try LABLuminosityPostProcessor(device: metalContext.device)
            self.labLuminosityPostProcessorError = nil
        } catch {
            self.labLuminosityPostProcessor = nil
            self.labLuminosityPostProcessorError = error
        }
        self.activeTool = activeTool
        self.previousExternalRedrawRevision = externalRedrawRevision
        self.transformSelectionShape = transformSelectionShape
        self.transformPreview = transformPreview
        self.freeTransformToolMode = freeTransformToolMode
        self.meshWarpGrid = meshWarpGrid
        self.linearGradientPreview = linearGradientPreview
        self.sectorGradientPreview = sectorGradientPreview
        self.patternPlacementPhase = patternPlacementPhase
        self.gradientPreviewColor = gradientPreviewColor
        self.gradientSettings = gradientSettings
        self.gradientPaintJitterAmount = gradientPaintJitterAmount
        self.gradientPaintContrastAmount = gradientPaintContrastAmount
        self.gradientDistortionAmount = gradientDistortionAmount
        self.displaySamplingMode = displaySamplingMode
        self.drawsTransparencyCheckerboard = drawsTransparencyCheckerboard
        self.previousLinearGradientPreview = linearGradientPreview
        self.previousSectorGradientPreview = sectorGradientPreview
        self.previousGradientPreviewColor = gradientPreviewColor
        self.previousGradientSettings = gradientSettings
        self.previousGradientPaintJitterAmount = gradientPaintJitterAmount
        self.previousGradientPaintContrastAmount = gradientPaintContrastAmount
        self.previousGradientDistortionAmount = gradientDistortionAmount
        self.onCanvasRotationChanged = onCanvasRotationChanged
        self.onViewportPan = onViewportPan
        self.onViewportZoom = onViewportZoom
        self.onStrokeBegan = onStrokeBegan
        self.onStrokeInput = onStrokeInput
        self.onStrokeEnded = onStrokeEnded
        self.onFlushPendingBrushWork = onFlushPendingBrushWork
        self.canDrainPendingBrushCommitsInteractively = canDrainPendingBrushCommitsInteractively
        self.onDrainPendingBrushCommitsInteractively = onDrainPendingBrushCommitsInteractively
        self.onRenderingFailure = onRenderingFailure
        self.resolveBrushDisplayTexture = resolveBrushDisplayTexture
        self.resolvePatternPlacementTexture = resolvePatternPlacementTexture
        self.onEyedropperSample = onEyedropperSample
        self.onBucketFill = onBucketFill
        self.onCanvasClick = onCanvasClick
        self.onCanvasHover = onCanvasHover
        self.onCanvasExited = onCanvasExited
        self.onStraightLineDragBegan = onStraightLineDragBegan
        self.onStraightLineDragChanged = onStraightLineDragChanged
        self.onStraightLineDragEnded = onStraightLineDragEnded
        self.onSelectionBegan = onSelectionBegan
        self.onSelectionChanged = onSelectionChanged
        self.onSelectionChangedBatch = onSelectionChangedBatch
        self.onSelectionEnded = onSelectionEnded
        self.onSelectionMouseDown = onSelectionMouseDown
        self.onMoveSelectionPreview = onMoveSelectionPreview
        self.onCommitSelectionMove = onCommitSelectionMove
        self.onTransformBegan = onTransformBegan
        self.onTransformChanged = onTransformChanged
        self.onTransformEnded = onTransformEnded
        self.onTransformOffsetChanged = onTransformOffsetChanged
        self.onPanModeChanged = onPanModeChanged
        self.onToolShortcut = onToolShortcut
        self.onGradientDragBegan = onGradientDragBegan
        self.onGradientDragChanged = onGradientDragChanged
        self.onGradientDragEnded = onGradientDragEnded
        self.onPatternPlacementBegan = onPatternPlacementBegan
        self.onPatternPlacementChanged = onPatternPlacementChanged
        self.onPatternPlacementEnded = onPatternPlacementEnded
        self.onApplyPatternPlacement = onApplyPatternPlacement
        self.onEnterGradientEditing = onEnterGradientEditing
        self.onCancelCanvasTool = onCancelCanvasTool
        self.onApplyGradientSession = onApplyGradientSession
        self.onClearSelection = onClearSelection
        self.onApplyTransform = onApplyTransform
        self.onCancelTransform = onCancelTransform
        self.onAdjustBrushSize = onAdjustBrushSize
        super.init()
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        let frameHostStart = CACurrentMediaTime()
        let diagnosticsEnabled = RuntimeDiagnostics.brushHotPathLoggingEnabled
        let drawStartNs = diagnosticsEnabled ? DispatchTime.now().uptimeNanoseconds : 0
        guard let offscreenCommandBuffer = metalContext.commandQueue.makeCommandBuffer() else {
            return
        }

        let flushedInputBatchCount: Int
        if let strokeView = view as? StrokeCaptureMTKView {
            flushedInputBatchCount = strokeView.flushPendingBrushInputQueue()
        } else {
            flushedInputBatchCount = 0
        }
        let liveFlushMetrics = onFlushPendingBrushWork(offscreenCommandBuffer)
        let hadLiveBrushWorkThisFrame =
            flushedInputBatchCount > 0 ||
            (liveFlushMetrics?.flushedPacketCount ?? 0) > 0
        if hadLiveBrushWorkThisFrame {
            // Submit texture updates immediately. The following presentation buffer
            // is ordered behind this one on the same Metal command queue, so it sees
            // the new pixels without a CPU wait or an early drawable acquisition.
            offscreenCommandBuffer.commit()
        }

        var presentationCommandBuffer = offscreenCommandBuffer
        if hadLiveBrushWorkThisFrame {
            guard let nextCommandBuffer = metalContext.commandQueue.makeCommandBuffer() else {
                scheduleInteractiveBrushCommitDrain(hadLiveBrushWorkThisFrame: true)
                return
            }
            presentationCommandBuffer = nextCommandBuffer
        }

        // Drawable acquisition can block when the presentation pool is exhausted.
        // Encode all offscreen brush work first, then hold the drawable only for
        // final scene composition and presentation.
        guard
            let descriptor = view.currentRenderPassDescriptor,
            let drawable = view.currentDrawable
        else {
            scheduleInteractiveBrushCommitDrain(hadLiveBrushWorkThisFrame: hadLiveBrushWorkThisFrame)
            return
        }
        let commandBuffer = presentationCommandBuffer

        guard let canvasPresenter else {
            if let canvasPresenterInitializationError {
                brushFeelLogger.error("Canvas presenter unavailable: \(canvasPresenterInitializationError.localizedDescription, privacy: .public)")
            }
            commandBuffer.present(drawable)
            commandBuffer.commit()
            scheduleInteractiveBrushCommitDrain(hadLiveBrushWorkThisFrame: hadLiveBrushWorkThisFrame)
            return
        }

        if let snapshot = sceneSnapshot {
            descriptor.colorAttachments[0].loadAction = .clear
            descriptor.colorAttachments[0].storeAction = .store
            descriptor.colorAttachments[0].clearColor = MTLClearColor(red: 1, green: 1, blue: 1, alpha: 1)
            canvasPresenter.encodeBackground(
                checkerboard: drawsTransparencyCheckerboard,
                into: descriptor,
                commandBuffer: commandBuffer
            )
            descriptor.colorAttachments[0].loadAction = .load

            let canvasSize = snapshot.renderSnapshot.document.canvasSize
            let isTransforming = isTransformingSelection && activeTool == .freeTransform
            let effectivePreview = liveTransformPreview ?? transformPreview
            let activeLayerSurfaceID = snapshot.activeLayerSurfaceID
            let activeLayerID = snapshot.renderSnapshot.document.activeLayerID
            let activeBrushDisplayTexture = resolveBrushDisplayTexture(activeLayerID)
            let activeLayerAlphaLockTexture: MTLTexture? = {
                guard
                    let activeLayerSurfaceID,
                    snapshot.renderSnapshot.document.layers.first(where: { $0.id == activeLayerID })?.locksTransparentPixels == true
                else {
                    return nil
                }
                return layerSurfaceStore.readTexture(for: activeLayerSurfaceID)
            }()
            let hasActivePreview = isTransforming
            let resolvedLinearGradientGeometry =
                activeTool == .linearGradient
                ? linearGradientPreview.flatMap {
                    resolvedLinearGradientPreviewGeometry(
                        preview: $0,
                        canvasSize: canvasSize
                    )
                }
                : nil
            let resolvedSectorGradientGeometry =
                activeTool == .sectorGradient
                ? sectorGradientPreview.flatMap { resolvedSectorGradientPreviewGeometry(preview: $0) }
                : nil
            let activePatternPlacementDraft = patternPlacementPhase.draft
            let activePatternPlacementTexture =
                activePatternPlacementDraft.flatMap { resolvePatternPlacementTexture($0.itemID) }
            let hasPatternPlacementPreview =
                activePatternPlacementDraft != nil &&
                activePatternPlacementTexture != nil
            let hasLinearGradientPreview = resolvedLinearGradientGeometry != nil
            let hasSectorGradientPreview = resolvedSectorGradientGeometry != nil
            let hasGradientPreview = hasLinearGradientPreview || hasSectorGradientPreview

            let activeLayerOpacity = activeLayerSurfaceID.flatMap { surfaceID in
                snapshot.layerSurfaces.first(where: { $0.surfaceID == surfaceID })?.opacity
            } ?? 1
            let previewEncodeStart = DispatchTime.now().uptimeNanoseconds

            var resolvedTextureByLayerID: [LayerID: MTLTexture] = [:]
            for surface in snapshot.layerSurfaces where surface.isVisible {
                let texture = surface.surfaceID == activeLayerSurfaceID
                    ? (activeBrushDisplayTexture ?? layerSurfaceStore.readTexture(for: surface.surfaceID))
                    : layerSurfaceStore.readTexture(for: surface.surfaceID)
                if let texture {
                    resolvedTextureByLayerID[surface.layerID] = texture
                }
            }
            if hasActivePreview, let session = transformPreviewSession {
                guard let texture = transformLayerCompositor?.encodeTransformedTexture(
                    session: session, preview: effectivePreview,
                    meshWarpGrid: freeTransformToolMode == .mesh ? meshWarpGrid : nil,
                    canvasSize: canvasSize, commandBuffer: commandBuffer) else {
                    commandBuffer.commit()
                    onRenderingFailure("无法绘制变形预览，已保留上一帧。")
                    return
                }
                resolvedTextureByLayerID[activeLayerID] = texture
            } else if !hasActivePreview {
                transformLayerCompositor?.discardPreviewTarget()
            }
            func keepPreviousFrame(_ message: String) {
                commandBuffer.commit()
                if !hasReportedCompositionFailure {
                    hasReportedCompositionFailure = true
                    onRenderingFailure(message)
                }
            }
            let plan: CanvasCompositeInputPlan
            do {
                plan = try CanvasCompositeInputPlan.make(
                    document: snapshot.renderSnapshot.document,
                    textureForLayer: { resolvedTextureByLayerID[$0] },
                    enabledMaskTextureForLayer: layerSurfaceStore.displayedMaskTexture(for:)
                )
            } catch {
                keepPreviousFrame("\(error.localizedDescription)，已保留上一帧")
                return
            }
            let canonicalByLayerID = Dictionary(plan.entries.map { ($0.layerID, $0) }, uniquingKeysWith: { first, _ in first })
            typealias VisibleLayerEntry = (
                surfaceID: LayerSurfaceID,
                layerID: LayerID,
                input: CanvasLayerCompositeInput
            )
            var orderedVisibleLayers: [VisibleLayerEntry] = snapshot.layerSurfaces.compactMap { surface in
                guard let entry = canonicalByLayerID[surface.layerID] else {
                    return nil
                }
                return (surface.surfaceID, surface.layerID, entry.input)
            }
            if let reference = paintingReferenceScene {
                if paintingReferenceUnderlay == nil {
                    paintingReferenceUnderlay = try? BlockReferenceCanvasUnderlay(context: metalContext)
                }
                let displayScale = (view as? StrokeCaptureMTKView)?.viewportRenderScale ?? 1
                guard let texture = paintingReferenceUnderlay?.texture(
                    scene: reference, canvasSize: canvasSize,
                    width: drawable.texture.width, height: drawable.texture.height,
                    viewportSize: CGSize(width: view.bounds.width * displayScale,
                                         height: view.bounds.height * displayScale),
                    commandBuffer: commandBuffer
                ) else {
                    commandBuffer.commit()
                    onRenderingFailure("无法绘制置后的体块参考，已保留上一帧。")
                    return
                }
                let index = BlockReferencePaintingPlan.insertionIndex(
                    document: snapshot.renderSnapshot.document,
                    visibleLayerIDs: orderedVisibleLayers.map(\.layerID))
                orderedVisibleLayers.insert((paintingReferenceSurfaceID, paintingReferenceLayerID,
                    CanvasLayerCompositeInput(texture: texture, opacity: reference.display.paintingOpacity)), at: index)
            } else {
                paintingReferenceUnderlay = nil
            }
            func compositeInputs(_ entries: [VisibleLayerEntry]) -> [CanvasLayerCompositeInput] {
                entries.map(\.input)
            }
            func revisions(for resources: [LayerResourceKey]) -> [LayerChangeCursor] {
                resources.map { layerSurfaceStore.changeJournal(for: $0).cursor }
            }
            func encodeLayers(_ layers: [VisibleLayerEntry]) -> Bool {
                var hint: CanvasCompositePrefixCacheHint?
                if paintingReferenceScene == nil,
                   let prefixCount = layers.firstIndex(where: { $0.layerID == activeLayerID }), prefixCount > 0 {
                    let resources = layers.prefix(prefixCount).flatMap { canonicalByLayerID[$0.layerID]?.resources ?? [] }
                    if !resources.contains(where: { $0.layerID == activeLayerID }) {
                        hint = CanvasCompositePrefixCacheHint(count: prefixCount, revisionTokens: revisions(for: resources))
                    }
                }
                var regionalResult: Bool?
                if CanvasRegionalComposite.isEnabled, paintingReferenceScene == nil,
                   !hasActivePreview, !hasGradientPreview, !hasPatternPlacementPreview,
                   let changed = liveFlushMetrics?.changedRegion {
                    let resources = layers.flatMap { canonicalByLayerID[$0.layerID]?.resources ?? [] }
                    regionalResult = regionalComposite.encode(inputs: compositeInputs(layers), revisions: revisions(for: resources),
                        changedRegion: changed, canvasSize: canvasSize, presenter: canvasPresenter,
                        sampling: displaySamplingMode, into: descriptor, command: commandBuffer,
                        budget: metalContext.workingResourceBudget)
                } else { regionalComposite.discard() }
                let encoded = regionalResult ?? canvasPresenter.encode(
                    layerInputs: compositeInputs(layers), samplingMode: displaySamplingMode, cacheHint: hint,
                    into: descriptor, commandBuffer: commandBuffer)
                guard encoded else {
                    // Complete offscreen work and release its resources, but keep the last
                    // successfully presented frame instead of showing incorrect blending.
                    keepPreviousFrame("无法准备完整图层显示，已保留上一帧；请保存工程后释放内存")
                    return false
                }
                return true
            }

            if hasPatternPlacementPreview,
               let activeLayerSurfaceID,
               let patternDraft = activePatternPlacementDraft,
               let patternTexture = activePatternPlacementTexture {
                let lowerPrefix = Array(orderedVisibleLayers.prefix { $0.surfaceID != activeLayerSurfaceID })
                let activeLayerEntries = orderedVisibleLayers.filter { $0.surfaceID == activeLayerSurfaceID }
                let lowerLayers = lowerPrefix + activeLayerEntries
                guard encodeLayers(lowerLayers) else { return }

                descriptor.colorAttachments[0].loadAction = .load
                descriptor.colorAttachments[0].storeAction = .store
                patternPlacementRenderer.encode(
                    into: descriptor,
                    commandBuffer: commandBuffer,
                    sourceTexture: patternTexture,
                    canvasSize: canvasSize,
                    destinationRect: patternDraft.destinationRect,
                    flipHorizontally: patternDraft.flipsHorizontally,
                    flipVertically: patternDraft.flipVertically,
                    rotationDegrees: patternDraft.rotationDegrees,
                    opacity: activeLayerOpacity * patternDraft.opacity
                )

                let upperLayers = Array(orderedVisibleLayers.drop { $0.surfaceID != activeLayerSurfaceID }.dropFirst())
                if !upperLayers.isEmpty {
                    descriptor.colorAttachments[0].loadAction = .load
                    descriptor.colorAttachments[0].storeAction = .store
                    guard encodeLayers(upperLayers) else { return }
                }
            } else if hasGradientPreview, let activeLayerSurfaceID {
                let lowerPrefix = Array(orderedVisibleLayers.prefix { $0.surfaceID != activeLayerSurfaceID })
                let activeLayerEntries = orderedVisibleLayers.filter { $0.surfaceID == activeLayerSurfaceID }
                let lowerLayers = lowerPrefix + activeLayerEntries
                guard encodeLayers(lowerLayers) else { return }

                descriptor.colorAttachments[0].loadAction = .load
                descriptor.colorAttachments[0].storeAction = .store
                if let geometry = resolvedLinearGradientGeometry {
                    linearGradientRenderer.encode(
                        into: descriptor,
                        commandBuffer: commandBuffer,
                        canvasSize: canvasSize,
                        pointA: geometry.pointA,
                        pointB: geometry.pointB,
                        pointC: geometry.pointC,
                        transitionMidpoint: Float(geometry.transitionMidpoint),
                        color: gradientPreviewColor,
                        settings: gradientSettings,
                        paintJitterAmount: gradientPaintJitterAmount,
                        paintContrastAmount: gradientPaintContrastAmount,
                        distortionAmount: gradientDistortionAmount,
                        selectionShape: snapshot.selectionShape,
                        alphaLockTexture: activeLayerAlphaLockTexture
                    )
                } else if let geometry = resolvedSectorGradientGeometry {
                    sectorGradientRenderer.encode(
                        into: descriptor,
                        commandBuffer: commandBuffer,
                        canvasSize: canvasSize,
                        center: geometry.center,
                        pathPoints: geometry.pathPoints,
                        maxRadius: geometry.maxRadius,
                        color: gradientPreviewColor,
                        settings: gradientSettings,
                        paintJitterAmount: gradientPaintJitterAmount,
                        paintContrastAmount: gradientPaintContrastAmount,
                        distortionAmount: gradientDistortionAmount,
                        maskQuality: .preview,
                        selectionShape: snapshot.selectionShape,
                        alphaLockTexture: activeLayerAlphaLockTexture
                    )
                }

                let upperLayers = Array(orderedVisibleLayers.drop { $0.surfaceID != activeLayerSurfaceID }.dropFirst())
                if !upperLayers.isEmpty {
                    descriptor.colorAttachments[0].loadAction = .load
                    descriptor.colorAttachments[0].storeAction = .store
                    guard encodeLayers(upperLayers) else { return }
                }
            } else {
                guard encodeLayers(orderedVisibleLayers) else { return }
            }
            hasReportedCompositionFailure = false

            // The transformed layer participates in the same masks, opacity and stacking as its committed pixels.


            if hasActivePreview || hasGradientPreview || hasPatternPlacementPreview {
                previewTimingFrameCounter &+= 1
                if previewTimingFrameCounter % 15 == 0 {
                    let previewEncodeDurationMs = Double(DispatchTime.now().uptimeNanoseconds - previewEncodeStart) / 1_000_000
                    if hasPatternPlacementPreview {
                        transformLogger.debug(
                            "[pattern-placement] previewEncodeMs=\(previewEncodeDurationMs, privacy: .public)"
                        )
                    } else if hasGradientPreview {
                        transformLogger.debug("[gradient] previewEncodeMs=\(previewEncodeDurationMs, privacy: .public) sessionTool=\(hasLinearGradientPreview ? "linear" : "sector", privacy: .public)")
                    } else {
                        transformLogger.debug(
                            "[preview] encodeMs=\(previewEncodeDurationMs, privacy: .public) mode=\(String(describing: self.transformPreviewSession?.mode), privacy: .public)"
                        )
                    }
                }
            } else {
                previewTimingFrameCounter = 0
            }
        } else if let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: descriptor) {
            encoder.endEncoding()
        }

        if isLuminosityPreviewEnabled, let labProcessor = labLuminosityPostProcessor {
            let drawableTexture = drawable.texture
            if cachedLuminosityTempTexture == nil
                || cachedLuminosityTempTexture!.width != drawableTexture.width
                || cachedLuminosityTempTexture!.height != drawableTexture.height
                || cachedLuminosityTempTexture!.pixelFormat != drawableTexture.pixelFormat {
                let tempDesc = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: drawableTexture.pixelFormat,
                    width: drawableTexture.width,
                    height: drawableTexture.height,
                    mipmapped: false
                )
                tempDesc.usage = [.shaderRead, .renderTarget]
                tempDesc.storageMode = .private
                cachedLuminosityTempTexture = metalContext.device.makeTexture(descriptor: tempDesc)
            }
            if let tempTexture = cachedLuminosityTempTexture,
               let blitEncoder = commandBuffer.makeBlitCommandEncoder() {
                blitEncoder.copy(from: drawableTexture, to: tempTexture)
                blitEncoder.endEncoding()

                let labPassDescriptor = MTLRenderPassDescriptor()
                labPassDescriptor.colorAttachments[0].texture = drawableTexture
                labPassDescriptor.colorAttachments[0].loadAction = .dontCare
                labPassDescriptor.colorAttachments[0].storeAction = .store
                labProcessor.encode(
                    sourceTexture: tempTexture,
                    into: labPassDescriptor,
                    commandBuffer: commandBuffer
                )
            }
        }

        if let proofProfile, !proofCreationFailed {
            do {
                if proofRenderer == nil { proofRenderer = try ColorProofRenderer(profile: proofProfile, metal: metalContext) }
                let proofPass = MTLRenderPassDescriptor()
                proofPass.colorAttachments[0].texture = drawable.texture
                proofPass.colorAttachments[0].loadAction = .dontCare
                proofPass.colorAttachments[0].storeAction = .store
                try proofRenderer?.encode(source: drawable.texture, into: proofPass, command: commandBuffer)
            } catch {
                proofCreationFailed = true
                onProofFailure()
                onRenderingFailure("校样未启用：\(error.localizedDescription)")
            }
        }
        let inputAt = (view as? StrokeCaptureMTKView)?.consumePresentationInputTime()
        if PerformanceAuditStore.shared.isRecordingEnabled {
            let submittedAt = CACurrentMediaTime()
            if let inputAt {
                PerformanceAuditStore.shared.recordDuration("Canvas.inputToSubmit", ms: (submittedAt - inputAt) * 1_000)
            }
            PerformanceAuditStore.shared.recordInt("Metal.allocatedBytes", value: metalContext.device.currentAllocatedSize)
            PerformanceAuditStore.shared.recordDuration("Canvas.frameCPU", ms: (submittedAt - frameHostStart) * 1_000)
            commandBuffer.addCompletedHandler { completed in
                guard completed.status == .completed else { return }
                PerformanceAuditStore.shared.recordDuration("Canvas.frameGPU", ms: (completed.gpuEndTime - completed.gpuStartTime) * 1_000)
            }
            drawable.addPresentedHandler { presented in
                let timestamp = presented.presentedTime
                guard timestamp > 0 else { return }
                PerformanceAuditStore.shared.recordDuration("Canvas.submitToPresented", ms: (timestamp - submittedAt) * 1_000)
                if let inputAt {
                    PerformanceAuditStore.shared.recordDuration("Canvas.inputToPresented", ms: (timestamp - inputAt) * 1_000)
                }
            }
        }
        commandBuffer.present(drawable)
        commandBuffer.commit()
        scheduleInteractiveBrushCommitDrain(hadLiveBrushWorkThisFrame: hadLiveBrushWorkThisFrame)
        if diagnosticsEnabled,
           let strokeView = view as? StrokeCaptureMTKView,
           strokeView.isBrushLikeStrokeActive {
            let drawFrameMs = Double(DispatchTime.now().uptimeNanoseconds - drawStartNs) / 1_000_000
            brushFeelLogger.debug("[brush-feel] drawFrameMs=\(drawFrameMs, privacy: .public)")
        }
    }

    private func scheduleInteractiveBrushCommitDrain(hadLiveBrushWorkThisFrame: Bool) {
        guard
            !hasScheduledInteractiveBrushCommitDrain,
            canDrainPendingBrushCommitsInteractively(hadLiveBrushWorkThisFrame)
        else {
            return
        }
        hasScheduledInteractiveBrushCommitDrain = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.hasScheduledInteractiveBrushCommitDrain = false
            self.onDrainPendingBrushCommitsInteractively(hadLiveBrushWorkThisFrame)
        }
    }

    func strokeCaptureViewDidBeginStroke(_ view: StrokeCaptureMTKView) {
        onStrokeBegan()
    }

    func strokeCaptureView(_ view: StrokeCaptureMTKView, didProduce samples: [CanvasStrokeSample]) {
        onStrokeInput(samples)
    }

    func strokeCaptureViewDidEndStroke(_ view: StrokeCaptureMTKView) {
        onStrokeEnded()
    }

    func strokeCaptureView(_ view: StrokeCaptureMTKView, didSampleColorAt point: CanvasPoint) {
        onEyedropperSample(point)
    }

    func strokeCaptureView(_ view: StrokeCaptureMTKView, didRequestBucketFillAt point: CanvasPoint) {
        onBucketFill(point)
    }

    func strokeCaptureView(
        _ view: StrokeCaptureMTKView,
        didClickCanvasAt point: CanvasPoint,
        modifiers: NSEvent.ModifierFlags,
        clickCount: Int
    ) {
        onCanvasClick(point, modifiers, clickCount)
    }

    func strokeCaptureView(_ view: StrokeCaptureMTKView, didHoverCanvasAt point: CanvasPoint) {
        onCanvasHover(point)
    }

    func strokeCaptureViewDidExitCanvas(_ view: StrokeCaptureMTKView) {
        onCanvasExited()
    }

    func strokeCaptureView(_ view: StrokeCaptureMTKView, didBeginStraightLineDragAt point: CanvasPoint) {
        onStraightLineDragBegan(point)
    }

    func strokeCaptureView(_ view: StrokeCaptureMTKView, didChangeStraightLineDragAlong points: [CanvasPoint]) {
        onStraightLineDragChanged(points)
    }

    func strokeCaptureView(_ view: StrokeCaptureMTKView, didEndStraightLineDragAt point: CanvasPoint) {
        onStraightLineDragEnded(point)
    }

    func strokeCaptureView(
        _ view: StrokeCaptureMTKView,
        didBeginGradientDragAt point: CanvasPoint,
        modifiers: NSEvent.ModifierFlags
    ) {
        onGradientDragBegan(point, modifiers)
    }

    func strokeCaptureView(
        _ view: StrokeCaptureMTKView,
        didChangeGradientDragAt point: CanvasPoint,
        modifiers: NSEvent.ModifierFlags
    ) {
        onGradientDragChanged(point, modifiers)
    }

    func strokeCaptureView(
        _ view: StrokeCaptureMTKView,
        didEndGradientDragAt point: CanvasPoint,
        modifiers: NSEvent.ModifierFlags
    ) {
        onGradientDragEnded(point, modifiers)
    }

    func strokeCaptureView(
        _ view: StrokeCaptureMTKView,
        didBeginPatternPlacementAt point: CanvasPoint,
        placeIntoNewLayer: Bool
    ) {
        onPatternPlacementBegan(point, placeIntoNewLayer)
    }

    func strokeCaptureView(_ view: StrokeCaptureMTKView, didChangePatternPlacementAt point: CanvasPoint) {
        onPatternPlacementChanged(point)
    }

    func strokeCaptureView(_ view: StrokeCaptureMTKView, didEndPatternPlacementAt point: CanvasPoint) {
        onPatternPlacementEnded(point)
    }

    func strokeCaptureViewDidRequestApplyPatternPlacement(_ view: StrokeCaptureMTKView) {
        onApplyPatternPlacement()
    }

    func strokeCaptureViewDidRequestEnterGradientEditing(_ view: StrokeCaptureMTKView) {
        onEnterGradientEditing()
    }

    func strokeCaptureView(_ view: StrokeCaptureMTKView, didBeginSelectionAt point: CanvasPoint, modifiers: NSEvent.ModifierFlags) {
        if RuntimeDiagnostics.selectionTraceLoggingEnabled {
            let message = "[coordinator.didBeginSelectionAt] point=(\(point.x),\(point.y)) modifiers=\(modifiers.rawValue)"
            selectionTraceLogger.debug("\(message, privacy: .public)")
            emitSelectionTraceHost(message)
        }
        onSelectionBegan(point, modifiers)
    }

    func strokeCaptureView(_ view: StrokeCaptureMTKView, didChangeSelectionAt point: CanvasPoint, modifiers: NSEvent.ModifierFlags) {
        if RuntimeDiagnostics.selectionTraceLoggingEnabled {
            let message = "[coordinator.didChangeSelectionAt] point=(\(point.x),\(point.y)) modifiers=\(modifiers.rawValue)"
            selectionTraceLogger.debug("\(message, privacy: .public)")
            emitSelectionTraceHost(message)
        }
        onSelectionChanged(point, modifiers)
    }

    func strokeCaptureView(_ view: StrokeCaptureMTKView, didChangeSelectionAlong points: [CanvasPoint], modifiers: NSEvent.ModifierFlags) {
        guard points.isEmpty == false else { return }
        if RuntimeDiagnostics.selectionTraceLoggingEnabled {
            let lastPoint = points[points.count - 1]
            let message = "[coordinator.didChangeSelectionAlong] count=\(points.count) finalPoint=(\(lastPoint.x),\(lastPoint.y)) modifiers=\(modifiers.rawValue)"
            selectionTraceLogger.debug("\(message, privacy: .public)")
            emitSelectionTraceHost(message)
        }
        onSelectionChangedBatch(points, modifiers)
    }

    func strokeCaptureView(_ view: StrokeCaptureMTKView, didEndSelectionAt point: CanvasPoint, modifiers: NSEvent.ModifierFlags) {
        if RuntimeDiagnostics.selectionTraceLoggingEnabled {
            let message = "[coordinator.didEndSelectionAt] point=(\(point.x),\(point.y)) modifiers=\(modifiers.rawValue)"
            selectionTraceLogger.debug("\(message, privacy: .public)")
            emitSelectionTraceHost(message)
        }
        onSelectionEnded(point, modifiers)
    }

    func strokeCaptureView(_ view: StrokeCaptureMTKView, selectionToolMouseDownAt point: CanvasPoint, modifiers: NSEvent.ModifierFlags) -> SelectionMouseDownAction {
        if RuntimeDiagnostics.selectionTraceLoggingEnabled {
            let message = "[coordinator.selectionMouseDown] point=(\(point.x),\(point.y)) modifiers=\(modifiers.rawValue)"
            selectionTraceLogger.debug("\(message, privacy: .public)")
            emitSelectionTraceHost(message)
        }
        return onSelectionMouseDown(point, modifiers)
    }

    func strokeCaptureView(_ view: StrokeCaptureMTKView, didPanBy deltaX: Double, deltaY: Double) {
        onViewportPan(deltaX, deltaY)
    }

    func strokeCaptureView(
        _ view: StrokeCaptureMTKView,
        didMagnifyBy multiplier: Double,
        anchoredAt point: CanvasPoint
    ) {
        onViewportZoom(multiplier, point)
    }

    func strokeCaptureView(_ view: StrokeCaptureMTKView, didRotateViewportBy deltaDegrees: Double) {
        let current = sceneSnapshot?.renderSnapshot.viewport.rotationDegrees ?? 0
        onCanvasRotationChanged(current + deltaDegrees)
    }

    func strokeCaptureView(_ view: StrokeCaptureMTKView, didMoveSelectionPreviewBy deltaX: Double, deltaY: Double) {
        onMoveSelectionPreview(deltaX, deltaY)
    }

    func strokeCaptureViewDidCommitSelectionMove(_ view: StrokeCaptureMTKView) {
        onCommitSelectionMove()
    }

    func strokeCaptureView(
        _ view: StrokeCaptureMTKView,
        didBeginTransformAt point: CanvasPoint,
        mode: FreeTransformInteractionMode,
        modifiers: NSEvent.ModifierFlags
    ) {
        if mode == .move, freeTransformToolMode == .standard {
            isLiveTransformDragging = true
            liveTransformMode = mode
            liveTransformDragStartPoint = point
            liveTransformStartPreview = transformPreview
            liveTransformPreview = transformPreview
            liveMoveLogCount = 0
            transformLogger.debug("[transform] liveMoveUsesCoordinatorPreview=true")
        } else {
            clearLiveTransformState()
        }
        onTransformBegan(point, mode, modifiers)
    }

    func strokeCaptureView(
        _ view: StrokeCaptureMTKView,
        didChangeTransformAt point: CanvasPoint,
        modifiers: NSEvent.ModifierFlags
    ) {
        if isLiveTransformDragging,
           liveTransformMode == .move,
           let dragStart = liveTransformDragStartPoint {
            let nextPreview = freeTransformTranslatedPreview(
                dragStartPoint: dragStart,
                currentPoint: point,
                startPreview: liveTransformStartPreview
            )
            liveTransformPreview = nextPreview
            if liveMoveLogCount < 10 {
                transformLogger.debug(
                    "[transform] moveTranslation x=\(nextPreview.translation.x, privacy: .public) y=\(nextPreview.translation.y, privacy: .public)"
                )
                liveMoveLogCount += 1
            }
            view.setNeedsDisplay(view.bounds)
            return
        }
        onTransformChanged(point, modifiers)
    }

    func strokeCaptureView(
        _ view: StrokeCaptureMTKView,
        didEndTransformAt point: CanvasPoint,
        modifiers: NSEvent.ModifierFlags
    ) {
        if isLiveTransformDragging, liveTransformMode == .move {
            onTransformChanged(point, modifiers)
            clearLiveTransformState()
            view.setNeedsDisplay(view.bounds)
        }
        onTransformEnded(point, modifiers)
    }

    func strokeCaptureView(_ view: StrokeCaptureMTKView, didRotateCanvasTo angleDegrees: Double) {
        onCanvasRotationChanged(angleDegrees)
    }

    func strokeCaptureView(_ view: StrokeCaptureMTKView, didChangePanMode isActive: Bool) {
        onPanModeChanged(isActive)
    }

    func strokeCaptureView(_ view: StrokeCaptureMTKView, didRequestToolShortcutKey key: String, modifiers: NSEvent.ModifierFlags) {
        onToolShortcut(key, modifiers)
    }

    func strokeCaptureViewDidRequestCanvasToolCancel(_ view: StrokeCaptureMTKView) {
        onCancelCanvasTool()
    }

    func strokeCaptureViewDidRequestApplyGradientSession(_ view: StrokeCaptureMTKView) {
        onApplyGradientSession()
    }

    func strokeCaptureViewDidRequestClearSelection(_ view: StrokeCaptureMTKView) {
        onClearSelection()
    }

    func strokeCaptureViewDidRequestApplyTransform(_ view: StrokeCaptureMTKView) {
        onApplyTransform()
    }

    func strokeCaptureViewDidRequestCancelTransform(_ view: StrokeCaptureMTKView) {
        freeTransformDragOffset = .init(x: 0, y: 0)
        freeTransformDragBase = .init(x: 0, y: 0)
        clearLiveTransformState()
        onCancelTransform()
    }

    func strokeCaptureViewDidSyncTransformOffset(_ view: StrokeCaptureMTKView) {
        // freeTransform 已改为由 ViewModel 维护完整仿射状态，这里不再回灌旧的 offset-only 值。
    }

    func strokeCaptureView(_ view: StrokeCaptureMTKView, didRequestBrushSizeAdjustment delta: Float) {
        onAdjustBrushSize(delta)
    }
}

@MainActor
extension MetalCanvasCoordinator: TransformPreviewDelegate {
    func freeTransformInteractionMode(for point: CanvasPoint, in view: StrokeCaptureMTKView) -> FreeTransformInteractionMode {
        let handleMetrics = freeTransformHandleMetrics(
            canvasExtent: Double(view.canvasSize.width),
            displayExtent: Double(view.bounds.width)
        )
        if freeTransformToolMode == .mesh {
            return meshWarpInteractionMode(
                point: point,
                grid: meshWarpGrid,
                handleRadius: handleMetrics.hitRadius
            )
        }
        let selectionBounds = sceneSnapshot?.selectionShape?.bounds
        if currentPreparedTransformSignature()?.mode == .wholeLayer {
            let canScaleRotate = selectionBounds != nil
            if lastLoggedWholeLayerCanScaleRotate != canScaleRotate {
                lastLoggedWholeLayerCanScaleRotate = canScaleRotate
                transformLogger.debug("[transform] wholeLayerCanScaleRotate=\(canScaleRotate, privacy: .public)")
            }
            let usesInteractionBounds = selectionBounds != nil
            if lastLoggedWholeLayerUsesInteractionBoundsForHitTesting != usesInteractionBounds {
                lastLoggedWholeLayerUsesInteractionBoundsForHitTesting = usesInteractionBounds
                transformLogger.debug(
                    "[transform] wholeLayerUsesInteractionBoundsForHitTesting=\(usesInteractionBounds, privacy: .public)"
                )
            }
        }

        return ArtFlex.freeTransformInteractionMode(
            point: point,
            bounds: selectionBounds,
            preview: transformPreview,
            handleRadius: handleMetrics.hitRadius,
            rotationHandleDistance: handleMetrics.rotationHandleDistance
        )
    }

    func strokeCaptureView(_ view: StrokeCaptureMTKView, shouldBeginTransformAt point: CanvasPoint) -> Bool {
        if transformPreviewSession != nil {
            transformPreviewStartPoint = point
            transformLogger.debug("[transform] dragStartUsesPreparedSession=true")
            return true
        }

        if let prepared = preparedTransformSession,
           preparedTransformSignature == currentPreparedTransformSignature() {
            transformPreviewSession = prepared
            transformPreviewStartPoint = point
            transformLogger.debug("[transform] dragStartUsesPreparedSession=true")
            return true
        }

        let signature = currentPreparedTransformSignature()
        if preparedTransformSignature != signature {
            preparedTransformSession = nil
            preparedTransformSignature = nil
        }
        if freeTransformCanStartImmediately(
            signature: signature,
            hasPreparedSession: preparedTransformSession != nil
        ) {
            transformPreviewStartPoint = point
            transformLogger.debug("[transform] dragStartUsesPreparedSession=false")
            return true
        }
        updatePreparedTransformSessionIfNeeded()
        transformLogger.debug("[transform] dragStartUsesPreparedSession=false")
        return false
    }

    func strokeCaptureView(_ view: StrokeCaptureMTKView, didUpdateTransformPreviewTo point: CanvasPoint) {
        guard transformPreviewStartPoint != nil else { return }
        if transformPreviewSession == nil, let prepared = preparedTransformSession {
            transformPreviewSession = prepared
        }
    }

    func strokeCaptureViewDidCancelTransformPreview(_ view: StrokeCaptureMTKView) {
        transformPreviewStartPoint = nil
        view.setNeedsDisplay(view.bounds)
    }

    func strokeCaptureViewSetFallbackStartPoint(_ view: StrokeCaptureMTKView, point: CanvasPoint) {
        transformPreviewStartPoint = point
    }

    func updatePreparedTransformSessionIfNeeded() {
        if !isTransformingSelection {
            transformPreviewSession = nil
            transformPreviewStartPoint = nil
            transformPreviewDragBaseOffset = .init(x: 0, y: 0)
        }

        guard activeTool == .freeTransform else {
            transformPreviewSession = nil
            transformPreviewStartPoint = nil
            transformPreviewDragBaseOffset = .init(x: 0, y: 0)
            preparedTransformSession = nil
            preparedTransformSignature = nil
            isPrepBuildingSession = false
            didLogNoRebuildDuringActiveMove = false
            lastIdlePreparedAvailability = nil
            return
        }

        if freeTransformShouldSkipSessionRebuild(
            isTransformingSelection: isTransformingSelection,
            isFreeTransformDragging: isFreeTransformDragging,
            activeInteractionMode: activeFreeTransformInteractionMode
        ) {
            if !didLogNoRebuildDuringActiveMove {
                transformLogger.debug("[transform] rebuiltSessionDuringActiveMove=false")
                didLogNoRebuildDuringActiveMove = true
            }
            return
        }
        didLogNoRebuildDuringActiveMove = false

        guard
            let snapshot = sceneSnapshot,
            let activeLayerSurfaceID = snapshot.activeLayerSurfaceID,
            let sourceTexture = layerSurfaceStore.readTexture(for: activeLayerSurfaceID)
        else {
            transformPreviewSession = nil
            preparedTransformSession = nil
            preparedTransformSignature = nil
            isPrepBuildingSession = false
            logIdlePreparedAvailability(false)
            return
        }

        guard let signature = currentPreparedTransformSignature() else {
            transformPreviewSession = nil
            preparedTransformSession = nil
            preparedTransformSignature = nil
            isPrepBuildingSession = false
            logIdlePreparedAvailability(false)
            return
        }

        if transformPreviewSession?.preparedSignature != signature {
            transformPreviewSession = nil
        }

        if transformPreviewSession?.preparedSignature == signature {
            preparedTransformSession = transformPreviewSession
            preparedTransformSignature = signature
            logIdlePreparedAvailability(true)
            return
        }
        if preparedTransformSignature == signature, preparedTransformSession != nil {
            logIdlePreparedAvailability(true)
            return
        }
        if isPrepBuildingSession { return }

        isPrepBuildingSession = true
        let selectionShape = transformSelectionShape
        let canvasSize = snapshot.renderSnapshot.document.canvasSize
        let buildStart = DispatchTime.now().uptimeNanoseconds

        transformPreviewBuilder.makeSession(
            activeLayerSurfaceID: activeLayerSurfaceID,
            sourceTexture: sourceTexture,
            canvasSize: canvasSize,
            selectionShape: selectionShape,
            interactionBounds: snapshot.selectionShape?.bounds,
            selectionRevision: snapshot.selectionRevision,
            canvasContentRevision: snapshot.renderSnapshot.canvasContentRevision,
            metal: metalContext
        ) { [weak self] session in
            guard let self else { return }
            let buildDurationMs = Double(DispatchTime.now().uptimeNanoseconds - buildStart) / 1_000_000
            self.transformLogger.debug(
                "[session] buildMs=\(buildDurationMs, privacy: .public) success=\(session != nil, privacy: .public)"
            )
            guard self.activeTool == .freeTransform else {
                self.isPrepBuildingSession = false
                self.logIdlePreparedAvailability(self.preparedTransformSession != nil)
                return
            }
            self.isPrepBuildingSession = false
            let latestSignature = self.currentPreparedTransformSignature()
            guard session?.preparedSignature == latestSignature || session == nil else {
                self.logIdlePreparedAvailability(self.preparedTransformSession != nil)
                return
            }
            self.preparedTransformSession = session
            self.preparedTransformSignature = session?.preparedSignature
            if self.isTransformingSelection, self.transformPreviewSession == nil {
                self.transformPreviewSession = session
            }
            self.logIdlePreparedAvailability(session != nil)
        }
    }

    private func currentPreparedTransformSignature() -> TransformPreviewPreparedSignature? {
        guard
            let snapshot = sceneSnapshot,
            let activeLayerSurfaceID = snapshot.activeLayerSurfaceID,
            let plan = currentTransformPreviewPlan()
        else {
            return nil
        }

        return TransformPreviewPreparedSignature(
            activeLayerSurfaceID: activeLayerSurfaceID,
            mode: plan.mode,
            canvasContentRevision: snapshot.renderSnapshot.canvasContentRevision,
            selectionRevision: snapshot.selectionRevision,
            operationBounds: plan.operationBounds
        )
    }

    private func currentTransformPreviewPlan() -> TransformPreviewPlan? {
        guard let snapshot = sceneSnapshot else {
            return nil
        }
        return TransformPreviewSessionBuilder.plan(
            canvasSize: snapshot.renderSnapshot.document.canvasSize,
            selectionShape: transformSelectionShape,
            interactionBounds: snapshot.selectionShape?.bounds
        )
    }

    private func clearLiveTransformState() {
        isLiveTransformDragging = false
        liveTransformMode = nil
        liveTransformDragStartPoint = nil
        liveTransformStartPreview = .identity
        liveTransformPreview = nil
        liveMoveLogCount = 0
    }

    private func logIdlePreparedAvailability(_ available: Bool) {
        guard !isTransformingSelection else { return }
        guard lastIdlePreparedAvailability != available else { return }
        lastIdlePreparedAvailability = available
        transformLogger.debug("[transform] idlePreparedAvailable=\(available, privacy: .public)")
    }

}
