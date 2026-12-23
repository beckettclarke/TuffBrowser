import SwiftUI

/// The sidebar, as the desktop has it: getting around, the profile's favourites, the space's name over its pinned
/// and open tabs, and the spaces along the bottom. Swiping along it goes from space to space.
struct WideSidebar: View {
    @Environment(Browser.self) private var browser

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 0) {
                SidebarButton()
                Spacer(minLength: 0)
                NavigationButtons()
            }
            .modifier(BesideWindowControls())
            .padding(.horizontal, 8)
            AddressPill().padding(.horizontal, 12)
            if !browser.favourites.isEmpty { FavouritesGrid().padding(.horizontal, 10) }
            ScrollView {
                VStack(spacing: 2) {
                    SpaceHeader(space: browser.isIncognito ? nil : browser.space)
                    if !browser.pinnedItems.isEmpty {
                        VStack(spacing: 2) { PinnedRows(items: browser.pinnedItems, space: browser.space) }
                            .padding(.horizontal, 10)
                    }
                    Divider().padding(.horizontal, 20).padding(.vertical, 6)
                    OpenTabRows()
                }
            }
            .scrollIndicators(.hidden)
            .scrollEdgeEffectHidden()
            .scrollBounceBehavior(.basedOnSize)
            .simultaneousGesture(SpaceSwipe.gesture(browser))
            SpaceIcons()
        }
        .padding(.top, 6)
        .foregroundStyle(.primary)
        .environment(\.inSidebar, true)
    }
}

/// The ordinary tabs.
private struct OpenTabRows: View {
    @Environment(Browser.self) private var browser
    @State private var targeted = false

    var body: some View {
        let selected = browser.selectedID
        LazyVStack(spacing: 2) {
            Button {
                Haptics.tap()
                browser.openSearch()
            } label: {
                HStack(spacing: 11) {
                    Image(systemName: "plus").font(.system(size: 14, weight: .semibold)).frame(width: 20)
                    Text("New Tab").font(.system(size: 15, weight: .medium))
                    Spacer(minLength: 0)
                }
                .foregroundStyle(PanelInk.typed)
                .padding(.horizontal, 10)
                .frame(height: TabRow.height)
                .contentShape(.hoverEffect, TabRow.shape)
                .contentShape(Rectangle())
                .hoverEffect(.highlight)
            }
            .buttonStyle(.plain)
            ForEach(browser.openTabs) { TabRow(tab: $0, selected: $0.id == selected) }
            // The rest of the column: a tab dropped there goes last.
            Color.clear
                .frame(height: 90)
                .contentShape(Rectangle())
                .overlay(alignment: .top) { Capsule().fill(Color.accentColor).frame(height: 2).opacity(targeted ? 1 : 0) }
                .takesTabs { browser.dropAmongTabs($0, before: nil) } isTargeted: { targeted = $0 }
        }
        .padding(.horizontal, 10)
        .animation(.snappy(duration: 0.24), value: browser.openTabs.map(\.id))
    }
}

struct TabRow: View {
    @Environment(Browser.self) private var browser
    let tab: WebTab
    let selected: Bool
    @State private var targeted = false

    static let height: CGFloat = 40
    static let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)

    var body: some View {
        HStack(spacing: 0) {
            Button {
                Haptics.tap()
                browser.showPage(tab)
            } label: {
                HStack(spacing: 11) {
                    TabIcon(tab: tab, size: 20)
                    Text(tab.displayTitle)
                        .font(.system(size: 15, weight: .medium))
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.leading, 10)
                .frame(height: Self.height)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
            CloseTabButton(tab: tab).opacity(selected ? 0.7 : 0.35)
        }
        // Fainter for the one beside the showing page.
        .background(Color.primary.opacity(selected ? 0.12 : browser.isShowing(tab) ? 0.05 : 0), in: Self.shape)
        .contentShape(.hoverEffect, Self.shape)
        .hoverEffect(.highlight)
        .overlay(alignment: .top) { Capsule().fill(Color.accentColor).frame(height: 2).opacity(targeted ? 1 : 0) }
        .contentShape(.contextMenuPreview, Self.shape)
        .contentShape(.dragPreview, Self.shape)
        .contextMenu { TabMenu(tab: tab).environment(browser) }
        .dragsTab(DraggedTab(id: tab.id, url: tab.url))
        .takesTabs { browser.dropAmongTabs($0, before: tab.id) } isTargeted: { targeted = $0 }
    }
}

struct TabIcon: View {
    let tab: WebTab
    let size: CGFloat

    var body: some View {
        ZStack {
            if tab.isLoading {
                ProgressView().controlSize(.small)
            } else {
                SiteIcon(url: tab.url, size: size, icons: tab.favicons)
            }
        }
        .frame(width: size, height: size)
    }
}

struct CloseTabButton: View {
    @Environment(Browser.self) private var browser
    let tab: WebTab
    var width: CGFloat = 38

    var body: some View {
        Button {
            Haptics.thud()
            browser.close(tab)
        } label: {
            Image(systemName: "xmark")
                .font(.system(size: 11, weight: .bold))
                .frame(width: width, height: TabRow.height)
                .contentShape(Rectangle())
        }
        .buttonStyle(PressScale())
        .accessibilityLabel("Close \(tab.displayTitle)")
    }
}

/// What touching and holding (or right-clicking) an open tab offers.
struct TabMenu: View {
    @Environment(Browser.self) private var browser
    let tab: WebTab

    var body: some View {
        Button("Copy Link", systemImage: "link") { UIPasteboard.general.url = tab.url }
        Button("Duplicate", systemImage: "plus.square.on.square") { browser.duplicate(tab) }
        if browser.isWide {
            if browser.split(of: tab.id) != nil {
                Button("Leave Split View", systemImage: "rectangle") {
                    browser.select(tab)
                    browser.leaveSplit()
                }
            } else if tab.id != browser.selectedID, browser.selectedTab != nil {
                Button("Open in Split View", systemImage: "rectangle.split.2x1") { browser.openInSplit(tab) }
            }
        }
        if !tab.isPrivate {
            Section {
                Button("Pin to \(browser.space.name)", systemImage: "pin") { browser.save(tab, in: .pinned) }
                Button("Add to Favourites", systemImage: "star") { browser.save(tab, in: .favourites) }
                if browser.bookmark(of: tab) == nil {
                    Button("Add Bookmark", systemImage: "bookmark") { browser.addBookmark(of: tab) }
                }
                if browser.spaces.count > 1 {
                    Menu("Move to Space", systemImage: "square.stack.3d.up") {
                        ForEach(browser.spaces.filter { $0.id != tab.spaceID }) { space in
                            Button(space.name, systemImage: space.icon) { browser.move(tab, to: space.id) }
                        }
                    }
                }
            }
        }
        Section {
            Button("Close Tab", systemImage: "xmark") { browser.close(tab) }
            if browser.openTabs.count > 1 {
                Button("Close Other Tabs", systemImage: "xmark.square", role: .destructive) { browser.closeOthers(than: tab) }
            }
        }
    }
}
