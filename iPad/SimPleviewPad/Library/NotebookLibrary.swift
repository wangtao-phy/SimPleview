import SwiftUI
import PDFKit

struct LibraryEntry: Identifiable, Sendable {
    let url: URL
    let folder: Bool
    var id: URL { url }
    var title: String { folder ? url.lastPathComponent : url.deletingPathExtension().lastPathComponent }
}

@MainActor final class NotebookLibrary: ObservableObject {
    @Published private(set) var root: URL
    @Published var revision = 0
    @Published var error: String?
    private var scoped: URL?
    private static let importKey = "padImportedPDFBookmarks"
    private var importedBookmarks = UserDefaults.standard.array(forKey: importKey) as? [Data] ?? []
    deinit { scoped?.stopAccessingSecurityScopedResource() }
    init() {
        root = URL.documentsDirectory.appendingPathComponent("SimPleview 笔记", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: URL.documentsDirectory.appendingPathComponent("恢复的笔记",isDirectory:true), withIntermediateDirectories:true)
            if let bookmark = UserDefaults.standard.data(forKey: "padLibraryBookmark") {
                var stale = false
                let url = try URL(resolvingBookmarkData: bookmark, options: [], bookmarkDataIsStale: &stale)
                guard url.startAccessingSecurityScopedResource() else { throw PadError.message("笔记目录访问权限失效，请重新选择目录。") }
                scoped = url; root = url
                if stale { UserDefaults.standard.set(try url.bookmarkData(options: .minimalBookmark), forKey: "padLibraryBookmark") }
            }
        } catch { self.error = error.localizedDescription }
    }
    func selectRoot(_ url: URL) {
        let accessed = url.startAccessingSecurityScopedResource()
        do {
            let bookmark = try url.bookmarkData(options: .minimalBookmark)
            _ = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
            scoped?.stopAccessingSecurityScopedResource()
            scoped = accessed ? url : nil
            root = url
            UserDefaults.standard.set(bookmark, forKey: "padLibraryBookmark"); revision += 1
        } catch {
            if accessed { url.stopAccessingSecurityScopedResource() }
            self.error = error.localizedDescription
        }
    }
    func entries(in directory: URL) throws -> [LibraryEntry] {
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles)
            .compactMap { url in
                let folder = try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
                return folder || url.pathExtension.lowercased() == "pdf" ? LibraryEntry(url: url, folder: folder) : nil
            }.sorted { a,b in a.folder != b.folder ? a.folder : a.title.localizedStandardCompare(b.title) == .orderedAscending }
    }
    private func destination(name: String, in directory: URL, folder: Bool) throws -> URL {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean.count <= 100, clean != ".", clean != "..", !clean.hasPrefix("."),
              !clean.contains(where: { $0 == "/" || $0 == ":" || $0.isNewline || $0.asciiValue == 0 }) else {
            throw PadError.message("名称不能为空，不能以点开头或包含路径分隔符。")
        }
        var url = directory.appendingPathComponent(clean, isDirectory: folder)
        if !folder && url.pathExtension.lowercased() != "pdf" { url.appendPathExtension("pdf") }
        guard !FileManager.default.fileExists(atPath: url.path) else { throw PadError.message("同名文件已存在，请换一个名称。") }
        return url
    }
    func create(name: String, paper: NotebookPaper, folder: Bool, in directory: URL) throws -> URL {
        let url = try destination(name: name, in: directory, folder: folder)
        if folder { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false) }
        else {
            let document = PDFDocument(); document.insert(try paper.page(), at: 0)
            document.documentAttributes = [PDFDocumentAttribute.keywordsAttribute: [paper.keyword]]
            guard let data = document.dataRepresentation() else { throw PadError.message("无法创建笔记本。") }
            try data.write(to: url, options: .withoutOverwriting)
        }
        revision += 1; return url
    }
    func rename(_ entry: LibraryEntry, to name: String) throws {
        let target = try destination(name: name, in: entry.url.deletingLastPathComponent(), folder: entry.folder)
        try move(entry, to: target)
    }
    func move(_ entry: LibraryEntry, into directory: URL) throws {
        guard !directory.standardizedFileURL.path.hasPrefix(entry.url.standardizedFileURL.path + "/"), directory != entry.url else {
            throw PadError.message("不能将文件夹移入自身。")
        }
        let target = try destination(name: entry.url.lastPathComponent, in: directory, folder: entry.folder)
        try move(entry, to: target)
    }
    private func move(_ entry: LibraryEntry, to target: URL) throws {
        let tracked = trackedImports(under: entry.url)
        var coordinatorError: NSError?, operationError: Error?
        let coordinator = NSFileCoordinator()
        coordinator.coordinate(writingItemAt: entry.url, options: .forMoving, writingItemAt: target, options: [], error: &coordinatorError) { source,destination in
            do { try FileManager.default.moveItem(at: source, to: destination) } catch { operationError = error }
        }
        if let error = coordinatorError ?? operationError as NSError? { throw error }
        for (index, relativePath) in tracked {
            let destination = relativePath.reduce(target) { $0.appendingPathComponent($1) }
            if let bookmark = try? destination.bookmarkData(options: .minimalBookmark) { importedBookmarks[index] = bookmark }
        }
        if !tracked.isEmpty { persistImports() }
        revision += 1
    }
    func remove(_ entry: LibraryEntry) throws {
        let tracked = trackedImports(under: entry.url)
        var coordinatorError: NSError?, operationError: Error?
        NSFileCoordinator().coordinate(writingItemAt: entry.url, options: .forDeleting, error: &coordinatorError) { target in
            do { try FileManager.default.removeItem(at: target) } catch { operationError = error }
        }
        if let error = coordinatorError ?? operationError as NSError? { throw error }
        for index in tracked.map(\.index).reversed() { importedBookmarks.remove(at: index) }
        if !tracked.isEmpty { persistImports() }
        revision += 1
    }
    func importPDF(_ source: URL, into directory: URL) throws {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let target = try destination(name: source.lastPathComponent, in: directory, folder: false)
        var coordinatorError: NSError?, operationError: Error?
        NSFileCoordinator().coordinate(readingItemAt: source, options: [], error: &coordinatorError) { url in
            do {
                guard PDFDocument(url: url) != nil else { throw PadError.message("所选文件不是可读取的 PDF。") }
                try FileManager.default.copyItem(at: url, to: target)
            } catch { operationError = error }
        }
        if let error = coordinatorError ?? operationError as NSError? { throw error }
        if let bookmark = try? target.bookmarkData(options: .minimalBookmark) {
            importedBookmarks.append(bookmark)
            persistImports()
        }
        revision += 1
    }

    func importedPDFs() async throws -> [LibraryEntry] {
        let scan = Task.detached(priority: .utility) { [root, importedBookmarks] in
            try Self.findImports(in: root, bookmarks: importedBookmarks)
        }
        return try await withTaskCancellationHandler {
            try await scan.value
        } onCancel: {
            scan.cancel()
        }
    }

    private func trackedImports(under url: URL) -> [(index: Int, relativePath: [String])] {
        let prefix = url.standardizedFileURL.pathComponents
        return importedBookmarks.enumerated().compactMap { index, data in
            guard let path = Self.resolveImport(data)?.standardizedFileURL.pathComponents,
                  path.starts(with: prefix) else { return nil }
            return (index, Array(path.dropFirst(prefix.count)))
        }
    }

    private func persistImports() {
        UserDefaults.standard.set(importedBookmarks, forKey: Self.importKey)
    }

    private nonisolated static func resolveImport(_ data: Data) -> URL? {
        var stale = false
        return try? URL(resolvingBookmarkData: data, options: [], bookmarkDataIsStale: &stale)
    }

    private nonisolated static func findImports(in root: URL, bookmarks: [Data]) throws -> [LibraryEntry] {
        let accessed = root.startAccessingSecurityScopedResource()
        defer { if accessed { root.stopAccessingSecurityScopedResource() } }
        let files = FileManager.default
        var imported: [URL: URL] = [:]
        for bookmark in bookmarks {
            try Task.checkCancellation()
            guard let url = resolveImport(bookmark) else { continue }
            let access = url.startAccessingSecurityScopedResource()
            // 标准化的地址只用于去重；打开文件时仍交给阅读器原有授权的 URL。
            if files.fileExists(atPath: url.path) { imported[url.standardizedFileURL] = url }
            if access { url.stopAccessingSecurityScopedResource() }
        }

        // 旧版没有导入记录。只检查笔记目录内已在本机的 PDF，按创建笔记本时写入的纸张标识区分。
        let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .ubiquitousItemDownloadingStatusKey]
        let recovery = URL.documentsDirectory.appendingPathComponent("恢复的笔记", isDirectory: true).standardizedFileURL
        let notebookKeywords = Set(NotebookPaper.allCases.map(\.keyword))
        if let entries = files.enumerator(at: root, includingPropertiesForKeys: Array(keys),
                                          options: [.skipsHiddenFiles, .skipsPackageDescendants]) {
            for case let candidate as URL in entries {
                try Task.checkCancellation()
                let url = candidate.standardizedFileURL
                if url == recovery { entries.skipDescendants(); continue }
                guard url.pathExtension.lowercased() == "pdf", imported[url] == nil,
                      let info = try? candidate.resourceValues(forKeys: keys), info.isSymbolicLink != true,
                      info.ubiquitousItemDownloadingStatus != .notDownloaded else { continue }
                let legacyImport = autoreleasepool {
                    guard let document = PDFDocument(url: candidate) else { return false }
                    let keywords = document.documentAttributes?[PDFDocumentAttribute.keywordsAttribute] as? [String] ?? []
                    return notebookKeywords.isDisjoint(with: keywords)
                }
                if legacyImport { imported[url] = candidate }
            }
        }
        return imported.values.map { LibraryEntry(url: $0, folder: false) }.sorted {
            let order = $0.title.localizedStandardCompare($1.title)
            return order == .orderedSame ? $0.url.path < $1.url.path : order == .orderedAscending
        }
    }
}
