import UIKit

/// Tuff's mark as a solid object, for the start screen's toys: its outline (branding/TuffBrowser Logo.svg),
/// its corners for collisions, and a picture of it in the app icon's brushed metal.
enum LogoMark {
    static let size = CGSize(width: 175, height: 158)

    /// The outline's corners, in order, in the drawing's own units.
    static let corners: [CGPoint] = [
        CGPoint(x: 0, y: 0), CGPoint(x: 162.5, y: 0), CGPoint(x: 175, y: 44), CGPoint(x: 112, y: 44),
        CGPoint(x: 48, y: 158), CGPoint(x: 29.5, y: 101.5), CGPoint(x: 61, y: 44), CGPoint(x: 12.5, y: 44),
    ]
    /// The sharp end.
    static let tip = CGPoint(x: 48, y: 158)
    /// Which way the sharp end points, with the mark upright.
    static let tipDirection = CGVector(dx: -0.106, dy: 0.994)

    /// Where it would balance.
    static let centroid: CGPoint = {
        var area: CGFloat = 0, x: CGFloat = 0, y: CGFloat = 0
        for (a, b) in zip(corners, corners.dropFirst() + corners.prefix(1)) {
            let cross = a.x * b.y - b.x * a.y
            area += cross
            x += (a.x + b.x) * cross
            y += (a.y + b.y) * cross
        }
        return CGPoint(x: x / (3 * area), y: y / (3 * area))
    }()

    static func path(scale: CGFloat) -> CGPath {
        let path = CGMutablePath()
        let t = CGAffineTransform(scaleX: scale, y: scale)
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }
        path.move(to: p(174.69, 41.61), transform: t)
        path.addCurve(to: p(172.77, 44.18), control1: p(175.07, 42.89), control2: p(174.11, 44.18), transform: t)
        path.addLine(to: p(113.12, 44.18), transform: t)
        path.addCurve(to: p(111.37, 45.21), control1: p(112.39, 44.18), control2: p(111.73, 44.58), transform: t)
        path.addLine(to: p(49.49, 156.94), transform: t)
        path.addCurve(to: p(45.83, 156.55), control1: p(48.63, 158.49), control2: p(46.34, 158.24), transform: t)
        path.addLine(to: p(29.49, 102.52), transform: t)
        path.addCurve(to: p(29.66, 100.97), control1: p(29.34, 102), control2: p(29.4, 101.44), transform: t)
        path.addLine(to: p(59.66, 47.16), transform: t)
        path.addCurve(to: p(57.91, 44.18), control1: p(60.4, 45.82), control2: p(59.44, 44.18), transform: t)
        path.addLine(to: p(13.72, 44.18), transform: t)
        path.addCurve(to: p(11.8, 42.74), control1: p(12.83, 44.18), control2: p(12.05, 43.6), transform: t)
        path.addLine(to: p(0.08, 2.56), transform: t)
        path.addCurve(to: p(2, 0), control1: p(-0.29, 1.28), control2: p(0.67, 0), transform: t)
        path.addLine(to: p(160.77, 0), transform: t)
        path.addCurve(to: p(162.68, 1.43), control1: p(161.65, 0), control2: p(162.43, 0.58), transform: t)
        path.closeSubpath()
        return path
    }

    /// The mark in metal. `lit` shades it from top to bottom; without, it's even, for a toy that
    /// turns it and lights it itself.
    static func image(scale: CGFloat, lit: Bool = true) -> UIImage {
        let size = CGSize(width: size.width * scale, height: size.height * scale)
        return UIGraphicsImageRenderer(size: size).image { renderer in
            let context = renderer.cgContext
            let path = path(scale: scale)
            context.addPath(path)
            context.clip()
            let shades: [CGFloat] = lit ? [0.84, 0.95, 0.88, 0.56] : [0.8, 0.8, 0.8, 0.8]
            let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                      colors: shades.map { UIColor(white: $0, alpha: 1).cgColor } as CFArray,
                                      locations: [0, 0.13, 0.42, 1])!
            context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 0, y: size.height), options: [])
            // Darker towards the edges, as if they were rounded off: the shadow of everything outside.
            context.saveGState()
            context.setShadow(offset: .zero, blur: 9 * scale, color: UIColor(white: 0, alpha: 0.5).cgColor)
            context.addRect(CGRect(origin: .zero, size: size).insetBy(dx: -40, dy: -40))
            context.addPath(path)
            context.setFillColor(UIColor.black.cgColor)
            context.fillPath(using: .evenOdd)
            context.restoreGState()
            context.addPath(path)
            context.setStrokeColor(UIColor(white: 1, alpha: 0.75).cgColor)
            context.setLineWidth(1.5)
            context.strokePath()
        }
    }
}

extension CGPoint {
    static func + (a: CGPoint, b: CGPoint) -> CGPoint { CGPoint(x: a.x + b.x, y: a.y + b.y) }
    static func - (a: CGPoint, b: CGPoint) -> CGPoint { CGPoint(x: a.x - b.x, y: a.y - b.y) }
    static func * (a: CGPoint, s: CGFloat) -> CGPoint { CGPoint(x: a.x * s, y: a.y * s) }
    var length: CGFloat { hypot(x, y) }
    func dot(_ b: CGPoint) -> CGFloat { x * b.x + y * b.y }
    func cross(_ b: CGPoint) -> CGFloat { x * b.y - y * b.x }
    func rotated(_ angle: CGFloat) -> CGPoint {
        CGPoint(x: x * cos(angle) - y * sin(angle), y: x * sin(angle) + y * cos(angle))
    }
    func limited(to longest: CGFloat) -> CGPoint { length > longest ? self * (longest / length) : self }
}
