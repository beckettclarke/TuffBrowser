import Foundation

/// What typed text may be sent to the search engine for suggestions. Words and half-typed names
/// go; anything that is or holds an address doesn't, since a pasted or edited link often carries
/// tokens, internal hosts or file paths the engine has no business seeing.
enum SearchSuggestions {
    static func mayAsk(for text: String) -> Bool {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return false }
        // File paths: /Users/…, ~/…, ./…, ../…, C:\…
        if text.hasPrefix("/") || text.hasPrefix("~/") || text.hasPrefix("./") || text.hasPrefix("../")
            || text.range(of: #"^[A-Za-z]:\\"#, options: .regularExpression) != nil {
            return false
        }
        return !text.split(whereSeparator: \.isWhitespace).contains { looksLikeAddress(String($0)) }
    }

    /// Schemes typed without `//`. Others only count with `://`, so `std::vector` or `re:` stay searches.
    private static let bareSchemes: Set<String> = [
        "mailto", "javascript", "data", "about", "file", "tel", "sms", "blob", "view-source",
        "tuff", "chrome", "magnet", "http", "https", "ftp", "ws", "wss", "facetime", "x-apple.systempreferences",
    ]

    private static func looksLikeAddress(_ word: String) -> Bool {
        let lower = word.lowercased()
        if lower.contains("://") { return true }
        if let colon = lower.firstIndex(of: ":") {
            let scheme = String(lower[..<colon])
            if bareSchemes.contains(scheme) { return true }
            // host:port, with or without more after it (a host has a letter: "3:16" is a verse).
            if lower.range(of: #"^[a-z0-9.\-]*[a-z][a-z0-9.\-]*:[0-9]+([/?#].*)?$"#, options: .regularExpression) != nil { return true }
        }
        // user@host (a handle like @name has nothing before the @).
        if let at = lower.firstIndex(of: "@"), at != lower.startIndex, lower.index(after: at) != lower.endIndex { return true }
        // An IPv6 address in brackets.
        if lower.hasPrefix("[") && lower.contains("]") { return true }
        let host = String(lower.prefix { !"/?#:".contains($0) })
        let rest = lower.dropFirst(host.count)
        if host == "localhost" || host.hasSuffix(".localhost") { return true }
        // An IPv4 address.
        let octets = host.split(separator: ".", omittingEmptySubsequences: false)
        if octets.count == 4, octets.allSatisfy({ !$0.isEmpty && $0.count <= 3 && $0.allSatisfy(\.isNumber) }) { return true }
        // A dotted host followed by a path, query or fragment: example.com/…, docs.foo.io?…
        if !rest.isEmpty, "/?#".contains(rest.first!), host.contains("."),
           let last = host.split(separator: ".").last, last.count >= 2, !last.allSatisfy(\.isNumber),
           host.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" }) {
            return true
        }
        return false
    }
}
