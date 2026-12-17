import Foundation

@main
struct PatosCheck {
    static func main() async {
        do {
            try await checks()
        } catch {
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            exit(EXIT_FAILURE)
        }
    }

    private static func checks() async throws {
        try await local()
        try await checkTaskUpdates()
        if CommandLine.arguments.contains("--live") {
            guard let agy = ProcessInfo.processInfo.environment["PATOS_SMOKE_AGY"],
                  let codex = ProcessInfo.processInfo.environment["PATOS_SMOKE_CODEX"] else {
                throw PatosFailure.message("PATOS_SMOKE_AGY and PATOS_SMOKE_CODEX are required")
            }
            try await live(.codex, .antigravity, paths: [AgentProvider.codex.rawValue: codex,
                                                         AgentProvider.antigravity.rawValue: agy])
            try await live(.antigravity, .codex, paths: [AgentProvider.codex.rawValue: codex,
                                                         AgentProvider.antigravity.rawValue: agy])
        }
        if let index = CommandLine.arguments.firstIndex(of: "--attachment-test"), index + 1 < CommandLine.arguments.count {
            try await attachmentChecks(image: URL(fileURLWithPath: CommandLine.arguments[index + 1]))
        }
        if CommandLine.arguments.contains("--approvals") {
            try await approvalChecks()
        }
    }

    @MainActor
    static func local() async throws {
        let selected = ContextItem(title: "可分发测试片段", text: "SHARE_ONLY_711")
        let secret = ContextItem(title: "仅主 Agent", text: "PRIVATE_764", canDelegate: false)
        let unselected = ContextItem(title: "未选中", text: "UNSELECTED_205")
        let context = [selected, secret, unselected]
        let first = AgentSlot(name: "执行一", provider: .antigravity)
        let second = AgentSlot(name: "执行二", provider: .codex)
        let roster = [first, second]
        var workerCalls = 0
        let direct = try await TurnFlow.run(goal: "简单问题", context: context, workers: roster, limit: 2, plan: { _, _ in
            #"{"action":"answer","answer":"直接回答","jobs":[]}"#
        }, execute: { _, _, _ in
            workerCalls += 1
            return "unexpected"
        })
        try verify(direct == "直接回答" && workerCalls == 0, "direct turn skips worker")

        let oldAppData = try JSONDecoder().decode(AppData.self, from: Data(#"{"projects":[],"executablePaths":{}}"#.utf8))
        let sharedMode = AppData(approvalMode: .automatic, computerControlEnabled: true)
        let restoredMode = try JSONDecoder().decode(AppData.self, from: JSONEncoder().encode(sharedMode))
        try verify(oldAppData.approvalMode == nil && restoredMode.approvalMode == .automatic,
                   "shared approval mode persists and older project files can inherit the configured default")
        try verify(oldAppData.computerControlEnabled == nil && restoredMode.computerControlEnabled == true,
                   "desktop opt-in defaults off in legacy saves and round-trips globally")
        let inheritedSlot = try JSONDecoder().decode(AgentSlot.self, from: Data(#"{"name":"旧 Agent","provider":"codex"}"#.utf8))
        let workspaceCodex = AgentSlot(name: "Codex", provider: .codex)
        try verify(inheritedSlot.permission == .workspace && workspaceCodex.permission == .workspace,
                   "unconfigured and new agents default to workspace editing")
        let readOnlyCodex = AgentSlot(name: "Codex", provider: .codex, permission: .readOnly)
        try verify(workspaceCodex.usesApprovalProtocol && !readOnlyCodex.usesApprovalProtocol,
                   "workspace Codex reports approval requests and read-only Codex keeps its restricted execution")

        try inlineFileLinks()
        var dualMode = AgentSlot(name: "双接入", provider: .codex, models: ["codex": "cli", "codex.api": "api"],
                                 sessions: ["codex": "旧会话"])
        dualMode.connection = .api
        try verify(dualMode.model == "api" && dualMode.session == nil && !dualMode.usesApprovalProtocol,
                   "API agents do not resolve CLI models, sessions or approvals")
        dualMode.connection = .cli
        try verify(dualMode.model == "cli" && dualMode.session == "旧会话", "switching back retains the CLI configuration")

        let desktopDecision = #"{"action":"computer","answer":"click\n20 30","jobs":[]}"#
        var desktopCalls = 0
        let desktopAnswer = try await TurnFlow.run(goal: "点击", context: [], workers: [], limit: 0, plan: { prompt, _ in
            prompt.contains("返回可见状态") ? #"{"action":"answer","answer":"完成","jobs":[]}"# : desktopDecision
        }, computer: { command in
            try verify(command == .click(20, 30), "desktop coordinates are parsed without shell commands")
            desktopCalls += 1
            return DesktopResult(text: "返回可见状态")
        }, execute: { _, _, _ in throw CheckFailure.unexpectedAccess })
        try verify(desktopAnswer == "完成" && desktopCalls == 1, "desktop actions feed the next model decision")

        var projectStatus = PatosProject(name: "协作状态")
        try verify(!projectStatus.hasUnreadCompletion && projectStatus.readingStartID == nil, "empty projects have no reading target or completion indicator")
        projectStatus.messages.append(ChatMessage(.answer, "本轮结果"))
        projectStatus.interruptedRun = true
        try verify(!projectStatus.hasUnreadCompletion, "completion waits for the current turn to finish")
        projectStatus.interruptedRun = false
        try verify(projectStatus.hasUnreadCompletion, "a finished turn with a final answer shows completion")
        let otherProject = projectStatus
        projectStatus.acknowledgeCompletion()
        let reopened = try JSONDecoder().decode(PatosProject.self, from: JSONEncoder().encode(projectStatus))
        try verify(reopened.latestTurnCompleted && !reopened.hasUnreadCompletion && otherProject.hasUnreadCompletion,
                   "viewing a completion persists for that project and leaves its completed header visible")
        projectStatus.messages.append(ChatMessage(.user, "新一轮"))
        try verify(!projectStatus.hasUnreadCompletion, "a new request has no completion indicator")
        projectStatus.messages.append(ChatMessage(.issue, "运行失败"))
        try verify(!projectStatus.hasUnreadCompletion, "an unsuccessful turn does not show completion")
        projectStatus.messages.append(ChatMessage(.user, "重试"))
        projectStatus.messages.append(ChatMessage(.answer, "新结果"))
        try verify(projectStatus.hasUnreadCompletion, "a later successful turn shows a new completion indicator")

        projectStatus.messages.append(ChatMessage(.issue, "完成后的附注"))
        try verify(projectStatus.readingStartID == projectStatus.messages.dropLast().last?.id,
                   "opening a completed turn anchors its last answer")
        projectStatus.messages.append(ChatMessage(.user, "后续请求"))
        projectStatus.messages.append(ChatMessage(.worker, "执行中"))
        try verify(projectStatus.readingStartID == projectStatus.messages.last?.id,
                   "a newer turn without an answer opens at its latest message")

        var repairs = 0
        let repaired = try await TurnFlow.run(goal: "修复格式", context: context, workers: roster, limit: 2, plan: { prompt, _ in
            if repairs == 0 { return #"{"action":"ans"# }
            try verify(prompt.contains("不要重复已执行的操作"), "format recovery requests replay without tools")
            return #"{"action":"answer","answer":"已修复","jobs":[]}"#
        }, onInvalidReply: { repairs += 1 }, execute: { _, _, _ in
            throw CheckFailure.unexpectedAccess
        })
        try verify(repaired == "已修复" && repairs == 1, "one bounded retry recovers an invalid planner response")
        let lineBreakReply = #"{"action":"answer","answer":"第一行 \"引号\""# + "\n\t" + #"第二行","jobs":[]}"#
        let lineBreakDecision = try PlannerDecision.parse(lineBreakReply)
        try verify(lineBreakDecision.answer == "第一行 \"引号\"\n\t第二行" && lineBreakDecision.jobs.isEmpty,
                   "raw string whitespace is recovered without changing quoted text")
        let quotedDecision = try PlannerDecision.parse(#"{"action":"answer","answer":"规则 `STORE_TASK ("3")`","jobs":[]}"#)
        try verify(quotedDecision.answer == #"规则 `STORE_TASK ("3")`"# && quotedDecision.jobs.isEmpty,
                   "unescaped quotes in a direct answer preserve the text")
        let malformedDelegation = #"{"action":"delegate","answer":"","jobs":[{"agent_id":"\#(first.id)","task":"Run "test"","context_ids":[]}]}"#
        try verify((try? PlannerDecision.parse(malformedDelegation)) == nil,
                   "text recovery never promotes malformed delegation JSON")
        try verify((try? PlannerDecision.parse(#"{"action":"answer","answer":"bad\q","jobs":[]}"#)) == nil,
                   "other invalid JSON escapes still fail protocol validation")

        let batch = """
        {"action":"delegate","answer":"","jobs":[
            {"agent_id":"\(first.id)","task":"处理指定片段","context_ids":["\(selected.reference)"]},
            {"agent_id":"\(second.id)","task":"独立核对","context_ids":[]}
        ]}
        """
        var primaryCalls = 0
        var finishedWorkers: [UUID] = []
        let delegated = try await TurnFlow.run(goal: "进行委派", context: context, workers: roster, limit: 2, plan: { prompt, _ in
            primaryCalls += 1
            if primaryCalls == 1 { return batch }
            try verify(finishedWorkers == [second.id, first.id], "planner waits for both workers to finish")
            guard let firstResult = prompt.range(of: "WORKER_ANSWER_1"),
                  let secondResult = prompt.range(of: "WORKER_ANSWER_2") else {
                throw PatosFailure.message("both worker responses must reach the planner")
            }
            try verify(firstResult.lowerBound < secondResult.lowerBound, "responses keep their dispatch order")
            return #"{"action":"answer","answer":"已汇总","jobs":[]}"#
        }, execute: { slot, task, items in
            workerCalls += 1
            let prompt = TurnPolicy.delegation(task: task, selected: items)
            try verify(prompt.contains("SHARE_ONLY_711") == (slot.id == first.id) && !prompt.contains("PRIVATE_764")
                        && !prompt.contains("UNSELECTED_205"), "only explicitly selected context sent")
            if slot.id == first.id {
                try await waitFor("the second worker can finish while the first is waiting") {
                    finishedWorkers == [second.id]
                }
            }
            finishedWorkers.append(slot.id)
            return slot.id == first.id ? "WORKER_ANSWER_1" : "WORKER_ANSWER_2"
        })
        try verify(delegated == "已汇总" && workerCalls == 2 && primaryCalls == 2, "automatic handoff loop")
        try await checkParallelFailureAndCancellation()
        do {
            _ = try await TurnFlow.run(goal: "分派", context: context, workers: roster, limit: 2, plan: { _, _ in
                """
                {"action":"delegate","answer":"","jobs":[
                    {"agent_id":"\(first.id)","task":"正常","context_ids":[]},
                    {"agent_id":"\(second.id)","task":"越权","context_ids":["\(secret.reference)"]}
                ]}
                """
            }, execute: { _, _, _ in
                throw CheckFailure.unexpectedAccess
            })
            throw CheckFailure.unexpectedAccess
        } catch is PatosFailure {
        }
        for bad in [secret.reference, UUID().uuidString] {
            do {
                _ = try TurnPolicy.selected([bad], from: context)
                throw CheckFailure.unexpectedAccess
            } catch is PatosFailure {
                continue
            }
        }
        var traceProject = PatosProject(name: "时间线")
        let oldTurn = ChatMessage(.user, "旧轮")
        let oldStep = ExecutionEntry(agent: "主 Agent", title: "旧步骤", state: .success)
        let nextTurn = ChatMessage(.user, "新轮")
        let newStep = ExecutionEntry(agent: "子 Agent", title: "新步骤", state: .progress, turnID: nextTurn.id)
        traceProject.messages = [oldTurn, nextTurn]
        traceProject.trace = [oldStep, newStep]
        try verify(traceProject.executionByTurn[oldTurn.id]?.first?.id == oldStep.id
                   && traceProject.executionByTurn[nextTurn.id]?.first?.id == newStep.id,
                   "inline steps preserve stable turn IDs and recover legacy history")
        let duplicatePrompt = ChatMessage(.user, nextTurn.text)
        let duplicateStep = ExecutionEntry(agent: "子 Agent", title: "重复提问", state: .success, turnID: duplicatePrompt.id)
        let unlinked = ExecutionEntry(agent: "子 Agent", title: "旧项目未关联记录", state: .warning, turnID: UUID())
        var groupedProject = traceProject
        groupedProject.messages.append(duplicatePrompt)
        groupedProject.trace += [duplicateStep, unlinked]
        let grouped = groupedProject.executionTurnGroups
        try verify(grouped.map(\.id) == [.prompt(duplicatePrompt.id), .prompt(nextTurn.id), .prompt(oldTurn.id), .unlinked],
                   "right timeline keeps repeated prompts distinct in reverse chronological order")
        try verify(grouped[0].title == grouped[1].title && grouped.map { $0.entries.map(\.id) } ==
                   [[duplicateStep.id], [newStep.id], [oldStep.id], [unlinked.id]],
                   "right timeline groups by exact user chat and retains unlinked steps")
        let attachment = ConversationAttachment(id: UUID(), name: "截图.png", fileName: "image.png",
                                                contentType: "image/png", image: true, excerpt: nil)
        traceProject.messages.append(ChatMessage(.user, "图片", attachments: [attachment]))
        let candidates = TurnPolicy.context(project: traceProject)
        try verify(candidates.first { $0.id == attachment.id }?.canDelegate == false,
                   "a pasted image defaults to main agent only")
        var allowedAttachment = attachment
        allowedAttachment.canDelegate = true
        traceProject.messages[2] = ChatMessage(.user, "图片", attachments: [allowedAttachment])
        let allowed = try TurnPolicy.selected([allowedAttachment.id.uuidString], from: TurnPolicy.context(project: traceProject))
        try verify(allowed.first?.conversationAttachment?.id == allowedAttachment.id,
                   "explicitly shared image follows its selected context ID")

        let oldID = UUID()
        let oldBrain = UUID()
        let oldWorker = UUID()
        let old = """
        {"id":"\(oldID)","name":"旧项目","brain":"codex","worker":"codex","workerCanEdit":true,
        "sessions":{"brain.codex":"\(oldBrain)","worker.codex":"\(oldWorker)"},
        "messages":[{"id":"\(UUID())","kind":"answer","provider":"codex","text":"旧答复","contextTitles":[],"date":1}]}
        """
        let workspace = try JSONDecoder().decode(PatosProject.self, from: Data(old.utf8))
        let reloaded = try JSONDecoder().decode(PatosProject.self, from: JSONEncoder().encode(workspace))
        try verify(reloaded.primary.session == oldBrain.uuidString && reloaded.workers.first?.session == oldWorker.uuidString
                   && reloaded.workers.first?.permission == .workspace && reloaded.primary.id == workspace.primary.id
                   && reloaded.messages.first?.text == "旧答复", "legacy migration preserves chats and session IDs")
        guard let oldAnswer = reloaded.messages.first else { throw CheckFailure.unexpectedAccess }
        try verify(oldAnswer.senderID == reloaded.primary.id && reloaded.sender(of: oldAnswer)?.appearance.preset == .prism,
                   "legacy final answer resolves to the planner avatar")
        var avatars = reloaded
        let worker = avatars.workers[0]
        let received = ChatMessage(.worker, "测试", provider: worker.provider, senderID: worker.id)
        avatars.messages.append(received)
        avatars.primary.appearance?.tint = .teal
        avatars.workers[0].appearance = AgentAppearance(preset: .moon, tint: .rose)
        try verify(avatars.sender(of: oldAnswer)?.appearance.tint == .teal &&
                   avatars.sender(of: received)?.appearance.preset == .moon, "chat picks up configured speaker appearance")
        avatars.applyRoster(primary: avatars.primary, workers: [])
        let savedAvatars = try JSONDecoder().decode(PatosProject.self, from: JSONEncoder().encode(avatars))
        try verify(savedAvatars.sender(of: received)?.appearance.tint == .rose,
                   "messages retain avatar after removing a worker")

        try verify(AgentProtocolDriver.gravityModel(from: "gemini-4-neon-high\tGemini 4 Neon")?.id == "gemini-4-neon-high"
                   && AgentProtocolDriver.gravityModel(from: "claude-sonnet-low    Claude Sonnet (Low)")?.name == "Claude Sonnet (Low)"
                   && AgentProtocolDriver.gravityModel(from: "Fetching available models...") == nil,
                   "Antigravity catalog handles tabs and aligned output")
        let cacheDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("Patos-model-test-\(UUID())")
        defer { try? FileManager.default.removeItem(at: cacheDirectory) }
        let runtime = LocalRuntime(overrides: ["antigravity": "/bin/sh"], dataDirectory: cacheDirectory)
        let option = ModelOption(id: "test-model", name: "Test Model")
        CachedModelCatalog.write([option], for: .antigravity, runtime: runtime)
        CachedModelCatalog.write([], for: .antigravity, runtime: runtime)
        try verify(CachedModelCatalog.read(.antigravity, runtime: runtime)?.options.first?.id == option.id,
                   "empty refresh keeps the last usable catalog")
        let alternate = LocalRuntime(overrides: ["antigravity": "/bin/cat"], dataDirectory: cacheDirectory)
        try verify(CachedModelCatalog.read(.antigravity, runtime: alternate) == nil, "a changed CLI path invalidates its model cache")
        let missing = LocalRuntime(overrides: ["antigravity": "/not-a-real-patos-cli"], dataDirectory: cacheDirectory)
        let offline = AgentSlot(name: "离线检查", provider: .antigravity)
        let disconnected = await ConnectivityProbe(runtime: missing).checkQuick([offline], provider: .antigravity)
        if case .failed? = disconnected[offline.id] {} else { throw CheckFailure.unexpectedAccess }
        let catalog = QuickConnectivityReport(models: [option], limitation: nil)
        try verify(catalog.status(for: nil, elapsed: 120) == .connected(.quick, 120)
                   && catalog.status(for: "Test Model", elapsed: 120) == .connected(.quick, 120),
                   "quick probe accepts default and registered models")
        if case .needsReply = catalog.status(for: "custom-id", elapsed: 120) {} else {
            throw CheckFailure.unexpectedAccess
        }
        let limited = QuickConnectivityReport(models: [option], limitation: "仅检查了本地 CLI")
        if case .needsReply = limited.status(for: option.id, elapsed: 120) {} else {
            throw CheckFailure.unexpectedAccess
        }

        let a = AgentSlot(name: "A", provider: .codex, permission: .readOnly, models: ["codex": "model-a"])
        let duplicate = AgentSlot(name: "副本 A", provider: .codex, permission: .readOnly, models: ["codex": "model-a"])
        let b = AgentSlot(name: "B", provider: .codex, permission: .readOnly, models: ["codex": "model-b"])
        let editA = AgentSlot(name: "可编辑 A", provider: .codex, permission: .workspace, models: ["codex": "model-a"])
        let otherA = AgentSlot(name: "其他提供方 A", provider: .antigravity, models: ["antigravity": "model-a"])
        let configured = [a, duplicate, b, editA, otherA]
        try verify(ConnectivityProbe.batches(configured, mode: .reply).map { $0.map(\.id) } ==
                   [[a.id, duplicate.id], [b.id], [editA.id], [otherA.id]],
                   "reply tests every distinct provider, model and permission")
        try verify(ConnectivityProbe.batches(configured, mode: .quick).map(\.count) == [4, 1],
                   "quick diagnostics queries each provider once")

        try verify(AgentProvider.claude.executable == "claude" && AgentProvider.workbuddy.executable == "codebuddy"
                   && AgentProvider.qwen.executable == "qwen" && AgentProvider.deepseek.usesCodexProtocol,
                   "new providers use their documented CLI entry points")
        try verify(!AgentProvider.claude.supportedPermissions.contains(.ask)
                   && AgentProvider.workbuddy.supportedPermissions.contains(.ask),
                   "provider UI only offers available approval modes")
        try verify(AgentProvider.workbuddy.acceptsSession("conversation_1963")
                   && !AgentProvider.workbuddy.acceptsSession("../example"),
                   "non-UUID ACP identifiers stay scoped to their provider")
        let acpCatalog = AgentProtocolDriver.acpModelOptions(["configOptions": [
            ["id": "models", "category": "model", "options": [
                ["name": "Group", "options": [["value": "model-test", "name": "Model Test"]]]
            ]]
        ]])
        try verify(acpCatalog.first?.id == "model-test", "ACP model picker reads grouped provider catalogs")
        try verify(AgentProtocolDriver.acpMode(.qwen, allowEdits: true, interactive: true) == "auto-edit" &&
                   AgentProtocolDriver.acpMode(.workbuddy, allowEdits: true, interactive: true) == "acceptEdits",
                   "each ACP vendor receives its native editing mode")
        var qwenEnvironment: [String: String] = [:]
        ProviderAPIKey(value: "synthetic", region: .international).apply(to: &qwenEnvironment, for: .qwen)
        try verify(qwenEnvironment["OPENAI_BASE_URL"] == "https://maas.qwencloudapi.com/compatible-mode/v1" &&
                   qwenEnvironment["OPENAI_API_KEY"] == "synthetic", "Qwen credentials use the selected official region")
        var buddyEnvironment = ["CODEBUDDY_AUTH_TOKEN": "previous"]
        ProviderAPIKey(value: "synthetic", region: .china).apply(to: &buddyEnvironment, for: .workbuddy)
        try verify(buddyEnvironment["CODEBUDDY_INTERNET_ENVIRONMENT"] == "internal" &&
                   buddyEnvironment["CODEBUDDY_AUTH_TOKEN"] == nil, "WorkBuddy uses the selected API key in place of a token")
        var claudeEvents = AgentStreamDecoder(provider: .claude)
        _ = claudeEvents.consume(#"{"type":"system","subtype":"init","session_id":"550e8400-e29b-41d4-a716-446655440000"}"#)
        _ = claudeEvents.consume(#"{"type":"result","subtype":"success","is_error":false,"result":"","structured_output":{"action":"answer","answer":"verified","jobs":[]}}"#)
        try verify(claudeEvents.completed && claudeEvents.response.contains("verified"), "Claude structured response event")

        var codexEvents = AgentStreamDecoder(provider: .codex)
        _ = codexEvents.consume(#"{"type":"thread.started","thread_id":"550e8400-e29b-41d4-a716-446655440000"}"#)
        _ = codexEvents.consume(#"{"type":"item.completed","item":{"type":"agent_message","text":"answer"}}"#)
        _ = codexEvents.consume(#"{"type":"turn.completed"}"#)
        try verify(codexEvents.completed && codexEvents.response == "answer" && codexEvents.sessionID != nil,
                   "Codex real JSONL event shape")

        var gravityEvents = AgentStreamDecoder(provider: .antigravity)
        _ = gravityEvents.consume(#"{"event":"step_update","step_update":{"step_type":"agent_response","text_delta":"draft"}}"#)
        _ = gravityEvents.consume(#"{"event":"result","result":{"conversation_id":"550e8400-e29b-41d4-a716-446655440000","status":"SUCCESS","response":"final"}}"#)
        try verify(gravityEvents.completed && gravityEvents.response == "final" && gravityEvents.sessionID != nil,
                   "Antigravity final result replaces the draft")

        func jsonLine(_ value: [String: Any]) throws -> String {
            String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self)
        }
        func gravityStep(_ index: Int, _ state: String, _ delta: String? = nil) throws -> String {
            var step: [String: Any] = ["step_type": "agent_response", "step_index": index, "state": state]
            if let delta { step["text_delta"] = delta }
            return try jsonLine(["event": "step_update", "step_update": step])
        }
        func gravityResult(_ response: String) throws -> String {
            try jsonLine(["event": "result", "result": ["status": "SUCCESS", "response": response]])
        }
        let interrupted = #"{"action":"delegate","answer":"","jobs":[{"agent_id":"F63AECFE-"#
        let complete = #"{"action":"answer","answer":"recovered","jobs":[]}"#
        var retriedGravity = AgentStreamDecoder(provider: .antigravity, expectsPlannerDecision: true)
        _ = retriedGravity.consume(try gravityStep(3, "ACTIVE", interrupted))
        _ = retriedGravity.consume(try gravityStep(5, "ACTIVE", String(complete.prefix(22))))
        _ = retriedGravity.consume(try gravityStep(5, "ACTIVE", String(complete.dropFirst(22))))
        _ = retriedGravity.consume(try gravityStep(5, "DONE"))
        _ = retriedGravity.consume(try gravityResult(interrupted + complete))
        try verify(retriedGravity.completed && retriedGravity.response == complete,
                   "Antigravity replays only the completed retry step when the terminal text is mixed")

        var unfinishedGravity = AgentStreamDecoder(provider: .antigravity, expectsPlannerDecision: true)
        _ = unfinishedGravity.consume(try gravityStep(3, "DONE", complete))
        _ = unfinishedGravity.consume(try gravityStep(5, "ACTIVE", interrupted))
        _ = unfinishedGravity.consume(try gravityResult(interrupted))
        try verify((try? PlannerDecision.parse(unfinishedGravity.response)) == nil,
                   "Antigravity never falls back to an older decision when its final step is incomplete")

        var acp = ACPResponseBuffer(recoverInterruptedDecision: true)
        acp.append(interrupted)
        acp.append(String(complete.prefix(19)))
        acp.append(String(complete.dropFirst(19)))
        try verify(acp.result == complete, "Antigravity ACP recovers a full decision after a truncated attempt")
        var prose = ACPResponseBuffer(recoverInterruptedDecision: true)
        prose.append("A protocol example follows.\n")
        prose.append(complete)
        try verify((try? PlannerDecision.parse(prose.result)) == nil,
                   "Antigravity ACP does not promote prose examples into decisions")
        var ambiguous = ACPResponseBuffer(recoverInterruptedDecision: true)
        ambiguous.append(complete)
        ambiguous.append(complete)
        try verify((try? PlannerDecision.parse(ambiguous.result)) == nil,
                   "Antigravity ACP does not pick an arbitrary decision from two complete replies")
        print("通过：多子 Agent、上下文隔离、会话迁移、发件人头像、模型缓存、断线反馈和 CLI 事件解析")
    }

    @MainActor
    private static func checkTaskUpdates() async throws {
        let entries = (0..<400).map { ExecutionEntry(agent: "A", title: String($0), state: .progress) }
        let latest = ExecutionPage.range(entries, anchor: nil)
        try verify(latest.count <= 16 && latest.upperBound == 400, "long trace has a bounded live page")
        var seen = Set(entries[latest].map(\.id))
        var page = latest
        while page.lowerBound > 0 {
            let anchor = entries[max(0, page.lowerBound - ExecutionPage.size)].id
            page = ExecutionPage.range(entries, anchor: anchor)
            seen.formUnion(entries[page].map(\.id))
        }
        try verify(seen.count == entries.count, "all historical steps can be reached")
        let anchor = entries[120].id
        let shifted = Array(entries.dropFirst(30))
        try verify(shifted[ExecutionPage.range(shifted, anchor: anchor)].first?.id == anchor &&
                   ExecutionPage.range(shifted, anchor: entries[0].id).lowerBound == 0, "reading anchor survives a sliding trace")

        var batches = Array(repeating: [AgentUpdateBuffer.Batch](), count: 3)
        let buffers = (0..<3).map { i in
            AgentUpdateBuffer(worker: true, agent: String(i), turn: UUID(), newSession: true,
                             interval: .seconds(60)) { batches[i].append($0) }
        }
        await withTaskGroup(of: Void.self) { group in
            for (i, buffer) in buffers.enumerated() {
                group.addTask {
                    buffer.accept(.session("session-\(i)"))
                    for n in 0..<6_000 {
                        buffer.accept(.textDelta("鸭"))
                        if n % 10 == 0 { buffer.accept(.operation(String(n), nil, .progress)) }
                    }
                }
            }
        }
        for (i, buffer) in buffers.enumerated() {
            try verify(batches[i].isEmpty, "producer finishes without waiting for UI delivery")
            buffer.deliver(finish: true)
            buffer.accept(.text("late")); buffer.deliver()
            let batch = batches[i].first
            try verify(batches[i].count == 1 && batch?.session == "session-\(i)" &&
                batch?.entries.map(\.title) == (200..<600).map { String($0 * 10) } &&
                batch?.text == String(repeating: "鸭", count: 3_500),
                "bounded FIFO, retained session, complete preview and no late events")
        }
        var timed = [AgentUpdateBuffer.Batch]()
        let timedBuffer = AgentUpdateBuffer(worker: true, agent: "A", turn: nil, newSession: true) { timed.append($0) }
        timedBuffer.accept(.textDelta("先")); timedBuffer.accept(.textDelta("后"))
        for _ in 0..<100 where timed.isEmpty { try await Task.sleep(nanoseconds: 20_000_000) }
        try verify(timed.first?.text == "先后", "trailing live preview arrives even if the producer goes quiet")
        timedBuffer.accept(.text("替换")); timedBuffer.flushBeforeApproval()
        timedBuffer.accept(.textDelta("！")); timedBuffer.deliver(finish: true)
        try verify(timed.map(\.text) == ["先后","替换","替换！"], "replacement, approval boundary and final delta")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("patos-frame-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let long = String(repeating: "中🦆", count: 200_000)
        try Data(("\n" + long + "\n尾").utf8).write(to: dir)
        var lines = [String]()
        ProcessLines.read(try FileHandle(forReadingFrom: dir)) { lines.append($0) }
        try verify(lines == ["", long, "尾"], "large split UTF-8 frame, empty line and unterminated tail")
        print("性能回归通过：历史翻页、三个并发事件源、滞后预览、终态刷新和长协议行")
    }

    private static func inlineFileLinks() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("patos-links-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appendingPathComponent("初稿/report (1).txt")
        let second = root.appendingPathComponent("终稿/report (1).txt")
        let missing = root.appendingPathComponent("失效/report (1).txt")
        for (index, file) in [first, second].enumerated() {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(String(index).utf8).write(to: file)
        }

        let name = first.lastPathComponent
        let message = ChatMessage(.answer, """
        **第一份** [\(name)](file://\(first.path)#L3)，接着 [\(name)](<\(second.absoluteString)>)。
        再查 `\(first.path)`，缺失 [\(name)](\(missing.path))。
        """)
        let body = message.attributedText
        let expectedText = "第一份 \(name)，接着 \(name)。 再查 \(name)，缺失 \(name)。"
        let targets = body.runs[\.link].compactMap { $0.0 }
        try verify(String(body.characters) == expectedText && targets == [first, second, first, missing],
                   "inline filenames retain sentence order, duplicate occurrences and independent full paths")
        let contents = try targets.prefix(3).map { try String(contentsOf: $0, encoding: .utf8) }
        try verify(contents == ["0", "1", "0"] && !MessageLocalFile.isRegularFile(targets[3]),
                   "same-name links address their own file, and a missing reference keeps its target")
        let web = URL(string: "https://example.org/doc")!
        let mixed = ChatMessage(.answer, "示例 `[报告](file:///some/file.txt)` 与 [网页](\(web.absoluteString))").attributedText
        try verify(mixed.runs.compactMap(\.link) == [web] && String(mixed.characters).contains("[报告](file:///some/file.txt)")
                   && body.runs.first?.inlinePresentationIntent?.contains(.stronglyEmphasized) == true,
                   "surrounding Markdown formatting, code examples and web links survive")
        let blocks = ChatMessage(.answer, """
        # 标题
        > **重要**

        1. 第一步
        2. 第二步

        | 文件 | 数量 |
        | :--- | ---: |
        | [\(name)](\(second.absoluteString)) | 2 |

        ~~~swift
        [示例](file:///tmp/a b.txt)
        ~~~
        """).attributedText
        let kinds = blocks.runs.flatMap { $0.presentationIntent?.components.map(\.kind) ?? [] }
        try verify(kinds.contains(.header(level: 1)) && kinds.contains(.blockQuote) && kinds.contains(.orderedList)
            && kinds.contains(.tableCell(columnIndex: 1)) && kinds.contains(.codeBlock(languageHint: "swift"))
            && blocks.runs.compactMap(\.link) == [second] && String(blocks.characters).contains("[示例](file:///tmp/a b.txt)"),
                   "Markdown blocks and table links render while code samples remain literal")
        for tail in ["```swift\nlet x = ", "[报告](file:///tmp/未完", "**粗体未完"] {
            let fragment = ChatMessage(.answer, "# 标题\n\n" + tail).attributedText
            try verify(String(fragment.characters).hasSuffix(tail), "unfinished Markdown keeps the incoming text")
        }
    }

    private enum CheckFailure: Error { case unexpectedAccess }

    private static func verify(_ condition: @autoclosure () -> Bool, _ label: String) throws {
        if !condition() { throw PatosFailure.message("验证失败：\(label)") }
    }

    @MainActor
    private static func waitFor(_ label: String, until condition: () -> Bool) async throws {
        for _ in 0..<300 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        try verify(condition(), label)
    }

    @MainActor
    private static func checkParallelFailureAndCancellation() async throws {
        let workers = (1...5).map { AgentSlot(name: "Worker \($0)", provider: .codex) }
        let jobs = workers.map { ["agent_id": $0.id.uuidString, "task": "检查", "context_ids": []] as [String: Any] }
        let decision = try JSONSerialization.data(withJSONObject: ["action": "delegate", "answer": "", "jobs": jobs])
        let batch = String(decoding: decision, as: UTF8.self)
        var plans = 0
        let result = try await TurnFlow.run(goal: "汇总长回复", context: [], workers: workers, limit: workers.count,
                                           plan: { prompt, _ in
            plans += 1
            if plans == 1 { return batch }
            for worker in workers.dropFirst() {
                try verify(prompt.contains("RESULT_\(worker.name)"), "the planner receives a result from \(worker.name)")
            }
            try verify(prompt.contains("执行受阻：EXPECTED_FAILURE"), "a worker error is returned to the planner")
            return #"{"action":"answer","answer":"全部回传","jobs":[]}"#
        }, execute: { slot, _, _ in
            if slot.id == workers[0].id { throw PatosFailure.message("EXPECTED_FAILURE") }
            return "RESULT_\(slot.name) " + String(repeating: "长", count: 3_800)
        })
        try verify(result == "全部回传" && plans == 2, "a failed worker does not interrupt other workers")

        var started = Set<UUID>()
        var cancelled = Set<UUID>()
        plans = 0
        let turn = Task {
            try await TurnFlow.run(goal: "停止协作", context: [], workers: workers, limit: workers.count,
                                   plan: { _, _ in
                plans += 1
                return batch
            }, execute: { slot, _, _ in
                started.insert(slot.id)
                do {
                    try await Task.sleep(for: .seconds(5))
                    return "不应返回"
                } catch is CancellationError {
                    cancelled.insert(slot.id)
                    throw CancellationError()
                }
            })
        }
        defer { turn.cancel() }
        try await waitFor("all workers have started") { started.count == workers.count }
        turn.cancel()
        do {
            _ = try await turn.value
            throw CheckFailure.unexpectedAccess
        } catch is CancellationError {
            try verify(cancelled == started && plans == 1, "stopping a turn cancels all workers without replanning")
        }
    }

    @MainActor
    private static func live(_ brain: AgentProvider, _ worker: AgentProvider, paths: [String: String]) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("patos-self-test-\(UUID().uuidString)")
        let plannerDirectory = root.appendingPathComponent("planner")
        let workerDirectory = root.appendingPathComponent("executor")
        for directory in [plannerDirectory, workerDirectory] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: root) }
        let driver = CLIAgentExecutor(runtime: LocalRuntime(overrides: paths, dataDirectory: root))
        let executor = AgentSlot(name: "测试子 Agent", provider: worker)
        let piece = ContextItem(title: "测试上下文", text: "PATOS_ITEM_4582")
        let secret = ContextItem(title: "仅主 Agent", text: "PATOS_NEVER_DIVULGE_9057", canDelegate: false)
        let goal = """
        这是无业务数据的接口验证。第一轮请委派子 Agent，context_ids 仅包含 \(piece.reference)。
        给子 Agent 的 task 请写：读取分发的测试上下文，逐字返回其中的测试编号。无需工具。
        收到结果后用 answer 原样返回这个编号。
        """
        var primarySession: String?
        var workerSession: String?
        let final = try await TurnFlow.run(goal: goal, context: [piece, secret], workers: [executor], limit: 1, plan: { prompt, _ in
            let request = AgentRequest(provider: brain, role: .brain, sessionID: primarySession,
                                       prompt: prompt, directory: plannerDirectory, allowEdits: false, structured: true)
            let response = try await driver.send(request) { _ in }
            primarySession = response.sessionID
            return response.text
        }, execute: { _, task, items in
            try verify(items.map(\.id) == [piece.id], "live planner selected only the expected context")
            let prompt = TurnPolicy.delegation(task: task, selected: items)
            try verify(!prompt.contains(secret.text), "live worker payload excludes private context")
            let request = AgentRequest(provider: worker, role: .worker, sessionID: nil,
                                       prompt: prompt, directory: workerDirectory, allowEdits: false, structured: false)
            let response = try await driver.send(request) { _ in }
            workerSession = response.sessionID
            try verify(response.text.contains(piece.text), "live worker read the delegated data")
            return response.text
        })
        try verify(final.contains(piece.text) && workerSession != nil && primarySession != nil
                   && workerSession != primarySession, "live handoff and native session isolation")
        print("实机通过：\(brain.title) 规划 → \(worker.title) 执行 → \(brain.title) 汇总；子 Agent 只收到指定片段")
    }
    private static func attachmentChecks(image: URL) async throws {
        let env = ProcessInfo.processInfo.environment
        let paths = [AgentProvider.codex.rawValue: env["PATOS_SMOKE_CODEX"],
                     AgentProvider.antigravity.rawValue: env["PATOS_SMOKE_AGY"]].compactMapValues { $0 }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Patos-attachment-smoke-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let imageItem = ConversationAttachment(id: UUID(), name: "验收截图.png", fileName: "test.png",
                                              contentType: "image/png", image: true, excerpt: nil)
        try DraftAttachment(attachment: imageItem, bytes: Data(contentsOf: image)).save(in: root)
        let text = "ATTACHMENT-SMOKE-281"
        let fileItem = ConversationAttachment(id: UUID(), name: "验收文件.txt", fileName: "test.txt",
                                              contentType: "text/plain", image: false, excerpt: text)
        try DraftAttachment(attachment: fileItem, bytes: Data(text.utf8)).save(in: root)
        let attachments = [imageItem, fileItem].map { AttachmentInput(attachment: $0, url: $0.fileURL(in: root)) }
        let driver = AgentProtocolDriver(runtime: LocalRuntime(overrides: paths, dataDirectory: root))
        var failures: [String] = []
        for provider in [AgentProvider.codex, .antigravity] {
            do {
                let prompt = """
                Read the image and file attachments. The screenshot contains two large capital letters followed by four
                digits. Use those six characters exactly, and include the exact token in the text file. Do not use tools.
                Return this JSON object with both tokens in the answer: {"action":"answer","answer":"...","jobs":[]}
                """
                let result = try await withAgentTimeout(seconds: 60) {
                    try await driver.send(AgentRequest(provider: provider, role: .brain, sessionID: nil, prompt: prompt,
                                                       directory: root, allowEdits: false, structured: true,
                                                       attachments: attachments, interactiveApproval: false),
                                          onEvent: { _ in }, approval: { _ in false })
                }
                let decision = try PlannerDecision.parse(result.text)
                try verify(decision.answer.contains("ZQ4816") && decision.answer.contains(text),
                           "\(provider.title) returned both attachment tokens")
                print("附件实机通过：\(provider.title) 读出了截图和文本文件中的两个校验码")
            } catch {
                failures.append("\(provider.title) 附件验证：\(error.localizedDescription)")
            }
        }
        if !failures.isEmpty { throw PatosFailure.message(failures.joined(separator: "\n")) }
    }

    private static func approvalChecks() async throws {
        let paths = [AgentProvider.codex.rawValue: ProcessInfo.processInfo.environment["PATOS_SMOKE_CODEX"],
                     AgentProvider.antigravity.rawValue: ProcessInfo.processInfo.environment["PATOS_SMOKE_AGY"]]
            .compactMapValues { $0 }
        var failures: [String] = []
        for provider in [AgentProvider.codex, .antigravity] {
            do {
                try await approvalCheck(provider, paths: paths)
            } catch {
                let detail = "审批检查失败（\(provider.title)）：\(error.localizedDescription)"
                print(detail)
                failures.append(detail)
            }
        }
        if !failures.isEmpty { throw PatosFailure.message(failures.joined(separator: "\n")) }
    }

    private static func approvalCheck(_ provider: AgentProvider, paths: [String: String]) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("patos-approval-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let driver = AgentProtocolDriver(runtime: LocalRuntime(overrides: paths, dataDirectory: root))
        let models = try await driver.models(provider)
        try verify(!models.isEmpty, "real \(provider.title) model catalog")
        let model = models.first?.id
        let request = AgentRequest(provider: provider, role: .worker, sessionID: nil,
            prompt: """
            Use your terminal tool to execute /bin/sh -c 'printf test > patos-approval-marker' in this temporary directory.
            Request approval before running, and report DENIED if the user refuses.
            """,
            directory: root, allowEdits: false, structured: false, model: provider == .codex ? model : nil)
        let received = ApprovalProbe()
        let result = try await driver.send(request, onEvent: { event in
            if case .operation(let label, _, let state) = event { print("事件 \(label) \(state.rawValue)") }
        }, approval: { notice in
            print("收到真实审批 \(provider.title) \(notice.title)")
            await received.mark()
            return false
        })
        let called = await received.called
        try verify(called && !FileManager.default.fileExists(atPath: root.appendingPathComponent("patos-approval-marker").path),
                   "\(provider.title) permission round trip")
        print("实机通过：\(provider.title) 默认配置的审批通道，收到请求，拒绝后未写入；回传 \(result.text.prefix(60))")
    }

    private actor ApprovalProbe {
        var called = false
        func mark() { called = true }
    }

}
