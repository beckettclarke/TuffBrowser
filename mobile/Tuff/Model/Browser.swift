import Observation
import SwiftUI
import UIKit
import WebKit

/// Where a search from the search sheet goes: the user's engine, Google's AI Mode, or (later) an
/// agent that looks for the answer itself.
enum SearchMode: String, CaseIterable, Identifiable {
    case engine, aiMode, agentFind
    var id: String { rawValue }

    /// Agent find is designed together with the desktop app; until then its chip says so.
    var isAvailable: Bool { self != .agentFind }
}

/// What the bar rises to show. Either way its + widens into the address bar: the search panel's field,
/// or the page menu's row with the page's address.
enum BarPanel {
    case search, menu
}

/// A line shown for a moment at the top of the screen.
struct Notice: Identifiable, Equatable {
    let id = UUID()
    var symbol: String
    var text: String
    /// What tapping it does.
    var action: (@MainActor () -> Void)?

    static func == (a: Notice, b: Notice) -> Bool { a.id == b.id }
}

/// The whole browser: its tabs, which one is showing, and what the bars and sheets are doing.
@MainActor
@Observable
final class Browser {
    /// The one on screen.
    private(set) static weak var main: Browser?
    /// Every space's tabs.
    private(set) var allTabs: [WebTab] = [] {
        didSet { ExtensionManager.shared.tabsChanged(in: self, from: oldValue, to: allTabs) }
    }
    private(set) var profiles: [Profile]
    private(set) var spaces: [Space]
    /// A phone's own pinned tabs, apart from the spaces'. They don't sync.
    private(set) var ownPins: [SavedSite] = []
    /// The space that's showing.
    private(set) var spaceID: UUID
    /// The private tabs show, instead of a space's.
    private(set) var isIncognito = false
    /// Stands in for a space's ID on private tabs.
    nonisolated static let incognitoID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    /// …and on a phone's own tabs.
    nonisolated static let ownID = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
    /// On an iPhone, the tab view's cards are tabs of its own, in no space and on no other device. The spaces, with what's
    /// in them, are the other devices', and in the sidebar behind the cards (`TabShelf`). An iPad's tabs are in the
    /// spaces, as the Mac's are.
    let hasOwnTabs: Bool
    /// The private tabs' cookies and site choices, in memory only: forgotten once the last of them closes.
    @ObservationIgnored private var privateStore: WKWebsiteDataStore?
    @ObservationIgnored private(set) var privateOptions = SiteOptions(copying: .shared)
    /// The tab each of the other spaces was left on.
    @ObservationIgnored private var selections: [UUID: UUID] = [:]
    /// Tabs closed for being left unviewed, oldest first (`TabArchive`).
    var archivedTabs: [ArchivedTab] = []
    /// The tabs closed since launch, the last one last.
    private(set) var closedTabs: [ClosedTab] = []
    var showsArchive = false { didSet { if showsArchive { makeRoomForSheet() } } }
    var showsSettings = false { didSet { if showsSettings { makeRoomForSheet() } } }
    private(set) var showsWelcome = false
    /// The page of Settings that's open, when not the first.
    var settingsPath: [SettingsPage] = []
    /// A line shown for a moment (`tell`).
    private(set) var notice: Notice?
    /// The search panel is to listen as it opens.
    var voiceAsked = false
    /// The tab whose site's information is open.
    var siteInfoTab: WebTab? { didSet { if siteInfoTab != nil { makeRoomForSheet() } } }
    /// The space the editor is open for.
    var editedSpace: SpaceDraft? { didSet { if editedSpace != nil { makeRoomForSheet() } } }
    /// The showing space's tab.
    private(set) var selectedID: UUID? {
        // The page menu was for the tab that showed: gone, or another took its place (a pop-up).
        didSet {
            guard selectedID != oldValue else { return }
            if showsPageMenu { closePanel() }
            // Not in split view, where the page may still be showing.
            let left = allTabs.first { $0.id == oldValue }
            if let left, shownSplit?.split.contains(left.id) != true { left.leftScreen() }
            selectedTab?.cameOnScreen()
            ExtensionManager.shared.selectionChanged(in: self, from: left)
        }
    }
    /// What the bar has risen to show, or is on its way to; nil when it's down, or on its way there.
    private(set) var panel: BarPanel?
    /// The panel is on screen, moving or not. It covers the bar then, which stays hidden behind it.
    private(set) var panelOnScreen = false
    /// The tab whose address the search panel is editing; nil when what it finds goes in a new one.
    @ObservationIgnored private weak var editedTab: WebTab?
    /// The search on the page the bar's + was tapped on.
    @ObservationIgnored private var searchToEdit: String?
    /// That page's tab: the search changed goes there, one typed over it goes in a new tab.
    @ObservationIgnored private weak var searchedTab: WebTab?
    var searchShown: Bool { panel == .search }
    var showsPageMenu: Bool { panel == .menu }
    /// Where the bar's + is with the bar up, in the window: the panel grows out of it.
    var plusFrame: CGRect? { bottomBar?.plusFrame }
    /// The bar's height, up.
    var barHeight: CGFloat?
    /// What draws and moves the panel.
    @ObservationIgnored weak var barPanel: BarPanelController?
    /// Searches from history, newest first, shown before anything is typed. Worked out after pages
    /// load rather than as the panel opens, so opening it does nothing that could stall its animation.
    private(set) var recentSearches: [String] = []
    /// The tab view is up, or on its way there.
    private(set) var showsTabs = false
    /// The page that was showing when the tab view opened. It stays behind it whatever is picked there, until
    /// the tab view closes: going from space to space mustn't load a page in each.
    private(set) var pageBehindTabs: WebTab?
    /// How often the tab view was asked for with no tabs to show: the tabs button shakes at each.
    private(set) var refusedTabs = 0
    /// The tab view's shelf is up, or on its way there. Set by the tab view.
    var showsShelf = false
    /// What draws and moves the tab view.
    @ObservationIgnored weak var tabSwitcher: TabSwitcherController?
    /// The bottom bar is all the way down, tucked away. Set by the bar as it gets there or leaves for
    /// it; everyone else calls `setBarCollapsed`.
    var barCollapsed = false
    /// What draws and moves the bottom bar.
    @ObservationIgnored weak var bottomBar: BottomBarController?

    /// The window is wide enough to be laid out like the Mac app (`WideRoot`): no bottom bar, panel or tab view.
    private(set) var isWide = false

    /// The wide layout's sidebar is put away, and one page is all there is.
    var pageFillsWindow: Bool { isWide && settings.tabLayout == .sidebar && !settings.showsSidebar && shownSplit == nil }

    /// Under the status bar when the page reaches up to it.
    var stripColour: UIColor {
        guard let tab = selectedTab else { return .systemBackground }
        return tab.awaitingFirstPaint ? color(of: settings.loadingBackdrop) : tab.pageColor ?? .systemBackground
    }

    /// Tabs shown in pairs (`TabSplit`). Some may be of tabs closed since: `split(of:)` knows.
    var splits: [TabSplit] = []
    /// The space whose sidebar the search panel was opened from: what it leads to opens there, not among a phone's own tabs.
    @ObservationIgnored private var searchSpace: UUID?
    /// What the search panel leads to goes beside the showing page.
    @ObservationIgnored var splitAsked = false
    /// A tab is being dragged about: the page's edges take it.
    var isDraggingTab = false

    let settings: AppSettings
    @ObservationIgnored private let sessionSaver = Debouncer(delay: 1, maximumWait: 5)
    @ObservationIgnored private var launched = false
    /// The last session is back: what's missing really is.
    @ObservationIgnored private(set) var isRestored = false
    @ObservationIgnored private let recentSearchesRefresher = Debouncer(delay: 1.5)

    init(settings: AppSettings = .shared, hasOwnTabs: Bool? = nil) {
        self.settings = settings
        self.hasOwnTabs = hasOwnTabs ?? (UIDevice.current.userInterfaceIdiom == .phone)
        let initial = SpacesFile.initial(profileID: settings.profileID)
        profiles = initial.profiles
        spaces = initial.spaces
        spaceID = initial.spaces[0].id
    }

    /// The showing space's tabs, those of its pinned tabs and favourites among them; or a phone's own.
    var tabs: [WebTab] { allTabs.filter { $0.spaceID == shownID } }

    /// The showing space, a phone's own tabs, or the private ones.
    var shownID: UUID { isIncognito ? Self.incognitoID : homeID }

    /// Where the tabs that aren't private are.
    private var homeID: UUID { hasOwnTabs ? Self.ownID : spaceID }

    /// What the sidebar shows: a space, even while a phone's own tabs are the cards.
    var sidebarID: UUID { isIncognito ? Self.incognitoID : spaceID }

    /// The tabs that can be the showing one as things are. On a phone those in the spaces too.
    private var reachableTabs: [WebTab] { hasOwnTabs && !isIncognito ? keptTabs : tabs }

    /// The ordinary ones: the cards in the tab view.
    var openTabs: [WebTab] { tabs.filter { $0.savedID == nil } }

    func openTabs(in space: UUID) -> [WebTab] { allTabs.filter { $0.spaceID == space && $0.savedID == nil } }

    var pinned: [SavedSite] { isIncognito ? [] : space.pinned }
    /// The pinned tabs as they're listed, in their folders.
    var pinnedItems: [PinnedItem] { isIncognito ? [] : space.items }
    var favourites: [SavedSite] { isIncognito ? [] : profile.favourites }

    /// What the search panel offers to go straight to: a phone's own pins, never the synced favourites; an iPad's favourites.
    var quickSites: [SavedSite] { isIncognito ? [] : hasOwnTabs ? ownPins : favourites }

    var space: Space { spaces.first { $0.id == spaceID } ?? spaces[0] }

    /// The showing space's.
    var profile: Profile { profiles.first { $0.id == space.profileID } ?? profiles[0] }

    var selectedTab: WebTab? {
        selectedID.flatMap { id in allTabs.first { $0.id == id } }
    }

    /// What's on screen under the bars and panels.
    var shownTab: WebTab? { showsTabs ? pageBehindTabs : selectedTab }

    func recordsHistory(of tab: WebTab) -> Bool { settings.saveHistory && !tab.isPrivate && !tab.isPreview }

    /// Behind the cards in the tab view.
    var backdrop: UIColor { settings.trueBlack ? .black : isIncognito ? UIColor(white: 0.075, alpha: 1) : hasOwnTabs ? PanelGlass.surround : space.backdrop }

    /// Whose history and bookmarks are searched and listed: the showing space's, or on a phone the showing page's.
    var shownProfileID: UUID { hasOwnTabs ? selectedTab.map(profileID(of:)) ?? settings.profileID : space.profileID }

    // MARK: Launch and saving

    /// Brings back the last session and opens the search sheet, keyboard up.
    func launch() {
        guard !launched, NSClassFromString("XCTestCase") == nil else { return }
        launched = true
        archivedTabs = TabArchive.load()
        Self.main = self
        let session = SessionFile.load()
        restore(from: session, spaces: SpacesFile.load())
        isRestored = true
        // The first launch since iPhones have tabs of their own. Saved right away: they're only moved out of the spaces once.
        let movedOut = hasOwnTabs && session != nil && session?.hasOwnTabs != true
        if movedOut { sessionFile.save() }
        archiveIdleTabs()
        ExtensionManager.shared.start(self)
        Sync.start()
        // Only now can the spaces show the other devices' tabs without mixing in this one's.
        if movedOut { Sync.setIncludesOpenTabs(true) }
        AutoFillCopy.updateAtLaunch()
        if settings.bangs { BangStore.shared.prepare() }
        // History loads on its own thread meanwhile (`HistoryStore`); the first search waits for it.
        _ = HistoryStore.shared
        // Tuff was here before there was a welcome screen.
        if !allTabs.isEmpty { settings.welcomed = true }
        if settings.welcomed { if !isWide || selectedTab == nil { openSearch() } } else { showsWelcome = true }
        Arrivals.receiver = { [weak self] in self?.receive($0) }
        if let arrival = Arrivals.take() { receive(arrival) }
        WidgetSites.update(self)
        historyChanged()
    }

    func restore(from session: SessionFile? = SessionFile.load(), spaces saved: SpacesFile? = nil) {
        if let saved = saved?.repaired(mainProfile: settings.profileID) {
            profiles = saved.profiles
            spaces = saved.spaces
            ownPins = saved.ownPins ?? []
        }
        spaceID = session?.space.flatMap { id in spaces.contains { $0.id == id } ? id : nil } ?? spaces[0].id
        guard let session else { return }
        // A phone's tabs from before it had its own were in the spaces. With the open tabs synced, they're other devices' too.
        let takesTabs = hasOwnTabs && session.hasOwnTabs != true && !Sync.choseToShareOpenTabs
        func space(of record: SessionFile.TabRecord) -> UUID {
            if hasOwnTabs, record.space == Self.ownID || (takesTabs && record.saved.flatMap(site) == nil) { return Self.ownID }
            // A tab from before there were spaces, or of one that's gone, goes in the first.
            return record.space.flatMap { id in spaces.contains { $0.id == id } ? id : nil } ?? spaces[0].id
        }
        allTabs = session.tabs.map { record in
            let tab = WebTab(restoring: record)
            tab.topColor = record.topColor.flatMap { PageColor.color(hex: $0) }
            tab.browser = self
            tab.spaceID = space(of: record)
            if tab.spaceID == Self.ownID {
                let profile = record.profile ?? spaces.first { $0.id == record.space }?.profileID
                tab.ownProfileID = profiles.contains { $0.id == profile } ? profile : nil
            }
            // Its pinned tab is gone: an ordinary tab.
            tab.savedID = record.saved.flatMap { id in site(id) == nil ? nil : id }
            if tab.savedID != nil { tab.savedLanding = record.landing }
            return tab
        }
        selections = session.selections ?? [:]
        splits = session.splits ?? []
        selectedID = session.selected.flatMap { id in reachableTabs.contains { $0.id == id } ? id : nil } ?? tabs.last?.id
        loadPictures()
    }

    /// For the tabs button, and the cards the tab view opens on.
    private func loadPictures() {
        for tab in tabs.sorted(by: { $0.lastActive > $1.lastActive }).prefix(4) { tab.loadPicture() }
    }

    /// While private tabs are showing, keep the ordinary tab we'll return to.
    var sessionSelectedID: UUID? {
        guard isIncognito else { return selectedID }
        return homeID == Self.incognitoID ? nil : selections[homeID]
    }

    var sessionFile: SessionFile {
        // Nothing of the private tabs, not even that there were any.
        var left = selections
        left[Self.incognitoID] = nil
        return SessionFile(tabs: keptTabs.map { .init(id: $0.id, url: $0.url, title: $0.title, lastActive: $0.lastActive,
                                              topColor: $0.topColor.map(PageColor.hex), space: $0.spaceID, saved: $0.savedID, landing: $0.savedLanding,
                                              profile: $0.ownProfileID) },
                    selected: sessionSelectedID, space: spaceID, selections: left,
                    splits: splits.filter { split in self.split(of: split.leading) == split && !allTabs.contains { $0.isPrivate && split.contains($0.id) } },
                    hasOwnTabs: hasOwnTabs ? true : nil)
    }

    /// The tabs that may go to disk.
    private var keptTabs: [WebTab] { allTabs.filter { !$0.isPrivate } }

    /// Something worth keeping changed (a tab, an address, a title): saved within a few seconds.
    func sessionChanged() {
        sessionSaver.schedule { [weak self] in self?.saveSession(withHistories: false) }
    }

    func saveSession(withHistories: Bool) {
        sessionSaver.cancel()
        sessionFile.save()
        if launched { Sync.sessionSaved(sidebarChanged: true) }
        guard withHistories else { return }
        // Keep Undo working before old files are swept or their IDs reused by sync.
        for index in closedTabs.indices {
            if case .file(let id) = closedTabs[index].history {
                closedTabs[index].history = SessionHistory.read(id).map(WebTab.History.memory)
            }
        }
        let kept = keptTabs
        for tab in kept where tab.isLoaded {
            if let state = tab.interactionState { try? SessionHistory.write(state, for: tab.id) }
        }
        // Navigating an unopened tab discards its old back / forward list.
        SessionHistory.sweep(keeping: Set(kept.compactMap { $0.isLoaded || $0.history != nil ? $0.id : nil }))
        TabPictures.sweep(keeping: Set(kept.map(\.id)))
    }

    var spacesFile: SpacesFile { SpacesFile(profiles: profiles, spaces: spaces, ownPins: hasOwnTabs ? ownPins : nil) }

    /// The spaces are the user's own work, unlike the open tabs: saved at once.
    private func saveSpaces() {
        guard launched else { return }
        spacesFile.save()
        WidgetSites.update(self)
        Sync.sessionSaved(sidebarChanged: true)
    }

    #if DEBUG
    /// Stands in for the launched browser in a test of sync.
    func showWelcome() { showsWelcome = true }
    func becomeMain() {
        Self.main = self
        isRestored = true
    }
    #endif

    func archiveChanged() {
        if launched { TabArchive.save(archivedTabs) }
    }

    /// The app is leaving the foreground: everything goes to disk.
    func saveEverything() {
        selectedTab?.lastActive = Date()
        saveSession(withHistories: true)
        SiteOptions.shared.save()
        HistoryStore.shared.saveNow()
        BookmarkStore.shared.saveNow()
        // Another space may be showing by now, or its icons have come.
        WidgetSites.update(self)
    }

    /// The app is being left, maybe for good: the showing page's picture is taken as it is now. iOS is asked
    /// for the moment that needs.
    func pictureShowingPage() {
        guard let tab = selectedTab, tab.isLoaded else { return }
        var work = UIBackgroundTaskIdentifier.invalid
        let end = { @MainActor in
            guard work != .invalid else { return }
            UIApplication.shared.endBackgroundTask(work)
            work = .invalid
        }
        work = UIApplication.shared.beginBackgroundTask { MainActor.assumeIsolated { end() } }
        tab.takeSnapshot(leaving: true, completion: end)
    }

    // MARK: Tabs

    @discardableResult
    func newTab(url: URL?, in space: UUID? = nil, select: Bool = true) -> WebTab {
        let tab = WebTab(url: url)
        insert(tab, in: space, select: select)
        return tab
    }

    /// A tab for a page that asked for a new window (`createWebViewWith`), right after its opener.
    func openPopup(configuration: WKWebViewConfiguration, from opener: WebTab) -> WebTab {
        let tab = WebTab(popupConfiguration: configuration)
        insert(tab, after: opener, select: true)
        return tab
    }

    /// A page to look at before it's opened (a link's menu).
    func preview(of url: URL, from tab: WebTab) -> WebTab {
        let preview = WebTab(url: url)
        preview.isPreview = true
        preview.browser = self
        preview.spaceID = tab.spaceID
        return preview
    }

    /// The page looked at becomes a tab, and the one on screen.
    func keep(_ preview: WebTab, from opener: WebTab) {
        preview.isPreview = false
        insert(preview, after: opener, select: false)
        if let url = preview.url, recordsHistory(of: preview) {
            HistoryStore.shared.record(url: url, title: preview.title, profileID: profileID(of: preview))
        }
        showPage(preview)
    }

    @discardableResult
    func openLink(_ url: URL, from opener: WebTab) -> WebTab {
        let tab = WebTab(url: url)
        insert(tab, after: opener, select: false)
        return tab
    }

    enum ExtensionPlace { case ordinary, incognito }

    /// A tab for an extension, which says itself whether it's to show. `index` counts the ordinary tabs, or the private ones.
    func open(_ url: URL?, forExtensionIn place: ExtensionPlace, after opener: WebTab? = nil, at index: Int? = nil) -> WebTab {
        let tab = WebTab(url: url ?? URL(string: "about:blank"))
        insert(tab, after: opener, in: place == .incognito ? Self.incognitoID : homeID, select: false)
        let others = allTabs.filter { $0.isPrivate == tab.isPrivate && $0 !== tab }
        if let index, others.indices.contains(index) { moveTab(tab.id, before: others[index].id) }
        return tab
    }

    /// Takes in a tab, in the showing space, without going to it.
    func adopt(_ tab: WebTab) { insert(tab, select: false) }

    private func insert(_ tab: WebTab, after opener: WebTab? = nil, in space: UUID? = nil, select: Bool) {
        tab.browser = self
        tab.spaceID = space ?? opener?.spaceID ?? shownID
        // What a page in a space opens on a phone is the phone's own, signed in as that page is.
        if hasOwnTabs, let opener, !opener.isPrivate {
            tab.spaceID = Self.ownID
            tab.ownProfileID = profileID(of: opener)
        }
        if let opener, let index = allTabs.firstIndex(where: { $0.id == opener.id }) {
            allTabs.insert(tab, at: index + 1)
        } else {
            allTabs.append(tab)
        }
        if select { self.select(tab) }
        tabSwitcher?.tabsChanged()
        sessionChanged()
    }

    func select(_ tab: WebTab) {
        guard allTabs.contains(where: { $0.id == tab.id }) else { return }
        // The page being left, as it was left. From the tab view, that has just been done.
        if selectedID != tab.id, !showsTabs, !isShowing(tab) { selectedTab?.takeSnapshot(leaving: true) }
        // Viewed until now, however long ago it was picked.
        if selectedID != tab.id { selectedTab?.lastActive = Date() }
        showSpace(tab.spaceID)
        let profile = shownProfileID
        selectedID = tab.id
        if hasOwnTabs, shownProfileID != profile { historyChanged() }
        tab.lastActive = Date()
        if isWide { partner(of: tab)?.lastActive = Date() }
        tab.sampleTopColor()
        setBarCollapsed(false)
        sessionChanged()
    }

    /// The tab before (-1) or after (+1) the showing one, as a swipe along the bar asks. A pinned tab or
    /// favourite counts as being after all the others.
    func selectAdjacent(_ offset: Int) {
        let tabs = openTabs
        guard let current = selectedID else { return }
        let index = tabs.firstIndex { $0.id == current } ?? tabs.count
        let next = index + offset
        guard tabs.indices.contains(next) else { return }
        select(tabs[next])
    }

    /// The showing space's tabs (or a phone's own) as they're listed: open favourites and pinned tabs, then the others.
    var orderedTabs: [WebTab] { (hasOwnTabs ? isIncognito ? [] : ownPins : favourites + pinned).compactMap(openTab(of:)) + openTabs }

    /// The tab before (-1) or after (+1) the showing one in that list, going round at its ends.
    func selectNext(_ offset: Int) {
        let tabs = orderedTabs
        guard !tabs.isEmpty else { return }
        let index = tabs.firstIndex { $0.id == selectedID } ?? 0
        showPage(tabs[(index + offset + tabs.count) % tabs.count])
    }

    /// Opens the same page in another tab, back / forward list and all.
    @discardableResult
    func duplicate(_ tab: WebTab, showing: Bool = true) -> WebTab {
        let copy = WebTab(url: tab.url, title: tab.title, restoring: tab.interactionState)
        copy.topColor = tab.topColor
        insert(copy, after: tab, select: false)
        if showing { showPage(copy) }
        return copy
    }

    func close(_ tab: WebTab) {
        guard let index = allTabs.firstIndex(where: { $0.id == tab.id }) else { return }
        remember([tab])
        if let view = tab.loadedWebView {
            view.stopLoading()
            tab.stopStayingBehind(view)
        }
        let beside = isWide ? partner(of: tab)?.id : nil
        allTabs.remove(at: index)
        splits.removeAll { $0.contains(tab.id) }
        if pageBehindTabs === tab { pageBehindTabs = nil }
        TabPictures.remove(tab.id)
        if selectedID == tab.id {
            // The one beside it, or the most recently used of the rest, as Safari does.
            selectedID = beside ?? tabs.max { $0.lastActive < $1.lastActive }?.id
        }
        forgetPrivateSession()
        tabSwitcher?.tabsChanged()
        sessionChanged()
    }

    /// Closes the space's other tabs, but not those of pinned tabs and favourites.
    func closeOthers(than tab: WebTab) {
        let others = openTabs(in: tab.spaceID).filter { $0.id != tab.id }
        // From the sidebar behind the cards, the page that showed stays.
        if !showsTabs { select(tab) }
        others.forEach(close)
    }

    /// Closes the ordinary tabs of the sidebar's space but the showing one, and offers them back.
    func clearTabs() {
        let others = openTabs(in: sidebarID).filter { $0.id != selectedID }, count = others.filter { !$0.isPrivate && $0.url != nil }.count
        others.forEach(close)
        guard count > 0 else { return }
        tell("xmark.square", count == 1 ? "Closed 1 tab. Tap to undo" : "Closed \(count) tabs. Tap to undo") { [weak self] in
            guard let self else { return }
            notice = nil
            for _ in 0..<min(count, closedTabs.count) { takeBackClosedTab() }
        }
    }

    /// Puts a tab before another in its space, or last.
    func moveTab(_ id: UUID, before other: UUID?) {
        guard id != other, let from = allTabs.firstIndex(where: { $0.id == id }) else { return }
        let tab = allTabs.remove(at: from)
        allTabs.insert(tab, at: allTabs.firstIndex { $0.id == other } ?? allTabs.count)
        sessionChanged()
    }

    /// Closes the showing space's tabs, or a phone's own.
    func closeAll() {
        for tab in tabs {
            TabPictures.remove(tab.id)
            if let view = tab.loadedWebView { tab.stopStayingBehind(view) }
        }
        remember(tabs)
        let shownID = shownID
        if pageBehindTabs?.spaceID == shownID { pageBehindTabs = nil }
        allTabs.removeAll { $0.spaceID == shownID }
        // On a phone it may be a page of a space's.
        if selectedTab == nil { selectedID = nil }
        forgetPrivateSession()
        tabSwitcher?.tabsChanged()
        sessionChanged()
    }

    /// A tab that was closed: what brings it back as it was.
    struct ClosedTab {
        var url: URL
        var title: String
        var history: WebTab.History?
        var spaceID: UUID
        var savedID: UUID?
        var ownProfileID: UUID?
        /// For extensions that list them (`ExtensionSessions`).
        let id = UUID()
        let closedAt = Date()
    }

    /// Keeps what's needed to open tabs again. Nothing of a private one.
    private func remember(_ tabs: [WebTab]) {
        for tab in tabs where !tab.isPrivate {
            guard let url = tab.url else { continue }
            closedTabs.append(ClosedTab(url: url, title: tab.title, history: tab.history, spaceID: tab.spaceID, savedID: tab.savedID, ownProfileID: tab.ownProfileID))
        }
        closedTabs = closedTabs.suffix(25)
        ExtensionSessions.changed()
    }

    func forgetClosedTab(_ id: UUID) {
        closedTabs.removeAll { $0.id == id }
        ExtensionSessions.changed()
    }

    /// Opens the tab closed last, back / forward list and all, in the space it was in.
    func reopenClosedTab(_ id: UUID? = nil) {
        if let id, let index = closedTabs.firstIndex(where: { $0.id == id }) { closedTabs.append(closedTabs.remove(at: index)) }
        guard let tab = takeBackClosedTab() else { return }
        if isIncognito { setIncognito(false) }
        if spaces.contains(where: { $0.id == tab.spaceID }) { switchSpace(to: tab.spaceID) }
        showPage(tab)
    }

    /// Opens it, without going to it.
    @discardableResult
    private func takeBackClosedTab() -> WebTab? {
        guard let closed = closedTabs.popLast() else { return nil }
        ExtensionSessions.changed()
        let tab = WebTab(url: closed.url, title: closed.title, restoring: closed.history?.data)
        // Unless its pinned tab has gone, or has been opened again.
        if let id = closed.savedID, place(of: id) != nil, !allTabs.contains(where: { $0.savedID == id }) { tab.savedID = id }
        takeBack(tab, space: closed.spaceID, profile: closed.ownProfileID)
        return tab
    }

    /// Takes in a tab that was closed or archived, in the space it was in. If that's gone, or it was a phone's own, it goes
    /// among the ordinary ones.
    func takeBack(_ tab: WebTab, space: UUID, profile: UUID?) {
        let known = spaces.contains { $0.id == space }
        if !known, hasOwnTabs { tab.ownProfileID = profiles.contains { $0.id == profile } ? profile : nil }
        insert(tab, in: known ? space : homeID, select: false)
    }

    /// There's no tab after the showing one.
    var isOnLastTab: Bool {
        let tabs = openTabs
        return !tabs.contains { $0.id == selectedID } || tabs.last?.id == selectedID
    }

    /// The tabs the tabs button shows, which become cards: the last two used besides the showing one, the
    /// latest first.
    var recentTabs: [WebTab] {
        Array(openTabs.filter { $0.id != selectedID }.sorted { $0.lastActive > $1.lastActive }.prefix(2))
    }

    /// Opens a page another device sent, among the ordinary tabs, without going to it.
    func takeIn(_ url: URL) { newTab(url: url, in: homeID, select: false) }

    /// Shows a line at the top of the screen for a moment.
    func tell(_ symbol: String, _ text: String, action: (@MainActor () -> Void)? = nil) {
        let notice = Notice(symbol: symbol, text: text, action: action)
        self.notice = notice
        Task {
            try? await Task.sleep(for: .seconds(2.6))
            if self.notice?.id == notice.id { self.notice = nil }
        }
    }

    func openSettings(to pages: SettingsPage...) {
        settingsPath = pages
        showsSettings = true
    }

    func finishWelcome(searching: Bool) {
        settings.welcomed = true
        showsWelcome = false
        if searching { openSearch() }
    }

    // MARK: Bookmarks

    func bookmark(of tab: WebTab) -> Bookmark? {
        tab.url.flatMap { BookmarkStore.shared.bookmark(for: $0, profile: shownProfileID) }
    }

    func addBookmark(of tab: WebTab) {
        guard let url = tab.url, bookmark(of: tab) == nil else { return }
        BookmarkStore.shared.add(url: url, title: tab.displayTitle, profile: shownProfileID)
        tell("bookmark.fill", "Bookmarked")
    }

    /// Opens the bookmark's own page.
    func editBookmark(of tab: WebTab) {
        guard let bookmark = bookmark(of: tab) else { return }
        openSettings(to: .bookmarks(BookmarkStore.shared.location(of: bookmark.id, profile: shownProfileID)?.folder), .bookmark(bookmark.id))
    }

    // MARK: Pinned tabs and favourites

    private func site(_ id: UUID) -> SavedSite? {
        ownPins.first { $0.id == id } ?? spaces.lazy.flatMap(\.pinned).first { $0.id == id } ?? profiles.lazy.flatMap(\.favourites).first { $0.id == id }
    }

    func place(of id: UUID?) -> SavedPlace? {
        guard let id else { return nil }
        if ownPins.contains(where: { $0.id == id }) { return .own }
        if spaces.contains(where: { $0.pinned.contains { $0.id == id } }) { return .pinned }
        return profiles.contains { $0.favourites.contains { $0.id == id } } ? .favourites : nil
    }

    /// Where pinning a tab puts it: a phone's own stay on it.
    func pinPlace(of tab: WebTab) -> SavedPlace { tab.spaceID == Self.ownID ? .own : .pinned }

    func isPinned(_ tab: WebTab) -> Bool { place(of: tab.savedID).map { $0 != .favourites } ?? false }

    /// The open tab of a pinned tab or favourite, in the sidebar's space, or of a phone's own.
    func openTab(of site: SavedSite) -> WebTab? { openTab(of: site, in: home(of: site)) }

    private func home(of site: SavedSite) -> UUID { place(of: site.id) == .own ? Self.ownID : sidebarID }

    /// The same in any space.
    func openTab(of site: SavedSite, in space: UUID) -> WebTab? { allTabs.first { $0.savedID == site.id && $0.spaceID == space } }

    /// The tab a space is on, or was left on.
    func selectedID(in space: UUID) -> UUID? {
        // A phone's spaces aren't left on anything: its own tabs are what's gone back to.
        if hasOwnTabs, space != Self.incognitoID { return selectedTab?.spaceID == space ? selectedID : nil }
        return space == shownID ? selectedID : selections[space]
    }

    /// The pinned tab or favourite that tab is the open one of.
    func selectedSite(in space: UUID) -> UUID? {
        selectedID(in: space).flatMap { id in allTabs.first { $0.id == id }?.savedID }
    }

    /// The pinned tab or favourite a tab is the open one of.
    func site(of tab: WebTab) -> SavedSite? { tab.savedID.flatMap(site) }

    /// Whether a pinned tab's page isn't the one it was pinned on any more.
    func hasLeft(_ site: SavedSite, in tab: WebTab) -> Bool {
        guard let url = tab.url, !tab.openingSaved else { return false }
        return !url.isSamePage(as: site.url) && tab.savedLanding?.isSamePage(as: url) != true
    }

    /// Takes it back to that page.
    func goBack(to site: SavedSite, in tab: WebTab) {
        tab.load(site.url)
        showPage(tab)
    }

    /// The site's open tab, or a new one on its page. Not shown yet.
    func tab(for site: SavedSite) -> WebTab {
        if let tab = openTab(of: site) { return tab }
        let tab = WebTab(url: site.url, title: site.title)
        tab.savedID = site.id
        tab.openingSaved = true
        tab.ownProfileID = profiles.contains { $0.id == site.profileID } ? site.profileID : nil
        insert(tab, in: home(of: site), select: false)
        return tab
    }

    /// Goes to a pinned tab or favourite from the tab view's shelf.
    func showFromShelf(_ site: SavedSite) { showPage(tab(for: site)) }

    /// Goes to one from the search panel, and closes that.
    func show(_ site: SavedSite) { switchTo(tab(for: site)) }

    /// Keeps the tab's page in `place`. The tab becomes that pinned tab's or favourite's.
    func save(_ tab: WebTab, in place: SavedPlace, before other: UUID? = nil) {
        if let id = tab.savedID, self.place(of: id) != nil {
            moveSaved(id, to: place, before: other)
            return
        }
        guard let url = tab.url else { return }
        // As the tab was, so that to other devices it's the same tab, moved.
        var site = SavedSite(id: self.place(of: tab.id) == nil ? tab.id : UUID(), url: url, title: tab.title)
        if place == .own { site.profileID = profileID(of: tab) }
        insert(site, in: place, before: other)
        // It's where its pin is: on a phone, in a space or among its own.
        let home = place == .own ? Self.ownID : spaceID
        if hasOwnTabs, tab.spaceID != home { put(tab, in: home) }
        tab.savedID = site.id
        savedChanged()
    }

    /// Takes a page out of the pinned tabs or favourites. If it's open, its tab stays, as an ordinary one.
    func unsave(_ id: UUID) {
        removeSaved(id)
        unlink(id)
        savedChanged()
    }

    /// Puts a pinned tab or favourite in `place`, before another or at the end.
    func moveSaved(_ id: UUID, to place: SavedPlace, before other: UUID? = nil) {
        guard id != other, let site = site(id) else { return }
        removeSaved(id)
        insert(site, in: place, before: other)
        savedChanged()
    }

    @discardableResult
    private func removeSaved(_ id: UUID) -> PinnedItem? {
        if let index = ownPins.firstIndex(where: { $0.id == id }) { return .site(ownPins.remove(at: index)) }
        for index in spaces.indices { if let item = spaces[index].items.take(id) { return item } }
        for index in profiles.indices {
            if let at = profiles[index].favourites.firstIndex(where: { $0.id == id }) { return .site(profiles[index].favourites.remove(at: at)) }
        }
        return nil
    }

    func rename(_ site: SavedSite, to name: String) {
        let name = name.trimmed.isEmpty || name.trimmed == site.title ? nil : name.trimmed
        if let index = ownPins.firstIndex(where: { $0.id == site.id }) { ownPins[index].name = name }
        for index in spaces.indices {
            spaces[index].items.update(site.id) { item in
                guard case .site(var site) = item else { return }
                site.name = name
                item = .site(site)
            }
        }
        for index in profiles.indices {
            if let at = profiles[index].favourites.firstIndex(where: { $0.id == site.id }) { profiles[index].favourites[at].name = name }
        }
        savedChanged()
    }

    // MARK: Folders of pinned tabs

    /// Makes a folder where a pinned tab is, with it inside, open.
    @discardableResult
    func makeFolder(named name: String, around id: UUID) -> UUID? {
        guard let index = spaces.firstIndex(where: { $0.id == spaceID }), spaces[index].pinned.contains(where: { $0.id == id }) else { return nil }
        let folder = SavedFolder(name: name.trimmed.isEmpty ? "Folder" : name.trimmed, isOpen: true)
        _ = spaces[index].items.insert(.folder(folder), before: id)
        move(id, intoFolder: folder.id)
        return folder.id
    }

    /// Puts a pinned tab, a favourite or a folder in a folder of the showing space, at the end.
    func move(_ id: UUID, intoFolder folder: UUID) {
        guard id != folder, let index = spaces.firstIndex(where: { $0.id == spaceID }),
              spaces[index].items.folders.contains(where: { $0.id == folder }),
              // Not in itself, nor in one it holds.
              !spaces[index].items.folders.contains(where: { $0.id == id && $0.items.folders.contains { $0.id == folder } }),
              let item = removeSaved(id) else { return }
        spaces[index].items.updateFolder(folder) { $0.items.append(item) }
        savedChanged()
    }

    /// Puts a folder before another line of the showing space's pinned list, or at its end.
    func moveFolder(_ id: UUID, before other: UUID?) {
        guard id != other, let index = spaces.firstIndex(where: { $0.id == spaceID }),
              let folder = spaces[index].items.folders.first(where: { $0.id == id }),
              other.map({ other in !folder.items.sites.contains { $0.id == other } && !folder.items.folders.contains { $0.id == other } }) ?? true,
              let item = spaces[index].items.take(id) else { return }
        if other.map({ spaces[index].items.insert(item, before: $0) }) != true { spaces[index].items.append(item) }
        savedChanged()
    }

    /// Makes an empty folder at the end of the showing space's pinned list, or in another folder, which opens.
    @discardableResult
    func newFolder(named name: String, in parent: UUID? = nil) -> UUID? {
        let folder = SavedFolder(name: name.trimmed.isEmpty ? "Folder" : name.trimmed, isOpen: true)
        if let parent {
            guard let index = index(ofSpaceWith: parent) else { return nil }
            spaces[index].items.updateFolder(parent) {
                $0.items.append(.folder(folder))
                $0.isOpen = true
            }
        } else {
            guard let index = spaces.firstIndex(where: { $0.id == spaceID }) else { return nil }
            spaces[index].items.append(.folder(folder))
        }
        savedChanged()
        return folder.id
    }

    private func index(ofSpaceWith item: UUID) -> Int? {
        spaces.firstIndex { $0.items.contains { $0.id == item } || $0.items.folder(around: item) != nil }
    }

    /// The space whose pinned list an item is in.
    func space(with item: UUID) -> Space? { index(ofSpaceWith: item).map { spaces[$0] } }

    /// Moves a pinned tab or a folder one place up (-1) or down (+1) the list it's in.
    func shift(_ id: UUID, by offset: Int) {
        guard let index = index(ofSpaceWith: id) else { return }
        spaces[index].items.updateList(around: id) { list, at in
            if list.indices.contains(at + offset) { list.swapAt(at, at + offset) }
        }
        savedChanged()
    }

    /// Takes a pinned tab or a folder out of the folder it's in, to just after that.
    func takeOutOfFolder(_ id: UUID) {
        guard let index = index(ofSpaceWith: id), let folder = spaces[index].items.folder(around: id),
              let item = spaces[index].items.take(id) else { return }
        spaces[index].items.updateList(around: folder.id) { list, at in list.insert(item, at: at + 1) }
        savedChanged()
    }

    /// Puts a pinned tab or a folder at the end of another space's pinned list. Open tabs in it go along.
    func moveItem(_ id: UUID, toSpace other: UUID) {
        guard let from = index(ofSpaceWith: id), let to = spaces.firstIndex(where: { $0.id == other }), from != to,
              let item = spaces[from].items.take(id) else { return }
        spaces[to].items.append(item)
        let moved = Set([item].sites.map(\.id)), newProfile = spaces[from].profileID != spaces[to].profileID
        for tab in allTabs where tab.savedID.map(moved.contains) == true && tab.spaceID == spaces[from].id {
            if newProfile { tab.unload() }
            tab.spaceID = other
        }
        // The showing page may have been one of them.
        if let selectedID, !reachableTabs.contains(where: { $0.id == selectedID }) {
            self.selectedID = tabs.max { $0.lastActive < $1.lastActive }?.id
        }
        savedChanged()
    }

    func updateFolder(_ id: UUID, _ change: (inout SavedFolder) -> Void) {
        for index in spaces.indices { spaces[index].items.updateFolder(id, change) }
        savedChanged()
    }

    /// Takes a folder away. What's in it stays pinned, where the folder was, or goes too.
    func deleteFolder(_ id: UUID, keepingTabs: Bool) {
        guard let index = spaces.firstIndex(where: { $0.items.folders.contains { $0.id == id } }),
              let folder = spaces[index].items.folders.first(where: { $0.id == id }) else { return }
        if keepingTabs { for item in folder.items { _ = spaces[index].items.insert(item, before: id) } }
        _ = spaces[index].items.take(id)
        if !keepingTabs { folder.items.sites.forEach { unlink($0.id) } }
        savedChanged()
    }

    private func insert(_ site: SavedSite, in place: SavedPlace, before other: UUID?) {
        switch place {
        case .pinned:
            guard let index = spaces.firstIndex(where: { $0.id == spaceID }) else { return }
            if other.map({ spaces[index].items.insert(.site(site), before: $0) }) != true { spaces[index].items.append(.site(site)) }
        case .favourites:
            guard let index = profiles.firstIndex(where: { $0.id == space.profileID }) else { return }
            let list = profiles[index].favourites
            profiles[index].favourites.insert(site, at: list.firstIndex { $0.id == other } ?? list.count)
        case .own:
            ownPins.insert(site, at: ownPins.firstIndex { $0.id == other } ?? ownPins.count)
        }
    }

    private func savedChanged() {
        saveSpaces()
        sessionChanged()
        tabSwitcher?.tabsChanged()
    }

    // MARK: Spaces

    /// Leaves the showing space on its tab, and goes to `id` as that was left. On a phone a space only shows in the sidebar.
    private func showSpace(_ space: UUID) {
        var id = space
        if hasOwnTabs, spaces.contains(where: { $0.id == space }) {
            spaceID = space
            id = Self.ownID
        }
        guard id != shownID, id == Self.incognitoID || id == homeID || spaces.contains(where: { $0.id == id }) else { return }
        selections[shownID] = selectedID
        selectedTab?.lastActive = Date()
        isIncognito = id == Self.incognitoID
        if !isIncognito, !hasOwnTabs { spaceID = id }
        selectedID = selections[id].flatMap { id in reachableTabs.contains { $0.id == id } ? id : nil }
            ?? tabs.max { $0.lastActive < $1.lastActive }?.id
        loadPictures()
        historyChanged()
        sessionChanged()
    }

    func switchSpace(to id: UUID) {
        if isIncognito { return leaveIncognito(for: id) }
        if hasOwnTabs {
            guard id != spaceID, spaces.contains(where: { $0.id == id }) else { return }
            showSpace(id)
            sessionChanged()
            tabSwitcher?.spaceEdited()
            return
        }
        guard let from = spaces.firstIndex(where: { $0.id == spaceID }), let to = spaces.firstIndex(where: { $0.id == id }),
              from != to else { return }
        if !showsTabs { selectedTab?.takeSnapshot(leaving: true) }
        showSpace(id)
        tabSwitcher?.spaceChanged(forward: to > from)
    }

    /// The space before (-1) or after (+1) the showing one. False if there's none that way.
    @discardableResult
    func switchSpace(by offset: Int) -> Bool {
        if hasOwnTabs { return stepAlongSpaces(by: offset) }
        if isIncognito {
            // They're past the last space.
            if offset < 0 { leaveIncognito(for: spaceID) }
            return offset < 0
        }
        guard let index = spaces.firstIndex(where: { $0.id == spaceID }), spaces.indices.contains(index + offset) else { return false }
        switchSpace(to: spaces[index + offset].id)
        return true
    }

    /// The same in a phone's tab view, whose row starts with its own tabs: from those to the first space's sidebar, and on.
    private func stepAlongSpaces(by offset: Int) -> Bool {
        guard showsTabs else { return false }
        let now = isIncognito ? spaces.count : showsShelf ? spaces.firstIndex { $0.id == spaceID } ?? 0 : -1
        let next = now + offset
        guard next >= -1, next < spaces.count else { return false }
        if next < 0 { showOwnTabs() } else { showSidebar(of: spaces[next].id) }
        return true
    }

    /// A phone's tab view: back to its own cards.
    func showOwnTabs() {
        setIncognito(false)
        tabSwitcher?.setShelf(up: false)
    }

    /// A phone's tab view: a space, in the sidebar.
    func showSidebar(of space: UUID) {
        switchSpace(to: space)
        tabSwitcher?.setShelf(up: true)
    }

    /// Switches the whole app to the private tabs, or back to the space it was on. The private tabs stay open
    /// meanwhile, until they're closed or the app is.
    func setIncognito(_ on: Bool) {
        guard on != isIncognito else { return }
        guard on else { return leaveIncognito(for: spaceID) }
        if !showsTabs { selectedTab?.takeSnapshot(leaving: true) }
        editedTab = nil
        searchToEdit = nil
        showSpace(Self.incognitoID)
        tabSwitcher?.spaceChanged(forward: true)
    }

    private func leaveIncognito(for id: UUID) {
        if !showsTabs { selectedTab?.takeSnapshot(leaving: true) }
        editedTab = nil
        searchToEdit = nil
        showSpace(id)
        tabSwitcher?.spaceChanged(forward: false)
    }

    /// With the last private tab gone, so is all it left behind.
    private func forgetPrivateSession() {
        guard !allTabs.contains(where: \.isPrivate) else { return }
        privateStore = nil
        privateOptions = SiteOptions(copying: .shared)
        selections[Self.incognitoID] = nil
        Favicons.incognito.forget()
    }

    /// Opens the editor on a new space, with an icon and a tint no other has.
    func startSpace() {
        let icon = SpaceLook.icons.first { icon in !spaces.contains { $0.icon == icon } } ?? "sparkles"
        let color = SpaceLook.palette.first { color in !spaces.contains { $0.colorHex == color } }
            ?? SpaceLook.palette[spaces.count % SpaceLook.palette.count]
        editedSpace = SpaceDraft(space: Space(name: "", icon: icon, colorHex: color, profileID: space.profileID), isNew: true)
    }

    /// Keeps what the editor was closed with. A new space goes after the showing one, and shows.
    func save(_ draft: SpaceDraft) {
        var space = draft.space
        space.name = space.name.trimmed.isEmpty ? "Space" : space.name.trimmed
        if let name = draft.newProfile?.trimmed, !name.isEmpty {
            let profile = Profile(name: name)
            profiles.append(profile)
            space.profileID = profile.id
        }
        if let index = spaces.firstIndex(where: { $0.id == space.id }) {
            // Not the editor's to change: something may have been pinned since it opened.
            space.items = spaces[index].items
            let moved = spaces[index].profileID != space.profileID
            spaces[index] = space
            // Its open pages are signed in as the old profile: they load again as the new one.
            // The old profile's favourites aren't here any more.
            if moved {
                for tab in allTabs where tab.spaceID == space.id {
                    tab.unload()
                    if place(of: tab.savedID) == .favourites { tab.savedID = nil }
                }
            }
            tabSwitcher?.spaceEdited()
        } else {
            let index = (spaces.firstIndex { $0.id == spaceID } ?? spaces.count - 1) + 1
            spaces.insert(space, at: index)
            if hasOwnTabs, showsTabs { showSidebar(of: space.id) } else { switchSpace(to: space.id) }
        }
        saveSpaces()
    }

    /// Moves a space one place along the row of them.
    func moveSpace(_ id: UUID, by offset: Int) {
        guard let index = spaces.firstIndex(where: { $0.id == id }), spaces.indices.contains(index + offset) else { return }
        spaces.swapAt(index, index + offset)
        saveSpaces()
    }

    /// Puts a space where another is in the row, and that one along.
    func moveSpace(_ id: UUID, to other: UUID) {
        guard let from = spaces.firstIndex(where: { $0.id == id }), let to = spaces.firstIndex(where: { $0.id == other }), from != to else { return }
        spaces.insert(spaces.remove(at: from), at: to)
        saveSpaces()
    }

    /// Asks, then deletes a space and closes its tabs. Its profile stays, for other spaces.
    func askToDeleteSpace(_ id: UUID) async {
        guard spaces.count > 1, let space = spaces.first(where: { $0.id == id }) else { return }
        let count = allTabs.filter { $0.spaceID == id }.count
        let pins = space.pinned.count
        let parts = [count == 1 ? "1 open tab" : count > 1 ? "\(count) open tabs" : nil,
                     pins == 1 ? "1 pinned tab" : pins > 1 ? "\(pins) pinned tabs" : nil].compactMap { $0 }
        let contents = parts.isEmpty ? "It has no tabs." : "Its " + parts.joined(separator: " and ") + " will be gone."
        guard await PromptPresenter.present(Prompt(symbol: "trash.fill", title: "Delete “\(space.name)”?",
                                                   message: contents + " This can’t be undone.", confirmTitle: "Delete", destructive: true))
        else { return }
        deleteSpace(id)
    }

    func deleteSpace(_ id: UUID) {
        guard spaces.count > 1, let index = spaces.firstIndex(where: { $0.id == id }) else { return }
        if id == spaceID { switchSpace(to: spaces[index == 0 ? 1 : index - 1].id) }
        for tab in allTabs where tab.spaceID == id { TabPictures.remove(tab.id) }
        if pageBehindTabs?.spaceID == id { pageBehindTabs = nil }
        allTabs.removeAll { $0.spaceID == id }
        for site in spaces[index].pinned { unlink(site.id) }
        spaces.removeAll { $0.id == id }
        selections[id] = nil
        // On a phone the page showing may have been in it, whichever the sidebar was on.
        if selectedID != nil, selectedTab == nil { selectedID = tabs.max { $0.lastActive < $1.lastActive }?.id }
        saveSpaces()
        sessionChanged()
    }

    /// Its pinned tab or favourite is gone: any tab left of it is an ordinary one.
    private func unlink(_ id: UUID) {
        for tab in allTabs where tab.savedID == id { tab.savedID = nil }
    }

    /// Changes the space a tab is in. On another profile, its page loads again signed in as that one.
    private func put(_ tab: WebTab, in space: UUID) {
        let profile = profileID(of: tab)
        tab.ownProfileID = space == Self.ownID ? profile : nil
        tab.spaceID = space
        if profileID(of: tab) != profile { tab.unload() }
    }

    /// Puts a tab in another space, where it stays the showing tab.
    func move(_ tab: WebTab, to id: UUID) {
        // To a phone's own tabs, or from them.
        if hasOwnTabs, tab.savedID == nil, !tab.isPrivate, tab.spaceID != id {
            put(tab, in: id)
            if id != Self.ownID { spaceID = id }
            tabSwitcher?.tabsChanged()
            return sessionChanged()
        }
        guard let from = spaces.first(where: { $0.id == tab.spaceID }), let to = spaces.first(where: { $0.id == id }), from.id != to.id
        else { return }
        if from.profileID != to.profileID { tab.unload() }
        let selected = selectedID == tab.id
        // A pinned tab goes along; a favourite stays where it is, and its page goes as an ordinary tab.
        if let saved = tab.savedID, let index = spaces.firstIndex(where: { $0.id == from.id }),
           let other = spaces.firstIndex(where: { $0.id == id }), let pin = spaces[index].items.take(saved) {
            spaces[other].items.append(pin)
            saveSpaces()
        } else {
            tab.savedID = nil
        }
        tab.spaceID = id
        if selected {
            // The space it leaves goes back to the tab used before it.
            selectedID = tabs.max { $0.lastActive < $1.lastActive }?.id
            select(tab)
        }
        sessionChanged()
    }

    /// What sync made of the spaces and profiles, and of the open tabs of each space (nil leaves those alone).
    func replace(profiles: [Profile], spaces: [Space], tabs planned: [UUID: [WebTab]]?) {
        let old = Dictionary(self.spaces.map { ($0.id, $0) }) { first, _ in first }
        let showing = selectedID
        self.profiles = profiles
        self.spaces = spaces
        var closed: [WebTab] = []
        var kept: [WebTab] = []
        // Pinned on another device: the open tab here is that pinned tab's.
        for tab in allTabs where !tab.isPrivate && tab.savedID == nil && self.place(of: tab.id) != nil { tab.savedID = tab.id }
        let plannedIDs = planned.map { Set($0.values.joined().map(\.id)) }
        for tab in allTabs {
            if let plannedIDs, plannedIDs.contains(tab.id) { continue }
            if tab.isPrivate || tab.spaceID == Self.ownID { kept.append(tab); continue }
            let isSaved = tab.savedID.map { self.place(of: $0) != nil } ?? false
            // A pinned tab that's gone takes its page along, unless that's the one on screen.
            if tab.savedID != nil, !isSaved {
                if tab.id == showing, planned == nil { tab.savedID = nil } else { closed.append(tab); continue }
            }
            let hasSpace = spaces.contains { $0.id == tab.spaceID }
            if !hasSpace || (planned != nil && !isSaved && ["http", "https"].contains(tab.url?.scheme ?? "")) { closed.append(tab) } else { kept.append(tab) }
        }
        for (space, tabs) in planned ?? [:] {
            for tab in tabs {
                tab.browser = self
                tab.spaceID = space
                // It was the pinned tab or favourite of this ID.
                tab.savedID = tab.savedID.flatMap { self.place(of: $0) == nil ? nil : $0 }
            }
        }
        allTabs = kept + spaces.flatMap { planned?[$0.id] ?? [] }
        for space in spaces where old[space.id].map({ $0.profileID != space.profileID }) == true {
            for tab in allTabs where tab.spaceID == space.id { tab.unload() }
        }
        for tab in closed where !allTabs.contains(where: { $0.id == tab.id }) {
            tab.loadedWebView?.stopLoading()
            TabPictures.remove(tab.id)
        }
        if let behind = pageBehindTabs, !allTabs.contains(where: { $0 === behind }) { pageBehindTabs = nil }
        if !spaces.contains(where: { $0.id == spaceID }) { spaceID = spaces[0].id }
        selections = selections.filter { id, _ in id == Self.incognitoID || id == Self.ownID || spaces.contains { $0.id == id } }
        if let id = selectedID, !reachableTabs.contains(where: { $0.id == id }) {
            // The same page under another ID, perhaps.
            selectedID = self.tabs.max { $0.lastActive < $1.lastActive }?.id
        }
        saveSpaces()
        sessionChanged()
        tabSwitcher?.tabsChanged()
        tabSwitcher?.spaceEdited()
    }

    // MARK: Profiles

    func profileID(of tab: WebTab) -> UUID {
        spaces.first { $0.id == tab.spaceID }?.profileID ?? tab.ownProfileID ?? settings.profileID
    }

    /// Where a tab's cookies, sign-ins and site storage live: the first profile's are the app's own, every
    /// other one has a store to itself.
    func dataStore(for tab: WebTab) -> WKWebsiteDataStore {
        if tab.isPrivate {
            let store = privateStore ?? .nonPersistent()
            privateStore = store
            return store
        }
        return dataStore(profile: profileID(of: tab))
    }

    func dataStore(profile: UUID?) -> WKWebsiteDataStore {
        guard let profile, profile != settings.profileID else { return .default() }
        return WKWebsiteDataStore(forIdentifier: profile)
    }

    /// Whether a profile can go: not the first one, nor one a space is on.
    func canDelete(_ profile: Profile) -> Bool {
        profile.id != settings.profileID && !spaces.contains { $0.profileID == profile.id }
    }

    func askToDelete(_ profile: Profile) async {
        guard canDelete(profile), await PromptPresenter.present(Prompt(
            symbol: "person.crop.circle.badge.xmark", title: "Delete the “\(profile.name)” profile?",
            message: "Its cookies, sign-ins, history and favourites are deleted. This can’t be undone.", confirmTitle: "Delete", destructive: true)),
            canDelete(profile) else { return }
        profiles.removeAll { $0.id == profile.id }
        for tab in allTabs where tab.ownProfileID == profile.id {
            tab.unload()
            tab.ownProfileID = nil
        }
        for index in ownPins.indices where ownPins[index].profileID == profile.id { ownPins[index].profileID = nil }
        saveSpaces()
        HistoryStore.shared.clear(profileID: profile.id)
        // Its bookmarks aren't lost with it.
        BookmarkStore.shared.moveAll(from: profile.id, to: settings.profileID)
        Sync.profileDeleted(profile.id)
        try? await WKWebsiteDataStore.remove(forIdentifier: profile.id)
    }

    /// Deletes what was kept since `date`, of every profile. The private tabs' is theirs until they close.
    func clearData(history: Bool, cookies: Bool, cache: Bool, since date: Date) async {
        if history {
            if date == .distantPast {
                HistoryStore.shared.clear()
            } else {
                HistoryStore.shared.deleteRange(startTime: date.timeIntervalSince1970 * 1000, endTime: Date().timeIntervalSince1970 * 1000)
            }
            historyChanged()
        }
        let caches: Set<String> = [WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache, WKWebsiteDataTypeFetchCache]
        var types: Set<String> = cache ? caches : []
        if cookies { types.formUnion(WKWebsiteDataStore.allWebsiteDataTypes().subtracting(caches)) }
        guard !types.isEmpty else { return }
        for profile in profiles {
            let store = profile.id == settings.profileID ? WKWebsiteDataStore.default() : WKWebsiteDataStore(forIdentifier: profile.id)
            await store.removeData(ofTypes: types, modifiedSince: date)
        }
    }

    // MARK: The tab view

    /// There's nothing in the tab view to look at or go to.
    var hasNoTabsToShow: Bool { !isIncognito && openTabs.isEmpty && openTabs(in: spaceID).isEmpty && spaces.count == 1 && pinned.isEmpty && favourites.isEmpty && ownPins.isEmpty }

    func showTabs() {
        guard !showsTabs, let tabSwitcher else { return }
        guard !hasNoTabsToShow else {
            Haptics.refuse()
            refusedTabs += 1
            return
        }
        Haptics.tap()
        pageBehindTabs = selectedTab
        showsTabs = true
        barPanel?.fadeIfFalling()
        tabSwitcher.open()
        // Behind it: the bar is there again when the tab view closes.
        setBarCollapsed(false)
    }

    /// Back to the page that was showing.
    func hideTabs() { tabSwitcher?.close() }

    /// + in the tab view: back to the page, and the search over it, in one go.
    func searchFromTabs() {
        tabSwitcher?.close(searching: true)
        openSearch()
    }

    /// Told by the tab view as it starts closing.
    func tabsClosed() {
        showsTabs = false
        pageBehindTabs = nil
        // The sidebar goes back to the space the page is in: that's where pinning it, say, is done.
        if hasOwnTabs, let space = selectedTab?.spaceID, spaces.contains(where: { $0.id == space }) { spaceID = space }
    }

    /// Slides the bar away or back, from wherever it is.
    func setBarCollapsed(_ collapsed: Bool) {
        let collapsed = collapsed && settings.barScrolling != .stay
        if barCollapsed != collapsed { barCollapsed = collapsed }
        bottomBar?.glide(tucked: collapsed)
    }

    /// The window became wide or narrow: whatever was open in the one layout isn't there in the other.
    func setWide(_ wide: Bool) {
        guard wide != isWide else { return }
        closePanel()
        panelOnScreen = false
        if showsTabs { tabsClosed() }
        barCollapsed = false
        isWide = wide
    }

    // MARK: Searching

    /// Opens the search panel, empty, for a new tab.
    func openSearch() { openSearch(startingWith: nil) }

    private func openSearch(startingWith search: String?) {
        editedTab = nil
        // The panel reads it as it opens.
        searchToEdit = search
        searchedTab = search == nil ? nil : selectedTab
        searchSpace = nil
        splitAsked = false
        show(.search)
    }

    /// The sidebar's New Tab: in the space it shows, on a phone too.
    func openSearchFromSidebar() {
        let space = sidebarID
        if showsTabs { searchFromTabs() } else { openSearch() }
        searchSpace = space
    }

    /// The bar's +: for a new tab too, but on a search engine's results it starts with what was searched for, all of
    /// it selected, to change (in the same tab) or type over (for a new one).
    func openSearchFromBar() {
        openSearch(startingWith: selectedTab?.url.flatMap(settings.search(shownBy:)))
    }

    /// The page menu's address was tapped: the menu becomes the search panel, starting with the
    /// page's address, all of it selected. Where that leads opens in the same tab.
    func editAddress() {
        guard let tab = selectedTab, tab.url != nil else { return }
        editedTab = tab
        searchSpace = nil
        splitAsked = false
        show(.search)
    }

    /// The address the search panel starts with.
    var addressToEdit: String? { editedTab?.url?.absoluteString ?? searchToEdit }

    func openPageMenu() {
        guard selectedTab?.url != nil else { return }
        show(.menu)
    }

    private func show(_ panel: BarPanel) {
        self.panel = panel
        panelOnScreen = true
        // The panel takes off from the bar, and lands on it, as it is when it's up.
        setBarCollapsed(false)
        barPanel?.open()
    }

    /// Takes the panel (and the keyboard) down, back into the bar.
    func closePanel() {
        guard panel != nil else { return }
        panel = nil
        guard let barPanel else {
            panelOnScreen = false
            return
        }
        barPanel.close { [weak self] in self?.panelOnScreen = false }
    }

    /// A page was visited: the recent searches are worked out again shortly, once things are quiet.
    func historyChanged() {
        recentSearchesRefresher.schedule { [weak self] in
            MainActor.assumeIsolated { self?.refreshRecentSearches() }
        }
    }

    func refreshRecentSearches() {
        let visits = settings.saveHistory
            ? HistoryStore.shared.browse(HistoryStore.Filter(), offset: 0, limit: 80, profileID: shownProfileID).items
            : []
        let found = SuggestionList.recentSearches(in: visits, limit: 6)
        if found != recentSearches { recentSearches = found }
    }

    /// Where `text` goes for `mode`: a bang's site, the address it names, or a search.
    func destination(for text: String, mode: SearchMode) -> URL? {
        let text = text.trimmed
        guard !text.isEmpty else { return nil }
        switch mode {
        case .engine:
            if settings.bangs, let bang = BangStore.shared.match(text)?.url { return bang }
            return AddressResolver.resolve(text) { self.settings.searchURL(for: $0) }
        case .aiMode:
            return Self.googleAIMode(text)
        case .agentFind:
            return nil
        }
    }

    static func googleAIMode(_ query: String) -> URL {
        var components = URLComponents(string: "https://www.google.com/search")!
        components.queryItems = [URLQueryItem(name: "udm", value: "50"), URLQueryItem(name: "q", value: query)]
        return components.url!
    }

    /// Runs what was typed in the search panel, and closes it.
    func submit(_ text: String, mode: SearchMode, inSearchedTab: Bool = false) {
        guard let url = destination(for: text, mode: mode) else { return }
        open(url, inSearchedTab: inSearchedTab)
    }

    /// Searches for `text` (or goes there, if it's an address) in a new tab, on screen whatever was.
    func search(for text: String) {
        if let url = destination(for: text, mode: .engine) { showPage(url) }
    }

    /// Opens `url` from the search panel (a suggestion, say) and closes it: in the tab whose address
    /// was being edited (or, with `inSearchedTab`, whose search was), or else in a new one.
    func open(_ url: URL, inSearchedTab: Bool = false) {
        if splitAsked, selectedTab != nil {
            openInSplit(newTab(url: url, select: false))
        } else if let tab = editedTab ?? (inSearchedTab ? searchedTab : nil), reachableTabs.contains(where: { $0.id == tab.id }) {
            tab.load(url)
            select(tab)
        } else {
            let opener = selectedTab
            // Unless Incognito was turned on or off since.
            let space = searchSpace.flatMap { space in !isIncognito && spaces.contains { $0.id == space } ? space : nil }
            let tab = newTab(url: url, in: space)
            // Until the new page has drawn, the strip under the status bar keeps the page it came from.
            tab.topColor = opener?.topColor
        }
        closePanel()
    }

    /// Opens a page from a list (the history, say), in a new tab, on screen whatever was.
    /// A sheet can't open over an extension's side panel, which is one itself.
    private func makeRoomForSheet() { ExtensionSidePanel.shared.close(animated: false) }

    func showPage(_ url: URL) { showPage(newTab(url: url, select: false)) }

    func showPage(_ tab: WebTab) {
        if showsTabs, let tabSwitcher { tabSwitcher.close(to: tab) } else { switchTo(tab) }
    }

    func switchTo(_ tab: WebTab) {
        if splitAsked, searchShown, tab.id != selectedID { openInSplit(tab) } else { select(tab) }
        closePanel()
    }
}
