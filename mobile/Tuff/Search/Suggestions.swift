import Foundation
import Observation

/// One row under the search field.
struct Suggestion: Identifiable, Equatable {
    enum Kind: Equatable {
        /// What's typed, as it is.
        case typed
        /// A search the engine suggests, or a recent one.
        case search
        /// A page from history.
        case page(URL)
        case bookmark(URL)
        /// A tab that's already open.
        case tab(UUID, URL)
    }

    let kind: Kind
    /// The search, or the page's title.
    let text: String
    /// The page's address, for pages and tabs.
    let detail: String?

    var id: String {
        switch kind {
        case .typed: "typed"
        case .search: "s:" + text
        case .page(let url), .bookmark(let url): "p:" + url.absoluteString
        case .tab(let id, _): "t:" + id.uuidString
        }
    }
}

/// The suggestions for what's typed in the search panel: an open tab or visited site that fits,
/// then what's typed itself, the search engine's suggestions, and more of history. Before anything is typed:
/// the tabs used last, then recent searches.
@MainActor
@Observable
final class SuggestionList {
    private(set) var items: [Suggestion] = []

    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var engineCache: [String: [String]] = [:]

    /// With a `bang`, the suggestions are for what's typed beside it; on its own, it's its site that's suggested.
    func update(for text: String, bang: BangMatch? = nil, browser: Browser) {
        task?.cancel()
        let typed = bang?.query ?? text.trimmed
        let site = bang?.bang.name
        if typed.isEmpty, let bang = bang?.bang, let home = bang.homeURL {
            items = [Suggestion(kind: .page(home), text: bang.name, detail: bang.domain)]
            return
        }
        guard !typed.isEmpty else {
            items = recent(browser: browser)
            return
        }
        let local = localMatches(for: typed, browser: browser)
        let settings = browser.settings
        let cached = engineCache[typed.lowercased()]
        items = Self.merge(typed: typed, local: local, engine: cached ?? Self.keep(items, typed: typed), site: site)
        guard cached == nil, settings.searchSuggestions, SearchSuggestions.mayAsk(for: typed),
              let url = settings.searchEngine.suggestURL(for: typed) else { return }
        task = Task { [weak self] in
            // A short wait, so fast typing doesn't send a request per letter.
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            let found = await Self.fetch(url)
            guard !Task.isCancelled, let self else { return }
            self.engineCache[typed.lowercased()] = found
            self.items = Self.merge(typed: typed, local: local, engine: found, site: site)
        }
    }

    /// Engine suggestions from the last answer that still fit what's typed, so the list doesn't
    /// empty out between keystrokes.
    private static func keep(_ items: [Suggestion], typed: String) -> [String] {
        let lower = typed.lowercased()
        return items.compactMap { $0.kind == .search && $0.text.lowercased().hasPrefix(lower) ? $0.text : nil }
    }

    private func localMatches(for typed: String, browser: Browser) -> (top: [Suggestion], rest: [Suggestion]) {
        let lower = typed.lowercased()
        let tabs = browser.tabs.compactMap { tab -> Suggestion? in
            guard let url = tab.url, tab.id != browser.selectedID,
                  tab.title.lowercased().contains(lower) || url.displayHost.lowercased().hasPrefix(lower) else { return nil }
            return Suggestion(kind: .tab(tab.id, url), text: tab.displayTitle, detail: url.displayHost)
        }
        let openURLs = Set(browser.tabs.compactMap(\.url))
        let bookmarks = BookmarkStore.shared.search(typed, limit: 2, profile: browser.shownProfileID)
            .compactMap { bookmark in bookmark.url.map { Suggestion(kind: .bookmark($0), text: bookmark.displayTitle, detail: $0.displayHost) } }
        let bookmarked = Set(bookmarks.map(\.id))
        let pages = HistoryStore.shared.search(typed, limit: 4, profileID: browser.shownProfileID)
            .filter { !openURLs.contains($0.url) && !bookmarked.contains("p:" + $0.url.absoluteString) }
            .map { Suggestion(kind: .page($0.url), text: $0.title.isEmpty ? $0.url.displayHost : $0.title,
                              detail: $0.url.displayHost) }
        // A visited site whose name starts with what's typed goes first: "yout" → YouTube.
        let top = pages.prefix(1).filter { suggestion in
            guard case .page(let url) = suggestion.kind else { return false }
            return url.displayHost.lowercased().hasPrefix(lower)
        }
        return (Array(tabs.prefix(2)) + top, bookmarks + pages.dropFirst(top.count).prefix(3))
    }

    private func recent(browser: Browser) -> [Suggestion] {
        let tabs = browser.tabs
            .filter { $0.id != browser.selectedID && $0.url != nil }
            .sorted { $0.lastActive > $1.lastActive }
            .prefix(2)
            .compactMap { tab in tab.url.map { Suggestion(kind: .tab(tab.id, $0), text: tab.displayTitle, detail: nil) } }
        let searches = (browser.isIncognito ? [] : browser.recentSearches).prefix(6 - tabs.count)
            .map { Suggestion(kind: .search, text: $0, detail: nil) }
        return tabs + searches
    }

    /// The searches among history's visits (newest first), each once.
    nonisolated static func recentSearches(in visits: [HistoryEntry], limit: Int) -> [String] {
        var seen = Set<String>()
        var found: [String] = []
        for visit in visits where found.count < limit {
            guard let query = searchQuery(in: visit.url) else { continue }
            if seen.insert(query.lowercased()).inserted { found.append(query) }
        }
        return found
    }

    /// What was searched for, when `url` is a search engine's results: its `q` on a /search page
    /// (Google, Bing, Brave, Ecosia, Kagi, Startpage, Perplexity), or on DuckDuckGo.
    nonisolated static func searchQuery(in url: URL) -> String? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let encoded = components.percentEncodedQueryItems?.first(where: { $0.name == "q" })?.value,
              // Search forms send spaces as "+".
              let query = encoded.replacingOccurrences(of: "+", with: " ").removingPercentEncoding?.trimmed,
              !query.isEmpty else { return nil }
        let host = url.host()?.lowercased() ?? ""
        guard url.path.hasSuffix("/search") || host == "duckduckgo.com" || host.hasSuffix(".duckduckgo.com") else { return nil }
        return query
    }

    /// `site` is the one a bang searches: then the search goes before anything else.
    static func merge(typed: String, local: (top: [Suggestion], rest: [Suggestion]), engine: [String], site: String? = nil) -> [Suggestion] {
        let searches = engine.filter { $0.lowercased() != typed.lowercased() }.prefix(6)
            .map { Suggestion(kind: .search, text: $0, detail: nil) }
        if let site {
            return [Suggestion(kind: .typed, text: typed, detail: "Search \(site)")] + searches + local.top + local.rest
        }
        return local.top + [Suggestion(kind: .typed, text: typed, detail: nil)] + searches + local.rest
    }

    /// The engine's suggestions: OpenSearch's `[query, [suggestions…]]`, or DuckDuckGo-style
    /// `[{"phrase": …}]`.
    nonisolated static func parse(_ data: Data) -> [String] {
        // Some engines (Google's client=firefox) answer in Latin-1.
        guard let json = (try? JSONSerialization.jsonObject(with: data))
            ?? String(data: data, encoding: .isoLatin1).flatMap({ try? JSONSerialization.jsonObject(with: Data($0.utf8)) })
        else { return [] }
        if let array = json as? [Any], array.count > 1, let list = array[1] as? [String] {
            return list
        }
        if let list = json as? [[String: Any]] {
            return list.compactMap { $0["phrase"] as? String }
        }
        return []
    }

    /// No cookies either way: the engine learns what's typed, not who's typing it.
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()

    private static func fetch(_ url: URL) async -> [String] {
        var request = URLRequest(url: url)
        request.timeoutInterval = 4
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return [] }
        return parse(data)
    }
}
