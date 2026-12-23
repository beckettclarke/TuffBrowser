import SwiftUI

extension EnvironmentValues {
    /// The shelf is in the wide layout's sidebar: smaller, without headings, and the showing page's marked.
    @Entry var inSidebar = false
}

/// What the tab view's shelf holds (swipe up for it: `TabSwitcherController`): the favourites in a grid, which
/// every space on the profile shares, and under it the space's own pinned tabs in a list, as in the desktop's
/// sidebar, where it's used too (`WideSidebar`). Dragging one onto another moves it there, from the grid to the list and back too.
struct TabShelf: View {
    @Environment(Browser.self) private var browser
    @Environment(\.inSidebar) private var inSidebar
    static let inset: CGFloat = 20

    var body: some View {
        let favourites = browser.favourites, pinned = browser.pinnedItems
        VStack(alignment: .leading, spacing: inSidebar ? 10 : 22) {
            if favourites.isEmpty && pinned.isEmpty {
                empty
            }
            if !favourites.isEmpty {
                section("Favourites") {
                    LazyVGrid(columns: columns(for: favourites.count), spacing: inSidebar ? 6 : 10) {
                        ForEach(favourites) { FavouriteTile(site: $0) }
                    }
                }
            }
            if !pinned.isEmpty {
                section("Pinned") {
                    VStack(spacing: inSidebar ? 2 : 4) {
                        PinnedRows(items: pinned, space: browser.space)
                    }
                }
            }
        }
        .foregroundStyle(.primary)
        .padding(.horizontal, inSidebar ? 10 : Self.inset)
        .frame(maxWidth: 560)
        .frame(maxWidth: .infinity)
        .id(browser.spaceID)
        .transition(.opacity)
        .animation(.easeOut(duration: 0.2), value: browser.spaceID)
    }

    /// In the sidebar as many as make even rows, as on the desktop: six are three and three, not four and two.
    private func columns(for count: Int) -> [GridItem] {
        guard inSidebar else { return [GridItem(.adaptive(minimum: 74), spacing: 10)] }
        return Array(repeating: GridItem(.flexible(), spacing: 6), count: count <= 4 ? max(count, 1) : min(4, (count + 1) / 2))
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
            if !inSidebar {
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                    .opacity(0.55)
                    .accessibilityAddTraits(.isHeader)
            }
            content()
        }
    }
}

private struct FavouriteTile: View {
    @Environment(Browser.self) private var browser
    @Environment(\.inSidebar) private var inSidebar
    let site: SavedSite

    var body: some View {
        let tab = browser.openTab(of: site)
        let shape = RoundedRectangle(cornerRadius: inSidebar ? 13 : 20, style: .continuous)
        let selected = inSidebar && tab != nil && tab?.id == browser.selectedID
        Button {
            Haptics.tap()
            browser.showFromShelf(site)
        } label: {
            SiteIcon(url: site.url, size: inSidebar ? 22 : 30)
                .frame(maxWidth: .infinity)
                .frame(height: inSidebar ? 46 : 66)
                .background(Color.primary.opacity(inSidebar ? (selected ? 0.18 : 0.07) : tab == nil ? 0.09 : 0.2), in: shape)
                .contentShape(shape)
                .hoverEffect(.highlight)
        }
        .buttonStyle(PressScale(scale: 0.94))
        .savedSite(site, in: .favourites, tab: tab, shape: shape)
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
            if tab.url != site.url {
                Button("Back to \(place == .pinned ? "Pinned Page" : "Favourite")", systemImage: "arrow.uturn.backward") {
                    tab.load(site.url)
                    browser.showFromShelf(site)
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
            case .favourites:
                Button("Pin to \(browser.space.name)", systemImage: "pin") { browser.moveSaved(site.id, to: .pinned) }
                Button("Remove from Favourites", systemImage: "star.slash") { browser.unsave(site.id) }
            }
        }
    }

    private func rename() async {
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
