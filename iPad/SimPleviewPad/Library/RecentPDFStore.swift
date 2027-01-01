import Foundation
import Combine
import CryptoKit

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
    var accountID: String? = nil
    var id: URL { url }

    func belongs(to configuration: WebDAVConfiguration) -> Bool {
        connectionID == configuration.indexID || accountID == Self.account(for: configuration)
    }

    static func account(for configuration: WebDAVConfiguration) -> String {
        let value = "\(configuration.root.absoluteString)\n\(configuration.username)"
        return Data(SHA256.hash(data: Data(value.utf8))).base64EncodedString()
    }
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
    private var loadGeneration = 0

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func load() async {
        guard !isLoaded else { return }
        let generation = loadGeneration
        // 书架启动时后台读取，多个页面共用一次解码。
        let task: Task<StoredRecords, Never>
        if let loading {
            task = loading
        } else {
            let localData = defaults.data(forKey: key)
            let webDAVData = defaults.data(forKey: webDAVKey)
            task = Task.detached(priority: .utility) {
                Self.decode(local: localData, webDAV: webDAVData)
            }
            loading = task
        }
        let saved = await task.value
        guard !isLoaded, generation == loadGeneration else { return }
        entries = saved.local
        webDAVEntries = saved.webDAV
        loading = nil
        isLoaded = true
        if saved.webDAV.contains(where: { $0.accountID == nil }) {
            Task(priority: .utility) { [weak self] in
                let lookup = Task.detached(priority: .utility) { try? WebDAVKeychain.load() }
                if let configuration = await lookup.value { self?.identifyLegacyEntries(for: configuration) }
            }
        }
    }

    func restoreArchive() {
        loadGeneration += 1
        loading = nil
        let saved = Self.decode(local: defaults.data(forKey: key), webDAV: defaults.data(forKey: webDAVKey))
        entries = saved.local
        webDAVEntries = saved.webDAV
        isLoaded = true
    }

    private nonisolated static func decode(local: Data?, webDAV: Data?) -> StoredRecords {
        let decoder = JSONDecoder()
        let files = local.flatMap { try? decoder.decode([RecentPDF].self, from: $0) } ?? []
        let remote = webDAV.flatMap { try? decoder.decode([RecentWebDAVPDF].self, from: $0) } ?? []
        return StoredRecords(local: Array(files.prefix(100)), webDAV: Array(remote.prefix(100)))
    }
    private nonisolated static func url(for entry: RecentPDF) throws -> URL {
        var stale = false
        let url = try URL(resolvingBookmarkData: entry.bookmark, options: [], bookmarkDataIsStale: &stale)
        return url
    }

    func resolveOriginal(_ entry: RecentPDF) async throws -> URL {
        try await Task.detached(priority: .userInitiated) { try Self.url(for: entry) }.value
    }

    func cachedCoverLocation(for entry: RecentPDF) -> FileLocation? {
        guard let cached = locations[entry.id], cached.bookmark == entry.bookmark else { return nil }
        return cached.file
    }

    func coverLocation(for entry: RecentPDF) async -> FileLocation? {
        if let cached = cachedCoverLocation(for: entry) { return cached }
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
        let configuration = document.client.configuration
        guard let connectionID = configuration.indexID else { return }
        webDAVEntries.removeAll { $0.url == document.url || !$0.belongs(to: configuration) }
        webDAVEntries.insert(.init(url: document.url, title: document.title, connectionID: connectionID,
                                   accountID: RecentWebDAVPDF.account(for: configuration)), at: 0)
        webDAVEntries = Array(webDAVEntries.prefix(100))
        persistWebDAV()
    }

    func document(for entry: RecentWebDAVPDF) throws -> WebDAVDocument {
        guard let configuration = try WebDAVKeychain.load(), entry.belongs(to: configuration) else {
            throw PadError.message("此文件属于另一个 WebDAV 连接，请在 WebDAV 页面重新打开。")
        }
        return WebDAVDocument(client: WebDAVClient(configuration: configuration), url: entry.url, title: entry.title)
    }

    func remove(_ entry: RecentWebDAVPDF) {
        webDAVEntries.removeAll { $0.id == entry.id }
        persistWebDAV()
    }

    func replaceWebDAVConnection(_ previous: WebDAVConfiguration?, with current: WebDAVConfiguration?) {
        // 恢复后重新连接同一账户时，保留原有记录和封面的缓存标识。
        if let current {
            if let previous, RecentWebDAVPDF.account(for: previous) == RecentWebDAVPDF.account(for: current) {
                identifyLegacyEntries(for: previous)
            }
            webDAVEntries.removeAll { !$0.belongs(to: current) }
        } else {
            webDAVEntries.removeAll()
        }
        persistWebDAV()
    }

    private func identifyLegacyEntries(for configuration: WebDAVConfiguration) {
        let indices = webDAVEntries.indices.filter {
            webDAVEntries[$0].connectionID == configuration.indexID && webDAVEntries[$0].accountID == nil
        }
        guard !indices.isEmpty else { return }
        let account = RecentWebDAVPDF.account(for: configuration)
        for index in indices { webDAVEntries[index].accountID = account }
        persistWebDAV()
    }

    private nonisolated static func isInICloud(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isUbiquitousItemKey]).isUbiquitousItem) == true
            || url.pathComponents.contains("com~apple~CloudDocs")
    }

    private func persist() {
        let retained = Set(entries.map(\.id))
        locations = locations.filter { retained.contains($0.key) }
        if let data = try? JSONEncoder().encode(entries) {
            defaults.set(data, forKey: key)
            PadRecordArchive.shared.changed(.recentFiles)
        }
    }

    private func persistWebDAV() {
        if let data = try? JSONEncoder().encode(webDAVEntries) {
            defaults.set(data, forKey: webDAVKey)
            PadRecordArchive.shared.changed(.recentWebDAV)
        }
    }
}
