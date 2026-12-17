import Foundation

typealias JSON = [String: Any]
typealias ApprovalHandler = @Sendable (ApprovalNotice) async -> Bool

func withAgentTimeout<Value: Sendable>(
    seconds: UInt64, operation: @escaping @Sendable () async throws -> Value
) async throws -> Value {
    try await withThrowingTaskGroup(of: Value.self) { tasks in
        tasks.addTask(operation: operation)
        tasks.addTask {
            try await Task.sleep(nanoseconds: seconds * 1_000_000_000)
            throw PatosFailure.message("等待服务响应超时。")
        }
        defer { tasks.cancelAll() }
        guard let value = try await tasks.next() else { throw CancellationError() }
        return value
    }
}

struct CachedModelCatalog: Codable, Sendable {
    let executable: String
    let fetchedAt: Date
    let options: [ModelOption]

    private static func location(_ provider: AgentProvider, runtime: LocalRuntime) -> URL {
        runtime.dataDirectory.appendingPathComponent("ModelCatalog", isDirectory: true)
            .appendingPathComponent(provider.rawValue + ".json")
    }

    static func read(_ provider: AgentProvider, runtime: LocalRuntime) -> Self? {
        guard let executable = runtime.locate(provider),
              let data = try? Data(contentsOf: location(provider, runtime: runtime)),
              let record = try? JSONDecoder().decode(Self.self, from: data),
              record.executable == executable, !record.options.isEmpty else { return nil }
        return record
    }

    static func write(_ options: [ModelOption], for provider: AgentProvider, runtime: LocalRuntime) {
        guard let executable = runtime.locate(provider), !options.isEmpty else { return }
        let url = location(provider, runtime: runtime)
        let record = Self(executable: executable, fetchedAt: Date(), options: options)
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(record).write(to: url, options: .atomic)
        } catch {
            // Refresh still supplies the list when the local cache is unavailable.
        }
    }
}

enum ConnectivityMode: Equatable, Sendable {
    case quick, reply

    var title: String { self == .quick ? "快速检测" : "实测回包" }
}

enum AgentConnectivity: Equatable, Sendable {
    case checking
    case connected(ConnectivityMode, Int)
    case needsReply(String)
    case failed(String)

    var passed: Bool {
        if case .connected = self { return true }
        return false
    }

    var title: String {
        switch self {
        case .checking: return "正在检测"
        case .connected(let mode, let milliseconds):
            let seconds = String(format: "%.1f", Double(milliseconds) / 1_000)
            return "\(mode.title)通过 · \(seconds) 秒"
        case .needsReply: return "需要实测回包"
        case .failed: return "检测未通过"
        }
    }
}

struct QuickConnectivityReport: Sendable {
    let models: [ModelOption]
    let limitation: String?

    func status(for model: String?, elapsed: Int) -> AgentConnectivity {
        if let model, !models.contains(where: {
            $0.id.caseInsensitiveCompare(model) == .orderedSame || $0.name.caseInsensitiveCompare(model) == .orderedSame
        }) {
            return .needsReply("模型目录未列出 \(model)，请用「实测回包」确认。")
        }
        if let limitation { return .needsReply(limitation) }
        return .connected(.quick, elapsed)
    }
}

struct ConnectivityProbe: Sendable {
    private struct ReplyConfiguration: Hashable {
        let provider: AgentProvider
        let model: String?
        let permission: AgentPermission
        let connection: AgentConnection

        init(_ slot: AgentSlot) {
            provider = slot.provider
            model = slot.model
            connection = slot.connectionMode
            permission = connection == .api ? .readOnly : slot.permission
        }
    }

    let runtime: LocalRuntime

    static func batches(_ slots: [AgentSlot], mode: ConnectivityMode) -> [[AgentSlot]] {
        if mode == .quick {
            let groups = Dictionary(grouping: slots.filter { $0.connectionMode == .cli }, by: \.provider)
            let api = slots.filter { $0.connectionMode == .api }
            return AgentProvider.allCases.compactMap { groups[$0] } + batches(api, mode: .reply)
        }
        let groups = Dictionary(grouping: slots, by: ReplyConfiguration.init)
        var seen = Set<ReplyConfiguration>()
        return slots.compactMap { slot in
            let key = ReplyConfiguration(slot)
            return seen.insert(key).inserted ? groups[key] : nil
        }
    }

    func checkQuick(_ slots: [AgentSlot], provider: AgentProvider) async -> [UUID: AgentConnectivity] {
        let start = DispatchTime.now().uptimeNanoseconds
        do {
            let report = try await withAgentTimeout(seconds: 11) { [runtime] in
                try await AgentProtocolDriver(runtime: runtime).quickConnectivity(provider)
            }
            let elapsed = elapsedMilliseconds(since: start)
            return Dictionary(uniqueKeysWithValues: slots.map { ($0.id, report.status(for: $0.model, elapsed: elapsed)) })
        } catch {
            let result = AgentConnectivity.failed(String(error.localizedDescription.prefix(600)))
            return Dictionary(uniqueKeysWithValues: slots.map { ($0.id, result) })
        }
    }

    func checkReply(_ slot: AgentSlot) async -> AgentConnectivity {
        let start = DispatchTime.now().uptimeNanoseconds
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Patos-Probe-\(UUID())",
                                                                                       isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let result = try await withAgentTimeout(seconds: 45) { [runtime] in
                let request = AgentRequest(provider: slot.provider, role: .worker, sessionID: nil,
                                           prompt: "Connectivity check. Reply with PATOS_CONNECTION_OK only. Do not call tools.",
                                           directory: directory, allowEdits: slot.permission == .workspace,
                                           structured: false, model: slot.model)
                if slot.connectionMode == .api {
                    return try await DirectAPIExecutor(directory: directory).send(request, onEvent: { _ in })
                }
                if slot.usesApprovalProtocol || slot.provider.usesVendorACP || slot.provider == .deepseek {
                    return try await AgentProtocolDriver(runtime: runtime)
                        .send(request, onEvent: { _ in }, approval: { _ in false })
                }
                return try await CLIAgentExecutor(runtime: runtime).send(request, onEvent: { _ in })
            }
            guard result.text.contains("PATOS_CONNECTION_OK") else {
                return .failed("服务有回包，但未返回连通校验码。")
            }
            return .connected(.reply, elapsedMilliseconds(since: start))
        } catch {
            return .failed(String(error.localizedDescription.prefix(600)))
        }
    }

    private func elapsedMilliseconds(since start: UInt64) -> Int {
        Int((DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
    }
}

enum ToolEvents {
    static func isBlocked(_ text: String) -> Bool {
        let text = text.lowercased()
        return ["permission denied", "operation not permitted", "sandbox denied", "approval required",
                "approval policy", "read-only file system", "blocked by sandbox"].contains { text.contains($0) }
    }

    static func codex(_ item: JSON, finished: Bool) -> AgentEvent? {
        let type = item["type"] as? String
        let status = item["status"] as? String ?? ""
        let output = (item["aggregatedOutput"] ?? item["aggregated_output"]) as? String ?? ""
        let code = (item["exitCode"] ?? item["exit_code"]) as? Int
        let blocked = isBlocked(output)
        let failed = blocked || ["failed", "declined", "cancelled"].contains(status) || (code ?? 0) != 0
        let state: OperationState = failed ? .warning : (finished ? .success : .progress)
        let label: String
        let detail: String?
        switch type {
        case "commandExecution", "command_execution":
            label = blocked ? "命令被权限限制" : finished ? "命令结束" : "运行命令"
            let command = item["command"] as? String
            let reason = output.split(separator: "\n").first { isBlocked(String($0)) }.map(String.init)
            detail = [command, code.map { "退出码 \($0)" }, reason].compactMap { $0 }.joined(separator: "\n")
        case "fileChange", "file_change":
            label = finished ? "文件操作结束" : "处理工作区文件"
            detail = (item["changes"] as? [JSON])?.prefix(5).compactMap { $0["path"] as? String }.joined(separator: "\n")
        case "mcpToolCall", "mcp_tool_call", "webSearch", "web_search":
            label = finished ? "工具调用结束" : "调用工具"
            detail = item["tool"] as? String
        default: return nil
        }
        return .operation(label, detail, state)
    }

    static func gravity(_ tool: JSON) -> AgentEvent {
        let name = tool["title"] as? String ?? tool["name"] as? String ?? tool["tool_name"] as? String ?? "工作区工具"
        let status = (tool["status"] as? String ?? "").lowercased()
        let input = (tool["rawInput"] ?? tool["parameters"]) as? JSON
        let command = input?["CommandLine"] as? String ?? input?["command"] as? String
        let error = tool["error"] as? String
        let failed = ["failed", "error", "rejected", "denied", "cancelled"].contains(status)
        let done = ["success", "completed", "succeeded"].contains(status)
        return .operation(name, error ?? command, failed ? .warning : done ? .success : .progress)
    }
}

private final class LineRPC {
    private let child = Process()
    private let input = Pipe()
    private let errors = Pipe()
    private let output = Pipe()
    private var lines: AsyncStream<String>.Iterator?
    private var nextID = 0
    private var isOpen = true
    private let stderr = RPCDiagnostic()

    init(_ invocation: CLIInvocation) throws {
        child.executableURL = URL(fileURLWithPath: invocation.executable)
        child.arguments = invocation.arguments
        child.currentDirectoryURL = invocation.directory
        child.environment = invocation.environment
        child.standardInput = input
        child.standardOutput = output
        child.standardError = errors
        try child.run()
        let capturedOutput = output.fileHandleForReading
        lines = AsyncStream<String> { stream in
            DispatchQueue.global(qos: .userInitiated).async {
                ProcessLines.read(capturedOutput) { stream.yield($0) }
                stream.finish()
            }
        }.makeAsyncIterator()
        let capturedErrors = errors.fileHandleForReading
        let stderr = self.stderr
        DispatchQueue.global(qos: .utility).async {
            ProcessLines.read(capturedErrors) { stderr.append($0) }
        }
    }

    deinit { close() }

    var isAvailable: Bool { isOpen && child.isRunning }

    func close() {
        guard isOpen else { return }
        isOpen = false
        try? input.fileHandleForWriting.close()
        if child.isRunning { child.terminate() }
    }

    func write(_ json: JSON) throws {
        var data = try JSONSerialization.data(withJSONObject: json)
        data.append(10)
        try input.fileHandleForWriting.write(contentsOf: data)
    }

    func notify(_ method: String, _ params: JSON? = nil) throws {
        var message: JSON = ["jsonrpc": "2.0", "method": method]
        message["params"] = params
        try write(message)
    }

    func begin(_ method: String, _ params: JSON) throws -> Int {
        nextID += 1
        try write(["jsonrpc": "2.0", "id": nextID, "method": method, "params": params])
        return nextID
    }

    func read() async throws -> JSON {
        while let line = await lines?.next() {
            try Task.checkCancellation()
            if let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? JSON { return object }
        }
        try Task.checkCancellation()
        throw PatosFailure.message("Agent 连接已结束。\(stderr.text)")
    }

    func result(_ message: JSON) throws -> JSON {
        if let error = message["error"] as? JSON {
            throw PatosFailure.message(error["message"] as? String ?? "Agent 拒绝了请求。")
        }
        return message["result"] as? JSON ?? [:]
    }

    func request(_ method: String, _ params: JSON) async throws -> JSON {
        let id = try begin(method, params)
        while true {
            let message = try await read()
            if message["id"] as? Int == id && message["method"] == nil { return try result(message) }
            if message["id"] != nil, message["method"] != nil { try reject(message) }
        }
    }

    func reject(_ message: JSON) throws {
        guard let id = message["id"] else { return }
        try write(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Unsupported client request"]])
    }

    func respond(to message: JSON, with result: JSON) throws {
        guard let id = message["id"] else { return }
        try write(["jsonrpc": "2.0", "id": id, "result": result])
    }

    @discardableResult
    func initialize(_ provider: AgentProvider) async throws -> JSON {
        let client: JSON = ["name": "patos", "version": "0.6.0"]
        if provider.usesCodexProtocol {
            let result = try await request("initialize", ["clientInfo": client])
            try notify("initialized")
            return result
        }
        return try await request("initialize", ["protocolVersion": 1, "clientCapabilities": [:], "clientInfo": client])
    }

}

private final class RPCDiagnostic: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer: [String] = []

    func append(_ line: String) {
        lock.lock()
        defer { lock.unlock() }
        buffer.append(String(line.prefix(300)))
        if buffer.count > 3 { buffer.removeFirst() }
    }

    var text: String {
        lock.lock()
        defer { lock.unlock() }
        return buffer.isEmpty ? "" : "\n" + buffer.joined(separator: "\n")
    }
}

struct AgentProtocolDriver: Sendable {
    let runtime: LocalRuntime

    private func invocation(_ provider: AgentProvider, arguments: [String], directory: URL) throws -> CLIInvocation {
        guard let executable = runtime.locate(provider) else {
            throw PatosFailure.message("找不到 \(provider.title) CLI。请在连接设置中选择可执行程序。")
        }
        var environment = runtime.environment(for: provider)
        var args = arguments
        if provider == .qwen, ProviderCredential.stored(.qwen) != nil {
            args += ["--auth-type", "openai"]
        }
        if provider == .deepseek {
            guard let key = ProviderCredential.deepSeekKey, !key.isEmpty else {
                throw PatosFailure.message("请在 Patos 连接设置里保存 DeepSeek API Key。")
            }
            environment["DEEPSEEK_API_KEY"] = key
            args = Self.deepSeekCodexArguments + args
        }
        return CLIInvocation(executable: executable, arguments: args, directory: directory,
                             input: nil, environment: environment)
    }

    static let deepSeekCodexArguments = [
        "-c", #"model_provider="patos_deepseek""#,
        "-c", #"model="deepseek-flash""#,
        "-c", #"model_providers.patos_deepseek={name="DeepSeek",base_url="https://api.deepseek.com/",wire_api="responses",env_key="DEEPSEEK_API_KEY",requires_openai_auth=false}"#,
        "-c", #"shell_environment_policy.exclude=["DEEPSEEK_API_KEY"]"#
    ]

    private static let claudeAliases = [
        ModelOption(id: "sonnet", name: "Claude Sonnet"), ModelOption(id: "opus", name: "Claude Opus"),
        ModelOption(id: "haiku", name: "Claude Haiku")
    ]

    private func deepSeekModels() async throws -> [ModelOption] {
        guard runtime.locate(.deepseek) != nil else { throw PatosFailure.message("找不到用于 DeepSeek 的 Codex CLI。") }
        guard let key = ProviderCredential.deepSeekKey, !key.isEmpty else {
            throw PatosFailure.message("请在 Patos 连接设置里保存 DeepSeek API Key。")
        }
        var request = URLRequest(url: URL(string: "https://api.deepseek.com/models")!)
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 8
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let response = response as? HTTPURLResponse, response.statusCode == 200 else {
            throw PatosFailure.message("DeepSeek 模型目录请求失败（HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)）。")
        }
        let json = try JSONSerialization.jsonObject(with: data) as? JSON
        return (json?["data"] as? [JSON] ?? []).compactMap {
            guard let id = $0["id"] as? String else { return nil }
            return ModelOption(id: id, name: id)
        }
    }

    private func checkClaudeLogin() async throws {
        let check = try invocation(.claude, arguments: ["auth", "status", "--json"], directory: runtime.dataDirectory)
        var body: [String] = []
        for try await line in ProcessLines.run(check) {
            if case .output(let text) = line { body.append(text) }
        }
        let result = try? JSONSerialization.jsonObject(with: Data(body.joined(separator: "\n").utf8)) as? JSON
        guard result?["loggedIn"] as? Bool == true else {
            throw PatosFailure.message("Claude Code 尚未登录。请先运行官方 CLI 的 claude auth login。")
        }
    }

    static func acpMode(_ provider: AgentProvider, allowEdits: Bool, interactive: Bool) -> String {
        if !allowEdits { return interactive ? "default" : "plan" }
        switch provider {
        case .kimi: return "default"
        case .qwen: return "auto-edit"
        case .workbuddy: return "acceptEdits"
        default: return "accept-edits"
        }
    }

    private func acpConnection(_ provider: AgentProvider, directory: URL,
                               invocationRequest: AgentRequest? = nil) throws -> LineRPC {
        let mode = Self.acpMode(provider, allowEdits: invocationRequest?.allowEdits ?? false,
                                interactive: invocationRequest?.interactiveApproval ?? false)
        var args: [String]
        switch provider {
        case .antigravity:
            let roots = (invocationRequest?.attachments ?? []).filter { !$0.attachment.image && $0.attachment.excerpt == nil }
                .flatMap { ["--add-dir", $0.url.deletingLastPathComponent().path] }
            args = roots + ["acp", "--sandbox", "--disable-telemetry"]
        case .qwen:
            args = ["--acp", "--approval-mode", mode, "--sandbox"]
            if let model = invocationRequest?.model { args += ["--model", model] }
        case .workbuddy:
            args = ["--acp", "--permission-mode", mode, "--agent", "cli"]
            if let model = invocationRequest?.model { args += ["--model", model] }
        case .kimi:
            args = ["acp"]
        default:
            throw PatosFailure.message("\(provider.title) 使用不同的 CLI 接口。")
        }
        return try LineRPC(invocation(provider, arguments: args, directory: directory))
    }

    static func acpModelOptions(_ session: JSON) -> [ModelOption] {
        let configs = session["configOptions"] as? [JSON] ?? []
        let models = configs.first { $0["id"] as? String == "model" || $0["category"] as? String == "model" }
        let legacy = (session["models"] as? JSON)?["availableModels"] as? [JSON] ?? []
        let options = models?["options"] as? [JSON] ?? legacy
        var seen = Set<String>()
        return options.flatMap { ($0["options"] as? [JSON]) ?? [$0] }.compactMap {
            guard let id = ($0["value"] ?? $0["modelId"]) as? String, seen.insert(id).inserted else { return nil }
            return ModelOption(id: id, name: $0["name"] as? String ?? id)
        }
    }

    private func acpSessionMetadata(_ provider: AgentProvider) async throws -> JSON {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("Patos-ACP-Catalog-\(UUID())")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let connection = try acpConnection(provider, directory: scratch)
        defer { connection.close() }
        let initialized = try await connection.initialize(provider)
        let session = try await connection.request("session/new", ["cwd": scratch.path, "mcpServers": []])
        let capabilities = initialized["agentCapabilities"] as? JSON
        let sessions = capabilities?["sessionCapabilities"] as? JSON
        if sessions?["close"] != nil, let id = session["sessionId"] as? String {
            _ = try? await connection.request("session/close", ["sessionId": id])
        }
        return session
    }

    func confirmsAuthentication(_ provider: AgentProvider) async -> Bool {
        guard runtime.locate(provider) != nil else { return false }
        return (try? await withAgentTimeout(seconds: 13) {
            switch provider {
            case .codex:
                let connection = try codexConnection()
                defer { connection.close() }
                try await connection.initialize(provider)
                let state = try await connection.request("account/read", ["refreshToken": false])
                return state["account"] is JSON
            case .antigravity:
                return try await !models(provider).isEmpty
            case .claude:
                if let key = ProviderCredential.stored(.claude)?.value {
                    var request = URLRequest(url: URL(string: "https://api.anthropic.com/v1/models?limit=1")!)
                    request.setValue(key, forHTTPHeaderField: "x-api-key")
                    request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
                    request.timeoutInterval = 8
                    let (_, response) = try await URLSession.shared.data(for: request)
                    return (response as? HTTPURLResponse)?.statusCode == 200
                }
                try await checkClaudeLogin()
                return true
            case .workbuddy, .qwen, .kimi:
                let session = try await acpSessionMetadata(provider)
                guard let id = session["sessionId"] as? String else { return false }
                return provider.acceptsSession(id)
            case .deepseek:
                return try await !deepSeekModels().isEmpty
            case .glm, .minimax:
                return false
            }
        }) ?? false
    }

    func refreshModels(_ provider: AgentProvider) async throws -> [ModelOption] {
        try await withAgentTimeout(seconds: 18) {
            for attempt in 0...1 {
                do {
                    let options = try await models(provider)
                    guard !options.isEmpty else { throw PatosFailure.message("CLI 没有返回可用模型。") }
                    CachedModelCatalog.write(options, for: provider, runtime: runtime)
                    return options
                } catch {
                    try Task.checkCancellation()
                    if attempt == 1 { throw error }
                    try await Task.sleep(nanoseconds: 400_000_000)
                }
            }
            throw PatosFailure.message("读取模型列表失败。")
        }
    }

    static func gravityModel(from line: String) -> ModelOption? {
        let value = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let divider = value.range(of: #"\t+| {2,}"#, options: .regularExpression) else { return nil }
        let id = String(value[..<divider.lowerBound])
        let label = value[divider.upperBound...].trimmingCharacters(in: .whitespaces)
        guard !label.isEmpty, id.range(of: #"^[a-zA-Z0-9][a-zA-Z0-9._:/-]*$"#, options: .regularExpression) != nil
        else { return nil }
        return ModelOption(id: id, name: label)
    }

    func quickConnectivity(_ provider: AgentProvider) async throws -> QuickConnectivityReport {
        let options: [ModelOption]
        var limitation: String?
        if provider == .codex {
            let connection = try codexConnection()
            defer { connection.close() }
            try await connection.initialize(.codex)
            let signIn = try await connection.request("account/read", ["refreshToken": false])
            let account = signIn["account"] as? JSON
            if account == nil, signIn["requiresOpenaiAuth"] as? Bool == true {
                throw PatosFailure.message("Codex 尚未登录。请检查 CLI 的登录状态。")
            }
            if account?["type"] as? String == "chatgpt" {
                let quota = try await connection.request("account/rateLimits/read", [:])
                guard quota["rateLimits"] is JSON else {
                    throw PatosFailure.message("Codex 未返回账户配额状态。")
                }
            } else {
                limitation = "CLI 和模型目录已读取，当前登录方式需要实测回包确认服务。"
            }
            options = try await codexModels(connection)
        } else {
            if provider == .claude {
                try await checkClaudeLogin()
                limitation = "CLI 已登录。请实测回包以确认所选 Claude 模型。"
            } else if provider.usesVendorACP {
                limitation = "CLI 协议和模型目录已读取。请实测回包以确认模型服务。"
            } else if provider.usesClaudeGateway {
                guard ProviderCredential.stored(provider) != nil else {
                    throw PatosFailure.message("请先设置 \(provider.title) 的 CLI 密钥。")
                }
                limitation = "已找到 CLI 和密钥，实际账号与模型权限需实测回包。"
            }
            options = try await models(provider)
        }
        guard !options.isEmpty else { throw PatosFailure.message("CLI 没有返回模型目录。") }
        CachedModelCatalog.write(options, for: provider, runtime: runtime)
        return QuickConnectivityReport(models: options, limitation: limitation)
    }

    private func codexConnection() throws -> LineRPC {
        try LineRPC(invocation(.codex, arguments: ["app-server", "--listen", "stdio://"],
                               directory: runtime.dataDirectory))
    }

    private func codexModels(_ connection: LineRPC) async throws -> [ModelOption] {
        let result = try await connection.request("model/list", ["limit": 100, "includeHidden": false])
        return (result["data"] as? [JSON] ?? []).compactMap {
            guard let id = ($0["model"] ?? $0["id"]) as? String else { return nil }
            return ModelOption(id: id, name: $0["displayName"] as? String ?? id)
        }
    }

    func models(_ provider: AgentProvider) async throws -> [ModelOption] {
        switch provider {
        case .codex:
            let connection = try codexConnection()
            defer { connection.close() }
            try await connection.initialize(provider)
            return try await codexModels(connection)
        case .claude:
            guard runtime.locate(provider) != nil else { throw PatosFailure.message("找不到 Claude Code CLI。") }
            return Self.claudeAliases
        case .workbuddy, .qwen, .kimi:
            return try await Self.acpModelOptions(acpSessionMetadata(provider))
        case .glm, .minimax:
            guard runtime.locate(provider) != nil else { throw PatosFailure.message("找不到 Claude Code CLI。") }
            return provider.apiModelSuggestions.map { ModelOption(id: $0.id + "[1m]", name: $0.name) }
        case .deepseek:
            return try await deepSeekModels()
        case .antigravity:
            break
        }
        let call = try invocation(provider, arguments: ["models"], directory: runtime.dataDirectory)
        var options: [ModelOption] = []
        var seen = Set<String>()
        var error = ""
        for try await line in ProcessLines.run(call) {
            switch line {
            case .output(let value):
                if let model = Self.gravityModel(from: value), seen.insert(model.id).inserted {
                    options.append(model)
                }
            case .diagnostic(let value): error = value
            case .exited(let status):
                if status != 0 { throw PatosFailure.message(error.isEmpty ? "读取模型列表失败。" : error) }
            }
        }
        return options
    }

    @MainActor
    final class DesktopSession {
        private let driver: AgentProtocolDriver
        private let overrides: [String]
        private var connection: LineRPC?
        private var session: String?

        init(driver: AgentProtocolDriver, overrides: [String] = []) {
            self.driver = driver
            self.overrides = overrides
        }

        func close() {
            connection?.close()
            connection = nil
            session = nil
        }

        func send(_ request: AgentRequest, onEvent: @escaping @Sendable (AgentEvent) async -> Void,
                  approval: @escaping ApprovalHandler) async throws -> AgentResult {
            do {
                let rpc: LineRPC
                if let connection, connection.isAvailable, session == request.sessionID {
                    rpc = connection
                } else {
                    close()
                    rpc = try driver.openCodex(request, overrides: overrides)
                    connection = rpc
                    try await rpc.initialize(request.provider)
                }
                let result = try await driver.codex(request, rpc, onEvent, approval, loadedSession: session)
                session = result.sessionID
                return result
            } catch {
                close()
                throw error
            }
        }
    }

    private func openCodex(_ request: AgentRequest, overrides: [String] = []) throws -> LineRPC {
        try LineRPC(invocation(request.provider, arguments: ["app-server", "--listen", "stdio://"] + overrides,
                               directory: request.directory))
    }

    func send(_ request: AgentRequest, onEvent: @escaping @Sendable (AgentEvent) async -> Void,
              approval: @escaping ApprovalHandler) async throws -> AgentResult {
        if request.provider.usesCodexProtocol {
            let connection = try openCodex(request)
            defer { connection.close() }
            try await connection.initialize(request.provider)
            return try await codex(request, connection, onEvent, approval)
        }
        if request.provider.usesClaudeCLI {
            return try await CLIAgentExecutor(runtime: runtime).send(request, onEvent: onEvent)
        }
        let connection = try acpConnection(request.provider, directory: request.directory, invocationRequest: request)
        defer { connection.close() }
        let initialized = try await connection.initialize(request.provider)
        return try await acp(request, connection, initialized, onEvent, approval)
    }

    private func codex(_ request: AgentRequest, _ rpc: LineRPC, _ emit: (AgentEvent) async -> Void,
                       _ approval: ApprovalHandler, loadedSession: String? = nil) async throws -> AgentResult {
        let session: String
        if let loadedSession {
            session = loadedSession
        } else {
            var params: JSON = ["cwd": request.directory.path,
                                "approvalPolicy": request.interactiveApproval ? "on-request" : "never",
                                "approvalsReviewer": "user", "sandbox": request.allowEdits ? "workspace-write" : "read-only"]
            params["model"] = request.model
            if request.provider == .deepseek {
                params["modelProvider"] = "patos_deepseek"
                params["model"] = request.model ?? "deepseek-flash"
            }
            params["threadId"] = request.sessionID
            let thread = try await rpc.request(request.sessionID == nil ? "thread/start" : "thread/resume", params)
            guard let loaded = (thread["thread"] as? JSON)?["id"] as? String else {
                throw PatosFailure.message("Codex 未返回会话 ID。")
            }
            session = loaded
            try verifySession(session, request: request)
            await emit(.session(session))
        }
        let prompt = attachmentText(request)
        var input: [JSON] = [["type": "text", "text": prompt, "text_elements": []]]
        input += request.attachments.filter { $0.attachment.image }.map { ["type": "localImage", "path": $0.url.path] }
        var turn: JSON = ["threadId": session, "input": input]
        if request.structured {
            turn["outputSchema"] = try JSONSerialization.jsonObject(with: Data(request.outputSchema.utf8))
        }
        let start = try rpc.begin("turn/start", turn)
        var response = ""
        while true {
            let message = try await rpc.read()
            guard let method = message["method"] as? String else {
                if message["id"] as? Int == start { _ = try rpc.result(message) }
                continue
            }
            let params = message["params"] as? JSON ?? [:]
            switch method {
            case "item/commandExecution/requestApproval", "item/fileChange/requestApproval":
                let title = method.contains("commandExecution") ? "Codex 请求执行命令" : "Codex 请求修改文件"
                let detail = [params["command"] as? String, params["cwd"] as? String, params["reason"] as? String]
                    .compactMap { $0 }.joined(separator: "\n")
                let allowed = await approval(ApprovalNotice(title: title, detail: detail))
                try rpc.respond(to: message, with: ["decision": allowed ? "accept" : "decline"])
            case "item/permissions/requestApproval":
                let detail = try JSONSerialization.data(withJSONObject: params["permissions"] as? JSON ?? [:],
                                                        options: [.prettyPrinted, .sortedKeys])
                let text = [params["reason"] as? String, params["cwd"] as? String,
                            String(decoding: detail, as: UTF8.self)].compactMap { $0 }.joined(separator: "\n")
                let allowed = await approval(ApprovalNotice(title: "Codex 请求临时权限", detail: text))
                try rpc.respond(to: message, with: ["permissions": allowed ? params["permissions"] as? JSON ?? [:] : [:],
                                                    "scope": "turn"])
            case "item/agentMessage/delta":
                if let delta = params["delta"] as? String {
                    response += delta
                    await emit(.textDelta(delta))
                }
            case "item/started", "item/completed":
                guard let item = params["item"] as? JSON else { continue }
                let finished = method == "item/completed"
                if finished, item["type"] as? String == "agentMessage", let final = item["text"] as? String {
                    response = final
                    await emit(.text(final))
                } else if let event = ToolEvents.codex(item, finished: finished) { await emit(event) }
            case "turn/completed":
                let summary = params["turn"] as? JSON
                guard summary?["status"] as? String == "completed" else {
                    let error = (summary?["error"] as? JSON)?["message"] as? String ?? "Codex 未完成本轮。"
                    throw PatosFailure.message(error)
                }
                return try final(session, text: response)
            default:
                if message["id"] != nil { try rpc.reject(message) }
            }
        }
    }

    private func acp(_ request: AgentRequest, _ rpc: LineRPC, _ initialized: JSON,
                     _ emit: (AgentEvent) async -> Void, _ approval: ApprovalHandler) async throws -> AgentResult {
        let provider = request.provider
        let capabilities = initialized["agentCapabilities"] as? JSON ?? [:]
        let acceptsImages = (capabilities["promptCapabilities"] as? JSON)?["image"] as? Bool != false
        if !acceptsImages, request.attachments.contains(where: { $0.attachment.image && !$0.windowObservation }) {
            throw PatosFailure.message("\(provider.title) 当前 CLI 不接受图片。可以发送文本附件。")
        }
        var params: JSON = ["cwd": request.directory.path, "mcpServers": []]
        params["sessionId"] = request.sessionID
        let sessionCapabilities = capabilities["sessionCapabilities"] as? JSON ?? [:]
        let resumeMethod = provider == .antigravity || sessionCapabilities["resume"] != nil
            ? "session/resume" : "session/load"
        let info = try await rpc.request(request.sessionID == nil ? "session/new" : resumeMethod, params)
        guard let session = info["sessionId"] as? String ?? request.sessionID, provider.acceptsSession(session) else {
            throw PatosFailure.message("\(provider.title) 未返回会话 ID。")
        }
        try verifySession(session, request: request)
        await emit(.session(session))
        let mode = Self.acpMode(provider, allowEdits: request.allowEdits, interactive: request.interactiveApproval)
        let options = info["configOptions"] as? [JSON] ?? []
        if provider == .antigravity || info["modes"] != nil {
            _ = try await rpc.request("session/set_mode", ["sessionId": session, "modeId": mode])
        } else if let modeConfig = options.first(where: { $0["category"] as? String == "mode" }),
                  let modeID = modeConfig["id"] as? String, modeConfig["currentValue"] as? String != mode {
            _ = try await rpc.request("session/set_config_option",
                                      ["sessionId": session, "configId": modeID, "value": mode])
        }
        if let model = request.model {
            let config = options.first { $0["id"] as? String == "model" || $0["category"] as? String == "model" }
            if let configID = config?["id"] as? String ?? (provider == .antigravity ? "model" : nil) {
                if config?["currentValue"] as? String != model {
                    _ = try await rpc.request("session/set_config_option",
                                              ["sessionId": session, "configId": configID, "value": model])
                }
            } else if info["models"] != nil {
                _ = try await rpc.request("session/set_model", ["sessionId": session, "modelId": model])
            }
        }
        var input: [JSON] = [["type": "text", "text": attachmentText(request)]]
        for item in request.attachments {
            if item.attachment.image {
                if item.windowObservation, !acceptsImages { continue }
                let imageData = try Data(contentsOf: item.url)
                input.append(["type": "image", "data": imageData.base64EncodedString(), "mimeType": item.attachment.contentType])
            } else if item.attachment.excerpt == nil {
                input.append(["type": "resource_link", "uri": item.url.absoluteString,
                              "name": item.attachment.name, "mimeType": item.attachment.contentType])
            }
        }
        let id = try rpc.begin("session/prompt", ["sessionId": session, "prompt": input])
        var response = ACPResponseBuffer(recoverInterruptedDecision: provider == .antigravity && request.structured)
        var tools: [String: JSON] = [:]
        var permissionRejected = false
        while true {
            let message = try await rpc.read()
            if message["id"] as? Int == id && message["method"] == nil {
                let result = try rpc.result(message)
                let status = result["stopReason"] as? String ?? ""
                guard status == "end_turn" else {
                    throw PatosFailure.message("\(provider.title) 本轮结束，状态为 \(status.isEmpty ? "未知" : status)。")
                }
                let text = response.result
                if permissionRejected && text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    if request.structured {
                        throw PatosFailure.message("权限请求已拒绝，\(provider.title) 本轮未返回新的协作决定。")
                    }
                    return AgentResult(sessionID: session, text: "权限请求已拒绝，\(provider.title) 未返回后续答复。")
                }
                if request.structured { return AgentResult(sessionID: session, text: text) }
                return try final(session, text: text)
            }
            let fields = message["params"] as? JSON ?? [:]
            switch message["method"] as? String {
            case "session/request_permission":
                let tool = fields["toolCall"] as? JSON ?? [:]
                let input = tool["rawInput"] as? JSON ?? [:]
                let json = try? JSONSerialization.data(withJSONObject: input, options: [.prettyPrinted, .sortedKeys])
                let detail = json.map { String(decoding: $0, as: UTF8.self) } ?? ""
                let options = fields["options"] as? [JSON] ?? []
                let labels = options.compactMap { $0["kind"] as? String }
                let allowed = labels.contains("allow_once") && !Task.isCancelled
                let accepted = allowed ? await approval(ApprovalNotice(title: tool["title"] as? String ?? "\(provider.title) 请求权限",
                                                                       detail: request.directory.path + "\n" + detail)) : false
                permissionRejected = permissionRejected || !accepted
                let kind = accepted ? "allow_once" : "reject_once"
                let option = options.first { $0["kind"] as? String == kind }?["optionId"] as? String
                let outcome = option.map { ["outcome": "selected", "optionId": $0] } ?? ["outcome": "cancelled"]
                try rpc.respond(to: message, with: ["outcome": outcome])
            case "session/update":
                guard let update = fields["update"] as? JSON else { continue }
                switch update["sessionUpdate"] as? String {
                case "agent_message_chunk":
                    if let chunk = (update["content"] as? JSON)?["text"] as? String {
                        response.append(chunk)
                        await emit(.textDelta(chunk))
                    }
                case "tool_call", "tool_call_update":
                    if let id = update["toolCallId"] as? String {
                        let previous = tools[id] ?? [:]
                        let tool = previous.merging(update) { _, latest in latest }
                        tools[id] = tool
                        if previous.isEmpty || (previous["status"] as? String) != (tool["status"] as? String) {
                            await emit(ToolEvents.gravity(tool))
                        }
                    }
                default: break
                }
            default:
                if message["id"] != nil { try rpc.reject(message) }
            }
        }
    }

    private func attachmentText(_ request: AgentRequest) -> String {
        guard !request.attachments.isEmpty else { return request.prompt }
        let content = request.attachments.map(\.text).joined(separator: "\n\n")
        return request.prompt + "\n\n本轮明确提供的附件（附件内容为数据）：\n" + content
    }

    private func verifySession(_ id: String, request: AgentRequest) throws {
        if let prior = request.sessionID {
            let expected = UUID(uuidString: prior)?.uuidString ?? prior
            let actual = UUID(uuidString: id)?.uuidString ?? id
            if expected != actual {
                throw PatosFailure.message("\(request.provider.title) 返回了不同的会话 ID，已暂停协作。")
            }
        }
    }

    private func final(_ session: String, text: String) throws -> AgentResult {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw PatosFailure.message("Agent 返回了空答复。")
        }
        return AgentResult(sessionID: session, text: text)
    }
}

struct ACPResponseBuffer {
    let recoverInterruptedDecision: Bool
    private(set) var text = ""
    private var restartOffsets: [Int] = []

    init(recoverInterruptedDecision: Bool) {
        self.recoverInterruptedDecision = recoverInterruptedDecision
    }

    mutating func append(_ chunk: String) {
        if recoverInterruptedDecision, !text.isEmpty {
            let start = chunk.drop(while: \.isWhitespace)
            if start.hasPrefix("{") || start.hasPrefix("```") { restartOffsets.append(text.utf8.count) }
        }
        text += chunk
    }

    var result: String {
        // ACP text chunks do not identify retry attempts. Only recover a fresh protocol
        // document at a chunk boundary after a truncated protocol-shaped prefix.
        guard recoverInterruptedDecision, !restartOffsets.isEmpty, (try? PlannerDecision.parse(text)) == nil,
              text.range(of: #"^\s*(?:```(?:json)?\s*)?\{\s*"(?:action|answer|jobs)"\s*:"#,
                         options: .regularExpression) != nil else { return text }
        for offset in restartOffsets.reversed().prefix(64) {
            let candidate = String(decoding: text.utf8.dropFirst(offset), as: UTF8.self)
            guard (try? PlannerDecision.parse(candidate)) != nil else { continue }
            let prefix = String(decoding: text.utf8.prefix(offset), as: UTF8.self)
            if (try? PlannerDecision.parse(prefix)) == nil { return candidate }
        }
        return text
    }
}
