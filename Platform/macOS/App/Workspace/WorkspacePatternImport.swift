import Foundation
import Combine
import UniformTypeIdentifiers

@MainActor
final class WorkspacePatternImport: ObservableObject {
    private let workspaceStore: WorkspaceStore
    private let filePanelService: FilePanelService
    private let patternLibraryPersistenceController: PatternLibraryPersistenceController
    private let generation: () -> UInt64
    private let presentationChanged: () -> Void
    private let libraryUpdated: (Bool) -> Void
    private let showStatus: (WorkspaceStatus) -> Void

    init(
        workspaceStore: WorkspaceStore,
        filePanelService: FilePanelService,
        patternLibraryPersistenceController: PatternLibraryPersistenceController,
        generation: @escaping () -> UInt64,
        presentationChanged: @escaping () -> Void,
        libraryUpdated: @escaping (Bool) -> Void,
        showStatus: @escaping (WorkspaceStatus) -> Void
    ) {
        self.workspaceStore = workspaceStore
        self.filePanelService = filePanelService
        self.patternLibraryPersistenceController = patternLibraryPersistenceController
        self.generation = generation
        self.presentationChanged = presentationChanged
        self.libraryUpdated = libraryUpdated
        self.showStatus = showStatus
    }

    @Published private(set) var patternImportSheetState = PatternImportSheetState()
    @Published private(set) var patternImportPreviewAsset: PatternImportPreviewAsset?
    @Published private(set) var patternImportCurrentEraseMaskData: Data?
    @Published private(set) var isPatternImportPreviewLoading = false
    @Published private(set) var isPatternImporting = false
    private var patternImportPreviewTask: Task<Void, Never>?
    private var patternImportPreviewSourceFileURL: URL?
    private var patternImportPreviewSourceAsset: PatternImportPreviewSourceAsset?
    private var patternImportEraseMasksByFileURL: [URL: Data] = [:]

    private var presentationID = UUID()

    private func documentScopedFileSelection<Value>(
        _ action: @escaping (WorkspacePatternImport, Value?) -> Void
    ) -> (Value?) -> Void {
        let stamp = generation()
        let id = presentationID
        return { [weak self] value in
            guard let self, self.generation() == stamp, self.presentationID == id,
                  self.isPatternImportSheetPresented else { return }
            action(self, value)
        }
    }

    var isPatternImportSheetPresented: Bool {
        patternImportSheetState.isPresented
    }

    func setPatternImportSheetPresented(_ isPresented: Bool) {
        if isPresented {
            presentPatternImportSheet()
        } else {
            dismissPatternImportSheet()
        }
    }

    func presentPatternImportSheet() { reset(presented: true) }
    func dismissPatternImportSheet() { reset(presented: false) }

    private func reset(presented: Bool) {
        guard presented != isPatternImportSheetPresented else { return }
        presentationChanged()
        presentationID = UUID()
        clearPatternImportFiles()
        patternImportSheetState = .init(isPresented: presented)
        isPatternImporting = false
    }

    func appendPatternImportFilesFromPanel() {
        filePanelService.presentImageOpenPanelURLs(
            allowsMultipleSelection: true,
            completion: documentScopedFileSelection { owner, urls in
                if let urls { owner.appendPatternImportFiles(urls) }
            }
        )
    }

    func appendPatternImportFolderFromPanel() {
        filePanelService.presentDirectorySelectionPanel(
            title: "选择图案素材文件夹",
            prompt: "加入",
            completion: documentScopedFileSelection { owner, url in
                if let url { owner.appendPatternImportFolder(at: url) }
            }
        )
    }

    private func appendPatternImportFolder(at directoryURL: URL) {
        let fileURLs = patternImportImageURLs(in: directoryURL)
        guard !fileURLs.isEmpty else {
            showStatus(.init(kind: .info, message: "所选文件夹中没有可导入的图片"))
            return
        }

        appendPatternImportFiles(fileURLs)
    }

    func clearPatternImportFiles() {
        patternImportSheetState.selectedFileURLs = []
        patternImportSheetState.previewFileURL = nil
        patternImportPreviewTask?.cancel()
        patternImportPreviewTask = nil
        patternImportPreviewAsset = nil
        patternImportPreviewSourceFileURL = nil
        patternImportPreviewSourceAsset = nil
        patternImportEraseMasksByFileURL = [:]
        patternImportCurrentEraseMaskData = nil
        isPatternImportPreviewLoading = false
    }

    func selectPatternImportPreviewFile(_ url: URL) {
        guard patternImportSheetState.selectedFileURLs.contains(url) else { return }
        patternImportSheetState.previewFileURL = url
        patternImportCurrentEraseMaskData = patternImportEraseMasksByFileURL[url]
        refreshPatternImportPreview()
    }

    func setPatternImportMode(_ mode: PatternImportMode) {
        guard patternImportSheetState.recipe.mode != mode else { return }
        patternImportSheetState.recipe.mode = mode
        refreshPatternImportPreview()
    }

    func setPatternImportContrast(_ value: Float) {
        let clamped = min(max(value, -1), 1)
        guard patternImportSheetState.recipe.contrast != clamped else { return }
        patternImportSheetState.recipe.contrast = clamped
        refreshPatternImportPreview()
    }

    func setPatternImportUsesSoftEdgeEraser(_ usesSoftEdge: Bool) {
        guard patternImportSheetState.usesSoftEdgeEraser != usesSoftEdge else { return }
        patternImportSheetState.usesSoftEdgeEraser = usesSoftEdge
    }

    func setPatternImportEraserRadius(_ value: Float) {
        let clamped = min(max(value, 6), 48)
        guard patternImportSheetState.eraserRadius != clamped else { return }
        patternImportSheetState.eraserRadius = clamped
    }

    func setPatternImportSoftEdgeEraserAmount(_ value: Float) {
        let clamped = min(max(value, 0), 1)
        guard patternImportSheetState.softEdgeEraserAmount != clamped else { return }
        patternImportSheetState.softEdgeEraserAmount = clamped
    }

    func updatePatternImportEraseMask(_ data: Data?) {
        guard let previewFileURL = patternImportSheetState.previewFileURL else { return }
        if let data, !data.isEmpty {
            patternImportEraseMasksByFileURL[previewFileURL] = data
            patternImportCurrentEraseMaskData = data
        } else {
            patternImportEraseMasksByFileURL.removeValue(forKey: previewFileURL)
            patternImportCurrentEraseMaskData = nil
        }
    }

    func clearPatternImportEraseMask() {
        guard let previewFileURL = patternImportSheetState.previewFileURL else { return }
        patternImportEraseMasksByFileURL.removeValue(forKey: previewFileURL)
        patternImportCurrentEraseMaskData = nil
        refreshPatternImportPreview()
    }

    func importPatternsFromSheet() {
        guard isPatternImportSheetPresented, !isPatternImporting else { return }
        let id = presentationID
        let selectedFileURLs = patternImportSheetState.selectedFileURLs
        guard !selectedFileURLs.isEmpty else {
            showStatus(.init(kind: .info, message: "请先选择至少一张图片"))
            return
        }

        let recipe = patternImportSheetState.recipe
        let controller = patternLibraryPersistenceController
        let currentLibrary = workspaceStore.state.patternLibrary
        let eraseMaskDataByFileURL = patternImportEraseMasksByFileURL
        isPatternImporting = true

        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let result = try controller.importFiles(
                    selectedFileURLs,
                    recipe: recipe,
                    eraseMaskDataByFileURL: eraseMaskDataByFileURL,
                    into: currentLibrary,
                    persistsLibrary: false
                )
                await MainActor.run {
                    guard let self else { return }
                    let mergedResult = Self.mergedPatternImportResult(
                        result,
                        into: self.workspaceStore.state.patternLibrary
                    )
                    let libraryDidChange = mergedResult.updatedLibrary != self.workspaceStore.state.patternLibrary
                    self.workspaceStore.updatePatternLibrary { library in
                        library = mergedResult.updatedLibrary
                    }
                    // A completed batch still belongs to the library, even when the user
                    // has since opened another sheet. Never clear the new draft.
                    self.libraryUpdated(libraryDidChange)
                    guard id == self.presentationID else { return }
                    self.dismissPatternImportSheet()
                    self.showPatternImportResultStatus(mergedResult)
                }
            } catch {
                await MainActor.run {
                    guard let self, id == self.presentationID else { return }
                    self.isPatternImporting = false
                    self.showStatus(.init(kind: .error, message: error.localizedDescription))
                }
            }
        }
    }

    private func appendPatternImportFiles(_ urls: [URL]) {
        let normalizedURLs = uniqueNormalizedPatternImportURLs(
            patternImportSheetState.selectedFileURLs + urls
        )
        patternImportSheetState.selectedFileURLs = normalizedURLs
        patternImportEraseMasksByFileURL = patternImportEraseMasksByFileURL.filter { normalizedURLs.contains($0.key) }

        if let previewFileURL = patternImportSheetState.previewFileURL,
           normalizedURLs.contains(previewFileURL) == false {
            patternImportSheetState.previewFileURL = normalizedURLs.first
        } else if patternImportSheetState.previewFileURL == nil {
            patternImportSheetState.previewFileURL = normalizedURLs.first
        }

        patternImportCurrentEraseMaskData = patternImportSheetState.previewFileURL.flatMap {
            patternImportEraseMasksByFileURL[$0]
        }
        refreshPatternImportPreview()
    }

    private func refreshPatternImportPreview() {
        patternImportPreviewTask?.cancel()
        patternImportPreviewTask = nil

        guard let previewFileURL = patternImportSheetState.previewFileURL else {
            patternImportPreviewAsset = nil
            patternImportCurrentEraseMaskData = nil
            isPatternImportPreviewLoading = false
            return
        }

        let recipe = patternImportSheetState.recipe
        let controller = patternLibraryPersistenceController
        let cachedSourceFileURL = patternImportPreviewSourceFileURL
        let cachedSourceAsset = patternImportPreviewSourceAsset
        isPatternImportPreviewLoading = true
        patternImportCurrentEraseMaskData = patternImportEraseMasksByFileURL[previewFileURL]

        patternImportPreviewTask = Task.detached(priority: .userInitiated) { [weak self] in
            let sourceAsset: PatternImportPreviewSourceAsset?
            if cachedSourceFileURL == previewFileURL, let cachedSourceAsset {
                sourceAsset = cachedSourceAsset
            } else {
                sourceAsset = controller.makePreviewSource(for: previewFileURL)
            }
            guard !Task.isCancelled else { return }
            let preview = sourceAsset.flatMap {
                controller.makePreview(from: $0, recipe: recipe)
            }
            await MainActor.run {
                guard let self else { return }
                guard !Task.isCancelled, self.patternImportSheetState.previewFileURL == previewFileURL else { return }
                if let sourceAsset {
                    self.patternImportPreviewSourceFileURL = previewFileURL
                    self.patternImportPreviewSourceAsset = sourceAsset
                } else {
                    self.patternImportPreviewSourceFileURL = nil
                    self.patternImportPreviewSourceAsset = nil
                }
                self.patternImportPreviewAsset = preview
                self.isPatternImportPreviewLoading = false
            }
        }
    }

    nonisolated static func mergedPatternImportResult(
        _ result: PatternLibraryImportBatchResult,
        into currentLibrary: PatternLibraryState
    ) -> PatternLibraryImportBatchResult {
        var mergedLibrary = currentLibrary
        var mergedImportedItems: [PatternLibraryItem] = []
        var skippedDuplicateCount = result.skippedDuplicateCount

        for item in result.importedItems {
            let alreadyPresent = mergedLibrary.items.contains { existing in
                existing.id == item.id || existing.renderAssetLocation == item.renderAssetLocation
            }
            guard !alreadyPresent else {
                skippedDuplicateCount += 1
                continue
            }

            var mergedItem = item
            mergedItem.slotIndex = mergedLibrary.firstEmptySlotIndex()
            mergedLibrary.items.append(mergedItem)
            mergedImportedItems.append(mergedItem)
        }

        if let firstImportedID = mergedImportedItems.first?.id {
            mergedLibrary.selectedItemID = firstImportedID
        }

        return PatternLibraryImportBatchResult(
            updatedLibrary: mergedLibrary,
            importedItems: mergedImportedItems,
            skippedDuplicateCount: skippedDuplicateCount,
            failedFileNames: result.failedFileNames
        )
    }

    private func showPatternImportResultStatus(_ result: PatternLibraryImportBatchResult) {
        let importedCount = result.importedItems.count
        let skippedCount = result.skippedDuplicateCount
        let failedCount = result.failedFileNames.count

        if importedCount == 0, skippedCount == 0, failedCount > 0 {
            showStatus(.init(kind: .error, message: "图案导入失败，共 \(failedCount) 个文件未能处理"))
            return
        }

        var fragments: [String] = []
        if importedCount > 0 {
            fragments.append("已导入 \(importedCount) 个图案")
        }
        if skippedCount > 0 {
            fragments.append("跳过 \(skippedCount) 个重复图案")
        }
        if failedCount > 0 {
            fragments.append("\(failedCount) 个文件处理失败")
        }

        let message = fragments.joined(separator: "，")
        showStatus(.init(
            kind: failedCount > 0 ? .info : .success,
            message: message.isEmpty ? "没有可导入的图案" : message
        ))
    }

    private func patternImportImageURLs(in directoryURL: URL) -> [URL] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .contentTypeKey]
        guard let enumerator = FileManager.default.enumerator(
            at: directoryURL,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var results: [URL] = []
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true,
                  let contentType = values.contentType,
                  contentType.conforms(to: .image) else {
                continue
            }
            results.append(url)
        }

        return results.sorted {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }
    }

    private func uniqueNormalizedPatternImportURLs(_ urls: [URL]) -> [URL] {
        var seen = Set<String>()
        var result: [URL] = []

        for url in urls {
            let normalized = url.standardizedFileURL.resolvingSymlinksInPath()
            if seen.insert(normalized.path).inserted {
                result.append(normalized)
            }
        }

        return result
    }

}
