import Combine
import Foundation

struct RoleActivity: Equatable {
    var label = "待命"
    var text = ""
    var running = false
}

/// Text-only previews have no effect on the composer, sidebar, or project settings.
@MainActor final class LiveActivities: ObservableObject {
    @Published var roles: [UUID: RoleActivity] = [:]
}

enum RelayHealth: Equatable {
    case checking, available, offline
    var text: String {
        switch self {
        case .checking: return "检查中"
        case .available: return "中继在线"
        case .offline: return "中继离线"
        }
    }
}

@MainActor
final class PatosStore: ObservableObject {
    private struct ApprovalRequest {
        let notice: ApprovalNotice
        let response: CheckedContinuation<Bool, Never>
    }

    @Published private(set) var data = AppData()
    let live = LiveActivities()
    private var activity: [UUID: RoleActivity] {
        get { live.roles }
        set { live.roles = newValue }
    }
    @Published private(set) var isRunning = false
    @Published private(set) var activeTurnID: UUID?
    @Published private(set) var relayHealth: RelayHealth = .checking
    @Published private(set) var relayProblem: String?
    @Published private(set) var relayGroups: [RelayGroupSummary] = []
    @Published private(set) var relayGroup: RelayPair?
    private var relayReadID = UUID()
    @Published private(set) var relayGroupStarting = false
    @Published private(set) var relayGroupError: String?
    @Published private(set) var pendingApproval: ApprovalNotice?
    @Published private(set) var connectivity: [UUID: AgentConnectivity] = [:]
    @Published private(set) var isCheckingConnectivity = false
    @Published var issue: String?

    let dataDirectory: URL
    private let file: URL
    private let onTurnCompleted: ((UUID) -> Void)?
    private var job: Task<Void, Never>?
    private var connectivityJob: Task<Void, Never>?
    private var relayStartup: Task<RelayLaunch, Never>?
    private var approvalQueue: [ApprovalRequest] = []
    private lazy var desktop = DesktopControl()
    private var desktopActive = false
    private var desktopRemaining = 20
    private var canSave = true
    private var pendingTraceSave: Task<Void, Never>?

    init(directory: URL? = nil, onTurnCompleted: ((UUID) -> Void)? = nil) {
        self.onTurnCompleted = onTurnCompleted
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        dataDirectory = directory ?? support.appendingPathComponent("Patos", isDirectory: true)
        file = dataDirectory.appendingPathComponent("projects.json")
        do {
            try FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            if FileManager.default.fileExists(atPath: file.path) {
                data = try JSONDecoder().decode(AppData.self, from: Data(contentsOf: file))
            } else {
                let first = PatosProject(name: "我的项目")
                data.projects = [first]
                data.activeProjectID = first.id
            }
            if !data.projects.contains(where: { $0.id == data.activeProjectID }) {
                data.activeProjectID = data.projects.first?.id
            }
            for index in data.projects.indices where data.projects[index].interruptedRun {
                data.projects[index].interruptedRun = false
                data.projects[index].messages.append(ChatMessage(.issue, "上次协作在应用关闭时中断。请检查已有结果后再继续。"))
            }
            save()
        } catch {
            canSave = false
            issue = "读取 Patos 项目失败。已有项目文件已保留。\n\(error.localizedDescription)"
        }
    }

    var project: PatosProject? { data.projects.first(where: { $0.id == data.activeProjectID }) }

    var runtime: LocalRuntime { LocalRuntime(overrides: data.executablePaths, dataDirectory: dataDirectory) }
    var approvalMode: AgentApprovalMode { data.approvalMode ?? .automatic }

    var computerControlEnabled: Bool { data.computerControlEnabled ?? false }

    func setComputerControl(_ enabled: Bool) {
        guard canSave, computerControlEnabled != enabled else { return }
        data.computerControlEnabled = enabled
        if !enabled { endDesktopControl() }
        save()
        if enabled && !DesktopControl.authorized { DesktopControl.openPermissionSettings() }
    }

    func setApprovalMode(_ mode: AgentApprovalMode) {
        guard canSave, !isRunning, approvalMode != mode else { return }
        data.approvalMode = mode
        save()
    }

    func select(_ id: UUID?) {
        guard !isRunning, let id, let index = data.projects.firstIndex(where: { $0.id == id }) else { return }
        let isChangingProject = data.activeProjectID != id
        guard isChangingProject || data.projects[index].hasUnreadCompletion else { return }
        data.projects[index].acknowledgeCompletion()
        if isChangingProject {
            data.activeProjectID = id
            resetProjectActivity()
        }
        save()
    }

    func addProject(_ name: String) {
        guard !isRunning, canSave else { return }
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let project = PatosProject(name: clean.isEmpty ? "新项目" : clean)
        data.projects.append(project)
        select(project.id)
    }

    func deleteProject(_ id: UUID) {
        guard canSave, let index = data.projects.firstIndex(where: { $0.id == id }),
              !(isRunning && id == data.activeProjectID) else { return }
        var updated = data
        updated.projects.remove(at: index)
        let switching = id == data.activeProjectID
        if switching {
            if updated.projects.isEmpty {
                updated.activeProjectID = nil
            } else {
                let next = min(index, updated.projects.count - 1)
                updated.activeProjectID = updated.projects[next].id
                updated.projects[next].acknowledgeCompletion()
            }
        }
        guard persist(updated) else { return }
        if switching { resetProjectActivity() }
        data = updated
    }

    private func resetProjectActivity() {
        connectivityJob?.cancel()
        connectivityJob = nil
        connectivity.removeAll()
        isCheckingConnectivity = false
        activity.removeAll()
    }

    func configure(_ new: PatosProject) -> Bool {
        guard !isRunning, !isCheckingConnectivity, new.id == project?.id else { return false }
        var boundSessions = Set<String>()
        for slot in [new.primary] + new.workers {
            if slot.connectionMode == .api { continue }
            guard slot.provider.supportedPermissions.contains(slot.permission) else {
                issue = "\(slot.provider.title) 当前不支持所选的权限模式。"
                return false
            }
            for (provider, id) in slot.sessions {
                guard AgentProvider(rawValue: provider)?.acceptsSession(id) == true else {
                    issue = "\(slot.name)的会话 ID 格式不适用于该提供方。"
                    return false
                }
                let identity = UUID(uuidString: id)?.uuidString ?? id
                guard boundSessions.insert(provider + ":" + identity).inserted else {
                    issue = "同一提供方的会话只能分配给一个 Agent。"
                    return false
                }
            }
        }
        issue = nil
        let previous = [project?.primary].compactMap { $0 } + (project?.workers ?? [])
        let oldSlots = Dictionary(uniqueKeysWithValues: previous.map { ($0.id, $0) })
        let unchanged = Set(([new.primary] + new.workers).compactMap { slot -> UUID? in
            guard let prior = oldSlots[slot.id], prior.provider == slot.provider,
                  prior.model == slot.model, prior.permission == slot.permission else { return nil }
            guard prior.connectionMode == slot.connectionMode else { return nil }
            return slot.id
        })
        connectivity = connectivity.filter { unchanged.contains($0.key) }
        update(new.id) { project in
            let trimmed = new.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { project.name = trimmed }
            project.applyRoster(primary: new.primary, workers: new.workers)
            project.workspacePath = new.workspacePath
            project.maxDelegations = min(max(new.maxDelegations, 1), 12)
        }
        return true
    }

    func invalidateConnectivity(provider: AgentProvider) {
        guard let project else { return }
        let affected = Set(([project.primary] + project.workers).filter { $0.provider == provider }.map(\.id))
        connectivity = connectivity.filter { !affected.contains($0.key) }
    }

    func savePaths(_ paths: [String: String]) {
        guard !isRunning else { return }
        if data.executablePaths != paths { connectivity.removeAll() }
        data.executablePaths = paths
        save()
    }

    func addFile(_ url: URL) {
        guard !isRunning, let project else { return }
        guard project.attachments.count < 8 else {
            issue = "一个项目最多保留 8 个文本附件。"
            return
        }
        do {
            let attributes = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard attributes.isRegularFile == true else { throw PatosFailure.message("请选择文本文件。") }
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let data = try handle.read(upToCount: 32_000) ?? Data()
            let truncated = (attributes.fileSize ?? 0) > data.count
            let encodings = truncated ? 0...3 : 0...0
            guard !data.contains(0), let text = encodings.lazy.compactMap({
                String(data: data.dropLast($0), encoding: .utf8)
            }).first, !text.isEmpty else {
                throw PatosFailure.message("第一版支持 UTF-8 文本附件。")
            }
            let title = url.lastPathComponent + ((attributes.fileSize ?? 0) > 32_000 || text.count > 3_500 ? "（节选）" : "")
            update(project.id) { $0.attachments.append(ContextItem(title: title, text: String(text.prefix(3_500)))) }
        } catch {
            issue = error.localizedDescription
        }
    }

    func setDelegation(_ id: UUID, enabled: Bool) {
        guard !isRunning, let project else { return }
        update(project.id) {
            guard let index = $0.attachments.firstIndex(where: { $0.id == id }) else { return }
            let item = $0.attachments[index]
            $0.attachments[index] = ContextItem(id: id, title: item.title, text: item.text, canDelegate: enabled)
        }
    }

    func removeContext(_ id: UUID) {
        guard !isRunning, let project else { return }
        update(project.id) { $0.attachments.removeAll(where: { $0.id == id }) }
    }

    var relayService: RelayService { RelayService() }

    func startRelayGroup(count: Int, name: String) {
        guard !relayGroupStarting else { return }
        relayGroupError = nil
        guard PatosCommandLine.isInstalled else {
            relayGroupError = "请先安装命令行工具。"
            return
        }
        relayReadID = UUID()
        relayGroupStarting = true
        let service = relayService
        Task {
            defer { relayGroupStarting = false }
            do {
                relayGroup = try await Task.detached(priority: .userInitiated) {
                    try service.startGroup(count: count, name: name)
                }.value
                relayHealth = .available
                relayProblem = nil
            } catch {
                relayGroupError = error.localizedDescription
            }
        }
    }

    func refreshRelayGroup(select name: String? = nil) async {
        guard !relayGroupStarting else { return }
        let request = UUID()
        relayReadID = request
        let preferred = name ?? relayGroup?.name
        let service = relayService
        do {
            let (groups, current) = try await Task.detached(priority: .utility) {
                let groups = try service.groups()
                let selected = groups.first { $0.name == preferred } ?? groups.first
                return (groups, try selected.flatMap { try service.currentGroup(name: $0.name) })
            }.value
            guard !Task.isCancelled, relayReadID == request else { return }
            if relayGroups != groups { relayGroups = groups }
            if current?.directory != relayGroup?.directory { relayGroup = current }
        } catch {
            if name != nil, relayReadID == request { relayGroupError = error.localizedDescription }
        }
    }

    func checkRelay() async {
        if let relayStartup {
            _ = await relayStartup.value
            return
        }
        relayHealth = .checking
        let service = relayService
        let startup = Task.detached(priority: .utility) { service.start() }
        relayStartup = startup
        let report = await startup.value
        relayStartup = nil
        relayHealth = report.online ? .available : .offline
        relayProblem = report.error
    }

    func testConnectivity(_ mode: ConnectivityMode = .reply) {
        guard let project, !isRunning, !isCheckingConnectivity else { return }
        let slots = [project.primary] + project.workers
        let probe = ConnectivityProbe(runtime: runtime)
        connectivity = Dictionary(uniqueKeysWithValues: slots.map { ($0.id, .checking) })
        isCheckingConnectivity = true
        connectivityJob = Task { [weak self] in
            guard let self else { return }
            let batches = ConnectivityProbe.batches(slots, mode: mode)
        let run: @Sendable ([AgentSlot]) async -> [UUID: AgentConnectivity] = { batch in
                guard let first = batch.first else { return [:] }
                if mode == .quick, first.connectionMode == .cli { return await probe.checkQuick(batch, provider: first.provider) }
                let result = await probe.checkReply(first)
                return Dictionary(uniqueKeysWithValues: batch.map { ($0.id, result) })
            }
            await withTaskGroup(of: [UUID: AgentConnectivity].self) { tests in
                var pending = batches.makeIterator()
                for _ in 0..<3 {
                    if let batch = pending.next() { tests.addTask { await run(batch) } }
                }
                for await result in tests {
                    guard !Task.isCancelled, self.project?.id == project.id else {
                        tests.cancelAll()
                        break
                    }
                    self.connectivity.merge(result) { _, result in result }
                    if let batch = pending.next() { tests.addTask { await run(batch) } }
                }
            }
            guard !Task.isCancelled, self.project?.id == project.id else { return }
            self.isCheckingConnectivity = false
            self.connectivityJob = nil
        }
    }

    @discardableResult
    func send(_ value: String, attachments: [DraftAttachment] = []) -> Bool {
        guard canSave, !isRunning, !isCheckingConnectivity, let project else { return false }
        let computerControl = computerControlEnabled && DesktopControl.authorized
        let entered = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !entered.isEmpty || !attachments.isEmpty else { return false }
        let question = entered.isEmpty ? "请查看这次发送的附件。" : entered
        guard question.count <= TurnPolicy.textLimit else {
            issue = "单条消息最多 \(TurnPolicy.textLimit) 个字符，可以把较长资料作为文本附件加入。"
            return false
        }
        do {
            for draft in attachments { try draft.save(in: dataDirectory) }
        } catch {
            for draft in attachments {
                let location = draft.attachment.fileURL(in: dataDirectory).deletingLastPathComponent()
                try? FileManager.default.removeItem(at: location)
            }
            issue = "保存附件失败。\n\(error.localizedDescription)"
            return false
        }
        let files = attachments.map(\.attachment)
        let executor = CLIAgentExecutor(runtime: runtime)
        let protocolDriver = AgentProtocolDriver(runtime: runtime)
        let userMessage = ChatMessage(.user, question, attachments: files.isEmpty ? nil : files)
        update(project.id) {
            $0.messages.append(userMessage)
            $0.interruptedRun = true
        }
        guard let updated = self.project else { return false }
        let context = TurnPolicy.context(project: updated)
        activity.removeAll()
        activeTurnID = userMessage.id
        isRunning = true
        job = Task { [weak self] in
            guard let self else { return }
            var completed = false
            let usesDesktopCLI = computerControl && project.primary.connectionMode == .cli && project.primary.provider.usesCodexProtocol
            var desktopServer: DesktopToolServer?
            var overrides: [String] = []
            self.desktopRemaining = 20
            if usesDesktopCLI, project.primary.provider == .codex, let executable = Bundle.main.executableURL {
                do {
                    let server = try DesktopToolServer { [weak self] command in
                        guard let self, self.activeTurnID == userMessage.id else { throw CancellationError() }
                        return try await self.performDesktop(command, project: project)
                    }
                    desktopServer = server
                    overrides = try server.codexOverrides(executable: executable)
                } catch {
                    desktopServer?.close()
                    desktopServer = nil
                    self.record(project.id, slot: project.primary, title: "本轮使用兼容桌面模式",
                                detail: error.localizedDescription, state: .warning)
                }
            }
            let desktopTransport = usesDesktopCLI
                ? AgentProtocolDriver.DesktopSession(driver: protocolDriver, overrides: overrides)
                : nil
            defer {
                desktopServer?.close()
                desktopTransport?.close()
                self.endDesktopControl()
                self.cancelApprovals()
                self.activity = self.activity.mapValues { RoleActivity(label: $0.label, text: $0.text) }
                self.update(project.id) { $0.interruptedRun = false }
                self.isRunning = false
                self.activeTurnID = nil
                self.job = nil
                if completed { self.onTurnCompleted?(userMessage.id) }
            }
            do {
                var pending = files
                let answer = try await TurnFlow.run(goal: question, context: context, workers: project.workers,
                    limit: project.maxDelegations, plan: { prompt, screenshot in
                        let pass = pending
                        pending = []
                        return try await self.perform(project, slot: project.primary, role: .brain, executor: executor,
                                                      protocolDriver: protocolDriver, prompt: prompt, attachments: pass, liveScreenshot: screenshot,
                                                      computerControl: computerControl, desktopTransport: desktopTransport).text
                    }, onInvalidReply: {
                        self.record(project.id, slot: project.primary, title: "主 Agent 回包格式异常，自动重试", state: .warning)
                    }, nativeDesktop: desktopServer != nil, computer: computerControl ? { command in
                        try await self.performDesktop(command, project: project)
                    } : nil, execute: { worker, task, selected in
                        self.update(project.id) {
                            $0.messages.append(ChatMessage(.delegation, task, provider: project.primary.provider,
                                                           contextTitles: selected.map(\.title), agentName: worker.name,
                                                           senderID: project.primary.id))
                        }
                        self.record(project.id, slot: worker, title: "收到分派", detail: task)
                        do {
                            let result = try await self.perform(project, slot: worker, role: .worker, executor: executor,
                                                                protocolDriver: protocolDriver,
                                                                prompt: TurnPolicy.delegation(task: task, selected: selected),
                                                                attachments: selected.compactMap(\.conversationAttachment))
                            self.update(project.id) {
                                $0.messages.append(ChatMessage(.worker, result.text, provider: worker.provider,
                                                               agentName: worker.name, senderID: worker.id))
                            }
                            return result.text
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            try Task.checkCancellation()
                            self.update(project.id) {
                                $0.messages.append(ChatMessage(.issue, error.localizedDescription, provider: worker.provider,
                                                               agentName: worker.name, senderID: worker.id))
                            }
                            throw error
                        }
                    })
                self.update(project.id) { $0.messages.append(ChatMessage(.answer, answer, provider: project.primary.provider, senderID: project.primary.id)) }
                self.record(project.id, slot: project.primary, title: "已给出最终答复", state: .success)
                completed = true
            } catch is CancellationError {
                self.update(project.id) { $0.messages.append(ChatMessage(.issue, "本轮已停止。")) }
            } catch {
                self.update(project.id) { $0.messages.append(ChatMessage(.issue, error.localizedDescription)) }
            }
        }
        return true
    }

    func stop() {
        job?.cancel()
        endDesktopControl()
        cancelApprovals()
    }

    private func performDesktop(_ command: DesktopCommand, project: PatosProject) async throws -> DesktopResult {
        try Task.checkCancellation()
        guard computerControlEnabled else { return DesktopResult(text: "所有对话的电脑控制已关闭。") }
        if !desktopActive {
            let notice = ApprovalNotice(title: "本轮电脑控制", detail: "主 Agent 将读取目标窗口的控件，并可点击、滚动和输入。若系统已授予屏幕录制权限，目标窗口的截图会发送给主 Agent。可从菜单栏随时停止。")
            guard await ask(notice, project: project.id, slot: project.primary) else { throw CancellationError() }
            try Task.checkCancellation()
            guard computerControlEnabled else { return DesktopResult(text: "所有对话的电脑控制已关闭。") }
            desktopActive = true
            desktop.begin { [weak self] in self?.stop() }
        }
        guard desktopRemaining > 0 else { throw PatosFailure.message("本轮已达到桌面操作上限。") }
        desktopRemaining -= 1
        record(project.id, slot: project.primary, title: command.title)
        do {
            let result = try await desktop.execute(command)
            record(project.id, slot: project.primary, title: "电脑操作已返回", detail: command.title, state: .success)
            return result
        } catch {
            record(project.id, slot: project.primary, title: "电脑操作受阻", detail: error.localizedDescription, state: .warning)
            throw error
        }
    }

    private func endDesktopControl() {
        guard desktopActive else { return }
        desktop.end()
        desktopActive = false
    }

    func resolveApproval(_ id: UUID, allowed: Bool) {
        guard pendingApproval?.id == id else { return }
        finishApproval(id, allowed: allowed)
    }

    private func finishApproval(_ id: UUID, allowed: Bool) {
        guard let index = approvalQueue.firstIndex(where: { $0.notice.id == id }) else { return }
        let request = approvalQueue.remove(at: index)
        if index == 0 { pendingApproval = approvalQueue.first?.notice }
        request.response.resume(returning: allowed)
    }

    private func cancelApprovals() {
        let requests = approvalQueue
        approvalQueue.removeAll()
        pendingApproval = nil
        for request in requests { request.response.resume(returning: false) }
    }

    private func ask(_ notice: ApprovalNotice, project: UUID, slot: AgentSlot) async -> Bool {
        guard !Task.isCancelled else { return false }
        if approvalMode == .automatic {
            record(project, slot: slot, title: "已自动授权", detail: notice.detail, state: .success)
            return true
        }
        record(project, slot: slot, title: "等待权限确认", detail: notice.detail, state: .warning)
        let queued = ApprovalNotice(title: slot.name + " · " + notice.title, detail: notice.detail)
        let allowed = await withTaskCancellationHandler {
            await withCheckedContinuation { (response: CheckedContinuation<Bool, Never>) in
                guard !Task.isCancelled else { response.resume(returning: false); return }
                approvalQueue.append(ApprovalRequest(notice: queued, response: response))
                if approvalQueue.count == 1 { pendingApproval = queued }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.finishApproval(queued.id, allowed: false) }
        }
        guard !Task.isCancelled else { return false }
        record(project, slot: slot, title: allowed ? "已允许本次请求" : "已拒绝本次请求",
               state: allowed ? .success : .warning)
        return allowed
    }

    private func perform(_ project: PatosProject, slot: AgentSlot, role: AgentRole, executor: CLIAgentExecutor,
                         protocolDriver: AgentProtocolDriver, prompt: String,
                         attachments: [ConversationAttachment] = [], liveScreenshot: AttachmentInput? = nil,
                         computerControl: Bool = false,
                         desktopTransport: AgentProtocolDriver.DesktopSession? = nil) async throws -> AgentResult {
        let directory = try workingDirectory(project, slot: slot, role: role)
        let prior = data.projects.first(where: { $0.id == project.id })?.slot(slot.id)?.session
        let id = slot.id
        let start = role == .brain ? "开始规划或汇总" : "开始执行"
        activity[id] = RoleActivity(label: start, running: true)
        record(project.id, slot: slot, title: start,
               detail: "\(slot.model ?? "服务默认模型") · \(slot.connectionMode == .api ? "API" : slot.permission.title)")
        var input = attachments.map { AttachmentInput(attachment: $0, url: $0.fileURL(in: dataDirectory)) }
        if let liveScreenshot { input.append(liveScreenshot) }
        for attachment in input where !FileManager.default.fileExists(atPath: attachment.url.path) {
            throw PatosFailure.message("找不到附件 \(attachment.attachment.name)。请重新添加。")
        }
        let interactive = slot.usesApprovalProtocol
        let request = AgentRequest(provider: slot.provider, role: role, sessionID: prior, prompt: prompt,
                                   directory: directory, allowEdits: slot.permission == .workspace,
                                   structured: role == .brain, model: slot.model, attachments: input,
                                   interactiveApproval: interactive, computerControl: computerControl)
        let snapshot = slot.connectionMode == .api || slot.permission == .readOnly ? nil : await workspaceSnapshot(directory)
        let buffer = AgentUpdateBuffer(worker: role == .worker, agent: "\(slot.name) · \(slot.provider.title)",
                                       turn: activeTurnID, newSession: prior == nil) { [weak self] batch in
            guard let self else { return }
            if var state = self.activity[id] {
                if let label = batch.label { state.label = label }
                if let text = batch.text { state.text = text }
                if state != self.activity[id] { self.activity[id] = state }
            }
            guard !batch.entries.isEmpty, let index = self.data.projects.firstIndex(where: { $0.id == project.id }) else { return }
            var updated = self.data.projects[index]
            if prior == nil, let session = batch.session { updated.saveSession(session, slot: slot) }
            updated.trace.append(contentsOf: batch.entries)
            // Overlapping worker batches can arrive out of chronological order.
            if updated.trace.count > batch.entries.count,
               updated.trace[updated.trace.count - batch.entries.count - 1].date > batch.entries[0].date {
                updated.trace.sort { $0.date < $1.date }
            }
            if updated.trace.count > ExecutionPage.retained { updated.trace.removeFirst(updated.trace.count - ExecutionPage.retained) }
            self.data.projects[index] = updated
            if batch.session != nil { self.save() } else { self.scheduleTraceSave() }
        }
        let stream: @Sendable (AgentEvent) async -> Void = { event in buffer.accept(event) }
        do {
            try Task.checkCancellation()
            let result: AgentResult
            if let desktopTransport {
                result = try await desktopTransport.send(request, onEvent: stream) { [weak self] notice in
                    guard let self, interactive else { return false }
                    return await self.askAfterStream(notice, project: project.id, slot: slot, buffer: buffer)
                }
            } else if slot.connectionMode == .api {
                result = try await DirectAPIExecutor(directory: dataDirectory).send(request, onEvent: stream)
            } else if slot.provider.usesVendorACP || slot.provider == .deepseek || interactive || !input.isEmpty {
                result = try await protocolDriver.send(request, onEvent: stream) { [weak self] notice in
                    guard let self, interactive else { return false }
                    return await self.askAfterStream(notice, project: project.id, slot: slot, buffer: buffer)
                }
            } else {
                result = try await executor.send(request, onEvent: stream)
            }
            buffer.deliver(finish: true)
            try Task.checkCancellation()
            if let snapshot { await recordArtifacts(since: snapshot, projectID: project.id) }
            update(project.id) { $0.saveSession(result.sessionID, slot: slot) }
            activity[id] = RoleActivity(label: "已返回")
            record(project.id, slot: slot, title: role == .brain ? "规划结果已返回" : "执行结果已回传", state: .success)
            return result
        } catch {
            buffer.deliver(finish: true)
            if let snapshot { await recordArtifacts(since: snapshot, projectID: project.id) }
            let cancelled = error is CancellationError || Task.isCancelled
            let label = cancelled ? "已停止" : "执行受阻"
            activity[id] = RoleActivity(label: label)
            record(project.id, slot: slot, title: label, detail: cancelled ? nil : error.localizedDescription, state: .warning)
            if cancelled { throw CancellationError() }
            throw error
        }
    }

    private func askAfterStream(_ notice: ApprovalNotice, project: UUID, slot: AgentSlot, buffer: AgentUpdateBuffer) async -> Bool {
        buffer.flushBeforeApproval()
        return await ask(notice, project: project, slot: slot)
    }

    private func workspaceSnapshot(_ directory: URL) async -> WorkspaceSnapshot {
        await Task.detached(priority: .utility) { WorkspaceSnapshot(directory) }.value
    }

    private func recordArtifacts(since before: WorkspaceSnapshot, projectID: UUID) async {
        guard let turnID = activeTurnID else { return }
        let after = await workspaceSnapshot(before.root)
        let date = Date()
        let changes = after.changes(since: before).map {
            ProjectArtifact(workspace: after.root, relativePath: $0, turnID: turnID, date: date)
        }
        guard !changes.isEmpty else { return }
        let keys = Set(changes.map(\.id))
        update(projectID) { project in
            project.artifacts.removeAll { keys.contains($0.id) }
            project.artifacts.insert(contentsOf: changes, at: 0)
        }
    }

    private func record(_ id: UUID, slot: AgentSlot, title: String, detail: String? = nil,
                        state: OperationState = .progress) {
        update(id) { project in
            project.trace.append(ExecutionEntry(agent: "\(slot.name) · \(slot.provider.title)", title: title,
                                                detail: detail.map { String($0.prefix(1_200)) }, state: state,
                                                turnID: activeTurnID))
            if project.trace.count > ExecutionPage.retained { project.trace.removeFirst(project.trace.count - ExecutionPage.retained) }
        }
    }

    private func workingDirectory(_ project: PatosProject, slot: AgentSlot, role: AgentRole) throws -> URL {
        if let selected = project.workspacePath, role == .worker || slot.permission != .readOnly {
            let directory = URL(fileURLWithPath: selected)
            guard try directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
                throw PatosFailure.message("\(slot.name)的工作目录不可用。")
            }
            return directory
        }
        let component = role == .brain ? "brain" : "worker"
        let directory = dataDirectory.appendingPathComponent("Workspaces/\(project.id.uuidString)/\(component)",
                                                            isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        return directory
    }

    private func update(_ id: UUID, _ body: (inout PatosProject) -> Void) {
        guard let index = data.projects.firstIndex(where: { $0.id == id }) else { return }
        body(&data.projects[index])
        save()
    }

    // A busy tool can report many progress events. Checkpoint the trace at most
    // once per second; session ids, turn boundaries and user edits still save immediately.
    private func scheduleTraceSave() {
        guard pendingTraceSave == nil else { return }
        pendingTraceSave = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
            self?.save()
        }
    }

    private func save() {
        pendingTraceSave?.cancel()
        pendingTraceSave = nil
        if canSave { _ = persist(data) }
    }

    private func persist(_ snapshot: AppData) -> Bool {
        do {
            try JSONEncoder().encode(snapshot).write(to: file, options: .atomic)
            return true
        } catch {
            issue = "项目保存失败。\n\(error.localizedDescription)"
            return false
        }
    }
}
