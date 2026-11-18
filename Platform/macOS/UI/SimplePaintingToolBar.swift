import SwiftUI

private let simpleWorkspaceAccent = Color(red: 0.51, green: 0.83, blue: 0.76)

struct SimplePaintingToolBar: View {
    @ObservedObject var viewModel: WorkspaceViewModel
    @State private var openPanel: Panel?

    private enum Panel { case brushes, color, parameters, layers }

    private var tool: ToolKind { viewModel.workspace.toolSession.activeTool }
    private var tools: [ToolKind] {
        [ToolKind.brush, .eraser, .smudge, .lassoFill, .lassoSelection, .freeTransform, .canvasCrop]
            .filter(viewModel.simplePaintingAllows)
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            controls(compactBrushes: false).fixedSize(horizontal: true, vertical: false)
            controls(compactBrushes: true)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity)
        .background(Color(red: 0.13, green: 0.15, blue: 0.16))
        .overlay(alignment: .top) { Rectangle().fill(.white.opacity(0.09)).frame(height: 1) }
        .environment(\.colorScheme, .dark)
    }

    private func controls(compactBrushes: Bool) -> some View {
        HStack(spacing: 10) {
            HStack(spacing: 3) {
                ForEach(tools, id: \.self) { tool in toolButton(tool) }
            }
            .padding(3)
            .background(.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 10))
            .disabled(viewModel.isWorkflowAdjustmentActive)

            Rectangle().fill(.white.opacity(0.12)).frame(width: 1, height: 27).accessibilityHidden(true)

            if tool == .brush {
                if compactBrushes {
                    brushMenu
                } else {
                    HStack(spacing: 3) {
                        ForEach(viewModel.simplePaintingBrushes) { preset in brushButton(preset) }
                    }
                    .accessibilityLabel("画笔预设")
                    .disabled(viewModel.isWorkflowAdjustmentActive)
                }
            } else if tool == .lassoFill {
                Picker("套索动作", selection: $viewModel.simpleLassoErases) {
                    Text("填色").tag(false)
                    Text("擦除").tag(true)
                }
                .labelsHidden()
                .accessibilityLabel("套索动作")
                .pickerStyle(.segmented)
                .fixedSize()
            }

            colorButton
            parametersButton
            layersButton
        }
    }

    private func toolButton(_ tool: ToolKind) -> some View {
        let selected = self.tool == tool && !viewModel.isPanModeActive
        let title: String = switch tool {
        case .canvasCrop: "裁剪"
        case .freeTransform: "变形"
        default: tool.displayName
        }
        return Button {
            openPanel = nil
            viewModel.selectToolFromUI(tool)
        } label: {
            VStack(spacing: 4) {
                Image(systemName: tool.sidebarIconName)
                    .font(.system(size: 15, weight: .medium))
                Text(title).font(.system(size: 11, weight: .medium))
            }
            .frame(width: 53, height: 43)
            .foregroundStyle(selected ? simpleWorkspaceAccent : .white.opacity(0.83))
            .background(selected ? simpleWorkspaceAccent.opacity(0.16) : .clear,
                        in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(tool.displayName)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(tool.displayName)
    }

    private var brushMenu: some View {
        Button {
            openPanel = .brushes
        } label: {
            HStack(spacing: 5) {
                if let preset = viewModel.simplePaintingBrushes.first(where: { $0.id == viewModel.simpleBrushPresetID }) {
                    BrushLibraryStrokeThumbnail(brush: preset.brush).frame(width: 26, height: 22)
                }
                Text("笔刷")
                Image(systemName: "chevron.up").font(.system(size: 8, weight: .semibold))
            }
        }
        .buttonStyle(SimplePaintingDockButtonStyle())
        .popover(isPresented: panelBinding(.brushes), arrowEdge: .top) {
            popup(title: "笔刷") {
                LazyVGrid(columns: Array(repeating: GridItem(.fixed(46), spacing: 4), count: 5), spacing: 5) {
                    ForEach(viewModel.simplePaintingBrushes) { preset in brushButton(preset) }
                }
            }
        }
        .disabled(viewModel.isWorkflowAdjustmentActive)
    }

    private func brushButton(_ preset: BrushPreset) -> some View {
        let selected = viewModel.simpleBrushPresetID == preset.id
        return Button {
            viewModel.selectSimplePaintingBrush(preset)
            openPanel = nil
        } label: {
            BrushLibraryStrokeThumbnail(brush: preset.brush)
                .frame(width: 29, height: 22)
                .frame(width: 37, height: 34)
                .background(selected ? simpleWorkspaceAccent.opacity(0.16) : .white.opacity(0.04),
                            in: RoundedRectangle(cornerRadius: 6))
                .overlay {
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(selected ? simpleWorkspaceAccent.opacity(0.8) : .white.opacity(0.08))
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(preset.name)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(preset.name)
    }

    private var colorButton: some View {
        let rgba = viewModel.workspace.toolSession.selectedColor
        return Button {
            openPanel = .color
        } label: {
            HStack(spacing: 6) {
                RoundedRectangle(cornerRadius: 4)
                    .fill(Color(red: Double(rgba.red), green: Double(rgba.green), blue: Double(rgba.blue)))
                    .frame(width: 19, height: 19)
                    .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(.white.opacity(0.35)) }
                Text("颜色")
            }
        }
        .buttonStyle(SimplePaintingDockButtonStyle())
        .popover(isPresented: panelBinding(.color), arrowEdge: .top) {
            popup(title: "颜色") {
                ColorSectionView(proxy: viewModel.colorPanelProxy, viewModel: viewModel)
                    .frame(width: 234)
            }
        }
        .disabled(viewModel.isWorkflowAdjustmentActive)
    }

    private var parametersButton: some View {
        Button {
            openPanel = .parameters
        } label: {
            Label("参数", systemImage: "slider.horizontal.3")
        }
        .buttonStyle(SimplePaintingDockButtonStyle())
        .popover(isPresented: panelBinding(.parameters), arrowEdge: .top) {
            popup(title: tool.displayName) {
                SimplePaintingToolParameters(viewModel: viewModel).frame(width: 254)
            }
        }
        .disabled(viewModel.isWorkflowAdjustmentActive)
    }

    private var layersButton: some View {
        let count = viewModel.workspace.document.paintLayers.count
        let limit = viewModel.simplePaintingProfile?.layerLimit ?? count
        return Button {
            openPanel = .layers
        } label: {
            Label("图层 \(count)/\(limit)", systemImage: "square.on.square").monospacedDigit()
        }
        .buttonStyle(SimplePaintingDockButtonStyle())
        .popover(isPresented: panelBinding(.layers), arrowEdge: .top) {
            popup(title: "图层 \(count) / \(limit)") {
                SimplePaintingLayersPanel(viewModel: viewModel).frame(width: 254)
            }
        }
        .disabled(viewModel.isWorkflowAdjustmentActive)
    }

    private func panelBinding(_ panel: Panel) -> Binding<Bool> {
        Binding(get: { openPanel == panel }, set: {
            if !$0 && openPanel == panel { openPanel = nil }
        })
    }

    private func popup<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(title).font(.system(size: 12, weight: .semibold))
            content()
        }
        .padding(12)
        .background(Color(red: 0.15, green: 0.17, blue: 0.18))
        .preferredColorScheme(.dark)
        .tint(simpleWorkspaceAccent)
    }
}

private struct SimplePaintingDockButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    var isSelected = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .medium))
            .padding(.horizontal, 10)
            .frame(height: 34)
            .foregroundStyle(isSelected ? simpleWorkspaceAccent : .white.opacity(isEnabled ? 0.9 : 0.36))
            .background(
                isSelected ? simpleWorkspaceAccent.opacity(0.16) : .white.opacity(configuration.isPressed ? 0.16 : 0.07),
                in: RoundedRectangle(cornerRadius: 6)
            )
            .contentShape(Rectangle())
    }
}

struct SimplePaintingCanvasControls: View {
    @ObservedObject var viewModel: WorkspaceViewModel

    var body: some View {
        HStack(spacing: 5) {
            Button {
                viewModel.setSimpleCanvasPanEnabled(!viewModel.isSimpleCanvasPanEnabled)
            } label: {
                Label("平移", systemImage: "hand.raised")
            }
            .buttonStyle(SimplePaintingDockButtonStyle(isSelected: viewModel.isSimpleCanvasPanEnabled))
            .accessibilityAddTraits(viewModel.isSimpleCanvasPanEnabled ? .isSelected : [])
            .help("点按后拖动画布；再点一次或选择绘画工具即可退出平移")

            Button(action: viewModel.zoomOut) { Image(systemName: "minus") }
                .buttonStyle(SimplePaintingDockButtonStyle())
                .buttonTooltip("缩小画布")
            Text("\(Int(viewModel.navigatorZoomPercent.rounded()))%")
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 37)
                .accessibilityLabel("画布缩放 \(Int(viewModel.navigatorZoomPercent.rounded()))%")
            Button(action: viewModel.zoomIn) { Image(systemName: "plus") }
                .buttonStyle(SimplePaintingDockButtonStyle())
                .buttonTooltip("放大画布")
            Button("适合窗口", action: viewModel.fitCanvasToWindow)
                .buttonStyle(SimplePaintingDockButtonStyle())
        }
        .fixedSize()
    }
}

struct SimplePaintingRecorderButton: View {
    let viewModel: WorkspaceViewModel
    @ObservedObject var recorder: TimelapseRecorderController
    @State private var showsRecorder = false

    var body: some View {
        Button {
            showsRecorder.toggle()
        } label: {
            Label(recorder.isRecording ? "录制中" : "录像", systemImage: "record.circle")
                .foregroundStyle(recorder.isRecording ? .red : .white.opacity(0.88))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(recorder.isRecording ? "录像工具，录制中" : "录像工具")
        .help("录像工具")
        .popover(isPresented: $showsRecorder, arrowEdge: .bottom) {
            let windowHeight = NSApp.mainWindow?.contentLayoutRect.height ?? 720
            RecorderSectionView(viewModel: viewModel, recorder: recorder,
                                dismissForFilePanel: { showsRecorder = false })
                .padding(12)
                .frame(width: 320, height: min(620, max(260, windowHeight - 80)))
                .background(Color(red: 0.15, green: 0.17, blue: 0.18))
                .preferredColorScheme(.dark)
        }
    }
}
