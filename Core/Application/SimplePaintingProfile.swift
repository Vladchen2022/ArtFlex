import Foundation

struct SimplePaintingProfile: Codable, Equatable, Identifiable {
    static let tools: [ToolKind] = [
        .brush, .eraser, .smudge, .canvasCrop, .freeTransform, .lassoFill, .lassoSelection
    ]
    static let layerLimits = [1, 3, 5]
    static let maximumBrushCount = 10
    private static let basicBrush = BrushPreset(
        id: "artflex-simple-basic-round", name: "基础圆笔",
        brush: .stageOneDefault, isBuiltIn: true
    )

    let id: UUID
    var name: String
    var enabledTools: [ToolKind]
    var brushIDs: [String]
    var layerLimit: Int

    init(id: UUID = UUID(), name: String, enabledTools: [ToolKind] = Self.tools,
         brushIDs: [String], layerLimit: Int = 3) {
        self.id = id
        self.name = name
        self.enabledTools = enabledTools
        self.brushIDs = brushIDs
        self.layerLimit = layerLimit
    }

    func allows(_ tool: ToolKind) -> Bool {
        tool == .brush || (Self.tools.contains(tool) && enabledTools.contains(tool))
    }

    func configurationIssue(in library: BrushLibraryState) -> String? {
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "请输入配置名称" }
        if !Self.layerLimits.contains(layerLimit) { return "请选择 1、3 或 5 层" }
        if !(1...Self.maximumBrushCount).contains(brushIDs.count) || Set(brushIDs).count != brushIDs.count {
            return "请选择 1–10 支不同的画笔"
        }
        if resolvedBrushes(in: library).count != brushIDs.count {
            return "配置中的画笔已缺失，请编辑配置重新选择"
        }
        return nil
    }

    static func brushChoices(in library: BrushLibraryState) -> [BrushPreset] {
        library.presets.filter { $0.id != basicBrush.id } + [basicBrush]
    }

    func resolvedBrushes(in library: BrushLibraryState) -> [BrushPreset] {
        brushIDs.compactMap { $0 == Self.basicBrush.id ? Self.basicBrush : library.preset(id: $0) }
    }

    func documentIssue(_ document: ArtDocument) -> String? {
        let count = document.paintLayers.count
        if count > layerLimit { return "当前画稿有 \(count) 层，超过此配置的 \(layerLimit) 层上限" }
        if document.layers.contains(where: { $0.mask != nil || $0.blendMode != .normal }) {
            return "当前画稿含有图层蒙版或非正常混合的图层"
        }
        return nil
    }

    func layerAdditionIssue(currentCount: Int, adding: Int) -> String? {
        guard adding > 0, currentCount + adding > layerLimit else { return nil }
        return "此配置最多使用 \(layerLimit) 个图层"
    }
}
