import SwiftUI

/// Shown when no tab is open: Tuff's mark, faded into the background. A tap opens the search.
struct StartScreen: View {
    @Environment(Browser.self) private var browser

    var body: some View {
        LogoMark()
            .fill(Color.primary.opacity(0.1))
            .frame(width: 140, height: 140 * LogoMark.size.height / LogoMark.size.width)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(.systemBackground))
            .contentShape(Rectangle())
            .onTapGesture { browser.openSearch() }
            .accessibilityElement()
            .accessibilityLabel("Search or enter an address")
            .accessibilityAddTraits(.isButton)
    }
}
