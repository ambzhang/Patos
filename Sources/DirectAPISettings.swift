import SwiftUI

struct DirectAPISettings: View {
    let provider: AgentProvider
    let palette: PatosPalette
    let disabled: Bool
    @State private var endpoint = ""
    @State private var wire = APIWire.chat
    @State private var newKey = ""
    @State private var saved: APIConfiguration?
    @State private var feedback: String?

    var body: some View {
        SettingsCard(title: "直连 API", palette: palette) {
            SettingsField(title: "协议", palette: palette) {
                Picker("协议", selection: $wire) {
                    ForEach(APIWire.allCases) { Text($0.title).tag($0) }
                }.labelsHidden()
            }
            SettingsField(title: "请求地址", palette: palette) {
                TextField("填写完整的 API 请求地址", text: $endpoint)
                    .textFieldStyle(.roundedBorder)
            }
            SettingsField(title: "密钥", palette: palette) {
                HStack {
                    SecureField(saved == nil ? "API Key" : "已保存，填写可替换", text: $newKey)
                        .textFieldStyle(.roundedBorder)
                    Button("保存到钥匙串", action: save)
                        .disabled(newKey.isEmpty && (saved == nil || (saved?.endpoint == endpoint && saved?.wire == wire)))
                }
            }
            if provider == .workbuddy {
                Text("使用你配置的兼容 API 网关地址。")
                    .font(.caption).foregroundStyle(palette.muted)
            }
            if let feedback { Text(feedback).font(.caption).foregroundStyle(palette.muted) }
        }
        .disabled(disabled)
        .onAppear {
            saved = DirectAPICredential.stored(provider)
            let configuration = saved ?? APIConfiguration.defaults(for: provider)
            endpoint = configuration.endpoint
            wire = configuration.wire
        }
    }

    private func save() {
        let key = newKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let configuration = APIConfiguration(endpoint: endpoint.trimmingCharacters(in: .whitespacesAndNewlines),
                                             wire: wire, key: key.isEmpty ? saved?.key ?? "" : key)
        do {
            // A different origin must receive a deliberately entered key.
            if let saved, key.isEmpty,
               saved.url?.host?.lowercased() != configuration.url?.host?.lowercased() || saved.url?.port != configuration.url?.port {
                throw PatosFailure.message("更换服务地址时请重新输入该服务的 API Key。")
            }
            try DirectAPICredential.save(configuration, provider: provider)
            saved = configuration
            endpoint = configuration.endpoint
            newKey = ""
            feedback = "已保存。可在协作设置中选择 API 后实测回包。"
        } catch {
            feedback = error.localizedDescription
        }
    }
}
