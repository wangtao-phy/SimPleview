import SwiftUI
import PDFKit
import PencilKit

struct PadPDFView: UIViewControllerRepresentable {
    @ObservedObject var session: NotebookSession
    let onReadingTap: () -> Void
    func makeCoordinator() -> Coordinator { Coordinator(session) }
    func makeUIViewController(context: Context) -> PDFReaderController {
        let view = ReadingPDFView()
        view.session = session
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.backgroundColor = .secondarySystemBackground
        view.isLayingOutPage = true
        view.pageOverlayViewProvider = context.coordinator
        view.document = session.document
        session.pdfView = view
        context.coordinator.observe(view)
        return PDFReaderController(session: session, pdfView: view, onReadingTap: onReadingTap)
    }
    func updateUIViewController(_ controller: PDFReaderController, context: Context) {
        controller.onReadingTap = onReadingTap
        if controller.pdfView?.document !== session.document { controller.pdfView?.document = session.document }
        controller.update()
        context.coordinator.requestUpdate()
    }
    static func dismantleUIViewController(_ controller: PDFReaderController, coordinator: Coordinator) {
        controller.stop()
        coordinator.stop()
        controller.pdfView?.pageOverlayViewProvider = nil
        controller.pdfView?.document = nil
    }

    // PDFKit 的覆盖视图回调来自 UI 线程，但 SDK 协议尚未标注 MainActor。
    @MainActor final class Coordinator: NSObject, @preconcurrency PDFPageOverlayViewProvider, PKCanvasViewDelegate, PKToolPickerObserver, UIGestureRecognizerDelegate {
        let session: NotebookSession
        // 只开放已定义矢量几何的笔刷；荧光效果使用半透明实线笔。
        let picker = PKToolPicker(toolItems: [
            PKToolPickerInkingItem(type: .monoline, color: .black, width: 2),
            PKToolPickerInkingItem(type: .monoline, color: UIColor.systemYellow.withAlphaComponent(0.3), width: 14, identifier: "highlight"),
            PKToolPickerEraserItem(type: .vector), PKToolPickerLassoItem()
        ])
        var canvases: [ObjectIdentifier: (PDFPage, PKCanvasView)] = [:]
        var observers: [NSObjectProtocol] = []
        var scrollObservation: NSKeyValueObservation?
        private weak var scrollingView: UIScrollView?
        private var appendOnRelease = false
        // 新打开的 PDF 默认显示标注，首次布局不用遍历整本文档。
        private var visibility = true
        private var transformingInk = false
        private weak var selectedOverlay: PageInkOverlay?
        private lazy var inkPress: UILongPressGestureRecognizer = {
            let gesture = UILongPressGestureRecognizer(target: self, action: #selector(selectInk(_:)))
            gesture.minimumPressDuration = 0.45
            gesture.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
            gesture.delegate = self
            return gesture
        }()
        private lazy var annotationTap: UITapGestureRecognizer = {
            let gesture = UITapGestureRecognizer(target: self, action: #selector(tapAnnotation(_:)))
            gesture.delegate = self
            gesture.require(toFail: inkPress)
            return gesture
        }()
        private lazy var dismissInk: UITapGestureRecognizer = {
            let gesture = UITapGestureRecognizer(target: self, action: #selector(clearInkSelection))
            gesture.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
            gesture.cancelsTouchesInView = false
            gesture.delegate = self
            return gesture
        }()
        private var writingEnabled = false
        private var pendingUpdate: Task<Void, Never>?
        private var needsControlsUpdate = false
        private var synchronizingControls = false
        private weak var pickerCanvas: PKCanvasView?
        private var applyingSessionDrawing = false
        private var selectedToolIdentifier: String?
        init(_ session: NotebookSession) {
            self.session = session
            super.init()
            picker.showsDrawingPolicyControls = false
            picker.stateAutosaveName = "SimPleviewPadTools"
            selectedToolIdentifier = picker.selectedToolItemIdentifier
            picker.addObserver(self)
        }
        func observe(_ view: ReadingPDFView) {
            view.hitsInk = { [weak self] point in self?.inkTarget(at: point) != nil }
            session.drawingDidChange = { [weak self] page, drawing in
                guard let self, let canvas = self.canvases[ObjectIdentifier(page)]?.1 else { return }
                self.applySessionDrawing(drawing, to: canvas)
            }
            view.addGestureRecognizer(inkPress)
            view.addGestureRecognizer(dismissInk)
            view.addGestureRecognizer(annotationTap)
            for name in [Notification.Name.PDFViewPageChanged, .PDFViewScaleChanged, .PDFViewVisiblePagesChanged] {
                observers.append(NotificationCenter.default.addObserver(forName: name, object: view, queue: .main) { [weak self, weak view] _ in
                    MainActor.assumeIsolated {
                        guard let self, let view else { return }
                        if name == .PDFViewPageChanged, let page = view.currentPage, let document = view.document {
                            let index = document.index(for: page)
                            // PDFKit 把双页的左页报告成 currentPage，保留跳页时明确选中的右页。
                            let sameSpread = view.displayMode == .twoUp && index / 2 == self.session.pageIndex / 2
                            if !view.isLayingOutPage, !sameSpread,
                               (0..<document.pageCount).contains(index), self.session.pageIndex != index {
                                self.session.pageIndex = index
                            }
                            self.requestUpdate()
                        } else { self.requestViewportUpdate() }
                    }
                })
            }
        }
        func observeScrolling(_ view: PDFView) {
            guard scrollObservation == nil else { return }
            // 只观察公开的 UIScrollView.contentOffset，不依赖 PDFKit 私有类或字段。
            var ancestor = view.documentView?.superview
            while let current = ancestor, current !== view {
                if let scroll = current as? UIScrollView {
                    scrollingView = scroll
                    if session.isNotebook { scroll.alwaysBounceVertical = true }
                    scroll.panGestureRecognizer.addTarget(self, action: #selector(handlePagePull(_:)))
                    scrollObservation = scroll.observe(\.contentOffset) { [weak self] scroll, _ in
                        MainActor.assumeIsolated {
                            guard let self else { return }
                            self.requestViewportUpdate()
                            if self.session.isNotebook { self.updatePagePull(scroll) }
                        }
                    }
                    break
                }
                ancestor = current.superview
            }
        }
        /// 仅观察 PDFKit 自己的滚动手势，不接管 delegate，也不增加会抢笔迹的手势。
        /// 只记录手指拖动时的越界量，惯性和回弹不触发；拉回阈值内即可取消。
        func updatePagePull(_ scroll: UIScrollView) {
            guard scroll.isDragging else { return }
            let bottom = max(-scroll.adjustedContentInset.top,
                             scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
            appendOnRelease = session.isNotebook && session.pdfView?.displayMode == .singlePageContinuous
                && !session.isUsingTool && !scroll.isZooming
                && scroll.contentOffset.y - bottom >= 96
                && scroll.panGestureRecognizer.translation(in: scroll).y < -96
        }

        @objc private func handlePagePull(_ gesture: UIPanGestureRecognizer) {
            switch gesture.state {
            case .began, .cancelled, .failed:
                appendOnRelease = false
            case .ended:
                let shouldAppend = appendOnRelease
                appendOnRelease = false
                guard shouldAppend, let document = session.document,
                      let lastPage = document.page(at: document.pageCount - 1) else { return }
                // 等本轮触摸事件分发完成再改页树；每次拖动只提交一次。
                Task { @MainActor [weak self, weak lastPage] in
                    guard let lastPage else { return }
                    self?.session.appendBlankPage(after: lastPage)
                }
            default: break
            }
        }

        private func inkTarget(at point: CGPoint) -> (PageInkOverlay, CGPoint)? {
            guard let view = session.pdfView, session.annotationsVisible, !session.isUsingTool,
                  !(session.writing && session.fingerDrawing) else { return nil }
            for (_, canvas) in canvases.values {
                guard let overlay = canvas.superview as? PageInkOverlay, overlay.window != nil else { continue }
                let local = overlay.convert(point, from: view)
                if overlay.bounds.contains(local), overlay.transformView.stroke(at: local) != nil {
                    return (overlay, local)
                }
            }
            return nil
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            if gestureRecognizer === annotationTap {
                guard !session.writing, !session.adjustingInk, !session.isReadOnly else { return false }
                let point = touch.location(in: session.pdfView)
                return annotationTarget(at: point) != nil || inkTarget(at: point) != nil
            }
            if gestureRecognizer === inkPress {
                return inkTarget(at: touch.location(in: session.pdfView)) != nil
            }
            if gestureRecognizer === dismissInk, session.adjustingInk, let overlay = selectedOverlay {
                return !overlay.transformView.point(inside: touch.location(in: overlay.transformView), with: nil)
            }
            return false
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            // 只有按在真实笔迹上才参与仲裁；普通文字的 PDFKit 长按不需要等待。
            if gestureRecognizer === annotationTap { return otherGestureRecognizer is UITapGestureRecognizer && otherGestureRecognizer !== dismissInk }
            return gestureRecognizer === inkPress && otherGestureRecognizer is UILongPressGestureRecognizer
        }

        private func annotationTarget(at point: CGPoint) -> (PDFPage, PDFAnnotation)? {
            guard session.annotationsVisible, let view = session.pdfView,
                  let page = view.page(for: point, nearest: false),
                  let annotation = page.annotation(at: view.convert(point, to: page)),
                  annotation.shouldDisplay,
                  ReaderAnnotationKind(rawValue: annotation.type ?? "") != nil else { return nil }
            // 链接与表单控件继续由 PDFKit 处理，不把它们当成可删除的阅读标注。
            return (page, annotation)
        }

        @objc private func tapAnnotation(_ gesture: UITapGestureRecognizer) {
            guard let view = session.pdfView as? ReadingPDFView else { return }
            let point = gesture.location(in: view)
            if let (page, annotation) = annotationTarget(at: point) {
                view.showAnnotationMenu(in: view.convert(annotation.bounds, from: page), addText: { [weak self, weak page, weak annotation] in
                    guard let page, let annotation else { return }
                    self?.session.textRequest = AnnotationTextRequest(page: page, annotation: annotation, bounds: annotation.bounds)
                }, delete: { [weak self, weak page, weak annotation] in
                    guard let page, let annotation else { return }
                    self?.session.deleteAnnotation(annotation, on: page)
                })
            } else if let (overlay, point) = inkTarget(at: point) {
                activateInk(overlay, at: point)
                overlay.transformView.presentMenu()
            }
        }

        private func activateInk(_ overlay: PageInkOverlay, at point: CGPoint) {
            selectedOverlay?.transformView.reset()
            selectedOverlay = overlay
            session.pdfView?.clearSelection()
            session.adjustingInk = true
            session.canvas = overlay.canvas
            configure(overlay.canvas)
            overlay.transformView.select(at: point)
            requestUpdate()
        }

        @objc private func selectInk(_ gesture: UILongPressGestureRecognizer) {
            guard gesture.state == .began,
                  let (overlay, point) = inkTarget(at: gesture.location(in: session.pdfView)) else { return }
            activateInk(overlay, at: point)
        }

        @objc private func clearInkSelection() {
            selectedOverlay?.transformView.reset()
            selectedOverlay = nil
            session.adjustingInk = false
            requestUpdate()
        }

        func updateLayouts() {
            for (_, canvas) in canvases.values { (canvas.superview as? PageInkOverlay)?.updateViewport() }
        }

        private func applySessionDrawing(_ drawing: PKDrawing, to canvas: PKCanvasView) {
            let current = canvas.drawing
            let overlay = canvas.superview as? PageInkOverlay
            overlay?.hasInk = !drawing.strokes.isEmpty
            // setDrawing 会同步更新 PencilKit 瓦片。只在加载或实际改笔迹时调用，
            // 空画布也不能因为 PKDrawing 的内部编辑状态不同而重新绘制。
            guard !current.strokes.isEmpty || !drawing.strokes.isEmpty, current != drawing else { return }
            applyingSessionDrawing = true
            defer { applyingSessionDrawing = false }
            canvas.drawing = drawing
            overlay?.transformView.refreshSelection()
        }

        func pdfView(_ view: PDFView, overlayViewFor page: PDFPage) -> UIView? {
            let overlay = PageInkOverlay(pageSize: page.bounds(for: .cropBox).size)
            let canvas = overlay.canvas
            canvas.editingUndoManager = session.editingUndoManager
            canvas.backgroundColor = .clear
            canvas.isOpaque = false
            canvas.isScrollEnabled = false
            applySessionDrawing(session.drawing(for: page), to: canvas)
            canvas.delegate = self
            canvases[ObjectIdentifier(page)] = (page, canvas)
            overlay.transformView.onBegin = { [weak self, weak canvas] in
                self?.session.canvas = canvas
                self?.transformingInk = true
                self?.session.isUsingTool = true
            }
            overlay.transformView.onCommit = { [weak self, weak page] _, new in
                guard let self, let page else { return }
                self.transformingInk = false; self.session.isUsingTool = false
                self.session.update(new, on: page)
            }
            overlay.transformView.onCancel = { [weak self] in
                self?.transformingInk = false; self?.session.isUsingTool = false
                if self?.session.dirty == true { self?.session.scheduleSave() }
            }
            overlay.transformView.onMenu = { [weak self, weak overlay, weak page] bounds in
                guard let self, let overlay, let page, let view = self.session.pdfView as? ReadingPDFView else { return }
                let pageBounds = page.bounds(for: .cropBox)
                let noteBounds = CGRect(x: pageBounds.minX + bounds.minX,
                    y: pageBounds.maxY - bounds.maxY, width: bounds.width, height: bounds.height)
                view.showAnnotationMenu(in: overlay.convert(bounds, to: view), addText: { [weak self, weak page] in
                    guard let page else { return }
                    self?.session.textRequest = AnnotationTextRequest(page: page, annotation: nil, bounds: noteBounds)
                }, delete: { [weak self, weak overlay] in
                    overlay?.transformView.deleteSelection()
                    self?.clearInkSelection()
                })
            }
            picker.addObserver(canvas)
            configure(canvas)
            observeScrolling(view)
            return overlay
        }
        func pdfView(_ view: PDFView, willDisplayOverlayView overlayView: UIView, for page: PDFPage) {
            // PDFKit 可复用离屏覆盖视图；离屏时已拆除的委托和工具观察者
            // 必须在重新显示时恢复，不能假设一定再次调用 overlayViewFor。
            if let canvas = (overlayView as? PageInkOverlay)?.canvas,
               canvases[ObjectIdentifier(page)]?.1 !== canvas {
                canvases[ObjectIdentifier(page)] = (page, canvas)
                applySessionDrawing(session.drawing(for: page), to: canvas)
                canvas.delegate = self
                picker.addObserver(canvas)
            }
            observeScrolling(view)
            requestUpdate()
        }
        func pdfView(_ pdfView: PDFView, willEndDisplayingOverlayView overlayView: UIView, for page: PDFPage) {
            guard let canvas = (overlayView as? PageInkOverlay)?.canvas else { return }
            if selectedOverlay === overlayView {
                clearInkSelection()
            }
            finishDrawing(canvas)
            if pickerCanvas === canvas { hidePicker() }
            picker.removeObserver(canvas)
            canvas.delegate = nil
            if session.canvas === canvas { session.canvas = nil }
            if canvases[ObjectIdentifier(page)]?.1 === canvas {
                canvases.removeValue(forKey: ObjectIdentifier(page))
            }
        }
        func configure(_ canvas: PKCanvasView) {
            let policy: PKCanvasViewDrawingPolicy = session.fingerDrawing ? .anyInput : .pencilOnly
            let enabled = session.writing && session.annotationsVisible && !session.adjustingInk
            if canvas.drawingPolicy != policy { canvas.drawingPolicy = policy }
            // 不能只禁用画布：透明的外层 UIView 仍会命中触摸，挡住 PDFKit 长按选字。
            let adjusting = session.adjustingInk && session.annotationsVisible
                && selectedOverlay === canvas.superview
            if let overlay = canvas.superview as? PageInkOverlay {
                overlay.isUserInteractionEnabled = enabled || adjusting
                if overlay.transformView.isHidden != !adjusting {
                    overlay.transformView.reset()
                    overlay.transformView.isHidden = !adjusting
                }
            }
            if canvas.isUserInteractionEnabled != enabled { canvas.isUserInteractionEnabled = enabled }
            if canvas.isHidden == session.annotationsVisible { canvas.isHidden = !session.annotationsVisible }
        }
        func requestUpdate() {
            needsControlsUpdate = true
            requestViewportUpdate()
        }

        private func requestViewportUpdate() {
            guard pendingUpdate == nil else { return }
            // 合并同一轮 PDFKit 布局、可见页和滚动回调。仅滚动时不切换焦点或手势。
            pendingUpdate = Task { @MainActor [weak self] in
                guard let self, !Task.isCancelled else { return }
                self.pendingUpdate = nil
                if self.needsControlsUpdate {
                    self.needsControlsUpdate = false
                    self.update()
                } else { self.updateLayouts() }
            }
        }

        private func update() {
            guard let view = session.pdfView else { return }
            synchronizingControls = true
            defer { synchronizingControls = false }
            let enabled = session.writing && session.annotationsVisible && !session.adjustingInk
            let writingChanged = enabled != writingEnabled
            writingEnabled = enabled
            if writingChanged && !enabled {
                // 退出书写可能先于 didEndUsingTool，此时收取仍在进行的一笔。
                if let canvas = session.canvas { finishDrawing(canvas) }
                hidePicker()
            }
            if !session.adjustingInk || !session.annotationsVisible {
                selectedOverlay?.transformView.reset()
                selectedOverlay = nil
                if session.adjustingInk { session.adjustingInk = false }
            }
            if visibility != session.annotationsVisible, let doc = session.document {
                let visible = session.annotationsVisible
                visibility = visible
                for index in 0..<doc.pageCount {
                    if let page = doc.page(at: index), page.displaysAnnotations != visible {
                        page.displaysAnnotations = visible
                    }
                }
                session.pdfView?.setNeedsDisplay()
            }
            for (_, canvas) in canvases.values {
                configure(canvas)
            }
            updateLayouts()
            // 退出书写时先归还画布焦点，再把触摸交回 PDFKit 选字手势。
            if view.isInMarkupMode != enabled { view.isInMarkupMode = enabled }
            let focusedPage = view.displayMode == .twoUp ? view.document?.page(at: session.pageIndex) : view.currentPage
            if !session.isUsingTool, !session.adjustingInk, let page = focusedPage,
               let (_, canvas) = canvases[ObjectIdentifier(page)] {
                session.canvas = canvas
                if enabled { showPicker(for: canvas) }
            }
        }

        private func showPicker(for canvas: PKCanvasView) {
            guard canvas.window != nil, pickerCanvas !== canvas else { return }
            if let previous = pickerCanvas { picker.setVisible(false, forFirstResponder: previous) }
            pickerCanvas = canvas
            picker.setVisible(true, forFirstResponder: canvas)
            canvas.becomeFirstResponder()
        }

        private func hidePicker() {
            guard let canvas = pickerCanvas else { return }
            pickerCanvas = nil
            picker.setVisible(false, forFirstResponder: canvas)
            if canvas.isFirstResponder { canvas.resignFirstResponder() }
        }

        func toolPickerSelectedToolItemDidChange(_ toolPicker: PKToolPicker) {
            let identifier = toolPicker.selectedToolItemIdentifier
            guard identifier != selectedToolIdentifier else { return }
            selectedToolIdentifier = identifier
            // 工具面板可能临时取得焦点。明确换笔后立即归还当前画布，不能等
            // 下次翻页或保存触发 update；同一工具的颜色/粗细编辑不抢文本焦点。
            guard session.writing, session.annotationsVisible,
                  let canvas = session.canvas, canvas.window != nil else { return }
            // 换笔的回调也可能来自面板本身显示的过程。等面板完成响应者切换。
            Task { @MainActor [weak self, weak canvas] in
                guard let self, let canvas, self.session.canvas === canvas, canvas.window != nil,
                      canvas.isUserInteractionEnabled, !canvas.isFirstResponder else { return }
                canvas.becomeFirstResponder()
            }
        }

        func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) {
            guard !synchronizingControls, !applyingSessionDrawing, !transformingInk, !session.isUsingTool,
                  session.writing, canvasView.isUserInteractionEnabled else { return }
            guard let (page, _) = canvases.values.first(where: { $0.1 === canvasView }) else { return }
            session.update(canvasView.drawing, on: page)
        }
        func canvasViewDidBeginUsingTool(_ canvasView: PKCanvasView) {
            guard session.writing, session.annotationsVisible, canvasView.isUserInteractionEnabled else { return }
            session.isUsingTool = true
            // 双页以实际落笔页为焦点。工具面板在这笔完成后仍绑定同一张画布。
            if let view = session.pdfView, view.displayMode == .twoUp, let document = view.document,
               let (page, _) = canvases.values.first(where: { $0.1 === canvasView }) {
                let index = document.index(for: page)
                if (0..<document.pageCount).contains(index), session.pageIndex != index { session.pageIndex = index }
            }
            // 连续阅读时，实际落笔页不一定是 PDFKit 的 currentPage。
            // 工具栏和撤销应跟随正在使用的画布，而不是仍可见的上一页。
            if session.canvas !== canvasView {
                session.canvas = canvasView
                showPicker(for: canvasView)
            }
        }
        func canvasViewDidEndUsingTool(_ canvasView: PKCanvasView) {
            finishDrawing(canvasView)
        }
        private func finishDrawing(_ canvas: PKCanvasView) {
            // PDFKit 回收覆盖视图、阅读模式关闭都不是用户的落笔事件。
            guard session.canvas === canvas, session.isUsingTool, !transformingInk,
                  let (page, _) = canvases.values.first(where: { $0.1 === canvas }) else { return }
            session.isUsingTool = false
            session.update(canvas.drawing, on: page)
            if session.dirty { session.scheduleSave() }
        }
        func stop() {
            pendingUpdate?.cancel()
            pendingUpdate = nil
            needsControlsUpdate = false
            selectedOverlay?.transformView.reset()
            selectedOverlay = nil
            session.adjustingInk = false
            annotationTap.view?.removeGestureRecognizer(annotationTap)
            inkPress.view?.removeGestureRecognizer(inkPress)
            dismissInk.view?.removeGestureRecognizer(dismissInk)
            picker.removeObserver(self)
            for observer in observers { NotificationCenter.default.removeObserver(observer) }
            observers.removeAll()
            scrollObservation?.invalidate(); scrollObservation = nil
            scrollingView?.panGestureRecognizer.removeTarget(self, action: #selector(handlePagePull(_:)))
            scrollingView = nil
            appendOnRelease = false
            for (_,canvas) in canvases.values {
                finishDrawing(canvas)
                picker.removeObserver(canvas); canvas.delegate = nil
            }
            hidePicker()
            session.drawingDidChange = nil
            canvases.removeAll()
            session.canvas = nil
            if session.isUsingTool { session.isUsingTool = false }
            session.pdfView = nil
        }
    }
}

/// PDFKit 缩放外层覆盖视图时，PencilKit 不会因此改变自身的绘制分辨率。
/// 令画布内部 zoomScale = s，外层变换为 1/s，抵消重复几何缩放；笔迹坐标
/// 仍是 PDF 点，而 PencilKit 会按当前屏幕像素密度重绘，不拉伸旧的纹理。
@MainActor final class PageInkOverlay: UIView {
    let canvas = NotebookCanvasView()
    let transformView = InkTransformView()
    var hasInk = false
    private let pageSize: CGSize
    private var updating = false
    init(pageSize: CGSize) {
        self.pageSize = pageSize
        super.init(frame: CGRect(origin: .zero, size: pageSize))
        clipsToBounds = true
        canvas.contentInsetAdjustmentBehavior = .never
        canvas.bounces = false
        canvas.bouncesZoom = false
        addSubview(canvas)
        transformView.canvas = canvas
        transformView.isHidden = true
        addSubview(transformView)
    }
    required init?(coder: NSCoder) { return nil }
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        // 选择框之外不让透明容器挡住 PDFKit；原生画布启用时仍正常接笔。
        return hit === self ? nil : hit
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        transformView.frame = bounds
        updateViewport()
    }
    override func didMoveToWindow() { super.didMoveToWindow(); updateViewport() }

    func updateViewport() {
        guard !updating, !canvas.isHidden, hasInk || canvas.isUserInteractionEnabled,
              let window, bounds.width > 0, bounds.height > 0 else { return }
        let unit = convert(CGRect(x: 0, y: 0, width: 1, height: 1), to: window)
        let scale = (max(unit.width, unit.height) * 100_000).rounded() / 100_000
        guard scale.isFinite, scale > 0 else { return }
        let visible = bounds.intersection(convert(window.bounds, from: window))
        guard !visible.isNull, !visible.isEmpty else { return }
        // 视口边缘按 128 屏幕点对齐。滚动只移动外层 PDF 页，跨过分段边界时
        // 才调整 PencilKit 纹理尺寸，额外绘制范围仍小于每侧 128 点。
        let step = 128 / scale
        let left = floor(visible.minX / step) * step, top = floor(visible.minY / step) * step
        let right = ceil(visible.maxX / step) * step, bottom = ceil(visible.maxY / step) * step
        let viewport = bounds.intersection(CGRect(x: left, y: top, width: right - left, height: bottom - top))
        updating = true
        defer { updating = false }
        if canvas.contentScaleFactor != window.screen.scale { canvas.contentScaleFactor = window.screen.scale }
        // 画布只覆盖当前窗口内的页片段，放大时不分配整页巨幅纹理。
        // contentOffset 把此视口映射回原始笔迹坐标，翻页/缩放不修改 PKDrawing。
        let size = CGSize(width: viewport.width * scale, height: viewport.height * scale)
        let offset = CGPoint(x: viewport.minX * scale, y: viewport.minY * scale)
        let transform = CGAffineTransform(scaleX: 1 / scale, y: 1 / scale)
        if canvas.transform != transform { canvas.transform = transform }
        if canvas.bounds.size != size { canvas.bounds.size = size }
        let minimum = min(0.1, scale), maximum = max(16, scale)
        if canvas.minimumZoomScale != minimum { canvas.minimumZoomScale = minimum }
        if canvas.maximumZoomScale != maximum { canvas.maximumZoomScale = maximum }
        if abs(canvas.zoomScale - scale) > 0.0001 { canvas.setZoomScale(scale, animated: false) }
        let contentSize = CGSize(width: pageSize.width * scale, height: pageSize.height * scale)
        if canvas.contentSize != contentSize { canvas.contentSize = contentSize }
        let halfPixel = 0.5 / canvas.contentScaleFactor + 0.0001
        if abs(canvas.contentOffset.x - offset.x) > halfPixel || abs(canvas.contentOffset.y - offset.y) > halfPixel {
            canvas.setContentOffset(offset, animated: false)
        }
        // UIScrollView 会把偏移量对齐到像素。补偿该舍入，避免非整数倍率下
        // 笔迹相对 PDF 内容产生小幅位移；不通过移动原始笔迹来修正显示误差。
        let center = CGPoint(x: viewport.midX + (canvas.contentOffset.x - offset.x) / scale,
                             y: viewport.midY + (canvas.contentOffset.y - offset.y) / scale)
        if canvas.center != center { canvas.center = center }
    }
}

/// 覆盖视图可以销毁或复用，UndoManager 始终由文档会话持有。
@MainActor final class NotebookCanvasView: PKCanvasView {
    weak var editingUndoManager: UndoManager?
    override var undoManager: UndoManager? { editingUndoManager }
}
