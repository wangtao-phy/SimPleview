import PDFKit

/// 将 PDF 页坐标映射到位图，并保留变换供调用方继续绘制笔迹。
enum PreviewPageDrawing {
    static func draw(_ page: PDFPage, reference: CGPDFPage, crop: CGRect, in context: CGContext,
                     showsAnnotations: Bool = true) {
        let size = reference.rotationAngle % 180 == 0 ? crop.size : CGSize(width: crop.height, height: crop.width)
        let width = CGFloat(context.width), height = CGFloat(context.height)
        let scale = min(width / size.width, height / size.height)
        // CGPDFPage 的变换会缩小页面，但放大时只是按原始点数居中。
        // 先明确设置位图缩放，再让它负责裁切原点、旋转和居中。
        context.scaleBy(x: scale, y: scale)
        let target = CGRect(x: 0, y: 0, width: width / scale, height: height / scale)
        context.concatenate(reference.getDrawingTransform(.cropBox, rect: target, rotate: 0, preserveAspectRatio: true))
        context.drawPDFPage(reference)
        guard showsAnnotations else { return }
        // 底图变换已包含旋转。PDFKit 绘制标注时还会读取所属页的旋转角；
        // 在后台预览独占的 PDFDocument 中暂时归零，避免标注被转两次。
        let rotation = page.rotation
        if rotation != 0 { page.rotation = 0 }
        defer { if rotation != 0 { page.rotation = rotation } }
        context.saveGState()
        // PDFAnnotation 的绘制坐标相对裁切框原点，底稿则使用原始 PDF 坐标。
        context.translateBy(x: crop.minX, y: crop.minY)
        for annotation in page.annotations where annotation.shouldDisplay {
            context.saveGState()
            annotation.draw(with: .cropBox, in: context)
            context.restoreGState()
        }
        context.restoreGState()
    }
}
