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

/// The search panel, while it's open. It always starts empty and opens what it finds in a new tab;
/// the page's own address is edited in the page menu (`go(to:in:)`).
struct SearchRequest: Identifiable, Equatable {
    let id = UUID()
}

/// The whole browser: its tabs, which one is showing, and what the bars and sheets are doing.
@MainActor
@Observable
final class Browser {
    private(set) var tabs: [WebTab] = []
    private(set) var selectedID: UUID?
    /// The search panel, while it's on screen (opening, open or closing); nil while it's hidden.
    private(set) var search: SearchRequest?
    /// Whether the panel is up (or on its way up) rather than down at the bar's +. Animated with
    /// `Motion.panel`; the page's crop in `RootView` follows it too.
    private(set) var searchShown = false
    /// Where the bar's + is (window coordinates, page at full size): the search field grows out of
    /// it and shrinks back into it.
    @ObservationIgnored var plusFrame: CGRect?
    /// Searches from history, newest first, shown before anything is typed. Worked out after pages
    /// load rather than as the panel opens, so opening it does nothing that could stall its animation.
    private(set) var recentSearches: [String] = []
    var showsPageMenu = false
    var showsTabs = false
    /// The bottom bar is tucked away while the page scrolls down.
    private(set) var barCollapsed = false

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
        // Listening for the keyboard's height before it first shows.
        _ = Keyboard.shared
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
    }

    /// The app is leaving the foreground: everything goes to disk.
    func saveEverything() {
        saveSession(withHistories: true)
        SiteOptions.shared.save()
        HistoryStore.shared.saveNow()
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
        sessionChanged()
    }

    func select(_ tab: WebTab) {
        guard tabs.contains(where: { $0.id == tab.id }) else { return }
        selectedID = tab.id
        tab.lastActive = Date()
        tab.sampleTopColor()
        barCollapsed = false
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
        if selectedID == tab.id {
            // The most recently used of the rest, as Safari does.
            selectedID = tabs.max { $0.lastActive < $1.lastActive }?.id
        }
        sessionChanged()
    }

    func closeAll() {
        tabs.removeAll()
        selectedID = nil
        sessionChanged()
    }

    func setBarCollapsed(_ collapsed: Bool, by tab: WebTab) {
        guard tab.id == selectedID, barCollapsed != collapsed else { return }
        barCollapsed = collapsed
    }

    func expandBar() {
        barCollapsed = false
    }

    // MARK: Searching

    /// Opens the search panel, empty, for a new tab. Its field asks for the keyboard, and the panel
    /// rises from the bar's + when the keyboard starts to, on the same curve, so the two move as one.
    /// Calling the keyboard up holds the main thread for ~90 ms (measured on an iPhone 17 Pro, in
    /// optimised builds too) and the keyboard only starts moving at the end of it: a panel started
    /// on the tap stalled in its first frames, then ran ahead of the keyboard. With no keyboard
    /// coming (a hardware one), it goes up after a moment anyway.
    func openSearch() {
        let request = SearchRequest()
        search = request
        pendingRaise = request.id
        Keyboard.shared.onNextRise = { [weak self] in self?.raiseSearch(request.id) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in self?.raiseSearch(request.id) }
    }

    /// The search whose panel is waiting for the keyboard: the fallback timer and the keyboard both
    /// raise it, whichever is first, and a close cancels both. (Without it, a panel closed quickly
    /// came back up when the timer went off, with no keyboard.)
    @ObservationIgnored private var pendingRaise: UUID?

    private func raiseSearch(_ id: UUID) {
        guard pendingRaise == id, search?.id == id, !searchShown else { return }
        pendingRaise = nil
        Keyboard.shared.onNextRise = nil
        withAnimation(Motion.panel) { searchShown = true }
    }

    /// Takes the keyboard and the panel down together, back into the bar's +, then removes it.
    func closeSearch() {
        guard let closing = search else { return }
        Keyboard.shared.onNextRise = nil
        pendingRaise = nil
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        guard searchShown else {
            search = nil
            return
        }
        // `.removed`: a spring counts as done (`.logicallyComplete`, the default) a little before it
        // has settled, and removing the panel then made the bar jump the last few points.
        withAnimation(Motion.panel, completionCriteria: .removed) {
            searchShown = false
        } completion: { [weak self] in
            // Unless a new search opened meanwhile.
            guard let self, self.search?.id == closing.id, !self.searchShown else { return }
            self.search = nil
        }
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

    /// Runs what was typed in the search panel, in a new tab, and closes the panel.
    func submit(_ text: String, mode: SearchMode) {
        guard let url = destination(for: text, mode: mode) else { return }
        open(url)
    }

    /// Opens `url` from the search panel (a suggestion, a favourite) in a new tab and closes the panel.
    func open(_ url: URL) {
        let opener = selectedTab
        let tab = newTab(url: url)
        // Until the new page has drawn, the strip under the status bar keeps the page it came from.
        tab.topColor = opener?.topColor
        closeSearch()
    }

    /// The address typed in the page menu: loads it (or searches for it) in `tab`, and closes the
    /// menu. False when there was nothing to go to.
    @discardableResult
    func go(to text: String, in tab: WebTab) -> Bool {
        guard let url = destination(for: text, mode: .engine) else { return false }
        tab.load(url)
        select(tab)
        showsPageMenu = false
        return true
    }

    func switchTo(_ tab: WebTab) {
        select(tab)
        closeSearch()
    }
}
