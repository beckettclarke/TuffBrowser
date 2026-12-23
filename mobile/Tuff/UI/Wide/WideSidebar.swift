import SwiftUI

/// The sidebar, as the desktop has it: getting around, the profile's favourites, the space's name over its pinned
/// and open tabs, and the spaces along the bottom.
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
            SpacePager(shown: browser.sidebarID)
            SpaceIcons()
        }
        .padding(.top, 6)
        .foregroundStyle(.primary)
    }
}

/// Every space's tabs, side by side: a swipe drags them along with the finger, and going to a space any other way
/// slides them.
struct SpacePager: View {
    @Environment(Browser.self) private var browser
    @State private var position: ScrollPosition
    /// The private tabs have a page, after the last space's: while they're on, and until that's out of sight.
    @State private var hasPrivatePage: Bool
    @State private var swipe = Swipe()

    fileprivate final class Swipe: @unchecked Sendable {
        /// The page the scroll view last said it would come to rest on.
        var target = 0
        /// The page in view, or most of it.
        var page = 0
    }

    init(shown: UUID) {
        _position = State(initialValue: ScrollPosition(id: shown))
        _hasPrivatePage = State(initialValue: shown == Browser.incognitoID)
    }

    var body: some View {
        let shown = browser.sidebarID
        GeometryReader { geometry in
            ScrollView(.horizontal) {
                LazyHStack(spacing: 0) {
                    ForEach(pages, id: \.self) { id in
                        SpacePage(id: id)
                            .frame(width: geometry.size.width, height: geometry.size.height)
                            // Only the showing space's can be used: what's done here is done in that one.
                            .allowsHitTesting(id == shown)
                            .accessibilityHidden(id != shown)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollPosition($position)
            .scrollTargetBehavior(OnePage(swipe: swipe))
        }
        .scrollIndicators(.hidden)
        .scrollEdgeEffectHidden()
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .onScrollGeometryChange(for: Int.self) { geometry in
            geometry.containerSize.width > 0 ? Int((geometry.contentOffset.x / geometry.containerSize.width).rounded()) : 0
        } action: { _, page in swipe.page = page }
        .onScrollPhaseChange { old, phase in
            // The finger has lifted. The rest of the way takes as long however gentle the swipe was: left to the scroll
            // view, a light one crept there.
            if old == .interacting, pages.indices.contains(swipe.target) {
                let id = pages[swipe.target]
                slide(to: id)
                go(to: id)
            }
            if phase == .idle {
                hasPrivatePage = browser.isIncognito
                if pages.firstIndex(of: browser.sidebarID) != swipe.page { slide(to: browser.sidebarID) }
            }
        }
        .onChange(of: shown) { _, id in
            if id == Browser.incognitoID { hasPrivatePage = true }
            // After a swipe it's on its way there already.
            if swipe.target != pages.firstIndex(of: id) { slide(to: id) }
        }
    }

    private var pages: [UUID] {
        browser.spaces.map(\.id) + (hasPrivatePage || browser.isIncognito ? [Browser.incognitoID] : [])
    }

    private func go(to id: UUID) {
        guard id != browser.sidebarID else { return }
        Haptics.select()
        if id == Browser.incognitoID { browser.setIncognito(true) } else { browser.switchSpace(to: id) }
    }

    private func slide(to id: UUID) {
        if let index = pages.firstIndex(of: id) { swipe.target = index }
        withAnimation(.spring(response: 0.3, dampingFraction: 0.95)) { position.scrollTo(id: id) }
    }
}

/// A swipe goes one page at the most, and a nudge is enough to.
private struct OnePage: ScrollTargetBehavior {
    let swipe: SpacePager.Swipe

    func updateTarget(_ target: inout ScrollTarget, context: TargetContext) {
        let width = context.containerSize.width
        guard width > 0 else { return }
        let start = context.originalTarget.rect.minX / width, moved = target.rect.minX / width - start
        let from = start.rounded(), last = max((context.contentSize.width / width).rounded() - 1, 0)
        let to = abs(moved) > 0.15 ? from + (moved > 0 ? 1 : -1) : from
        let page = min(max(to, 0), last)
        target.rect.origin.x = page * width
        swipe.target = Int(page)
    }
}

/// A space's name, its pinned tabs and its open ones.
private struct SpacePage: View {
    @Environment(Browser.self) private var browser
    let id: UUID

    var body: some View {
        let space = browser.spaces.first { $0.id == id }
        ScrollView {
            VStack(spacing: 2) {
                SpaceHeader(space: space)
                if let space, !space.items.isEmpty {
                    VStack(spacing: 2) { PinnedRows(items: space.items, space: space) }
                        .padding(.horizontal, 10)
                }
                TabsDivider(space: id)
                OpenTabRows(space: id)
            }
        }
        .scrollIndicators(.hidden)
        .scrollEdgeEffectHidden()
        .scrollBounceBehavior(.basedOnSize)
    }
}

/// Between the pinned tabs and the others, which it can clear away.
private struct TabsDivider: View {
    @Environment(Browser.self) private var browser
    let space: UUID

    var body: some View {
        let clearable = browser.openTabs(in: space).contains { $0.id != browser.selectedID(in: space) }
        HStack(spacing: 0) {
            Capsule().fill(Color.primary.opacity(0.12)).frame(height: 1)
            if clearable {
                Button {
                    Haptics.thud()
                    withAnimation(.snappy(duration: 0.25)) { browser.clearTabs() }
                } label: {
                    Label("Clear", systemImage: "arrow.down")
                        .labelStyle(.titleAndIcon)
                        .imageScale(.small)
                        .font(.system(size: 12, weight: .semibold))
                        .opacity(0.45)
                        .padding(.horizontal, 8)
                        .frame(height: 26)
                        .contentShape(.hoverEffect, Capsule())
                        .contentShape(Rectangle())
                        .hoverEffect(.highlight)
                }
                .buttonStyle(PressScale())
                .accessibilityLabel("Close All Tabs but the Current One")
                .transition(.opacity)
            }
        }
        .padding(.leading, 20)
        .padding(.trailing, clearable ? 12 : 20)
        .frame(height: 26)
    }
}

/// The ordinary tabs.
private struct OpenTabRows: View {
    @Environment(Browser.self) private var browser
    let space: UUID
    @State private var targeted = false

    var body: some View {
        let selected = browser.selectedID(in: space), tabs = browser.openTabs(in: space)
        LazyVStack(spacing: 2) {
            Button {
                Haptics.tap()
                browser.openSearchFromSidebar()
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
            ForEach(tabs) { TabRow(tab: $0, selected: $0.id == selected) }
            // The rest of the column: a tab dropped there goes last.
            Color.clear
                .frame(height: 90)
                .contentShape(Rectangle())
                .overlay(alignment: .top) { Capsule().fill(Color.accentColor).frame(height: 2).opacity(targeted ? 1 : 0) }
                .takesTabs { browser.dropAmongTabs($0, before: nil) } isTargeted: { targeted = $0 }
        }
        .padding(.horizontal, 10)
        .animation(.snappy(duration: 0.24), value: tabs.map(\.id))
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
                MoveTabItems(tab: tab)
            }
        }
        Section {
            Button("Close Tab", systemImage: "xmark") { browser.close(tab) }
            if browser.openTabs(in: tab.spaceID).count > 1 {
                Button("Close Other Tabs", systemImage: "xmark.square", role: .destructive) { browser.closeOthers(than: tab) }
            }
        }
    }
}

/// To another space, or on a phone among its own tabs.
struct MoveTabItems: View {
    @Environment(Browser.self) private var browser
    let tab: WebTab

    var body: some View {
        let others = browser.spaces.filter { $0.id != tab.spaceID }
        // A phone's own pin stays on it.
        if !others.isEmpty, browser.place(of: tab.savedID) != .own {
            Menu("Move to Space", systemImage: "square.stack.3d.up") {
                ForEach(others) { space in
                    Button(space.name, systemImage: space.icon) { move(to: space.id) }
                }
            }
        }
        if browser.hasOwnTabs, tab.spaceID != Browser.ownID, tab.savedID == nil {
            Button("Move to This iPhone’s Tabs", systemImage: "iphone") { move(to: Browser.ownID) }
        }
    }

    private func move(to space: UUID) {
        Haptics.success()
        browser.move(tab, to: space)
    }
}
