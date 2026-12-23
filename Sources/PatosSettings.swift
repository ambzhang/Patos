import AppKit
import Combine
import SwiftUI

struct PatosSettings: View {
    private enum Selection: String, CaseIterable {
        case appearance = "外观与主题"
        case connections = "Agent 连接配置"
        case computer = "电脑控制"
        case commandLine = "命令行工具"

        var symbol: String {
            switch self {
            case .appearance: return "paintpalette"
            case .connections: return "network"
            case .computer: return "cursorarrow.rays"
            case .commandLine: return "terminal"
            }
        }
    }

    @ObservedObject var store: PatosStore
    @Binding var background: PatosBackground
    @Binding var appearance: PatosAppearance
    let onDone: (() -> Void)?
    @State private var selectedProvider = AgentProvider.codex
    @State private var selection = Selection.appearance
    @State private var paths: [String: String]
    @State private var keyDrafts: [AgentProvider: String] = [:]
    @State private var keyRegions: [AgentProvider: APIKeyRegion] = [:]
    @State private var status: [AgentProvider: String] = [:]
    @State private var authenticated = Set<AgentProvider>()
    @State private var loginRefresh = UUID()
    @State private var checkingLogin = false
    @Environment(\.colorScheme) private var scheme

    init(store: PatosStore, background: Binding<PatosBackground>, appearance: Binding<PatosAppearance>, onDone: (() -> Void)? = nil) {
        self.store = store
        _background = background
        _appearance = appearance
        self.onDone = onDone
        _paths = State(initialValue: store.data.executablePaths)
    }

    private var palette: PatosPalette { PatosPalette(dark: (appearance.colorScheme ?? scheme) == .dark, background: background) }
    private var runtime: LocalRuntime { LocalRuntime(overrides: paths, dataDirectory: store.dataDirectory) }
    private var busy: Bool { store.isRunning || store.isCheckingConnectivity }

    var body: some View {
        SettingsLayout(title: "设置", palette: palette, showsFooter: selection == .connections || onDone != nil,
                       width: min(944, (NSScreen.main?.visibleFrame.width ?? 976) - 32), sidebarWidth: 180) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Selection.allCases, id: \.self) { page in
                    navigationButton(selected: selection == page, icon: page.symbol, action: { selection = page }) {
                        Text(page.rawValue).font(.callout.weight(.semibold))
                    }
                }
            }
        } detail: {
            switch selection {
            case .appearance:
                SettingsDetail(palette: palette) {
                    ThemeSettingsDetail(background: $background, appearance: $appearance, palette: palette)
                }
            case .connections:
                HStack(spacing: 0) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 5) {
                            ForEach(AgentProvider.allCases) { providerButton($0) }
                        }
                        .padding(10)
                    }
                    .frame(width: 175)
                    .background(palette.inspector)
                    .accessibilityLabel("Agent 提供方")
                    Rectangle().fill(palette.separator).frame(width: 1).accessibilityHidden(true)
                    SettingsDetail(palette: palette) { providerDetail(selectedProvider) }.id(selectedProvider)
                }
                .task(id: loginRefresh) { await refreshAuthentication(loginRefresh) }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    loginRefresh = UUID()
                }
            case .computer:
                SettingsDetail(palette: palette) { ComputerControlSettings(store: store, palette: palette) }
            case .commandLine:
                SettingsDetail(palette: palette) { PatosCommandLineSettings(store: store, palette: palette) }
            }
        } footer: {
            HStack(spacing: 8) {
                if selection == .connections {
                    Button("刷新登录状态") { loginRefresh = UUID() }.disabled(checkingLogin)
                    if checkingLogin { ProgressView().controlSize(.small).accessibilityLabel("正在检查登录状态") }
                }
                Spacer()
                if selection == .connections {
                    Button("保存连接设置") { savePaths() }.disabled(busy || paths == store.data.executablePaths)
                }
                if let onDone {
                    Button("完成", action: onDone).buttonStyle(.borderedProminent)
                }
            }
        }
        .environment(\.colorScheme, appearance.colorScheme ?? scheme)
    }

    private func savePaths() {
        for provider in AgentProvider.allCases where paths[provider.rawValue] != store.data.executablePaths[provider.rawValue] {
            authenticated.remove(provider)
        }
        store.savePaths(paths)
        loginRefresh = UUID()
    }

    @MainActor
    private func refreshAuthentication(_ id: UUID) async {
        checkingLogin = true
        let driver = AgentProtocolDriver(runtime: store.runtime)
        await withTaskGroup(of: (AgentProvider, Bool).self) { tasks in
            for provider in AgentProvider.allCases {
                tasks.addTask { (provider, await driver.confirmsAuthentication(provider)) }
            }
            for await (provider, verified) in tasks {
                guard !Task.isCancelled, loginRefresh == id else {
                    tasks.cancelAll()
                    break
                }
                if verified { authenticated.insert(provider) }
                else { authenticated.remove(provider) }
            }
        }
        if loginRefresh == id { checkingLogin = false }
    }

    private func providerButton(_ provider: AgentProvider) -> some View {
        navigationButton(selected: selectedProvider == provider, icon: nil, action: { selectedProvider = provider }) {
            VStack(alignment: .leading, spacing: 3) {
                providerName(provider).font(.callout.weight(.semibold))
                Text(!provider.supportsCLI ? "API" : provider == .deepseek ? "Codex CLI / API" : "\(provider.executable) / API")
                    .font(.caption.monospaced()).foregroundStyle(selectedProvider == provider ? palette.selectionInk : palette.muted)
            }
        }
    }

    private func navigationButton<Content: View>(selected: Bool, icon: String?, action: @escaping () -> Void,
                                                 @ViewBuilder content: () -> Content) -> some View {
        Button(action: action) {
            HStack(spacing: 9) {
                if let icon {
                    Image(systemName: icon)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(selected ? palette.selectionInk : palette.accent)
                        .frame(width: 29, height: 29)
                        .background((selected ? palette.selectionInk : palette.accent).opacity(0.12), in: RoundedRectangle(cornerRadius: 7))
                        .accessibilityHidden(true)
                }
                content()
                Spacer(minLength: 0)
            }
            .padding(8)
            .patosNavigationRow(selected, palette: palette)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityRemoveTraits(selected ? [] : .isSelected)
    }

    private func providerName(_ provider: AgentProvider, detail: Bool = false) -> some View {
        HStack(spacing: detail ? 9 : 6) {
            Text(provider.title).lineLimit(detail ? 1 : 2).fixedSize(horizontal: false, vertical: true)
            if authenticated.contains(provider), paths[provider.rawValue] == store.data.executablePaths[provider.rawValue] {
                loginBadge(detail: detail)
            }
        }
    }

    private func loginBadge(detail: Bool) -> some View {
        let size: CGFloat = detail ? 22 : 18
        let fill = palette.color(0x89D9AE, 0x3E9C71)
        return HStack(spacing: 5) {
            Image(systemName: "checkmark")
                .font(.system(size: size * 0.54, weight: .bold))
                .foregroundStyle(palette.color(0x18382C, 0xFFFFFF))
                .frame(width: size, height: size)
                .background(fill, in: Circle())
            if detail { Text("已登录").font(.caption.weight(.semibold)).foregroundStyle(palette.green) }
        }
        .help("已登录或已验证 API Key")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("已登录")
    }

    private func providerDetail(_ provider: AgentProvider) -> some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                providerName(provider, detail: true).font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                if let docs = documentation(provider) { Link("官方 CLI 文档", destination: docs) }
            }
            if provider.supportsCLI {
            SettingsCard(title: "CLI 程序", palette: palette) {
                SettingsField(title: "路径设置", palette: palette) {
                    HStack {
                        TextField(provider == .deepseek ? "复用 Codex CLI" : "自动查找 \(provider.executable)", text: Binding(
                            get: { paths[provider.rawValue] ?? "" },
                            set: { paths[provider.rawValue] = $0.isEmpty ? nil : $0 }
                        ))
                        .textFieldStyle(.roundedBorder)
                        Button("选取程序") { selectExecutable(provider) }.disabled(busy)
                    }
                }
                SettingsField(title: "解析路径", palette: palette) {
                    Text(runtime.locate(provider) ?? "未找到可执行程序")
                        .font(.caption).foregroundStyle(palette.muted).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 4)
                }
            }
            if !provider.usesClaudeGateway {
            SettingsCard(title: "CLI 登录", palette: palette) {
                SettingsField(title: "账号授权", palette: palette) {
                    VStack(alignment: .leading, spacing: 8) { signInControls(provider) }
                }
            }
            }
            if provider.supportsAPIKey {
                SettingsCard(title: "CLI 密钥", palette: palette) { apiKeyControls(provider) }
            }
            }
            DirectAPISettings(provider: provider, palette: palette, disabled: busy).id(provider)
            if let message = status[provider] {
                Text(message).font(.caption).foregroundStyle(palette.muted)
            }
        }
    }

    private func documentation(_ provider: AgentProvider) -> URL? {
        switch provider {
        case .codex: return URL(string: "https://developers.openai.com/codex/cli/")
        case .antigravity: return URL(string: "https://antigravity.google/docs/cli/tutorial/")
        case .claude: return URL(string: "https://code.claude.com/docs/en/setup")
        case .workbuddy: return URL(string: "https://www.codebuddy.cn/docs/cli/installation")
        case .qwen: return URL(string: "https://qwenlm.github.io/qwen-code-docs/en/users/quickstart/")
        case .deepseek: return URL(string: "https://api-docs.deepseek.com/quick_start/agent_integrations/codex/")
        case .kimi: return URL(string: "https://www.kimi.com/code/docs/en/kimi-code-cli/guides/getting-started")
        case .glm: return URL(string: "https://docs.bigmodel.cn/cn/coding-plan/tool/claude")
        case .minimax: return URL(string: "https://platform.minimax.cn/docs/m-plan/claude-code")
        }
    }

    @ViewBuilder
    private func signInControls(_ provider: AgentProvider) -> some View {
        if provider == .deepseek {
            Button("打开 DeepSeek 登录页") {
                if let url = URL(string: "https://platform.deepseek.com/api_keys") {
                    if !NSWorkspace.shared.open(url) { status[provider] = "无法打开 DeepSeek 平台。" }
                }
            }
            .buttonStyle(.link)
        } else if let command = runtime.loginCommand(for: provider) {
            HStack(spacing: 9) {
                Button("一键登录") { launchSignIn(provider, command: command) }.disabled(busy)
                Button("复制登录命令") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(command, forType: .string)
                }
                .buttonStyle(.link)
            }
            if let hint = provider.signInHint { Text(hint).font(.caption).foregroundStyle(palette.muted) }
        } else {
            Text("选取可用的 CLI 程序后登录").font(.caption).foregroundStyle(palette.muted)
        }
    }

    private func apiKeyControls(_ provider: AgentProvider) -> some View {
        let draft = Binding(get: { keyDrafts[provider] ?? "" }, set: { keyDrafts[provider] = $0 })
        let region = Binding(get: { keyRegions[provider] ?? .china }, set: { keyRegions[provider] = $0 })
        let locations: [APIKeyRegion] = provider == .qwen ? [.china, .international, .modelStudio] : [.china, .international]
        return VStack(alignment: .leading, spacing: 6) {
            if provider == .qwen || provider == .workbuddy || provider.usesClaudeGateway {
                let label = provider == .qwen ? "密钥所属平台" : "密钥所属站点"
                SettingsField(title: label, palette: palette) {
                    Picker(label, selection: region) {
                        ForEach(locations) { location in
                            Text(provider == .qwen && location != .modelStudio ? "QwenCloud " + location.title : location.title)
                                .tag(location)
                        }
                    }
                    .labelsHidden()
                }
            }
            SettingsField(title: "密钥", palette: palette) {
                HStack {
                    SecureField(provider.title + " API Key", text: draft).textFieldStyle(.roundedBorder)
                    Button("保存到钥匙串") {
                        saveKey(provider, key: draft.wrappedValue, region: region.wrappedValue)
                    }
                    .disabled(draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                              store.isRunning || store.isCheckingConnectivity)
                }
            }
            if provider == .deepseek {
                Text("使用独立的 DeepSeek 配置启动 Codex CLI。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func saveKey(_ provider: AgentProvider, key: String, region: APIKeyRegion) {
        do {
            try ProviderCredential.save(key, for: provider, region: region)
            keyDrafts[provider] = nil
            store.invalidateConnectivity(provider: provider)
            authenticated.remove(provider)
            status[provider] = "已保存到 macOS 钥匙串。"
            loginRefresh = UUID()
        } catch {
            status[provider] = error.localizedDescription
        }
    }

    private func launchSignIn(_ provider: AgentProvider, command: String) {
        do {
            guard let terminal = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") else {
                throw PatosFailure.message("找不到终端应用。可复制登录命令到你常用的终端。")
            }
            let directory = store.dataDirectory.appendingPathComponent("Login", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let script = directory.appendingPathComponent(provider.rawValue + ".command")
            let body = "#!/bin/zsh\numask 077\ncd -- \"${0:A:h}\" || exit 1\nexec " + command + "\n"
            try body.write(to: script, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
            NSWorkspace.shared.open([script], withApplicationAt: terminal, configuration: .init()) { _, error in
                Task { @MainActor in
                    status[provider] = error?.localizedDescription ?? "已启动官方 CLI 登录流程，请按其提示授权。"
                }
            }
        } catch {
            status[provider] = error.localizedDescription
        }
    }

    private func selectExecutable(_ provider: AgentProvider) {
        let panel = PatosFilePanel.make(dark: palette.dark)
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        if panel.runModal() == .OK, let path = panel.url?.path { paths[provider.rawValue] = path }
    }
}

private struct PatosCommandLineSettings: View {
    @ObservedObject var store: PatosStore
    let palette: PatosPalette
    @AppStorage("patos.relayMemberCount") private var memberCount = 2
    @State private var groupName = ""
    private var targetName: String {
        groupName.isEmpty ? "default" : groupName.trimmingCharacters(in: .whitespaces)
    }
    private var startCommand: String {
        let base = "patos start -n \(memberCount)"
        if groupName.isEmpty { return base }
        let quoted = targetName.replacingOccurrences(of: "'", with: "'\\''")
        return base + " -p '\(quoted)'"
    }
    @State private var installed = PatosCommandLine.isInstalled
    @State private var relayOnline: Bool?
    @State private var installError: String?
    @State private var copiedMember: Int?
    @State private var copyFailed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text("命令行工具").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
            SettingsCard(title: "本机工具", palette: palette) {
                HStack {
                    Label(installed ? "命令行工具已安装" : "命令行工具未安装",
                          systemImage: installed ? "checkmark.circle" : "circle")
                    Spacer()
                    if !installed {
                        Button("安装命令行工具") {
                            do {
                                try PatosCommandLine.install()
                                installed = PatosCommandLine.isInstalled
                                installError = nil
                                Task {
                                    let service = store.relayService
                                    let result = await Task.detached(priority: .utility) { service.start() }.value
                                    if let error = result.error { installError = error }
                                }
                            } catch {
                                installError = error.localizedDescription
                            }
                        }.buttonStyle(.borderedProminent)
                    }
                }
                Text(PatosCommandLine.destination.path)
                    .font(.caption.monospaced()).foregroundStyle(palette.muted).textSelection(.enabled)
                if let installError { Text(installError).foregroundStyle(palette.amber).textSelection(.enabled) }
            }
            SettingsCard(title: "启动协作中继", palette: palette) {
                TextField("中继名称（留空使用 default）", text: $groupName)
                    .textFieldStyle(.roundedBorder)
                    .disabled(!installed || store.relayGroupStarting)
                HStack(spacing: 12) {
                    Picker("Agent 数量", selection: $memberCount) {
                        ForEach(2...32, id: \.self) { Text("\($0)").tag($0) }
                    }
                    .fixedSize()
                    .disabled(!installed || store.relayGroupStarting)
                    Button(store.relayGroups.contains { $0.name == targetName } ? "重新生成邀请" : "一键启动") {
                        store.startRelayGroup(count: memberCount, name: targetName)
                    }
                        .buttonStyle(.borderedProminent)
                        .disabled(!installed || store.relayGroupStarting)
                    if store.relayGroupStarting {
                        ProgressView().controlSize(.small).accessibilityLabel("正在创建协作组")
                    } else if let relayOnline {
                        Label(relayOnline ? "中继在线" : "中继离线",
                              systemImage: relayOnline ? "checkmark.circle" : "circle")
                            .font(.caption).foregroundStyle(palette.muted)
                    }
                }
                Text(installed ? "不同名称的组可同时运行。重新生成只会使同名组的旧绑定、邀请和待投递消息失效。" : "安装命令行工具后即可在这里创建协作组。")
                    .font(.callout).foregroundStyle(palette.muted)
                HStack(spacing: 6) {
                    Text("终端也可运行").foregroundStyle(palette.muted)
                    Text(verbatim: startCommand).font(.callout.monospaced()).textSelection(.enabled)
                }
                if let error = store.relayGroupError {
                    Text(error).foregroundStyle(palette.amber).textSelection(.enabled)
                }
            }
            if !store.relayGroups.isEmpty {
                HStack {
                    Text("查看邀请").font(.headline)
                    Menu(store.relayGroup?.name ?? "选择中继组") {
                        ForEach(store.relayGroups, id: \.name) { item in
                            Button("\(item.name) · 已绑定 \(item.bound)/\(item.count)") {
                                Task { await store.refreshRelayGroup(select: item.name) }
                            }
                        }
                    }
                    .fixedSize().disabled(store.relayGroupStarting)
                    Spacer()
                    Button("刷新") { Task { await store.refreshRelayGroup() } }
                        .disabled(store.relayGroupStarting)
                }
            }
            if let group = store.relayGroup {
                Text("\(group.name) · \(group.members.count) 位 Agent").font(.headline).accessibilityAddTraits(.isHeader)
                Text(group.invitationHint)
                    .font(.callout).foregroundStyle(palette.muted)
                ForEach(group.members.indices, id: \.self) { index in
                    let member = group.members[index]
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(member.name).font(.headline)
                            Spacer()
                            Button(copiedMember == index ? "已复制" : "复制原文") {
                                let ok = RelayPairSheet.copy(member.instructions)
                                copiedMember = ok ? index : nil
                                copyFailed = !ok
                            }
                            .accessibilityLabel("复制 \(member.name) 的邀请原文")
                        }
                        Text(verbatim: member.instructions)
                            .font(.callout).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background { PatosGlassSurface(palette: palette) }
                }
                if copyFailed { Text("未能写入剪贴板，可选中原文手动复制。").foregroundStyle(palette.amber) }
            }
        }
        .task(id: store.relayGroupStarting) {
            installed = PatosCommandLine.isInstalled
            guard !store.relayGroupStarting else { return }
            let online = await Task.detached(priority: .utility) { PatosCommandLine.relayIsOnline() }.value
            if !Task.isCancelled {
                relayOnline = online
                await store.refreshRelayGroup()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await store.refreshRelayGroup() }
        }
        .onChange(of: store.relayGroup?.directory) { _ in
            copiedMember = nil
            copyFailed = false
        }
    }
}

private struct ComputerControlSettings: View {
    @ObservedObject var store: PatosStore
    let palette: PatosPalette
    @State private var authorized = DesktopControl.authorized
    @State private var screenAuthorized = DesktopControl.screenAuthorized

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text("电脑控制").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
            Toggle("为所有对话启用电脑控制", isOn: Binding(
                get: { store.computerControlEnabled }, set: { store.setComputerControl($0) }))
                .toggleStyle(.switch)
            SettingsCard(title: "辅助功能权限", palette: palette) {
                Label(authorized ? "Patos 已获得授权" : "Patos 尚未获得授权",
                      systemImage: authorized ? "checkmark.circle" : "lock")
                Button("打开系统辅助功能设置") { DesktopControl.openPermissionSettings() }
            }
            if #available(macOS 14.0, *) {
                SettingsCard(title: "屏幕录制权限", palette: palette) {
                    Label(screenAuthorized ? "Patos 已可截取目标窗口" : "Patos 尚未获得截图权限",
                          systemImage: screenAuthorized ? "checkmark.circle" : "lock")
                    Button("打开系统屏幕录制设置") { DesktopControl.openScreenPermissionSettings() }
                    Text("实时预览只显示目标窗口。操作快照随结果发送给支持图像的主 Agent。")
                }
            }
            SettingsCard(title: "操作方式", palette: palette) {
                Text("小鸭子在整轮桌面控制期间持续显示，光剑尖端标记操作位置。你可以继续使用系统鼠标。")
                Text("从菜单栏「Patos 控制中」停止当前操作。")
            }
        }
        .onAppear { refreshPermissions() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshPermissions()
        }
    }

    private func refreshPermissions() {
        authorized = DesktopControl.authorized
        screenAuthorized = DesktopControl.screenAuthorized
    }
}

private struct ThemeSettingsDetail: View {
    @Binding var background: PatosBackground
    @Binding var appearance: PatosAppearance
    let palette: PatosPalette

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text("外观与主题").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
            SettingsCard(title: "显示模式", palette: palette) {
                Picker("显示模式", selection: $appearance) {
                    ForEach(PatosAppearance.allCases) { choice in
                        Text(choice.title).tag(choice)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 370)
            }
            SettingsCard(title: "背景配色", palette: palette) {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 200), spacing: 10)], spacing: 10) {
                    ForEach(PatosBackground.allCases) { themeButton($0) }
                }
            }
        }
    }

    private func themeButton(_ choice: PatosBackground) -> some View {
        let preview = PatosPalette(dark: palette.dark, background: choice)
        let selected = choice == background
        return Button {
            background = choice
        } label: {
            HStack(spacing: 9) {
                HStack(spacing: 0) {
                    preview.toolbar
                    preview.canvas
                    preview.accent.frame(width: 7)
                }
                .frame(width: 37, height: 24)
                .clipShape(RoundedRectangle(cornerRadius: 4))
                .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(preview.separator) }
                .accessibilityHidden(true)
                Text(choice.title).font(.callout.weight(selected ? .semibold : .medium))
                Spacer(minLength: 0)
                if selected {
                    Image(systemName: "checkmark")
                        .font(.callout.weight(.semibold)).foregroundStyle(palette.accent)
                        .accessibilityHidden(true)
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? palette.accent.opacity(0.12) : palette.canvas,
                        in: RoundedRectangle(cornerRadius: 8))
            .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(selected ? palette.accent.opacity(0.46) : palette.separator) }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityRemoveTraits(selected ? [] : .isSelected)
    }
}
