import Foundation

/// 每份文件只保存一个页码，旧记录按最近阅读时间淘汰。
@MainActor enum ReadingPositions {
    struct Entry: Codable, Equatable, Sendable {
        let page: Int
        let updated: Date
    }

    private static let defaultsKey = PadRecordArchive.Field.positions.rawValue
    private nonisolated static let limit = 500
    private static var entries = loadEntries()

    private static func loadEntries() -> [String: Entry] {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let saved = try? JSONDecoder().decode([String: Entry].self, from: data) else { return [:] }
        return retained(saved, at: .now)
    }

    static func reload() { entries = loadEntries() }

    nonisolated static func retained(_ saved: [String: Entry], at now: Date) -> [String: Entry] {
        let cutoff = PadHistoryRetention.cutoff(at: now)
        let recent = saved.filter { $0.value.updated >= cutoff }
        guard recent.count > limit else { return recent }
        let newest = recent.sorted { $0.value.updated > $1.value.updated }.prefix(limit)
        return Dictionary(uniqueKeysWithValues: newest.map { ($0.key, $0.value) })
    }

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

    /// 仅在文档成功打开后调用。页数可能已变化，返回的页码始终在当前文档范围内。
    static func restorePage(for key: String, count: Int) -> Int {
        let now = Date.now
        guard let entry = entries[key], entry.updated >= PadHistoryRetention.cutoff(at: now) else { return 0 }
        let page = max(0, min(entry.page, count - 1))
        // 停留在同一页也算使用。以天为单位更新时间，避免反复写入归档。
        if entry.page != page || now.timeIntervalSince(entry.updated) >= PadHistoryRetention.day {
            entries[key] = Entry(page: page, updated: now)
            persist()
        }
        return page
    }

    static func record(_ page: Int, for key: String) {
        let now = Date.now
        if let entry = entries[key], entry.page == page, now.timeIntervalSince(entry.updated) < PadHistoryRetention.day { return }
        entries[key] = Entry(page: page, updated: now)
        if entries.count > limit {
            entries = retained(entries, at: now)
        }
        persist()
    }

    private static func persist() {
        if let data = try? JSONEncoder().encode(entries) {
            UserDefaults.standard.set(data, forKey: defaultsKey)
            PadRecordArchive.shared.changed(.positions)
        }
    }
}
