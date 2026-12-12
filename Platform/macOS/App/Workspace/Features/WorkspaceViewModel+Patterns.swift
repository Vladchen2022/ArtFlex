import AppKit
@preconcurrency import Metal

final class PatternPlacementTextureCacheEntry {
    let texture: MTLTexture

    init(texture: MTLTexture) {
        self.texture = texture
    }
}

extension WorkspaceViewModel {
    private(set) var isApplyingPatternPlacementCommit: Bool {
        get { editingSessions.isApplyingPatternPlacementCommit }
        set { editingSessions.isApplyingPatternPlacementCommit = newValue }
    }

    private(set) var patternPlacementPhase: PatternPlacementPhase {
        get { editingSessions.patternPlacementPhase }
        set { editingSessions.patternPlacementPhase = newValue }
    }

    func selectPatternLibraryItem(_ itemID: UUID) {
        guard workspace.patternLibrary.item(id: itemID) != nil else { return }
        bootstrap.workspaceStore.updatePatternLibrary { library in
            library.selectItem(id: itemID)
        }
        patternPlacementPhase = .armed(itemID: itemID)
        _ = patternPlacementTexture(for: itemID)
        refreshLightweight()
        showStatus(.init(kind: .info, message: "已准备放置图案"))
    }

    func movePatternLibraryItem(_ itemID: UUID, toSlot targetSlotIndex: Int) {
        var moved = false
        bootstrap.workspaceStore.updatePatternLibrary { library in
            moved = library.moveItem(id: itemID, toSlot: targetSlotIndex)
        }
        if moved {
            libraries.savePatterns()
            refreshLightweight()
        }
    }

    func setPatternLibraryItemColorTag(_ tag: BrushColorTag?, forItemID itemID: UUID) {
        bootstrap.workspaceStore.updatePatternLibrary { library in
            library.setColorTag(tag, forItemID: itemID)
        }
        libraries.savePatterns()
        refreshLightweight()
    }

    func setPatternLibraryItemFavorite(_ isFavorite: Bool, forItemID itemID: UUID) {
        bootstrap.workspaceStore.updatePatternLibrary { library in
            library.setFavorite(isFavorite, forItemID: itemID)
        }
        libraries.savePatterns()
        refreshLightweight()
    }

    func renamePatternLibraryItem(_ itemID: UUID, to name: String) {
        var renamed = false
        bootstrap.workspaceStore.updatePatternLibrary { library in
            renamed = library.renameItem(id: itemID, to: name)
        }
        guard renamed else { return }
        libraries.savePatterns()
        refreshLightweight()
        showStatus(.init(kind: .success, message: "已重命名图案"))
    }

    func duplicatePatternLibraryItem(_ itemID: UUID) {
        var duplicate: PatternLibraryItem?
        bootstrap.workspaceStore.updatePatternLibrary { library in
            duplicate = library.duplicateItem(id: itemID)
        }
        guard let duplicate else { return }
        libraries.savePatterns()
        refreshLightweight()
        showStatus(.init(kind: .success, message: "已复制图案：\(duplicate.displayName)"))
    }

    func deletePatternLibraryItem(_ itemID: UUID) {
        let deletedItem = workspace.patternLibrary.item(id: itemID)
        var didDelete = false
        bootstrap.workspaceStore.updatePatternLibrary { library in
            didDelete = library.removeItem(id: itemID)
        }
        if didDelete {
            patternPlacementTextureCache.removeObject(forKey: itemID as NSUUID)
            if patternPlacementPhase.itemID == itemID {
                patternPlacementPhase = .idle
            }
            libraries.savePatterns()
            refreshLightweight()
            if let deletedItem {
                showStatus(.init(kind: .success, message: "已删除图案：\(deletedItem.displayName)，可撤销"))
            }
        }
    }

    func restoreLastDeletedPatternLibraryItem() {
        var restored: PatternLibraryItem?
        bootstrap.workspaceStore.updatePatternLibrary { library in
            restored = library.restoreMostRecentlyDeletedItem()
        }
        guard let restored else { return }
        libraries.savePatterns()
        refreshLightweight()
        showStatus(.init(kind: .success, message: "已恢复图案：\(restored.displayName)"))
    }

    func revealPatternLibraryItemInFinder(_ itemID: UUID) {
        guard let item = workspace.patternLibrary.item(id: itemID),
              let url = bootstrap.patternLibraryPersistenceController.revealableURL(for: item) else {
            showStatus(.init(kind: .info, message: "未找到图案资源"))
            return
        }

        bootstrap.filePanelService.revealInFinder(url)
    }

    func rebuildPatternLibraryThumbnail(_ itemID: UUID) {
        guard let item = workspace.patternLibrary.item(id: itemID) else {
            showStatus(.init(kind: .info, message: "未找到图案"))
            return
        }

        do {
            try bootstrap.patternLibraryPersistenceController.rebuildThumbnail(for: item)
            refreshLightweight()
            showStatus(.init(kind: .success, message: "已重建缩略图"))
        } catch {
            showStatus(.init(kind: .error, message: error.localizedDescription))
        }
    }

    func rebuildAllPatternLibraryThumbnails() {
        do {
            try bootstrap.patternLibraryPersistenceController.rebuildAllThumbnails(in: workspace.patternLibrary)
            refreshLightweight()
            showStatus(.init(kind: .success, message: "已重建全部图案缩略图"))
        } catch {
            showStatus(.init(kind: .error, message: error.localizedDescription))
        }
    }

    func patternPlacementTexture(for itemID: UUID) -> MTLTexture? {
        let cacheKey = itemID as NSUUID
        if let cached = patternPlacementTextureCache.object(forKey: cacheKey) {
            return cached.texture
        }

        guard let item = workspace.patternLibrary.item(id: itemID),
              let decodedImage = bootstrap.patternLibraryPersistenceController.loadRenderImage(for: item)
        else {
            return nil
        }

        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm_srgb,
            width: decodedImage.width,
            height: decodedImage.height,
            mipmapped: false
        )
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared

        guard let texture = bootstrap.metalContext.device.makeTexture(descriptor: descriptor) else {
            return nil
        }

        decodedImage.rgbaBytes.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return }
            texture.replace(
                region: MTLRegionMake2D(0, 0, decodedImage.width, decodedImage.height),
                mipmapLevel: 0,
                withBytes: baseAddress,
                bytesPerRow: decodedImage.width * 4
            )
        }
        texture.label = "PatternPlacement-\(itemID.uuidString)"
        let textureCost = decodedImage.width * decodedImage.height * 4
        patternPlacementTextureCache.setObject(
            PatternPlacementTextureCacheEntry(texture: texture),
            forKey: cacheKey,
            cost: textureCost
        )
        return texture
    }

#if DEBUG
    var debugPatternPlacementTextureCacheLimits: (count: Int, cost: Int) {
        (
            count: patternPlacementTextureCache.countLimit,
            cost: patternPlacementTextureCache.totalCostLimit
        )
    }
#endif

    func beginPatternPlacementDrag(at point: CanvasPoint, placeIntoNewLayer: Bool = false) {
        if case .adjusting(let draft) = patternPlacementPhase {
            let rect = draft.destinationRect.standardized
            let corners = [
                CanvasPoint(x: rect.minX, y: rect.minY),
                CanvasPoint(x: rect.maxX, y: rect.minY),
                CanvasPoint(x: rect.maxX, y: rect.maxY),
                CanvasPoint(x: rect.minX, y: rect.maxY)
            ]
            let hitRadius = max(12, min(rect.width, rect.height) * 0.08)
            if let cornerIndex = corners.indices.min(by: {
                Self.patternPlacementDistance(from: point, to: corners[$0])
                    < Self.patternPlacementDistance(from: point, to: corners[$1])
            }), Self.patternPlacementDistance(from: point, to: corners[cornerIndex]) <= hitRadius {
                let oppositeAnchor = corners[(cornerIndex + 2) % 4]
                patternPlacementPhase = .transforming(
                    PatternPlacementTransformSession(
                        originalDraft: draft,
                        startCanvasPoint: point,
                        currentDraft: draft,
                        mode: .resize(oppositeAnchor: oppositeAnchor)
                    )
                )
            } else if rect.contains(CGPoint(x: point.x, y: point.y)) {
                patternPlacementPhase = .transforming(
                    PatternPlacementTransformSession(
                        originalDraft: draft,
                        startCanvasPoint: point,
                        currentDraft: draft,
                        mode: .move
                    )
                )
            }
            return
        }

        guard case .armed(let itemID) = patternPlacementPhase,
              workspace.patternLibrary.item(id: itemID) != nil else { return }

        if !placeIntoNewLayer,
           bootstrap.interactionController.activeEditableLayerID() == nil {
            showStatus(.init(kind: .info, message: "当前图层已锁定"))
            return
        }

        guard flushBrushEditingBoundary(reason: "beginPatternPlacementDrag") else { return }

        guard let sourceTexture = patternPlacementTexture(for: itemID) else {
            showStatus(.init(kind: .error, message: "无法加载图案素材"))
            return
        }

        let aspectRatio = Double(sourceTexture.width) / Double(max(sourceTexture.height, 1))

        patternPlacementPhase = .dragging(
            PatternPlacementDraft(
                itemID: itemID,
                startCanvasPoint: point,
                currentCanvasPoint: point,
                destinationRect: PatternPlacementDraft.destinationRect(
                    startCanvasPoint: point,
                    currentCanvasPoint: point,
                    preservingAspectRatio: aspectRatio
                ),
                placementModeAtDragStart: placeIntoNewLayer ? .newLayer : .currentLayer,
                sourceAspectRatio: aspectRatio
            )
        )
    }

    func updatePatternPlacementDrag(to point: CanvasPoint) {
        switch patternPlacementPhase {
        case .dragging(let draft):
            patternPlacementPhase = .dragging(
                PatternPlacementDraft(
                    itemID: draft.itemID,
                    startCanvasPoint: draft.startCanvasPoint,
                    currentCanvasPoint: point,
                    destinationRect: PatternPlacementDraft.destinationRect(
                        startCanvasPoint: draft.startCanvasPoint,
                        currentCanvasPoint: point,
                        preservingAspectRatio: draft.sourceAspectRatio
                    ),
                    placementModeAtDragStart: draft.placementModeAtDragStart,
                    sourceAspectRatio: draft.sourceAspectRatio,
                    flipHorizontally: point.x < draft.startCanvasPoint.x,
                    flipVertically: point.y < draft.startCanvasPoint.y,
                    rotationDegrees: draft.rotationDegrees,
                    opacity: draft.opacity
                )
            )

        case .transforming(var session):
            var updated = session.originalDraft
            switch session.mode {
            case .move:
                let dx = point.x - session.startCanvasPoint.x
                let dy = point.y - session.startCanvasPoint.y
                updated.destinationRect = session.originalDraft.destinationRect.offsetBy(dx: dx, dy: dy)
                updated.startCanvasPoint = CanvasPoint(
                    x: session.originalDraft.startCanvasPoint.x + dx,
                    y: session.originalDraft.startCanvasPoint.y + dy
                )
                updated.currentCanvasPoint = CanvasPoint(
                    x: session.originalDraft.currentCanvasPoint.x + dx,
                    y: session.originalDraft.currentCanvasPoint.y + dy
                )

            case .resize(let oppositeAnchor):
                updated.startCanvasPoint = oppositeAnchor
                updated.currentCanvasPoint = point
                updated.destinationRect = PatternPlacementDraft.destinationRect(
                    startCanvasPoint: oppositeAnchor,
                    currentCanvasPoint: point,
                    preservingAspectRatio: updated.sourceAspectRatio
                )
                updated.flipHorizontally = point.x < oppositeAnchor.x
                updated.flipVertically = point.y < oppositeAnchor.y
            }
            session.currentDraft = updated
            patternPlacementPhase = .transforming(session)

        case .idle, .armed, .adjusting:
            return
        }
    }

    func endPatternPlacementDrag(at point: CanvasPoint) {
        updatePatternPlacementDrag(to: point)
        guard let finalizedDraft = patternPlacementPhase.draft else { return }

        guard finalizedDraft.destinationRect.width >= 4, finalizedDraft.destinationRect.height >= 4 else {
            patternPlacementPhase = .armed(itemID: finalizedDraft.itemID)
            return
        }

        patternPlacementPhase = .adjusting(finalizedDraft)
        showStatus(.init(kind: .info, message: "可移动或缩放图案，确认后再放入画面"))
    }

    func commitActivePatternPlacement() {
        guard patternPlacementPhase.isAdjusting,
              let draft = patternPlacementPhase.draft else { return }
        commitPatternPlacement(draft)
    }

    func rotateActivePatternPlacement(by degrees: Double) {
        guard var draft = patternPlacementPhase.draft else { return }
        draft.rotationDegrees = (draft.rotationDegrees + degrees).truncatingRemainder(dividingBy: 360)
        patternPlacementPhase = .adjusting(draft)
    }

    func flipActivePatternPlacementHorizontally() {
        guard var draft = patternPlacementPhase.draft else { return }
        draft.flipHorizontally.toggle()
        patternPlacementPhase = .adjusting(draft)
    }

    func flipActivePatternPlacementVertically() {
        guard var draft = patternPlacementPhase.draft else { return }
        draft.flipVertically.toggle()
        patternPlacementPhase = .adjusting(draft)
    }

    func setActivePatternPlacementOpacity(_ opacity: Float) {
        guard var draft = patternPlacementPhase.draft else { return }
        draft.opacity = min(max(opacity, 0.05), 1)
        patternPlacementPhase = .adjusting(draft)
    }

    nonisolated private static func patternPlacementDistance(
        from lhs: CanvasPoint,
        to rhs: CanvasPoint
    ) -> Double {
        hypot(lhs.x - rhs.x, lhs.y - rhs.y)
    }

    func cancelPatternPlacement(keepSelection: Bool) {
        guard patternPlacementPhase != .idle else { return }
        patternPlacementPhase = .idle
        if !keepSelection {
            bootstrap.workspaceStore.updatePatternLibrary { library in
                library.selectItem(id: nil)
            }
            refreshLightweight()
        }
        showStatus(.init(kind: .info, message: "已取消图案放置"))
    }

    private func commitPatternPlacement(_ draft: PatternPlacementDraft) {
        guard let item = workspace.patternLibrary.item(id: draft.itemID),
              let sourceTexture = patternPlacementTexture(for: draft.itemID) else {
            patternPlacementPhase = .idle
            showStatus(.init(kind: .error, message: "无法加载图案素材")); return
        }
        if draft.placementModeAtDragStart == .newLayer,
           !ensureDocumentResourceBudget(additionalPaintLayers: 1, action: "新建图案图层") { return }
        do {
            let prepared = try prepareLayerDocument()
            let version = documentSession.version
            let targetID: LayerID
            switch draft.placementModeAtDragStart {
            case .currentLayer:
                guard let id = bootstrap.interactionController.activeEditableLayerID() else {
                    throw CanvasResourceError(message: "当前图层不能绘画")
                }
                targetID = id
            case .newLayer: targetID = try prepared.addLayer(named: item.displayName)
            }
            let texture = try prepared.writableTexture(for: targetID)
            guard let command = bootstrap.metalContext.commandQueue.makeCommandBuffer() else {
                throw CanvasResourceError(message: "无法创建图案命令缓冲")
            }
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = texture
            pass.colorAttachments[0].loadAction = .load
            pass.colorAttachments[0].storeAction = .store
            guard bootstrap.patternPlacementRenderer.encode(into: pass, commandBuffer: command,
                sourceTexture: sourceTexture, canvasSize: prepared.document.canvasSize,
                destinationRect: draft.destinationRect, flipHorizontally: draft.flipsHorizontally,
                flipVertically: draft.flipVertically, rotationDegrees: draft.rotationDegrees, opacity: draft.opacity) else {
                throw CanvasResourceError(message: "无法编码图案；画稿未改变")
            }
            let candidate = WorkspaceUncheckedBox(prepared)
            isApplyingPatternPlacementCommit = true
            patternPlacementPhase = .armed(itemID: draft.itemID)
            command.addCompletedHandler { [weak self] completed in
                Task { @MainActor in
                    guard let self else { return }
                    self.isApplyingPatternPlacementCommit = false
                    guard completed.status == .completed, self.documentSession.version == version else {
                        self.showStatus(.init(kind: .error, message: completed.error?.localizedDescription ?? "图案未提交，源画稿已改变或渲染失败")); return
                    }
                    let isNew = draft.placementModeAtDragStart == .newLayer
                    let checkpoint = isNew
                        ? self.checkpointHistoryIfPossible(operationKind: "patternPlacement.apply", topologyOperation: true,
                            additionalOperationKinds: ["document.addLayer"], captureMode: .topologyDelta(changedLayerIDs: []))
                        : self.checkpointSingleLayerHistoryIfPossible(layerID: targetID, operationKind: "patternPlacement.apply")
                    guard checkpoint else { return }
                    self.publishLayerDocument(candidate.value)
                    self.bootstrap.workspaceStore.updatePatternLibrary { $0.noteItemUsed(draft.itemID) }
                    self.libraries.savePatterns()
                    if isNew {
                        self.noteCanvasContentChanged(changedLayerIDs: [targetID])
                        self.refresh(invalidatedLayerIDs: [targetID]); self.recordDrawingActivityIfNeeded()
                    } else { self.finalizeCommittedSingleLayerMutation(targetID) }
                    self.showStatus(.init(kind: .success, message: "已放置图案：\(item.displayName)"))
                }
            }
            command.commit()
        } catch {
            patternPlacementPhase = .armed(itemID: draft.itemID)
            showStatus(.init(kind: .error, message: error.localizedDescription))
        }
    }

    func patternLibraryThumbnailURL(for item: PatternLibraryItem) -> URL? {
        bootstrap.patternLibraryPersistenceController.resolveAssetURL(for: item.thumbnailLocation)
    }

    func presentPatternImportSheet() {
        patternImport.presentPatternImportSheet()
    }
}
