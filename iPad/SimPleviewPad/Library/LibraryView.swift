import SwiftUI
import UniformTypeIdentifiers

struct LibraryView: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var library = NotebookLibrary()
    @ObservedObject private var archive = PadRecordArchive.shared
    @State private var chooseFolder = false
    @State private var showsSettings = false
    @ObservedObject var recentPDFs: RecentPDFStore
    var body: some View {
        TabView {
            NavigationStack {
                Group {
                    if library.isReady {
                        LibraryFolderView(library: library, directory: library.root).id(library.root)
                    } else {
                        ProgressView("正在读取笔记…")
                            .navigationTitle(library.root.lastPathComponent)
                    }
                }
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("选择笔记目录", systemImage: "folder.badge.gearshape") { chooseFolder = true }
                            .disabled(!library.isReady)
                    }
                    ToolbarItem(placement: .topBarLeading) {
                        NavigationLink("恢复的笔记") {
                            LibraryFolderView(library: library, directory: URL.documentsDirectory.appendingPathComponent("恢复的笔记", isDirectory: true))
                        }
                        .disabled(!library.isReady)
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("书架设置", systemImage: "gearshape") { showsSettings = true }
                    }
                }
            }
            .tabItem { Label("笔记本", systemImage: "books.vertical") }
            NavigationStack { RecentPDFView(store: recentPDFs, library: library) }
                .tabItem { Label("PDF", systemImage: "doc.richtext") }
            WebDAVBrowserView(recentPDFs: recentPDFs)
                .tabItem { Label("WebDAV", systemImage: "externaldrive.connected.to.line.below") }
        }
        .task {
            async let history: Void = recentPDFs.load()
            async let records: Void = archive.restoreLocation()
            await library.prepare()
            await history
            await records
        }
        .onChange(of: archive.restoreRevision) {
            Task { await library.restoreArchive() }
        }
        .onChange(of: library.isReady) { _, ready in
            if ready { Task { await library.restoreArchive() } }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { archive.maintainHistory() }
            guard phase == .inactive, archive.location != nil else { return }
            let activity = PDFSaveActivity()
            Task {
                defer { activity.end() }
                await archive.flush()
            }
        }
        .sheet(isPresented: $showsSettings) { PadArchiveSettings(archive: archive) }
        .fileImporter(isPresented: $chooseFolder, allowedContentTypes: [.folder]) { result in
            switch result {
            case .success(let url): library.selectRoot(url)
            case .failure(let error): library.error = error.localizedDescription
            }
        }
        .alert("操作未完成", isPresented: Binding(get: { library.error != nil }, set: { if !$0 { library.error = nil } })) {
            Button("好") { library.error = nil }
        } message: { Text(library.error ?? "") }
    }
}

private struct PadArchiveSettings: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var archive: PadRecordArchive
    @State private var choosing = false
    @State private var selectionError: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("记录目录", value: archive.location ?? "本机")
                    Button("选择记录目录", systemImage: "folder") { choosing = true }
                    if archive.location != nil {
                        Button("立即写入记录", systemImage: "arrow.clockwise") { Task { await archive.flush() } }
                        Button("使用本机存储") { Task { await archive.useLocalStorage() } }
                    }
                } footer: {
                    Text("在 iCloud Drive 中选择 Documents 或 SimPleview 文件夹，会使用 SimPleview/iPad 保存阅读进度、打开记录和封面。也可以直接选择其他目录。重装后重新选择同一个文件夹即可读取记录。")
                }
                .disabled(archive.working)

                if archive.working { ProgressView("正在读取记录…") }
                if let selectionError { Text(selectionError).foregroundStyle(.secondary) }
                if let failure = archive.failure { Text(failure).foregroundStyle(.secondary) }
            }
            .navigationTitle("书架设置")
            .toolbar { Button("完成") { dismiss() } }
        }
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.folder]) { result in
            selectionError = nil
            switch result {
            case .success(let url): Task { await archive.chooseLocation(url) }
            case .failure(let error):
                if (error as? CocoaError)?.code != .userCancelled { selectionError = error.localizedDescription }
            }
        }
    }
}

struct LibraryFolderView: View {
    @ObservedObject var library: NotebookLibrary
    let directory: URL
    @State private var entries: [LibraryEntry] = []
    @State private var loaded = false
    @State private var latestRefresh: UUID?
    @State private var lastScan: (revision: Int, time: ContinuousClock.Instant)?
    @StateObject private var fileOpening = OriginalFileOpening()
    @State private var create = false
    @State private var folder = false
    @State private var name = ""
    @State private var paper = NotebookPaper.ruled
    @State private var importing = false
    @State private var renaming: LibraryEntry?
    @State private var moving: LibraryEntry?
    @State private var deleting: LibraryEntry?
    var body: some View {
        ScrollView {
            if !loaded {
                ProgressView("正在读取笔记…").padding(24)
            } else if entries.isEmpty {
                ContentUnavailableView("还没有笔记", systemImage: "book.closed", description: Text("创建笔记本，或导入 PDF 副本作为笔记。"))
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 140, maximum: 200), spacing: 20)], spacing: 20) {
                ForEach(entries) { entry in
                    Group {
                        if entry.folder {
                            NavigationLink {
                                LibraryFolderView(library: library, directory: entry.url)
                            } label: {
                                DocumentCoverView(url: entry.url, title: entry.title, folder: true)
                            }
                        } else {
                            Button { fileOpening.opened = entry } label: {
                                DocumentCoverView(url: entry.url, title: entry.title, revision: library.revision)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button("重命名", systemImage: "pencil") { name = entry.title; renaming = entry }
                        Button("移动", systemImage: "folder") { moving = entry }
                        Button("删除", systemImage: "trash", role: .destructive) { deleting = entry }
                    }
                }
            }
            .padding(20)
        }
        .navigationTitle(directory.lastPathComponent)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("新建笔记本", systemImage: "book.badge.plus") { name = ""; folder = false; create = true }
                    Button("新建文件夹", systemImage: "folder.badge.plus") { name = ""; folder = true; create = true }
                    Button("导入 PDF 副本", systemImage: "square.and.arrow.down") { importing = true }
                    Button("刷新", systemImage: "arrow.clockwise") { Task { await refresh() } }
                } label: { Label("添加", systemImage: "plus") }
            }
        }
        .task(id: library.revision) {
            // 保留当前网格。短时间切回时沿用目录快照，手动刷新不受此限制。
            if let lastScan, lastScan.revision == library.revision,
               lastScan.time.duration(to: .now) < .seconds(30) { return }
            await refresh()
        }
        .refreshable { await refresh() }
        .sheet(isPresented: $create) {
            NavigationStack {
                Form {
                    TextField(folder ? "文件夹名称" : "笔记本名称", text: $name)
                    if !folder { Picker("纸张", selection: $paper) { ForEach(NotebookPaper.allCases) { Text($0.rawValue).tag($0) } } }
                }
                .navigationTitle(folder ? "新建文件夹" : "新建笔记本")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("取消") { create = false } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("创建") {
                            do {
                                _ = try library.create(name: name, paper: paper, folder: folder, in: directory)
                                create = false
                            } catch { library.error = error.localizedDescription; create = false }
                        }.disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }.presentationDetents([.medium])
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.pdf], allowsMultipleSelection: true) { result in
            do { for url in try result.get() { try library.importPDF(url, into: directory) } }
            catch { library.error = error.localizedDescription }
        }
        .fullScreenCover(item: $fileOpening.opened, onDismiss: { library.revision += 1 }) { entry in
            NotebookReaderView(url: entry.url)
        }
        .alert("重命名", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("名称", text: $name)
            Button("取消", role: .cancel) {}
            Button("保存") {
                if let renaming { perform { try library.rename(renaming, to: name) } }
                renaming = nil
            }
        }
        .alert("删除后无法撤销", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) {
                if let deleting { perform { try library.remove(deleting) } }; deleting = nil
            }
        } message: { Text(deleting?.title ?? "") }
        .sheet(item: $moving) { entry in
            NavigationStack {
                FolderDestinationView(library: library, directory: library.root) { target in
                    perform { try library.move(entry, into: target) }; moving = nil
                }
            }
        }
    }
    private func refresh() async {
        let request = UUID()
        let revision = library.revision
        latestRefresh = request
        do {
            let updated = try await library.entries(in: directory)
            guard !Task.isCancelled, latestRefresh == request, revision == library.revision else { return }
            lastScan = (revision, .now)
            if entries != updated { entries = updated }
            if !loaded { loaded = true }
        } catch {
            guard !Task.isCancelled, latestRefresh == request, revision == library.revision else { return }
            loaded = true
            library.error = error.localizedDescription
        }
    }
    private func perform(_ action: () throws -> Void) {
        do { try action() } catch { library.error = error.localizedDescription }
    }
}

struct RecentPDFView: View {
    @ObservedObject var store: RecentPDFStore
    @ObservedObject var library: NotebookLibrary
    @StateObject private var opening = OriginalFileOpening()
    @State private var coverRevision = 0
    @State private var category: Category = .files
    @State private var imports: [LibraryEntry]?
    @State private var scannedRevision: Int?
    @State private var opened: ReaderFile?
    @State private var openingRecord = false
    // nil 表示普通浏览。空集合仍是编辑状态，支持取消勾选和跨来源选择。
    @State private var selection: Set<RecentPDFStore.RecordID>?
    @State private var confirmingRemoval = false

    private enum Category: String, CaseIterable {
        case files = "iCloud 与本机"
        case webDAV = "WebDAV"
        case imported = "已导入"
    }

    private enum ReaderFile: Identifiable {
        case webDAV(WebDAVDocument), imported(LibraryEntry)

        var id: URL {
            switch self {
            case .imported(let entry): entry.url
            case .webDAV(let entry): entry.url
            }
        }
    }

    private struct ImportRequest: Equatable {
        let category: Category
        let revision: Int
        let libraryReady: Bool
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("PDF 来源", selection: $category) {
                ForEach(Category.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 520)
            .padding(.horizontal, 20)

            ScrollView {
                if category != .imported && !store.isLoaded {
                    ProgressView("正在读取打开记录…").padding(24)
                } else if category == .imported && imports == nil {
                    ProgressView("正在读取导入文件…").padding(24)
                } else if let emptyMessage {
                    ContentUnavailableView(emptyMessage.title, systemImage: "doc", description: Text(emptyMessage.hint))
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 140, maximum: 200), spacing: 20)], spacing: 20) {
                        switch category {
                        case .files: originalCovers
                        case .webDAV: webDAVCovers
                        case .imported: importedCovers
                        }
                    }
                    .padding(20)
                }
            }
            .refreshable {
                if category == .imported { await loadImports() }
            }
        }
        .navigationTitle("PDF")
        .toolbar {
            if let selection {
                Button("移除 \(selection.count) 条记录", systemImage: "trash", role: .destructive) {
                    confirmingRemoval = true
                }
                .disabled(selection.isEmpty)
                Button("完成") { self.selection = nil }
            } else {
                Button("打开文件", systemImage: "doc.badge.plus") {
                    category = .files
                    opening.begin()
                }
            }
        }
        .alert("移除所选打开记录？", isPresented: $confirmingRemoval, presenting: selection) { records in
            Button("取消", role: .cancel) {}
            Button("移除记录", role: .destructive) {
                store.removeRecords(records)
                selection = nil
            }
        } message: { records in
            Text("将移除 \(records.count) 条打开记录。原 PDF 仍保存在原位置。")
        }
        .sheet(isPresented: $opening.pickerPresented, onDismiss: opening.didDismiss) {
            OriginalPDFPicker { opening.didSelect($0) }
        }
        .fullScreenCover(item: $opening.opened, onDismiss: { coverRevision += 1 }) { entry in
            NotebookReaderView(url: entry.url, onOpened: { Task { await store.record(entry.url) } })
        }
        .fullScreenCover(item: $opened, onDismiss: { coverRevision += 1 }) { file in
            switch file {
            case .webDAV(let document): NotebookReaderView(webDAV: document, onOpened: { Task { await store.record(document) } })
            case .imported(let entry): NotebookReaderView(url: entry.url)
            }
        }
        .task { await store.load() }
        .task(id: ImportRequest(category: category, revision: library.revision, libraryReady: library.isReady)) {
            if category == .imported && scannedRevision != library.revision { await loadImports() }
        }
        .alert("文件记录", isPresented: Binding(get: { store.error != nil }, set: { if !$0 { store.error = nil } })) {
            Button("好") { store.error = nil }
        } message: { Text(store.error ?? "") }
    }

    private func loadImports() async {
        guard library.isReady else { return }
        let revision = library.revision
        if let files = try? await library.importedPDFs(), !Task.isCancelled, revision == library.revision {
            imports = files
            scannedRevision = revision
        }
    }

    private var emptyMessage: (title: String, hint: String)? {
        switch category {
        case .files where store.entries.isEmpty: ("还没有打开过 PDF", "点“打开文件”选择 iCloud Drive 或本机 PDF。")
        case .webDAV where store.webDAVEntries.isEmpty: ("还没有打开过 WebDAV PDF", "在 WebDAV 页面打开 PDF 后，会在这里出现。")
        case .imported where imports?.isEmpty == true: ("还没有导入的 PDF", "在“笔记本”页面可导入 PDF 副本。")
        default: nil
        }
    }

    private var originalCovers: some View {
        ForEach(store.entries) { entry in
            recordCard(.file(entry.id)) {
                guard !openingRecord else { return }
                openingRecord = true
                Task {
                    defer { openingRecord = false }
                    do {
                        let url = try await store.resolveOriginal(entry)
                        if selection == nil { opening.opened = LibraryEntry(url: url, folder: false) }
                    } catch {
                        store.error = "此文件暂时无法访问，请通过“打开文件”重新选择。"
                    }
                }
            } label: {
                RecentOriginalCover(entry: entry, revision: coverRevision, store: store)
            }
        }
    }

    private var webDAVCovers: some View {
        ForEach(store.webDAVEntries) { entry in
            recordCard(.webDAV(entry.id)) {
                guard !openingRecord else { return }
                openingRecord = true
                Task {
                    defer { openingRecord = false }
                    do {
                        let document = try await store.document(for: entry)
                        if selection == nil { opened = .webDAV(document) }
                    } catch { store.error = error.localizedDescription }
                }
            } label: {
                DocumentCoverView(url: nil, title: entry.title, revision: coverRevision,
                                  detail: entry.url.deletingLastPathComponent().lastPathComponent, webDAV: entry)
            }
        }
    }

    private func recordCard<Cover: View>(
        _ id: RecentPDFStore.RecordID, open: @escaping () -> Void, @ViewBuilder label: () -> Cover
    ) -> some View {
        let checked = selection?.contains(id) == true
        return Button {
            if selection != nil {
                if checked { selection?.remove(id) } else { selection?.insert(id) }
            } else {
                open()
            }
        } label: {
            label()
                .overlay(alignment: .topTrailing) {
                    if selection != nil {
                        Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                            .font(.title2)
                            .foregroundStyle(checked ? Color.accentColor : Color.secondary)
                            .padding(4).background(.regularMaterial, in: Circle())
                            .padding(8)
                            .accessibilityHidden(true)
                    }
                }
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(checked ? .isSelected : [])
        .contextMenu {
            if selection == nil {
                Button("编辑记录", systemImage: "checkmark.circle") { selection = [id] }
                Button("移除记录", systemImage: "clock.badge.xmark") { store.removeRecords([id]) }
            }
        }
    }

    private var importedCovers: some View {
        ForEach(imports ?? []) { entry in
            Button { opened = .imported(entry) } label: {
                DocumentCoverView(url: entry.url, title: entry.title, revision: coverRevision)
            }
            .buttonStyle(.plain)
            .disabled(selection != nil)
        }
    }
}

private struct RecentOriginalCover: View {
    let entry: RecentPDF
    let revision: Int
    let store: RecentPDFStore
    @State private var location: RecentPDFStore.FileLocation?

    var body: some View {
        let cached = store.cachedCoverLocation(for: entry)
        let available = cached ?? location
        DocumentCoverView(url: available?.url, title: entry.title, revision: revision,
                          detail: available?.source ?? (entry.isInICloud == true ? "iCloud" : "文件"))
            .task(id: entry.bookmark) {
                guard cached == nil else { return }
                let loaded = await store.coverLocation(for: entry)
                if !Task.isCancelled { location = loaded }
            }
    }
}

/// 选择和关闭回调共用同一个引用状态，避免首次呈现时捕获旧的选择值。
/// 只有收到原 URL 且选择器已退场才打开阅读器；两种回调顺序都只打开一次。
@MainActor final class OriginalFileOpening: ObservableObject {
    @Published var pickerPresented = false
    @Published var opened: LibraryEntry?
    private var selectedURL: URL?
    private var dismissed = false

    func begin() {
        selectedURL = nil
        dismissed = false
        pickerPresented = true
    }
    func didSelect(_ url: URL?) {
        selectedURL = url
        pickerPresented = false
        openIfReady()
    }
    func didDismiss() {
        dismissed = true
        openIfReady()
    }
    private func openIfReady() {
        guard dismissed, let url = selectedURL else { return }
        selectedURL = nil
        opened = LibraryEntry(url: url, folder: false)
    }
}

/// 明确要求系统返回原文件的授权 URL，而不是导入到应用的临时副本。
/// URL 原样交给 NotebookSession；访问权限在阅读期间持有，保存仍写回该 URL。
struct OriginalPDFPicker: UIViewControllerRepresentable {
    let onSelection: (URL?) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(onSelection) }
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.pdf], asCopy: false)
        picker.allowsMultipleSelection = false
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}
    @MainActor final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onSelection: (URL?) -> Void
        init(_ onSelection: @escaping (URL?) -> Void) { self.onSelection = onSelection }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            onSelection(urls.first)
        }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { onSelection(nil) }
    }
}

struct FolderDestinationView: View {
    @ObservedObject var library: NotebookLibrary
    let directory: URL
    let select: (URL) -> Void
    @State private var folders: [LibraryEntry] = []
    var body: some View {
        List(folders) { folder in
            NavigationLink(folder.title) { FolderDestinationView(library: library, directory: folder.url, select: select) }
        }
        .navigationTitle(directory.lastPathComponent)
        .toolbar { Button("移入此文件夹") { select(directory) } }
        .task {
            do {
                let entries = try await library.entries(in: directory)
                if !Task.isCancelled { folders = entries.filter(\.folder) }
            } catch {
                if !Task.isCancelled { library.error = error.localizedDescription }
            }
        }
    }
}
