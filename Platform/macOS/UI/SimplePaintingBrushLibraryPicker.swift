import SwiftUI

struct SimplePaintingBrushLibraryPicker: View {
    @Environment(\.interfacePalette) private var palette
    let library: BrushLibraryState
    @State var selectedIDs: [String]
    let onFinish: ([String]?) -> Void
    @State private var search = ""
    @State private var showsSelectedOnly = false

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 12), count: 4)
    private var brushLimit: Int { SimplePaintingProfile.maximumBrushCount }

    var body: some View {
        let slotMap = library.resolvedSlotMap()
        let allBrushes = SimplePaintingProfile.brushChoices(in: library).sorted {
            (slotMap[$0.id] ?? Int.max) < (slotMap[$1.id] ?? Int.max)
        }
        let brushesBySlot = Dictionary(uniqueKeysWithValues: allBrushes.compactMap { brush in
            slotMap[brush.id].map { ($0, brush) }
        })
        let availableIDs = Set(allBrushes.map(\.id))
        let missingCount = selectedIDs.filter { !availableIDs.contains($0) }.count
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let showsOriginalSlots = !showsSelectedOnly && query.isEmpty && !brushesBySlot.isEmpty
        let visibleBrushes = allBrushes.filter { brush in
            (!showsSelectedOnly || selectedIDs.contains(brush.id))
                && (query.isEmpty || brush.name.localizedCaseInsensitiveContains(query))
                && (!showsOriginalSlots || (slotMap[brush.id] ?? Int.max) >= 4)
        }

        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("画笔库").font(.title2.weight(.semibold))
                Spacer()
                Text("已选 \(selectedIDs.count) / \(brushLimit)").monospacedDigit()
            }
            HStack {
                TextField("搜索画笔", text: $search)
                Toggle("只看已选", isOn: $showsSelectedOnly).toggleStyle(.checkbox)
            }
            if missingCount > 0 {
                HStack {
                    Text("\(missingCount) 支已选画笔在库中已缺失")
                        .foregroundStyle(.orange)
                    Button("移除缺失项") { selectedIDs.removeAll { !availableIDs.contains($0) } }
                }
            }

            ScrollView {
                LazyVGrid(columns: columns, spacing: 12) {
                    if showsOriginalSlots {
                        ForEach(0..<4, id: \.self) { slot in
                            if let brush = brushesBySlot[slot] {
                                brushCard(brush, slot: slot)
                            } else {
                                emptySlot(slot)
                            }
                        }
                    }
                    ForEach(visibleBrushes) { brush in
                        brushCard(brush, slot: slotMap[brush.id])
                    }
                }
                .padding(2)
                if visibleBrushes.isEmpty && !showsOriginalSlots {
                    Text("没有符合条件的画笔").foregroundStyle(palette.muted).padding(12)
                }
            }
            .accessibilityLabel("画笔库网格")

            HStack {
                Text("按点击顺序分配数字键").font(.caption).foregroundStyle(palette.muted)
                Spacer()
                Button("取消") { onFinish(nil) }.keyboardShortcut(.cancelAction)
                Button("使用所选画笔") { onFinish(selectedIDs) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(selectedIDs.isEmpty || selectedIDs.count > brushLimit || missingCount > 0)
            }
        }
        .padding(20)
        .frame(width: 576, height: 526)
        .background(palette.dialog)
    }

    private func brushCard(_ brush: BrushPreset, slot: Int?) -> some View {
        let selectedIndex = selectedIDs.firstIndex(of: brush.id)
        return Button {
            if let selectedIndex {
                selectedIDs.remove(at: selectedIndex)
            } else if selectedIDs.count < brushLimit {
                selectedIDs.append(brush.id)
            }
        } label: {
            VStack(spacing: 4) {
                artworkBackground(isSelected: selectedIndex != nil)
                    .overlay { BrushLibraryPresetArtwork(preset: brush) }
                    .overlay(alignment: .topLeading) {
                        if let selectedIndex {
                            Label("\(selectedIndex + 1)", systemImage: "checkmark")
                                .font(.caption2.weight(.semibold).monospacedDigit())
                                .foregroundStyle(palette.onAccent)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 3)
                                .background(palette.accent, in: Capsule())
                                .padding(5)
                        }
                    }
                    .overlay(alignment: .topTrailing) { slotLabel(slot) }
                    .frame(height: 88)
                Text(brush.name).font(.caption).lineLimit(1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(brush.name)
        .accessibilityValue(selectedIndex.map { "已选，第 \($0 + 1) 支" } ?? "未选")
        .accessibilityAddTraits(selectedIndex == nil ? [] : .isSelected)
        .help(brush.name)
        .disabled(selectedIndex == nil && selectedIDs.count >= brushLimit)
    }

    private func emptySlot(_ slot: Int) -> some View {
        VStack(spacing: 4) {
            artworkBackground(isSelected: false)
                .overlay(alignment: .topTrailing) { slotLabel(slot) }
                .frame(height: 88)
            Text("空槽").font(.caption).foregroundStyle(palette.muted)
        }
        .accessibilityHidden(true)
    }

    private func artworkBackground(isSelected: Bool) -> some View {
        RoundedRectangle(cornerRadius: 8)
            .fill(isSelected ? palette.selection : palette.raised)
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(isSelected ? palette.accent : palette.border)
            }
    }

    @ViewBuilder
    private func slotLabel(_ slot: Int?) -> some View {
        if let slot, slot < 4 {
            Text("\(slot + 1)")
                .font(.caption2.weight(.semibold).monospacedDigit())
                .foregroundStyle(palette.link)
                .padding(.top, 5)
                .padding(.trailing, 7)
        }
    }
}
