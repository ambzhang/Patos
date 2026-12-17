import AppKit
import ImageIO
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

enum ComposerImport {
    static let maxCount = 6
    private static let maxBytes = 12 * 1024 * 1024

    static let fileReadingOptions: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]

    static func clipboardImageData(_ board: NSPasteboard) -> Data? {
        board.data(forType: .png) ?? board.data(forType: .tiff) ??
            board.data(forType: NSPasteboard.PasteboardType(UTType.jpeg.identifier)) ??
            NSImage(pasteboard: board)?.tiffRepresentation
    }

    static func canPasteAttachment(from board: NSPasteboard) -> Bool {
        board.canReadObject(forClasses: [NSURL.self], options: fileReadingOptions) ||
            board.canReadObject(forClasses: [NSImage.self], options: nil) ||
            board.availableType(from: [.png, .tiff, NSPasteboard.PasteboardType(UTType.jpeg.identifier)]) != nil
    }

    static func file(_ url: URL) throws -> DraftAttachment {
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentTypeKey])
        guard info.isRegularFile == true else { throw PatosFailure.message("请选择文件。") }
        guard let size = info.fileSize, size <= maxBytes else {
            throw PatosFailure.message("\(url.lastPathComponent) 超过单个附件的 12 MB 上限。")
        }
        let bytes = try Data(contentsOf: url)
        guard bytes.count <= maxBytes else { throw PatosFailure.message("附件不能超过 12 MB。") }
        let type = info.contentType ?? UTType(filenameExtension: url.pathExtension) ?? .data
        let name = url.lastPathComponent
        if type.conforms(to: .image), let source = CGImageSourceCreateWithData(bytes as CFData, nil) {
            return try image(source, name: name)
        }
        let excerpt: String?
        if type.conforms(to: .pdf), let document = PDFDocument(data: bytes) {
            excerpt = (0..<min(12, document.pageCount)).compactMap {
                document.page(at: $0)?.string.map { String($0.prefix(6_000)) }
            }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        } else if !bytes.contains(0) {
            excerpt = String(data: Data(bytes.prefix(36_000)), encoding: .utf8) ??
                String(data: Data(bytes.prefix(36_000).dropLast(1)), encoding: .utf8)
        } else {
            excerpt = nil
        }
        let text = excerpt.flatMap { $0.isEmpty ? nil : String($0.prefix(14_000)) }
        let item = ConversationAttachment(id: UUID(), name: name, fileName: name,
                                          contentType: type.preferredMIMEType ?? "application/octet-stream",
                                          image: false, excerpt: text)
        return DraftAttachment(attachment: item, bytes: bytes)
    }

    static func clipboardImage(_ bytes: Data) throws -> DraftAttachment {
        guard let source = CGImageSourceCreateWithData(bytes as CFData, nil) else {
            throw PatosFailure.message("无法读取剪贴板里的图片。")
        }
        return try image(source, name: "截图.png")
    }

    private static func image(_ source: CGImageSource, name: String) throws -> DraftAttachment {
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 2048
        ] as CFDictionary
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options),
              let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]),
              data.count <= maxBytes else {
            throw PatosFailure.message("无法转换图片或转换结果超过 12 MB。")
        }
        return DraftAttachment(attachment: ConversationAttachment(id: UUID(), name: name, fileName: "image.png",
                               contentType: "image/png", image: true, excerpt: nil), bytes: data)
    }
}

struct ComposerTextEditor: NSViewRepresentable {
    @Binding var text: String
    let palette: PatosPalette
    let onPasteAttachment: (NSPasteboard) -> Bool
    let onSend: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true

        let editor = AttachmentTextView(frame: .zero)
        editor.delegate = context.coordinator
        editor.drawsBackground = false
        editor.isRichText = false
        editor.importsGraphics = false
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isVerticallyResizable = true
        editor.isHorizontallyResizable = false
        editor.autoresizingMask = [.width]
        editor.textContainer?.widthTracksTextView = true
        editor.textContainer?.lineFragmentPadding = 0
        editor.textContainerInset = NSSize(width: 11, height: 9)
        editor.font = NSFont.systemFont(ofSize: 13)
        editor.textColor = .labelColor
        editor.setAccessibilityLabel("任务输入")
        editor.setAccessibilityPlaceholderValue(AttachmentTextView.placeholder)
        editor.setAccessibilityIdentifier("patos-composer")
        scrollView.documentView = editor
        return scrollView
    }

    func updateNSView(_ view: NSScrollView, context: Context) {
        context.coordinator.owner = self
        guard let editor = view.documentView as? AttachmentTextView else { return }
        if !editor.hasMarkedText(), editor.string != text { editor.string = text }
        editor.placeholderColor = NSColor(palette.muted)
        editor.onSend = onSend
        editor.onPasteAttachment = onPasteAttachment
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var owner: ComposerTextEditor
        init(_ owner: ComposerTextEditor) { self.owner = owner }

        func textDidChange(_ notification: Notification) {
            if let editor = notification.object as? NSTextView { owner.text = editor.string }
        }
    }
}

private final class AttachmentTextView: NSTextView {
    static let placeholder = "描述你想完成的任务"

    var placeholderColor: NSColor = .placeholderTextColor {
        didSet {
            if placeholderColor != oldValue { needsDisplay = true }
        }
    }
    var onPasteAttachment: ((NSPasteboard) -> Bool)?
    var onSend: (() -> Void)?

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard window?.firstResponder !== self, !hasMarkedText(), string.isEmpty else { return }
        (Self.placeholder as NSString).draw(at: textContainerOrigin, withAttributes: [
            .font: font ?? NSFont.systemFont(ofSize: 13),
            .foregroundColor: placeholderColor
        ])
    }

    override func becomeFirstResponder() -> Bool {
        needsDisplay = true
        return super.becomeFirstResponder()
    }

    override func resignFirstResponder() -> Bool {
        needsDisplay = true
        return super.resignFirstResponder()
    }

    private func isReturn(_ event: NSEvent) -> Bool {
        event.keyCode == 36 || event.keyCode == 76
    }

    private func insertCommandNewline(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        guard window?.firstResponder === self, isReturn(event), modifiers == .command,
              !hasMarkedText() else { return false }
        insertNewline(nil)
        return true
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        insertCommandNewline(event) || super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if insertCommandNewline(event) { return }
        if isReturn(event), event.modifierFlags.intersection([.command, .shift, .option, .control]).isEmpty,
           !hasMarkedText(), let onSend {
            if !event.isARepeat { onSend() }
            return
        }
        super.keyDown(with: event)
    }

    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] {
        super.readablePasteboardTypes + [.fileURL, .png, .tiff, NSPasteboard.PasteboardType(UTType.jpeg.identifier)]
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(paste(_:)), ComposerImport.canPasteAttachment(from: .general) {
            return isEditable
        }
        return super.validateUserInterfaceItem(item)
    }

    override func paste(_ sender: Any?) {
        if onPasteAttachment?(NSPasteboard.general) == true { return }
        super.paste(sender)
    }
}

struct DraftAttachmentChip: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.patosBackground) private var background
    @Binding var draft: DraftAttachment
    let remove: () -> Void

    var body: some View {
        HStack(spacing: 7) {
            if draft.attachment.image, let image = NSImage(data: draft.bytes) {
                Image(nsImage: image).resizable().scaledToFill().frame(width: 30, height: 30)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
            } else {
                Image(systemName: "doc").frame(width: 20)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(draft.attachment.name).font(.caption.weight(.medium)).lineLimit(1)
                Button {
                    draft.attachment.canDelegate.toggle()
                } label: {
                    Label(draft.attachment.canDelegate ? "可分派" : "仅主 Agent",
                          systemImage: draft.attachment.canDelegate ? "person.2" : "lock")
                        .font(.caption2)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("切换附件是否允许分派给子 Agent")
            }
            Button(action: remove) { Image(systemName: "xmark.circle.fill") }
                .buttonStyle(.borderless)
                .accessibilityLabel("移除附件 \(draft.attachment.name)")
        }
        .padding(6)
        .background { PatosGlassSurface(palette: PatosPalette(dark: scheme == .dark, background: background), radius: 8) }
    }
}

struct SentAttachmentView: View {
    let attachment: ConversationAttachment
    let directory: URL
    let onIssue: (String) -> Void

    var body: some View {
        let url = attachment.fileURL(in: directory)
        VStack(alignment: .leading, spacing: 5) {
            if attachment.image, let image = NSImage(contentsOf: url) {
                Image(nsImage: image).resizable().scaledToFit()
                    .frame(maxWidth: 200, maxHeight: 130)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .accessibilityLabel(attachment.name)
            }
            LocalFileLink(file: MessageLocalFile(name: attachment.name, url: url),
                          symbol: attachment.image ? "photo" : "doc", onIssue: onIssue)
        }
        .font(.caption)
    }
}

struct LocalFileLink: View {
    let file: MessageLocalFile
    var symbol = "doc"
    let onIssue: (String) -> Void

    var body: some View {
        if MessageLocalFile.isRegularFile(file.url) {
            Link(destination: file.url) {
                Label {
                    Text(file.name).underline().lineLimit(1).truncationMode(.middle)
                } icon: {
                    Image(systemName: symbol)
                }
            }
            .help(file.url.path)
            .accessibilityHint("使用系统默认应用打开文件")
            .environment(\.openURL, OpenURLAction { link in
                LocalFileAction.open(link, onIssue: onIssue)
                return .handled
            })
            .contextMenu {
                Button("在 Finder 中显示") {
                    LocalFileAction.reveal(file.url, onIssue: onIssue)
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 2) {
                Label(file.name, systemImage: symbol).lineLimit(1).truncationMode(.middle)
                Text("文件已移动或删除")
            }
            .foregroundStyle(.secondary)
            .help(file.url.path)
        }
    }
}

enum LocalFileAction {
    static func open(_ url: URL, onIssue: (String) -> Void) {
        guard let file = available(url, onIssue: onIssue) else { return }
        if !NSWorkspace.shared.open(file) { onIssue("无法打开文件。\n\(file.path)") }
    }

    static func reveal(_ url: URL, onIssue: (String) -> Void) {
        guard let file = available(url, onIssue: onIssue) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([file])
    }

    private static func available(_ url: URL, onIssue: (String) -> Void) -> URL? {
        guard let file = MessageLocalFile.localURL(url) else {
            onIssue("无法打开此文件链接。\n\(url.absoluteString)")
            return nil
        }
        guard MessageLocalFile.isRegularFile(file) else {
            onIssue("找不到或无法访问文件。\n\(file.path)")
            return nil
        }
        return file
    }
}
