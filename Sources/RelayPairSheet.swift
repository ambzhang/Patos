import AppKit
import SwiftUI

struct RelayPairSheet: View {
    let service: RelayService
    let palette: PatosPalette

    @Environment(\.dismiss) private var dismiss
    @State private var groupName = ""
    @State private var first = ""
    @State private var second = ""
    @State private var pairing = false
    @State private var pair: RelayPair?
    @State private var error: String?
    @State private var copied: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("配对 Agent").font(.title2.weight(.semibold))
            if let pair {
                Text("中继组 · \(pair.name)").font(.headline)
                Text(pair.invitationHint).fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(palette.muted)
                ForEach(pair.members.indices, id: \.self) { index in
                    HStack {
                        Text(pair.members[index].name).lineLimit(1)
                        Spacer()
                        Button(copied == index ? "已复制" : "复制接入说明") {
                            Self.copy(pair.instructions(for: index))
                            copied = index
                        }
                    }
                }
                Button("打开连接器配置目录") {
                    NSWorkspace.shared.open(URL(fileURLWithPath: pair.directory, isDirectory: true))
                }
            } else {
                Text("仅替换同名组的绑定和邀请，其他组继续运行。").foregroundStyle(palette.muted)
                TextField("中继名称（留空使用 default）", text: $groupName)
                    .textFieldStyle(.roundedBorder)
                TextField("第一个 Agent 的名称", text: $first)
                    .textFieldStyle(.roundedBorder)
                TextField("第二个 Agent 的名称", text: $second)
                    .textFieldStyle(.roundedBorder)
                if let error {
                    Text(error).font(.callout).foregroundStyle(palette.amber)
                        .lineLimit(5).textSelection(.enabled)
                }
            }
            HStack {
                Spacer()
                Button(pair == nil ? "取消" : "完成") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                if pair == nil {
                    Button(pairing ? "正在配对…" : "生成接入说明", action: createPair)
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(pairing || first.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                  || second.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .padding(22)
        .frame(width: 460)
        .patosDialog(palette)
    }

    private func createPair() {
        let names = (first, second, groupName.isEmpty ? "default" : groupName)
        pairing = true
        error = nil
        Task {
            defer { pairing = false }
            do {
                pair = try await Task.detached(priority: .utility) {
                    try service.pair(names.0, names.1, name: names.2)
                }.value
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    @discardableResult
    static func copy(_ text: String) -> Bool {
        NSPasteboard.general.clearContents()
        return NSPasteboard.general.setString(text, forType: .string)
    }
}
