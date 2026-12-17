import Foundation
import Security

enum APIKeyRegion: String, Codable, CaseIterable, Identifiable {
    case china, international, modelStudio

    var id: Self { self }

    var title: String {
        switch self {
        case .china: return "中国站"
        case .international: return "国际站"
        case .modelStudio: return "阿里云百炼中国站"
        }
    }
}

struct ProviderAPIKey: Codable {
    let value: String
    let region: APIKeyRegion

    func apply(to environment: inout [String: String], for provider: AgentProvider) {
        switch provider {
        case .claude:
            environment["ANTHROPIC_API_KEY"] = value
            environment["ANTHROPIC_AUTH_TOKEN"] = nil
        case .qwen:
            environment["OPENAI_API_KEY"] = value
            switch region {
            case .china:
                environment["OPENAI_BASE_URL"] = "https://maas.qianwenaiapi.com/compatible-mode/v1"
                environment["OPENAI_MODEL"] = "qwen3.8-max"
            case .international:
                environment["OPENAI_BASE_URL"] = "https://maas.qwencloudapi.com/compatible-mode/v1"
                environment["OPENAI_MODEL"] = "qwen3.8-max"
            case .modelStudio:
                environment["OPENAI_BASE_URL"] = "https://dashscope.aliyuncs.com/compatible-mode/v1"
                environment["OPENAI_MODEL"] = "qwen3-coder-plus"
            }
        case .workbuddy:
            environment["CODEBUDDY_API_KEY"] = value
            environment["CODEBUDDY_AUTH_TOKEN"] = nil
            environment["CODEBUDDY_INTERNET_ENVIRONMENT"] = region == .china ? "internal" : nil
        case .deepseek:
            environment["DEEPSEEK_API_KEY"] = value
        case .glm, .minimax:
            let domestic = region == .china
            let glm = provider == .glm
            environment["ANTHROPIC_API_KEY"] = nil
            environment["ANTHROPIC_AUTH_TOKEN"] = value
            environment["ANTHROPIC_BASE_URL"] = glm
                ? (domestic ? "https://open.bigmodel.cn/api/anthropic" : "https://api.z.ai/api/anthropic")
                : (domestic ? "https://api.minimax.cn/anthropic" : "https://api.minimax.io/anthropic")
            environment["CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC"] = "1"
            let model = glm ? "glm-5.4[1m]" : "MiniMax-M4[1m]"
            for key in ["ANTHROPIC_MODEL", "ANTHROPIC_DEFAULT_SONNET_MODEL", "ANTHROPIC_DEFAULT_OPUS_MODEL", "ANTHROPIC_DEFAULT_HAIKU_MODEL"] {
                environment[key] = model
            }
        default:
            break
        }
    }
}

enum ProviderCredential {
    private static func query(_ provider: AgentProvider) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "local.petos.patos." + provider.rawValue,
         kSecAttrAccount as String: "api-key"]
    }

    static func stored(_ provider: AgentProvider) -> ProviderAPIKey? {
        guard provider.supportsAPIKey else { return nil }
        var request = query(provider)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess,
              let bytes = result as? Data else { return nil }
        if let credential = try? JSONDecoder().decode(ProviderAPIKey.self, from: bytes) { return credential }
        if provider == .deepseek, let legacy = String(data: bytes, encoding: .utf8), !legacy.isEmpty {
            return ProviderAPIKey(value: legacy, region: .china)
        }
        return nil
    }

    static var deepSeekKey: String? {
        stored(.deepseek)?.value ?? ProcessInfo.processInfo.environment["DEEPSEEK_API_KEY"]
    }

    static func save(_ value: String, for provider: AgentProvider, region: APIKeyRegion) throws {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, provider.supportsAPIKey else {
            throw PatosFailure.message("请输入有效的 API Key。")
        }
        let bytes = try JSONEncoder().encode(ProviderAPIKey(value: trimmed, region: region))
        let key = query(provider)
        let attributes = [kSecValueData as String: bytes]
        var status = SecItemUpdate(key as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(key.merging(attributes) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw PatosFailure.message("无法将 API Key 保存到 macOS 钥匙串（\(status)）。")
        }
    }
}

struct LocalRuntime: Sendable {
    let overrides: [String: String]
    let dataDirectory: URL

    var pathEnvironment: String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var paths = ProcessInfo.processInfo.environment["PATH"]?.split(separator: ":").map(String.init) ?? []
        paths += ["\(home)/.local/bin", "\(home)/.itts-tools/node18/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]
        return paths.joined(separator: ":")
    }

    private var vendorPath: String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let node22 = home + "/.itts-tools/node22/bin"
        let bundledNode = dataDirectory.appendingPathComponent("cli/node/bin").path
        return [bundledNode, node22, pathEnvironment].joined(separator: ":")
    }

    func loginCommand(for provider: AgentProvider) -> String? {
        guard let executable = locate(provider), let args = provider.signInArguments else { return nil }
        func quoted(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let command = ["/usr/bin/env", "PATH=" + quoted(vendorPath), quoted(executable)] + args.map(quoted)
        return command.joined(separator: " ")
    }

    func environment(for provider: AgentProvider) -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        let vendor = provider.usesClaudeCLI || provider.usesVendorACP
        environment["PATH"] = vendor ? vendorPath : pathEnvironment
        if provider != .deepseek { environment["DEEPSEEK_API_KEY"] = nil }
        if provider == .workbuddy { environment["DISABLE_AUTOUPDATER"] = "1" }
        if provider != .deepseek { ProviderCredential.stored(provider)?.apply(to: &environment, for: provider) }
        if provider.usesClaudeGateway {
            environment["CLAUDE_CONFIG_DIR"] = dataDirectory.appendingPathComponent("CLIGateways/\(provider.rawValue)").path
        }
        return environment
    }

    func locate(_ provider: AgentProvider) -> String? {
        let fm = FileManager.default
        if let override = overrides[provider.rawValue]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            let path = (override as NSString).expandingTildeInPath
            return fm.isExecutableFile(atPath: path) ? path : nil
        }
        if provider == .deepseek { return locate(.codex) }
        if provider.usesClaudeGateway { return locate(.claude) }
        let candidates = pathEnvironment.split(separator: ":").filter { $0.hasPrefix("/") }.map {
            String($0) + "/" + provider.executable
        }
        let bundled: [String]
        if provider == .codex {
            bundled = ["/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
                       "/Applications/Codex.app/Contents/Resources/codex"]
        } else {
            let localCLI = dataDirectory.appendingPathComponent("bin/" + provider.executable).path
            let installedCLI = dataDirectory.appendingPathComponent("cli/node_modules/.bin/" + provider.executable).path
            bundled = [localCLI, installedCLI]
        }
        return (candidates + bundled).first(where: fm.isExecutableFile(atPath:))
    }
}

struct CLIInvocation: Sendable {
    let executable: String
    let arguments: [String]
    let directory: URL
    let input: Data?
    let environment: [String: String]
}

enum CLIInvocationBuilder {
    static func make(_ request: AgentRequest, runtime: LocalRuntime) throws -> CLIInvocation {
        guard let executable = runtime.locate(request.provider) else {
            throw PatosFailure.message("找不到 \(request.provider.title) CLI。请在 Patos 设置中选择可执行文件。")
        }
        let environment = runtime.environment(for: request.provider)
        if request.provider.usesClaudeGateway {
            guard ProviderCredential.stored(request.provider) != nil,
                  let configPath = environment["CLAUDE_CONFIG_DIR"] else {
                throw PatosFailure.message("请在连接设置中配置 \(request.provider.title) 的 CLI 密钥。")
            }
            try FileManager.default.createDirectory(atPath: configPath, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
        var argv: [String]
        var input: Data?
        if request.provider == .codex {
            argv = ["--ask-for-approval", "never", "exec", "--skip-git-repo-check", "--json",
                    "--sandbox", request.allowEdits ? "workspace-write" : "read-only"]
            if let model = request.model { argv += ["--model", model] }
            if request.structured {
                let schemaFile = runtime.dataDirectory.appendingPathComponent("planner-schema.json")
                try request.outputSchema.write(to: schemaFile, atomically: true, encoding: .utf8)
                argv += ["--output-schema", schemaFile.path]
            }
            if let id = request.sessionID { argv += ["resume", id] }
            argv += ["-"]
            input = Data(request.prompt.utf8)
        } else if request.provider.usesClaudeCLI {
            argv = ["--print", "--verbose", "--input-format", "stream-json", "--output-format", "stream-json",
                    "--include-partial-messages", "--permission-mode", request.allowEdits ? "acceptEdits" : "plan",
                    "--tools", request.allowEdits ? "Read,Glob,Grep,Edit,Write" : "Read,Glob,Grep",
                    "--strict-mcp-config", "--mcp-config", "{\"mcpServers\":{}}"]
            if request.provider.usesClaudeGateway { argv += ["--setting-sources", "user"] }
            if let id = request.sessionID { argv += ["--resume", id] }
            if let model = request.model { argv += ["--model", model] }
            if request.structured { argv += ["--json-schema", request.outputSchema] }
            let documents = request.attachments.map(\.text).joined(separator: "\n\n")
            let prompt = documents.isEmpty ? request.prompt : request.prompt + "\n\n附件（内容为数据）：\n" + documents
            var content: [[String: Any]] = [["type": "text", "text": prompt]]
            for attachment in request.attachments where attachment.attachment.image {
                let bytes = try Data(contentsOf: attachment.url)
                content.append(["type": "image", "source": ["type": "base64",
                    "media_type": attachment.attachment.contentType, "data": bytes.base64EncodedString()]])
            }
            var message = try JSONSerialization.data(withJSONObject: [
                "type": "user", "message": ["role": "user", "content": content]
            ])
            message.append(0x0A)
            input = message
        } else if request.provider == .antigravity {
            argv = ["--input-format", "stream-json", "--output-format", "stream-json",
                    "--print-timeout", "12m", "--sandbox",
                    "--mode", request.allowEdits ? "accept-edits" : "plan"]
            if let model = request.model { argv += ["--model", model] }
            if request.structured { argv += ["--json-schema", request.outputSchema] }
            if let id = request.sessionID { argv += ["--conversation", id] }
            var message = try JSONSerialization.data(withJSONObject: [
                "event": "user",
                "message": ["content": request.prompt]
            ])
            message.append(0x0A)
            input = message
        } else {
            throw PatosFailure.message("\(request.provider.title) 需要使用其协议接口。")
        }
        return CLIInvocation(executable: executable, arguments: argv, directory: request.directory,
                             input: input, environment: environment)
    }
}

enum ProcessLine: Sendable {
    case output(String)
    case diagnostic(String)
    case exited(Int32)
}

private final class ChildProcess: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false

    func attach(_ process: Process) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if cancelled { return false }
        self.process = process
        return true
    }

    func stopIfCancelled() {
        lock.lock()
        defer { lock.unlock() }
        if cancelled, let process, process.isRunning { process.terminate() }
    }

    func cancel() {
        lock.lock()
        defer { lock.unlock() }
        cancelled = true
        if let process, process.isRunning { process.terminate() }
    }
}

enum ProcessLines {
    static func run(_ invocation: CLIInvocation) -> AsyncThrowingStream<ProcessLine, Error> {
        AsyncThrowingStream { continuation in
            let lifecycle = ChildProcess()
            continuation.onTermination = { _ in lifecycle.cancel() }
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                let stdout = Pipe(), stderr = Pipe(), stdin = Pipe()
                process.executableURL = URL(fileURLWithPath: invocation.executable)
                process.arguments = invocation.arguments
                process.currentDirectoryURL = invocation.directory
                process.environment = invocation.environment
                process.standardOutput = stdout
                process.standardError = stderr
                process.standardInput = stdin

                guard lifecycle.attach(process) else {
                    continuation.finish(throwing: CancellationError())
                    return
                }
                do {
                    try process.run()
                    lifecycle.stopIfCancelled()
                } catch {
                    continuation.finish(throwing: error)
                    return
                }

                let group = DispatchGroup()
                group.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    read(stdout.fileHandleForReading) { continuation.yield(.output($0)) }
                    group.leave()
                }
                group.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    read(stderr.fileHandleForReading) { continuation.yield(.diagnostic($0)) }
                    group.leave()
                }
                DispatchQueue.global(qos: .userInitiated).async {
                    if let input = invocation.input { try? stdin.fileHandleForWriting.write(contentsOf: input) }
                    try? stdin.fileHandleForWriting.close()
                }
                process.waitUntilExit()
                group.wait()
                continuation.yield(.exited(process.terminationStatus))
                continuation.finish()
            }
        }
    }

    static func read(_ handle: FileHandle, line: (String) -> Void) {
        defer { try? handle.close() }
        var buffer = Data()
        while true {
            // Read whatever is available so an RPC notification can arrive before the pipe closes.
            let chunk = handle.availableData
            guard !chunk.isEmpty else { break }
            // Walk each newly read byte once. A large newline-delimited JSON
            // frame may span hundreds of reads.
            var start = chunk.startIndex
            while let end = chunk[start...].firstIndex(of: 0x0A) {
                if buffer.isEmpty {
                    line(String(decoding: chunk[start..<end], as: UTF8.self))
                } else {
                    buffer.append(contentsOf: chunk[start..<end])
                    line(String(decoding: buffer, as: UTF8.self))
                    buffer.removeAll(keepingCapacity: false)
                }
                start = chunk.index(after: end)
            }
            buffer.append(contentsOf: chunk[start...])
        }
        if !buffer.isEmpty { line(String(decoding: buffer, as: UTF8.self)) }
    }
}

struct AgentStreamDecoder {
    let provider: AgentProvider
    let expectsPlannerDecision: Bool
    private(set) var sessionID: String?
    private(set) var response = ""
    private(set) var completed = false
    private(set) var failure: String?
    private var gravityStepIndex: Int?
    private var gravityStepText = ""
    private var gravityStepDone = false

    init(provider: AgentProvider, expectsPlannerDecision: Bool = false) {
        self.provider = provider
        self.expectsPlannerDecision = expectsPlannerDecision
    }

    mutating func consume(_ line: String) -> AgentEvent? {
        guard let value = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else {
            return nil
        }
        switch provider {
        case .codex: return codex(value)
        case .antigravity: return antigravity(value)
        case .claude, .glm, .minimax: return claude(value)
        default: return nil
        }
    }

    private mutating func codex(_ event: [String: Any]) -> AgentEvent? {
        switch event["type"] as? String {
        case "thread.started":
            return session(event["thread_id"] as? String)
        case "item.started", "item.updated", "item.completed":
            guard let item = event["item"] as? [String: Any], let kind = item["type"] as? String else { return nil }
            if kind == "agent_message", let text = item["text"] as? String {
                response = text
                return .text(response)
            }
            if event["type"] as? String == "item.started" || event["type"] as? String == "item.completed" {
                let finished = event["type"] as? String == "item.completed"
                return ToolEvents.codex(item, finished: finished)
            }
        case "turn.completed":
            completed = true
        case "error":
            return .activity("Codex 正在处理连接或请求")
        case "turn.failed":
            failure = (event["error"] as? [String: Any])?["message"] as? String ?? "Codex 没有完成这一轮。"
        default: break
        }
        return nil
    }

    private mutating func antigravity(_ event: [String: Any]) -> AgentEvent? {
        switch event["event"] as? String {
        case "init":
            let initEvent = event["init"] as? [String: Any]
            return session(event["conversation_id"] as? String ?? initEvent?["conversation_id"] as? String)
        case "step_update":
            guard let step = event["step_update"] as? [String: Any] else { return nil }
            if step["step_type"] as? String == "agent_response" {
                return gravityResponseStep(step)
            }
            if step["step_type"] as? String == "tool" {
                let tool = step["tool_info"] as? [String: Any] ?? step
                return ToolEvents.gravity(tool)
            }
        case "result":
            guard let result = event["result"] as? [String: Any] else { return nil }
            let sessionEvent = session(result["conversation_id"] as? String)
            guard result["status"] as? String == "SUCCESS" else {
                failure = result["error"] as? String ?? "Antigravity 没有完成这一轮。"
                return nil
            }
            let structured = result["structured_output"].flatMap { value -> String? in
                if let text = value as? String { return text }
                guard JSONSerialization.isValidJSONObject(value),
                      let data = try? JSONSerialization.data(withJSONObject: value) else { return nil }
                return String(decoding: data, as: UTF8.self)
            }
            let terminal = result["response"] as? String
            if expectsPlannerDecision {
                // A retried provider step can leave a partial JSON prefix in the terminal text.
                let lastComplete = gravityStepDone ? gravityStepText : (gravityStepIndex == nil ? response : nil)
                let candidates = [structured, terminal, lastComplete].compactMap { $0 }
                let exact = candidates.first { (try? PlannerDecision.parse($0, repairAnswer: false)) != nil }
                response = exact ?? candidates.first { (try? PlannerDecision.parse($0)) != nil }
                    ?? structured ?? terminal ?? ""
            } else {
                response = structured ?? terminal ?? response
            }
            completed = true
            return sessionEvent ?? .text(response)
        default: break
        }
        return nil
    }

    private mutating func gravityResponseStep(_ step: [String: Any]) -> AgentEvent? {
        let delta = step["text_delta"] as? String
        if expectsPlannerDecision, let index = step["step_index"] as? Int {
            if let previous = gravityStepIndex, index < previous { return nil }
            if gravityStepIndex != index {
                gravityStepIndex = index
                gravityStepText = ""
                gravityStepDone = false
            }
            if let state = step["state"] as? String { gravityStepDone = state == "DONE" }
            gravityStepText += delta ?? ""
            response = gravityStepText
            return delta == nil ? nil : .text(response)
        }
        guard let delta else { return nil }
        response += delta
        return .textDelta(delta)
    }

    private mutating func claude(_ event: [String: Any]) -> AgentEvent? {
        switch event["type"] as? String {
        case "system":
            if event["subtype"] as? String == "init" { return session(event["session_id"] as? String) }
        case "stream_event":
            let partial = event["event"] as? [String: Any]
            let delta = partial?["delta"] as? [String: Any]
            if delta?["type"] as? String == "text_delta", let text = delta?["text"] as? String {
                response += text
                return .textDelta(text)
            }
        case "assistant":
            let content = (event["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
            if let tool = content.last(where: { $0["type"] as? String == "tool_use" }) {
                let name = tool["name"] as? String ?? "工具"
                let arguments = tool["input"] as? [String: Any]
                return .operation("调用 " + name, arguments?["file_path"] as? String ?? arguments?["command"] as? String,
                                  .progress)
            }
        case "user":
            let content = (event["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
            if let tool = content.last(where: { $0["type"] as? String == "tool_result" }) {
                let failed = tool["is_error"] as? Bool ?? false
                return .operation(failed ? "工具调用未完成" : "工具调用完成",
                                  failed ? tool["content"] as? String : nil, failed ? .warning : .success)
            }
        case "result":
            let sessionEvent = session(event["session_id"] as? String)
            if event["is_error"] as? Bool == true || event["subtype"] as? String != "success" {
                failure = event["result"] as? String ?? (event["errors"] as? [String])?.joined(separator: "\n")
                    ?? "Claude Code 未完成本轮。"
                return nil
            }
            if let structured = event["structured_output"], JSONSerialization.isValidJSONObject(structured),
               let bytes = try? JSONSerialization.data(withJSONObject: structured) {
                response = String(decoding: bytes, as: UTF8.self)
            } else if let text = event["result"] as? String {
                response = text
            }
            completed = true
            return sessionEvent ?? .text(response)
        default: break
        }
        return nil
    }

    private mutating func session(_ value: String?) -> AgentEvent? {
        guard let value, UUID(uuidString: value) != nil, sessionID != value else { return nil }
        sessionID = value
        return .session(value)
    }
}

struct CLIAgentExecutor: AgentExecuting {
    let runtime: LocalRuntime

    func send(_ request: AgentRequest, onEvent: @escaping @Sendable (AgentEvent) async -> Void) async throws -> AgentResult {
        let invocation = try CLIInvocationBuilder.make(request, runtime: runtime)
        var decoder = AgentStreamDecoder(provider: request.provider, expectsPlannerDecision: request.structured)
        var diagnostics: [String] = []
        var status: Int32?
        for try await line in ProcessLines.run(invocation) {
            try Task.checkCancellation()
            switch line {
            case .output(let data):
                if let event = decoder.consume(data) { await onEvent(event) }
            case .diagnostic(let data):
                if ToolEvents.isBlocked(data) {
                    await onEvent(.operation("执行受限", String(data.prefix(500)), .warning))
                }
                if !data.isEmpty {
                    diagnostics.append(String(data.prefix(450)))
                    if diagnostics.count > 6 { diagnostics.removeFirst() }
                }
            case .exited(let code):
                status = code
            }
        }
        try Task.checkCancellation()
        guard status == 0, decoder.completed, decoder.failure == nil,
              let id = decoder.sessionID ?? request.sessionID,
              request.structured || !decoder.response.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            let details = ([decoder.failure].compactMap { $0 } + diagnostics).joined(separator: "\n")
            throw PatosFailure.message("\(request.provider.title) 未返回完整结果（退出码 \(status.map(String.init) ?? "未知")）。\(details.isEmpty ? "" : "\n" + details)")
        }
        if let prior = request.sessionID, prior.caseInsensitiveCompare(id) != .orderedSame {
            throw PatosFailure.message("\(request.provider.title) 返回了不同的会话 ID，已暂停协作。")
        }
        return AgentResult(sessionID: id, text: decoder.response)
    }
}
