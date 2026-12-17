import AppKit
import QuartzCore
import SwiftUI

enum PatosBackground: String, CaseIterable, Identifiable {
    case silverCobalt, mistBlue, sage, dustyRose, sand, lavender

    var id: Self { self }

    var title: String {
        switch self {
        case .silverCobalt: return "银灰钴蓝（默认）"
        case .mistBlue: return "雾霾蓝"
        case .sage: return "鼠尾草绿"
        case .dustyRose: return "灰玫瑰"
        case .sand: return "燕麦米"
        case .lavender: return "灰紫"
        }
    }

    struct Swatches {
        let base: UInt32
        let surface: UInt32
        let edge: UInt32
        let accent: UInt32
    }

    func swatches(dark: Bool) -> Swatches {
        switch (self, dark) {
        case (.silverCobalt, false): return Swatches(base: 0xEFF3F9, surface: 0xF8FAFD, edge: 0xB6C5DA, accent: 0x2254D6)
        case (.silverCobalt, true): return Swatches(base: 0x1B222E, surface: 0x252E3B, edge: 0x516077, accent: 0x9FB9FF)
        case (.mistBlue, true): return Swatches(base: 0x212A34, surface: 0x2A3541, edge: 0x556677, accent: 0xACC4D8)
        case (.mistBlue, false): return Swatches(base: 0xE8EEF2, surface: 0xF4F7F9, edge: 0xA2B3BF, accent: 0x3B5E77)
        case (.sage, true): return Swatches(base: 0x252D29, surface: 0x303A34, edge: 0x53665A, accent: 0xAAC8B2)
        case (.sage, false): return Swatches(base: 0xE7EDE6, surface: 0xF3F7F0, edge: 0xA3B4A5, accent: 0x3E614C)
        case (.dustyRose, true): return Swatches(base: 0x32282D, surface: 0x403339, edge: 0x705965, accent: 0xD7B5C4)
        case (.dustyRose, false): return Swatches(base: 0xF0E7EB, surface: 0xF9F3F5, edge: 0xC0AAB5, accent: 0x734759)
        case (.sand, true): return Swatches(base: 0x2D2926, surface: 0x38322D, edge: 0x6E6054, accent: 0xD1BEAA)
        case (.sand, false): return Swatches(base: 0xEFEAE2, surface: 0xF8F5EE, edge: 0xBBAF9D, accent: 0x6A533E)
        case (.lavender, true): return Swatches(base: 0x2C2835, surface: 0x373244, edge: 0x675D7A, accent: 0xC9BBDC)
        case (.lavender, false): return Swatches(base: 0xECE8F1, surface: 0xF7F3F9, edge: 0xBAAEC8, accent: 0x63517C)
        }
    }
}

enum PatosAppearance: String, CaseIterable, Identifiable {
    case system, light, dark

    var id: Self { self }
    var title: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }
    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

private struct PatosBackgroundKey: EnvironmentKey {
    static let defaultValue: PatosBackground = .silverCobalt
}

extension EnvironmentValues {
    var patosBackground: PatosBackground {
        get { self[PatosBackgroundKey.self] }
        set { self[PatosBackgroundKey.self] = newValue }
    }
}


struct PatosWindowAppearance: NSViewRepresentable {
    let appearance: PatosAppearance
    var divider: NSColor? = nil

    func makeNSView(context: Context) -> HostedAppearanceView { HostedAppearanceView() }

    func updateNSView(_ view: HostedAppearanceView, context: Context) {
        view.style = appearance
        view.dividerColor = divider
        view.applyWindowStyle()
    }

    final class HostedAppearanceView: NSView {
        var style: PatosAppearance = .system
        var dividerColor: NSColor?
        private var dividerLayers: [ObjectIdentifier: CAShapeLayer] = [:]

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let notification = NSSplitView.didResizeSubviewsNotification
            NotificationCenter.default.removeObserver(self, name: notification, object: nil)
            if window != nil {
                NotificationCenter.default.addObserver(self, selector: #selector(splitDidResize(_:)),
                                                       name: notification, object: nil)
            }
            applyWindowStyle()
            DispatchQueue.main.async { [weak self] in self?.applyWindowStyle() }
        }

        func applyWindowStyle() {
            let selected: NSAppearance?
            switch style {
            case .system: selected = nil
            case .light: selected = NSAppearance(named: .aqua)
            case .dark: selected = NSAppearance(named: .darkAqua)
            }
            guard let window else { return }
            if window.appearance?.name != selected?.name { window.appearance = selected }
            guard dividerColor != nil, let content = window.contentView else { return }
            window.titlebarSeparatorStyle = .none
            let splits = verticalSplits(in: content)
            let current = Set(splits.map(ObjectIdentifier.init))
            for key in Array(dividerLayers.keys) where !current.contains(key) {
                dividerLayers.removeValue(forKey: key)?.removeFromSuperlayer()
            }
            splits.forEach(updateDivider)
        }

        private func verticalSplits(in view: NSView) -> [NSSplitView] {
            let nested = view.subviews.flatMap { verticalSplits(in: $0) }
            if let split = view as? NSSplitView, split.isVertical { return [split] + nested }
            return nested
        }

        @objc private func splitDidResize(_ notification: Notification) {
            guard let split = notification.object as? NSSplitView, split.isVertical, split.window === window else { return }
            updateDivider(split)
        }

        private func updateDivider(_ split: NSSplitView) {
            guard let dividerColor else { return }
            split.wantsLayer = true
            guard let backingLayer = split.layer else { return }
            let id = ObjectIdentifier(split)
            let overlay = dividerLayers[id] ?? CAShapeLayer()
            if overlay.superlayer !== backingLayer {
                overlay.zPosition = 10
                backingLayer.addSublayer(overlay)
                dividerLayers[id] = overlay
            }
            let panes = split.arrangedSubviews.filter { !$0.isHidden && !$0.frame.isEmpty }.sorted { $0.frame.minX < $1.frame.minX }
            let path = CGMutablePath()
            for (left, right) in zip(panes, panes.dropFirst()) {
                let gap = right.frame.minX - left.frame.maxX
                if gap > 0, gap <= split.dividerThickness + 1 {
                    path.addRect(CGRect(x: left.frame.maxX, y: 0, width: gap, height: split.bounds.height))
                }
            }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            overlay.frame = split.bounds
            overlay.path = path
            overlay.fillColor = dividerColor.cgColor
            CATransaction.commit()
        }
    }
}

/// The fill lets the canvas show through without adding a backdrop filter to each row.
struct PatosGlassSurface: View {
    let palette: PatosPalette
    var radius: CGFloat = 13
    var showsRim = true
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let opaque = reduceTransparency || contrast == .increased
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        shape.fill(LinearGradient(stops: [
            .init(color: palette.frostedLight.opacity(opaque ? 1 : 0.70), location: 0),
            .init(color: palette.frostedBase.opacity(opaque ? 1 : 0.44), location: 0.58),
            .init(color: palette.frostedShade.opacity(opaque ? 1 : 0.50), location: 1)
        ], startPoint: .topLeading, endPoint: .bottomTrailing))
        .overlay {
            if showsRim {
                shape.strokeBorder(palette.edge.opacity(contrast == .increased ? 1 : 0.58))
                if contrast != .increased {
                    shape.inset(by: 0.8).strokeBorder(
                        LinearGradient(colors: [
                            Color.white.opacity(palette.dark ? 0.16 : 0.92),
                            Color.white.opacity(palette.dark ? 0.03 : 0.60)
                        ], startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 0.75)
                }
            }
        }
        .shadow(color: .black.opacity(showsRim ? (palette.dark ? 0.12 : 0.045) : 0), radius: 3, y: 1)
        .accessibilityHidden(true)
    }
}
