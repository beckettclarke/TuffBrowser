import AppKit
import SwiftUI
import WebKit

/// What a page's card shows before the page has drawn anything (`Tab.awaitingFirstPaint`), in
/// place of WebKit's blank white: a colour, the window showing through, or Tuff's mark animating.
struct LoadingBackdropView: View {
    @Environment(\.accent) private var accent
    let backdrop: LoadingBackdrop
    let colorHex: String
    let radius: CGFloat
    let animated: Bool
    /// For `logoFill`, which follows the page's load progress.
    let webView: WKWebView?
    /// The mark's width: the New Tab page's, or smaller in Settings' samples.
    var logoWidth: CGFloat = 120
    /// A sample in Settings: `logoFill` loops instead of following a load.
    var preview = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        ZStack {
            if backdrop == .color {
                shape.fill(Color(hex: colorHex))
            } else if backdrop == .blank {
                // WebKit's empty page: white, or dark grey in dark mode.
                shape.fill(Color(nsColor: .textBackgroundColor))
            } else {
                shape.fill(.primary.opacity(0.05))
            }
            if backdrop.showsLogo {
                LoadingLogo(style: backdrop, tint: NSColor(accent), animated: animated, preview: preview, webView: webView)
                    .frame(width: logoWidth, height: logoWidth * TuffLogoShape.aspect)
            }
        }
        .allowsHitTesting(false)
    }
}

/// Tuff's mark, the size and place of the New Tab page's, animated by Core Animation: it runs in
/// the render server, so a page busy loading on the main thread neither stutters it nor waits on it.
private struct LoadingLogo: NSViewRepresentable {
    let style: LoadingBackdrop
    let tint: NSColor
    let animated: Bool
    let preview: Bool
    let webView: WKWebView?

    func makeNSView(context: Context) -> LoadingLogoView { LoadingLogoView() }

    func updateNSView(_ view: LoadingLogoView, context: Context) {
        view.configure(style: style, tint: tint, animated: animated, preview: preview)
        view.follow(webView)
    }
}

final class LoadingLogoView: NSView {
    private var style: LoadingBackdrop?
    private var tint: NSColor = .controlAccentColor
    private var animated = true
    private var preview = false
    private var layers: [CALayer] = []
    /// `logoFill`: the gradient that rises with the load, and the progress it shows.
    private var fillLayer: CAGradientLayer?
    private var progress: Double = 0
    private var progressObservation: NSKeyValueObservation?
    private weak var observed: WKWebView?
    private var builtSize: CGSize = .zero

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(style: LoadingBackdrop, tint: NSColor, animated: Bool, preview: Bool) {
        guard style != self.style || tint != self.tint || animated != self.animated || preview != self.preview else { return }
        self.style = style
        self.tint = tint
        self.animated = animated
        self.preview = preview
        rebuild()
    }

    func follow(_ webView: WKWebView?) {
        guard webView !== observed else { return }
        observed = webView
        progressObservation = webView?.observe(\.estimatedProgress, options: [.initial, .new]) { [weak self] view, _ in
            let value = view.estimatedProgress
            DispatchQueue.main.async { self?.setProgress(value) }
        }
    }

    override func layout() {
        super.layout()
        // Only for a new size: rebuilding restarts the animation.
        if bounds.size != builtSize { rebuild() }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        rebuild()
    }

    /// The text colour at `alpha`, for this view's appearance.
    private func label(_ alpha: CGFloat) -> CGColor {
        var color = NSColor.labelColor.withAlphaComponent(alpha).cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            color = NSColor.labelColor.withAlphaComponent(alpha).cgColor
        }
        return color
    }

    private func tinted(_ alpha: CGFloat) -> CGColor {
        (tint.usingColorSpace(.deviceRGB) ?? tint).withAlphaComponent(alpha).cgColor
    }

    /// Strokes and glows drawn for the 120-point mark, scaled to this one (no thinner than a hairline).
    private func scaled(_ value: CGFloat) -> CGFloat {
        max(value * bounds.width / 120, min(value, 0.75))
    }

    private func logoPath() -> CGPath {
        TuffLogoShape().path(in: CGRect(origin: .zero, size: bounds.size)).cgPath
    }

    private func shapeLayer(fill: CGColor?) -> CAShapeLayer {
        let shape = CAShapeLayer()
        shape.frame = bounds
        shape.path = logoPath()
        shape.fillColor = fill
        return shape
    }

    private func rebuild() {
        layers.forEach { $0.removeFromSuperlayer() }
        layers = []
        fillLayer = nil
        builtSize = bounds.size
        guard let style, let root = layer, bounds.width > 0 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        switch style {
        case .logoGlow: buildGlow()
        case .logoShimmer: buildShimmer()
        case .logoFill: buildFill()
        case .logoBreathe: buildBreathe()
        default: break
        }
        layers.forEach(root.addSublayer)
    }

    /// A faint outline, with a glowing stretch of light running round it.
    private func buildGlow() {
        let base = shapeLayer(fill: nil)
        base.strokeColor = label(0.16)
        base.lineWidth = scaled(1.5)
        base.lineJoin = .round
        layers.append(base)

        let run = shapeLayer(fill: nil)
        run.strokeColor = tinted(1)
        run.lineWidth = scaled(2)
        run.lineCap = .round
        run.lineJoin = .round
        run.shadowColor = tinted(1)
        run.shadowRadius = scaled(5)
        run.shadowOpacity = 0.9
        run.shadowOffset = .zero
        // One dash a fifth of the way round, and the gap the rest: moving the phase runs it round.
        let perimeter = Self.length(of: logoPath())
        let dash = perimeter * 0.2
        run.lineDashPattern = [NSNumber(value: Double(dash)), NSNumber(value: Double(perimeter - dash))]
        if animated {
            let spin = CABasicAnimation(keyPath: "lineDashPhase")
            spin.fromValue = 0
            spin.toValue = -perimeter
            spin.duration = 2.2
            spin.repeatCount = .infinity
            spin.isRemovedOnCompletion = false
            run.add(spin, forKey: "run")
        }
        layers.append(run)
    }

    /// The faded mark with a wide soft band of colour sweeping through it, like a skeleton loader.
    private func buildShimmer() {
        let mask = shapeLayer(fill: NSColor.white.cgColor)
        let gradient = CAGradientLayer()
        gradient.frame = bounds
        gradient.mask = mask
        gradient.startPoint = CGPoint(x: 0, y: 0.35)
        gradient.endPoint = CGPoint(x: 1, y: 0.65)
        let base = tinted(0.14)
        gradient.colors = [base, base, tinted(0.55), base, base]
        // The band is wider than the mark, so it is always partly over it, as in a skeleton loader.
        let start: [NSNumber] = [-0.9, -0.9, -0.35, 0.2, 0.2]
        let end: [NSNumber] = [0.8, 0.8, 1.35, 1.9, 1.9]
        gradient.locations = animated ? start : [0, 0.25, 0.5, 0.75, 1]
        if animated {
            let sweep = CABasicAnimation(keyPath: "locations")
            sweep.fromValue = start
            sweep.toValue = end
            sweep.duration = 1.6
            sweep.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            sweep.repeatCount = .infinity
            sweep.isRemovedOnCompletion = false
            gradient.add(sweep, forKey: "sweep")
        }
        layers.append(gradient)
    }

    /// The faded mark, filling from the bottom as the page loads.
    private func buildFill() {
        layers.append(shapeLayer(fill: label(0.08)))
        let container = CALayer()
        container.frame = bounds
        container.mask = shapeLayer(fill: NSColor.white.cgColor)
        let fill = CAGradientLayer()
        fill.colors = [tinted(1), tinted(0.55)]
        fill.startPoint = CGPoint(x: 0.5, y: 1)
        fill.endPoint = CGPoint(x: 0.5, y: 0)
        container.addSublayer(fill)
        fillLayer = fill
        if preview {
            // No page to follow: rise, hold full for a moment, and start again.
            fill.frame = bounds
            if animated {
                let h = bounds.height
                let rise = CAKeyframeAnimation(keyPath: "transform.translation.y")
                rise.values = [h * 0.94, h * 0.62, h * 0.4, h * 0.12, 0, 0]
                rise.keyTimes = [0, 0.2, 0.45, 0.65, 0.8, 1]
                rise.duration = 3
                rise.repeatCount = .infinity
                rise.isRemovedOnCompletion = false
                fill.add(rise, forKey: "rise")
            }
        } else {
            placeFill(animated: false)
        }
        layers.append(container)
    }

    /// Breathing: the New Tab page's faded mark, slowly brightening and dimming.
    private func buildBreathe() {
        let mark = shapeLayer(fill: label(1))
        mark.opacity = 0.07
        if animated {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0.07
            fade.toValue = 0.2
            let grow = CABasicAnimation(keyPath: "transform.scale")
            grow.fromValue = 0.97
            grow.toValue = 1
            let group = CAAnimationGroup()
            group.animations = [fade, grow]
            group.duration = 0.9
            group.autoreverses = true
            group.repeatCount = .infinity
            group.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            group.isRemovedOnCompletion = false
            mark.add(group, forKey: "breathe")
        }
        layers.append(mark)
    }

    private func setProgress(_ value: Double) {
        guard value != progress else { return }
        progress = value
        placeFill(animated: animated)
    }

    /// Raises the fill to the load's progress (a sliver even at the start, so it reads as filling).
    private func placeFill(animated: Bool) {
        guard let fillLayer, !preview else { return }
        let level = CGFloat(max(0.06, min(1, progress)))
        let height = bounds.height * level
        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        CATransaction.setAnimationDuration(0.35)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        fillLayer.frame = CGRect(x: 0, y: bounds.height - height, width: bounds.width, height: height)
        CATransaction.commit()
    }

    /// The length of an outline made of lines and gentle curves (curves taken as their chords,
    /// near enough for the mark's small rounded corners).
    private static func length(of path: CGPath) -> CGFloat {
        var total: CGFloat = 0
        var current = CGPoint.zero
        var start = CGPoint.zero
        func add(_ point: CGPoint) {
            total += hypot(point.x - current.x, point.y - current.y)
            current = point
        }
        path.applyWithBlock { element in
            let e = element.pointee
            switch e.type {
            case .moveToPoint: current = e.points[0]; start = current
            case .addLineToPoint: add(e.points[0])
            case .addQuadCurveToPoint: add(e.points[1])
            case .addCurveToPoint: add(e.points[2])
            case .closeSubpath: add(start)
            @unknown default: break
            }
        }
        return total
    }
}
