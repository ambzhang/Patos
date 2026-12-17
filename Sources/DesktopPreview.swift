import AppKit
import CoreImage
import ScreenCaptureKit
import SwiftUI

@MainActor
final class DesktopPreview {
    private let width: CGFloat = 270
    private let height: CGFloat = 178
    private var panel: NSPanel?
    private var content: NSHostingView<PreviewCard>?
    private var stream: SCStream?
    private var receiver: WindowFrames?
    private var streamStart: Task<Void, Never>?
    private var target: DesktopWindow?
    private var name = ""
    private var generation = UUID()

    func show(_ window: DesktopWindow, name: String) {
        if let target, target.id == window.id && target.pid == window.pid && target.frame == window.frame { return }
        stopStream()
        target = window
        self.name = name
        if panel == nil {
            let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.title = "Patos 桌面控制预览"
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.level = .floating
            panel.hasShadow = true
            panel.hidesOnDeactivate = false
            panel.ignoresMouseEvents = true
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            let content = NSHostingView(rootView: PreviewCard(title: name, image: nil, hasPermission: DesktopControl.screenAuthorized))
            panel.contentView = content
            self.panel = panel
            self.content = content
            if let screen = NSApp.keyWindow?.screen ?? NSScreen.main ?? NSScreen.screens.first {
                let visible = screen.visibleFrame
                panel.setFrameOrigin(NSPoint(x: visible.maxX - width - 22, y: visible.maxY - height - 20))
            }
            panel.orderFrontRegardless()
        }
        update(nil)
    }

    @available(macOS 14.0, *)
    func attach(image: CGImage, filter: SCContentFilter) {
        guard let target else { return }
        update(image)
        guard stream == nil else { return }

        let configuration = SCStreamConfiguration()
        let scale = min(1, 460 / max(target.frame.width, target.frame.height))
        configuration.width = max(1, Int((target.frame.width * scale).rounded()))
        configuration.height = max(1, Int((target.frame.height * scale).rounded()))
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 8)
        configuration.queueDepth = 3
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.showsCursor = false
        configuration.ignoreShadowsSingleWindow = true
        configuration.ignoreGlobalClipSingleWindow = true

        let ticket = generation
        let receiver = WindowFrames { [weak self] frame in
            guard let self, self.generation == ticket else { return }
            self.update(frame)
        }
        let stream = SCStream(filter: filter, configuration: configuration, delegate: nil)
        do {
            try stream.addStreamOutput(receiver, type: .screen, sampleHandlerQueue: WindowFrames.queue)
        } catch { return }

        self.stream = stream
        self.receiver = receiver
        streamStart = Task { [weak self] in
            do {
                try await stream.startCapture()
                if Task.isCancelled || self?.generation != ticket {
                    try? await stream.stopCapture()
                }
            } catch {
                if self?.generation == ticket {
                    self?.stream = nil
                    self?.receiver = nil
                }
            }
        }
    }

    func close() {
        stopStream()
        target = nil
        panel?.orderOut(nil)
        panel = nil
        content = nil
    }

    private func stopStream() {
        generation = UUID()
        streamStart?.cancel()
        streamStart = nil
        if let stream {
            if let receiver { try? stream.removeStreamOutput(receiver, type: .screen) }
            Task { try? await stream.stopCapture() }
        }
        stream = nil
        receiver = nil
    }

    private func update(_ image: CGImage?) {
        content?.rootView = PreviewCard(title: name, image: image, hasPermission: DesktopControl.screenAuthorized)
    }
}

private final class WindowFrames: NSObject, SCStreamOutput {
    static let queue = DispatchQueue(label: "local.petos.desktop-preview")
    private let context = CIContext()
    private let deliver: @MainActor (CGImage) -> Void

    init(deliver: @escaping @MainActor (CGImage) -> Void) { self.deliver = deliver }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sample.isValid,
              let pixelBuffer = sample.imageBuffer,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let state = attachments.first?[.status] as? Int, state == SCFrameStatus.complete.rawValue else { return }
        let image = CIImage(cvPixelBuffer: pixelBuffer)
        guard let frame = context.createCGImage(image, from: image.extent) else { return }
        Task { @MainActor in deliver(frame) }
    }
}

struct PreviewCard: View {
    @AppStorage("patos.background") private var background = PatosBackground.silverCobalt
    @AppStorage("patos.appearance") private var appearance = PatosAppearance.system
    @Environment(\.colorScheme) private var scheme
    let title: String
    let image: CGImage?
    let hasPermission: Bool

    var body: some View {
        let palette = PatosPalette(dark: (appearance.colorScheme ?? scheme) == .dark, background: background)
        VStack(spacing: 0) {
            HStack(spacing: 7) {
                Circle().fill(palette.green).frame(width: 6, height: 6)
                    .accessibilityHidden(true)
                Text(title.isEmpty ? "桌面控制" : title)
                    .font(.caption.weight(.semibold)).lineLimit(1)
                Spacer(minLength: 8)
                Image(systemName: "macwindow").font(.caption)
                    .accessibilityLabel("桌面控制预览")
            }
            .foregroundStyle(palette.bodyInk)
            .padding(.horizontal, 12).frame(height: 29)
            ZStack {
                palette.canvas
                if let image {
                    Image(decorative: image, scale: 1)
                        .resizable().scaledToFit()
                        .accessibilityLabel("目标窗口画面")
                } else {
                    Text(hasPermission ? "正在读取窗口" : "需要屏幕录制权限")
                        .font(.caption).foregroundStyle(palette.muted)
                }
            }
        }
        .background(palette.toolbar)
        .clipShape(RoundedRectangle(cornerRadius: 11))
        .overlay { RoundedRectangle(cornerRadius: 11).strokeBorder(palette.separator) }
        .accessibilityIdentifier("patos-desktop-preview")
    }
}
