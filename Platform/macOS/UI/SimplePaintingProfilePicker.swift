import SwiftUI

struct SimplePaintingProfilePicker: View {
    @ObservedObject var viewModel: WorkspaceViewModel
    @AppStorage("artflex.simplePainting.profiles.v1") private var storedProfiles = Data()
    @State private var isPresented = false
    @State private var draft: SimplePaintingProfile?
    @State private var blockedProfile: SimplePaintingProfile?
    @State private var deleteCandidate: SimplePaintingProfile?

    private var profiles: [SimplePaintingProfile] {
        (try? JSONDecoder().decode([SimplePaintingProfile].self, from: storedProfiles)) ?? []
    }

    var body: some View {
        Button {
            draft = nil
            blockedProfile = nil
            isPresented.toggle()
        } label: {
            Label(viewModel.simplePaintingProfile?.name ?? "简易模式", systemImage: "pencil.tip")
                .lineLimit(1)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .accessibilityLabel(viewModel.isSimplePainting ? "切换简易配置" : "简易模式")
        .disabled(viewModel.ideationSession != nil || viewModel.snapshotCompareSession != nil)
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            Group {
                if let draft {
                    SimplePaintingProfileEditor(
                        draft: draft, library: viewModel.workspace.brushLibrary,
                        onCancel: { self.draft = nil }, onSave: save
                    )
                } else {
                    profileList
                }
            }
            .padding(16)
            .frame(width: 410)
            .preferredColorScheme(.dark)
            .confirmationDialog("删除这套简易配置？", isPresented: Binding(
                get: { deleteCandidate != nil },
                set: { if !$0 { deleteCandidate = nil } }
            ), presenting: deleteCandidate) { profile in
                Button("删除 \(profile.name)", role: .destructive) {
                    write(profiles.filter { $0.id != profile.id })
                }
            }
        }
    }

    private var profileList: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("简易模式").font(.headline)
            if profiles.isEmpty {
                Text("选择工具、画笔和图层上限，保存后即可一键进入。")
                    .foregroundStyle(.secondary)
            }
            if !profiles.isEmpty {
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(profiles) { profile in
                            HStack(spacing: 6) {
                                Button { enter(profile) } label: {
                                    HStack {
                                        Text(profile.name).lineLimit(1)
                                        Spacer()
                                        Text("\(profile.layerLimit) 层 · \(profile.brushIDs.count) 支笔刷")
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(8)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("进入 \(profile.name)")
                                .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 6))
                                Button {
                                    blockedProfile = nil
                                    draft = profile
                                } label: { Image(systemName: "pencil") }
                                .accessibilityLabel("编辑 \(profile.name)")
                                Button {
                                    deleteCandidate = profile
                                } label: { Image(systemName: "trash") }
                                .accessibilityLabel("删除配置 \(profile.name)")
                            }
                        }
                    }
                }
                .frame(maxHeight: 230)
            }

            if let profile = blockedProfile {
                if let issue = profile.configurationIssue(in: viewModel.workspace.brushLibrary) {
                    Text(issue).foregroundStyle(.orange)
                } else if let issue = profile.documentIssue(viewModel.workspace.document) {
                    Text(issue).foregroundStyle(.orange)
                    Button("新建简易画稿") {
                        isPresented = false
                        viewModel.presentNewCanvasSheet(simpleProfile: profile)
                    }
                } else if let message = viewModel.status?.message {
                    Text(message).foregroundStyle(.orange)
                }
            }

            Button {
                blockedProfile = nil
                let library = viewModel.workspace.brushLibrary
                let selected = library.selectedPresetID.flatMap { library.preset(id: $0) }
                    ?? SimplePaintingProfile.brushChoices(in: library).first
                draft = SimplePaintingProfile(name: "", brushIDs: selected.map { [$0.id] } ?? [])
            } label: {
                Label("新建配置", systemImage: "plus")
            }
        }
    }

    private func enter(_ profile: SimplePaintingProfile) {
        if viewModel.enterSimplePainting(profile) {
            isPresented = false
        } else {
            blockedProfile = profile
        }
    }

    private func save(_ profile: SimplePaintingProfile) {
        var updated = profiles
        if let index = updated.firstIndex(where: { $0.id == profile.id }) {
            updated[index] = profile
        } else {
            updated.append(profile)
        }
        write(updated)
        draft = nil
    }

    private func write(_ profiles: [SimplePaintingProfile]) {
        if let data = try? JSONEncoder().encode(profiles) { storedProfiles = data }
    }
}

private struct SimplePaintingProfileEditor: View {
    @State var draft: SimplePaintingProfile
    let library: BrushLibraryState
    let onCancel: () -> Void
    let onSave: (SimplePaintingProfile) -> Void
    private var brushChoices: [BrushPreset] { SimplePaintingProfile.brushChoices(in: library) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("简易配置").font(.headline)
            TextField("配置名称", text: $draft.name)
                .accessibilityLabel("配置名称")
            Picker("图层上限", selection: $draft.layerLimit) {
                ForEach(SimplePaintingProfile.layerLimits, id: \.self) { limit in
                    Text("\(limit) 层").tag(limit)
                }
            }
            .pickerStyle(.segmented)

            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], alignment: .leading) {
                ForEach(SimplePaintingProfile.tools, id: \.self) { tool in
                    Toggle(tool.displayName, isOn: Binding(
                        get: { draft.allows(tool) },
                        set: { enabled in
                            draft.enabledTools.removeAll { $0 == tool }
                            if enabled { draft.enabledTools.append(tool) }
                        }
                    ))
                    .toggleStyle(.checkbox)
                    .disabled(tool == .brush)
                }
            }

            Text("画笔 \(draft.brushIDs.count) / \(SimplePaintingProfile.maximumBrushCount)")
                .font(.subheadline.weight(.semibold))
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 5) {
                    ForEach(brushChoices) { preset in
                        brushRow(preset)
                    }
                    ForEach(draft.brushIDs.filter { id in !brushChoices.contains { $0.id == id } }, id: \.self) { id in
                        Button("移除缺失画笔") { draft.brushIDs.removeAll { $0 == id } }
                    }
                }
            }
            .frame(height: 190)
            .accessibilityLabel("选择配置画笔")
            if let issue = draft.configurationIssue(in: library) {
                Text(issue).font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("取消", action: onCancel)
                Button("保存配置") {
                    draft.name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
                    onSave(draft)
                }
                .buttonStyle(.borderedProminent)
                .disabled(draft.configurationIssue(in: library) != nil)
            }
        }
    }

    private func brushRow(_ preset: BrushPreset) -> some View {
        let index = draft.brushIDs.firstIndex(of: preset.id)
        return HStack {
            Toggle(preset.name, isOn: Binding(
                get: { draft.brushIDs.contains(preset.id) },
                set: { enabled in
                    draft.brushIDs.removeAll { $0 == preset.id }
                    if enabled, draft.brushIDs.count < SimplePaintingProfile.maximumBrushCount {
                        draft.brushIDs.append(preset.id)
                    }
                }
            ))
            .toggleStyle(.checkbox)
            .disabled(index == nil && draft.brushIDs.count >= SimplePaintingProfile.maximumBrushCount)
            Spacer()
            BrushLibraryStrokeThumbnail(brush: preset.brush).frame(width: 46, height: 19)
            if let index {
                Text("\(index + 1)").monospacedDigit().foregroundStyle(.secondary)
            }
        }
    }
}
