import Foundation
import Combine

/// 地点授权保存在本机。记录保留本机副本，选中的目录负责跨重装保存。
@MainActor final class PadRecordArchive: ObservableObject {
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

    func restoreLocation() async {
        guard !opened else { return }
        opened = true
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

    func flush() async {
        guard let directoryID, !working else { return }
        do {
            let records = try await PadArchiveFiles.shared.save(snapshot(), in: directoryID)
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
        // 选择器打开时仍可能有阅读进度尚未结算，用最新本机快照再核对一次。
        scheduleWrite()
    }

    private func stampDates() -> [String: TimeInterval] {
        defaults.dictionary(forKey: Self.stampsKey) as? [String: TimeInterval] ?? [:]
    }

    private func snapshot() -> PadArchiveFiles.Records {
        let dates = stampDates()
        var records = PadArchiveFiles.Records()
        for field in Field.allCases {
            let value: Data?
            if field == .imported {
                value = (defaults.array(forKey: field.rawValue) as? [Data]).flatMap { try? PropertyListEncoder().encode($0) }
            } else {
                value = defaults.data(forKey: field.rawValue)
            }
            if let value {
                records.fields[field.rawValue] = .init(data: value, updated: dates[field.rawValue] ?? 0)
            }
        }
        return records
    }

    private func apply(_ records: PadArchiveFiles.Records) {
        let current = snapshot().fields
        var dates = stampDates()
        var restored = false
        for field in Field.allCases {
            let key = field.rawValue
            guard let incoming = records.fields[key], incoming != current[key],
                  current[key].map({ incoming.updated >= $0.updated }) ?? true else { continue }
            if field == .imported {
                guard let bookmarks = try? PropertyListDecoder().decode([Data].self, from: incoming.data) else { continue }
                defaults.set(bookmarks, forKey: key)
            } else {
                defaults.set(incoming.data, forKey: key)
            }
            dates[key] = incoming.updated
            restored = true
        }
        if restored {
            defaults.set(dates, forKey: Self.stampsKey)
            ReadingPositions.reload()
            restoreRevision += 1
        }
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
