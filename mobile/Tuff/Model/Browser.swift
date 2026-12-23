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

/// The whole browser: its tabs, which one is showing, and what the bars and sheets are doing.
@MainActor
@Observable
final class Browser {
    private(set) var tabs: [WebTab] = []
    private(set) var selectedID: UUID? {
        // The page menu was for the tab that showed: gone, or another took its place (a pop-up).
        didSet { if selectedID != oldValue, showsPageMenu { closePanel() } }
    }
    /// What the bar has risen to show, or is on its way to; nil when it's down, or on its way there.
    private(set) var panel: BarPanel?
    /// The panel is on screen, moving or not. It covers the bar then, which stays hidden behind it.
    private(set) var panelOnScreen = false
    /// The tab whose address the search panel is editing; nil when what it finds goes in a new one.
    @ObservationIgnored private weak var editedTab: WebTab?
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
    /// How often the tab view was asked for with no tabs to show: the tabs button shakes at each.
    private(set) var refusedTabs = 0
    /// What draws and moves the tab view.
    @ObservationIgnored weak var tabSwitcher: TabSwitcherController?
    /// The bottom bar is all the way down, tucked away. Set by the bar as it gets there or leaves for
    /// it; everyone else calls `setBarCollapsed`.
    var barCollapsed = false
    /// What draws and moves the bottom bar.
    @ObservationIgnored weak var bottomBar: BottomBarController?

    let settings: AppSettings
    @ObservationIgnored private let sessionSaver = Debouncer(delay: 1, maximumWait: 5)
    @ObservationIgnored private var launched = false
    @ObservationIgnored private let recentSearchesRefresher = Debouncer(delay: 1.5)

    init(settings: AppSettings = .shared) {
        self.settings = settings
    }

    var selectedTab: WebTab? {
        selectedID.flatMap { id in tabs.first { $0.id == id } }
    }

    var recordsHistory: Bool { settings.saveHistory }

    // MARK: Launch and saving

    /// Brings back the last session and opens the search sheet, keyboard up.
    func launch() {
        guard !launched, NSClassFromString("XCTestCase") == nil else { return }
        launched = true
        restore()
        if settings.bangs { BangStore.shared.prepare() }
        // History loads on its own thread meanwhile (`HistoryStore`); the first search waits for it.
        _ = HistoryStore.shared
        openSearch()
        historyChanged()
    }

    func restore(from session: SessionFile? = SessionFile.load()) {
        guard let session else { return }
        tabs = session.tabs.map { record in
            let tab = WebTab(id: record.id, url: record.url, title: record.title,
                             restoring: SessionHistory.read(record.id), lastActive: record.lastActive)
            tab.topColor = record.topColor.flatMap { PageColor.color(hex: $0) }
            tab.browser = self
            return tab
        }
        selectedID = session.selected.flatMap { id in tabs.contains { $0.id == id } ? id : nil } ?? tabs.last?.id
        // For the tabs button, and the cards the tab view opens on.
        for tab in tabs.sorted(by: { $0.lastActive > $1.lastActive }).prefix(4) { tab.loadPicture() }
    }

    var sessionFile: SessionFile {
        SessionFile(tabs: tabs.map { .init(id: $0.id, url: $0.url, title: $0.title, lastActive: $0.lastActive,
                                           topColor: $0.topColor.map(PageColor.hex)) },
                    selected: selectedID)
    }

    /// Something worth keeping changed (a tab, an address, a title): saved within a few seconds.
    func sessionChanged() {
        sessionSaver.schedule { [weak self] in self?.saveSession(withHistories: false) }
    }

    func saveSession(withHistories: Bool) {
        sessionSaver.cancel()
        sessionFile.save()
        guard withHistories else { return }
        for tab in tabs where tab.isLoaded {
            if let state = tab.interactionState { try? SessionHistory.write(state, for: tab.id) }
        }
        SessionHistory.sweep(keeping: Set(tabs.map(\.id)))
        TabPictures.sweep(keeping: Set(tabs.map(\.id)))
    }

    /// The app is leaving the foreground: everything goes to disk.
    func saveEverything() {
        saveSession(withHistories: true)
        SiteOptions.shared.save()
        HistoryStore.shared.saveNow()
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
    func newTab(url: URL?, select: Bool = true) -> WebTab {
        let tab = WebTab(url: url)
        insert(tab, select: select)
        return tab
    }

    /// A tab for a page that asked for a new window (`createWebViewWith`), right after its opener.
    func openPopup(configuration: WKWebViewConfiguration, from opener: WebTab) -> WebTab {
        let tab = WebTab(popupConfiguration: configuration)
        insert(tab, after: opener, select: true)
        return tab
    }

    private func insert(_ tab: WebTab, after opener: WebTab? = nil, select: Bool) {
        tab.browser = self
        if let opener, let index = tabs.firstIndex(where: { $0.id == opener.id }) {
            tabs.insert(tab, at: index + 1)
        } else {
            tabs.append(tab)
        }
        if select { self.select(tab) }
        tabSwitcher?.tabsChanged()
        sessionChanged()
    }

    func select(_ tab: WebTab) {
        guard tabs.contains(where: { $0.id == tab.id }) else { return }
        // The page being left, as it was left. From the tab view, that has just been done.
        if selectedID != tab.id, !showsTabs { selectedTab?.takeSnapshot(leaving: true) }
        selectedID = tab.id
        tab.lastActive = Date()
        tab.sampleTopColor()
        setBarCollapsed(false)
        sessionChanged()
    }

    /// The tab before (-1) or after (+1) the showing one, as a swipe along the bar asks.
    func selectAdjacent(_ offset: Int) {
        guard let current = selectedID, let index = tabs.firstIndex(where: { $0.id == current }) else { return }
        let next = index + offset
        guard tabs.indices.contains(next) else { return }
        select(tabs[next])
    }

    func close(_ tab: WebTab) {
        guard let index = tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        tab.loadedWebView?.stopLoading()
        tabs.remove(at: index)
        TabPictures.remove(tab.id)
        if selectedID == tab.id {
            // The most recently used of the rest, as Safari does.
            selectedID = tabs.max { $0.lastActive < $1.lastActive }?.id
        }
        tabSwitcher?.tabsChanged()
        sessionChanged()
    }

    func closeAll() {
        for tab in tabs { TabPictures.remove(tab.id) }
        tabs.removeAll()
        selectedID = nil
        tabSwitcher?.tabsChanged()
        sessionChanged()
    }

    /// The tabs the tabs button shows: the last two used besides the showing one, the latest first. With
    /// no others, the showing one.
    var recentTabs: [WebTab] {
        let others = tabs.filter { $0.id != selectedID }.sorted { $0.lastActive > $1.lastActive }
        return others.isEmpty ? tabs : Array(others.prefix(2))
    }

    // MARK: The tab view

    func showTabs() {
        guard !showsTabs, let tabSwitcher else { return }
        guard !tabs.isEmpty else {
            Haptics.refuse()
            refusedTabs += 1
            return
        }
        Haptics.tap()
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
    func tabsClosed() { showsTabs = false }

    /// Slides the bar away or back, from wherever it is.
    func setBarCollapsed(_ collapsed: Bool) {
        if barCollapsed != collapsed { barCollapsed = collapsed }
        bottomBar?.glide(tucked: collapsed)
    }

    // MARK: Searching

    /// Opens the search panel, empty, for a new tab.
    func openSearch() {
        editedTab = nil
        show(.search)
    }

    /// The page menu's address was tapped: the menu becomes the search panel, starting with the
    /// page's address, all of it selected. Where that leads opens in the same tab.
    func editAddress() {
        guard let tab = selectedTab, tab.url != nil else { return }
        editedTab = tab
        show(.search)
    }

    /// The address the search panel starts with.
    var addressToEdit: String? { editedTab?.url?.absoluteString }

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
            ? HistoryStore.shared.browse(HistoryStore.Filter(), offset: 0, limit: 80, profileID: settings.profileID).items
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
    func submit(_ text: String, mode: SearchMode) {
        guard let url = destination(for: text, mode: mode) else { return }
        open(url)
    }

    /// Opens `url` from the search panel (a suggestion, say) and closes it: in the tab whose address
    /// was being edited, or else in a new one.
    func open(_ url: URL) {
        if let tab = editedTab, tabs.contains(where: { $0.id == tab.id }) {
            tab.load(url)
            select(tab)
        } else {
            let opener = selectedTab
            let tab = newTab(url: url)
            // Until the new page has drawn, the strip under the status bar keeps the page it came from.
            tab.topColor = opener?.topColor
        }
        closePanel()
    }

    func switchTo(_ tab: WebTab) {
        select(tab)
        closePanel()
    }
}
