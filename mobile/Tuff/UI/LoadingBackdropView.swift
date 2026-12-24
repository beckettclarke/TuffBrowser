import SwiftUI
import UIKit

/// What a new page's place shows until it has drawn something (`WebTab.awaitingFirstPaint`), instead of WebKit's
/// blank white.
struct LoadingBackdropView: View {
    @Environment(Browser.self) private var browser
    let backdrop: LoadingBackdrop
    var progress: Double = 0
    var logoWidth: CGFloat = 120
    /// A sample in Settings: `logoFill` loops instead of following a load.
    var preview = false

    var body: some View {
        ZStack {
            Color(browser.color(of: backdrop))
            if backdrop.showsLogo {
                LoadingLogo(style: backdrop, tint: browser.space.tint, preview: preview, progress: progress)
                    .frame(width: logoWidth, height: logoWidth * LogoMark.size.height / LogoMark.size.width)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

extension Browser {
    func color(of backdrop: LoadingBackdrop) -> UIColor {
        switch backdrop {
        case .blank: .systemBackground
        case .color: PageColor.color(hex: settings.loadingColor) ?? .systemBackground
        default: isIncognito ? .systemBackground : space.surface(strength: settings.tintStrength)
        }
    }
}

private struct LoadingLogo: UIViewRepresentable {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let style: LoadingBackdrop
    let tint: UIColor
    let preview: Bool
    let progress: Double

    func makeUIView(context: Context) -> LoadingLogoView { LoadingLogoView() }

    func updateUIView(_ view: LoadingLogoView, context: Context) {
        view.color = { traits in
            .init(style: style, tint: tint.cgColor, label: UIColor.label.resolvedColor(with: traits).cgColor,
                  animated: !reduceMotion, preview: preview)
        }
        view.logo.progress = progress
    }
}

private final class LoadingLogoView: UIView {
    let logo = LoadingLogoLayer()
    var color: ((UITraitCollection) -> LoadingLogoLayer.Look)? {
        didSet { logo.look = color?(traitCollection) }
    }

    init() {
        super.init(frame: .zero)
        logo.mark = { LogoMark().path(in: $0).cgPath }
        layer.addSublayer(logo)
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _: UITraitCollection) in
            self.logo.look = self.color?(self.traitCollection)
        }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        logo.frame = bounds
        CATransaction.commit()
    }
}
