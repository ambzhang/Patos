import AppKit
import SwiftUI
import UserNotifications

struct PatosPalette {
    let dark: Bool
    var background: PatosBackground = .silverCobalt
    private var swatches: PatosBackground.Swatches { background.swatches(dark: dark) }
    var canvas: Color { color(swatches.base) }
    var toolbar: Color { color(swatches.surface) }
    var panel: Color { toolbar }
    var edge: Color { color(swatches.edge) }
    var separator: Color { color(swatches.edge, blendingWith: swatches.base, amount: 0.54) }
    var accent: Color { color(swatches.accent) }
    var bodyInk: Color { color(0xF0F4FC, 0x142038) }
    var muted: Color { color(0xB9C7DA, 0x3B4C65) }
    var blue: Color { color(0xA8CFFF, 0x174B8E) }
    var violet: Color { color(0xE0C0FF, 0x622D91) }
    var green: Color { color(0x9AEBC2, 0x176049) }
    var amber: Color { color(0xFFD097, 0x813D08) }

    func color(_ night: UInt32, _ day: UInt32) -> Color { color(dark ? night : day) }

    func color(_ hex: UInt32) -> Color {
        Color(red: Double(hex >> 16) / 255, green: Double((hex >> 8) & 255) / 255,
                     blue: Double(hex & 255) / 255)
    }

    private func color(_ hex: UInt32, blendingWith base: UInt32, amount: Double) -> Color {
        func channel(_ shift: UInt32) -> Double {
            let foreground = Double((hex >> shift) & 255)
            let background = Double((base >> shift) & 255)
            return (foreground * amount + background * (1 - amount)) / 255
        }
        return Color(red: channel(16), green: channel(8), blue: channel(0))
    }

    func agent(_ tint: AgentTint) -> (fill: Color, accent: Color) {
        switch tint {
        case .violet: return (color(0x382649, 0xF4E9FF), violet)
        case .blue: return (color(0x183858, 0xE0EFFF), blue)
        case .teal: return (color(0x173E33, 0xDFF5E9), green)
        case .amber: return (color(0x4C301F, 0xFFEDD9), amber)
        case .rose: return (color(0x4B2B40, 0xFCE7F3), color(0xFFC3E1, 0x872C5D))
        case .silver: return (color(0x333C4B, 0xE8EEF5), color(0xCAD8E9, 0x405269))
        }
    }

    var silver: Bool { background == .silverCobalt }
    var selection: Color { silver ? color(0x315DDC, 0x2758DE) : accent.opacity(0.15) }
    var selectionInk: Color { silver ? .white : accent }
    var rail: Color { silver ? color(0x232D3D, 0xDCE7F6) : canvas }
    var inspector: Color { silver ? color(0x222B38, 0xE8EEF7) : canvas }

    var frostedBase: Color {
        if silver { return color(0x303E50, 0xE9F0FA) }
        return color(dark ? swatches.surface : swatches.edge, blendingWith: swatches.base, amount: dark ? 0.82 : 0.14)
    }

    var frostedLight: Color {
        if silver { return color(0x3A4A60, 0xF6F9FE) }
        return color(swatches.surface, blendingWith: swatches.base, amount: dark ? 0.82 : 0.68)
    }

    var frostedShade: Color {
        if silver { return color(0x283549, 0xE4EDF9) }
        return color(swatches.edge, blendingWith: swatches.base, amount: dark ? 0.14 : 0.23)
    }

    var readingSurface: LinearGradient {
        LinearGradient(colors: silver ? [color(0x202936, 0xF0F5FC), color(0x1B222E, 0xEBF1FA), color(0x192433, 0xE4ECF8)] : [canvas, canvas],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}

private struct ConfigurationSheet: Identifiable {
    let project: PatosProject
    let focusedAgent: UUID?
    var id: UUID { project.id }
}

enum InspectorTab: String, Identifiable, CaseIterable {
    case agents = "Agent"
    case execution = "执行过程"
    var id: Self { self }
}

private final class PatosAppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = self
        guard let url = Bundle.main.url(forResource: "Patos", withExtension: "icns"),
              let icon = NSImage(contentsOf: url) else { return }
        NSApp.applicationIconImage = icon
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }
}

#if !PATOS_PERFORMANCE_CHECK
@main
#endif
enum PatosEntry {
    @MainActor
    static func main() {
        let args = CommandLine.arguments
        if args.count == 4, args[1] == DesktopToolHelper.argument {
            DesktopToolHelper.run(socket: args[2], token: args[3])
        } else if let status = RelayCLI.run(Array(args.dropFirst())) {
            exit(status)
        } else {
            PatosApp.main()
        }
    }
}

struct PatosApp: App {
    @NSApplicationDelegateAdaptor(PatosAppDelegate.self) private var appDelegate
    @StateObject private var store = PatosStore(onTurnCompleted: PatosNotifications.complete)
    @AppStorage("patos.background") private var background = PatosBackground.silverCobalt
    @AppStorage("patos.appearance") private var appearance = PatosAppearance.system

    var body: some Scene {
        WindowGroup("Patos") {
            WorkspaceView(store: store, background: $background, appearance: $appearance)
                .preferredColorScheme(appearance.colorScheme)
                .environment(\.patosBackground, background)
                .frame(minWidth: 960, minHeight: 640)
        }
        .defaultSize(width: 1180, height: 790)
        .windowToolbarStyle(.unifiedCompact)
        .commands { SidebarCommands() }

        Settings {
            PatosSettings(store: store, background: $background, appearance: $appearance)
                .preferredColorScheme(appearance.colorScheme)
                .background(PatosWindowAppearance(appearance: appearance))
                .environment(\.patosBackground, background)
        }
    }
}

struct WorkspaceView: View {
    @ObservedObject var store: PatosStore
    @Binding var background: PatosBackground
    @Binding var appearance: PatosAppearance
    @State private var inspectorVisible = true
    @State private var addingProject = false
    @State private var deletionTarget: PatosProject?
    @State private var projectName = ""
    @State private var configuration: ConfigurationSheet?
    @State private var showingSettings = false
    @State private var draft = ""
    @State private var draftAttachments: [DraftAttachment] = []
    @State private var inspectorTab = InspectorTab.agents
    @State private var expandedTurns: [UUID: Bool] = [:]
    @Environment(\.colorScheme) private var scheme
    private var effectiveScheme: ColorScheme { appearance.colorScheme ?? scheme }
    private var palette: PatosPalette { PatosPalette(dark: effectiveScheme == .dark, background: background) }

    var body: some View {
        NavigationSplitView {
            sidebar
                .environment(\.colorScheme, effectiveScheme)
                .navigationSplitViewColumnWidth(min: 176, ideal: 205, max: 255)
        } detail: {
            if let project = store.project {
                HSplitView {
                    conversation(project)
                        .environment(\.patosBackground, background)
                        .environment(\.colorScheme, effectiveScheme)
                        .frame(minWidth: 475, maxWidth: .infinity, maxHeight: .infinity)
                    if inspectorVisible {
                        InspectorView(store: store, project: project, tab: $inspectorTab, background: background,
                                      scheme: effectiveScheme, configure: { slot in
                            configuration = ConfigurationSheet(project: project, focusedAgent: slot)
                        })
                            .environment(\.patosBackground, background)
                            .environment(\.colorScheme, effectiveScheme)
                            .frame(minWidth: 255, idealWidth: 295, maxWidth: 375)
                    }
                }
                .background {
                    if project.hasUnreadCompletion, let latestCompletion = project.messages.last?.id {
                        ProjectDetailClickObserver {
                            guard let current = store.project, current.id == project.id,
                                  current.messages.last?.id == latestCompletion else { return }
                            store.select(project.id)
                        }
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                    }
                }
                .navigationTitle(project.name)
            } else {
                Text("创建项目以开始协作").foregroundStyle(.secondary)
            }
        }
        .navigationSplitViewStyle(.balanced)
        .tint(palette.accent)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if #available(macOS 14.0, *) {
                    SettingsLink { Label("设置", systemImage: "gearshape") }.help("打开 Patos 设置")
                } else {
                    Button { showingSettings = true } label: { Label("设置", systemImage: "gearshape") }
                        .help("打开 Patos 设置")
                }
                Button { inspectorVisible.toggle() } label: { Label("协作面板", systemImage: "sidebar.right") }
                    .help("显示或隐藏协作面板")
            }
        }
        .toolbarBackground(palette.toolbar, for: .windowToolbar)
        .toolbarBackground(.visible, for: .windowToolbar)
        .toolbarColorScheme(effectiveScheme, for: .windowToolbar)
        .overlay(alignment: .top) {
            Rectangle().fill(palette.separator).frame(height: 1)
                .allowsHitTesting(false).accessibilityHidden(true)
        }
        .background(PatosWindowAppearance(appearance: appearance, divider: NSColor(palette.separator)))
        .sheet(isPresented: $addingProject) {
            NewProjectSheet(projectName: $projectName, palette: palette, cancel: { addingProject = false }) {
                store.addProject(projectName)
                addingProject = false
            }
        }
        .alert("Patos", isPresented: Binding(
            get: { store.issue != nil && configuration == nil },
            set: { if !$0 { store.issue = nil } }
        )) {
            Button("好") { store.issue = nil }
        } message: {
            Text(store.issue ?? "")
        }
        .sheet(item: $configuration) { selection in
            ProjectSettings(project: selection.project, runtime: store.runtime, focusedAgent: selection.focusedAgent) { updated in
                if store.configure(updated) { configuration = nil }
                else { return store.issue }
                return nil
            }
            .environment(\.patosBackground, background)
            .environment(\.colorScheme, effectiveScheme)
        }
        .sheet(isPresented: $showingSettings) {
            PatosSettings(store: store, background: $background, appearance: $appearance) { showingSettings = false }
                .environment(\.patosBackground, background)
                .environment(\.colorScheme, effectiveScheme)
        }
        .sheet(isPresented: Binding(get: { store.pendingApproval != nil }, set: { _ in })) {
            ApprovalSheet(store: store)
                .environment(\.patosBackground, background)
                .environment(\.colorScheme, effectiveScheme)
                .interactiveDismissDisabled()
        }
        .onChange(of: store.data.activeProjectID) { _ in
            draft = ""
            draftAttachments = []
        }
        .task { await store.checkRelay() }
    }

    private static let brandIcon: NSImage = {
        if let url = Bundle.main.url(forResource: "Patos", withExtension: "icns"), let image = NSImage(contentsOf: url) { return image }
        return NSImage(systemSymbolName: "person.2", accessibilityDescription: nil) ?? NSImage()
    }()

    private var sidebar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 9) {
                Image(nsImage: Self.brandIcon).resizable().frame(width: 31, height: 31)
                    .accessibilityHidden(true)
                Text("Patos").font(.system(size: 20, weight: .semibold)).foregroundStyle(palette.bodyInk)
                Spacer()
            }
            .padding(.horizontal, 17).padding(.top, 14).padding(.bottom, 5)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text("项目").font(.caption.weight(.semibold))
                        Spacer()
                        if let project = store.project {
                            Button { deletionTarget = project } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                            .help("删除当前项目「\(project.name)」")
                            .accessibilityLabel("删除当前项目")
                            .disabled(store.isRunning)
                        }
                    }
                    .foregroundStyle(palette.muted)
                    .padding(.horizontal, 9)
                    .padding(.bottom, 4)
                    ForEach(store.data.projects) { project in
                        let selected = store.data.activeProjectID == project.id
                        Button {
                            guard !store.isRunning else { return }
                            store.select(project.id)
                        } label: {
                            HStack(spacing: 8) {
                                Label(project.name, systemImage: selected ? "folder.fill" : "folder")
                                    .font(.callout.weight(selected ? .semibold : .regular))
                                    .lineLimit(1)
                                    .foregroundStyle(selected ? palette.selectionInk : palette.bodyInk)
                                Spacer(minLength: 4)
                                if project.hasUnreadCompletion {
                                    Circle()
                                        .fill(palette.color(0x75AA93, 0x64967E))
                                        .frame(width: 11, height: 11)
                                        .shadow(color: palette.green.opacity(0.26), radius: 2)
                                        .padding(.trailing, 3)
                                        .accessibilityHidden(true)
                                }
                            }
                            .padding(.vertical, 8)
                            .padding(.horizontal, 9)
                            .background(selected ? palette.selection : .clear,
                                        in: RoundedRectangle(cornerRadius: 8))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(store.isRunning && !selected)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .accessibilityValue(project.hasUnreadCompletion ? "本轮已完成，待查看" : "")
                        .contextMenu {
                            Button("删除项目…", role: .destructive) { deletionTarget = project }
                                .disabled(selected && store.isRunning)
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 13)
            }
            Rectangle().fill(palette.edge.opacity(0.6)).frame(height: 1)
            Button {
                projectName = ""
                addingProject = true
            } label: {
                Label("新建项目", systemImage: "plus")
                    .font(.callout)
                    .foregroundStyle(palette.bodyInk)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 17)
                    .padding(.vertical, 12)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(store.isRunning)
        }
        .background(palette.rail)
        .alert("删除「\(deletionTarget?.name ?? "")」？", isPresented: Binding(
            get: { deletionTarget != nil }, set: { if !$0 { deletionTarget = nil } }
        ), presenting: deletionTarget) { target in
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) { store.deleteProject(target.id) }
        } message: { _ in
            Text("将移除此项目和它在 Patos 中的对话记录。工作目录中的文件会保留。")
        }
    }

    private func conversation(_ project: PatosProject) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("协作").font(.system(size: 20, weight: .semibold)).foregroundStyle(palette.bodyInk)
                Divider().frame(height: 17)
                Text("\(project.primary.provider.title) · \(project.workers.count) 个子 Agent")
                    .font(.callout).foregroundStyle(palette.muted).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                if project.latestTurnCompleted {
                    HStack(spacing: 4) {
                        Image(systemName: "checkmark").foregroundStyle(palette.green)
                        Text("本轮已完成").foregroundStyle(palette.bodyInk)
                    }
                    .font(.caption.weight(.medium)).fixedSize()
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("patos-turn-complete")
                }
                Button {
                    configuration = ConfigurationSheet(project: project, focusedAgent: nil)
                } label: { Label("协作设置", systemImage: "slider.horizontal.3").labelStyle(.iconOnly) }
                    .buttonStyle(.borderless).help("协作设置")
                    .disabled(store.isRunning || store.isCheckingConnectivity)
            }
            .padding(.horizontal, 27)
            .frame(height: 49)
            .background(palette.toolbar)
            Rectangle().fill(palette.edge).frame(height: 1).accessibilityHidden(true)

            if project.messages.isEmpty {
                VStack(spacing: 13) {
                    Image(systemName: "bubble.left.and.bubble.right")
                        .font(.system(size: 37, weight: .light))
                        .foregroundStyle(Color.accentColor)
                        .accessibilityHidden(true)
                    Text("开始协作").font(.title2.weight(.semibold))
                    Text("告诉主 Agent 你想完成什么。它会判断是否需要分派任务。")
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Button("填入示例") {
                        draft = "帮我拟一份发布前检查清单，委派子 Agent 补充容易遗漏的检查项，最后汇总成可执行清单。"
                    }
                    .buttonStyle(.link)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(24)
            } else {
                ConversationTranscript(store: store, project: project, palette: palette, expandedTurns: $expandedTurns)
                    .id(project.id)
            }

            composer.id(project.id)
        }
        .background(palette.readingSurface)
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 8) {
            ComposerTextEditor(text: $draft, palette: palette, onPasteAttachment: captureAttachments, onSend: sendDraft)
            .frame(minHeight: 49, maxHeight: 72)

            if !draftAttachments.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 7) {
                        ForEach($draftAttachments) { $item in
                            DraftAttachmentChip(draft: $item) {
                                let id = item.id
                                draftAttachments.removeAll { $0.id == id }
                            }
                        }
                    }
                    .padding(1)
                }
            }
            HStack {
                Button { attach() } label: { Label("添加附件", systemImage: "paperclip").labelStyle(.iconOnly) }
                    .help("添加附件")
                    .buttonStyle(.borderless)
                    .disabled(store.isRunning)
                Menu {
                    ForEach(AgentApprovalMode.allCases) { mode in
                        let selected = mode == store.approvalMode
                        Button {
                            store.setApprovalMode(mode)
                        } label: {
                            if selected {
                                Label(mode.title, systemImage: "checkmark")
                            } else {
                                Text(mode.title)
                            }
                        }
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                } label: {
                    Label("授权 · \(store.approvalMode.title)", systemImage: store.approvalMode.symbol)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("所有 Agent 共用。协作开始后使用本轮已选的授权方式。")
                .disabled(store.isRunning)
                .accessibilityIdentifier("patos-approval-mode")
                Spacer()
                if store.isRunning {
                    Button(role: .cancel) { store.stop() } label: { Label("停止", systemImage: "stop.fill") }
                        .help("停止当前协作")
                }
                Button(action: sendDraft) {
                    Label("发送", systemImage: "arrow.up").labelStyle(.iconOnly).font(.system(size: 14, weight: .semibold))
                }
                .buttonStyle(.borderedProminent)
                .tint(palette.silver ? palette.selection : palette.accent)
                .controlSize(.large)
                .help("回车发送，⌘ 回车换行")
                .disabled((draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && draftAttachments.isEmpty)
                      || store.isRunning || store.isCheckingConnectivity)
                .accessibilityIdentifier("patos-send")
            }
        }
        .padding(10)
        .background { PatosGlassSurface(palette: palette) }
        .padding(.horizontal, 19)
        .padding(.vertical, 12)
    }

    private func sendDraft() {
        if store.send(draft, attachments: draftAttachments) {
            PatosNotifications.prepare()
            draft = ""
            draftAttachments = []
        }
    }

    private func attach() {
        let panel = PatosFilePanel.make(dark: palette.dark)
        panel.message = "选择要随消息发送的文件"
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK { panel.urls.forEach { url in addAttachment { try ComposerImport.file(url) } } }
    }

    private func captureAttachments(_ board: NSPasteboard) -> Bool {
        let urls = board.readObjects(forClasses: [NSURL.self], options: ComposerImport.fileReadingOptions) as? [URL] ?? []
        if !urls.isEmpty {
            urls.forEach { url in addAttachment { try ComposerImport.file(url) } }
            return true
        }
        if let image = ComposerImport.clipboardImageData(board) {
            addAttachment { try ComposerImport.clipboardImage(image) }
            return true
        }
        return false
    }

    private func addAttachment(_ load: () throws -> DraftAttachment) {
        guard !store.isRunning, !store.isCheckingConnectivity else { return }
        guard draftAttachments.count < ComposerImport.maxCount else {
            store.issue = "一条消息最多添加 \(ComposerImport.maxCount) 个附件。"
            return
        }
        do { draftAttachments.append(try load()) }
        catch { store.issue = error.localizedDescription }
    }
}

// Observe clicks across SwiftUI and AppKit content without handling their events.
private struct ProjectDetailClickObserver: NSViewRepresentable {
    let onClick: () -> Void

    func makeNSView(context: Context) -> ObserverView { ObserverView() }

    func updateNSView(_ view: ObserverView, context: Context) {
        view.onClick = onClick
    }

    static func dismantleNSView(_ view: ObserverView, coordinator: Void) {
        view.stop()
    }

    final class ObserverView: NSView {
        var onClick: (() -> Void)?
        private var monitor: Any?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
                guard let self, let window = self.window, event.window === window,
                      !self.isHiddenOrHasHiddenAncestor,
                      self.bounds.contains(self.convert(event.locationInWindow, from: nil)),
                      let onClick = self.onClick else { return event }
                DispatchQueue.main.async(execute: onClick)
                return event
            }
        }

        func stop() {
            guard let monitor else { return }
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }
}

private struct ReadingStartOffset: PreferenceKey {
    static let defaultValue: CGFloat? = nil
    static func reduce(value: inout CGFloat?, nextValue: () -> CGFloat?) {
        if let next = nextValue() { value = next }
    }
}

// Scroll after AppKit lays out the new text height, including updates to the same streaming row.
private struct TranscriptEndFollower: NSViewRepresentable {
    let messageID: UUID?
    let running: Bool

    func makeNSView(context: Context) -> Follower { Follower() }

    func updateNSView(_ view: Follower, context: Context) {
        let changed = view.messageID != messageID || view.running != running
        view.messageID = messageID
        view.running = running
        if changed { view.schedule() }
    }

    final class Follower: NSView {
        var messageID: UUID?
        var running = false
        private var scheduled = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil { schedule() }
        }

        override func setFrameSize(_ newSize: NSSize) {
            let changed = newSize.height != frame.height
            super.setFrameSize(newSize)
            if changed && running { schedule() }
        }

        func schedule() {
            guard !scheduled else { return }
            scheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.scheduled = false
                guard self.window != nil, let scroll = self.enclosingScrollView, let document = scroll.documentView else { return }
                let clip = scroll.contentView
                let bottom = document.isFlipped ? document.bounds.maxY - clip.bounds.height : document.bounds.minY
                var visible = clip.bounds
                visible.origin.y = bottom
                let position = clip.constrainBoundsRect(visible).origin
                if abs(clip.bounds.origin.y - position.y) > 0.5 {
                    clip.scroll(to: position)
                    scroll.reflectScrolledClipView(clip)
                }
            }
        }
    }
}

private struct ActivityContent<Content: View>: View {
    @ObservedObject var live: LiveActivities
    @ViewBuilder let content: ([UUID: RoleActivity]) -> Content
    var body: some View { content(live.roles) }
}

private struct ConversationTranscript: View {
    @ObservedObject var store: PatosStore
    let project: PatosProject
    let palette: PatosPalette
    @Binding var expandedTurns: [UUID: Bool]
    @State private var followingTail = false
    @State private var alignedStart = false

    var body: some View {
        let steps = project.executionByTurn
        let start = project.messages.lastIndex { $0.kind == .user } ?? project.messages.startIndex
        let running = store.isRunning
        let readingStart = project.readingStartID
        GeometryReader { geometry in
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 26) {
                        if start > project.messages.startIndex {
                            LazyVStack(alignment: .leading, spacing: 26) {
                                ForEach(project.messages[..<start]) { message in
                                    entry(message, entries: steps[message.id], size: geometry.size, readingStart: nil)
                                }
                            }
                        }
                        // The active turn must have its actual height for opening and following long answers.
                        ForEach(project.messages[start...]) { message in
                            entry(message, entries: steps[message.id], size: geometry.size, readingStart: readingStart)
                        }
                        if store.isRunning {
                            ActivityContent(live: store.live) { roles in
                                let working = ([project.primary] + project.workers).lazy.compactMap { roles[$0.id] }.first { $0.running }
                                HStack(alignment: .top, spacing: 10) {
                                    ProgressView().controlSize(.small)
                                    VStack(alignment: .leading, spacing: 7) {
                                        Text(working?.label ?? "等待 Agent").font(.callout)
                                            .foregroundStyle(palette.muted)
                                        if let text = working?.text, !text.isEmpty {
                                            InlineMessageText(source: text, ink: palette.bodyInk, accent: palette.accent,
                                                              onIssue: { store.issue = $0 })
                                                .fixedSize(horizontal: false, vertical: true)
                                        }
                                    }
                                }
                                .padding(.leading, 48)
                            }
                        }
                        Color.clear.frame(height: 1)
                    }
                    .padding(.horizontal, 25)
                    .padding(.vertical, 24)
                    .frame(maxWidth: 950)
                    .frame(maxWidth: .infinity)
                    .background {
                        if followingTail {
                            TranscriptEndFollower(messageID: project.messages.last?.id, running: running)
                                .accessibilityHidden(true)
                        }
                    }
                }
                .coordinateSpace(name: project.id)
                .onPreferenceChange(ReadingStartOffset.self) { offset in
                    guard !alignedStart, !followingTail, !running, let id = readingStart, let offset else { return }
                    if abs(offset) < 1 {
                        alignedStart = true
                    } else {
                        proxy.scrollTo(id, anchor: .top)
                    }
                }
                .task {
                    await Task.yield()
                    guard !Task.isCancelled, !followingTail else { return }
                    if store.isRunning {
                        followingTail = true
                    } else if !alignedStart, let id = readingStart {
                        proxy.scrollTo(id, anchor: .top)
                    }
                }
                .onChange(of: project.messages.last?.id) { _ in
                    followingTail = true
                }
                .onChange(of: running) { active in
                    if active {
                        followingTail = true
                    }
                }
            }
        }
    }

    private func entry(_ message: ChatMessage, entries: [ExecutionEntry]?, size: CGSize,
                       readingStart: UUID?) -> some View {
        VStack(alignment: .leading, spacing: 26) {
            MessageRow(message: message, sender: project.sender(of: message),
                       attachmentDirectory: store.dataDirectory,
                       maxBubbleWidth: min(680, (size.width - 50) * 0.82),
                       onIssue: { store.issue = $0 })
            if message.kind == .user, let entries, !entries.isEmpty {
                InlineExecutionGroup(entries: entries, running: store.activeTurnID == message.id,
                                     expanded: Binding(get: {
                    expandedTurns[message.id] ?? (store.activeTurnID == message.id)
                }, set: { expandedTurns[message.id] = $0 }))
                .frame(maxWidth: .infinity, alignment: .center)
            }
        }
        .frame(minHeight: !followingTail && !store.isRunning && message.id == project.messages.last?.id
               ? max(0, size.height - 24) : nil, alignment: .topLeading)
        .background {
            if message.id == readingStart && !followingTail && !alignedStart {
                GeometryReader { row in
                    Color.clear.preference(key: ReadingStartOffset.self,
                                           value: row.frame(in: .named(project.id)).minY)
                }
            }
        }
        .id(message.id)
    }

}

struct MessageRow: View {
    static let avatarColumnWidth: CGFloat = 54
    static let avatarSpacing: CGFloat = 7

    let message: ChatMessage
    let sender: AgentIdentity?
    let attachmentDirectory: URL
    let maxBubbleWidth: CGFloat
    let onIssue: (String) -> Void

    @Environment(\.colorScheme) private var scheme
    @Environment(\.patosBackground) private var background
    private var palette: PatosPalette { PatosPalette(dark: scheme == .dark, background: background) }
    private var isHuman: Bool { message.kind == .user }
    private var avatarName: String {
        if isHuman { return message.kind.title }
        if let sender { return sender.name }
        if message.kind != .delegation, let name = message.agentName { return name }
        return message.provider?.title ?? "Patos"
    }

    var body: some View {
        HStack(alignment: .top, spacing: Self.avatarSpacing) {
            if isHuman {
                Spacer(minLength: 12)
                bubble
                avatar
            } else {
                avatar
                bubble
                Spacer(minLength: 12)
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var avatar: some View {
        VStack(spacing: 4) {
            avatarIcon.accessibilityHidden(true)
            Text(avatarName)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(palette.bodyInk)
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .help(avatarName)
        }
        .frame(width: Self.avatarColumnWidth)
        .padding(.top, 6)
    }

    private var avatarIcon: some View {
        Group {
            if let sender {
                AgentAvatarView(appearance: sender.appearance, size: 33)
            } else {
                Image(systemName: isHuman ? "person.fill" : message.kind.symbol)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(palette.bodyInk)
                    .frame(width: 33, height: 33)
                    .background(palette.separator.opacity(0.42), in: Circle())
            }
        }
    }

    private var bubble: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                if !isHuman {
                    if message.kind == .issue {
                        Label(message.kind.title, systemImage: "exclamationmark.circle").foregroundStyle(palette.amber)
                    } else {
                        Text(message.kind.title).fontWeight(.semibold).foregroundStyle(palette.bodyInk)
                    }
                }
                if let provider = message.provider {
                    Text(provider.title).foregroundStyle(palette.muted)
                }
                if message.kind == .delegation, let recipient = message.agentName {
                    Label(recipient, systemImage: "arrow.right").foregroundStyle(palette.muted).lineLimit(1)
                }
                Text(message.date, style: .time).monospacedDigit().foregroundStyle(palette.muted)
                    .layoutPriority(1)
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(message.text, forType: .string)
                } label: { Image(systemName: "doc.on.doc") }
                .buttonStyle(.borderless)
                .foregroundStyle(palette.muted)
                .help("复制消息")
                .accessibilityLabel("复制消息")
            }
            .font(.caption)

            InlineMessageText(source: message.text, ink: palette.bodyInk, accent: palette.accent, onIssue: onIssue)
                .fixedSize(horizontal: false, vertical: true)

            if let attachments = message.attachments {
                ForEach(attachments) { attachment in
                    SentAttachmentView(attachment: attachment, directory: attachmentDirectory, onIssue: onIssue)
                }
            }

            if message.kind == .delegation {
                Label(message.contextTitles.isEmpty ? "无额外上下文" : message.contextTitles.joined(separator: "、"),
                      systemImage: "paperclip")
                    .font(.caption)
                    .foregroundStyle(palette.muted)
            }
        }
        .padding(.vertical, 12)
        .padding(.horizontal, 15)
        .background { PatosGlassSurface(palette: palette) }
        .frame(maxWidth: maxBubbleWidth, alignment: isHuman ? .trailing : .leading)
        .tint(palette.accent)
    }
}

struct NewProjectSheet: View {
    @Binding var projectName: String
    let palette: PatosPalette
    let cancel: () -> Void
    let create: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text("新建项目").font(.title2.weight(.semibold))
            TextField("项目名称", text: $projectName)
                .textFieldStyle(.roundedBorder)
            HStack {
                Spacer()
                Button("取消", role: .cancel) { cancel() }
                    .keyboardShortcut(.cancelAction)
                Button("创建") {
                    create()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(projectName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .frame(width: 365)
        .padding(22)
        .patosDialog(palette)
    }
}

struct ApprovalSheet: View {
    @ObservedObject var store: PatosStore
    @Environment(\.colorScheme) private var scheme
    @Environment(\.patosBackground) private var background

    var body: some View {
        if let notice = store.pendingApproval { content(notice) }
    }

    private func content(_ notice: ApprovalNotice) -> some View {
        let palette = PatosPalette(dark: scheme == .dark, background: background)
        let warningColor = palette.amber
        return VStack(alignment: .leading, spacing: 14) {
            Label("需要授权", systemImage: "lock.shield")
                .foregroundStyle(warningColor)
                .font(.title2.weight(.semibold))
            Text(notice.title)
                .font(.headline)
                .lineLimit(3).truncationMode(.middle)
                .textSelection(.enabled)
            if !notice.detail.isEmpty {
                ScrollView {
                    Text(notice.detail).font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                }
                .frame(height: 152)
                .background { PatosGlassSurface(palette: palette, radius: 9) }
            }
            HStack {
                Spacer()
                Button("拒绝", role: .cancel) { store.resolveApproval(notice.id, allowed: false) }
                    .keyboardShortcut(.cancelAction)
                Button("允许本次") { store.resolveApproval(notice.id, allowed: true) }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(23)
        .frame(width: 530)
        .patosDialog(palette)
    }
}

struct InspectorView: View {
    @ObservedObject var store: PatosStore
    let project: PatosProject
    @Binding var tab: InspectorTab
    let background: PatosBackground
    let scheme: ColorScheme
    let configure: (UUID?) -> Void
    @State private var traceDisclosure: [ExecutionTurnGroup.ID: Bool] = [:]
    private var palette: PatosPalette { PatosPalette(dark: scheme == .dark, background: background) }

    @AppStorage("patos.inspector.agentsExpanded") private var agentsExpanded = true
    @AppStorage("patos.inspector.materialsExpanded") private var materialsExpanded = false
    @State private var expandedAgents = Set<UUID>()
    @State private var showingRelayPair = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("协作面板").font(.system(size: 16, weight: .semibold))
                Spacer()
            }
            .padding(.horizontal, 14).frame(height: 49)
            .background(palette.toolbar)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        sectionButton("Agent 与执行过程", symbol: "person.2", expanded: $agentsExpanded)
                        if agentsExpanded {
                            VStack(alignment: .leading, spacing: 12) {
                                Picker("面板", selection: $tab) {
                                    ForEach(InspectorTab.allCases) { Text($0.rawValue).tag($0) }
                                }
                                .labelsHidden()
                                .pickerStyle(.segmented)
                                if tab == .agents {
                                    ActivityContent(live: store.live) { roles in roster(roles) }
                                } else { timeline }
                            }
                            .padding(.horizontal, 13).padding(.bottom, 14)
                        }
                        Divider()
                        sectionButton("项目资料", symbol: "folder", expanded: $materialsExpanded)
                        if materialsExpanded {
                            ProjectMaterials(store: store, project: project, palette: palette)
                                .padding(.horizontal, 13).padding(.bottom, 14)
                        }
                    }
                }
                .onChange(of: project.trace.last?.turnID) { id in
                    if agentsExpanded, tab == .execution, let id, id == store.activeTurnID {
                        proxy.scrollTo(ExecutionTurnGroup.ID.prompt(id), anchor: .top)
                    }
                }
            }
            relayFooter
        }
        .foregroundStyle(palette.bodyInk)
        .background(palette.inspector)
        .frame(maxHeight: .infinity)
    }

    private func sectionButton(_ title: String, symbol: String, expanded: Binding<Bool>) -> some View {
        Button { expanded.wrappedValue.toggle() } label: {
            HStack(spacing: 8) {
                Image(systemName: symbol).foregroundStyle(palette.accent)
                Text(title).font(.headline)
                Spacer()
                Image(systemName: expanded.wrappedValue ? "chevron.down" : "chevron.right")
                    .font(.caption.weight(.semibold)).foregroundStyle(palette.muted)
            }
            .padding(.horizontal, 13).padding(.vertical, 13)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(expanded.wrappedValue ? "已展开" : "已折叠")
    }

    private func roster(_ roles: [UUID: RoleActivity]) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("主 Agent").font(.caption.weight(.semibold)).foregroundStyle(palette.muted)
                Spacer()
                Button { configure(nil) } label: { Image(systemName: "slider.horizontal.3") }
                    .buttonStyle(.borderless).help("配置协作成员").accessibilityLabel("配置协作成员")
                    .disabled(store.isRunning || store.isCheckingConnectivity)
            }
            roleCard(project.primary, role: .brain, state: roles[project.primary.id] ?? RoleActivity())
            Divider()
            HStack {
                Text("子 Agent · \(project.workers.count)").font(.caption.weight(.semibold)).foregroundStyle(palette.muted)
                Spacer()
                Button { configure(nil) } label: { Image(systemName: "plus") }
                    .buttonStyle(.borderless).help("添加子 Agent").accessibilityLabel("添加子 Agent")
                    .disabled(store.isRunning || store.isCheckingConnectivity)
            }
            ForEach(project.workers) { roleCard($0, role: .worker, state: roles[$0.id] ?? RoleActivity()) }
            connectivityControl
        }
    }

    private var timeline: some View {
        let groups = project.executionTurnGroups
        return LazyVStack(alignment: .leading, spacing: 8) {
            if groups.isEmpty {
                Label("发送任务后显示执行过程", systemImage: "clock").foregroundStyle(palette.muted)
            }
            ForEach(groups) { group in
                let running = group.prompt.map { $0.id == store.activeTurnID } ?? false
                InspectorExecutionTurn(group: group, running: running, expanded: Binding(
                    get: { traceDisclosure[group.id] ?? running }, set: { traceDisclosure[group.id] = $0 }))
                    .id(group.id)
            }
        }
    }

    private var relayFooter: some View {
        VStack(spacing: 0) {
            Rectangle().fill(palette.edge).frame(height: 1).accessibilityHidden(true)
            HStack(spacing: 8) {
                Button {
                    Task { await store.checkRelay() }
                } label: {
                    Label(store.relayHealth.text, systemImage: store.relayHealth == .available ? "checkmark.circle" : "link")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(store.relayHealth == .available ? palette.green : palette.muted)
                        .padding(.vertical, 6).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(store.relayHealth == .checking)
                .help(store.relayProblem ?? "检查并启动本机中继")
                Menu {
                    Button("配对 Agent…") { showingRelayPair = true }
                    Button("复制通用使用说明") { RelayPairSheet.copy(RelayService.guide) }
                    Button("打开使用日志") { NSWorkspace.shared.open(store.relayService.usageLog) }
                        .disabled(!FileManager.default.fileExists(atPath: store.relayService.usageLog.path))
                } label: {
                    Label("中继工具", systemImage: "ellipsis.circle")
                        .labelStyle(.iconOnly)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.horizontal, 10)
        }
        .background(palette.toolbar)
        .sheet(isPresented: $showingRelayPair) {
            RelayPairSheet(service: store.relayService, palette: palette)
                .environment(\.colorScheme, scheme)
        }
    }

    private var connectivityControl: some View {
        let passed = store.connectivity.values.filter(\.passed).count
        return HStack(spacing: 7) {
            Menu {
                Button("快速检测") { store.testConnectivity(.quick) }
                Button("实测回包") { store.testConnectivity(.reply) }
            } label: {
                Label("连接检测", systemImage: "waveform.path.ecg")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .disabled(store.isRunning || store.isCheckingConnectivity)
            Spacer(minLength: 0)
            if !store.isCheckingConnectivity, !store.connectivity.isEmpty {
                Text("\(passed)/\(store.connectivity.count) 通过")
                    .font(.caption).foregroundStyle(palette.muted).fixedSize()
            }
        }
    }

    @ViewBuilder
    private func connectivityIndicator(_ result: AgentConnectivity) -> some View {
        switch result {
        case .checking:
            ProgressView().controlSize(.small).accessibilityLabel(result.title)
        case .connected:
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(palette.green)
                .help(result.title)
                .accessibilityLabel(result.title)
        case .needsReply:
            Image(systemName: "questionmark.circle.fill")
                .foregroundStyle(palette.amber)
                .help(result.title)
                .accessibilityLabel(result.title)
        case .failed:
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundStyle(palette.amber)
                .help(result.title)
                .accessibilityLabel(result.title)
        }
    }

    @ViewBuilder
    private func connectivityDetail(_ result: AgentConnectivity) -> some View {
        switch result {
        case .connected:
            Text(result.title).font(.caption).foregroundStyle(palette.muted)
        case .needsReply(let detail), .failed(let detail):
            Text(detail).font(.caption).foregroundStyle(palette.amber)
                .lineLimit(3).textSelection(.enabled).help(detail)
        case .checking:
            EmptyView()
        }
    }

    private func roleCard(_ slot: AgentSlot, role: AgentRole, state: RoleActivity) -> some View {
        let appearance = project.identity(for: slot.id)?.appearance ?? (role == .brain ? .primary : .firstWorker)
        let tone = palette.bodyInk
        let modelName = slot.model ?? "默认模型"
        let connectionTitle = "\(slot.provider.title) · \(slot.connectionMode.title) · \(modelName)"
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Button {
                    configure(slot.id)
                } label: {
                    AgentAvatarView(appearance: appearance, size: 29)
                }
                .buttonStyle(.plain)
                .disabled(store.isRunning || store.isCheckingConnectivity)
                .accessibilityLabel("设置\(slot.name)的头像与颜色")
                .help("设置头像与颜色")
                Button {
                    if !expandedAgents.insert(slot.id).inserted { expandedAgents.remove(slot.id) }
                } label: {
                    HStack(spacing: 6) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(slot.name).font(.callout.weight(.semibold)).foregroundStyle(tone)
                            Text(connectionTitle).font(.caption).foregroundStyle(palette.muted)
                                .lineLimit(2).help(connectionTitle)
                        }
                        Spacer(minLength: 2)
                        if state.running {
                            ProgressView().controlSize(.mini).help(state.label)
                        } else if let result = store.connectivity[slot.id] {
                            connectivityIndicator(result)
                        }
                        Image(systemName: expandedAgents.contains(slot.id) ? "chevron.down" : "chevron.right")
                            .font(.caption2).foregroundStyle(palette.muted)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(slot.name)详情")
                .accessibilityValue(expandedAgents.contains(slot.id) ? "已展开" : "已折叠")
            }
            if expandedAgents.contains(slot.id) {
                Text(slot.permission.title + " · " + state.label)
                    .font(.caption).foregroundStyle(palette.muted)
                if let result = store.connectivity[slot.id] { connectivityDetail(result) }
                if let session = slot.session {
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(session, forType: .string)
                    } label: {
                        Label(String(session.prefix(13)) + "…", systemImage: "doc.on.doc")
                            .font(.system(.caption2, design: .monospaced))
                    }
                    .buttonStyle(.borderless)
                    .help("复制会话 ID")
                } else {
                    Text("等候创建会话").font(.caption).foregroundStyle(palette.muted)
                }
            }
        }
        .padding(.vertical, 3)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
