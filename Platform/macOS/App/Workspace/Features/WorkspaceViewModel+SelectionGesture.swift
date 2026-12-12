import AppKit
import os
@preconcurrency import Metal

extension WorkspaceViewModel {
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
        editingSessions.lasso = LassoSamples()
        if kind == .lasso { editingSessions.lasso.begin(at: start) }
        lassoSamplingDebugPoints = kind == .lasso ? [start] : []
        lastLassoOverlayRefreshUptime = 0
        samePathCommittedDebugShape = nil
        samePathPreviewDebugShape = nil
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
                editingSessions.lasso.append(CollectionOfOne(point), start: currentStart,
                    displayScale: currentCanvasViewportTransform?.actualDisplayScale ?? 1)
                #if DEBUG
                if RuntimeDiagnostics.selectionTraceLoggingEnabled,
                   editingSessions.lasso.raw.count == 2 || editingSessions.lasso.raw.count % 24 == 0 {
                    let firstPoint = editingSessions.lasso.raw.first ?? point
                    let lastPoint = editingSessions.lasso.raw.last ?? point
                    let bounds = editingSessions.lasso.bounds ?? CanvasRect.bounding(points: editingSessions.lasso.raw)
                    let message = "[updateSelection] rawPointCount=\(self.editingSessions.lasso.raw.count) firstRaw=(\(firstPoint.x),\(firstPoint.y)) lastRaw=(\(lastPoint.x),\(lastPoint.y)) current=(\(point.x),\(point.y)) boundsOrigin=(\(bounds.origin.x),\(bounds.origin.y)) boundsSize=(\(bounds.size.x),\(bounds.size.y))"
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
                    ? editingSessions.lasso.preview(endingAt: point)
                    : selection.inProgressShape?.pathPoints,
                modifiers: .init(flags: modifiers),
                combineMode: selection.activeCombineMode,
                precomputedBounds: currentKind == .lasso ? editingSessions.lasso.bounds : nil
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
        editingSessions.lasso.append(points, start: currentStart,
            displayScale: currentCanvasViewportTransform?.actualDisplayScale ?? 1)
        guard let currentPoint = editingSessions.lasso.raw.last else { return }
        var nextPreviewShape: SelectionShape?
        bootstrap.workspaceStore.updateSelection { selection in
            let previewShape = SelectionGestureGeometry.selectionPreviewShape(
                kind: .lasso,
                start: currentStart,
                currentPoint: currentPoint,
                existingPoints: editingSessions.lasso.preview(endingAt: currentPoint),
                modifiers: .init(flags: modifiers),
                combineMode: selection.activeCombineMode,
                precomputedBounds: editingSessions.lasso.bounds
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

    private func refreshLiveLassoOverlayIfNeeded() {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastLassoOverlayRefreshUptime >= (1.0 / 60.0) else { return }
        lastLassoOverlayRefreshUptime = now
        refreshSelectionOverlayOnly()
    }
}
