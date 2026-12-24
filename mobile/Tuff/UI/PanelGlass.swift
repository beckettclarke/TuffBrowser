import SwiftUI
import UIKit

/// What the bar and the panels that come up from it (search, the page menu) are made of: frosted glass over
/// the page, tinted by the space's colour lower down; or, in the other styles (`BarStyle`), a flat colour. The page behind a panel is dimmed by `pageDim`, which the
/// glass's depth was measured with.
final class PanelGlass: UIView {
    static let radius: CGFloat = 37
    static let pageDim: CGFloat = 0.16
    /// How much of the space's colour there is at the bottom.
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
    private let spaceWash = Wash()
    /// The styles that aren't glass.
    private let fill = UIView()
    private var look = BarLook(wash: .clear)
    private weak var browser: Browser?
    private var onStyle: (UIUserInterfaceStyle) -> Void = { _ in }

    /// Takes the look `browser` asks for, and goes on taking it. `onStyle` is told whether what's on this has to
    /// be for a dark or a light surface.
    func follow(_ browser: Browser, onStyle: @escaping (UIUserInterfaceStyle) -> Void = { _ in }) {
        self.browser = browser
        self.onStyle = onStyle
        takeLook()
    }

    private func takeLook() {
        guard let browser else { return }
        let new = withObservationTracking { browser.barLook } onChange: { [weak self] in
            DispatchQueue.main.async { self?.takeLook() }
        }
        guard new != look else { return }
        look = new
        onStyle(new.style)
        UIView.animate(withDuration: window == nil ? 0 : 0.2, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) { self.color() }
    }

    /// Nothing but the view behind it. Can be animated, which its alpha can't: a blur under one doesn't blur.
    var isClear = false {
        didSet { if isClear != oldValue { color() } }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        for layer in [blur, tint, spaceWash, fill] {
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
        let clear = isClear || look.fill != nil
        fill.backgroundColor = look.fill
        fill.alpha = look.fill == nil || isClear ? 0 : 1
        spaceWash.alpha = clear ? 0 : 1
        blur.effect = clear ? nil : UIBlurEffect(style: dark ? .systemUltraThinMaterialDark : .systemMaterialLight)
        tint.backgroundColor = .black.withAlphaComponent(dark && !clear ? 0.1 : 0)
        let strength = look.washStrength * look.wash.cgColor.alpha
        spaceWash.gradient?.colors = [look.wash.withAlphaComponent(0).cgColor, look.wash.withAlphaComponent(strength).cgColor]
    }

    private final class Wash: UIView {
        override class var layerClass: AnyClass { CAGradientLayer.self }
        var gradient: CAGradientLayer? { layer as? CAGradientLayer }
    }
}
