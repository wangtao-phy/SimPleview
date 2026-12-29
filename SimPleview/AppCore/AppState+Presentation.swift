import AppKit
import SwiftUI
import PDFKit

/// 原生全屏切换期间保留阅读布局，即使切换请求尚未完成又反向切换。
final class SlideshowLayout {
    let columnVisibility: NavigationSplitViewVisibility
    let showRightSidebar: Bool
    let displayMode: PDFDisplayMode
    let displayBox: PDFDisplayBox
    let displaysPageBreaks: Bool
    let backgroundColor: NSColor
    let autoScales: Bool
    let scaleFactor: CGFloat
    let titleVisibility: NSWindow.TitleVisibility
    let titlebarAppearsTransparent: Bool
    let toolbarVisible: Bool?
    let tabbingMode: NSWindow.TabbingMode
    private(set) var transition: UInt = 0

    init(window: NSWindow, pdfView: PDFView, uiState: UIState) {
        columnVisibility = uiState.columnVisibility
        showRightSidebar = uiState.showRightSidebar
        displayMode = pdfView.displayMode
        displayBox = pdfView.displayBox
        displaysPageBreaks = pdfView.displaysPageBreaks
        backgroundColor = pdfView.backgroundColor
        autoScales = pdfView.autoScales
        scaleFactor = pdfView.scaleFactor
        titleVisibility = window.titleVisibility
        titlebarAppearsTransparent = window.titlebarAppearsTransparent
        toolbarVisible = window.toolbar?.isVisible
        tabbingMode = window.tabbingMode
    }

    func beginTransition() -> UInt {
        transition &+= 1
        return transition
    }
}

extension AppState {
    func enterPresentationMode(uiState: UIState) {
        guard !isClosed, let window = pdfView.window else { return }
        let layout = slideshowLayout ?? SlideshowLayout(window: window, pdfView: pdfView, uiState: uiState)
        let transition = layout.beginTransition()
        slideshowLayout = layout
        pdfView.autoScales = false
        uiState.columnVisibility = .detailOnly
        uiState.showRightSidebar = false

        // 先让侧栏开始收起，再由当前 AppKit 窗口进入原生全屏。
        DispatchQueue.main.async { [weak self, weak window, weak uiState] in
            guard let self, !self.isClosed, self.slideshowLayout === layout, layout.transition == transition,
                  let win = window, win === self.pdfView.window,
                  let uiState, uiState.isSlideshowActive else { return }

            self.pdfView.displayMode = .singlePage
            self.pdfView.displayBox = .cropBox
            self.pdfView.displaysPageBreaks = false
            self.pdfView.backgroundColor = .black
            win.titleVisibility = .hidden
            win.titlebarAppearsTransparent = true
            win.toolbar?.isVisible = false
            win.makeFirstResponder(self.pdfView)
            win.tabbingMode = .disallowed
            if !win.styleMask.contains(.fullScreen) { win.toggleFullScreen(nil) }

            // PDFKit 的内部视图可能直接接收鼠标事件，放映窗口仍需跟踪指示器。
            if self.eventMonitor == nil {
                let events: NSEvent.EventTypeMask = [.keyDown, .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
                self.eventMonitor = NSEvent.addLocalMonitorForEvents(matching: events) { [weak self, weak win, weak uiState] event in
                    guard let self, let win, uiState?.isSlideshowActive == true else { return event }
                    if event.type != .keyDown {
                        if self.activeSlideshowPointer != .off { self.slideshowPointerView?.follow(event, in: win) }
                        return event
                    }
                    guard (event.window ?? NSApp.keyWindow) === win else { return event }
                    if event.keyCode == 53 {
                        DispatchQueue.main.async { uiState?.isSlideshowActive = false }
                        return nil
                    }
                    guard !(win.firstResponder is NSTextView),
                          event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
                          event.charactersIgnoringModifiers?.lowercased() == "p" else { return event }
                    if !event.isARepeat { self.toggleSlideshowPointer() }
                    return nil
                }
            }
            self.showSlideshowPointer(.preferred)

            // 等原生全屏动画稳定后贴合整页，避免切换中重复缩放。
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self, weak uiState] in
                guard let self, !self.isClosed, self.slideshowLayout === layout, layout.transition == transition,
                      uiState?.isSlideshowActive == true, self.pdfView.document != nil else { return }
                self.pdfView.autoScales = true
            }
        }
    }

    func exitPresentationMode(uiState: UIState) {
        stopSlideshowControls()
        guard let layout = slideshowLayout, let window = pdfView.window else { return }
        let transition = layout.beginTransition()
        pdfView.autoScales = false
        window.tabbingMode = layout.tabbingMode
        if window.styleMask.contains(.fullScreen) { window.toggleFullScreen(nil) }

        // 读者的页面设置和缩放属于放映之前的布局，窗口缩回后再恢复。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self, weak window, weak uiState] in
            guard let self, !self.isClosed, self.slideshowLayout === layout, layout.transition == transition,
                  let win = window, win === self.pdfView.window,
                  let uiState, !uiState.isSlideshowActive else { return }

            self.pdfView.displayMode = layout.displayMode
            self.pdfView.displayBox = layout.displayBox
            self.pdfView.displaysPageBreaks = layout.displaysPageBreaks
            self.pdfView.backgroundColor = layout.backgroundColor
            win.titleVisibility = layout.titleVisibility
            win.titlebarAppearsTransparent = layout.titlebarAppearsTransparent
            if let visible = layout.toolbarVisible { win.toolbar?.isVisible = visible }
            uiState.columnVisibility = layout.columnVisibility
            uiState.showRightSidebar = layout.showRightSidebar

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self, weak win, weak uiState] in
                guard let self, !self.isClosed, self.slideshowLayout === layout, layout.transition == transition,
                      let win, win === self.pdfView.window,
                      uiState?.isSlideshowActive == false else { return }
                self.slideshowLayout = nil
                guard self.pdfView.document != nil else { return }
                self.pdfView.autoScales = layout.autoScales
                if !layout.autoScales { self.pdfView.scaleFactor = layout.scaleFactor }
            }
        }
    }

    func selectSlideshowPointer(_ style: SlideshowPointerStyle) {
        SlideshowPointerStyle.preferred = style
        if eventMonitor != nil { showSlideshowPointer(style) }
    }

    private func toggleSlideshowPointer() {
        let style = SlideshowPointerStyle.preferred
        // 临时显隐只影响本次放映。未预选样式时，按 P 以红点开始。
        showSlideshowPointer(activeSlideshowPointer != .off ? .off : (style == .off ? .red : style))
    }

    func refreshSlideshowPointer() {
        if activeSlideshowPointer != .off { pdfView.window?.acceptsMouseMovedEvents = true }
        slideshowPointerView?.changeStyle(activeSlideshowPointer)
    }

    private func showSlideshowPointer(_ style: SlideshowPointerStyle) {
        activeSlideshowPointer = style
        refreshSlideshowPointer()
    }

    func stopSlideshowControls() {
        showSlideshowPointer(.off)
        if let monitor = eventMonitor {
            NSEvent.removeMonitor(monitor)
            eventMonitor = nil
        }
    }
}
