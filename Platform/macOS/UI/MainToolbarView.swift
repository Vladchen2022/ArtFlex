import SwiftUI

struct MainToolbarView: View {
    @ObservedObject var hostViewModel: WorkspaceViewModel
    @ObservedObject var editingViewModel: WorkspaceViewModel
    let openSettings: () -> Void
    @State private var isHistoryPresented = false
    @State private var isRecoveryPresented = false

    var body: some View {
        HStack(spacing: 14) {
            Group {
                if editingViewModel.isSimplePainting {
                    simpleToolbar
                } else {
                    ViewThatFits(in: .horizontal) {
                        regularToolbar(compact: false)
                        regularToolbar(compact: true)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            documentTitle
            divider
            SimplePaintingProfilePicker(viewModel: editingViewModel)
                .fixedSize()
                .layoutPriority(1)
        }
        .frame(height: 24)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color(red: 0.13, green: 0.13, blue: 0.14))
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.white.opacity(0.07))
                .frame(height: 1)
        }
    }

    private func regularToolbar(compact: Bool) -> some View {
        HStack(spacing: compact ? 6 : 14) {
            toolbarTextButton("新建") { hostViewModel.performCommand("new") }
            .disabled(hostViewModel.command("new")?.unavailableReason != nil)

            toolbarTextButton("打开") { hostViewModel.performCommand("open") }
            .disabled(hostViewModel.command("open")?.unavailableReason != nil)

            Menu { RecentProjectsMenu(model: hostViewModel) } label: { Image(systemName: "chevron.down") }
                .menuStyle(.borderlessButton).fixedSize().help("最近工程")

            toolbarTextButton("保存") { hostViewModel.performCommand("save") }
            .disabled(hostViewModel.command("save")?.unavailableReason != nil)
            .disabled(hostViewModel.isProjectSaving)
            Menu {
                if let command = hostViewModel.command("saveAs") { WorkspaceCommandButton(command: command) }
                if let command = hostViewModel.command("compatibleCopy") { WorkspaceCommandButton(command: command) }
            } label: { Image(systemName: "chevron.down") }
            .menuStyle(.borderlessButton).fixedSize().help("更多保存操作")

            if hostViewModel.hasRecoveryProject {
                Button("恢复") { isRecoveryPresented.toggle() }
                    .buttonStyle(.plain).foregroundStyle(.orange)
                    .popover(isPresented: $isRecoveryPresented) { RecoveryProjectPopover(model: hostViewModel) }
            }

            toolbarTextButton("导出") { hostViewModel.performCommand("export") }
            .disabled(hostViewModel.command("export")?.unavailableReason != nil)

            Button {
                if !isHistoryPresented {
                    editingViewModel.prepareVisibleHistoryPresentation()
                }
                isHistoryPresented.toggle()
            } label: {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.86))
                    .frame(width: 20, height: 18)
            }
            .buttonStyle(.plain)
            .disabled(editingViewModel.isWorkflowAdjustmentActive)
            .buttonTooltip("历史预览", help: "临时查看撤销与重做中的画布状态")
            .popover(isPresented: $isHistoryPresented, arrowEdge: .top) {
                VisibleHistoryPopover(viewModel: editingViewModel)
            }

            toolbarTextButton("设置") {
                openSettings()
            }

            Button { editingViewModel.isCommandSearchPresented = true } label: { Image(systemName: "magnifyingglass") }
                .buttonStyle(.plain).accessibilityLabel("搜索命令").help("搜索命令 (Shift+Cmd+P)")
            divider

            compactSlider(
                title: "大小",
                value: Binding(
                    get: { Double(editingViewModel.workspace.toolSession.brush.size) },
                    set: { editingViewModel.setBrushSize(Float($0)) }
                ),
                range: 1...1000,
                width: compact ? 50 : 110,
                valueText: { "\(Int($0.rounded()))" }
            )

            compactSlider(
                title: "不透明度",
                value: Binding(
                    get: { Double(editingViewModel.workspace.toolSession.brush.opacity) },
                    set: { editingViewModel.setBrushOpacity(Float($0)) }
                ),
                range: 0...1,
                width: compact ? 50 : 110,
                valueText: { "\(Int(($0 * 100).rounded()))%" }
            )

            toolbarToggleButton(
                title: "锁定画布",
                systemImage: editingViewModel.isCanvasViewportLocked ? "lock.fill" : "lock.open",
                isOn: editingViewModel.isCanvasViewportLocked,
                showsLabel: !compact
            ) {
                editingViewModel.setCanvasViewportLocked(!editingViewModel.isCanvasViewportLocked)
            }

            toolbarToggleButton(
                title: "黑白模式",
                systemImage: "circle.lefthalf.filled",
                isOn: editingViewModel.isLuminosityPreviewEnabled,
                helpText: "切换主画布和参考图的黑白预览",
                showsLabel: !compact
            ) {
                editingViewModel.toggleLuminosityPreview()
            }

            toolbarToggleButton(
                title: "水平翻转",
                systemImage: "arrow.left.and.right",
                isOn: editingViewModel.workspace.viewport.isHorizontallyFlipped,
                helpText: editingViewModel.workspace.viewport.isHorizontallyFlipped
                    ? "恢复画布正常方向"
                    : "左右翻转画布，仅改变观察方向",
                showsLabel: !compact
            ) {
                editingViewModel.toggleCanvasHorizontalFlip()
            }
        }
    }

    private var simpleToolbar: some View {
        HStack(spacing: 14) {
            ForEach(["new", "open", "save", "export"], id: \.self) { id in
                if let command = hostViewModel.command(id) {
                    toolbarTextButton(["new": "新建", "open": "打开", "save": "保存", "export": "导出"][id] ?? command.title) {
                        hostViewModel.performCommand(id)
                    }
                    .disabled(command.unavailableReason != nil)
                }
            }
            divider
            ForEach(["undo", "redo"], id: \.self) { id in
                if let command = editingViewModel.command(id) {
                    Button(action: command.action) {
                        Image(systemName: id == "undo" ? "arrow.uturn.backward" : "arrow.uturn.forward")
                    }
                    .buttonStyle(.plain)
                    .buttonTooltip(command.title)
                    .disabled(command.unavailableReason != nil)
                }
            }
        }
        .environment(\.colorScheme, .dark)
    }

    private var documentTitle: some View {
        HStack(spacing: 10) {
            Text(hostViewModel.workspace.document.metadata.name)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.82))
                .lineLimit(1)

            Circle()
                .fill(saveIndicatorColor)
                .frame(width: 10, height: 10)
                .overlay(Circle().stroke(Color.white.opacity(0.18), lineWidth: 1))
                .help(saveIndicatorDescription)
                .accessibilityLabel(saveIndicatorDescription)
        }
    }

    private var saveIndicatorColor: Color {
        switch hostViewModel.projectSaveIndicatorState {
        case .unsaved:
            return .red
        case .saved:
            return .green
        case .notYetSaved:
            return Color.white.opacity(0.45)
        case .saving:
            return .blue
        }
    }

    private var saveIndicatorDescription: String {
        switch hostViewModel.projectSaveIndicatorState {
        case .unsaved:
            return "有未保存内容"
        case .saved:
            return "已保存"
        case .notYetSaved:
            return "尚未保存为工程"
        case .saving:
            return "正在保存工程"
        }
    }

    private var divider: some View {
        Rectangle()
            .fill(Color.white.opacity(0.1))
            .frame(width: 1, height: 20)
    }

    private func toolbarTextButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.86))
                .frame(minWidth: 28)
                .frame(height: 18)
        }
        .buttonStyle(.plain)
        .buttonTooltip(title)
    }

    private func compactSlider(
        title: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        width: CGFloat,
        valueText: @escaping (Double) -> String
    ) -> some View {
        ToolbarCommitSlider(
            title: title,
            value: value,
            range: range,
            sliderWidth: width,
            valueText: valueText
        )
    }

    private func toolbarToggleButton(
        title: String,
        systemImage: String,
        isOn: Bool,
        helpText: String? = nil,
        showsLabel: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: systemImage)
                    .font(.system(size: 11, weight: .semibold))
                if showsLabel {
                    Text(title)
                        .font(.system(size: 11, weight: .semibold))
                }
            }
            .foregroundStyle(Color.white.opacity(isOn ? 0.98 : 0.86))
            .padding(.horizontal, showsLabel ? 10 : 8)
            .frame(height: 24)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(isOn ? Color.accentColor.opacity(0.92) : Color.white.opacity(0.09))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(isOn ? Color.accentColor.opacity(0.95) : Color.white.opacity(0.08), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .buttonTooltip(
            title,
            help: helpText ?? (isOn
                ? "已锁定画布：主画布不能缩放、旋转或移动"
                : "锁定画布：主画布不能缩放、旋转或移动")
        )
    }
}

private struct ToolbarCommitSlider: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let sliderWidth: CGFloat
    let valueText: (Double) -> String

    @State private var localValue: Double
    @State private var isEditing = false

    init(
        title: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        sliderWidth: CGFloat,
        valueText: @escaping (Double) -> String
    ) {
        self.title = title
        self._value = value
        self.range = range
        self.sliderWidth = sliderWidth
        self.valueText = valueText
        self._localValue = State(initialValue: value.wrappedValue)
    }

    var body: some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.system(size: 11))
                .foregroundStyle(Color.white.opacity(0.68))
                .fixedSize(horizontal: true, vertical: false)

            Slider(
                value: $localValue,
                in: range,
                onEditingChanged: handleEditingChanged
            )
            .frame(width: sliderWidth)
            .onChange(of: localValue) { _, newValue in
                guard !isEditing, abs(newValue - value) > 0.000_001 else { return }
                value = newValue
            }

            Text(valueText(localValue))
                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                .foregroundStyle(Color.white.opacity(0.88))
                .frame(width: 36, alignment: .leading)
        }
        .onChange(of: value) { _, newValue in
            guard !isEditing else { return }
            localValue = newValue
        }
    }

    private func handleEditingChanged(_ editing: Bool) {
        if editing {
            isEditing = true
            localValue = value
        } else {
            isEditing = false
            guard abs(localValue - value) > 0.000_001 else { return }
            value = localValue
        }
    }
}
