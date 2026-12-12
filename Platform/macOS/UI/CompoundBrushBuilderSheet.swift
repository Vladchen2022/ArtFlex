import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum CompoundBrushTipLibraryLayout {
    static let idealSize = CGSize(width: 820, height: 600)
    static let containerInset: CGFloat = 32
    static let thumbnailHeight: CGFloat = 88
    static let thumbnailInset: CGFloat = 8

    static func size(fitting containerSize: CGSize) -> CGSize {
        CGSize(
            width: min(idealSize.width, max(1, containerSize.width - containerInset)),
            height: min(idealSize.height, max(1, containerSize.height - containerInset))
        )
    }
}

private struct CompoundBrushEditorSizePreferenceKey: PreferenceKey {
    static let defaultValue = CGSize(
        width: CompoundBrushTipLibraryLayout.idealSize.width + CompoundBrushTipLibraryLayout.containerInset,
        height: CompoundBrushTipLibraryLayout.idealSize.height + CompoundBrushTipLibraryLayout.containerInset
    )

    static func reduce(value: inout CGSize, nextValue: () -> CGSize) {
        value = nextValue()
    }
}

/// A result-oriented brush editor. The active workspace brush is not
/// mutated while this sheet is open; Apply is the only operation that writes
/// the isolated draft back to the tool session.
struct CompoundBrushBuilderSheet: View {
    private enum TipLibraryTarget: String, Identifiable {
        case range
        case primary
        case secondary

        var id: String { rawValue }
        var title: String {
            switch self {
            case .range: return "笔触范围素材库"
            case .primary: return "笔尖 A 素材库"
            case .secondary: return "笔尖 B 素材库"
            }
        }

        var detailName: String {
            switch self {
            case .range: return "笔触范围"
            case .primary: return "重压笔尖 A"
            case .secondary: return "轻压笔尖 B"
            }
        }
    }

    @ObservedObject var viewModel: WorkspaceViewModel
    let onClose: () -> Void

    @State private var draftBrush: BrushSettings
    @State private var openingBrush: BrushSettings
    @State private var undoStack: [BrushSettings] = []
    @State private var redoStack: [BrushSettings] = []
    @State private var interactiveAnchor: BrushSettings?

    @State private var previewChannel: CompoundBrushPreviewChannel = .result
    @State private var previewBackground: CompoundBrushPreviewBackground = .light
    @State private var editorPage = "整体"
    @State private var addingVariant = false
    @State private var inputPressure: Float = 0
    @State private var tabletInput = false
    @State private var previewPressure: Float = 0.5
    @State private var previewPath: CompoundBrushPreviewPath? = .curve
    @State private var previewPathToken = 1
    @State private var clearToken = 0
    @State private var previewSeed: UInt32 = 0xA17F_1E25
    @State private var previewSeedLocked = true
    @State private var rangePreviewImage: CGImage?
    @State private var primaryPreviewImage: CGImage?
    @State private var secondaryPreviewImage: CGImage?
    @State private var lightPressurePreviewImage: CGImage?
    @State private var mediumPressurePreviewImage: CGImage?
    @State private var heavyPressurePreviewImage: CGImage?
    @State private var previewTask: Task<Void, Never>?
    @State private var previewGeneration = 0

    @State private var tipLibraryTarget: TipLibraryTarget?
    @State private var rangePendingSelection: BrushTipImageAssetID?
    @State private var primaryPendingSelection: BrushTipImageAssetID?
    @State private var secondaryPendingSelection: BrushTipImageAssetID?
    @State private var isSaveSheetPresented = false
    @State private var importMessage: String?
    @State private var editorViewportSize = CompoundBrushEditorSizePreferenceKey.defaultValue

    init(viewModel: WorkspaceViewModel, onClose: @escaping () -> Void) {
        self.viewModel = viewModel
        self.onClose = onClose
        var brush = viewModel.workspace.toolSession.brush
        if brush.compoundBrush.enabled {
            brush.materializeCompoundPrimaryTipIfNeeded()
        }
        _draftBrush = State(initialValue: brush)
        _openingBrush = State(initialValue: brush)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(Color.white.opacity(0.08))

            GeometryReader { proxy in
                if proxy.size.width >= 820 {
                    HStack(spacing: 0) {
                        previewColumn
                            .frame(width: min(max(proxy.size.width * 0.42, 360), 430))
                        Divider().overlay(Color.white.opacity(0.08))
                        settingsColumn
                    }
                } else {
                    ScrollView {
                        VStack(spacing: 0) {
                            previewColumn
                            Divider().overlay(Color.white.opacity(0.08))
                            settingsContent
                                .padding(16)
                        }
                    }
                }
            }

            Divider().overlay(Color.white.opacity(0.08))
            footer
        }
        .frame(minWidth: 760, idealWidth: 1040, minHeight: 660, idealHeight: 760)
        .background {
            GeometryReader { proxy in
                Color.clear.preference(
                    key: CompoundBrushEditorSizePreferenceKey.self,
                    value: proxy.size
                )
            }
        }
        .onPreferenceChange(CompoundBrushEditorSizePreferenceKey.self) { size in
            guard size.width > 0, size.height > 0 else { return }
            editorViewportSize = size
        }
        .background(Color(red: 0.10, green: 0.10, blue: 0.11))
        .foregroundStyle(.white)
        .preferredColorScheme(.dark)
        .interactiveDismissDisabled()
        .onAppear {
            previewPathToken &+= 1
            schedulePreviews(immediate: true)
        }
        .onChange(of: draftBrush) { _, _ in
            if previewSeedLocked == false { randomizePreviewSeed() }
            schedulePreviews()
        }
        .onChange(of: previewSeed) { _, _ in schedulePreviews(immediate: true) }
        .onDisappear {
            previewTask?.cancel()
            previewTask = nil
        }
        .sheet(item: $tipLibraryTarget, onDismiss: { addingVariant = false }) { target in
            tipImageLibrarySheet(for: target)
        }
        .sheet(isPresented: $isSaveSheetPresented) {
            CompoundBrushSaveSheet(
                brush: draftBrush,
                library: viewModel.workspace.brushLibrary,
                onSave: saveNamedPreset,
                onCancel: { isSaveSheetPresented = false }
            )
        }
        .alert("Krita 预设导入", isPresented: Binding(get:{importMessage != nil},set:{if !$0 {importMessage=nil}})) {
            Button("确定") { importMessage=nil }
        } message: { Text(importMessage ?? "") }
    }

    private var header: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("笔刷工作室 · 0905.2")
                    .font(.system(size: 17, weight: .bold))
                Text(draftBrush.engineV2?.combination == .overlayMask
                     ? "主笔尖颜料 · 蒙版盖印 · 浓度压感" : "独立盖印 · 流量累积 · 压力混合")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.52))
            }

            Spacer()

            if draftBrush != openingBrush {
                Label("未应用", systemImage: "circle.fill")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.orange)
            }

            Button(action: undo) { Image(systemName: "arrow.uturn.backward") }
                .keyboardShortcut("z", modifiers: .command)
                .disabled(undoStack.isEmpty && interactiveAnchor == nil)
                .buttonTooltip("撤销编辑")
            Button(action: redo) { Image(systemName: "arrow.uturn.forward") }
                .keyboardShortcut("z", modifiers: [.command, .shift])
                .disabled(redoStack.isEmpty)
                .buttonTooltip("重做编辑")
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 18)
        .frame(height: 58)
    }

    private var previewColumn: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text("实时试笔")
                    .font(.system(size: 13, weight: .bold))
                if draftBrush.compoundBrush.enabled {
                    Picker("预览", selection: $previewChannel) {
                        Text("结果").tag(CompoundBrushPreviewChannel.result)
                        Text(draftBrush.engineV2?.combination == .overlayMask ? "主笔尖" : "笔尖 A").tag(CompoundBrushPreviewChannel.primary)
                        Text(draftBrush.engineV2?.combination == .overlayMask ? "蒙版" : "笔尖 B").tag(CompoundBrushPreviewChannel.secondary)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .controlSize(.small)
                } else {
                    Text("普通笔刷")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.58))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Color.white.opacity(0.06), in: Capsule())
                }
                Spacer()
                Menu {
                    ForEach(CompoundBrushPreviewBackground.allCases) { background in
                        Button {
                            previewBackground = background
                        } label: {
                            Label(background.rawValue, systemImage: background.systemImage)
                        }
                    }
                } label: {
                    Image(systemName: previewBackground.systemImage)
                }
                .menuStyle(.borderlessButton)
                Button {
                    clearToken &+= 1
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
            }

            BrushEditorMetalPreview(
                brush: drawingPadBrush,
                color: viewModel.workspace.toolSession.selectedColor,
                pigmentPalette: previewPigmentPalette,
                pressure: previewPressure,
                background: previewBackground,
                clearToken: clearToken,
                seed: previewSeed,
                pattern: previewPath,
                patternToken: previewPathToken,
                onPressure: { value,tablet in inputPressure=value;tabletInput=tablet }
            )
            .aspectRatio(1,contentMode:.fit)
            .overlay(RoundedRectangle(cornerRadius: 9).stroke(Color.white.opacity(0.11), lineWidth: 1))

            Text("修改参数会重新计算试笔；与主画布共用 Metal 绘制引擎")
                .font(.system(size: 10)).foregroundStyle(.secondary)

            HStack(spacing: 6) {
                Text("试笔")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.48))
                ForEach(CompoundBrushPreviewPath.allCases) { path in
                    Button {
                        previewPath = path
                        previewPathToken &+= 1
                    } label: {
                        Image(systemName: path.systemImage)
                            .frame(width: 26, height: 24)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(previewPath == path ? Color.accentColor : Color.white.opacity(0.68))
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(previewPath == path ? Color.accentColor.opacity(0.14) : Color.white.opacity(0.05))
                    )
                    .buttonTooltip(path.rawValue)
                }
                Spacer()
                Button {
                    previewSeedLocked.toggle()
                } label: {
                    Image(systemName: previewSeedLocked ? "lock.fill" : "lock.open")
                }
                .buttonStyle(.borderless)
                .foregroundStyle(previewSeedLocked ? Color.accentColor : Color.white.opacity(0.6))
                Button(action: randomizePreviewSeed) { Image(systemName: "dice.fill") }
                    .buttonStyle(.borderless)
                    .buttonTooltip("重新随机纹理")
            }

            HStack(spacing: 8) {
                Text("模拟压力")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.5))
                Slider(
                    value: Binding(
                        get: { Double(previewPressure) },
                        set: { previewPressure = Float($0) }
                    ),
                    in: 0.05...1
                )
                .controlSize(.small)
                Text("\(Int((previewPressure * 100).rounded()))%")
                    .font(.system(size: 10, weight: .semibold).monospacedDigit())
                    .frame(width: 38, alignment: .trailing)
                    .foregroundStyle(Color.white.opacity(0.62))
            }

            Text(tabletInput ? "数位笔输入 \(Int(inputPressure*100))% → 校准 \(Int((draftBrush.engineV2?.pressure(inputPressure) ?? inputPressure)*100))%" : "鼠标使用模拟压力 · 数位笔自动使用真实压力")
                .font(.system(size:10)).foregroundStyle(.secondary)

            editorSlider(
                title: "笔刷大小",
                value: Double(draftBrush.size),
                range: 1...512,
                scale: .logarithmic,
                valueText: { "\(Int($0.rounded())) px" }
            ) { brush, value in
                brush.size = Float(value)
            }

            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Text("轻压 / 中压 / 重压")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(Color.white.opacity(0.62))
                    Spacer()
                    if previewTask != nil { ProgressView().controlSize(.mini) }
                }
                HStack(spacing: 7) {
                    pressurePreviewCell(image: lightPressurePreviewImage, label: "20%")
                    pressurePreviewCell(image: mediumPressurePreviewImage, label: "50%")
                    pressurePreviewCell(image: heavyPressurePreviewImage, label: "85%")
                }
            }

            Spacer(minLength: 0)
        }
        .padding(16)
        .background(Color.black.opacity(0.14))
    }

    private var settingsColumn: some View {
        ScrollView(.vertical, showsIndicators: true) {
            settingsContent
                .padding(18)
        }
    }

    private var settingsContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            if draftBrush.engineV2 == nil {
                editorPanel(title: "旧版笔刷 · 保留原效果", detail: "当前预览仍使用旧引擎。重建只修改编辑草稿，不覆盖原预设。") {
                    Button("以当前素材重建 V2") { performEdit { $0.rebuildWithV2() } }
                        .buttonStyle(CompoundEditorButtonStyle(isProminent: true))
                    v2StartingPoints
                }
            } else {
                HStack(spacing: 5) {
                    ForEach(["整体", "笔尖 A", "笔尖 B", "压力", "范围"], id: \.self) { page in
                        Button(draftBrush.engineV2?.combination == .overlayMask
                               ? (["笔尖 A":"主笔尖", "笔尖 B":"蒙版笔尖", "压力":"浓度压感"][page] ?? page) : page) { editorPage = page }
                            .buttonStyle(CompoundEditorButtonStyle(isProminent: editorPage == page))
                    }
                }
                switch editorPage {
                case "笔尖 A": v2TipPage(.primary)
                case "笔尖 B": v2TipPage(.secondary)
                case "压力": v2PressurePage
                case "范围": v2RangePage
                default: v2OverallPage
                }
            }
        }
        .frame(maxWidth: 620, alignment: .topLeading)
    }

    private var v2StartingPoints: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button("新建实色笔") { replaceDraft(.v2Default); editorPage = "整体" }
                Button("旧版随机颗粒") { replaceDraft(.v2Crayon); editorPage = "整体" }
            }
            Button("导入 Krita 叠加蒙版笔刷…", action: importKritaBrush)
        }
        .buttonStyle(CompoundEditorButtonStyle(isProminent: false))
    }

    private func importKritaBrush() {
        viewModel.selectKritaBrushURLFromDisk { url in
            guard let url else { return }
            do {
                let imported=try KritaMaskedBrushImporter.load(url:url)
                replaceDraft(imported.brush);editorPage="压力"
                importMessage="\(imported.name)\n\n"+imported.notes.joined(separator:"\n")+"\n\n只修改了编辑草稿。请调整试笔大小，满意后另存为新笔刷。"
            } catch { importMessage=error.localizedDescription }
        }
    }

    private var v2OverallPage: some View {
        VStack(spacing: 16) {
            editorPanel(title: "从可用的画笔开始", detail: "起点会替换当前草稿；随时可撤销或恢复打开状态。") { v2StartingPoints }
            brushStructureSection
            editorPanel(title: "颜色与流量", detail: "不透明度决定这一次笔触的上限；流量决定每次盖印落下多少颜料。抬笔重画可继续加深。") {
                editorSlider(title: "不透明度", value: Double(draftBrush.opacity), range: 0.01...1, valueText: percentText) { $0.opacity = Float($1) }
                v2Slider("流量", key: \.flow, range: 0.01...1)
                v2Slider("流量压感", key: \.pressureFlow)
                v2Slider("轻压最低流量", key: \.minimumFlow)
                Text(draftBrush.engineV2?.combination == .overlayMask
                     ? "浓度还受主笔尖压感曲线控制。叠加蒙版会随主笔尖浓度提高，从颗粒逐渐填实。"
                     : "100% 不透明度 + 100% 流量可直接画实。无需寻找或切换‘不透明度封顶’。")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
            if draftBrush.compoundBrush.enabled {
                editorPanel(title: "组合方法", detail: "叠加蒙版：主笔尖形成颜料浓度，蒙版的盖印改变局部覆盖。浓度越高，肌理空隙越容易填实。") {
                    Picker("组合方法", selection: Binding(get: { draftBrush.engineV2!.combination }, set: { value in performEdit {
                        $0.engineV2?.combination = value
                        $0.engineV2?.secondaryContribution = value == .stampMask ? .primaryOnly : BrushEngineV2.complementarySecondary
                        if value == .overlayMask {
                            if $0.compoundBrush.primary == nil { $0.compoundBrush.primary = $0.primaryTipAsCompoundSecondary }
                            $0.compoundBrush.primary?.pressureOpacityAmount = 1
                            $0.compoundBrush.primary?.opacityPressureCurve = .identity
                            $0.compoundBrush.globalPressureOpacityAmount = 0
                        }
                    } })) {
                        ForEach(BrushEngineV2.Combination.allCases) { Text($0.rawValue).tag($0) }
                    }.pickerStyle(.segmented)
                }
            }
            editorPanel(title: "整体尺寸与透明压感", detail: draftBrush.engineV2?.combination == .overlayMask
                        ? "主笔尖与蒙版的浓度曲线在‘浓度压感’页。整体透明压感会再乘一次，建议保持关闭。"
                        : "默认透明压感关闭，轻压保留颜料颜色。压力也可以只改变 A/B 肌理。") {
                editorSlider(title: draftBrush.compoundBrush.enabled ? "A 间距" : "间距",value:Double(draftBrush.quickSpacingPercent),range:1...1000,scale:.logarithmic,
                    valueText:{"\(Int($0.rounded()))%"}) { $0.quickSpacingPercent=Float($1) }
                editorSlider(title: draftBrush.compoundBrush.enabled ? "A 尺寸随机" : "尺寸随机",value:Double(draftBrush.quickSizeJitterAmount),range:0...1,valueText:percentText) { $0.quickSizeJitterAmount=Float($1) }
                editorSlider(title: "尺寸压感", value: Double(displayedPressureSizeAmount), range: 0...1, valueText: percentText) { brush, value in
                    if brush.compoundBrush.enabled { brush.compoundBrush.globalPressureSizeAmount = Float(value) }
                    else { brush.pressureSizeAmount = Float(value) }
                }
                editorSlider(title: "透明压感", value: Double(displayedPressureOpacityAmount), range: 0...1, valueText: percentText) { brush, value in
                    if brush.compoundBrush.enabled { brush.compoundBrush.globalPressureOpacityAmount = Float(value) }
                    else { brush.pressureOpacityAmount = Float(value) }
                }
            }
            editorPanel(title: "颜色变化", detail: "与主面板的杂色、仿真油画笔共享设置；颜色运算继续使用原有颜料模块。") {
                editorSlider(title:"杂色",value:Double(draftBrush.effectivePaintJitterAmount),range:0...1,valueText:percentText) { brush,value in
                    if brush.compoundBrush.enabled { brush.compoundBrush.globalPaintJitterAmount=Float(value) }
                    else { brush.paintJitterAmount=Float(value) }
                }
                editorSlider(title:"明暗对比",value:Double(draftBrush.effectivePaintContrastAmount),range:0...1,valueText:percentText) { brush,value in
                    if brush.compoundBrush.enabled { brush.compoundBrush.globalPaintContrastAmount=Float(value) }
                    else { brush.paintContrastAmount=Float(value) }
                }
                Toggle("仿真油画笔",isOn:Binding(get:{draftBrush.oilPaint.isEnabled},set:{value in performEdit{$0.oilPaint.isEnabled=value}}))
                    .disabled(!oilPaintIsAvailable)
                if draftBrush.oilPaint.isEnabled {
                    editorSlider(title:"新色装载",value:Double(draftBrush.oilPaint.newColorLoad),range:0...1,valueText:percentText) { $0.oilPaint.newColorLoad=Float($1) }
                    editorSlider(title:"明度跟随",value:Double(draftBrush.oilPaint.lightnessFollow),range:0...1,valueText:percentText) { $0.oilPaint.lightnessFollow=Float($1) }
                }
            }
        }
    }

    private func v2Slider(_ title: String, key: WritableKeyPath<BrushEngineV2, Float>, range: ClosedRange<Double> = 0...1) -> some View {
        editorSlider(title: title, value: Double(draftBrush.engineV2?[keyPath: key] ?? 0), range: range, valueText: percentText) { brush,value in
            brush.engineV2?[keyPath: key] = Float(value)
        }
    }

    private func v2TipPage(_ target: TipLibraryTarget) -> some View {
        let primary = target == .primary
        let actualTarget: TipLibraryTarget = primary && !draftBrush.compoundBrush.enabled ? .range : target
        let tip = actualTarget == .range ? draftBrush.primaryTipAsCompoundSecondary : (primary ? draftBrush.resolvedCompoundPrimaryTip : draftBrush.compoundBrush.secondary)
        let variants = primary ? draftBrush.engineV2?.primaryVariants.count ?? 0 : draftBrush.engineV2?.secondaryVariants.count ?? 0
        return VStack(spacing: 16) {
            editorPanel(title: draftBrush.engineV2?.combination == .overlayMask ? (primary ? "主笔尖 · 颜料" : "蒙版笔尖 · 肌理") : (primary ? "笔尖 A" : "笔尖 B"), detail: "保持素材原始灰度。间距沿笔迹计算，每个笔尖独立盖印。") {
                tipCard(title: "笔尖素材", summary: compoundTipSummary(tip,customLabel: "自定义素材"), image: actualTarget == .range ? rangePreviewImage : (primary ? primaryPreviewImage : secondaryPreviewImage),
                    target: actualTarget, selectedShape: tip.tipShape) { shape in
                        performEdit { brush in
                            if actualTarget == .range { setRangeTipShape(shape,brush:&brush) }
                            else { setCompoundTipShape(shape,target:target,brush:&brush) }
                        }
                    }
                compoundTipControls(actualTarget)
                v2Slider("盖印流量", key: primary ? \.primaryFlow : \.secondaryFlow, range: 0.01...1)
                editorSlider(title: "素材对比度", value: Double(primary ? draftBrush.engineV2!.primaryContrast : draftBrush.engineV2!.secondaryContrast), range: 0.25...3,
                    valueText: { String(format:"%.2fx",$0) }) { brush,value in
                        if primary { brush.engineV2?.primaryContrast = Float(value) } else { brush.engineV2?.secondaryContrast = Float(value) }
                    }
                HStack {
                    Text("\(variants + 1) 张素材 · 每印随机，避免连续重复").font(.system(size:11)).foregroundStyle(.secondary)
                    Spacer()
                    Button("添加变体") { addingVariant = true; prepareTipLibrary(actualTarget); tipLibraryTarget = actualTarget }
                        .disabled(tip.customTipMaskData == nil)
                        .help("先选一张图像笔尖，再添加随机变体")
                    if variants>0 {
                        Button("清除变体") { performEdit { if primary { $0.engineV2?.primaryVariants=[] } else { $0.engineV2?.secondaryVariants=[] } } }
                    }
                }.buttonStyle(CompoundEditorButtonStyle(isProminent:false))
            }
        }
    }

    private var v2PressurePage: some View {
        VStack(spacing:16) {
            editorPanel(title:"手感校准", detail:"正常重压只需达到这个输入值，就映射为 100%。降低数值适合轻手；不会改变源图案。") {
                v2Slider("正常重压输入",key:\.inputMaximum,range:0.2...1)
            }
            if draftBrush.engineV2?.combination == .overlayMask {
                if let name=draftBrush.engineV2?.referenceName {
                    Text("参考预设 · \(name)").font(.system(size:12,weight:.semibold))
                }
                overlayOpacityPanel(primary:true)
                overlayOpacityPanel(primary:false)
            } else {
              editorPanel(title:"压力如何分配 A / B",detail:"横向是轻、中、重压力。两支笔各自控制，不强制互相扣除；同时 100% 可以同时落色。") {
                Button("恢复轻 B / 重 A") { performEdit { brush in
                    let isMask = brush.engineV2?.combination == .stampMask
                    brush.engineV2?.primaryContribution = .default
                    brush.engineV2?.secondaryContribution = isMask ? .primaryOnly : BrushEngineV2.complementarySecondary
                } }
                    .buttonStyle(CompoundEditorButtonStyle(isProminent:false))
                ForEach([true,false],id:\.self) { primary in
                    Text(primary ? "A 的贡献" : "B 的贡献").font(.system(size:12,weight:.bold))
                    ForEach(0..<3) { point in
                        let curve = primary ? draftBrush.engineV2!.primaryContribution : draftBrush.engineV2!.secondaryContribution
                        let values=[curve.primaryAtLowPressure,curve.primaryAtMidPressure,curve.primaryAtHighPressure]
                        editorSlider(title:["轻压","中压","重压"][point],value:Double(values[point]),range:0...1,valueText:percentText) { brush,value in
                            var c=primary ? brush.engineV2!.primaryContribution : brush.engineV2!.secondaryContribution
                            if point==0 { c.primaryAtLowPressure=Float(value) }
                            else if point==1 { c.primaryAtMidPressure=Float(value) }
                            else { c.primaryAtHighPressure=Float(value) }
                            if primary { brush.engineV2?.primaryContribution=c } else { brush.engineV2?.secondaryContribution=c }
                        }
                    }
                }
            }
            }
        }
    }

    private func overlayOpacityPanel(primary: Bool) -> some View {
        let tip=primary ? draftBrush.resolvedCompoundPrimaryTip : draftBrush.compoundBrush.secondary
        let state=tip.opacityPressureCurve ?? .identity
        return editorPanel(title:primary ? "主笔尖浓度" : "蒙版笔尖浓度",
            detail:primary ? "主笔尖越浓，叠加后越实；低浓度时保留更多肌理。" : "控制蒙版盖印的浓度，不是 B 在颜色中的占比。") {
            editorSlider(title:"不透明度压感",value:Double(tip.pressureOpacityAmount),range:0...1,valueText:percentText) { brush,value in
                if primary {brush.compoundBrush.primary?.pressureOpacityAmount=Float(value)}
                else {brush.compoundBrush.secondary.pressureOpacityAmount=Float(value)}
            }
            CurveEditorView(state:state,isEnabled:true,appearance:.dark,onEditingChanged:handleInteractiveEditing) { next in
                previewEdit { brush in
                    if primary {brush.compoundBrush.primary?.opacityPressureCurve=next}
                    else {brush.compoundBrush.secondary.opacityPressureCurve=next}
                }
            }.frame(height:170)
            Text("横轴：输入压力　纵轴：笔尖浓度 · 拖动节点；双击中间节点删除")
                .font(.system(size:10)).foregroundStyle(.secondary)
            ForEach(state.points.indices,id:\.self) { index in
                let point=state.points[index]
                editorSlider(title:"点 \(index+1) 压力",value:Double(point.x),range:0...1,valueText:percentText) { brush,value in
                    var curve=primary ? brush.resolvedCompoundPrimaryTip.opacityPressureCurve ?? .identity : brush.compoundBrush.secondary.opacityPressureCurve ?? .identity
                    curve=curve.movingPoint(at:index,to:.init(x:Float(value),y:point.y))
                    if primary {brush.compoundBrush.primary?.opacityPressureCurve=curve} else {brush.compoundBrush.secondary.opacityPressureCurve=curve}
                }
                editorSlider(title:"点 \(index+1) 浓度",value:Double(point.y),range:0...1,valueText:percentText) { brush,value in
                    var curve=primary ? brush.resolvedCompoundPrimaryTip.opacityPressureCurve ?? .identity : brush.compoundBrush.secondary.opacityPressureCurve ?? .identity
                    curve=curve.movingPoint(at:index,to:.init(x:point.x,y:Float(value)))
                    if primary {brush.compoundBrush.primary?.opacityPressureCurve=curve} else {brush.compoundBrush.secondary.opacityPressureCurve=curve}
                }
            }
        }
    }

    private var v2RangePage: some View {
        editorPanel(title:"可选的笔触范围",detail:"默认由 A/B 的真实盖印形成外形。开启后，第三个笔尖只裁切范围，不落色。") {
            Toggle("限制在单独的笔触范围内",isOn:Binding(get:{draftBrush.engineV2?.clipsToRange ?? false},set:{value in performEdit{$0.engineV2?.clipsToRange=value}}))
            if draftBrush.engineV2?.clipsToRange == true {
                tipCard(title:"范围素材",summary:rangeTipSummary,image:rangePreviewImage,target:.range,selectedShape:draftBrush.tipShape) { shape in performEdit { setRangeTipShape(shape,brush:&$0) } }
                compoundTipControls(.range)
            }
        }
    }

    private var brushStructureSection: some View {
        editorPanel(title: "笔刷结构", detail: "普通笔刷和组合笔刷共用同一套常用参数与叠加设置") {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("组合笔刷")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(Color.white.opacity(0.9))
                    Text(draftBrush.compoundBrush.enabled
                         ? (draftBrush.engineV2?.combination == .overlayMask ? "主笔尖绘制颜料，蒙版笔尖调制覆盖" : "A 与 B 都实际绘制，压力决定两者贡献") : "当前只使用主笔尖 A")
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.5))
                }
                Spacer()
                Toggle(
                    "",
                    isOn: Binding(
                        get: { draftBrush.compoundBrush.enabled },
                        set: { enabled in
                            performEdit { $0.setCompoundBrushEnabledUsingArtistDefault(enabled) }
                            if enabled == false { previewChannel = .result }
                        }
                    )
                )
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
            }
            .padding(10)
            .background(Color.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.white.opacity(0.08), lineWidth: 1))
        }
    }

    private func compoundTipControls(_ target: TipLibraryTarget) -> some View {
        let tip = target == .range ? draftBrush.primaryTipAsCompoundSecondary : target == .primary
            ? draftBrush.resolvedCompoundPrimaryTip
            : draftBrush.compoundBrush.secondary
        return VStack(alignment: .leading, spacing: 8) {
            if target != .range { editorSlider(
                title: "相对笔刷尺寸",
                value: Double(tip.relativeSizeRatio),
                range: 0.05...4,
                valueText: { String(format: "%.2fx", $0) }
            ) { brush, value in
                updateCompoundTip(target, brush: &brush) {
                    $0.sizeMode = .relativeToPrimary
                    $0.relativeSizeRatio = Float(value)
                }
            } }

            editorSlider(
                title: "间距",
                value: Double(tip.spacingPercent),
                range: 1...1_000,
                scale: .logarithmic,
                valueText: { "\(Int($0.rounded()))%" }
            ) { brush, value in
                updateCompoundTip(target, brush: &brush) { $0.spacingPercent = Float(value) }
            }

            if target != .range { editorSlider(
                title: "笔尖不透明度",
                value: Double(tip.opacity),
                range: 0...1,
                valueText: percentText
            ) { brush, value in
                updateCompoundTip(target, brush: &brush) { $0.opacity = Float(value) }
            } }

            editorSlider(
                title: "位置散布",
                value: Double(tip.scatterAmount),
                range: 0...2,
                valueText: { "\(Int(($0 * 100).rounded()))%" }
            ) { brush, value in
                updateCompoundTip(target, brush: &brush) { $0.scatterAmount = Float(value) }
            }

            editorSlider(
                title: "尺寸随机",
                value: Double(tip.sizeJitterAmount),
                range: 0...1,
                valueText: percentText
            ) { brush, value in
                updateCompoundTip(target, brush: &brush) { $0.sizeJitterAmount = Float(value) }
            }

            editorSlider(
                title: "基础角度",
                value: Double(tip.angleDegrees),
                range: -180...180,
                valueText: { "\(Int($0.rounded()))°" }
            ) { brush, value in
                updateCompoundTip(target, brush: &brush) { $0.angleDegrees = Float(value) }
            }

            editorSlider(
                title: "角度随机",
                value: Double(tip.angleJitterAmount),
                range: 0...1,
                valueText: { "\(Int(($0 * 180).rounded()))°" }
            ) { brush, value in
                updateCompoundTip(target, brush: &brush) { $0.angleJitterAmount = Float(value) }
            }

            editorSlider(
                title: "尺寸压感",
                value: Double(tip.pressureSizeAmount),
                range: 0...1,
                valueText: percentText
            ) { brush, value in
                updateCompoundTip(target, brush: &brush) { $0.pressureSizeAmount = Float(value) }
            }

            editorSlider(title: "透明压感",value:Double(tip.pressureOpacityAmount),range:0...1,valueText:percentText) { brush,value in
                updateCompoundTip(target,brush:&brush) { $0.pressureOpacityAmount=Float(value) }
            }

            editorSlider(title: "圆度",value:Double(tip.roundness),range:0.05...1,valueText:percentText) { brush,value in
                updateCompoundTip(target,brush:&brush) { $0.roundness=Float(value) }
            }

            if draftBrush.engineV2 != nil && tip.tipShape == .customRound && tip.customTipMaskData != nil {
                editorSlider(title: "素材边缘柔化",value:Double(tip.softness),range:0...1,valueText:percentText) { brush,value in
                    updateCompoundTip(target,brush:&brush) { $0.softness=Float(value) }
                }
            }

            HStack(spacing: 10) {
                Text("跟随笔迹方向")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.82))
                    .frame(width: 92, alignment: .leading)
                Toggle(
                    "",
                    isOn: Binding(
                        get: { tip.followsStrokeDirection },
                        set: { follows in
                            performEdit { brush in
                                updateCompoundTip(target, brush: &brush) { $0.followsStrokeDirection = follows }
                            }
                        }
                    )
                )
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                Spacer()
            }
        }
    }

    private func updateCompoundTip(
        _ target: TipLibraryTarget,
        brush: inout BrushSettings,
        edit: (inout CompoundSecondaryTipSettings) -> Void
    ) {
        brush.materializeCompoundPrimaryTipIfNeeded()
        switch target {
        case .range:
            var tip = brush.primaryTipAsCompoundSecondary
            edit(&tip)
            brush.spacingPercent = tip.spacingPercent
            brush.scatterAmount = tip.scatterAmount
            brush.sizeJitterAmount = tip.sizeJitterAmount
            brush.angleJitterAmount = tip.angleJitterAmount
            brush.stampRotationDegrees = tip.angleDegrees
            brush.followsStrokeDirection = tip.followsStrokeDirection
            brush.pressureSizeAmount = tip.pressureSizeAmount
            brush.pressureOpacityAmount = tip.pressureOpacityAmount
            brush.customTipRoundness = tip.roundness
            brush.customTipSoftness = tip.softness
        case .primary:
            guard var tip = brush.compoundBrush.primary else { return }
            edit(&tip)
            brush.compoundBrush.primary = tip
        case .secondary:
            edit(&brush.compoundBrush.secondary)
        }
    }

    private var footer: some View {
        HStack(spacing: 9) {
            Button {
                replaceDraft(openingBrush)
            } label: {
                Label("恢复打开状态", systemImage: "arrow.uturn.backward")
            }
            .buttonStyle(CompoundEditorButtonStyle(isProminent: false))
            .disabled(draftBrush == openingBrush)

            Spacer()

            Button {
                isSaveSheetPresented = true
            } label: {
                Label("另存为新笔刷…", systemImage: "square.and.arrow.down")
            }
            .buttonStyle(CompoundEditorButtonStyle(isProminent: false))

            Button("取消", action: onClose)
                .buttonStyle(CompoundEditorButtonStyle(isProminent: false))

            Button("应用到当前画笔") {
                applyDraftAndClose()
            }
            .buttonStyle(CompoundEditorButtonStyle(isProminent: true))
            .keyboardShortcut(.defaultAction)
        }
        .padding(.horizontal, 16)
        .frame(height: 52)
    }

    private func editorPanel<Content: View>(
        title: String,
        detail: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 12, weight: .bold))
                Text(detail)
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.46))
            }
            content()
        }
        .padding(13)
        .background(panelBackground)
    }

    private var panelBackground: some View {
        RoundedRectangle(cornerRadius: 10)
            .fill(Color.white.opacity(0.035))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.white.opacity(0.07), lineWidth: 1))
    }

    private func tipCard(
        title: String,
        summary: String,
        image: CGImage?,
        target: TipLibraryTarget,
        selectedShape: BrushTipShape,
        onShape: @escaping (BrushTipShape) -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title)
                .font(.system(size: 10, weight: .bold))
            ZStack {
                Color.black.opacity(0.3)
                if let image {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .interpolation(.none)
                        .scaledToFit()
                        .padding(8)
                }
            }
            .frame(height: 82)
            .clipShape(RoundedRectangle(cornerRadius: 7))

            Text(summary)
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.56))
                .lineLimit(1)

            HStack(spacing: 6) {
                Menu {
                    ForEach(BrushTipShape.allCases, id: \.self) { shape in
                        Button(shape.displayName) { onShape(shape) }
                    }
                } label: {
                    Label(selectedShape.displayName, systemImage: "circle.grid.cross")
                        .frame(maxWidth: .infinity)
                }
                .menuStyle(.borderlessButton)

                Button {
                    prepareTipLibrary(target)
                } label: {
                    Image(systemName: "photo.on.rectangle")
                        .frame(width: 25, height: 23)
                }
                .buttonStyle(.plain)
                .background(Color.white.opacity(0.065), in: RoundedRectangle(cornerRadius: 6))
                .buttonTooltip("从素材库选择")
            }
        }
        .padding(9)
        .frame(maxWidth: .infinity)
        .background(Color.white.opacity(0.035), in: RoundedRectangle(cornerRadius: 8))
    }

    private func editorSlider(
        title: String,
        value: Double,
        range: ClosedRange<Double>,
        scale: CompoundEditorSliderScale = .linear,
        valueText: @escaping (Double) -> String,
        update: @escaping (inout BrushSettings, Double) -> Void
    ) -> some View {
        CompoundEditorSlider(
            title: title,
            value: value,
            range: range,
            scale: scale,
            valueText: valueText,
            onPreview: { value in previewEdit { update(&$0, value) } },
            onCommit: { value in previewEdit { update(&$0, value) } },
            onEditingChanged: handleInteractiveEditing
        )
    }

    private var displayedPressureSizeAmount: Float {
        draftBrush.compoundBrush.enabled
            ? draftBrush.compoundBrush.globalPressureSizeAmount
            : draftBrush.pressureSizeAmount
    }

    private var displayedPressureOpacityAmount: Float {
        draftBrush.compoundBrush.enabled
            ? draftBrush.compoundBrush.globalPressureOpacityAmount
            : draftBrush.pressureOpacityAmount
    }

    private var oilPaintIsAvailable: Bool {
        draftBrush.effectivePaintJitterAmount > 0.001
    }

    private var drawingPadBrush: BrushSettings {
        switch previewChannel {
        case .result:
            return draftBrush
        case .primary:
            return compoundTipPreviewBrush(
                from: draftBrush,
                tip: draftBrush.compoundBrush.enabled ? draftBrush.resolvedCompoundPrimaryTip : draftBrush.primaryTipAsCompoundSecondary
            )
        case .secondary:
            return compoundTipPreviewBrush(
                from: draftBrush,
                tip: draftBrush.compoundBrush.secondary,
                primary: false
            )
        }
    }

    private var previewPigmentPalette: BrushPigmentPalette {
        var session = viewModel.workspace.toolSession
        session.brush = drawingPadBrush
        return session.activeOilPaintPalette
    }

    private var rangeTipSummary: String {
        if draftBrush.tipShape == .customRound {
            switch draftBrush.customTipSourceSemantic {
            case .importedImage: return draftBrush.customTipImportedSourceInfo?.sourceLabel ?? "导入图像"
            case .customMask: return "自定义绘制笔尖"
            case .procedural: return "自定义圆形"
            }
        }
        return draftBrush.tipShape.displayName
    }

    private func compoundTipSummary(
        _ tip: CompoundSecondaryTipSettings,
        customLabel: String
    ) -> String {
        if tip.tipShape == .customRound {
            switch tip.sourceSemantic {
            case .importedImage: return tip.importedSourceInfo?.sourceLabel ?? "导入图像"
            case .customMask: return customLabel
            case .procedural: return "自定义圆形"
            }
        }
        return tip.tipShape.displayName
    }

    private func setRangeTipShape(_ shape: BrushTipShape, brush: inout BrushSettings) {
        brush.tipShape = shape
        brush.customTipSourceSemantic = .procedural
        brush.customTipAssetID = nil
        brush.customTipImportedSourceInfo = nil
        brush.customTipMaskData = nil
        brush.customTipEnvelopeMaskData = nil
    }

    private func setCompoundTipShape(
        _ shape: BrushTipShape,
        target: TipLibraryTarget,
        brush: inout BrushSettings
    ) {
        brush.materializeCompoundPrimaryTipIfNeeded()
        switch target {
        case .range:
            setRangeTipShape(shape, brush: &brush)
        case .primary:
            brush.compoundBrush.primary?.tipShape = shape
            brush.compoundBrush.primary?.sourceSemantic = .procedural
            brush.compoundBrush.primary?.tipAssetID = nil
            brush.compoundBrush.primary?.importedSourceInfo = nil
            brush.compoundBrush.primary?.customTipMaskData = nil
        case .secondary:
            brush.compoundBrush.secondary.tipShape = shape
            brush.compoundBrush.secondary.sourceSemantic = .procedural
            brush.compoundBrush.secondary.tipAssetID = nil
            brush.compoundBrush.secondary.importedSourceInfo = nil
            brush.compoundBrush.secondary.customTipMaskData = nil
        }
    }

    private func pressurePreviewCell(image: CGImage?, label: String) -> some View {
        VStack(spacing: 3) {
            ZStack {
                Color.black.opacity(0.32)
                if let image {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .interpolation(.none)
                        .scaledToFit()
                        .padding(4)
                }
            }
            .frame(height: 48)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            Text(label)
                .font(.system(size: 9, weight: .semibold).monospacedDigit())
                .foregroundStyle(Color.white.opacity(0.45))
        }
        .frame(maxWidth: .infinity)
    }

    private func percentText(_ value: Double) -> String {
        "\(Int((value * 100).rounded()))%"
    }

    private func handleInteractiveEditing(_ isEditing: Bool) {
        if isEditing {
            if interactiveAnchor == nil { interactiveAnchor = draftBrush }
        } else {
            finishInteractiveEditing()
        }
    }

    private func previewEdit(_ edit: (inout BrushSettings) -> Void) {
        var updated = draftBrush
        edit(&updated)
        draftBrush = updated
    }

    private func performEdit(_ edit: (inout BrushSettings) -> Void) {
        finishInteractiveEditing()
        var updated = draftBrush
        edit(&updated)
        replaceDraft(updated)
    }

    private func replaceDraft(_ updated: BrushSettings) {
        guard updated != draftBrush else { return }
        undoStack.append(draftBrush)
        trimHistory(&undoStack)
        redoStack.removeAll(keepingCapacity: true)
        draftBrush = updated
    }

    private func finishInteractiveEditing() {
        guard let anchor = interactiveAnchor else { return }
        interactiveAnchor = nil
        guard anchor != draftBrush else { return }
        undoStack.append(anchor)
        trimHistory(&undoStack)
        redoStack.removeAll(keepingCapacity: true)
    }

    private func undo() {
        finishInteractiveEditing()
        guard let previous = undoStack.popLast() else { return }
        redoStack.append(draftBrush)
        draftBrush = previous
    }

    private func redo() {
        finishInteractiveEditing()
        guard let next = redoStack.popLast() else { return }
        undoStack.append(draftBrush)
        draftBrush = next
    }

    private func trimHistory(_ stack: inout [BrushSettings]) {
        if stack.count > 60 { stack.removeFirst(stack.count - 60) }
    }

    private func applyDraftAndClose() {
        finishInteractiveEditing()
        viewModel.restoreCompoundBrushEditingSnapshot(draftBrush)
        openingBrush = draftBrush
        onClose()
    }

    private func saveNamedPreset(
        name: String,
        colorTag: BrushColorTag?,
        replacingPresetID: String?,
        allowsDuplicate: Bool
    ) {
        _ = viewModel.saveNamedBrushPreset(
            brush: draftBrush,
            name: name,
            colorTag: colorTag,
            replacingPresetID: replacingPresetID,
            allowsDuplicate: allowsDuplicate
        )
        isSaveSheetPresented = false
        applyDraftAndClose()
    }

    private func randomizePreviewSeed() {
        previewSeed = previewSeed &* 1_664_525 &+ 1_013_904_223
        if previewSeed == 0 { previewSeed = 1 }
    }

    private func schedulePreviews(immediate: Bool = false) {
        previewTask?.cancel()
        previewGeneration &+= 1
        let generation = previewGeneration
        let brush = draftBrush
        let primary = compoundTipPreviewBrush(
            from: brush,
            tip: brush.resolvedCompoundPrimaryTip
        )
        let secondary = compoundTipPreviewBrush(
            from: brush,
            tip: brush.compoundBrush.secondary,
            primary: false
        )
        let seed = previewSeed

        previewTask = Task { @MainActor in
            if immediate == false { try? await Task.sleep(for: .milliseconds(34)) }
            guard Task.isCancelled == false else { return }
            let input = CompoundPreviewInput(range: brush, primary: primary, secondary: secondary)
            let result = await Task.detached(priority: .userInitiated) { [input] in
                CompoundPreviewImages(
                    range: StageOneBrushPreviewRasterizer.stampImage(for: input.range, resolution: 72),
                    primary: StageOneBrushPreviewRasterizer.stampImage(for: input.primary, resolution: 72),
                    secondary: StageOneBrushPreviewRasterizer.stampImage(for: input.secondary, resolution: 72),
                    light: StageOneBrushPreviewRasterizer.compoundStrokePreviewImage(
                        for: input.range, resolution: 72, width: 220, pressure: 0.2, paintVariationSeed: seed
                    ),
                    medium: StageOneBrushPreviewRasterizer.compoundStrokePreviewImage(
                        for: input.range, resolution: 72, width: 220, pressure: 0.5, paintVariationSeed: seed
                    ),
                    heavy: StageOneBrushPreviewRasterizer.compoundStrokePreviewImage(
                        for: input.range, resolution: 72, width: 220, pressure: 0.85, paintVariationSeed: seed
                    )
                )
            }.value
            guard Task.isCancelled == false, generation == previewGeneration else { return }
            rangePreviewImage = result.range
            primaryPreviewImage = result.primary
            secondaryPreviewImage = result.secondary
            lightPressurePreviewImage = result.light
            mediumPressurePreviewImage = result.medium
            heavyPressurePreviewImage = result.heavy
            previewTask = nil
        }
    }

    private func compoundTipPreviewBrush(
        from brush: BrushSettings,
        tip: CompoundSecondaryTipSettings,
        primary: Bool = true
    ) -> BrushSettings {
        var preview = brush
        if !primary, let config = brush.engineV2 {
            preview.engineV2?.primaryFlow = config.secondaryFlow
            preview.engineV2?.primaryVariants = config.secondaryVariants
            preview.engineV2?.primaryContrast = config.secondaryContrast
        }
        preview.compoundBrush.enabled = false
        preview.tipShape = tip.tipShape
        preview.customTipSourceSemantic = tip.sourceSemantic
        preview.customTipAssetID = tip.tipAssetID
        preview.customTipImportedSourceInfo = tip.importedSourceInfo
        preview.customTipMaskData = tip.customTipMaskData
        preview.customTipEnvelopeMaskData = tip.customTipMaskData
        preview.customTipSoftness = tip.softness
        preview.customTipRoundness = tip.roundness
        preview.customTipAngleDegrees = tip.angleDegrees
        preview.followsStrokeDirection = tip.followsStrokeDirection
        preview.size = tip.resolvedBaseSize(for: brush.size)
        preview.spacingPercent = tip.spacingPercent
        preview.opacity = tip.opacity
        preview.scatterAmount = tip.scatterAmount
        preview.sizeJitterAmount = tip.sizeJitterAmount
        preview.angleJitterAmount = tip.angleJitterAmount
        preview.pressureSizeAmount = tip.pressureSizeAmount
        preview.pressureOpacityAmount = tip.pressureOpacityAmount
        preview.sizeCurveLow = tip.sizeCurveLow
        preview.sizeCurveMid = tip.sizeCurveMid
        preview.sizeCurveHigh = tip.sizeCurveHigh
        preview.opacityCurveLow = tip.opacityCurveLow
        preview.opacityCurveMid = tip.opacityCurveMid
        preview.opacityCurveHigh = tip.opacityCurveHigh
        preview.opacityPressureCurve = tip.opacityPressureCurve
        return preview
    }

    private func prepareTipLibrary(_ target: TipLibraryTarget) {
        _ = viewModel.prepareTipImageLibraryForBrowser()
        switch target {
        case .range: rangePendingSelection = draftBrush.customTipAssetID
        case .primary: primaryPendingSelection = draftBrush.resolvedCompoundPrimaryTip.tipAssetID
        case .secondary: secondaryPendingSelection = draftBrush.compoundBrush.secondary.tipAssetID
        }
        tipLibraryTarget = target
    }

    private func pendingSelection(for target: TipLibraryTarget) -> BrushTipImageAssetID? {
        switch target {
        case .range: return rangePendingSelection
        case .primary: return primaryPendingSelection
        case .secondary: return secondaryPendingSelection
        }
    }

    private func setPendingSelection(_ selection: BrushTipImageAssetID?, for target: TipLibraryTarget) {
        switch target {
        case .range: rangePendingSelection = selection
        case .primary: primaryPendingSelection = selection
        case .secondary: secondaryPendingSelection = selection
        }
    }

    @ViewBuilder
    private func tipImageLibrarySheet(for target: TipLibraryTarget) -> some View {
        let items = viewModel.workspace.tipImageLibrary.items
        let selection = pendingSelection(for: target)
        let sheetSize = CompoundBrushTipLibraryLayout.size(fitting: editorViewportSize)

        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(target.title).font(.system(size: 19, weight: .bold))
                    Text("选择一个素材作为\(target.detailName)")
                        .font(.system(size: 11))
                        .foregroundStyle(Color.white.opacity(0.52))
                }
                Spacer()
                Button("导入") {
                    viewModel.importTipImageLibraryItemsFromDisk { ids in
                        if let ids, ids.count == 1, let first = ids.first {
                            setPendingSelection(first, for: target)
                        }
                    }
                }
                Button("取消") { tipLibraryTarget = nil; addingVariant = false }
                Button("应用") {
                    applyPendingTip(for: target)
                    tipLibraryTarget = nil
                }
                .buttonStyle(.borderedProminent)
                .disabled(selection == nil)
            }

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 132, maximum: 180), spacing: 10)], spacing: 10) {
                        ForEach(items) { item in
                            Button {
                                setPendingSelection(item.id, for: target)
                            } label: {
                                VStack(alignment: .leading, spacing: 7) {
                                    ZStack {
                                        Color.black
                                        if let image = StageOneBrushPreviewRasterizer.importedAssetImage(
                                            from: item.maskData,
                                            resolution: Int(CompoundBrushTipLibraryLayout.thumbnailHeight)
                                        ) {
                                            Image(decorative: image, scale: 1)
                                                .resizable()
                                                .interpolation(.none)
                                                .scaledToFit()
                                                .padding(CompoundBrushTipLibraryLayout.thumbnailInset)
                                        }
                                    }
                                    .frame(maxWidth: .infinity)
                                    .frame(height: CompoundBrushTipLibraryLayout.thumbnailHeight)
                                    .clipped()
                                    .clipShape(RoundedRectangle(cornerRadius: 6))
                                    Text(item.displayName)
                                        .font(.system(size: 11, weight: .semibold))
                                        .lineLimit(1)
                                    Text("\(item.sourceInfo.pixelWidth) × \(item.sourceInfo.pixelHeight)")
                                        .font(.system(size: 9))
                                        .foregroundStyle(.secondary)
                                }
                                .padding(7)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 7))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 7)
                                        .stroke(selection == item.id ? Color.accentColor : Color.white.opacity(0.07), lineWidth: 2)
                                )
                            }
                            .buttonStyle(.plain)
                            .id(item.id)
                        }
                    }
                }
                .onAppear {
                    guard let firstItemID = items.first?.id else { return }
                    DispatchQueue.main.async {
                        proxy.scrollTo(firstItemID, anchor: .top)
                    }
                }
            }
        }
        .padding(18)
        .frame(width: sheetSize.width, height: sheetSize.height, alignment: .topLeading)
        .foregroundStyle(.white)
        .background(Color(red: 0.10, green: 0.10, blue: 0.11))
        .preferredColorScheme(.dark)
    }

    private func applyPendingTip(for target: TipLibraryTarget) {
        guard let selection = pendingSelection(for: target) else { return }
        let updated: BrushSettings?
        switch target {
        case .range:
            updated = viewModel.brushDraft(draftBrush, applyingPrimaryTipImageLibraryItem: selection)
        case .primary:
            updated = viewModel.brushDraft(draftBrush, applyingCompoundPrimaryTipImageLibraryItem: selection)
        case .secondary:
            updated = viewModel.brushDraft(draftBrush, applyingCompoundSecondaryTipImageLibraryItem: selection)
        }
        if var updated {
            if addingVariant {
                let data = target == .range ? updated.customTipMaskData : (target == .primary ? updated.resolvedCompoundPrimaryTip.customTipMaskData : updated.compoundBrush.secondary.customTipMaskData)
                if let data {
                    performEdit { brush in
                        if target != .secondary { brush.engineV2?.primaryVariants.append(data) }
                        else { brush.engineV2?.secondaryVariants.append(data) }
                    }
                }
                addingVariant = false
                return
            }
            if target != .range { updated.compoundBrush.enabled = true }
            replaceDraft(updated)
        }
    }
}

private struct CompoundPreviewInput: Sendable {
    let range: BrushSettings
    let primary: BrushSettings
    let secondary: BrushSettings
}

private struct CompoundPreviewImages: @unchecked Sendable {
    let range: CGImage?
    let primary: CGImage?
    let secondary: CGImage?
    let light: CGImage?
    let medium: CGImage?
    let heavy: CGImage?
}

private struct CompoundEditorButtonStyle: ButtonStyle {
    let isProminent: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(Color.white.opacity(configuration.isPressed ? 0.72 : 0.92))
            .padding(.horizontal, 10)
            .frame(minHeight: 30)
            .background(
                RoundedRectangle(cornerRadius: 7)
                    .fill(isProminent ? Color.accentColor.opacity(0.82) : Color.white.opacity(0.07))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7)
                    .stroke(isProminent ? Color.accentColor : Color.white.opacity(0.08), lineWidth: 1)
            )
    }
}
