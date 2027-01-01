import UIKit

/// 压缩和协调封面在独立队列完成。慢速文件提供器不会挡住阅读记录的写入。
actor PadCoverFiles {
    static let shared = PadCoverFiles()
    // 沿用旧版 WebDAV 的本机缓存位置。
    static let localCovers = URL.cachesDirectory.appending(path: "WebDAVCovers", directoryHint: .isDirectory)
    private var access: PadArchiveFiles.Access?
    private var trimTask: Task<Void, Never>?

    func detach(_ id: UUID) {
        guard access?.id == id else { return }
        trimTask?.cancel()
        access = nil
    }

    func saveCover(_ image: CGImage, named name: String) {
        guard let data = UIImage(cgImage: image).pngData(), data.count <= 1024 * 1024 else { return }
        do {
            try FileManager.default.createDirectory(at: Self.localCovers, withIntermediateDirectories: true)
            try data.write(to: Self.localCovers.appending(path: name, directoryHint: .notDirectory), options: .atomic)
            Self.trimCovers(in: Self.localCovers)
        } catch { /* 封面可重建。写入失败时仍可使用内存中的图。 */ }
        guard let access else { return }
        let directory = access.directory.appending(path: "SimPleviewCoverCache", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        Self.writeCover(data, to: directory.appending(path: name, directoryHint: .notDirectory))
        trimTask?.cancel()
        let id = access.id
        trimTask = Task(priority: .utility) {
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            guard self.access?.id == id else { return }
            Self.trimCovers(in: directory, coordinated: true)
        }
    }

    func restore(from access: PadArchiveFiles.Access) async {
        self.access = access
        let id = access.id
        let directory = access.directory.appending(path: "SimPleviewCoverCache", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: Self.localCovers, withIntermediateDirectories: true)
        for (source, target) in [(directory, Self.localCovers), (Self.localCovers, directory)] {
            let existing = Set(Self.coverFiles(in: target).map { $0.url.lastPathComponent })
            for cover in Self.coverFiles(in: source) where !existing.contains(cover.url.lastPathComponent) {
                guard self.access?.id == id else { return }
                let output = target.appending(path: cover.url.lastPathComponent, directoryHint: .notDirectory)
                var error: NSError?
                var data: Data?
                NSFileCoordinator().coordinate(readingItemAt: cover.url, options: [], error: &error) { input in
                    data = try? Data(contentsOf: input)
                }
                if let data, data.count <= 1024 * 1024, !FileManager.default.fileExists(atPath: output.path) {
                    Self.writeCover(data, to: output)
                }
                await Task.yield()
            }
        }
        guard self.access?.id == id else { return }
        Self.trimCovers(in: Self.localCovers)
        Self.trimCovers(in: directory, coordinated: true)
    }

    private static func writeCover(_ data: Data, to file: URL) {
        var error: NSError?
        NSFileCoordinator().coordinate(writingItemAt: file, options: .forReplacing, error: &error) { target in
            try? data.write(to: target, options: .atomic)
        }
    }

    private static func coverFiles(in directory: URL) -> [(url: URL, date: Date, size: Int)] {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: directory,
                     includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles)) ?? []
        return files.compactMap { url -> (URL, Date, Int)? in
            guard url.pathExtension == "png", url.deletingPathExtension().lastPathComponent.utf8.count == 64,
                  let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true,
                  let date = values.contentModificationDate, let size = values.fileSize,
                  size <= 1024 * 1024 else { return nil }
            return (url, date, size)
        }.sorted { $0.date > $1.date }
    }

    private static func trimCovers(in directory: URL, coordinated: Bool = false) {
        var bytes = 0
        for (index, cover) in coverFiles(in: directory).enumerated() {
            bytes += cover.size
            guard index >= 100 || bytes > 12 * 1024 * 1024 else { continue }
            if coordinated {
                var error: NSError?
                NSFileCoordinator().coordinate(writingItemAt: cover.url, options: .forDeleting, error: &error) { file in
                    try? FileManager.default.removeItem(at: file)
                }
            } else {
                try? FileManager.default.removeItem(at: cover.url)
            }
        }
    }
}
