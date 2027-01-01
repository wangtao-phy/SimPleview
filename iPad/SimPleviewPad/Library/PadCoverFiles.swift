import UIKit

/// 压缩和协调封面在独立队列完成。慢速文件提供器不会挡住阅读记录的写入。
actor PadCoverFiles {
    static let shared = PadCoverFiles()
    static let maxFileBytes = 1024 * 1024
    private static let maxCoverCount = 100
    private static let maxCacheBytes = 12 * 1024 * 1024
    // 沿用旧版 WebDAV 的本机缓存位置。
    static let localCovers = URL.cachesDirectory.appending(path: "WebDAVCovers", directoryHint: .isDirectory)
    private var access: PadArchiveFiles.Access?
    private var trimTask: Task<Void, Never>?

    func trimExpiredCovers() {
        trimTask?.cancel()
        trimTask = nil
        Self.trimCovers(in: Self.localCovers)
        if let access { Self.trimCovers(in: Self.archiveCovers(access), coordinated: true) }
    }

    func markOpened(_ name: String) {
        let now = Date.now
        let local = Self.localCovers.appending(path: name, directoryHint: .notDirectory)
        Self.refreshDate(of: local, to: now)
        if let access {
            let file = Self.archiveCovers(access).appending(path: name, directoryHint: .notDirectory)
            Self.refreshDate(of: file, to: now, coordinated: true)
        }
    }

    func detach(_ id: UUID) {
        guard access?.id == id else { return }
        access = nil
    }

    func saveCover(_ image: CGImage, named name: String) {
        guard let data = UIImage(cgImage: image).pngData(), data.count <= Self.maxFileBytes else { return }
        defer { scheduleTrim() }
        do {
            try FileManager.default.createDirectory(at: Self.localCovers, withIntermediateDirectories: true)
            try data.write(to: Self.localCovers.appending(path: name, directoryHint: .notDirectory), options: .atomic)
        } catch { /* 封面可重建。写入失败时仍可使用内存中的图。 */ }
        guard let access else { return }
        let directory = Self.archiveCovers(access)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        Self.writeCover(data, to: directory.appending(path: name, directoryHint: .notDirectory))
    }

    private func scheduleTrim() {
        // 第一张封面写完后安排一次清理。后续写入沿用同一任务，连续加载也不会一直推迟清理。
        guard trimTask == nil else { return }
        trimTask = Task(priority: .utility) { [weak self] in
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            await self?.trimExpiredCovers()
        }
    }

    func restore(from access: PadArchiveFiles.Access) async {
        self.access = access
        let id = access.id
        let directory = Self.archiveCovers(access)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: Self.localCovers, withIntermediateDirectories: true)
        // 直接使用清理后留下的文件清单。两份清单都在复制前取得，过期封面不会回流。
        let local = Self.trimCovers(in: Self.localCovers)
        let archived = Self.trimCovers(in: directory, coordinated: true)
        for (source, target, destination) in [(archived, local, Self.localCovers), (local, archived, directory)] {
            let existing = Set(target.map { $0.url.lastPathComponent })
            for cover in source where !existing.contains(cover.url.lastPathComponent) {
                guard self.access?.id == id else { return }
                let output = destination.appending(path: cover.url.lastPathComponent, directoryHint: .notDirectory)
                var error: NSError?
                var data: Data?
                NSFileCoordinator().coordinate(readingItemAt: cover.url, options: [], error: &error) { input in
                    data = try? Data(contentsOf: input)
                }
                if let data, data.count <= Self.maxFileBytes, !FileManager.default.fileExists(atPath: output.path) {
                    Self.writeCover(data, to: output, date: cover.date)
                }
                await Task.yield()
            }
        }
        guard self.access?.id == id else { return }
        Self.trimCovers(in: Self.localCovers)
        Self.trimCovers(in: directory, coordinated: true)
    }

    private static func archiveCovers(_ access: PadArchiveFiles.Access) -> URL {
        access.directory.appending(path: "SimPleviewCoverCache", directoryHint: .isDirectory)
    }

    private static func writeCover(_ data: Data, to file: URL, date: Date? = nil) {
        var error: NSError?
        NSFileCoordinator().coordinate(writingItemAt: file, options: .forReplacing, error: &error) { target in
            do {
                try data.write(to: target, options: .atomic)
                if let date { try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: target.path) }
            } catch { /* 缓存副本可重建。 */ }
        }
    }

    private static func refreshDate(of file: URL, to now: Date, coordinated: Bool = false) {
        guard let values = try? file.resourceValues(forKeys: [.contentModificationDateKey]),
              let modified = values.contentModificationDate, now.timeIntervalSince(modified) >= PadHistoryRetention.day else { return }
        if coordinated {
            var error: NSError?
            NSFileCoordinator().coordinate(writingItemAt: file, options: [], error: &error) { target in
                try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: target.path)
            }
        } else {
            try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: file.path)
        }
    }

    private typealias CoverFile = (url: URL, date: Date, size: Int)

    private static func coverFiles(in directory: URL) -> [CoverFile] {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: directory,
                     includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles)) ?? []
        return files.compactMap { url -> CoverFile? in
            let name = url.deletingPathExtension().lastPathComponent
            // 共享目录可能有用户自己的文件，只处理应用生成的散列文件名，不沿符号链接清理。
            guard url.pathExtension == "png", name.utf8.count == 64, name.allSatisfy(\.isHexDigit),
                  let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true,
                  values.isSymbolicLink != true, let date = values.contentModificationDate,
                  let size = values.fileSize else { return nil }
            return (url, date, size)
        }.sorted { $0.date > $1.date }
    }

    @discardableResult private static func trimCovers(in directory: URL, coordinated: Bool = false) -> [CoverFile] {
        var retained: [CoverFile] = []
        var bytes = 0
        let cutoff = PadHistoryRetention.cutoff(at: .now)
        for cover in coverFiles(in: directory) {
            if cover.date >= cutoff, cover.size <= maxFileBytes,
               retained.count < maxCoverCount, bytes + cover.size <= maxCacheBytes {
                retained.append(cover)
                bytes += cover.size
                continue
            }
            if coordinated {
                var error: NSError?
                NSFileCoordinator().coordinate(writingItemAt: cover.url, options: .forDeleting, error: &error) { file in
                    try? FileManager.default.removeItem(at: file)
                }
            } else {
                try? FileManager.default.removeItem(at: cover.url)
            }
        }
        return retained
    }
}
