import Foundation

/// What was typed into an address bar, as the address it names or a search.
enum AddressResolver {
    /// Endings of file names that aren't top-level domains, so typing "readme.html" searches
    /// rather than trying to open https://readme.html. Real TLDs that are also file endings
    /// (.md, .py, .zip, .mov, .sh, .rs, .ai…) are left out: those stay addresses, as in Chrome.
    private static let fileExtensions: Set<String> = [
        "html", "htm", "js", "mjs", "cjs", "jsx", "ts", "tsx", "json", "txt", "pdf", "png", "jpg",
        "jpeg", "gif", "webp", "svg", "heic", "css", "scss", "csv", "tsv", "xml", "yml", "yaml",
        "toml", "ini", "cfg", "conf", "log", "swift", "java", "kt", "cpp", "hpp", "mp3", "mp4",
        "wav", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "dmg", "pkg", "exe", "tar", "gz", "rar",
        "plist", "sql", "lock", "bak", "tmp", "ipynb", "psd",
    ]

    /// Top-level domains kept for local networks and testing (RFC 6761, 6762, ICANN's `.internal`,
    /// and home routers' habits); typed with a name in front, they open over http.
    private static let localTLDs: Set<String> = [
        "local", "localhost", "test", "internal", "lan", "home", "corp", "intranet", "example", "invalid",
    ]

    /// Companies' own top-level domains, with next to no sites on them, that are also common method
    /// and property names (`array.map`, `window.open`). `name.tld` alone is searched; with `www.`, a
    /// third label, a path or a port it opens. Endings anyone can register stay out, however much
    /// they look like code: `docs.new`, `.page`, `.link` and `.name` are real sites.
    private static let codeLikeTLDs: Set<String> = [
        "map", "call", "open", "data", "target", "next", "play", "now", "select", "save", "search",
    ]

    /// Schemes that open typed without `//` after them (`mailto:a@b.c`, `about:blank`).
    private static let bareSchemes: Set<String> = [
        "about", "data", "mailto", "tel", "sms", "magnet", "file", "view-source", "javascript",
    ]

    /// The scheme typed at the start, if the text is a URL with one: `scheme://…`, or one of
    /// `bareSchemes` followed by something other than a space. `localhost:3000` has none.
    static func typedScheme(_ text: String) -> String? {
        guard let colon = text.firstIndex(of: ":") else { return nil }
        let scheme = text[..<colon].lowercased()
        guard let first = scheme.first, first.isASCII, first.isLetter,
              scheme.allSatisfy({ ($0.isASCII && ($0.isLetter || $0.isNumber)) || "+.-".contains($0) }) else { return nil }
        let after = text[text.index(after: colon)...]
        if after.hasPrefix("//") { return scheme }
        guard bareSchemes.contains(scheme), let next = after.first, !next.isWhitespace else { return nil }
        return scheme
    }

    /// Turns what was typed into the address bar into a URL: the address it names, or a search.
    /// `javascript:` is searched rather than run unless `allowingScripts` (a bookmarklet's address).
    /// `searchURL` makes the search for the text (the app knows the engine and its settings).
    static func resolve(_ input: String, allowingScripts: Bool = false, searchURL: (String) -> URL) -> URL {
        let text = input.trimmed
        let search = searchURL(text)
        let lower = text.lowercased()
        // Local file URLs (including unencoded spaces) or existing local paths (/..., ~/...).
        if lower.hasPrefix("file://") {
            let rawPath = String(text.dropFirst(7))
            if let url = URL(string: text), url.scheme != nil { return url }
            let decoded = rawPath.removingPercentEncoding ?? rawPath
            if !decoded.isEmpty { return URL(fileURLWithPath: decoded) }
        }
        if text.hasPrefix("/") || text.hasPrefix("~/") {
            let expanded = (text as NSString).expandingTildeInPath
            if FileManager.default.fileExists(atPath: expanded) {
                return URL(fileURLWithPath: expanded)
            }
        }
        // A scheme typed out always opens (spaces in the rest are encoded), except a script.
        if let scheme = typedScheme(text) {
            if scheme == "javascript" && !allowingScripts { return search }
            if let url = URL(string: text), url.scheme != nil { return url }
            return search
        }
        // An IPv6 address in brackets, as in a URL: [::1]:8080, [2001:db8::1]/path.
        if lower.hasPrefix("["), !lower.contains(where: \.isWhitespace), let close = lower.firstIndex(of: "]") {
            let address = lower[lower.index(after: lower.startIndex)..<close]
            if address.contains(":"), address.allSatisfy({ $0.isHexDigit || $0 == ":" || $0 == "." || $0 == "%" }),
               let url = URL(string: "http://" + text), url.host != nil {
                return url
            }
            return search
        }
        // The host is everything before a path, query or fragment; spaces may follow it, not be in it.
        let hostEnd = text.firstIndex(where: { "/?#".contains($0) }) ?? text.endIndex
        let typedHost = String(text[..<hostEnd])
        var host = typedHost.lowercased()
        let hasPath = hostEnd != text.endIndex
        guard !host.isEmpty, !host.contains(where: \.isWhitespace), !host.contains("@") else { return search }
        var port: Int?
        if let colon = host.lastIndex(of: ":") {
            let digits = host[host.index(after: colon)...]
            guard !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }), let number = Int(digits),
                  (1...65535).contains(number) else { return search }
            port = number
            host = String(host[..<colon])
        }
        if host.hasSuffix(".") { host.removeLast() }  // "example.com." is fully qualified
        let labels = host.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard !host.isEmpty, !labels.contains(where: \.isEmpty),
              host.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" }) else { return search }
        let http = URL(string: "http://" + text) ?? search
        if host == "localhost" || host.hasSuffix(".localhost") { return http }
        if labels.count == 4, labels.allSatisfy({ $0.count <= 3 && $0.allSatisfy { $0.isASCII && $0.isNumber } && (Int($0) ?? 256) <= 255 }) {
            return http
        }
        guard let tld = labels.last, labels.count > 1 else {
            // One name: a machine on the network when a port or a lone slash says so ("nas:5000",
            // "nas/"); otherwise a word to search for ("nas/admin" too, as "and/or" would be).
            return port != nil || text[hostEnd...] == "/" ? http : search
        }
        if tld.allSatisfy(\.isNumber) { return search }  // 3.14, 12.31.2026, v1.25
        if Self.localTLDs.contains(tld) { return http }
        guard PublicSuffix.isTopLevelDomain(tld), !Self.fileExtensions.contains(tld) else {
            return port != nil ? http : search  // array.prototype, np.array, 1.5kg, Mr.Smith
        }
        if port != nil { return http }
        // A camelCase name is code (useState.foo), not a site; GitHub.com and iCloud.com are sites.
        if typedHost.split(separator: ".").contains(where: { $0.range(of: "^[a-z]{2,}[A-Z]", options: .regularExpression) != nil }) {
            return search
        }
        if Self.codeLikeTLDs.contains(tld), labels.count == 2, !hasPath { return search }
        return URL(string: "https://" + text) ?? search
    }
}
