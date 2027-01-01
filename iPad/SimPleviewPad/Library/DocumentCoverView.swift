import SwiftUI
import PDFKit
import CryptoKit
import ImageIO
import Synchronization

/// 串行生成第一页封面并缓存解码后的位图，避免反复切换标签时在主线程解码。
actor DocumentCoverCache {
    static let shared = DocumentCoverCache()
    private static let byteLimit = 12 * 1024 * 1024
    private final class Cover: Sendable {
        let image: CGImage
        let version: PadFileVersion?

        init(_ image: CGImage, version: PadFileVersion? = nil) {
            self.image = image
            self.version = version
        }
    }

    // UI 首帧只读取内存。锁内不做文件访问、图像解码或 PDF 绘制。
    private let cache = Mutex({
        let cache = NSCache<NSString, Cover>()
        cache.totalCostLimit = byteLimit
        cache.countLimit = 60
        return cache
    }())
    private let retryAfter = NSCache<NSString, NSDate>()
    private var backfill: (id: UUID, task: Task<CGImage?, Never>)?

    init() {
        retryAfter.countLimit = 100
    }

    nonisolated func preview(_ url: URL?, webDAV: RecentWebDAVPDF?) -> CGImage? {
        if let webDAV { return memoryCover(Self.remoteKey(webDAV.url, connection: webDAV.connectionID))?.image }
        if let url { return memoryCover(url.absoluteString)?.image }
        return nil
    }

    func cover(_ url: URL) -> CGImage? {
        guard !Task.isCancelled else { return nil }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let key = url.absoluteString
        if let version = try? PadFileVersion(url) {
            if let cached = memoryCover(key), cached.version == version { return cached.image }
            if let image = diskCover(localDiskKey(url, version: version)) {
                cacheImage(image, for: key, version: version)
                return image
            }
        }
        var result: CGImage?, error: NSError?
        var version: PadFileVersion?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &error) { target in
            guard !Task.isCancelled else { return }
            version = try? PadFileVersion(target)
            result = autoreleasepool { Self.render(PDFDocument(url: target)) }
        }
        if let result {
            cacheImage(result, for: key, version: version)
            if let version { storeDiskCover(result, key: localDiskKey(url, version: version)) }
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
            guard let configuration = try? WebDAVKeychain.load(), entry.belongs(to: configuration) else { return nil }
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

    func markOpened(_ url: URL, version: PadFileVersion) async {
        await PadCoverFiles.shared.markOpened(Self.diskName(for: localDiskKey(url, version: version)))
    }

    private func cachedCover(_ key: String) -> CGImage? {
        if let cached = memoryCover(key) { return cached.image }
        guard let image = diskCover(key) else { return nil }
        cacheImage(image, for: key)
        return image
    }

    private func diskCover(_ key: String) -> CGImage? {
        let file = PadCoverFiles.localCovers.appending(path: Self.diskName(for: key), directoryHint: .notDirectory)
        guard let values = try? file.resourceValues(forKeys: [.fileSizeKey]),
              let size = values.fileSize, size <= PadCoverFiles.maxFileBytes,
              let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 380,
            kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary)
    }

    private nonisolated func memoryCover(_ key: String) -> Cover? {
        cache.withLock { $0.object(forKey: key as NSString) }
    }

    private func cacheImage(_ image: CGImage, for key: String, version: PadFileVersion? = nil) {
        cache.withLock {
            $0.setObject(Cover(image, version: version), forKey: key as NSString, cost: image.bytesPerRow * image.height)
        }
    }

    private func store(_ pdf: Data, key: String) -> CGImage? {
        guard let image = autoreleasepool(invoking: { Self.render(PDFDocument(data: pdf)) }) else { return nil }
        cacheImage(image, for: key)
        retryAfter.removeObject(forKey: key as NSString)
        storeDiskCover(image, key: key)
        return image
    }

    private func storeDiskCover(_ image: CGImage, key: String) {
        let name = Self.diskName(for: key)
        Task(priority: .utility) { await PadCoverFiles.shared.saveCover(image, named: name) }
    }

    private func localDiskKey(_ url: URL, version: PadFileVersion) -> String {
        "\(url.absoluteString)\n\(version.size)\n\(version.modified.timeIntervalSince1970)\n\(version.identity)"
    }

    private static func remoteKey(_ url: URL, connection: UUID) -> String {
        let path = (try? WebDAVPath.directoryKey(url)) ?? url.absoluteString
        return "\(connection.uuidString)\n\(path)"
    }

    private static func diskName(for key: String) -> String {
        let digest = SHA256.hash(data: Data(key.utf8))
        return digest.map { String(format: "%02x", $0) }.joined() + ".png"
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
        let covers = DocumentCoverCache.shared
        let visible = image ?? (folder ? nil : covers.preview(url, webDAV: webDAV))
        VStack(spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: 8).fill(Color(uiColor: .secondarySystemBackground))
                if let visible {
                    Image(decorative: visible, scale: 1).resizable().scaledToFit().padding(6)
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
            if let webDAV { cover = await covers.cover(webDAV) }
            else if let url { cover = await covers.cover(url) }
            else { cover = nil }
            guard !Task.isCancelled, let cover, cover !== visible else { return }
            image = cover
        }
        // 网格离屏即释放视图自己的引用，已解码封面仍可从有上限的缓存恢复。
        .onDisappear { image = nil }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(detail ?? "")
    }
}
