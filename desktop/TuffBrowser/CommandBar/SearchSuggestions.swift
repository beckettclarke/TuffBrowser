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

    /// Top-level domains reserved for local networks, intranets and testing: never sent to a remote
    /// search engine even without a scheme or path (`printer.local`, `intranet.corp`, `router.lan`).
    private static let localTLDs: Set<String> = [
        "local", "localhost", "internal", "lan", "home", "corp", "intranet",
        "localdomain", "arpa", "private", "test", "example", "invalid",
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
        // An IPv6 address in brackets, or bare (e.g. ::1, fe80::1 — `std::vector` has non-hex letters).
        if lower.hasPrefix("[") && lower.contains("]") { return true }
        if lower.filter({ $0 == ":" }).count >= 2,
           lower.contains(where: \.isHexDigit),
           lower.allSatisfy({ $0.isHexDigit || $0 == ":" || $0 == "." || $0 == "%" }) {
            return true
        }
        let rawHost = String(lower.prefix { !"/?#:".contains($0) })
        let rest = lower.dropFirst(rawHost.count)
        let host = rawHost.hasSuffix(".") ? String(rawHost.dropLast()) : rawHost
        if host == "localhost" || host.hasSuffix(".localhost") { return true }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        let isValidHost = !host.isEmpty && !labels.contains(where: \.isEmpty)
            && host.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" })
        // Local / internal network hostnames (`printer.local`, `intranet.corp`, `router.home.arpa`).
        if isValidHost, labels.count >= 2, let tld = labels.last.map(String.init), localTLDs.contains(tld) {
            return true
        }
        // Single-label local host with a lone trailing slash (`nas/`, `router/`), not `and/or`.
        if isValidHost, labels.count == 1, rest == "/", host.contains(where: \.isLetter) {
            return true
        }
        // An IPv4 address.
        if labels.count == 4, labels.allSatisfy({ !$0.isEmpty && $0.count <= 3 && $0.allSatisfy(\.isNumber) }) { return true }
        // A dotted host followed by a path, query or fragment: example.com/…, docs.foo.io?…
        if !rest.isEmpty, "/?#".contains(rest.first!), isValidHost, labels.count >= 2,
           let last = labels.last, last.count >= 2, !last.allSatisfy(\.isNumber) {
            return true
        }
        return false
    }
}
