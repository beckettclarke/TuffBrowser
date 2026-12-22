import SwiftUI
import UIKit

/// What the panels that come up from the bar (search, the page menu) are made of: frosted glass over
/// the page, warmed towards the accent lower down. The page behind is dimmed by `pageDim`, which the
/// glass's depth was measured with.
final class PanelGlass: UIView {
    static let radius: CGFloat = 37
    static let pageDim: CGFloat = 0.16
    static let edgeColor = UIColor.white.withAlphaComponent(0.14)

    private let blur = UIVisualEffectView()
    /// Deepens the glass a little in dark mode, for white text to stand out on a white page's blur.
    private let tint = UIView()
    private let wash = AccentWash()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        for layer in [blur, tint, wash] {
            layer.frame = bounds
            layer.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            addSubview(layer)
        }
        color()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _: UITraitCollection) in self.color() }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    private func color() {
        // In dark mode the thinnest glass, so the page's own colours glow through it; the thicker ones
        // are a flat near-black. In light mode that would be too dark over a dark page for black text.
        let dark = traitCollection.userInterfaceStyle == .dark
        blur.effect = UIBlurEffect(style: dark ? .systemUltraThinMaterialDark : .systemMaterialLight)
        tint.backgroundColor = .black.withAlphaComponent(dark ? 0.1 : 0)
        let accent = UIColor(Color.accentColor).resolvedColor(with: traitCollection)
        wash.gradient?.colors = [accent.withAlphaComponent(0).cgColor, accent.withAlphaComponent(0.12).cgColor]
    }

    private final class AccentWash: UIView {
        override class var layerClass: AnyClass { CAGradientLayer.self }
        var gradient: CAGradientLayer? { layer as? CAGradientLayer }
    }
}

/// The glass behind a SwiftUI panel: rounded at the top, with its faint light edge.
struct PanelGlassBackground: UIViewRepresentable {
    func makeUIView(context: Context) -> PanelGlass {
        let glass = PanelGlass()
        glass.clipsToBounds = true
        glass.layer.cornerRadius = PanelGlass.radius
        glass.layer.cornerCurve = .continuous
        glass.layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        glass.layer.borderWidth = 0.5
        glass.layer.borderColor = PanelGlass.edgeColor.cgColor
        return glass
    }

    func updateUIView(_ glass: PanelGlass, context: Context) {}
}
