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

        bootstrap.strokeEngine.endStroke()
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
        persistBrushLibrary()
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
        persistBrushLibrary()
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
        persistBrushLibrary()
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
            persistBrushLibrary()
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
        persistBrushLibrary()
        refreshLightweight()
        showStatus(.init(kind: .success, message: "已重命名画笔"))
    }

    func duplicateBrushPreset(_ presetID: String) {
        var duplicate: BrushPreset?
        bootstrap.workspaceStore.updateBrushLibrary { library in
            duplicate = library.duplicatePreset(id: presetID)
        }
        guard let duplicate else { return }
        persistBrushLibrary()
        refresh()
        showStatus(.init(kind: .success, message: "已复制画笔：\(duplicate.name)"))
    }

    func setBrushPresetFavorite(_ isFavorite: Bool, forPresetID presetID: String) {
        bootstrap.workspaceStore.updateBrushLibrary { library in
            library.setFavorite(isFavorite, forPresetID: presetID)
        }
        persistBrushLibrary()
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
        persistBrushLibrary()
        refresh()
        showStatus(.init(kind: .success, message: "已恢复画笔：\(restored.name)"))
    }

    func moveBrushPreset(_ presetID: String, toSlot targetSlotIndex: Int) {
        var moved = false
        bootstrap.workspaceStore.updateBrushLibrary { library in
            moved = library.movePreset(id: presetID, toSlot: targetSlotIndex)
        }
        if moved {
            persistBrushLibrary()
            refresh()
        }
    }

    func setBrushPresetColorTag(_ tag: BrushColorTag?, forPresetID presetID: String) {
        bootstrap.workspaceStore.updateBrushLibrary { library in
            library.setColorTag(tag, forPresetID: presetID)
        }
        persistBrushLibrary()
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
            persistBrushLibrary()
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
        let normalizedLibrary = Self.normalizeImportedBrushLibrary(imported.library)
        let normalizedTipImageLibrary = Self.normalizeImportedTipImageLibrary(imported.tipImageLibrary)

        bootstrap.workspaceStore.updateBrushLibrary { library in
            let resolvedLibrary = (
                replacingExistingLibrary
                ? normalizedLibrary
                : Self.mergeBrushLibraries(base: library, imported: normalizedLibrary)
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
                tipImageLibrary = Self.mergeTipImageLibraries(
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

    nonisolated static func normalizeImportedBrushLibrary(_ library: BrushLibraryState) -> BrushLibraryState {
        var seen = Set<String>()
        var presets: [BrushPreset] = []

        for preset in library.presets {
            var normalized = preset
            if seen.contains(normalized.id) {
                normalized = BrushPreset(
                    id: UUID().uuidString,
                    name: normalized.name,
                    brush: normalized.brush,
                    isBuiltIn: false,
                    slotIndex: normalized.slotIndex
                )
            } else {
                normalized.isBuiltIn = normalized.id == BrushPreset.pressureGrainCrayonPresetID
            }
            seen.insert(normalized.id)
            presets.append(normalized)
        }

        let selectedPresetID = presets.contains(where: { $0.id == library.selectedPresetID }) ? library.selectedPresetID : presets.first?.id
        return BrushLibraryState(
            presets: presets,
            selectedPresetID: selectedPresetID
        ).removingLikelyAutoSavedDuplicatePresets()
    }

    private nonisolated static func mergeBrushLibraries(base: BrushLibraryState, imported: BrushLibraryState) -> BrushLibraryState {
        var merged = base
        var existingIDs = Set(merged.presets.map(\.id))

        for preset in imported.presets {
            let normalizedID = existingIDs.contains(preset.id) ? UUID().uuidString : preset.id
            let normalized = BrushPreset(
                id: normalizedID,
                name: preset.name,
                brush: preset.brush,
                isBuiltIn: false,
                slotIndex: preset.slotIndex
            )
            existingIDs.insert(normalized.id)
            merged.presets.append(normalized)
        }

        if merged.selectedPresetID == nil {
            merged.selectedPresetID = imported.selectedPresetID ?? merged.presets.first?.id
        }
        return merged
    }

    nonisolated static func normalizeImportedTipImageLibrary(_ library: TipImageLibraryState) -> TipImageLibraryState {
        library.normalizedMergingDuplicates()
    }

    private nonisolated static func mergeTipImageLibraries(
        base: TipImageLibraryState,
        imported: TipImageLibraryState
    ) -> TipImageLibraryState {
        var merged = base
        _ = merged.mergeItems(from: imported.normalizedMergingDuplicates())
        return merged
    }

    nonisolated static func workspaceForOpenedProject(
        _ openedWorkspace: WorkspaceState,
        currentWorkspace: WorkspaceState
    ) -> WorkspaceState {
        var resolvedWorkspace = openedWorkspace
        resolvedWorkspace.brushLibrary = currentWorkspace.brushLibrary
        resolvedWorkspace.patternLibrary = currentWorkspace.patternLibrary
        resolvedWorkspace.textureFillLibrary = currentWorkspace.textureFillLibrary
        resolvedWorkspace.blockReferenceModuleLibrary = currentWorkspace.blockReferenceModuleLibrary
        resolvedWorkspace.tipImageLibrary = mergeTipImageLibraries(
            base: currentWorkspace.tipImageLibrary,
            imported: normalizeImportedTipImageLibrary(openedWorkspace.tipImageLibrary)
        )
        return resolvedWorkspace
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
            persistBrushLibrary()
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

        bootstrap.strokeEngine.endStroke()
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
