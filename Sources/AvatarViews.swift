import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

struct AgentAvatarView: View {
    let appearance: AgentAppearance
    let size: CGFloat
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let palette = PatosPalette(dark: scheme == .dark)
        let tone = palette.agent(appearance.tint)
        ZStack {
            Circle().fill(LinearGradient(colors: [tone.accent.opacity(reduceTransparency ? 0.35 : 0.22), tone.fill],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
            if let data = appearance.image, let picture = NSImage(data: data) {
                Image(nsImage: picture).resizable().scaledToFill().frame(width: size, height: size)
            } else {
                Image(systemName: appearance.preset.symbol)
                    .font(.system(size: size * 0.44, weight: .semibold))
                    .foregroundStyle(tone.accent)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay { Circle().strokeBorder(tone.accent.opacity(0.65)) }
        .accessibilityHidden(true)
    }
}

struct AgentAppearancePicker: View {
    @Binding var appearance: AgentAppearance
    @Binding var expanded: Bool
    @Environment(\.colorScheme) private var scheme
    @State private var issue: String?

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 11) {
                HStack(spacing: 8) {
                    ForEach(AvatarPreset.allCases) { preset in
                        let selected = appearance.image == nil && appearance.preset == preset
                        Button {
                            appearance.preset = preset
                            appearance.image = nil
                            issue = nil
                        } label: {
                            AgentAvatarView(appearance: AgentAppearance(preset: preset, tint: appearance.tint), size: 34)
                                .padding(3)
                                .overlay { Circle().strokeBorder(selected ? Color.accentColor : .clear, lineWidth: 2) }
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .help(preset.title)
                        .accessibilityLabel("头像：\(preset.title)")
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
                HStack(spacing: 9) {
                    Text("头像颜色").font(.caption)
                    ForEach(AgentTint.allCases) { tint in
                        let color = PatosPalette(dark: scheme == .dark).agent(tint).accent
                        Button {
                            appearance.tint = tint
                        } label: {
                            Circle().fill(color).frame(width: 18, height: 18)
                                .padding(3)
                                .overlay { Circle().strokeBorder(tint == appearance.tint ? color : .clear, lineWidth: 2) }
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .help(tint.title)
                        .accessibilityLabel("头像颜色：\(tint.title)")
                        .accessibilityAddTraits(tint == appearance.tint ? .isSelected : [])
                    }
                }
                Button(action: chooseImage) { Label("导入头像图片", systemImage: "photo") }
                if let issue { Text(issue).font(.caption).foregroundStyle(.orange) }
            }
            .padding(.vertical, 7)
        } label: {
            HStack(spacing: 9) {
                AgentAvatarView(appearance: appearance, size: 27)
                Text("头像与颜色")
                Spacer()
                Text((appearance.image == nil ? appearance.preset.title : "导入图片") + " · " + appearance.tint.title)
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func chooseImage() {
        let panel = PatosFilePanel.make(dark: scheme == .dark)
        panel.message = "选择一张 Agent 头像"
        panel.allowedContentTypes = [.image]
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            appearance.image = try Self.thumbnail(url)
            issue = nil
        } catch {
            issue = error.localizedDescription
        }
    }

    private static func thumbnail(_ url: URL) throws -> Data {
        let metadata = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard metadata.isRegularFile == true, (metadata.fileSize ?? 0) <= 25_000_000 else {
            throw PatosFailure.message("请选择小于 25 MB 的本地图片。")
        }
        let settings = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 224
        ] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, settings),
              let data = NSBitmapImageRep(cgImage: thumbnail).representation(using: .png, properties: [:]) else {
            throw PatosFailure.message("无法读取这张图片。请选用 PNG、JPEG 或其他 macOS 支持的图像格式。")
        }
        return data
    }
}
