import AppKit

extension WorkspaceViewModel {
    func resetViewport() {
        fitCanvasToWindow()
    }

    func fitCanvasToWindow() {
        guard !isCanvasViewportLocked else { return }
        bootstrap.workspaceStore.updateViewport { viewport in
            viewport = .stageOneDefault
        }
        refreshLightweight()
    }

    func setCanvasToActualPixels() {
        guard !isCanvasViewportLocked, let transform = currentCanvasViewportTransform else { return }
        let targetZoomScale = 1 / max(transform.fitScale, 0.000_001)
        bootstrap.workspaceStore.updateViewport { viewport in
            viewport.zoomScale = min(max(targetZoomScale, 0.01), 256)
            viewport.contentOffset = .init(x: 0, y: 0)
        }
        refreshLightweight()
    }

    func setCanvasViewportLocked(_ isLocked: Bool) {
        guard isCanvasViewportLocked != isLocked else { return }
        isCanvasViewportLocked = isLocked
        if isLocked {
            isPanModeActive = false
        }
    }

    func toggleLuminosityPreview() {
        isLuminosityPreviewEnabled.toggle()
    }

    func toggleCanvasHorizontalFlip() {
        bootstrap.workspaceStore.updateViewport { viewport in
            viewport.isHorizontallyFlipped.toggle()
        }
        refreshLightweight()
        showStatus(.init(
            kind: .info,
            message: workspace.viewport.isHorizontallyFlipped ? "已水平翻转画布" : "已恢复画布方向"
        ))
    }

    func updateCanvasViewportSize(_ size: CGSize) {
        guard size.width.isFinite, size.height.isFinite else { return }
        guard abs(size.width - latestCanvasViewportSize.width) > 0.5 ||
                abs(size.height - latestCanvasViewportSize.height) > 0.5 else { return }
        latestCanvasViewportSize = size
        canvasViewportMetricsRevision &+= 1
    }

    private func makeNavigatorSceneSnapshot(from snapshot: CanvasSceneSnapshot) -> CanvasSceneSnapshot {
        var navigatorSnapshot = snapshot
        navigatorSnapshot.renderSnapshot.viewport = .stageOneDefault
        navigatorSnapshot.renderSnapshot.viewportRevision = 0
        navigatorSnapshot.selectionShape = nil
        navigatorSnapshot.selectionRevision = 0
        return navigatorSnapshot
    }

    var navigatorSceneSnapshot: CanvasSceneSnapshot {
        makeNavigatorSceneSnapshot(from: sceneSnapshot)
    }

    var navigatorZoomPercent: Double {
        currentCanvasViewportTransform?.actualZoomPercent ?? workspace.viewport.zoomScale * 100
    }

    func setNavigatorZoomPercent(_ percent: Double) {
        let clampedPercent = min(max(percent, 5), 3200)
        guard let transform = currentCanvasViewportTransform else {
            setViewportZoomScale(clampedPercent / 100)
            return
        }
        setViewportZoomScale((clampedPercent / 100) / max(transform.fitScale, 0.000_001),
            anchoredAt: currentPointerZoomAnchor(in: transform))
    }

    var currentCanvasViewportTransform: CanvasViewportTransform? {
        guard latestCanvasViewportSize.width > 0, latestCanvasViewportSize.height > 0 else { return nil }
        return CanvasViewportTransform(
            canvasSize: workspace.document.canvasSize,
            viewport: workspace.viewport,
            availableWidth: latestCanvasViewportSize.width,
            availableHeight: latestCanvasViewportSize.height
        )
    }

    func navigatorVisibleCanvasPolygon() -> [CanvasPoint]? {
        guard
            let transform = currentCanvasViewportTransform,
            workspace.document.canvasSize.width > 0,
            workspace.document.canvasSize.height > 0
        else {
            return nil
        }

        let viewportCorners = [
            CanvasPoint(x: 0, y: 0),
            CanvasPoint(x: latestCanvasViewportSize.width, y: 0),
            CanvasPoint(x: latestCanvasViewportSize.width, y: latestCanvasViewportSize.height),
            CanvasPoint(x: 0, y: latestCanvasViewportSize.height)
        ]

        let canvasPolygon = viewportCorners.map { point in
            transform.viewportToCanvas(point, clamped: false)
        }
        let clipped = NavigatorGeometry.clippedCanvasPolygon(
            canvasPolygon,
            canvasSize: workspace.document.canvasSize
        )
        return clipped.count >= 3 ? clipped : nil
    }

    func setNavigatorPreviewVisible(_ isVisible: Bool) {
        guard isNavigatorPreviewVisible != isVisible else { return }
        isNavigatorPreviewVisible = isVisible

        if isVisible {
            if navigatorPreviewHasPendingRefresh {
                schedulePendingNavigatorPreviewRefreshIfNeeded()
            } else {
                syncNavigatorPreviewProxy()
            }
        } else {
            navigatorPreviewRefreshTask?.cancel()
            navigatorPreviewRefreshTask = nil
        }
    }

    func setReferenceImageInspectorVisible(_ isVisible: Bool) {
        guard isReferenceImageInspectorVisible != isVisible else { return }
        isReferenceImageInspectorVisible = isVisible

        if isVisible {
            scheduleLuminosityCaptureIfNeeded(after: Self.luminosityReferenceVisibleResumeDelay)
        } else {
            cancelScheduledLuminosityCaptureIfNotVisible()
        }
    }

    func refreshNavigatorPreviewNow() {
        navigatorPreviewRefreshTask?.cancel()
        navigatorPreviewRefreshTask = nil
        performNavigatorPreviewRefresh()
    }

#if DEBUG
    var debugNavigatorPreviewHasPendingRefresh: Bool {
        navigatorPreviewHasPendingRefresh
    }
#endif

    private func performNavigatorPreviewRefresh() {
        syncNavigatorPreviewProxy()
        navigatorPreviewProxy.redrawRevision &+= 1
        navigatorPreviewHasPendingRefresh = false
        lastNavigatorPreviewRefreshUptimeNanoseconds = DispatchTime.now().uptimeNanoseconds
    }

    private var isLuminosityReferencePreviewVisible: Bool {
        guard isCanvasLuminosityReferenceActive,
              selectedReferenceImageSlotID == luminosityReferenceSlotID
        else {
            return false
        }

        return isReferenceImageInspectorVisible || isReferenceImageFloatingPanelPresented
    }

    func cancelScheduledLuminosityCaptureIfNotVisible() {
        guard isLuminosityReferencePreviewVisible == false else { return }
        luminosityCaptureTask?.cancel()
        luminosityCaptureTask = nil
    }

    func scheduleLuminosityCaptureIfSourceChanged(
        previousSceneSnapshot: CanvasSceneSnapshot,
        currentSceneSnapshot: CanvasSceneSnapshot
    ) {
        guard previousSceneSnapshot.renderSnapshot.document != currentSceneSnapshot.renderSnapshot.document ||
                previousSceneSnapshot.layerSurfaces != currentSceneSnapshot.layerSurfaces
        else {
            return
        }

        luminosityReferenceSourceRevision &+= 1
        scheduleLuminosityCaptureIfNeeded(after: Self.luminosityReferenceAutoRefreshDelay)
    }

    func scheduleLuminosityCaptureIfNeeded(
        after delay: Duration = WorkspaceViewModel.luminosityReferenceAutoRefreshDelay
    ) {
        guard isCanvasLuminosityReferenceActive else { return }

        let currentRevision = luminosityReferenceSourceRevision
        guard currentRevision != lastLuminosityCaptureRevision else {
            if isLuminosityReferencePreviewVisible {
                luminosityReferenceHasPendingRefresh = false
            }
            return
        }

        luminosityReferenceHasPendingRefresh = true
        guard isLuminosityReferencePreviewVisible else { return }

        luminosityCaptureTask?.cancel()
        luminosityCaptureTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            guard let self else { return }
            guard self.isLuminosityReferencePreviewVisible else { return }

            let scheduledRevision = self.luminosityReferenceSourceRevision
            guard scheduledRevision != self.lastLuminosityCaptureRevision else {
                self.luminosityReferenceHasPendingRefresh = false
                self.luminosityCaptureTask = nil
                return
            }

            self.lastLuminosityCaptureRevision = scheduledRevision
            self.luminosityReferenceHasPendingRefresh = false
            self.luminosityCaptureTask = nil
            self.captureCanvasLuminositySnapshot()
        }
    }

    func scheduleNavigatorPreviewRefresh() {
        navigatorPreviewRequestRevision &+= 1
        navigatorPreviewHasPendingRefresh = true
        schedulePendingNavigatorPreviewRefreshIfNeeded()
    }

    private func schedulePendingNavigatorPreviewRefreshIfNeeded() {
        guard isNavigatorPreviewVisible else { return }
        guard navigatorPreviewRefreshTask == nil else { return }

        let now = DispatchTime.now().uptimeNanoseconds
        let remainingNanoseconds = Self.navigatorPreviewRefreshDelayNanoseconds(
            now: now,
            lastRefresh: lastNavigatorPreviewRefreshUptimeNanoseconds
        )

        let scheduledRequestRevision = navigatorPreviewRequestRevision
        navigatorPreviewRefreshTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .nanoseconds(Int64(remainingNanoseconds)))
            guard !Task.isCancelled else { return }
            guard let self else { return }
            self.navigatorPreviewRefreshTask = nil
            guard self.isNavigatorPreviewVisible else { return }
            guard self.navigatorPreviewHasPendingRefresh else { return }

            let needsTrailingRefresh = self.navigatorPreviewRequestRevision != scheduledRequestRevision
            self.performNavigatorPreviewRefresh()
            if needsTrailingRefresh {
                self.navigatorPreviewHasPendingRefresh = true
                self.schedulePendingNavigatorPreviewRefreshIfNeeded()
            }
        }
    }

    func scheduleNavigatorPreviewRefreshIfSourceChanged(
        previousSceneSnapshot: CanvasSceneSnapshot,
        currentSceneSnapshot: CanvasSceneSnapshot
    ) {
        let previousNavigatorSnapshot = makeNavigatorSceneSnapshot(from: previousSceneSnapshot)
        let currentNavigatorSnapshot = makeNavigatorSceneSnapshot(from: currentSceneSnapshot)
        guard previousNavigatorSnapshot != currentNavigatorSnapshot else { return }
        scheduleNavigatorPreviewRefresh()
    }

    func zoomIn() {
        adjustViewportZoom(byScaleMultiplier: 1.2)
    }

    func zoomOut() {
        adjustViewportZoom(byScaleMultiplier: 1 / 1.2)
    }

    func adjustViewportZoom(byScaleMultiplier multiplier: Double) {
        let anchor = currentCanvasViewportTransform.map { currentPointerZoomAnchor(in: $0) }
        adjustViewportZoom(byScaleMultiplier: multiplier, anchoredAt: anchor)
    }

    private func currentPointerZoomAnchor(in transform: CanvasViewportTransform) -> CanvasPoint {
        if let view = canvasZoomPointerView, let window = view.window, window.isKeyWindow {
            let pointer = view.convert(window.mouseLocationOutsideOfEventStream, from: nil)
            if view.bounds.contains(pointer), view.visibleRect.contains(pointer) {
                // The AppKit reader is unflipped; canvas viewport coordinates start at the top.
                return transform.viewportToCanvas(.init(x: pointer.x - view.bounds.minX,
                    y: view.bounds.maxY - pointer.y))
            }
        }
        return transform.viewportToCanvas(.init(x: transform.viewportSize.x / 2, y: transform.viewportSize.y / 2))
    }

    func adjustViewportZoom(
        byScaleMultiplier multiplier: Double,
        anchoredAt anchorPoint: CanvasPoint?
    ) {
        guard multiplier.isFinite, multiplier > 0 else { return }
        setViewportZoomScale(workspace.viewport.zoomScale * multiplier, anchoredAt: anchorPoint)
    }

    private func setViewportZoomScale(
        _ newZoomScale: Double,
        anchoredAt explicitAnchorPoint: CanvasPoint? = nil
    ) {
        guard !isCanvasViewportLocked else { return }
        let canvasSize = workspace.document.canvasSize
        let viewportSize = latestCanvasViewportSize
        bootstrap.workspaceStore.updateViewport { viewport in
            viewport.setZoomScale(
                newZoomScale,
                anchoredAt: explicitAnchorPoint,
                canvasSize: canvasSize,
                availableWidth: viewportSize.width,
                availableHeight: viewportSize.height
            )
        }
        refreshLightweight()
    }

    func centerViewport(on canvasPoint: CanvasPoint) {
        guard !isCanvasViewportLocked, let transform = currentCanvasViewportTransform else { return }
        let clampedPoint = transform.clampToCanvas(canvasPoint)
        let offset = transform.viewportOffsetCentering(on: clampedPoint)
        setViewportOffset(x: offset.x, y: offset.y)
    }

    func panViewport(deltaX: Double, deltaY: Double) {
        guard !isCanvasViewportLocked else { return }
        bootstrap.workspaceStore.updateViewport { viewport in
            viewport.contentOffset.x += deltaX
            viewport.contentOffset.y += deltaY
        }
        refreshLightweight()
    }

    func setViewportOffset(x: Double, y: Double) {
        guard !isCanvasViewportLocked else { return }
        bootstrap.workspaceStore.updateViewport { viewport in
            viewport.contentOffset = CanvasPoint(x: x, y: y)
        }
        refreshLightweight()
    }

    func setViewportRotation(_ angleDegrees: Double) {
        guard !isCanvasViewportLocked else { return }
        bootstrap.workspaceStore.updateViewport { viewport in
            viewport.rotationDegrees = Self.normalizedViewportRotation(angleDegrees)
        }
        refreshLightweight()
    }

    func setPanModeActive(_ isActive: Bool) {
        guard !isCanvasViewportLocked || !isActive else { return }
        isPanModeActive = isActive
        if isActive {
            showStatus(.init(kind: .info, message: "已开启平移模式"))
        } else {
            showStatus(.init(kind: .info, message: "已关闭平移模式"))
        }
    }
}
