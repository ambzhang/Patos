import AppKit
import ApplicationServices
import Carbon
import ScreenCaptureKit
import SwiftUI

@MainActor
final class DesktopControl: NSObject {
    private struct Target {
        let element: AXUIElement
        let role: String
        let label: String
        let frame: CGRect?
    }

    private struct Snapshot {
        let window: DesktopWindow
        let axWindow: AXUIElement?
        let targets: [Target]
        let imageSize: CGSize?
    }

    private var application: NSRunningApplication?
    private var windowID: CGWindowID?
    private var snapshot: Snapshot?
    private var observedWindow: (id: CGWindowID, element: AXUIElement)?
    private var directory: URL?
    private let preview = DesktopPreview()
    private let windowCapture = DesktopWindowCapture()
    private var session = UUID()
    private var pointer: NSPanel?
    private let pointerFlight = DuckPointerFlight()
    private var pointerContent: NSHostingView<DuckPointer>?
    private var pointerPoint: CGPoint?
    private var pointerFeedback: Task<Void, Never>?
    private var status: NSStatusItem?
    private var onStop: (() -> Void)?
    private var eventNumber = 1

    static var authorized: Bool { AXIsProcessTrusted() }
    static var screenAuthorized: Bool { CGPreflightScreenCaptureAccess() }

    static func openPermissionSettings() {
        _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
        openPrivacySettings("Privacy_Accessibility")
    }

    static func openScreenPermissionSettings() {
        if !screenAuthorized { _ = CGRequestScreenCaptureAccess() }
        openPrivacySettings("Privacy_ScreenCapture")
    }

    private static func openPrivacySettings(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }

    func begin(onStop: @escaping () -> Void) {
        self.onStop = onStop
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.title = "Patos 控制中"
        let menu = NSMenu()
        let stop = NSMenuItem(title: "停止电脑控制", action: #selector(stopFromMenu), keyEquivalent: "")
        stop.target = self
        menu.addItem(stop)
        item.menu = menu
        status = item
        if let visible = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame,
           let screenTop = NSScreen.screens.first?.frame.maxY {
            let point = CGPoint(x: visible.maxX - DuckPointer.canvas, y: screenTop - visible.maxY + 24)
            placePointer(at: point)
        }
    }

    func end() {
        session = UUID()
        pointerFeedback?.cancel()
        pointerFeedback = nil
        pointerFlight.stop()
        pointer?.orderOut(nil)
        pointerPoint = nil
        pointer = nil
        pointerContent = nil
        if let status { NSStatusBar.system.removeStatusItem(status) }
        status = nil
        onStop = nil
        application = nil
        windowID = nil
        snapshot = nil
        observedWindow = nil
        preview.close()
        windowCapture.reset()
        if let directory { try? FileManager.default.removeItem(at: directory) }
        directory = nil
    }

    @objc private func stopFromMenu() { onStop?() }

    func execute(_ command: DesktopCommand) async throws -> DesktopResult {
        try Task.checkCancellation()
        guard Self.authorized else { throw PatosFailure.message("请在系统设置的辅助功能中授权 Patos。") }
        switch command {
        case .apps: return DesktopResult(text: applicationList())
        case .open(let id):
            let opened = try await openApplication(id)
            do {
                let state = try await inspect()
                return DesktopResult(text: "\(opened)\n\(state.text)", screenshot: state.screenshot)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return DesktopResult(text: "\(opened)\n窗口状态暂不可用。\(error.localizedDescription)")
            }
        case .windows: return DesktopResult(text: try windowList())
        case .window(let id):
            guard try DesktopWindow.visible(for: targetApplication().processIdentifier).contains(where: { $0.id == CGWindowID(id) }) else {
                throw PatosFailure.message("编号不属于目标应用的可见窗口。请重新列出窗口。")
            }
            snapshot = nil
            windowID = CGWindowID(id)
            return try await inspect()
        case .inspect: return try await inspect()
        default: break
        }

        let currentSession = session
        guard let state = snapshot else {
            throw PatosFailure.message("请先读取目标窗口，取得本次操作的控件和坐标。")
        }
        if !DesktopWindow.visible(for: state.window.pid).contains(where: { $0.id == state.window.id && $0.frame == state.window.frame }) {
            let refreshed = try await inspect()
            return DesktopResult(text: "目标窗口已重新读取。请使用下面的新控件或坐标重新发出动作。\n\(refreshed.text)",
                                 screenshot: refreshed.screenshot)
        }
        snapshot = nil
        switch command {
        case .press(let index):
            let target = try target(index, in: state)
            let actions = actionNames(target.element)
            let name = actions.contains(kAXPressAction as String) ? kAXPressAction : kAXPickAction
            try await performAX(name, target: target, state: state, session: currentSession)
        case .action(let index, let name):
            try await performAX(name, target: target(index, in: state), state: state, session: currentSession)
        case .setValue(let index, let text):
            let node = try target(index, in: state).element
            try setAttribute(kAXValueAttribute, value: text as CFString, on: node)
        case .selectText(let index, let text):
            try selectText(text, on: target(index, in: state).element)
        case .click(let x, let y):
            try await click(CGPoint(x: x, y: y), state: state, session: currentSession)
        case .clickImage(let x, let y, let button, let count):
            try await click(pixel(x, y, state: state), state: state, session: currentSession, button: button, count: count)
        case .drag(let x, let y, let endX, let endY):
            try await drag(from: pixel(x, y, state: state), to: pixel(endX, endY, state: state),
                           state: state, session: currentSession)
        case .scroll(let pixels):
            try await scroll(at: CGPoint(x: state.window.frame.midX, y: state.window.frame.midY),
                             dx: 0, dy: pixels, state: state, session: currentSession)
        case .scrollAt(let x, let y, let dx, let dy):
            try await scroll(at: pixel(x, y, state: state), dx: dx, dy: dy, state: state, session: currentSession)
        case .focus:
            try await activate(state, session: currentSession)
        case .type(let text):
            let pid = try await keyboardTarget(state, needsField: true, session: currentSession)
            try postText(text, to: pid)
        case .typeImage(let x, let y, let text):
            let point = try pixel(x, y, state: state)
            try await activate(state, session: currentSession)
            try rejectSecureInput(state.window.pid, at: point)
            try await click(point, state: state, session: currentSession)
            try await Task.sleep(for: .milliseconds(50))
            try check(session: currentSession)
            try check(window: state.window)
            guard isFrontWindow(state) else { throw PatosFailure.message("输入时目标窗口已失去前台焦点。") }
            try rejectSecureInput(state.window.pid, at: point)
            try postText(text, to: state.window.pid)
        case .key(let chord):
            let pid = try await keyboardTarget(state, needsField: false, session: currentSession)
            if selectAllForShortcut(chord, pid: pid) { break }
            let events = try DesktopKey.events(chord, source: eventSource())
            guard events.count == 2 else { throw PatosFailure.message("无法创建按键事件。") }
            for event in events { event.postToPid(pid) }
        case .apps, .open, .windows, .window, .inspect:
            break
        }
        try await Task.sleep(for: .milliseconds(65))
        try check(session: currentSession)
        do {
            let refreshed = try await inspect()
            return DesktopResult(text: "已执行请求。请根据下面的窗口状态确认结果。\n\(refreshed.text)",
                                 screenshot: refreshed.screenshot)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return DesktopResult(text: "已发出请求，刷新窗口失败。请重新读取界面再决定下一步。\n\(error.localizedDescription)")
        }
    }

    private func applicationList() -> String {
        let workspace = NSWorkspace.shared
        var byID: [String: String] = [:]
        for app in workspace.runningApplications where app.activationPolicy == .regular {
            if let id = app.bundleIdentifier { byID[id] = app.localizedName ?? id }
        }
        let roots = ["/Applications", "/System/Applications", "/System/Applications/Utilities",
                     FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path]
        for root in roots {
            let items = (try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: root),
                          includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
            for file in items where file.pathExtension == "app" {
                if let id = Bundle(url: file)?.bundleIdentifier, byID[id] == nil {
                    byID[id] = file.deletingPathExtension().lastPathComponent
                }
            }
        }
        if let ownID = Bundle.main.bundleIdentifier { byID.removeValue(forKey: ownID) }
        return byID.sorted { $0.value.localizedStandardCompare($1.value) == .orderedAscending }
            .prefix(100).map { "\($0.value) · \($0.key)" }.joined(separator: "\n")
    }

    private func openApplication(_ id: String) async throws -> String {
        guard id != Bundle.main.bundleIdentifier else { throw PatosFailure.message("请选择 Patos 以外的目标应用。") }
        let ticket = session
        let selected: NSRunningApplication
        if let running = NSRunningApplication.runningApplications(withBundleIdentifier: id).first(where: { !$0.isTerminated }) {
            selected = running
        } else {
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else {
                throw PatosFailure.message("未找到指定应用，请使用 apps 返回的 bundle ID。")
            }
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = false
            selected = try await withCheckedThrowingContinuation { continuation in
                NSWorkspace.shared.openApplication(at: url, configuration: configuration) { app, error in
                    if let error { continuation.resume(throwing: error) }
                    else if let app { continuation.resume(returning: app) }
                    else { continuation.resume(throwing: PatosFailure.message("系统没有返回目标应用。")) }
                }
            }
        }
        try check(session: ticket)
        guard selected.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            throw PatosFailure.message("请选择 Patos 以外的目标应用。")
        }
        if application?.processIdentifier != selected.processIdentifier {
            preview.close()
            observedWindow = nil
        }
        application = selected
        windowID = nil
        snapshot = nil
        return "目标应用：\(selected.localizedName ?? id)。"
    }

    private func targetApplication() throws -> NSRunningApplication {
        if let application {
            guard !application.isTerminated else { throw PatosFailure.message("目标应用已退出，请重新选择应用。") }
            return application
        }
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            throw PatosFailure.message("请先用 open 选择目标应用。")
        }
        application = app
        return app
    }

    private func windowList() throws -> String {
        let app = try targetApplication()
        let windows = DesktopWindow.visible(for: app.processIdentifier)
        return windows.isEmpty ? "目标应用没有可见窗口。" : windows.prefix(30).map {
            "#\($0.id) \($0.title.isEmpty ? "未命名窗口" : $0.title) · \(Int($0.frame.width))×\(Int($0.frame.height))"
        }.joined(separator: "\n")
    }

    private func inspect() async throws -> DesktopResult {
        snapshot = nil
        let ticket = session
        let app = try targetApplication()
        let pid = app.processIdentifier
        let root = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(root, 0.15)
        let selected = try await resolveWindow(app, root: root, session: ticket)
        let focused = element(root, kAXFocusedWindowAttribute) ?? element(root, kAXMainWindowAttribute)
        let axWindows = value(root, kAXWindowsAttribute) as? [AXUIElement] ?? []
        let axWindow = ([focused].compactMap { $0 } + axWindows).first { matches($0, window: selected) }
        observedWindow = axWindow.map { (selected.id, $0) }
        preview.show(selected, name: app.localizedName ?? selected.title)
        try await keepPointer(in: selected, session: ticket)
        async let capture = captureWindow(selected)
        let (lines, targets): ([String], [Target]) = if let axWindow {
            try await readTree(axWindow)
        } else {
            (["当前窗口未提供可读的辅助功能树。"], [])
        }

        var image: AttachmentInput?
        var imageSize: CGSize?
        var imageStatus = "截图需要在系统设置授予 Patos 屏幕录制权限。"
        if #available(macOS 14.0, *) {
            if Self.screenAuthorized {
                do {
                    guard let capture = try await capture else {
                        throw PatosFailure.message("截取窗口时权限发生变化。")
                    }
                    try check(session: ticket)
                    preview.attach(image: capture.image, filter: capture.filter)
                    image = try saveScreenshot(capture.image)
                    imageSize = CGSize(width: capture.image.width, height: capture.image.height)
                    imageStatus = "窗口截图：\(capture.image.width)×\(capture.image.height) 像素，原点在左上角。只有在收到图像时使用截图坐标。"
                } catch is CancellationError { throw CancellationError() }
                catch { imageStatus = "此窗口截图暂不可用。可按辅助功能编号操作。" }
            }
        } else { imageStatus = "窗口截图需要 macOS 14 或更新版本。" }

        try check(session: ticket)
        try check(window: selected)
        snapshot = Snapshot(window: selected, axWindow: axWindow, targets: targets, imageSize: imageSize)
        let desc = "目标窗口：\(app.localizedName ?? "") · \(selected.title) #\(selected.id)"
        let coords = "桌面全局点范围：x=\(Int(selected.frame.minX))、y=\(Int(selected.frame.minY))，\(Int(selected.frame.width))×\(Int(selected.frame.height)) 点。"
        let focus = element(root, kAXFocusedUIElementAttribute)
        let focusStatus = focus.flatMap { string($0, kAXRoleAttribute) }
            .map { "键盘焦点：\($0)。" } ?? "应用暂未暴露键盘焦点。可使用截图中的明确输入框位置。"
        let text = ([desc, coords, imageStatus, focusStatus] + lines).joined(separator: "\n")
        return DesktopResult(text: text, screenshot: image)
    }

    private func captureWindow(_ window: DesktopWindow) async throws -> (image: CGImage, filter: SCContentFilter)? {
        guard #available(macOS 14.0, *), Self.screenAuthorized else { return nil }
        return try await windowCapture.capture(window)
    }

    private func readTree(_ axWindow: AXUIElement) async throws -> ([String], [Target]) {
        var queue = [(axWindow, 0)]
        var cursor = 0
        var lines: [String] = []
        var targets: [Target] = []
        let attributes = [kAXSubroleAttribute, kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute,
                          kAXPositionAttribute, kAXSizeAttribute]
        let editableRoles = Set([kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole, kAXSliderRole, kAXScrollBarRole])
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(1500))
        while cursor < queue.count, lines.count < 65, ContinuousClock.now < deadline {
            let (node, depth) = queue[cursor]
            cursor += 1
            if cursor.isMultiple(of: 6) {
                await Task.yield()
                try Task.checkCancellation()
            }
            var result: CFArray?
            let status = AXUIElementCopyMultipleAttributeValues(node, attributes as CFArray, [], &result)
            let values = status == .success ? result as? [CFTypeRef] : nil
            func field(_ index: Int) -> CFTypeRef? {
                if let values, values.indices.contains(index) { return values[index] }
                return value(node, attributes[index])
            }
            if field(0) as? String == kAXSecureTextFieldSubrole { continue }
            let role = (field(1) as? String) ?? "AXUnknown"
            let accessibleLabel = (field(2) as? String) ?? (field(3) as? String) ??
                (role == kAXStaticTextRole ? string(node, kAXValueAttribute) : nil) ?? ""
            let rect = bounds(position: field(4), size: field(5))
            let actions = role == kAXStaticTextRole ? [] : actionNames(node)
            let identifier: String
            if !actions.isEmpty || (editableRoles.contains(role) &&
                (attributeSettable(kAXValueAttribute, on: node) || attributeSettable(kAXSelectedTextRangeAttribute, on: node))) {
                targets.append(Target(element: node, role: role, label: accessibleLabel, frame: rect))
                identifier = "#\(targets.count) "
            } else { identifier = "" }
            if !accessibleLabel.isEmpty || !identifier.isEmpty {
                let title = accessibleLabel.replacingOccurrences(of: "\n", with: " ").prefix(140)
                let coordinate = rect.map { " @\(Int($0.midX)),\(Int($0.midY))" } ?? ""
                let state = identifier.isEmpty ? "" : (value(node, kAXValueAttribute) as? NSNumber).map { " = \($0)" } ?? ""
                let operations = actions.isEmpty ? "" : " [\(actions.prefix(6).joined(separator: ","))]"
                lines.append(String(repeating: " ", count: min(depth, 6)) + "\(identifier)\(role) \(title)\(state)\(coordinate)\(operations)")
            }
            if queue.count < 300 {
                var children: CFArray?
                if AXUIElementCopyAttributeValues(node, kAXChildrenAttribute as CFString, 0, 45, &children) == .success,
                   let nodes = children as? [AXUIElement] {
                    queue.append(contentsOf: nodes.prefix(300 - queue.count).map { ($0, depth + 1) })
                }
            }
        }
        if cursor < queue.count { lines.append("界面较大，已返回部分控件。") }
        return (lines, targets)
    }

    private func label(_ node: AXUIElement, role: String) -> String {
        string(node, kAXTitleAttribute) ?? string(node, kAXDescriptionAttribute) ??
            (role == kAXStaticTextRole ? string(node, kAXValueAttribute) : nil) ?? ""
    }

    private func saveScreenshot(_ image: CGImage) throws -> AttachmentInput {
        let folder: URL
        if let directory { folder = directory }
        else {
            folder = FileManager.default.temporaryDirectory.appendingPathComponent("Patos-Desktop-\(UUID())", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            directory = folder
        }
        let bitmap = NSBitmapImageRep(cgImage: image)
        guard let bytes = bitmap.representation(using: .png, properties: [:]) else {
            throw PatosFailure.message("无法编码窗口截图。")
        }
        let id = UUID()
        let file = folder.appendingPathComponent(id.uuidString + ".png")
        try bytes.write(to: file, options: .atomic)
        let attachment = ConversationAttachment(id: id, name: "Patos 目标窗口截图.png", fileName: file.lastPathComponent,
                                                contentType: "image/png", image: true, excerpt: nil)
        return AttachmentInput(attachment: attachment, url: file, windowObservation: true)
    }

    private func check(session ticket: UUID) throws {
        try Task.checkCancellation()
        guard session == ticket else { throw CancellationError() }
    }

    private func check(window: DesktopWindow) throws {
        guard DesktopWindow.visible(for: window.pid).contains(where: { $0.id == window.id && $0.frame == window.frame }) else {
            throw PatosFailure.message("目标窗口位置、大小或可见状态已变更。请重新读取后再操作。")
        }
    }

    private func target(_ index: Int, in snapshot: Snapshot) throws -> Target {
        guard snapshot.targets.indices.contains(index - 1) else { throw PatosFailure.message("控件编号已失效。") }
        let target = snapshot.targets[index - 1]
        var pid: pid_t = 0
        guard AXUIElementGetPid(target.element, &pid) == .success, pid == snapshot.window.pid,
              string(target.element, kAXSubroleAttribute) != kAXSecureTextFieldSubrole,
              string(target.element, kAXRoleAttribute) == target.role,
              label(target.element, role: target.role) == target.label, frame(target.element) == target.frame else {
            throw PatosFailure.message("控件已发生变化，请重新读取目标窗口。")
        }
        return target
    }

    private func performAX(_ name: String, target: Target, state: Snapshot, session ticket: UUID) async throws {
        guard actionNames(target.element).contains(name) else { throw PatosFailure.message("此控件未提供该辅助功能动作。") }
        if let frame = target.frame {
            let point = CGPoint(x: frame.midX, y: frame.midY)
            if state.window.contains(point) { try await guide(to: point, session: ticket) }
        }
        try check(window: state.window)
        guard frame(target.element) == target.frame, label(target.element, role: target.role) == target.label else {
            throw PatosFailure.message("控件已发生变化，请重新读取目标窗口。")
        }
        guard AXUIElementPerformAction(target.element, name as CFString) == .success else {
            throw PatosFailure.message("应用未接受辅助功能动作。")
        }
        flashPointer()
    }

    private func attributeSettable(_ name: String, on element: AXUIElement) -> Bool {
        var settable = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(element, name as CFString, &settable) == .success && settable.boolValue
    }

    private func setAttribute(_ name: String, value: CFTypeRef, on element: AXUIElement) throws {
        guard attributeSettable(name, on: element),
              AXUIElementSetAttributeValue(element, name as CFString, value) == .success else {
            throw PatosFailure.message("应用未接受此控件的修改。")
        }
    }

    private func selectText(_ text: String, on element: AXUIElement) throws {
        guard let contents = value(element, kAXValueAttribute) as? NSString else {
            throw PatosFailure.message("此控件未提供可选择的文本。")
        }
        let match = contents.range(of: text, options: .literal)
        guard match.location != NSNotFound else { throw PatosFailure.message("控件中未找到该文本。") }
        let next = NSRange(location: match.location + match.length, length: contents.length - match.location - match.length)
        guard contents.range(of: text, options: .literal, range: next).location == NSNotFound else {
            throw PatosFailure.message("文本出现多次，请提供更长、唯一的片段。")
        }
        try selectRange(CFRange(location: match.location, length: match.length), on: element)
    }

    private func selectRange(_ range: CFRange, on element: AXUIElement) throws {
        var range = range
        guard let selection = AXValueCreate(.cfRange, &range) else { throw PatosFailure.message("无法建立文本选区。") }
        try setAttribute(kAXSelectedTextRangeAttribute, value: selection, on: element)
    }

    private func selectAllForShortcut(_ chord: String, pid: pid_t) -> Bool {
        guard ["cmd+a", "command+a", "super+a"].contains(chord.lowercased()),
              let field = element(AXUIElementCreateApplication(pid), kAXFocusedUIElementAttribute),
              string(field, kAXSubroleAttribute) != kAXSecureTextFieldSubrole,
              let value = value(field, kAXValueAttribute) as? NSString else { return false }
        do {
            try selectRange(CFRange(location: 0, length: value.length), on: field)
            return true
        } catch { return false }
    }

    private func pixel(_ x: Int, _ y: Int, state: Snapshot) throws -> CGPoint {
        guard let size = state.imageSize else { throw PatosFailure.message("最新窗口状态没有截图，请读取窗口或使用控件编号。") }
        return try state.window.screenPoint(pixel: CGPoint(x: x, y: y), size: size)
    }

    private func firstPoint(_ point: CGPoint, in window: DesktopWindow, session ticket: UUID) async throws {
        guard DesktopWindowInput.supported, window.contains(point) else {
            throw PatosFailure.message("无法向此窗口位置投递坐标事件。请刷新窗口或使用辅助功能控件。")
        }
        try await guide(to: point, session: ticket)
        try check(window: window)
    }

    private func nextEventNumber() -> Int {
        eventNumber = eventNumber % Int(Int32.max) + 1
        return eventNumber
    }

    private func click(_ point: CGPoint, state: Snapshot, session ticket: UUID,
                       button: DesktopMouseButton = .left, count: Int = 1) async throws {
        try await firstPoint(point, in: state.window, session: ticket)
        let kinds: (NSEvent.EventType, NSEvent.EventType)
        switch button {
        case .left: kinds = (.leftMouseDown, .leftMouseUp)
        case .right: kinds = (.rightMouseDown, .rightMouseUp)
        case .middle: kinds = (.otherMouseDown, .otherMouseUp)
        }
        for click in 1...count {
            try check(session: ticket)
            try check(window: state.window)
            let number = nextEventNumber()
            let down = try DesktopWindowInput.mouse(kinds.0, at: point, in: state.window, number: number, button: button, count: click)
            let up = try DesktopWindowInput.mouse(kinds.1, at: point, in: state.window, number: number, button: button, count: click)
            flashPointer()
            down.postToPid(state.window.pid)
            do { try await Task.sleep(for: .milliseconds(36)) }
            catch {
                up.postToPid(state.window.pid)
                throw error
            }
            up.postToPid(state.window.pid)
            if click < count { try await Task.sleep(for: .milliseconds(45)) }
        }
    }

    private func drag(from start: CGPoint, to end: CGPoint, state: Snapshot, session ticket: UUID) async throws {
        guard state.window.contains(end) else { throw PatosFailure.message("拖动终点超出目标窗口。") }
        try await firstPoint(start, in: state.window, session: ticket)
        let number = nextEventNumber()
        let pid = state.window.pid
        let down = try DesktopWindowInput.mouse(.leftMouseDown, at: start, in: state.window, number: number)
        var release = try DesktopWindowInput.mouse(.leftMouseUp, at: start, in: state.window, number: number)
        var currentPoint = start
        let animated = startPointerFlight(from: start, to: end, milliseconds: 200, curved: false)
        down.postToPid(pid)
        defer {
            release.postToPid(pid)
            if animated {
                if session == ticket { placePointer(at: currentPoint) }
                pointerFlight.stop()
            }
            flashPointer()
        }
        setPointerPressed(true)
        for step in 1...10 {
            try await Task.sleep(for: .milliseconds(19))
            try check(session: ticket)
            try check(window: state.window)
            let progress = CGFloat(step) / 10
            let point = CGPoint(x: start.x + (end.x - start.x) * progress, y: start.y + (end.y - start.y) * progress)
            let move = try DesktopWindowInput.mouse(.leftMouseDragged, at: point, in: state.window, number: number)
            release = try DesktopWindowInput.mouse(.leftMouseUp, at: point, in: state.window, number: number)
            currentPoint = point
            if !animated { placePointer(at: point) }
            move.postToPid(pid)
        }
    }

    private func eventSource() throws -> CGEventSource {
        guard let source = CGEventSource(stateID: .privateState) else { throw PatosFailure.message("无法创建目标应用输入事件。") }
        return source
    }

    private func scroll(at point: CGPoint, dx: Int, dy: Int, state: Snapshot, session ticket: UUID) async throws {
        try await firstPoint(point, in: state.window, session: ticket)
        let event = try DesktopWindowInput.scroll(at: point, in: state.window, number: nextEventNumber(),
                                                  dx: dx, dy: dy, source: eventSource())
        flashPointer()
        event.postToPid(state.window.pid)
    }

    private func matches(_ node: AXUIElement, window: DesktopWindow) -> Bool {
        guard let box = frame(node) else { return false }
        return abs(box.minX - window.frame.minX) <= 2 && abs(box.minY - window.frame.minY) <= 2 &&
            abs(box.width - window.frame.width) <= 2 && abs(box.height - window.frame.height) <= 2
    }

    private func resolveWindow(_ app: NSRunningApplication, root: AXUIElement, session ticket: UUID) async throws -> DesktopWindow {
        let pid = app.processIdentifier
        let focused = element(root, kAXFocusedWindowAttribute) ?? element(root, kAXMainWindowAttribute)
        let known = observedWindow
        let anchor = windowID ?? known?.id
        func pick(_ windows: [DesktopWindow]) -> DesktopWindow? {
            if let windowID { return windows.first { $0.id == windowID } }
            if let focused, let match = windows.first(where: { matches(focused, window: $0) }) { return match }
            if let anchor, let match = windows.first(where: { $0.id == anchor }) { return match }
            return windows.first
        }
        let visible = DesktopWindow.visible(for: pid)
        let managedMinimized = known.flatMap { match in
            !visible.contains(where: { $0.id == match.id }) && value(match.element, kAXMinimizedAttribute) as? Bool == true
                ? match.element : nil
        }
        if managedMinimized == nil, let selected = pick(visible) { return selected }
        let axWindows = value(root, kAXWindowsAttribute) as? [AXUIElement] ?? []
        let candidates = [known?.element, focused].compactMap { $0 } + axWindows
        let minimized: AXUIElement?
        if let windowID {
            minimized = known?.id == windowID ? known?.element : nil
        } else {
            minimized = managedMinimized ?? candidates.first { value($0, kAXMinimizedAttribute) as? Bool == true }
        }
        if app.isHidden { _ = app.unhide() }
        if let minimized, value(minimized, kAXMinimizedAttribute) as? Bool == true {
            try setAttribute(kAXMinimizedAttribute, value: kCFBooleanFalse, on: minimized)
        }
        for _ in 0..<18 {
            try check(session: ticket)
            let windows = DesktopWindow.visible(for: pid)
            if let minimized, let restored = windows.first(where: { matches(minimized, window: $0) }) { return restored }
            if minimized == nil, let selected = pick(windows) { return selected }
            try await Task.sleep(for: .milliseconds(30))
        }
        throw PatosFailure.message("系统未恢复目标窗口。窗口可能已关闭或位于其他空间。")
    }

    private func isFrontWindow(_ state: Snapshot) -> Bool {
        let pid = state.window.pid
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return false }
        let root = AXUIElementCreateApplication(pid)
        if let focused = element(root, kAXFocusedWindowAttribute) {
            return matches(focused, window: state.window)
        }
        return DesktopWindow.visible(for: pid).first?.id == state.window.id
    }

    private func activate(_ state: Snapshot, session ticket: UUID) async throws {
        let pid = state.window.pid
        if isFrontWindow(state) { return }
        let root = AXUIElementCreateApplication(pid)
        if let window = state.axWindow { _ = AXUIElementPerformAction(window, kAXRaiseAction as CFString) }
        if NSWorkspace.shared.frontmostApplication?.processIdentifier != pid {
            _ = AXUIElementSetAttributeValue(root, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
            if NSWorkspace.shared.frontmostApplication?.processIdentifier != pid {
                _ = NSRunningApplication(processIdentifier: pid)?.activate(options: [])
            }
        }
        for _ in 0..<15 {
            try check(session: ticket)
            if isFrontWindow(state) {
                try check(window: state.window)
                return
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw PatosFailure.message("无法确认目标窗口已聚焦，请重新读取窗口。")
    }

    private func rejectSecureInput(_ pid: pid_t, at point: CGPoint? = nil) throws {
        let root = AXUIElementCreateApplication(pid)
        let focused = element(root, kAXFocusedUIElementAttribute)
        var hit: AXUIElement?
        if let point {
            _ = AXUIElementCopyElementAtPosition(root, Float(point.x), Float(point.y), &hit)
        }
        guard !IsSecureEventInputEnabled(),
              ![focused, hit].compactMap({ $0 }).contains(where: { string($0, kAXSubroleAttribute) == kAXSecureTextFieldSubrole }) else {
            throw PatosFailure.message("当前为密码或系统保护的输入区域。")
        }
    }

    private func keyboardTarget(_ state: Snapshot, needsField: Bool, session ticket: UUID) async throws -> pid_t {
        let pid = state.window.pid
        let root = AXUIElementCreateApplication(pid)
        func hasWindowFocus() -> Bool {
            if let window = state.axWindow, let focus = element(root, kAXFocusedWindowAttribute) ?? element(root, kAXMainWindowAttribute),
               CFEqual(window, focus) { return true }
            return isFrontWindow(state)
        }
        if !hasWindowFocus() || (needsField && element(root, kAXFocusedUIElementAttribute) == nil) {
            try await activate(state, session: ticket)
        }
        try rejectSecureInput(pid)
        guard !needsField || element(root, kAXFocusedUIElementAttribute) != nil else {
            throw PatosFailure.message("应用未提供输入框焦点。根据最新截图使用 type_image 来聚焦明确的输入框并输入。")
        }
        return pid
    }

    private func postText(_ text: String, to pid: pid_t) throws {
        let source = try eventSource()
        for character in text {
            let units = Array(String(character).utf16)
            for down in [true, false] {
                guard let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else {
                    throw PatosFailure.message("无法创建文本输入事件。")
                }
                event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                event.postToPid(pid)
            }
        }
    }

    private func guide(to point: CGPoint, session ticket: UUID) async throws {
        try check(session: ticket)
        pointerFeedback?.cancel()
        pointerFeedback = nil
        setPointerPressed(false)
        guard let from = pointerPoint, pointer?.isVisible == true else {
            placePointer(at: point)
            return
        }
        let dx = point.x - from.x, dy = point.y - from.y
        let distance = hypot(dx, dy)
        guard distance > 3 else {
            placePointer(at: point)
            return
        }

        let milliseconds = Int(min(212, max(78, 60 + distance * 0.23)))
        if startPointerFlight(from: from, to: point, milliseconds: milliseconds, curved: true) {
            defer { pointerFlight.stop() }
            try await Task.sleep(for: .milliseconds(milliseconds))
            try check(session: ticket)
            placePointer(at: point)
            return
        }
        placePointer(at: point)
    }

    private func startPointerFlight(from: CGPoint, to: CGPoint, milliseconds: Int, curved: Bool) -> Bool {
        guard let sprite = pointerContent?.rootView.sprite,
              pointerFlight.start(sprite: sprite, from: from, to: to,
                                  duration: Double(milliseconds) / 1000, curved: curved) else { return false }
        pointer?.orderOut(nil)
        return true
    }

    private func keepPointer(in window: DesktopWindow, session ticket: UUID) async throws {
        if pointer?.isVisible == true, let pointerPoint, window.contains(pointerPoint) { return }
        for screen in NSScreen.screens {
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { continue }
            let visible = window.frame.intersection(CGDisplayBounds(id.uint32Value))
            guard !visible.isEmpty else { continue }
            let point = CGPoint(x: visible.minX + min(24, visible.width / 2),
                                y: visible.minY + min(34, visible.height / 2))
            try await guide(to: point, session: ticket)
            return
        }
    }

    private func placePointer(at point: CGPoint) {
        let panel: NSPanel
        if let pointer { panel = pointer }
        else {
            guard let file = Bundle.main.url(forResource: "DuckPointer", withExtension: "png"),
                  let sprite = NSImage(contentsOf: file) else { return }
            let size = DuckPointer.canvas
            panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: size, height: size),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.ignoresMouseEvents = true
            panel.hidesOnDeactivate = false
            panel.level = .statusBar
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            let content = NSHostingView(rootView: DuckPointer(sprite: sprite, pressed: false))
            panel.contentView = content
            pointer = panel
            pointerContent = content
        }
        pointerPoint = point
        let origin = CGPoint(x: point.x - DuckPointer.inset - DuckPointer.tip.x,
                             y: (NSScreen.screens.first?.frame.maxY ?? 0) - point.y - DuckPointer.canvas +
                                 DuckPointer.inset + DuckPointer.tip.y)
        panel.setFrameOrigin(origin)
        if !panel.isVisible { panel.orderFrontRegardless() }
    }

    private func flashPointer() {
        guard pointer?.isVisible == true else { return }
        setPointerPressed(true)
        pointerFeedback?.cancel()
        pointerFeedback = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(650)) } catch { return }
            self?.setPointerPressed(false)
            self?.pointerFeedback = nil
        }
    }

    private func setPointerPressed(_ pressed: Bool) {
        guard let content = pointerContent, content.rootView.pressed != pressed else { return }
        content.rootView = DuckPointer(sprite: content.rootView.sprite, pressed: pressed)
    }

    private func value(_ node: AXUIElement, _ key: String) -> CFTypeRef? {
        var result: CFTypeRef?
        return AXUIElementCopyAttributeValue(node, key as CFString, &result) == .success ? result : nil
    }

    private func element(_ node: AXUIElement, _ key: String) -> AXUIElement? {
        guard let result = value(node, key), CFGetTypeID(result) == AXUIElementGetTypeID() else { return nil }
        return (result as! AXUIElement)
    }

    private func string(_ node: AXUIElement, _ key: String) -> String? { value(node, key) as? String }

    private func actionNames(_ node: AXUIElement) -> [String] {
        var names: CFArray?
        return AXUIElementCopyActionNames(node, &names) == .success ? (names as? [String] ?? []) : []
    }

    private func frame(_ node: AXUIElement) -> CGRect? {
        bounds(position: value(node, kAXPositionAttribute), size: value(node, kAXSizeAttribute))
    }

    private func bounds(position: CFTypeRef?, size: CFTypeRef?) -> CGRect? {
        guard let position, CFGetTypeID(position) == AXValueGetTypeID(),
              let dimensions = size, CFGetTypeID(dimensions) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &point),
              AXValueGetValue(dimensions as! AXValue, .cgSize, &size),
              point.x.isFinite, point.y.isFinite, size.width.isFinite, size.height.isFinite,
              abs(point.x) < 100_000, abs(point.y) < 100_000, size.width > 0, size.height > 0,
              size.width < 100_000, size.height < 100_000 else { return nil }
        return CGRect(origin: point, size: size)
    }
}
