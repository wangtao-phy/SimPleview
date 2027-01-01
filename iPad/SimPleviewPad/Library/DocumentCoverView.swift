import SwiftUI
import PDFKit
import CryptoKit
import ImageIO

/// 串行生成第一页封面并缓存解码后的位图，避免反复切换标签时在主线程解码。
actor DocumentCoverCache {
    static let shared = DocumentCoverCache()
    private static let byteLimit = 12 * 1024 * 1024
    private static let coverLimit = 100
    private let cache = NSCache<NSString, CGImage>()
    private let retryAfter = NSCache<NSString, NSDate>()
    private let remoteDirectory = URL.cachesDirectory.appendingPathComponent("WebDAVCovers", isDirectory: true)
    private var backfill: (id: UUID, task: Task<CGImage?, Never>)?

    init() {
        cache.totalCostLimit = Self.byteLimit
        cache.countLimit = 60
        retryAfter.countLimit = Self.coverLimit
    }

    func cover(_ url: URL) -> CGImage? {
        guard !Task.isCancelled else { return nil }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        var result: CGImage?, error: NSError?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &error) { target in
            guard !Task.isCancelled else { return }
            let values = try? target.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            let key = "\(url.absoluteString)|\(values?.contentModificationDate?.timeIntervalSince1970 ?? 0)|\(values?.fileSize ?? 0)" as NSString
            if let cached = cache.object(forKey: key) { result = cached; return }
            result = autoreleasepool { Self.render(PDFDocument(url: target)) }
            if let result, !Task.isCancelled { cacheImage(result, for: key) }
        }
        return Task.isCancelled ? nil : result
    }

    func cover(_ entry: RecentWebDAVPDF) async -> CGImage? {
        let key = Self.remoteKey(entry.url, connection: entry.connectionID)
        if let data = cachedCover(key) { return data }
        let previous = backfill?.task
        let id = UUID()
        let task = Task(priority: .utility) { () -> CGImage? in
            // 旧记录逐个补齐。滚出屏幕的记录取消请求，不与打开正文抢带宽。
            _ = await previous?.value
            guard !Task.isCancelled else { return nil }
            if let data = cachedCover(key) { return data }
            if let retry = retryAfter.object(forKey: key as NSString), (retry as Date) > .now { return nil }
            guard let configuration = try? WebDAVKeychain.load(), configuration.indexID == entry.connectionID else { return nil }
            do {
                let pdf = try await WebDAVClient(configuration: configuration).readForCover(entry.url)
                try Task.checkCancellation()
                if let data = cachedCover(key) { return data }
                if let data = store(pdf, key: key) { return data }
            } catch WebDAVFailure.size {
                retryAfter.setObject(Date.distantFuture as NSDate, forKey: key as NSString)
                return nil
            } catch {
                guard !Task.isCancelled else { return nil }
            }
            retryAfter.setObject(Date.now.addingTimeInterval(60) as NSDate, forKey: key as NSString)
            return nil
        }
        backfill = (id, task)
        defer { if backfill?.id == id { backfill = nil } }
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    func store(_ pdf: Data, for document: WebDAVDocument) {
        guard let connection = document.client.configuration.indexID else { return }
        _ = store(pdf, key: Self.remoteKey(document.url, connection: connection))
    }

    private func cachedCover(_ key: String) -> CGImage? {
        if let cached = cache.object(forKey: key as NSString) { return cached }
        let file = remoteDirectory.appendingPathComponent(key + ".png")
        guard let data = try? Data(contentsOf: file),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0,
                [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else { return nil }
        cacheImage(image, for: key as NSString)
        return image
    }

    private func cacheImage(_ image: CGImage, for key: NSString) {
        cache.setObject(image, forKey: key, cost: image.bytesPerRow * image.height)
    }

    private func store(_ pdf: Data, key: String) -> CGImage? {
        guard let image = autoreleasepool(invoking: { Self.render(PDFDocument(data: pdf)) }) else { return nil }
        cacheImage(image, for: key as NSString)
        retryAfter.removeObject(forKey: key as NSString)
        guard let data = UIImage(cgImage: image).pngData() else { return image }
        do {
            try FileManager.default.createDirectory(at: remoteDirectory, withIntermediateDirectories: true)
            try data.write(to: remoteDirectory.appendingPathComponent(key + ".png"), options: .atomic)
            trimRemoteCovers()
        } catch { /* 封面可重建，写入失败时仍能显示内存中的图像。 */ }
        return image
    }

    private func trimRemoteCovers() {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: remoteDirectory,
                     includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles)) ?? []
        let covers = files.compactMap { url -> (file: URL, modified: Date, size: Int)? in
            guard url.pathExtension == "png", let values = try? url.resourceValues(forKeys: keys),
                  let modified = values.contentModificationDate, let size = values.fileSize else { return nil }
            return (url, modified, size)
        }.sorted { $0.modified > $1.modified }
        var bytes = 0
        for (index, cover) in covers.enumerated() {
            bytes += cover.size
            if index >= Self.coverLimit || bytes > Self.byteLimit { try? FileManager.default.removeItem(at: cover.file) }
        }
    }

    private static func remoteKey(_ url: URL, connection: UUID) -> String {
        let path = (try? WebDAVPath.directoryKey(url)) ?? url.absoluteString
        let digest = SHA256.hash(data: Data("\(connection.uuidString)\n\(path)".utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func render(_ document: PDFDocument?) -> CGImage? {
        guard let document, !document.isLocked, document.pageCount > 0, let page = document.page(at: 0),
              let reference = page.pageRef else { return nil }
        defer { withExtendedLifetime(document) {} }
        // 小型 CPU 位图不创建 PDFView 或手写画布。
        let box = page.bounds(for: .cropBox)
        guard box.width.isFinite, box.height.isFinite, box.width > 0, box.height > 0 else { return nil }
        let size = page.rotation % 180 == 0 ? box.size : CGSize(width: box.height, height: box.width)
        let scale = min(280 / size.width, 380 / size.height)
        guard scale.isFinite else { return nil }
        let width = max(1, Int((size.width * scale).rounded(.up)))
        let height = max(1, Int((size.height * scale).rounded(.up)))
        guard let context = CGContext(data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        PreviewPageDrawing.draw(page, reference: reference, crop: box, in: context)
        return context.makeImage()
    }
}

struct DocumentCoverView: View {
    let url: URL?
    let title: String
    var folder = false
    var revision = 0
    var detail: String?
    var webDAV: RecentWebDAVPDF?
    @State private var image: CGImage?

    private struct Request: Equatable {
        let url: URL?
        let webDAV: RecentWebDAVPDF?
        let revision: Int
    }
    var body: some View {
        VStack(spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: 8).fill(Color(uiColor: .secondarySystemBackground))
                if let image {
                    Image(decorative: image, scale: 1).resizable().scaledToFit().padding(6)
                } else {
                    Image(systemName: folder ? "folder.fill" : "doc.richtext")
                        .font(.system(size: 42)).foregroundStyle(.secondary)
                }
            }
            .frame(height: 190)
            Text(title).font(.subheadline).lineLimit(2).frame(height: 40, alignment: .top)
                .frame(maxWidth: .infinity)
            if let detail { Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
        }
        .contentShape(Rectangle())
        .task(id: Request(url: url, webDAV: webDAV, revision: revision), priority: .utility) {
            guard !folder else { return }
            let cover: CGImage?
            if let webDAV { cover = await DocumentCoverCache.shared.cover(webDAV) }
            else if let url { cover = await DocumentCoverCache.shared.cover(url) }
            else { cover = nil }
            guard !Task.isCancelled else { return }
            image = cover
        }
        // 网格离屏即释放视图自己的引用，已解码封面仍可从有上限的缓存恢复。
        .onDisappear { image = nil }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(detail ?? "")
    }
}
