import AppKit
import SwiftUI
@preconcurrency import Metal

extension WorkspaceViewModel {
    var selectedReferenceImageSlot: ReferenceImageSlotState? {
        guard let selectedReferenceImageSlotID else { return nil }
        return referenceImageSlots.first(where: { $0.id == selectedReferenceImageSlotID })
    }

    var referenceImagePreviewSwiftUIColor: Color {
        let resolved = referenceImagePreviewColor ?? workspace.toolSession.selectedColor
        return Color(
            red: Double(resolved.red),
            green: Double(resolved.green),
            blue: Double(resolved.blue),
            opacity: Double(resolved.alpha)
        )
    }

    var referenceImagePreviousSwiftUIColor: Color {
        let resolved = referenceImagePreviousPickedColor ?? workspace.toolSession.selectedColor
        return Color(
            red: Double(resolved.red),
            green: Double(resolved.green),
            blue: Double(resolved.blue),
            opacity: Double(resolved.alpha)
        )
    }

    func activateReferenceImageSlot(_ slotID: Int) {
        guard referenceImageSlots.indices.contains(slotID) else { return }
        guard referenceImageLoadingSlotIDs.contains(slotID) == false else { return }

        if referenceImageSlots[slotID].asset != nil {
            selectReferenceImageSlot(slotID)
            return
        }

        if slotID == luminosityReferenceSlotID { return }

        importReferenceImageIntoSlot(slotID)
    }

    func clearReferenceImageSlot(_ slotID: Int) {
        guard referenceImageSlots.indices.contains(slotID) else { return }
        guard referenceImageSlots[slotID].asset != nil else { return }

        if slotID == luminosityReferenceSlotID {
            luminosityCaptureTask?.cancel()
            luminosityCaptureTask = nil
            luminosityReferenceHasPendingRefresh = false
            isCanvasLuminosityReferenceActive = false
            luminosityReferenceSlotID = nil
        }

        referenceImageUpgradeTasks[slotID]?.cancel()
        referenceImageUpgradeTasks[slotID] = nil

        let nextSelectedSlotID: Int?
        if selectedReferenceImageSlotID == slotID {
            nextSelectedSlotID = nextLoadedReferenceImageSlotID(afterClearing: slotID)
        } else {
            nextSelectedSlotID = selectedReferenceImageSlotID
        }

        replaceReferenceImageSlotAsset(nil, at: slotID)
        referenceImagePreviewColor = nil
        selectedReferenceImageSlotID = nextSelectedSlotID

        if nextSelectedSlotID == nil, isReferenceImageFloatingPanelPresented {
            closeReferenceImageFloatingPanel()
        }
        noteProjectReferenceImagesChanged()
    }

    func clearSelectedReferenceImage() {
        guard let selectedReferenceImageSlotID else { return }
        clearReferenceImageSlot(selectedReferenceImageSlotID)
    }

    func updateReferenceImagePreviewColor(_ color: RGBAColor?) {
        referenceImagePreviewColor = color
    }

    func confirmReferenceImagePickedColor(_ color: RGBAColor) {
        rememberReferenceImagePreviousColor(before: color)
        setSelectedColor(color)
        referenceImagePreviewColor = color
    }

    func openReferenceImageFloatingPanel() {
        guard selectedReferenceImageSlot?.asset != nil else {
            showStatus(.init(kind: .info, message: "请先载入参考图"))
            return
        }

        isReferenceImageFloatingPanelPresented = true
        referenceImageFloatingPanelController.show(for: self)
        promoteSelectedReferenceImageForFloatingPanelIfNeeded()
        scheduleLuminosityCaptureIfNeeded(after: Self.luminosityReferenceVisibleResumeDelay)
    }

    func closeReferenceImageFloatingPanel() {
        isReferenceImageFloatingPanelPresented = false
        referenceImageFloatingPanelController.close()
        cancelScheduledLuminosityCaptureIfNotVisible()
    }

    func referenceImageFloatingPanelDidClose() {
        isReferenceImageFloatingPanelPresented = false
        cancelScheduledLuminosityCaptureIfNotVisible()
    }

    func replaceReferenceImageSlotAsset(
        _ asset: ReferenceImageAsset?,
        at slotID: Int,
        selectAfterUpdate: Bool = false
    ) {
        guard referenceImageSlots.indices.contains(slotID) else { return }

        var updated = referenceImageSlots
        updated[slotID].asset = asset
        referenceImageSlots = updated

        if selectAfterUpdate {
            selectReferenceImageSlot(slotID)
        }
    }

    private func noteProjectReferenceImagesChanged() {
        documentSession.noteExternalChange()
        hasUnsavedChanges = true
    }

    private func selectReferenceImageSlot(_ slotID: Int) {
        guard referenceImageSlots.indices.contains(slotID) else { return }
        guard referenceImageSlots[slotID].asset != nil else { return }
        selectedReferenceImageSlotID = slotID
        referenceImagePreviewColor = nil
        if slotID == luminosityReferenceSlotID {
            scheduleLuminosityCaptureIfNeeded(after: Self.luminosityReferenceVisibleResumeDelay)
        } else {
            cancelScheduledLuminosityCaptureIfNotVisible()
        }
    }

    private func importReferenceImageIntoSlot(_ slotID: Int) {
        bootstrap.filePanelService.presentImageOpenPanel(completion: documentScopedFileSelection { owner, url in
            if let url { owner.loadReferenceImage(from: url, into: slotID) }
        })
    }

    @discardableResult
    func importDroppedReferenceImages(from urls: [URL]) -> Int {
        guard urls.isEmpty == false else { return 0 }

        var reservedSlotIDs = referenceImageLoadingSlotIDs
        if let luminosityReferenceSlotID {
            reservedSlotIDs.insert(luminosityReferenceSlotID)
        }
        let destinationSlotIDs = referenceImageDropDestinationSlotIDs(
            slots: referenceImageSlots,
            reservedSlotIDs: reservedSlotIDs,
            maximumCount: urls.count
        )

        guard destinationSlotIDs.isEmpty == false else {
            showStatus(.init(kind: .info, message: "5 个参考图位置已满"))
            return 0
        }

        for (url, slotID) in zip(urls, destinationSlotIDs) {
            loadReferenceImage(from: url, into: slotID)
        }
        return destinationSlotIDs.count
    }

    @discardableResult
    func importDroppedReferenceImage(
        from image: NSImage,
        fileName: String = "拖入的参考图"
    ) -> Bool {
        var reservedSlotIDs = referenceImageLoadingSlotIDs
        if let luminosityReferenceSlotID {
            reservedSlotIDs.insert(luminosityReferenceSlotID)
        }
        guard let slotID = referenceImageDropDestinationSlotIDs(
            slots: referenceImageSlots,
            reservedSlotIDs: reservedSlotIDs,
            maximumCount: 1
        ).first else {
            showStatus(.init(kind: .info, message: "5 个参考图位置已满"))
            return false
        }
        guard let imageData = image.tiffRepresentation else {
            showStatus(.init(kind: .error, message: "无法读取参考图"))
            return false
        }

        loadReferenceImage(from: imageData, fileName: fileName, into: slotID)
        return true
    }

    private func loadReferenceImage(from url: URL, into slotID: Int) {
        referenceImageUpgradeTasks[slotID]?.cancel()
        referenceImageUpgradeTasks[slotID] = nil
        referenceImageLoadingSlotIDs.insert(slotID)
        let fileName = url.lastPathComponent

        Task.detached(priority: .userInitiated) { [weak self] in
            let asset = ReferenceImageAsset.decode(from: url, maxDimension: 768)

            await MainActor.run {
                guard let self else { return }
                self.referenceImageLoadingSlotIDs.remove(slotID)

                guard let asset else {
                    self.showStatus(.init(kind: .error, message: "无法读取参考图"))
                    return
                }
                guard self.ensureDocumentResourceBudget(
                    replacingReferenceImageAt: slotID,
                    with: asset,
                    action: "载入参考图"
                ) else { return }

                self.replaceReferenceImageSlotAsset(asset, at: slotID, selectAfterUpdate: true)
                self.noteProjectReferenceImagesChanged()
                self.showStatus(.init(kind: .success, message: "已载入\(fileName)"))
            }
        }
    }

    private func loadReferenceImage(
        from imageData: Data,
        fileName: String,
        into slotID: Int
    ) {
        referenceImageUpgradeTasks[slotID]?.cancel()
        referenceImageUpgradeTasks[slotID] = nil
        referenceImageLoadingSlotIDs.insert(slotID)

        Task.detached(priority: .userInitiated) { [weak self] in
            let asset = ReferenceImageAsset.decode(
                from: imageData,
                fileName: fileName,
                maxDimension: 768
            )

            await MainActor.run {
                guard let self else { return }
                self.referenceImageLoadingSlotIDs.remove(slotID)

                guard let asset else {
                    self.showStatus(.init(kind: .error, message: "无法读取参考图"))
                    return
                }
                guard self.ensureDocumentResourceBudget(
                    replacingReferenceImageAt: slotID,
                    with: asset,
                    action: "载入参考图"
                ) else { return }

                self.replaceReferenceImageSlotAsset(asset, at: slotID, selectAfterUpdate: true)
                self.noteProjectReferenceImagesChanged()
                self.showStatus(.init(kind: .success, message: "已载入\(fileName)"))
            }
        }
    }

    private func promoteSelectedReferenceImageForFloatingPanelIfNeeded() {
        guard let slotID = selectedReferenceImageSlotID else { return }
        guard referenceImageUpgradeTasks[slotID] == nil else { return }
        guard let asset = selectedReferenceImageSlot?.asset else { return }
        guard asset.decodedMaxDimension < 3072, let sourceURL = asset.sourceURL else { return }

        let sourceIdentifier = sourceURL.standardizedFileURL

        referenceImageUpgradeTasks[slotID] = Task.detached(priority: .utility) { [weak self] in
            let upgraded = ReferenceImageAsset.decode(from: sourceIdentifier, maxDimension: 3072)

            await MainActor.run {
                guard let self else { return }
                self.referenceImageUpgradeTasks[slotID] = nil

                guard let upgraded else { return }
                guard self.referenceImageSlots.indices.contains(slotID) else { return }
                guard self.referenceImageSlots[slotID].asset?.sourceURL?.standardizedFileURL == sourceIdentifier else { return }
                guard self.ensureDocumentResourceBudget(
                    replacingReferenceImageAt: slotID,
                    with: upgraded,
                    action: "放大参考图预览"
                ) else { return }

                self.replaceReferenceImageSlotAsset(
                    upgraded,
                    at: slotID,
                    selectAfterUpdate: false
                )
            }
        }
    }

    private func nextLoadedReferenceImageSlotID(afterClearing slotID: Int) -> Int? {
        guard referenceImageSlots.isEmpty == false else { return nil }

        let allIDs = referenceImageSlots.map(\.id)
        guard let startIndex = allIDs.firstIndex(of: slotID) else { return nil }

        for offset in 1..<allIDs.count {
            let candidateIndex = (startIndex + offset) % allIDs.count
            let candidateSlot = referenceImageSlots[candidateIndex]
            if candidateSlot.asset != nil, candidateSlot.id != slotID {
                return candidateSlot.id
            }
        }

        return nil
    }

    // MARK: - Canvas Luminosity Reference (黑白模式参考)

    func toggleCanvasLuminosityReference() {
        if isCanvasLuminosityReferenceActive {
            disableCanvasLuminosityReference()
        } else {
            enableCanvasLuminosityReference()
        }
    }

    private func enableCanvasLuminosityReference() {
        guard let slot = referenceImageSlots.first(where: { $0.asset == nil }) else {
            showStatus(.init(kind: .info, message: "请先腾出一个参考图位置"))
            return
        }

        isCanvasLuminosityReferenceActive = true
        luminosityReferenceSlotID = slot.id
        lastLuminosityCaptureRevision = luminosityReferenceSourceRevision
        luminosityReferenceHasPendingRefresh = false
        captureCanvasLuminositySnapshot()
    }

    func disableCanvasLuminosityReference() {
        luminosityCaptureTask?.cancel()
        luminosityCaptureTask = nil
        luminosityReferenceHasPendingRefresh = false

        if let slotID = luminosityReferenceSlotID {
            referenceImageUpgradeTasks[slotID]?.cancel()
            referenceImageUpgradeTasks[slotID] = nil

            let nextSelectedSlotID: Int?
            if selectedReferenceImageSlotID == slotID {
                nextSelectedSlotID = nextLoadedReferenceImageSlotID(afterClearing: slotID)
            } else {
                nextSelectedSlotID = selectedReferenceImageSlotID
            }

            replaceReferenceImageSlotAsset(nil, at: slotID)
            referenceImagePreviewColor = nil
            selectedReferenceImageSlotID = nextSelectedSlotID

            if nextSelectedSlotID == nil, isReferenceImageFloatingPanelPresented {
                closeReferenceImageFloatingPanel()
            }
        }

        isCanvasLuminosityReferenceActive = false
        luminosityReferenceSlotID = nil
    }

    func scheduleLuminosityCaptureIfNeeded() {
        scheduleLuminosityCaptureIfNeeded(after: Self.luminosityReferenceAutoRefreshDelay)
    }

    func captureCanvasLuminositySnapshot() {
        guard isCanvasLuminosityReferenceActive,
              let slotID = luminosityReferenceSlotID,
              let presenter = luminosityPresenter,
              let labProcessor = luminosityPostProcessor
        else { return }

        let device = metalContext.device
        let snapshot = currentSceneSnapshot(for: workspace)
        let canvasWidth = snapshot.renderSnapshot.document.canvasSize.width
        let canvasHeight = snapshot.renderSnapshot.document.canvasSize.height
        guard canvasWidth > 0, canvasHeight > 0 else { return }

        let maxDim = 1024
        let scale = min(Double(maxDim) / Double(max(canvasWidth, canvasHeight)), 1.0)
        let outWidth = max(Int(Double(canvasWidth) * scale), 1)
        let outHeight = max(Int(Double(canvasHeight) * scale), 1)

        let texDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm_srgb,
            width: outWidth,
            height: outHeight,
            mipmapped: false
        )
        texDesc.usage = [.shaderRead, .renderTarget]
        texDesc.storageMode = .shared

        let tempDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm_srgb,
            width: outWidth,
            height: outHeight,
            mipmapped: false
        )
        tempDesc.usage = [.shaderRead, .renderTarget]
        tempDesc.storageMode = .private

        guard let offscreen = device.makeTexture(descriptor: texDesc),
              let tempTexture = device.makeTexture(descriptor: tempDesc),
              let commandBuffer = metalContext.commandQueue.makeCommandBuffer()
        else { return }

        let layerTextures: [(texture: MTLTexture, opacity: Float)] = snapshot.layerSurfaces.compactMap { surface in
            guard surface.isVisible,
                  let texture = layerSurfaceStore.readTexture(for: surface.surfaceID)
            else { return nil }
            return (texture, surface.opacity)
        }

        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = offscreen
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].clearColor = MTLClearColor(red: 1, green: 1, blue: 1, alpha: 1)
        rpd.colorAttachments[0].storeAction = .store

        presenter.encode(
            layerTextures: layerTextures,
            into: rpd,
            commandBuffer: commandBuffer
        )

        if let blit = commandBuffer.makeBlitCommandEncoder() {
            blit.copy(from: offscreen, to: tempTexture)
            blit.endEncoding()
        }

        let labRPD = MTLRenderPassDescriptor()
        labRPD.colorAttachments[0].texture = offscreen
        labRPD.colorAttachments[0].loadAction = .dontCare
        labRPD.colorAttachments[0].storeAction = .store

        labProcessor.encode(
            sourceTexture: tempTexture,
            into: labRPD,
            commandBuffer: commandBuffer
        )

        let capturedSlotID = slotID
        commandBuffer.addCompletedHandler { [weak self] _ in
            let bytesPerRow = 4 * outWidth
            var pixels = [UInt8](repeating: 0, count: bytesPerRow * outHeight)
            offscreen.getBytes(
                &pixels,
                bytesPerRow: bytesPerRow,
                from: MTLRegion(
                    origin: MTLOrigin(x: 0, y: 0, z: 0),
                    size: MTLSize(width: outWidth, height: outHeight, depth: 1)
                ),
                mipmapLevel: 0
            )

            for i in 0..<(outWidth * outHeight) {
                let offset = i * 4
                let b = pixels[offset]
                let r = pixels[offset + 2]
                pixels[offset] = r
                pixels[offset + 2] = b
            }

            let rgbaData = Data(pixels)

            guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
                  let provider = CGDataProvider(data: rgbaData as CFData),
                  let cgImage = CGImage(
                      width: outWidth,
                      height: outHeight,
                      bitsPerComponent: 8,
                      bitsPerPixel: 32,
                      bytesPerRow: bytesPerRow,
                      space: colorSpace,
                      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                      provider: provider,
                      decode: nil,
                      shouldInterpolate: true,
                      intent: .defaultIntent
                  )
            else { return }

            let asset = ReferenceImageAsset(
                fileName: "画布黑白预览",
                width: outWidth,
                height: outHeight,
                rgbaPixels: rgbaData,
                cgImage: cgImage,
                sourceURL: nil,
                decodedMaxDimension: maxDim
            )

            DispatchQueue.main.async { [weak self] in
                guard let self,
                      self.isCanvasLuminosityReferenceActive,
                      self.luminosityReferenceSlotID == capturedSlotID
                else { return }

                self.replaceReferenceImageSlotAsset(asset, at: capturedSlotID, selectAfterUpdate: true)
            }
        }

        commandBuffer.commit()
    }

    func rememberReferenceImagePreviousColor(before nextColor: RGBAColor) {
        let currentColor = workspace.toolSession.selectedColor
        guard currentColor != nextColor else { return }
        referenceImagePreviousPickedColor = currentColor
    }
}
