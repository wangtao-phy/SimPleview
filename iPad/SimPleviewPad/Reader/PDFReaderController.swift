import UIKit
import PDFKit
import PencilKit
import SwiftUI

/// 原生 PDFView 负责静止的纸面。卷页时在它上方露出下一组页面的临时预览，
/// 手指松开并完成动画后才提交页码。
@MainActor
final class PDFReaderController: UIViewController, UIGestureRecognizerDelegate {
    let pdfView: ReadingPDFView?
    var onReadingTap: () -> Void
    private let session: NotebookSession
    private var softwarePages: [Int: UIHostingController<SoftwareBookPage>] = [:]
    private var displayedIndex: Int?
    private var needsInitialPosition = true
    private var bookViewport: CGRect?
    private var fittedPageIDs: [ObjectIdentifier] = []
    private var continuousLayout: ContinuousLayout?
    private var revision = -1
    private var showsAnnotations = true
    private var previews: [Int: CGImage] = [:]
    private var previewTask: Task<Void, Never>?
    private var candidate: Turn?
    private var swipeStartPage: Int?
    private var activeTurn: Turn?
    private var curl: PaperCurlView?
    private var pendingAdvance = false

    private struct ContinuousLayout {
        let autoScales: Bool
        let scale: CGFloat
        let minimum: CGFloat
        let maximum: CGFloat
        let displaysPageBreaks: Bool
    }

    private struct PageFrame {
        let index: Int
        let page: PDFPage
        let rect: CGRect
    }

    private struct BookFit {
        let pages: [PageFrame]
        let scale: CGFloat
    }

    private struct Turn {
        let from: Int
        let destination: Int
        let revision: Int
        let turningPage: Int
        let sheet: CGRect
        let spine: CGFloat?
        let nextPages: [PageFrame]
        let corner: CGPoint
        var direction: CGFloat { destination > from ? -1 : 1 }
    }

    private lazy var cornerPan: UIPanGestureRecognizer = {
        let pan = UIPanGestureRecognizer(target: self, action: #selector(pullCorner))
        pan.maximumNumberOfTouches = 1
        pan.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue),
                                 NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        pan.delegate = self
        return pan
    }()

    private lazy var doublePageTap: UITapGestureRecognizer = {
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapPageCorner(_:)))
        tap.numberOfTapsRequired = 2
        tap.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        tap.cancelsTouchesInView = false
        tap.delegate = self
        return tap
    }()

    private lazy var readingTap: UITapGestureRecognizer = {
        let tap = UITapGestureRecognizer(target: self, action: #selector(didTapReadingSurface(_:)))
        tap.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue),
                                 NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        tap.cancelsTouchesInView = false
        tap.delaysTouchesEnded = false
        tap.delegate = self
        return tap
    }()

    init(session: NotebookSession, pdfView: ReadingPDFView? = nil, onReadingTap: @escaping () -> Void) {
        self.session = session
        self.pdfView = pdfView
        self.onReadingTap = onReadingTap
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        view = UIView()
        view.backgroundColor = .secondarySystemBackground
        view.addGestureRecognizer(cornerPan)
        if let pdfView { embed(pdfView) }
        view.addGestureRecognizer(doublePageTap)
        view.addGestureRecognizer(readingTap)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if needsInitialPosition, !view.bounds.isEmpty {
            needsInitialPosition = false
            if session.pageTurning == .continuous, let pdfView {
                // 原生连续模式要等视口有尺寸再定位，避免初次布局的第一页通知覆盖阅读进度。
                pdfView.layoutIfNeeded()
                session.go(to: session.pageIndex)
                pdfView.isLayingOutPage = false
            }
        }
        guard session.pageTurning == .curl, bookViewport != view.bounds else { return }
        // 旋转或调整窗口大小时，旧手势对应的纸角已经失效。
        let wasDouble = bookViewport.map { $0.width > $0.height }
        cancelTurn()
        updatePageTap(reset: true)
        if let fit = bookFit(at: session.pageIndex) { layoutBook(fit) }
        if displayedIndex != nil, wasDouble != (pagesPerTurn == 2) {
            previews.removeAll()
            prepareNeighbors(of: session.pageIndex, coalescingEdits: false)
        }
    }

    deinit { previewTask?.cancel() }

    func update(resetTapsOnPageChange: Bool = true) {
        loadViewIfNeeded()
        let book = session.pageTurning == .curl
        if cornerPan.isEnabled != canTurn { cornerPan.isEnabled = canTurn }
        let changedPage = displayedIndex != session.pageIndex
        let resetTaps = resetTapsOnPageChange && changedPage
        if resetTaps {
            pendingAdvance = false
            swipeStartPage = nil
        }
        updatePageTap(reset: resetTaps)
        if let activeTurn, !canTurn || activeTurn.from != session.pageIndex || activeTurn.revision != session.revision {
            cancelTurn()
        }
        if !book {
            if displayedIndex != nil {
                stop()
                displayedIndex = nil
                bookViewport = nil
                restoreContinuousMode(at: session.pageIndex)
            }
            return
        }
        let appearanceChanged = revision != session.revision || showsAnnotations != session.annotationsVisible
        guard changedPage || appearanceChanged else { return }
        let hadPage = displayedIndex != nil
        displayedIndex = session.pageIndex
        if appearanceChanged {
            revision = session.revision
            showsAnnotations = session.annotationsVisible
            previews.removeAll()
        }
        if let fit = bookFit(at: session.pageIndex),
           bookViewport != view.bounds || fittedPageIDs != fit.pages.map({ ObjectIdentifier($0.page) }) {
            layoutBook(fit)
        }
        prepareNeighbors(of: session.pageIndex, coalescingEdits: hadPage && !changedPage)
    }

    private var canTurn: Bool {
        session.pageTurning == .curl && !session.adjustingInk && !session.isUsingTool
            && !(session.writing && session.fingerDrawing)
    }

    private func updatePageTap(reset: Bool) {
        if reset { doublePageTap.isEnabled = false }
        if doublePageTap.isEnabled != canTurn { doublePageTap.isEnabled = canTurn }
    }

    private var displayedBook: BookFit? {
        guard canTurn, displayedIndex == session.pageIndex, bookViewport == view.bounds else { return nil }
        return bookFit(at: session.pageIndex)
    }

    private func embed(_ child: UIView) {
        child.frame = view.bounds
        child.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(child)
    }

    private var pagesPerTurn: Int { view.bounds.width > view.bounds.height ? 2 : 1 }

    private func spreadStart(for index: Int) -> Int { index - index % pagesPerTurn }

    /// 一组纸面共享整页缩放比例。原生视图用它锁定缩放，兼容阅读和预览用各页矩形定位。
    private func bookFit(at index: Int) -> BookFit? {
        let viewport = view.bounds
        guard !viewport.isEmpty, let document = session.document, (0..<document.pageCount).contains(index) else { return nil }
        let first = spreadStart(for: index)
        let indices = first..<min(first + pagesPerTurn, document.pageCount)
        var pages: [(index: Int, page: PDFPage, size: CGSize)] = []
        for index in indices {
            guard let page = document.page(at: index) else { return nil }
            let size = page.bounds(for: .cropBox).size
            guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return nil }
            let rotated = page.rotation % 180 != 0
            pages.append((index, page, rotated ? CGSize(width: size.height, height: size.width) : size))
        }
        let width = pages.reduce(CGFloat.zero) { $0 + $1.size.width }
        let height = pages.map(\.size.height).max() ?? 0
        let scale = min(viewport.width / width, viewport.height / height)
        guard scale.isFinite, scale > 0 else { return nil }
        var x = viewport.midX - width * scale / 2
        let frames = pages.map { index, page, size in
            let rect = CGRect(x: x, y: viewport.midY - size.height * scale / 2,
                              width: size.width * scale, height: size.height * scale)
            x = rect.maxX
            return PageFrame(index: index, page: page, rect: rect)
        }
        return BookFit(pages: frames, scale: scale)
    }

    private func layoutBook(_ fit: BookFit) {
        guard let page = fit.pages.first?.page else { return }
        bookViewport = view.bounds
        fittedPageIDs = fit.pages.map { ObjectIdentifier($0.page) }
        if let pdfView {
            pdfView.isLayingOutPage = true
            defer { pdfView.isLayingOutPage = false }
            if continuousLayout == nil {
                continuousLayout = ContinuousLayout(autoScales: pdfView.autoScales, scale: pdfView.scaleFactor,
                    minimum: pdfView.minScaleFactor, maximum: pdfView.maxScaleFactor,
                    displaysPageBreaks: pdfView.displaysPageBreaks)
                pdfView.autoScales = false
                pdfView.displaysPageBreaks = false
            }
            let mode: PDFDisplayMode = pagesPerTurn == 2 ? .twoUp : .singlePage
            if pdfView.displayMode != mode {
                pdfView.displaysAsBook = false
                pdfView.displayMode = mode
            }
            if pdfView.currentPage !== page { pdfView.go(to: page) }
            pdfView.layoutIfNeeded()
            // 相等的上下限锁定整页尺寸，也约束 PDF 链接携带的缩放值。
            // PDFKit 换页时会重算上下限，因此锁定放在换页后。
            setScaleLimits(in: pdfView, minimum: fit.scale, maximum: fit.scale)
            if pdfView.scaleFactor != fit.scale { pdfView.scaleFactor = fit.scale }
        } else if let renderer = session.softwareRenderer {
            let visible = Set(fit.pages.map(\.index))
            for index in softwarePages.keys.filter({ !visible.contains($0) }) {
                guard let host = softwarePages.removeValue(forKey: index) else { continue }
                host.willMove(toParent: nil)
                host.view.removeFromSuperview()
                host.removeFromParent()
            }
            for page in fit.pages {
                if let host = softwarePages[page.index] {
                    host.view.frame = page.rect
                    continue
                }
                let host = UIHostingController(rootView: SoftwareBookPage(renderer: renderer, index: page.index))
                // 纸面已在外层居中；避免状态栏和底部安全区再次缩小位图。
                host.safeAreaRegions = []
                addChild(host)
                host.view.frame = page.rect
                view.addSubview(host.view)
                host.didMove(toParent: self)
                softwarePages[page.index] = host
            }
        }
    }

    private func restoreContinuousMode(at index: Int) {
        guard let pdfView, let layout = continuousLayout else { return }
        continuousLayout = nil
        pdfView.isLayingOutPage = true
        defer { pdfView.isLayingOutPage = false }
        pdfView.displayMode = .singlePageContinuous
        pdfView.displaysPageBreaks = layout.displaysPageBreaks
        setScaleLimits(in: pdfView, minimum: layout.minimum, maximum: layout.maximum)
        if layout.autoScales { pdfView.autoScales = true } else { pdfView.scaleFactor = layout.scale }
        // 先让缩放和连续页树就位，再定位当前页，避免缩放锚点把视口推到邻页。
        pdfView.layoutIfNeeded()
        if let page = session.document?.page(at: index) { pdfView.go(to: page) }
    }

    private func setScaleLimits(in view: PDFView, minimum: CGFloat, maximum: CGFloat) {
        guard view.minScaleFactor != minimum || view.maxScaleFactor != maximum else { return }
        // 新区间在原上限之上时先放开上限，避免设置中途出现反向区间。
        if minimum > view.maxScaleFactor {
            view.maxScaleFactor = maximum
            view.minScaleFactor = minimum
        } else {
            view.minScaleFactor = minimum
            view.maxScaleFactor = maximum
        }
    }

    private func prepareNeighbors(of index: Int, coalescingEdits: Bool) {
        previewTask?.cancel()
        guard let count = session.document?.pageCount else { return }
        let length = pagesPerTurn, first = spreadStart(for: index)
        let indices = [first + length, first, first - length].flatMap { $0..<($0 + length) }
            .filter { (0..<count).contains($0) }
        // 双页时最多缓存六张纸。降低过渡纹理尺寸，常驻预算与单页接近。
        let dimension: CGFloat = length == 2 ? 1024 : 1536
        previews = previews.filter { indices.contains($0.key) }
        let missing = indices.filter { previews[$0] == nil }
        guard !missing.isEmpty else { return }
        let renderer = session.softwareRenderer
        let storage = session.storage
        let annotations = showsAnnotations
        // 只保留当前组与相邻组的纹理，卷页中的每一帧只更新图层。
        previewTask = Task(priority: .utility) { [weak self] in
            // 笔迹或批注连续变化时，只为最后一次编辑生成预览。
            if coalescingEdits {
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            if let renderer {
                for index in missing {
                    let data = try? await renderer.image(page: index, maximumDimension: Int(dimension))
                    guard !Task.isCancelled else { return }
                    self?.receivePreview(data, at: index)
                }
            } else if let snapshot = try? self?.session.previewSnapshot() {
                let images = try? await storage.pageImages(snapshot, pages: missing, maximumDimension: dimension,
                                                           showsAnnotations: annotations)
                guard !Task.isCancelled, let images else { return }
                for (index, data) in images { self?.receivePreview(data, at: index) }
            }
        }
    }

    private func receivePreview(_ data: Data?, at index: Int) {
        guard let data, let image = UIImage(data: data)?.cgImage else { return }
        previews[index] = image
        curl?.setPreview(image, at: index)
        if let activeTurn, activeTurn.spine == nil, activeTurn.turningPage == index {
            curl?.setPaperPrint(image)
        }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if gestureRecognizer === readingTap { return canUseReadingTap(at: touch) }
        guard let fit = displayedBook else { return false }
        let position = touch.location(in: view)
        if gestureRecognizer !== cornerPan {
            return canTapPageCorner(at: position, in: fit)
        }
        guard activeTurn == nil else { return false }
        swipeStartPage = nil
        if touch.type == .direct, spreadStart(for: session.pageIndex) > 0, !hasTextSelection {
            swipeStartPage = session.pageIndex
        }
        candidate = cornerTurn(at: position, in: fit)
        return candidate != nil || swipeStartPage != nil
    }

    private var hasTextSelection: Bool {
        pdfView?.currentSelection?.string?.isEmpty == false
    }

    private var canToggleControls: Bool {
        session.document != nil && !session.writing && !session.adjustingInk && !session.isUsingTool && activeTurn == nil
    }

    private func canUseReadingTap(at touch: UITouch) -> Bool {
        // 已选中文字时，第一次点按仍交给 PDFKit 取消选区。书写和调整笔迹时保留工具栏。
        guard canToggleControls, !hasTextSelection, !(touch.view is UIControl) else { return false }
        guard let pdfView else { return true }
        let point = touch.location(in: pdfView)
        guard let page = pdfView.page(for: point, nearest: false) else { return true }
        let pagePoint = pdfView.convert(point, to: page)
        if let annotation = page.annotation(at: pagePoint) {
            if annotation.type == PDFAnnotationSubtype.link.rawValue || annotation.type == PDFAnnotationSubtype.widget.rawValue {
                return false
            }
            if session.annotationsVisible && annotation.shouldDisplay { return false }
        }
        return true
    }

    @objc private func didTapReadingSurface(_ tap: UITapGestureRecognizer) {
        guard tap.state == .ended, canToggleControls else { return }
        onReadingTap()
    }

    private func cornerTurn(at position: CGPoint, in fit: BookFit) -> Turn? {
        let forward = position.x >= view.bounds.midX
        let turningPage = forward ? fit.pages.last : fit.pages.first
        guard let turningPage else { return nil }
        let sheet = pageRectangle(for: turningPage)
        guard !sheet.isEmpty else { return nil }
        let right = fit.pages.count == 1 ? position.x >= sheet.midX : forward
        let bottom = position.y >= sheet.midY
        let corner = CGPoint(x: right ? sheet.maxX : sheet.minX, y: bottom ? sheet.maxY : sheet.minY)
        let windowCorner = CGPoint(x: right ? view.bounds.maxX : view.bounds.minX,
                                   y: bottom ? view.bounds.maxY : view.bounds.minY)
        // 纸面与窗口角落都可起手，适应横竖页留白。按短边扩大热区，中心区域仍留给正文。
        let nearPaper = isNearCorner(position, corner: corner, in: sheet)
        let nearWindow = isNearCorner(position, corner: windowCorner, in: view.bounds)
        guard nearPaper || nearWindow else { return nil }
        return pageTurn(from: fit, page: turningPage, sheet: sheet, corner: corner)
    }

    private func pageRectangle(for frame: PageFrame) -> CGRect {
        guard let pdfView else { return frame.rect }
        let bounds = frame.page.bounds(for: .cropBox)
        return pdfView.convert(pdfView.convert(bounds, from: frame.page), to: view)
    }

    private func isNearCorner(_ position: CGPoint, corner: CGPoint, in rect: CGRect) -> Bool {
        let reach = min(200, max(108, min(rect.width, rect.height) * 0.30))
        return abs(position.x - corner.x) <= reach && abs(position.y - corner.y) <= reach
    }

    private func canTapPageCorner(at position: CGPoint, in fit: BookFit) -> Bool {
        guard let frame = fit.pages.last else { return false }
        let sheet = pageRectangle(for: frame)
        let paperCorner = CGPoint(x: sheet.maxX, y: sheet.maxY)
        let viewport = view.bounds
        let windowCorner = CGPoint(x: viewport.maxX, y: viewport.maxY)
        let nearPaper = position.x >= sheet.midX && position.y >= sheet.midY
            && isNearCorner(position, corner: paperCorner, in: sheet)
        let nearWindow = position.x >= viewport.midX && position.y >= viewport.midY
            && isNearCorner(position, corner: windowCorner, in: viewport)
        guard !sheet.isEmpty, nearPaper || nearWindow else { return false }

        let pagePoint: CGPoint
        if let pdfView {
            let point = view.convert(position, to: pdfView)
            guard let page = pdfView.page(for: point, nearest: false) else { return true }
            guard page === frame.page else { return false }
            pagePoint = pdfView.convert(point, to: page)
        } else {
            guard sheet.contains(position) else { return true }
            guard let reference = frame.page.pageRef else { return false }
            // 兼容模式与位图渲染共用 cropBox 变换，旋转后的 PDF 也按纸面坐标命中。
            let transform = reference.getDrawingTransform(.cropBox, rect: CGRect(origin: .zero, size: sheet.size),
                                                          rotate: 0, preserveAspectRatio: true)
            pagePoint = CGPoint(x: position.x - sheet.minX, y: sheet.maxY - position.y).applying(transform.inverted())
        }

        let page = frame.page
        guard page.annotation(at: pagePoint) == nil else { return false }
        // 部分 PDF 在空白处也会返回最近的词。用实际字框区分文字与空白。
        if let word = page.selectionForWord(at: pagePoint),
           word.bounds(for: page).insetBy(dx: -2, dy: -2).contains(pagePoint) { return false }
        guard session.annotationsVisible else { return true }
        let crop = page.bounds(for: .cropBox)
        let inkPoint = CGPoint(x: pagePoint.x - crop.minX, y: crop.maxY - pagePoint.y)
        return !session.drawing(for: page).strokes.contains { $0.renderBounds.contains(inkPoint) }
    }

    private func pageTurn(from fit: BookFit, page: PageFrame, sheet: CGRect, corner: CGPoint) -> Turn? {
        let index = session.pageIndex
        let forward = corner.x > sheet.midX
        let destination = spreadStart(for: index) + (forward ? pagesPerTurn : -pagesPerTurn)
        guard let next = bookFit(at: destination) else { return nil }
        let spine = fit.pages.count == 2 ? (forward ? sheet.minX : sheet.maxX) : nil
        return Turn(from: index, destination: destination, revision: session.revision,
                    turningPage: page.index, sheet: sheet, spine: spine, nextPages: next.pages, corner: corner)
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === readingTap {
            guard canToggleControls else { return false }
            guard let pdfView else { return true }
            // 用标注编辑原有的曲线命中判定。圈内的空白仍能切换控件，只在识别单击时检查笔迹。
            return pdfView.hitsInk?(gestureRecognizer.location(in: pdfView)) != true
        }
        guard gestureRecognizer === cornerPan else { return true }
        let velocity = cornerPan.velocity(in: view)
        let swipingBack = swipeStartPage != nil && isRightSwipe(velocity)
        if let candidate, candidate.direction > 0 || !swipingBack {
            let verticalDirection: CGFloat = candidate.corner.y < candidate.sheet.midY ? 1 : -1
            if velocity.x * candidate.direction > 0 || velocity.y * verticalDirection > 0 { return true }
        }
        // 右侧纸角向右滑也可回翻；从纸角朝页内拖动则保留跟手卷页。
        candidate = nil
        return swipingBack
    }

    private func isRightSwipe(_ movement: CGPoint) -> Bool {
        movement.x > abs(movement.y) * 1.5
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        // 只有角落内侧的拖动才优先于 PDFKit 的平移，其他触摸仍由正文处理。
        gestureRecognizer === cornerPan && candidate != nil && otherGestureRecognizer is UIPanGestureRecognizer
            && otherGestureRecognizer.view?.isDescendant(of: view) == true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRequireFailureOf otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        // 纸角双击翻页和 PDFKit 的多击手势优先，避免一次双击同时改变工具栏显隐。
        guard gestureRecognizer === readingTap, let tap = otherGestureRecognizer as? UITapGestureRecognizer,
              tap.numberOfTapsRequired > 1, let target = tap.view else { return false }
        return target === view || target.isDescendant(of: view)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === readingTap {
            return otherGestureRecognizer is UITapGestureRecognizer && otherGestureRecognizer !== doublePageTap
        }
        if gestureRecognizer === cornerPan {
            // 正文右滑在松手时才判定，期间继续允许 PDFKit 自己处理滚动视图。
            return candidate == nil && activeTurn == nil && swipeStartPage != nil
                && (otherGestureRecognizer.view as? UIScrollView)?.panGestureRecognizer === otherGestureRecognizer
        }
        // 空白角落可以与 PDFKit 本身的点按共存。正文中的文字和标注在落指阶段就已排除。
        guard let pdfView else { return false }
        return otherGestureRecognizer is UITapGestureRecognizer
            && otherGestureRecognizer.view?.isDescendant(of: pdfView) == true
    }

    @objc private func tapPageCorner(_ tap: UITapGestureRecognizer) {
        guard tap.state == .ended, displayedBook != nil else { return }
        if activeTurn != nil {
            pendingAdvance = true
        } else {
            startAutomaticTurn(forward: true)
        }
    }

    private func startAutomaticTurn(forward: Bool) {
        guard let fit = displayedBook else { return }
        guard let page = forward ? fit.pages.last : fit.pages.first else { return }
        let sheet = pageRectangle(for: page)
        let corner = CGPoint(x: forward ? sheet.maxX : sheet.minX, y: sheet.maxY)
        guard !sheet.isEmpty, let turn = pageTurn(from: fit, page: page, sheet: sheet, corner: corner) else { return }
        beginTurn(turn)
        finishTurn(commit: true)
    }

    private func beginTurn(_ turn: Turn) {
        activeTurn = turn
        candidate = nil
        // 手指拖动及点按复用同一个卷页动画，始终等动画结束再切换实际页码。
        let overlay = PaperCurlView(viewport: view.bounds, sheet: turn.sheet, corner: turn.corner,
                                    spine: turn.spine, print: previews[turn.turningPage],
                                    nextPages: turn.nextPages.map {
                                        (index: $0.index, frame: $0.rect, image: previews[$0.index])
                                    })
        view.addSubview(overlay)
        curl = overlay
    }

    @objc private func pullCorner() {
        switch cornerPan.state {
        case .began:
            guard let candidate else { return }
            beginTurn(candidate)
            moveCorner(for: candidate)
        case .changed:
            if let activeTurn { moveCorner(for: activeTurn) }
        case .ended:
            defer { swipeStartPage = nil }
            let movement = cornerPan.translation(in: view)
            let distance = min(120, max(76, view.bounds.width * 0.12))
            let swipedBack = swipeStartPage == session.pageIndex && !hasTextSelection
                && movement.x >= distance && isRightSwipe(movement)
            guard let activeTurn else {
                if swipedBack { startAutomaticTurn(forward: false) }
                return
            }
            moveCorner(for: activeTurn)
            let travel = movement.x * activeTurn.direction
            let speed = cornerPan.velocity(in: view).x * activeTurn.direction
            let momentum = max(-0.13, min(0.13, speed * 0.11 / activeTurn.sheet.width))
            let crossedThreshold = travel / activeTurn.sheet.width + momentum >= 0.34
            finishTurn(commit: crossedThreshold || (activeTurn.direction > 0 && swipedBack))
        case .cancelled, .failed:
            swipeStartPage = nil
            finishTurn(commit: false)
        default:
            break
        }
    }

    private func moveCorner(for turn: Turn) {
        let drag = cornerPan.translation(in: view)
        let travel = max(0, drag.x * turn.direction)
        // 横屏纸角最多到达书脊的镜像位置，避免把翻过的纸张拖出书本。
        let inward = turn.spine == nil ? travel : min(travel, 2 * turn.sheet.width)
        let vertical = turn.corner.y < turn.sheet.midY ? max(0, drag.y) : min(0, drag.y)
        curl?.move(to: CGPoint(x: turn.corner.x + inward * turn.direction, y: turn.corner.y + vertical))
    }

    private func finishTurn(commit: Bool) {
        guard let activeTurn, let curl else { return }
        let completion = { [weak self] in
            guard let self else { return }
            let overlay = self.curl
            self.curl = nil
            self.activeTurn = nil
            if commit, self.session.pageIndex == activeTurn.from, self.session.revision == activeTurn.revision {
                self.session.go(to: activeTurn.destination)
            }
            // 手势翻页提交时保留正在识别的点按序列。跳页或旋转才清空它。
            self.update(resetTapsOnPageChange: false)
            overlay?.removeFromSuperview()
            if self.pendingAdvance {
                self.pendingAdvance = false
                self.startAutomaticTurn(forward: true)
            }
        }
        curl.finish(turningPage: commit, completion: completion)
    }

    private func cancelTurn() {
        curl?.stop()
        curl?.removeFromSuperview()
        curl = nil
        activeTurn = nil
        candidate = nil
        swipeStartPage = nil
        pendingAdvance = false
    }

    func stop() {
        cancelTurn()
        doublePageTap.isEnabled = false
        previewTask?.cancel()
        previewTask = nil
        previews.removeAll()
    }
}

enum PageTurning: String, CaseIterable, Identifiable {
    case continuous, curl
    var id: String { rawValue }
    var title: String { self == .continuous ? "连续滚动" : "仿真翻书" }
}
