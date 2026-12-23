import SwiftUI

/// What the tab view's shelf holds (swipe up for it: `TabSwitcherController`): the sidebar, as the desktop and the wide
/// layout have it. The favourites stay put while the spaces' pages slide under them.
struct TabShelf: View {
    @Environment(Browser.self) private var browser
    /// Room for the handle.
    static let top: CGFloat = 38

    var body: some View {
        VStack(spacing: 8) {
            if !browser.favourites.isEmpty { FavouritesGrid().padding(.horizontal, 10) }
            SpacePager(shown: browser.sidebarID)
        }
        .foregroundStyle(.primary)
        .padding(.top, Self.top)
        .padding(.horizontal, 6)
        .frame(maxWidth: 560)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .animation(.snappy(duration: 0.24), value: browser.favourites.map(\.id))
    }
}

struct FavouritesGrid: View {
    @Environment(Browser.self) private var browser

    var body: some View {
        let favourites = browser.favourites
        LazyVGrid(columns: columns(for: favourites.count), spacing: 6) {
            ForEach(favourites) { SavedTile(site: $0, place: .favourites) }
        }
    }

    /// As many as make even rows, as on the desktop: six are three and three, not four and two.
    private func columns(for count: Int) -> [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 6), count: count <= 4 ? max(count, 1) : min(4, (count + 1) / 2))
    }
}

/// A page that's kept, as its icon.
struct SavedTile: View {
    @Environment(Browser.self) private var browser
    let site: SavedSite
    let place: SavedPlace

    var body: some View {
        let tab = browser.openTab(of: site)
        let shape = RoundedRectangle(cornerRadius: 13, style: .continuous)
        let selected = tab != nil && tab?.id == browser.selectedID
        Button {
            Haptics.tap()
            browser.showFromShelf(site)
        } label: {
            SiteIcon(url: site.url, size: 22)
                .frame(maxWidth: .infinity)
                .frame(height: 46)
                .background(Color.primary.opacity(selected ? 0.18 : 0.07), in: shape)
                .contentShape(shape)
                .hoverEffect(.highlight)
        }
        .buttonStyle(PressScale(scale: 0.94))
        .savedSite(site, in: place, tab: tab, shape: shape)
        .accessibilityLabel(site.displayTitle)
        .accessibilityValue(tab == nil ? "" : "Open")
    }
}

extension View {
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
            .overlay(shape.stroke(Color.primary.opacity(targeted ? 0.7 : 0), lineWidth: 2))
            .contentShape(.contextMenuPreview, shape)
            .contentShape(.dragPreview, shape)
            .contextMenu { menu }
            .dragsTab(DraggedTab(id: site.id, url: site.url))
            .takesTabs { browser.drop($0, in: place, before: site.id) } isTargeted: { targeted = $0 }
    }

    @ViewBuilder
    private var menu: some View {
        if let tab {
            if browser.hasLeft(site, in: tab) {
                Button("Back to \(place == .favourites ? "Favourite" : "Pinned Page")", systemImage: "arrow.uturn.backward") {
                    browser.goBack(to: site, in: tab)
                }
            }
            Button("Close Tab", systemImage: "minus") { browser.close(tab) }
        }
        Button("Copy Link", systemImage: "link") { UIPasteboard.general.url = site.url }
        Button("Rename…", systemImage: "pencil") { Task { await rename() } }
        if place == .pinned {
            Menu("Move to Folder", systemImage: "folder") {
                FolderChoices(of: site.id)
                Button("New Folder…", systemImage: "folder.badge.plus") { Task { await makeFolder() } }
            }
            MoveOutItems(id: site.id)
        }
        Section {
            switch place {
            case .pinned:
                Button("Add to Favourites", systemImage: "star") { browser.moveSaved(site.id, to: .favourites) }
                Button("Unpin", systemImage: "pin.slash") { browser.unsave(site.id) }
            case .own:
                Button("Unpin", systemImage: "pin.slash") { browser.unsave(site.id) }
            case .favourites:
                Button("Pin to \(browser.space.name)", systemImage: "pin") { browser.moveSaved(site.id, to: .pinned) }
                Button("Remove from Favourites", systemImage: "star.slash") { browser.unsave(site.id) }
            }
        }
    }

    private func rename() async {
        // The search panel would be left with its keyboard gone to the card.
        browser.closePanel()
        let answer = await PromptPresenter.ask(Prompt(symbol: "pencil", title: "Rename “\(site.displayTitle)”", confirmTitle: "Rename",
                                                      fields: [.init(placeholder: site.title.isEmpty ? site.url.displayHost : site.title, text: site.displayTitle)]))
        if answer.confirmed { browser.rename(site, to: answer.fields.first ?? "") }
    }

    private func makeFolder() async {
        let answer = await PromptPresenter.ask(Prompt(symbol: "folder.fill", title: "New Folder", confirmTitle: "Make Folder",
                                                      fields: [.init(placeholder: "Folder name")]))
        if answer.confirmed { browser.makeFolder(named: answer.fields.first ?? "", around: site.id) }
    }
}
