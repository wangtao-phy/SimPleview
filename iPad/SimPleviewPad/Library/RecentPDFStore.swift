import Foundation
import Combine

struct RecentPDF: Codable, Identifiable, Sendable {
    let id: UUID
    var title: String
    var bookmark: Data
    var lastOpened: Date
    var isInICloud: Bool? = nil
}

struct RecentWebDAVPDF: Codable, Identifiable, Equatable, Sendable {
    let url: URL
    let title: String
    var connectionID: UUID
    var id: URL { url }
}

/// 本机原文件保存授权书签，WebDAV 只保存地址和连接 ID。移除记录不会删除 PDF。
@MainActor final class RecentPDFStore: ObservableObject {
    struct FileLocation: Sendable {
        let url: URL
        let source: String
    }

    private struct StoredRecords: Sendable {
        let local: [RecentPDF]
        let webDAV: [RecentWebDAVPDF]
    }

    @Published private(set) var entries: [RecentPDF] = []
    @Published private(set) var webDAVEntries: [RecentWebDAVPDF] = []
    @Published private(set) var isLoaded = false
    @Published var error: String?
    private let defaults: UserDefaults
    private let key = "padRecentPDFs"
    private let webDAVKey = "padRecentWebDAVPDFs"
    private var locations: [UUID: (bookmark: Data, file: FileLocation)] = [:]
    private var loading: Task<StoredRecords, Never>?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func load() async {
        guard !isLoaded else { return }
        // 首次打开 PDF 或 WebDAV 栏时读取。并行进入这两栏共用一次解码。
        let task: Task<StoredRecords, Never>
        if let loading {
            task = loading
        } else {
            let localData = defaults.data(forKey: key)
            let webDAVData = defaults.data(forKey: webDAVKey)
            task = Task.detached(priority: .utility) {
                let decoder = JSONDecoder()
                let local = localData.flatMap { try? decoder.decode([RecentPDF].self, from: $0) } ?? []
                let remote = webDAVData.flatMap { try? decoder.decode([RecentWebDAVPDF].self, from: $0) } ?? []
                return StoredRecords(local: Array(local.prefix(100)), webDAV: Array(remote.prefix(100)))
            }
            loading = task
        }
        let saved = await task.value
        guard !isLoaded else { return }
        entries = saved.local
        webDAVEntries = saved.webDAV
        loading = nil
        isLoaded = true
    }
    private nonisolated static func url(for entry: RecentPDF) throws -> URL {
        var stale = false
        let url = try URL(resolvingBookmarkData: entry.bookmark, options: [], bookmarkDataIsStale: &stale)
        return url
    }

    func resolveOriginal(_ entry: RecentPDF) async throws -> URL {
        try await Task.detached(priority: .userInitiated) { try Self.url(for: entry) }.value
    }

    func coverLocation(for entry: RecentPDF) async -> FileLocation? {
        if let cached = locations[entry.id], cached.bookmark == entry.bookmark { return cached.file }
        // 文件提供器的书签恢复与 iCloud 属性读取不能放在网格的 body 中。
        let lookup = Task.detached(priority: .utility) { () -> FileLocation? in
            guard !Task.isCancelled, let url = try? Self.url(for: entry) else { return nil }
            return FileLocation(url: url, source: Self.sourceTitle(for: entry, url: url))
        }
        let result = await withTaskCancellationHandler { await lookup.value } onCancel: { lookup.cancel() }
        guard !Task.isCancelled, let result,
              entries.contains(where: { $0.id == entry.id && $0.bookmark == entry.bookmark }) else { return nil }
        locations[entry.id] = (entry.bookmark, result)
        return result
    }
    func record(_ url: URL) async {
        await load()
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        do {
            let bookmark = try url.bookmarkData(options: .minimalBookmark)
            let index = entries.firstIndex { (try? Self.url(for: $0).standardizedFileURL) == url.standardizedFileURL }
            let id = index.map { entries[$0].id } ?? UUID()
            if let index { entries.remove(at: index) }
            entries.insert(RecentPDF(id: id, title: url.deletingPathExtension().lastPathComponent,
                                     bookmark: bookmark, lastOpened: Date(), isInICloud: Self.isInICloud(url)), at: 0)
            entries = Array(entries.prefix(100))
            persist()
        } catch { self.error = "无法记住此文件，下次可重新从“打开文件”选择。\n\(error.localizedDescription)" }
    }
    func remove(_ entry: RecentPDF) {
        entries.removeAll { $0.id == entry.id }
        persist()
    }

    private nonisolated static func sourceTitle(for entry: RecentPDF, url: URL) -> String {
        if let isInICloud = entry.isInICloud { return isInICloud ? "iCloud" : "文件" }
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        return Self.isInICloud(url) ? "iCloud" : "文件"
    }

    func record(_ document: WebDAVDocument) async {
        await load()
        guard let connectionID = document.client.configuration.indexID else { return }
        webDAVEntries.removeAll { $0.url == document.url || $0.connectionID != connectionID }
        webDAVEntries.insert(.init(url: document.url, title: document.title, connectionID: connectionID), at: 0)
        webDAVEntries = Array(webDAVEntries.prefix(100))
        persistWebDAV()
    }

    func document(for entry: RecentWebDAVPDF) throws -> WebDAVDocument {
        guard let configuration = try WebDAVKeychain.load(), configuration.indexID == entry.connectionID else {
            throw PadError.message("此文件属于另一个 WebDAV 连接，请在 WebDAV 页面重新打开。")
        }
        return WebDAVDocument(client: WebDAVClient(configuration: configuration), url: entry.url, title: entry.title)
    }

    func remove(_ entry: RecentWebDAVPDF) {
        webDAVEntries.removeAll { $0.id == entry.id }
        persistWebDAV()
    }

    func replaceWebDAVConnection(_ previous: WebDAVConfiguration?, with current: WebDAVConfiguration?) {
        // 为同一服务器和账户重新验证密码时保留打开记录，换账户或移除连接时清空。
        if let previous, let current, let id = current.indexID,
           previous.root == current.root, previous.username == current.username {
            webDAVEntries = webDAVEntries.filter { $0.connectionID == previous.indexID }.map {
                RecentWebDAVPDF(url: $0.url, title: $0.title, connectionID: id)
            }
        } else {
            webDAVEntries.removeAll()
        }
        persistWebDAV()
    }

    private nonisolated static func isInICloud(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isUbiquitousItemKey]).isUbiquitousItem) == true
            || url.pathComponents.contains("com~apple~CloudDocs")
    }

    private func persist() {
        let retained = Set(entries.map(\.id))
        locations = locations.filter { retained.contains($0.key) }
        if let data = try? JSONEncoder().encode(entries) { defaults.set(data, forKey: key) }
    }

    private func persistWebDAV() {
        if let data = try? JSONEncoder().encode(webDAVEntries) { defaults.set(data, forKey: webDAVKey) }
    }
}
