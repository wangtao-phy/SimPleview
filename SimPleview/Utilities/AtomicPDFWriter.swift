import Foundation
import PDFKit

/// 保存事务只在文档所有者（主执行器）中运行。先生成同目录临时文件并验证
/// 能重新打开，再协调替换原文件；写入失败不会先截断正在读取的原始 PDF。
/// PDFKit 可能重建字体/外观，因此复杂文档仍需做保存前后的渲染回归。
@MainActor
enum AtomicPDFWriter {
    /// 原地保存核对本窗口读取或上次保存的版本。比较在协调区内完成。
    nonisolated struct FileVersion: Equatable, Sendable {
        let modified: Date
        let size: UInt64
        let inode: UInt64

        init(url: URL) throws {
            let values = try FileManager.default.attributesOfItem(atPath: url.path)
            guard let modified = values[.modificationDate] as? Date,
                  let size = values[.size] as? NSNumber, let inode = values[.systemFileNumber] as? NSNumber else {
                throw CocoaError(.fileReadUnknown)
            }
            self.modified = modified; self.size = size.uint64Value; self.inode = inode.uint64Value
        }
    }

    nonisolated enum DestinationVersion: Equatable, Sendable {
        case file(FileVersion)
        case missing
    }

    nonisolated struct VersionConflict: LocalizedError {
        let current: DestinationVersion
        var errorDescription: String? { "磁盘上的文件已更改，本窗口中的修改仍保留。" }
    }

    @discardableResult
    static func write(_ document: PDFDocument, to destination: URL, expectedVersion: DestinationVersion? = nil) throws -> FileVersion {
        let temporary = destination.deletingLastPathComponent()
            .appendingPathComponent(".SimPleview-\(UUID().uuidString).pdf")
        let visibleCopy = destination.deletingLastPathComponent()
            .appendingPathComponent(".SimPleview-\(UUID().uuidString)-visible.pdf")
        defer {
            try? FileManager.default.removeItem(at: temporary)
            try? FileManager.default.removeItem(at: visibleCopy)
        }
        let formNames = PDFFormCatalog.generatedFieldNames(in: document)
        let repairForms = !formNames.isEmpty || PDFFormCatalog.containsGeneratedFields(in: document)
        guard document.write(to: temporary) else { throw validationError("无法写入临时 PDF") }
        // PDFKit 新建的 Widget 可能没有 AcroForm 根登记。只在验证前补齐本应用的
        // 标准字段，不能以页面上“看见了输入框”代替真正可互操作的表单。
        if repairForms { try PDFFormCatalog.attachGeneratedFields(in: temporary, fieldNames: formNames) }
        guard let verification = PDFDocument(url: temporary) else {
            throw validationError("无法写入或重新打开临时 PDF")
        }
        try validateAnnotations(from: document, in: verification)
        var candidate = temporary
        if StandardInk.restoreExportVisibility(in: verification) {
            // 在验证副本上恢复文件可见性，活动文档始终保持原生位图层关闭。
            // 使用第二个临时文件，不能覆写 verification 正在读取的文件。
            guard verification.write(to: visibleCopy) else { throw validationError("无法写入可见标注副本") }
            if repairForms { try PDFFormCatalog.attachGeneratedFields(in: visibleCopy, fieldNames: formNames) }
            guard let reopened = PDFDocument(url: visibleCopy) else { throw validationError("无法重新打开可见标注副本") }
            try validateAnnotations(from: document, in: reopened)
            candidate = visibleCopy
        }
        var coordinationError: NSError?
        var writeError: Error?
        var writtenVersion: FileVersion?
        NSFileCoordinator().coordinate(writingItemAt: destination, options: .forReplacing,
                                        error: &coordinationError) { target in
            do {
                let exists = FileManager.default.fileExists(atPath: target.path)
                if let expectedVersion {
                    let current: DestinationVersion = exists ? .file(try FileVersion(url: target)) : .missing
                    guard current == expectedVersion else { throw VersionConflict(current: current) }
                }
                if exists {
                    _ = try FileManager.default.replaceItemAt(target, withItemAt: candidate)
                } else {
                    try FileManager.default.moveItem(at: candidate, to: target)
                }
                // 必须仍在协调区内取版本，不能把其他进程稍后写入的文件当成自己的保存结果。
                writtenVersion = try FileVersion(url: target)
            } catch { writeError = error }
        }
        if let coordinationError { throw coordinationError }
        if let writeError { throw writeError }
        guard let writtenVersion else { throw CocoaError(.fileWriteUnknown) }
        return writtenVersion
    }

    /// 验证的不只是页数。标注数量/类型及本应用的分块矢量数据必须经过
    /// 写入、重新解析后仍完整，才允许替换原文件；不栅格化页面，不嵌入截图。
    private static func validateAnnotations(from source: PDFDocument, in saved: PDFDocument) throws {
        guard source.pageCount == saved.pageCount else { throw validationError("页数发生变化") }
        for index in 0..<source.pageCount {
            guard let original = source.page(at: index), let copy = saved.page(at: index) else { throw validationError("无法读取页面") }
            let before = original.annotations, after = copy.annotations
            guard before.map({ $0.type ?? "" }).sorted() == after.map({ $0.type ?? "" }).sorted() else { throw validationError("标注数量或类型发生变化") }
            // 只在已有逐页校验中比较标准字段，不依赖保存后的标注顺序。只读字段和
            // 选择字段同样必须保留；按钮附带各自的 On 值，避免同名单选项互换状态漏检。
            let widgetValues = [before, after].map { annotations in
                annotations.reduce(into: [[String?]: Int]()) { values, annotation in
                    guard annotation.type == "Widget" else { return }
                    let type = annotation.widgetFieldType
                    let hasStringValue = type == .text || type == .choice || type == .button
                    let value: [String?] = [annotation.fieldName, type.rawValue,
                        hasStringValue ? annotation.widgetStringValue : nil,
                        type == .button ? String(annotation.buttonWidgetState.rawValue) : nil,
                        type == .button ? annotation.buttonWidgetStateString : nil]
                    values[value, default: 0] += 1
                }
            }
            guard widgetValues[0] == widgetValues[1] else { throw validationError("表单字段名称或填写内容未完整保留") }
            try validateTextBoxes(before, in: after)
            let originalInk = before.filter { $0.type == "Ink" && StandardInk.isAppInk($0) }
            guard !originalInk.isEmpty else { continue }
            // 新笔迹按逐笔 ID 查找；没有 ID 的旧笔迹只在同一批次内比较几何。
            let writtenInk = after.filter { $0.type == "Ink" }
            let inkByID = Dictionary(grouping: writtenInk) { $0.value(forAnnotationKey: VectorInk.idKey) as? String }
            let inkByBatch = Dictionary(grouping: writtenInk, by: \.userName)
            for annotation in originalInk {
                let strokeID = annotation.value(forAnnotationKey: VectorInk.idKey) as? String
                let candidates = strokeID == nil ? inkByBatch[annotation.userName] : inkByID[strokeID]
                let hasPaths = annotation.paths?.isEmpty == false
                guard let restored = candidates?.first(where: {
                    $0.userName == annotation.userName && (strokeID != nil || !hasPaths || VectorInk.matches(annotation, $0))
                }) else { throw validationError("缺少原始标注标识或笔迹几何发生变化") }
                if hasPaths, !VectorInk.matches(annotation, restored) {
                    throw validationError("标准矢量笔迹未完整保留")
                }
                for chunk in 0..<1024 {
                    let key = PDFAnnotationKey(rawValue: chunk == 0 ? "/SimPlePath" : "/SimPlePath\(chunk)")
                    guard let value = annotation.value(forAnnotationKey: key) as? String else { break }
                    guard restored.value(forAnnotationKey: key) as? String == value else { throw validationError("矢量路径未完整保留") }
                }
                // 两端共用编辑格式。保存后逐项确认附件及变换未丢失；逐笔 ID
                // 与侧栏批次分离，避免多笔同名时误拿第一笔做校验。
                for name in ["/SPVPadDrawingV1", "/SPVPadInkGroup", "/SPVPadBrush", "/SPVInkTransform"] {
                    let key = PDFAnnotationKey(rawValue: name)
                    if let value = annotation.value(forAnnotationKey: key) as? String,
                       restored.value(forAnnotationKey: key) as? String != value {
                        throw validationError("跨端笔迹编辑数据未完整保留")
                    }
                }
                let indexKey = PDFAnnotationKey(rawValue: "/SPVPadInkIndex")
                if let index = annotation.value(forAnnotationKey: indexKey) as? NSNumber,
                   restored.value(forAnnotationKey: indexKey) as? NSNumber != index {
                    throw validationError("跨端笔迹编辑索引未完整保留")
                }
                if hasPaths, restored.paths?.count != annotation.paths?.count {
                    throw validationError("标准手绘笔划数量发生变化")
                }
            }
        }
    }

    private static func validateTextBoxes(_ before: [PDFAnnotation], in after: [PDFAnnotation]) throws {
        let originals = before.filter(\.isAppTextBox)
        var written = after.filter(\.isAppTextBox)
        let error = "文本框的位置、文字或格式未完整保留"
        guard originals.count == written.count else { throw validationError(error) }
        for original in originals {
            // PDFKit 可以改变批注顺序并舍入页面坐标。逐个配对，不能只比数量，
            // 也不能用同一个保存对象匹配多个来源对象。
            let old = original.bounds
            guard let index = written.firstIndex(where: { candidate in
                let new = candidate.bounds
                return candidate.userName == original.userName && candidate.contents == original.contents &&
                    candidate.textBoxStyleData == original.textBoxStyleData &&
                    abs(old.minX - new.minX) < 0.01 && abs(old.minY - new.minY) < 0.01 &&
                    abs(old.width - new.width) < 0.01 && abs(old.height - new.height) < 0.01
            }) else { throw validationError(error) }
            written.remove(at: index)
        }
    }

    private static func validationError(_ detail: String) -> NSError {
        NSError(domain: "SimPleview.Save", code: 2, userInfo: [NSLocalizedDescriptionKey:
            "保存验证未通过：" + detail + "。原文件未替换，修改仍保留在窗口中。"])
    }

}
