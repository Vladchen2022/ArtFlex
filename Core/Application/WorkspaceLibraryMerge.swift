import Foundation

/// Imported assets can add tips. Document-local libraries never replace the
/// application's global collections when an older project is opened.
enum WorkspaceLibraryMerge {
    static func normalizeImportedBrushLibrary(_ library: BrushLibraryState) -> BrushLibraryState {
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

    static func mergeBrushLibraries(base: BrushLibraryState, imported: BrushLibraryState) -> BrushLibraryState {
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

    static func normalizeImportedTipImageLibrary(_ library: TipImageLibraryState) -> TipImageLibraryState {
        library.normalizedMergingDuplicates()
    }

    static func mergeTipImageLibraries(
        base: TipImageLibraryState,
        imported: TipImageLibraryState
    ) -> TipImageLibraryState {
        var merged = base
        _ = merged.mergeItems(from: imported.normalizedMergingDuplicates())
        return merged
    }

    static func workspaceForOpenedProject(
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
}
