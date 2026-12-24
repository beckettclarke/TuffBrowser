import SwiftUI

/// Shown when no tab is open: what the user chose to have there (Settings), or else Tuff's mark, faded into the background;
/// among the private tabs what they're for. A tap beside that opens the search.
struct StartScreen: View {
    @Environment(Browser.self) private var browser
    @Environment(\.colorScheme) private var scheme

    /// How far its background goes on above it, behind the status bar.
    var reachAbove: CGFloat = 0

    private var background: StartBackground { browser.startBackground }

    private var hasSites: Bool {
        let settings = browser.settings
        return settings.startShowsPins && !browser.quickSites.isEmpty || settings.startShowsClosed && !browser.closedTabs.isEmpty
            || settings.startShowsDevices && Sync.devices.contains { !$0.tabs.isEmpty }
    }

    @ViewBuilder
    private var backdrop: some View {
        switch background {
        case .plain: Color(.systemBackground)
        case .space:
            LinearGradient(colors: [Color(browser.chrome), Color(browser.space.tint).mix(with: Color(browser.chrome), by: 0.45)], startPoint: .top, endPoint: .bottom)
        case .photo:
            Color.black.overlay {
                if let image = StartPhoto.shared.image { Image(uiImage: image).resizable().scaledToFill() }
            }
            .overlay(Color.black.opacity(0.25))
            .clipped()
        }
    }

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
            } else if hasSites {
                StartSites()
            } else {
                LogoMark()
                    .fill(Color.primary.opacity(background == .photo ? 0.35 : 0.1))
                    .frame(width: 140, height: 140 * LogoMark.size.height / LogoMark.size.width)
            }
        }
            .allowsHitTesting(!browser.isIncognito && hasSites)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                backdrop
                    .padding(.top, -reachAbove)
                    .contentShape(Rectangle())
                    .onTapGesture { browser.openSearch() }
                    .accessibilityElement()
                    .accessibilityLabel(browser.isIncognito ? "Incognito. Search or enter an address" : "Search or enter an address")
                    .accessibilityAddTraits(.isButton)
            }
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
            // Over a photo, whatever the theme.
            .environment(\.colorScheme, background == .photo ? .dark : scheme)
    }
}

extension Browser {
    /// The start screen's as things are: plain until there's a photo.
    var startBackground: StartBackground {
        let chosen = settings.startBackground
        return isIncognito || (chosen == .photo && StartPhoto.shared.image == nil) ? .plain : chosen
    }
}

/// The start screen's sites: the pinned tabs, those closed last and other devices' tabs.
private struct StartSites: View {
    @Environment(Browser.self) private var browser

    var body: some View {
        let settings = browser.settings
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                if settings.startShowsPins, !browser.quickSites.isEmpty {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 58, maximum: 90), spacing: 10)], spacing: 10) {
                        ForEach(browser.quickSites) { site in
                            SavedTile(site: site, place: browser.place(of: site.id) ?? .favourites)
                        }
                    }
                }
                if settings.startShowsClosed, !browser.closedTabs.isEmpty {
                    section("Recently Closed") {
                        ForEach(browser.closedTabs.suffix(5).reversed(), id: \.id) { tab in
                            row(tab.url, tab.title) { browser.reopenClosedTab(tab.id) }
                        }
                    }
                }
                if settings.startShowsDevices {
                    ForEach(Sync.devices.filter { !$0.tabs.isEmpty }) { device in
                        section(device.name) {
                            ForEach(Array(device.tabs.prefix(5).enumerated()), id: \.offset) { _, tab in
                                row(tab.url, tab.title) { browser.showPage(tab.url) }
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: 560)
            .padding(.horizontal, 20)
            .padding(.top, 60)
            // Clear of the bar.
            .padding(.bottom, 120)
            .frame(maxWidth: .infinity)
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize)
    }

    private func section(_ title: String, @ViewBuilder rows: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.leading, 14)
                .accessibilityAddTraits(.isHeader)
            VStack(spacing: 0) { rows() }
                .padding(.vertical, 4)
                .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
    }

    private func row(_ url: URL, _ title: String, open: @escaping () -> Void) -> some View {
        Button {
            Haptics.tap()
            open()
        } label: {
            HStack(spacing: 12) {
                SiteIcon(url: url, size: 22)
                Text(title.isEmpty ? url.displayHost : title)
                    .font(.system(size: 16, weight: .medium))
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)
            .frame(height: 46)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressScale(scale: 0.98))
    }
}
