import UIKit

/// 把纸张绕局部圆柱弯起，投影到屏幕。纸角跟随手指，纸背和露出的下一页各自裁剪。
/// 只改动图层路径和渐变；翻动时不截屏、不重绘 PDF，也不占用手写画布。
@MainActor
final class PaperCurlView: UIView {
    private let sheet: CGRect
    private let corner: CGPoint
    private let spine: CGFloat?
    private let reveal = CALayer()
    private let landing: CALayer?
    private var previewLayers: [Int: [CALayer]] = [:]
    private var missingLandingPages: Set<Int> = []
    private let front = CALayer()
    private let back = CALayer()
    private let reflectedPaper = CALayer()
    private let paperPrint = CALayer()
    private let revealMask = CAShapeLayer()
    private let frontMask = CAShapeLayer()
    private let backMask = CAShapeLayer()
    private let castShadow = CAGradientLayer()
    private let frontShade = CAGradientLayer()
    private let backShade = CAGradientLayer()
    private var tip: CGPoint
    private var settle: Settle?
    private var displayLink: CADisplayLink?

    private struct Settle {
        let from: CGPoint
        let to: CGPoint
        let start: CFTimeInterval
        let duration: CFTimeInterval
        let completion: () -> Void
    }

    init(viewport: CGRect, sheet: CGRect, corner: CGPoint, spine: CGFloat?, print: CGImage?,
         nextPages: [(index: Int, frame: CGRect, image: CGImage?)]) {
        self.sheet = sheet
        self.corner = corner
        self.spine = spine
        landing = spine == nil ? nil : CALayer()
        tip = corner
        super.init(frame: viewport)
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        clipsToBounds = true

        let background = UIColor.secondarySystemBackground.resolvedColor(with: traitCollection).cgColor
        reveal.frame = bounds
        reveal.backgroundColor = background
        reveal.mask = revealMask
        landing?.frame = bounds
        landing?.backgroundColor = background
        landing?.isHidden = true
        let reversePage = spine.flatMap { _ in turnsFromRight ? nextPages.first : nextPages.last }
        for page in nextPages {
            if page.index != reversePage?.index { addPreview(page, to: reveal) }
            if let landing {
                addPreview(page, to: landing)
                if page.image == nil { missingLandingPages.insert(page.index) }
            }
        }

        front.frame = bounds
        front.mask = frontMask
        back.frame = bounds
        back.mask = backMask
        back.backgroundColor = UIColor(white: 0.985, alpha: 1).cgColor
        reflectedPaper.anchorPoint = .zero
        reflectedPaper.bounds = bounds
        paperPrint.frame = sheet
        if let reversePage {
            // 双页的纸背就是下一组的对页。预先镜像纹理，翻过书脊时文字朝向正确。
            paperPrint.contents = reversePage.image
            paperPrint.contentsGravity = .resizeAspect
            paperPrint.setAffineTransform(CGAffineTransform(scaleX: -1, y: 1))
            previewLayers[reversePage.index, default: []].append(paperPrint)
        } else {
            paperPrint.contents = print
            paperPrint.opacity = 0.17
        }
        reflectedPaper.addSublayer(paperPrint)
        back.addSublayer(reflectedPaper)
        layer.addSublayer(reveal)
        layer.addSublayer(front)
        layer.addSublayer(back)
        if let landing { layer.addSublayer(landing) }
        reveal.addSublayer(castShadow)
        front.addSublayer(frontShade)
        back.addSublayer(backShade)
        let contrast: CGFloat = spine == nil ? 1 : 0.7
        castShadow.colors = [UIColor.black.withAlphaComponent(0.23 * contrast).cgColor, UIColor.clear.cgColor]
        frontShade.colors = [UIColor.clear.cgColor, UIColor.black.withAlphaComponent(0.20 * contrast).cgColor]
        backShade.colors = [UIColor.clear.cgColor, UIColor.white.withAlphaComponent(0.36 * contrast).cgColor,
                            UIColor(white: 0.72, alpha: 0.91 * contrast).cgColor]
        backShade.locations = [0, 0.52, 1]
        for mask in [revealMask, frontMask, backMask] { mask.frame = bounds }
        move(to: corner)
    }

    required init?(coder: NSCoder) { nil }

    private var turnsFromRight: Bool { corner.x > sheet.midX }

    private func addPreview(_ page: (index: Int, frame: CGRect, image: CGImage?), to parent: CALayer) {
        let preview = CALayer()
        preview.frame = page.frame
        preview.backgroundColor = UIColor.white.cgColor
        preview.contents = page.image
        preview.contentsGravity = .resizeAspect
        parent.addSublayer(preview)
        previewLayers[page.index, default: []].append(preview)
    }

    func setPreview(_ image: CGImage, at index: Int) {
        guard let layers = previewLayers[index] else { return }
        missingLandingPages.remove(index)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for layer in layers { layer.contents = image }
        CATransaction.commit()
    }

    func setPaperPrint(_ image: CGImage) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        paperPrint.contents = image
        CATransaction.commit()
    }

    func move(to point: CGPoint) {
        tip = point
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        var roundness: CGFloat = 1
        var exposedSide = bounds
        if let spine {
            if turnsFromRight { exposedSide.origin.x = spine }
            exposedSide.size.width = turnsFromRight ? bounds.maxX - spine : spine - bounds.minX
            // 纸角越接近书脊另一侧的平放位置，卷曲半径和阴影就越小。
            // 最后用相同的缓存纹理过渡到目标页的位置，大小不一的纸张也能平顺交接。
            let distance = hypot(point.x - (2 * spine - corner.x), point.y - corner.y)
            let remaining = min(1, distance / min(180, sheet.width * 0.38))
            roundness = remaining * remaining * (3 - 2 * remaining)
            let coverage = missingLandingPages.isEmpty ? max(0, 1 - distance / (sheet.width * 0.12)) : 0
            landing?.opacity = Float(coverage * coverage * (3 - 2 * coverage))
            landing?.isHidden = coverage == 0
        }
        guard let fold = Fold(corner: corner, tip: point, roundness: roundness) else {
            layer.isHidden = true
            return
        }
        layer.isHidden = false

        // 双页只露出被翻动一侧的下一页。另一侧保留原图，直到被翻来的纸背盖住。
        revealMask.path = fold.path(in: exposedSide, startingAt: fold.radius)
        frontMask.path = fold.path(in: sheet, startingAt: 0, endingAt: fold.crest, bent: true)
        backMask.path = fold.path(in: sheet, startingAt: fold.crest, bent: true)
        reflectedPaper.setAffineTransform(fold.reflection)
        shade(castShadow, fold: fold, from: fold.radius, to: fold.radius + 1.35 * fold.radius)
        shade(frontShade, fold: fold, from: 0, to: fold.radius)
        shade(backShade, fold: fold, from: -2 * fold.radius, to: fold.radius)
        if spine != nil {
            for gradient in [castShadow, frontShade, backShade] { gradient.opacity = Float(roundness) }
        }
    }

    private func shade(_ gradient: CAGradientLayer, fold: Fold, from: CGFloat, to: CGFloat) {
        gradient.bounds = CGRect(x: 0, y: 0, width: to - from, height: 2 * hypot(bounds.width, bounds.height))
        gradient.position = fold.point(alongNormal: (from + to) / 2)
        gradient.setAffineTransform(CGAffineTransform(rotationAngle: atan2(fold.normal.dy, fold.normal.dx)))
        gradient.startPoint = CGPoint(x: 0, y: 0.5)
        gradient.endPoint = CGPoint(x: 1, y: 0.5)
    }

    func finish(turningPage: Bool, completion: @escaping () -> Void) {
        stop()
        let edge = spine ?? (turnsFromRight ? bounds.minX : bounds.maxX)
        let overshoot = spine == nil ? (edge - corner.x) * 0.14 : 0
        let end = turningPage ? CGPoint(x: 2 * edge - corner.x + overshoot, y: corner.y) : corner
        // 已接近落页时缩短余下过渡，保留手指拖得较短时的完整翻页动作。
        let remaining = min(1, hypot(end.x - tip.x, end.y - tip.y) / (2 * sheet.width))
        let duration = turningPage ? (spine == nil ? 0.46 : 0.18 + 0.28 * Double(remaining)) : 0.30
        settle = Settle(from: tip, to: end, start: CACurrentMediaTime(),
                        duration: UIAccessibility.isReduceMotionEnabled ? duration * 0.65 : duration,
                        completion: completion)
        let link = CADisplayLink(target: Clock(view: self), selector: #selector(Clock.tick))
        displayLink = link
        link.add(to: .main, forMode: .common)
    }

    func stop() {
        displayLink?.invalidate()
        displayLink = nil
        settle = nil
    }

    @objc private func advance() {
        guard let settle else { return }
        let time = min(1, max(0, (CACurrentMediaTime() - settle.start) / settle.duration))
        let progress = CGFloat(1 - pow(1 - time, 3))
        move(to: CGPoint(x: settle.from.x + (settle.to.x - settle.from.x) * progress,
                         y: settle.from.y + (settle.to.y - settle.from.y) * progress))
        if time == 1 {
            stop()
            settle.completion()
        }
    }

    @MainActor private final class Clock: NSObject {
        weak var view: PaperCurlView?
        init(view: PaperCurlView) { self.view = view }
        @objc func tick(_ link: CADisplayLink) {
            if let view { view.advance() } else { link.invalidate() }
        }
    }
}

private struct Fold {
    let origin: CGPoint
    let normal: CGVector
    let radius: CGFloat
    var crest: CGFloat { .pi * radius / 2 }
    var reflection: CGAffineTransform {
        // 将印刷纹理投影到弧线之后的纸背平面。高光遮盖卷曲最紧的一段。
        let x = normal.dx, y = normal.dy
        let offset = 2 * (origin.x * x + origin.y * y) + .pi * radius
        return CGAffineTransform(a: 1 - 2 * x * x, b: -2 * x * y, c: -2 * x * y,
                                 d: 1 - 2 * y * y, tx: offset * x, ty: offset * y)
    }

    init?(corner: CGPoint, tip: CGPoint, roundness: CGFloat) {
        let dx = corner.x - tip.x, dy = corner.y - tip.y
        let distance = hypot(dx, dy)
        guard distance.isFinite, distance >= 0.5 else { return nil }
        normal = CGVector(dx: dx / distance, dy: dy / distance)
        radius = min(48, distance * 0.18) * roundness
        // 半圆弧消耗 πr 的纸长。把轴后移 πr/2，使卷起的角恰好落到触点。
        let offset = (distance + .pi * radius) / 2
        origin = CGPoint(x: corner.x - normal.dx * offset, y: corner.y - normal.dy * offset)
    }

    func point(alongNormal distance: CGFloat) -> CGPoint {
        CGPoint(x: origin.x + normal.dx * distance, y: origin.y + normal.dy * distance)
    }

    func path(in rect: CGRect, startingAt start: CGFloat, endingAt end: CGFloat? = nil, bent: Bool = false) -> CGPath {
        let corners = [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
                       CGPoint(x: rect.maxX, y: rect.maxY), CGPoint(x: rect.minX, y: rect.maxY)]
        var polygon = clip(corners, at: start, keepingAbove: true)
        if let end { polygon = clip(polygon, at: end, keepingAbove: false) }
        let path = CGMutablePath()
        guard let first = polygon.first else { return path }
        path.move(to: bent ? project(first) : first)
        for index in polygon.indices {
            let a = polygon[index], b = polygon[(index + 1) % polygon.count]
            if bent {
                let start = coordinate(a), end = coordinate(b)
                if start != end {
                    // 在弧段的等距位置采样，长边上的弯曲不会因拖动距离而变成折线。
                    for sample in 1...8 {
                        let step = start < end ? sample : 9 - sample
                        let fraction = (.pi * radius * CGFloat(step) / 8 - start) / (end - start)
                        if fraction > 0 && fraction < 1 {
                            path.addLine(to: project(interpolate(a, b, fraction)))
                        }
                    }
                }
            }
            path.addLine(to: bent ? project(b) : b)
        }
        path.closeSubpath()
        return path
    }

    private func coordinate(_ point: CGPoint) -> CGFloat {
        (point.x - origin.x) * normal.dx + (point.y - origin.y) * normal.dy
    }

    private func project(_ point: CGPoint) -> CGPoint {
        let distance = coordinate(point)
        let curved = radius > 0 && distance < .pi * radius ? radius * sin(distance / radius) : .pi * radius - distance
        let shift = curved - distance
        return CGPoint(x: point.x + shift * normal.dx, y: point.y + shift * normal.dy)
    }

    private func clip(_ polygon: [CGPoint], at limit: CGFloat, keepingAbove: Bool) -> [CGPoint] {
        guard var previous = polygon.last else { return [] }
        var result: [CGPoint] = []
        for point in polygon {
            let a = coordinate(previous) - limit, b = coordinate(point) - limit
            let insideA = keepingAbove ? a >= 0 : a <= 0, insideB = keepingAbove ? b >= 0 : b <= 0
            if insideA != insideB { result.append(interpolate(previous, point, a / (a - b))) }
            if insideB { result.append(point) }
            previous = point
        }
        return result
    }

    private func interpolate(_ a: CGPoint, _ b: CGPoint, _ fraction: CGFloat) -> CGPoint {
        CGPoint(x: a.x + (b.x - a.x) * fraction, y: a.y + (b.y - a.y) * fraction)
    }
}
