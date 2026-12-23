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
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: inSidebar ? 54 : 74), spacing: inSidebar ? 6 : 10)], spacing: inSidebar ? 6 : 10) {
                        ForEach(favourites) { FavouriteTile(site: $0) }
                    }
                }
            }
            if !pinned.isEmpty {
                section("Pinned") {
                    VStack(spacing: inSidebar ? 2 : 4) {
                        PinnedRows(items: pinned)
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

/// A pinned list, or what's in one of its folders.
private struct PinnedRows: View {
    let items: [PinnedItem]
    var depth = 0

    var body: some View {
        ForEach(items) { item in
            switch item {
            case .site(let site):
                PinnedRow(site: site).padding(.leading, CGFloat(min(depth, 4)) * 18)
            case .folder(let folder):
                FolderRow(folder: folder).padding(.leading, CGFloat(min(depth, 4)) * 18)
                if folder.isOpen { AnyView(PinnedRows(items: folder.items, depth: depth + 1)) }
            }
        }
    }
}

private struct FolderRow: View {
    @Environment(Browser.self) private var browser
    @Environment(\.inSidebar) private var inSidebar
    let folder: SavedFolder
    @State private var targeted = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        Button {
            Haptics.select()
            withAnimation(.snappy(duration: 0.25)) { browser.updateFolder(folder.id) { $0.isOpen.toggle() } }
        } label: {
            HStack(spacing: inSidebar ? 11 : 13) {
                Image(systemName: folder.icon ?? "folder.fill")
                    .font(.system(size: inSidebar ? 14 : 17, weight: .medium))
                    .opacity(0.8)
                    .frame(width: inSidebar ? 20 : 24)
                Text(folder.name)
                    .font(.system(size: inSidebar ? 15 : 17, weight: .medium))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .bold))
                    .opacity(0.5)
                    .rotationEffect(.degrees(folder.isOpen ? 90 : 0))
            }
            .padding(.horizontal, inSidebar ? 10 : 14)
            .frame(height: inSidebar ? TabRow.height : 52)
            .background(Color.primary.opacity(inSidebar ? 0 : 0.05), in: shape)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay(shape.stroke(Color.primary.opacity(targeted ? 0.7 : 0), lineWidth: 2))
        .contentShape(.contextMenuPreview, shape)
        .contentShape(.dragPreview, shape)
        .contextMenu {
            Button("Rename…", systemImage: "pencil") { Task { await rename() } }
            Section {
                Button("Remove Folder", systemImage: "folder.badge.minus") { browser.deleteFolder(folder.id, keepingTabs: true) }
                Button("Delete Folder and Tabs…", systemImage: "trash", role: .destructive) { Task { await delete() } }
            }
        }
        .dragsTab(DraggedTab(id: folder.id))
        .takesTabs { browser.drop($0, intoFolder: folder.id) } isTargeted: { targeted = $0 }
        .accessibilityLabel("\(folder.name), folder")
        .accessibilityValue(folder.isOpen ? "Open" : "Closed")
    }

    private func rename() async {
        let answer = await PromptPresenter.ask(Prompt(symbol: folder.icon ?? "folder.fill", title: "Rename Folder", confirmTitle: "Rename",
                                                      fields: [.init(placeholder: "Folder", text: folder.name)]))
        guard answer.confirmed, let name = answer.fields.first?.trimmed, !name.isEmpty else { return }
        browser.updateFolder(folder.id) { $0.name = name }
    }

    private func delete() async {
        let count = folder.items.sites.count
        if count > 0 {
            guard await PromptPresenter.present(Prompt(
                symbol: "trash.fill", title: "Delete “\(folder.name)”?",
                message: "The \(count == 1 ? "pinned tab" : "\(count) pinned tabs") in it will be deleted too. This can’t be undone.",
                confirmTitle: "Delete", destructive: true)) else { return }
        }
        browser.deleteFolder(folder.id, keepingTabs: false)
    }
}

private struct PinnedRow: View {
    @Environment(Browser.self) private var browser
    @Environment(\.inSidebar) private var inSidebar
    let site: SavedSite

    var body: some View {
        let tab = browser.openTab(of: site)
        let shape = RoundedRectangle(cornerRadius: inSidebar ? 12 : 16, style: .continuous)
        let selected = inSidebar && tab != nil && tab?.id == browser.selectedID, height = inSidebar ? TabRow.height : 52
        HStack(spacing: 0) {
            Button {
                Haptics.tap()
                browser.showFromShelf(site)
            } label: {
                HStack(spacing: inSidebar ? 11 : 13) {
                    SiteIcon(url: site.url, size: inSidebar ? 20 : 24)
                    Text(site.displayTitle)
                        .font(.system(size: inSidebar ? 15 : 17, weight: .medium))
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.leading, inSidebar ? 10 : 14)
                .frame(height: height)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if let tab {
                Button {
                    Haptics.thud()
                    browser.close(tab)
                } label: {
                    Image(systemName: "minus")
                        .font(.system(size: inSidebar ? 11 : 13, weight: .bold))
                        .opacity(0.6)
                        .frame(width: inSidebar ? 38 : 48, height: height)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressScale())
                .accessibilityLabel("Close \(site.displayTitle)")
            }
        }
        .background(Color.primary.opacity(inSidebar ? (selected ? 0.12 : 0) : tab == nil ? 0.05 : 0.15), in: shape)
        .contentShape(.hoverEffect, shape)
        .hoverEffect(.highlight)
        .savedSite(site, in: .pinned, tab: tab, shape: shape)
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
            let folders = browser.space.items.folders
            Menu("Move to Folder", systemImage: "folder") {
                ForEach(folders) { folder in
                    Button(folder.name, systemImage: folder.icon ?? "folder") { browser.move(site.id, intoFolder: folder.id) }
                }
                Button("New Folder…", systemImage: "folder.badge.plus") { Task { await makeFolder() } }
            }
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
