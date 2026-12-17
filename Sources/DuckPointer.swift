import SwiftUI

struct DuckPointer: View {
    static let size: CGFloat = 52
    static let tip = CGPoint(x: 3.3, y: 2.9)
    static let canvas: CGFloat = 80
    static let inset: CGFloat = 14

    let sprite: NSImage
    let pressed: Bool

    var body: some View {
        ZStack(alignment: .topLeading) {
            Image(nsImage: sprite)
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .frame(width: Self.size, height: Self.size)
                .shadow(color: Color.black.opacity(0.4), radius: 2, y: 1)
                .offset(x: Self.inset, y: Self.inset)
            if pressed {
                Circle()
                    .stroke(Color(red: 0.68, green: 0.98, blue: 0.86), lineWidth: 2)
                    .frame(width: 22, height: 22)
                    .shadow(color: .black.opacity(0.65), radius: 2)
                    .offset(x: Self.inset + Self.tip.x - 11, y: Self.inset + Self.tip.y - 11)
            }
        }
        .frame(width: Self.canvas, height: Self.canvas, alignment: .topLeading)
        .accessibilityHidden(true)
    }
}

@MainActor
final class DuckPointerFlight {
    private var panels: [NSPanel] = []

    func start(sprite: NSImage, from: CGPoint, to: CGPoint, duration: TimeInterval, curved: Bool) -> Bool {
        stop()
        guard let bitmap = sprite.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let top = NSScreen.screens.first?.frame.maxY else { return false }
        let dx = to.x - from.x, dy = to.y - from.y
        let distance = max(1, hypot(dx, dy))
        let bend = curved ? min(24, distance * 0.055) : 0
        let points = (0...24).map { index -> CGPoint in
            let time = CGFloat(index) / 24
            let progress = curved ? time * time * (3 - 2 * time) : time
            let bow = sin(.pi * progress) * bend
            return CGPoint(x: from.x + dx * progress - dy / distance * bow,
                           y: top - (from.y + dy * progress + dx / distance * bow))
        }
        let margin = DuckPointer.size + bend + 4
        let pathBounds = CGRect(x: min(from.x, to.x), y: top - max(from.y, to.y),
                                width: abs(dx), height: abs(dy)).insetBy(dx: -margin, dy: -margin)

        for screen in NSScreen.screens {
            let viewport = pathBounds.intersection(screen.frame).integral
            guard !viewport.isEmpty else { continue }
            let panel = NSPanel(contentRect: viewport, styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: false)
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.level = .statusBar
            panel.hasShadow = false
            panel.ignoresMouseEvents = true
            panel.hidesOnDeactivate = false
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]

            let surface = NSView(frame: NSRect(origin: .zero, size: viewport.size))
            surface.wantsLayer = true
            surface.layer?.masksToBounds = true
            let layer = CALayer()
            layer.contents = bitmap
            layer.contentsGravity = .resizeAspect
            layer.contentsScale = screen.backingScaleFactor
            layer.bounds = CGRect(x: 0, y: 0, width: DuckPointer.size, height: DuckPointer.size)
            layer.anchorPoint = CGPoint(x: DuckPointer.tip.x / DuckPointer.size, y: 1 - DuckPointer.tip.y / DuckPointer.size)
            surface.layer?.addSublayer(layer)
            panel.contentView = surface
            panel.orderFrontRegardless()
            panels.append(panel)

            let positions = points.map { CGPoint(x: $0.x - viewport.minX, y: $0.y - viewport.minY) }
            let animation = CAKeyframeAnimation(keyPath: "position")
            animation.values = positions.map { NSValue(point: $0) }
            animation.calculationMode = .linear
            animation.duration = duration
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.position = positions[positions.count - 1]
            layer.add(animation, forKey: "travel")
            CATransaction.commit()
        }
        return !panels.isEmpty
    }

    func stop() {
        for panel in panels { panel.orderOut(nil) }
        panels.removeAll()
    }
}
