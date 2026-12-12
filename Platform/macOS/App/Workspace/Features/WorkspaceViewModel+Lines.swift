import AppKit

extension WorkspaceViewModel {
    var straightLineState: StraightLineInteractionState {
        get { editingSessions.straightLineState }
        set { editingSessions.straightLineState = newValue }
    }

    func updateStraightLineHover(to point: CanvasPoint) {
        guard workspace.toolSession.activeTool == .straightLine else { return }
        guard straightLineState.phase == .drawingLine else { return }
        _ = updateStraightLineState(along: [point])
    }

    func beginStraightLineDrag(
        at point: CanvasPoint,
        paintVariationSeed seedOverride: UInt32? = nil,
        initialBrushSize brushSizeOverride: Float? = nil,
        thicknessAdjustmentDeadZone deadZoneOverride: Double? = nil
    ) {
        guard workspace.toolSession.activeTool == .straightLine else { return }
        ideationBranchActivityHandler?()

        if straightLineState.phase == .pending,
           !commitPendingStraightLine() {
            return
        }

        let paintVariationSeed = seedOverride ?? makePaintVariationSeed()
        let brushSize = min(max(brushSizeOverride ?? workspace.toolSession.brush.size, 1), 1_000)
        let thicknessAdjustmentDeadZone = max(
            deadZoneOverride ?? straightLineDefaultThicknessDeadZoneScreenDistance,
            1
        )
        if brushSizeOverride != nil {
            setBrushSize(brushSize)
        }
        straightLineState.begin(
            at: point,
            brushSize: brushSize,
            paintVariationSeed: paintVariationSeed,
            thicknessAdjustmentDeadZone: thicknessAdjustmentDeadZone
        )
        relayIdeationOperation(.beginStraightLineDrag(
            point: point,
            brushSize: brushSize,
            paintVariationSeed: paintVariationSeed,
            thicknessAdjustmentDeadZone: thicknessAdjustmentDeadZone
        ))
        showStatus(.init(kind: .info, message: "拖动确定直线；末端垂直拖过约 50 px 可调整粗细"))
    }

    func updateStraightLineDrag(along points: [CanvasPoint]) {
        guard workspace.toolSession.activeTool == .straightLine, !points.isEmpty else { return }
        ideationBranchActivityHandler?()
        if let adjustedBrushSize = updateStraightLineState(along: points) {
            setBrushSize(adjustedBrushSize)
        }
        relayIdeationOperation(.updateStraightLineDrag(points))
    }

    func endStraightLineDrag(at point: CanvasPoint) {
        guard workspace.toolSession.activeTool == .straightLine else { return }
        ideationBranchActivityHandler?()
        if let adjustedBrushSize = updateStraightLineState(along: [point]) {
            setBrushSize(adjustedBrushSize)
        }

        var state = straightLineState
        let didFinish = state.finishDrag(at: point)
        straightLineState = state
        relayIdeationOperation(.endStraightLineDrag(point))

        if didFinish {
            showStatus(.init(
                kind: .info,
                message: "直线待应用：离开画布自动确认，Enter 立即确认，Esc 取消"
            ))
        } else {
            showStatus(.init(kind: .info, message: "直线长度太短"))
        }
    }

    @discardableResult
    func commitPendingStraightLine() -> Bool {
        guard straightLineState.phase == .pending,
              let pointA = straightLineState.pointA,
              let pointB = straightLineState.pointB else {
            return false
        }

        let pendingState = straightLineState
        straightLineState = .init()
        let didApply = applyStraightLine(
            pointA: pointA,
            pointB: pointB,
            paintVariationSeed: pendingState.paintVariationSeed
        )
        if didApply {
            relayIdeationOperation(.commitStraightLine)
        } else {
            straightLineState = pendingState
        }
        return didApply
    }

    func cancelStraightLineInteraction() {
        guard workspace.toolSession.activeTool == .straightLine else { return }
        guard straightLineState.phase != .idle else { return }
        straightLineState = .init()
        relayIdeationOperation(.cancelStraightLine)
        showStatus(.init(kind: .info, message: "已取消直线"))
    }

    func handleCanvasPointerExit() {
        guard workspace.toolSession.activeTool == .straightLine,
              straightLineState.phase == .pending else {
            return
        }
        _ = commitPendingStraightLine()
    }

    func handleStraightLineClick(at point: CanvasPoint, paintVariationSeed: UInt32? = nil) {
        guard workspace.toolSession.activeTool == .straightLine else { return }

        switch straightLineState.phase {
        case .idle, .pending:
            beginStraightLineDrag(at: point, paintVariationSeed: paintVariationSeed)
        case .drawingLine, .adjustingThickness:
            updateStraightLineDrag(along: [point])
            endStraightLineDrag(at: point)
            _ = commitPendingStraightLine()
        }
    }

    @discardableResult
    private func updateStraightLineState(along points: [CanvasPoint]) -> Float? {
        guard !points.isEmpty else { return nil }
        var state = straightLineState
        var adjustedBrushSize: Float?
        for point in points {
            if let size = state.updateDrag(to: point) {
                adjustedBrushSize = size
            }
        }
        straightLineState = state
        return adjustedBrushSize
    }

    func updateSectorGradientHover(to point: CanvasPoint) {
        guard workspace.toolSession.activeTool == .sectorGradient else { return }
        mutateSectorGradientState { state in
            state.hoverPoint = point
        }
    }

    func cancelSectorGradientInteraction() {
        guard workspace.toolSession.activeTool == .sectorGradient else { return }
        guard sectorGradientState.phase != .idle else { return }
        gradientSession.cancel()
        relayIdeationOperation(.cancelGradientSession)
        showStatus(.init(kind: .info, message: "已取消扇形渐变"))
    }

    func handleCanvasToolClick(
        at point: CanvasPoint,
        modifiers: NSEvent.ModifierFlags = [],
        clickCount: Int = 1,
        paintVariationSeed seedOverride: UInt32? = nil
    ) {
        ideationBranchActivityHandler?()
        let paintVariationSeed = seedOverride ?? makePaintVariationSeed()
        switch workspace.toolSession.activeTool {
        case .straightLine:
            handleStraightLineClick(at: point, paintVariationSeed: paintVariationSeed)
            return
        case .polygonSelection:
            handlePolygonSelectionClick(at: point, modifiers: modifiers, clickCount: clickCount)
        case .smartSelection:
            requestMagicWandSelection(at: point, modifiers: modifiers)
        default:
            break
        }
        relayIdeationOperation(.handleCanvasToolClick(
            point: point,
            modifiers: .init(flags: modifiers),
            clickCount: clickCount,
            paintVariationSeed: paintVariationSeed
        ))
    }
}
