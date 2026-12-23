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
    private let logo = LoadingLogoLayer()
    private var style = LoadingBackdrop.blank
    private var tint: NSColor = .controlAccentColor
    private var animated = true
    private var preview = false
    private var progressObservation: NSKeyValueObservation?
    private weak var observed: WKWebView?

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        logo.mark = { TuffLogoShape().path(in: $0).cgPath }
        wantsLayer = true
        layer?.addSublayer(logo)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(style: LoadingBackdrop, tint: NSColor, animated: Bool, preview: Bool) {
        self.style = style
        self.tint = tint
        self.animated = animated
        self.preview = preview
        color()
    }

    func follow(_ webView: WKWebView?) {
        guard webView !== observed else { return }
        observed = webView
        progressObservation = webView?.observe(\.estimatedProgress, options: [.initial, .new]) { [weak self] view, _ in
            let value = view.estimatedProgress
            DispatchQueue.main.async { self?.logo.progress = value }
        }
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        logo.frame = bounds
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        color()
    }

    /// The text colour is this view's appearance's.
    private func color() {
        var label = NSColor.labelColor.cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance { label = NSColor.labelColor.cgColor }
        logo.look = .init(style: style, tint: (tint.usingColorSpace(.deviceRGB) ?? tint).cgColor, label: label,
                          animated: animated, preview: preview)
    }
}
