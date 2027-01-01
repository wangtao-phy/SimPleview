import PDFKit
import PencilKit

/// 阅读器可定位的 PDF 标注。链接与表单组件不作为笔记列出。
enum ReaderAnnotationKind: String {
    case highlight = "Highlight", underline = "Underline", strikeOut = "StrikeOut", squiggly = "Squiggly"
    case ink = "Ink", text = "Text", freeText = "FreeText", stamp = "Stamp", caret = "Caret"
    case square = "Square", circle = "Circle", line = "Line", polygon = "Polygon", polyLine = "PolyLine"

    var title: String {
        switch self {
        case .highlight: "高亮"
        case .underline: "下划线"
        case .strikeOut: "删除线"
        case .squiggly: "波浪线"
        case .ink: "手写"
        case .text: "便签"
        case .freeText: "文本框"
        case .stamp: "印章"
        case .caret: "插入记号"
        case .square, .circle, .line, .polygon, .polyLine: "形状"
        }
    }

    var marksText: Bool {
        switch self {
        case .highlight, .underline, .strikeOut, .squiggly: true
        default: false
        }
    }
}

struct ReaderAnnotation: Identifiable {
    let id: Int
    let page: Int
    let kind: ReaderAnnotationKind
    let excerpt: String?
    let bounds: CGRect
}

extension NotebookSession {
    func annotationIndex() async -> [ReaderAnnotation] {
        guard let document else { return [] }
        var rows: [ReaderAnnotation] = []
        for index in 0..<document.pageCount {
            // 活页树由 PDFKit 在主线程使用。分批让出主线程，关掉面板可立即停止扫描。
            if index.isMultiple(of: 8) {
                await Task.yield()
                guard !Task.isCancelled else { return [] }
            }
            guard let page = document.page(at: index) else { continue }
            for annotation in page.annotations {
                guard annotation.shouldDisplay,
                      let kind = ReaderAnnotationKind(rawValue: annotation.type ?? "") else { continue }
                let bounds = annotation.bounds
                let note = annotationExcerpt(annotation.contents)
                let marked = kind.marksText && note == nil && !bounds.isEmpty
                    ? annotationExcerpt(page.selection(for: bounds)?.string) : nil
                rows.append(.init(id: rows.count, page: index, kind: kind, excerpt: note ?? marked, bounds: bounds))
            }
            let ink = drawing(for: page)
            if !ink.strokes.isEmpty {
                // PencilKit 的连续笔画按页展示，避免一行字拆成几十条。点击定位到笔迹范围。
                let rect = ink.bounds
                let crop = page.bounds(for: .cropBox)
                let bounds = CGRect(x: crop.minX + rect.minX, y: crop.maxY - rect.maxY,
                                    width: rect.width, height: rect.height)
                rows.append(.init(id: rows.count, page: index, kind: .ink, excerpt: nil, bounds: bounds))
            }
        }
        return rows
    }

    private func annotationExcerpt(_ text: String?) -> String? {
        guard let text else { return nil }
        let excerpt = text.prefix(200).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return excerpt.isEmpty ? nil : excerpt
    }
}
