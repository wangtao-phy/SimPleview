import Foundation

/// 每份文件只保存一个页码，旧记录按最近阅读时间淘汰。
@MainActor enum ReadingPositions {
    private struct Entry: Codable {
        let page: Int
        let updated: Date
    }

    private static let defaultsKey = "padReadingPositions"
    private static let limit = 500
    private static var entries = loadEntries()

    private static func loadEntries() -> [String: Entry] {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let saved = try? JSONDecoder().decode([String: Entry].self, from: data) else { return [:] }
        return saved
    }

    static func reload() { entries = loadEntries() }

    static func key(for url: URL, webDAV: WebDAVDocument? = nil) -> String {
        if let webDAV {
            let connection = webDAV.client.configuration
            let path = (try? WebDAVPath.directoryKey(url)) ?? url.absoluteString
            // 和待同步文档一样按服务地址、账户和文件路径定位，重新验证密码后仍能恢复。
            return "webdav|\(connection.root.absoluteString)\n\(connection.username)\n\(path)"
        }
        let path = url.standardizedFileURL.pathComponents
        let documents = URL.documentsDirectory.standardizedFileURL.pathComponents
        if path.starts(with: documents) {
            return "library|" + path.dropFirst(documents.count).joined(separator: "/")
        }
        return "file|" + url.standardizedFileURL.absoluteString
    }

    static func page(for key: String, count: Int) -> Int {
        max(0, min(entries[key]?.page ?? 0, count - 1))
    }

    static func record(_ page: Int, for key: String) {
        guard entries[key]?.page != page else { return }
        entries[key] = Entry(page: page, updated: .now)
        if entries.count > limit {
            for entry in entries.sorted(by: { $0.value.updated > $1.value.updated }).dropFirst(limit) {
                entries.removeValue(forKey: entry.key)
            }
        }
        if let data = try? JSONEncoder().encode(entries) {
            UserDefaults.standard.set(data, forKey: defaultsKey)
            PadRecordArchive.shared.changed(.positions)
        }
    }
}
