import Observation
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

/// The search sheet, while it's open: what it started with and whether it replaces the page.
struct SearchRequest: Identifiable, Equatable {
    let id = UUID()
    /// Text to start with: the page's address when the user taps the address.
    var text: String
    /// Open the result in the current tab (editing its address) rather than in a new one.
    var replacesCurrent: Bool
}

/// The whole browser: its tabs, which one is showing, and what the bars and sheets are doing.
@MainActor
@Observable
final class Browser {
    private(set) var tabs: [WebTab] = []
    private(set) var selectedID: UUID?
    var search: SearchRequest?
    var showsPageMenu = false
    var showsTabs = false
    /// The bottom bar is tucked away while the page scrolls down.
    private(set) var barCollapsed = false

    let settings: AppSettings
    @ObservationIgnored private let sessionSaver = Debouncer(delay: 1, maximumWait: 5)
    @ObservationIgnored private var launched = false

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
        search = SearchRequest(text: "", replacesCurrent: false)
    }

    func restore(from session: SessionFile? = SessionFile.load()) {
        guard let session else { return }
        tabs = session.tabs.map { record in
            let tab = WebTab(id: record.id, url: record.url, title: record.title,
                             restoring: SessionHistory.read(record.id), lastActive: record.lastActive)
            tab.browser = self
            return tab
        }
        selectedID = session.selected.flatMap { id in tabs.contains { $0.id == id } ? id : nil } ?? tabs.last?.id
    }

    var sessionFile: SessionFile {
        SessionFile(tabs: tabs.map { .init(id: $0.id, url: $0.url, title: $0.title, lastActive: $0.lastActive) },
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

    /// Opens the search sheet: empty for a new tab, or with the page's address to edit it.
    func openSearch(editingCurrent: Bool) {
        let text = editingCurrent ? selectedTab?.url?.absoluteString ?? "" : ""
        search = SearchRequest(text: text, replacesCurrent: editingCurrent && selectedTab != nil)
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

    /// Runs what was typed in the search sheet and closes it.
    func submit(_ text: String, mode: SearchMode) {
        guard let url = destination(for: text, mode: mode) else { return }
        open(url, replacingCurrent: search?.replacesCurrent ?? false)
    }

    /// Opens `url` from the search sheet (a suggestion, a favourite) and closes it.
    func open(_ url: URL, replacingCurrent: Bool) {
        if replacingCurrent, let tab = selectedTab {
            tab.load(url)
            select(tab)
        } else {
            newTab(url: url)
        }
        search = nil
    }

    func switchTo(_ tab: WebTab) {
        select(tab)
        search = nil
    }
}
