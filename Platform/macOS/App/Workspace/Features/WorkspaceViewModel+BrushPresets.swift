import AppKit
@preconcurrency import Metal

extension WorkspaceViewModel {
    func applyBrushPreset(_ presetID: String) {
        applyBrushPreset(presetID, showFeedback: true)
    }

    private func applyBrushPreset(_ presetID: String, showFeedback: Bool) {
        if simplePaintingProfile != nil {
            if let preset = simplePaintingBrushes.first(where: { $0.id == presetID }) {
                selectSimplePaintingBrush(preset)
            }
            return
        }
        ideationBranchActivityHandler?()
        guard let preset = workspace.brushLibrary.preset(id: presetID) else {
            if showFeedback {
                showStatus(.init(kind: .info, message: "未找到画笔预设"))
            }
            return
        }

        guard flushBrushEditingBoundary(reason: "brush.preset") else { return }
        strokeResetToken &+= 1

        let currentTool = workspace.toolSession.activeTool

        let keepsCurrentTool = currentTool == .smudge || currentTool == .eraser
            || currentTool == .brightnessAdjust || currentTool == .colorVitalization
        if !keepsCurrentTool, currentTool != .brush {
            selectTool(.brush)
        }
        bootstrap.workspaceStore.updateToolSession { session in
            session.brush = preset.brush
            session.washOilPaintReservoir()
        }

        bootstrap.workspaceStore.updateBrushLibrary { library in
            library.selectPreset(id: presetID)
            library.notePresetUsed(presetID)
        }
        libraries.saveBrushes()
        _ = synchronizeTipImageLibraryFromWorkspace(persistIfChanged: true)
        refresh()
        if showFeedback {
            showStatus(.init(kind: .success, message: "已应用 \(preset.name)"))
        }
    }

    func saveCurrentBrushPreset() {
        bootstrap.workspaceStore.updateBrushLibrary { library in
            _ = library.saveCurrentPreset(
                brush: workspace.toolSession.brush
            )
        }
        _ = synchronizeTipImageLibraryFromWorkspace(persistIfChanged: false)
        libraries.saveBrushes()
        refresh()
        showStatus(.init(kind: .success, message: "已保存画笔"))
    }

    @discardableResult
    func saveNamedBrushPreset(
        name: String,
        colorTag: BrushColorTag?,
        replacingPresetID: String?,
        allowsDuplicate: Bool
    ) -> BrushPresetSaveResult {
        saveNamedBrushPreset(
            brush: workspace.toolSession.brush,
            name: name,
            colorTag: colorTag,
            replacingPresetID: replacingPresetID,
            allowsDuplicate: allowsDuplicate
        )
    }

    /// Saves an explicit brush value. Editors with an isolated draft can use
    /// this without first mutating the active brush in the workspace.
    @discardableResult
    func saveNamedBrushPreset(
        brush: BrushSettings,
        name: String,
        colorTag: BrushColorTag?,
        replacingPresetID: String?,
        allowsDuplicate: Bool
    ) -> BrushPresetSaveResult {
        var result: BrushPresetSaveResult?
        bootstrap.workspaceStore.updateBrushLibrary { library in
            result = library.saveNamedPreset(
                brush: brush,
                name: name,
                colorTag: colorTag,
                replacingPresetID: replacingPresetID,
                allowsDuplicate: allowsDuplicate
            )
        }
        _ = synchronizeTipImageLibraryFromWorkspace(persistIfChanged: false)
        libraries.saveBrushes()
        refresh()

        guard let resolved = result else {
            preconditionFailure("Brush library update did not return a save result")
        }
        let message: String
        switch resolved.disposition {
        case .created:
            message = "已新建画笔“\(resolved.preset.name)”"
        case .replaced:
            message = "已替换画笔“\(resolved.preset.name)”"
        case .selectedExisting:
            message = "相同画笔已存在，已选中“\(resolved.preset.name)”"
        }
        showStatus(.init(kind: .success, message: message))
        return resolved
    }

    @discardableResult
    func prepareTipImageLibraryForBrowser() -> Bool {
        let changed = synchronizeTipImageLibraryFromWorkspace(persistIfChanged: true)
        if changed {
            refreshLightweight()
        }
        return changed
    }

    func deleteBrushPreset(_ presetID: String) {
        var deletedName: String?
        var didDelete = false
        let previousSelectedPresetID = bootstrap.workspaceStore.state.brushLibrary.selectedPresetID
        bootstrap.workspaceStore.updateBrushLibrary { library in
            deletedName = library.preset(id: presetID)?.name
            didDelete = library.deletePreset(id: presetID)
        }
        if didDelete {
            _ = synchronizeCurrentBrushToSelectedPresetIfNeeded(
                previousSelectedPresetID: previousSelectedPresetID
            )
            libraries.saveBrushes()
        }
        refresh()
        if didDelete, let deletedName {
            showStatus(.init(kind: .success, message: "已删除 \(deletedName)"))
        } else {
            showStatus(.init(kind: .info, message: "无法删除该预设"))
        }
    }

    func renameBrushPreset(_ presetID: String, to name: String) {
        var renamed = false
        bootstrap.workspaceStore.updateBrushLibrary { library in
            renamed = library.renamePreset(id: presetID, to: name)
        }
        guard renamed else { return }
        libraries.saveBrushes()
        refreshLightweight()
        showStatus(.init(kind: .success, message: "已重命名画笔"))
    }

    func duplicateBrushPreset(_ presetID: String) {
        var duplicate: BrushPreset?
        bootstrap.workspaceStore.updateBrushLibrary { library in
            duplicate = library.duplicatePreset(id: presetID)
        }
        guard let duplicate else { return }
        libraries.saveBrushes()
        refresh()
        showStatus(.init(kind: .success, message: "已复制画笔：\(duplicate.name)"))
    }

    func setBrushPresetFavorite(_ isFavorite: Bool, forPresetID presetID: String) {
        bootstrap.workspaceStore.updateBrushLibrary { library in
            library.setFavorite(isFavorite, forPresetID: presetID)
        }
        libraries.saveBrushes()
        refreshLightweight()
    }

    func updateSelectedBrushPresetFromCurrent() {
        guard let presetID = workspace.brushLibrary.selectedPresetID,
              let preset = workspace.brushLibrary.preset(id: presetID),
              !preset.isBuiltIn else {
            showStatus(.init(kind: .info, message: "内置画笔不能覆盖，请另存为新画笔"))
            return
        }
        _ = saveNamedBrushPreset(
            name: preset.name,
            colorTag: preset.colorTag,
            replacingPresetID: presetID,
            allowsDuplicate: true
        )
    }

    func saveCurrentBrushPresetAsNew() {
        let customCount = workspace.brushLibrary.presets.filter { !$0.isBuiltIn }.count + 1
        _ = saveNamedBrushPreset(
            name: "笔刷 \(customCount)",
            colorTag: nil,
            replacingPresetID: nil,
            allowsDuplicate: true
        )
    }

    func restoreLastDeletedBrushPreset() {
        var restored: BrushPreset?
        bootstrap.workspaceStore.updateBrushLibrary { library in
            restored = library.restoreMostRecentlyDeletedPreset()
        }
        guard let restored else { return }
        libraries.saveBrushes()
        refresh()
        showStatus(.init(kind: .success, message: "已恢复画笔：\(restored.name)"))
    }

    func moveBrushPreset(_ presetID: String, toSlot targetSlotIndex: Int) {
        var moved = false
        bootstrap.workspaceStore.updateBrushLibrary { library in
            moved = library.movePreset(id: presetID, toSlot: targetSlotIndex)
        }
        if moved {
            libraries.saveBrushes()
            refresh()
        }
    }

    func setBrushPresetColorTag(_ tag: BrushColorTag?, forPresetID presetID: String) {
        bootstrap.workspaceStore.updateBrushLibrary { library in
            library.setColorTag(tag, forPresetID: presetID)
        }
        libraries.saveBrushes()
        refresh()
    }

    func exportBrushLibrary() {
        let defaultName = workspace.document.metadata.name.isEmpty ? "ArtFlex-BrushLibrary" : workspace.document.metadata.name
        bootstrap.filePanelService.presentBrushLibraryExportPanel(
            defaultName: defaultName,
            completion: documentScopedFileSelection { owner, url in
                if let url { owner.exportBrushLibrary(to: url) }
            }
        )
    }

    private func exportBrushLibrary(to url: URL) {
        do {
            try bootstrap.brushLibraryPersistenceController.exportLibrary(
                workspace.brushLibrary,
                tipImageLibrary: workspace.tipImageLibrary,
                to: url
            )
            showStatus(.init(kind: .success, message: "已导出画笔库"))
        } catch {
            showStatus(.init(kind: .error, message: error.localizedDescription))
        }
    }

    func importBrushLibraryReplacing() {
        importBrushLibrary(mode: .replace)
    }

    func importBrushLibraryAppending() {
        importBrushLibrary(mode: .append)
    }

    private enum BrushLibraryImportMode {
        case replace
        case append
    }

    private func importBrushLibrary(mode: BrushLibraryImportMode) {
        bootstrap.filePanelService.presentBrushLibraryImportPanel(completion: documentScopedFileSelection { owner, url in
            if let url { owner.importBrushLibrary(from: url, mode: mode) }
        })
    }

    private func importBrushLibrary(from url: URL, mode: BrushLibraryImportMode) {
        do {
            let imported = try bootstrap.brushLibraryPersistenceController.importLibrary(from: url)
            _ = applyImportedBrushLibraryResources(
                imported,
                replacingExistingLibrary: mode == .replace
            )
            libraries.saveBrushes()
            refresh()
            let message = mode == .replace ? "已替换画笔库" : "已追加导入画笔库"
            showStatus(.init(kind: .success, message: message))
        } catch {
            showStatus(.init(kind: .error, message: error.localizedDescription))
        }
    }

    @discardableResult
    func applyImportedBrushLibraryResources(
        _ imported: PersistedBrushResources,
        replacingExistingLibrary: Bool
    ) -> Bool {
        let previousSelectedPresetID = bootstrap.workspaceStore.state.brushLibrary.selectedPresetID
        let normalizedLibrary = WorkspaceLibraryMerge.normalizeImportedBrushLibrary(imported.library)
        let normalizedTipImageLibrary = WorkspaceLibraryMerge.normalizeImportedTipImageLibrary(imported.tipImageLibrary)

        bootstrap.workspaceStore.updateBrushLibrary { library in
            let resolvedLibrary = (
                replacingExistingLibrary
                ? normalizedLibrary
                : WorkspaceLibraryMerge.mergeBrushLibraries(base: library, imported: normalizedLibrary)
            )
            .removingLikelyAutoSavedDuplicatePresets()
            .removingRetiredBrushDemoPresets()
            library = resolvedLibrary
            if library.selectedPresetID == nil {
                library.selectedPresetID = library.presets.first?.id
            }
        }
        bootstrap.workspaceStore.updateTipImageLibrary { tipImageLibrary in
            if replacingExistingLibrary {
                tipImageLibrary = normalizedTipImageLibrary
            } else {
                tipImageLibrary = WorkspaceLibraryMerge.mergeTipImageLibraries(
                    base: tipImageLibrary,
                    imported: normalizedTipImageLibrary
                )
            }
        }

        let didRealignCurrentBrush = synchronizeCurrentBrushToSelectedPresetIfNeeded(
            previousSelectedPresetID: previousSelectedPresetID,
            force: replacingExistingLibrary
        )
        _ = synchronizeTipImageLibraryFromWorkspace(persistIfChanged: false)
        return didRealignCurrentBrush
    }

    @discardableResult
    func synchronizeTipImageLibraryFromWorkspace(
        persistIfChanged: Bool
    ) -> Bool {
        let state = bootstrap.workspaceStore.state
        var brushVariants = [state.toolSession.drawingBrush]
        if state.toolSession.smudgeBrushUsesIndependentSettings {
            brushVariants.append(state.toolSession.smudgeBrush)
        }
        let presetBrushes = state.brushLibrary.presets.map(\.brush)

        var changed = false
        bootstrap.workspaceStore.updateTipImageLibrary { library in
            for brush in brushVariants {
                changed = library.upsertImportedTips(from: brush) || changed
            }
            for brush in presetBrushes {
                changed = library.upsertImportedTips(from: brush) || changed
            }
        }

        if changed, persistIfChanged {
            libraries.saveBrushes()
        }
        return changed
    }

    @discardableResult
    private func synchronizeCurrentBrushToSelectedPresetIfNeeded(
        previousSelectedPresetID: String?,
        force: Bool = false
    ) -> Bool {
        let state = bootstrap.workspaceStore.state
        let selectedPresetID = state.brushLibrary.selectedPresetID
        guard force || selectedPresetID != previousSelectedPresetID else {
            return false
        }
        guard
            let selectedPresetID,
            let selectedPreset = state.brushLibrary.preset(id: selectedPresetID)
        else {
            return false
        }
        guard state.toolSession.brush != selectedPreset.brush else {
            return false
        }

        guard flushBrushEditingBoundary(reason: "brush.resync") else { return false }
        strokeResetToken &+= 1
        bootstrap.workspaceStore.updateToolSession { session in
            session.brush = selectedPreset.brush
        }
        return true
    }

    func activateBrushPresetShortcut(slotIndex: Int) -> Bool {
        if simplePaintingProfile != nil {
            if simplePaintingBrushes.indices.contains(slotIndex) {
                selectSimplePaintingBrush(simplePaintingBrushes[slotIndex])
            }
            return true
        }
        guard let preset = workspace.brushLibrary.preset(atSlot: slotIndex) else {
            return false
        }
        applyBrushPreset(preset.id, showFeedback: false)
        return true
    }
}
