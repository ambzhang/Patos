import AppKit
import SwiftUI

struct SettingsLayout<Sidebar: View, Detail: View, Footer: View>: View {
    let title: String
    let palette: PatosPalette
    var showsFooter = true
    var width: CGFloat = 800
    var sidebarWidth: CGFloat = 218
    @ViewBuilder let sidebar: Sidebar
    @ViewBuilder let detail: Detail
    @ViewBuilder let footer: Footer

    var body: some View {
        VStack(spacing: 0) {
            Text(title)
                .font(.title2.weight(.semibold))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 21)
                .padding(.vertical, 16)
                .background(palette.toolbar)
                .accessibilityAddTraits(.isHeader)
            separator
            HStack(spacing: 0) {
                ScrollView {
                    sidebar
                        .padding(13)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(width: sidebarWidth)
                .background(palette.rail)
                .accessibilityLabel("设置导航")
                Rectangle().fill(palette.separator).frame(width: 1).accessibilityHidden(true)
                detail
            }
            .background(palette.readingSurface)
            if showsFooter {
                separator
                footer
                    .padding(.vertical, 13)
                    .padding(.horizontal, 21)
                    .background(palette.toolbar)
            }
        }
        .frame(width: width, height: 610)
        .foregroundStyle(palette.bodyInk)
        .tint(palette.accent)
    }

    private var separator: some View {
        Rectangle().fill(palette.separator).frame(height: 1).accessibilityHidden(true)
    }
}

struct SettingsDetail<Content: View>: View {
    let palette: PatosPalette
    @ViewBuilder let content: Content

    var body: some View {
        ScrollView {
            content
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 24)
                .padding(.vertical, 20)
        }
    }
}

struct SettingsCard<Content: View>: View {
    let title: String
    let palette: PatosPalette
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            Text(title).font(.headline)
            content
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background { PatosGlassSurface(palette: palette) }
    }
}

struct SettingsField<Content: View>: View {
    let title: String
    let palette: PatosPalette
    @ViewBuilder let content: Content

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Text(title)
                .font(.callout.weight(.medium))
                .foregroundStyle(palette.muted)
                .frame(width: 104, alignment: .leading)
                .padding(.top, 3)
            content.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

extension View {
    func patosDialog(_ palette: PatosPalette) -> some View {
        foregroundStyle(palette.bodyInk)
            .tint(palette.accent)
            .background {
                PatosGlassSurface(palette: palette, radius: 0, showsRim: false)
                    .background(palette.canvas)
            }
    }

    func patosNavigationRow(_ selected: Bool, palette: PatosPalette) -> some View {
        foregroundStyle(selected ? palette.selectionInk : palette.bodyInk)
            .background(selected ? palette.selection : .clear, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
    }
}

@MainActor
enum PatosFilePanel {
    static func make(dark: Bool) -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        return panel
    }
}
