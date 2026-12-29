import Foundation
import PDFKit
import PencilKit
import ImageIO
import UniformTypeIdentifiers

struct PadFileVersion: Equatable, Sendable {
    let size: Int
    let modified: Date
    let identity: UInt64
    init(_ url: URL) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        size = (attributes[.size] as? NSNumber)?.intValue ?? -1
        modified = attributes[.modificationDate] as? Date ?? .distantPast
        identity = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
    }
}

/// 只在打开时移交一次，之后由阅读器独占 PDFDocument。
struct PadOpenedPDF {
    let document: PDFDocument
    let drawings: [PDFPage: PKDrawing]
    let paper: NotebookPaper?
}

struct PadSaveSnapshot: Sendable {
    let background: Data
    let drawings: [Int: PKDrawing]
}

/// 文档解析、外观流生成和磁盘写入都在串行执行器内完成。
/// 不接触主线程的 PDFDocument / PKCanvasView，避免保存阻塞书写或跨线程读写 PDFKit。
actor NotebookStorage {
    private let recoveryDirectory: URL?
    private let recoveryID = UUID().uuidString
    init(recoveryDirectory: URL? = nil) { self.recoveryDirectory = recoveryDirectory }
    /// 缩略图和翻页预览使用临时位图；PDF 中的笔迹仍按矢量保存。
    func pageImages(_ snapshot: PadSaveSnapshot, pages: [Int], maximumDimension: CGFloat) throws -> [Int: Data] {
        guard maximumDimension.isFinite, maximumDimension >= 1, maximumDimension <= 4096 else {
            throw PadError.message("页面图像尺寸无效。")
        }
        guard let document = PDFDocument(data: snapshot.background), pages.count <= 2 else { throw PadError.message("页面批次无效。") }
        var images: [Int: Data] = [:]
        for index in pages {
            try Task.checkCancellation()
            guard let page = document.page(at: index), let reference = page.pageRef else { throw PadError.message("无法读取页面。") }
            let bounds = page.bounds(for: .cropBox), rotated = page.rotation % 180 != 0
            // PDF 尺寸来自文件，不可直接转 Int；非有限数会触发 Swift 运行时陷阱。
            guard [bounds.minX, bounds.minY, bounds.width, bounds.height].allSatisfy(\.isFinite),
                  bounds.width > 0, bounds.height > 0 else { throw PadError.message("PDF 页面尺寸无效。") }
            let size = rotated ? CGSize(width: bounds.height,height: bounds.width) : bounds.size
            let scale = min(2,maximumDimension/max(size.width,size.height))
            let width = max(1,Int(size.width*scale)), height = max(1,Int(size.height*scale))
            guard let context = CGContext(data: nil, width: width,height: height,bitsPerComponent: 8,bytesPerRow: 0,space: CGColorSpaceCreateDeviceRGB(),bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw PadError.message("页面图像分配失败。") }
            context.setFillColor(CGColor(gray: 1,alpha: 1)); context.fill(CGRect(x:0,y:0,width:width,height:height))
            context.concatenate(reference.getDrawingTransform(.cropBox,rect:CGRect(x:0,y:0,width:width,height:height),rotate:0,preserveAspectRatio:true))
            page.draw(with: .cropBox, to: context)
            if let drawing = snapshot.drawings[index] { VectorInk.draw(try VectorInk.shapes(from:drawing), pageBounds:bounds,in:context) }
            guard let image = context.makeImage() else { throw PadError.message("页面渲染失败。") }
            let data = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(data,UTType.jpeg.identifier as CFString,1,nil) else { throw PadError.message("JPEG 编码失败。") }
            CGImageDestinationAddImage(destination,image,[kCGImageDestinationLossyCompressionQuality:0.82] as CFDictionary)
            guard CGImageDestinationFinalize(destination) else { throw PadError.message("JPEG 编码失败。") }
            images[index] = data as Data
        }
        return images
    }
    /// 解析文档和拆出可编辑笔迹时还没有 PDFView，整份文档只在后台访问。
    /// sending 将独占的文档移给主线程；存储 actor 不保留或继续访问它。
    func prepareForOpening(_ data: Data, editable: Bool) throws -> sending PadOpenedPDF {
        try Task.checkCancellation()
        guard let document = PDFDocument(data: data), !document.isLocked, document.pageCount > 0 else {
            throw PadError.message("PDF 无法打开、没有页面或需要先解除密码保护。")
        }
        var drawings: [PDFPage: PKDrawing] = [:]
        if editable {
            for index in 0..<document.pageCount {
                try Task.checkCancellation()
                try autoreleasepool {
                    guard let page = document.page(at: index) else { return }
                    // 只移除可无损恢复到原生画布的外观，保留其他 PDF 标注。
                    if let drawing = try VectorInk.takeEditableDrawing(from: page) {
                        drawings[page] = drawing
                    }
                }
            }
        }
        let keywords = document.documentAttributes?[PDFDocumentAttribute.keywordsAttribute] as? [String] ?? []
        let paper = NotebookPaper.allCases.first { keywords.contains($0.keyword) }
        return PadOpenedPDF(document: document, drawings: drawings, paper: paper)
    }

    func search(_ data: Data, text: String) throws -> [Int] {
        guard let document = PDFDocument(data: data) else { return [] }
        var result: [Int] = []
        for index in 0..<document.pageCount {
            try Task.checkCancellation()
            if document.page(at: index)?.string?.localizedStandardContains(text) == true { result.append(index) }
            if result.count >= 200 { break }
        }
        return result
    }
    func read(_ url: URL) throws -> (Data, PadFileVersion) {
        try Task.checkCancellation()
        var error: NSError?
        var result: Result<(Data, PadFileVersion), Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &error) { target in
            result = Result {
                try Task.checkCancellation()
                let data = try Data(contentsOf: target)
                guard !data.isEmpty else { throw PadError.message("PDF 文件为空，或尚未从云端下载完成。") }
                return (data, try PadFileVersion(target))
            }
        }
        if let error { throw error }
        guard let result else { throw PadError.message("无法获得文件读取权限。") }
        return try result.get()
    }

    func render(_ snapshot: PadSaveSnapshot, flattened: Bool = false) throws -> Data {
        guard let document = PDFDocument(data: snapshot.background), !document.isLocked else {
            throw PadError.message("PDF 无法读取或尚未解锁。")
        }
        if flattened { return try flattenedData(snapshot, document: document) }
        var expectedInk: [Int: [PDFAnnotation]] = [:]
        for (index, drawing) in snapshot.drawings where !drawing.strokes.isEmpty {
            guard let page = document.page(at: index) else { throw PadError.message("笔迹对应的页面不存在。") }
            let annotations = try VectorInk.annotations(drawing: drawing, bounds: page.bounds(for: .cropBox))
            expectedInk[index] = annotations
            for annotation in annotations { page.addAnnotation(annotation) }
        }
        guard let data = document.dataRepresentation(), let reopened = PDFDocument(data: data),
              reopened.pageCount == document.pageCount else { throw PadError.message("PDF 保存后校验失败。") }
        for (index, expected) in expectedInk {
            guard let page = reopened.page(at: index) else { throw PadError.message("笔迹对应的页面不存在。") }
            let byName = Dictionary(grouping: page.annotations, by: { $0.userName ?? "" })
            for source in expected {
                guard let name = source.userName, let matches = byName[name], matches.count == 1,
                      let restored = matches.first, VectorInk.matches(source, restored) else {
                    throw PadError.message("标准 PDF 笔迹校验失败，原文件未替换。")
                }
                // 读取可兼容外部编辑，写入必须逐项严格匹配；不能用恢复分支掩盖丢笔。
                for key in [VectorInk.idKey, VectorInk.drawingKey, VectorInk.groupKey, VectorInk.brushKey, VectorInk.transformKey] {
                    if let value = source.value(forAnnotationKey: key) as? String,
                       restored.value(forAnnotationKey: key) as? String != value {
                        throw PadError.message("笔迹编辑数据未完整保留，原文件未替换。")
                    }
                }
                if source.value(forAnnotationKey: VectorInk.drawingKey) != nil {
                    guard let native = try VectorInk.drawing(in: restored), !native.strokes.isEmpty else {
                        throw PadError.message("笔迹编辑数据无法重开，原文件未替换。")
                    }
                }
                if let index = source.value(forAnnotationKey: VectorInk.indexKey) as? NSNumber,
                   restored.value(forAnnotationKey: VectorInk.indexKey) as? NSNumber != index {
                    throw PadError.message("笔迹编辑索引未完整保留，原文件未替换。")
                }
            }
        }
        return data
    }

    /// 通用分享副本把笔迹直接写成页面绘图指令，绕开第三方阅读器的标注缓存。
    /// 原始页面仍通过 CoreGraphics 引用矢量内容，不先截图再生成 PDF。
    private func flattenedData(_ snapshot:PadSaveSnapshot, document:PDFDocument) throws -> Data {
        let data = NSMutableData()
        guard let consumer = CGDataConsumer(data:data), let context = CGContext(consumer:consumer,mediaBox:nil,nil) else {
            throw PadError.message("无法创建通用 PDF。")
        }
        for index in 0..<document.pageCount {
            try Task.checkCancellation()
            guard let page = document.page(at:index), let reference = page.pageRef else { throw PadError.message("无法读取页面。") }
            let bounds=page.bounds(for:.cropBox), sideways=page.rotation % 180 != 0
            var box=CGRect(origin:.zero,size:sideways ? CGSize(width:bounds.height,height:bounds.width) : bounds.size)
            let media=NSData(bytes:&box,length:MemoryLayout<CGRect>.size)
            context.beginPDFPage([kCGPDFContextMediaBox as String:media] as CFDictionary)
            context.saveGState()
            context.concatenate(reference.getDrawingTransform(.cropBox,rect:box,rotate:0,preserveAspectRatio:true))
            context.drawPDFPage(reference)
            for annotation in page.annotations where annotation.shouldDisplay { annotation.draw(with:.cropBox,in:context) }
            if let drawing=snapshot.drawings[index] { VectorInk.draw(try VectorInk.shapes(from:drawing),pageBounds:bounds,in:context) }
            context.restoreGState();context.endPDFPage()
        }
        context.closePDF()
        guard PDFDocument(data:data as Data)?.pageCount == document.pageCount else {throw PadError.message("通用 PDF 校验失败。")}
        return data as Data
    }

    func save(_ snapshot: PadSaveSnapshot, to url: URL, expected: PadFileVersion) throws -> PadFileVersion {
        let data = try render(snapshot)
        let recovery = try writeRecovery(data, for: url)
        var error: NSError?
        var result: Result<PadFileVersion, Error>?
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &error) { target in
            result = Result {
                // 在协调区内再次检查版本，避免两台设备或两个窗口相互静默覆盖。
                guard try PadFileVersion(target) == expected else {
                    throw PadError.message("文件已在其他窗口或设备修改。当前笔迹仍保留，请另存副本后再重新打开。")
                }
                // 单文件授权不等于父目录授权。只在协调区内向提供商给出的
                // target 原子写入，不预先在原目录创建另一个无授权的临时 PDF。
                try data.write(to: target, options: .atomic)
                return try PadFileVersion(target)
            }
        }
        if let error { throw error }
        guard let result else { throw PadError.message("无法获得文件写入权限。") }
        let version = try result.get()
        if let recovery { try? FileManager.default.removeItem(at:recovery) }
        return version
    }

    func save(_ snapshot: PadSaveSnapshot, to document: WebDAVDocument,
              matching version: WebDAVVersion) async throws -> WebDAVVersion {
        guard let recovery = try writeRecovery(render(snapshot), for: document.url) else {
            throw PadError.message("无法创建 WebDAV 恢复副本。")
        }
        let confirmed = try await document.client.put(recovery, at: document.url, expected: version)
        try? FileManager.default.removeItem(at: recovery)
        return confirmed
    }

    func keepRecovery(_ snapshot: PadSaveSnapshot, for url: URL) throws {
        guard try writeRecovery(render(snapshot), for: url) != nil else {
            throw PadError.message("无法创建恢复副本。")
        }
    }

    private func writeRecovery(_ data: Data, for url: URL) throws -> URL? {
        guard let recoveryDirectory else { return nil }
        try FileManager.default.createDirectory(at: recoveryDirectory, withIntermediateDirectories: true)
        let name = String(url.deletingPathExtension().lastPathComponent.prefix(80)) + "-" + recoveryID + ".pdf"
        let recovery = recoveryDirectory.appendingPathComponent(name)
        // 先保存可直接打开的副本。服务器拒绝写入或连接断开时，文件仍能恢复。
        try data.write(to: recovery, options: .atomic)
        return recovery
    }
}
