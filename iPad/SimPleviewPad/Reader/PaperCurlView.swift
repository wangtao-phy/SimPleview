import UIKit

/// 把纸张绕局部圆柱弯起，投影到屏幕。纸角跟随手指，纸背和露出的下一页各自裁剪。
/// 只改动图层路径和渐变；翻动时不截屏、不重绘 PDF，也不占用手写画布。
@MainActor
final class PaperCurlView: UIView {
    private let sheet: CGRect
    private let corner: CGPoint
    private let reveal = CALayer()
    private let imageLayer = CALayer()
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

    init(viewport: CGRect, sheet: CGRect, corner: CGPoint, print: CGImage?,
         nextSheet: CGRect, preview: CGImage?) {
        self.sheet = sheet
        self.corner = corner
        tip = corner
        super.init(frame: viewport)
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        clipsToBounds = true

        reveal.frame = bounds
        reveal.backgroundColor = UIColor.secondarySystemBackground.resolvedColor(with: traitCollection).cgColor
        reveal.mask = revealMask
        imageLayer.frame = nextSheet
        imageLayer.backgroundColor = UIColor.white.cgColor
        imageLayer.contents = preview
        imageLayer.contentsGravity = .resizeAspect
        reveal.addSublayer(imageLayer)

        front.frame = bounds
        front.mask = frontMask
        back.frame = bounds
        back.mask = backMask
        back.backgroundColor = UIColor(white: 0.985, alpha: 1).cgColor
        reflectedPaper.anchorPoint = .zero
        reflectedPaper.bounds = bounds
        paperPrint.frame = sheet
        paperPrint.contents = print
        paperPrint.opacity = 0.17
        reflectedPaper.addSublayer(paperPrint)
        back.addSublayer(reflectedPaper)
        layer.addSublayer(reveal)
        layer.addSublayer(front)
        layer.addSublayer(back)
        reveal.addSublayer(castShadow)
        front.addSublayer(frontShade)
        back.addSublayer(backShade)
        castShadow.colors = [UIColor.black.withAlphaComponent(0.23).cgColor, UIColor.clear.cgColor]
        frontShade.colors = [UIColor.clear.cgColor, UIColor.black.withAlphaComponent(0.20).cgColor]
        backShade.colors = [UIColor.clear.cgColor, UIColor.white.withAlphaComponent(0.36).cgColor,
                            UIColor(white: 0.72, alpha: 0.91).cgColor]
        backShade.locations = [0, 0.52, 1]
        for mask in [revealMask, frontMask, backMask] { mask.frame = bounds }
        move(to: corner)
    }

    required init?(coder: NSCoder) { nil }

    func setPreview(_ image: CGImage) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.contents = image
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
        guard let fold = Fold(corner: corner, tip: point) else {
            layer.isHidden = true
            return
        }
        layer.isHidden = false

        // 先露出圆柱轮廓外的下一页，再绘制弯曲的纸面和纸背。
        revealMask.path = fold.path(in: bounds, startingAt: fold.radius)
        frontMask.path = fold.path(in: sheet, startingAt: 0, endingAt: fold.crest, bent: true)
        backMask.path = fold.path(in: sheet, startingAt: fold.crest, bent: true)
        reflectedPaper.setAffineTransform(fold.reflection)
        shade(castShadow, fold: fold, from: fold.radius, to: fold.radius + 1.35 * fold.radius)
        shade(frontShade, fold: fold, from: 0, to: fold.radius)
        shade(backShade, fold: fold, from: -2 * fold.radius, to: fold.radius)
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
        let edge = corner.x > sheet.midX ? bounds.minX : bounds.maxX
        let end = turningPage ? CGPoint(x: 2 * edge - corner.x + (edge - corner.x) * 0.14, y: corner.y) : corner
        let duration = turningPage ? 0.46 : 0.30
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

    init?(corner: CGPoint, tip: CGPoint) {
        let dx = corner.x - tip.x, dy = corner.y - tip.y
        let distance = hypot(dx, dy)
        guard distance.isFinite, distance >= 0.5 else { return nil }
        normal = CGVector(dx: dx / distance, dy: dy / distance)
        radius = min(48, distance * 0.18)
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
        let curved = distance <= .pi * radius ? radius * sin(distance / radius) : .pi * radius - distance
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
