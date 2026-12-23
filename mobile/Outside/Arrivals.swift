import Foundation

/// Something asked of Tuff from outside it: a widget, a control, a shortcut, the share sheet, a link to Tuff.
/// Compiled into the app and its extensions; those can only send one as a link.
enum Arrival: Equatable {
    case open(URL)
    /// What to search for, or an address.
    case search(String)
    /// The search panel, empty.
    case newTab
    case incognito
    /// The search panel, listening. Not by link, or any website could turn the microphone on.
    case voice

    /// Tuff's own, set in project.yml; a Debug build has another, to live beside a released one.
    static let scheme: String = (Bundle.main.object(forInfoDictionaryKey: "TuffScheme") as? String) ?? "tuff"

    var link: URL? {
        var parts = URLComponents()
        parts.scheme = Self.scheme
        switch self {
        case .open(let url):
            parts.host = "open"
            parts.queryItems = [URLQueryItem(name: "url", value: url.absoluteString)]
        case .search(let text):
            parts.host = "search"
            parts.queryItems = [URLQueryItem(name: "q", value: text)]
        case .newTab: parts.host = "new"
        case .incognito: parts.host = "incognito"
        case .voice: return nil
        }
        return parts.url
    }

    /// Nil for what isn't for Tuff. Only web pages are opened, never a script or a file.
    init?(link: URL) {
        let scheme = link.scheme?.lowercased() ?? ""
        if ["http", "https"].contains(scheme) {
            self = .open(link)
            return
        }
        guard scheme == Self.scheme else { return nil }
        func value(_ name: String) -> String? {
            URLComponents(url: link, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == name }?.value
        }
        switch link.host() {
        case "open":
            guard let url = value("url").flatMap(URL.init(string:)), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
            self = .open(url)
        case "search":
            guard let text = value("q"), !text.isEmpty else { return nil }
            self = .search(text)
        case "new": self = .newTab
        case "incognito": self = .incognito
        default: return nil
        }
    }
}

/// Where they wait until the browser is up to take them.
@MainActor
enum Arrivals {
    private static var waiting: Arrival?
    static var receiver: ((Arrival) -> Void)?

    static func send(_ arrival: Arrival) {
        if let receiver { receiver(arrival) } else { waiting = arrival }
    }

    /// The last one, once.
    static func take() -> Arrival? {
        defer { waiting = nil }
        return waiting
    }
}
