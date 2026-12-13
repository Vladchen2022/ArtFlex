import SwiftUI

extension BlockReferenceParameterPanel {
    func cameraWorkflowControls(_ scene: BlockReferenceScene) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if viewModel.blockReferenceWorkflow.inspectionCamera != nil {
                Button("返回原构图") { viewModel.returnToBlockReferenceComposition() }
                    .buttonStyle(.borderedProminent)
            } else {
                Button("临时环绕检查") { viewModel.beginBlockReferenceInspection() }
                    .disabled(scene.objects.isEmpty)
            }
            HStack {
                navigationButton("环绕", .orbit)
                navigationButton("平移", .pan)
                navigationButton("远近", .zoom)
            }
            Text("中键环绕 · Shift＋中键平移 · 滚轮缩放\n触控板双指环绕，Shift＋双指平移，捏合缩放。")
                .font(.system(size: 11)).foregroundStyle(.secondary)
            HStack {
                Button("正面") { viewModel.setBlockReferenceStandardView(yaw: -90, pitch: 0) }
                Button("侧面") { viewModel.setBlockReferenceStandardView(yaw: 0, pitch: 0) }
                Button("顶面") { viewModel.setBlockReferenceStandardView(yaw: -90, pitch: 89.9) }
                Button("斜视") { viewModel.setBlockReferenceStandardView(yaw: -45, pitch: 30) }
            }
            HStack {
                Button("对准所选") { viewModel.frameBlockReferenceCamera(selectedOnly: true) }
                    .disabled(viewModel.selectedBlockReferenceObjectIDs.isEmpty)
                Button("显示全部") { viewModel.frameBlockReferenceCamera(selectedOnly: false) }
            }
            DisclosureGroup("Blender 观察快捷键") {
                Text("Ctrl＋中键：缩放\nCtrl＋Shift＋中键：前后移动视点\n小键盘 1 / 3 / 7：前 / 右 / 顶视图\nCtrl＋1 / 3 / 7：后 / 左 / 底视图\n小键盘 2 / 4 / 6 / 8：15° 环绕\nCtrl＋2 / 4 / 6 / 8：平移\nShift＋4 / 6：旋转观察画面\n小键盘 5：透视 / 正交；9：反面\n小键盘 ＋ / −：缩放；.：对准所选\nHome 或 Shift＋C：显示全部\n临时观察中 Esc 或小键盘 0：返回原构图\n无中键时：Option＋左键模拟中键，或选上方按钮后左键拖动。")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
            if scene.display.isFrozen {
                Text("构图已锁定：观察会自动保留原视角，不会移动体块或覆盖构图。")
                    .font(.system(size: 11)).foregroundStyle(.orange)
            }
            Text("这里调整 3D 相机；主画布缩放不会改变模型透视。")
                .font(.system(size: 11)).foregroundStyle(.secondary)
        }.buttonStyle(.bordered).controlSize(.small)
    }

    private func navigationButton(_ title: String, _ mode: BlockReferenceNavigationMode) -> some View {
        Button(title) { viewModel.setBlockReferenceNavigationTool(mode) }
            .tint(viewModel.blockReferenceWorkflow.navigationMode == mode ? .blue : .gray)
    }

    func referenceWorkflowControls(_ scene: BlockReferenceScene) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Button("锁定参考，返回绘画") { viewModel.freezeBlockReferenceAndSelectBrush() }
                .buttonStyle(.borderedProminent)
            Text("保留可编辑的 3D 数据；不烘焙、不删除体块。")
                .font(.system(size: 11)).foregroundStyle(.secondary)
            ForEach(BlockReferenceDisplayPreset.allCases, id: \.rawValue) { preset in
                Button(preset.rawValue) { viewModel.setBlockReferenceDisplayPreset(preset) }
                    .buttonStyle(.bordered)
            }
            Text("绘画时透明度 \(Int(scene.display.paintingOpacity * 100))%")
            Slider(value: Binding(get: { Double(scene.display.paintingOpacity) },
                set: { viewModel.setBlockReferencePaintingOpacity(Float($0)) }), in: 0.05...1,
                onEditingChanged: viewModel.setBlockReferenceParameterEditing)
                .accessibilityLabel("绘画参考透明度")
            Text("建模透明度与绘画透明度分别记忆。")
                .font(.system(size: 11)).foregroundStyle(.secondary)
            BlockReferencePlacementPicker(viewModel: viewModel, placement: scene.display.paintingPlacement)
            Text("置后时，参考位于背景层之上、绘画图层之下。建模时始终置前。")
                .font(.system(size: 11)).foregroundStyle(.secondary)
            DisclosureGroup("简单光向") {
                Text("水平方向")
                Slider(value: Binding(get: { scene.display.lightAzimuth },
                    set: { viewModel.setBlockReferenceLight(azimuth: $0) }), in: -180...180,
                    onEditingChanged: viewModel.setBlockReferenceParameterEditing)
                Text("光源高度")
                Slider(value: Binding(get: { scene.display.lightElevation },
                    set: { viewModel.setBlockReferenceLight(elevation: $0) }), in: 5...90,
                    onEditingChanged: viewModel.setBlockReferenceParameterEditing)
            }
            Text("3D 随工程保存。普通图片导出仅包含绘画图层，不包含这层辅助参考。")
                .font(.system(size: 11)).foregroundStyle(.secondary)
        }
    }
}

struct BlockReferencePaintingBar: View {
    @Environment(\.interfacePalette) private var palette
    @ObservedObject var viewModel: WorkspaceViewModel
    var body: some View {
        if let scene = viewModel.blockReferenceScene {
            HStack(spacing: 10) {
                Button(scene.display.isVisible ? "隐藏参考" : "显示参考") {
                    viewModel.setBlockReferenceVisibility(!scene.display.isVisible)
                }
                Text("参考")
                Slider(value: Binding(get: { Double(scene.display.paintingOpacity) },
                    set: { viewModel.setBlockReferencePaintingOpacity(Float($0)) }), in: 0.05...1,
                    onEditingChanged: viewModel.setBlockReferenceParameterEditing)
                    .frame(width: 90).accessibilityLabel("绘画参考透明度")
                Menu("样式") {
                    ForEach(BlockReferenceDisplayPreset.allCases, id: \.rawValue) { preset in
                        Button(preset.rawValue) { viewModel.setBlockReferenceDisplayPreset(preset) }
                    }
                }
                BlockReferencePlacementPicker(viewModel: viewModel, placement: scene.display.paintingPlacement)
                Button("返回体块编辑") { viewModel.selectTool(.blockReference) }
            }
            .font(.system(size: 12)).buttonStyle(.borderless)
            .padding(10).foregroundStyle(palette.text)
            .background(palette.dialog.opacity(0.96), in: RoundedRectangle(cornerRadius: 10))
            .canvasOverlayControl()
            .frame(maxWidth: 660)
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(palette.border))
        }
    }
}

private struct BlockReferencePlacementPicker: View {
    @ObservedObject var viewModel: WorkspaceViewModel
    let placement: BlockReferencePaintingPlacement

    var body: some View {
        Picker("绘画参考层位", selection: Binding(
            get: { placement },
            set: viewModel.setBlockReferencePaintingPlacement
        )) {
            ForEach(BlockReferencePaintingPlacement.allCases, id: \.self) { placement in
                Text(placement.displayName).tag(placement)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .frame(width: 112)
        .accessibilityLabel("绘画参考层位")
    }
}
