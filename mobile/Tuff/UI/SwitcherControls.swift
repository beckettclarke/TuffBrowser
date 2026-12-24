import SwiftUI

/// What the tab view has at the bottom: a handle for the shelf (`TabShelf`), the row of spaces, and under it the bar's buttons, + where it always
/// is and ^ turned round, back to the page. Swiping along either goes from space to space. On an iPhone, whose cards are its
/// own tabs, the row starts with those, and a space's icon raises the shelf on it.
struct SwitcherControls: View {
    @Environment(Browser.self) private var browser
    static let spacesHeight: CGFloat = 62

    var body: some View {
        VStack(spacing: 0) {
            handle
            SpacesRow()
                .frame(maxHeight: .infinity)
            buttons
        }
        .foregroundStyle(.white)
        .contentShape(Rectangle())
        .simultaneousGesture(SpaceSwipe.gesture(browser))
    }

    private var handle: some View {
        Button {
            Haptics.select()
            browser.tabSwitcher?.toggleShelf()
        } label: {
            Capsule()
                .fill(.white.opacity(0.35))
                .frame(width: 38, height: 5)
                .frame(width: 120, height: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // Up, the shelf has the handle at its own top edge.
        .opacity(browser.showsShelf || browser.isIncognito ? 0 : 1)
        .animation(.easeOut(duration: 0.15), value: browser.showsShelf)
        .disabled(browser.isIncognito)
        .accessibilityLabel(browser.showsShelf ? "Hide Sidebar" : "Show Sidebar")
    }

    private var buttons: some View {
        let swapped = browser.settings.barSwapped
        return HStack(spacing: 0) {
            Group { if swapped { back } else { more } }
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                Haptics.tap()
                browser.searchFromTabs()
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 20, weight: .medium))
                    .frame(width: NewSearchButton.size.width, height: NewSearchButton.size.height)
                    .barControl(in: Capsule())
            }
            .accessibilityLabel("New Tab")
            Group { if swapped { more } else { back } }
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .buttonStyle(PressScale())
        .padding(.horizontal, BarRow.margin)
        .frame(height: BarMetrics.height)
    }

    private var more: some View {
        Menu {
            MoreMenuItems()
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 17, weight: .semibold))
                .frame(width: 40, height: 40)
                .barControl(in: Circle())
        }
        .accessibilityLabel("More")
    }

    /// Where the bar's ^ is.
    private var back: some View {
        Button {
            Haptics.tap()
            browser.hideTabs()
        } label: {
            Image(systemName: "chevron.down")
                .font(.system(size: 17, weight: .semibold))
                .frame(width: 40, height: 40)
                .barControl(in: Circle())
        }
        .accessibilityLabel("Back to Page")
    }
}

/// Everything that isn't about the showing page.
struct MoreMenuItems: View {
    @Environment(Browser.self) private var browser

    var body: some View {
        Button("Settings", systemImage: "gearshape") { browser.showsSettings = true }
        if let closed = browser.closedTabs.last {
            Button("Reopen “\(closed.title.isEmpty ? closed.url.displayHost : closed.title)”", systemImage: "arrow.uturn.backward") {
                Haptics.tap()
                browser.reopenClosedTab()
            }
        }
        Section {
            Button("Archived Tabs", systemImage: "archivebox") { browser.showsArchive = true }
            Button("History", systemImage: "clock") { browser.openSettings(to: .history) }
            Button("Bookmarks", systemImage: "bookmark") { browser.openSettings(to: .bookmarks(nil)) }
            Button("Downloads", systemImage: "arrow.down.circle") { browser.openSettings(to: .downloads) }
            Button("Passwords", systemImage: "key") { browser.openSettings(to: .passwords) }
        }
    }
}

/// A phone's own pinned tabs, under its cards. Not the spaces': those are in their sidebars.
struct OwnPinsRow: View {
    @Environment(Browser.self) private var browser
    static let height: CGFloat = 62

    var body: some View {
        GeometryReader { geometry in
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    ForEach(browser.ownPins) { SavedTile(site: $0, place: .own).frame(width: 58) }
                }
                .padding(.horizontal, 20)
                .frame(minWidth: geometry.size.width, minHeight: geometry.size.height)
                .animation(.snappy(duration: 0.24), value: browser.ownPins.map(\.id))
            }
            .scrollIndicators(.hidden)
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        }
        .foregroundStyle(.white)
    }
}

/// Swiping sideways goes from space to space.
enum SpaceSwipe {
    @MainActor
    static func gesture(_ browser: Browser) -> some Gesture {
        DragGesture(minimumDistance: 24).onEnded { value in
            let dx = value.translation.width
            guard abs(dx) > 50, abs(dx) > abs(value.translation.height) else { return }
            if browser.switchSpace(by: dx < 0 ? 1 : -1) { Haptics.select() }
        }
    }
}

/// The spaces, as their icons; the showing one has its name too, and tapping that opens its menu.
struct SpacesRow: View {
    @Environment(Browser.self) private var browser

    var body: some View {
        GeometryReader { geometry in
            ScrollViewReader { scroller in
                ScrollView(.horizontal) {
                    HStack(spacing: 4) {
                        if browser.hasOwnTabs { ownTabs.id(Browser.ownID) }
                        ForEach(browser.spaces) { space in
                            item(space).id(space.id)
                        }
                        incognito.id(Browser.incognitoID)
                        Button {
                            Haptics.tap()
                            browser.startSpace()
                        } label: {
                            icon("plus").opacity(0.5)
                        }
                        .accessibilityLabel("New Space")
                    }
                    .buttonStyle(PressScale())
                    .padding(.horizontal, 16)
                    .frame(minWidth: geometry.size.width, minHeight: geometry.size.height)
                    .animation(.snappy(duration: 0.26), value: current)
                }
                .scrollIndicators(.hidden)
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                .onChange(of: current) { _, id in withAnimation(.snappy(duration: 0.26)) { scroller.scrollTo(id) } }
            }
        }
    }

    /// What the tab view is on, of what's in the row.
    private var current: UUID { browser.hasOwnTabs && browser.showsShelf ? browser.spaceID : browser.shownID }

    /// A phone's own.
    private var ownTabs: some View {
        let shown = current == Browser.ownID
        return Button {
            Haptics.select()
            browser.showOwnTabs()
        } label: { SpaceIcon.label("iphone", shown: shown) }
            .accessibilityLabel("This iPhone’s Tabs")
            .accessibilityAddTraits(shown ? .isSelected : [])
    }

    @ViewBuilder
    private var incognito: some View {
        if browser.isIncognito {
            Menu {
                IncognitoMenu()
            } label: { shown("Incognito", symbol: "sunglasses.fill") }
        } else {
            Button {
                Haptics.select()
                browser.setIncognito(true)
            } label: {
                icon("sunglasses").opacity(0.6)
            }
            .accessibilityLabel("Incognito")
        }
    }

    private func shown(_ name: String, symbol: String) -> some View {
        HStack(spacing: 7) {
            Image(systemName: symbol).font(.system(size: 14, weight: .semibold))
            Text(name)
                .font(.system(size: 15, weight: .semibold))
                .lineLimit(1)
                .frame(maxWidth: 160)
                .fixedSize()
        }
        .padding(.horizontal, 13)
        .frame(height: 34)
        .background(Color.primary.opacity(0.14), in: Capsule())
        .contentShape(Capsule())
    }

    @ViewBuilder
    private func item(_ space: Space) -> some View {
        if browser.hasOwnTabs {
            // Its name is at the top of its tabs, as on the desktop.
            let shown = space.id == current
            Button {
                Haptics.select()
                browser.showSidebar(of: space.id)
            } label: { SpaceIcon.label(space.icon, shown: shown) }
                .contextMenu { SpaceMenu(space: space).environment(browser) }
                .accessibilityLabel("\(space.name), space")
                .accessibilityAddTraits(shown ? .isSelected : [])
        } else if space.id == browser.shownID {
            Menu { SpaceMenu(space: space).environment(browser) } label: { shown(space.name, symbol: space.icon) }
            .accessibilityLabel("\(space.name), current space")
        } else {
            Button {
                Haptics.select()
                browser.switchSpace(to: space.id)
            } label: {
                icon(space.icon).opacity(0.6)
            }
            .contextMenu { SpaceMenu(space: space).environment(browser) }
            .accessibilityLabel("\(space.name), space")
        }
    }

    private func icon(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 15, weight: .semibold))
            .frame(width: 38, height: 38)
            .contentShape(Circle())
    }
}

struct IncognitoMenu: View {
    @Environment(Browser.self) private var browser

    var body: some View {
        Button("Turn Off Incognito", systemImage: "sunglasses") { browser.setIncognito(false) }
        Button("Close Private Tabs", systemImage: "xmark", role: .destructive) { browser.closeAll() }
            .disabled(browser.tabs.isEmpty)
    }
}

struct SpaceMenu: View {
    @Environment(Browser.self) private var browser
    let space: Space

    var body: some View {
        Button("Edit Space…", systemImage: "pencil") {
            browser.editedSpace = SpaceDraft(space: space, isNew: false)
        }
        Button("Archived Tabs…", systemImage: "archivebox") { browser.showsArchive = true }
        if browser.spaces.count > 1 {
            Section {
                Button("Move Left", systemImage: "arrow.left") { browser.moveSpace(space.id, by: -1) }
                    .disabled(space.id == browser.spaces.first?.id)
                Button("Move Right", systemImage: "arrow.right") { browser.moveSpace(space.id, by: 1) }
                    .disabled(space.id == browser.spaces.last?.id)
            }
            Section {
                Button("Delete Space…", systemImage: "trash", role: .destructive) {
                    Task { await browser.askToDeleteSpace(space.id) }
                }
            }
        }
    }
}
