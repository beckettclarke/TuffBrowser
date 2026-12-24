import Foundation

/// The search engines Tuff offers, and the addresses of their searches and suggestions.
enum SearchEngine: String, Codable, CaseIterable, Identifiable {
    case google, duckduckgo, bing, brave, ecosia, kagi, startpage, perplexity, custom
    var id: String { rawValue }

    var label: String {
        switch self {
        case .google: "Google"
        case .duckduckgo: "DuckDuckGo"
        case .bing: "Bing"
        case .brave: "Brave Search"
        case .ecosia: "Ecosia"
        case .kagi: "Kagi"
        case .startpage: "Startpage"
        case .perplexity: "Perplexity"
        case .custom: "Custom…"
        }
    }

    /// The logo is a bare mark rather than an icon with its own background.
    var logoIsBareMark: Bool { self == .google || self == .bing || self == .brave }

    /// A search URL template from the user, with `%s` where the query goes.
    static func isValidTemplate(_ template: String) -> Bool {
        let t = template.trimmed
        guard t.contains("%s"), let url = URL(string: t.replacingOccurrences(of: "%s", with: "q")) else { return false }
        return url.scheme == "https" || url.scheme == "http"
    }

    private static func encode(_ q: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&+=?#")
        return q.addingPercentEncoding(withAllowedCharacters: allowed) ?? q
    }

    /// The search for `query`. A custom engine uses `customTemplate` (`%s` for the query), or
    /// Google when that isn't a valid template.
    func searchURL(for query: String, customTemplate: String) -> URL {
        let q = Self.encode(query)
        let s: String
        switch self {
        case .google: s = "https://www.google.com/search?q=\(q)"
        case .duckduckgo: s = "https://duckduckgo.com/?q=\(q)"
        case .bing: s = "https://www.bing.com/search?q=\(q)"
        case .brave: s = "https://search.brave.com/search?q=\(q)"
        case .ecosia: s = "https://www.ecosia.org/search?q=\(q)"
        case .kagi: s = "https://kagi.com/search?q=\(q)"
        case .startpage: s = "https://www.startpage.com/do/search?q=\(q)"
        case .perplexity: s = "https://www.perplexity.ai/search?q=\(q)"
        case .custom:
            let template = customTemplate.trimmed
            guard Self.isValidTemplate(template),
                  let url = URL(string: template.replacingOccurrences(of: "%s", with: q)) else {
                return SearchEngine.google.searchURL(for: query, customTemplate: "")
            }
            return url
        }
        return URL(string: s)!
    }

    /// OpenSearch-style suggestion endpoint: returns `[query, [suggestions…]]`.
    func suggestURL(for query: String) -> URL? {
        let q = Self.encode(query)
        switch self {
        case .google: return URL(string: "https://suggestqueries.google.com/complete/search?client=firefox&q=\(q)")
        case .duckduckgo: return URL(string: "https://duckduckgo.com/ac/?type=list&q=\(q)")
        case .bing: return URL(string: "https://api.bing.com/osjson.aspx?query=\(q)")
        case .brave: return URL(string: "https://search.brave.com/api/suggest?q=\(q)")
        case .ecosia: return URL(string: "https://ac.ecosia.org/autocomplete?type=list&q=\(q)")
        case .kagi: return URL(string: "https://kagi.com/api/autosuggest?q=\(q)")
        case .startpage: return URL(string: "https://www.startpage.com/suggestions?q=\(q)&format=opensearch")
        case .perplexity, .custom: return nil
        }
    }
}
