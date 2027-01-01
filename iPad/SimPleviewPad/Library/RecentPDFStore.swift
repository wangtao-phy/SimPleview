import Foundation
import Combine
import CryptoKit

struct RecentPDF: Codable, Identifiable, Equatable, Sendable {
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
    var lastOpened: Date? = nil
    var id: URL { url }

    func belongs(to configuration: WebDAVConfiguration) -> Bool {
        connectionID == configuration.indexID || accountID == Self.account(for: configuration)
    }

    static func account(for configuration: WebDAVConfiguration) -> String {
        let value = "\(configuration.root.absoluteString)\n\(configuration.username)"
        return Data(SHA256.hash(data: Data(value.utf8))).base64EncodedString()
    }
}

/// 打开记录保存本机文件的授权书签，或 WebDAV 的地址和账户标识。
/// 文件内容、WebDAV 密码和待上传的标注由各自的模块管理。
@MainActor final class RecentPDFStore: ObservableObject {
    enum RecordID: Hashable {
        case file(UUID)
        case webDAV(URL)
    }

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
    private let defaults = UserDefaults.standard
    private let key = PadRecordArchive.Field.recentFiles.rawValue
    private let webDAVKey = PadRecordArchive.Field.recentWebDAV.rawValue
    private var locations: [UUID: (bookmark: Data, file: FileLocation)] = [:]
    private var loading: Task<StoredRecords, Never>?

    func load() async {
        guard !isLoaded else { return }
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
        // 归档可能在后台解码期间已恢复。此时以先发布的新快照为准。
        guard !isLoaded else { return }
        install(saved)
    }

    func restoreArchive() {
        install(Self.decode(local: defaults.data(forKey: key), webDAV: defaults.data(forKey: webDAVKey)))
    }

    private func install(_ saved: StoredRecords) {
        loading = nil
        if entries != saved.local {
            entries = saved.local
            let retained = Set(entries.map(\.id))
            locations = locations.filter { retained.contains($0.key) }
        }
        if webDAVEntries != saved.webDAV {
            webDAVEntries = saved.webDAV
        }
        if !isLoaded { isLoaded = true }
        if webDAVEntries.contains(where: { $0.accountID == nil }) {
            Task(priority: .utility) { [weak self] in
                let lookup = Task.detached(priority: .utility) { try? WebDAVKeychain.load() }
                if let configuration = await lookup.value, let self, identifyLegacyEntries(for: configuration) {
                    persistWebDAV()
                }
            }
        }
    }

    private nonisolated static func decode(local: Data?, webDAV: Data?) -> StoredRecords {
        let decoder = JSONDecoder()
        let files = local.flatMap { try? decoder.decode([RecentPDF].self, from: $0) } ?? []
        let remote = webDAV.flatMap { try? decoder.decode([RecentWebDAVPDF].self, from: $0) } ?? []
        let now = Date.now
        return StoredRecords(local: retainedFiles(files, at: now), webDAV: retainedWebDAV(remote, at: now))
    }

    nonisolated static func retainedFiles(_ files: [RecentPDF], at now: Date) -> [RecentPDF] {
        let cutoff = PadHistoryRetention.cutoff(at: now)
        return Array(files.lazy.filter { $0.lastOpened >= cutoff }.prefix(100))
    }

    nonisolated static func retainedWebDAV(_ entries: [RecentWebDAVPDF], at now: Date) -> [RecentWebDAVPDF] {
        let cutoff = PadHistoryRetention.cutoff(at: now)
        return entries.lazy.filter { ($0.lastOpened ?? now) >= cutoff }.prefix(100).map { entry in
            // 旧版网盘记录没有打开时间，从迁移日起保留一个完整的清理周期。
            var entry = entry
            if entry.lastOpened == nil { entry.lastOpened = now }
            return entry
        }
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
        let openedAt = Date.now
        await load()
        let path = url.standardizedFileURL
        let snapshot = entries
        let known = snapshot.first { cachedCoverLocation(for: $0)?.url.standardizedFileURL == path }
        do {
            // 生成书签与解析旧书签都可能等待文件提供器。后台只读取值快照。
            let (bookmark, match, iCloud) = try await Task.detached(priority: .utility) {
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                let bookmark = try url.bookmarkData(options: .minimalBookmark)
                let match = known ?? snapshot.first { (try? Self.url(for: $0).standardizedFileURL) == path }
                return (bookmark, match, Self.isInICloud(url))
            }.value
            // 等待书签期间另一窗口可能已打开同一份文件。按当前列表合并，保留它的 ID 和较新的打开时间。
            if let match, !entries.contains(where: { $0.id == match.id }) { return }
            var updated = entries
            let index = updated.firstIndex {
                ($0.id == match?.id && $0.bookmark == match?.bookmark) || cachedCoverLocation(for: $0)?.url.standardizedFileURL == path
            }
            let previous = index.map { updated.remove(at: $0) }
            if let previous, previous.lastOpened > openedAt { return }
            let id = previous?.id ?? UUID()
            let entry = RecentPDF(id: id, title: url.deletingPathExtension().lastPathComponent,
                                  bookmark: bookmark, lastOpened: openedAt, isInICloud: iCloud)
            let insertion = updated.firstIndex { $0.lastOpened <= openedAt } ?? updated.endIndex
            updated.insert(entry, at: insertion)
            entries = Self.retainedFiles(updated, at: .now)
            locations[id] = (bookmark, FileLocation(url: url, source: iCloud ? "iCloud" : "文件"))
            persist()
        } catch { self.error = "无法记住此文件，下次可重新从“打开文件”选择。\n\(error.localizedDescription)" }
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
                                   accountID: RecentWebDAVPDF.account(for: configuration), lastOpened: .now), at: 0)
        webDAVEntries = Array(webDAVEntries.prefix(100))
        persistWebDAV()
    }

    func document(for entry: RecentWebDAVPDF) async throws -> WebDAVDocument {
        let configuration = try await Task.detached(priority: .userInitiated) { try WebDAVKeychain.load() }.value
        guard let configuration, entry.belongs(to: configuration) else {
            throw PadError.message("此文件属于另一个 WebDAV 连接，请在 WebDAV 页面重新打开。")
        }
        return WebDAVDocument(client: WebDAVClient(configuration: configuration), url: entry.url, title: entry.title)
    }

    /// 这里只更新打开记录和冗余的封面地址缓存。页码、PDF、标注及 WebDAV 上传队列不受影响。
    func removeRecords(_ ids: Set<RecordID>) {
        let files = entries.filter { !ids.contains(.file($0.id)) }
        if files.count != entries.count {
            entries = files
            persist()
        }
        let remote = webDAVEntries.filter { !ids.contains(.webDAV($0.id)) }
        if remote.count != webDAVEntries.count {
            webDAVEntries = remote
            persistWebDAV()
        }
    }

    func replaceWebDAVConnection(_ previous: WebDAVConfiguration?, with current: WebDAVConfiguration?) {
        // 恢复后重新连接同一账户时，保留原有记录和封面的缓存标识。
        if let current {
            if let previous, RecentWebDAVPDF.account(for: previous) == RecentWebDAVPDF.account(for: current) {
                _ = identifyLegacyEntries(for: previous)
            }
            webDAVEntries.removeAll { !$0.belongs(to: current) }
        } else {
            webDAVEntries.removeAll()
        }
        persistWebDAV()
    }

    private func identifyLegacyEntries(for configuration: WebDAVConfiguration) -> Bool {
        let account = RecentWebDAVPDF.account(for: configuration)
        let updated = webDAVEntries.map { entry in
            var entry = entry
            if entry.connectionID == configuration.indexID, entry.accountID == nil { entry.accountID = account }
            return entry
        }
        guard updated != webDAVEntries else { return false }
        webDAVEntries = updated
        return true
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
