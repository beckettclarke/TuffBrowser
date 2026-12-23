import CoreGraphics

/// Tuff's mark (branding/TuffBrowser Logo.svg): its outline, and the straight edges it's made of.
enum LogoMark {
    static let size = CGSize(width: 175, height: 158)

    /// The outline's corners, in order, in the drawing's own units.
    static let corners: [CGPoint] = [
        CGPoint(x: 0, y: 0), CGPoint(x: 162.5, y: 0), CGPoint(x: 175, y: 44), CGPoint(x: 112, y: 44),
        CGPoint(x: 48, y: 158), CGPoint(x: 29.5, y: 101.5), CGPoint(x: 61, y: 44), CGPoint(x: 12.5, y: 44),
    ]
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
}
