import SwiftUI

struct WorkspaceCommand: Identifiable {
    let id: String
    let title: String
    let category: String
    var shortcut = ""
    var unavailableReason: String?
    let action: () -> Void
    var keyboardShortcut: KeyboardShortcut? {
        guard let key = shortcut.last else { return nil }
        var modifiers: EventModifiers = []
        if shortcut.contains("⌘") { modifiers.insert(.command) }
        if shortcut.contains("⇧") { modifiers.insert(.shift) }
        return KeyboardShortcut(KeyEquivalent(Character(key.lowercased())), modifiers: modifiers)
    }
}

struct WorkspaceCommandButton: View {
    let command: WorkspaceCommand
    var body: some View {
        Button(command.title, action: command.action)
            .keyboardShortcut(command.keyboardShortcut)
            .disabled(command.unavailableReason != nil)
            .help(command.unavailableReason ?? command.title)
    }
}

extension WorkspaceViewModel {
    var isWorkflowAdjustmentActive: Bool { hasModalEditSession || branches.importDraft != nil || layerExchange.isBusy }

    var commandRoot: WorkspaceViewModel { commandHost ?? self }
    var commandEditingTarget: WorkspaceViewModel { commandRoot.ideationActiveBranchViewModel ?? commandRoot }

    private func commandTarget(_ id: String) -> WorkspaceViewModel {
        ["new", "open", "save", "saveAs", "compatibleCopy", "export"].contains(id) ? commandRoot : commandEditingTarget
    }

    func command(_ id: String) -> WorkspaceCommand? { searchableCommands.first { $0.id == id } }
    func performCommand(_ id: String) {
        guard commandRoot.isSessionActive else { return }
        let target = commandTarget(id)
        guard let command = target.localCommands.first(where: { $0.id == id }), command.unavailableReason == nil else { return }
        command.action()
    }

    // Presentation and execution use the same resolver. Actions revalidate at execution time,
    // after a command-search sheet dismisses or the active branch/document changes.
    var searchableCommands: [WorkspaceCommand] {
        let hostItems = commandRoot.localCommands
        let editorItems = Dictionary(uniqueKeysWithValues: commandEditingTarget.localCommands.map { ($0.id, $0) })
        return hostItems.compactMap { prototype in
            let item = commandTarget(prototype.id) === commandRoot ? prototype : (editorItems[prototype.id] ?? prototype)
            return WorkspaceCommand(id: item.id, title: item.title, category: item.category,
                shortcut: item.shortcut, unavailableReason: commandRoot.isSessionActive ? item.unavailableReason : "文档已不在前台",
                action: { [weak self] in self?.performCommand(item.id) })
        }
    }

    private var localCommands: [WorkspaceCommand] {
        let selected = workspace.selection.committedShape != nil
        let draftBlocked = isWorkflowAdjustmentActive
        let noSelection: String? = isTransformingSelection ? "请先结束变形" : (!selected ? "需要先建立选区" : nil)
        let persistenceBlock = documentPersistenceBlockReason(action: "操作文件")
        let commands: [WorkspaceCommand] = [
            .init(id: "new", title: "新建画布", category: "文件", shortcut: "⌘N", unavailableReason: persistenceBlock, action: presentNewCanvasSheet),
            .init(id: "open", title: "打开工程", category: "文件", shortcut: "⌘O", unavailableReason: persistenceBlock, action: openProject),
            .init(id: "save", title: "保存工程", category: "文件", shortcut: "⌘S", unavailableReason: persistenceBlock, action: { self.saveProject() }),
            .init(id: "saveAs", title: "另存为…", category: "文件", shortcut: "⇧⌘S", unavailableReason: persistenceBlock, action: { self.saveProject(asNewFile: true) }),
            .init(id: "compatibleCopy", title: "导出旧版兼容工程副本…", category: "文件", unavailableReason: persistenceBlock, action: { self.exportCompatibleProjectCopy() }),
            .init(id: "export", title: "导出图像", category: "文件", shortcut: "⌘E", unavailableReason: persistenceBlock, action: presentRasterExportSheet),
            .init(id: "undo", title: "撤销", category: "编辑", shortcut: "⌘Z", unavailableReason: canUndo || hasPendingBrushEdits || hasModalEditSession ? nil : "没有可撤销操作", action: undo),
            .init(id: "redo", title: "重做", category: "编辑", shortcut: "⇧⌘Z", unavailableReason: canRedo ? nil : "没有可重做操作", action: redo),
            .init(id: "transform", title: "移动与自由变形", category: "编辑", shortcut: ToolSidebarGroup.group(containing: .freeTransform).flatMap { shortcutSettings.shortcutKey(for: $0) } ?? "", action: { self.selectTool(.freeTransform) }),
            .init(id: "newLayer", title: "新建绘画图层", category: "图层", action: { self.addLayer() }),
            .init(id: "duplicate", title: "复制当前图层", category: "图层", action: duplicateActiveLayer),
            .init(id: "mergeDown", title: "向下合并", category: "图层", unavailableReason: canMergeDown ? nil : "需要下方可合并图层", action: mergeActiveLayerDown),
            .init(id: "mergeVisible", title: "合并可见图层", category: "图层", unavailableReason: canMergeVisible ? nil : "需要多个可合并图层", action: mergeVisibleLayers),
            .init(id: "mask", title: "添加显示全部蒙版", category: "图层", unavailableReason: workspace.document.layer(workspace.document.activeLayerID)?.mask == nil ? nil : "当前图层已有蒙版", action: { self.addMaskToActiveLayer() }),
            .init(id: "maskEdit", title: "编辑图层蒙版", category: "图层", unavailableReason: workspace.document.layer(workspace.document.activeLayerID)?.mask == nil ? "当前图层没有蒙版" : nil, action: beginEditingActiveLayerMask),
            .init(id: "content", title: "编辑图层内容", category: "图层", action: stopEditingLayerMask),
            .init(id: "clearSelection", title: "取消选区", category: "选区", shortcut: "⌘D", unavailableReason: noSelection, action: clearSelection),
            .init(id: "invert", title: "反选", category: "选区", unavailableReason: noSelection, action: invertSelection),
            .init(id: "feather", title: "羽化选区", category: "选区", unavailableReason: noSelection, action: { self.beginSelectionRefinementPreview(.feather) }),
            .init(id: "expand", title: "扩展选区", category: "选区", unavailableReason: noSelection, action: { self.beginSelectionRefinementPreview(.expand) }),
            .init(id: "contract", title: "收缩选区", category: "选区", unavailableReason: noSelection, action: { self.beginSelectionRefinementPreview(.contract) }),
            .init(id: "fill", title: "填充选区", category: "选区", shortcut: "⇧⌘F", unavailableReason: noSelection, action: fillSelectionContents),
            .init(id: "fit", title: "适合窗口", category: "视图", shortcut: "⌘0", action: resetViewport),
            .init(id: "actualSize", title: "实际像素", category: "视图", shortcut: "⌘1", action: setCanvasToActualPixels),
            .init(id: "zoomIn", title: "放大画布", category: "视图", shortcut: "⌘=", action: zoomIn),
            .init(id: "zoomOut", title: "缩小画布", category: "视图", shortcut: "⌘-", action: zoomOut),
            .init(id: "snapshot", title: "保存画布快照", category: "视图", action: requestSnapshotSavePrimaryAction),
            .init(id: "compare", title: "快照对比", category: "视图", unavailableReason: savedSnapshotCount == 0 ? "需要先保存快照" : nil, action: requestOpenSnapshotCompare)
        ]
        return commands.filter { command in
            guard isSimplePainting else { return true }
            switch command.id {
            case "new", "open", "save", "saveAs", "compatibleCopy", "export", "undo", "redo", "clearSelection",
                 "fit", "actualSize", "zoomIn", "zoomOut", "newLayer", "duplicate":
                return true
            case "transform": return simplePaintingAllows(.freeTransform)
            default: return false
            }
        }.map { command in
            var result = command
            if isSimplePainting && ["newLayer", "duplicate"].contains(command.id) && !canAddSimplePaintingLayer {
                result.unavailableReason = "已达到简易配置的图层上限"
            }
            if draftBlocked && !["undo", "redo", "fit", "actualSize", "zoomIn", "zoomOut"].contains(command.id) { result.unavailableReason = "请先应用或取消调整" }
            return result
        }
    }
}

struct CommandSearchSheet: View {
    @Environment(\.interfacePalette) private var palette
    @ObservedObject var viewModel: WorkspaceViewModel
    @ObservedObject private var shortcuts: AppShortcutSettingsStore
    init(viewModel: WorkspaceViewModel) { self.viewModel = viewModel; self.shortcuts = viewModel.shortcutSettings }
    @State private var query = ""
    @FocusState private var focused: Bool
    @Environment(\.dismiss) private var dismiss
    private var matches: [WorkspaceCommand] {
        viewModel.searchableCommands.filter { query.isEmpty || ($0.title + $0.category).localizedCaseInsensitiveContains(query) }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                TextField("搜索命令，例如羽化、合并、蒙版", text: $query)
                    .textFieldStyle(.roundedBorder).focused($focused)
                    .onSubmit { if let command = matches.first(where: { $0.unavailableReason == nil }) { run(command) } }
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            ScrollView {
                LazyVStack(spacing: 5) {
                    ForEach(matches) { command in
                        Button { run(command) } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(command.title).fontWeight(.medium)
                                    Text(command.unavailableReason ?? command.category).font(.caption).foregroundStyle(palette.muted)
                                }
                                Spacer()
                                Text(command.shortcut).foregroundStyle(palette.muted)
                            }.padding(9).frame(maxWidth: .infinity, alignment: .leading)
                                .background(palette.raised, in: RoundedRectangle(cornerRadius: 7))
                        }.buttonStyle(.plain).disabled(command.unavailableReason != nil)
                    }
                    if matches.isEmpty { Text("没有匹配的命令").padding() }
                }
            }.frame(height: 350)
        }.padding(20).frame(width: 480).background(palette.dialog)
            .onAppear { focused = true }
    }
    private func run(_ command: WorkspaceCommand) {
        guard command.unavailableReason == nil else { return }
        dismiss()
        // Finish dismissal before opening another sheet or native file panel.
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(200))
            viewModel.performCommand(command.id)
        }
    }
}

/// This single-window app has its document controller before menu construction.
/// Observing it directly avoids initially empty replacement groups while scene focus
/// is unavailable, and updates both the target and availability when tabs change.
struct ArtFlexMenuItems: View {
    @ObservedObject var documents: DocumentSessionController
    let section: WorkspaceMenuSection
    var body: some View {
        ArtFlexDocumentMenuItems(host: documents.active, documents: documents, section: section)
    }
}

enum WorkspaceMenuSection { case file, save, history, editing, layers, selection, view }

private struct ArtFlexDocumentMenuItems: View {
    @ObservedObject var host: WorkspaceViewModel
    let documents: DocumentSessionController
    let section: WorkspaceMenuSection
    var body: some View {
        if let session = host.ideationSession {
            ArtFlexIdeationMenuItems(host: host, documents: documents, session: session, section: section)
        } else {
            ArtFlexWorkspaceMenuItems(host: host, editor: host, documents: documents, section: section)
        }
    }
}

private struct ArtFlexIdeationMenuItems: View {
    let host: WorkspaceViewModel
    let documents: DocumentSessionController
    @ObservedObject var session: IdeationSessionState
    let section: WorkspaceMenuSection
    var body: some View {
        ArtFlexWorkspaceMenuItems(host: host, editor: session.activeBranchViewModel, documents: documents, section: section)
    }
}

private struct ArtFlexWorkspaceMenuItems: View {
    @ObservedObject var host: WorkspaceViewModel
    @ObservedObject var editor: WorkspaceViewModel
    var documents: DocumentSessionController? = nil
    let section: WorkspaceMenuSection
    var body: some View {
        switch section {
        case .file:
            command("new", host)
            command("open", host)
            Menu("打开最近工程") { RecentProjectsMenu(model: host) }
            if !host.isSimplePainting {
                Button("导入分层工程（ORA）…") { host.layerExchange.present(.importing) }
                Button("导出分层工程（ORA）…") { host.layerExchange.present(.exporting) }
                Button("管理保存的方案…") { host.branches.isPresented = true }
            }
            if let documents {
                Button("关闭当前文档") {
                    guard !PerformanceDiagnosticsWindow.returnToCanvasIfKey() else { return }
                    documents.close(documents.activeID)
                }.keyboardShortcut("w", modifiers: .command)
                Button("恢复其他未完成文档…") { documents.presentRecoveryBrowser() }
                if !host.isSimplePainting {
                    Menu("复制当前图层到文档") {
                        ForEach(documents.sessions.filter { $0.id != documents.activeID && !$0.model.isSimplePainting }) { session in
                            Button(session.model.workspace.document.metadata.name) { documents.copyActiveLayer(to: session.id) }
                        }
                    }.disabled(documents.sessions.count < 2 || documents.isTransferring)
                }
            }
        case .save:
            command("save", host)
            command("saveAs", host)
            command("compatibleCopy", host)
            Divider()
            command("export", host)
        case .history:
            command("undo", editor)
            command("redo", editor)
        case .editing:
            if !editor.isSimplePainting {
                Button("合并拷贝") { editor.copyMergedPixels() }.keyboardShortcut("c", modifiers: [.command, .shift])
            }
            Button("删除选区内容") { editor.deleteSelectionOrActiveLayer() }.keyboardShortcut(.delete, modifiers: [])
                .disabled(editor.isTransformingSelection || editor.isWorkflowAdjustmentActive)
            Divider()
            if editor.simplePaintingAllows(.freeTransform) {
                Button("应用变形") { editor.applySelectionTransform() }.disabled(!editor.isTransformingSelection)
                Button("取消变形") { editor.cancelSelectionTransform() }.disabled(!editor.isTransformingSelection)
            }
            if !editor.isSimplePainting {
                Button("搜索命令…") { editor.isCommandSearchPresented = true }.keyboardShortcut("p", modifiers: [.command, .shift])
            }
        case .layers:
            category("图层")
            if !editor.isSimplePainting {
                Button("盖印图层") { editor.stampVisibleLayers() }.keyboardShortcut("e", modifiers: [.command, .option, .shift]).disabled(editor.isWorkflowAdjustmentActive)
            }
        case .selection:
            command("clearSelection", editor)
            command("fill", editor)
            ForEach(editor.searchableCommands.filter { $0.category == "选区" && $0.id != "clearSelection" && $0.id != "fill" }) { command in
                WorkspaceCommandButton(command: command)
            }
            if !editor.isSimplePainting {
                Button("填充套索内容") { editor.fillLassoContents() }.disabled(editor.isWorkflowAdjustmentActive)
                Button("擦除套索内容") { editor.eraseLassoContents() }.disabled(editor.isWorkflowAdjustmentActive)
            }
        case .view:
            command("fit", editor)
            command("zoomIn", editor)
            command("zoomOut", editor)
            if !host.isSimplePainting {
                Divider()
                Toggle("同稿双视图", isOn: $host.showsDualCanvas)
                Button("颜色管理与校样…") { host.isColorManagementPresented = true }
                Button("绘画性能诊断…") { PerformanceDiagnosticsWindow.show() }
            }
        }
    }
    @ViewBuilder private func command(_ id: String, _ model: WorkspaceViewModel) -> some View {
        if let item = model.command(id) { WorkspaceCommandButton(command: item) }
    }
    @ViewBuilder private func category(_ category: String) -> some View {
        ForEach(editor.searchableCommands.filter { $0.category == category }) { command in
            WorkspaceCommandButton(command: command)
        }
    }
}
