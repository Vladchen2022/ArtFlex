import AppKit

extension WorkspaceViewModel {
    func loadSelectedColorIntoOilPaintBrush() {
        var didLoad = false
        bootstrap.workspaceStore.updateToolSession { session in
            didLoad = session.loadSelectedColorIntoOilPaintReservoir()
        }
        refreshToolSessionOnly()
        guard didLoad else {
            showStatus(.init(kind: .info, message: "请先开启仿真油画笔并提高杂色"))
            return
        }
        let percentage = Int((workspace.toolSession.brush.oilPaint.newColorLoad * 100).rounded())
        showStatus(.init(kind: .success, message: "已按 \(percentage)% 装载当前颜色"))
    }

    func washOilPaintBrush() {
        bootstrap.workspaceStore.updateToolSession { session in
            session.washOilPaintReservoir()
        }
        refreshToolSessionOnly()
        showStatus(.init(kind: .success, message: "已洗净笔头并载入当前颜色"))
    }

    func setBrushTipShape(_ tipShape: BrushTipShape) {
        bootstrap.workspaceStore.updateToolSession { session in
            session.brush.tipShape = tipShape
        }
        notePrimaryBrushTipDefinitionChanged()
        refreshToolSessionOnly()
    }

    func reactivatePrimaryCustomTipSourceIfAvailable() {
        var didReactivate = false
        bootstrap.workspaceStore.updateToolSession { session in
            let hasDormantCustomTip =
                session.brush.customTipMaskData != nil ||
                (session.brush.customTipSourceSemantic == .importedImage && session.brush.customTipAssetID != nil)
            guard hasDormantCustomTip else { return }
            session.brush.tipShape = .customRound
            didReactivate = true
        }
        guard didReactivate else { return }
        notePrimaryBrushTipDefinitionChanged()
        refreshToolSessionOnly()
    }

    func setCustomTipSoftness(_ softness: Float) {
        bootstrap.workspaceStore.updateToolSession { session in
            session.brush.customTipSoftness = min(max(softness, 0), 1)
        }
        notePrimaryBrushTipDefinitionChanged()
        refreshToolSessionOnly()
    }

    func setCustomTipRoundness(_ roundness: Float) {
        bootstrap.workspaceStore.updateToolSession { session in
            session.brush.customTipRoundness = min(max(roundness, 0.25), 1)
        }
        notePrimaryBrushTipDefinitionChanged()
        refreshToolSessionOnly()
    }

    func setCustomTipAngleDegrees(_ angleDegrees: Float) {
        bootstrap.workspaceStore.updateToolSession { session in
            var normalized = angleDegrees.truncatingRemainder(dividingBy: 180)
            if normalized < 0 {
                normalized += 180
            }
            session.brush.customTipAngleDegrees = normalized
        }
        notePrimaryBrushTipDefinitionChanged()
        refreshToolSessionOnly()
    }

    func updateCustomTipMask(_ data: Data?) {
        bootstrap.workspaceStore.updateToolSession { session in
            session.brush.tipShape = .customRound
            session.brush.customTipSourceSemantic = data == nil ? .procedural : .customMask
            session.brush.customTipAssetID = nil
            session.brush.customTipImportedSourceInfo = nil
            session.brush.customTipMaskData = data
            session.brush.customTipEnvelopeMaskData = BrushTipMaskBuilder.makeEnvelopeMaskData(from: data)
        }
        discardPendingBrushTipDraft()
        notePrimaryBrushTipDefinitionChanged()
        refreshToolSessionOnly()
    }

    func clearCustomTipMask() {
        updateCustomTipMask(nil)
    }

    func updateBrushTipDraft(_ data: Data?) {
        setBrushTipDraftSnapshot(
            BrushTipDraftSnapshot(
                maskData: data,
                sourceSemantic: data == nil ? .procedural : .customMask,
                assetID: nil,
                sourceInfo: nil
            )
        )
    }

    func clearBrushTipDraft() {
        updateBrushTipDraft(nil)
    }

    func undoBrushTipDraft() { editBrushTip(.undo) }
    func redoBrushTipDraft() { editBrushTip(.redo) }

    func discardBrushTipDraft() {
        discardPendingBrushTipDraft()
    }

    @discardableResult
    func applyBrushTipDraft() -> Bool {
        guard let draft = brushTipDraft.pending else { return false }
        if workspace.toolSession.activeTool != .brush {
            selectTool(.brush)
            guard bootstrap.workspaceStore.state.toolSession.activeTool == .brush else {
                showStatus(.init(kind: .info, message: "请先结束当前编辑，再应用笔尖"))
                return false
            }
        }
        var disabledCompoundBrush = false
        bootstrap.workspaceStore.updateToolSession { session in
            disabledCompoundBrush = session.brush.compoundBrush.enabled
            session.brush.compoundBrush.enabled = false
            session.brush.tipShape = .customRound
            session.brush.customTipSourceSemantic = draft.sourceSemantic
            session.brush.customTipAssetID = draft.assetID
            session.brush.customTipImportedSourceInfo = draft.sourceInfo
            session.brush.customTipMaskData = draft.maskData
            session.brush.customTipEnvelopeMaskData = BrushTipMaskBuilder.makeEnvelopeMaskData(from: draft.maskData)
        }
        discardPendingBrushTipDraft()
        notePrimaryBrushTipDefinitionChanged()
        StageOneBrushPreviewRasterizer.resetCache()
        libraries.saveBrushes()
        refreshToolSessionOnly()
        let message = disabledCompoundBrush
            ? "已应用新笔尖、关闭组合笔刷并切换到画笔"
            : "已应用新笔尖并切换到画笔"
        showStatus(.init(kind: .success, message: message))
        return true
    }

    func setBrushTipCanvasFocused(_ focused: Bool) {
        guard isBrushTipCanvasFocused != focused else { return }
        isBrushTipCanvasFocused = focused
        if focused {
            isColorBlocksPanelFocused = false
        }
    }

    func setBrushTipEditorVisible(_ visible: Bool) {
        guard isBrushTipEditorVisible != visible else { return }
        isBrushTipEditorVisible = visible
        if !visible {
            setBrushTipCanvasFocused(false)
        }
    }

    func setBrushTipEditorBrushSize(_ size: Float) {
        brushTipEditorBrushSize = min(max(size, 2), 128)
    }

    func adjustBrushTipEditorBrushSize(by delta: Float) {
        let direction: Float = delta == 0 ? 0 : (delta > 0 ? 1 : -1)
        let step = BrushSizeShortcut.step(for: brushTipEditorBrushSize)
        setBrushTipEditorBrushSize(brushTipEditorBrushSize + (direction * step))
    }

    func setColorBlocksPanelFocused(_ focused: Bool) {
        guard isColorBlocksPanelFocused != focused else { return }
        isColorBlocksPanelFocused = focused
        if focused {
            isBrushTipCanvasFocused = false
        }
    }

    func importBrushTipImageFromDisk() {
        selectBrushTipImageURLFromDisk { [weak self] url in
            if let url { _ = self?.importBrushTipImage(from: url) }
        }
    }

    func documentScopedFileSelection<Value>(
        _ action: @escaping (WorkspaceViewModel, Value?) -> Void
    ) -> (Value?) -> Void {
        let generation = documentRenderGeneration
        return { [weak self] value in
            guard let self, self.documentRenderGeneration == generation else { return }
            action(self, value)
        }
    }

    func selectBrushTipImageURLFromDisk(completion: @escaping (URL?) -> Void) {
        bootstrap.filePanelService.presentImageOpenPanel(completion: documentScopedFileSelection { _, url in
            completion(url)
        })
    }

    func selectKritaBrushURLFromDisk(completion: @escaping (URL?) -> Void) {
        bootstrap.filePanelService.presentKritaBrushOpenPanel(completion: documentScopedFileSelection { _, url in
            completion(url)
        })
    }

    @discardableResult
    func importBrushTipImage(fromPasteboard pasteboard: NSPasteboard = .general) -> Bool {
        if let image = pasteboard.readObjects(forClasses: [NSImage.self], options: nil)?.first as? NSImage {
            return importBrushTipImage(from: image, sourceDescription: "剪贴板")
        }

        if let item = pasteboard.pasteboardItems?.first {
            for type in [NSPasteboard.PasteboardType.png, .tiff] {
                if let data = item.data(forType: type), let image = NSImage(data: data) {
                    return importBrushTipImage(from: image, sourceDescription: "剪贴板")
                }
            }
        }

        showStatus(.init(kind: .info, message: "剪贴板中没有可用图片"))
        return false
    }

    @discardableResult
    func importBrushTipImage(from url: URL) -> Bool {
        guard let image = NSImage(contentsOf: url) else {
            showStatus(.init(kind: .error, message: "无法读取图片"))
            return false
        }
        return importBrushTipImage(from: image, sourceDescription: url.deletingPathExtension().lastPathComponent)
    }

    @discardableResult
    func importBrushTipImage(from image: NSImage, sourceDescription: String = "图片") -> Bool {
        guard let importedTip = importTipImageLibraryItem(from: image, sourceDescription: sourceDescription) else {
            showStatus(.init(kind: .error, message: "无法将图片转换为笔尖"))
            return false
        }

        bootstrap.workspaceStore.updateToolSession { session in
            session.brush.tipShape = .customRound
            session.brush.customTipSourceSemantic = .importedImage
            session.brush.customTipAssetID = importedTip.item.id
            session.brush.customTipImportedSourceInfo = importedTip.item.sourceInfo
            session.brush.customTipMaskData = importedTip.item.maskData
            session.brush.customTipEnvelopeMaskData = importedTip.envelopeMaskData
        }
        discardPendingBrushTipDraft()
        notePrimaryBrushTipDefinitionChanged()
        StageOneBrushPreviewRasterizer.resetCache()
        libraries.saveBrushes()
        refresh()
        showStatus(.init(kind: .success, message: "已从\(sourceDescription)导入笔尖"))
        return true
    }

    func brushTipImportPreviewMask(
        from image: NSImage,
        options: BrushTipImageImportOptions
    ) -> Data? {
        BrushTipMaskBuilder.makeBrushTipMaskPair(from: image, options: options)?.detail
    }

    @discardableResult
    func stageImportedBrushTipImage(
        _ image: NSImage,
        sourceDescription: String,
        options: BrushTipImageImportOptions
    ) -> Bool {
        guard let maskPair = BrushTipMaskBuilder.makeBrushTipMaskPair(from: image, options: options) else {
            showStatus(.init(kind: .error, message: "当前设置无法生成有效笔尖"))
            return false
        }

        let sourceInfo = makeImportedTipSourceInfo(
            from: image,
            sourceDescription: sourceDescription
        )
        let item = upsertTipImageLibraryItem(maskData: maskPair.detail, sourceInfo: sourceInfo)
        setBrushTipDraftSnapshot(
            BrushTipDraftSnapshot(
                maskData: item.maskData,
                sourceSemantic: .importedImage,
                assetID: item.id,
                sourceInfo: item.sourceInfo
            )
        )
        libraries.saveBrushes()
        refreshToolSessionOnly()
        showStatus(.init(kind: .success, message: "已载入笔尖草稿，确认后应用"))
        return true
    }

    func importCompoundSecondaryTipImageFromDisk() {
        bootstrap.filePanelService.presentImageOpenPanel(completion: documentScopedFileSelection { owner, url in
            if let url { _ = owner.importCompoundSecondaryTipImage(from: url) }
        })
    }

    @discardableResult
    func importCompoundSecondaryTipImage(from url: URL) -> Bool {
        guard let image = NSImage(contentsOf: url) else {
            showStatus(.init(kind: .error, message: "无法读取图片"))
            return false
        }
        return importCompoundSecondaryTipImage(from: image, sourceDescription: url.deletingPathExtension().lastPathComponent)
    }

    @discardableResult
    func importCompoundSecondaryTipImage(from image: NSImage, sourceDescription: String = "图片") -> Bool {
        guard let importedTip = importTipImageLibraryItem(from: image, sourceDescription: sourceDescription) else {
            showStatus(.init(kind: .error, message: "无法将图片转换为笔尖"))
            return false
        }

        bootstrap.workspaceStore.updateToolSession { session in
            session.brush.compoundBrush.secondary.tipShape = .customRound
            session.brush.compoundBrush.secondary.sourceSemantic = .importedImage
            session.brush.compoundBrush.secondary.tipAssetID = importedTip.item.id
            session.brush.compoundBrush.secondary.importedSourceInfo = importedTip.item.sourceInfo
            session.brush.compoundBrush.secondary.customTipMaskData = importedTip.item.maskData
        }
        StageOneBrushPreviewRasterizer.resetCache()
        libraries.saveBrushes()
        refresh()
        showStatus(.init(kind: .success, message: "已为组合笔刷次笔尖导入\(sourceDescription)"))
        return true
    }

    func importTipImageLibraryItemsFromDisk(completion: @escaping ([BrushTipImageAssetID]?) -> Void) {
        bootstrap.filePanelService.presentImageOpenPanelURLs(
            allowsMultipleSelection: true,
            completion: documentScopedFileSelection { owner, urls in
                guard let urls, !urls.isEmpty else { completion(nil); return }
                completion(owner.importTipImageLibraryItems(from: urls))
            }
        )
    }

    @discardableResult
    func importTipImageLibraryItems(from urls: [URL]) -> [BrushTipImageAssetID] {
        var importedItems: [ImportedTipPayload] = []
        var failedCount = 0

        for url in urls {
            guard let image = NSImage(contentsOf: url),
                  let item = importTipImageLibraryItem(
                    from: image,
                    sourceDescription: url.deletingPathExtension().lastPathComponent
                  ) else {
                failedCount += 1
                continue
            }
            importedItems.append(item)
        }

        guard importedItems.isEmpty == false else {
            let message = urls.count == 1 ? "无法导入所选图片" : "所选图片都无法导入到资料库"
            showStatus(.init(kind: .error, message: message))
            return []
        }

        StageOneBrushPreviewRasterizer.resetCache()
        libraries.saveBrushes()
        refresh()

        let successCount = importedItems.count
        let message: String
        if failedCount == 0 {
            message = successCount == 1 ? "已导入 1 张笔尖图片" : "已导入 \(successCount) 张笔尖图片"
            showStatus(.init(kind: .success, message: message))
        } else {
            message = "已导入 \(successCount) 张笔尖图片，\(failedCount) 张失败"
            showStatus(.init(kind: .info, message: message))
        }

        return importedItems.map(\.item.id)
    }

    private struct ImportedTipPayload {
        let item: TipImageLibraryItem
        let envelopeMaskData: Data
    }

    private var committedBrushTipSnapshot: BrushTipDraftSnapshot {
        let brush = workspace.toolSession.brush
        return BrushTipDraftSnapshot(
            maskData: brush.customTipMaskData,
            sourceSemantic: brush.customTipMaskData == nil ? .procedural : brush.customTipSourceSemantic,
            assetID: brush.customTipAssetID,
            sourceInfo: brush.customTipImportedSourceInfo
        )
    }

    private func setBrushTipDraftSnapshot(_ snapshot: BrushTipDraftSnapshot) {
        editBrushTip(.replace(snapshot))
    }

    private func editBrushTip(_ edit: BrushTipDraft.Edit) {
        let baseline = committedBrushTipSnapshot
        if brushTipDraft.apply(edit, baseline: baseline) {
            StageOneBrushPreviewRasterizer.resetCache()
        }
    }

    private func canonicalMaskFingerprint(_ maskData: Data) -> BrushTipImageAssetID {
        BrushTipImageAssetID(maskData: maskData)
    }

    private func makeImportedTipSourceInfo(from image: NSImage, sourceDescription: String) -> ImportedTipSourceInfo {
        let pixelSize = resolvedPixelSize(for: image)
        return ImportedTipSourceInfo(
            sourceLabel: sourceDescription,
            pixelWidth: pixelSize.width,
            pixelHeight: pixelSize.height
        )
    }

    private func resolvedPixelSize(for image: NSImage) -> (width: Int, height: Int) {
        if let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            return (max(cgImage.width, 1), max(cgImage.height, 1))
        }

        if let representation = image.representations.first {
            return (max(representation.pixelsWide, 1), max(representation.pixelsHigh, 1))
        }

        return (
            max(Int(image.size.width.rounded()), 1),
            max(Int(image.size.height.rounded()), 1)
        )
    }

    private func importTipImageLibraryItem(
        from image: NSImage,
        sourceDescription: String
    ) -> ImportedTipPayload? {
        guard let maskPair = BrushTipMaskBuilder.makeBrushTipMaskPair(from: image) else {
            return nil
        }
        let importedSourceInfo = makeImportedTipSourceInfo(from: image, sourceDescription: sourceDescription)
        let item = upsertTipImageLibraryItem(maskData: maskPair.detail, sourceInfo: importedSourceInfo)
        return ImportedTipPayload(item: item, envelopeMaskData: maskPair.envelope)
    }

    @discardableResult
    private func upsertTipImageLibraryItem(
        maskData: Data,
        sourceInfo: ImportedTipSourceInfo
    ) -> TipImageLibraryItem {
        let assetID = canonicalMaskFingerprint(maskData)
        var resolvedItem = TipImageLibraryItem(
            id: assetID,
            sourceInfo: sourceInfo,
            maskData: maskData
        )

        bootstrap.workspaceStore.updateTipImageLibrary { library in
            resolvedItem = library.upsertImportedItem(
                id: assetID,
                sourceInfo: sourceInfo,
                maskData: maskData
            )
        }

        return resolvedItem
    }

    func applyPrimaryTipImageLibraryItem(_ assetID: BrushTipImageAssetID) {
        guard let item = bootstrap.workspaceStore.state.tipImageLibrary.item(id: assetID),
              let maskData = item.maskData else {
            showStatus(.init(kind: .error, message: "无法读取该笔尖图片"))
            return
        }

        bootstrap.workspaceStore.updateToolSession { session in
            session.brush.tipShape = .customRound
            session.brush.customTipSourceSemantic = .importedImage
            session.brush.customTipAssetID = item.id
            session.brush.customTipImportedSourceInfo = item.sourceInfo
            session.brush.customTipMaskData = maskData
            session.brush.customTipEnvelopeMaskData = BrushTipMaskBuilder.makeEnvelopeMaskData(from: maskData)
        }
        discardPendingBrushTipDraft()
        notePrimaryBrushTipDefinitionChanged()
        StageOneBrushPreviewRasterizer.resetCache()
        refresh()
        showStatus(.init(kind: .success, message: "已应用共享笔尖图片"))
    }

    /// Resolves a library tip into an isolated brush draft without changing the
    /// active tool session. Compound-brush editing uses this to keep Cancel truly
    /// side-effect free.
    func brushDraft(
        _ source: BrushSettings,
        applyingPrimaryTipImageLibraryItem assetID: BrushTipImageAssetID
    ) -> BrushSettings? {
        guard let item = bootstrap.workspaceStore.state.tipImageLibrary.item(id: assetID),
              let maskData = item.maskData else {
            return nil
        }
        var brush = source
        brush.tipShape = .customRound
        brush.customTipSourceSemantic = .importedImage
        brush.customTipAssetID = item.id
        brush.customTipImportedSourceInfo = item.sourceInfo
        brush.customTipMaskData = maskData
        brush.customTipEnvelopeMaskData = BrushTipMaskBuilder.makeEnvelopeMaskData(from: maskData)
        return brush
    }

    func applyCompoundSecondaryTipImageLibraryItem(_ assetID: BrushTipImageAssetID) {
        guard let item = bootstrap.workspaceStore.state.tipImageLibrary.item(id: assetID),
              let maskData = item.maskData else {
            showStatus(.init(kind: .error, message: "无法读取该笔尖图片"))
            return
        }

        bootstrap.workspaceStore.updateToolSession { session in
            session.brush.compoundBrush.secondary.tipShape = .customRound
            session.brush.compoundBrush.secondary.sourceSemantic = .importedImage
            session.brush.compoundBrush.secondary.tipAssetID = item.id
            session.brush.compoundBrush.secondary.importedSourceInfo = item.sourceInfo
            session.brush.compoundBrush.secondary.customTipMaskData = maskData
        }
        StageOneBrushPreviewRasterizer.resetCache()
        refresh()
        showStatus(.init(kind: .success, message: "已应用组合笔刷次笔尖"))
    }

    func brushDraft(
        _ source: BrushSettings,
        applyingCompoundSecondaryTipImageLibraryItem assetID: BrushTipImageAssetID
    ) -> BrushSettings? {
        guard let item = bootstrap.workspaceStore.state.tipImageLibrary.item(id: assetID),
              let maskData = item.maskData else {
            return nil
        }
        var brush = source
        brush.compoundBrush.secondary.tipShape = .customRound
        brush.compoundBrush.secondary.sourceSemantic = .importedImage
        brush.compoundBrush.secondary.tipAssetID = item.id
        brush.compoundBrush.secondary.importedSourceInfo = item.sourceInfo
        brush.compoundBrush.secondary.customTipMaskData = maskData
        return brush
    }

    func brushDraft(
        _ source: BrushSettings,
        applyingCompoundPrimaryTipImageLibraryItem assetID: BrushTipImageAssetID
    ) -> BrushSettings? {
        guard let item = bootstrap.workspaceStore.state.tipImageLibrary.item(id: assetID),
              let maskData = item.maskData else {
            return nil
        }
        var brush = source
        brush.materializeCompoundPrimaryTipIfNeeded()
        brush.compoundBrush.primary?.tipShape = .customRound
        brush.compoundBrush.primary?.sourceSemantic = .importedImage
        brush.compoundBrush.primary?.tipAssetID = item.id
        brush.compoundBrush.primary?.importedSourceInfo = item.sourceInfo
        brush.compoundBrush.primary?.customTipMaskData = maskData
        return brush
    }
}
