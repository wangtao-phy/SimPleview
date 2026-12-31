import Foundation
import ImageIO
import UniformTypeIdentifiers

/// 路径用于显示，书签保留用户通过系统面板授予的目录访问。默认目录无需书签。
nonisolated struct SignatureFolder: Codable, Equatable, Sendable {
    static let defaultURL = URL.documentsDirectory.appending(path: "SimPleview/signature", directoryHint: .isDirectory)
    let path: String
    var bookmark: Data?
    var securityScoped = false

    var displayURL: URL { URL(fileURLWithPath: path, isDirectory: true) }

    func withAccess<Result>(_ body: (URL) throws -> Result) throws -> Result {
        let directory: URL
        if let bookmark {
            var stale = false
            var options: URL.BookmarkResolutionOptions = [.withoutUI, .withoutMounting]
            if securityScoped { options.insert(.withSecurityScope) }
            directory = try URL(resolvingBookmarkData: bookmark, options: options, bookmarkDataIsStale: &stale)
        } else { directory = displayURL }
        let accessing = directory.startAccessingSecurityScopedResource()
        defer { if accessing { directory.stopAccessingSecurityScopedResource() } }
        return try body(directory)
    }
}

/// 在后台读取签名目录和图片。每次访问只在文件操作期间持有目录授权。
actor SignatureLibrary {
    static let shared = SignatureLibrary()

    enum ImportError: Error { case unsupportedImage }

    func authorize(_ directory: URL) throws -> SignatureFolder {
        let accessing = directory.startAccessingSecurityScopedResource()
        defer { if accessing { directory.stopAccessingSecurityScopedResource() } }
        _ = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        let path = directory.standardizedFileURL.path
        if let bookmark = try? directory.bookmarkData(options: .withSecurityScope) {
            return SignatureFolder(path: path, bookmark: bookmark, securityScoped: true)
        }
        // 无沙盒的构建也可使用系统文件选择器提供的隐式授权书签。
        return SignatureFolder(path: path, bookmark: try directory.bookmarkData())
    }

    func images(in folder: SignatureFolder) throws -> [String] {
        try folder.withAccess { directory in
            try prepare(directory, for: folder)
            let keys: Set<URLResourceKey> = [.isRegularFileKey, .creationDateKey]
            let files = try FileManager.default.contentsOfDirectory(at: directory,
                includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles)
            return try files.compactMap { url -> (name: String, created: Date)? in
                let values = try url.resourceValues(forKeys: keys)
                // 直接检查图片头，避免系统拿不到文件类型元数据时漏掉已有签名。
                guard values.isRegularFile == true, let image = CGImageSourceCreateWithURL(url as CFURL, nil),
                      Self.imageType(image) != nil else { return nil }
                return (url.lastPathComponent, values.creationDate ?? .distantPast)
            }.sorted { lhs, rhs in
                lhs.created == rhs.created ? lhs.name < rhs.name : lhs.created > rhs.created
            }.map(\.name)
        }
    }

    func thumbnail(_ name: String, in folder: SignatureFolder) throws -> CGImage? {
        try folder.withAccess { directory in
            let url = directory.appendingPathComponent(name)
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            return CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 256
            ] as CFDictionary)
        }
    }

    func imageData(_ name: String, in folder: SignatureFolder) throws -> Data {
        // 在授权结束前将图片完整读入，后续的签名矢量化不依赖文件权限。
        try folder.withAccess { try Data(contentsOf: $0.appendingPathComponent(name)) }
    }

    func importImage(from source: URL, into folder: SignatureFolder) throws {
        let accessing = source.startAccessingSecurityScopedResource()
        defer { if accessing { source.stopAccessingSecurityScopedResource() } }
        guard let image = CGImageSourceCreateWithURL(source as CFURL, nil),
              let type = Self.imageType(image) else { throw ImportError.unsupportedImage }
        let ext = UTType(type)?.preferredFilenameExtension ?? source.pathExtension
        let name = UUID().uuidString
        try folder.withAccess { directory in
            try prepare(directory, for: folder)
            let target = directory.appendingPathComponent(ext.isEmpty ? name : "\(name).\(ext)")
            try FileManager.default.copyItem(at: source, to: target)
        }
    }

    func remove(_ name: String, from folder: SignatureFolder) throws {
        try folder.withAccess { try FileManager.default.removeItem(at: $0.appendingPathComponent(name)) }
    }

    private func prepare(_ directory: URL, for folder: SignatureFolder) throws {
        guard folder.bookmark == nil else { return }
        // 只自动创建默认目录。所选目录失效时由用户重新选择，避免悄悄写入另一处。
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    private static func imageType(_ source: CGImageSource) -> String? {
        guard CGImageSourceGetCount(source) > 0, let type = CGImageSourceGetType(source),
              type as String != UTType.pdf.identifier else { return nil }
        return type as String
    }
}
