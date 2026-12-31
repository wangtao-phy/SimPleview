import UIKit
import PDFKit
import SwiftUI

/// 原生 PDFView 始终负责当前页。卷页时在它上方露出相邻页的临时预览，
/// 手指松开并完成动画后才提交页码。
@MainActor
final class PDFReaderController: UIViewController, UIGestureRecognizerDelegate {
    let pdfView: ReadingPDFView?
    private let session: NotebookSession
    private var softwarePage: UIHostingController<SoftwareBookPage>?
    private var displayedIndex: Int?
    private var bookViewport: CGRect?
    private var continuousLayout: ContinuousLayout?
    private var revision = -1
    private var showsAnnotations = true
    private var previews: [Int: CGImage] = [:]
    private var previewTask: Task<Void, Never>?
    private var candidate: Turn?
    private var activeTurn: Turn?
    private var curl: PaperCurlView?

    private struct ContinuousLayout {
        let autoScales: Bool
        let scale: CGFloat
        let minimum: CGFloat
        let maximum: CGFloat
        let displaysPageBreaks: Bool
    }

    private struct PageFit {
        let rect: CGRect
        let scale: CGFloat
    }

    private struct Turn {
        let from: Int
        let destination: Int
        let revision: Int
        let sheet: CGRect
        let nextSheet: CGRect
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

    init(session: NotebookSession, pdfView: ReadingPDFView? = nil) {
        self.session = session
        self.pdfView = pdfView
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        view = UIView()
        view.backgroundColor = .secondarySystemBackground
        view.addGestureRecognizer(cornerPan)
        if let pdfView { embed(pdfView) }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard session.pageTurning == .curl, bookViewport != view.bounds else { return }
        // 旋转或调整窗口大小时，旧手势对应的纸角已经失效。
        cancelTurn()
        layoutBookPage(at: session.pageIndex)
    }

    deinit { previewTask?.cancel() }

    func update() {
        loadViewIfNeeded()
        let book = session.pageTurning == .curl
        if cornerPan.isEnabled != canTurn { cornerPan.isEnabled = canTurn }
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
        let changedPage = displayedIndex != session.pageIndex
        let appearanceChanged = revision != session.revision || showsAnnotations != session.annotationsVisible
        guard changedPage || appearanceChanged else { return }
        let hadPage = displayedIndex != nil
        displayedIndex = session.pageIndex
        if appearanceChanged {
            revision = session.revision
            showsAnnotations = session.annotationsVisible
            previews.removeAll()
        }
        if changedPage || pdfView?.currentPage !== session.document?.page(at: session.pageIndex) {
            layoutBookPage(at: session.pageIndex)
        }
        prepareNeighbors(of: session.pageIndex, coalescingEdits: hadPage && !changedPage)
    }

    private var canTurn: Bool {
        session.pageTurning == .curl && !session.adjustingInk && !session.isUsingTool
            && !(session.writing && session.fingerDrawing)
    }

    private func embed(_ child: UIView) {
        child.frame = view.bounds
        child.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(child)
    }

    /// 页面、卷页纹理及四角命中共用同一份整页几何。
    private func pageFit(for page: PDFPage) -> PageFit? {
        let box = page.bounds(for: .cropBox)
        let viewport = view.bounds
        guard !viewport.isEmpty, box.width.isFinite, box.height.isFinite,
              box.width > 0, box.height > 0 else { return nil }
        let size = page.rotation % 180 == 0 ? box.size : CGSize(width: box.height, height: box.width)
        let scale = min(viewport.width / size.width, viewport.height / size.height)
        guard scale.isFinite, scale > 0 else { return nil }
        let width = size.width * scale, height = size.height * scale
        let rect = CGRect(x: viewport.midX - width / 2, y: viewport.midY - height / 2, width: width, height: height)
        return PageFit(rect: rect, scale: scale)
    }

    private func layoutBookPage(at index: Int) {
        guard let page = session.document?.page(at: index), let fit = pageFit(for: page) else { return }
        bookViewport = view.bounds
        if let pdfView {
            pdfView.isLayingOutPage = true
            defer { pdfView.isLayingOutPage = false }
            if continuousLayout == nil {
                continuousLayout = ContinuousLayout(autoScales: pdfView.autoScales, scale: pdfView.scaleFactor,
                    minimum: pdfView.minScaleFactor, maximum: pdfView.maxScaleFactor,
                    displaysPageBreaks: pdfView.displaysPageBreaks)
                pdfView.autoScales = false
                pdfView.displaysPageBreaks = false
                pdfView.displayMode = .singlePage
            }
            if pdfView.currentPage !== page { pdfView.go(to: page) }
            pdfView.layoutIfNeeded()
            // 相等的上下限锁定整页尺寸，也约束 PDF 链接携带的缩放值。
            // PDFKit 换页时会重算上下限，因此锁定放在换页后。
            setScaleLimits(in: pdfView, minimum: fit.scale, maximum: fit.scale)
            if pdfView.scaleFactor != fit.scale { pdfView.scaleFactor = fit.scale }
        } else if let renderer = session.softwareRenderer {
            if let softwarePage {
                softwarePage.view.frame = fit.rect
                if softwarePage.rootView.index != index {
                    softwarePage.rootView = SoftwareBookPage(renderer: renderer, index: index)
                }
            } else {
                let host = UIHostingController(rootView: SoftwareBookPage(renderer: renderer, index: index))
                // 纸面已在外层居中；避免状态栏和底部安全区再次缩小位图。
                host.safeAreaRegions = []
                addChild(host)
                host.view.frame = fit.rect
                view.addSubview(host.view)
                host.didMove(toParent: self)
                softwarePage = host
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
        let indices = [index + 1, index, index - 1].filter { (0..<count).contains($0) }
        previews = previews.filter { indices.contains($0.key) }
        let missing = indices.filter { previews[$0] == nil }
        guard !missing.isEmpty else { return }
        let renderer = session.softwareRenderer
        let storage = session.storage
        let annotations = showsAnnotations
        // 只保留当前页与相邻页的纹理，卷页中的每一帧只更新图层。
        previewTask = Task(priority: .utility) { [weak self] in
            // 笔迹或批注连续变化时，只为最后一次编辑生成预览。
            if coalescingEdits {
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            if let renderer {
                for index in missing {
                    let data = try? await renderer.image(page: index, maximumDimension: 1536)
                    guard !Task.isCancelled else { return }
                    self?.receivePreview(data, at: index)
                }
            } else if let snapshot = try? self?.session.previewSnapshot() {
                let images = try? await storage.pageImages(snapshot, pages: missing, maximumDimension: 1536,
                                                           showsAnnotations: annotations)
                guard !Task.isCancelled, let images else { return }
                for (index, data) in images { self?.receivePreview(data, at: index) }
            }
        }
    }

    private func receivePreview(_ data: Data?, at index: Int) {
        guard let data, let image = UIImage(data: data)?.cgImage else { return }
        previews[index] = image
        if activeTurn?.destination == index { curl?.setPreview(image) }
        if activeTurn?.from == index { curl?.setPaperPrint(image) }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        let index = session.pageIndex
        guard canTurn, activeTurn == nil, displayedIndex == index, bookViewport == view.bounds,
              let document = session.document,
              let page = document.page(at: index), let sheet = pageFit(for: page)?.rect else { return false }
        let position = touch.location(in: view)
        let right = position.x >= sheet.midX, bottom = position.y >= sheet.midY
        let corner = CGPoint(x: right ? sheet.maxX : sheet.minX, y: bottom ? sheet.maxY : sheet.minY)
        let windowCorner = CGPoint(x: right ? view.bounds.maxX : view.bounds.minX,
                                   y: bottom ? view.bounds.maxY : view.bounds.minY)
        // 留出内侧落点，避免必须从 iPadOS 的窗口缩放手柄或屏幕边缘起手。
        // 横竖页留白不同，也可以从对应的窗口角落向内拖动。
        let paperReach = min(112, max(64, min(sheet.width, sheet.height) * 0.18))
        let windowReach = min(112, max(64, min(view.bounds.width, view.bounds.height) * 0.18))
        let nearPaper = abs(position.x - corner.x) <= paperReach && abs(position.y - corner.y) <= paperReach
        let nearWindow = abs(position.x - windowCorner.x) <= windowReach && abs(position.y - windowCorner.y) <= windowReach
        let destination = index + (right ? 1 : -1)
        guard nearPaper || nearWindow,
              (0..<document.pageCount).contains(destination),
              let nextPage = document.page(at: destination),
              let nextSheet = pageFit(for: nextPage)?.rect else { return false }
        candidate = Turn(from: index, destination: destination, revision: session.revision,
                         sheet: sheet, nextSheet: nextSheet, corner: corner)
        return true
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let candidate else { return false }
        let velocity = cornerPan.velocity(in: view)
        let verticalDirection: CGFloat = candidate.corner.y < candidate.sheet.midY ? 1 : -1
        return velocity.x * candidate.direction > 0 || velocity.y * verticalDirection > 0
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        // 只有角落内侧的拖动才优先于 PDFKit 的平移，其他触摸仍由正文处理。
        otherGestureRecognizer is UIPanGestureRecognizer
            && otherGestureRecognizer.view?.isDescendant(of: view) == true
    }

    @objc private func pullCorner() {
        switch cornerPan.state {
        case .began:
            guard let candidate else { return }
            activeTurn = candidate
            self.candidate = nil
            // 用户明确选择了仿真翻书，低动态设置只缩短松手过渡，保留手指控制的卷曲。
            let overlay = PaperCurlView(viewport: view.bounds, sheet: candidate.sheet, corner: candidate.corner,
                                        print: previews[candidate.from], nextSheet: candidate.nextSheet,
                                        preview: previews[candidate.destination])
            view.addSubview(overlay)
            curl = overlay
            moveCorner(for: candidate)
        case .changed:
            if let activeTurn { moveCorner(for: activeTurn) }
        case .ended:
            guard let activeTurn else { return }
            moveCorner(for: activeTurn)
            let travel = cornerPan.translation(in: view).x * activeTurn.direction
            let speed = cornerPan.velocity(in: view).x * activeTurn.direction
            let momentum = max(-0.13, min(0.13, speed * 0.11 / activeTurn.sheet.width))
            finishTurn(commit: travel / activeTurn.sheet.width + momentum >= 0.34)
        case .cancelled, .failed:
            finishTurn(commit: false)
        default:
            break
        }
    }

    private func moveCorner(for turn: Turn) {
        let drag = cornerPan.translation(in: view)
        let inward = max(0, drag.x * turn.direction)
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
            self.update()
            overlay?.removeFromSuperview()
        }
        curl.finish(turningPage: commit, completion: completion)
    }

    private func cancelTurn() {
        curl?.stop()
        curl?.removeFromSuperview()
        curl = nil
        activeTurn = nil
        candidate = nil
    }

    func stop() {
        cancelTurn()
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
