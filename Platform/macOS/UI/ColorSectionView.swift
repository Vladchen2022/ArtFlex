import AppKit
import SwiftUI
import UniformTypeIdentifiers

// 色彩面板独立 View，只订阅 ColorPanelProxy
// 拖动色盘时只有这个 View 重绘，图层列表/画笔库等不受影响
struct ColorSectionView: View {
    @Environment(\.interfacePalette) private var palette
    @ObservedObject var proxy: WorkspaceViewModel.ColorPanelProxy
    let viewModel: WorkspaceViewModel
    @State private var isColorPaletteDropTarget = false
    @State private var isAdvancedControlsExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Group {
                switch proxy.colorPanel.mode {
                case .picker:
                    pickerStageSection
                case .blocks:
                    blocksStageSection
                case .grayscale:
                    grayscaleStageSection
                }
            }
            .aspectRatio(1, contentMode: .fit)
            .frame(minHeight: 120)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 12)
                    .fill(palette.field)
                    .overlay(
                        RoundedRectangle(cornerRadius: 12)
                            .stroke(palette.border, lineWidth: 1)
                    )
            )
            .clipShape(RoundedRectangle(cornerRadius: 12))

            if viewModel.workspace.document.colorStandard.colorSpace == .extendedSRGB {
                WideGamutColorPicker(viewModel: viewModel)
            }
            PaletteImportFeedbackView(extractor: viewModel.imagePaletteExtractor)

            if proxy.colorPanel.mode == .blocks, proxy.colorPanel.baseSource == .image {
                Text("图片色板 · \(proxy.colorPanel.baseName)")
                    .font(.system(size: 10))
                    .foregroundStyle(palette.text)
                    .lineLimit(1)
                    .help("默认参数保留提取颜色；调节后可用重置恢复。透明背景不参与取色。")
            }

            colorPanelCollapseHandle

            if isAdvancedControlsExpanded {
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            compactIconButton(systemImage: "arrow.triangle.2.circlepath", tooltip: "同步当前颜色到色块") {
                                viewModel.syncColorPanelFromSelectedColor()
                            }
                            compactIconButton(systemImage: "shuffle", tooltip: "刷新色块组合") {
                                viewModel.refreshColorPanelBlocks()
                            }
                            compactIconButton(systemImage: "photo.badge.plus", tooltip: "从图片提取色块") {
                                viewModel.loadColorPanelPaletteFromImage()
                            }
                            compactIconButton(systemImage: "arrow.counterclockwise", tooltip: "重置颜色面板") {
                                viewModel.resetColorPanel()
                            }
                            compactIconButton(
                                systemImage: "circle.lefthalf.filled",
                                tooltip: proxy.colorPanel.mode == .grayscale ? "关闭黑白色块" : "黑白色块",
                                isSelected: proxy.colorPanel.mode == .grayscale
                            ) {
                                viewModel.toggleGrayscaleMode()
                            }
                            compactIconButton(
                                systemImage: proxy.colorPanel.mode == .picker ? "square.grid.3x3.fill" : "eyedropper.full",
                                tooltip: proxy.colorPanel.mode == .picker ? "切换到色块模式" : "切换到拾色器模式",
                                isSelected: proxy.colorPanel.mode == .blocks
                            ) {
                                viewModel.toggleColorPanelMode()
                            }
                        }

                        if proxy.colorPanel.mode == .grayscale {
                            grayscaleCountSlider
                        } else {
                            ColorLightingHueBarView(
                                hue: proxy.colorPanel.lightingHue,
                                onUpdateHue: { hue in
                                    var updated = proxy.colorPanel
                                    updated.lightingHue = ColorBlocksEngine.wrapHue(hue)
                                    proxy.colorPanel = updated
                                    if updated.mode == .picker {
                                        proxy.selectedColor = ColorBlocksEngine.pickerColor(from: updated)
                                    }
                                },
                                onDragEnded: { viewModel.setColorPanelLightingHue($0) }
                            )
                            .frame(height: 6)

                            bufferedCompactParameterSlider(
                                title: "光色",
                                valueText: "\(Int(proxy.colorPanel.lightingStrength))",
                                value: Double(proxy.colorPanel.lightingStrength),
                                range: 0...100,
                                onUpdate: { value in
                                    var updated = proxy.colorPanel
                                    updated.lightingStrength = Float(value)
                                    proxy.colorPanel = updated
                                    if updated.mode == .picker {
                                        proxy.selectedColor = ColorBlocksEngine.pickerColor(from: updated)
                                    }
                                },
                                onCommit: { viewModel.setColorPanelLightingStrength(Float($0)) }
                            )
                            bufferedCompactParameterSlider(
                                title: "明度",
                                valueText: "\(Int(proxy.colorPanel.activeLightness))",
                                value: Double(proxy.colorPanel.activeLightness),
                                range: 0...100,
                                onUpdate: { value in
                                    var updated = proxy.colorPanel
                                    if updated.mode == .picker {
                                        updated.pickerLightness = Float(value)
                                        proxy.selectedColor = ColorBlocksEngine.pickerColor(from: updated)
                                    } else {
                                        updated.blocksLightness = Float(value)
                                    }
                                    proxy.colorPanel = updated
                                },
                                onCommit: { viewModel.setColorPanelLightness(Float($0)) }
                            )
                            bufferedCompactParameterSlider(
                                title: "纯度",
                                valueText: "\(Int(proxy.colorPanel.activeSaturation))",
                                value: Double(proxy.colorPanel.activeSaturation),
                                range: 0...100,
                                onUpdate: { value in
                                    var updated = proxy.colorPanel
                                    if updated.mode == .picker {
                                        updated.pickerSaturation = Float(value)
                                        proxy.selectedColor = ColorBlocksEngine.pickerColor(from: updated)
                                    } else {
                                        updated.blocksSaturation = Float(value)
                                    }
                                    proxy.colorPanel = updated
                                },
                                onCommit: { viewModel.setColorPanelSaturation(Float($0)) }
                            )
                            bufferedCompactParameterSlider(
                                title: "对比",
                                valueText: "\(Int(proxy.colorPanel.contrast))",
                                value: Double(proxy.colorPanel.contrast),
                                range: 0...100,
                                onUpdate: { value in
                                    var updated = proxy.colorPanel
                                    updated.contrast = Float(value)
                                    proxy.colorPanel = updated
                                },
                                onCommit: { viewModel.setColorPanelContrast(Float($0)) }
                            )
                            .opacity(proxy.colorPanel.mode == .blocks ? 1 : 0.35)
                            .allowsHitTesting(proxy.colorPanel.mode == .blocks)

                            bufferedCompactParameterSlider(
                                title: "补色",
                                valueText: "\(Int(proxy.colorPanel.contrastHue))",
                                value: Double(proxy.colorPanel.contrastHue),
                                range: 0...100,
                                onUpdate: { value in
                                    var updated = proxy.colorPanel
                                    updated.contrastHue = Float(value)
                                    proxy.colorPanel = updated
                                },
                                onCommit: { viewModel.setColorPanelContrastHue(Float($0)) }
                            )
                            .opacity(proxy.colorPanel.mode == .blocks ? 1 : 0.35)
                            .allowsHitTesting(proxy.colorPanel.mode == .blocks)
                        }
                    }
                }
                .frame(height: proxy.colorPanel.mode == .grayscale ? 70 : 140)
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.18), value: isAdvancedControlsExpanded)
        .onDrop(of: [UTType.fileURL.identifier, UTType.image.identifier], isTargeted: $isColorPaletteDropTarget) { providers in
            viewModel.importColorPanelPalette(from: providers)
        }
    }

    private var colorPanelCollapseHandle: some View {
        Button {
            isAdvancedControlsExpanded.toggle()
        } label: {
            HStack(spacing: 0) {
                Spacer(minLength: 0)

                VStack(spacing: 4) {
                    Image(systemName: isAdvancedControlsExpanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(palette.text)

                    Capsule()
                        .fill(palette.disabled)
                        .frame(width: 44, height: 4)
                }

                Spacer(minLength: 0)
            }
            .frame(height: 18)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(isAdvancedControlsExpanded ? "收起颜色参数" : "展开颜色参数")
    }

    private var pickerStageSection: some View {
        GeometryReader { geo in
            let diameter = max(100.0, min(geo.size.width, geo.size.height))
            let ringWidth = min(6.0, max(14.0 / 3.0, diameter * (0.0475 * 2.0 / 3.0)))
            let squareSize = max(
                52.0,
                ColorHueWheelGeometry.innerSquareSide(
                    diameter: diameter,
                    ringWidth: ringWidth,
                    gap: 4
                )
            )

            ZStack {
                ColorHueRingPickerView(
                    hue: proxy.colorPanel.pickerHue,
                    ringWidth: ringWidth,
                    onUpdateHue: { hue in
                        var updated = proxy.colorPanel
                        updated.pickerHue = ColorBlocksEngine.wrapHue(hue)
                        proxy.colorPanel = updated
                        proxy.selectedColor = ColorBlocksEngine.pickerColor(from: updated)
                    },
                    onDragEnded: { viewModel.setColorPickerHue($0) }
                )
                .frame(width: diameter, height: diameter)

                ColorSVPickerView(
                    panel: proxy.colorPanel,
                    onUpdatePoint: { x, y in
                        // ドラッグ中は proxy だけ更新（ViewModel は触らない → 他の View は一切再描画しない）
                        var updated = proxy.colorPanel
                        updated.pickerX = x
                        updated.pickerY = y
                        let color = ColorBlocksEngine.pickerColor(from: updated)
                        proxy.colorPanel = updated
                        proxy.selectedColor = color
                    },
                    onDragEnded: { x, y in
                        // ドラッグ終了時だけ ViewModel に同期
                        viewModel.setColorPickerPoint(x: x, y: y)
                    }
                )
                .frame(width: squareSize, height: squareSize)
                .overlay(
                    Rectangle()
                        .stroke(palette.border, lineWidth: 1)
                        .allowsHitTesting(false)
                )
            }
            .frame(width: diameter, height: diameter, alignment: .center)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        }
        .padding(5)
    }

    private var blocksStageSection: some View {
        GeometryReader { geo in
            let inset = 5.0
            let size = max(80.0, min(geo.size.width - inset * 2, geo.size.height - inset * 2))

            ColorBlocksGridView(
                colors: ColorBlocksEngine.renderPalette(for: proxy.colorPanel),
                selectedColor: proxy.selectedColor,
                onTap: { index in
                    viewModel.setColorBlocksPanelFocused(true)
                    viewModel.selectColorBlock(at: index)
                }
            )
            .frame(width: size, height: size)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            .background(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(isColorPaletteDropTarget ? palette.accent.opacity(0.9) : Color.clear, lineWidth: 2)
            )
            .contentShape(Rectangle())
            .onTapGesture { viewModel.setColorBlocksPanelFocused(true) }
        }
        .padding(5)
    }

    private var grayscaleStageSection: some View {
        GeometryReader { geo in
            let inset: CGFloat = 5.0
            let count = proxy.colorPanel.grayscaleBlockCount
            let availableW = geo.size.width - inset * 2
            let availableH = geo.size.height - inset * 2

            let columns: Int = count <= 5 ? count : (count / 2)
            let rows: Int = count <= 5 ? 1 : 2
            let spacing: CGFloat = 4

            let cellW = max(10, (availableW - spacing * CGFloat(columns - 1)) / CGFloat(columns))
            let cellH = max(10, (availableH - spacing * CGFloat(rows - 1)) / CGFloat(rows))
            let cellSize = min(cellW, cellH)

            let gridW = cellSize * CGFloat(columns) + spacing * CGFloat(columns - 1)
            let gridH = cellSize * CGFloat(rows) + spacing * CGFloat(rows - 1)

            VStack(spacing: spacing) {
                ForEach(0..<rows, id: \.self) { row in
                    HStack(spacing: spacing) {
                        ForEach(0..<columns, id: \.self) { col in
                            let index = row * columns + col
                            if index < count {
                                let t = count > 1 ? Double(index) / Double(count - 1) : 0.0
                                let gray = 1.0 - t
                                RoundedRectangle(cornerRadius: 6)
                                    .fill(Color(white: gray))
                                    .frame(width: cellSize, height: cellSize)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 6)
                                            .stroke(palette.border, lineWidth: 1)
                                    )
                                    .onTapGesture {
                                        viewModel.selectGrayscaleBlock(at: index, count: count)
                                    }
                            }
                        }
                    }
                }
            }
            .frame(width: gridW, height: gridH)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        }
        .padding(5)
    }

    private var grayscaleCountSlider: some View {
        let steps = [2, 3, 4, 5, 6, 8, 10]
        let currentCount = proxy.colorPanel.grayscaleBlockCount
        let currentIndex = Double(steps.firstIndex(of: currentCount) ?? 0)

        return bufferedCompactParameterSlider(
            title: "色阶",
            valueText: "\(currentCount)",
            value: currentIndex,
            range: 0...Double(steps.count - 1),
            onUpdate: { value in
                let idx = min(max(Int(value.rounded()), 0), steps.count - 1)
                let newCount = steps[idx]
                var updated = proxy.colorPanel
                updated.grayscaleBlockCount = newCount
                proxy.colorPanel = updated
            },
            onCommit: { value in
                let idx = min(max(Int(value.rounded()), 0), steps.count - 1)
                viewModel.setGrayscaleBlockCount(steps[idx])
            }
        )
    }

    private func compactIconButton(
        systemImage: String,
        tooltip: String,
        isSelected: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: topInspectorControlIconSize, weight: .bold))
                .foregroundStyle(isSelected ? palette.onAccent : palette.text)
                .frame(width: topInspectorControlButtonWidth, height: topInspectorControlButtonHeight)
                .background(
                    RoundedRectangle(cornerRadius: topInspectorControlCornerRadius)
                        .fill(isSelected ? palette.accent : palette.button)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: topInspectorControlCornerRadius)
                        .stroke(
                            isSelected ? palette.accent.opacity(0.95) : palette.border,
                            lineWidth: 1
                        )
                )
        }
        .buttonStyle(.plain)
        .contentShape(Rectangle())
        .buttonTooltip(tooltip)
    }

    private func bufferedCompactParameterSlider(
        title: String,
        valueText: String,
        value: Double,
        range: ClosedRange<Double>,
        onUpdate: @escaping (Double) -> Void,
        onCommit: @escaping (Double) -> Void
    ) -> some View {
        BufferedCompactSlider(
            title: title,
            valueText: valueText,
            value: value,
            range: range,
            onUpdate: onUpdate,
            onCommit: onCommit
        )
    }
}

private struct ColorSVPickerView: NSViewRepresentable {
    let panel: ColorPanelState
    let onUpdatePoint: (Float, Float) -> Void
    let onDragEnded: (Float, Float) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(panel: panel, onUpdatePoint: onUpdatePoint, onDragEnded: onDragEnded)
    }

    func makeNSView(context: Context) -> ColorSVPickerNSView {
        let view = ColorSVPickerNSView()
        view.coordinator = context.coordinator
        return view
    }

    func updateNSView(_ nsView: ColorSVPickerNSView, context: Context) {
        let previousPanel = context.coordinator.panel
        context.coordinator.panel = panel
        context.coordinator.onUpdatePoint = onUpdatePoint
        context.coordinator.onDragEnded = onDragEnded
        // NSView 拖动期间靠自身 needsDisplay 驱动指示圆移动，
        // 只有影响 SV 渐变图的属性变化时才触发完整重绘（避免拖动 SV 时重算整张图）
        let gradientChanged =
            Int(previousPanel.pickerHue.rounded()) != Int(panel.pickerHue.rounded()) ||
            Int(previousPanel.pickerLightness.rounded()) != Int(panel.pickerLightness.rounded()) ||
            Int(previousPanel.pickerSaturation.rounded()) != Int(panel.pickerSaturation.rounded()) ||
            Int(previousPanel.lightingHue.rounded()) != Int(panel.lightingHue.rounded()) ||
            Int(previousPanel.lightingStrength.rounded()) != Int(panel.lightingStrength.rounded())
        let indicatorChanged = previousPanel.pickerX != panel.pickerX
            || previousPanel.pickerY != panel.pickerY
        if gradientChanged || (indicatorChanged && !nsView.isDragging) || !nsView.hasDrawnOnce {
            nsView.needsDisplay = true
        }
    }

    final class Coordinator {
        var panel: ColorPanelState
        var onUpdatePoint: (Float, Float) -> Void
        var onDragEnded: (Float, Float) -> Void
        init(panel: ColorPanelState, onUpdatePoint: @escaping (Float, Float) -> Void, onDragEnded: @escaping (Float, Float) -> Void) {
            self.panel = panel
            self.onUpdatePoint = onUpdatePoint
            self.onDragEnded = onDragEnded
        }
    }
}

final class ColorSVPickerNSView: NSView {
    fileprivate weak var coordinator: ColorSVPickerView.Coordinator?
    fileprivate var hasDrawnOnce = false
    fileprivate var isDragging = false
    private var localX: Float = 0
    private var localY: Float = 0

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        let loc = convert(event.locationInWindow, from: nil)
        localX = Float(min(max(loc.x / max(bounds.width, 1), 0), 1))
        localY = Float(min(max(loc.y / max(bounds.height, 1), 0), 1))
        isDragging = true
        coordinator?.onUpdatePoint(localX, localY)
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        let loc = convert(event.locationInWindow, from: nil)
        localX = Float(min(max(loc.x / max(bounds.width, 1), 0), 1))
        localY = Float(min(max(loc.y / max(bounds.height, 1), 0), 1))
        coordinator?.onUpdatePoint(localX, localY)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        let loc = convert(event.locationInWindow, from: nil)
        localX = Float(min(max(loc.x / max(bounds.width, 1), 0), 1))
        localY = Float(min(max(loc.y / max(bounds.height, 1), 0), 1))
        isDragging = false
        coordinator?.onDragEnded(localX, localY)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let coordinator else { return }
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        hasDrawnOnce = true
        let size = max(64, Int(min(bounds.width, bounds.height) * 2))
        let panel = coordinator.panel
        if let image = sharedColorPickerSVImage(size: size, panel: panel) {
            ctx.saveGState()
            ctx.translateBy(x: 0, y: bounds.height)
            ctx.scaleBy(x: 1, y: -1)
            ctx.draw(image, in: bounds)
            ctx.restoreGState()
        }
        // 指示圆
        let displayX = isDragging ? CGFloat(localX) : CGFloat(panel.pickerX)
        let displayY = isDragging ? CGFloat(localY) : CGFloat(panel.pickerY)
        let cx = displayX * bounds.width
        let cy = displayY * bounds.height
        let r: CGFloat = 2
        let circle = CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2)
        ctx.setStrokeColor(NSColor.white.cgColor)
        ctx.setLineWidth(0.75)
        ctx.strokeEllipse(in: circle)
        ctx.setShadow(offset: CGSize(width: 0, height: -1), blur: 2, color: NSColor.black.withAlphaComponent(0.35).cgColor)
    }
}

struct ColorLightingHueBarView: View {
    let hue: Float
    let onUpdateHue: (Float) -> Void
    let onDragEnded: (Float) -> Void

    @State private var localHue: Float = 0
    @State private var isDragging = false

    var body: some View {
        GeometryReader { proxy in
            let width = max(32, Int(proxy.size.width * 2))
            let height = max(4, Int(proxy.size.height * 2))
            let displayHue = isDragging ? localHue : hue

            ZStack {
                if let image = sharedColorPickerHorizontalHueImage(width: width, height: height) {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFill()
                } else {
                    Color.clear
                }

                Rectangle()
                    .stroke(Color.white, lineWidth: 3)
                    .frame(width: 12, height: max(8, proxy.size.height - 2))
                    .position(
                        x: min(
                            max(CGFloat(displayHue / 360.0) * proxy.size.width, 6),
                            proxy.size.width - 6
                        ),
                        y: proxy.size.height / 2
                    )
                    .shadow(color: .black.opacity(0.35), radius: 2, x: 0, y: 1)
            }
            .clipped()
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let t = Float(min(max(value.location.x / max(proxy.size.width, 1), 0), 1))
                        let newHue = t * 360
                        isDragging = true
                        localHue = newHue
                        onUpdateHue(newHue)
                    }
                    .onEnded { value in
                        let t = Float(min(max(value.location.x / max(proxy.size.width, 1), 0), 1))
                        onDragEnded(t * 360)
                        isDragging = false
                    }
            )
        }
    }
}

private struct BufferedCompactSlider: View {
    @Environment(\.interfacePalette) private var palette
    let title: String
    let valueText: String
    let value: Double
    let range: ClosedRange<Double>
    let onUpdate: (Double) -> Void
    let onCommit: (Double) -> Void

    @State private var localValue: Double = 0
    @State private var isEditing = false

    var body: some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(palette.muted)
                .frame(width: 44, alignment: .leading)
            Slider(
                value: Binding(
                    get: { isEditing ? localValue : value },
                    set: { newValue in
                        localValue = newValue
                        onUpdate(newValue)
                    }
                ),
                in: range,
                onEditingChanged: { editing in
                    isEditing = editing
                    if editing {
                        localValue = value
                    } else {
                        onCommit(localValue)
                    }
                }
            )
            Text(valueText)
                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                .foregroundStyle(palette.text)
                .frame(width: 48, alignment: .trailing)
        }
    }
}

private struct PaletteImportFeedbackView: View {
    @Environment(\.interfacePalette) private var palette
    @ObservedObject var extractor: ImagePaletteExtractor

    var body: some View {
        if extractor.isExtracting {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("正在提取色板…").font(.system(size: 11))
                Spacer(minLength: 0)
                Button("取消") { extractor.cancel() }
                    .buttonStyle(.plain)
                    .accessibilityLabel("取消色板提取")
            }
            .foregroundStyle(palette.text)
        } else if let error = extractor.errorMessage {
            HStack(alignment: .top, spacing: 6) {
                Text(error).font(.system(size: 10)).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button { extractor.cancel() } label: { Image(systemName: "xmark.circle") }
                    .buttonStyle(.plain)
                    .accessibilityLabel("关闭色板错误提示")
            }
            .foregroundStyle(Color.orange)
        }
    }
}

private struct ColorBlocksGridView: View {
    let colors: [RGBAColor]
    let selectedColor: RGBAColor
    let onTap: (Int) -> Void

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 0), count: 5)

    var body: some View {
        LazyVGrid(columns: columns, spacing: 0) {
            ForEach(Array(colors.enumerated()), id: \.offset) { index, color in
                Button {
                    onTap(index)
                } label: {
                    Rectangle()
                        .fill(Color(
                            red: Double(color.red),
                            green: Double(color.green),
                            blue: Double(color.blue),
                            opacity: 1
                        ))
                        .aspectRatio(1, contentMode: .fit)
                        .overlay {
                            Rectangle()
                                .stroke(
                                    isSameColor(color, selectedColor) ? Color.white : Color.clear,
                                    lineWidth: 2
                                )
                        }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("色块 \(index + 1)")
                .accessibilityValue(hexLabel(color))
                .help(hexLabel(color))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private func isSameColor(_ lhs: RGBAColor, _ rhs: RGBAColor) -> Bool {
        abs(lhs.red - rhs.red) < 0.002 &&
        abs(lhs.green - rhs.green) < 0.002 &&
        abs(lhs.blue - rhs.blue) < 0.002
    }

    private func hexLabel(_ color: RGBAColor) -> String {
        String(format: "#%02X%02X%02X", Int((color.red * 255).rounded()),
               Int((color.green * 255).rounded()), Int((color.blue * 255).rounded()))
    }
}
