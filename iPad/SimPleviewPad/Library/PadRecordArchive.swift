import Foundation
import Combine

enum PadHistoryRetention {
    static let day: TimeInterval = 24 * 60 * 60

    static func cutoff(at now: Date) -> Date { now.addingTimeInterval(-30 * day) }
}

/// 地点授权保存在本机。记录保留本机副本，选中的目录负责跨重装保存。
@MainActor final class PadRecordArchive: ObservableObject {
    // 同一组键用于 UserDefaults 和归档文件。保留原始键名，以便重装后读取旧版归档。
    enum Field: String, CaseIterable {
        case positions = "padReadingPositions"
        case recentFiles = "padRecentPDFs"
        case recentWebDAV = "padRecentWebDAVPDFs"
        case imported = "padImportedPDFBookmarks"
        case notebookDirectory = "padLibraryBookmark"
    }

    static let shared = PadRecordArchive()
    @Published private(set) var location: String?
    @Published private(set) var working = false
    @Published private(set) var restoreRevision = 0
    @Published private(set) var failure: String?

    private static let bookmarkKey = "padArchiveDirectory"
    private static let stampsKey = "padArchiveRecordDates"
    private let defaults = UserDefaults.standard
    private var writeTask: Task<Void, Never>?
    private var opened = false
    private var directoryID: UUID?
    private var lastMaintenance: ContinuousClock.Instant?

    func restoreLocation() async {
        guard !opened else { return }
        opened = true
        maintainHistory()
        guard let bookmark = defaults.data(forKey: Self.bookmarkKey) else { return }
        working = true
        defer { working = false }
        do {
            let selection = try await PadArchiveFiles.shared.restore(bookmark, records: snapshot())
            activate(selection)
        } catch {
            failure = "无法读取记录目录。可重新选择同一个文件夹。\n\(error.localizedDescription)"
        }
    }

    func chooseLocation(_ url: URL) async {
        guard !working else { return }
        working = true
        writeTask?.cancel()
        defer { working = false }
        do {
            let selection = try await PadArchiveFiles.shared.select(url, records: snapshot())
            activate(selection)
        } catch {
            failure = "无法使用所选文件夹，当前记录仍保存在本机。\n\(error.localizedDescription)"
            scheduleWrite()
        }
    }

    func useLocalStorage() async {
        guard !working else { return }
        working = true
        defer { working = false }
        writeTask?.cancel()
        await PadArchiveFiles.shared.detach()
        defaults.removeObject(forKey: Self.bookmarkKey)
        directoryID = nil
        location = nil
        failure = nil
    }

    func changed(_ field: Field) {
        var dates = stampDates()
        dates[field.rawValue] = Date.now.timeIntervalSince1970
        defaults.set(dates, forKey: Self.stampsKey)
        scheduleWrite()
    }

    func maintainHistory() {
        let now = ContinuousClock.now
        if let lastMaintenance, lastMaintenance.duration(to: now) < .seconds(PadHistoryRetention.day) { return }
        lastMaintenance = now
        var records = snapshot()
        if (try? records.pruneHistory(at: .now)) == true {
            apply(records)
            scheduleWrite()
        }
        Task(priority: .utility) { await PadCoverFiles.shared.trimExpiredCovers() }
    }

    func flush() async {
        guard let directoryID, !working else { return }
        do {
            let records = try await PadArchiveFiles.shared.save(snapshot(), in: directoryID)
            // 文件协调期间用户可能已切换目录。上一目录的结果不能回写本机当前记录。
            guard !working, self.directoryID == directoryID else { return }
            apply(records)
            if failure != nil { failure = nil }
        } catch {
            if !(error is CancellationError), self.directoryID == directoryID {
                failure = "记录已保存在本机，写入所选文件夹失败。\n\(error.localizedDescription)"
            }
        }
    }

    private func scheduleWrite() {
        guard location != nil else { return }
        writeTask?.cancel()
        writeTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            await self?.flush()
        }
    }

    private func activate(_ selection: PadArchiveFiles.Selection) {
        defaults.set(selection.bookmark, forKey: Self.bookmarkKey)
        directoryID = selection.id
        location = selection.path
        failure = nil
        apply(selection.records)
        let id = selection.id
        Task(priority: .utility) { await PadArchiveFiles.shared.restoreCovers(in: id) }
        // 选目录时已写入这份归档。只在等待文件协调期间有新的本机编辑时，再排队写入。
        if stampDates().contains(where: { key, time in time > (selection.records.fields[key]?.updated ?? 0) }) {
            scheduleWrite()
        }
    }

    private func stampDates() -> [String: TimeInterval] {
        defaults.dictionary(forKey: Self.stampsKey) as? [String: TimeInterval] ?? [:]
    }

    private func snapshot() -> PadArchiveFiles.Records {
        let dates = stampDates()
        var records = PadArchiveFiles.Records()
        for field in Field.allCases {
            if let value = storedData(for: field) {
                records.fields[field.rawValue] = .init(data: value, updated: dates[field.rawValue] ?? 0)
            }
        }
        return records
    }

    private func storedData(for field: Field) -> Data? {
        if field == .imported {
            guard let bookmarks = defaults.array(forKey: field.rawValue) as? [Data] else { return nil }
            return try? PropertyListEncoder().encode(bookmarks)
        }
        return defaults.data(forKey: field.rawValue)
    }

    private func apply(_ records: PadArchiveFiles.Records) {
        let currentDates = stampDates()
        var dates = currentDates
        var restored: Set<Field> = []
        for field in Field.allCases {
            let key = field.rawValue
            guard let incoming = records.fields[key] else { continue }
            let current = storedData(for: field)
            // 只有本机没有对应数据，或归档版本不早于本机时，才允许恢复该项。
            guard current == nil || incoming.updated >= (currentDates[key] ?? 0) else { continue }
            if incoming.data != current {
                if field == .imported {
                    guard let bookmarks = try? PropertyListDecoder().decode([Data].self, from: incoming.data) else { continue }
                    defaults.set(bookmarks, forKey: key)
                } else {
                    defaults.set(incoming.data, forKey: key)
                }
                restored.insert(field)
            }
            dates[key] = incoming.updated
        }
        if dates != currentDates { defaults.set(dates, forKey: Self.stampsKey) }
        if restored.remove(.positions) != nil { ReadingPositions.reload() }
        if !restored.isEmpty { restoreRevision += 1 }
    }
}

/// 文件提供器可能等待下载或协调。记录文件与封面缓存都在后台访问。
actor PadArchiveFiles {
    struct Records: Codable, Sendable {
        struct Entry: Codable, Equatable, Sendable {
            let data: Data
            let updated: TimeInterval
        }
        var fields: [String: Entry] = [:]

        @discardableResult mutating func pruneHistory(at now: Date) throws -> Bool {
            let files = try prune(.recentFiles) { RecentPDFStore.retainedFiles($0, at: now) }
            let webDAV = try prune(.recentWebDAV) { RecentPDFStore.retainedWebDAV($0, at: now) }
            let positions = try prune(.positions) { ReadingPositions.retained($0, at: now) }
            return files || webDAV || positions
        }

        private mutating func prune<Value: Codable & Equatable>(
            _ field: PadRecordArchive.Field, retaining: (Value) -> Value
        ) throws -> Bool {
            let key = field.rawValue
            guard let entry = fields[key] else { return false }
            // 外层 plist 可读不代表每项记录都完整。解码失败时让归档保持原样，并保留本机镜像。
            let decoded = try JSONDecoder().decode(Value.self, from: entry.data)
            let retained = retaining(decoded)
            guard retained != decoded else { return false }
            let data = try JSONEncoder().encode(retained)
            // 过期清理不是一次新编辑，不能盖过归档中更新的整组记录。
            fields[key] = Entry(data: data, updated: entry.updated)
            return true
        }
    }

    struct Selection: Sendable {
        let id: UUID
        let bookmark: Data
        let path: String
        let records: Records
    }

    static let shared = PadArchiveFiles()

    final class Access: Sendable {
        let id = UUID()
        let root: URL
        let directory: URL
        let scoped: Bool

        init(_ root: URL) {
            self.root = root
            scoped = root.startAccessingSecurityScopedResource()
            switch root.lastPathComponent.lowercased() {
            case "documents", "文稿":
                directory = root.appending(path: "SimPleview", directoryHint: .isDirectory)
                    .appending(path: "iPad", directoryHint: .isDirectory)
            case "simpleview":
                directory = root.appending(path: "iPad", directoryHint: .isDirectory)
            default:
                directory = root
            }
        }

        deinit { if scoped { root.stopAccessingSecurityScopedResource() } }
    }

    private var access: Access?

    func restore(_ bookmark: Data, records: Records) throws -> Selection {
        var stale = false
        let url = try URL(resolvingBookmarkData: bookmark, options: [], bookmarkDataIsStale: &stale)
        return try configure(url, oldBookmark: stale ? nil : bookmark, records: records)
    }

    func select(_ url: URL, records: Records) throws -> Selection {
        try configure(url, oldBookmark: nil, records: records)
    }

    func detach() {
        let id = access?.id
        access = nil
        if let id { Task(priority: .utility) { await PadCoverFiles.shared.detach(id) } }
    }

    private func configure(_ url: URL, oldBookmark: Data?, records: Records) throws -> Selection {
        let access = Access(url)
        let bookmark = try oldBookmark ?? url.bookmarkData(options: .minimalBookmark)
        try FileManager.default.createDirectory(at: access.directory, withIntermediateDirectories: true)
        let merged = try Self.merge(records, in: access.directory)
        self.access = access
        let path = access.directory.pathComponents.suffix(3).joined(separator: "/")
        return Selection(id: access.id, bookmark: bookmark, path: path, records: merged)
    }

    func save(_ records: Records, in id: UUID) throws -> Records {
        try Task.checkCancellation()
        guard let access, access.id == id else { throw CancellationError() }
        return try Self.merge(records, in: access.directory)
    }

    func restoreCovers(in id: UUID) async {
        guard let access, access.id == id else { return }
        await PadCoverFiles.shared.restore(from: access)
    }

    private static func merge(_ local: Records, in directory: URL) throws -> Records {
        let file = directory.appending(path: "ReadingRecords.plist", directoryHint: .notDirectory)
        var coordinationError: NSError?
        var outcome: Result<Records, Error>?
        NSFileCoordinator().coordinate(writingItemAt: file, options: .forMerging, error: &coordinationError) { target in
            outcome = Result {
                let saved: Records
                do {
                    let data = try Data(contentsOf: target)
                    saved = try PropertyListDecoder().decode(Records.self, from: data)
                } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                    saved = Records()
                }
                var merged = saved
                for (key, entry) in local.fields where saved.fields[key].map({ entry.updated > $0.updated }) ?? true {
                    merged.fields[key] = entry
                }
                try merged.pruneHistory(at: .now)
                // 已有外部记录先完整读取。损坏或下载失败时会返回错误，保留原文件和本机记录。
                if merged.fields != saved.fields || !FileManager.default.fileExists(atPath: target.path) {
                    let encoder = PropertyListEncoder()
                    encoder.outputFormat = .binary
                    try encoder.encode(merged).write(to: target, options: .atomic)
                }
                return merged
            }
        }
        if let coordinationError { throw coordinationError }
        guard let outcome else { throw PadError.message("未能协调读写记录文件。") }
        return try outcome.get()
    }
}
