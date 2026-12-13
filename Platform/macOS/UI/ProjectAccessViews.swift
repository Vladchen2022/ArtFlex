import SwiftUI

struct RecoverableDocumentsSheet: View {
    @Environment(\.interfacePalette) private var palette
    @ObservedObject var documents: DocumentSessionController
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("恢复其他未完成文档").font(.headline)
            if documents.isScanningRecovery {
                ProgressView("正在查找恢复副本…")
            } else if documents.recoverable.isEmpty {
                Text("暂无其他恢复副本").foregroundStyle(.secondary)
            }
            if !documents.recoverable.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(documents.recoverable) { item in
                            HStack {
                                Text(item.name).lineLimit(2)
                                Spacer()
                                Button("恢复") {
                                    dismiss()
                                    documents.recover(item)
                                }
                                .accessibilityLabel("恢复 \(item.name)")
                            }
                        }
                    }
                }
                .frame(maxHeight: 300)
            }
            HStack {
                Button("重新查找") { documents.refreshRecoverable() }.disabled(documents.isScanningRecovery)
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 380)
        .background(palette.dialog)
    }
}

struct RecentProjectsMenu: View {
    @ObservedObject var model: WorkspaceViewModel
    @ObservedObject private var access: ProjectAccessController
    init(model: WorkspaceViewModel) { self.model = model; self.access = model.projectAccess }
    var body: some View {
        Group {
            if let first = access.recentURLs.first {
                Button("继续上次工程：\(first.deletingPathExtension().lastPathComponent)") { model.openProjectFromExternalURL(first) }
                    .disabled(!FileManager.default.fileExists(atPath: first.path))
                Divider()
            }
            ForEach(access.recentURLs, id: \.self) { url in
                Button(url.deletingPathExtension().lastPathComponent) { model.openProjectFromExternalURL(url) }
                    .help(url.path).disabled(!FileManager.default.fileExists(atPath: url.path))
            }
            if access.recentURLs.isEmpty { Text("暂无最近工程") }
            else { Divider(); Button("清除最近工程列表") { access.clearRecent() } }
        }
        .disabled(model.documentPersistenceBlockReason(action: "打开工程") != nil)
        .onAppear { access.refreshRecent() }
    }
}

struct RecoveryProjectPopover: View {
    @Environment(\.interfacePalette) private var palette
    @ObservedObject var model: WorkspaceViewModel
    @ObservedObject private var access: ProjectAccessController
    @Environment(\.dismiss) private var dismiss
    init(model: WorkspaceViewModel) { self.model = model; self.access = model.projectAccess }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("自动恢复副本").font(.headline)
            if access.inspecting { ProgressView("正在读取恢复信息…") }
            else if let summary = access.recovery {
                Text(summary.name).fontWeight(.medium)
                if summary.isOlderGeneration {
                    Text("可恢复较早的版本").font(.caption).foregroundStyle(.orange)
                }
                if let date = summary.modified { Text(date, format: .dateTime.year().month().day().hour().minute()).foregroundStyle(.secondary) }
                Text("\(summary.canvasSize.width) × \(summary.canvasSize.height)")
                if let data = summary.previewPNGData, let image = NSImage(data: data) {
                    Image(nsImage: image).resizable().scaledToFit().frame(width: 260, height: 170).background(.white)
                } else { Text("此恢复副本没有预览图").foregroundStyle(.secondary) }
                Text("恢复后仍需另存为正式工程。当前画稿有改动时会先询问保存。").font(.caption).fixedSize(horizontal: false, vertical: true)
            } else { Text(access.recoveryError ?? "暂无恢复信息").foregroundStyle(.orange) }
            HStack {
                Button("恢复") { dismiss(); model.recoverAutosavedProject() }.disabled(access.inspecting || access.recovery == nil)
                Spacer()
                Button("丢弃恢复副本", role: .destructive) { dismiss(); model.discardAutosavedProject() }
            }
        }.padding(18).frame(width: 300)
            .background(palette.dialog).onAppear { model.inspectRecoveryProject() }
    }
}
