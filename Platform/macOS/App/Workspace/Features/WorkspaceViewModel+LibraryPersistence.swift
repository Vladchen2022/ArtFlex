import ArtFlexPolicies
import ArtFlexLifecycle
import AppKit
@preconcurrency import Metal

extension WorkspaceViewModel {
    func persistBrushLibrary() {
        let library = bootstrap.workspaceStore.state.brushLibrary
        let tipImageLibrary = bootstrap.workspaceStore.state.tipImageLibrary
        let controller = bootstrap.brushLibraryPersistenceController
        bootstrap.libraryServices.writes.enqueue(key: "brushes") {
            try controller.saveResources(
                library: library,
                tipImageLibrary: tipImageLibrary
            )
        } onError: { [weak self] error in
            DispatchQueue.main.async {
                self?.showStatus(.init(kind: .error, message: "保存画笔库失败：\(error.localizedDescription)"))
            }
        }
    }

    func persistPatternLibrary() {
        let library = bootstrap.workspaceStore.state.patternLibrary
        let controller = bootstrap.patternLibraryPersistenceController
        bootstrap.libraryServices.writes.enqueue(key: "patterns") {
            try controller.saveLibrary(library)
        } onError: { [weak self] error in
            DispatchQueue.main.async {
                self?.showStatus(.init(kind: .error, message: "保存图案库失败：\(error.localizedDescription)"))
            }
        }
    }

    func persistTextureFillLibrary() {
        let library = bootstrap.workspaceStore.state.textureFillLibrary
        let controller = bootstrap.textureFillLibraryPersistenceController
        bootstrap.libraryServices.writes.enqueue(key: "textures") {
            try controller.saveLibrary(library)
        } onError: { [weak self] error in
            DispatchQueue.main.async {
                self?.showStatus(.init(kind: .error, message: "保存纹理库失败：\(error.localizedDescription)"))
            }
        }
    }

    func persistBlockReferenceModuleLibrary() {
        let library = bootstrap.workspaceStore.state.blockReferenceModuleLibrary
        let controller = bootstrap.blockReferenceModuleLibraryPersistenceController
        bootstrap.libraryServices.writes.enqueue(key: "blocks") {
            try controller.saveLibrary(library)
        } onError: { [weak self] error in
            DispatchQueue.main.async {
                self?.showStatus(.init(kind: .error, message: "保存体块库失败：\(error.localizedDescription)"))
            }
        }
    }

    @discardableResult
    static func restorePersistedBrushLibraryIfAvailable(in bootstrap: AppBootstrap) -> Bool {
        guard let restored = bootstrap.brushLibraryPersistenceController.loadResources() else {
            return false
        }
        let normalizedLibrary = Self.normalizeImportedBrushLibrary(restored.library)
            .removingRetiredBrushDemoPresets()
            .installingOrUpdatingPressureGrainCrayonPresetIfPossible()
        let normalizedTipImageLibrary = Self.normalizeImportedTipImageLibrary(restored.tipImageLibrary)
        bootstrap.workspaceStore.updateBrushLibrary { library in
            library = normalizedLibrary
            if library.selectedPresetID == nil {
                library.selectedPresetID = library.launchDefaultPreset()?.id
            }
        }
        bootstrap.workspaceStore.updateTipImageLibrary { tipImageLibrary in
            tipImageLibrary = normalizedTipImageLibrary
        }
        return normalizedLibrary != restored.library || normalizedTipImageLibrary != restored.tipImageLibrary
    }

    @discardableResult
    static func applyLaunchDefaultBrushPresetIfNeeded(in workspaceStore: WorkspaceStore) -> Bool {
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
    static func restorePersistedPatternLibraryIfAvailable(in bootstrap: AppBootstrap) -> Bool {
        guard let restored = bootstrap.patternLibraryPersistenceController.loadLibrary() else {
            return false
        }

        bootstrap.workspaceStore.updatePatternLibrary { library in
            library = restored.library
            if library.selectedItemID == nil {
                library.selectedItemID = library.items.first?.id
            }
        }

        return restored.didSanitize
    }

    static func restorePersistedTextureFillLibraryIfAvailable(in bootstrap: AppBootstrap) {
        guard let restored = bootstrap.textureFillLibraryPersistenceController.loadLibrary() else {
            return
        }

        bootstrap.workspaceStore.updateTextureFillLibrary { library in
            library = restored
            if library.selectedItemID == nil {
                library.selectedItemID = library.items.first?.id
            }
        }
    }

    static func restorePersistedBlockReferenceModuleLibraryIfAvailable(in bootstrap: AppBootstrap) {
        guard let restored = bootstrap.blockReferenceModuleLibraryPersistenceController.loadLibrary() else {
            return
        }
        bootstrap.workspaceStore.updateBlockReferenceModuleLibrary { library in
            library = restored
        }
    }
}
