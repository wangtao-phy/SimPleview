import Foundation
import SQLite3

/// 每个连接持有一份可重建的目录索引。SQLite 读写在后台串行执行。
actor WebDAVIndex {
    private static let freshness: TimeInterval = 5 * 60
    private let file: URL
    private var database: Database?
    private var discarded = false
    private var entryRevision = 0

    struct Matches: Sendable {
        let result: WebDAVClient.SearchResults
        let revision: Int
        let fresh: Bool
    }

    private typealias Updates = AsyncThrowingStream<WebDAVClient.SearchUpdate, Error>
    private typealias ScanResult = Result<WebDAVClient.SearchResults, Error>
    private struct Refresh {
        let task: Task<Void, Never>
        var latest: WebDAVClient.SearchProgress?
        var listeners: [UUID: Updates.Continuation] = [:]
    }
    private var refreshes: [String: Refresh] = [:]
    private var incomplete: [String: (retryAfter: ContinuousClock.Instant, result: ScanResult)] = [:]
    private let reportRetryAfter = NSCache<NSString, NSDate>()
    private let clock = ContinuousClock()

    init(id: UUID, cacheDirectory: URL = .cachesDirectory) {
        reportRetryAfter.countLimit = 256
        file = cacheDirectory.appending(path: "WebDAV", directoryHint: .isDirectory)
            .appending(path: "\(id.uuidString).sqlite3", directoryHint: .notDirectory)
    }

    func discard() {
        discarded = true
        for refresh in refreshes.values {
            refresh.task.cancel()
            for listener in refresh.listeners.values { listener.finish(throwing: CancellationError()) }
        }
        refreshes.removeAll()
        incomplete.removeAll()
        reportRetryAfter.removeAllObjects()
        database = nil
        try? FileManager.default.removeItem(at: file)
    }

    /// 核对任务只跟目录有关。更换关键词时结束旧的订阅，继续使用同一轮核对。
    func refresh(using client: WebDAVClient, under directory: URL, force: Bool)
        throws -> AsyncThrowingStream<WebDAVClient.SearchUpdate, Error> {
        try Task.checkCancellation()
        guard !discarded else { throw CancellationError() }
        let key = try WebDAVPath.directoryKey(directory)
        let (updates, output) = Updates.makeStream(bufferingPolicy: .bufferingNewest(1))
        if refreshes[key] == nil {
            let now = clock.now
            incomplete = incomplete.filter { $0.value.retryAfter > now }
            if !force {
                if try isFresh(directory) {
                    Self.complete(output, with: .success(.init()))
                    return updates
                }
                if let last = incomplete[key] {
                    Self.complete(output, with: last.result)
                    return updates
                }
            }
            incomplete[key] = nil
            let task = Task(priority: .utility) {
                do {
                    let result = try await client.refreshIndex(under: directory, index: self, force: force) { update in
                        await self.report(update, at: key)
                    }
                    finishRefresh(key, with: .success(result))
                } catch {
                    finishRefresh(key, with: .failure(error))
                }
            }
            refreshes[key] = Refresh(task: task)
        }
        let id = UUID()
        refreshes[key]?.listeners[id] = output
        if let latest = refreshes[key]?.latest { output.yield(.progress(latest)) }
        output.onTermination = { [weak self] _ in
            Task { await self?.removeListener(id, from: key) }
        }
        return updates
    }

    private func removeListener(_ id: UUID, from key: String) {
        refreshes[key]?.listeners[id] = nil
    }

    private func report(_ progress: WebDAVClient.SearchProgress, at key: String) {
        refreshes[key]?.latest = progress
        guard let listeners = refreshes[key]?.listeners.values else { return }
        for listener in listeners { listener.yield(.progress(progress)) }
    }

    private func finishRefresh(_ key: String, with result: ScanResult) {
        guard let refresh = refreshes.removeValue(forKey: key) else { return }
        let incompleteScan: Bool
        switch result {
        case .success(let summary): incompleteScan = summary.unreadableFolders > 0
        case .failure(let error): incompleteScan = !(error is CancellationError)
        }
        // 断网时连续输入不重复发起网络请求；手动下拉或重试可以立即核对。
        if incompleteScan { incomplete[key] = (clock.now.advanced(by: .seconds(20)), result) }
        for listener in refresh.listeners.values { Self.complete(listener, with: result) }
    }

    private static func complete(_ output: Updates.Continuation, with result: ScanResult) {
        switch result {
        case .success(let info):
            output.yield(.finished(info))
            output.finish()
        case .failure(let error):
            output.finish(throwing: error)
        }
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
    func directory(_ url: URL, token: String?, force: Bool, foldersOnly: Bool = false) throws -> [WebDAVEntry]? {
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
        return try entries(in: key, db: db, foldersOnly: foldersOnly)
    }

    /// 仅用完整目录快照的令牌作为增量起点。
    func deltaToken(at directory: URL) throws -> String? {
        try Task.checkCancellation()
        let key = try WebDAVPath.directoryKey(directory)
        if let retry = reportRetryAfter.object(forKey: key as NSString), (retry as Date) > .now { return nil }
        return try syncToken(at: key, db: connection())
    }

    func deferDelta(at directory: URL) throws {
        try Task.checkCancellation()
        let key = try WebDAVPath.directoryKey(directory)
        // 只有服务端明确不支持 REPORT 时才暂缓，普通的令牌失效仍可在下次重新尝试。
        reportRetryAfter.setObject(Date.now.addingTimeInterval(3600) as NSDate, forKey: key as NSString)
    }

    func recordDelta(_ delta: WebDAVClient.DirectoryDelta, at directory: URL, after token: String) throws -> [WebDAVEntry]? {
        try Task.checkCancellation()
        let db = try connection()
        let key = try WebDAVPath.directoryKey(directory)
        // 浏览目录可能已经取得较新的快照，不能用旧令牌的更新覆盖它。
        guard try syncToken(at: key, db: db) == token else { return nil }
        if delta.changes.isEmpty {
            // 目录未变时只滚动令牌和核对时间，不读取其中的 PDF 行。
            try db.run("UPDATE folders SET checked = ?, token = ? WHERE url = ?", [Self.now, delta.token, key])
            return try entries(in: key, db: db, foldersOnly: true)
        }

        let old = try entries(in: key, db: db)
        var updated: [String: WebDAVEntry] = [:]
        for entry in old { updated[try WebDAVPath.directoryKey(entry.url)] = entry }
        for change in delta.changes { updated[change.key] = change.entry }
        let listing = WebDAVClient.DirectoryListing(entries: Array(updated.values), hasUnavailableChildren: false,
                                                     syncToken: delta.token)
        try record(listing, replacing: old, at: key, db: db)
        return listing.entries.filter(\.isDirectory)
    }

    private func syncToken(at key: String, db: Database) throws -> String? {
        var token: String?
        try db.run("SELECT token FROM folders WHERE url = ? AND checked > 0", [key]) {
            token = Database.text($0, 0)
        }
        return token
    }

    func search(_ text: String, under directory: URL, after knownRevision: Int? = nil) throws -> Matches? {
        try Task.checkCancellation()
        // 核对未改变目录内容时，直接复用界面手里的匹配结果，无需重复扫描 SQLite。
        guard knownRevision != entryRevision else { return nil }
        let terms = Self.fold(text).split(whereSeparator: \.isWhitespace).map(String.init)
        guard !terms.isEmpty else { return Matches(result: .init(), revision: entryRevision, fresh: false) }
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
        let fresh = if knownRevision == nil { try isFresh(directory) } else { false }
        return Matches(result: result, revision: entryRevision, fresh: fresh)
    }

    /// 已读取的条目立即入库。只有完整的目录响应才能确认哪些条目已删除。
    func record(_ listing: WebDAVClient.DirectoryListing, at directory: URL) throws {
        try Task.checkCancellation()
        let db = try connection()
        let key = try WebDAVPath.directoryKey(directory)
        try record(listing, replacing: entries(in: key, db: db), at: key, db: db)
    }

    private func record(_ listing: WebDAVClient.DirectoryListing, replacing old: [WebDAVEntry],
                        at key: String, db: Database) throws {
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
                // 同一地址从文件夹变成 PDF 时，也要清掉原文件夹下的缓存。
                if !entry.isDirectory, previous[entry.url.absoluteString]?.isDirectory == true {
                    let child = try WebDAVPath.directoryKey(entry.url)
                    if !children.contains(child) { try removeTree(child, db: db) }
                }
                try db.run("""
                    INSERT INTO entries VALUES (?, ?, ?, ?, ?, ?)
                    ON CONFLICT(parent, url) DO UPDATE SET title = excluded.title, folder = excluded.folder,
                        folded_title = excluded.folded_title, folded_name = excluded.folded_name
                    """, [key, entry.url.absoluteString, entry.title, entry.isDirectory ? "1" : "0",
                          Self.fold(entry.title), Self.fold(entry.url.lastPathComponent)])
            }
        }
        if !removed.isEmpty || !addedOrChanged.isEmpty { entryRevision &+= 1 }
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
        entryRevision &+= 1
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

    private func entries(in key: String, db: Database, foldersOnly: Bool = false) throws -> [WebDAVEntry] {
        var entries: [WebDAVEntry] = []
        let sql = "SELECT url, title, folder FROM entries WHERE parent = ?" + (foldersOnly ? " AND folder = 1" : "")
        try db.run(sql, [key]) {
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
        // 目录遍历只查子目录，单独索引这些行，避免扫描同一文件夹内的 PDF。
        try db.run("CREATE INDEX IF NOT EXISTS folders_by_parent ON entries(parent) WHERE folder = 1")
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
