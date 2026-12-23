import SwiftUI
import UIKit

/// What the bar and the panels that come up from it (search, the page menu) are made of: frosted glass over
/// the page, warmed towards the accent lower down. The page behind a panel is dimmed by `pageDim`, which the
/// glass's depth was measured with.
final class PanelGlass: UIView {
    static let radius: CGFloat = 37
    static let pageDim: CGFloat = 0.16
    /// How much of the accent there is at the bottom.
    static let wash: CGFloat = 0.12
    /// Over the glass of the bar, whose page isn't dimmed: without it, in dark mode on a white page, the
    /// bar is a paler grey than the panels. (The light glass hardly shows the difference.)
    static let barShade = Color(UIColor { $0.userInterfaceStyle == .dark ? .black.withAlphaComponent(pageDim) : .clear })
    /// Around the page behind the search, and the cards in the tab view. A blue near-black: pure black was a
    /// hard cut against the page and the glass.
    static let surround = UIColor(red: 0.08, green: 0.075, blue: 0.125, alpha: 1)
    static let edgeColor = UIColor.white.withAlphaComponent(0.14)

    private let blur = UIVisualEffectView()
    /// Deepens the glass a little in dark mode, for white text to stand out on a white page's blur.
    private let tint = UIView()
    private let accentWash = AccentWash()

    /// Nothing but the view behind it. Can be animated, which its alpha can't: a blur under one doesn't blur.
    var isClear = false {
        didSet { if isClear != oldValue { color() } }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        for layer in [blur, tint, accentWash] {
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
        accentWash.alpha = isClear ? 0 : 1
        blur.effect = isClear ? nil : UIBlurEffect(style: dark ? .systemUltraThinMaterialDark : .systemMaterialLight)
        tint.backgroundColor = .black.withAlphaComponent(dark && !isClear ? 0.1 : 0)
        let accent = UIColor(Color.accentColor).resolvedColor(with: traitCollection)
        accentWash.gradient?.colors = [accent.withAlphaComponent(0).cgColor, accent.withAlphaComponent(Self.wash).cgColor]
    }

    private final class AccentWash: UIView {
        override class var layerClass: AnyClass { CAGradientLayer.self }
        var gradient: CAGradientLayer? { layer as? CAGradientLayer }
    }
}
