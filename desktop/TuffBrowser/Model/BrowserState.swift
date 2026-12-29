import AppKit
import Observation
import SwiftUI
import WebKit

enum TabSection: Equatable { case favorites, pinned, tabs }

enum CommandBarMode: Equatable {
    /// ⌘T — the result opens in a new tab.
    case newTab
    /// ⌘L — the result replaces the current tab.
    case editCurrent
    /// ⌘\ — the result opens in a new tab beside the current one (split view).
    case splitTab
}

/// A regular tab that was closed, or a pinned tab or favourite that was deleted, kept so ⇧⌘T can
/// bring it back where it was, history and all.
/// Saved with the session, so the list outlives a relaunch.
struct ClosedTab: Codable {
    var url: URL
    var title: String
    var customTitle: String?
    var spaceID: UUID
    /// Where it sat in its space's tab list.
    var index: Int?
    /// The unified folder it belonged to, if any, so ⇧⌘T can return it there.
    var folderID: UUID?
    var folderIndex: Int?
    /// Back / forward history (`Tab.sessionState`) before it moves to `SessionHistory`.
    var sessionState: Data?
    /// True when `sessionState` is on disk as `SessionHistory/<id>.bin`.
    var historyStored: Bool?
    /// Stable identifier for `chrome.sessions`; optional so older sessions still decode.
    var id: UUID?
    /// When the tab was closed, for `chrome.sessions` `lastModified`.
    var closedAt: Date?
    /// Ownership survives moving or deleting the space.
    var profileID: UUID?
    /// Also remembers pins closed while the tab area was unified.
    var pin: Pin?

    struct Pin: Codable {
        var isFavourite: Bool
        var homeURL: URL?
        var customTitle: String?
    }

    /// An old session may omit the position, or have a damaged index. The
    /// destination can also have fewer tabs than it did when this one closed.
    func insertionIndex(tabCount: Int, defaultPosition: NewTabPosition) -> Int {
        guard let index else { return defaultPosition == .top ? 0 : tabCount }
        return min(max(0, index), tabCount)
    }

    func loadSessionState() -> Data? {
        if let sessionState { return sessionState }
        guard historyStored == true, let id else { return nil }
        return SessionHistory.read(id)
    }
}

struct Toast: Identifiable, Equatable {
    /// A button on the toast, which then stays up longer and takes clicks.
    struct Action {
        var title: String
        var run: () -> Void
    }

    let id = UUID()
    var symbol: String
    var text: String
    var action: Action?
    var duration: TimeInterval = 1.8

    static func == (a: Toast, b: Toast) -> Bool { a.id == b.id }
}

/// The single source of truth for the browser window: spaces, tabs, selection and chrome state.
@Observable
final class BrowserState {
    static let shared = BrowserState()

    var spaces: [Space] = []
    /// Every space belongs to one profile; spaces on the same profile share its favourites.
    var profiles: [Profile] = []
    var currentSpaceIndex = 0
    /// Position of the sidebar pager in pages. Fractional while a swipe is in flight.
    var pagerPosition: Double = 0

    var sidebarVisible = true
    /// The sidebar is collapsed but temporarily floating over the page (mouse at the window edge).
    var sidebarPeeking = false
    var isFullscreen = false
    var commandBar: CommandBarMode?
    var findVisible = false {
        didSet { if !findVisible, findStatus != .idle { findStatus = .idle } }
    }
    /// What the find bar is searching for, and how that's going. Kept here (not in the bar) so
    /// ⌘G / ⇧⌘G can step through matches from the menu.
    var findQuery = ""
    var findStatus: FindStatus = .idle
    var toast: Toast?
    /// The dialog card covering a window, if one is up (see `PromptPresenter`).
    var prompt: Prompt?
    /// The page's right-click menu, as Tuff's card (`PageContextMenu`), while it's open.
    var pageContextMenu: PageContextMenu?
    var draggingTab: Tab?
    /// Files dragged in from Finder (or another app), as preview tabs riding the tab drag
    /// (see `FileDrop.swift`). Empty when no files are being dragged over the window.
    @ObservationIgnored var fileDropTabs: [Tab] = []
    /// The dragged files are being read from the drag (see `FileDrop.swift`).
    @ObservationIgnored var fileDropLoading = false
    /// What to do once they're in: the drop target's entering, or its drop if it was let go.
    @ObservationIgnored var fileDropWhenReady: (() -> Void)?
    @ObservationIgnored var fileDropDropped = false
    /// The tab a dragged tab would pair with in a split if dropped now (its row is outlined).
    var splitDropTargetID: UUID?
    /// A folder being dragged within its space's pinned section.
    var draggingFolder: Folder?
    /// The folder currently targeted by a dragged tab (outlined as a drop target).
    var folderDropTargetID: UUID?
    /// Collapsed folders spring-opened during a drag; closed again when the drag moves away or ends.
    var springOpenedFolderIDs: Set<UUID> = []
    /// A bookmark being dragged along the bookmarks bar.
    var draggingBookmarkID: UUID?
    @ObservationIgnored private var springOpenWork: DispatchWorkItem?
    @ObservationIgnored private var dragCleanupTimer: Timer?
    @ObservationIgnored private var lastDropActivity: TimeInterval = 0
    /// Where the pointer was at `lastDropActivity`: once it has moved on with no drop target
    /// hearing of it, the drag has left them.
    @ObservationIgnored private var lastDropMouse: CGPoint = .zero
    var editingSpaceID: UUID?
    /// The folder whose icon picker popover is currently open.
    var editingFolderIconID: UUID?
    /// The folder whose name is being edited in the sidebar.
    var renamingFolderID: UUID?
    /// The tab whose name is being edited in the sidebar.
    var renamingTabID: UUID?
    var downloadsVisible = false
    /// The page menu (screenshot, share, unpinned extensions…) off the address bar.
    var pageMenuVisible = false
    /// The toolbar's ⋯ menu in the horizontal layout, which carries the page menu's page actions.
    var toolbarMenuVisible = false
    /// Dragging out an area of the page to capture (see `ScreenshotOverlay`).
    var screenshotSelecting = false
    /// How far a full-page capture has got, 0…1, while one runs.
    var screenshotProgress: Double?
    /// A captured screenshot open in the editor.
    var screenshot: ScreenshotSession?
    /// The tab whose media last stopped, kept in the sidebar's media card (paused, with Play) so it
    /// doesn't vanish the moment it's paused, however it was paused (the card, media keys, the page).
    /// Cleared by the card's ✕, or after `pausedMediaLifetime` paused.
    var pausedMediaTabID: UUID?
    /// When each tab started playing, so a sound of a few seconds (a chat ping) doesn't earn a card.
    @ObservationIgnored private var mediaStartedAt: [UUID: Date] = [:]
    @ObservationIgnored private var pausedMediaExpiry: DispatchWorkItem?
    private static let pausedMediaLifetime: TimeInterval = 10 * 60
    /// Tabs currently highlighted together via ⌘-click or ⇧-click for bulk close/pin/move/drag.
    var multiSelectedTabIDs: Set<UUID> = []
    @ObservationIgnored private var multiSelectionAnchorID: UUID?

    @ObservationIgnored weak var window: NSWindow? {
        didSet { watchFirstResponder() }
    }
    /// Watches which view has the keyboard, so clicking into the other side of a split moves
    /// the selection there (`firstResponderDidChange`).
    @ObservationIgnored private var responderObservation: NSKeyValueObservation?
    /// Stable across session restore. WebKit's numeric window IDs last one run.
    @ObservationIgnored private(set) var sessionWindowID = UUID()
    @ObservationIgnored private var closedTabs: [ClosedTab] = []
    private static let closedTabLimit = 30
    /// Tabs closed for being left unviewed, oldest first (`TabArchive.swift`).
    @ObservationIgnored var archivedTabs: [ArchivedTab] = []
    /// A link open in a card over the page (`Peek.swift`); in no space until it becomes a tab.
    var peekTab: Tab?
    @ObservationIgnored private let saver = Debouncer(delay: 3, maximumWait: 10)
    /// Title-only changes on pinned tabs (unread counts, music players) save much less often.
    @ObservationIgnored private let titleSaver = Debouncer(delay: 15, maximumWait: 60)
    @ObservationIgnored private var sidebarDirty = true
    /// How many `animate` blocks are open (see there).
    @ObservationIgnored private var animateDepth = 0
    @ObservationIgnored private var sleepTimer: Timer?
    @ObservationIgnored private var memoryPressureSource: DispatchSourceMemoryPressure?
    /// A sleeping tab waiting to be woken after the sidebar has slid to its space (`spaceDidChange`).
    @ObservationIgnored private var pendingSpaceActivation: (work: DispatchWorkItem, from: Tab?)?
    /// The tab that was on screen before a selection change still being handed over (see
    /// `selectionDidChange(from:)`); `pipHandoffPending` says whether one is.
    @ObservationIgnored private weak var pipHandoffFrom: Tab?
    @ObservationIgnored private var pipHandoffPending = false
    @ObservationIgnored private(set) var restored = false
    /// `restore` found no saved session: a new profile, so the welcome screen is due.
    @ObservationIgnored private(set) var startedFresh = false
    /// Tabs asked for before the session was restored (a link opened at launch, an extension
    /// that started early). They are real tabs, owned by this window, and go into the current
    /// space as soon as `restore` finishes.
    @ObservationIgnored private var pendingTabs: [(tab: Tab, select: Bool)] = []

    private let sessionFile = Paths.appSupport.appendingPathComponent("session.json")
    /// The last readable launch session, refreshed when history is cleared.
    private let sessionBackupFile = Paths.appSupport.appendingPathComponent("session.backup.json")
    /// Session writes happen off the main thread, in order (see `saveNow`).
    private static let sessionWriter = DispatchQueue(label: "tuff.session-save", qos: .utility)
    private var settings: AppSettings { .shared }

    /// An Incognito window's state: nothing it does is saved, its pages use website data that
    /// lives only in memory, and extensions don't see it.
    let isPrivate: Bool

    /// A window an extension opened as a pop-up (`windows.create({ type: 'popup' })`). It looks like any other here,
    /// but extensions are told what it is.
    var isPopup = false

    /// Normal windows always report tab lifecycle to extensions; Incognito windows only do so
    /// when the user explicitly approved at least one extension for Incognito (`allowIncognito`),
    /// and WebKit delivers those events exclusively to contexts with `hasAccessToPrivateData`.
    var ext: ExtensionManager? {
        if !isPrivate { return ExtensionManager.shared }
        return ExtensionManager.shared.hasIncognitoExtensions ? ExtensionManager.shared : nil
    }

    /// The window tint of every Incognito window.
    static let incognitoTintHex = "#1C1B22"

    private init() { isPrivate = false }

    /// Extra windows own their tabs (including favourites). Normal ones use the same
    /// profile IDs and stores, and contribute to the main window's one session write.
    private struct Weak { weak var state: BrowserState?; init(_ s: BrowserState) { state = s } }
    private static var additional: [Weak] = []

    static func makeIncognito() -> BrowserState {
        let state = BrowserState(incognito: ())
        additional.append(Weak(state))
        return state
    }

    static func makeWindow(from source: BrowserState) -> BrowserState {
        let state = BrowserState()
        let owner = source.isPrivate ? shared : source
        state.profiles = owner.profiles.map { $0.forNewWindow() }
        let space = owner.currentSpace
        state.spaces = [Space(name: space.name, icon: space.icon, colorHex: space.colorHex, profileID: owner.currentProfile.id)]
        state.restored = true
        state.startSleepTimer()
        additional.append(Weak(state))
        return state
    }

    static var all: [BrowserState] {
        additional.removeAll { $0.state == nil }
        return [shared] + additional.compactMap(\.state)
    }

    static var normalWindows: [BrowserState] { all.filter { !$0.isPrivate } }

    /// The browser window in front, falling back to the main one.
    static var active: BrowserState {
        let front = NSApp.keyWindow ?? NSApp.mainWindow
        return all.first { $0.window != nil && $0.window === front } ?? shared
    }

    private init(incognito: Void) {
        isPrivate = true
        let profile = Profile(name: "Incognito", icon: "eyeglasses", privateStore: .nonPersistent())
        profiles = [profile]
        spaces = [Space(name: "Incognito", icon: "eyeglasses", colorHex: Self.incognitoTintHex, profileID: profile.id)]
        restored = true
        startSleepTimer()
    }

    /// The theme as this window shows it (Incognito can be Seamless on its own).
    var theme: Theme {
        // A web app's window runs the page into its edges and takes the page's colour.
        if WebAppMode.isActive {
            var theme = settings.theme
            theme.style = .seamless
            return theme
        }
        return settings.theme.forWindow(incognito: isPrivate)
    }

    /// How tabs are laid out in this window: down the sidebar, or across the top.
    var tabLayout: TabLayout { isPrivate ? settings.tabs.incognitoLayout : settings.tabs.layout }

    /// Whether the downloads button is on screen (the sidebar's, or the horizontal toolbar's).
    var downloadsButtonShowing: Bool { tabLayout == .horizontal || sidebarVisible || sidebarPeeking }

    /// Applies a change to Settings → Layout → Unified tab area across every open window.
    static func unifiedTabAreaDidChange(_ unified: Bool) {
        for state in all {
            state.applyUnifiedTabArea(unified)
        }
    }

    /// Runs in the caller's transaction, never an animation of its own: the setting has already
    /// changed, and a second transaction makes SwiftUI redraw the strip in the middle of the move
    /// (on the next space's `willSet`). The unified strip drawn then never hears about the
    /// pinned items arriving, so it showed none of them until the setting was flipped back.
    func applyUnifiedTabArea(_ unified: Bool) {
        var changed = false
        for space in spaces {
            let beforePinned = space.pinnedItems.map(\.id)
            let beforeTabs = space.tabItems.map(\.id)
            space.applyUnifiedTabArea(unified)
            if space.pinnedItems.map(\.id) != beforePinned || space.tabItems.map(\.id) != beforeTabs {
                changed = true
            }
        }
        if changed { scheduleSave() }
    }

    /// Closes every tab's web view when an additional window goes away.
    func tearDownAll() {
        if draggingTab != nil { endSidebarDrag(self) }
        Self.additional.removeAll { $0.state === self }
        handoffActivity?.invalidate()
        MainActor.assumeIsolated { PromptPresenter.withdrawAll(for: self) }
        sleepTimer?.invalidate()
        sleepTimer = nil
        memoryPressureSource?.cancel()
        memoryPressureSource = nil
        allTabs.forEach { $0.tearDown() }
        peekTab?.tearDown()
        peekTab = nil
        spaces.forEach { $0.removeAllTabs(); $0.selectedTabID = nil }
        closedTabs.removeAll()
        archivedTabs.removeAll()
    }

    // MARK: Lookups

    var currentSpace: Space {
        guard !spaces.isEmpty else { return placeholderSpace }
        return spaces[max(0, min(currentSpaceIndex, spaces.count - 1))]
    }

    /// The profile a space belongs to (the first one if its profile has gone missing).
    func profile(for space: Space) -> Profile {
        profiles.first { $0.id == space.profileID } ?? profiles.first ?? placeholderProfile
    }

    /// Stand-ins handed out if something asks for the current space or profile before the
    /// session is restored (or after a damaged session left none), so lookups never index an
    /// empty array. `restore` always leaves at least one real space and profile.
    @ObservationIgnored private lazy var placeholderProfile = Profile(name: "Personal", icon: "person.fill", usesSharedStore: true)
    @ObservationIgnored private lazy var placeholderSpace = Space(
        name: "Home", icon: "bookmark.fill", colorHex: Space.palette[0], profileID: placeholderProfile.id
    )

    var currentProfile: Profile { profile(for: currentSpace) }

    /// The favourites grid showing now: the current space's profile's.
    var favorites: [Tab] { spaces.isEmpty || profiles.isEmpty ? [] : currentProfile.favorites }

    func favorites(in space: Space) -> [Tab] { profile(for: space).favorites }

    func spaces(in profile: Profile) -> [Space] { spaces.filter { $0.profileID == profile.id } }

    /// The profile a tab belongs to: the one whose favourites hold it, or its space's.
    func profile(containing tab: Tab) -> Profile? {
        if let profile = profiles.first(where: { $0.favorites.contains { $0 === tab } }) { return profile }
        return space(containing: tab).map { profile(for: $0) }
    }

    /// Cookies and site data for a tab's web pages: its profile's.
    func dataStore(for tab: Tab) -> WKWebsiteDataStore {
        (profile(containing: tab) ?? (spaces.isEmpty || profiles.isEmpty ? nil : currentProfile))?.dataStore ?? DataStores.website
    }

    var selectedTab: Tab? {
        guard !spaces.isEmpty, let id = currentSpace.selectedTabID else { return nil }
        return tab(withID: id, in: currentSpace)
    }

    func tab(withID id: UUID, in space: Space) -> Tab? {
        favorites(in: space).first { $0.id == id } ?? space.tab(withID: id)
    }

    /// Favourites, then the space's pinned tabs, then its regular tabs — the order shown in the sidebar.
    /// Tabs in collapsed folders are left out, apart from the one showing.
    func orderedTabs(in space: Space) -> [Tab] {
        func visible(in items: [TabItem], activeOnly: Bool) -> [Tab] {
            items.flatMap { item -> [Tab] in
                switch item {
                case .tab(let tab):
                    (!tab.isHidden && (!activeOnly || tab.id == space.selectedTabID)) ? [tab] : []
                case .folder(let folder):
                    visible(in: folder.items, activeOnly: activeOnly || !folder.isOpen)
                }
            }
        }
        return favorites(in: space) + visible(in: space.pinnedItems, activeOnly: false) + visible(in: space.tabItems, activeOnly: false)
    }

    var allTabs: [Tab] {
        var result: [Tab] = []
        for profile in profiles { result.append(contentsOf: profile.favorites) }
        for space in spaces { space.forEachTab { result.append($0) } }
        return result
    }

    func firstTab(where predicate: (Tab) -> Bool) -> Tab? {
        func search(_ items: [TabItem]) -> Tab? {
            for item in items {
                switch item {
                case .tab(let tab): if predicate(tab) { return tab }
                case .folder(let folder): if let hit = search(folder.items) { return hit }
                }
            }
            return nil
        }
        for profile in profiles {
            if let hit = profile.favorites.first(where: predicate) { return hit }
        }
        for space in spaces {
            if let hit = search(space.pinnedItems) { return hit }
            if let hit = search(space.tabItems) { return hit }
        }
        return nil
    }

    func index(of tab: Tab) -> Int? {
        var idx = 0
        func find(in items: [TabItem]) -> Int? {
            for item in items {
                switch item {
                case .tab(let candidate):
                    if candidate === tab { return idx }
                    idx += 1
                case .folder(let folder):
                    if let hit = find(in: folder.items) { return hit }
                }
            }
            return nil
        }
        for profile in profiles {
            for candidate in profile.favorites {
                if candidate === tab { return idx }
                idx += 1
            }
        }
        for space in spaces {
            if let hit = find(in: space.pinnedItems) { return hit }
            if let hit = find(in: space.tabItems) { return hit }
        }
        return nil
    }

    func space(containing tab: Tab) -> Space? {
        spaces.first { $0.containsTab(tab) }
    }

    func folder(containing tab: Tab) -> Folder? {
        for space in spaces { if let folder = space.folder(containing: tab) { return folder } }
        return nil
    }

    func section(of tab: Tab) -> TabSection? {
        if profiles.contains(where: { $0.favorites.contains { $0 === tab } }) { return .favorites }
        for space in spaces {
            if space.containsPinned(tab) { return .pinned }
            if space.containsRegular(tab) { return .tabs }
        }
        return nil
    }

    /// A Firefox theme extension's window colour (`browser.theme`), over the user's tint and
    /// space colours. Never in Incognito, where extensions don't run.
    var extensionTint: NSColor? { isPrivate ? nil : ExtensionTheme.shared.tint }

    /// The tint currently showing, blended between neighbours while swiping spaces.
    var currentTint: NSColor {
        if theme.style == .seamless, let header = selectedTab?.headerColor { return header }
        return baseTint
    }

    /// The selected space's tint, without the fractional swipe position. Window-wide SwiftUI
    /// environment values use this so a swipe doesn't invalidate every descendant each frame.
    var settledTint: NSColor {
        if theme.style == .seamless, let header = selectedTab?.headerColor { return header }
        if isPrivate { return NSColor(hex: Self.incognitoTintHex) }
        if let extensionTint { return extensionTint }
        guard settings.theme.useSpaceColors, !spaces.isEmpty else { return NSColor(hex: settings.theme.tintHex) }
        return currentSpace.color
    }

    /// The tint from the space colours or the theme, before Seamless puts the page's colour in.
    var baseTint: NSColor {
        if isPrivate { return NSColor(hex: Self.incognitoTintHex) }
        if let extensionTint { return extensionTint }
        guard settings.theme.useSpaceColors, !spaces.isEmpty else { return NSColor(hex: settings.theme.tintHex) }
        let p = max(0, min(Double(spaces.count - 1), pagerPosition))
        let lower = Int(p.rounded(.down))
        let upper = min(spaces.count - 1, lower + 1)
        return spaces[lower].color.mixed(with: spaces[upper].color, fraction: CGFloat(p - Double(lower)))
    }

    /// Runs `body` as one animated change. Inside another `animate` it joins that one.
    ///
    /// SwiftUI updates the window once for all the changes made in one transaction, but a change
    /// that arrives with a different animation (or none) makes it lay out what is pending there
    /// and then, in the middle of whatever is going on: opening a tab laid the sidebar out three
    /// times over. So an action's changes go in one block, including the ones that animate nothing.
    func animate(_ animation: Animation = Motion.snappy, _ body: () -> Void) {
        guard settings.animationsEnabled, animateDepth == 0 else {
            body()
            return
        }
        animateDepth += 1
        defer { animateDepth -= 1 }
        withAnimation(animation, body)
    }

    // MARK: Tabs

    private func extensionDestination(
        at index: Int?, pinned: Bool, opener: Tab?
    ) -> (space: Space, section: TabSection, index: Int, folder: Folder?)? {
        let allowPinned = pinned && !settings.tabs.unifiedTabArea
        let fallback = opener.flatMap { space(containing: $0) } ?? currentSpace
        guard index != nil || allowPinned else { return nil }
        if allowPinned, index == nil { return (fallback, .pinned, fallback.pinnedItems.count, nil) }
        let all = allTabs
        guard let index, !all.isEmpty, index < all.count else {
            if allowPinned { return (fallback, .pinned, fallback.pinnedItems.count, nil) }
            // No index (WebKit passes the tab count then): the new-tab position setting decides.
            return nil
        }
        let anchor = all[max(0, index)]
        guard let owner = space(containing: anchor) else { return (fallback, allowPinned ? .pinned : .tabs, 0, nil) }
        switch section(of: anchor) {
        case .tabs:
            if allowPinned { return (owner, .pinned, owner.pinnedItems.count, nil) }
            if let folder = owner.folder(containing: anchor), owner.isTabFolder(folder) {
                return (owner, .tabs, folder.itemIndex(of: anchor.id) ?? folder.items.count, folder)
            }
            return (owner, .tabs, owner.tabIndex(of: anchor.id) ?? owner.tabItems.count, nil)
        case .pinned:
            if !allowPinned { return (owner, .tabs, 0, nil) }
            if let folder = owner.folder(containing: anchor) {
                return (owner, .pinned, folder.itemIndex(of: anchor.id) ?? folder.items.count, folder)
            }
            return (owner, .pinned, owner.pinnedIndex(of: anchor.id) ?? owner.pinnedItems.count, nil)
        case .favorites, .none:
            return (fallback, allowPinned ? .pinned : .tabs, 0, nil)
        }
    }

    @discardableResult
    func newTab(
        url: URL?, select: Bool = true, in targetSpace: Space? = nil,
        configuration: WKWebViewConfiguration? = nil, after opener: Tab? = nil, beside: Tab? = nil,
        sessionState: Data? = nil, extensionIndex: Int? = nil, pinned: Bool = false
    ) -> Tab {
        // A web app has one page and no tabs: a page WebKit wants a new web view for (a pop-up,
        // a sign-in window) opens in a card over it; anything else opens in Tuff.
        if WebAppMode.isActive, restored {
            if let configuration { return peekPopup(configuration: configuration, from: opener) }
            if let url {
                if InternalPage.isInternal(url) { peek(url, from: opener) } else { WebAppMode.openInBrowser([url]) }
            }
            return Tab(url: nil)
        }
        guard restored else {
            let tab = Tab(url: url, sessionState: sessionState)
            tab.browser = self
            pendingTabs.append((tab, select))
            return tab
        }
        let allowPinned = pinned && !settings.tabs.unifiedTabArea
        let destination = extensionDestination(at: extensionIndex, pinned: allowPinned, opener: opener ?? beside)
        let space = targetSpace ?? destination?.space ?? opener.flatMap { self.space(containing: $0) } ?? (beside.flatMap { self.space(containing: $0) }) ?? currentSpace
        let tab = Tab(url: url, homeURL: (allowPinned || destination?.section == .pinned) ? url : nil, sessionState: sessionState)
        tab.browser = self
        tab.openerTab = opener
        var index = settings.tabs.newTabPosition == .top ? 0 : space.tabItems.count
        var anchorFolder: Folder?
        if let anchor = opener ?? beside {
            if let folder = space.folder(containing: anchor), space.isTabFolder(folder),
               let i = folder.itemIndex(of: anchor.id) {
                anchorFolder = folder
                index = i + 1
            } else if let i = space.tabIndex(of: anchor.id) {
                index = i + 1
            }
        }
        // One change to the window: the tab arriving, its page starting, and its selection.
        animate {
            if let destination {
                switch destination.section {
                case .pinned:
                    tab.homeURL = tab.homeURL ?? url
                    if let folder = destination.folder, space.isPinnedFolder(folder) {
                        folder.insertItem(.tab(tab), at: destination.index)
                    } else {
                        space.pinnedItems.insert(.tab(tab), at: min(destination.index, space.pinnedItems.count))
                    }
                case .tabs:
                    if let folder = destination.folder, space.isTabFolder(folder) {
                        folder.insertItem(.tab(tab), at: destination.index)
                    } else {
                        space.insertTab(tab, at: destination.index)
                    }
                case .favorites:
                    space.insertTab(tab, at: index)
                }
            } else if allowPinned {
                tab.homeURL = tab.homeURL ?? url
                space.pinnedItems.append(.tab(tab))
            } else if let anchorFolder {
                anchorFolder.insertItem(.tab(tab), at: index)
            } else {
                space.insertTab(tab, at: index)
            }
            if configuration != nil || url != nil { tab.wake(configuration: configuration, opener: opener) }
            ext?.didOpen(tab)
            if select { self.select(tab) }
        }
        scheduleSave()
        return tab
    }

    func select(_ tab: Tab) {
        // Peek can take focus for a page dialog, but it has no place in the space's tab list.
        if peekTab === tab { focusWebView(); return }
        if !multiSelectedTabIDs.isEmpty { multiSelectedTabIDs.removeAll() }
        multiSelectionAnchorID = tab.id
        let previous = pendingSpaceActivation?.from ?? selectedTab
        pendingSpaceActivation?.work.cancel()
        pendingSpaceActivation = nil
        if tab.isHidden { ExtensionTabs.shared.unhide(tab) }
        if let owner = space(containing: tab), owner !== currentSpace, let index = spaces.firstIndex(where: { $0 === owner }) {
            switchSpace(to: index, activate: false)
        } else if let ownerProfile = profile(containing: tab), ownerProfile.id != currentSpace.profileID,
                  let index = spaces.firstIndex(where: { $0.profileID == ownerProfile.id }) {
            switchSpace(to: index, activate: false)
        }
        let space = currentSpace
        if tabLayout == .horizontal, let previous, previous !== tab {
            previous.capturePreviewSnapshot()
        }
        if tabLayout == .horizontal, settings.tabs.horizontalFolderStyle == .sideways {
            let closed = space.ancestorFolders(of: tab).filter { !$0.isOpen }
            if !closed.isEmpty {
                animate { closed.forEach { $0.isOpen = true } }
                if !isPrivate { closed.forEach { ExtensionTabGroups.shared.folderChanged($0) } }
            }
        }
        animate(Motion.quick) {
            previous?.lastActive = Date()
            tab.lastActive = Date()
            tab.wake()
            // The page may have changed its header since it was last looked at.
            tab.refreshHeaderColor()
            if space.selectedTabID != tab.id { space.selectedTabID = tab.id }
            // The other panes of a split come on screen with it.
            for partner in splitPartners {
                partner.wake()
                partner.didBecomeVisible()
            }
            if findVisible {
                if previous !== tab { previous?.clearFind() }
                findVisible = false
            }
            if previous !== tab { ext?.didActivate(tab, previous: previous) }
            selectionDidChange(from: previous)
            updateWindowTitle()
            focusWebView()
            tab.didBecomeVisible()
        }
        scheduleSave()
    }

    /// Closes a tab (unloads a pinned one). The page gets to ask first if it has unsaved
    /// changes (`beforeunload`); `force` skips that, for closes nobody is watching (idle tabs,
    /// an extension's `tabs.remove`). Pass `recordClosed: false` for automatic idle closes so
    /// ⇧⌘T (Reopen Closed Tab) keeps surfacing tabs closed by hand.
    /// `deletingPin` takes a pinned tab or favourite away for good, where closing one only unloads it.
    func close(_ tab: Tab, force: Bool = false, recordClosed: Bool = true, deletingPin: Bool = false,
               onClose: (() -> Void)? = nil) {
        guard section(of: tab) != nil else { return }
        // A PDF with marks or a form filled in: Save, Don't Save or Cancel first, on the tab itself.
        if !force, tab.pdf?.hasUnsavedChanges == true {
            Task { @MainActor [weak self, weak tab] in
                guard let self, let tab, await self.keepPDFChanges(in: [tab], before: "close the tab") else { return }
                self.close(tab, force: force, recordClosed: recordClosed, deletingPin: deletingPin, onClose: onClose)
            }
            return
        }
        if !force, tab.webView != nil {
            tab.requestClose { [weak self, weak tab] in
                guard let self, let tab else { return }
                self.closeNow(tab, recordClosed: recordClosed, deletingPin: deletingPin)
                onClose?()
            }
            return
        }
        closeNow(tab, recordClosed: recordClosed, deletingPin: deletingPin)
        onClose?()
    }

    /// Before `tabs` go (`doing`: "close the window"…): Save, Don't Save or Cancel for each PDF with
    /// marks or a form filled in, on its own tab. False when the user cancelled one, or a save failed.
    @MainActor
    func keepPDFChanges(in tabs: [Tab], before doing: String) async -> Bool {
        for tab in tabs {
            guard let pdf = tab.pdf, pdf.hasUnsavedChanges else { continue }
            if selectedTab !== tab { select(tab) }
            guard await pdf.askToKeepChanges(doing) else { return false }
        }
        return true
    }

    /// Unloads a tab because the user asked to; a PDF with changes asks to keep them first.
    func unload(_ tab: Tab) {
        guard !isOnScreen(tab) else { return }
        guard let pdf = tab.pdf, pdf.hasUnsavedChanges else { tab.sleep(); return }
        Task { @MainActor in
            // Keep the current page selected. A sleeping tab has no view to show.
            guard await pdf.askToKeepChanges("unload the tab"), tab.pdf === pdf,
                  tab.browser === self, !pdf.hasUnsavedChanges, !isOnScreen(tab) else { return }
            tab.sleep()
        }
    }

    /// Deletes pinned tabs and favourites without making them ordinary tabs first (which just close).
    /// Reopen Closed Tab brings them back.
    func deleteTabs(_ tabs: [Tab]) {
        multiSelectedTabIDs.removeAll()
        for tab in tabs { close(tab, deletingPin: true) }
    }

    private func closeNow(_ tab: Tab, recordClosed: Bool = true, deletingPin: Bool = false) {
        guard let section = section(of: tab) else { return }
        let wasSelected = selectedTab === tab
        animate {
            closeNow(tab, in: section, wasSelected: wasSelected, recordClosed: recordClosed, deletingPin: deletingPin)
        }
        scheduleSave()
    }

    private func prepareForRemoval(_ tab: Tab) {
        // Pick what each affected space should show next, before the lists change. In a split,
        // the other side takes the whole page.
        for space in spaces where space.selectedTabID == tab.id {
            space.selectedTabID = space.split?.partner(of: tab.id) ?? neighbour(of: tab, in: space)?.id
        }
        // Keep Firefox tab-succession chains intact when a middle tab closes.
        let adoptedSuccessor = tab.successorTab
        for other in allTabs where other !== tab && other.successorTab === tab {
            other.successorTab = adoptedSuccessor === other ? nil : adoptedSuccessor
        }
        for space in spaces where space.split?.contains(tab.id) == true {
            animate {
                if var split = space.split, split.removing(tab.id) {
                    space.split = split
                } else {
                    space.split = nil
                }
            }
        }
    }

    private func closeNow(
        _ tab: Tab, in section: TabSection, wasSelected: Bool, recordClosed: Bool = true, deletingPin: Bool = false
    ) {
        prepareForRemoval(tab)
        switch section {
        case .favorites where deletingPin:
            guard let profile = profile(containing: tab),
                  let index = profile.favorites.firstIndex(where: { $0 === tab }) else { break }
            if recordClosed, let url = tab.url ?? tab.homeURL {
                let space = currentSpace.profileID == profile.id ? currentSpace : spaces.first { $0.profileID == profile.id }
                remember(ClosedTab(
                    url: url, title: tab.title, spaceID: (space ?? currentSpace).id, index: index, sessionState: tab.sessionState,
                    id: UUID(), closedAt: Date(), profileID: profile.id,
                    pin: .init(isFavourite: true, homeURL: tab.homeURL, customTitle: tab.customTitle)
                ), of: tab)
            }
            ext?.didClose(tab)
            animate { _ = profile.favorites.remove(at: index) }
            tab.tearDown()
        case .pinned where deletingPin:
            guard let space = space(containing: tab) else { break }
            if recordClosed, let url = tab.url ?? tab.homeURL {
                let folder = space.folder(containing: tab)
                remember(ClosedTab(
                    url: url, title: tab.title, spaceID: space.id,
                    index: folder.flatMap { space.topLevelPinnedIndex(containing: $0) } ?? space.pinnedIndex(of: tab.id),
                    folderID: folder?.id, folderIndex: folder?.itemIndex(of: tab.id), sessionState: tab.sessionState,
                    id: UUID(), closedAt: Date(), profileID: space.profileID,
                    pin: .init(isFavourite: false, homeURL: tab.homeURL, customTitle: tab.customTitle)
                ), of: tab)
            }
            ext?.didClose(tab)
            animate { space.removePinned(tab) }
            tab.tearDown()
        case .favorites, .pinned:
            // Pinned tabs only go away when deleted; closing one unloads it and sends it home.
            tab.sleep(resetToHome: true)
        case .tabs:
            if recordClosed, let space = space(containing: tab) {
                let folder = space.folder(containing: tab).flatMap { space.isTabFolder($0) ? $0 : nil }
                let index = folder.flatMap { space.topLevelTabIndex(containing: $0) } ?? space.tabIndex(of: tab.id)
                rememberRegularTab(tab, in: space, at: index, folder: folder)
            }
            ext?.didClose(tab)
            animate { spaces.forEach { $0.removeTab(tab) } }
            tab.tearDown()
        }

        if wasSelected {
            if findVisible {
                tab.clearFind()
                findVisible = false
            }
            activateSelection(previous: nil)
            updateWindowTitle()
        }
    }

    private func rememberRegularTab(_ tab: Tab, in space: Space, at index: Int?, folder: Folder? = nil) {
        guard let url = tab.url else { return }
        remember(ClosedTab(
            url: url, title: tab.title, customTitle: tab.customTitle, spaceID: space.id,
            index: index, folderID: folder?.id, folderIndex: folder?.itemIndex(of: tab.id),
            sessionState: tab.sessionState,
            id: UUID(), closedAt: Date(), profileID: space.profileID,
            pin: tab.homeURL.map { .init(isFavourite: false, homeURL: $0) }
        ), of: tab)
    }

    /// Keeps a tab that is closing for Reopen Closed Tab, and tells extensions.
    private func remember(_ closed: ClosedTab, of tab: Tab) {
        closedTabs.append(closed)
        if closedTabs.count > Self.closedTabLimit { closedTabs.removeFirst(closedTabs.count - Self.closedTabLimit) }
        guard !isPrivate, let closedID = closed.id else { return }
        ExtensionSessionValues.shared.tabClosed(tab.id, as: closedID)
        ExtensionEventPush.shared.emit("sessions.onChanged", args: [])
    }

    /// Closes every tab in the space's tab list (not pinned tabs or favourites) except the one the
    /// space has selected. Each can be brought back with Reopen Closed Tab.
    func clearTabs(in space: Space) {
        let keep = space.selectedTabID
        let closing = space.tabs.filter { $0.id != keep }
        // For a flat list of sleeping tabs, check once that no close needs to prompt,
        // change selection, repair a split or redirect a successor anywhere in the window.
        let selected = Set(spaces.compactMap(\.selectedTabID))
        var seen = Set<UUID>()
        guard closing.count > 1, spaces.contains(where: { $0 === space }),
              space.tabItems.allSatisfy({ $0.tab != nil }), spaces.allSatisfy({ $0.split == nil }),
              closing.allSatisfy({ !$0.isAwake && $0.webView == nil && $0.pdf == nil && !selected.contains($0.id) }),
              allTabs.allSatisfy({ $0.successorTab == nil && seen.insert($0.id).inserted }) else {
            closing.forEach { close($0) }
            return
        }

        animate {
            for tab in closing {
                // In close order the only item that can precede this one is the kept tab.
                // Remove each after its event so extensions still see the right tab list.
                let index = space.tabItems.first?.id == keep ? 1 : 0
                rememberRegularTab(tab, in: space, at: index)
                ext?.didClose(tab)
                space.tabItems.remove(at: index)
                tab.tearDown()
            }
        }
        scheduleSave()
    }

    // MARK: Duplicate tabs

    /// What two tabs must share to count as duplicates: the whole address with its query, and
    /// the fragment only where it looks like an app's route (`#/inbox`, `#!/page`), not a place
    /// on the page. Scheme and host case, and a bare host's missing "/", don't count.
    static func duplicateKey(_ url: URL) -> String {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url.absoluteString }
        if let fragment = parts.percentEncodedFragment, !fragment.hasPrefix("/"), !fragment.hasPrefix("!") {
            parts.percentEncodedFragment = nil
        }
        parts.scheme = parts.scheme?.lowercased()
        if let host = parts.percentEncodedHost {
            parts.percentEncodedHost = host.lowercased()
            if parts.percentEncodedPath.isEmpty { parts.percentEncodedPath = "/" }
        }
        return parts.string ?? url.absoluteString
    }

    /// The tabs Close Duplicate Tabs would close in `space`: of each set showing the same address,
    /// all but the selected one (or else the one used last). Pinned tabs, favourites, tabs playing
    /// sound or in Picture in Picture, and tabs on screen stay; typed text is checked as they close.
    func duplicateTabsToClose(in space: Space? = nil) -> [Tab] {
        let space = space ?? currentSpace
        var groups: [String: [Tab]] = [:]
        var order: [String] = []
        let regular = space.tabs
        lazy var regularIDs = Set(regular.map(ObjectIdentifier.init))
        for tab in regular + space.allPinned + favorites(in: space) {
            guard let url = tab.url else { continue }
            let key = Self.duplicateKey(url)
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(tab)
        }
        var closing: [Tab] = []
        for key in order {
            guard let group = groups[key], group.count > 1 else { continue }
            let keep = group.first { $0.id == space.selectedTabID } ?? group.max { $0.lastActive < $1.lastActive }
            for tab in group where tab !== keep && regularIDs.contains(ObjectIdentifier(tab))
                && !tab.isPlayingAudio && !tab.isInPictureInPicture && !isOnScreen(tab) {
                closing.append(tab)
            }
        }
        return closing
    }

    /// Tabs → Close Duplicate Tabs: closes the current space's duplicates except those with text
    /// typed into them, and says how many went. Each can come back with Reopen Closed Tab.
    func closeDuplicateTabs() {
        let candidates = duplicateTabsToClose()
        guard !candidates.isEmpty else {
            show(Toast(symbol: "checkmark", text: "No duplicate tabs in this space"))
            return
        }
        var answers: [ObjectIdentifier: Bool] = [:]
        var finished = false
        let finish = { [weak self] in
            guard let self, !finished else { return }
            finished = true
            // A page that didn't answer (hung, or still busy) counts as having typed text.
            let closing = candidates.filter { answers[ObjectIdentifier($0)] == true && self.section(of: $0) == .tabs }
            closing.forEach { self.close($0) }
            let kept = candidates.count - closing.count
            let text: String
            if closing.isEmpty {
                text = kept == 1 ? "The duplicate tab has typed text, so it stays open" : "The duplicate tabs have typed text, so they stay open"
            } else {
                text = "Closed \(closing.count) duplicate \(closing.count == 1 ? "tab" : "tabs")" + (MenuShortcuts.keys(#selector(AppDelegate.reopenClosedTab(_:))).map { " · \($0) reopens" } ?? "")
                    + (kept > 0 ? " · \(kept) with typed text kept" : "")
            }
            self.show(Toast(symbol: "square.on.square", text: text))
        }
        for tab in candidates {
            tab.checkUnsavedInput { unsaved in
                answers[ObjectIdentifier(tab)] = unsaved == .none
                if answers.count == candidates.count { finish() }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: finish)
    }

    private func neighbour(of tab: Tab, in space: Space) -> Tab? {
        let regular = space.tabs
        lazy var spaceTabs = regular + space.allPinned + favorites(in: space)
        if let successor = tab.successorTab, successor !== tab, spaceTabs.contains(where: { $0 === successor }) {
            return successor
        }
        if settings.tabs.afterClose == .recent {
            let candidates = spaceTabs.filter { $0 !== tab }
            return candidates.filter { !$0.isHidden }.max { $0.lastActive < $1.lastActive }
                ?? candidates.max { $0.lastActive < $1.lastActive }
        }
        if let i = regular.firstIndex(where: { $0 === tab }) {
            let below = regular[(i + 1)...]
            let above = regular[..<i]
            if settings.tabs.afterClose == .above {
                return above.last { !$0.isHidden } ?? below.first { !$0.isHidden } ?? above.last ?? below.first
            }
            return below.first { !$0.isHidden } ?? above.last { !$0.isHidden } ?? below.first ?? above.last
        }
        // A pinned / favourite tab was closed: fall back to the most recently used awake tab.
        return spaceTabs
            .filter { $0 !== tab && $0.isAwake && !$0.isHidden }
            .max { $0.lastActive < $1.lastActive }
            ?? spaceTabs.filter { $0 !== tab && $0.isAwake }.max { $0.lastActive < $1.lastActive }
    }

    /// Handles a tab row/strip click with ⌘ (toggle multi-select) or ⇧ (range select).
    func handleTabClick(_ tab: Tab, modifiers: NSEvent.ModifierFlags) {
        let flags = modifiers.intersection([.command, .shift])
        guard !flags.isEmpty else {
            select(tab)
            return
        }
        if flags.contains(.command) {
            if multiSelectedTabIDs.isEmpty, let current = selectedTab {
                multiSelectedTabIDs.insert(current.id)
            }
            if multiSelectedTabIDs.contains(tab.id) {
                multiSelectedTabIDs.remove(tab.id)
            } else {
                multiSelectedTabIDs.insert(tab.id)
            }
            multiSelectionAnchorID = tab.id
        } else if flags.contains(.shift) {
            let ordered = orderedTabs(in: currentSpace)
            let anchorID = multiSelectionAnchorID ?? selectedTab?.id ?? tab.id
            if let a = ordered.firstIndex(where: { $0.id == anchorID }),
               let b = ordered.firstIndex(where: { $0.id == tab.id }) {
                let lo = min(a, b), hi = max(a, b)
                multiSelectedTabIDs = Set(ordered[lo...hi].map(\.id))
            } else {
                multiSelectedTabIDs.insert(tab.id)
            }
        }
    }

    /// Returns the multi-selected tabs (in space order) when `tab` is part of a multi-selection,
    /// otherwise just `[tab]`.
    func multiSelectedTabs(including tab: Tab) -> [Tab] {
        guard multiSelectedTabIDs.count > 1, multiSelectedTabIDs.contains(tab.id) else { return [tab] }
        let ordered = orderedTabs(in: currentSpace)
        let matched = ordered.filter { multiSelectedTabIDs.contains($0.id) }
        return matched.isEmpty ? [tab] : matched
    }

    func closeTabs(_ tabs: [Tab]) {
        multiSelectedTabIDs.removeAll()
        for tab in tabs { close(tab) }
    }

    /// A change of profile rebuilds the viewer. Ask before detaching anything, so
    /// cancelling leaves the whole selection in its original window and space.
    private func waitingForPDFs(_ tabs: [Tab], from source: BrowserState, to space: Space, retry: @escaping () -> Void) -> Bool {
        let edited = tabs.filter { tab in
            guard tab.pdf?.hasUnsavedChanges == true, let profile = source.profile(containing: tab) else { return false }
            return profile.id != space.profileID
        }
        guard !edited.isEmpty else { return false }
        Task { @MainActor in
            guard await source.keepPDFChanges(in: edited, before: "move to another profile"),
                  Self.all.contains(where: { $0 === self }), spaces.contains(where: { $0 === space }),
                  tabs.allSatisfy({ source.section(of: $0) != nil }) else { return }
            retry()
        }
        return true
    }

    func moveTabs(_ tabs: [Tab], to section: TabSection, in space: Space? = nil, folder: Folder? = nil, at index: Int? = nil) {
        guard !tabs.isEmpty else { return }
        if tabs.count == 1 {
            move(tabs[0], to: section, in: space, folder: folder, at: index)
            return
        }
        if let space, waitingForPDFs(tabs, from: self, to: space, retry: {
            self.moveTabs(tabs, to: section, in: space, folder: folder, at: index)
        }) { return }
        // Regular tabs default to the front. Advance past each one so the group keeps its order.
        let regular = section == .tabs || (section == .pinned && settings.tabs.unifiedTabArea)
        var insertAt = index ?? (regular && folder == nil ? 0 : nil)
        for tab in tabs {
            move(tab, to: section, in: space, folder: folder, at: insertAt)
            if let current = insertAt { insertAt = current + 1 }
        }
    }

    func closeSelectedTab() {
        if multiSelectedTabIDs.count > 1 {
            let targets = orderedTabs(in: currentSpace).filter { multiSelectedTabIDs.contains($0.id) }
            if !targets.isEmpty {
                closeTabs(targets)
                return
            }
        }
        if let tab = selectedTab {
            close(tab)
        } else {
            window?.performClose(nil)
        }
    }

    /// Brings back the last closed tab in its old space and place, with its back / forward history.
    func reopenClosedTab() {
        guard restored else { return }
        _ = restoreSession(id: nil)
    }

    /// Never hand a saved navigation stack to another profile's website data store.
    func reopeningSpace(original: UUID, owner: UUID?) -> Space? {
        let old = spaces.first { $0.id == original }
        guard let id = owner ?? old?.profileID, let profile = profiles.first(where: { $0.id == id }) else { return nil }
        if let old, old.profileID == id { return old }
        if currentSpace.profileID == id { return currentSpace }
        if let space = spaces.first(where: { $0.profileID == id }) { return space }
        let space = addSpace(select: false)
        space.profileID = id
        space.name = profile.name
        return space
    }

    /// Whether Reopen Closed Tab has anything to bring back.
    var hasClosedTabs: Bool { restored && !closedTabs.isEmpty }

    /// Forgets recently closed tabs (with their history) and the archive, when history is cleared.
    func forgetClosedTabs(profileID: UUID? = nil) {
        for state in isPrivate ? [self] : Self.normalWindows {
            guard let profileID else {
                state.closedWindows.removeAll()
                state.closedTabs.removeAll()
                state.archivedTabs.removeAll()
                continue
            }
            // Legacy entries without a surviving space have no known owner. Only a
            // global clear can safely remove them.
            let owned = Set(state.spaces.filter { $0.profileID == profileID }.map(\.id))
            state.closedWindows = state.closedWindows.compactMap { $0.removing(profileID, spacesTo: nil) }
            state.closedTabs.removeAll { $0.profileID.map { $0 == profileID } ?? owned.contains($0.spaceID) }
            state.archivedTabs.removeAll { $0.profileID.map { $0 == profileID } ?? owned.contains($0.spaceID) }
        }
        // The previous launch's copy can still list a tab as open after it was closed.
        // Checkpoint the cleaned live windows immediately, including all other profiles.
        saveNow(refreshRecovery: true)
    }

    /// Opens the History page in a new tab, or goes to the tab already showing it in this space.
    func showHistory() {
        let space = currentSpace
        let showing = (space.tabs + space.allPinned + favorites).first { InternalPage(url: $0.url) == .history }
        if let showing {
            select(showing)
        } else {
            newTab(url: InternalPage.history.url)
        }
    }

    /// Opens the Bookmarks page in a new tab, or goes to the tab already showing it in this space.
    func showBookmarks() {
        let space = currentSpace
        let showing = (space.tabs + space.allPinned + favorites).first { InternalPage(url: $0.url) == .bookmarks }
        if let showing {
            select(showing)
        } else {
            newTab(url: InternalPage.bookmarks.url)
        }
    }

    /// Takes in tabs made outside the usual paths (an import from another browser): they need
    /// to know their window, and extensions need to hear about them.
    func adopt(_ tabs: [Tab]) {
        for tab in tabs {
            tab.browser = self
            ext?.didOpen(tab)
        }
        scheduleSave()
    }

    // MARK: WebExtension sessions API (chrome.sessions)

    /// Gives legacy closed tabs (saved before these fields existed) an id and close time.
    private func ensureClosedTabIDs() {
        var changed = false
        for i in closedTabs.indices {
            if closedTabs[i].id == nil { closedTabs[i].id = UUID(); changed = true }
            if closedTabs[i].closedAt == nil { closedTabs[i].closedAt = Date(); changed = true }
        }
        if changed { scheduleSave() }
    }

    /// Recently closed tabs, newest first, in the shape `chrome.sessions.getRecentlyClosed` expects.
    func recentlyClosedSessions(maxResults: Int) -> [[String: Any]] {
        ensureClosedTabIDs()
        return closedTabs.reversed().prefix(max(0, maxResults)).compactMap { closed in
            guard let id = closed.id else { return nil }
            return [
                "lastModified": (closed.closedAt ?? Date()).timeIntervalSince1970 * 1000,
                "tab": [
                    "sessionId": id.uuidString,
                    "url": closed.url.absoluteString,
                    "title": closed.title,
                    "index": max(0, closed.index ?? 0),
                ],
            ]
        }
    }

    /// The ids of the recently closed tabs (those saved with one).
    var closedTabIDs: [UUID] { closedTabs.compactMap(\.id) }

    /// `sessions.forgetClosedTab`: drops one closed tab from the list; false if there's no such tab.
    func forgetClosedTab(id: String) -> Bool {
        ensureClosedTabIDs()
        guard let index = closedTabs.firstIndex(where: { $0.id?.uuidString == id }) else { return false }
        closedTabs.remove(at: index)
        if !isPrivate { ExtensionEventPush.shared.emit("sessions.onChanged", args: []) }
        scheduleSave()
        return true
    }

    /// The recently closed tabs for the History menu, newest first.
    func recentlyClosedForMenu(limit: Int) -> [(id: String, title: String, url: URL)] {
        ensureClosedTabIDs()
        return closedTabs.reversed().prefix(limit).compactMap { closed in
            closed.id.map { ($0.uuidString, closed.pin?.customTitle ?? closed.customTitle ?? closed.title, closed.url) }
        }
    }

    /// Reopens a closed tab by its session id (nil = the most recent), with its history. Returns the
    /// restored session in Chrome's shape, or nil if there is nothing to restore.
    func restoreSession(id: String?) -> [String: Any]? {
        ensureClosedTabIDs()
        let index = id.map { id in closedTabs.firstIndex { $0.id?.uuidString == id } } ?? closedTabs.indices.last
        guard let index, let space = reopeningSpace(original: closedTabs[index].spaceID, owner: closedTabs[index].profileID)
        else { return nil }
        let closed = closedTabs.remove(at: index)
        if !isPrivate { ExtensionEventPush.shared.emit("sessions.onChanged", args: []) }
        if space !== currentSpace, let i = spaces.firstIndex(where: { $0 === space }) { switchSpace(to: i) }
        let tab = Tab(
            url: closed.url, title: closed.title, homeURL: closed.pin?.homeURL, sessionState: closed.loadSessionState()
        )
        tab.customTitle = closed.pin?.customTitle ?? closed.customTitle
        tab.browser = self
        if !isPrivate, let closedID = closed.id { ExtensionSessionValues.shared.tabReopened(closedID, as: tab.id) }
        if let pin = closed.pin, pin.isFavourite {
            let profile = profile(for: space)
            let at = closed.insertionIndex(tabCount: profile.favorites.count, defaultPosition: .bottom)
            animate { profile.favorites.insert(tab, at: at) }
        } else if closed.pin != nil, !settings.tabs.unifiedTabArea {
            if let folder = space.pinnedFolders.first(where: { $0.id == closed.folderID }) {
                animate { folder.insertItem(.tab(tab), at: closed.folderIndex) }
            } else {
                let at = closed.insertionIndex(tabCount: space.pinnedItems.count, defaultPosition: .bottom)
                animate { space.pinnedItems.insert(.tab(tab), at: at) }
            }
        } else if let folderID = closed.folderID,
           let folder = space.tabFolders.first(where: { $0.id == folderID }) {
            let at = min(max(0, closed.folderIndex ?? folder.items.count), folder.items.count)
            animate { folder.insertItem(.tab(tab), at: at) }
        } else {
            let atIndex = closed.insertionIndex(tabCount: space.tabItems.count, defaultPosition: settings.tabs.newTabPosition)
            animate { space.insertTab(tab, at: atIndex) }
        }
        tab.wake()
        ext?.didOpen(tab)
        select(tab)
        scheduleSave()
        return [
            "tab": [
                "sessionId": closed.id?.uuidString ?? "",
                "url": closed.url.absoluteString,
                "title": closed.title,
            ],
        ]
    }

    /// Gives a tab its own name in the sidebar. An empty name, or the page's own title, goes
    /// back to showing the page's title.
    func rename(_ tab: Tab, to name: String) {
        let trimmed = name.trimmed
        tab.customTitle = trimmed.isEmpty || trimmed == tab.pageTitle ? nil : trimmed
        if renamingTabID == tab.id { renamingTabID = nil }
        if tab === selectedTab { updateWindowTitle() }
        scheduleSave()
    }

    /// Shows a pinned tab and takes it back to the page it was pinned on.
    func returnHome(_ tab: Tab) {
        if selectedTab !== tab { select(tab) }
        tab.returnHome()
        focusWebView()
    }

    /// A copy of the tab beside it, with its back / forward history and its name, as in
    /// Safari and Chrome.
    @discardableResult
    func duplicate(
        _ tab: Tab, select: Bool = true, extensionIndex: Int? = nil, pinned: Bool = false, opener: Tab? = nil
    ) -> Tab? {
        guard let url = tab.url else { return nil }
        let copy = newTab(
            url: url, select: select, after: opener, beside: opener == nil && extensionIndex == nil ? tab : nil,
            sessionState: tab.sessionState, extensionIndex: extensionIndex, pinned: pinned
        )
        copy.customTitle = tab.customTitle
        copy.title = tab.title
        return copy
    }

    func selectAdjacentTab(offset: Int) {
        let list = orderedTabs(in: currentSpace)
        guard !list.isEmpty else { return }
        let current = selectedTab.flatMap { t in list.firstIndex { $0 === t } } ?? (offset > 0 ? -1 : 0)
        let next = (current + offset + list.count) % list.count
        select(list[next])
    }

    func selectTab(atOrdinal ordinal: Int) {
        let list = orderedTabs(in: currentSpace)
        guard !list.isEmpty else { return }
        select(ordinal >= 9 ? list[list.count - 1] : list[min(ordinal - 1, list.count - 1)])
    }

    /// Moves a tab between favourites / pinned / regular, or reorders within a section.
    /// For `.pinned`, `index` is a place in the space's `pinnedItems` (among folders and pinned
    /// tabs), or with `folder`, a place in that folder. For `.tabs`, `index` is a place in
    /// `tabItems` (or inside a unified folder when `folder` is set).
    func move(_ tab: Tab, to section: TabSection, in space: Space? = nil, folder: Folder? = nil, at index: Int? = nil,
              fromProfile: UUID? = nil) {
        if let space, tab.pdf != nil, waitingForPDFs([tab], from: self, to: space, retry: {
            self.move(tab, to: section, in: space, folder: folder, at: index, fromProfile: fromProfile)
        }) { return }
        let effectiveSection: TabSection = (section == .pinned && settings.tabs.unifiedTabArea) ? .tabs : section
        let oldIndex = allTabs.firstIndex { $0 === tab }
        let oldSection = self.section(of: tab)
        let oldPinned = oldSection.map { $0 != .tabs } ?? false
        let destination = space ?? self.space(containing: tab) ?? currentSpace
        let oldProfile = fromProfile ?? profile(containing: tab)?.id
        let previousSelected = selectedTab
        var fallbacks: [UUID: Tab] = [:]
        for s in spaces where s.selectedTabID == tab.id {
            if let next = neighbour(of: tab, in: s) { fallbacks[s.id] = next }
        }

        animate {
            profiles.forEach { $0.favorites.removeAll { $0 === tab } }
            spaces.forEach { s in
                s.removePinned(tab)
                s.removeTab(tab)
            }
            switch effectiveSection {
            case .favorites:
                let profile = profile(for: destination)
                profile.favorites.insert(tab, at: min(index ?? profile.favorites.count, profile.favorites.count))
            case .pinned where folder != nil && destination.isPinnedFolder(folder!):
                let folder = folder!
                folder.insertItem(.tab(tab), at: index)
            case .pinned:
                let count = destination.pinnedItems.count
                destination.pinnedItems.insert(.tab(tab), at: min(index ?? count, count))
            case .tabs where folder != nil && destination.isTabFolder(folder!):
                let folder = folder!
                folder.insertItem(.tab(tab), at: index)
            case .tabs:
                destination.insertTab(tab, at: index ?? 0)
            }
        }

        if effectiveSection == .tabs {
            if !settings.tabs.unifiedTabArea || oldSection == .favorites {
                tab.homeURL = nil
            }
        } else if tab.homeURL == nil {
            tab.homeURL = tab.url
        }
        // Moved to a profile with other cookies.
        if tab.isAwake || (oldProfile != nil && oldProfile != destination.profileID) {
            tab.moveToDataStore(profile(for: destination).dataStore)
        }

        pruneSplits()
        // Any space that had `tab` selected and no longer holds it (e.g. "Move to Space" or
        // "Remove from Favourites") gets a neighbour — including pinned/favourite tabs.
        var currentSelectionChanged = false
        for s in spaces where s.selectedTabID == tab.id && self.tab(withID: tab.id, in: s) == nil {
            let candidate = fallbacks[s.id].flatMap { self.tab(withID: $0.id, in: s) }
                ?? s.tabs.first
                ?? s.allPinned.first
                ?? favorites(in: s).first
            s.selectedTabID = candidate?.id
            if s === currentSpace { currentSelectionChanged = true }
        }
        if currentSelectionChanged {
            activateSelection(previous: previousSelected)
            selectionDidChange(from: previousSelected)
            updateWindowTitle()
        }
        let newIndex = allTabs.firstIndex { $0 === tab }
        let newPinned = effectiveSection != .tabs
        // Extensions hear of a dragged-in file's tab only once it is dropped and opens.
        if oldPinned != newPinned, !tab.isDropPreview { ext?.didChange(tab, properties: .pinned) }
        if let oldIndex, let newIndex, oldIndex != newIndex, !tab.isDropPreview { ext?.didMove(tab, fromIndex: oldIndex) }
        scheduleSave()
    }

    // MARK: Split view

    /// The split showing in the current space: its selected tab is one of the panes, and every
    /// pane is still in the space.
    var visibleSplit: SplitPair? {
        guard !spaces.isEmpty, let split = currentSpace.split, split.tabs.count >= 2,
              split.contains(currentSpace.selectedTabID),
              split.tabs.allSatisfy({ tab(withID: $0, in: currentSpace) != nil })
        else { return nil }
        return split
    }

    /// All tabs showing in the current split, in left-to-right pane order.
    var splitTabs: [Tab] {
        guard let split = visibleSplit else { return [] }
        return split.tabs.compactMap { tab(withID: $0, in: currentSpace) }
    }

    /// Every pane of the visible split other than the selected tab.
    var splitPartners: [Tab] {
        guard let selected = currentSpace.selectedTabID else { return [] }
        return splitTabs.filter { $0.id != selected }
    }

    /// The next pane beside the selected one in a split.
    var splitPartner: Tab? {
        guard let split = visibleSplit, let id = split.partner(of: currentSpace.selectedTabID) else { return nil }
        return tab(withID: id, in: currentSpace)
    }

    /// The selected tab, any other pane of its split, or the open Peek card.
    func isOnScreen(_ tab: Tab) -> Bool {
        if peekTab === tab { return true }
        // Idle and memory-pressure checks ask about every tab. Only look up the
        // actual tab objects for the few IDs that could be visible.
        guard !spaces.isEmpty, isShowing(tab, in: currentSpace) else { return false }
        return tab === selectedTab || splitPartners.contains { $0 === tab }
    }

    /// Whether a space shows this tab when it is the current one (selected, or another pane of its split).
    private func isShowing(_ tab: Tab, in space: Space) -> Bool {
        space.selectedTabID == tab.id || (space.split.map { $0.contains(tab.id) && $0.contains(space.selectedTabID) } ?? false)
    }

    /// Whether this tab can join the current split (or start one beside the selected tab).
    func canSplit(with other: Tab) -> Bool {
        guard !spaces.isEmpty, let current = selectedTab, current !== other,
              visibleSplit?.contains(other.id) != true else { return false }
        return tab(withID: other.id, in: currentSpace) != nil
    }

    /// Opens `other` in split view beside the selected tab and gives it focus. When already in a
    /// 2- or 3-pane split, adds a new pane (up to 4 panes); when at 4 panes, replaces the pane
    /// next to the focused one.
    func split(with other: Tab) {
        guard canSplit(with: other), let current = selectedTab else { return }
        let space = currentSpace
        animate {
            if var split = visibleSplit {
                if split.canAddPane {
                    let insertAt = (split.tabs.firstIndex(of: current.id) ?? (split.tabs.count - 1)) + 1
                    split.tabs.insert(other.id, at: min(insertAt, split.tabs.count))
                    split.resetWeights()
                } else if let idx = split.tabs.firstIndex(of: current.id) {
                    let replaceAt = (idx + 1) % split.tabs.count
                    split.tabs[replaceAt] = other.id
                }
                space.split = split
            } else {
                space.split = SplitPair(leading: current.id, trailing: other.id)
            }
        }
        select(other)
    }

    /// Whether `dragged` can be dropped onto `target` to show the two side by side: two tabs of
    /// the current space (or its favourites).
    func canPair(_ dragged: Tab, with target: Tab) -> Bool {
        guard !spaces.isEmpty, dragged !== target else { return false }
        return tab(withID: dragged.id, in: currentSpace) != nil && tab(withID: target.id, in: currentSpace) != nil
    }

    /// A tab dropped onto another: the two side by side, the dropped one on the right with the keyboard.
    func pair(_ dragged: Tab, with target: Tab) {
        guard canPair(dragged, with: target) else { return }
        let space = currentSpace
        animate { space.split = SplitPair(leading: target.id, trailing: dragged.id) }
        select(dragged)
        scheduleSave()
    }

    /// Whether a tab dragged over the page can go on one side of it.
    func canPlace(_ tab: Tab) -> Bool {
        guard !spaces.isEmpty, selectedTab != nil, self.tab(withID: tab.id, in: currentSpace) != nil else { return false }
        return visibleSplit != nil || tab !== selectedTab
    }

    /// A tab dropped on a specific pane (or leading/trailing side when single-pane): opens a split,
    /// replaces that pane, or swaps panes if `tab` is already in the split.
    func place(_ tab: Tab, leading: Bool) {
        place(tab, paneIndex: leading ? 0 : 1)
    }

    func place(_ tab: Tab, paneIndex: Int) {
        guard canPlace(tab), let current = selectedTab else { return }
        let space = currentSpace
        var split: SplitPair
        if let showing = visibleSplit {
            split = showing
            let clamped = max(0, min(paneIndex, split.tabs.count - 1))
            if split.tabs[clamped] == tab.id {
                select(tab)
                return
            }
            if let existing = split.tabs.firstIndex(of: tab.id) {
                split.tabs.swapAt(existing, clamped)
                if existing < split.weights.count, clamped < split.weights.count {
                    split.weights.swapAt(existing, clamped)
                }
            } else {
                split.tabs[clamped] = tab.id
            }
        } else {
            split = paneIndex == 0
                ? SplitPair(leading: tab.id, trailing: current.id)
                : SplitPair(leading: current.id, trailing: tab.id)
        }
        animate { space.split = split }
        select(tab)
        scheduleSave()
    }

    /// Takes a tab out of its space's split; if 2+ panes remain, keeps the remaining split intact.
    func leaveSplit(_ tab: Tab) {
        for space in spaces where space.split?.contains(tab.id) == true {
            animate {
                if var split = space.split, split.removing(tab.id) {
                    space.split = split
                } else {
                    space.split = nil
                }
            }
        }
        scheduleSave()
    }

    /// ⌘\: a new tab beside this one (the command bar asks where to), or back to one page.
    func toggleSplit() {
        if visibleSplit != nil {
            closeSplit()
        } else if selectedTab != nil {
            openCommandBar(.splitTab)
        }
    }

    /// Opens the split command bar to add another pane (up to 4 panes total).
    func addSplitPane() {
        guard selectedTab != nil, visibleSplit == nil || visibleSplit?.canAddPane == true else { return }
        openCommandBar(.splitTab)
    }

    /// Back to one page: the pane with the keyboard stays.
    func closeSplit() {
        guard visibleSplit != nil else { return }
        let space = currentSpace
        let partners = splitPartners
        animate { space.split = nil }
        for partner in partners { partner.lastActive = Date() }
        focusWebView()
        scheduleSave()
    }

    func swapSplitSides() {
        guard var split = visibleSplit, split.tabs.count >= 2 else { return }
        if split.tabs.count == 2 {
            split.tabs.swapAt(0, 1)
            split.weights.swapAt(0, 1)
        } else {
            let firstTab = split.tabs.removeFirst()
            split.tabs.append(firstTab)
            if !split.weights.isEmpty {
                let firstWeight = split.weights.removeFirst()
                split.weights.append(firstWeight)
            }
        }
        let space = currentSpace
        animate { space.split = split }
        scheduleSave()
    }

    /// Gives the keyboard to the next pane of the split.
    func focusOtherSplitSide() {
        if let partner = splitPartner { select(partner) }
    }

    /// Sets the leading side's share of the width (2-pane compatibility).
    func setSplitFraction(_ fraction: Double) {
        guard var split = visibleSplit else { return }
        split.fraction = min(max(fraction, SplitPair.fractionRange.lowerBound), SplitPair.fractionRange.upperBound)
        currentSpace.split = split
    }

    /// Sets normalized pane weights directly (e.g. after dragging any divider in a 2–4 pane split).
    func setSplitWeights(_ weights: [Double]) {
        guard var split = visibleSplit, weights.count == split.tabs.count else { return }
        split = SplitPair(tabs: split.tabs, weights: weights)
        currentSpace.split = split
    }

    func resetSplitWeights() {
        guard var split = visibleSplit else { return }
        split.resetWeights()
        currentSpace.split = split
    }

    /// A click in a page. In a split, the pane clicked becomes the selected tab, so the toolbar,
    /// find and menus act on it.
    func pageWasClicked(_ tab: Tab) {
        if splitPartners.contains(where: { $0 === tab }) { select(tab) }
    }

    private func watchFirstResponder() {
        responderObservation = window?.observe(\.firstResponder, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async { self?.firstResponderDidChange() }
        }
    }

    /// Another pane of the split took the keyboard: it becomes the selected tab.
    private func firstResponderDidChange() {
        guard let responder = window?.firstResponder as? NSView else { return }
        for partner in splitPartners {
            let views = [partner.webView, partner.pdf?.isReady == true ? partner.pdf?.contentView : nil].compactMap { $0 }
            if views.contains(where: { responder === $0 || responder.isDescendant(of: $0) }) {
                select(partner)
                return
            }
        }
    }

    /// Keeps only the first of tabs with the same ID. Sidebar sync used to add another copy of a
    /// synced file: tab each time it ran, and the lists draw a repeated ID as an empty row.
    private func dropRepeatedTabs() {
        var seen = Set<UUID>()
        func unique(_ items: [PinnedItem]) -> [PinnedItem] {
            items.filter { item in
                switch item {
                case .tab(let tab): return seen.insert(tab.id).inserted
                case .folder(let folder):
                    folder.items = unique(folder.items)
                    return true
                }
            }
        }
        for profile in profiles { profile.favorites = profile.favorites.filter { seen.insert($0.id).inserted } }
        for space in spaces {
            space.pinnedItems = unique(space.pinnedItems)
            space.tabItems = unique(space.tabItems)
        }
    }

    /// Forgets split panes whose tabs have left their space (moved, or gone with a profile).
    func pruneSplits() {
        for space in spaces {
            guard let split = space.split else { continue }
            let remaining = split.tabs.enumerated().filter { tab(withID: $0.element, in: space) != nil }
            if remaining.count < 2 {
                space.split = nil
            } else if remaining.count != split.tabs.count {
                let keptTabs = remaining.map(\.element)
                let keptWeights = remaining.map { $0.offset < split.weights.count ? split.weights[$0.offset] : 1.0 }
                space.split = SplitPair(tabs: keptTabs, weights: keptWeights)
            }
        }
    }

    // MARK: Navigation

    /// ⌘T. With the New Tab page on for this layout, an empty tab opens and the address is typed
    /// into it; otherwise just the command bar, whose result gets a new tab.
    func openNewTab() {
        if settings.tabs.newTabPage(for: tabLayout), selectedTab?.showsNewTabPage != true {
            newTab(url: nil).isNewTabPage = true
        }
        openCommandBar(.newTab)
    }

    func openCommandBar(_ mode: CommandBarMode) {
        // ⌘L on an empty New Tab page fills it in, as ⌘T would.
        let blank = selectedTab?.showsNewTabPage ?? true
        let resolved: CommandBarMode = (mode == .editCurrent && blank) || (mode == .splitTab && selectedTab == nil) ? .newTab : mode
        let wasOpen = commandBar != nil
        animate(Motion.snappy) { commandBar = resolved }
        // Take the keyboard from the page right away, so nothing typed before the bar's field
        // is on screen lands in a text field on the page. The field takes it next.
        if !wasOpen, let window, window.firstResponder is WKWebView {
            window.makeFirstResponder(nil)
        }
    }

    func closeCommandBar() {
        guard commandBar != nil else { return }
        animate(Motion.quick) { commandBar = nil }
        focusWebView()
    }

    /// What Paste and Go would open: the text on the clipboard, if there is any.
    var pasteAndGoText: String? {
        guard let text = NSPasteboard.general.string(forType: .string)?.trimmed, !text.isEmpty else { return nil }
        // A long block of text isn't something to go to; keep it to what fits an address bar.
        return text.count <= 2048 ? text.replacingOccurrences(of: "\n", with: " ") : nil
    }

    /// Paste and Go: opens the clipboard's address (or searches for its text) in this tab, or
    /// in a new tab when there is none or `inNewTab`.
    func pasteAndGo(inNewTab: Bool = false) {
        guard let text = pasteAndGoText else { return }
        closeCommandBar()
        open(input: text, mode: inNewTab || selectedTab == nil ? .newTab : .editCurrent)
    }

    func open(input: String, mode: CommandBarMode) {
        let text = input.trimmed
        guard !text.isEmpty else { return }
        open(url: Self.resolve(text, engine: settings.general.searchEngine), mode: mode)
    }

    func open(url: URL, mode: CommandBarMode) {
        if mode == .newTab, let tab = selectedTab, tab.showsNewTabPage {
            tab.load(url)
            focusWebView()
        } else if mode == .editCurrent, let tab = selectedTab {
            tab.load(url)
            focusWebView()
        } else if mode == .splitTab, let current = selectedTab {
            split(with: newTab(url: url, select: false, in: currentSpace, beside: current))
        } else {
            newTab(url: url)
        }
    }

    /// Turns what was typed into the address bar into a URL: a bang's site (when the Bangs mod is
    /// on), the address it names, or a search (`AddressResolver`). `javascript:` is searched rather
    /// than run unless `allowingScripts` (a bookmarklet's address).
    static func resolve(_ input: String, engine: SearchEngine, allowingScripts: Bool = false) -> URL {
        if AppSettings.shared.mods.bangs, let bang = BangStore.shared.match(input.trimmed)?.url { return bang }
        return AddressResolver.resolve(input, allowingScripts: allowingScripts) { engine.searchURL(for: $0) }
    }

    func copyCurrentURL() {
        guard let url = selectedTab?.url else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.absoluteString, forType: .string)
        show(Toast(symbol: "link", text: "Copied link"))
    }

    func copyCurrentCleanURL() {
        guard let url = selectedTab?.url else { return }
        let cleaned = TrackingParameters.cleaned(url)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(cleaned.absoluteString, forType: .string)
        show(Toast(symbol: "sparkles", text: cleaned == url ? "Copied link" : "Copied clean link"))
    }

    func copyCurrentMarkdownLink() {
        guard let tab = selectedTab, let url = tab.url else { return }
        let target = AppSettings.shared.mods.stripTrackingParams ? TrackingParameters.cleaned(url) : url
        let escapedTitle = tab.displayTitle
            .replacingOccurrences(of: "[", with: "\\[")
            .replacingOccurrences(of: "]", with: "\\]")
        let markdown = "[\(escapedTitle)](\(target.absoluteString))"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(markdown, forType: .string)
        show(Toast(symbol: "doc.plaintext", text: "Copied Markdown link"))
    }

    func shareCurrentPage() {
        guard let url = selectedTab?.url, let window, let content = window.contentView else { return }
        let picker = NSSharingServicePicker(items: [url])
        if let anchor = PageMenu.anchor, anchor.window === window {
            picker.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
        } else {
            let rect = NSRect(x: content.bounds.midX - 1, y: content.bounds.maxY - 40, width: 2, height: 2)
            picker.show(relativeTo: rect, of: content, preferredEdge: .minY)
        }
    }

    func show(_ toast: Toast) {
        animate(Motion.snappy) { self.toast = toast }
        DispatchQueue.main.asyncAfter(deadline: .now() + toast.duration) { [weak self] in
            guard let self, self.toast?.id == toast.id else { return }
            self.animate(Motion.smooth) { self.toast = nil }
        }
    }

    // MARK: Spaces

    func switchSpace(to index: Int, activate: Bool = true) {
        guard spaces.indices.contains(index) else { return }
        if !multiSelectedTabIDs.isEmpty { multiSelectedTabIDs.removeAll() }
        let previous = selectedTab
        if tabLayout == .horizontal { previous?.capturePreviewSnapshot() }
        previous?.lastActive = Date()
        animate(Motion.smooth) {
            currentSpaceIndex = index
            pagerPosition = Double(index)
        }
        if activate {
            spaceDidChange(previous: previous, settling: true)
        } else {
            pendingSpaceActivation?.work.cancel()
            pendingSpaceActivation = nil
            ext?.spaceDidChange()
        }
    }

    /// `settling` says the sidebar is sliding to the new space. Building a web view takes tens of
    /// milliseconds on the main thread (more for another profile's cookie store), which would
    /// stall that slide, so a sleeping tab is woken once it has landed. Scrolling through
    /// several spaces wakes only the one the scroll stops on.
    func spaceDidChange(previous: Tab?, settling: Bool = false) {
        ext?.spaceDidChange()
        let from = pendingSpaceActivation?.from ?? previous
        pendingSpaceActivation?.work.cancel()
        pendingSpaceActivation = nil
        if settling, selectedTab?.isAwake == false || splitPartners.contains(where: { !$0.isAwake }) {
            let work = DispatchWorkItem { [weak self] in
                self?.pendingSpaceActivation = nil
                self?.activateSelection(previous: from)
            }
            pendingSpaceActivation = (work, from)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
        } else {
            activateSelection(previous: from)
        }
        selectionDidChange(from: previous)
        if findVisible {
            previous?.clearFind()
            findVisible = false
        }
        updateWindowTitle()
        scheduleSave()
    }

    private func activateSelection(previous: Tab?) {
        if let tab = selectedTab {
            if tab.isHidden { ExtensionTabs.shared.unhide(tab) }
            tab.wake()
            tab.lastActive = Date()
            if previous !== tab { ext?.didActivate(tab, previous: previous) }
            tab.didBecomeVisible()
        }
        for partner in splitPartners {
            partner.wake()
            partner.didBecomeVisible()
        }
        if commandBar == nil { focusWebView() }
    }

    func switchSpace(by offset: Int) {
        let next = currentSpaceIndex + offset
        guard spaces.indices.contains(next) else { return }
        switchSpace(to: next)
    }

    @discardableResult
    func addSpace(name: String = "New Space", profileID chosenProfile: UUID? = nil, select: Bool = true) -> Space {
        let used = Set(spaces.map(\.colorHex))
        let color = Space.palette.first { !used.contains($0) } ?? Space.palette[spaces.count % Space.palette.count]
        let usedIcons = Set(spaces.map(\.icon))
        let icon = Space.icons.first { !usedIcons.contains($0) } ?? "sparkles"
        let profileID = chosenProfile ?? (spaces.isEmpty ? (profiles.first ?? placeholderProfile).id : currentSpace.profileID)
        let space = Space(name: name, icon: icon, colorHex: color, profileID: profileID)
        animate { spaces.append(space) }
        if select {
            switchSpace(to: spaces.count - 1)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in self?.editingSpaceID = space.id }
        } else {
            scheduleSave()
        }
        return space
    }

    /// Reorders spaces, keeping the one on screen selected.
    func moveSpace(from source: Int, to destination: Int, animated: Bool = true) {
        guard spaces.indices.contains(source), spaces.indices.contains(destination), source != destination else { return }
        let current = currentSpace
        let apply = {
            let space = self.spaces.remove(at: source)
            self.spaces.insert(space, at: destination)
            self.currentSpaceIndex = self.spaces.firstIndex { $0 === current } ?? 0
            self.pagerPosition = Double(self.currentSpaceIndex)
        }
        if animated { animate { apply() } } else { apply() }
        scheduleSave()
    }

    /// Asks before deleting a space, since its tabs go with it. Every "Delete Space" control goes
    /// through here.
    func confirmDelete(_ space: Space, from host: Prompt.Host = .browser) {
        guard spaces.count > 1 else { return }
        let tabCount = space.allPinned.count + space.tabs.count
        var prompt = Prompt(
            host: host,
            symbol: space.icon,
            symbolColor: space.color,
            title: "Delete “\(space.name)”?",
            subtitle: tabCount == 0 ? "No tabs" : tabCount == 1 ? "1 tab" : "\(tabCount) tabs",
            message: tabCount == 0 ? nil : "Its tabs will be closed too. This can’t be undone.",
            confirmTitle: "Delete Space",
            destructive: true
        )
        if host == .browser { prompt.browser = self }
        Task { @MainActor in
            guard await PromptPresenter.present(prompt), spaces.contains(where: { $0 === space }),
                  await keepPDFChanges(in: space.allPinned + space.tabs, before: "delete the space") else { return }
            delete(space)
        }
    }

    func delete(_ space: Space) {
        guard spaces.count > 1, let index = spaces.firstIndex(where: { $0 === space }) else { return }
        let previous = selectedTab
        for tab in space.allPinned + space.tabs {
            ext?.didClose(tab)
            tab.tearDown()
        }
        let newIndex = currentSpaceIndex > index || currentSpaceIndex == spaces.count - 1
            ? max(0, currentSpaceIndex - 1) : currentSpaceIndex
        animate(Motion.smooth) {
            spaces.remove(at: index)
            currentSpaceIndex = min(newIndex, spaces.count - 1)
            pagerPosition = Double(currentSpaceIndex)
        }
        ext?.forgetLinks(to: space.id)
        spaceDidChange(previous: previous)
    }

    // MARK: Folders

    /// Adds a folder to a space (or inside `parent` as a nested subfolder), optionally moving a tab
    /// into it, and starts editing its name. Not `interactive` (an extension's `tabs.group`), it is
    /// only added: the sidebar, space and name field are left alone.
    @discardableResult
    func addFolder(in space: Space? = nil, into parent: Folder? = nil, with tab: Tab? = nil, interactive: Bool = true) -> Folder {
        addFolder(in: space, into: parent, with: tab.map { [$0] } ?? [], interactive: interactive)
    }

    /// Adds a folder to a space (inside `parent` if given; otherwise in its general tab area in
    /// unified mode or its pinned section), moving `tabs` into it in order, and starts editing its name.
    @discardableResult
    func addFolder(in space: Space? = nil, into parent: Folder? = nil, with tabs: [Tab], interactive: Bool = true) -> Folder {
        let space = space ?? parent.flatMap { self.space(containing: $0) } ?? currentSpace
        let taken = Set(space.folders.map(\.name))
        var name = "New Folder"
        var n = 2
        while taken.contains(name) { name = "New Folder \(n)"; n += 1 }
        let folder = Folder(name: name)
        let first = tabs.first
        if let parent, space.folders.contains(where: { $0 === parent }) {
            let index = first.flatMap { parent.itemIndex(of: $0.id) } ?? parent.items.count
            let targetSection: TabSection = space.isTabFolder(parent) ? .tabs : .pinned
            animate {
                if interactive {
                    for ancestor in space.ancestorFolders(of: parent) + [parent] where !ancestor.isOpen {
                        ancestor.isOpen = true
                    }
                }
                parent.insertItem(.folder(folder), at: index)
            }
            if !tabs.isEmpty {
                moveTabs(tabs, to: targetSection, in: space, folder: folder)
                multiSelectedTabIDs.removeAll()
            }
        } else if settings.tabs.unifiedTabArea {
            let index = first.flatMap { space.tabIndex(of: $0.id) }
                ?? first.flatMap { t in space.folder(containing: t).flatMap { space.topLevelTabIndex(containing: $0) }.map { $0 + 1 } }
                ?? space.tabItems.count
            animate { space.tabItems.insert(.folder(folder), at: index) }
            if !tabs.isEmpty {
                moveTabs(tabs, to: .tabs, in: space, folder: folder)
                multiSelectedTabIDs.removeAll()
            }
        } else {
            // A folder made from pinned tabs takes the first one's place; otherwise it goes at the end.
            let index = first.flatMap { space.pinnedIndex(of: $0.id) }
                ?? first.flatMap { t in space.folder(containing: t).flatMap { space.topLevelPinnedIndex(containing: $0) }.map { $0 + 1 } }
                ?? space.pinnedItems.count
            animate { space.pinnedItems.insert(.folder(folder), at: index) }
            if !tabs.isEmpty {
                moveTabs(tabs, to: .pinned, in: space, folder: folder)
                multiSelectedTabIDs.removeAll()
            }
        }
        if interactive {
            if space !== currentSpace, let index = spaces.firstIndex(where: { $0 === space }) { switchSpace(to: index) }
            if !sidebarVisible { toggleSidebar() }
            renamingFolderID = folder.id
        }
        if !isPrivate { ExtensionTabGroups.shared.folderCreated(folder) }
        scheduleSave()
        return folder
    }

    func toggle(_ folder: Folder) {
        animate { folder.isOpen.toggle() }
        if !isPrivate { ExtensionTabGroups.shared.folderChanged(folder) }
        scheduleSave()
    }

    func rename(_ folder: Folder, to name: String) {
        let trimmed = name.trimmed
        let changed = !trimmed.isEmpty && trimmed != folder.name
        if !trimmed.isEmpty { folder.name = trimmed }
        if renamingFolderID == folder.id { renamingFolderID = nil }
        if changed, !isPrivate { ExtensionTabGroups.shared.folderChanged(folder) }
        scheduleSave()
    }

    func setColor(_ color: String?, for folder: Folder) {
        let normalized = color?.lowercased()
        guard folder.color != normalized else { return }
        folder.color = normalized
        if !isPrivate { ExtensionTabGroups.shared.folderChanged(folder) }
        scheduleSave()
    }

    func setIcon(_ icon: String?, for folder: Folder) {
        let trimmed = icon?.trimmed
        let normalized = trimmed?.isEmpty == true ? nil : trimmed
        guard folder.icon != normalized else { return }
        folder.icon = normalized
        scheduleSave()
    }

    func space(containing folder: Folder) -> Space? {
        spaces.first { $0.folders.contains { $0 === folder } }
    }

    // MARK: Sidebar drag & spring-loaded folders

    var incomingTab: Tab? {
        guard let tab = draggingTab, !tab.isDropPreview, let source = tab.browser, source !== self else { return nil }
        return tab
    }

    // Share the drag only. Hovering or cancelling in a different window must leave ownership intact.
    func receiveTabDrop(to section: TabSection, in space: Space, folder: Folder? = nil,
                        at index: Int? = nil, selectOnDrop: Bool = true, paneIndex: Int? = nil) -> Bool {
        guard let tab = incomingTab, let source = tab.browser, !isPrivate, !source.isPrivate,
              source.draggingTab === tab, spaces.contains(where: { $0 === space }),
              folder == nil || space.folders.contains(where: { $0 === folder }),
              source.section(of: tab) != nil else { return false }
        let moving = source.multiSelectedTabs(including: tab)
        finishTabDrop(moving, from: source, to: section, in: space, folder: folder, at: index,
                      selecting: selectOnDrop ? tab : nil, paneIndex: paneIndex)
        return true
    }

    private func finishTabDrop(_ moving: [Tab], from source: BrowserState, to section: TabSection,
                               in space: Space, folder: Folder?, at index: Int?, selecting tab: Tab?, paneIndex: Int?) {
        if waitingForPDFs(moving, from: source, to: space, retry: {
            self.finishTabDrop(moving, from: source, to: section, in: space, folder: folder, at: index,
                               selecting: tab, paneIndex: paneIndex)
        }) { return }
        let previous = source.selectedTab
        for (offset, item) in moving.enumerated() {
            guard let oldIndex = source.allTabs.firstIndex(where: { $0 === item }) else { continue }
            let oldProfile = source.profile(containing: item)?.id
            source.prepareForRemoval(item)
            source.profiles.forEach { $0.favorites.removeAll { $0 === item } }
            source.spaces.forEach { $0.removePinned(item); $0.removeTab(item) }
            item.successorTab = nil
            item.browser = self
            move(item, to: section, in: space, folder: folder, at: index.map { $0 + offset }, fromProfile: oldProfile)
            ext?.didMove(item, fromIndex: oldIndex, from: source)
        }
        source.multiSelectedTabIDs.removeAll()
        if previous !== source.selectedTab {
            source.activateSelection(previous: nil)
            source.selectionDidChange(from: previous)
            source.updateWindowTitle()
        }
        source.scheduleSave()
        commandBar = nil
        window?.makeKeyAndOrderFront(nil)
        if let tab {
            if let paneIndex, canPlace(tab) { place(tab, paneIndex: paneIndex) } else { select(tab) }
        }
    }

    func beginSidebarDrag(tab: Tab) {
        if !isPrivate, !tab.isDropPreview {
            for other in Self.normalWindows where other !== self { other.draggingTab = tab }
        }
        draggingTab = tab
        startDragCleanupWatch()
    }

    func beginSidebarDrag(folder: Folder) {
        draggingFolder = folder
        startDragCleanupWatch()
    }

    func noteDropActivity() {
        lastDropActivity = ProcessInfo.processInfo.systemUptime
        lastDropMouse = NSEvent.mouseLocation
    }

    /// Highlights `folder` as the current drop target and, when collapsed and `springDelay` is set,
    /// schedules spring-opening it if the user keeps hovering over it.
    func hoverFolderForDrop(_ folder: Folder, springDelay: TimeInterval? = 0.55) {
        noteDropActivity()
        folderDropTargetID = folder.id
        cancelSpringOpen()
        closeSpringOpenedFolders(except: folder.id)
        guard let delay = springDelay, !folder.isOpen else { return }
        let work = DispatchWorkItem { [weak self, weak folder] in
            guard let self, let folder,
                  self.draggingTab != nil || self.draggingFolder != nil,
                  self.folderDropTargetID == folder.id,
                  !folder.isOpen else { return }
            self.springOpen(folder)
        }
        springOpenWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Opens a collapsed folder temporarily during a drag so it closes again when the drag ends.
    func springOpen(_ folder: Folder) {
        guard !folder.isOpen else { return }
        springOpenedFolderIDs.insert(folder.id)
        toggle(folder)
    }

    func leaveFolderForDrop(_ folder: Folder) {
        if folderDropTargetID == folder.id {
            folderDropTargetID = nil
            cancelSpringOpen()
        }
    }

    func cancelSpringOpen() {
        springOpenWork?.cancel()
        springOpenWork = nil
    }

    /// Collapses any folders that were spring-opened during the current drag (except `keepID` and
    /// its ancestor folders, so moving into a nested subfolder doesn't collapse its parent).
    func closeSpringOpenedFolders(except keepID: UUID? = nil) {
        var keep = Set<UUID>()
        if let keepID {
            keep.insert(keepID)
            for space in spaces {
                if let target = space.folder(withID: keepID) {
                    for ancestor in space.ancestorFolders(of: target) {
                        keep.insert(ancestor.id)
                    }
                    break
                }
            }
        }
        let toClose = springOpenedFolderIDs.filter { !keep.contains($0) }
        guard !toClose.isEmpty else { return }
        for id in toClose {
            springOpenedFolderIDs.remove(id)
            if let folder = spaces.flatMap(\.folders).first(where: { $0.id == id }), folder.isOpen {
                toggle(folder)
            }
        }
    }

    func stopDragCleanupWatch() {
        dragCleanupTimer?.invalidate()
        dragCleanupTimer = nil
    }

    /// Cleans up drag state and spring-opened folders if a drag is cancelled outside any drop target.
    private func startDragCleanupWatch() {
        lastDropActivity = ProcessInfo.processInfo.systemUptime
        dragCleanupTimer?.invalidate()
        let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
            guard let self else { return }
            guard self.draggingTab != nil || self.draggingFolder != nil || !self.springOpenedFolderIDs.isEmpty
                    || !self.fileDropTabs.isEmpty else {
                self.stopDragCleanupWatch()
                return
            }
            let idle = ProcessInfo.processInfo.systemUptime - self.lastDropActivity > 0.25
            if NSEvent.pressedMouseButtons & 1 == 0, idle {
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    if self.draggingTab != nil || self.draggingFolder != nil || !self.springOpenedFolderIDs.isEmpty
                        || !self.fileDropTabs.isEmpty {
                        endSidebarDrag(self)
                    }
                }
            } else if idle, self.draggingTab?.isDropPreview == true, NSEvent.mouseLocation != self.lastDropMouse {
                // Dragged files moved off the tab lists: their rows go until they come back.
                self.withdrawFileDrop()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        dragCleanupTimer = timer
    }

    /// Removes a folder. Its tabs and subfolders stay where the folder was, so nothing is lost.
    func delete(_ folder: Folder) {
        guard let space = space(containing: folder), let loc = space.location(of: folder) else { return }
        let children = folder.items
        if let parent = loc.parent {
            animate {
                parent.items.remove(at: loc.index)
                parent.items.insert(contentsOf: children, at: loc.index)
            }
        } else if loc.section == .pinned {
            animate {
                space.pinnedItems.remove(at: loc.index)
                space.pinnedItems.insert(contentsOf: children, at: loc.index)
            }
        } else {
            animate {
                space.tabItems.remove(at: loc.index)
                space.tabItems.insert(contentsOf: children, at: loc.index)
            }
        }
        if renamingFolderID == folder.id { renamingFolderID = nil }
        if editingFolderIconID == folder.id { editingFolderIconID = nil }
        if !isPrivate { ExtensionTabGroups.shared.folderRemoved(folder) }
        scheduleSave()
    }

    /// Closes every tab inside a unified folder (including nested subfolders) and removes the folder itself.
    func closeTabs(in folder: Folder) {
        guard let space = space(containing: folder), space.isTabFolder(folder) else { return }
        let tabs = folder.allTabs
        guard !tabs.isEmpty else { return removeEmptyFolder(folder) }
        // WebKit and edited PDFs can ask before closing. A cancelled close keeps the folder.
        var remaining = tabs.count
        for tab in tabs {
            close(tab) { [weak self, weak folder] in
                remaining -= 1
                if remaining == 0, let folder { self?.removeEmptyFolder(folder) }
            }
        }
    }

    private func removeEmptyFolder(_ folder: Folder) {
        if let space = space(containing: folder), space.isTabFolder(folder), folder.allTabs.isEmpty {
            let descendants = folder.allSubfolders
            animate { _ = space.removeFolder(folder) }
            if let renaming = renamingFolderID, renaming == folder.id || descendants.contains(where: { $0.id == renaming }) {
                renamingFolderID = nil
            }
            if let editing = editingFolderIconID, editing == folder.id || descendants.contains(where: { $0.id == editing }) {
                editingFolderIconID = nil
            }
            if !isPrivate {
                for sub in descendants { ExtensionTabGroups.shared.folderRemoved(sub) }
                ExtensionTabGroups.shared.folderRemoved(folder)
            }
            scheduleSave()
        }
    }

    /// Moves a folder up/left or down/right one place among its immediate container's tabs and folders.
    func move(_ folder: Folder, by offset: Int) {
        guard let space = space(containing: folder), let loc = space.location(of: folder) else { return }
        if let parent = loc.parent {
            guard parent.items.indices.contains(loc.index + offset) else { return }
            animate { parent.items.swapAt(loc.index, loc.index + offset) }
        } else if loc.section == .pinned {
            guard space.pinnedItems.indices.contains(loc.index + offset) else { return }
            animate { space.pinnedItems.swapAt(loc.index, loc.index + offset) }
        } else {
            guard space.tabItems.indices.contains(loc.index + offset) else { return }
            animate { space.tabItems.swapAt(loc.index, loc.index + offset) }
        }
        if !isPrivate { ExtensionTabGroups.shared.folderMoved(folder) }
        scheduleSave()
    }

    /// Puts a folder at a place in its current container (`parent.items`, `pinnedItems`, or `tabItems`):
    /// the place of the item it was dragged onto (which moves aside), or the end.
    func move(_ folder: Folder, to index: Int) {
        guard let space = space(containing: folder), let loc = space.location(of: folder) else { return }
        move(folder, into: loc.parent, in: space, section: loc.section, at: index)
    }

    /// Moves a folder into `destinationParent` (or top-level of `destinationSpace` when nil) at
    /// `index` (appending when nil). Rejects moves into the folder itself or any of its descendants.
    func move(
        _ folder: Folder,
        into destinationParent: Folder?,
        in destinationSpace: Space? = nil,
        section destinationSection: TabSection? = nil,
        at index: Int? = nil
    ) {
        guard let origin = space(containing: folder), let originLoc = origin.location(of: folder) else { return }
        let targetSpace = destinationSpace ?? destinationParent.flatMap { space(containing: $0) } ?? origin
        guard spaces.contains(where: { $0 === targetSpace }) else { return }
        if origin.profileID != targetSpace.profileID, waitingForPDFs(folder.allTabs, from: self, to: targetSpace, retry: {
            self.move(folder, into: destinationParent, in: targetSpace, section: destinationSection, at: index)
        }) { return }
        if let destinationParent {
            guard !folder.contains(folder: destinationParent),
                  targetSpace.folders.contains(where: { $0 === destinationParent }) else { return }
        }
        let targetSection: TabSection = if let destinationParent {
            targetSpace.isTabFolder(destinationParent) ? .tabs : .pinned
        } else if let destinationSection, destinationSection != .favorites {
            (destinationSection == .pinned && settings.tabs.unifiedTabArea) ? .tabs : destinationSection
        } else {
            settings.tabs.unifiedTabArea ? .tabs : .pinned
        }

        // Same container reorder: clamp to valid slot and bail if already there.
        if origin === targetSpace, originLoc.parent === destinationParent,
           (destinationParent != nil || originLoc.section == targetSection) {
            let count: Int = if let parent = destinationParent {
                parent.items.count
            } else if targetSection == .pinned {
                targetSpace.pinnedItems.count
            } else {
                targetSpace.tabItems.count
            }
            let target = min(max(0, index ?? (count - 1)), max(0, count - 1))
            guard target != originLoc.index else { return }
            animate {
                if let parent = destinationParent {
                    let item = parent.items.remove(at: originLoc.index)
                    parent.items.insert(item, at: target)
                } else if targetSection == .pinned {
                    let item = targetSpace.pinnedItems.remove(at: originLoc.index)
                    targetSpace.pinnedItems.insert(item, at: target)
                } else {
                    let item = targetSpace.tabItems.remove(at: originLoc.index)
                    targetSpace.tabItems.insert(item, at: target)
                }
            }
            if !isPrivate { ExtensionTabGroups.shared.folderMoved(folder) }
            scheduleSave()
            return
        }

        let crossSpace = origin !== targetSpace
        let wasShowing = crossSpace && folder.allTabs.contains { $0.id == origin.selectedTabID }
        animate {
            _ = origin.removeFolder(folder)
            if let destinationParent {
                destinationParent.insertItem(.folder(folder), at: index)
            } else if targetSection == .pinned {
                let clamped = min(max(0, index ?? targetSpace.pinnedItems.count), targetSpace.pinnedItems.count)
                targetSpace.pinnedItems.insert(.folder(folder), at: clamped)
            } else {
                let clamped = min(max(0, index ?? targetSpace.tabItems.count), targetSpace.tabItems.count)
                targetSpace.tabItems.insert(.folder(folder), at: clamped)
            }
        }
        if targetSection == .pinned {
            for tab in folder.allTabs where tab.homeURL == nil { tab.homeURL = tab.url }
        }
        if crossSpace {
            if origin.profileID != targetSpace.profileID {
                let store = profile(for: targetSpace).dataStore
                folder.allTabs.forEach { $0.moveToDataStore(store) }
            }
            pruneSplits()
            if wasShowing {
                origin.selectedTabID = (origin.tabs.first ?? origin.allPinned.first)?.id
                if origin === currentSpace {
                    activateSelection(previous: nil)
                    updateWindowTitle()
                }
            }
            if renamingFolderID == folder.id { renamingFolderID = nil }
            if editingFolderIconID == folder.id { editingFolderIconID = nil }
        }
        if !isPrivate { ExtensionTabGroups.shared.folderMoved(folder) }
        scheduleSave()
    }

    /// Moves a folder, with its tabs and subfolders, to the end of another space. Its tabs switch
    /// to that space's profile's cookies if it has a different one.
    func move(_ folder: Folder, toSpace destination: Space) {
        guard let origin = space(containing: folder), origin !== destination else { return }
        move(folder, into: nil, in: destination, section: settings.tabs.unifiedTabArea ? .tabs : .pinned, at: nil)
    }

    // MARK: Profiles

    @discardableResult
    func addProfile(name: String = "New Profile", icon: String? = nil) -> Profile {
        let used = Set(profiles.map(\.icon))
        let icon = icon ?? Profile.icons.first { !used.contains($0) } ?? "person.fill"
        let profile = isPrivate ? Profile(name: name, icon: icon, privateStore: .nonPersistent()) : Profile(name: name, icon: icon)
        registerProfile(profile)
        scheduleSave()
        return profile
    }

    func registerProfile(_ profile: Profile) {
        animate { profiles.append(profile) }
        guard !isPrivate else { return }
        for other in Self.normalWindows where other !== self {
            other.profiles.append(profile.forNewWindow())
        }
        ExtensionContainers.shared.profileCreated(profile)
    }

    /// The user renamed a profile or changed its icon.
    func profileDidChange(_ profile: Profile) {
        if !isPrivate {
            for other in Self.normalWindows where other !== self {
                let copy = other.profiles.first { $0.id == profile.id }
                copy?.name = profile.name
                copy?.icon = profile.icon
            }
            ExtensionContainers.shared.profileChanged(profile)
        }
        scheduleSave()
    }

    /// Moves a space to another profile. Its favourites change with it; if the tab it was
    /// showing was one of the old profile's favourites, it shows its first tab instead.
    /// Changing the data store rebuilds an open PDF, so one with unsaved changes asks first.
    func setProfile(_ profile: Profile, for space: Space) {
        guard space.profileID != profile.id else { return }
        func unsaved() -> Tab? { (space.allPinned + space.tabs).first { $0.pdf?.hasUnsavedChanges == true } }
        guard unsaved() != nil else { return applyProfile(profile, to: space) }
        Task { @MainActor in
            while let tab = unsaved() {
                guard await keepPDFChanges(in: [tab], before: "move the space to another profile") else { return }
            }
            // The space or the profile may have gone while the card was up.
            guard spaces.contains(where: { $0 === space }), profiles.contains(where: { $0 === profile }),
                  space.profileID != profile.id else { return }
            applyProfile(profile, to: space)
        }
    }

    private func applyProfile(_ profile: Profile, to space: Space) {
        let wasCurrent = space === currentSpace
        let previous = wasCurrent ? selectedTab : nil
        animate { space.profileID = profile.id }
        if let id = space.selectedTabID, tab(withID: id, in: space) == nil {
            space.selectedTabID = (space.tabs.first ?? space.allPinned.first)?.id
        }
        // The space's open pages now use the new profile's cookies.
        for tab in space.allPinned + space.tabs { tab.moveToDataStore(profile.dataStore) }
        if wasCurrent {
            spaceDidChange(previous: previous)
        } else {
            scheduleSave()
        }
    }

    /// Deletes a profile: its spaces move to another profile and its favourites are closed.
    @MainActor @discardableResult
    func delete(_ profile: Profile, movingAutofillTo destination: UUID? = nil) async -> Bool {
        guard let fallback = profiles.first(where: { $0 !== profile }),
              destination == nil || destination == fallback.id else { return false }
        // Each window owns its own favourites. Changing the data store can also
        // rebuild an open PDF in a space that moves to the fallback profile.
        while true {
            guard profiles.contains(where: { $0 === profile }),
                  profiles.first(where: { $0 !== profile }) === fallback else { return false }
            var pending: (BrowserState, Tab)?
            for state in isPrivate ? [self] : Self.normalWindows {
                guard let local = state.profiles.first(where: { $0.id == profile.id }) else { continue }
                let affected = local.favorites + state.spaces(in: local).flatMap { $0.allPinned + $0.tabs }
                if let tab = affected.first(where: { $0.pdf?.hasUnsavedChanges == true }) {
                    pending = (state, tab)
                    break
                }
            }
            guard let (state, tab) = pending else { break }
            guard await state.keepPDFChanges(in: [tab], before: "delete the profile") else { return false }
        }
        let containerInfo = isPrivate ? nil : ExtensionContainers.shared.info(profile)
        for state in isPrivate ? [self] : Self.normalWindows {
            guard let local = state.profiles.first(where: { $0.id == profile.id }) else { continue }
            state.removeProfile(local, fallback: fallback)
        }
        if !isPrivate {
            Sync.profileDeleted(profile.id)
            BookmarkStore.shared.moveAll(from: profile.id, to: fallback.id)
            if let destination {
                AutofillStore.shared.moveAll(from: profile.id, to: destination)
            } else {
                AutofillStore.shared.removeAll(for: profile.id)
            }
            HistoryStore.shared.moveAll(from: profile.id, to: fallback.id)
            SitePermissions.shared.removeAll(for: profile.id)
            DevicePermissions.shared.removeAll(for: profile.id)
        }
        if !profile.usesSharedStore, !profile.isPrivate { DataStores.removeStore(forProfile: profile.id) }
        ext?.profileDeleted(profile.id)
        if let containerInfo { ExtensionContainers.shared.profileRemoved(containerInfo) }
        return true
    }

    private func removeProfile(_ profile: Profile, fallback: Profile) {
        let previous = selectedTab
        closedWindows = closedWindows.compactMap { $0.removing(profile.id, spacesTo: fallback.id) }
        closedTabs.removeAll { $0.profileID == profile.id }
        archivedTabs.removeAll { $0.profileID == profile.id }
        let moved = spaces(in: profile)
        for space in moved { space.profileID = fallback.id }
        for tab in profile.favorites {
            for space in spaces where space.selectedTabID == tab.id { space.selectedTabID = space.tabs.first?.id }
            ext?.didClose(tab)
            tab.tearDown()
        }
        // Its spaces' open pages move to the other profile's cookies.
        for space in moved {
            for tab in space.allPinned + space.tabs { tab.moveToDataStore(fallback.dataStore) }
        }
        animate { profiles.removeAll { $0 === profile } }
        spaceDidChange(previous: previous)
    }

    // Interactive two-finger swipe across the sidebar.

    func updateSwipe(deltaX: CGFloat, width: CGFloat) {
        guard width > 0, spaces.count > 0 else { return }
        var delta = -Double(deltaX / width)
        let proposed = pagerPosition + delta
        let maxPosition = Double(spaces.count - 1)
        // Rubber-band past the first / last space.
        if proposed < 0 || proposed > maxPosition { delta *= 0.28 }
        let base = Double(currentSpaceIndex)
        pagerPosition = max(base - 1, min(base + 1, max(-0.35, min(maxPosition + 0.35, pagerPosition + delta))))
    }

    func endSwipe(velocityX: CGFloat) {
        let base = Double(currentSpaceIndex)
        let travelled = pagerPosition - base
        var target = currentSpaceIndex
        let flick = abs(velocityX) > 6
        if travelled > 0.33 || (flick && velocityX < 0 && travelled > 0.04) { target += 1 }
        if travelled < -0.33 || (flick && velocityX > 0 && travelled < -0.04) { target -= 1 }
        target = max(0, min(spaces.count - 1, target))

        let previous = selectedTab
        let changed = target != currentSpaceIndex
        animate(Animation.spring(response: 0.36, dampingFraction: 0.86)) {
            currentSpaceIndex = target
            pagerPosition = Double(target)
        }
        if changed {
            previous?.lastActive = Date()
            spaceDidChange(previous: previous, settling: true)
        }
    }

    // MARK: Chrome

    func toggleSidebar() {
        guard tabLayout == .vertical else { return }
        animate(Motion.sidebar) {
            sidebarVisible.toggle()
            sidebarPeeking = false
        }
    }

    func setPeeking(_ peeking: Bool) {
        guard sidebarPeeking != peeking, !sidebarVisible || !peeking else { return }
        guard tabLayout == .vertical || !peeking else { return }
        animate(Motion.snappy) { sidebarPeeking = peeking }
    }

    static let findFieldIdentifier = "find-field"

    /// Moves to the next (or previous) match of `findQuery` in the page or PDF on show.
    func find(forward: Bool) {
        guard let tab = selectedTab else {
            if findQuery.isEmpty, findStatus != .idle { animate(Motion.quick) { findStatus = .idle } }
            return
        }
        if let pdf = tab.pdf, pdf.isReady {
            if pdf.format.isPDF { pdf.nextMatch(forward: forward) }
            return
        }
        if findQuery.isEmpty {
            if findStatus != .idle { animate(Motion.quick) { findStatus = .idle } }
            tab.clearFind()
        } else {
            tab.find(findQuery, forward: forward)
        }
    }

    /// ⌘G / ⇧⌘G: steps through matches, opening the find bar if it is closed.
    func findAgain(forward: Bool) {
        if !findVisible {
            findVisible = true
            if !findQuery.isEmpty { DispatchQueue.main.async { [weak self] in self?.find(forward: forward) } }
            return
        }
        find(forward: forward)
    }

    /// A tab's find results; ignored unless they are for the tab on show and the current search.
    func findDidReport(_ status: FindStatus, for query: String, in tab: Tab?) {
        guard let tab, tab === selectedTab, query == findQuery, status != findStatus else { return }
        animate(Motion.quick) { findStatus = status }
    }

    /// Closes the find bar, taking the page's match highlights with it.
    func closeFind() {
        selectedTab?.clearFind()
        findVisible = false
        focusWebView()
    }

    /// Puts the keyboard in the open find bar's field and selects what it holds.
    func focusFindField() {
        func field(in view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.identifier?.rawValue == Self.findFieldIdentifier { return field }
            for sub in view.subviews { if let hit = field(in: sub) { return hit } }
            return nil
        }
        guard let window, let root = window.contentView?.superview ?? window.contentView,
              let field = field(in: root), window.makeFirstResponder(field) else { return }
        field.currentEditor()?.selectAll(nil)
    }

    /// Gives the keyboard to the page, unless something of Tuff's has it on purpose: the command
    /// bar, a card in this window (its Return / Esc must not reach the page), or the find bar
    /// while it is being typed in. This runs whenever the page on show changes (a tab waking,
    /// a tab moving to a new web view), which used to pull focus out of those.
    func focusWebView() {
        guard commandBar == nil else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.commandBar == nil, let window = self.window else { return }
            if let prompt = self.prompt, prompt.host == .browser { return }
            if !self.isPrivate, Onboarding.shared.isShowing || WhatsNew.shared.isShowing { return }
            if let peek = self.peekTab {
                if let view = peek.webView, view.window === window { window.makeFirstResponder(view) }
                return
            }
            if self.findVisible, let editor = window.firstResponder as? NSTextView, editor.isFieldEditor,
               (editor.delegate as? NSTextField)?.identifier?.rawValue == Self.findFieldIdentifier { return }
            // Reader mode's article, or a PDF in Tuff's viewer, takes the keys (arrows, ⌘C,
            // Page Down) rather than the page behind it.
            if let reader = self.selectedTab?.reader {
                if reader.view.window === window { window.makeFirstResponder(reader.view) }
            } else if let pdf = self.selectedTab?.pdf, pdf.isReady {
                // Not in the window yet: it takes the keyboard as it arrives (`TuffPDFView`).
                if pdf.contentView.window === window { window.makeFirstResponder(pdf.contentView) }
            } else if let view = self.selectedTab?.webView, view.window === window {
                window.makeFirstResponder(view)
            }
        }
    }

    /// Current Handoff browsing activity advertised to nearby Apple devices (normal windows only).
    @ObservationIgnored private var handoffActivity: NSUserActivity?

    func updateWindowTitle() {
        window?.title = selectedTab?.displayTitle ?? "Tuff"
        updateHandoff()
    }

    /// Publishes an `NSUserActivityTypeBrowsingWeb` activity for the selected tab so nearby Macs,
    /// iPhones and iPads can pick up the page via Handoff. Never advertises Incognito or internal pages.
    func updateHandoff() {
        guard !isPrivate,
              let tab = selectedTab,
              let url = tab.url,
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            handoffActivity?.invalidate()
            handoffActivity = nil
            return
        }
        if let activity = handoffActivity, activity.webpageURL == url {
            activity.title = tab.displayTitle
            activity.needsSave = true
            return
        }
        handoffActivity?.invalidate()
        let activity = NSUserActivity(activityType: NSUserActivityTypeBrowsingWeb)
        activity.webpageURL = url
        activity.title = tab.displayTitle
        activity.isEligibleForHandoff = true
        activity.isEligibleForSearch = false
        activity.becomeCurrent()
        handoffActivity = activity
    }

    var activeHandoffURL: URL? { handoffActivity?.webpageURL }

    func tabDidChange(_ tab: Tab, properties: WKWebExtension.TabChangedProperties) {
        ext?.didChange(tab, properties: properties)
        if properties.contains(.playingAudio) { mediaPlaybackDidChange(in: tab) }
        if tab === selectedTab, properties.contains(.title) { updateWindowTitle() }
        if properties.contains(.URL) {
            if tab === selectedTab { updateHandoff() }
            scheduleSave()
        } else if properties.contains(.title), tab.homeURL != nil {
            scheduleTitleSave()
        }
    }

    /// Keeps a tab whose media stops in the media card for a while, unless it only played a moment.
    private func mediaPlaybackDidChange(in tab: Tab) {
        if tab.isPlayingAudio {
            mediaStartedAt[tab.id] = Date()
            if pausedMediaTabID == tab.id { pausedMediaExpiry?.cancel() }
            return
        }
        let started = mediaStartedAt.removeValue(forKey: tab.id)
        let playedAWhile = started.map { Date().timeIntervalSince($0) >= 5 } ?? false
        guard tab.isAwake, playedAWhile || pausedMediaTabID == tab.id else { return }
        pausedMediaTabID = tab.id
        pausedMediaExpiry?.cancel()
        let expiry = DispatchWorkItem { [weak self, weak tab] in
            guard let self, let tab, self.pausedMediaTabID == tab.id, !tab.isPlayingAudio else { return }
            self.pausedMediaTabID = nil
        }
        pausedMediaExpiry = expiry
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.pausedMediaLifetime, execute: expiry)
    }

    func tabDidNavigate(_ tab: Tab) {
        tab.markSessionStateDirty()
        scheduleSave()
        if tab === selectedTab { findVisible = false }
    }

    // MARK: Picture in picture

    /// Puts the current tab's video into picture in picture, or takes it out. With no video on
    /// the page, sends another tab's PiP video back to its page and shows that tab.
    func togglePictureInPicture() {
        guard let tab = selectedTab, tab.isAwake else { exitOtherPictureInPicture(); return }
        tab.togglePictureInPicture { [weak self] outcome in
            guard let self, outcome == .none || outcome == .failed else { return }
            if self.exitOtherPictureInPicture() { return }
            self.show(Toast(symbol: "pip", text: outcome == .failed ? "This video can’t play in Picture in Picture" : "No video to play in Picture in Picture"))
        }
    }

    @discardableResult
    private func exitOtherPictureInPicture() -> Bool {
        guard let other = allTabs.first(where: { $0.isInPictureInPicture && $0 !== selectedTab }) else { return false }
        other.togglePictureInPicture()
        return true
    }

    /// Hands video over when the tab on screen changes: the tab left behind pops a playing video
    /// into PiP, and the tab now showing takes back one that went there that way. Waits a turn
    /// of the run loop, since switching space and then tab passes through a tab in between.
    private func selectionDidChange(from previous: Tab?) {
        // Defer `WKWebView.interactionState` IPC until the debounced session save (or sleep/quit)
        // instead of blocking the tab-switch animation synchronously.
        if previous?.webView != nil { previous?.markSessionStateDirty() }
        if !pipHandoffPending {
            pipHandoffPending = true
            pipHandoffFrom = previous
            DispatchQueue.main.async { [weak self] in self?.finishPictureInPictureHandoff() }
        }
    }

    private func finishPictureInPictureHandoff() {
        let from = pipHandoffFrom
        pipHandoffPending = false
        pipHandoffFrom = nil
        let to = selectedTab
        guard from !== to else { return }
        to?.leaveAutomaticPictureInPicture()
        // The tab left behind may still be on screen, as the other side of a split.
        guard settings.tabs.autoPictureInPicture, let from, !isOnScreen(from) else { return }
        enterPictureInPictureWhenHidden(from, attempts: 12)
    }

    /// Waits for the page fade (`WebStackView`) to take the tab's web view out of the window:
    /// starting PiP in a web view that is still fading out stalls the fade and leaves the new
    /// page see-through.
    private func enterPictureInPictureWhenHidden(_ tab: Tab, attempts: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self, weak tab] in
            guard let self, let tab, !self.isOnScreen(tab), let view = tab.webView,
                  self.allTabs.contains(where: { $0 === tab }) else { return }
            if view.window == nil {
                tab.enterPictureInPictureAutomatically()
            } else if attempts > 1 {
                self.enterPictureInPictureWhenHidden(tab, attempts: attempts - 1)
            } else {
                ExtensionManager.shared.trace("pip auto skipped: web view still on screen")
            }
        }
    }

    // MARK: Tab sleeping

    /// Scales how many background tabs may stay awake concurrently to the Mac's physical RAM.
    static func maxAwakeBackgroundTabs(physicalMemory: UInt64) -> Int {
        let gib: UInt64 = 1024 * 1024 * 1024
        if physicalMemory <= 8 * gib { return 6 }
        if physicalMemory <= 16 * gib { return 12 }
        return 20
    }

    /// Physical footprint ceiling above which an idle background tab is unloaded early so a single
    /// heavy app (Google Docs, Discord, etc.) cannot starve the system.
    static func heavyBackgroundTabBytes(physicalMemory: UInt64) -> UInt64 {
        let gib: UInt64 = 1024 * 1024 * 1024
        let mib: UInt64 = 1024 * 1024
        if physicalMemory <= 8 * gib { return 640 * mib }
        if physicalMemory <= 16 * gib { return 1024 * mib }
        return 1536 * mib
    }

    private func startSleepTimer() {
        guard sleepTimer == nil else { return }
        let t = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            self?.sleepIdleTabs()
            self?.sleepHeavyBackgroundTabs()
            self?.enforceAwakeTabLimit()
        }
        t.tolerance = 10
        sleepTimer = t
        startMemoryPressureMonitor()
    }

    private func startMemoryPressureMonitor() {
        guard memoryPressureSource == nil else { return }
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in
            guard let self else { return }
            let critical = self.memoryPressureSource?.data.contains(.critical) == true
            self.sleepForMemoryPressure(critical: critical)
        }
        memoryPressureSource = source
        source.resume()
    }

    /// The tab's site is set never to be unloaded (Site Settings): automatic sleeping leaves it
    /// alone, even under critical memory pressure. Sleeping it by hand still works.
    private func keptAwake(_ tab: Tab) -> Bool {
        SiteSettings.shared.neverSleeps(tab.url, incognito: isPrivate)
    }

    func sleepForMemoryPressure(critical: Bool) {
        FaviconStore.shared.trimMemory()
        FaviconColors.trimMemory()
        for tab in allTabs {
            if !isOnScreen(tab) { tab.previewImage = nil }
            if let view = tab.webView { WebEngine.clearBackForwardCache(of: view) }
        }
        if !isPrivate {
            ExtensionManager.shared.checkMemoryPressure(critical: critical)
        }
        let cutoff = Date().addingTimeInterval(-5 * 60)
        let candidates = allTabs
            .filter { $0.isAwake && !isOnScreen($0) && !$0.isBusy && !keptAwake($0) }
            .sorted { $0.lastActive < $1.lastActive }
        let targets: [Tab]
        if critical {
            targets = candidates
        } else {
            let idle = candidates.filter { $0.lastActive < cutoff }
            targets = idle.isEmpty ? Array(candidates.prefix((candidates.count + 1) / 2)) : idle
        }
        for tab in targets {
            // Under critical memory pressure, background tabs idle for at least 5 minutes are
            // unloaded even if a web app (e.g. Google Docs) keeps a contenteditable node dirty.
            // Text typed into form fields keeps a tab awake even then: sleeping would lose it.
            let allowed: Tab.UnsavedInput = critical && tab.lastActive < cutoff ? .editor : .none
            tab.checkUnsavedInput { [weak self, weak tab] unsaved in
                guard let self, let tab, unsaved <= allowed, tab.isAwake, !self.isOnScreen(tab), !tab.isBusy else { return }
                tab.sleep()
            }
        }
    }

    /// Unloads idle background tabs whose WebContent process has grown past the RAM-scaled ceiling,
    /// and evicts stale Back/Forward cache entries from awake tabs so suspended cross-origin
    /// processes don't linger for hours.
    private func sleepHeavyBackgroundTabs() {
        let limit = Self.heavyBackgroundTabBytes(physicalMemory: ProcessInfo.processInfo.physicalMemory)
        let idleCutoff = Date().addingTimeInterval(-5 * 60)
        let bfCacheCutoff = Date().addingTimeInterval(-10 * 60)
        let forceCutoff = Date().addingTimeInterval(-2 * 3600)
        for tab in allTabs where tab.isAwake && !isOnScreen(tab) && !tab.isBusy && tab.lastActive < idleCutoff {
            guard let webView = tab.webView else { continue }
            if tab.lastActive < bfCacheCutoff {
                WebEngine.clearBackForwardCache(of: webView)
            }
            // A site kept loaded loses only its back / forward cache.
            if keptAwake(tab) { continue }
            guard let pid = ProcessMemory.webContentPID(of: webView),
                  let bytes = ProcessMemory.physicalFootprint(pid: pid),
                  bytes >= limit else { continue }
            // A changed rich-text editor stops keeping it awake after 2 hours; typed form fields never do.
            let allowed: Tab.UnsavedInput = tab.lastActive < forceCutoff ? .editor : .none
            tab.checkUnsavedInput { [weak self, weak tab] unsaved in
                guard let self, let tab, unsaved <= allowed, tab.isAwake, !self.isOnScreen(tab), !tab.isBusy,
                      tab.lastActive < idleCutoff else { return }
                tab.sleep()
            }
        }
    }

    /// Keeps a burst of background tabs from retaining an unbounded number of web processes.
    private func enforceAwakeTabLimit() {
        let maxAwake = Self.maxAwakeBackgroundTabs(physicalMemory: ProcessInfo.processInfo.physicalMemory)
        let background = allTabs.filter { $0.isAwake && !isOnScreen($0) }
        let overflow = background.count - maxAwake
        guard overflow > 0 else { return }
        let cutoff = Date().addingTimeInterval(-2 * 60)
        let candidates = background
            .filter { !$0.isBusy && $0.lastActive < cutoff && !keptAwake($0) }
            .sorted { $0.lastActive < $1.lastActive }
            .prefix(overflow)
        for tab in candidates {
            tab.checkUnsavedInput { [weak self, weak tab] unsaved in
                guard let self, let tab, unsaved == .none, tab.isAwake, !self.isOnScreen(tab), !tab.isBusy,
                      tab.lastActive < cutoff else { return }
                tab.sleep()
            }
        }
    }

    /// Unloads web views that have been in the background for a while, keeping their state,
    /// and closes regular tabs nobody has looked at in a long time (if that's turned on).
    func sleepIdleTabs() {
        closeIdleTabs()
        let minutes = settings.general.sleepAfterMinutes
        guard minutes > 0 else { return }
        let cutoff = Date().addingTimeInterval(-Double(minutes) * 60)
        // Auto-saving web apps (Google Docs, Notion, etc.) keep `[contenteditable]` dirty forever;
        // once a background tab has been untouched for at least 2 hours (or twice the sleep window),
        // such an editor no longer keeps it awake.
        let forceCutoff = Date().addingTimeInterval(-Double(max(minutes * 2, 120)) * 60)
        for tab in allTabs where tab.isAwake && !isOnScreen(tab) && !tab.isBusy && tab.lastActive < cutoff && !keptAwake(tab) {
            // Text typed into form fields and not sent yet would be lost; such a tab stays awake.
            let allowed: Tab.UnsavedInput = tab.lastActive < forceCutoff ? .editor : .none
            tab.checkUnsavedInput { [weak self, weak tab] unsaved in
                guard let self, let tab, unsaved <= allowed, tab.isAwake, !self.isOnScreen(tab), !tab.isBusy,
                      tab.lastActive < cutoff else { return }
                tab.sleep()
            }
        }
    }

    private func closeIdleTabs() {
        let hours = settings.tabs.closeIdleAfterHours
        guard hours > 0 else { return }
        let cutoff = Date().addingTimeInterval(-Double(hours) * 3600)
        // In the unified area a pin still has its home page, but lives among regular tabs.
        let stale = spaces.flatMap(\.tabs).filter { tab in
            tab.homeURL == nil && tab.lastActive < cutoff && !isOnScreen(tab) && !tab.isBusy
                && !spaces.contains(where: { $0.split?.contains(tab.id) == true })
        }
        for tab in stale {
            tab.checkUnsavedInput { [weak self, weak tab] unsaved in
                guard let self, let tab, unsaved == .none, tab.homeURL == nil,
                      !self.isOnScreen(tab), !tab.isBusy, tab.lastActive < cutoff else { return }
                self.archive(tab)
                self.close(tab, force: true, recordClosed: false)
            }
        }
    }

    // MARK: Persistence

    struct TabSnapshot: Codable {
        var id: UUID
        var url: URL?
        var title: String
        var homeURL: URL?
        var lastActive: Date?
        /// Legacy inline back / forward history; new sessions use `historyStored`.
        var history: Data?
        /// History is in `SessionHistory/<id>.bin`; optional for older session files.
        var historyStored: Bool?
        /// The user's name for the tab, if they gave it one.
        var customTitle: String?
        /// Where the pinned page redirected to (`Tab.homeLandingURL`).
        var homeLanding: URL?

        init(_ tab: Tab, stored: Bool) {
            id = tab.id
            url = tab.url
            title = tab.title
            homeURL = tab.homeURL
            lastActive = tab.lastActive
            historyStored = stored ? true : nil
            customTitle = tab.customTitle
            homeLanding = tab.homeLandingURL
        }
    }

    struct FolderSnapshot: Codable {
        var id: UUID
        var name: String
        var open: Bool
        var color: String?
        var icon: String?
        /// Every tab inside this folder (including subfolders), flat. Read only when `items` is
        /// missing (older sessions); still written so an older build keeps tabs from nested folders.
        var tabs: [TabSnapshot]
        /// Ordered tabs and nested subfolders inside this folder.
        var items: [PinnedItemSnapshot]?
    }

    /// One entry of a space's pinned section: a tab or a folder.
    struct PinnedItemSnapshot: Codable {
        var tab: TabSnapshot?
        var folder: FolderSnapshot?
    }

    struct SpaceSnapshot: Codable {
        var id: UUID
        var name: String
        var icon: String
        var colorHex: String
        var profile: UUID?
        /// Every pinned tab, flat. Read only when `pinnedItems` is missing (older sessions);
        /// still written so an older build keeps the tabs that are in folders.
        var pinned: [TabSnapshot]
        /// The pinned section with its folders, in order.
        var pinnedItems: [PinnedItemSnapshot]?
        var tabs: [TabSnapshot]
        /// The general tab area with any unified folders, in order.
        var tabItems: [PinnedItemSnapshot]?
        var selected: UUID?
        /// Two tabs side by side; missing in older sessions.
        var split: SplitPair?
    }

    struct ProfileSnapshot: Codable {
        var id: UUID
        var name: String
        var icon: String
        var favorites: [TabSnapshot]
        /// Missing in sessions from before profiles had their own cookies.
        var sharedStore: Bool?
    }

    struct SessionSnapshot: Codable {
        var spaces: [SpaceSnapshot]
        var profiles: [ProfileSnapshot]?
        /// Favourites from before profiles existed; read once, then carried by a profile.
        var favorites: [TabSnapshot]?
        var currentSpace: Int
        var sidebarVisible: Bool
        /// Recently closed tabs, oldest first; missing in older sessions.
        var closedTabs: [ClosedTab]?
        /// Tabs closed automatically, oldest first (`archivedTabs`).
        var archivedTabs: [ArchivedTab]?
        var windows: [SessionSnapshot]?
        var closedWindows: [SessionSnapshot]?
        var windowID: UUID?
        var frame: CGRect?
    }

    // Keep lightweight snapshots, never the closed window, web views or timers. Dirty
    // navigation data rides the next ordered session write, just like a closed tab's.
    private final class ClosedWindow {
        let snapshot: SessionSnapshot
        let historyIDs: Set<UUID>
        var pending: [UUID: Data]
        init(_ snapshot: SessionSnapshot, pending: [UUID: Data] = [:]) {
            self.snapshot = snapshot
            self.pending = pending
            let tabs = snapshot.spaces.flatMap { $0.pinned + $0.tabs } + (snapshot.profiles ?? []).flatMap(\.favorites)
            historyIDs = Set(tabs.filter { $0.historyStored == true }.map(\.id))
                .union((snapshot.closedTabs ?? []).compactMap { $0.historyStored == true ? $0.id : nil })
        }

        func includes(_ id: UUID) -> Bool {
            snapshot.spaces.contains { $0.profile == id }
                || snapshot.profiles?.contains { $0.id == id && !$0.favorites.isEmpty } == true
                || snapshot.closedTabs?.contains { $0.profileID == id } == true
                || snapshot.archivedTabs?.contains { $0.profileID == id } == true
        }

        /// This window without one profile's part of it; nil when no page is left.
        /// - `spacesTo`: the profile was deleted. As with open windows, its spaces move to
        ///   `fallback`; its favourites and closed tabs go.
        /// - nil: the profile's history was cleared. Its spaces go too, along with closed tabs
        ///   from older sessions that name no profile but were closed in one of those spaces.
        func removing(_ id: UUID, spacesTo fallback: UUID?) -> ClosedWindow? {
            var saved = snapshot
            let owned = Set(saved.spaces.filter { $0.profile == id }.map(\.id))
            guard includes(id) else { return self }
            if let fallback {
                for index in saved.spaces.indices where saved.spaces[index].profile == id {
                    saved.spaces[index].profile = fallback
                }
                saved.closedTabs?.removeAll { $0.profileID == id }
                saved.archivedTabs?.removeAll { $0.profileID == id }
            } else {
                let current = saved.spaces.indices.contains(saved.currentSpace) ? saved.spaces[saved.currentSpace].id : nil
                saved.spaces.removeAll { owned.contains($0.id) }
                saved.currentSpace = saved.spaces.firstIndex { $0.id == current } ?? 0
                saved.closedTabs?.removeAll { $0.profileID.map { $0 == id } ?? owned.contains($0.spaceID) }
                saved.archivedTabs?.removeAll { $0.profileID.map { $0 == id } ?? owned.contains($0.spaceID) }
            }
            saved.profiles?.removeAll { $0.id == id }
            // A window reopens into one of its spaces; with none left there is nothing to show.
            guard !saved.spaces.isEmpty else { return nil }
            let tabs = saved.spaces.flatMap { $0.pinned + $0.tabs } + (saved.profiles ?? []).flatMap(\.favorites)
            guard tabs.contains(where: { $0.url != nil }) else { return nil }
            let kept = Set(tabs.map(\.id)).union((saved.closedTabs ?? []).compactMap(\.id))
            return ClosedWindow(saved, pending: pending.filter { kept.contains($0.key) })
        }
    }
    @ObservationIgnored private var closedWindows: [ClosedWindow] = []
    private static let closedWindowLimit = 10

    func rememberWindow(_ state: BrowserState) {
        guard !isPrivate, !state.isPrivate, state !== self, state.allTabs.contains(where: { $0.url != nil }) else { return }
        var pending: [UUID: Data] = [:]
        var closedWrites: [UUID: Data] = [:]
        var ids: Set<UUID> = []
        let snapshot = state.sessionSnapshot(keepHistory: true, snap: { tab in
            tab.refreshSessionState()
            let history = tab.sessionStateForSave()
            pending[tab.id] = history.data
            return TabSnapshot(tab, stored: history.stored)
        }, historyWrites: &closedWrites, closedHistoryIDs: &ids)
        pending.merge(closedWrites) { live, _ in live }
        closedWindows.insert(ClosedWindow(snapshot, pending: pending), at: 0)
        if closedWindows.count > Self.closedWindowLimit { closedWindows.removeLast() }
    }

    var recentlyClosedWindows: [(id: UUID, title: String)] {
        closedWindows.compactMap {
            let saved = $0.snapshot
            guard let id = saved.windowID, saved.spaces.indices.contains(saved.currentSpace) else { return nil }
            let space = saved.spaces[saved.currentSpace]
            let tabs = saved.spaces.flatMap { $0.tabs + $0.pinned } + (saved.profiles ?? []).flatMap(\.favorites)
            let selected = tabs.first { $0.id == space.selected } ?? tabs.first
            let name = selected?.customTitle ?? selected?.url?.host ?? space.name
            return (id, "\(name) — \(tabs.count) \(tabs.count == 1 ? "tab" : "tabs")")
        }
    }

    func reopenWindow(_ id: UUID) -> (BrowserState, CGRect?)? {
        guard !isPrivate, let index = closedWindows.firstIndex(where: { $0.snapshot.windowID == id }) else { return nil }
        let entry = closedWindows.remove(at: index)
        var saved = entry.snapshot
        // Profile names and membership may have changed while the window was closed.
        let old = saved.profiles ?? []
        saved.profiles = profiles.map { profile in
            let favorites = old.first { $0.id == profile.id }?.favorites ?? []
            return ProfileSnapshot(id: profile.id, name: profile.name, icon: profile.icon,
                                   favorites: favorites, sharedStore: profile.usesSharedStore)
        }
        let state = BrowserState()
        Self.additional.append(Weak(state))
        state.restoreWindow(saved, reopening: true, pending: entry.pending)
        state.finishRestore()
        scheduleSave()
        return (state, saved.frame)
    }

    private func markClosedHistorySaved(_ ids: Set<UUID>) {
        for index in closedTabs.indices {
            if let id = closedTabs[index].id, ids.contains(id) {
                closedTabs[index].sessionState = nil
                closedTabs[index].historyStored = true
            }
        }
    }

    private func sessionSnapshot(keepHistory: Bool, snap capture: (Tab) -> TabSnapshot,
                                 historyWrites: inout [UUID: Data], closedHistoryIDs: inout Set<UUID>) -> SessionSnapshot {
        // The flat lists and nested folders share tabs. Read each page's history just once.
        var snapshots: [ObjectIdentifier: TabSnapshot] = [:]
        func snap(_ tab: Tab) -> TabSnapshot {
            let key = ObjectIdentifier(tab)
            if let saved = snapshots[key] { return saved }
            let saved = capture(tab)
            snapshots[key] = saved
            return saved
        }
        if !keepHistory {
            allTabs.forEach { $0.sessionHistoryFilesRemoved() }
            for index in closedTabs.indices { closedTabs[index].historyStored = nil }
        }
        for index in closedTabs.indices {
            if closedTabs[index].id == nil { closedTabs[index].id = UUID() }
            if closedTabs[index].closedAt == nil { closedTabs[index].closedAt = Date() }
        }
        let closedSnapshots: [ClosedTab]? = keepHistory ? closedTabs.map { closed in
            var copy = closed
            copy.sessionState = nil
            if let id = closed.id {
                if let data = closed.sessionState { historyWrites[id] = data }
                if closed.sessionState != nil || closed.historyStored == true {
                    copy.historyStored = true
                    closedHistoryIDs.insert(id)
                }
            }
            return copy
        } : nil
        func snapFolder(_ f: Folder, filterBlank: Bool) -> FolderSnapshot {
            let flatTabs = (filterBlank ? f.allTabs.filter { $0.url != nil } : f.allTabs).map(snap)
            let nestedItems: [PinnedItemSnapshot] = f.items.compactMap { item in
                switch item {
                case .tab(let tab):
                    if filterBlank, tab.url == nil { return nil }
                    return PinnedItemSnapshot(tab: snap(tab))
                case .folder(let sub):
                    return PinnedItemSnapshot(folder: snapFolder(sub, filterBlank: filterBlank))
                }
            }
            return FolderSnapshot(id: f.id, name: f.name, open: f.isOpen, color: f.color, icon: f.icon, tabs: flatTabs, items: nestedItems)
        }
        return SessionSnapshot(
            spaces: spaces.map { s in
                SpaceSnapshot(
                    id: s.id, name: s.name, icon: s.icon, colorHex: s.colorHex, profile: s.profileID,
                    pinned: s.allPinned.map(snap),
                    pinnedItems: s.pinnedItems.map { item in
                        switch item {
                        case .tab(let tab): PinnedItemSnapshot(tab: snap(tab))
                        case .folder(let f): PinnedItemSnapshot(folder: snapFolder(f, filterBlank: false))
                        }
                    },
                    tabs: s.tabs.filter { $0.url != nil }.map(snap),
                    tabItems: s.tabItems.compactMap { item -> PinnedItemSnapshot? in
                        switch item {
                        case .tab(let tab):
                            guard tab.url != nil else { return nil }
                            return PinnedItemSnapshot(tab: snap(tab))
                        case .folder(let f):
                            return PinnedItemSnapshot(folder: snapFolder(f, filterBlank: true))
                        }
                    },
                    selected: s.selectedTabID,
                    split: s.split.flatMap { split in
                        // Keep only panes whose tabs are saved (blank new tabs aren't).
                        let saved = Set((s.tabs.filter { $0.url != nil } + s.allPinned + favorites(in: s)).map(\.id))
                        let kept = split.tabs.enumerated().filter { saved.contains($0.element) }
                        guard kept.count >= 2 else { return nil }
                        return SplitPair(
                            tabs: kept.map(\.element),
                            weights: kept.map { $0.offset < split.weights.count ? split.weights[$0.offset] : 1.0 }
                        )
                    }
                )
            },
            profiles: profiles.map {
                ProfileSnapshot(id: $0.id, name: $0.name, icon: $0.icon, favorites: $0.favorites.map(snap), sharedStore: $0.usesSharedStore)
            },
            favorites: nil,
            currentSpace: currentSpaceIndex,
            sidebarVisible: sidebarVisible,
            closedTabs: closedSnapshots,
            archivedTabs: keepHistory ? archivedTabs : nil,
            windowID: sessionWindowID, frame: self === Self.shared ? nil : window?.frame
        )
    }

    func scheduleSave(sidebar: Bool = true) {
        guard restored, !isPrivate, !WebAppMode.isActive else { return }
        guard self === Self.shared else { Self.shared.scheduleSave(sidebar: sidebar); return }
        if sidebar { sidebarDirty = true }
        titleSaver.cancel()
        saver.schedule { [weak self] in self?.saveNow() }
    }

    private func scheduleTitleSave() {
        guard restored, !isPrivate, !WebAppMode.isActive else { return }
        guard self === Self.shared else { Self.shared.scheduleTitleSave(); return }
        titleSaver.schedule { [weak self] in self?.saveNow() }
    }

    /// Writes the session. Only tabs with dirty navigation state read `interactionState`;
    /// encoding and the potentially large write happen off the main thread.
    func saveNow(synchronously: Bool = false, refreshRecovery: Bool = false) {
        guard restored, !isPrivate, !WebAppMode.isActive else { return }
        guard self === Self.shared else {
            Self.shared.saveNow(synchronously: synchronously, refreshRecovery: refreshRecovery)
            return
        }
        saver.cancel()
        titleSaver.cancel()
        guard !protectSession else { return }
        let states = Self.normalWindows
        if synchronously { states.flatMap(\.allTabs).forEach { $0.refreshSessionState() } }
        let syncSidebar = sidebarDirty
        if !synchronously { sidebarDirty = false }
        // With "Clear history when Tuff quits" on, tabs' history and closed tabs stay off disk.
        let keepHistory = !settings.privacy.clearHistoryOnQuit
        var historyWrites: [UUID: Data] = [:]
        var closedWrites: [UUID: Data] = [:]
        var referencedHistory: Set<UUID> = []
        var tabHistorySaves: [(tab: Tab, state: Tab.SessionStateSave)] = []
        var closedHistoryIDs: Set<UUID> = []
        func snap(_ t: Tab) -> TabSnapshot {
            var history: Tab.SessionStateSave?
            if keepHistory {
                let state = t.sessionStateForSave()
                history = state
                tabHistorySaves.append((t, state))
                if let data = state.data { historyWrites[t.id] = data }
                if state.stored { referencedHistory.insert(t.id) }
            }
            return TabSnapshot(t, stored: history?.stored == true)
        }
        var snapshot = sessionSnapshot(keepHistory: keepHistory, snap: snap, historyWrites: &closedWrites,
                                       closedHistoryIDs: &closedHistoryIDs)
        snapshot.windows = states.dropFirst().map {
            $0.sessionSnapshot(keepHistory: keepHistory, snap: snap, historyWrites: &closedWrites,
                               closedHistoryIDs: &closedHistoryIDs)
        }
        let savedWindows = keepHistory ? closedWindows : []
        snapshot.closedWindows = savedWindows.map(\.snapshot)
        for entry in savedWindows {
            referencedHistory.formUnion(entry.historyIDs)
            historyWrites.merge(entry.pending) { live, _ in live }
        }
        referencedHistory.formUnion(closedHistoryIDs)
        historyWrites.merge(closedWrites) { live, _ in live }
        let file = sessionFile
        let recovery = refreshRecovery ? sessionBackupFile : nil
        let persist = {
            for entry in savedWindows { entry.pending.removeAll() }
            for (tab, state) in tabHistorySaves { tab.didPersistSessionState(state) }
            for state in states {
                state.markClosedHistorySaved(closedHistoryIDs)
            }
        }
        // Blobs go first; the small JSON never references a file that wasn't written.
        let write = { () -> Error? in
            do {
                for (id, data) in historyWrites { try SessionHistory.write(data, for: id) }
                try Self.writeSession(snapshot, to: file, recovery: recovery)
                SessionHistory.sweep(keeping: referencedHistory)
                return nil
            } catch {
                // Even if a history blob failed, never fall back to pre-clear data.
                if let recovery { try? FileManager.default.removeItem(at: recovery) }
                NSLog("Tuff: couldn’t save the session: \(error.localizedDescription)")
                return error
            }
        }
        if synchronously {
            if let error = Self.sessionWriter.sync(execute: write) {
                DataFile.reportSaveFailure(.spaces, file: file.lastPathComponent, error: error, retry: { [weak self] in self?.saveNow() })
            } else {
                persist()
                DataFile.reportSaveSuccess(.spaces, file: file.lastPathComponent)
            }
            return
        }
        Self.sessionWriter.async { [weak self] in
            let error = write()
            DispatchQueue.main.async {
                guard let self else { return }
                if let error {
                    self.sidebarDirty = self.sidebarDirty || syncSidebar
                    DataFile.reportSaveFailure(.spaces, file: file.lastPathComponent, error: error, retry: { [weak self] in self?.saveNow() })
                } else {
                    persist()
                    DataFile.reportSaveSuccess(.spaces, file: file.lastPathComponent)
                    if self === BrowserState.shared { MainActor.assumeIsolated { Sync.sessionSaved(sidebarChanged: syncSidebar) } }
                }
            }
        }
    }

    /// Ordinary saves leave the known-good recovery copy alone. A history clear replaces
    /// both files with the same snapshot, in order with every other session write.
    static func writeSession(_ snapshot: SessionSnapshot, to file: URL, recovery: URL?) throws {
        let data = try JSONEncoder().encode(snapshot)
        try data.write(to: file, options: .atomic)
        if let recovery { try data.write(to: recovery, options: .atomic) }
    }

    /// Reads the saved session. A file that is there but can't be read (cut short, or written
    /// by a newer Tuff) is set aside rather than overwritten by the next save, and the copy kept
    /// from the last launch that read fine is used instead. Without this, an unreadable file
    /// meant starting over with one empty space, and losing every space, pinned tab, folder and
    /// favourite on the first save.
    private func readSession() -> SessionSnapshot? {
        func decode(_ url: URL) -> SessionSnapshot? {
            (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(SessionSnapshot.self, from: $0) }
        }
        let files = FileManager.default
        guard files.fileExists(atPath: sessionFile.path) else { return nil }
        if let snapshot = decode(sessionFile), !snapshot.spaces.isEmpty {
            if recoveryReason != nil { return snapshot }
            let source = sessionFile, backup = sessionBackupFile
            Self.sessionWriter.async {
                try? files.removeItem(at: backup)
                try? files.copyItem(at: source, to: backup)
            }
            return snapshot
        }
        DataFile.setAside(sessionFile, keepingOriginal: true)
        let backup = decode(sessionBackupFile).flatMap { $0.spaces.isEmpty ? nil : $0 }
        protectSession = backup == nil
        recoveryReason = backup == nil
            ? "Your saved session couldn’t be read. This window is temporary and won’t overwrite your session."
            : "Tuff recovered an earlier copy of your session. Select a tab to load it."
        return backup
    }

    /// A web app's window (`WebAppMode`): one space on one profile, whose website data is the
    /// app's own (macOS keeps WebKit's default store per bundle ID). No session: it opens on its
    /// start page each time, once `openWebAppPage` is called.
    func startWebApp(_ app: WebAppConfig) {
        guard !restored else { return }
        let profile = Profile(name: app.name, icon: "app.fill", usesSharedStore: true)
        profiles = [profile]
        spaces = [Space(name: app.name, icon: "app.fill", colorHex: app.themeColor ?? Space.palette[0], profileID: profile.id)]
        currentSpaceIndex = 0
        pagerPosition = 0
        sidebarVisible = false
        restored = true
    }

    /// Shows `url` in a web app's window: in its page, or as that page when there is none yet.
    func openWebAppPage(_ url: URL) {
        if let tab = selectedTab {
            tab.load(url)
            return
        }
        let tab = Tab(url: url)
        tab.browser = self
        currentSpace.tabs = [tab]
        tab.wake()
        ext?.didOpen(tab)
        select(tab)
    }

    /// Rebuild the session without allowing navigation. Incoming links stay in
    /// pendingTabs until every profile's cookies are ready.
    @ObservationIgnored private(set) var recoveryReason: String?
    @ObservationIgnored private var protectSession = false

    /// `keepOpenTabs`: bring the open tabs back even with "Reopen tabs" off (a backup restored
    /// them on purpose).
    func prepareRestore(recovery: StartupRecovery? = nil, keepOpenTabs: Bool = false) {
        guard !restored, !isPrivate, !WebAppMode.isActive else { return }
        if recovery?.shouldRecover == true {
            protectSession = recovery?.bypassSession == true
            recoveryReason = protectSession
                ? "Tuff couldn’t start with your session. Changes to tabs and spaces in this temporary window won’t be saved."
                : "Tuff paused startup after an interrupted launch or restore. Select a tab to load it."
        }
        let saved = protectSession ? nil : readSession()
        restoreWindow(saved, keepOpenTabs: keepOpenTabs)
        if !settings.privacy.clearHistoryOnQuit {
            closedWindows = (saved?.closedWindows ?? []).prefix(Self.closedWindowLimit).map { ClosedWindow($0) }
        }
        for snapshot in saved?.windows ?? [] where !snapshot.spaces.isEmpty {
            let state = BrowserState()
            Self.additional.append(Weak(state))
            state.recoveryReason = recoveryReason
            state.restoreWindow(snapshot, keepOpenTabs: keepOpenTabs)
            // With "Reopen tabs" off, a window still comes back for its setup (pinned tabs,
            // folders, favourites, spaces), which the next save would otherwise drop. One that
            // only had open tabs would come back empty, so it doesn't.
            if !keepOpenTabs, !settings.general.restoreSession, state.allTabs.isEmpty, state.spaces.count < 2 {
                Self.additional.removeAll { $0.state === state }
                continue
            }
            restoredWindows.append((state, snapshot.frame))
        }
    }

    @ObservationIgnored var restoredWindows: [(BrowserState, CGRect?)] = []

    func restoreWindow(_ saved: SessionSnapshot?, reopening: Bool = false, keepOpenTabs forced: Bool = false, pending: [UUID: Data] = [:]) {
        if let id = saved?.windowID { sessionWindowID = id }
        // With "Restore session" off, only the open tabs go: spaces, folders, pinned tabs,
        // favourites and profiles (and their cookies) are part of the browser's setup, not the
        // session. Pinned tabs and favourites start again on the page they were pinned on.
        let keepOpenTabs = reopening || forced || settings.general.restoreSession
        func make(_ s: TabSnapshot, allowHomeReset: Bool = true) -> Tab {
            let reset = allowHomeReset && !keepOpenTabs && s.homeURL != nil
            let url = reset ? s.homeURL : s.url
            let history = reset ? nil : (pending[s.id] ?? s.history)
            let stored = !reset && history == nil && s.historyStored == true
            let tab = Tab(
                id: s.id, url: url, title: reset && url != s.url ? "" : s.title, homeURL: s.homeURL,
                sessionState: history, sessionStateStored: stored, deferFaviconHydration: true
            )
            if let date = s.lastActive { tab.lastActive = date }
            tab.customTitle = s.customTitle
            tab.homeLandingURL = s.homeLanding
            tab.browser = self
            return tab
        }

        #if DEBUG
        LaunchClock.mark("sessionRead")
        #endif
        // Closed tabs come back even when the session doesn't, so ⇧⌘T can reopen last time's tabs.
        if reopening || !settings.privacy.clearHistoryOnQuit {
            closedTabs = Array((saved?.closedTabs ?? []).suffix(Self.closedTabLimit))
            for i in closedTabs.indices {
                if let id = closedTabs[i].id, let data = pending[id] { closedTabs[i].sessionState = data }
            }
            archivedTabs = ArchivedTab.pruned(saved?.archivedTabs ?? [])
        }

        if let snapshot = saved, !snapshot.spaces.isEmpty {
            if let saved = snapshot.profiles, !saved.isEmpty {
                // Before profiles had their own cookies they all used the shared store; the first
                // keeps it (so you stay signed in), the rest start fresh.
                profiles = saved.enumerated().map { index, p in
                    let profile = Profile(id: p.id, name: p.name, icon: p.icon, usesSharedStore: p.sharedStore ?? (index == 0))
                    profile.favorites = p.favorites.map { make($0) }
                    return profile
                }
            } else {
                // A session from before profiles: everything goes on one profile.
                let profile = Profile(name: "Personal", icon: "person.fill", usesSharedStore: true)
                profile.favorites = (snapshot.favorites ?? []).map { make($0) }
                profiles = [profile]
            }
            if profiles.isEmpty { profiles = [Profile(name: "Personal", icon: "person.fill", usesSharedStore: true)] }
            let known = Set(profiles.map(\.id))
            let fallbackProfileID = profiles[0].id
            spaces = snapshot.spaces.map { s in
                let profileID = s.profile.flatMap { known.contains($0) ? $0 : nil } ?? fallbackProfileID
                let space = Space(id: s.id, name: s.name, icon: s.icon, colorHex: s.colorHex, profileID: profileID)
                func restoreFolder(_ f: FolderSnapshot, allowHomeReset: Bool) -> Folder {
                    let folder = Folder(id: f.id, name: f.name, isOpen: f.open, color: f.color, icon: f.icon)
                    if let items = f.items {
                        folder.items = items.compactMap { item in
                            if let t = item.tab { return .tab(make(t, allowHomeReset: allowHomeReset)) }
                            guard let sub = item.folder else { return nil }
                            return .folder(restoreFolder(sub, allowHomeReset: allowHomeReset))
                        }
                    } else {
                        folder.items = f.tabs.map { .tab(make($0, allowHomeReset: allowHomeReset)) }
                    }
                    return folder
                }
                if let items = s.pinnedItems {
                    space.pinnedItems = items.compactMap { item in
                        if let t = item.tab { return .tab(make(t, allowHomeReset: true)) }
                        guard let f = item.folder else { return nil }
                        return .folder(restoreFolder(f, allowHomeReset: true))
                    }
                } else {
                    space.pinnedItems = s.pinned.map { .tab(make($0, allowHomeReset: true)) }
                }
                if keepOpenTabs {
                    if let items = s.tabItems {
                        space.tabItems = items.compactMap { item in
                            if let t = item.tab { return .tab(make(t, allowHomeReset: false)) }
                            guard let f = item.folder else { return nil }
                            return .folder(restoreFolder(f, allowHomeReset: false))
                        }
                    } else {
                        space.tabItems = s.tabs.map { .tab(make($0, allowHomeReset: false)) }
                    }
                } else if let items = s.tabItems {
                    // In the unified tab area, folders and pinned tabs (those with a `homeURL`) sit
                    // among the open tabs; they are setup, so they stay. Only the open tabs go.
                    space.tabItems = items.compactMap { item in
                        if let t = item.tab { return t.homeURL == nil ? nil : .tab(make(t, allowHomeReset: true)) }
                        guard let f = item.folder else { return nil }
                        return .folder(restoreFolder(f, allowHomeReset: true))
                    }
                } else {
                    space.tabItems = []
                }
                space.applyUnifiedTabArea(settings.tabs.unifiedTabArea)
                space.selectedTabID = recoveryReason == nil ? s.selected : nil
                if let id = s.selected, tab(withID: id, in: space) == nil { space.selectedTabID = nil }
                space.split = s.split
                return space
            }
            if spaces.isEmpty {
                spaces = [Space(name: "Home", icon: "bookmark.fill", colorHex: Space.palette[0], profileID: fallbackProfileID)]
            }
            dropRepeatedTabs()
            pruneSplits()
            currentSpaceIndex = max(0, min(snapshot.currentSpace, spaces.count - 1))
            sidebarVisible = snapshot.sidebarVisible
        } else {
            startedFresh = true
            let profile = Profile(name: "Personal", icon: "person.fill", usesSharedStore: true)
            profiles = [profile]
            spaces = [
                Space(name: "Home", icon: "bookmark.fill", colorHex: Space.palette[0], profileID: profile.id),
            ]
            currentSpaceIndex = 0
        }
        pagerPosition = Double(currentSpaceIndex)
        // Record legacy ownership while the original space assignments are still available.
        let owners = Dictionary(spaces.map { ($0.id, $0.profileID) }, uniquingKeysWith: { first, _ in first })
        for i in closedTabs.indices where closedTabs[i].profileID == nil {
            closedTabs[i].profileID = owners[closedTabs[i].spaceID]
        }
        for i in archivedTabs.indices where archivedTabs[i].profileID == nil {
            archivedTabs[i].profileID = owners[archivedTabs[i].spaceID]
        }
        guard !protectSession else { return }
        if self === Self.shared { HistoryStore.shared.adoptLegacyEntries(profileID: profiles[0].id) }
        if self === Self.shared { SitePermissions.shared.adoptLegacyEntries(profileID: profiles[0].id) }
        if self === Self.shared { SessionCookies.restore(into: profiles) }
    }

    func finishRestore() {
        guard !restored else { return }
        restored = true
        if self !== Self.shared { ext?.registerWindow(self) }
        allTabs.forEach { ext?.didOpen($0) }
        #if DEBUG
        LaunchClock.mark("tabsOpened")
        #endif
        selectedTab?.lastActive = Date()
        selectedTab?.wake()
        #if DEBUG
        LaunchClock.mark("tabAwake")
        #endif

        for partner in splitPartners { partner.wake() }
        let pending = pendingTabs
        pendingTabs.removeAll()
        for (tab, select) in pending {
            let space = currentSpace
            let index = settings.tabs.newTabPosition == .top ? 0 : space.tabItems.count
            space.insertTab(tab, at: index)
            if tab.url != nil { tab.wake() }
            ext?.didOpen(tab)
            if select { self.select(tab) }
        }
        if !pending.isEmpty { scheduleSave() }
        startSleepTimer()
        ext?.applyLinks()
        hydrateRestoredFaviconsInBatches()
        // Preload sleeping tabs in the current space off the main thread so switching tabs avoids disk I/O.
        let visibleSleeping = (favorites(in: currentSpace) + currentSpace.allPinned + currentSpace.tabs)
            .filter { !$0.isAwake }
        for tab in visibleSleeping.prefix(24) {
            tab.preloadSessionStateIfNeeded()
        }
        for (state, _) in restoredWindows { state.finishRestore() }
    }

    private func hydrateRestoredFaviconsInBatches() {
        let visibleTabs = favorites(in: currentSpace) + currentSpace.allPinned + currentSpace.tabs
        let visibleIDs = Set(visibleTabs.map(\.id))
        let backgroundTabs = allTabs.filter { !visibleIDs.contains($0.id) }

        func loadBatch(_ tabs: [Tab], then next: (() -> Void)? = nil) {
            let need = tabs.filter { $0.favicon == nil && $0.url != nil }
            let urls = need.compactMap(\.url)
            guard !urls.isEmpty else {
                next?()
                return
            }
            FaviconStore.shared.cachedIconsBatch(for: urls) { resolved in
                for tab in need {
                    if let url = tab.url, let img = resolved[url] {
                        tab.applyBatchedFavicon(img, for: url)
                    }
                }
                next?()
            }
        }

        loadBatch(visibleTabs) {
            loadBatch(backgroundTabs)
        }
    }
}
