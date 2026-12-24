import Foundation

/// The Public Suffix List (ICANN and private sections), for deciding what counts as one site.
///
/// `alice.github.io` and `bob.github.io` are different sites even though they share a parent
/// domain: github.io is a public suffix. Anything security-relevant (offering a saved password
/// to a sibling subdomain, cookie sites) must use this rather than `URL.hostParts`, which is a
/// display heuristic. The list is `Resources/public_suffix_list.dat`, refreshed with
/// `scripts/update-public-suffixes.sh`; it is read the first time it is needed.
enum PublicSuffix {
    private struct Rules {
        var exact: Set<String> = []
        /// `*.ck` is stored as "ck".
        var wildcard: Set<String> = []
        /// `!www.ck` is stored as "www.ck".
        var exception: Set<String> = []
    }

    /// Where the list is when it isn't in an app's bundle (tuff-core on Windows). Set before the first use.
    nonisolated(unsafe) static var listFile = ProcessInfo.processInfo.environment["TUFF_PUBLIC_SUFFIXES"].map { URL(fileURLWithPath: $0) }

    private static let rules: Rules = {
        guard let url = listFile ?? Bundle.main.url(forResource: "public_suffix_list", withExtension: "dat")
                ?? Bundle(for: BundleToken.self).url(forResource: "public_suffix_list", withExtension: "dat"),
              let text = try? String(contentsOf: url, encoding: .utf8) else {
            NSLog("Tuff: the public suffix list is missing from the app bundle")
            return Rules()
        }
        return parse(text)
    }()

    private final class BundleToken {}

    private static func parse(_ text: String) -> Rules {
        var rules = Rules()
        for line in text.split(whereSeparator: \.isNewline) {
            guard !line.isEmpty, !line.hasPrefix("//") else { continue }
            let rule = String(line).lowercased()
            if rule.hasPrefix("!") {
                rules.exception.insert(String(rule.dropFirst()))
            } else if rule.hasPrefix("*.") {
                rules.wildcard.insert(String(rule.dropFirst(2)))
            } else {
                rules.exact.insert(rule)
            }
        }
        return rules
    }

    private static func normalized(_ rawHost: String) -> String {
        var host = rawHost.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        while host.hasSuffix(".") { host.removeLast() }
        return host
    }

    /// IP addresses (v4, or v6 with or without brackets) and empty hosts have no site above them.
    private static func isAddress(_ host: String) -> Bool {
        host.isEmpty || host.contains(":") || host.allSatisfy { $0.isNumber || $0 == "." }
    }

    /// Whether `label` is a top-level domain on the list (`com`, `uk`, `рф`). Punycode TLDs
    /// (`xn--…`) count, since the list spells them in Unicode.
    static func isTopLevelDomain(_ label: String) -> Bool {
        let label = label.lowercased()
        if label.hasPrefix("xn--") && label.count > 4 { return true }
        return rules.exact.contains(label) || rules.wildcard.contains(label)
    }

    /// Reads the list on a background thread, so the first lookup (≈30 ms) doesn't land on a key press.
    static func prepare() {
        DispatchQueue.global(qos: .utility).async { _ = rules }
    }

    /// The public suffix `host` ends in (`co.uk` for `a.b.co.uk`, `github.io` for `x.github.io`).
    /// Unlisted TLDs count as suffixes of one label, as the list's default `*` rule says.
    static func suffix(of rawHost: String) -> String? {
        let host = normalized(rawHost)
        guard !isAddress(host) else { return nil }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard !labels.contains(where: \.isEmpty) else { return nil }
        let rules = rules
        // Walk from the longest candidate down; the first (longest) match wins, exceptions first.
        for start in labels.indices {
            let candidate = labels[start...].joined(separator: ".")
            if rules.exception.contains(candidate) {
                return labels[(start + 1)...].joined(separator: ".")
            }
            if rules.exact.contains(candidate) { return candidate }
            if start + 1 < labels.count, rules.wildcard.contains(labels[(start + 1)...].joined(separator: ".")) {
                return candidate
            }
        }
        return labels.last
    }

    /// The registrable domain (eTLD+1): `example.co.uk` for `www.example.co.uk`, `alice.github.io`
    /// for `x.alice.github.io`. Nil when the host is itself a public suffix (`github.io`, `com`).
    /// IP addresses and unlisted single labels (`localhost`) are their own site.
    static func registrableDomain(of rawHost: String) -> String? {
        let host = normalized(rawHost)
        if isAddress(host) { return host.isEmpty ? nil : host }
        // A single label is its own site (`localhost`) unless it is a listed suffix (`com`).
        guard host.contains(".") else { return rules.exact.contains(host) ? nil : host }
        guard let suffix = suffix(of: host), host.count > suffix.count else { return nil }
        let rest = host.dropLast(suffix.count + 1)
        let label = rest.split(separator: ".").last.map(String.init) ?? String(rest)
        return label + "." + suffix
    }

    /// Whether two hosts belong to the same registrable domain. Hosts that are public suffixes
    /// match only themselves.
    static func sameSite(_ a: String, _ b: String) -> Bool {
        let a = normalized(a), b = normalized(b)
        if a == b { return true }
        guard let siteA = registrableDomain(of: a), let siteB = registrableDomain(of: b) else { return false }
        return siteA == siteB
    }
}
