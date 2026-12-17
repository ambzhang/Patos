import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ProjectMaterials: View {
    @ObservedObject var store: PatosStore
    let project: PatosProject
    let palette: PatosPalette
    @State private var showingAttachments = true
    @State private var showingArtifacts = true

    private struct MaterialKey: Equatable {
        let projectID: UUID
        let lastMessageID: UUID?
        let artifacts: [ProjectArtifact]
        let refresh: Int
    }
    private struct LocatedArtifact: Identifiable, Sendable {
        let artifact: ProjectArtifact
        let location: URL?
        var id: URL { artifact.id }
    }
    @State private var rows = [LocatedArtifact]()
    @State private var refresh = 0

    private var chatFiles: [ConversationAttachment] {
        project.messages.reversed().flatMap { $0.attachments ?? [] }
    }

    private var locked: Bool { store.isRunning || store.isCheckingConnectivity }

    var body: some View {
        let attachments = chatFiles
        let sessions = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/antigravity-cli/brain", isDirectory: true)
        let key = MaterialKey(projectID: project.id, lastMessageID: project.messages.last?.id,
                              artifacts: project.artifacts, refresh: refresh)
        VStack(alignment: .leading, spacing: 10) {
            Button(action: chooseContextFiles) { Label("添加项目资料", systemImage: "plus") }
                .buttonStyle(.borderless)
                .disabled(locked)
                .help("添加项目文本资料")
            DisclosureGroup("附件 · \(project.attachments.count + attachments.count)", isExpanded: $showingAttachments) {
                VStack(alignment: .leading, spacing: 8) {
                    if attachments.isEmpty && project.attachments.isEmpty { empty("暂无附件") }
                    ForEach(project.attachments) { contextFile($0) }
                    ForEach(attachments) { file in
                        let url = file.fileURL(in: store.dataDirectory)
                        fileRow(name: file.name, symbol: file.image ? "photo" : "paperclip",
                                location: FileManager.default.fileExists(atPath: url.path) ? url : nil)
                    }
                }
                .padding(.top, 6)
            }
            DisclosureGroup("协作产物 · \(rows.count)", isExpanded: $showingArtifacts) {
                VStack(alignment: .leading, spacing: 8) {
                    if rows.isEmpty { empty("暂无协作产物") }
                    ForEach(rows) { row in
                        let artifact = row.artifact
                        fileRow(name: (artifact.relativePath as NSString).lastPathComponent, symbol: "doc.badge.gearshape",
                                location: row.location, subtitle: artifact.relativePath)
                    }
                }
                .padding(.top, 6)
            }
        }
        .font(.callout)
        .padding(10)
        .background { PatosGlassSurface(palette: palette, radius: 10) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh += 1 }
        .task(id: key) {
            let scan = Task.detached(priority: .utility) {
                project.materialArtifacts(antigravitySessions: sessions).map {
                    LocatedArtifact(artifact: $0, location: $0.availableFile)
                }
            }
            let result = await scan.value
            if !Task.isCancelled { rows = result }
        }
    }

    private func contextFile(_ file: ContextItem) -> some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                Label(file.title, systemImage: "doc.text")
                    .lineLimit(1).truncationMode(.middle).help(file.title)
                Toggle("允许委派", isOn: Binding(get: { file.canDelegate },
                    set: { store.setDelegation(file.id, enabled: $0) }))
                    .toggleStyle(.checkbox)
                    .font(.caption)
                    .disabled(locked)
            }
            Spacer(minLength: 4)
            Button { store.removeContext(file.id) } label: { Image(systemName: "xmark.circle") }
                .buttonStyle(.borderless)
                .disabled(locked)
                .help("从项目移除此附件")
                .accessibilityLabel("移除\(file.title)")
        }
    }

    private func fileRow(name: String, symbol: String, location: URL?, subtitle: String? = nil) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Label(name, systemImage: symbol).lineLimit(1).truncationMode(.middle)
                if let subtitle, subtitle != name { empty(subtitle).lineLimit(1).truncationMode(.middle) }
                if location == nil { empty("文件已移动或删除") }
            }
            .help(location?.path ?? name)
            Spacer(minLength: 4)
            if let location {
                Button { NSWorkspace.shared.activateFileViewerSelecting([location]) } label: { Image(systemName: "folder") }
                    .buttonStyle(.borderless)
                    .help("在访达中显示")
                    .accessibilityLabel("在访达中显示\(name)")
            }
        }
    }

    private func empty(_ label: String) -> some View {
        Text(label).font(.caption).foregroundStyle(palette.muted)
    }

    private func chooseContextFiles() {
        let dialog = PatosFilePanel.make(dark: palette.dark)
        dialog.canChooseDirectories = false
        dialog.allowsMultipleSelection = true
        dialog.allowedContentTypes = [.plainText, .json, .sourceCode]
        if dialog.runModal() == .OK { dialog.urls.forEach(store.addFile) }
    }
}
