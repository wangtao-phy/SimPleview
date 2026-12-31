import Foundation
import SQLite3

/// 每个连接持有一份可重建的目录索引。SQLite 读写在后台串行执行。
actor WebDAVIndex {
    private static let freshness: TimeInterval = 5 * 60
    private let file: URL
    private var database: Database?
    private var discarded = false
    private struct Refresh {
        let task: Task<WebDAVClient.SearchResults, Error>
        var latest: WebDAVClient.SearchProgress?
        var listeners: [AsyncStream<WebDAVClient.SearchProgress>.Continuation] = []
    }
    private var refreshes: [String: Refresh] = [:]

    init(id: UUID, cacheDirectory: URL = .cachesDirectory) {
        file = cacheDirectory.appending(path: "WebDAV", directoryHint: .isDirectory)
            .appending(path: "\(id.uuidString).sqlite3", directoryHint: .notDirectory)
    }

    func discard() {
        discarded = true
        for refresh in refreshes.values { refresh.task.cancel() }
        refreshes.removeAll()
        database = nil
        try? FileManager.default.removeItem(at: file)
    }

    /// 搜索词只用于查询 SQLite；同一目录正在核对时，后续搜索继续等待同一任务。
    func refresh(using client: WebDAVClient, under directory: URL, force: Bool,
                 progress: AsyncStream<WebDAVClient.SearchProgress>.Continuation) async throws -> WebDAVClient.SearchResults {
        try Task.checkCancellation()
        guard !discarded else { throw CancellationError() }
        let key = try WebDAVPath.directoryKey(directory)
        let task: Task<WebDAVClient.SearchResults, Error>
        if let refresh = refreshes[key] {
            task = refresh.task
            if let latest = refresh.latest { progress.yield(latest) }
        } else {
            if !force, try isFresh(directory) { return .init() }
            task = Task {
                defer { refreshes[key] = nil }
                return try await client.refreshIndex(under: directory, index: self, force: force) { update in
                    await self.report(update, at: key)
                }
            }
            refreshes[key] = Refresh(task: task)
        }
        refreshes[key]?.listeners.append(progress)
        // 更换关键词只结束当前观察，正在建立的目录索引仍供下一次搜索复用。
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            progress.finish()
        }
    }

    private func report(_ progress: WebDAVClient.SearchProgress, at key: String) {
        guard var refresh = refreshes[key] else { return }
        refresh.latest = progress
        refresh.listeners = refresh.listeners.filter { listener in
            if case .terminated = listener.yield(progress) { return false }
            return true
        }
        refreshes[key] = refresh
    }

    func isFresh(_ directory: URL) throws -> Bool {
        var timestamp: Double = 0
        try connection().run("SELECT indexed FROM folders WHERE url = ?", [WebDAVPath.directoryKey(directory)]) {
            timestamp = sqlite3_column_double($0, 0)
        }
        return timestamp > Date.now.timeIntervalSince1970 - Self.freshness
    }

    func markFresh(_ directory: URL) throws {
        try Task.checkCancellation()
        try connection().run("UPDATE folders SET indexed = ? WHERE url = ?", [Self.now, WebDAVPath.directoryKey(directory)])
    }

    func markStale(_ directory: URL) throws {
        try Task.checkCancellation()
        try invalidateAncestors(of: WebDAVPath.directoryKey(directory), db: connection())
    }

    /// 父目录刚从服务器取到的令牌，可校验此目录的直接成员。
    func directory(_ url: URL, token: String?, force: Bool) throws -> [WebDAVEntry]? {
        try Task.checkCancellation()
        let db = try connection()
        let key = try WebDAVPath.directoryKey(url)
        var useCached = false
        try db.run("SELECT checked, token FROM folders WHERE url = ?", [key]) { row in
            let fresh = sqlite3_column_double(row, 0) > Date.now.timeIntervalSince1970 - Self.freshness
            useCached = if let token { token == Database.text(row, 1) } else { !force && fresh }
        }
        guard useCached else { return nil }
        // 此目录已经校验，但磁盘中的子目录条目不携带实时令牌。
        if token != nil { try db.run("UPDATE folders SET checked = ? WHERE url = ?", [Self.now, key]) }
        return try entries(in: key, db: db)
    }

    /// 仅用完整目录快照的令牌作为增量起点。
    func syncBaseline(_ directory: URL) throws -> (token: String, entries: [WebDAVEntry])? {
        let db = try connection()
        let key = try WebDAVPath.directoryKey(directory)
        guard let token = try syncToken(at: key, db: db) else { return nil }
        return (token, try entries(in: key, db: db))
    }

    func recordDelta(_ listing: WebDAVClient.DirectoryListing, at directory: URL, after token: String) throws -> Bool {
        try Task.checkCancellation()
        let db = try connection()
        let key = try WebDAVPath.directoryKey(directory)
        // 浏览目录可能已经取得较新的快照，不能用旧令牌的更新覆盖它。
        guard try syncToken(at: key, db: db) == token else { return false }
        try record(listing, at: directory)
        return true
    }

    private func syncToken(at key: String, db: Database) throws -> String? {
        var token: String?
        try db.run("SELECT token FROM folders WHERE url = ? AND checked > 0", [key]) {
            token = Database.text($0, 0)
        }
        return token
    }

    func search(_ text: String, under directory: URL) throws -> WebDAVClient.SearchResults {
        try Task.checkCancellation()
        let terms = Self.fold(text).split(whereSeparator: \.isWhitespace).map(String.init)
        guard !terms.isEmpty else { return .init() }
        // 限制长段粘贴内容生成的 SQL 深度。超出时仍可在线搜索。
        guard terms.count <= 128 else { throw CocoaError(.fileReadUnknown) }
        let display = Array(repeating: "instr(e.folded_title, ?) > 0", count: terms.count).joined(separator: " AND ")
        let filename = Array(repeating: "instr(e.folded_name, ?) > 0", count: terms.count).joined(separator: " AND ")
        let key = try WebDAVPath.directoryKey(directory)
        var result = WebDAVClient.SearchResults()
        // 路径前缀包含尾部斜线，既能找到独立索引的子目录，也不会命中同名前缀的兄弟目录。
        try connection().run("""
            SELECT e.url, e.title, e.folder FROM entries e
            WHERE e.parent >= ? AND e.parent < ? AND e.folder = 0 AND ((\(display)) OR (\(filename)))
            ORDER BY e.title COLLATE NOCASE, e.url LIMIT 201
            """, [key, Self.scopeEnd(key)] + terms + terms) { row in
                if result.entries.count == 200 { result.reachedResultLimit = true }
                else if let entry = Self.entry(row) { result.entries.append(entry) }
            }
        return result
    }

    /// 已读取的条目立即入库。只有完整的目录响应才能确认哪些条目已删除。
    func record(_ listing: WebDAVClient.DirectoryListing, at directory: URL) throws {
        try Task.checkCancellation()
        let db = try connection()
        let key = try WebDAVPath.directoryKey(directory)
        let old = try entries(in: key, db: db)
        let previous = Dictionary(uniqueKeysWithValues: old.map { ($0.url.absoluteString, $0) })
        let current = Set(listing.entries.map(\.url.absoluteString))
        let removed = listing.hasUnavailableChildren ? [] : old.filter { !current.contains($0.url.absoluteString) }
        let children = Set(try listing.entries.filter(\.isDirectory).map { try WebDAVPath.directoryKey($0.url) })
        let addedOrChanged = listing.entries.filter {
            previous[$0.url.absoluteString]?.title != $0.title || previous[$0.url.absoluteString]?.isDirectory != $0.isDirectory
        }
        try db.transaction {
            try db.run("""
                INSERT INTO folders(url, checked, token) VALUES (?, ?, ?)
                ON CONFLICT(url) DO UPDATE SET checked = excluded.checked, token = excluded.token
                """, [key, listing.hasUnavailableChildren ? "0" : Self.now,
                      listing.hasUnavailableChildren ? nil : listing.syncToken])
            if listing.hasUnavailableChildren || !removed.isEmpty || !addedOrChanged.isEmpty {
                try invalidateAncestors(of: key, db: db)
            }
            for entry in removed {
                if entry.isDirectory {
                    let child = try WebDAVPath.directoryKey(entry.url)
                    if !children.contains(child) { try removeTree(child, db: db) }
                }
                try db.run("DELETE FROM entries WHERE parent = ? AND url = ?", [key, entry.url.absoluteString])
            }
            for entry in addedOrChanged {
                try db.run("""
                    INSERT INTO entries VALUES (?, ?, ?, ?, ?, ?)
                    ON CONFLICT(parent, url) DO UPDATE SET title = excluded.title, folder = excluded.folder,
                        folded_title = excluded.folded_title, folded_name = excluded.folded_name
                    """, [key, entry.url.absoluteString, entry.title, entry.isDirectory ? "1" : "0",
                          Self.fold(entry.title), Self.fold(entry.url.lastPathComponent)])
            }
        }
    }

    func remove(_ directory: URL) throws {
        try Task.checkCancellation()
        let db = try connection()
        let key = try WebDAVPath.directoryKey(directory)
        try db.transaction {
            try invalidateAncestors(of: key, db: db)
            try removeTree(key, db: db)
            // 子目录临时返回 404 或 403 时保留父目录的入口，后续仍可重新验证。
        }
    }

    private func invalidateAncestors(of key: String, db: Database) throws {
        var ancestor = key[...]
        while true {
            try db.run("UPDATE folders SET indexed = 0 WHERE url = ? AND indexed > 0", [String(ancestor)])
            guard let slash = ancestor.dropLast().lastIndex(of: "/") else { return }
            ancestor = ancestor[...slash]
        }
    }

    private func removeTree(_ key: String, db: Database) throws {
        try db.run("DELETE FROM folders WHERE url >= ? AND url < ?", [key, Self.scopeEnd(key)])
    }

    // SQLite 默认按字节排序，所有以此目录开头的键都在这两个边界之间。
    private static func scopeEnd(_ key: String) -> String { String(key.dropLast()) + "0" }

    private func entries(in key: String, db: Database) throws -> [WebDAVEntry] {
        var entries: [WebDAVEntry] = []
        try db.run("SELECT url, title, folder FROM entries WHERE parent = ?", [key]) {
            if let entry = Self.entry($0) { entries.append(entry) }
        }
        return entries
    }

    private static var now: String { String(Date.now.timeIntervalSince1970) }

    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
    }

    private static func entry(_ row: OpaquePointer) -> WebDAVEntry? {
        guard let path = Database.text(row, 0), let url = URL(string: path),
              let title = Database.text(row, 1) else { return nil }
        return WebDAVEntry(url: url, title: title, isDirectory: sqlite3_column_int(row, 2) != 0)
    }

    private func connection() throws -> Database {
        if let database { return database }
        guard !discarded else { throw CancellationError() }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let db = try Database(file)
        try db.run("PRAGMA foreign_keys = ON")
        try db.run("PRAGMA max_page_count = 16384")
        try db.run("""
            CREATE TABLE IF NOT EXISTS folders (
                url TEXT PRIMARY KEY, checked REAL NOT NULL, token TEXT, indexed REAL NOT NULL DEFAULT 0
            )
            """)
        try db.run("""
            CREATE TABLE IF NOT EXISTS entries (
                parent TEXT NOT NULL REFERENCES folders(url) ON DELETE CASCADE,
                url TEXT NOT NULL, title TEXT NOT NULL, folder INTEGER NOT NULL,
                folded_title TEXT NOT NULL, folded_name TEXT NOT NULL, PRIMARY KEY(parent, url)
            )
            """)
        try migrateDirectoryKeys(db)
        database = db
        return db
    }

    /// 保留已下载的索引项，把旧版绝对 URL 键迁移成稳定的目录路径。
    private func migrateDirectoryKeys(_ db: Database) throws {
        var version = 0
        try db.run("PRAGMA user_version") { version = Int(sqlite3_column_int($0, 0)) }
        guard version == 0 else { return }
        var keys: [String] = []
        try db.run("SELECT url FROM folders") { if let key = Database.text($0, 0) { keys.append(key) } }
        try db.transaction {
            for old in keys {
                if let url = URL(string: old), let key = try? WebDAVPath.directoryKey(url) {
                    try db.run("INSERT OR IGNORE INTO folders(url, checked) VALUES (?, 0)", [key])
                    try db.run("""
                        INSERT OR IGNORE INTO entries
                        SELECT ?, url, title, folder, folded_title, folded_name FROM entries WHERE parent = ?
                        """, [key, old])
                }
                try db.run("DELETE FROM folders WHERE url = ?", [old])
            }
            try db.run("DROP INDEX IF EXISTS entries_url")
            try db.run("PRAGMA user_version = 1")
        }
    }

    private final class Database {
        let handle: OpaquePointer

        init(_ url: URL) throws {
            var handle: OpaquePointer?
            guard sqlite3_open(url.path, &handle) == SQLITE_OK, let handle else {
                sqlite3_close(handle)
                throw CocoaError(.fileReadUnknown)
            }
            self.handle = handle
        }

        deinit { sqlite3_close(handle) }

        func run(_ sql: String, _ parameters: [String?] = [], row: (OpaquePointer) -> Void = { _ in }) throws {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
                throw CocoaError(.fileReadUnknown)
            }
            defer { sqlite3_finalize(statement) }
            for (index, value) in parameters.enumerated() {
                let parameter = Int32(index + 1)
                // SQLite 必须复制 Swift 字符串的 C 缓冲区，绑定完成后才能安全执行语句。
                let status = if let value {
                    sqlite3_bind_text(statement, parameter, value, Int32(clamping: value.utf8.count),
                                      unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                } else { sqlite3_bind_null(statement, parameter) }
                guard status == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
            }
            var status = sqlite3_step(statement)
            while status == SQLITE_ROW {
                row(statement)
                status = sqlite3_step(statement)
            }
            guard status == SQLITE_DONE else { throw CocoaError(.fileWriteUnknown) }
        }

        func transaction(_ work: () throws -> Void) throws {
            try run("BEGIN IMMEDIATE")
            do {
                try work()
                try run("COMMIT")
            } catch {
                try? run("ROLLBACK")
                throw error
            }
        }

        static func text(_ row: OpaquePointer, _ column: Int32) -> String? {
            sqlite3_column_text(row, column).map { String(cString: $0) }
        }
    }
}
