import SwiftUI

/// What the tab view's shelf holds (swipe up for it: `TabSwitcherController`): the favourites in a grid, which
/// every space on the profile shares, and under it the space's own pinned tabs in a list, as in the desktop's
/// sidebar. Dragging one onto another moves it there, from the grid to the list and back too.
struct TabShelf: View {
    @Environment(Browser.self) private var browser
    static let inset: CGFloat = 20

    var body: some View {
        let favourites = browser.favourites, pinned = browser.pinned
        VStack(alignment: .leading, spacing: 22) {
            if favourites.isEmpty && pinned.isEmpty {
                empty
            }
            if !favourites.isEmpty {
                section("Favourites") {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 74), spacing: 10)], spacing: 10) {
                        ForEach(favourites) { FavouriteTile(site: $0) }
                    }
                }
            }
            if !pinned.isEmpty {
                section("Pinned") {
                    VStack(spacing: 4) {
                        ForEach(pinned) { PinnedRow(site: $0) }
                    }
                }
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, Self.inset)
        .frame(maxWidth: 560)
        .frame(maxWidth: .infinity)
        .id(browser.spaceID)
        .transition(.opacity)
        .animation(.easeOut(duration: 0.2), value: browser.spaceID)
    }

    private var empty: some View {
        VStack(spacing: 8) {
            Image(systemName: "pin").font(.system(size: 26, weight: .medium)).opacity(0.5)
            Text("Nothing pinned yet").font(.system(size: 17, weight: .semibold))
            Text("Open a page’s menu and tap Pin to keep it here.")
                .font(.system(size: 15))
                .opacity(0.6)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
        .accessibilityElement(children: .combine)
    }

    private func section(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.system(size: 14, weight: .semibold))
                .opacity(0.55)
                .accessibilityAddTraits(.isHeader)
            content()
        }
    }
}

private struct FavouriteTile: View {
    @Environment(Browser.self) private var browser
    let site: SavedSite

    var body: some View {
        let tab = browser.openTab(of: site)
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        Button {
            Haptics.tap()
            browser.showFromShelf(site)
        } label: {
            SiteIcon(url: site.url, size: 30)
                .frame(maxWidth: .infinity)
                .frame(height: 66)
                .background(.white.opacity(tab == nil ? 0.09 : 0.2), in: shape)
                .contentShape(shape)
        }
        .buttonStyle(PressScale(scale: 0.94))
        .savedSite(site, in: .favourites, tab: tab, shape: shape)
        .accessibilityLabel(site.displayTitle)
        .accessibilityValue(tab == nil ? "" : "Open")
    }
}

private struct PinnedRow: View {
    @Environment(Browser.self) private var browser
    let site: SavedSite

    var body: some View {
        let tab = browser.openTab(of: site)
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        HStack(spacing: 0) {
            Button {
                Haptics.tap()
                browser.showFromShelf(site)
            } label: {
                HStack(spacing: 13) {
                    SiteIcon(url: site.url, size: 24)
                    Text(site.displayTitle)
                        .font(.system(size: 17, weight: .medium))
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.leading, 14)
                .frame(height: 52)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if let tab {
                Button {
                    Haptics.thud()
                    browser.close(tab)
                } label: {
                    Image(systemName: "minus")
                        .font(.system(size: 13, weight: .bold))
                        .opacity(0.6)
                        .frame(width: 48, height: 52)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressScale())
                .accessibilityLabel("Close \(site.displayTitle)")
            }
        }
        .background(.white.opacity(tab == nil ? 0.05 : 0.15), in: shape)
        .savedSite(site, in: .pinned, tab: tab, shape: shape)
    }
}

private extension View {
    func savedSite(_ site: SavedSite, in place: SavedPlace, tab: WebTab?, shape: some Shape) -> some View {
        modifier(SavedSiteActions(site: site, place: place, tab: tab, shape: AnyShape(shape)))
    }
}

/// Touch and hold for the menu, or to drag it.
private struct SavedSiteActions: ViewModifier {
    @Environment(Browser.self) private var browser
    let site: SavedSite
    let place: SavedPlace
    let tab: WebTab?
    let shape: AnyShape
    @State private var targeted = false

    func body(content: Content) -> some View {
        content
            .overlay(shape.stroke(.white.opacity(targeted ? 0.7 : 0), lineWidth: 2))
            .contentShape(.contextMenuPreview, shape)
            .contentShape(.dragPreview, shape)
            .contextMenu { menu }
            .draggable(site.id.uuidString)
            .dropDestination(for: String.self) { dropped, _ in
                guard let id = dropped.first.flatMap(UUID.init(uuidString:)), browser.place(of: id) != nil else { return false }
                Haptics.select()
                withAnimation(.snappy(duration: 0.25)) { browser.moveSaved(id, to: place, before: site.id) }
                return true
            } isTargeted: { targeted = $0 }
    }

    @ViewBuilder
    private var menu: some View {
        if let tab {
            if tab.url != site.url {
                Button("Back to \(place == .pinned ? "Pinned Page" : "Favourite")", systemImage: "arrow.uturn.backward") {
                    tab.load(site.url)
                    browser.showFromShelf(site)
                }
            }
            Button("Close Tab", systemImage: "minus") { browser.close(tab) }
        }
        Button("Copy Link", systemImage: "link") { UIPasteboard.general.url = site.url }
        Section {
            switch place {
            case .pinned:
                Button("Add to Favourites", systemImage: "star") { browser.moveSaved(site.id, to: .favourites) }
                Button("Unpin", systemImage: "pin.slash") { browser.unsave(site.id) }
            case .favourites:
                Button("Pin to \(browser.space.name)", systemImage: "pin") { browser.moveSaved(site.id, to: .pinned) }
                Button("Remove from Favourites", systemImage: "star.slash") { browser.unsave(site.id) }
            }
        }
    }
}
