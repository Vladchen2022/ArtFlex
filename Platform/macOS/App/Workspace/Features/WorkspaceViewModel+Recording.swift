import AppKit

struct TimelapseDocumentContext: Equatable {
    let documentID: UUID
    let documentName: String
    let documentFileURL: URL?
}

extension WorkspaceViewModel {
    var timelapseRecorder: TimelapseRecorderController {
        bootstrap.timelapseRecorder
    }

    var drawingStatsController: DrawingStatsController {
        bootstrap.drawingStatsController
    }

    var savedSnapshotCount: Int {
        savedSnapshots.count
    }

    var isSnapshotCompareActive: Bool {
        snapshotCompareSession != nil
    }

    func chooseTimelapseOutputDirectory(startAfterSelection: Bool = false) {
        guard !timelapseRecorder.isRecording, !timelapseRecorder.isBusy else {
            showStatus(.init(kind: .info, message: "请先停止录制并等待写入完成，再更换录像目录"))
            return
        }
        guard !isChoosingTimelapseDirectory else { return }
        isChoosingTimelapseDirectory = true
        bootstrap.filePanelService.presentDirectorySelectionPanel(
            title: "选择录像数据文件夹",
            prompt: "选择文件夹"
        ) { [weak self] url in
            guard let self else { return }
            self.isChoosingTimelapseDirectory = false
            guard let url else {
                self.showStatus(.init(kind: .info, message: "已取消选择录像目录"))
                return
            }
            self.timelapseRecorder.outputDirectory = url
            self.syncTimelapseDocumentContext()
            self.showStatus(.init(kind: .success, message: "已设置录像目录：\(url.lastPathComponent)"))
            if startAfterSelection && !self.timelapseRecorder.isRecording {
                self.toggleTimelapseRecording()
            }
        }
    }

    func toggleTimelapseRecording() {
        guard snapshotCompareSession == nil else {
            showStatus(.init(kind: .info, message: "快照对比期间录像已暂停"))
            return
        }
        guard ideationSession == nil else {
            showStatus(.init(kind: .info, message: "方案试探期间录像已暂停"))
            return
        }

        if timelapseRecorder.isRecording {
            _ = flushBrushEditingBoundary(reason: "stopTimelapse")
            timelapseRecorder.stopRecording(suppressAutoStart: true)
            if let failure = timelapseRecorder.lastFailureMessage {
                showStatus(.init(kind: .error, message: failure))
            } else {
                showStatus(.init(kind: .info, message: timelapseRecorder.isBusy ? "已停止录制，正在保存最后画面" : "已停止录制"))
            }
            return
        }

        if timelapseRecorder.outputDirectory == nil {
            chooseTimelapseOutputDirectory(startAfterSelection: true)
            return
        }

        do {
            _ = flushBrushEditingBoundary(reason: "startTimelapse")
            let sessionDirectory = try timelapseRecorder.startRecording(
                documentName: workspace.document.metadata.name,
                documentFileURL: currentProjectURL
            )
            showStatus(.init(kind: .success, message: "已开始录制：\(sessionDirectory.lastPathComponent)"))
        } catch {
            showStatus(.init(kind: .error, message: error.localizedDescription))
        }
    }

    func exportTimelapseVideo(fps: Int) {
        syncTimelapseDocumentContext()
        guard timelapseRecorder.canExportVideo, let session = timelapseRecorder.currentSessionDirectory else {
            showStatus(.init(kind: .info, message: "当前没有可导出的视频帧"))
            return
        }

        let defaultName = "\(workspace.document.metadata.name)-timelapse"
        bootstrap.filePanelService.presentVideoExportPanel(defaultName: defaultName) { [weak self] outputURL in
            guard let self else { return }
            guard let outputURL else {
                self.showStatus(.init(kind: .info, message: "已取消导出视频"))
                return
            }
            guard self.timelapseRecorder.currentSessionDirectory == session else {
                self.showStatus(.init(kind: .info, message: "当前录像已切换，请重新选择要导出的视频"))
                return
            }
            self.timelapseRecorder.exportCurrentSessionVideo(
                to: outputURL,
                fps: fps,
                leadInSeconds: self.timelapseRecorder.exportLeadInSeconds,
                tailHoldSeconds: self.timelapseRecorder.exportTailHoldSeconds
            ) { [weak self] result in
                guard let self else { return }
                Task { @MainActor in
                    switch result {
                    case .success(let url):
                        self.showStatus(.init(kind: .success, message: "已导出视频：\(url.lastPathComponent)"))
                    case .failure(let error):
                        self.showStatus(.init(kind: .error, message: error.localizedDescription))
                    }
                }
            }
        }
    }

    func revealTimelapseSessionInFinder() {
        syncTimelapseDocumentContext()
        let session = timelapseRecorder.currentSessionDirectory
        let existingSession = session.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
        guard let url = existingSession ?? timelapseRecorder.outputDirectory else {
            showStatus(.init(kind: .info, message: "当前还没有录像目录"))
            return
        }
        bootstrap.filePanelService.revealInFinder(url)
    }

    func openLastExportedTimelapseVideo() {
        guard let url = timelapseRecorder.lastExportedVideoURL else {
            showStatus(.init(kind: .info, message: "当前没有可打开的导出视频"))
            return
        }
        _ = bootstrap.filePanelService.openURL(url)
    }

    func displayedTool(for group: ToolSidebarGroup) -> ToolKind {
        toolGroupSurfaceTools[group.id] ?? group.defaultTool
    }

    func sidebarDisplayedTool(for group: ToolSidebarGroup) -> ToolKind {
        group.id == "lasso-fill" ? .lassoFill : displayedTool(for: group)
    }

    func syncTimelapseDocumentContext() {
        // The published UI snapshot may still describe the previous document here.
        let document = bootstrap.workspaceStore.state.document
        let context = TimelapseDocumentContext(
            documentID: document.metadata.drawingStatsID,
            documentName: document.metadata.name,
            documentFileURL: currentProjectURL
        )
        guard context != lastSyncedTimelapseDocumentContext else { return }
        timelapseRecorder.syncCurrentDocument(
            documentName: context.documentName,
            documentFileURL: context.documentFileURL
        )
        lastSyncedTimelapseDocumentContext = context
#if DEBUG
        debugTimelapseDocumentContextSyncCount += 1
#endif
    }

    func syncDrawingStatsDocumentContext() {
        drawingStatsController.syncCurrentDocument(
            id: workspace.document.metadata.drawingStatsID,
            name: workspace.document.metadata.name,
            accumulatedPaintingTime: workspace.document.metadata.accumulatedPaintingTime
        )
    }

    private func syncCommittedDrawingStatsIntoActiveDocumentMetadata() {
        let committedTime = drawingStatsController.currentDocumentAccumulatedPaintingTime
        guard workspace.document.metadata.accumulatedPaintingTime != committedTime else {
            return
        }

        bootstrap.workspaceStore.updateDocument { document in
            document.metadata.accumulatedPaintingTime = committedTime
        }
        refreshDrawingTimeMetadata()
    }

    func pauseDrawingStatsTracking() {
        drawingStatsController.pauseTracking()
        syncCommittedDrawingStatsIntoActiveDocumentMetadata()
    }

    func recordDrawingActivityIfNeeded() {
        guard !isApplyingMirroredIdeationOperation else { return }
        drawingStatsController.recordPaintingActivity()
    }

    func showDrawingStatsMilestone(_ milestone: DrawingStatsMilestone) {
        showStatus(.init(kind: .success, message: "绘画里程碑：\(milestone.title)"))
    }
}
