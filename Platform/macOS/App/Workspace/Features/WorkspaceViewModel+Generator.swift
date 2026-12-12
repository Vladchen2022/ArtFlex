import AppKit
@preconcurrency import Metal

extension WorkspaceViewModel {
    func setGeneratorKind(_ kind: GeneratorKind) {
        guard flushBrushEditingBoundary(reason: "generator.switch") else { return }
        strokeResetToken &+= 1
        let support = GeneratorFeatureSupport.support(for: kind)
        isGeneratorStrokeModeEnabled = support.supports(.directStroke)
        isGeneratorRegionSelectionArmed = false
        generatorStrokeSession = .init(kind: kind)
        bootstrap.workspaceStore.updateGenerator { generator in
            generator.kind = kind
        }
        bootstrap.workspaceStore.updateToolSession { session in
            session.activeTool = .brush
        }
        refresh()
        let message = support.supports(.directStroke)
            ? "已切换到\(kind.displayName)，可直接绘制或使用区域生成"
            : "已切换到\(kind.displayName)，请使用圈选区域生成"
        showStatus(.init(kind: .info, message: message))
    }

    func exitGeneratorMode(showFeedback: Bool = true) {
        guard isGeneratorStrokeModeEnabled || isGeneratorRegionSelectionArmed else { return }
        guard flushBrushEditingBoundary(reason: "Generator.change") else { return }
        isGeneratorStrokeModeEnabled = false
        isGeneratorRegionSelectionArmed = false
        generatorStrokeSession = .init()
        if workspace.toolSession.activeTool == .lassoSelection {
            bootstrap.workspaceStore.updateToolSession { session in
                session.activeTool = .brush
            }
        }
        refreshLightweight()
        if showFeedback {
            showStatus(.init(kind: .info, message: "已退出生成器"))
        }
    }

    func setGeneratorScale(_ scale: Float) {
        bootstrap.workspaceStore.updateGenerator { generator in
            generator.density = min(max(scale, 0), 1)
        }
        refresh()
    }

    func setGeneratorOpacity(_ opacity: Float) {
        bootstrap.workspaceStore.updateGenerator { generator in
            generator.opacity = min(max(opacity, 0.05), 1)
        }
        refresh()
    }

    func setGeneratorDensity(_ density: Float) {
        bootstrap.workspaceStore.updateGenerator { generator in
            generator.density = min(max(density, 0), 1)
        }
        refresh()
    }

    func setGeneratorDrift(_ drift: Float) {
        bootstrap.workspaceStore.updateGenerator { generator in
            generator.drift = min(max(drift, 0), 1)
        }
        refresh()
    }

    func setGeneratorBranch(_ branch: Float) {
        bootstrap.workspaceStore.updateGenerator { generator in
            generator.branch = min(max(branch, 0), 1)
        }
        refresh()
    }

    func beginGeneratorRegionSelection() {
        isGeneratorRegionSelectionArmed = true
        isGeneratorStrokeModeEnabled = false
        generatorStrokeSession = .init(kind: workspace.generator.kind)
        bootstrap.workspaceStore.updateToolSession { session in
            session.activeTool = .lassoSelection
        }
        refresh()
        showStatus(.init(kind: .info, message: "请在画布上圈选区域以生成\(workspace.generator.kind.displayName)"))
    }

    func setSelectedColor(_ color: RGBAColor) {
        ideationBranchActivityHandler?()
        bootstrap.workspaceStore.updateToolSession { session in
            session.commitSelectedColor(color)
        }
        refreshLightweight()
    }

    func applyGeneratorToActiveLayer(clearSelectionAfterApply: Bool = false) {
        guard flushBrushEditingBoundary(reason: "generator.apply") else { return }
        guard let layerID = bootstrap.interactionController.activeEditableLayerID() else {
            showStatus(.init(kind: .info, message: "当前图层已锁定"))
            return
        }

        guard
            let surfaceID = bootstrap.layerSurfaceStore.surfaceID(for: layerID),
            let texture = bootstrap.layerSurfaceStore.readTexture(for: surfaceID)
        else {
            showStatus(.init(kind: .error, message: "无法访问当前图层"))
            return
        }

        let generator = workspace.generator
        let canvasSize = CanvasSize(width: texture.width, height: texture.height)
        let targetShape = workspace.selection.committedShape?.clamped(to: canvasSize)
        let selectedColor = workspace.toolSession.selectedColor
        let generatorColor = resolvedGeneratorColor(from: selectedColor)
        do {
            let bounds = targetShape?.bounds ?? CanvasRect(
                origin: CanvasPoint(x: 0, y: 0),
                size: CanvasPoint(
                    x: Double(texture.width),
                    y: Double(texture.height)
                )
            )

            let minX = max(Int(bounds.minX.rounded(.down)), 0)
            let minY = max(Int(bounds.minY.rounded(.down)), 0)
            let maxX = min(Int(bounds.maxX.rounded(.up)), texture.width)
            let maxY = min(Int(bounds.maxY.rounded(.up)), texture.height)

            guard minX < maxX, minY < maxY else {
                showStatus(.init(kind: .info, message: "生成区域为空"))
                return
            }

            let snapshot = try bootstrap.textureSerializer.snapshot(
                texture: texture,
                originX: minX,
                originY: minY,
                width: maxX - minX,
                height: maxY - minY
            )
            let version = documentSession.version
            let sourceCursor = bootstrap.layerSurfaceStore.changeJournal(for: .init(layerID: layerID, kind: .content)).cursor
            showStatus(.init(kind: .info, message: "正在生成\(generator.kind.displayName)…"))
            rasterJobs.submit(.generator) { cancellation in
                var bytes = [UInt8](snapshot.pixelData)
                let summary = GeneratorRegionRasterizer.apply(
                    settings: generator,
                    color: generatorColor,
                    targetShape: targetShape,
                    originX: minX,
                    originY: minY,
                    width: snapshot.width,
                    height: snapshot.height,
                    bytesPerRow: snapshot.bytesPerRow,
                    bytes: &bytes,
                    encoding: snapshot.encoding, cancellation: cancellation
                )
                return (summary, Data(bytes))
            } publish: { [weak self] result in
                guard let self else { return }
                guard result.0.touchedPixelCount > 0 else {
                    self.showStatus(.init(kind: .info, message: "生成区域内没有可绘制像素"))
                    return
                }
                guard self.documentSession.version == version,
                      self.bootstrap.layerSurfaceStore.readTexture(for: surfaceID) === texture,
                      self.bootstrap.layerSurfaceStore.changeJournal(for: .init(layerID: layerID, kind: .content)).cursor == sourceCursor,
                      self.bootstrap.workspaceStore.state.document.activeLayerID == layerID,
                      self.bootstrap.workspaceStore.state.selection.committedShape == targetShape
                else {
                    self.showStatus(.init(kind: .info, message: "画布状态已变化，已取消过期生成结果"))
                    return
                }

                let updatedSnapshot = LayerTextureSnapshot(
                    width: snapshot.width,
                    height: snapshot.height,
                    bytesPerRow: snapshot.bytesPerRow,
                    pixelData: result.1, encoding: snapshot.encoding
                )
                do {
#if DEBUG
                    guard !self.debugPreventsPixelEditPreparation else { return }
#endif
                    let region = PixelRegion(originX: minX, originY: minY, width: snapshot.width, height: snapshot.height)
                    let stagedEdit = try self.bootstrap.layerSurfaceStore.preparePixelEdit(for: surfaceID, region: region)
                    try self.bootstrap.textureSerializer.restore(
                        snapshot: updatedSnapshot,
                        into: stagedEdit.texture,
                        destinationX: minX,
                        destinationY: minY
                    )
#if DEBUG
                    guard !self.debugRejectsPixelEditCompletion else { return }
#endif
                    guard self.bootstrap.layerSurfaceStore.canPublish(stagedEdit),
                          self.checkpointHistoryIfPossible(operationKind: "generator.\(generator.kind.rawValue)",
                              candidateChangedLayerIDs: [layerID], captureMode: .inPlaceChangedLayers([layerID]), pixelRegion: region),
                          self.bootstrap.layerSurfaceStore.publish(stagedEdit) else { return }
                    self.bootstrap.layerSurfaceStore.compactTexture(for: surfaceID)
                } catch {
                    self.showStatus(.init(kind: .error, message: error.localizedDescription))
                    return
                }
                if clearSelectionAfterApply {
                    self.bootstrap.workspaceStore.updateSelection { selection in
                        selection.anchorPoint = nil
                        selection.activeKind = nil
                        selection.committedShape = nil
                        selection.inProgressShape = nil
                    }
                    self.isGeneratorStrokeModeEnabled = false
                    self.isGeneratorRegionSelectionArmed = true
                    self.bootstrap.workspaceStore.updateToolSession { session in
                        session.activeTool = .lassoSelection
                    }
                }
                self.refresh(invalidatedLayerIDs: [layerID])
                self.noteCanvasContentChanged(changedLayerIDs: [layerID])
                self.showStatus(.init(
                    kind: .success,
                    message: clearSelectionAfterApply
                        ? "已应用\(generator.kind.displayName)，可继续圈选下一区域"
                        : "已应用\(generator.kind.displayName)生成器"
                ))
            }
        } catch {
            showStatus(.init(kind: .error, message: error.localizedDescription))
        }
    }

    func resolvedGeneratorColor(from color: RGBAColor) -> RGBAColor {
        return color
    }
}
