import Foundation

/// Per-editor access to the application's shared libraries and serial write queue.
/// Load once across tabs, but apply the launch brush independently to each editor.
@MainActor
final class WorkspaceLibraryPersistence {
    private let services: AppLibraryServices
    private let workspaceStore: WorkspaceStore
    var reportError: ((WorkspaceStatus) -> Void)?

    init(services: AppLibraryServices, workspaceStore: WorkspaceStore) {
        self.services = services
        self.workspaceStore = workspaceStore
    }

    func loadOnce() -> (brushesChanged: Bool, patternsChanged: Bool) {
        guard !services.store.hasLoadedPersistence else { return (false, false) }
        let brushesChanged = restorePersistedBrushLibraryIfAvailable()
        let patternsChanged = restorePersistedPatternLibraryIfAvailable()
        restorePersistedTextureFillLibraryIfAvailable()
        restorePersistedBlockReferenceModuleLibraryIfAvailable()
        services.store.hasLoadedPersistence = true
        return (brushesChanged, patternsChanged)
    }

    var loadFailures: [String] {
        [services.brushes.loadFailureDescription, services.patterns.loadFailureDescription,
         services.textures.loadFailureDescription, services.blocks.loadFailureDescription].compactMap { $0 }
    }

    private func write(_ key: String, name: String, _ operation: @escaping @Sendable () throws -> Void) {
        services.writes.enqueue(key: key, operation) { [weak self] error in
            DispatchQueue.main.async {
                self?.reportError?(.init(kind: .error, message: "保存\(name)库失败：\(error.localizedDescription)"))
            }
        }
    }

    func saveBrushes() {
        let state = workspaceStore.state
        let library = state.brushLibrary
        let tips = state.tipImageLibrary
        write("brushes", name: "画笔") { [controller = services.brushes] in
            try controller.saveResources(library: library, tipImageLibrary: tips)
        }
    }

    func savePatterns() {
        let library = workspaceStore.state.patternLibrary
        write("patterns", name: "图案") { [controller = services.patterns] in
            try controller.saveLibrary(library)
        }
    }

    func saveTextures() {
        let library = workspaceStore.state.textureFillLibrary
        write("textures", name: "纹理") { [controller = services.textures] in
            try controller.saveLibrary(library)
        }
    }

    func saveBlocks() {
        let library = workspaceStore.state.blockReferenceModuleLibrary
        write("blocks", name: "体块") { [controller = services.blocks] in
            try controller.saveLibrary(library)
        }
    }

    @discardableResult
    private func restorePersistedBrushLibraryIfAvailable() -> Bool {
        guard let restored = services.brushes.loadResources() else {
            return false
        }
        let normalizedLibrary = WorkspaceLibraryMerge.normalizeImportedBrushLibrary(restored.library)
            .removingRetiredBrushDemoPresets()
            .installingOrUpdatingPressureGrainCrayonPresetIfPossible()
        let normalizedTipImageLibrary = WorkspaceLibraryMerge.normalizeImportedTipImageLibrary(restored.tipImageLibrary)
        workspaceStore.updateBrushLibrary { library in
            library = normalizedLibrary
            if library.selectedPresetID == nil {
                library.selectedPresetID = library.launchDefaultPreset()?.id
            }
        }
        workspaceStore.updateTipImageLibrary { tipImageLibrary in
            tipImageLibrary = normalizedTipImageLibrary
        }
        return normalizedLibrary != restored.library || normalizedTipImageLibrary != restored.tipImageLibrary
    }

    @discardableResult
    func applyLaunchDefaultBrushPresetIfNeeded() -> Bool {
        guard let firstPreset = workspaceStore.state.brushLibrary.launchDefaultPreset() else {
            return false
        }

        var didChange = false
        if workspaceStore.state.brushLibrary.selectedPresetID != firstPreset.id {
            workspaceStore.updateBrushLibrary { library in
                library.selectedPresetID = firstPreset.id
            }
            didChange = true
        }

        if workspaceStore.state.toolSession.brush != firstPreset.brush {
            workspaceStore.updateToolSession { session in
                session.brush = firstPreset.brush
            }
            didChange = true
        }

        return didChange
    }

    @discardableResult
    private func restorePersistedPatternLibraryIfAvailable() -> Bool {
        guard let restored = services.patterns.loadLibrary() else {
            return false
        }

        workspaceStore.updatePatternLibrary { library in
            library = restored.library
            if library.selectedItemID == nil {
                library.selectedItemID = library.items.first?.id
            }
        }

        return restored.didSanitize
    }

    private func restorePersistedTextureFillLibraryIfAvailable() {
        guard let restored = services.textures.loadLibrary() else {
            return
        }

        workspaceStore.updateTextureFillLibrary { library in
            library = restored
            if library.selectedItemID == nil {
                library.selectedItemID = library.items.first?.id
            }
        }
    }

    private func restorePersistedBlockReferenceModuleLibraryIfAvailable() {
        guard let restored = services.blocks.loadLibrary() else {
            return
        }
        workspaceStore.updateBlockReferenceModuleLibrary { library in
            library = restored
        }
    }
}
