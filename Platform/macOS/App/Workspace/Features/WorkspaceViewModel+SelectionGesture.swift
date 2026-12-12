import AppKit
import os
@preconcurrency import Metal

extension WorkspaceViewModel {
    var activeLassoBounds: CanvasRect? {
        get { editingSessions.activeLassoBounds }
        set { editingSessions.activeLassoBounds = newValue }
    }

    var activeLassoPreviewPoints: [CanvasPoint] {
        get { editingSessions.activeLassoPreviewPoints }
        set { editingSessions.activeLassoPreviewPoints = newValue }
    }

    var activeLassoRawPoints: [CanvasPoint] {
        get { editingSessions.activeLassoRawPoints }
        set { editingSessions.activeLassoRawPoints = newValue }
    }

    var polygonSelectionState: PolygonSelectionInteractionState {
        get { editingSessions.polygonSelectionState }
        set { editingSessions.polygonSelectionState = newValue }
    }

    func beginSelection(kind: SelectionShapeKind, at start: CanvasPoint, modifiers: NSEvent.ModifierFlags = []) {
        guard !isWorkflowAdjustmentActive else { return }
        ideationBranchActivityHandler?()
        let combineMode = SelectionGestureGeometry.selectionCombineMode(for: kind, preferred: preferredSelectionCombineMode, modifiers: .init(flags: modifiers))
        if RuntimeDiagnostics.selectionTraceLoggingEnabled, kind == .lasso {
            let message = "[beginSelection] kind=lasso start=(\(start.x),\(start.y)) combine=\(combineMode.rawValue)"
            selectionTraceLogger.debug("\(message, privacy: .public)")
            appendSelectionTrace(message)
        }
        if kind == .lasso {
            activeLassoRawPoints = [start]
            activeLassoPreviewPoints = [start]
            activeLassoBounds = CanvasRect(origin: start, size: .init(x: 0, y: 0))
            lassoSamplingDebugPoints = [start]
            lastLassoOverlayRefreshUptime = 0
            samePathCommittedDebugShape = nil
            samePathPreviewDebugShape = nil
        } else {
            activeLassoRawPoints = []
            activeLassoPreviewPoints = []
            activeLassoBounds = nil
            lassoSamplingDebugPoints = []
            lastLassoOverlayRefreshUptime = 0
            samePathCommittedDebugShape = nil
            samePathPreviewDebugShape = nil
        }
        bootstrap.workspaceStore.updateSelection { selection in
            selection.anchorPoint = start
            selection.activeKind = kind
            selection.activeCombineMode = combineMode
            selection.inProgressShape = SelectionGestureGeometry.selectionPreviewShape(
                kind: kind,
                start: start,
                currentPoint: start,
                existingPoints: nil,
                modifiers: .init(flags: modifiers),
                combineMode: combineMode
            )
        }
        refreshSelectionOverlayOnly()
        relayIdeationOperation(.beginSelection(kind: kind, start: start, modifiers: .init(flags: modifiers)))
    }

    func updatePolygonSelectionHover(to point: CanvasPoint) {
        guard workspace.toolSession.activeTool == .polygonSelection else { return }
        guard polygonSelectionState.phase == .building else { return }
        polygonSelectionState.hoverPoint = point
    }

    func cancelPolygonSelectionInteraction() {
        guard workspace.toolSession.activeTool == .polygonSelection else { return }
        guard polygonSelectionState.phase != .idle else { return }
        polygonSelectionState = .init()
        showStatus(.init(kind: .info, message: "已取消多边形选区"))
    }

    func handlePolygonSelectionClick(
        at point: CanvasPoint,
        modifiers: NSEvent.ModifierFlags,
        clickCount: Int
    ) {
        guard workspace.toolSession.activeTool == .polygonSelection else { return }

        switch polygonSelectionState.phase {
        case .idle:
            let combineMode = SelectionGestureGeometry.selectionCombineMode(for: .lasso, preferred: preferredSelectionCombineMode, modifiers: .init(flags: modifiers))
            if combineMode == .replace {
                bootstrap.workspaceStore.updateSelection { selection in
                    selection.committedShape = nil
                    selection.inProgressShape = nil
                    selection.anchorPoint = nil
                    selection.activeKind = nil
                    selection.activeCombineMode = .replace
                }
                refreshLightweight()
            }
            polygonSelectionState.phase = .building
            polygonSelectionState.vertices = [point]
            polygonSelectionState.hoverPoint = point
            polygonSelectionState.combineMode = combineMode
            showStatus(.init(kind: .info, message: "已设置起点，继续点击添加拐点；点回起点或双击可闭合"))
        case .building:
            let normalizedPoint = point
            let vertices = polygonSelectionState.vertices
            guard let first = vertices.first else {
                polygonSelectionState = .init()
                return
            }

            let closesToFirst = vertices.count >= 3 && SelectionGestureGeometry.distanceBetween(first, normalizedPoint) <= 12
            if closesToFirst {
                commitPolygonSelection(points: vertices + [first], combineMode: polygonSelectionState.combineMode)
                return
            }

            if clickCount >= 2, vertices.count >= 2 {
                var finalPoints = vertices
                if SelectionGestureGeometry.distanceBetween(vertices.last ?? normalizedPoint, normalizedPoint) > 0.05 {
                    finalPoints.append(normalizedPoint)
                }
                commitPolygonSelection(points: finalPoints, combineMode: polygonSelectionState.combineMode)
                return
            }

            guard SelectionGestureGeometry.distanceBetween(vertices.last ?? normalizedPoint, normalizedPoint) > 0.05 else {
                return
            }
            polygonSelectionState.vertices.append(normalizedPoint)
            polygonSelectionState.hoverPoint = normalizedPoint
            let actionName: String = switch polygonSelectionState.combineMode {
            case .replace: "新建"
            case .add: "增选"
            case .subtract: "减选"
            case .intersect: "相交"
            }
            showStatus(.init(kind: .info, message: "已添加顶点，继续点击或双击闭合（当前：\(actionName)）"))
        }
    }

    private func commitPolygonSelection(points: [CanvasPoint], combineMode: SelectionCombineMode) {
        let canvasSize = workspace.document.canvasSize
        var clampedPoints = points.map {
            CanvasPoint(
                x: min(max($0.x, 0), Double(canvasSize.width)),
                y: min(max($0.y, 0), Double(canvasSize.height))
            )
        }
        if let first = clampedPoints.first, let last = clampedPoints.last, SelectionGestureGeometry.distanceBetween(first, last) > 0.05 {
            clampedPoints.append(first)
        }
        guard clampedPoints.count >= 3 else {
            polygonSelectionState = .init()
            showStatus(.init(kind: .info, message: "多边形至少需要 3 个点"))
            return
        }

        let preferredShape = SelectionShape(
            kind: .lasso,
            bounds: CanvasRect.bounding(points: clampedPoints),
            pathPoints: clampedPoints
        )
        let input = SelectionInputShape(
            polygonShapes: [[clampedPoints.map { CGPoint(x: $0.x, y: $0.y) }]],
            preferredDisplayShape: preferredShape
        )
        let previousCommittedShape = workspace.selection.committedShape?.clamped(to: canvasSize)
        let nextCommittedShape = SelectionInputShape.commit(
            input: input,
            canvasSize: canvasSize,
            mode: combineMode,
            baseShape: previousCommittedShape
        )

        if nextCommittedShape != previousCommittedShape,
           !checkpointSelectionChangeIfPossible(previousCommittedShape: previousCommittedShape) {
            polygonSelectionState = .init()
            return
        }

        bootstrap.workspaceStore.updateSelection { selection in
            selection.committedShape = nextCommittedShape
            selection.inProgressShape = nil
            selection.anchorPoint = nil
            selection.activeKind = nil
            selection.activeCombineMode = .replace
        }
        polygonSelectionState = .init()
        refresh()

        if nextCommittedShape == nil {
            showStatus(.init(kind: .info, message: "选区为空"))
        } else {
            let actionName: String = switch combineMode {
            case .replace: "已创建多边形选区"
            case .add: "已增选多边形区域"
            case .subtract: "已减选多边形区域"
            case .intersect: "已保留多边形交集"
            }
            showStatus(.init(kind: .success, message: actionName))
        }
    }

    func undoLastPolygonSelectionPoint() {
        guard workspace.toolSession.activeTool == .polygonSelection else { return }
        guard polygonSelectionState.phase == .building else { return }

        if !polygonSelectionState.vertices.isEmpty {
            polygonSelectionState.vertices.removeLast()
        }

        if polygonSelectionState.vertices.isEmpty {
            polygonSelectionState = .init()
            showStatus(.init(kind: .info, message: "已取消多边形选区"))
            return
        }

        polygonSelectionState.hoverPoint = polygonSelectionState.vertices.last
        showStatus(.init(kind: .info, message: "已撤回上一个顶点"))
    }

    func updateSelection(to point: CanvasPoint, modifiers: NSEvent.ModifierFlags = []) {
        guard !isWorkflowAdjustmentActive else { return }
        ideationBranchActivityHandler?()
        let storeSelection = bootstrap.workspaceStore.state.selection
        let currentStart = storeSelection.anchorPoint ?? point
        let currentKind = storeSelection.activeKind ?? .rectangle
        if workspace.toolSession.activeTool == .textureFill {
            updateTextureFillGesture(to: point)
            relayIdeationOperation(.updateSelection(point: point, modifiers: .init(flags: modifiers)))
            return
        }
        var nextPreviewShape: SelectionShape?
        bootstrap.workspaceStore.updateSelection { selection in
            if currentKind == .lasso {
                if activeLassoRawPoints.isEmpty {
                    activeLassoRawPoints = [currentStart]
                    activeLassoPreviewPoints = [currentStart]
                    activeLassoBounds = CanvasRect(origin: currentStart, size: .init(x: 0, y: 0))
                }
                if activeLassoRawPoints.last != point {
                    activeLassoRawPoints.append(point)
                    activeLassoBounds = SelectionGestureGeometry.expandedBounds(activeLassoBounds, including: point)
                    appendActiveLassoPreviewPointIfNeeded(point)
                }
                // lassoSamplingDebugPoints 只在 debug overlay 开启时才需要每帧更新
                // 否则每帧把整个点数组赋给 @Published 属性会触发额外重绘
                // showsSelectionDebugOverlay は CanvasContainerView のデバッグフラグ
                // 通常は false なのでここでは更新しない（毎フレームの @Published 通知を避ける）
                if false {
                    lassoSamplingDebugPoints = activeLassoRawPoints
                }
                #if DEBUG
                if RuntimeDiagnostics.selectionTraceLoggingEnabled,
                   activeLassoRawPoints.count == 2 || activeLassoRawPoints.count % 24 == 0 {
                    let firstPoint = activeLassoRawPoints.first ?? point
                    let lastPoint = activeLassoRawPoints.last ?? point
                    let bounds = activeLassoBounds ?? CanvasRect.bounding(points: activeLassoRawPoints)
                    let message = "[updateSelection] rawPointCount=\(self.activeLassoRawPoints.count) firstRaw=(\(firstPoint.x),\(firstPoint.y)) lastRaw=(\(lastPoint.x),\(lastPoint.y)) current=(\(point.x),\(point.y)) boundsOrigin=(\(bounds.origin.x),\(bounds.origin.y)) boundsSize=(\(bounds.size.x),\(bounds.size.y))"
                    selectionTraceLogger.debug("\(message, privacy: .public)")
                    appendSelectionTrace(message)
                }
                #endif
            }
            let previewShape = SelectionGestureGeometry.selectionPreviewShape(
                kind: currentKind,
                start: currentStart,
                currentPoint: point,
                existingPoints: currentKind == .lasso
                    ? activeLassoPreviewPath(endingAt: point)
                    : selection.inProgressShape?.pathPoints,
                modifiers: .init(flags: modifiers),
                combineMode: selection.activeCombineMode,
                precomputedBounds: currentKind == .lasso ? activeLassoBounds : nil
            )
            selection.inProgressShape = previewShape
            nextPreviewShape = previewShape
        }
        if RuntimeDiagnostics.selectionTraceLoggingEnabled, currentKind == .lasso {
            samePathPreviewDebugShape = nextPreviewShape
        }
        if currentKind == .lasso {
            refreshLiveLassoOverlayIfNeeded()
        } else {
            refreshSelectionOverlayOnly()
        }
        relayIdeationOperation(.updateSelection(point: point, modifiers: .init(flags: modifiers)))
    }

    func updateSelection(to points: [CanvasPoint], modifiers: NSEvent.ModifierFlags = []) {
        guard !isWorkflowAdjustmentActive else { return }
        guard points.isEmpty == false else { return }
        if workspace.toolSession.activeTool == .textureFill {
            updateTextureFillGesture(to: points)
            for point in points {
                relayIdeationOperation(.updateSelection(point: point, modifiers: .init(flags: modifiers)))
            }
            return
        }

        let storeSelection = bootstrap.workspaceStore.state.selection
        let currentKind = storeSelection.activeKind ?? .rectangle
        guard currentKind == .lasso else {
            updateSelection(to: points[points.count - 1], modifiers: modifiers)
            return
        }

        ideationBranchActivityHandler?()
        let currentStart = storeSelection.anchorPoint ?? points[0]
        if activeLassoRawPoints.isEmpty {
            activeLassoRawPoints = [currentStart]
            activeLassoPreviewPoints = [currentStart]
            activeLassoBounds = CanvasRect(origin: currentStart, size: .init(x: 0, y: 0))
        }
        for point in points where activeLassoRawPoints.last != point {
            activeLassoRawPoints.append(point)
            activeLassoBounds = SelectionGestureGeometry.expandedBounds(activeLassoBounds, including: point)
            appendActiveLassoPreviewPointIfNeeded(point)
        }
        guard let currentPoint = activeLassoRawPoints.last else { return }
        var nextPreviewShape: SelectionShape?
        bootstrap.workspaceStore.updateSelection { selection in
            let previewShape = SelectionGestureGeometry.selectionPreviewShape(
                kind: .lasso,
                start: currentStart,
                currentPoint: currentPoint,
                existingPoints: activeLassoPreviewPath(endingAt: currentPoint),
                modifiers: .init(flags: modifiers),
                combineMode: selection.activeCombineMode,
                precomputedBounds: activeLassoBounds
            )
            selection.inProgressShape = previewShape
            nextPreviewShape = previewShape
        }
        if RuntimeDiagnostics.selectionTraceLoggingEnabled {
            samePathPreviewDebugShape = nextPreviewShape
        }
        refreshLiveLassoOverlayIfNeeded()
        for point in points {
            relayIdeationOperation(.updateSelection(point: point, modifiers: .init(flags: modifiers)))
        }
    }

    private func appendActiveLassoPreviewPointIfNeeded(_ point: CanvasPoint) {
        let displayScale = currentCanvasViewportTransform?.actualDisplayScale ?? 1
        // The authoritative path retains every sample. Four display pixels are
        // sufficient for the live outline and keep redraw cost bounded.
        let minimumCanvasDistance = max(4 / max(displayScale, 0.000_001), 1)
        guard let lastPoint = activeLassoPreviewPoints.last else {
            activeLassoPreviewPoints = [point]
            return
        }
        if SelectionGestureGeometry.distanceBetween(lastPoint, point) >= minimumCanvasDistance {
            activeLassoPreviewPoints.append(point)
        }
    }

    private func refreshLiveLassoOverlayIfNeeded() {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastLassoOverlayRefreshUptime >= (1.0 / 60.0) else { return }
        lastLassoOverlayRefreshUptime = now
        refreshSelectionOverlayOnly()
    }

    private func activeLassoPreviewPath(endingAt point: CanvasPoint) -> [CanvasPoint] {
        guard activeLassoPreviewPoints.last != point else {
            return activeLassoPreviewPoints
        }
        var previewPoints = activeLassoPreviewPoints
        previewPoints.append(point)
        return previewPoints
    }
}
