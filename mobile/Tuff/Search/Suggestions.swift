import Foundation
import Observation

/// One row under the search field.
struct Suggestion: Identifiable, Equatable {
    enum Kind: Equatable {
        /// A search the engine suggests (or the text as typed).
        case search
        /// A page from history.
        case page(URL)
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
        case .search: "s:" + text
        case .page(let url): "p:" + url.absoluteString
        case .tab(let id, _): "t:" + id.uuidString
        }
    }
}

/// The suggestions for what's typed in the search sheet: an open tab or visited site that fits,
/// then the search engine's suggestions, then more of history.
@MainActor
@Observable
final class SuggestionList {
    private(set) var items: [Suggestion] = []

    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var engineCache: [String: [String]] = [:]

    func update(for text: String, browser: Browser) {
        task?.cancel()
        let typed = text.trimmed
        guard !typed.isEmpty else {
            items = []
            return
        }
        let local = localMatches(for: typed, browser: browser)
        let settings = browser.settings
        let cached = engineCache[typed.lowercased()]
        items = Self.merge(local: local, engine: cached ?? Self.keep(items, typed: typed))
        guard cached == nil, settings.searchSuggestions, SearchSuggestions.mayAsk(for: typed),
              let url = settings.searchEngine.suggestURL(for: typed) else { return }
        task = Task { [weak self] in
            // A short wait, so fast typing doesn't send a request per letter.
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            let found = await Self.fetch(url)
            guard !Task.isCancelled, let self else { return }
            self.engineCache[typed.lowercased()] = found
            self.items = Self.merge(local: local, engine: found)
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
        let pages = HistoryStore.shared.search(typed, limit: 4, profileID: browser.settings.profileID)
            .filter { !openURLs.contains($0.url) }
            .map { Suggestion(kind: .page($0.url), text: $0.title.isEmpty ? $0.url.displayHost : $0.title,
                              detail: $0.url.displayHost) }
        // A visited site whose name starts with what's typed goes first: "yout" → YouTube.
        let top = pages.prefix(1).filter { suggestion in
            guard case .page(let url) = suggestion.kind else { return false }
            return url.displayHost.lowercased().hasPrefix(lower)
        }
        return (Array(tabs.prefix(2)) + top, Array(pages.dropFirst(top.count).prefix(3)))
    }

    private static func merge(local: (top: [Suggestion], rest: [Suggestion]), engine: [String]) -> [Suggestion] {
        let searches = engine.prefix(6).map { Suggestion(kind: .search, text: $0, detail: nil) }
        return local.top + searches + local.rest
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
