import Foundation
import Security

enum APIWire: String, Codable, CaseIterable, Identifiable, Sendable {
    case chat, messages
    var id: Self { self }
    var title: String { self == .chat ? "OpenAI Chat Completions" : "Anthropic Messages" }
}

struct APIConfiguration: Codable, Sendable {
    var endpoint: String
    var wire: APIWire
    var key: String

    static func defaults(for provider: AgentProvider) -> Self {
        switch provider {
        case .codex: return .init(endpoint: "https://api.openai.com/v1/chat/completions", wire: .chat, key: "")
        case .antigravity: return .init(endpoint: "https://generativelanguage.googleapis.com/v1beta/openai/chat/completions", wire: .chat, key: "")
        case .claude: return .init(endpoint: "https://api.anthropic.com/v1/messages", wire: .messages, key: "")
        case .workbuddy: return .init(endpoint: "", wire: .chat, key: "")
        case .qwen: return .init(endpoint: "https://dashscope.aliyuncs.com/compatible-mode/v1/chat/completions", wire: .chat, key: "")
        case .deepseek: return .init(endpoint: "https://api.deepseek.com/chat/completions", wire: .chat, key: "")
        case .kimi: return .init(endpoint: "https://api.kimi.com/coding/v1/chat/completions", wire: .chat, key: "")
        case .glm: return .init(endpoint: "https://open.bigmodel.cn/api/anthropic/v1/messages", wire: .messages, key: "")
        case .minimax: return .init(endpoint: "https://api.minimax.cn/anthropic/v1/messages", wire: .messages, key: "")
        }
    }

    var url: URL? {
        guard let parts = URLComponents(string: endpoint.trimmingCharacters(in: .whitespacesAndNewlines)),
              parts.user == nil, parts.password == nil, parts.fragment == nil,
              let host = parts.host, !host.isEmpty else { return nil }
        let loopback = ["localhost", "127.0.0.1", "[::1]", "::1"].contains(host.lowercased())
        guard parts.scheme == "https" || (loopback && parts.scheme == "http") else { return nil }
        return parts.url
    }
}

extension AgentProvider {
    var apiModelSuggestions: [ModelOption] {
        let names: [String]
        switch self {
        case .codex: names = ["gpt-5-mini", "gpt-5"]
        case .antigravity: names = ["gemini-flash-latest", "gemini-pro-latest"]
        case .claude: names = ["claude-sonnet-4-6", "claude-haiku-4-5"]
        case .workbuddy: names = []
        case .qwen: names = ["qwen-plus", "qwen-max", "qwen3-coder-plus"]
        case .deepseek: names = ["deepseek-v4-flash", "deepseek-v4-pro"]
        case .kimi: names = ["kimi-for-coding"]
        case .glm: names = ["glm-5.4", "glm-5.3-flash"]
        case .minimax: names = ["MiniMax-M4", "MiniMax-M3"]
        }
        return names.map { ModelOption(id: $0, name: $0) }
    }
}

enum DirectAPICredential {
    private static func query(_ provider: AgentProvider) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "local.petos.patos.direct-api.\(provider.rawValue)",
         kSecAttrAccount as String: "profile"]
    }

    static func stored(_ provider: AgentProvider) -> APIConfiguration? {
        var request = query(provider)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(APIConfiguration.self, from: data)
    }

    static func save(_ profile: APIConfiguration, provider: AgentProvider) throws {
        guard profile.url != nil, !profile.key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw PatosFailure.message("请输入有效的 HTTPS 请求地址和 API Key。本机回环服务可使用 HTTP。")
        }
        let key = query(provider)
        let values = [kSecValueData as String: try JSONEncoder().encode(profile)]
        var status = SecItemUpdate(key as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(key.merging(values) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw PatosFailure.message("无法将 API 配置存入钥匙串（\(status)）。") }
    }
}

private final class DirectAPISessionDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct DirectAPIExecutor: AgentExecuting {
    private typealias Object = [String: Any]
    private struct Exchange: Codable {
        let prompt: String
        let reply: String
    }

    let directory: URL
    var configuration: APIConfiguration? = nil
    private static let http = URLSession(configuration: .ephemeral, delegate: DirectAPISessionDelegate(), delegateQueue: nil)

    func send(_ request: AgentRequest, onEvent: @escaping @Sendable (AgentEvent) async -> Void) async throws -> AgentResult {
        let provider = request.provider
        guard let settings = configuration ?? DirectAPICredential.stored(provider), let url = settings.url else {
            throw PatosFailure.message("请先在设置的 Agent 连接中保存 \(provider.title) 的直连 API 配置。")
        }
        guard let model = request.model ?? provider.apiModelSuggestions.first?.id else {
            throw PatosFailure.message("请在协作设置中填写 API 模型 ID。")
        }
        let id = request.sessionID.flatMap(UUID.init(uuidString:)) ?? UUID()
        let folder = directory.appendingPathComponent("APISessions/\(provider.rawValue)", isDirectory: true)
        let sessionFile = folder.appendingPathComponent("\(id.uuidString).json")
        let prior = (try? JSONDecoder().decode([Exchange].self, from: Data(contentsOf: sessionFile))) ?? []
        let texts = request.attachments.compactMap { input in
            input.attachment.excerpt.map { "\(input.attachment.name)\n\($0)" }
        }
        let prompt = texts.isEmpty ? request.prompt : request.prompt + "\n\n附件内容：\n" + texts.joined(separator: "\n\n")
        var history: [Object] = prior.suffix(4).flatMap { entry in
            [["role": "user", "content": entry.prompt], ["role": "assistant", "content": entry.reply]]
        }
        var body: Object = ["model": model]
        let system = request.structured ? "只输出有效 JSON，遵循请求中的协作格式。" : "用用户的语言直接完成任务。"
        if settings.wire == .messages {
            body["system"] = system
            body["max_tokens"] = 8_192
        } else {
            history.insert(["role": "system", "content": system], at: 0)
        }
        var parts: [Object] = [["type": "text", "text": prompt]]
        for image in request.attachments where image.attachment.image {
            let bytes = try Data(contentsOf: image.url).base64EncodedString()
            let mime = image.attachment.contentType
            if settings.wire == .messages {
                parts.append(["type": "image", "source": ["type": "base64", "media_type": mime, "data": bytes]])
            } else {
                parts.append(["type": "image_url", "image_url": ["url": "data:\(mime);base64,\(bytes)"]])
            }
        }
        history.append(["role": "user", "content": parts])
        body["messages"] = history
        var call = URLRequest(url: url)
        call.httpMethod = "POST"
        call.timeoutInterval = 120
        call.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if settings.wire == .messages {
            call.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        }
        if settings.wire == .messages && provider == .claude {
            call.setValue(settings.key, forHTTPHeaderField: "x-api-key")
        } else {
            call.setValue("Bearer " + settings.key, forHTTPHeaderField: "Authorization")
        }
        call.httpBody = try JSONSerialization.data(withJSONObject: body)
        await onEvent(.activity("正在等待 API 回包"))
        let (data, response) = try await Self.http.data(for: call)
        try Task.checkCancellation()
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw PatosFailure.message("\(provider.title) API 请求未通过（HTTP \(status)）。请检查地址、密钥与模型权限。")
        }
        let object = try JSONSerialization.jsonObject(with: data) as? Object ?? [:]
        let result: String?
        if settings.wire == .messages {
            result = (object["content"] as? [Object])?.filter { $0["type"] as? String == "text" }
                .compactMap { $0["text"] as? String }.joined(separator: "\n")
        } else {
            result = ((object["choices"] as? [Object])?.first?["message"] as? Object)?["content"] as? String
        }
        guard let result, !result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw PatosFailure.message("API 未返回可读的文本答复。")
        }
        if !request.computerControl {
            let next = prior.suffix(3) + [Exchange(prompt: String(request.prompt.prefix(4_000)), reply: String(result.prefix(4_000)))]
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(Array(next)).write(to: sessionFile, options: .atomic)
        }
        await onEvent(.session(id.uuidString))
        await onEvent(.text(result))
        return AgentResult(sessionID: id.uuidString, text: result)
    }
}
