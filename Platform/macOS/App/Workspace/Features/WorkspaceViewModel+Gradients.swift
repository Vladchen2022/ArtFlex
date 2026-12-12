import AppKit
@preconcurrency import Metal

extension WorkspaceViewModel {
    private var fillToolOpacity: Float {
        min(max(workspace.toolSession.brush.opacity, 0), 1)
    }

    func resolvedFillToolColor(from color: RGBAColor) -> RGBAColor {
        let resolvedColor = resolvedGeneratorColor(from: color)
        return resolvedColor.withAlpha(resolvedColor.alpha * fillToolOpacity)
    }

    var gradientPreviewColor: RGBAColor {
        resolvedFillToolColor(from: workspace.toolSession.selectedColor)
    }

    var displayedGradientSettings: GradientSettings {
        guard gradientFollowsSelectedColor,
              let first = gradientSettings.stops.first,
              let last = gradientSettings.stops.last else {
            return gradientSettings
        }
        let color = workspace.toolSession.selectedColor
        return GradientSettings(stops: [
            GradientStop(id: first.id, position: 0, color: color),
            GradientStop(id: last.id, position: 1, color: color.withAlpha(0))
        ])
    }

    var gradientRenderSettings: GradientSettings {
        let opacity = fillToolOpacity
        return GradientSettings(stops: displayedGradientSettings.stops.map { stop in
            GradientStop(
                id: stop.id,
                position: stop.position,
                color: stop.color.withAlpha(stop.color.alpha * opacity)
            )
        })
    }

    func resetGradientSettingsToCurrentColor() {
        gradientFollowsSelectedColor = true
        gradientSettings = .currentColorToTransparent(workspace.toolSession.selectedColor)
        colorAdjustmentRedrawRevision &+= 1
    }

    func addGradientStop() {
        materializeGradientSettingsForEditing()
        let positions = gradientSettings.stops.map(\.position)
        let candidatePositions = zip(positions, positions.dropFirst()).map { lower, upper in
            (gap: upper - lower, position: (lower + upper) / 2)
        }
        let position = candidatePositions.max(by: { $0.gap < $1.gap })?.position ?? 0.5
        let color = gradientSettings.color(at: position)
        if gradientSettings.insertStop(at: position, color: color) {
            colorAdjustmentRedrawRevision &+= 1
        }
    }

    func updateGradientStop(id: UUID, position: Float? = nil, color: RGBAColor? = nil) {
        materializeGradientSettingsForEditing()
        if gradientSettings.updateStop(id: id, position: position, color: color) {
            colorAdjustmentRedrawRevision &+= 1
        }
    }

    func removeGradientStop(id: UUID) {
        materializeGradientSettingsForEditing()
        if gradientSettings.removeStop(id: id) {
            colorAdjustmentRedrawRevision &+= 1
        }
    }

    private func materializeGradientSettingsForEditing() {
        guard gradientFollowsSelectedColor else { return }
        gradientSettings = displayedGradientSettings
        gradientFollowsSelectedColor = false
    }

    var textureFillPreviewBrush: BrushSettings {
        workspace.toolSession.textureFillBrushOverride ?? workspace.toolSession.drawingBrush
    }

    var textureFillPreviewColor: RGBAColor {
        let drawingBrush = textureFillPreviewBrush
        return resolvedGeneratorColor(from: workspace.toolSession.selectedColor)
            .withAlpha(workspace.toolSession.selectedColor.alpha * min(max(drawingBrush.opacity, 0), 1))
    }

    func updateLinearGradientHover(to point: CanvasPoint) {
        guard workspace.toolSession.activeTool == .linearGradient else { return }
        mutateLinearGradientState { state in
            state.hoverPoint = point
        }
    }

    private func mutateLinearGradientState(
        _ mutate: (inout LinearGradientInteractionState) -> Void
    ) {
        var state = linearGradientState
        mutate(&state)
        linearGradientState = state
    }

    func mutateSectorGradientState(
        _ mutate: (inout SectorGradientInteractionState) -> Void
    ) {
        var state = sectorGradientState
        mutate(&state)
        sectorGradientState = state
    }

    func activeGradientTool() -> ToolKind? {
        switch workspace.toolSession.activeTool {
        case .linearGradient, .sectorGradient:
            return workspace.toolSession.activeTool
        default:
            return nil
        }
    }

    func gradientSessionStateDescription() -> String {
        switch workspace.toolSession.activeTool {
        case .linearGradient:
            return String(describing: linearGradientState.phase)
        case .sectorGradient:
            return String(describing: sectorGradientState.phase)
        default:
            return "idle"
        }
    }

    func shouldAutoApplyGradientBeforeSelectingTool(_ tool: ToolKind) -> Bool {
        tool != workspace.toolSession.activeTool && gradientSession.shouldApplyBeforeLeaving(workspace.toolSession.activeTool)
    }

    private func handleDeferredGradientAction(_ action: DeferredGradientAction?) {
        switch action {
        case .toolSwitch(let tool): performToolSelection(tool)
        case .layerSwitch(let layer): selectLayer(layer)
        case .gradientDrag(let drag): performDeferredGradientDrag(drag)
        case nil: break
        }
    }

    func commitGradientApplication(
        _ commandBuffer: MTLCommandBuffer,
        layerID: LayerID,
        sourceTexture: MTLTexture,
        resultTexture: MTLTexture,
        tool: ToolKind,
        successMessage: String,
        failureMessage: String,
        editableContent: EditableLayerContent? = nil
    ) {
        if let editableContent, !ensureDocumentResourceBudget(additionalEditableSources: editableContent.assets, action: "保留渐变源素材") { return }
        guard let token = gradientSession.beginCommit(version: documentSession.version, layerID: layerID, tool: tool) else { return }
        let lifetime = MetalCloneSourceLifetime([sourceTexture, resultTexture])
#if DEBUG
        let rejectsCompletion = debugRejectsGradientCompletion
#else
        let rejectsCompletion = false
#endif
        commandBuffer.addCompletedHandler { [weak self] completedBuffer in
            Task { @MainActor in
                _ = lifetime
                guard let self else { return }
#if DEBUG
                self.debugGradientCompletionCount += 1
#endif
                guard self.gradientSession.commit == token else { return }
                var published = false
                defer {
                    let next = self.gradientSession.finish(token, succeeded: published)
                    self.handleDeferredGradientAction(next)
                }
                guard completedBuffer.status == .completed, !rejectsCompletion else {
                    self.showStatus(.init(kind: .error, message: completedBuffer.error?.localizedDescription ?? failureMessage))
                    return
                }
                guard self.documentSession.version == token.version,
                      self.workspace.document.activeLayerID == layerID,
                      let surfaceID = self.bootstrap.layerSurfaceStore.surfaceID(for: layerID),
                      self.bootstrap.layerSurfaceStore.readTexture(for: surfaceID) === sourceTexture else {
                    self.showStatus(.init(kind: .info, message: "画布已发生变化，渐变尚未提交；请重新应用"))
                    return
                }
                guard self.checkpointHistoryIfPossible(
                    operationKind: tool == .linearGradient ? "linearGradient.apply" : "sectorGradient.apply",
                    candidateChangedLayerIDs: [layerID], captureMode: .inPlaceChangedLayers([layerID])
                ) else { return }
                self.bootstrap.layerSurfaceStore.swapTexture(for: surfaceID, with: resultTexture)
                if let editableContent { self.setEditableContent(editableContent, layerID: layerID) }
                self.bootstrap.layerSurfaceStore.compactTexture(for: surfaceID)
                self.bootstrap.strokeEngine.resetBrushPipelineState()
                self.thumbnails.invalidate(layerID)
                self.noteCanvasContentChanged(changedLayerIDs: [layerID])
                self.refresh(invalidatedLayerIDs: [layerID])
                self.recordDrawingActivityIfNeeded()
                published = true
                self.showStatus(.init(kind: .success, message: successMessage))
            }
        }
        commandBuffer.commit()
    }

    private func performDeferredGradientDrag(_ drag: DeferredGradientDrag) {
        bootstrap.workspaceStore.updateToolSession { session in
            session.activeTool = drag.tool
        }
        switch drag.tool {
        case .linearGradient, .sectorGradient:
            break
        default:
            return
        }
        guard let firstPoint = drag.points.first else { return }
        beginGradientDrag(at: firstPoint, modifiers: drag.modifiers.eventFlags)
        if drag.points.count >= 2 {
            let updatePoints = drag.didEnd ? Array(drag.points.dropFirst().dropLast()) : Array(drag.points.dropFirst())
            for point in updatePoints {
                updateGradientDrag(to: point, modifiers: drag.modifiers.eventFlags)
            }
            if drag.didEnd, let endPoint = drag.points.last {
                endGradientDrag(at: endPoint, modifiers: drag.modifiers.eventFlags)
            }
        }
    }

    private func queueDeferredGradientDragPoint(
        tool: ToolKind,
        point: CanvasPoint,
        modifiers: NSEvent.ModifierFlags,
        didEnd: Bool
    ) {
        guard tool == .linearGradient || tool == .sectorGradient else { return }
        if case .gradientDrag(var drag)? = deferredGradientAction, drag.tool == tool {
            if drag.points.last != point {
                drag.points.append(point)
            }
            drag.modifiers = .init(flags: modifiers)
            drag.didEnd = drag.didEnd || didEnd
            deferredGradientAction = .gradientDrag(drag)
            return
        }
        deferredGradientAction = .gradientDrag(
            DeferredGradientDrag(
                tool: tool,
                points: [point],
                modifiers: .init(flags: modifiers),
                didEnd: didEnd
            )
        )
    }

    private func shouldAutoApplyGradientBeforeNewDrag(hitExistingEditorTarget: Bool) -> Bool {
        guard !hitExistingEditorTarget else { return false }
        switch workspace.toolSession.activeTool {
        case .linearGradient:
            return shouldAutoApplyGradientForToolSwitch(phase: linearGradientState.phase)
        case .sectorGradient:
            return shouldAutoApplyGradientForToolSwitch(phase: sectorGradientState.phase)
        default:
            return false
        }
    }

    func enterGradientEditingViaShift() {
        guard !isApplyingGradientCommit else { return }
        if workspace.toolSession.activeTool == .linearGradient,
           linearGradientState.phase == .pendingPreview {
            linearGradientState.phase = .editing
        }
        relayIdeationOperation(.enterGradientEditing)
    }

    func updateCanvasToolHover(to point: CanvasPoint) {
        lastCanvasHoverPoint = point
        if quickColorPickerState == nil,
           isQuickColorPickerShortcutActive {
            presentQuickColorPickerIfPossible()
        }
        switch workspace.toolSession.activeTool {
        case .straightLine:
            updateStraightLineHover(to: point)
        case .linearGradient:
            updateLinearGradientHover(to: point)
        case .sectorGradient:
            updateSectorGradientHover(to: point)
        case .polygonSelection:
            updatePolygonSelectionHover(to: point)
        default:
            break
        }
    }

    func beginGradientDrag(
        at point: CanvasPoint,
        modifiers: NSEvent.ModifierFlags = [],
        handleHitRadius: Double? = nil
    ) {
        ideationBranchActivityHandler?()
        if isApplyingGradientCommit {
            if let tool = activeGradientTool() {
                queueDeferredGradientDragPoint(tool: tool, point: point, modifiers: modifiers, didEnd: false)
            }
            return
        }
        switch workspace.toolSession.activeTool {
        case .linearGradient:
            beginLinearGradientDrag(
                at: point,
                modifiers: modifiers,
                handleHitRadius: handleHitRadius
            )
        case .sectorGradient:
            beginSectorGradientDrag(at: point, modifiers: modifiers)
        default:
            break
        }
        relayIdeationOperation(.beginGradientDrag(point: point, modifiers: .init(flags: modifiers)))
    }

    func updateGradientDrag(to point: CanvasPoint, modifiers: NSEvent.ModifierFlags = []) {
        ideationBranchActivityHandler?()
        if isApplyingGradientCommit {
            if let tool = activeGradientTool() {
                queueDeferredGradientDragPoint(tool: tool, point: point, modifiers: modifiers, didEnd: false)
            }
            return
        }
        switch workspace.toolSession.activeTool {
        case .linearGradient:
            updateLinearGradientDrag(to: point)
        case .sectorGradient:
            updateSectorGradientDrag(to: point)
        default:
            break
        }
        relayIdeationOperation(.updateGradientDrag(point: point, modifiers: .init(flags: modifiers)))
    }

    func endGradientDrag(at point: CanvasPoint, modifiers: NSEvent.ModifierFlags = []) {
        ideationBranchActivityHandler?()
        if isApplyingGradientCommit {
            if let tool = activeGradientTool() {
                queueDeferredGradientDragPoint(tool: tool, point: point, modifiers: modifiers, didEnd: true)
            }
            return
        }
        switch workspace.toolSession.activeTool {
        case .linearGradient:
            endLinearGradientDrag(at: point)
        case .sectorGradient:
            endSectorGradientDrag(at: point)
        default:
            break
        }
        relayIdeationOperation(.endGradientDrag(point: point, modifiers: .init(flags: modifiers)))
    }

    func applyActiveGradientSession() {
        guard !isApplyingGradientCommit else { return }
        relayIdeationOperation(.applyGradientSession)
        switch workspace.toolSession.activeTool {
        case .linearGradient:
            guard let geometry = linearGradientState.geometry else {
                showStatus(.init(kind: .info, message: "当前没有可应用的直线渐变"))
                return
            }
            applyLinearGradient(geometry: geometry)
        case .sectorGradient:
            guard let geometry = sectorGradientState.geometry else {
                showStatus(.init(kind: .info, message: "当前没有可应用的扇形渐变"))
                return
            }
            applySectorGradient(geometry: geometry)
        default:
            break
        }
    }

    func cancelLinearGradientInteraction() {
        guard workspace.toolSession.activeTool == .linearGradient else { return }
        guard linearGradientState.phase != .idle else { return }
        gradientSession.cancel()
        relayIdeationOperation(.cancelGradientSession)
        showStatus(.init(kind: .info, message: "已取消直线渐变"))
    }

    func cancelCanvasToolInteraction() {
        if patternPlacementPhase != .idle {
            cancelPatternPlacement(keepSelection: true)
            return
        }
        switch workspace.toolSession.activeTool {
        case .canvasCrop:
            cancelCanvasCrop()
        case .textureFill:
            resetTextureFillGesture(reason: "cancel")
        case .straightLine:
            cancelStraightLineInteraction()
        case .linearGradient:
            cancelLinearGradientInteraction()
        case .sectorGradient:
            cancelSectorGradientInteraction()
        case .polygonSelection:
            cancelPolygonSelectionInteraction()
        case .perspective:
            stopPerspectiveGuideMatch()
            selectedPerspectiveAnchorID = nil
            endPerspectiveGuideInteraction()
        case .blockReference:
            cancelBlockReferenceInteraction()
        default:
            break
        }
    }

    private func beginLinearGradientDrag(
        at point: CanvasPoint,
        modifiers: NSEvent.ModifierFlags,
        handleHitRadius: Double?
    ) {
        let resolvedHitRadius = max(handleHitRadius ?? 14, 1)
        if linearGradientState.isEditingSession,
           let geometry = linearGradientState.geometry {
            if let handle = linearGradientHandleHitTest(
                geometry,
                point: point,
                hitRadius: resolvedHitRadius
            ) {
                linearGradientState.phase = .draggingHandle(handle)
                linearGradientState.dragStartPoint = point
                linearGradientState.dragReferenceGeometry = geometry
                return
            }
            if linearGradientPreviewContains(
                geometry,
                point: point,
                hitRadius: resolvedHitRadius
            ) {
                linearGradientState.phase = .movingWholeGradient
                linearGradientState.dragStartPoint = point
                linearGradientState.dragReferenceGeometry = geometry
                return
            }
        }

        if shouldAutoApplyGradientBeforeNewDrag(hitExistingEditorTarget: false) {
            deferredGradientAction = .gradientDrag(
                DeferredGradientDrag(
                    tool: .linearGradient,
                    points: [point],
                    modifiers: .init(flags: modifiers),
                    didEnd: false
                )
            )
            applyActiveGradientSession()
            return
        }

        linearGradientState = LinearGradientInteractionState(
            phase: .drawingLeg1,
            pointA: point,
            pointB: point,
            pointC: nil,
            dragStartPoint: point,
            dragReferenceGeometry: nil,
            leg1CandidatePoint: point,
            hoverPoint: point,
            transitionMidpoint: 0.5
        )
    }

    private func updateLinearGradientDrag(to point: CanvasPoint) {
        mutateLinearGradientState { state in
            state.hoverPoint = point

            switch state.phase {
        case .idle:
            break
        case .drawingLeg1:
            state.pointB = point
            state.pointC = nil
        case .drawingLeg2:
            state.pointB = point
            state.pointC = nil
        case .draggingHandle(let handle):
            guard let reference = state.dragReferenceGeometry else { return }
            switch handle {
            case .pointA:
                state.pointA = point
                state.pointB = reference.pointB
                state.pointC = defaultLinearGradientPointC(
                    pointA: point,
                    pointB: reference.pointB,
                    canvasSize: workspace.document.canvasSize
                )
            case .pointB:
                state.pointA = reference.pointA
                state.pointB = point
                state.pointC = defaultLinearGradientPointC(
                    pointA: reference.pointA,
                    pointB: point,
                    canvasSize: workspace.document.canvasSize
                )
            case .midpoint:
                state.pointA = reference.pointA
                state.pointB = reference.pointB
                state.pointC = reference.pointC
                state.transitionMidpoint = linearGradientTransitionMidpoint(
                    for: point,
                    geometry: reference
                )
            }
        case .movingWholeGradient:
            guard
                let reference = state.dragReferenceGeometry,
                let dragStartPoint = state.dragStartPoint
            else { return }
            let delta = CanvasPoint(x: point.x - dragStartPoint.x, y: point.y - dragStartPoint.y)
            state.pointA = CanvasPoint(x: reference.pointA.x + delta.x, y: reference.pointA.y + delta.y)
            state.pointB = CanvasPoint(x: reference.pointB.x + delta.x, y: reference.pointB.y + delta.y)
            state.pointC = CanvasPoint(x: reference.pointC.x + delta.x, y: reference.pointC.y + delta.y)
        case .editing, .pendingPreview:
            break
        }
        }
    }

    private func endLinearGradientDrag(at point: CanvasPoint) {
        defer {
            linearGradientState.dragStartPoint = nil
            linearGradientState.dragReferenceGeometry = nil
            linearGradientState.hoverPoint = point
        }

        switch linearGradientState.phase {
        case .idle:
            return
        case .drawingLeg1, .drawingLeg2:
            guard let pointA = linearGradientState.pointA else {
                linearGradientState = .init()
                return
            }
            let pointB = linearGradientState.pointB ?? point
            guard SelectionGestureGeometry.distanceBetween(pointA, pointB) > 0.5 else {
                linearGradientState = .init()
                showStatus(.init(kind: .info, message: "渐变长度太短"))
                return
            }
            linearGradientState.pointB = pointB
            linearGradientState.pointC = defaultLinearGradientPointC(
                pointA: pointA,
                pointB: pointB,
                canvasSize: workspace.document.canvasSize
            )
            linearGradientState.phase = .editing
            linearGradientState.leg1CandidatePoint = nil
            showStatus(.init(
                kind: .info,
                message: "拖动起点、终点或中点调整渐变；Enter 应用，Esc 取消"
            ))
        case .draggingHandle, .movingWholeGradient:
            linearGradientState.phase = .editing
        case .editing, .pendingPreview:
            break
        }
    }

    private func beginSectorGradientDrag(at point: CanvasPoint, modifiers: NSEvent.ModifierFlags) {
        sectorGradientState = SectorGradientInteractionState(
            phase: .drawing,
            center: point,
            pathPoints: [point],
            hoverPoint: point
        )
    }

    private func updateSectorGradientDrag(to point: CanvasPoint) {
        mutateSectorGradientState { state in
            state.hoverPoint = point
            switch state.phase {
            case .idle:
                break
            case .drawing:
                appendSectorGradientPoint(point, to: &state.pathPoints)
            }
        }
    }

    private func endSectorGradientDrag(at point: CanvasPoint) {
        guard sectorGradientState.phase == .drawing else { return }
        guard let center = sectorGradientState.center else {
            sectorGradientState = .init()
            return
        }

        var rawPoints = sectorGradientState.pathPoints
        appendSectorGradientPoint(point, to: &rawPoints)
        let finalizedPoints = smoothedSectorGradientPoints(rawPoints: rawPoints, closingTo: center)
        sectorGradientState.hoverPoint = point

        guard let geometry = resolvedSectorGradientGeometry(center: center, pathPoints: finalizedPoints) else {
            sectorGradientState = .init()
            return
        }

        sectorGradientState.pathPoints = rawPoints
        applySectorGradient(geometry: geometry)
    }

    private func appendSectorGradientPoint(_ point: CanvasPoint, to points: inout [CanvasPoint]) {
        guard let last = points.last else {
            points = [point]
            return
        }

        // Append raw drag points at a moderate spacing; smoothing handles curve fitting.
        // Avoids dense 0.75px interpolation that creates thousands of points and causes lag.
        let distance = SelectionGestureGeometry.distanceBetween(last, point)
        if distance < 3.0 {
            return
        }
        let interpolated: [CanvasPoint] = []
        if interpolated.isEmpty {
            if last != point {
                points.append(point)
            }
            return
        }

        for interpolatedPoint in interpolated where points.last != interpolatedPoint {
            points.append(interpolatedPoint)
        }
    }
}
