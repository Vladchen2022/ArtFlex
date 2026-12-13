import SwiftUI

@MainActor
final class LayerSubsetImportDraft: ObservableObject, Identifiable {
    let id = UUID()
    let hierarchy: LayerHierarchy
    let name: String
    @Published var selected: Set<LayerID>
    let apply: (Set<LayerID>) -> Bool
    init(payload: ProjectArchivePayload, name: String, apply: @escaping (Set<LayerID>) -> Bool) {
        hierarchy = LayerHierarchy(payload.package.document.layers)
        self.name = name; self.apply = apply
        selected = Set(payload.package.document.paintLayers.map(\.id))
    }
}

struct LayerSubsetImportSheet: View {
    @Environment(\.interfacePalette) private var palette
    @ObservedObject var draft: LayerSubsetImportDraft
    let close: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("从“\(draft.name)”选择图层").font(.headline)
            Text("加入主稿的新图层组；保留蒙版、混合模式及可编辑参数。组、剪贴底层和调整层所依赖的内容会一并加入。")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("全选") { draft.selected = Set(draft.hierarchy.layers.filter(\.isPaintLayer).map(\.id)) }
                Button("清空选择") { draft.selected = [] }
            }
            List(draft.hierarchy.layers.reversed(), id: \.id) { layer in
                let members = selectionMembers(for: layer)
                Toggle(isOn: Binding(get: { members.isSubset(of: draft.selected) }, set: { value in
                    if value { draft.selected.formUnion(members) } else { draft.selected.subtract(members) }
                })) { Label(layer.name, systemImage: layer.isGroup ? "folder" : "square.3.layers.3d") }
            }.frame(minHeight: 260)
            let included = draft.hierarchy.importSelection(draft.selected)
            Text("包含依赖共 \(included.count) 个图层或组").font(.caption)
            HStack {
                Spacer()
                Button("取消", action: close).keyboardShortcut(.cancelAction)
                Button("作为图层组合入") { if draft.apply(draft.selected) { close() } }
                    .disabled(included.isEmpty).keyboardShortcut(.defaultAction)
            }
        }.padding(22).frame(width: 480, height: 440)
            .background(palette.dialog)
    }

    private func selectionMembers(for layer: LayerRecord) -> Set<LayerID> {
        guard layer.isGroup else { return [layer.id] }
        let index = draft.hierarchy
        let paint = index.includingDescendants([layer.id]).filter { id in
            index.indices[id].map { index.layers[$0].isPaintLayer } == true
        }
        return paint.isEmpty ? [layer.id] : paint
    }
}
