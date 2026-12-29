import SwiftUI
import PDFKit
import os

#if os(macOS)
import AppKit

extension CustomPDFView {
    func applyMemoryMode(_ mode: MemoryMode) {
        let quality = mode.interpolationQuality
        let shadows = mode.pageShadowsEnabled
        guard interpolationQuality != quality || pageShadowsEnabled != shadows else { return }
        if interpolationQuality != quality { interpolationQuality = quality }
        if pageShadowsEnabled != shadows { pageShadowsEnabled = shadows }
        needsDisplay = true
    }

    // MARK: - macOS Custom Menu Logic
    
    /// 确保在视图被销毁时清理所有 KVO 和通知监听器，防止僵尸回调崩溃
    func cleanupMenuObservers() {
        colorObserver?.invalidate()
        colorObserver = nil
        if let obs = menuObserver {
            NotificationCenter.default.removeObserver(obs)
            menuObserver = nil
        }
        currentPopover?.close()
        currentPopover = nil
        
        resetLinkPreview()
    }
    
    override func viewWillMove(toSuperview newSuperview: NSView?) {
        // 在 super 及清理回调之前暂停；它们本身可能使旧视图再次失效。
        if newSuperview == nil { isRenderSnapshotDetached = true }
        super.viewWillMove(toSuperview: newSuperview)
        if newSuperview == nil {
            clearTextBoxInteraction()
            textBoxOverlay?.isHidden = true
            stopLinkTracking()
            scanCache.removeAll()
            cleanupMenuObservers()
            removeRenderObservers()
        }
    }

    override func viewDidMoveToWindow() {
        if window == nil { isRenderSnapshotDetached = true }
        super.viewDidMoveToWindow()
        if window == nil {
            clearTextBoxInteraction()
            textBoxOverlay?.isHidden = true
            stopLinkTracking()
            scanCache.removeAll()
            removeRenderObservers()
        } else {
            isRenderSnapshotDetached = false
            startLinkTracking()
            publishRenderSnapshot()
            scheduleRenderSnapshot()
        }
    }

    private func removeRenderObservers() {
        for observer in renderObservers { NotificationCenter.default.removeObserver(observer) }
        renderObservers.removeAll()
        observedRenderClipView = nil
    }

    /// 只标记已有页面视图的绘图区域，不重排 PDF，不重置缩放和滚动位置。
    /// 主题切换刷新全部已有瓦片；整页缓存就绪时只替换对应可见页。
    func invalidatePageContent(_ page: PDFPage? = nil) {
        guard let root = documentView else { return }
        let rect: NSRect
        if let page {
            guard page.document === document else { return }
            rect = root.convert(convert(page.bounds(for: displayBox), from: page), from: self)
        } else { rect = root.bounds }
        func invalidate(_ view: NSView) {
            let region = view.convert(rect, from: root).intersection(view.bounds)
            guard !region.isEmpty else { return }
            view.setNeedsDisplay(region)
            for child in view.subviews { invalidate(child) }
        }
        invalidate(root)
    }

    /// PDFKit 可只更新内部滚动视图而不调用外层 layout/needsDisplay。直接观察
    /// 原生视口，加上页码/缩放通知，避免实际页面已变而绘制快照还停在旧页。
    /// 注册在窗口挂接之后；文档替换造成内部视口变化时重新绑定，关闭时移除。
    func observeRenderViewport() {
        guard window != nil else { return }
        let scroll = documentView?.enclosingScrollView ?? subviews.compactMap { $0 as? NSScrollView }.first
        let clip = scroll?.contentView
        guard renderObservers.isEmpty || observedRenderClipView !== clip else { return }
        removeRenderObservers()
        observedRenderClipView = clip
        scanCache.onImageReady = { [weak self] scan in
            guard let self, self.window != nil,
                  let page = self.visiblePages.first(where: {
                      $0.pageRef === scan.reference && $0.bounds(for: .cropBox) == scan.bounds
                          && $0.transform(for: .cropBox) == scan.transform
                  }) else { return }
            self.invalidatePageContent(page)
        }
        let center = NotificationCenter.default
        renderObservers.append(center.addObserver(forName: NSApplication.didResignActiveNotification,
            object: NSApplication.shared, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.resetLinkPreview() }
            })
        for name: Notification.Name in [.PDFViewDocumentChanged, .PDFViewPageChanged, .PDFViewVisiblePagesChanged, .PDFViewScaleChanged] {
            renderObservers.append(center.addObserver(forName: name, object: self, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    if name == .PDFViewDocumentChanged { self?.scanCache.removeAll() }
                    self?.resetLinkPreview()
                    self?.scheduleRenderSnapshot()
                }
            })
        }
        if let clip {
            clip.postsBoundsChangedNotifications = true
            renderObservers.append(center.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.resetLinkPreview(); self?.scheduleRenderSnapshot() }
            })
        }
    }

    // MARK: - Mouse Tracking (Hover)
    
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        
        // We only care about tracking when mouse moves or exits within our visible bounds.
        // We track activeInActiveApp so hover works while app is active.
        let options: NSTrackingArea.Options = [.mouseMoved, .mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect]
        trackingArea = NSTrackingArea(rect: self.bounds, options: options, owner: self, userInfo: nil)
        
        if let area = trackingArea {
            addTrackingArea(area)
        }
    }
    
    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        handleMouseLeaveLink()
    }
    
    // MARK: - Native Rendering Engine (macOS)
    
    /// macOS 专属的底层绘制管线接管方法。
    ///
    /// [Swift 6 并发模型关键修复]
    /// PDFKit 的瓦片渲染引擎 (`PDFTilePool.workQueue`) 会在非主线程的后台队列中调用此方法。
    /// 由于 `PDFView.draw(_:to:)` 是 ObjC API，Swift 6 在 `DefaultActorIsolation=MainActor` 模式下
    /// 会隐式检查主线程，若不加 `nonisolated` 标记，将在真机上触发 `dispatch_assert_queue_fail` 致命崩溃。
    nonisolated override func draw(_ page: PDFPage, to context: CGContext) {
        // 关闭/换文档后仍可能收到在途瓦片回调。PDFPage 不拥有其文档；
        // 已脱离文档的页直接退出，其余页保留文档直到本次绘制结束。
        guard let drawingDocument = page.document else { return }
        defer { withExtendedLifetime(drawingDocument) {} }
        // PDFKit 从瓦片线程调用 ObjC 渲染钩子。super 的实现由 PDFKit 管理；
        // 自定义部分只读取一次锁保护快照，不访问主线程的数组、批注或路径。
        let selector = #selector(PDFView.draw(_:to:))
        let implementation = class_getMethodImplementation(PDFView.self, selector)
        typealias Draw = @convention(c) (AnyObject, Selector, PDFPage, CGContext) -> Void
        let snapshot = renderSnapshot.withLock { $0 }
        // 先绘制页面及其余原生批注，再仅绘制一次手绘矢量路径。若不屏蔽
        // 本次调用中的原生手绘，半透明笔迹会加深，边缘也会出现缓存重影。
        let content = snapshot.pages[ObjectIdentifier(page)]
        let scan = content?.scan
        let scale = max(hypot(context.ctm.a, context.ctm.b), hypot(context.ctm.c, context.ctm.d))
        // 屏幕只复用已就绪图像，未命中不等待后台整页绘制；PDF/打印保持原生绘制。
        if context.width > 0, context.height > 0, let scan,
           let image = scanCache.image(for: scan, scale: scale) {
            context.saveGState()
            context.interpolationQuality = .high
            // 缓存的像素网格与瓦片一致；不把取整多出的边缘压回页面的小数边界。
            let bounds = scan.displayBounds
            context.draw(image, in: CGRect(origin: bounds.origin,
                size: CGSize(width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale)))
            context.restoreGState()
        } else {
            VectorInkDrawingScope.perform(suppressing: content?.suppressedAnnotationIDs ?? []) {
                unsafeBitCast(implementation, to: Draw.self)(self, selector, page, context)
            }
        }
        // 背景独立于可见标注快照，预绘页及其所有瓦片使用同一页面矩形。
        // 矩形已转换到显示坐标，不能再次叠加页面旋转/裁剪变换。
        if snapshot.background != 0, let bounds = snapshot.backgroundBounds[ObjectIdentifier(page)] {
            context.saveGState()
            switch snapshot.background {
            case 1:
                context.setFillColor(CGColor(red: 0.78, green: 0.93, blue: 0.8, alpha: 1))
                context.setBlendMode(.multiply)
            case 2:
                context.setFillColor(CGColor(red: 0.96, green: 0.9, blue: 0.75, alpha: 1))
                context.setBlendMode(.multiply)
            default:
                context.setFillColor(CGColor(gray: 1, alpha: 1))
                context.setBlendMode(.difference)
            }
            context.fill(bounds)
            context.restoreGState()
        }
        guard let content else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.concatenate(content.transform)
        context.setShouldAntialias(true)
        for stroke in content.strokes {
            context.saveGState()
            context.addPath(stroke.path)
            if stroke.fill {
                context.setFillColor(stroke.color)
                context.fillPath()
            } else {
                context.setStrokeColor(stroke.color)
                context.setLineWidth(max(0.1, stroke.width))
                context.setLineCap(.round)
                context.setLineJoin(.round)
                context.strokePath()
            }
            context.restoreGState()
        }
        for icon in content.noteIcons {
            context.saveGState()
            context.interpolationQuality = .high
            context.draw(icon.image, in: icon.rect)
            context.restoreGState()
        }
    }

    // 【核心碰撞算法】：判断鼠标是否精准点击了边框的边缘地带或右下角图标
    func showAnnotationPopover(for annotation: PDFAnnotation, at viewPoint: NSPoint, in view: NSView) {
        // 先彻底关闭并释放前一个 popover，防止僵尸悬浮窗残留或重叠
        currentPopover?.close()
        currentPopover = nil
        
        // 每次点击边框必定新建！保证完美的初始尺寸计算和原生的毛玻璃穿透
        let popoverView = AnnotationPopoverView(annotation: annotation) { [weak self] annot, newText in
            guard let self = self else { return }
            annot.simPleNote = newText
            self.onAnnotationContentsChanged?(annot, newText)
        }
        
        // 【稳健第一】：为了彻底根除 SwiftUI 视图在多次复用中出现的排版歪斜 Bug，
        // 我们每次点击都创建全新的原生 NSPopover 和 NSHostingController，
        // 对于现代 Mac 来说这点开销完全可以忽略不计，但换来的是 100% 稳定的原生排版！
        let popover = NSPopover()
        popover.behavior = .transient // 失去焦点自动隐藏
        popover.delegate = self       // 监听关闭事件
        // 恢复原生优雅的系统弹出动画，不再强制关闭
        
        let host = NSHostingController(rootView: popoverView)
        
        // 按照用户指示：直接写死固定尺寸，杜绝 SwiftUI 动态布局导致的乱飞现象
        let fixedSize = NSSize(width: 280, height: 160)
        host.view.frame = NSRect(origin: .zero, size: fixedSize)
        popover.contentSize = fixedSize
        
        popover.contentViewController = host
        currentPopover = popover
        
        // 构造鼠标点击点的基准坐标
        let rect = NSRect(x: viewPoint.x - 1, y: viewPoint.y - 1, width: 2, height: 2)
        
        // 尺寸被绝对固定后，原生的 NSPopover 会自己找到最完美的锚点弹出，不会再发生因为尺寸渐变导致的跳跃！
        currentPopover?.show(relativeTo: rect, of: view, preferredEdge: .minY)
    }
    
    // [劫持原生右键菜单]
    func popoverDidClose(_ notification: Notification) {
        guard let popover = notification.object as? NSPopover, popover === hoverPopover else { return }
        hoverPopover = nil
        hoverTask?.cancel(); hoverTask = nil
        isHoveringLinkPreview = false
        updateHoveredLink(nil)
        popover.contentViewController = nil
    }
    
    // [修复 macOS 14+ 侧边栏伸缩导致触控板缩放失效的 Bug]
    override func magnify(with event: NSEvent) {
        // 强制保障缩放范围，防止 PDFKit 在多次开关 autoScales 后将 min/max 锁死
        if self.minScaleFactor > 0.1 { self.minScaleFactor = 0.1 }
        if self.maxScaleFactor < 10.0 { self.maxScaleFactor = 10.0 }
        
        // 原生 PDFView 在 autoScales=true 且遭遇布局变动时，可能会“吞掉”触控板的放大事件
        if self.autoScales {
            self.autoScales = false
        }
        super.magnify(with: event)
    }
}

extension CustomPDFView: NSPopoverDelegate {}

struct PDFKitRepresentable: NSViewRepresentable {
    let pdfView: CustomPDFView
    @Binding var activeType: AnnotationType
    var inkColor: PlatformColor
    var selectedBatchID: String?
    
    func makeNSView(context: Context) -> CustomPDFView {
        pdfView.autoScales = true
        
        // [UI 优化] 原生逻辑：移除内部 ScrollView 获得焦点时的系统默认蓝色高亮外框
        pdfView.focusRingType = .none
        if let scrollView = pdfView.subviews.first(where: { $0 is NSScrollView }) as? NSScrollView {
            scrollView.focusRingType = .none
        }
        
        let memoryMode = MemoryMode.current
        pdfView.applyMemoryMode(memoryMode)
        pdfView.displaysPageBreaks = memoryMode == .performance
        
        return pdfView
    }
    
    func updateNSView(_ nsView: CustomPDFView, context: Context) {
        nsView.activeType = activeType
        nsView.inkColor = inkColor
        nsView.currentSelectedBatchID = selectedBatchID
    }
    
    /// SwiftUI 拆卸与文档关闭使用同一准备顺序，先停旧页工作及编辑状态，
    /// 再让 PDFKit 释放文档和瓦片；不能在释放过程中重新启动预热。
    static func dismantleNSView(_ nsView: CustomPDFView, coordinator: ()) {
        nsView.prepareForDocumentReplacement()
        nsView.document = nil
        nsView.removeFromSuperview()
    }
}
#endif
