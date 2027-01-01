import SwiftUI
import PDFKit
import PencilKit

/// 文字输入持有明确的页面/标注目标；弹窗期间翻页不会把文字写到另一页。
struct AnnotationTextRequest: Identifiable {
    let id = UUID()
    let page: PDFPage
    let annotation: PDFAnnotation?
    let bounds: CGRect
}

@MainActor
final class NotebookSession: ObservableObject {
    let url: URL
    let webDAV: WebDAVDocument?
    var title: String { webDAV?.title ?? url.deletingPathExtension().lastPathComponent }
    let storage = NotebookStorage(recoveryDirectory: URL.documentsDirectory.appendingPathComponent("恢复的笔记", isDirectory: true))
    @Published private(set) var document: PDFDocument?
    @Published private(set) var revision = 0
    @Published private(set) var savedRevision = 0
    @Published private(set) var isSaving = false
    @Published var error: String?
    @Published var textRequest: AnnotationTextRequest?
    // 弹窗关闭会清空 error；打开失败的页面仍需保留原因和重试入口，不能
    // 因为用户点了“好”就重新显示一个没有任务在执行的加载指示器。
    @Published private(set) var openingFailure: String?
    @Published var pageIndex = 0 {
        didSet {
            if pageIndex != oldValue, document != nil, !isClosed { scheduleReadingPositionSave() }
        }
    }
    @Published var writing = false
    @Published var adjustingInk = false
    @Published var pageTurning = PageTurning(rawValue: UserDefaults.standard.string(forKey: "padPageTurning") ?? "") ?? .continuous {
        didSet { UserDefaults.standard.set(pageTurning.rawValue, forKey: "padPageTurning") }
    }
    @Published var annotationsVisible = true
    @Published var fingerDrawing = false
    @Published var newPagePaper: NotebookPaper?
    weak var pdfView: PDFView?
    private(set) var softwareRenderer: SoftwarePageRenderer?
    var isReadOnly: Bool { readOnlyMessage != nil }
    var readOnlyMessage: String? {
        if softwareRenderer != nil {
            return "系统原生图形服务暂不可用，已用兼容模式打开。可以翻页、跳页和搜索。连续滚动支持双指缩放。"
        }
        return nil
    }
    @Published private(set) var webDAVStatus = WebDAVUploadQueue.Status.synced
    private var hasSeparateRecovery = false
    var canSyncWebDAV: Bool { !hasSeparateRecovery && (dirty || webDAVStatus != .synced) }
    var canvas: PKCanvasView?
    @Published var isUsingTool = false
    private var notebookPaper: NotebookPaper?
    var isNotebook: Bool { notebookPaper != nil }
    @Published private(set) var canUndo = false
    @Published private(set) var canRedo = false
    lazy var editingUndoManager = NotebookUndoManager(session: self)
    var drawingDidChange: ((PDFPage, PKDrawing) -> Void)?
    // 历史属于文档，而非可能被 PDFKit 回收的画布。闭包接收会话参数，
    // 不捕获会话本身；最多保留 50 次编辑，限制旧笔迹与页面的驻留量。
    private struct Edit {
        let undo: (NotebookSession) -> Void
        let redo: (NotebookSession) -> Void
    }
    private var undoEdits: [Edit] = []
    private var redoEdits: [Edit] = []
    // 保留有笔迹的页面对象。PDFKit 可重新创建普通页面的包装对象，不能只存地址。
    private var drawings: [PDFPage: PKDrawing] = [:]
    private let emptyDrawing = PKDrawing()
    private enum Version {
        case local(PadFileVersion)
        case webDAV(WebDAVUploadQueue.Basis)
    }
    private var version: Version?
    private var background: Data?
    private var initialPreviewData: Data?
    private var debounce: Task<Void, Never>?
    private var saveTask: Task<Bool, Never>?
    private let readingPositionKey: String
    private var readingPositionSave: Task<Void, Never>?
    private var hasScope = false
    private var isOpening = false
    private var isClosed = false
    var dirty: Bool { revision != savedRevision }

    init(url: URL) {
        self.url = url
        webDAV = nil
        readingPositionKey = ReadingPositions.key(for: url)
    }
    init(webDAV: WebDAVDocument) {
        url = webDAV.url
        self.webDAV = webDAV
        readingPositionKey = ReadingPositions.key(for: url, webDAV: webDAV)
    }
    deinit {
        debounce?.cancel()
        readingPositionSave?.cancel()
        if hasScope { url.stopAccessingSecurityScopedResource() }
    }

    func open() async {
        guard document == nil, !isOpening, !isClosed, !Task.isCancelled else { return }
        isOpening = true
        openingFailure = nil
        if webDAV == nil { hasScope = url.startAccessingSecurityScopedResource() }
        // 打开失败、任务取消或等待期间关闭，都必须释放本次权限租约。
        // 成功后由 close/deinit 接管，重复进入 open 不重复申请权限。
        defer {
            isOpening = false
            if document == nil, hasScope {
                url.stopAccessingSecurityScopedResource()
                hasScope = false
            }
        }
        do {
            // 文件读取和有时间上限的图形探测彼此独立，可同时开始。
            async let nativeAvailable = NativeRenderingCheck.isAvailable()
            let data: Data, version: Version
            if let webDAV {
                let opened = try await WebDAVUploadQueue.shared.open(webDAV)
                data = opened.0
                version = .webDAV(opened.1)
            } else {
                let local = try await storage.read(url)
                data = local.0
                version = .local(local.1)
            }
            try Task.checkCancellation()
            guard !isClosed else { return }
            let nativeRendering = await nativeAvailable
            let prepared = try await storage.prepareForOpening(data, editable: nativeRendering)
            try Task.checkCancellation()
            guard !isClosed else { return }
            notebookPaper = prepared.paper
            drawings = prepared.drawings
            if drawings.isEmpty {
                background = data
            } else {
                // 原文件自带笔迹外观，可供首次翻页预览。避免刚打开就为预览
                // 重新序列化已拆出可编辑笔迹的整本 PDF。
                initialPreviewData = data
            }
            if !nativeRendering { softwareRenderer = SoftwarePageRenderer(data: data) }
            self.version = version
            // 发布文档前确定初始页码，让两种渲染器第一次布局就有正确的目标。
            pageIndex = ReadingPositions.restorePage(for: readingPositionKey, count: prepared.document.pageCount)
            document = prepared.document
            error = nil
            if let webDAV {
                // 复用阅读器已收到的 PDF；封面渲染不阻塞页面出现，也不另发下载。
                Task(priority: .utility) { await DocumentCoverCache.shared.store(data, for: webDAV) }
            } else if case .local(let fileVersion) = version {
                Task(priority: .utility) { await DocumentCoverCache.shared.markOpened(url, version: fileVersion) }
            }
        } catch is CancellationError {
            if !isClosed { openingFailure = "打开已取消，请重试。" }
        } catch {
            guard !isClosed else { return }
            openingFailure = error.localizedDescription
            self.error = error.localizedDescription
        }
    }

    func drawing(for page: PDFPage) -> PKDrawing { drawings[page] ?? emptyDrawing }
    func update(_ drawing: PKDrawing, on page: PDFPage) {
        guard !isReadOnly, let document, page.document === document else { return }
        let previous = self.drawing(for: page)
        // PencilKit 的空绘图也可能带有不同的编辑状态；空白页之间没有笔迹修改。
        guard !previous.strokes.isEmpty || !drawing.strokes.isEmpty, previous != drawing else { return }
        applyDrawing(drawing, on: page)
        // 历史快照含有 PencilKit 的旧编辑状态。直接赋回画布虽然会暂时清除
        // 笔迹，但切换模式后继续书写可能把已撤销的笔迹重新带回。
        // 恢复时按目标笔画列表创建新的绘图状态；保留原始曲线、变换和遮罩，
        // 不复用旧绘图的编辑状态，也不在正常落笔时重建画布内容。
        record(undo: { $0.applyDrawing(PKDrawing(strokes: previous.strokes), on: page) },
               redo: { $0.applyDrawing(PKDrawing(strokes: drawing.strokes), on: page) })
    }
    private func applyDrawing(_ drawing: PKDrawing, on page: PDFPage) {
        guard page.document === document else { return }
        // 先更新模型再刷新原生画布，delegate 的回调即使晚到也不会重复登记。
        drawings[page] = drawing.strokes.isEmpty ? nil : drawing
        drawingDidChange?(page, drawing)
        changed()
    }
    private func record(undo: @escaping (NotebookSession) -> Void, redo: @escaping (NotebookSession) -> Void) {
        undoEdits.append(Edit(undo: undo, redo: redo))
        if undoEdits.count > 50 { undoEdits.removeFirst() }
        redoEdits.removeAll()
        refreshHistory()
    }
    private func refreshHistory() {
        canUndo = !undoEdits.isEmpty; canRedo = !redoEdits.isEmpty
        // PencilKit 工具面板也观察这个公开通知，从同一历史刷新按钮状态。
        NotificationCenter.default.post(name: .NSUndoManagerDidCloseUndoGroup, object: editingUndoManager)
    }
    func undo() {
        guard !isUsingTool, let edit = undoEdits.popLast() else { return }
        edit.undo(self); redoEdits.append(edit); refreshHistory()
    }
    func redo() {
        guard !isUsingTool, let edit = redoEdits.popLast() else { return }
        edit.redo(self); undoEdits.append(edit); refreshHistory()
    }
    func changed(backgroundChanged: Bool = false) {
        guard !isReadOnly, !isClosed else { return }
        if backgroundChanged { background = nil }
        initialPreviewData = nil
        revision += 1
        if !isUsingTool { scheduleSave() }
    }
    func scheduleSave() {
        debounce?.cancel()
        debounce = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            guard let self, !self.isUsingTool else { return }
            _ = await self.save()
        }
    }

    func previewSnapshot() throws -> PadSaveSnapshot {
        if let initialPreviewData { return PadSaveSnapshot(background: initialPreviewData, drawings: [:]) }
        return try snapshot()
    }

    func snapshot() throws -> PadSaveSnapshot {
        guard let document else { throw PadError.message("文档尚未打开。") }
        if background == nil { background = document.dataRepresentation() }
        guard let background else { throw PadError.message("无法读取 PDF 页面数据。") }
        var byPage: [Int: PKDrawing] = [:]
        byPage.reserveCapacity(drawings.count)
        for (page, drawing) in drawings {
            let index = document.index(for: page)
            if (0..<document.pageCount).contains(index) { byPage[index] = drawing }
        }
        return PadSaveSnapshot(background: background, drawings: byPage)
    }

    /// 关闭与自动保存共用一次本机写入。WebDAV 的网络队列有自己的生命周期。
    @discardableResult func save() async -> Bool {
        if let saveTask { return await saveTask.value }
        guard dirty, !isClosed else { return true }
        guard let version else { return false }
        do {
            let snapshot = try snapshot(), savingRevision = revision
            isSaving = true
            let task = Task { [self] in
                defer { saveTask = nil; isSaving = false }
                do {
                    switch version {
                    case .local(let expected):
                        self.version = .local(try await storage.save(snapshot, to: url, expected: expected))
                    case .webDAV(let basis):
                        guard let webDAV else { throw WebDAVFailure.location }
                        let data = try await storage.render(snapshot)
                        do {
                            let staged = try await WebDAVUploadQueue.shared.stage(data, for: webDAV, following: basis)
                            self.version = .webDAV(staged)
                        } catch WebDAVFailure.conflict {
                            // 同一设备的另一个编辑窗口已产生更新，保留各自内容。
                            try await storage.keepRecovery(data, for: url)
                            hasSeparateRecovery = true
                            webDAVStatus = .blocked("此文件已在另一个窗口编辑。这份改动已保存到“恢复的笔记”。")
                        }
                    }
                    savedRevision = savingRevision
                    error = nil
                    if dirty { scheduleSave() }
                    return true
                } catch {
                    self.error = error.localizedDescription
                    return false
                }
            }
            saveTask = task
            return await task.value
        } catch { self.error = error.localizedDescription; return false }
    }

    func close() async -> Bool {
        debounce?.cancel(); debounce = nil
        while dirty {
            guard await save() else { return false }
            await Task.yield()
        }
        saveReadingPosition()
        isClosed = true
        // 正在协调读取时由 open 的 defer 归还权限，避免过早撤销文件访问。
        if !isOpening, hasScope { url.stopAccessingSecurityScopedResource(); hasScope = false }
        return true
    }

    func observeWebDAV() async {
        guard let webDAV else { return }
        do {
            for await status in try await WebDAVUploadQueue.shared.statuses(for: webDAV) {
                if !hasSeparateRecovery, webDAVStatus != status { webDAVStatus = status }
            }
        } catch { webDAVStatus = .blocked(error.localizedDescription) }
    }

    func syncNow() async {
        guard await save(), !hasSeparateRecovery, let webDAV else { return }
        do { try await WebDAVUploadQueue.shared.retry(webDAV) }
        catch { self.error = error.localizedDescription }
    }

    /// 界面使用从 1 开始的页码，PDFKit 使用从 0 开始的索引。
    /// 先检查范围再减一，拒绝空白、非整数、越界及超出 Int 的输入。
    func pageIndex(forPageNumber text: String) -> Int? {
        guard let number = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)),
              let count = document?.pageCount, number >= 1, number <= count else { return nil }
        return number - 1
    }

    private func scheduleReadingPositionSave() {
        readingPositionSave?.cancel()
        // 连续滚动可能跨过多页，将写入合并为一次。退出和进入后台时另行立即结算。
        readingPositionSave = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            self?.saveReadingPosition()
        }
    }

    func saveReadingPosition() {
        guard let task = readingPositionSave else { return }
        task.cancel()
        readingPositionSave = nil
        guard let count = document?.pageCount, (0..<count).contains(pageIndex) else { return }
        ReadingPositions.record(pageIndex, for: readingPositionKey)
    }

    func go(to index: Int, annotationBounds: CGRect? = nil) {
        guard let document, (0..<document.pageCount).contains(index), let page = document.page(at: index) else { return }
        if pageIndex != index { pageIndex = index }
        if let pdfView, pdfView.displayMode == .singlePageContinuous {
            // PDFKit 单独定位矩形时只做最小滚动，目标可能露在邻页边缘，页码仍停在邻页。
            if annotationBounds == nil || pdfView.currentPage !== page { pdfView.go(to: page) }
            let visibleBounds = annotationBounds?.intersection(page.bounds(for: .cropBox))
            if let visibleBounds, !visibleBounds.isEmpty {
                pdfView.go(to: visibleBounds, on: page)
            }
        }
    }
    func insertPage() {
        guard !isReadOnly, let document, let currentPage = document.page(at: pageIndex) else { return }
        let paper = isNotebook ? newPagePaper ?? notebookPaper ?? .blank : .blank
        insertPaper(paper, matching: currentPage, at: min(pageIndex + 1, document.pageCount))
    }

    /// 有明确纸样时生成新的矢量底纸，否则延续末页的原有样式。
    func appendBlankPage(after lastPage: PDFPage) {
        guard !isReadOnly, isNotebook, !isClosed, !isUsingTool, let document,
              document.page(at: document.pageCount - 1) === lastPage else { return }
        let index = document.pageCount
        if let newPagePaper {
            insertPaper(newPagePaper, matching: lastPage, at: index)
            return
        }

        // 单页副本保留旧笔记的混合纸样；移除批注时不接触原页。
        guard let data = lastPage.dataRepresentation,
              let copy = PDFDocument(data: data), let page = copy.page(at: 0) else {
            error = "无法创建空白页面。"
            return
        }
        defer { withExtendedLifetime(copy) {} }
        for annotation in page.annotations { page.removeAnnotation(annotation) }
        insert(page, drawing: emptyDrawing, at: index)
    }

    private func insertPaper(_ paper: NotebookPaper, matching reference: PDFPage, at index: Int) {
        do {
            let page = try paper.page(size: reference.bounds(for: .cropBox).size)
            page.rotation = reference.rotation
            insert(page, drawing: emptyDrawing, at: index)
        } catch { self.error = error.localizedDescription }
    }

    func duplicatePage() {
        guard !isReadOnly, let document, let original = document.page(at: pageIndex), let copy = original.copy() as? PDFPage else { return }
        insert(copy, drawing: drawing(for: original), at: pageIndex + 1)
    }
    func removePage() {
        guard !isReadOnly, let document, document.pageCount > 1, let page = document.page(at: pageIndex) else { return }
        let index = pageIndex, drawing = drawing(for: page)
        setPage(page, drawing: drawing, at: index, present: false)
        record(undo: { $0.setPage(page, drawing: drawing, at: index, present: true) },
               redo: { $0.setPage(page, drawing: drawing, at: index, present: false) })
    }
    private func insert(_ page: PDFPage, drawing: PKDrawing, at index: Int) {
        setPage(page, drawing: drawing, at: index, present: true)
        record(undo: { $0.setPage(page, drawing: drawing, at: index, present: false) },
               redo: { $0.setPage(page, drawing: drawing, at: index, present: true) })
    }
    private func setPage(_ page: PDFPage, drawing: PKDrawing, at index: Int, present: Bool) {
        guard let document else { return }
        if present {
            // 恢复页面前先恢复笔迹，PDFKit 创建覆盖视图时便能读到完整内容。
            drawings[page] = drawing.strokes.isEmpty ? nil : drawing
            document.insert(page, at: min(index, document.pageCount))
        } else if page.document === document {
            document.removePage(at: document.index(for: page))
            drawings.removeValue(forKey: page)
        }
        changed(backgroundChanged: true); go(to: min(index, document.pageCount - 1))
    }
    func markSelection(_ type: PDFAnnotationSubtype) {
        guard !isReadOnly else { return }
        guard let selection = pdfView?.currentSelection else { error = "请先在阅读模式长按并选中文字。"; return }
        var added: [(PDFPage, PDFAnnotation)] = []
        for line in selection.selectionsByLine() {
            for page in line.pages {
                let annotation = PDFAnnotation(bounds: line.bounds(for: page), forType: type, withProperties: nil)
                switch type {
                case .highlight: annotation.color = UIColor.systemYellow.withAlphaComponent(0.35)
                case .underline: annotation.color = .systemBlue
                default: annotation.color = .systemRed
                }
                added.append((page, annotation))
            }
        }
        guard !added.isEmpty else { return }
        setAnnotations(added, present: true)
        record(undo: { $0.setAnnotations(added, present: false) }, redo: { $0.setAnnotations(added, present: true) })
        pdfView?.clearSelection()
    }
    func saveAnnotationText(_ text: String, for request: AnnotationTextRequest) {
        guard !isReadOnly, request.page.document === document else { return }
        if let annotation = request.annotation {
            guard request.page.annotations.contains(where: { $0 === annotation }) else { return }
            guard annotation.contents != text else { return }
            let previous = annotation.contents
            setContents(text, annotation: annotation)
            record(undo: { $0.setContents(previous, annotation: annotation) }, redo: { $0.setContents(text, annotation: annotation) })
        } else {
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            let bounds = request.page.bounds(for: .cropBox)
            let origin = CGPoint(x: min(max(bounds.minX, request.bounds.minX), bounds.maxX - 28),
                                 y: min(max(bounds.minY, request.bounds.maxY - 28), bounds.maxY - 28))
            let note = PDFAnnotation(bounds: CGRect(origin: origin, size: CGSize(width: 28, height: 28)), forType: .text, withProperties: nil)
            note.contents = text; note.color = .systemYellow
            let added = [(request.page, note)]
            setAnnotations(added, present: true)
            record(undo: { $0.setAnnotations(added, present: false) }, redo: { $0.setAnnotations(added, present: true) })
        }
    }

    private func setContents(_ text: String?, annotation: PDFAnnotation) {
        annotation.contents = text
        changed(backgroundChanged: true)
    }
    private func setAnnotations(_ annotations: [(PDFPage, PDFAnnotation)], present: Bool) {
        for (page, annotation) in annotations where page.document === document {
            if present { page.addAnnotation(annotation) } else { page.removeAnnotation(annotation) }
        }
        changed(backgroundChanged: true)
    }
    func deleteAnnotation(_ annotation: PDFAnnotation, on page: PDFPage) {
        guard !isReadOnly, page.document === document,
              page.annotations.contains(where: { $0 === annotation }) else { return }
        let removed = [(page, annotation)]
        setAnnotations(removed, present: false)
        record(undo: { $0.setAnnotations(removed, present: true) }, redo: { $0.setAnnotations(removed, present: false) })
    }
}

/// 原生画笔面板与应用按钮共用同一编辑历史。禁止系统重复注册笔迹副本，
/// 但保留标准 UndoManager 接口，供 PencilKit 的撤销按钮和系统手势调用。
@MainActor final class NotebookUndoManager: UndoManager {
    private weak var session: NotebookSession?
    init(session: NotebookSession) {
        self.session = session
        super.init()
        disableUndoRegistration()
    }
    override var canUndo: Bool { session?.canUndo == true && session?.isUsingTool == false }
    override var canRedo: Bool { session?.canRedo == true && session?.isUsingTool == false }
    override func undo() { session?.undo() }
    override func redo() { session?.redo() }
}
