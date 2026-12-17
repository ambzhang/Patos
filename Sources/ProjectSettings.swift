import AppKit
import SwiftUI

struct ProjectSettings: View {
    private enum Selection: Equatable {
        case agent(UUID)
        case workspace
    }

    @State private var project: PatosProject
    @State private var selection: Selection
    @State private var expandedAppearances: Set<UUID>
    @State private var models: [AgentProvider: [ModelOption]] = [:]
    @State private var modelErrors: [AgentProvider: String] = [:]
    @State private var activeLoads = Set<AgentProvider>()
    @State private var latestLists = Set<AgentProvider>()
    @State private var manualModelSlots = Set<UUID>()
    @State private var issue: String?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @Environment(\.patosBackground) private var background

    let runtime: LocalRuntime
    let save: (PatosProject) -> String?

    init(project: PatosProject, runtime: LocalRuntime, focusedAgent: UUID?, save: @escaping (PatosProject) -> String?) {
        _project = State(initialValue: project)
        _selection = State(initialValue: .agent(focusedAgent ?? project.primary.id))
        _expandedAppearances = State(initialValue: focusedAgent.map { [$0] } ?? [])
        self.runtime = runtime
        self.save = save
    }

    private var palette: PatosPalette { PatosPalette(dark: scheme == .dark, background: background) }

    var body: some View {
        SettingsLayout(title: "协作设置", palette: palette) {
            sidebar
        } detail: {
            SettingsDetail(palette: palette) { detail }
        } footer: {
            footer
        }
        .task {
            for provider in AgentProvider.allCases {
                if let cached = CachedModelCatalog.read(provider, runtime: runtime) {
                    models[provider] = cached.options
                }
            }
            let used = Set(([project.primary] + project.workers).filter { $0.connectionMode == .cli }.map(\.provider))
            await withTaskGroup(of: Void.self) { tasks in
                for provider in used { tasks.addTask { await refresh(provider) } }
            }
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("主 Agent").font(.caption.weight(.semibold)).foregroundStyle(palette.muted)
            agentButton(project.primary)
            Text("子 Agent").font(.caption.weight(.semibold)).foregroundStyle(palette.muted).padding(.top, 8)
            ForEach(project.workers) { agentButton($0) }
            Button(action: addWorker) {
                Label("添加子 Agent", systemImage: "plus.circle")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .disabled(project.workers.count >= 12)
            .padding(.top, 3)
            Divider().padding(.vertical, 5)
            Button {
                selection = .workspace
            } label: {
                Label("项目与工作区", systemImage: "folder")
                    .font(.callout.weight(.medium))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(9)
                    .patosNavigationRow(selection == .workspace, palette: palette)
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selection == .workspace ? .isSelected : [])
        }
    }

    private func agentButton(_ slot: AgentSlot) -> some View {
        let appearance = slot.appearance ?? (slot.id == project.primary.id ? .primary : .firstWorker)
        let selected = selection == .agent(slot.id)
        return Button { selection = .agent(slot.id) } label: {
            HStack(spacing: 9) {
                AgentAvatarView(appearance: appearance, size: 30)
                VStack(alignment: .leading, spacing: 3) {
                    Text(slot.name).font(.callout.weight(.semibold)).lineLimit(1)
                    Text("\(slot.provider.title) · \(slot.connectionMode.title)").font(.caption).foregroundStyle(selected ? palette.selectionInk : palette.muted)
                }
                Spacer(minLength: 0)
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .patosNavigationRow(selected, palette: palette)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(slot.name + " · " + slot.provider.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder
    private var detail: some View {
        switch selection {
        case .workspace:
            workspaceDetail
        case .agent(let id):
            if project.primary.id == id {
                agentDetail($project.primary, canRename: false)
            } else if let index = project.workers.firstIndex(where: { $0.id == id }) {
                agentDetail($project.workers[index], canRename: true)
            }
        }
    }

    private var footer: some View {
        HStack {
            if let issue {
                Label(issue, systemImage: "exclamationmark.circle").font(.callout).foregroundStyle(palette.amber)
            }
            Spacer()
            Button("取消", role: .cancel) { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button("保存") { issue = save(project) }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(project.workers.contains { $0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        }
    }

    private func agentDetail(_ slot: Binding<AgentSlot>, canRename: Bool) -> some View {
        let slotID = slot.wrappedValue.id
        let key = slot.wrappedValue.configurationKey
        let appearance = Binding(get: {
            slot.wrappedValue.appearance ?? (canRename ? .firstWorker : .primary)
        }, set: { slot.wrappedValue.appearance = $0 })
        let expanded = Binding(get: { expandedAppearances.contains(slotID) }, set: {
            if $0 { expandedAppearances.insert(slotID) }
            else { expandedAppearances.remove(slotID) }
        })
        let session = Binding(get: { slot.wrappedValue.sessions[key] ?? "" }, set: {
            let value = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            slot.wrappedValue.sessions[key] = value.isEmpty ? nil : value
        })
        return VStack(alignment: .leading, spacing: 15) {
            HStack(spacing: 11) {
                AgentAvatarView(appearance: appearance.wrappedValue, size: 39)
                Text(slot.wrappedValue.name).font(.title2.weight(.semibold))
            }
            card("连接") {
                if canRename {
                    field("名称") {
                        TextField("Agent 名称", text: slot.name).textFieldStyle(.roundedBorder)
                    }
                }
                field("提供方") {
                    Picker("提供方", selection: Binding(get: { slot.wrappedValue.provider }, set: {
                        slot.wrappedValue.provider = $0
                        if !$0.supportedPermissions.contains(slot.wrappedValue.permission) {
                            slot.wrappedValue.permission = .workspace
                        }
                        let selected = $0
                        if slot.wrappedValue.connectionMode == .cli, !latestLists.contains(selected) {
                            Task { await refresh(selected) }
                        }
                    })) {
                        ForEach(AgentProvider.allCases) { Text($0.title).tag($0) }
                    }.labelsHidden().accessibilityLabel("提供方")
                }
                if slot.wrappedValue.provider.supportsCLI {
                    field("接入方式") {
                        Picker("接入方式", selection: Binding(get: { slot.wrappedValue.connectionMode }, set: { mode in
                            slot.wrappedValue.connection = mode
                            if mode == .cli {
                                let provider = slot.wrappedValue.provider
                                Task { await refresh(provider) }
                            }
                        })) {
                            ForEach(AgentConnection.allCases) { Text($0.title).tag($0) }
                        }.pickerStyle(.segmented).labelsHidden()
                    }
                } else {
                    field("接入方式") { Text("API") }
                }
                if slot.wrappedValue.connectionMode == .api {
                    field("模型") { apiModelPicker(slot) }
                } else {
                    field("模型") { modelPicker(slot) }
                    field("权限") {
                        Picker("权限", selection: slot.permission) {
                            ForEach(slot.wrappedValue.provider.supportedPermissions) { Text($0.title).tag($0) }
                        }.labelsHidden().accessibilityLabel("权限")
                    }
                }
            }
            card("外观") {
                AgentAppearancePicker(appearance: appearance, expanded: expanded)
            }
            card("会话") {
                field("会话 ID") {
                    if slot.wrappedValue.connectionMode == .api {
                        Text(session.wrappedValue.isEmpty ? "首次调用时由 Patos 创建" : session.wrappedValue)
                            .font(.callout.monospaced()).textSelection(.enabled)
                    } else {
                        TextField("留空时创建新会话", text: session)
                            .textFieldStyle(.roundedBorder)
                            .font(.callout.monospaced())
                            .accessibilityLabel("会话 ID")
                    }
                }
                if !session.wrappedValue.isEmpty {
                    field("") {
                        Button("下次创建新会话") { session.wrappedValue = "" }.buttonStyle(.link)
                    }
                }
            }
            if canRename {
                Button("移除这个子 Agent", role: .destructive) {
                    selection = .agent(project.primary.id)
                    project.workers.removeAll { $0.id == slotID }
                }
                .tint(.red)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .id(slotID)
    }

    private var workspaceDetail: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text("项目与工作区").font(.title2.weight(.semibold))
            card("项目") {
                field("项目名称") {
                    TextField("项目名称", text: $project.name).textFieldStyle(.roundedBorder)
                }
                field("工作目录") {
                    VStack(alignment: .leading, spacing: 7) {
                        Text(project.workspacePath ?? "Patos 项目目录")
                            .lineLimit(2).truncationMode(.middle)
                        HStack {
                            Button("选取", action: chooseDirectory)
                            if project.workspacePath != nil {
                                Button("使用默认") { project.workspacePath = nil }
                            }
                        }
                    }
                }
                field("每轮任务上限") {
                    Stepper("\(project.maxDelegations) 个任务", value: $project.maxDelegations, in: 1...12)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func card<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        SettingsCard(title: title, palette: palette, content: content)
    }

    private func field<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        SettingsField(title: title, palette: palette, content: content)
    }

    private func addWorker() {
        let names = Set(project.workers.map(\.name))
        let number = (1...13).first { !names.contains("子 Agent " + String($0)) } ?? 1
        let slot = AgentSlot(name: "子 Agent " + String(number), provider: .antigravity,
                             appearance: .worker(at: max(0, number - 1)))
        project.workers.append(slot)
        project.maxDelegations = max(project.maxDelegations, project.workers.count)
        selection = .agent(slot.id)
    }

    @MainActor
    private func refresh(_ provider: AgentProvider) async {
        guard activeLoads.insert(provider).inserted else { return }
        defer { activeLoads.remove(provider) }
        do {
            let options = try await AgentProtocolDriver(runtime: runtime).refreshModels(provider)
            guard !Task.isCancelled else { return }
            models[provider] = options
            latestLists.insert(provider)
            modelErrors[provider] = nil
        } catch {
            if !Task.isCancelled { modelErrors[provider] = String(error.localizedDescription.prefix(380)) }
        }
    }

    private func modelPicker(_ slot: Binding<AgentSlot>) -> some View {
        let provider = slot.wrappedValue.provider
        let slotID = slot.wrappedValue.id
        let key = provider.rawValue
        let chosen = slot.wrappedValue.model ?? ""
        let options = models[provider] ?? []
        let failure = modelErrors[provider]
        let selection = Binding(get: { slot.wrappedValue.models[key] ?? "" }, set: {
            let model = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            slot.wrappedValue.models[key] = model.isEmpty ? nil : model
        })
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 9) {
                Picker("模型", selection: selection) {
                    Text("服务默认模型").tag("")
                    ForEach(options) { Text($0.name).tag($0.id) }
                    if !chosen.isEmpty, !options.contains(where: { $0.id == chosen }) {
                        Text(chosen).tag(chosen)
                    }
                }
                .labelsHidden()
                .accessibilityLabel("模型")
                Button {
                    Task { await refresh(provider) }
                } label: { Image(systemName: "arrow.clockwise") }
                .disabled(activeLoads.contains(provider))
                .help("刷新 \(provider.title) 模型列表")
                .accessibilityLabel("刷新 \(provider.title) 模型")
                Spacer(minLength: 0)
            }
            Button(manualModelSlots.contains(slotID) ? "收起模型 ID" : "输入模型 ID") {
                if !manualModelSlots.insert(slotID).inserted { manualModelSlots.remove(slotID) }
            }
            .buttonStyle(.link)
            .font(.caption)
            if manualModelSlots.contains(slotID) || (failure != nil && options.isEmpty) {
                TextField("模型 ID（留空使用默认）", text: selection)
                    .textFieldStyle(.roundedBorder)
            }
            if activeLoads.contains(provider) {
                Text(options.isEmpty ? "正在读取 \(provider.title) 模型…" : "显示上次成功列表，正在刷新…")
                    .font(.caption).foregroundStyle(.secondary)
            } else if let failure {
                Text(options.isEmpty ? "模型列表读取失败，可手动填写模型 ID。" : "刷新失败，仍可从上次成功的列表选择。")
                    .font(.caption).foregroundStyle(.secondary).help(failure)
            } else if !options.isEmpty, !latestLists.contains(provider) {
                Text("显示上次成功读取的模型列表。").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func apiModelPicker(_ slot: Binding<AgentSlot>) -> some View {
        let provider = slot.wrappedValue.provider
        let key = slot.wrappedValue.configurationKey
        let model = Binding(get: { slot.wrappedValue.models[key] ?? "" }, set: { value in
            slot.wrappedValue.models[key] = value.isEmpty ? nil : value
        })
        return VStack(alignment: .leading, spacing: 6) {
            TextField(provider.apiModelSuggestions.first?.id ?? "填写 API 模型 ID", text: model)
                .textFieldStyle(.roundedBorder)
            if !provider.apiModelSuggestions.isEmpty {
                Menu("常用模型") {
                    ForEach(provider.apiModelSuggestions) { option in
                        Button(option.name) { model.wrappedValue = option.id }
                    }
                }.menuStyle(.borderlessButton)
            }
        }
    }

    private func chooseDirectory() {
        let panel = PatosFilePanel.make(dark: palette.dark)
        panel.message = "选择 Agent 的项目工作目录"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        if panel.runModal() == .OK { project.workspacePath = panel.url?.path }
    }
}
