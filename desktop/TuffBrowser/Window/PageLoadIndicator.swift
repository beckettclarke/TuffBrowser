import AppKit
import SwiftUI
import WebKit

/// How a page already on screen shows that it is loading (Settings → Animations). The tab's
/// spinner always shows; the others add to it, on the page's card.
enum LoadingIndicator: String, Codable, CaseIterable, Identifiable {
    /// Only the spinner in the tab's row, as before.
    case spinner
    /// A thin line across the top of the page that grows with the load.
    case bar
    /// A stretch of light running round the page's edge.
    case edge
    var id: String { rawValue }
    var label: String {
        switch self {
        case .spinner: "Tab spinner"
        case .bar: "Progress bar"
        case .edge: "Glowing edge"
        }
    }
}

/// The card's loading indicator. It watches the web view's `isLoading` and `estimatedProgress`
/// itself and draws with Core Animation, so a load never re-renders the card or waits on the main thread.
struct PageLoadIndicator: NSViewRepresentable {
    @Environment(\.accent) private var accent
    let style: LoadingIndicator
    let webView: WKWebView?
    let radius: CGFloat
    /// The loading backdrop is up: it already says the page is loading.
    var suppressed = false
    /// A sample in Settings: loops instead of following a page.
    var preview = false

    func makeNSView(context: Context) -> PageLoadIndicatorView { PageLoadIndicatorView() }

    func updateNSView(_ view: PageLoadIndicatorView, context: Context) {
        view.configure(
            style: style, tint: NSColor(accent), radius: radius,
            animated: AppSettings.shared.animationsEnabled, preview: preview
        )
        view.suppressed = suppressed
        view.follow(preview ? nil : webView)
    }
}

final class PageLoadIndicatorView: NSView {
    private var style: LoadingIndicator?
    private var tint: NSColor = .controlAccentColor
    private var radius: CGFloat = 0
    private var animated = true
    private var preview = false
    private var builtSize: CGSize = .zero

    private let container = CALayer()
    /// The bar, or the edge's bright line and its wider, fainter glow.
    private var shapes: [CALayer] = []

    private weak var observed: WKWebView?
    private var observations: [NSKeyValueObservation] = []
    private var loading = false
    private var progress: Double = 0

    var suppressed = false { didSet { if suppressed != oldValue { updateVisibility(animated: false) } } }

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.addSublayer(container)
        container.opacity = 0
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func configure(style: LoadingIndicator, tint: NSColor, radius: CGFloat, animated: Bool, preview: Bool) {
        guard style != self.style || tint != self.tint || radius != self.radius
            || animated != self.animated || preview != self.preview else { return }
        self.style = style
        self.tint = tint
        self.radius = radius
        self.animated = animated
        self.preview = preview
        rebuild()
    }

    func follow(_ webView: WKWebView?) {
        guard webView !== observed else { return }
        observed = webView
        observations = []
        // A different page: show where it is at once, without animating from the last one.
        loading = webView?.isLoading ?? false
        progress = webView?.estimatedProgress ?? 0
        placeBar(animated: false)
        updateVisibility(animated: false)
        guard let webView else { return }
        observations = [
            webView.observe(\.isLoading, options: [.new]) { [weak self] view, _ in
                let value = view.isLoading
                DispatchQueue.main.async { self?.setLoading(value) }
            },
            webView.observe(\.estimatedProgress, options: [.new]) { [weak self] view, _ in
                let value = view.estimatedProgress
                DispatchQueue.main.async { self?.setProgress(value) }
            },
        ]
    }

    override func layout() {
        super.layout()
        if bounds.size != builtSize { rebuild() }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        rebuild()
    }

    private func tinted(_ alpha: CGFloat) -> CGColor {
        (tint.usingColorSpace(.deviceRGB) ?? tint).withAlphaComponent(alpha).cgColor
    }

    // MARK: Building

    private func rebuild() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        shapes.forEach { $0.removeFromSuperlayer() }
        shapes = []
        container.removeAllAnimations()
        container.frame = bounds
        builtSize = bounds.size
        guard let style, bounds.width > 0 else { return }
        switch style {
        case .spinner: break
        case .bar: buildBar()
        case .edge: buildEdge()
        }
        shapes.forEach(container.addSublayer)
        if preview { startPreviewLoop() } else { placeBar(animated: false); updateVisibility(animated: false) }
    }

    /// Bar thickness, and its glow under it.
    private static let barHeight: CGFloat = 2.5

    private func buildBar() {
        let glow = CALayer()
        glow.backgroundColor = tinted(0.25)
        glow.anchorPoint = .zero
        glow.cornerRadius = Self.barHeight
        let bar = CALayer()
        bar.backgroundColor = tinted(1)
        bar.anchorPoint = .zero
        bar.cornerRadius = Self.barHeight / 2
        shapes = [glow, bar]
    }

    private func buildEdge() {
        let inset: CGFloat = 1
        let path = CGPath(
            roundedRect: bounds.insetBy(dx: inset, dy: inset),
            cornerWidth: max(0, radius - inset), cornerHeight: max(0, radius - inset), transform: nil
        )
        let perimeter = 2 * (bounds.width + bounds.height)
        let dash = perimeter * 0.22
        for (width, alpha) in [(CGFloat(7), CGFloat(0.22)), (2, 1)] {
            let line = CAShapeLayer()
            line.frame = bounds
            line.path = path
            line.fillColor = nil
            line.strokeColor = tinted(alpha)
            line.lineWidth = width
            line.lineCap = .round
            if animated {
                line.lineDashPattern = [NSNumber(value: Double(dash)), NSNumber(value: Double(perimeter - dash))]
                let run = CABasicAnimation(keyPath: "lineDashPhase")
                run.fromValue = 0
                run.toValue = -perimeter
                run.duration = Motion.duration(1.8)
                run.repeatCount = .infinity
                run.isRemovedOnCompletion = false
                line.add(run, forKey: "run")
            } else {
                // Without motion, a steady faint edge.
                line.strokeColor = tinted(alpha * 0.5)
            }
            shapes.append(line)
        }
    }

    // MARK: Following the page

    private func setLoading(_ value: Bool) {
        guard value != loading else { return }
        loading = value
        if value {
            progress = observed?.estimatedProgress ?? 0
            placeBar(animated: false)
            updateVisibility(animated: true)
        } else {
            // Finish the bar, then fade.
            progress = 1
            placeBar(animated: animated)
            updateVisibility(animated: true)
        }
    }

    private func setProgress(_ value: Double) {
        guard loading, value > progress else { return }
        progress = value
        placeBar(animated: animated)
    }

    private func placeBar(animated: Bool) {
        guard style == .bar, shapes.count == 2, !preview else { return }
        let width = bounds.width * CGFloat(max(0.04, min(1, progress)))
        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        CATransaction.setAnimationDuration(Motion.duration(0.3))
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        shapes[0].frame = CGRect(x: 0, y: 0, width: width, height: Self.barHeight * 2.4)
        shapes[1].frame = CGRect(x: 0, y: 0, width: width, height: Self.barHeight)
        CATransaction.commit()
    }

    private func updateVisibility(animated: Bool) {
        guard !preview else { return }
        let visible = loading && !suppressed && style != .spinner
        let target: Float = visible ? 1 : 0
        guard container.opacity != target else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(!(animated && self.animated))
        // Fading out waits for the bar to reach the end.
        if !visible, animated, self.animated {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = container.presentation()?.opacity ?? container.opacity
            fade.toValue = 0
            fade.beginTime = CACurrentMediaTime() + (style == .bar ? Motion.duration(0.25) : 0)
            fade.duration = Motion.duration(0.3)
            fade.fillMode = .backwards
            container.add(fade, forKey: "fade")
        } else {
            container.removeAnimation(forKey: "fade")
            CATransaction.setAnimationDuration(Motion.duration(0.15))
        }
        container.opacity = target
        CATransaction.commit()
    }

    /// Settings' sample: the bar grows and fades over and over; the edge just runs.
    private func startPreviewLoop() {
        container.opacity = style == .spinner ? 0 : 1
        guard style == .bar, animated, shapes.count == 2 else {
            if style == .bar { for (i, shape) in shapes.enumerated() { shape.frame = CGRect(x: 0, y: 0, width: bounds.width * 0.6, height: i == 0 ? Self.barHeight * 2.4 : Self.barHeight) } }
            return
        }
        let w = bounds.width
        for (i, shape) in shapes.enumerated() {
            shape.frame = CGRect(x: 0, y: 0, width: w, height: i == 0 ? Self.barHeight * 2.4 : Self.barHeight)
            let grow = CAKeyframeAnimation(keyPath: "bounds.size.width")
            grow.values = [w * 0.05, w * 0.35, w * 0.6, w, w, w * 0.05]
            grow.keyTimes = [0, 0.2, 0.5, 0.7, 0.92, 1]
            let fade = CAKeyframeAnimation(keyPath: "opacity")
            fade.values = [1, 1, 1, 1, 0, 0]
            fade.keyTimes = [0, 0.2, 0.5, 0.72, 0.9, 1]
            let group = CAAnimationGroup()
            group.animations = [grow, fade]
            group.duration = Motion.duration(2.6)
            group.repeatCount = .infinity
            group.isRemovedOnCompletion = false
            shape.add(group, forKey: "preview")
        }
    }
}
