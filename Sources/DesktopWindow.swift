import AppKit
import ApplicationServices
import Darwin
import ScreenCaptureKit

struct DesktopWindow: Equatable {
    let id: CGWindowID
    let pid: pid_t
    let frame: CGRect
    let title: String

    static func visible(for pid: pid_t) -> [Self] {
        let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        return rows.compactMap { row in
            guard (row[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
                  (row[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let id = (row[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let bounds = row[kCGWindowBounds as String] as? [String: CGFloat],
                  let x = bounds["X"], let y = bounds["Y"], let width = bounds["Width"], let height = bounds["Height"],
                  width >= 16, height >= 16 else { return nil }
            return Self(id: id, pid: pid, frame: CGRect(x: x, y: y, width: width, height: height),
                        title: row[kCGWindowName as String] as? String ?? "")
        }
    }

    func contains(_ point: CGPoint) -> Bool {
        frame.contains(point) && NSScreen.screens.contains { screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return false }
            return CGDisplayBounds(number.uint32Value).contains(point)
        }
    }

    func screenPoint(pixel: CGPoint, size: CGSize) throws -> CGPoint {
        guard CGRect(origin: .zero, size: size).contains(pixel) else { throw PatosFailure.message("坐标超出本次截图。") }
        return CGPoint(x: frame.minX + (pixel.x + 0.5) * frame.width / size.width,
                       y: frame.minY + (pixel.y + 0.5) * frame.height / size.height)
    }
}

@MainActor
final class DesktopWindowCapture {
    private var selection: DesktopWindow?
    private var filter: SCContentFilter?

    func reset() {
        filter = nil
        selection = nil
    }

    @available(macOS 14.0, *)
    func capture(_ target: DesktopWindow) async throws -> (image: CGImage, filter: SCContentFilter) {
        let captureFilter: SCContentFilter
        if let selection, selection.id == target.id, selection.pid == target.pid, selection.frame == target.frame,
           let filter {
            captureFilter = filter
        } else {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            guard let window = content.windows.first(where: { $0.windowID == target.id && $0.owningApplication?.processID == target.pid }),
                  window.frame == target.frame else { throw PatosFailure.message("截图前窗口位置发生变化。") }
            try Task.checkCancellation()
            captureFilter = SCContentFilter(desktopIndependentWindow: window)
            selection = target
            filter = captureFilter
        }
        let frame = target.frame
        let scale = min(CGFloat(captureFilter.pointPixelScale), 1440 / max(frame.width, frame.height))
        let configuration = SCStreamConfiguration()
        configuration.width = max(1, Int((frame.width * scale).rounded()))
        configuration.height = max(1, Int((frame.height * scale).rounded()))
        configuration.showsCursor = false
        configuration.ignoreShadowsSingleWindow = true
        configuration.ignoreGlobalClipSingleWindow = true
        do {
            let image = try await SCScreenshotManager.captureImage(contentFilter: captureFilter, configuration: configuration)
            return (image, captureFilter)
        } catch {
            reset()
            throw error
        }
    }
}

enum DesktopWindowInput {
    // AppKit needs a window-relative location for the directed down event.
    // Resolve this optional WindowServer entry at runtime so AX remains usable on other systems.
    private typealias SetWindowLocation = @convention(c) (CGEvent, CGPoint) -> Void
    private static let setWindowLocation: SetWindowLocation? = {
        guard let image = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY | RTLD_LOCAL),
              let address = dlsym(image, "CGEventSetWindowLocation") else { return nil }
        return unsafeBitCast(address, to: SetWindowLocation.self)
    }()

    static var supported: Bool { setWindowLocation != nil }

    static func mouse(_ type: NSEvent.EventType, at point: CGPoint, in window: DesktopWindow,
                      number: Int, button: DesktopMouseButton = .left, count: Int = 1) throws -> CGEvent {
        guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: Int(window.id), context: nil,
                          eventNumber: number, clickCount: count, pressure: 1)?.cgEvent?.copy() else {
            throw PatosFailure.message("无法构建目标窗口的鼠标事件。")
        }
        switch button {
        case .left: event.setIntegerValueField(.mouseEventButtonNumber, value: Int64(CGMouseButton.left.rawValue))
        case .right: event.setIntegerValueField(.mouseEventButtonNumber, value: Int64(CGMouseButton.right.rawValue))
        case .middle: event.setIntegerValueField(.mouseEventButtonNumber, value: Int64(CGMouseButton.center.rawValue))
        }
        try address(event, point: point, window: window)
        return event
    }

    static func scroll(at point: CGPoint, in window: DesktopWindow, number: Int,
                       dx: Int, dy: Int, source: CGEventSource) throws -> CGEvent {
        // Preserve AppKit's underlying window number while adding scroll-wheel fields.
        let event = try mouse(.mouseMoved, at: point, in: window, number: number)
        guard let wheel = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                                 wheel1: Int32(dy), wheel2: Int32(dx), wheel3: 0) else {
            throw PatosFailure.message("无法创建窗口滚动事件。")
        }
        event.type = .scrollWheel
        for field: CGEventField in [.scrollWheelEventDeltaAxis1, .scrollWheelEventDeltaAxis2,
                                    .scrollWheelEventPointDeltaAxis1, .scrollWheelEventPointDeltaAxis2,
                                    .scrollWheelEventIsContinuous] {
            event.setIntegerValueField(field, value: wheel.getIntegerValueField(field))
        }
        for field: CGEventField in [.scrollWheelEventFixedPtDeltaAxis1, .scrollWheelEventFixedPtDeltaAxis2] {
            event.setDoubleValueField(field, value: wheel.getDoubleValueField(field))
        }
        return event
    }

    static func address(_ event: CGEvent, point: CGPoint, window: DesktopWindow) throws {
        guard let setWindowLocation else { throw PatosFailure.message("当前系统无法投递窗口坐标事件。可继续使用辅助功能控件。") }
        event.location = point
        event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(window.id))
        event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(window.id))
        // Window-directed mouse event subtype used by AppKit.
        event.setIntegerValueField(.mouseEventSubtype, value: 3)
        setWindowLocation(event, CGPoint(x: point.x - window.frame.minX, y: point.y - window.frame.minY))
    }
}

enum DesktopKey {
    private static let codes: [String: UInt16] = [
        "a":0, "s":1, "d":2, "f":3, "h":4, "g":5, "z":6, "x":7, "c":8, "v":9, "b":11,
        "q":12, "w":13, "e":14, "r":15, "y":16, "t":17, "1":18, "2":19, "3":20, "4":21,
        "6":22, "5":23, "equal":24, "9":25, "7":26, "minus":27, "8":28, "0":29, "o":31,
        "u":32, "i":34, "p":35, "return":36, "enter":36, "l":37, "j":38, "k":40, "n":45, "m":46,
        "tab":48, "space":49, "backspace":51, "escape":53, "esc":53,
        "home":115, "pageup":116, "delete":117, "end":119, "pagedown":121, "left":123, "right":124, "down":125, "up":126
    ]

    static func events(_ chord: String, source: CGEventSource) throws -> [CGEvent] {
        var parts = chord.lowercased().split(separator: "+", omittingEmptySubsequences: false)
        guard let key = parts.popLast(), let code = codes[String(key)] else { throw PatosFailure.message("不支持的按键组合。") }
        var flags: CGEventFlags = []
        for part in parts {
            switch part {
            case "cmd", "command", "super": flags.insert(.maskCommand)
            case "ctrl", "control": flags.insert(.maskControl)
            case "shift": flags.insert(.maskShift)
            case "option", "alt": flags.insert(.maskAlternate)
            default: throw PatosFailure.message("不支持的按键修饰符。")
            }
        }
        return [true, false].compactMap { down in
            let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
            event?.flags = flags
            return event
        }
    }
}
