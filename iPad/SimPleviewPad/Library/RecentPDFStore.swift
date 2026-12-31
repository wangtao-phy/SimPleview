import Foundation
import Combine

struct RecentPDF: Codable, Identifiable {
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
    @Published private(set) var entries: [RecentPDF] = []
    @Published private(set) var webDAVEntries: [RecentWebDAVPDF] = []
    @Published var error: String?
    private let defaults: UserDefaults
    private let key = "padRecentPDFs"
    private let webDAVKey = "padRecentWebDAVPDFs"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: key), let saved = try? JSONDecoder().decode([RecentPDF].self, from: data) {
            entries = Array(saved.prefix(100))
        }
        if let data = defaults.data(forKey: webDAVKey),
           let saved = try? JSONDecoder().decode([RecentWebDAVPDF].self, from: data) {
            webDAVEntries = Array(saved.prefix(100))
        }
    }
    func url(for entry: RecentPDF) throws -> URL {
        var stale = false
        let url = try URL(resolvingBookmarkData: entry.bookmark, options: [], bookmarkDataIsStale: &stale)
        return url
    }
    func record(_ url: URL) {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        do {
            let bookmark = try url.bookmarkData(options: .minimalBookmark)
            let index = entries.firstIndex { (try? self.url(for: $0).standardizedFileURL) == url.standardizedFileURL }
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

    func sourceTitle(for entry: RecentPDF, url: URL) -> String {
        if let isInICloud = entry.isInICloud { return isInICloud ? "iCloud" : "文件" }
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        return Self.isInICloud(url) ? "iCloud" : "文件"
    }

    func record(_ document: WebDAVDocument) {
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

    private static func isInICloud(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isUbiquitousItemKey]).isUbiquitousItem) == true
            || url.pathComponents.contains("com~apple~CloudDocs")
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(entries) { defaults.set(data, forKey: key) }
    }

    private func persistWebDAV() {
        if let data = try? JSONEncoder().encode(webDAVEntries) { defaults.set(data, forKey: webDAVKey) }
    }
}
