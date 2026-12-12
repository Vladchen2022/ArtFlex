import ArtFlexPolicies
import ArtFlexLifecycle
import AppKit
@preconcurrency import Metal

extension WorkspaceViewModel {
    var retainedCPUResourceBytes: Int {
        let snapshots = savedSnapshots.reduce(0) { total, snapshot in
            let images = [snapshot.thumbnailImage, snapshot.previewImage].compactMap { $0 }
                .reduce(0) { ApplicationResourceLedger.add($0, $1.bytesPerRow * $1.height) }
            return ApplicationResourceLedger.add(total, ApplicationResourceLedger.add(snapshot.snapshot.pixelData.count, images))
        }
        return [bootstrap.historyController.residentByteCount, currentReferenceImageByteCounts().resident,
            bootstrap.workspaceStore.state.document.editableSourceByteCounts.resident, snapshots,
            bootstrap.persistenceController.cachedSaveResourceByteCount].reduce(0, ApplicationResourceLedger.add)
    }

    func refreshProcessResourceUsage() { bootstrap.metalContext.resourceLedger.refresh() }

    func ensureDocumentResourceBudget(
        additionalPaintLayers: Int = 0,
        additionalMasks: Int = 0,
        additionalSavedSnapshots: Int = 0,
        additionalWorkingBytes: Int = 0,
        additionalEditableSources: [EditableSourceAsset] = [],
        replacingReferenceImageAt slotID: Int? = nil,
        with referenceImageAsset: ReferenceImageAsset? = nil,
        action: String
    ) -> Bool {
        if let issue = simplePaintingProfile?.layerAdditionIssue(
            currentCount: bootstrap.workspaceStore.state.document.paintLayers.count, adding: additionalPaintLayers
        ) {
            showStatus(.init(kind: .info, message: issue))
            return false
        }
        if let encodedCount = referenceImageAsset?.encodedImageData?.count,
           encodedCount > bootstrap.archiveReadLimits.maximumUncompressedAssetBytes {
            showStatus(.init(
                kind: .error,
                message: "无法\(action)：单张参考图超过工程格式的安全资产上限"
            ))
            return false
        }
        var otherDocuments = bootstrap.metalContext.resourceLedger.refresh(excluding: self)
        let referenceBytes = currentReferenceImageByteCounts(
            replacingSlotID: slotID,
            with: referenceImageAsset
        )
        let sources = EditableSourceAsset.byteCounts(workspace.document.editableSourceAssets + additionalEditableSources)
        let pixels = saturatingMultiply(workspace.document.canvasSize.width, by: workspace.document.canvasSize.height)
        let growth = saturatingMultiply(pixels, by: additionalPaintLayers * workspace.document.colorStandard.pixelFormat.encoding.bytesPerPixel + additionalMasks)
        func assess() -> DocumentResourceAssessment { bootstrap.documentResourceBudgetPolicy.assess(
            canvasSize: workspace.document.canvasSize,
            paintLayerCount: workspace.document.paintLayers.count + additionalPaintLayers,
            maskCount: workspace.document.paintLayers.filter { $0.mask != nil }.count + additionalMasks,
            savedSnapshotCount: savedSnapshots.count + additionalSavedSnapshots,
            knownSnapshotByteCounts: savedSnapshots.map { $0.snapshot.pixelData.count },
            referenceImageBytes: referenceBytes.archive,
            referenceImageResidentBytes: referenceBytes.resident,
            historyResidentBytes: bootstrap.historyController.residentByteCount,
            additionalWorkingBytes: additionalWorkingBytes,
            pixelFormat: workspace.document.colorStandard.pixelFormat,
            allocatedLayerBytes: saturatingAdd(bootstrap.layerSurfaceStore.allocatedPixelBytes, growth),
            measuredGPUResidentBytes: saturatingAdd(bootstrap.metalContext.device.currentAllocatedSize, growth),
            reservedWorkingBytes: bootstrap.metalContext.workingResourceBudget.reservedBytes,
            editableSourceBytes: sources.archive,
            editableSourceResidentBytes: sources.resident,
            otherDocumentResidentBytes: otherDocuments
        ) }
        var assessment = assess()
        if assessment.isSupported { return true }
        // Retry after reclaiming only reproducible caches. An admission check never removes undo.
        bootstrap.textureSerializer.trimStagingPool(toMaxResidentBytes: 0)
        bootstrap.canvasPresenter.purgeIdleCaches()
        bootstrap.persistenceController.purgeSaveResourceCache()
        bootstrap.strokeEngine.purgeTransientPreviewTexturesIfIdle()
        patternPlacementTextureCache.removeAllObjects()
        otherDocuments = bootstrap.metalContext.resourceLedger.refresh(excluding: self)
        assessment = assess()
        if assessment.isSupported { return true }

        let peak = ByteCountFormatter.string(
            fromByteCount: Int64(clamping: assessment.footprint.estimatedSavePeakBytes),
            countStyle: .memory
        )
        showStatus(.init(
            kind: .error,
            message: "无法\(action)：\(assessment.rejectionReason ?? "超出安全资源范围")（预计保存峰值 \(peak)）"
        ))
        return false
    }

    private func currentReferenceImageByteCounts(
        replacingSlotID: Int? = nil,
        with replacementAsset: ReferenceImageAsset? = nil
    ) -> (archive: Int, resident: Int) {
        referenceImageSlots.reduce(into: (archive: 0, resident: 0)) { total, slot in
            let asset = slot.id == replacingSlotID ? replacementAsset : slot.asset
            guard let asset else { return }
            total.resident = saturatingAdd(total.resident, asset.rgbaPixels.count)
            if let encodedCount = asset.encodedImageData?.count {
                total.archive = saturatingAdd(total.archive, encodedCount)
                total.resident = saturatingAdd(total.resident, encodedCount)
            }
        }
    }

    func currentLiveSurfaceByteCount() -> Int {
        let pixels = saturatingMultiply(
            workspace.document.canvasSize.width,
            by: workspace.document.canvasSize.height
        )
        let paintBytes = saturatingMultiply(
            saturatingMultiply(pixels, by: workspace.document.paintLayers.count),
            by: workspace.document.colorStandard.pixelFormat.encoding.bytesPerPixel
        )
        let maskBytes = saturatingMultiply(
            pixels,
            by: workspace.document.paintLayers.filter { $0.mask != nil }.count
        )
        return saturatingAdd(paintBytes, maskBytes)
    }

    func currentProcessInteractiveResidentByteCount() -> Int {
        let otherDocuments = bootstrap.metalContext.resourceLedger.refresh(excluding: self)
        let referenceBytes = currentReferenceImageByteCounts()
        return bootstrap.documentResourceBudgetPolicy.assess(
            canvasSize: workspace.document.canvasSize,
            paintLayerCount: workspace.document.paintLayers.count,
            maskCount: workspace.document.paintLayers.filter { $0.mask != nil }.count,
            savedSnapshotCount: savedSnapshots.count,
            knownSnapshotByteCounts: savedSnapshots.map { $0.snapshot.pixelData.count },
            referenceImageBytes: referenceBytes.archive,
            referenceImageResidentBytes: referenceBytes.resident,
            historyResidentBytes: bootstrap.historyController.residentByteCount,
            pixelFormat: workspace.document.colorStandard.pixelFormat,
            allocatedLayerBytes: bootstrap.layerSurfaceStore.allocatedPixelBytes,
            measuredGPUResidentBytes: bootstrap.metalContext.device.currentAllocatedSize,
            reservedWorkingBytes: bootstrap.metalContext.workingResourceBudget.reservedBytes,
            editableSourceBytes: workspace.document.editableSourceByteCounts.archive,
            editableSourceResidentBytes: workspace.document.editableSourceByteCounts.resident,
            otherDocumentResidentBytes: otherDocuments
        ).footprint.estimatedInteractiveResidentBytes
    }

    func saturatingMultiply(_ lhs: Int, by rhs: Int) -> Int {
        guard lhs >= 0, rhs >= 0 else { return Int.max }
        let (value, overflow) = lhs.multipliedReportingOverflow(by: rhs)
        return overflow ? Int.max : value
    }

    func saturatingAdd(_ lhs: Int, _ rhs: Int) -> Int {
        guard lhs >= 0, rhs >= 0 else { return Int.max }
        let (value, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? Int.max : value
    }
}
