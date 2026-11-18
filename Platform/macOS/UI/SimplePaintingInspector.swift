import SwiftUI

struct SimplePaintingInspector: View {
    static let width: CGFloat = 264
    @ObservedObject var viewModel: WorkspaceViewModel

    var body: some View {
        ScrollView {
            VStack(spacing: 10) {
                InspectorPanel(title: "颜色") {
                    ColorSectionView(proxy: viewModel.colorPanelProxy, viewModel: viewModel)
                }
                InspectorPanel(title: "工具参数") {
                    toolParameters
                }
                if viewModel.workspace.toolSession.activeTool == .brush {
                    InspectorPanel(title: "画笔") { brushes }
                }
                if let profile = viewModel.simplePaintingProfile {
                    InspectorPanel(title: "图层 \(viewModel.workspace.document.paintLayers.count) / \(profile.layerLimit)") {
                        layers
                    }
                }
            }
            .padding(10)
        }
        .frame(width: Self.width)
        .background(Color(red: 0.12, green: 0.12, blue: 0.13))
        .environment(\.colorScheme, .dark)
    }

    private var brushes: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 5), count: 5), spacing: 6) {
            ForEach(Array(viewModel.simplePaintingBrushes.enumerated()), id: \.element.id) { index, preset in
                let selected = viewModel.simpleBrushPresetID == preset.id
                Button { viewModel.selectSimplePaintingBrush(preset) } label: {
                    VStack(spacing: 0) {
                        BrushLibraryStrokeThumbnail(brush: preset.brush)
                            .frame(width: 34, height: 23)
                        Text("\(index == 9 ? 0 : index + 1)")
                            .font(.caption2.monospacedDigit())
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 3)
                    .background(
                        selected ? Color.accentColor.opacity(0.55) : .white.opacity(0.08),
                        in: RoundedRectangle(cornerRadius: 5)
                    )
                }
                .buttonStyle(.plain)
                .accessibilityLabel(preset.name)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .help(preset.name)
            }
        }
    }

    @ViewBuilder
    private var toolParameters: some View {
        switch viewModel.workspace.toolSession.activeTool {
        case .brush, .eraser, .smudge:
            VStack(spacing: 6) {
                parameter("大小", value: Binding(
                    get: { Double(viewModel.workspace.toolSession.brush.size) },
                    set: { viewModel.setBrushSize(Float($0)) }
                ), range: 1...1000)
                toolOpacity
                if viewModel.workspace.toolSession.activeTool == .brush {
                    BrushPaintControls(viewModel: viewModel)
                }
            }
        case .lassoFill:
            VStack(alignment: .leading, spacing: 6) {
                Text("纯色填充 · 使用当前颜色").font(.caption).foregroundStyle(.secondary)
                Text("按住 Option 圈选可擦除").font(.caption).foregroundStyle(.secondary)
                toolOpacity
            }
        case .lassoSelection:
            Button("取消选区") { viewModel.clearSelection() }
                .disabled(viewModel.workspace.selection.displayRect == nil)
        case .canvasCrop:
            Text("拖出裁剪范围，在画布上确认或取消。").font(.caption).foregroundStyle(.secondary)
        case .freeTransform:
            Text("拖动选区或当前图层，在画布上应用或取消。").font(.caption).foregroundStyle(.secondary)
        default:
            EmptyView()
        }
    }

    private var toolOpacity: some View {
        parameter("不透明度", value: Binding(
            get: { Double(viewModel.workspace.toolSession.brush.opacity) * 100 },
            set: { viewModel.setBrushOpacity(Float($0 / 100)) }
        ), range: 0...100, suffix: "%")
    }

    private var layers: some View {
        let document = viewModel.workspace.document
        let entries = document.paintLayers.reversed()
        return VStack(alignment: .leading, spacing: 7) {
            ForEach(Array(entries), id: \.id) { layer in
                HStack(spacing: 6) {
                    iconButton(layer.isVisible ? "eye" : "eye.slash", layer.isVisible ? "隐藏\(layer.name)" : "显示\(layer.name)") {
                        viewModel.setLayerVisibility(layer.id, isVisible: !layer.isVisible)
                    }
                    Button { viewModel.selectLayer(layer.id) } label: {
                        HStack {
                            Text(layer.name).lineLimit(1)
                            Spacer(minLength: 2)
                            if document.isLayerEffectivelyLocked(layer.id) {
                                Image(systemName: "lock.fill").font(.caption)
                            }
                        }
                        .padding(.vertical, 5)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(layer.id == document.activeLayerID ? .isSelected : [])
                }
                .padding(.horizontal, 6)
                .background(
                    layer.id == document.activeLayerID ? Color.accentColor.opacity(0.35) : .white.opacity(0.06),
                    in: RoundedRectangle(cornerRadius: 5)
                )
            }
            HStack {
                iconButton("plus.square", "新建图层", action: viewModel.addLayer)
                    .disabled(!viewModel.canAddSimplePaintingLayer)
                iconButton("doc.on.doc", "复制图层", action: viewModel.duplicateActiveLayer)
                    .disabled(!viewModel.canAddSimplePaintingLayer)
                Spacer()
                iconButton("arrow.up", "上移图层", action: viewModel.moveActiveLayerUp)
                    .disabled(entries.first?.id == document.activeLayerID)
                iconButton("arrow.down", "下移图层", action: viewModel.moveActiveLayerDown)
                    .disabled(entries.last?.id == document.activeLayerID)
                iconButton("trash", "删除图层", action: viewModel.removeActiveLayer)
                    .disabled(document.paintLayers.count < 2)
            }
            if let layer = document.layer(document.activeLayerID) {
                parameter("层不透明度", value: Binding(
                    get: { Double(viewModel.workspace.document.layer(layer.id)?.opacity ?? 1) * 100 },
                    set: { viewModel.setActiveLayerOpacity(Float($0 / 100)) }
                ), range: 0...100, suffix: "%", onEditingChanged: { editing in
                    if editing { viewModel.beginActiveLayerOpacityChange() }
                    else { viewModel.endActiveLayerOpacityChange() }
                })
                .disabled(layer.isLocked)
            }
        }
    }

    private func parameter(_ title: String, value: Binding<Double>, range: ClosedRange<Double>,
                           suffix: String = "", onEditingChanged: @escaping (Bool) -> Void = { _ in }) -> some View {
        HStack(spacing: 7) {
            Text(title).font(.caption).frame(width: 56, alignment: .leading)
            Slider(value: value, in: range, onEditingChanged: onEditingChanged)
                .accessibilityLabel(title)
            Text("\(Int(value.wrappedValue.rounded()))\(suffix)")
                .font(.caption.monospacedDigit())
                .frame(width: 37, alignment: .trailing)
        }
    }

    private func iconButton(_ icon: String, _ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: icon).frame(minWidth: 18) }
            .buttonStyle(.borderless)
            .buttonTooltip(title)
    }
}
