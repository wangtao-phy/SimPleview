import AppKit
import CoreFoundation
import CoreGraphics
import SwiftUI

enum SlideshowPointerStyle: String, CaseIterable {
    case off, red, green, orange, crosshair, baton

    static let preferenceKey = "slideshowPointerStyle"
    static var preferred: Self {
        get { UserDefaults.standard.string(forKey: preferenceKey).flatMap(Self.init(rawValue:)) ?? .off }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: preferenceKey) }
    }

    var title: String {
        switch self {
        case .off: "Slideshow Pointer Off"
        case .red: "Red Pointer Dot"
        case .green: "Green Pointer Dot"
        case .orange: "Orange Pointer Dot"
        case .crosshair: "Pointer Crosshair"
        case .baton: "Pointer Baton"
        }
    }
}

/// 由阅读界面的放映覆盖层持有。SwiftUI 负责把它排在 PDF 之上，包括原生全屏切换期间。
struct SlideshowPointerOverlay: NSViewRepresentable {
    let state: AppState

    func makeNSView(context: Context) -> SlideshowPointerView {
        let view = SlideshowPointerView()
        state.slideshowPointerView = view
        view.changeStyle(state.activeSlideshowPointer)
        return view
    }

    func updateNSView(_ view: SlideshowPointerView, context: Context) {}

    static func dismantleNSView(_ view: SlideshowPointerView, coordinator: ()) {
        view.hideMarker()
    }
}

final class SlideshowPointerView: NSView {
    private static let transparentCursor = NSCursor(
        image: NSImage(size: NSSize(width: 16, height: 16), flipped: false) { _ in true },
        hotSpot: .zero
    )

    private let marker = SlideshowPointerMark(frame: NSRect(x: 0, y: 0, width: 80, height: 80))
    private let batonShaft = CAShapeLayer()
    private var edgeTracking: NSTrackingArea?
    private var previousCursor: NSCursor?
    private var restoresCursorRects = false
    private var cursorObserver: CFRunLoopObserver?
    private var didHideDisplayCursor = false

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = true
        batonShaft.fillColor = NSColor(srgbRed: 1, green: 0.81, blue: 0.42, alpha: 1).cgColor
        batonShaft.strokeColor = NSColor.black.cgColor
        batonShaft.lineWidth = 2
        batonShaft.lineJoin = .round
        batonShaft.actions = ["hidden": NSNull(), "bounds": NSNull(), "position": NSNull()]
        batonShaft.isHidden = true
        layer?.addSublayer(batonShaft)
        marker.wantsLayer = true
        marker.isHidden = true
        addSubview(marker)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow !== window { hideMarker() }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        refreshPosition()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let edgeTracking { removeTrackingArea(edgeTracking) }
        guard window != nil else { edgeTracking = nil; return }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect, .enabledDuringMouseDrag],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        edgeTracking = area
    }

    // 指示器只绘制画面，点击和拖动继续交给阅读视图。
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func mouseEntered(with event: NSEvent) { updatePosition(event.locationInWindow) }
    override func mouseExited(with event: NSEvent) { hideMarker() }

    func follow(_ event: NSEvent, in window: NSWindow) {
        guard self.window === window, event.window == nil || event.window === window else { hideMarker(); return }
        let point = event.window != nil ? event.locationInWindow : window.mouseLocationOutsideOfEventStream
        updatePosition(point)
    }

    func changeStyle(_ style: SlideshowPointerStyle) {
        if marker.style != style {
            marker.style = style
            marker.needsDisplay = true
        }
        refreshPosition()
    }

    func hideMarker() {
        guard !marker.isHidden else { return }
        marker.isHidden = true
        batonShaft.isHidden = true
        if let cursorObserver { CFRunLoopObserverInvalidate(cursorObserver) }
        cursorObserver = nil
        if NSCursor.current === Self.transparentCursor { previousCursor?.set() }
        previousCursor = nil
        if restoresCursorRects {
            window?.enableCursorRects()
            restoresCursorRects = false
        }
        if didHideDisplayCursor {
            CGDisplayShowCursor(CGMainDisplayID())
            didHideDisplayCursor = false
        }
    }

    private func applyReplacementCursor() {
        guard !marker.isHidden, window?.isKeyWindow == true, NSApp.isActive,
              NSCursor.current !== Self.transparentCursor else { return }
        Self.transparentCursor.set()
    }

    private func refreshPosition() {
        guard let window else { hideMarker(); return }
        updatePosition(window.mouseLocationOutsideOfEventStream)
    }

    private func updatePosition(_ windowPoint: NSPoint) {
        let point = convert(windowPoint, from: nil)
        guard marker.style != .off, window?.isKeyWindow == true, NSApp.isActive, visibleRect.contains(point) else {
            hideMarker()
            return
        }
        let origin = NSPoint(x: point.x - marker.bounds.midX, y: point.y - marker.bounds.midY)
        if marker.frame.origin != origin { marker.setFrameOrigin(origin) }
        if marker.style == .baton { updateBatonShaft(from: point) }
        batonShaft.isHidden = marker.style != .baton
        if marker.isHidden {
            // 连续移动时 PDFKit 能在一轮事件结束前改回系统箭头。在系统合成层隐藏光标，
            // 让图形被重设的间隙也保持隐藏。仅对成功的隐藏操作调用一次恢复。
            didHideDisplayCursor = CGDisplayHideCursor(CGMainDisplayID()) == .success
            // 用透明图像替换系统光标。暂时停用本窗口的光标矩形，避免页面重装箭头或链接光标。
            let cursor = NSCursor.current
            previousCursor = cursor === Self.transparentCursor ? .arrow : cursor
            marker.isHidden = false
            restoresCursorRects = window?.areCursorRectsEnabled == true
            if restoresCursorRects { window?.disableCursorRects() }
            applyReplacementCursor()
            // AppKit 在本轮事件结束时仍可能重设光标。等主循环处理完再纠正，并在指示器收起时移除观察。
            let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, CFIndex.max) {
                [weak self] _, _ in MainActor.assumeIsolated { self?.applyReplacementCursor() }
            }
            cursorObserver = observer
            CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        }
    }

    private func updateBatonShaft(from tip: CGPoint) {
        // 握柄从放映区右下边缘伸入，尖端才是鼠标位置。只更新矢量路径，避免为长杆重绘整屏位图。
        let end = CGPoint(x: bounds.maxX + 18, y: bounds.minY - 18)
        let dx = end.x - tip.x
        let dy = end.y - tip.y
        let length = hypot(dx, dy)
        let grip = length - min(120, length * 0.4)
        let path = CGMutablePath()
        path.addLines(between: [CGPoint(x: 0, y: 1.5), CGPoint(x: grip, y: 4), CGPoint(x: grip, y: 7),
                                CGPoint(x: length, y: 7), CGPoint(x: length, y: -7),
                                CGPoint(x: grip, y: -7), CGPoint(x: grip, y: -4),
                                CGPoint(x: 0, y: -1.5)])
        path.closeSubpath()
        var direction = CGAffineTransform(a: dx / length, b: dy / length, c: -dy / length, d: dx / length,
                                          tx: tip.x, ty: tip.y)
        if batonShaft.frame != bounds { batonShaft.frame = bounds }
        batonShaft.path = path.copy(using: &direction)
    }
}

/// 所有样式都用 AppKit 原生矢量路径绘制，随窗口的 Retina 缩放重绘。
private final class SlideshowPointerMark: NSView {
    var style: SlideshowPointerStyle = .off

    override func draw(_ dirtyRect: NSRect) {
        let point = NSPoint(x: bounds.midX, y: bounds.midY)
        switch style {
        case .off: break
        case .red, .green, .orange:
            let color: NSColor = switch style {
            case .red: NSColor(srgbRed: 1, green: 0.17, blue: 0.24, alpha: 1)
            case .green: NSColor(srgbRed: 0.17, green: 0.95, blue: 0.40, alpha: 1)
            default: NSColor(srgbRed: 1, green: 0.55, blue: 0.10, alpha: 1)
            }
            fillDot(at: point, radius: 14, color: color.withAlphaComponent(0.3))
            fillDot(at: point, radius: 9.5, color: .black)
            fillDot(at: point, radius: 8.3, color: .white)
            fillDot(at: point, radius: 7, color: color)
        case .crosshair:
            let path = NSBezierPath()
            for direction in [NSPoint(x: -1, y: 0), NSPoint(x: 1, y: 0), NSPoint(x: 0, y: -1), NSPoint(x: 0, y: 1)] {
                path.move(to: NSPoint(x: point.x + 4 * direction.x, y: point.y + 4 * direction.y))
                path.line(to: NSPoint(x: point.x + 14 * direction.x, y: point.y + 14 * direction.y))
            }
            stroke(path, width: 4.5, color: .black)
            stroke(path, width: 2, color: .white)
        case .baton:
            fillDot(at: point, radius: 6, color: .black)
            fillDot(at: point, radius: 4.5, color: NSColor(srgbRed: 1, green: 0.35, blue: 0.11, alpha: 1))
        }
    }

    private func fillDot(at point: NSPoint, radius: CGFloat, color: NSColor) {
        color.setFill()
        NSBezierPath(ovalIn: NSRect(x: point.x - radius, y: point.y - radius,
                                    width: radius * 2, height: radius * 2)).fill()
    }

    private func stroke(_ path: NSBezierPath, width: CGFloat, color: NSColor) {
        path.lineCapStyle = .round
        path.lineWidth = width
        color.setStroke()
        path.stroke()
    }
}
