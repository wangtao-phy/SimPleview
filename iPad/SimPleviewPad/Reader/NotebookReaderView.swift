import SwiftUI
import UIKit
import PDFKit
import UniformTypeIdentifiers

struct PDFExportFile: FileDocument {
    static var readableContentTypes: [UTType] { [.pdf] }
    let data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws { data = configuration.file.regularFileContents ?? Data() }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
}

struct NotebookReaderView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme
    @StateObject private var session: NotebookSession
    @AppStorage("padPDFReadingBackground") private var readingBackground = PDFReadingBackground.original
    @State private var showsControls = true
    @State private var showsOutline = false
    @State private var jumping = false
    @State private var pageNumber = ""
    @State private var deletePage = false
    @State private var export: PDFExportFile?
    @State private var exporting = false
    @State private var preparing = false
    @State private var searching = false
    var onOpened: (() -> Void)?
    init(url: URL, onOpened: (() -> Void)? = nil) {
        _session = StateObject(wrappedValue: NotebookSession(url: url))
        self.onOpened = onOpened
    }
    init(webDAV: WebDAVDocument, onOpened: (() -> Void)? = nil) {
        _session = StateObject(wrappedValue: NotebookSession(webDAV: webDAV))
        self.onOpened = onOpened
    }
    var body: some View {
        Group {
            if session.document != nil, session.isNotebook {
                pdfSurface.ignoresSafeArea(.container)
            } else if session.document != nil {
                // 整个阅读画面合成一次，正文、扫描图和卷页纹理使用相同颜色。
                // 系统界面继续沿用当前主题，颜色设置只影响 PDF 的显示。
                pdfSurface
                    .environment(\.colorScheme, readingBackground == .black ? .light : colorScheme)
                    .overlay {
                        if readingBackground == .black {
                            Color.white.blendMode(.difference)
                                .allowsHitTesting(false).accessibilityHidden(true)
                        }
                    }
                    .compositingGroup()
                    .colorMultiply(readingBackground.tint)
                    .ignoresSafeArea(.container)
            } else if session.openingFailure == nil {
                ProgressView("正在打开 PDF…")
            } else {
                ContentUnavailableView {
                    Label("暂时无法打开", systemImage: "doc.badge.ellipsis")
                } description: {
                    Text(session.openingFailure ?? "请重试或返回书架。")
                } actions: {
                    Button("重试") {
                        session.error = nil
                        Task { await session.open() }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // 仅正文延伸到屏幕边缘；悬浮控件保留安全区，不占用 PDF 的布局高度。
        // 移除整组覆层，隐藏后原按钮的位置也能用于阅读。正文和翻页控制器保持原有尺寸。
        .overlay(alignment: .top) {
            if showsControls { navigationOverlay }
        }
        .overlay(alignment: .leading) {
            if showsControls {
                if let message = session.readOnlyMessage {
                    Button("兼容阅读 · 只读") { session.error = message }
                        .font(.caption).modifier(ReaderFloatingControls()).padding(8)
                } else { annotationControls.padding(8) }
            }
        }
        .overlay(alignment: .bottom) {
            if showsControls, case .blocked = session.webDAVStatus {
                Text("已保存到本机 · WebDAV 待处理")
                    .font(.caption)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.bottom, 12)
                    .allowsHitTesting(false)
            }
        }
        .ignoresSafeArea(.keyboard)
        .interactiveDismissDisabled()
        .task { await session.open() }
        .task { await session.observeWebDAV() }
        .onChange(of: session.document != nil) { _, ready in
            if ready {
                UIApplication.shared.isIdleTimerDisabled = false
                onOpened?()
            } else {
                showsControls = true
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { session.saveReadingPosition() }
            guard phase == .inactive,
                  session.dirty || session.webDAVStatus == .pending || session.webDAVStatus == .uploading else { return }
            let activity = PDFSaveActivity()
            Task {
                if await session.save(), let document = session.webDAV {
                    await WebDAVUploadQueue.shared.finishPending(document)
                }
                activity.end()
            }
        }
        .alert("操作未完成", isPresented: Binding(get: { session.error != nil }, set: { if !$0 { session.error = nil } })) {
            Button("好") { session.error = nil }
        } message: { Text(session.error ?? "") }
        .sheet(item: $session.textRequest) { request in
            AnnotationTextEditor(request: request) { text in session.saveAnnotationText(text, for: request) }
        }
        .alert("跳转页面", isPresented: $jumping) {
            TextField("页码", text: $pageNumber).keyboardType(.numberPad)
            Button("取消", role: .cancel) {}
            Button("跳转") {
                if let index = session.pageIndex(forPageNumber: pageNumber) { session.go(to: index) }
            }.disabled(session.pageIndex(forPageNumber: pageNumber) == nil)
        } message: { Text("请输入 1–\(session.document?.pageCount ?? 0) 之间的页码。") }
        .alert("删除当前页？", isPresented: $deletePage) {
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) { session.removePage() }
        } message: { Text("本页内容和手写笔迹将一同删除。") }
        .sheet(isPresented: $showsOutline) {
            if let document = session.document {
                PDFNavigationView(document: document, session: session)
            }
        }
        .sheet(isPresented: $searching) { PDFSearchView(session: session) }
        .fileExporter(isPresented: $exporting, document: export, contentType: .pdf, defaultFilename: session.url.deletingPathExtension().lastPathComponent) { result in
            if case .failure(let error) = result { session.error = error.localizedDescription }
            export = nil
        }
    }
    @ViewBuilder private var pdfSurface: some View {
        if let renderer = session.softwareRenderer {
            if session.pageTurning == .curl {
                SoftwarePDFBook(session: session, onReadingTap: toggleControls)
            } else {
                SoftwarePDFView(session: session, renderer: renderer, onReadingTap: toggleControls)
            }
        } else {
            PadPDFView(session: session, onReadingTap: toggleControls)
        }
    }

    private func toggleControls() {
        guard session.document != nil, !session.writing, !session.adjustingInk else { return }
        showsControls.toggle()
    }

    // 卷页时给纸角留出手指落点，连续阅读仍用原来的控件位置。
    private var cornerClearance: CGFloat { session.pageTurning == .curl ? 54 : 0 }

    private var navigationOverlay: some View {
        let margin: CGFloat = 8
        let gap: CGFloat = 8
        let hitSize = ReaderFloatingButtonStyle.hitSize
        let padding = ReaderFloatingControls.groupPadding
        // 返回、目录与右侧三个常用键各有固定触摸宽度。窄窗口优先缩短页码，
        // 并把导出收进同一个「更多」菜单，避免展开菜单时更换锚点。
        let compactWidth = 5 * hitSize + 4 * padding + gap + 2 * margin
        return GeometryReader { geometry in
            let width = geometry.size.width
            let pageWidth = min(76, max(hitSize, width - compactWidth))
            let requiredWidth = compactWidth + pageWidth + 2 * cornerClearance
            let hasCornerSpace = width >= requiredWidth
            let expanded = width >= requiredWidth + hitSize
            navigationControls(expanded: expanded, gap: gap, pageWidth: pageWidth)
                .padding(.horizontal, margin + (hasCornerSpace ? cornerClearance : 0))
                .padding(.top, margin)
        }
        .frame(height: margin + hitSize + 2 * padding)
    }

    private func navigationControls(expanded: Bool, gap: CGFloat, pageWidth: CGFloat) -> some View {
        HStack(alignment: .top, spacing: 0) {
            HStack(spacing: 0) {
                Button(session.webDAV == nil ? "书架" : "返回 WebDAV", systemImage: "chevron.backward") {
                    Task { if await session.close() { dismiss() } }
                }
                .disabled(session.isSaving)
                .help(session.title)
                Button("目录", systemImage: "list.bullet") { showsOutline = true }
                    .disabled(session.document == nil)
                pageControl(width: pageWidth)
            }
            .modifier(ReaderFloatingControls())
            Spacer(minLength: gap)
            HStack(spacing: 0) {
                Button("搜索", systemImage: "magnifyingglass") { searching = true }
                Menu {
                    Picker("翻页效果", selection: $session.pageTurning) {
                        ForEach(PageTurning.allCases) { Text($0.title).tag($0) }
                    }.disabled(session.isUsingTool || session.adjustingInk)
                } label: {
                    Label("翻页效果", systemImage: session.pageTurning == .curl ? "book" : "arrow.up.and.down")
                }
                if expanded {
                    Menu { exportOptions } label: { Label("导出", systemImage: "square.and.arrow.up") }
                        .disabled(preparing || session.document == nil)
                }
                Menu {
                    Text(session.title)
                    if session.isNotebook {
                        Picker("新页纸张", selection: $session.newPagePaper) {
                            Text("默认纸样").tag(nil as NotebookPaper?)
                            ForEach(NotebookPaper.allCases) { Text($0.rawValue).tag(Optional($0)) }
                        }
                        .disabled(session.isReadOnly)
                    } else {
                        Picker("阅读背景", selection: $readingBackground) {
                            ForEach(PDFReadingBackground.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        }
                    }
                    if session.webDAV != nil {
                        if let status = webDAVStatusText { Text(status) }
                        if session.canSyncWebDAV {
                            Button("立即同步", systemImage: "arrow.trianglehead.2.clockwise") {
                                Task { await session.syncNow() }
                            }
                            .disabled(session.isSaving)
                        }
                    } else if session.dirty {
                        Button("保存", systemImage: "square.and.arrow.down") { Task { await session.save() } }
                            .disabled(session.isSaving || session.isReadOnly)
                    }
                    Button("添加页面", systemImage: "doc.badge.plus") { session.insertPage() }.disabled(session.isReadOnly)
                    Button("复制当前页", systemImage: "plus.square.on.square") { session.duplicatePage() }.disabled(session.isReadOnly)
                    Button("删除当前页", systemImage: "trash", role: .destructive) { deletePage = true }.disabled(session.isReadOnly || (session.document?.pageCount ?? 0) < 2)
                    Toggle("允许手指书写", isOn: $session.fingerDrawing).disabled(session.isReadOnly)
                    if !expanded {
                        Divider()
                        exportOptions.disabled(preparing || session.document == nil)
                    }
                } label: { Label("更多", systemImage: "ellipsis.circle") }
            }
            .modifier(ReaderFloatingControls())
        }
    }

    private var webDAVStatusText: String? {
        switch session.webDAVStatus {
        case .synced: return nil
        case .pending: return "本机已保存，等待同步"
        case .uploading: return "正在同步 WebDAV"
        case .blocked(let reason): return "本机已保存。\(reason)"
        }
    }

    private var exportOptions: some View {
        Group {
            Button("导出可编辑 PDF") { prepareExport(flattened: false) }
            Button("导出通用矢量 PDF") { prepareExport(flattened: true) }
        }
    }

    private var annotationControls: some View {
        VStack(spacing: 0) {
            Button(session.writing ? "阅读" : "书写", systemImage: session.writing ? "hand.draw" : "pencil.tip") {
                session.adjustingInk = false
                session.writing.toggle()
                if session.writing { session.annotationsVisible = true }
            }
            .disabled(session.document == nil)
            Button("撤销", systemImage: "arrow.uturn.backward") { session.undo() }
                .disabled(!session.canUndo || session.isUsingTool)
                .keyboardShortcut("z", modifiers: .command)
            Button("重做", systemImage: "arrow.uturn.forward") { session.redo() }
                .disabled(!session.canRedo || session.isUsingTool)
                .keyboardShortcut("z", modifiers: [.command, .shift])
            Button("标注显隐", systemImage: session.annotationsVisible ? "eye" : "eye.slash") {
                session.annotationsVisible.toggle()
                if !session.annotationsVisible { session.writing = false; session.adjustingInk = false }
            }
        }
        .modifier(ReaderFloatingControls())
    }

    private func pageControl(width: CGFloat) -> some View {
        let position = "\(session.pageIndex + 1) / \(session.document?.pageCount ?? 0)"
        return Button {
            pageNumber = String(session.pageIndex + 1)
            jumping = true
        } label: {
            Text(position)
                .font(.subheadline.monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.45)
                .frame(width: width - 2 * ReaderFloatingButtonStyle.horizontalPadding)
        }
        .disabled(session.document == nil)
        .accessibilityLabel("跳转页面")
        .accessibilityValue(position)
    }

    private func prepareExport(flattened: Bool) {
        preparing = true
        Task {
            defer { preparing = false }
            do { export = PDFExportFile(data: try await session.storage.render(session.snapshot(), flattened: flattened)); exporting = true }
            catch { session.error = error.localizedDescription }
        }
    }
}

/// 先完成本机写入，再用 iPadOS 给的短时机会同步。到期后持久队列仍可恢复。
@MainActor final class PDFSaveActivity {
    private var identifier = UIBackgroundTaskIdentifier.invalid

    init() {
        identifier = UIApplication.shared.beginBackgroundTask(withName: "Save PDF draft") { [weak self] in
            MainActor.assumeIsolated { self?.end() }
        }
    }

    func end() {
        guard identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier)
        identifier = .invalid
    }
}

private enum PDFReadingBackground: String, CaseIterable {
    case original = "原色"
    case green = "护眼绿"
    case yellow = "护眼黄"
    case black = "深黑色"

    var tint: Color {
        switch self {
        case .original, .black: .white
        case .green: Color(red: 0.78, green: 0.93, blue: 0.8)
        case .yellow: Color(red: 0.96, green: 0.90, blue: 0.75)
        }
    }
}

/// 按钮保持至少 44 点触摸区域，背景只包围按钮组，组外触摸直接交给 PDF。
private struct ReaderFloatingControls: ViewModifier {
    static let groupPadding: CGFloat = 4

    func body(content: Content) -> some View {
        content
            .labelStyle(.iconOnly)
            .buttonStyle(ReaderFloatingButtonStyle())
            .fixedSize()
            .padding(Self.groupPadding)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
            .shadow(color: .black.opacity(0.12), radius: 5, y: 2)
    }
}

private struct ReaderFloatingButtonStyle: ButtonStyle {
    static let hitSize: CGFloat = 44
    static let horizontalPadding: CGFloat = 8

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body)
            .padding(.horizontal, Self.horizontalPadding)
            .frame(minWidth: Self.hitSize, minHeight: Self.hitSize)
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.5 : 1)
    }
}

private struct PDFNavigationView: View {
    private enum Section { case outline, annotations }

    @Environment(\.dismiss) private var dismiss
    let document: PDFDocument
    let session: NotebookSession
    @State private var section = Section.outline
    @State private var annotations: [ReaderAnnotation]?

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("查看内容", selection: $section) {
                    Text("目录").tag(Section.outline)
                    Text("标注").tag(Section.annotations)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.bottom, 8)

                if section == .outline { outlineList }
                else { annotationList }
            }
            .navigationTitle(section == .outline ? "PDF 目录" : "PDF 标注")
            .toolbar { Button("完成") { dismiss() } }
            .task(id: section) {
                guard section == .annotations, annotations == nil else { return }
                let rows = await session.annotationIndex()
                if !Task.isCancelled { annotations = rows }
            }
        }
    }

    @ViewBuilder private var outlineList: some View {
        let rows = outlineRows()
        if rows.isEmpty {
            ContentUnavailableView("此 PDF 没有目录", systemImage: "list.bullet")
        } else {
            List(rows, id: \.index) { row in
                Button {
                    session.go(to: row.page)
                    dismiss()
                } label: {
                    Text(row.title).padding(.leading, CGFloat(min(row.depth, 8)) * 12)
                }
            }
        }
    }

    @ViewBuilder private var annotationList: some View {
        if let annotations {
            if annotations.isEmpty {
                ContentUnavailableView("此 PDF 暂无标注", systemImage: "highlighter")
            } else {
                List(annotations) { annotation in
                    Button {
                        session.annotationsVisible = true
                        session.go(to: annotation.page, annotationBounds: annotation.bounds)
                        dismiss()
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("\(annotation.kind.title) · 第 \(annotation.page + 1) 页")
                            if let excerpt = annotation.excerpt {
                                Text(excerpt).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                            }
                        }
                    }
                }
            }
        } else {
            ProgressView("正在读取标注…").frame(maxHeight: .infinity)
        }
    }

    private func outlineRows() -> [(index: Int, title: String, page: Int, depth: Int)] {
        guard let root = document.outlineRoot else { return [] }
        var rows: [(Int,String,Int,Int)] = [], stack = [(root,-1)], visited = Set<ObjectIdentifier>()
        while let (node,depth) = stack.popLast(), visited.count < 10_000 {
            guard visited.insert(ObjectIdentifier(node)).inserted else { continue }
            if let page = (node.destination ?? (node.action as? PDFActionGoTo)?.destination)?.page {
                let index = document.index(for: page)
                if index != NSNotFound { rows.append((rows.count,node.label ?? "第 \(index+1) 页",index,max(0,depth))) }
            }
            for index in (0..<node.numberOfChildren).reversed() {
                if let child = node.child(at:index) { stack.append((child,depth+1)) }
            }
        }
        return rows
    }
}

struct PDFSearchView: View {
    @ObservedObject var session: NotebookSession
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var results: [Int] = []
    @State private var busy = false
    var body: some View {
        NavigationStack {
            List(results, id: \.self) { index in
                Button("第 \(index+1) 页") { session.go(to: index); dismiss() }
            }
            .overlay { if busy { ProgressView() } }
            .navigationTitle("搜索 PDF 文字")
            .searchable(text: $text, prompt: "不包含未识别的手写文字")
            .task(id: text) {
                guard !text.isEmpty else { results = []; return }
                do {
                    try await Task.sleep(for: .milliseconds(300))
                    busy = true
                    let revision = session.revision
                    let found = try await session.storage.search(session.snapshot().background, text: text)
                    try Task.checkCancellation()
                    if revision == session.revision { results = found }
                } catch is CancellationError {} catch { session.error = error.localizedDescription }
                busy = false
            }
        }
    }
}
