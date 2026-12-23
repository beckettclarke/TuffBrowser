import SwiftUI

/// Shown when no tab is open: Tuff's mark, faded into the background, or among the private tabs what they're for.
/// A tap opens the search.
struct StartScreen: View {
    @Environment(Browser.self) private var browser

    var body: some View {
        Group {
            if browser.isIncognito {
                VStack(spacing: 12) {
                    Image(systemName: "sunglasses.fill")
                        .font(.system(size: 46, weight: .medium))
                        .foregroundStyle(.secondary)
                    Text("Incognito").font(.title3.weight(.semibold))
                    Text("Tuff keeps no history of these tabs, and forgets their cookies and sign-ins once they’re closed.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 300)
                }
            } else {
                LogoMark()
                    .fill(Color.primary.opacity(0.1))
                    .frame(width: 140, height: 140 * LogoMark.size.height / LogoMark.size.width)
            }
        }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(.systemBackground))
            .contentShape(Rectangle())
            .onTapGesture { browser.openSearch() }
            .accessibilityElement()
            .accessibilityLabel(browser.isIncognito ? "Incognito. Search or enter an address" : "Search or enter an address")
            .accessibilityAddTraits(.isButton)
            // With no tabs there's no tab view, where it otherwise is.
            .overlay(alignment: .topTrailing) {
                if !browser.isWide { Button {
                    Haptics.tap()
                    browser.showsSettings = true
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 48, height: 48)
                        .contentShape(Circle())
                }
                .buttonStyle(PressScale())
                .accessibilityLabel("Settings")
                .padding(.trailing, 8) }
            }
    }
}
