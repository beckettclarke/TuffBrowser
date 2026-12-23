import SwiftUI

/// The horizontal layout's tabs: the space to its left, then favourites and pinned tabs as their icons, and the open
/// tabs, as wide as there's room for.
struct TabStrip: View {
    @Environment(Browser.self) private var browser

    static let height: CGFloat = 46
    private static let iconWidth: CGFloat = 42

    var body: some View {
        HStack(spacing: 6) {
            SpaceMenuButton()
            GeometryReader { geometry in
                let saved = browser.favourites + browser.pinned, tabs = browser.openTabs
                let room = geometry.size.width - CGFloat(saved.count) * (Self.iconWidth + 4) - (saved.isEmpty ? 0 : 13)
                let width = min(240, max(130, room / CGFloat(max(tabs.count, 1)) - 4))
                ScrollViewReader { scroller in
                    ScrollView(.horizontal) {
                        HStack(spacing: 4) {
                            ForEach(browser.favourites) { SavedTab(site: $0, place: .favourites, width: Self.iconWidth) }
                            ForEach(browser.pinned) { SavedTab(site: $0, place: .pinned, width: Self.iconWidth) }
                            if !saved.isEmpty { Divider().frame(height: 22).padding(.horizontal, 4) }
                            ForEach(tabs) { StripTab(tab: $0, selected: $0.id == browser.selectedID).frame(width: width).id($0.id) }
                            Color.clear
                                .frame(width: 40, height: TabRow.height)
                                .contentShape(Rectangle())
                                .takesTabs { browser.dropAmongTabs($0, before: nil) } isTargeted: { _ in }
                        }
                        .frame(minHeight: geometry.size.height)
                        .animation(.snappy(duration: 0.24), value: tabs.map(\.id))
                    }
                    .scrollIndicators(.hidden)
                    .scrollEdgeEffectHidden()
                    .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                    .onChange(of: browser.selectedID, initial: true) { _, id in
                        if let id { withAnimation(.snappy(duration: 0.24)) { scroller.scrollTo(id) } }
                    }
                }
            }
        }
        .padding(.horizontal, WideRoot.margin)
        .modifier(BesideWindowControls())
        .frame(height: Self.height)
    }
}

private struct StripTab: View {
    @Environment(Browser.self) private var browser
    let tab: WebTab
    let selected: Bool
    @State private var targeted = false

    var body: some View {
        HStack(spacing: 0) {
            Button {
                Haptics.tap()
                browser.showPage(tab)
            } label: {
                HStack(spacing: 9) {
                    TabIcon(tab: tab, size: 18)
                    Text(tab.displayTitle)
                        .font(.system(size: 14, weight: .medium))
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.leading, 11)
                .frame(height: TabRow.height)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
            CloseTabButton(tab: tab, width: 32).opacity(selected ? 0.7 : 0.35)
        }
        .background(Color.primary.opacity(selected ? 0.12 : 0.04), in: TabRow.shape)
        .contentShape(.hoverEffect, TabRow.shape)
        .hoverEffect(.highlight)
        .overlay(alignment: .leading) { Capsule().fill(Color.accentColor).frame(width: 2).opacity(targeted ? 1 : 0) }
        .contentShape(.contextMenuPreview, TabRow.shape)
        .contentShape(.dragPreview, TabRow.shape)
        .contextMenu { TabMenu(tab: tab).environment(browser) }
        .dragsTab(DraggedTab(id: tab.id, url: tab.url))
        .takesTabs { browser.dropAmongTabs($0, before: tab.id) } isTargeted: { targeted = $0 }
    }
}

/// A favourite or pinned tab.
private struct SavedTab: View {
    @Environment(Browser.self) private var browser
    let site: SavedSite
    let place: SavedPlace
    let width: CGFloat

    var body: some View {
        let tab = browser.openTab(of: site), selected = tab != nil && tab?.id == browser.selectedID
        Button {
            Haptics.tap()
            browser.showFromShelf(site)
        } label: {
            SiteIcon(url: site.url, size: 20)
                .opacity(tab == nil ? 0.6 : 1)
                .frame(width: width, height: TabRow.height)
                .background(Color.primary.opacity(selected ? 0.14 : 0.04), in: TabRow.shape)
                .contentShape(.hoverEffect, TabRow.shape)
                .contentShape(Rectangle())
                .hoverEffect(.highlight)
        }
        .buttonStyle(PressScale(scale: 0.94))
        .savedSite(site, in: place, tab: tab, shape: TabRow.shape)
        .accessibilityLabel(site.displayTitle)
        .accessibilityValue(tab == nil ? "" : "Open")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// The showing space, and the others behind it.
private struct SpaceMenuButton: View {
    @Environment(Browser.self) private var browser

    var body: some View {
        let incognito = browser.isIncognito
        Menu {
            ForEach(browser.spaces) { space in
                Button {
                    browser.switchSpace(to: space.id)
                } label: {
                    Label(space.name, systemImage: !incognito && space.id == browser.spaceID ? "checkmark" : space.icon)
                }
            }
            Button("Incognito", systemImage: incognito ? "checkmark" : "sunglasses") { browser.setIncognito(true) }
            Section {
                if !incognito {
                    Button("Edit “\(browser.space.name)”…", systemImage: "pencil") { browser.editedSpace = SpaceDraft(space: browser.space, isNew: false) }
                }
                Button("New Space…", systemImage: "plus") { browser.startSpace() }
            }
        } label: {
            HStack(spacing: 7) {
                Image(systemName: incognito ? "sunglasses.fill" : browser.space.icon).font(.system(size: 14, weight: .semibold))
                Text(incognito ? "Incognito" : browser.space.name)
                    .font(.system(size: 14, weight: .semibold))
                    .lineLimit(1)
                    .frame(maxWidth: 140)
                    .fixedSize()
                Image(systemName: "chevron.down").font(.system(size: 10, weight: .bold)).opacity(0.5)
            }
            .foregroundStyle(PanelInk.icon)
            .padding(.horizontal, 11)
            .frame(height: TabRow.height)
            .contentShape(.hoverEffect, TabRow.shape)
            .contentShape(Rectangle())
            .hoverEffect(.highlight)
        }
        .buttonStyle(PressScale(scale: 0.96))
        .accessibilityLabel("\(incognito ? "Incognito" : browser.space.name), current space")
    }
}

/// The profile's bookmarks, those not in a folder first to hand and the folders as menus.
struct BookmarksBar: View {
    @Environment(Browser.self) private var browser

    var body: some View {
        let items = BookmarkStore.shared.items(for: browser.space.profileID).filter { !$0.isSeparator }
        ScrollView(.horizontal) {
            HStack(spacing: 2) {
                if items.isEmpty {
                    Text("Bookmarks you add show here").font(.system(size: 13)).foregroundStyle(PanelInk.typed).padding(.horizontal, 10)
                }
                ForEach(items) { item in
                    if let url = item.url {
                        Button {
                            Haptics.tap()
                            open(url)
                        } label: {
                            label(item.displayTitle) { SiteIcon(url: url, size: 16) }
                        }
                        .buttonStyle(PressScale(scale: 0.96))
                        .contextMenu {
                            Button("Open in New Tab", systemImage: "plus.square.on.square") { browser.showPage(url) }
                            Button("Open in Background", systemImage: "square.stack") { browser.takeIn(url) }
                            Button("Copy Link", systemImage: "link") { UIPasteboard.general.url = url }
                            Button("Edit…", systemImage: "pencil") { browser.openSettings(to: .bookmarks(nil), .bookmark(item.id)) }
                        }
                        .dragsTab(DraggedTab(url: url))
                    } else {
                        Menu { FolderItems(items: item.children, open: open) } label: {
                            label(item.displayTitle) { Image(systemName: "folder.fill").font(.system(size: 13)).foregroundStyle(PanelInk.typed) }
                        }
                        .buttonStyle(PressScale(scale: 0.96))
                    }
                }
            }
            .padding(.horizontal, WideRoot.margin)
        }
        .scrollIndicators(.hidden)
        .scrollEdgeEffectHidden()
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .frame(height: 36)
        .padding(.bottom, 4)
    }

    /// In the showing tab, as on the Mac.
    private func open(_ url: URL) {
        if let tab = browser.selectedTab { tab.load(url) } else { browser.showPage(url) }
    }

    private func label(_ title: String, @ViewBuilder icon: () -> some View) -> some View {
        HStack(spacing: 6) {
            icon()
            Text(title)
                .font(.system(size: 13, weight: .medium))
                .lineLimit(1)
                .frame(maxWidth: 160)
                .fixedSize()
        }
        .foregroundStyle(.primary)
        .padding(.horizontal, 10)
        .frame(height: 34)
        .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: 9, style: .continuous))
        .contentShape(Rectangle())
        .hoverEffect(.highlight)
    }

    private struct FolderItems: View {
        let items: [Bookmark]
        let open: (URL) -> Void

        var body: some View {
            ForEach(items) { item in
                if item.isSeparator {
                    Divider()
                } else if let url = item.url {
                    Button(item.displayTitle) { open(url) }
                } else {
                    Menu(item.displayTitle, systemImage: "folder") { AnyView(FolderItems(items: item.children, open: open)) }
                }
            }
        }
    }
}
