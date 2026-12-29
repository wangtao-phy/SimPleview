import Combine
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

import AppKit

/// 弱引用包装器，用于打破全局数组对 AppState 的死锁强引用
struct WeakAppState {
    weak var value: AppState?
}

// MARK: - Core Application State

/// 应用程序全局状态的中央大脑 (Central Engine)。
///
/// `AppState` 是整个应用的单一真相源 (Single Source of Truth)，采用了 Manager 模式将各子系统高度解耦。
/// 它实现了以下核心功能：
/// - PDFKit 视图的生命周期托管与重建。
/// - 高级内存管理与深度休眠机制 (Deep Hibernation)。
/// - 全局撤销/重做栈的调度。
/// - 多窗口并发环境下的状态同步。
@MainActor
final class AppState: NSObject, ObservableObject, PDFViewDelegate {
    
    // [核心概念：响应式视图容器]
    // 整个 App 最核心的组件就是这个 PDFView，它是苹果官方提供的重量级 PDF 渲染引擎。
    @Published var pdfView = CustomPDFView()
    @Published var isFormFilling = false {
        didSet { pdfView.isFormFilling = isFormFilling }
    }
    @Published var isPlacingTextBox = false
    @Published var textBoxTarget: PDFTextBoxTarget?
    @Published var areAnnotationsVisible = true {
        didSet {
            guard areAnnotationsVisible != oldValue else { return }
            if !areAnnotationsVisible {
                guard pdfView.formSession.commit() else { areAnnotationsVisible = true; return }
                pdfView.finishTextBoxPlacement()
                isFormFilling = false
                // 隐藏前结束编辑并提交草稿，避免看不见的对象仍能被拖动/删除。
                activeType = .none
                pdfView.activeType = .none
                selectedAnnotation = nil
            }
            pdfView.setAnnotationsVisible(areAnnotationsVisible)
            // 有标注的缩略图原位更新，其余页面无需重新解码。
            if let document = pdfView.document {
                thumbnailManager.refreshAnnotationVisibility(in: document)
            }
        }
    }
    @Published var documentVersion = UUID()
    // 页面结构变化信号（插入/删除/重排页），用于视图层在菜单关闭 + go(to:) 完成后重新聚焦缩略图列表。
    // 与 documentVersion 分开：documentVersion 会触发全量重建（闪白），而此信号只用于焦点恢复。
    @Published var pageStructureChanged = UUID() {
        didSet { pdfView.setAnnotationsVisible(areAnnotationsVisible) }
    }
    
    // [Phase 1: 高频状态剥离]
    // 曾经的 @Published var dropTargetIndex 等已移入 liveState，实现精准属性级刷新
    let liveState = AppLiveState()
    
    // MARK: - Sub-Managers
    
    /// 缩略图生成器与缓存管理器，处理高并发的页面快照请求。
    let thumbnailManager = ThumbnailManager()
    
    /// 全局文档搜索引擎，支持正则表达式及多线程异步匹配。
    let searchManager = SearchManager()
    
    /// 内部页面跳转历史堆栈，支持前进与后退。
    let navigationManager = NavigationManager()
    
    /// 矢量批注引擎，接管系统原生的批注流并实现高性能的 O(1) 修改。
    let annotationManager = AnnotationManager()
    
    /// 文档级元数据管理器。
    let documentManager = DocumentManager()
    
    /// 阅读行为分析器，用于沉淀用户的阅读时长及热力图数据。
    let readingTracker = ReadingTracker.shared
    
    // MARK: - Hibernation System
    
    /// 休眠仅暂停后台工作，保留活动文档与缩略图。
    @Published var isHibernating: Bool = false
    var hibernationWorkItem: DispatchWorkItem? // 用来取消延时执行的闭包任务
    // [O(1)级极速恢复] 用于保存休眠前的物理状态，使用基础数据类型避免强引用泄漏
    var hibernatedPosition: (pageIndex: Int, point: CGPoint, zoom: CGFloat)?
    var originalWindowTitle: String?
    
    
    #if os(macOS)
    // 弱引用宿主窗口，防止循环引用导致内存泄漏
    weak var hostingWindow: NSWindow?
    #endif
    
    // 每次重新生成 PDFView 时，给它一个新 ID，强制 SwiftUI 把它当成全新视图重新渲染。
    @Published var pdfViewId = UUID()
    
    // 当粗细改变时，通知到底层 PDFView，并更新偏好设置
    @Published var currentLineWidth: CGFloat = 3.0 {
        didSet {
            guard currentLineWidth != oldValue else { return }
            UserDefaults.standard.set(currentLineWidth, forKey: "defaultLineWidth")
            pdfView._threadSafeLineWidth = currentLineWidth
        }
    }
    
    // [教程注释：带副作用的属性监听器]
    // `didSet` 魔法：每当 activeType 的值发生变化时，大括号里的代码就会自动执行。
    // 这里用来判断：如果用户选了任何批注工具，我们就重置计时器；如果选了 none，就彻底停掉。
    @Published var activeType: AnnotationType = AnnotationType.none {
        didSet {
            if activeType != AnnotationType.none {
                guard pdfView.formSession.commit() else { activeType = .none; return }
                pdfView.clearTextBoxInteraction()
                pdfView.finishTextBoxPlacement()
                if isFormFilling {
                    isFormFilling = false
                }
                areAnnotationsVisible = true
                applyAnnotation()
                resetAnnotationTimer()
            } else {
                stopAnnotationTimer()
            }
        }
    }
    
    // 当选中的批注改变时，立刻告诉 PDF 引擎去重绘高亮框
    @Published var selectedAnnotation: PDFAnnotation? {
        didSet {
            guard let selected = selectedAnnotation else { return }
            if let page = selected.page { pdfView.prepareForNavigation(to: page) }
            pdfView.setPlatformNeedsDisplay()
            handleAnnotationSelection(selected)
        }
    }
    
    @AppStorage("appLanguage") var appLanguage: AppLanguage = .zh
    @AppStorage("pdfPageBackgroundColor") var pageBackgroundColor: PDFPageBackgroundColor = .default {
        didSet {
            pdfView._threadSafePageBackgroundColor = effectivePageBackgroundColor
        }
    }
    var effectivePageBackgroundColor: PDFPageBackgroundColor {
        FeaturePreferences.shared.eyeCare ? pageBackgroundColor : .default
    }

    func L(_ key: String) -> String {
        return SimPleview.L.s(key, appLanguage)
    }
    
    // MARK: - Redirected Properties (属性转发)
    // [架构技巧：封装透明化]
    // 为了不改变以前 View 层的调用代码，我们将以前写在 AppState 的属性，转发 (Proxy) 给底层的 Manager。
    // 这样外部依然是 `state.fileURL` 的叫法，但实际上操作的是 `documentManager.fileURL`。
    var fileURL: URL? {
        get { documentManager.fileURL }
        set { documentManager.fileURL = newValue }
    }
    
    
    var documentID: String? { fileURL.map(DocumentIdentity.id) }

    var fileName: String {
        return fileURL?.lastPathComponent ?? L("Untitled")
    }
    var autosaveTask: Task<Void, Never>?

    var isDirty: Bool {
        get { documentManager.isDirty }
        set {
            if newValue { editRevision &+= 1 }
            documentManager.isDirty = newValue
            if newValue { scheduleAutosave() }
            else { autosaveTask?.cancel(); autosaveTask = nil }
        }
    }
    
    // (这些属性已移入 liveState 中进行细粒度观测)
    
    var navigationHistory: [Int] {
        get { navigationManager.navigationHistory }
        set { navigationManager.navigationHistory = newValue }
    }
    var selectedIndices: Set<Int> {
        get { navigationManager.selectedIndices }
        set { navigationManager.selectedIndices = newValue }
    }
    /// 鼠标和键盘共用范围选择的起点，不能每次 Shift 点击后重新设定。
    var shiftSelectionAnchor: Int? {
        get { navigationManager.selectionAnchor }
        set { navigationManager.selectionAnchor = newValue }
    }
    
    var allAnnotations: [PDFAnnotation] { annotationManager.allAnnotations }
    var batchStack: [UndoAction] { annotationManager.batchStack }
    var redoStack: [UndoAction] { annotationManager.redoStack }
    var canUndo: Bool { annotationManager.canUndo }
    var canRedo: Bool { annotationManager.canRedo }
    
    var underlineColor: PlatformColor {
        get { annotationManager.underlineColor }
        set { annotationManager.underlineColor = newValue }
    }
    var highlightColor: PlatformColor {
        get { annotationManager.highlightColor }
        set { annotationManager.highlightColor = newValue }
    }
    var strikeoutColor: PlatformColor {
        get { annotationManager.strikeoutColor }
        set { annotationManager.strikeoutColor = newValue }
    }
    var inkColor: PlatformColor {
        get { annotationManager.inkColor }
        set { annotationManager.inkColor = newValue }
    }
    
    // 【终极混合页面解法】：为了支持每一页大小不一的奇葩 PDF（如 PPT 混插），
    // 同时也为了杜绝 PDFKit 的多线程获取导致的白屏崩溃，我们将全书所有页面的长宽比
    // 在加载文档时一次性全量提取，并作为一个内存只读数组供 UI 极速查询！
    @Published var pageAspectRatios: [CGFloat] = []

    /// 重建全书每一页的“旋转感知长宽比”（宽/高），供缩略图骨架屏 O(1) 查询。
    /// 必须在主线程调用：内部访问 `PDFDocument.page(at:)`，与 PDFView 渲染同线程，安全。
    func rebuildPageAspectRatios() {
        guard let doc = pdfView.document else {
            pageAspectRatios = []
            return
        }
        let fallback = 1.0 / 1.414
        pageAspectRatios = (0..<doc.pageCount).map { i -> CGFloat in
            guard let page = doc.page(at: i) else { return fallback }
            let bounds = page.bounds(for: .cropBox)
            let isRotated = page.rotation == 90 || page.rotation == 270
            let w = isRotated ? bounds.height : bounds.width
            let h = isRotated ? bounds.width : bounds.height
            return h > 0 ? (w / h) : fallback
        }
    }
    
    // (Search proxy properties removed to prevent global SwiftUI over-rendering. Views now bind directly to `searchManager`.)
    
    // Internal state
    var isNavigating = false
    var navigationUnlockTask: Task<Void, Never>?
    var isApplyingAnnotation = false
    var lastProcessedSelectionString: String?
    
    // [教程注释：计时器管理]
    // 持有 Timer 的强引用。如果它在跑的时候用户关掉窗口，我们必须在 deinit 里面手动销毁它，否则会内存泄漏！
    // 使用现代 Swift Structured Concurrency (Task) 替代容易导致内存泄漏的老旧 Timer
    var annotationTimerTask: Task<Void, Never>?
    var historyTimerTask: Task<Void, Never>?
    var annotationJumpTask: Task<Void, Never>? // 用于节约模式下防抖跳转
    var thumbnailJumpTask: Task<Void, Never>?  // 用于节约模式下缩略图导航防抖
    /// 当前文档加载任务。用 generation 和取消共同保证慢请求不会覆盖较新的文档。
    var statisticsTask: Task<Void, Never>?
    var loadTask: Task<Void, Never>?
    var loadGeneration: UInt = 0
    var editRevision: UInt = 0
    var isClosed = false
    var filePanel: NSOpenPanel?
    var isResolvingReload = false
    
    // [核心概念：Combine 的垃圾桶]
    // AnyCancellable 的集合。在使用 Combine 框架监听事件时，如果不把监听者“存”起来，它出了作用域就会立马失效。
    // 把它们全部扔进这把 Set 里，当 AppState 被销毁时，所有监听会自动取消，完美！
    var cancellables = Set<AnyCancellable>()
    
    var eventMonitor: Any? // 存 macOS 的原生事件监听器指针
    var activeSlideshowPointer: SlideshowPointerStyle = .off
    weak var slideshowPointerView: SlideshowPointerView?
    var savedDisplayMode: PDFDisplayMode = .singlePageContinuous
    var savedBackgroundColor: PlatformColor = .clear
#if os(macOS)
    var savedTabbingMode: NSWindow.TabbingMode = .automatic
#endif
    // 静态全局变量池
    static var hasAttemptedRestore = false
    private(set) static var allInstances: [WeakAppState] = []
    
    static func addInstance(_ instance: AppState) {
        allInstances.removeAll { $0.value == nil }
        allInstances.append(WeakAppState(value: instance))
    }
    
    static func removeInstance(_ instance: AppState) {
        allInstances.removeAll { $0.value === instance || $0.value == nil }
    }
    static var pendingRestoreURLs: [URL] = []
    static var isAppExiting = false
    
    var thumbnailUpdateSubject: PassthroughSubject<(Int, PlatformImage), Never> { thumbnailManager.thumbnailUpdateSubject }
    
    // [生命周期：对象诞生]
    override init() {
        let savedWidth = AnnotationDefaults.lineWidth()
        self.currentLineWidth = savedWidth
        super.init()
        self.pdfView._threadSafePageBackgroundColor = self.effectivePageBackgroundColor
        // 设置自己作为各个组件的事件代理人
        self.pdfView.manager = self.annotationManager
        pdfView.delegate = self
        setupCallbacks()
        setupObservers()
        // 把自己注册到全局花名册里，并顺手清理一下死掉的僵尸对象
        AppState.addInstance(self)
    }
    
    convenience init(url: URL? = nil) {
        self.init()
        if let url = url {
            self.fileURL = url
            loadPDF(url: url)
        }
    }
    
    /// 关闭时停止异步工作，解除文档、观察者和交互状态的引用。
    /// Swift 使用 ARC；PDFKit 自身的缓存回收时机仍由系统决定。
    func cleanup() {
        guard !isClosed else { return }
        isClosed = true
        stopSlideshowControls()
        filePanel?.cancel(nil)
        filePanel = nil
        autosaveTask?.cancel()
        autosaveTask = nil
        loadGeneration &+= 1
        cancelHibernation()
        // 直接释放文档及交互状态，不在关闭前重新布局即将丢弃的页面。
        textBoxTarget = nil
        pdfView.prepareForDocumentReplacement()
        pdfView.document = nil
        pdfView.removeFromSuperview()
        
        // 保留一个不关联文档的新视图，断开 AppState 对旧视图树的引用。
        pdfView = CustomPDFView()
        pdfView._threadSafePageBackgroundColor = self.effectivePageBackgroundColor
        
        documentManager.closeAll()
        historyTimerTask?.cancel()
        annotationTimerTask?.cancel()
        annotationJumpTask?.cancel()
        thumbnailJumpTask?.cancel()
        navigationUnlockTask?.cancel()
        navigationUnlockTask = nil
        isNavigating = false
        statisticsTask?.cancel()
        statisticsTask = nil
        loadTask?.cancel()
        loadTask = nil
        
        // 结算阅读时长并停止追踪，防止 sessionStartTime 残留
        readingTracker.stopTracking(owner: ObjectIdentifier(self))
        
        // [内存防漏防御：强行斩断业务数据关联]
        // 彻底清空可能对 PDFPage 和 PDFDocument 造成强引用的批注和历史记录，防止循环引用导致文档内存无法释放
        annotationManager.reset()
        selectedAnnotation = nil
        navigationManager.clearHistory()
        
        // 两种模式均在关闭时释放本窗口的缓存，直接执行，保留其他窗口的缓存。
        thumbnailManager.clearCache()
        searchManager.performSearch(in: nil, pdfView: nil)
        
        
        // 当这个 State 马上要被清理出内存时，抓紧最后机会保存阅读时长和打卡标签
        if let url = fileURL {
            autoTagDocumentIfCompleted(url: url)
        }
        
        // 从全局花名册中把自己划掉
        AppState.removeInstance(self)
        // 精读标签检查完成后，才允许回收已关闭文档的阅读记录。
        readingTracker.trimRecordsCache()
        // 【切断引信】：无论当前 AppState 是否被某些系统底层闭包隐性持有，
        // 在窗口关闭的这一刻，彻底斩断它所有的内部事件流监听，杜绝僵尸对象响应事件！
        cancellables.forEach { $0.cancel() }
        cancellables.removeAll()

    }

    deinit {
        statisticsTask?.cancel()
        navigationUnlockTask?.cancel()
    }
    
    
    // MARK: - Manager Delegate Methods
    // 将对外的 API 完美代理 (Delegate) 给底层的 Manager，保持 AppState 对外的接口简洁如初。
    func getThumbnail(for index: Int) -> PlatformImage? { thumbnailManager.getThumbnail(for: index) }
    
    // [核心方法：请求生成缩略图]
    func generateThumbnail(for index: Int) {
        // 【终极防撞崩溃修复】绝对、永远不要在后台线程调用 PDFDocument.page(at:)！
        // Apple PDFKit 的索引查询存在极其脆弱的底层锁。如果后台在获取页面，而前台 PDFView 也在同一时刻获取页面准备渲染，
        // 将会 100% 导致 CGPDFDocument 的内部状态机死锁，进而使得整个页面永远变成一张白纸 (Blank Page Bug)！
        // 我们的解法是：趁现在我们在安全的 SwiftUI 主线程上，把这个页面对象“取出来”，然后再安全地“扔”给后台画画！
        guard let doc = pdfView.document, let page = doc.page(at: index) else { return }
        let documentID = ObjectIdentifier(doc)
        thumbnailManager.generateThumbnail(for: page, at: index, in: doc) { [weak self] in
            self?.pdfView.document.map(ObjectIdentifier.init) == documentID
        }
}
    
    // 取消缩略图生成任务
    func cancelThumbnailGeneration(for index: Int) {
        thumbnailManager.cancelThumbnail(for: index)
    }
    
    // [新功能：独立对比窗口]
    // 弹出一个只有 PDFView、没有任何其他 UI 和侧边栏的纯净窗口，
    // 并且不参与任何状态同步，完全独立。
    func openCompareWindow() {
        guard let currentDoc = self.pdfView.document, let currentPage = self.pdfView.currentPage else { return }
        
        #if os(macOS)
        // 直接绕过 SwiftUI，实例化一个纯净的 CustomPDFView（继承 PDFView），
        // 复用主窗口同款的护眼色渲染逻辑（draw(_:to:) 中的背景滤镜）
        let purePDFView = CustomPDFView()
        purePDFView._threadSafePageBackgroundColor = self.effectivePageBackgroundColor
        purePDFView.preparePageBackground(for: currentDoc)
        purePDFView.document = currentDoc
        purePDFView.autoScales = true
        purePDFView.displayMode = .singlePageContinuous
        purePDFView.displaysPageBreaks = true
        
        // 跳转到当前相同的页码
        purePDFView.go(to: currentPage)
        
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 1000),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "\(self.L("Comparison")) - \(self.fileName)"
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed // 强制独立窗口，禁止被 macOS 自动合并为标签页
        
        window.contentView = purePDFView
        window.center() // 在屏幕正中央弹出
        
        // 添加标题栏右侧的页码显示
        let accessoryVC = NSTitlebarAccessoryViewController()
        accessoryVC.layoutAttribute = .right
        
        // 创建无边框文本框
        let pageLabel = NSTextField(labelWithString: "\(currentDoc.index(for: currentPage) + 1) / \(currentDoc.pageCount)")
        pageLabel.font = .systemFont(ofSize: 12)
        pageLabel.textColor = .secondaryLabelColor
        pageLabel.alignment = .right
        pageLabel.frame = NSRect(x: 0, y: 4, width: 80, height: 16)
        
        // 用一个透明容器来增加边距
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 90, height: 24))
        container.addSubview(pageLabel)
        accessoryVC.view = container
        window.addTitlebarAccessoryViewController(accessoryVC)
        
        // 关键逻辑：防止窗口刚弹出来就被系统 ARC 自动销毁
        let windowController = CompareWindowController(window: window)
        windowController.pdfView = purePDFView
        windowController.pageLabel = pageLabel
        
        WindowRegistry.shared.add(windowController)
        
        windowController.showWindow(nil)
        
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        }
        #endif
    }
}

#if os(macOS)
// 专门用于对比窗口的轻量控制器，用于监听页码变化并更新标题栏，同时保证内存安全
class CompareWindowController: NSWindowController {
    weak var pdfView: CustomPDFView?
    var pageLabel: NSTextField?
    
    override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        NotificationCenter.default.addObserver(self, selector: #selector(pageChanged), name: .PDFViewPageChanged, object: pdfView)
        // 跟随主窗口护眼色：监听 UserDefaults 变更，同步背景色
        NotificationCenter.default.addObserver(self, selector: #selector(backgroundChanged), name: UserDefaults.didChangeNotification, object: nil)
    }
    
    @objc func pageChanged() {
        if let pdfView = pdfView, let page = pdfView.currentPage, let doc = pdfView.document {
            pageLabel?.stringValue = "\(doc.index(for: page) + 1) / \(doc.pageCount)"
        }
    }
    
    @objc private func backgroundChanged() {
        guard let pdfView = pdfView else { return }
        let raw = UserDefaults.standard.integer(forKey: "pdfPageBackgroundColor")
        let color = FeaturePreferences.shared.eyeCare ? (PDFPageBackgroundColor(rawValue: raw) ?? .default) : .default
        if pdfView._threadSafePageBackgroundColor != color {
            pdfView._threadSafePageBackgroundColor = color
        }
    }
    
    deinit {
        NotificationCenter.default.removeObserver(self)
    }
}
#endif
