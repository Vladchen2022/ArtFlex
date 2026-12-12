import AppKit
@preconcurrency import Metal

extension WorkspaceViewModel {
    func applyTextureFillTipImageLibraryItem(_ assetID: BrushTipImageAssetID) {
        guard let item = bootstrap.workspaceStore.state.tipImageLibrary.item(id: assetID),
              let maskData = item.maskData else {
            showStatus(.init(kind: .error, message: "无法读取该笔尖图片"))
            return
        }

        bootstrap.workspaceStore.updateToolSession { session in
            session.textureFillTip.sourceSemantic = .importedImage
            session.textureFillTip.tipAssetID = item.id
            session.textureFillTip.importedSourceInfo = item.sourceInfo
            session.textureFillTip.customTipMaskData = maskData
            session.textureFillBrushOverride = nil
        }
        refresh()
        if workspace.toolSession.activeTool == .colorVitalization {
            refreshColorVitalizationMaterialFromCurrentTexture()
        }
        showStatus(.init(kind: .success, message: "已应用纹理填充素材"))
    }

    func resetTextureFillTipToProcedural() {
        bootstrap.workspaceStore.updateToolSession { session in
            let arrangement = session.textureFillTip.arrangement
            let scale = session.textureFillTip.materialScale
            let coverage = session.textureFillTip.coverage
            let variation = session.textureFillTip.variation
            let paintJitterAmount = session.textureFillTip.paintJitterAmount
            session.textureFillTip = .proceduralDefault
            session.textureFillTip.arrangement = arrangement
            session.textureFillTip.materialScale = scale
            session.textureFillTip.coverage = coverage
            session.textureFillTip.variation = variation
            session.textureFillTip.paintJitterAmount = paintJitterAmount
            session.textureFillBrushOverride = nil
        }
        refresh()
        if workspace.toolSession.activeTool == .colorVitalization {
            refreshColorVitalizationMaterialFromCurrentTexture()
        }
        showStatus(.init(kind: .success, message: "已切回当前画笔纹理"))
    }

    func setTextureFillArrangement(_ arrangement: TextureFillArrangement) {
        bootstrap.workspaceStore.updateToolSession { session in
            session.textureFillTip.arrangement = arrangement
        }
        refreshToolSessionOnly()
        refreshColorVitalizationMaterialFromCurrentTexture()
    }

    func setTextureFillMaterialScale(_ scale: Float) {
        bootstrap.workspaceStore.updateToolSession { session in
            session.textureFillTip.materialScale = min(max(scale, 0.25), 3)
        }
        refreshToolSessionOnly()
        refreshColorVitalizationMaterialFromCurrentTexture()
    }

    func setTextureFillCoverage(_ coverage: Float) {
        bootstrap.workspaceStore.updateToolSession { session in
            session.textureFillTip.coverage = min(max(coverage, 0.1), 1)
        }
        refreshToolSessionOnly()
        refreshColorVitalizationMaterialFromCurrentTexture()
    }

    func setTextureFillVariation(_ variation: Float) {
        bootstrap.workspaceStore.updateToolSession { session in
            session.textureFillTip.variation = min(max(variation, 0), 1)
        }
        refreshToolSessionOnly()
        refreshColorVitalizationMaterialFromCurrentTexture()
    }

    func setTextureFillPaintJitterAmount(_ amount: Float) {
        bootstrap.workspaceStore.updateToolSession { session in
            session.textureFillTip.paintJitterAmount = min(max(amount, 0), 1)
        }
        refreshToolSessionOnly()
    }

    func saveCurrentTextureFillPreset() {
        let state = bootstrap.workspaceStore.state
        let settings = state.toolSession.textureFillTip
        let sourceBrush = state.toolSession.textureFillBrushOverride
            ?? state.toolSession.drawingBrush

        var savedItem: TextureFillLibraryItem?
        bootstrap.workspaceStore.updateTextureFillLibrary { library in
            savedItem = library.saveCurrentTexture(
                settings: settings,
                sourceBrush: sourceBrush
            )
        }
        guard let savedItem else { return }
        persistTextureFillLibrary()
        refreshLightweight()
        showStatus(.init(kind: .success, message: "已保存纹理：\(savedItem.displayName)"))
    }

    func saveCurrentTextureFillPresetAsNew() {
        let state = bootstrap.workspaceStore.state
        let settings = state.toolSession.textureFillTip
        let sourceBrush = state.toolSession.textureFillBrushOverride
            ?? state.toolSession.drawingBrush

        var savedItem: TextureFillLibraryItem?
        bootstrap.workspaceStore.updateTextureFillLibrary { library in
            savedItem = library.saveTextureAsNew(
                settings: settings,
                sourceBrush: sourceBrush
            )
        }
        guard let savedItem else { return }
        persistTextureFillLibrary()
        refreshLightweight()
        showStatus(.init(kind: .success, message: "已另存纹理：\(savedItem.displayName)"))
    }

    func updateSelectedTextureFillPreset() {
        let state = bootstrap.workspaceStore.state
        guard let itemID = state.textureFillLibrary.selectedItemID else { return }
        let settings = state.toolSession.textureFillTip
        let sourceBrush = state.toolSession.textureFillBrushOverride
            ?? state.toolSession.drawingBrush

        var updated: TextureFillLibraryItem?
        bootstrap.workspaceStore.updateTextureFillLibrary { library in
            updated = library.replaceItem(id: itemID, settings: settings, sourceBrush: sourceBrush)
        }
        guard let updated else { return }
        persistTextureFillLibrary()
        refreshLightweight()
        showStatus(.init(kind: .success, message: "已更新纹理：\(updated.displayName)"))
    }

    func applyTextureFillLibraryItem(_ itemID: UUID) {
        guard let item = workspace.textureFillLibrary.item(id: itemID) else {
            showStatus(.init(kind: .info, message: "未找到纹理预设"))
            return
        }

        let appliesToColorVitalization =
            workspace.toolSession.activeTool == .colorVitalization
        if workspace.toolSession.activeTool != .textureFill,
           !appliesToColorVitalization {
            selectTool(.textureFill)
        }
        bootstrap.workspaceStore.updateToolSession { session in
            session.textureFillTip = item.settings
            session.textureFillBrushOverride = item.sourceBrush
        }
        bootstrap.workspaceStore.updateTextureFillLibrary { library in
            library.selectItem(id: itemID)
            library.noteItemUsed(itemID)
        }
        persistTextureFillLibrary()
        refreshLightweight()
        if appliesToColorVitalization {
            refreshColorVitalizationMaterialFromCurrentTexture()
        }
        showStatus(.init(kind: .success, message: "已应用 \(item.displayName)"))
    }

    func moveTextureFillLibraryItem(_ itemID: UUID, toSlot targetSlotIndex: Int) {
        var moved = false
        bootstrap.workspaceStore.updateTextureFillLibrary { library in
            moved = library.moveItem(id: itemID, toSlot: targetSlotIndex)
        }
        guard moved else { return }
        persistTextureFillLibrary()
        refreshLightweight()
    }

    func setTextureFillLibraryItemColorTag(_ tag: BrushColorTag?, forItemID itemID: UUID) {
        bootstrap.workspaceStore.updateTextureFillLibrary { library in
            library.setColorTag(tag, forItemID: itemID)
        }
        persistTextureFillLibrary()
        refreshLightweight()
    }

    func setTextureFillLibraryItemFavorite(_ isFavorite: Bool, forItemID itemID: UUID) {
        bootstrap.workspaceStore.updateTextureFillLibrary { library in
            library.setFavorite(isFavorite, forItemID: itemID)
        }
        persistTextureFillLibrary()
        refreshLightweight()
    }

    func renameTextureFillLibraryItem(_ itemID: UUID, to name: String) {
        var renamed = false
        bootstrap.workspaceStore.updateTextureFillLibrary { library in
            renamed = library.renameItem(id: itemID, to: name)
        }
        guard renamed else { return }
        persistTextureFillLibrary()
        refreshLightweight()
        showStatus(.init(kind: .success, message: "已重命名纹理"))
    }

    func duplicateTextureFillLibraryItem(_ itemID: UUID) {
        var duplicate: TextureFillLibraryItem?
        bootstrap.workspaceStore.updateTextureFillLibrary { library in
            duplicate = library.duplicateItem(id: itemID)
        }
        guard let duplicate else { return }
        persistTextureFillLibrary()
        refreshLightweight()
        showStatus(.init(kind: .success, message: "已复制纹理：\(duplicate.displayName)"))
    }

    func deleteTextureFillLibraryItem(_ itemID: UUID) {
        var didDelete = false
        bootstrap.workspaceStore.updateTextureFillLibrary { library in
            didDelete = library.removeItem(id: itemID)
        }
        guard didDelete else { return }
        persistTextureFillLibrary()
        refreshLightweight()
        showStatus(.init(kind: .success, message: "已删除纹理预设"))
    }

    func restoreLastDeletedTextureFillLibraryItem() {
        var restored: TextureFillLibraryItem?
        bootstrap.workspaceStore.updateTextureFillLibrary { library in
            restored = library.restoreMostRecentlyDeletedItem()
        }
        guard let restored else { return }
        persistTextureFillLibrary()
        refreshLightweight()
        showStatus(.init(kind: .success, message: "已恢复纹理：\(restored.displayName)"))
    }

    func moveTipImageLibraryItem(_ assetID: BrushTipImageAssetID, to targetIndex: Int) {
        var moved = false
        bootstrap.workspaceStore.updateTipImageLibrary { library in
            moved = library.moveItem(id: assetID, to: targetIndex)
        }
        guard moved else { return }
        persistBrushLibrary()
        refresh()
    }

    @discardableResult
    func deleteTipImageLibraryItem(_ assetID: BrushTipImageAssetID) -> Bool {
        let referenceSummary = tipImageLibraryReferenceSummary(for: assetID)
        let referenceCount = referenceSummary.totalCount
        guard referenceCount == 0 else {
            showStatus(.init(kind: .info, message: tipImageLibraryBlockedDeleteMessage(for: referenceSummary)))
            return false
        }

        var didDelete = false
        bootstrap.workspaceStore.updateTipImageLibrary { library in
            didDelete = library.deleteItem(id: assetID)
        }
        guard didDelete else {
            showStatus(.init(kind: .info, message: "未找到该笔尖图片"))
            return false
        }

        StageOneBrushPreviewRasterizer.resetCache()
        persistBrushLibrary()
        refresh()
        showStatus(.init(kind: .success, message: "已删除笔尖图片"))
        return true
    }

    func tipImageLibraryReferenceSummary(for assetID: BrushTipImageAssetID) -> TipImageLibraryReferenceSummary {
        var summary = TipImageLibraryReferenceSummary()
        let state = bootstrap.workspaceStore.state

        let currentBrush = state.toolSession.drawingBrush
        if currentBrush.customTipSourceSemantic == .importedImage, currentBrush.customTipAssetID == assetID {
            summary.currentBrushUsesPrimary = true
        }
        if currentBrush.compoundBrush.secondary.sourceSemantic == .importedImage,
           currentBrush.compoundBrush.secondary.tipAssetID == assetID {
            summary.currentBrushUsesCompoundSecondary = true
        }

        if state.toolSession.smudgeBrushUsesIndependentSettings {
            let smudgeBrush = state.toolSession.smudgeBrush
            if smudgeBrush.customTipSourceSemantic == .importedImage, smudgeBrush.customTipAssetID == assetID {
                summary.smudgeBrushUsesPrimary = true
            }
        }

        if state.toolSession.textureFillTip.sourceSemantic == .importedImage,
           state.toolSession.textureFillTip.tipAssetID == assetID {
            summary.currentTextureFillUsesImportedTip = true
        }

        for preset in state.brushLibrary.presets {
            if preset.brush.customTipSourceSemantic == .importedImage,
               preset.brush.customTipAssetID == assetID {
                summary.presetPrimaryNames.append(preset.name)
            }
            if preset.brush.compoundBrush.secondary.sourceSemantic == .importedImage,
               preset.brush.compoundBrush.secondary.tipAssetID == assetID {
                summary.presetCompoundSecondaryNames.append(preset.name)
            }
        }

        return summary
    }

    private func tipImageLibraryBlockedDeleteMessage(
        for summary: TipImageLibraryReferenceSummary
    ) -> String {
        guard summary.isReferenced else {
            return "该笔尖图片未被引用"
        }

        var parts: [String] = []
        if summary.currentBrushUsesPrimary {
            parts.append("当前主笔尖")
        }
        if summary.currentBrushUsesCompoundSecondary {
            parts.append("当前组合笔刷次笔尖")
        }
        if summary.smudgeBrushUsesPrimary {
            parts.append("涂抹主笔尖")
        }
        if summary.currentTextureFillUsesImportedTip {
            parts.append("当前纹理填充素材")
        }
        if summary.presetCount > 0 {
            let previewNames = Array((summary.presetPrimaryNames + summary.presetCompoundSecondaryNames).prefix(3))
            let suffix = summary.presetCount > previewNames.count ? " 等 \(summary.presetCount) 个预设" : ""
            parts.append("预设 \(previewNames.joined(separator: "、"))\(suffix)")
        }
        return "该笔尖图片仍被\(parts.joined(separator: "、"))引用，无法删除"
    }
}
