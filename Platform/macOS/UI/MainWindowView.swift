import SwiftUI

struct MainWindowView: View {
    @Environment(\.interfacePalette) private var palette
    @ObservedObject var viewModel: WorkspaceViewModel
    let presentationState: AppPresentationState
    let onCanvasReady: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            if let snapshotCompareSession = viewModel.snapshotCompareSession {
                SnapshotCompareWorkspaceShell(
                    hostViewModel: viewModel,
                    session: snapshotCompareSession,
                    openSettings: presentationState.presentSettingsSheet
                )
            } else if let ideationSession = viewModel.ideationSession {
                IdeationWorkspaceShell(
                    hostViewModel: viewModel,
                    session: ideationSession,
                    openSettings: presentationState.presentSettingsSheet
                )
            } else {
                StandardWorkspaceShell(
                    viewModel: viewModel,
                    openSettings: presentationState.presentSettingsSheet,
                    onCanvasReady: onCanvasReady
                )
            }
        }
        .background(palette.window)
        .overlay(alignment: .top) {
            if let progress = viewModel.projectSaveProgress {
                ProjectLoadingView(progress: progress, isSaving: true, cancel: viewModel.cancelProjectSave).padding(.top, 58)
            } else if let progress = viewModel.projectOpenProgress {
                ProjectLoadingView(progress: progress, cancel: viewModel.cancelProjectOpen).padding(.top, 58)
            }
        }
        .background(
            WindowKeyboardBridge(
                keyDownHandler: handleKeyDown(_:),
                keyUpHandler: handleKeyUp(_:),
                flagsChangedHandler: handleModifierFlagsChanged(_:),
                shouldMonitorBrushSizeShortcut: {
                    activeKeyboardTarget.isBrushTipCanvasFocused
                }
            )
            .frame(width: 0, height: 0)
        )
        .sheet(isPresented: Binding(get: { activeKeyboardTarget.isCommandSearchPresented }, set: { activeKeyboardTarget.isCommandSearchPresented = $0 })) {
            CommandSearchSheet(viewModel: activeKeyboardTarget)
        }
        .sheet(isPresented: $viewModel.isNewCanvasSheetPresented, onDismiss: viewModel.dismissNewCanvasSheet) {
            NewCanvasSheetView(viewModel: viewModel)
        }
        .alert("这一步会恢复超出配置限制的图层状态", isPresented: Binding(
            get: { viewModel.simpleHistoryExitRequest != nil },
            set: { if !$0 { viewModel.simpleHistoryExitRequest = nil } }
        ), presenting: viewModel.simpleHistoryExitRequest) { direction in
            Button(direction == .undo ? "退出并撤销" : "退出并重做") {
                viewModel.exitSimplePaintingAndApplyHistory(direction)
            }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("退出简易模式后可以继续这一步历史操作。")
        }
        .sheet(item: Binding(get: { activeKeyboardTarget.editableLayerDraft }, set: { activeKeyboardTarget.editableLayerDraft = $0 })) { draft in
            EditableLayerSheet(draft: draft) { activeKeyboardTarget.editableLayerDraft = nil }
        }
        .sheet(isPresented: Binding(get: { viewModel.branches.isPresented }, set: { viewModel.branches.isPresented = $0 }), onDismiss: { viewModel.branches.didDismissShelf() }) { StoredBranchesSheet(viewModel: viewModel) }
        .sheet(item: Binding(get: { viewModel.branches.importDraft }, set: { viewModel.branches.importDraft = $0 })) { draft in
            LayerSubsetImportSheet(draft: draft) { viewModel.branches.importDraft = nil }
        }
        .sheet(isPresented: Binding(get: { viewModel.layerExchange.isPresented }, set: { viewModel.layerExchange.isPresented = $0 })) { LayerExchangeSheet(controller: viewModel.layerExchange) }
        .sheet(isPresented: $viewModel.isColorManagementPresented) { ColorManagementSheet(viewModel: viewModel) }
        .sheet(isPresented: $viewModel.isRasterExportSheetPresented) {
            RasterExportSheet(viewModel: viewModel.rasterExport)
        }
        .sheet(
            isPresented: Binding(
                get: { viewModel.patternImport.isPatternImportSheetPresented },
                set: { viewModel.patternImport.setPatternImportSheetPresented($0) }
            )
        ) {
            PatternImportSheet(viewModel: viewModel.patternImport)
        }
        .background(
            SettingsSheetPresenter(
                presentationState: presentationState,
                shortcutSettings: viewModel.shortcutSettings
            )
            .frame(width: 0, height: 0)
        )
    }

    private var activeKeyboardTarget: WorkspaceViewModel {
        if viewModel.snapshotCompareSession != nil {
            return viewModel
        }
        return viewModel.ideationActiveBranchViewModel ?? viewModel
    }

    private func handleKeyDown(_ event: NSEvent) -> Bool {
        let normalizedModifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if normalizedModifiers.isEmpty, event.keyCode == 48 {
            if !viewModel.isSimplePainting { viewModel.toggleWorkspaceChromeVisibility() }
            return true
        }
        return activeKeyboardTarget.handleKeyDown(event)
    }

    private func handleKeyUp(_ event: NSEvent) -> Bool {
        activeKeyboardTarget.handleKeyUp(event)
    }

    private func handleModifierFlagsChanged(_ event: NSEvent) -> Bool {
        activeKeyboardTarget.handleModifierFlagsChanged(event.modifierFlags)
    }
}

@MainActor
enum WorkspaceInspectorLayout {
    static func docks(width: CGFloat, simple: Bool) -> Bool {
        let inspector = simple ? SimplePaintingInspector.width : RightInspectorView.standardWidth
        let canvas: CGFloat = simple ? 360 : 900
        return width >= ToolSidebarView.standardWidth + inspector + canvas
    }
}

private struct SnapshotCompareWorkspaceShell: View {
    @Environment(\.interfacePalette) private var palette
    @ObservedObject var hostViewModel: WorkspaceViewModel
    @ObservedObject var session: SnapshotCompareSessionState
    let openSettings: () -> Void

    var body: some View {
        let chromeHidden = hostViewModel.isWorkspaceChromeHidden

        GeometryReader { proxy in
            content(chromeHidden: chromeHidden, width: proxy.size.width)
        }
    }

    private func content(chromeHidden: Bool, width: CGFloat) -> some View {
        VStack(spacing: 0) {
            if !chromeHidden {
                MainToolbarView(
                    hostViewModel: hostViewModel,
                    editingViewModel: hostViewModel,
                    openSettings: openSettings
                )
                .allowsHitTesting(false)
                .opacity(0.88)
            }

            HStack(spacing: 0) {
                if !chromeHidden {
                    ToolSidebarView(viewModel: hostViewModel, hostViewModel: hostViewModel)
                        .frame(maxHeight: .infinity, alignment: .top)
                        .overlay(alignment: .trailing) {
                            Divider()
                                .overlay(palette.divider)
                        }
                }

                SnapshotCompareGridView(
                    hostViewModel: hostViewModel,
                    session: session
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                .contentShape(Rectangle())

                // The inspector is read-only during comparison. A compact
                // window must keep the grid and its exit controls reachable.
                if !chromeHidden && WorkspaceInspectorLayout.docks(width: width, simple: false) {
                    RightInspectorView(viewModel: hostViewModel)
                        .frame(maxHeight: .infinity, alignment: .top)
                        .overlay(alignment: .leading) {
                            Divider()
                                .overlay(palette.divider)
                        }
                        .allowsHitTesting(false)
                        .opacity(0.64)
                }
            }

            if !chromeHidden {
                WorkspaceStatusBarChrome(status: hostViewModel.status)
            }
        }
    }
}

private struct StandardWorkspaceShell: View {
    @Environment(\.interfacePalette) private var palette
    @ObservedObject var viewModel: WorkspaceViewModel
    let openSettings: () -> Void
    let onCanvasReady: () -> Void
    @State private var showsCompactInspector = false

    var body: some View {
        let chromeHidden = viewModel.isWorkspaceChromeHidden

        GeometryReader { proxy in
            let inspectorWidth = viewModel.isSimplePainting ? SimplePaintingInspector.width : RightInspectorView.standardWidth
            let showsInspector = !chromeHidden && WorkspaceInspectorLayout.docks(
                width: proxy.size.width, simple: viewModel.isSimplePainting
            )
            VStack(spacing: 0) {
                if !chromeHidden {
                    MainToolbarView(
                        hostViewModel: viewModel,
                        editingViewModel: viewModel,
                        openSettings: openSettings
                    )
                }

                HStack(spacing: 0) {
                    if !chromeHidden {
                        ToolSidebarView(viewModel: viewModel, hostViewModel: viewModel)
                            .frame(maxHeight: .infinity, alignment: .top)
                            .overlay(alignment: .trailing) {
                                Divider().overlay(palette.divider)
                            }
                    }

                    HSplitView {
                        CanvasContainerView(viewModel: viewModel, onReady: onCanvasReady)
                            .frame(minWidth: 240, maxWidth: .infinity, maxHeight: .infinity)
                            .clipped().contentShape(Rectangle())
                        if viewModel.showsDualCanvas && !viewModel.isSimplePainting {
                            SecondaryCanvasView(viewModel: viewModel)
                                .frame(minWidth: 230, idealWidth: 360, maxWidth: .infinity)
                        }
                    }

                    if showsInspector {
                        inspector
                            .disabled(viewModel.selectionRefinementDraft != nil || viewModel.textureAdjustmentSettings != nil)
                            .frame(maxHeight: .infinity, alignment: .top)
                            .overlay(alignment: .leading) {
                                Divider().overlay(palette.divider)
                            }
                    }
                }

                if !chromeHidden {
                    WorkspaceStatusBarChrome(status: viewModel.status)
                }
            }
            .overlay(alignment: .topTrailing) {
                if !chromeHidden && !showsInspector {
                    Button {
                        showsCompactInspector.toggle()
                    } label: {
                        Label("检查器", systemImage: "sidebar.right")
                            .font(.system(size: 12, weight: .semibold))
                            .padding(.horizontal, 10)
                            .frame(height: 28)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .canvasOverlayControl()
                    .padding(.top, 50)
                    .padding(.trailing, 12)
                    .popover(isPresented: $showsCompactInspector, arrowEdge: .top) {
                        inspector
                            .disabled(viewModel.selectionRefinementDraft != nil || viewModel.textureAdjustmentSettings != nil)
                            .frame(
                                width: inspectorWidth,
                                height: max(560, proxy.size.height - 90)
                            )
                    }
                    .help("在窄窗口中打开右侧检查器")
                }
            }
            .onChange(of: showsInspector) { _, isVisible in
                if isVisible {
                    showsCompactInspector = false
                }
            }
        }
    }

    @ViewBuilder
    private var inspector: some View {
        if viewModel.isSimplePainting { SimplePaintingInspector(viewModel: viewModel) }
        else { RightInspectorView(viewModel: viewModel) }
    }
}

private struct IdeationWorkspaceShell: View {
    @Environment(\.interfacePalette) private var palette
    @ObservedObject var hostViewModel: WorkspaceViewModel
    @ObservedObject var session: IdeationSessionState
    let openSettings: () -> Void

    var body: some View {
        let editingViewModel = session.activeBranchViewModel
        let chromeHidden = hostViewModel.isWorkspaceChromeHidden

        VStack(spacing: 0) {
            if !chromeHidden {
                MainToolbarView(
                    hostViewModel: hostViewModel,
                    editingViewModel: editingViewModel,
                    openSettings: openSettings
                )
            }

            HStack(spacing: 0) {
                if !chromeHidden {
                    ToolSidebarView(viewModel: editingViewModel, hostViewModel: hostViewModel)
                        .frame(maxHeight: .infinity, alignment: .top)
                        .overlay(alignment: .trailing) {
                            Divider()
                                .overlay(palette.divider)
                        }
                }

                IdeationCanvasGridView(
                    hostViewModel: hostViewModel,
                    session: session
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                .contentShape(Rectangle())

                if !chromeHidden {
                    RightInspectorView(viewModel: editingViewModel)
                        .frame(maxHeight: .infinity, alignment: .top)
                        .overlay(alignment: .leading) {
                            Divider()
                                .overlay(palette.divider)
                        }
                }
            }

            if !chromeHidden {
                WorkspaceStatusBarChrome(status: editingViewModel.status)
            }
        }
    }
}

private struct SettingsSheetPresenter: View {
    @ObservedObject var presentationState: AppPresentationState
    @ObservedObject var shortcutSettings: AppShortcutSettingsStore

    var body: some View {
        Color.clear
            .sheet(isPresented: $presentationState.isSettingsSheetPresented) {
                SettingsSheetView(
                    settings: shortcutSettings,
                    onClose: presentationState.dismissSettingsSheet
                )
                .artFlexAppearance()
            }
    }
}

private struct WorkspaceStatusBarChrome: View {
    @Environment(\.interfacePalette) private var palette
    let status: WorkspaceStatus?

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                palette.header
                    .overlay(alignment: .top) {
                        Rectangle()
                            .fill(palette.divider)
                            .frame(height: 1)
                    }

                WorkspaceOperationStatusBar(status: status)
                    .position(x: proxy.size.width * 0.5, y: 11)
            }
        }
        .frame(height: 22)
    }

}

private struct WorkspaceOperationStatusBar: View {
    @Environment(\.interfacePalette) private var palette
    let status: WorkspaceStatus?
    static let width: CGFloat = 340

    var body: some View {
        HStack(spacing: 10) {
            shortcutBadge

            Text(status?.message ?? "准备就绪")
                .font(.system(size: 11, weight: status == nil ? .regular : .semibold))
                .foregroundStyle(messageColor)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 8)
        .frame(width: Self.width, height: 22)
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private var shortcutBadge: some View {
        if let shortcutLabel = status?.shortcutLabel, !shortcutLabel.isEmpty {
            Text(shortcutLabel)
                .font(.system(size: 10, weight: .bold, design: .rounded))
                .foregroundStyle(palette.muted)
                .frame(width: 62, height: 16)
                .overlay(
                    RoundedRectangle(cornerRadius: 4)
                        .stroke(palette.border, lineWidth: 1)
                )
        } else {
            Color.clear
                .frame(width: 62, height: 16)
        }
    }

    private var messageColor: Color {
        switch status?.kind {
        case .success:
            return Color.green.opacity(0.9)
        case .error:
            return Color.red.opacity(0.95)
        case .info:
            return palette.text
        case nil:
            return palette.muted
        }
    }
}
