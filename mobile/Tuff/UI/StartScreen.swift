import SwiftUI

/// Shown when no tab is open: Tuff's mark in iron filings, which a finger pushes aside. A tap beside
/// it opens the search.
struct StartScreen: View {
    /// The top of its background, for the strip under the status bar.
    static let topColor = Color(white: 0.105)

    @Environment(Browser.self) private var browser
    /// The bottom bar's height: the mark is centred in what's above it.
    let barHeight: CGFloat

    var body: some View {
        ZStack {
            LinearGradient(colors: [Self.topColor, Color(white: 0.03)], startPoint: .top, endPoint: .bottom)
            FilingsHost(barHeight: barHeight) { browser.openSearch() }
        }
        .ignoresSafeArea()
    }
}

private struct FilingsHost: UIViewRepresentable {
    let barHeight: CGFloat
    let search: () -> Void

    func makeUIView(context: Context) -> FilingsView {
        let view = FilingsView()
        view.isAccessibilityElement = true
        view.accessibilityLabel = "Search or enter an address"
        view.accessibilityTraits = .button
        return view
    }

    func updateUIView(_ view: FilingsView, context: Context) {
        view.barHeight = barHeight
        view.search = search
    }
}
