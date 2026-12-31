import Foundation

/// Turns Adblock Plus–style filter lists (EasyList, EasyPrivacy, the uBlock filter lists, …)
/// into WebKit content rule lists — WebKit's only way to block a request before it is sent.
///
/// What carries over: network filters (`||host^`, paths, wildcards, `$third-party`, resource
/// types, `domain=`, `match-case`, `important`, `@@` exceptions, `$document` exceptions) and
/// element hiding (`##selector`, `#@#` exceptions, `$generichide`). What doesn't, because content
/// rule lists can't express it: anything that rewrites (`redirect=`, `removeparam`, `csp=`, header
/// and HTML filtering) are skipped whole rather than applied approximately. Procedural cosmetic
/// filters and scriptlets are handled separately by `AdvancedContentBlocker`.
struct FilterListParser {
    /// Bump when the output changes, so cached compiled lists are rebuilt.
    static let version = 15

    struct Result {
        /// Content rule lists as JSON, each under WebKit's 150,000-rule limit.
        var lists: [String]
        /// Generic hiding by class or id, which a script applies on demand (`GenericHiding`)
        /// instead of the lists.
        var generic = GenericHiding.Rules()
        var networkFilters = 0
        var cosmeticFilters = 0
        var skipped = 0
        var webkitRules = 0
    }

    typealias Rule = [String: Any]

    private struct NetworkRuleKey: Hashable {
        var urlFilter: String
        var caseSensitive: Bool
        var party: String?
        var ifDomain: [String]
        var unlessDomain: [String]
        var resourceType: [String]
        var loadContext: String?
    }

    private var blocks: [Rule] = []
    private var exceptions: [Rule] = []
    private var important: [Rule] = []
    /// `@@…$document`: URLs of pages where nothing is blocked (emitted as one `if-top-url` rule).
    private var pageExceptionURLs: [String] = []
    /// Wildcard exceptions whose prefix before `.*` is only a host (`@@||host^*/path`) with no
    /// `if-domain` scope: narrowed to the host in `finish()` unless that host is itself blocked.
    private var deferredHostExceptions: [(host: String, hostPrefix: String, key: NetworkRuleKey)] = []
    /// Bare hosts blocked by a `||host^` rule (lowercased), used to avoid widening a wildcard
    /// exception onto an ad/tracker host.
    private var blockedHosts = Set<String>()
    private var seenBlocks = Set<NetworkRuleKey>()
    private var seenExceptions = Set<NetworkRuleKey>()
    private var seenImportant = Set<NetworkRuleKey>()
    private var seenPageExceptions = Set<String>()
    /// Hosts excluded from generic element hiding (`@@||host^$generichide` / `$elemhide`), and
    /// entity names (`name.*`, for `name.` and any ending).
    private var genericHideOff = Set<String>()
    /// Addresses of documents excluded from generic element hiding (`@@||host/path$generichide`).
    private var genericHideOffURLs: [String] = []
    /// Blocks bound to sites with subdomains left out, each followed by the exceptions for those
    /// (`domain=a.com|~b.a.com`). They go first in a list, so those exceptions can't reach any
    /// other rule.
    private var scopedBlocks: [Rule] = []
    private var genericSelectors: [String] = []
    private var genericExclusions: [String: Set<String>] = [:]
    private var genericSelectorExceptions: [String: [DomainException]] = [:]
    /// Domain set (joined) → selectors.
    private var specificSelectors: [String: (domains: [String], excluded: [String], selectors: [String])] = [:]
    private var specificExceptions: [String: [DomainException]] = [:]
    private var badFilters = Set<String>()
    private var stats = Result(lists: [])
    /// Generic hiding by class and id goes to the script (`GenericHiding`); false keeps all of
    /// it in the lists (a handful of the user's own rules, `UserFilters`).
    private var scriptedGenericHiding = true
    /// Unanchored rules containing an inner wildcard (`a.*b`) cause exponential subset-construction
    /// splitting in WebKit's `CombinedURLFilters` DFA compiler across large lists, slowing every
    /// subresource load. Left out of the built-in / regional lists (a tiny fraction of rules); kept
    /// for the user's own small rule list (`UserFilters`).
    private var allowUnanchoredWildcards = false
    /// Why the last line left out was left out (for `problems(in:)`).
    private var skipReason: String?

    private mutating func skip(_ reason: @autoclosure () -> String) {
        stats.skipped += 1
        // Only one line at a time is ever asked about; the big lists needn't build the text.
        if reportsReasons { skipReason = reason() }
    }
    private var reportsReasons = false

    static let styleAttributeReason = "Generic hiding that tests [style] is left out: it disables lazy inline styles on every page"

    // MARK: Entry point

    /// `validSelectors` filters the element-hiding selectors (WebKit drops a whole batch of
    /// selectors when one of them is invalid CSS); it gets them all at once.
    static func parse(
        _ texts: [String], scriptedGenericHiding: Bool = true, allowUnanchoredWildcards: Bool = false,
        validSelectors: ([String]) -> Set<String>
    ) -> Result {
        var parser = FilterListParser()
        parser.scriptedGenericHiding = scriptedGenericHiding
        parser.allowUnanchoredWildcards = allowUnanchoredWildcards
        var lines: [Substring] = []
        for text in texts { lines += preprocess(text) }
        // $badfilter cancels another filter; collect them first.
        for line in lines where line.contains("badfilter") {
            if let normalized = normalizedBadFilter(line) { parser.badFilters.insert(normalized) }
        }
        for line in lines { parser.add(line) }
        return parser.finish(validSelectors: validSelectors)
    }

    // MARK: Checking the user's own rules

    /// A line of the user's rules that Tuff can't use, and why.
    struct Problem: Equatable, Codable, Hashable {
        /// From 1.
        var line: Int
        var text: String
        var reason: String
    }

    /// The lines of `text` that would be left out, each on its own (blank lines, `!` comments
    /// and `[Adblock]` headers aren't rules). What a whole list says about a line (a selector
    /// WebKit's CSS parser refuses, a rule WebKit won't compile) is found when it's built.
    static func problems(in text: String) -> [Problem] {
        var problems: [Problem] = []
        let badFilters = Set(preprocess(text).filter { $0.contains("badfilter") }.compactMap(normalizedBadFilter))
        for (index, raw) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("!") || line.hasPrefix("[") { continue }
            if let reason = problem(with: line[...], badFilters: badFilters) {
                problems.append(Problem(line: index + 1, text: line, reason: reason))
            }
        }
        return problems
    }

    /// The selector of a `##` / `#@#` line; nil for any other.
    static func hidingSelector(of line: Substring) -> String? {
        guard let marker = cosmeticMarker(in: line), line[marker] == "##" || line[marker] == "#@#" else { return nil }
        return String(line[marker.upperBound...])
    }

    private static func problem(with line: Substring, badFilters: Set<String>) -> String? {
        if line.hasPrefix("#"), cosmeticMarker(in: line) == nil { return "A comment starts with !, not #" }
        if line.contains("badfilter") { return nil }
        var parser = FilterListParser()
        parser.reportsReasons = true
        parser.allowUnanchoredWildcards = true
        parser.badFilters = badFilters
        if let marker = cosmeticMarker(in: line) {
            let selector = String(line[marker.upperBound...])
            if line[..<marker.lowerBound].isEmpty, line[marker] == "##", readsStyleAttribute(selector) {
                return styleAttributeReason
            }
            parser.addCosmetic(line, marker: marker)
        } else {
            var pattern = line.hasPrefix("@@") ? line.dropFirst(2) : line
            if !pattern.hasPrefix("/"), let dollar = pattern.lastIndex(of: "$") { pattern = pattern[..<dollar] }
            if pattern.contains(where: \.isWhitespace) { return "Not a rule: an address pattern has no spaces" }
            parser.addNetwork(line)
        }
        guard parser.stats.skipped > 0 else { return nil }
        return parser.skipReason ?? "Tuff can’t use this rule"
    }

    // MARK: Preprocessing (`!#if` blocks)

    /// Lines of a list with comments dropped and `!#if … !#endif` blocks resolved the way uBO
    /// does for a browser that is neither Chromium nor Firefox.
    private static func preprocess(_ text: String) -> [Substring] {
        var out: [Substring] = []
        var stack: [Bool] = []
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)[...]
            if line.hasPrefix("!#if ") {
                stack.append(condition(line.dropFirst(5)))
                continue
            }
            if line.hasPrefix("!#else") { if let last = stack.popLast() { stack.append(!last) }; continue }
            if line.hasPrefix("!#endif") { _ = stack.popLast(); continue }
            if stack.contains(false) { continue }
            if line.isEmpty || line.hasPrefix("!") || line.hasPrefix("[") { continue }
            out.append(line)
        }
        return out
    }

    private static let trueTokens: Set<String> = ["env_safari", "cap_html_filtering_false", "false_never"]

    private static func condition(_ expression: Substring) -> Bool {
        // `a || b && !c` without parentheses is all these lists use.
        let text = expression.replacingOccurrences(of: "(", with: "").replacingOccurrences(of: ")", with: "")
        return text.components(separatedBy: "||").contains { clause in
            clause.components(separatedBy: "&&").allSatisfy { token in
                var t = token.trimmingCharacters(in: .whitespaces)
                var negate = false
                while t.hasPrefix("!") { negate.toggle(); t.removeFirst() }
                return trueTokens.contains(t) != negate
            }
        }
    }

    // MARK: Lines

    private mutating func add(_ line: Substring) {
        if let marker = Self.cosmeticMarker(in: line) {
            addCosmetic(line, marker: marker)
        } else {
            addNetwork(line)
        }
    }

    /// `##`, `#@#` and the extended markers (`#?#`, `#$#`, `#%#`, `#@?#`, …), and uBO's HTML `##^`.
    private static func cosmeticMarker(in line: Substring) -> Range<Substring.Index>? {
        guard let hash = line.firstIndex(of: "#") else { return nil }
        let rest = line[hash...]
        for marker in ["##", "#@#", "#?#", "#@?#", "#$#", "#@$#", "#%#", "#@%#", "#$?#", "#@$?#"] where rest.hasPrefix(marker) {
            return hash..<line.index(hash, offsetBy: marker.count)
        }
        // A `#` further on (in a URL fragment, say): look again after it.
        if let next = line[line.index(after: hash)...].firstIndex(of: "#"), next > hash {
            return cosmeticMarker(in: line[line.index(after: hash)...])
        }
        return nil
    }

    // MARK: Element hiding

    private static let proceduralMarkers = [
        ":has-text(", ":-abp-", ":contains(", ":upward(", ":xpath(", ":matches-css", ":min-text-length(",
        ":watch-attr(", ":remove(", ":style(", ":others(", ":matches-path(", ":matches-attr(", ":matches-media(",
        ":matches-prop(", ":if(", ":if-not(", ":nth-ancestor(", ":-ext-", ":spath(", ":remove-attr(",
        ":remove-class(", ":shadow(", ":matches-property(",
    ]

    private mutating func addCosmetic(_ line: Substring, marker: Range<Substring.Index>) {
        let kind = line[marker]
        let selector = String(line[marker.upperBound...])
        guard kind == "##" || kind == "#@#", !selector.isEmpty, !selector.hasPrefix("+js("), !selector.hasPrefix("^"),
              !Self.proceduralMarkers.contains(where: selector.contains), Self.isASCII(selector) else {
            if selector.hasPrefix("+js(") || kind.contains("%") {
                skip("Scriptlets (+js) aren’t supported")
            } else if kind.contains("?") {
                skip("Procedural filters (#?#) aren’t supported")
            } else if kind.contains("$") {
                skip("Style filters (#$#) aren’t supported")
            } else if selector.isEmpty {
                skip("Nothing to hide after \(kind)")
            } else if selector.hasPrefix("^") {
                skip("HTML filters (##^) aren’t supported")
            } else if !Self.isASCII(selector) {
                skip("The selector has characters other than plain ASCII")
            } else {
                skip("Procedural selectors such as :has-text() aren’t supported")
            }
            return
        }
        let parsedDomains = Self.domains(line[..<marker.lowerBound], separator: ",")
        let (included, excluded) = (parsedDomains.included, parsedDomains.excluded)
        if parsedDomains.unsupportedIncluded && included.isEmpty || parsedDomains.unsupportedExcluded {
            skip("Sites can’t be written as name.* or with a path here")
            return
        }
        stats.cosmeticFilters += 1
        if kind == "#@#" {
            let exception = DomainException(included: included.isEmpty ? ["*"] : included, excluded: excluded)
            genericSelectorExceptions[selector, default: []].append(exception)
            if !included.isEmpty { specificExceptions[selector, default: []].append(exception) }
            return
        }
        if included.isEmpty {
            if !excluded.isEmpty { genericExclusions[selector, default: []].formUnion(excluded) }
            genericSelectors.append(selector)
        } else {
            let domains = included.sorted()
            let excluded = excluded.sorted()
            let key = (domains + excluded.map { "~" + $0 }).joined(separator: ",")
            specificSelectors[key, default: (domains, excluded, [])].selectors.append(selector)
        }
    }

    // MARK: Network filters

    private static let typeOptions: [String: [String]] = [
        "script": ["script"], "image": ["image"], "stylesheet": ["style-sheet"], "css": ["style-sheet"],
        "object": ["other"], "xmlhttprequest": ["fetch"], "xhr": ["fetch"], "ping": ["ping"], "beacon": ["ping"],
        "media": ["media"], "font": ["font"], "websocket": ["websocket"], "other": ["other"],
        "subdocument": ["subdocument"], "frame": ["subdocument"], "popup": ["popup"],
        "document": ["document"], "doc": ["document"],
    ]
    private static let defaultTypes = ["script", "image", "style-sheet", "font", "media", "ping", "fetch", "websocket", "other", "subdocument"]
    private static let ignoredOptions: Set<String> = ["_", "stealth", "~stealth"]

    private static func makeNetworkRule(_ key: NetworkRuleKey, action: [String: String]) -> Rule {
        var trigger: [String: Any] = [
            "url-filter": key.urlFilter,
            "resource-type": key.resourceType,
        ]
        if key.caseSensitive { trigger["url-filter-is-case-sensitive"] = true }
        if let party = key.party { trigger["load-type"] = [party] }
        if !key.ifDomain.isEmpty { trigger["if-domain"] = key.ifDomain }
        else if !key.unlessDomain.isEmpty { trigger["unless-domain"] = key.unlessDomain }
        if let loadContext = key.loadContext { trigger["load-context"] = [loadContext] }
        return ["trigger": trigger, "action": action]
    }

    private mutating func addNetwork(_ line: Substring) {
        var text = line
        var isException = false
        if text.hasPrefix("@@") { isException = true; text = text.dropFirst(2) }
        if badFilters.contains(String(line)) { skip("Turned off by a $badfilter rule"); return }

        // Options follow the last `$` — except inside a /regex/.
        var pattern = text
        var options: [Substring] = []
        if text.hasPrefix("/"), let close = text.range(of: "/$", options: .backwards), close.lowerBound > text.startIndex {
            pattern = text[..<text.index(after: close.lowerBound)]
            options = text[close.upperBound...].split(separator: ",")
        } else if !text.hasPrefix("/") || !text.hasSuffix("/"), let dollar = text.lastIndex(of: "$") {
            pattern = text[..<dollar]
            options = text[text.index(after: dollar)...].split(separator: ",")
        }

        var types: Set<String> = []
        var negatedTypes: Set<String> = []
        var party: String?
        var caseSensitive = false
        var isImportant = false
        var included: [String] = []
        var excluded: [String] = []
        var entities: [String] = []
        var unsupportedIncluded = false
        var hidingException = false
        for raw in options {
            let option = raw.lowercased()
            if Self.ignoredOptions.contains(option) { continue }
            if let mapped = Self.typeOptions[option] { types.formUnion(mapped); continue }
            if option.hasPrefix("~"), let mapped = Self.typeOptions[String(option.dropFirst())] { negatedTypes.formUnion(mapped); continue }
            switch option {
            case "all": types.formUnion(Self.defaultTypes + ["document", "popup"])
            case "third-party", "3p", "~first-party", "~1p": party = "third-party"
            case "~third-party", "first-party", "1p", "~3p": party = "first-party"
            case "match-case": caseSensitive = true
            case "important": isImportant = true
            case "generichide", "ghide", "elemhide", "ehide":
                guard isException else { skip("$\(option) only works in an @@ exception"); return }
                hidingException = true
            default:
                if option.hasPrefix("domain=") || option.hasPrefix("from=") {
                    let value = option[option.index(after: option.firstIndex(of: "=")!)...]
                    let parsed = Self.domains(value, separator: "|")
                    (included, excluded, entities) = (parsed.included, parsed.excluded, parsed.entities)
                    unsupportedIncluded = parsed.unsupportedIncluded
                    if parsed.unsupportedExcluded || included.isEmpty && excluded.isEmpty && entities.isEmpty {
                        skip("Sites in domain= can’t be left out as name.* or with a path")
                        return
                    }
                } else {
                    // redirect=, removeparam, csp=, header=, denyallow=, to=, method=, …
                    let name = option.split(separator: "=").first.map(String.init) ?? option
                    skip("The $\(name) option isn’t supported")
                    return
                }
            }
        }

        // Exceptions that switch element hiding off for a site.
        if hidingException {
            if !addHidingException(pattern, included: included + entities, excluded: excluded) {
                skip("This exception names neither a site nor an address")
            }
            if types.isEmpty { return }
        }
        if unsupportedIncluded && included.isEmpty { skip("Sites in domain= can’t be name.* or have a path"); return }
        // An excluded site that isn't under an included one changes nothing.
        if !included.isEmpty {
            excluded = excluded.filter { site in included.contains { Self.domain($0, contains: site) } }
        }
        // WebKit can't make an exception for a site but not for its subdomain: one condition a
        // rule, and no way to undo an exception. Skipped whole, rather than widened.
        if isException, !included.isEmpty, !excluded.isEmpty {
            skip("An exception can’t both name sites and leave some of their subdomains out")
            return
        }

        guard let regexes = Self.urlRegexes(pattern) else {
            skip("WebKit can’t match this address pattern (no |, {}, \\d or lookarounds in a /regex/, and only plain ASCII)")
            return
        }

        // `@@…$document`: nothing is blocked on matching pages.
        if isException, types.contains("document") {
            for regex in regexes where seenPageExceptions.insert(regex).inserted {
                pageExceptionURLs.append(regex)
            }
            types.remove("document")
            if types.isEmpty { stats.networkFilters += 1; return }
        }

        var resolved = types.isEmpty ? Set(Self.defaultTypes) : types
        resolved.subtract(negatedTypes)
        if types.isEmpty, !negatedTypes.isEmpty { resolved = Set(Self.defaultTypes).subtracting(negatedTypes) }
        guard !resolved.isEmpty else { skip("No kind of request is left for it to apply to"); return }

        let ifDomain = included.isEmpty ? [] : included.map { "*" + $0 }
        let unlessDomain = included.isEmpty && !excluded.isEmpty ? excluded.map { "*" + $0 } : []

        var groups: [(resourceType: [String], loadContext: String?)] = []
        let plain = resolved.subtracting(["document", "subdocument"]).sorted()
        if !plain.isEmpty { groups.append((plain, nil)) }
        let top = resolved.contains("document")
        let child = resolved.contains("subdocument")
        if top && child { groups.append((["document"], nil)) }
        else if top { groups.append((["document"], "top-frame")) }
        else if child { groups.append((["document"], "child-frame")) }

        var usableRegexes: [(regex: String, deferredHost: (host: String, prefix: String)?)] = []
        if allowUnanchoredWildcards {
            usableRegexes = regexes.map { ($0, nil) }
        } else if isException {
            for regex in regexes {
                if !Self.hasDFASplittingWildcard(regex) {
                    usableRegexes.append((regex, nil))
                } else if let narrowed = Self.narrowExceptionBeforeWildcard(regex, hasDomainCondition: !ifDomain.isEmpty) {
                    if let deferred = narrowed.deferredHost {
                        usableRegexes.append((regex, deferred))
                    } else {
                        usableRegexes.append((narrowed.prefix, nil))
                    }
                } else {
                    usableRegexes.append((regex, nil))
                }
            }
        } else {
            for regex in regexes where !Self.hasDFASplittingWildcard(regex) {
                usableRegexes.append((regex, nil))
            }
        }
        guard !usableRegexes.isEmpty else {
            skip("A wildcard (*) inside a pattern splits WebKit’s content blocker into hundreds of DFAs")
            return
        }

        if !isException, let bareHost = Self.plainHost(pattern), !bareHost.hasSuffix(".*") {
            blockedHosts.insert(bareHost)
        }

        let action = ["type": isException ? "ignore-previous-rules" : "block"]
        let exceptionAction = ["type": "ignore-previous-rules"]
        stats.networkFilters += 1
        for entry in usableRegexes {
            let regex = entry.regex
            for group in groups {
                let key = NetworkRuleKey(
                    urlFilter: regex,
                    caseSensitive: caseSensitive,
                    party: party,
                    ifDomain: ifDomain,
                    unlessDomain: unlessDomain,
                    resourceType: group.resourceType,
                    loadContext: group.loadContext
                )
                if isException {
                    if let deferred = entry.deferredHost {
                        deferredHostExceptions.append((host: deferred.host, hostPrefix: deferred.prefix, key: key))
                    } else if seenExceptions.insert(key).inserted {
                        exceptions.append(Self.makeNetworkRule(key, action: action))
                    }
                } else if !included.isEmpty, !excluded.isEmpty {
                    // WebKit forbids if-domain and unless-domain together, so an exception for
                    // the excluded sites follows the block. Among the other blocks it would cancel
                    // them too (any rule for the same address there), so the pair goes in
                    // `scopedBlocks`, ahead of everything. An `important` one loses that: the
                    // lists' exceptions come after it.
                    guard seenBlocks.insert(key).inserted else { continue }
                    scopedBlocks.append(Self.makeNetworkRule(key, action: action))
                    for domain in excluded {
                        var exceptionKey = key
                        exceptionKey.ifDomain = ["*" + domain]
                        scopedBlocks.append(Self.makeNetworkRule(exceptionKey, action: exceptionAction))
                    }
                } else if isImportant {
                    if seenImportant.insert(key).inserted {
                        important.append(Self.makeNetworkRule(key, action: action))
                    }
                } else {
                    if seenBlocks.insert(key).inserted {
                        blocks.append(Self.makeNetworkRule(key, action: action))
                    }
                }
            }
        }
    }

    // MARK: Patterns

    private static let separator = "[^-a-zA-Z0-9_.%]"
    /// Matches a URL's scheme + `://` + optional subdomains so domain-anchored rules (`||host^`)
    /// only match scheme-with-authority URLs (never `blob:`, `about:srcdoc`, `about:blank`, or `data:`).
    private static let hostStart = "^[^:]+://([^/?#]*\\.)?"

    /// ABP pattern → WebKit url-filter regexes (nil when WebKit's regex subset can't say it).
    static func urlRegexes(_ pattern: Substring) -> [String]? {
        guard isASCII(pattern) else { return nil }
        if pattern.count > 1, pattern.hasPrefix("/"), pattern.hasSuffix("/") {
            let body = String(pattern.dropFirst().dropLast())
            guard isSupportedRegex(body) else { return nil }
            return [normalizeURLRegex(body.replacingOccurrences(of: "\\/", with: "/"))]
        }
        var body = pattern
        var start = ""
        if body.hasPrefix("||") { start = hostStart; body = body.dropFirst(2) }
        else if body.hasPrefix("|") { start = "^"; body = body.dropFirst() }
        var end = ""
        var trailingSeparator = false
        if body.hasSuffix("|") { end = "$"; body = body.dropLast() }
        else if body.hasSuffix("^") { trailingSeparator = true; body = body.dropLast() }
        // WebKit url-filter matches anywhere in the URL, so leading/trailing `*` on an unanchored
        // edge adds nothing semantically while hurting DFA prefix-tree merging.
        if start.isEmpty {
            while body.hasPrefix("*") { body = body.dropFirst() }
            // `://host…` can only match right after the URL scheme; anchoring it lets WebKit's
            // prefix tree reject non-matching hosts in O(1).
            if body.hasPrefix("://") { start = "^[^:]+" }
        }
        if end.isEmpty && !trailingSeparator {
            while body.hasSuffix("*") { body = body.dropLast() }
        }
        var out = ""
        var previousWasStar = false
        for ch in body {
            if ch == "*" {
                if !previousWasStar { out += ".*" }
                previousWasStar = true
                continue
            }
            previousWasStar = false
            switch ch {
            case "^": out += separator
            case ".", "+", "?", "(", ")", "{", "}", "[", "]", "\\", "$", "|": out += "\\" + String(ch)
            default: out.append(ch)
            }
        }
        let regex = start + out
        if trailingSeparator {
            // After a bare host the URL always goes on (`/`, `:`, `?`), so one pattern does.
            if start == hostStart, !body.contains("/"), !body.contains("*") { return [regex + separator] }
            return [regex + separator, regex + "$"]
        }
        let full = regex + end
        return [full.isEmpty || full == "^" ? "^[^:]+://" : full]
    }

    /// Strips redundant unanchored leading/trailing `.*` from a `/regex/` and anchors `://` at scheme start.
    private static func normalizeURLRegex(_ raw: String) -> String {
        var regex = raw
        if !regex.hasPrefix("^") {
            while regex.hasPrefix(".*"), regex.count > 2 { regex.removeFirst(2) }
            if regex.hasPrefix("://") { regex = "^[^:]+" + regex }
        }
        if !regex.hasSuffix("$") {
            while regex.hasSuffix(".*"), regex.count > 2 {
                // Only strip when the `.` is unescaped (an even number of `\` before it).
                let dotIndex = regex.index(regex.endIndex, offsetBy: -2)
                var slashes = 0
                var i = dotIndex
                while i > regex.startIndex {
                    i = regex.index(before: i)
                    if regex[i] == "\\" { slashes += 1 } else { break }
                }
                guard slashes % 2 == 0 else { break }
                regex.removeLast(2)
            }
        }
        return regex.isEmpty ? "^[^:]+://" : regex
    }

    /// Strips our standard scheme/host prefix before checking for DFA-splitting wildcards.
    private static func stripKnownPrefix(_ regex: String) -> Substring {
        for prefix in [hostStart, "^https?://", "^[^:]+://"] where regex.hasPrefix(prefix) {
            return regex.dropFirst(prefix.count)
        }
        return regex[...]
    }

    /// Whether `regex` contains a wildcard quantifier (`.*`, `.+`, `[...]*`, `[...]+`, `)*`, `)+`)
    /// after any standard scheme/host prefix. Across 260k+ rules, even ~3,000 such patterns cause
    /// WebKit's `CombinedURLFilters` to flush ~900 separate DFAs that execute on every subresource load.
    static func hasDFASplittingWildcard(_ regex: String) -> Bool {
        if regex == ".*" || regex == "^[^:]+://" || regex == "^https?://" { return false }
        let chars = Array(stripKnownPrefix(regex))
        var i = 0
        while i < chars.count {
            if chars[i] == "\\" { i += 2; continue }
            if chars[i] == "[" {
                i += 1
                while i < chars.count {
                    if chars[i] == "\\" { i += 2; continue }
                    if chars[i] == "]" {
                        if i + 1 < chars.count, chars[i + 1] == "*" || chars[i + 1] == "+" { return true }
                        i += 1
                        break
                    }
                    i += 1
                }
                continue
            }
            if (chars[i] == "." || chars[i] == ")"), i + 1 < chars.count, chars[i + 1] == "*" || chars[i + 1] == "+" {
                return true
            }
            i += 1
        }
        return false
    }

    /// For an `@@` exception containing `.*`, tries to narrow it to the non-wildcard prefix before
    /// the first `.*` so site breakage never occurs while avoiding WebKit DFA splitting:
    /// - If the prefix includes a path after the host, or the rule is scoped via `if-domain`,
    ///   truncates straight to `prefix`.
    /// - If the prefix is only a bare host (`^[^:]+://([^/?#]*\.)?host<sep>`), defers the decision
    ///   to `finish()` so we only truncate when that host isn't itself a blocked ad/tracker domain.
    private static func narrowExceptionBeforeWildcard(
        _ regex: String, hasDomainCondition: Bool
    ) -> (prefix: String, deferredHost: (host: String, prefix: String)?)? {
        let chars = Array(regex)
        var i = 0
        while i + 1 < chars.count {
            if chars[i] == "\\" { i += 2; continue }
            if chars[i] == ".", chars[i + 1] == "*" {
                let prefix = String(chars[..<i])
                guard !hasDFASplittingWildcard(prefix) else { return nil }
                let after = stripKnownPrefix(prefix)
                guard !after.isEmpty else { return nil }
                // A path segment after the host (not a leading `/`) or an `if-domain` scope keeps
                // the prefix narrow enough to use immediately.
                if (after.contains("/") && !after.hasPrefix("/")) || hasDomainCondition {
                    return (prefix, nil)
                }
                // Bare host ending in our separator (`@@||example.com^*/path`).
                if regex.hasPrefix(hostStart), after.hasSuffix(separator) {
                    let escapedHost = after.dropLast(separator.count)
                    let host = escapedHost.replacingOccurrences(of: "\\.", with: ".").lowercased()
                    if !host.isEmpty, host.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" }) {
                        return (prefix, (host: host, prefix: prefix))
                    }
                }
                return nil
            }
            i += 1
        }
        return nil
    }

    /// WebKit content rule lists understand `.`, `*`, `+`, `?`, character classes, groups and
    /// `^` / `$` — no alternation, counted repeats, shorthand classes or lookarounds.
    static func isSupportedRegex(_ regex: String) -> Bool {
        guard isASCII(regex) else { return false }
        if regex.contains("|") || regex.contains("{") || regex.contains("(?") { return false }
        if regex.range(of: #"\\[dDwWsSbB0-9]"#, options: .regularExpression) != nil { return false }
        if regex.range(of: #"[*+?]\?"#, options: .regularExpression) != nil { return false }
        // Anchors only at the ends: `^` first (or opening a negated class), `$` last.
        let chars = Array(regex)
        for (i, ch) in chars.enumerated() {
            let escaped = i > 0 && chars[i - 1] == "\\"
            if ch == "$", i != chars.count - 1, !escaped { return false }
            if ch == "^", i != 0, !escaped, chars[i - 1] != "[" { return false }
        }
        return true
    }

    /// A `$generichide` / `$elemhide` exception. It names sites (`||host^`, `||name.*^`, or an
    /// empty pattern and `domain=`) or the addresses of documents. false: not one to follow.
    private mutating func addHidingException(_ pattern: Substring, included: [String], excluded: [String]) -> Bool {
        if pattern.isEmpty || pattern == "*" {
            // `@@$generichide,domain=a.com|b.*`. Sites left out of that are too rare to bother with.
            guard !included.isEmpty, excluded.isEmpty else { return false }
            genericHideOff.formUnion(included)
        } else if let host = Self.plainHost(pattern) {
            genericHideOff.insert(host)
        } else if let regexes = Self.urlRegexes(pattern) {
            for regex in regexes where !genericHideOffURLs.contains(regex) { genericHideOffURLs.append(regex) }
        } else {
            return false
        }
        return true
    }

    /// `||host^` → host, `||name.*^` → `name.*` (for `$generichide`-style exceptions).
    private static func plainHost(_ pattern: Substring) -> String? {
        guard pattern.hasPrefix("||") else { return nil }
        var host = pattern.dropFirst(2)
        if host.hasSuffix("^") { host = host.dropLast() }
        let entity = host.hasSuffix(".*")
        if entity { host = host.dropLast(2) }
        guard !host.isEmpty, host.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" }), isASCII(host) else { return nil }
        return host.lowercased() + (entity ? ".*" : "")
    }

    /// Whether `host` or any of its parent domains is in `hosts` (for `||host^` matching).
    private static func hostOrParent(_ host: String, in hosts: Set<String>) -> Bool {
        var current: Substring = host[...]
        while !current.isEmpty {
            if hosts.contains(String(current)) { return true }
            guard let dot = current.firstIndex(of: ".") else { break }
            current = current[current.index(after: dot)...]
        }
        return false
    }

    /// A regex for the address of a top document on an entity (`name.*`): `name.` and any ending.
    static func entityTopURLRegex(_ entity: String) -> String {
        let name = entity.hasSuffix(".*") ? String(entity.dropLast(2)) : entity
        return "^[^:]+://([^/]*\\.)?" + name.replacingOccurrences(of: ".", with: "\\.") + "\\.[^/]+/"
    }

    /// `a.com,~b.com` / `a.com|~b.com` → included and excluded hosts. An unsupported positive
    /// entry is important: dropping `kat.*` while keeping `~other.example` would widen a rule to
    /// every site instead of merely losing the entity's coverage. An unsupported negative one
    /// would apply the rule where the list says not to. Included entities (`name.*`) come back
    /// on their own, for the generic hiding exceptions, which can use them.
    private static func domains(
        _ text: Substring, separator: Character
    ) -> (included: [String], excluded: [String], entities: [String], unsupportedIncluded: Bool, unsupportedExcluded: Bool) {
        var included: [String] = []
        var excluded: [String] = []
        var entities: [String] = []
        var unsupportedIncluded = false
        var unsupportedExcluded = false
        for part in text.split(separator: separator) {
            var domain = part.trimmingCharacters(in: .whitespaces).lowercased()
            let negated = domain.hasPrefix("~")
            if negated { domain.removeFirst() }
            // `*##.ad` (AdGuard's way of saying every site) is a generic rule.
            guard !domain.isEmpty, domain != "*" else { continue }
            if domain.hasSuffix(".*") || domain.contains("/") || !isASCII(domain[...]) {
                if negated { unsupportedExcluded = true } else { unsupportedIncluded = true }
                if !negated, domain.hasSuffix(".*"), let name = plainHost(Substring("||" + domain)) { entities.append(name) }
                continue
            }
            if negated { excluded.append(domain) } else { included.append(domain) }
        }
        return (included, excluded, entities, unsupportedIncluded, unsupportedExcluded)
    }

    private static func normalizedBadFilter(_ line: Substring) -> String? {
        guard let dollar = line.lastIndex(of: "$") else { return nil }
        let options = line[line.index(after: dollar)...].split(separator: ",").filter { $0 != "badfilter" }
        guard options.count < line[line.index(after: dollar)...].split(separator: ",").count else { return nil }
        return options.isEmpty ? String(line[..<dollar]) : String(line[..<dollar]) + "$" + options.joined(separator: ",")
    }

    private static func isASCII<S: StringProtocol>(_ text: S) -> Bool {
        text.utf8.allSatisfy { $0 >= 0x20 && $0 < 0x7f }
    }

    // MARK: Cosmetic domains

    private struct DomainException {
        var included: [String]
        var excluded: [String]
    }

    private struct DomainVariant {
        var included: String
        var excluded: Set<String>
    }

    private static func domain(_ parent: String, contains child: String) -> Bool {
        parent == "*" || parent == child || child.hasSuffix("." + parent)
    }

    private static func intersection(_ a: String, _ b: String) -> String? {
        if domain(a, contains: b) { return b }
        if domain(b, contains: a) { return a }
        return nil
    }

    /// Subtracts each exception from a rule's domains. A variant whose exception has exclusions
    /// needs a second rule for those exclusions: `unless-domain` alone would wrongly keep the
    /// exception in force there too.
    private static func domainVariants(
        included: [String], excluded: Set<String>, exceptions: [DomainException]
    ) -> [DomainVariant] {
        var variants = included.map { DomainVariant(included: $0, excluded: excluded) }
        for exception in exceptions {
            var next: [DomainVariant] = []
            for variant in variants {
                let overlapping = exception.included.filter { intersection(variant.included, $0) != nil }
                guard !overlapping.isEmpty else { next.append(variant); continue }
                if !overlapping.contains(where: { domain($0, contains: variant.included) }) {
                    var reduced = variant
                    reduced.excluded.formUnion(overlapping)
                    next.append(reduced)
                }
                for exceptionDomain in overlapping {
                    guard let overlap = intersection(variant.included, exceptionDomain) else { continue }
                    for restored in exception.excluded {
                        guard let intersection = intersection(overlap, restored) else { continue }
                        if variant.excluded.contains(where: { domain($0, contains: intersection) }) { continue }
                        next.append(DomainVariant(included: intersection, excluded: variant.excluded))
                    }
                }
            }
            variants = next
        }
        return variants
    }

    /// Whether a selector tests the `style` attribute anywhere (`[style]`, `div[style="..."]`,
    /// `body:not([style]) .x`, `div:has([style])`). Even a subject-level `[style]` rule in a
    /// generic stylesheet makes WebKit give up lazy inline styles across the whole document:
    /// every `element.style.x = …` serializes back to an attribute string and runs attribute
    /// invalidation, halving `CSS transforms` throughput and slowing inline-style reflows ~20% on
    /// every site. Generic filters like these (~50 out of ~269k rules) are left out; site-bound
    /// `example.com##div[style=...]` rules are unaffected.
    static func readsStyleAttribute(_ selector: String) -> Bool {
        let bytes = Array(selector.utf8)
        let n = bytes.count
        var i = 0
        var quote: UInt8 = 0
        var escaped = false
        while i < n {
            let b = bytes[i]
            if escaped { escaped = false; i += 1; continue }
            if b == UInt8(ascii: "\\") { escaped = true; i += 1; continue }
            if quote != 0 {
                if b == quote { quote = 0 }
                i += 1
                continue
            }
            if b == UInt8(ascii: "\"") || b == UInt8(ascii: "'") {
                quote = b
                i += 1
                continue
            }
            if b == UInt8(ascii: "[") {
                var p = i + 1
                while p < n, bytes[p] == 32 || bytes[p] == 9 { p += 1 }
                if p + 5 <= n,
                   (bytes[p] | 0x20) == UInt8(ascii: "s"),
                   (bytes[p + 1] | 0x20) == UInt8(ascii: "t"),
                   (bytes[p + 2] | 0x20) == UInt8(ascii: "y"),
                   (bytes[p + 3] | 0x20) == UInt8(ascii: "l"),
                   (bytes[p + 4] | 0x20) == UInt8(ascii: "e") {
                    var q = p + 5
                    while q < n, bytes[q] == 32 || bytes[q] == 9 { q += 1 }
                    if q < n {
                        let next = bytes[q]
                        if next == UInt8(ascii: "]") || next == UInt8(ascii: "=") || next == UInt8(ascii: "~")
                            || next == UInt8(ascii: "|") || next == UInt8(ascii: "^") || next == UInt8(ascii: "$")
                            || next == UInt8(ascii: "*") {
                            return true
                        }
                    }
                }
            }
            i += 1
        }
        return false
    }

    /// The trigger of a hiding rule bound to sites. It fires on HTTP(S) document loads only,
    /// which is where WebKit adds a rule's selectors to the page — never on subresources or
    /// `about:srcdoc` / `about:blank` / `blob:` frames.
    private static func domainTrigger(_ variant: DomainVariant, generic: Bool) -> [String: Any] {
        var trigger: [String: Any] = ["url-filter": "^https?://", "resource-type": ["document"]]
        if !variant.excluded.isEmpty, variant.included != "*" {
            // A host-bound url-filter leaves the one domain-condition slot available for exclusions.
            trigger["url-filter"] = urlRegexes("||\(variant.included)^")?.first ?? "^https?://"
        } else if !generic || variant.included != "*" {
            trigger["if-domain"] = ["*" + variant.included]
        }
        if !variant.excluded.isEmpty { trigger["unless-domain"] = variant.excluded.sorted().map { "*" + $0 } }
        return trigger
    }

    // MARK: Output

    private static let rulesPerList = 140_000
    private static let selectorsPerRule = 100

    private mutating func finish(validSelectors: ([String]) -> Set<String>) -> Result {
        // Element hiding, first in each list so later exceptions can't cancel it. Site-bound
        // hiding fires on document loads only (`domainTrigger`).
        var allSelectors = Set(genericSelectors)
        for entry in specificSelectors.values { allSelectors.formUnion(entry.selectors) }
        let valid = validSelectors(Array(allSelectors))
        var cosmetic: [Rule] = []
        // Entities (`name.*`) can't be WebKit domain conditions: they go by the top address.
        let hideOff = genericHideOff.filter { !$0.hasSuffix(".*") }
        let hideOffTopURLs = genericHideOff.filter { $0.hasSuffix(".*") }.sorted().map(Self.entityTopURLRegex) + genericHideOffURLs
        var plainGeneric: [String] = []
        var complexGeneric: [String: (variant: DomainVariant, selectors: [String])] = [:]
        /// Generic selectors with exceptions that the script can look up (`GenericHiding`).
        var keyedGeneric: [String: [GenericHiding.Entry]] = [:]
        var seen = Set<String>()
        for selector in genericSelectors where valid.contains(selector) && seen.insert(selector).inserted {
            if Self.readsStyleAttribute(selector) { skip(Self.styleAttributeReason); continue }
            let exceptions = genericSelectorExceptions[selector] ?? []
            let exclusions = genericExclusions[selector] ?? []
            if exceptions.isEmpty && exclusions.isEmpty {
                plainGeneric.append(selector)
                continue
            }
            if scriptedGenericHiding, let key = GenericHiding.key(of: selector) {
                // The script leaves the `$generichide` sites alone on its own. As rules these
                // each carried all ~900 of those sites, and WebKit parsed every one of them
                // again for every document.
                let variants = Self.domainVariants(included: ["*"], excluded: exclusions, exceptions: exceptions)
                if !variants.isEmpty {
                    keyedGeneric[key.name, default: []].append(GenericHiding.Entry(
                        selector: selector,
                        variants: variants.map { GenericHiding.Variant(included: $0.included, excluded: $0.excluded.sorted()) }
                    ))
                }
                continue
            }
            let variants = Self.domainVariants(included: ["*"], excluded: exclusions.union(hideOff), exceptions: exceptions)
            for variant in variants {
                let key = variant.included + "|" + variant.excluded.sorted().joined(separator: "|")
                complexGeneric[key, default: (variant, [])].selectors.append(selector)
            }
        }
        // Nearly all generic hiding is by a class, an id or the site a link goes to, and a script
        // applies those where a document uses them (`GenericHiding`): as a style sheet, WebKit
        // indexes every selector again for each frame of each page (13–17 ms a frame for ~13,000
        // of them).
        let partition = scriptedGenericHiding ? GenericHiding.partition(plainGeneric) : GenericHiding.Partition(other: plainGeneric)
        stats.generic = partition.rules
        stats.generic.keyed.merge(keyedGeneric) { $0 + $1 }
        stats.generic.hideOffHosts = genericHideOff.sorted()
        stats.generic.hideOffURLs = genericHideOffURLs
        stats.generic.pageExceptions = pageExceptionURLs
        // Resolve deferred bare-host wildcard exceptions: narrow to the host prefix when that host
        // is not itself a blocked ad/tracker host (so benign first-party hosts don't split DFAs),
        // and keep the exact wildcard exception otherwise so blocked ad hosts aren't widened.
        let exceptionAction = ["type": "ignore-previous-rules"]
        for item in deferredHostExceptions {
            var key = item.key
            if !Self.hostOrParent(item.host, in: blockedHosts) {
                key.urlFilter = item.hostPrefix
            }
            if seenExceptions.insert(key).inserted {
                exceptions.append(Self.makeNetworkRule(key, action: exceptionAction))
            }
        }
        let pageExceptions: [Rule] = pageExceptionURLs.isEmpty ? [] : [[
            "trigger": ["url-filter": "^https?://", "if-top-url": pageExceptionURLs],
            "action": ["type": "ignore-previous-rules"],
        ]]
        plainGeneric = partition.other
        // What is left gets a list of its own, with no conditions at all. WebKit then builds it
        // into a single style sheet once per web content process and hands every document that
        // one sheet. Any condition (an `unless-domain` for the `$generichide` sites, say) makes
        // WebKit evaluate each rule on every load instead, and add its selectors to each page
        // and frame one rule at a time, parsing them afresh. `$generichide` sites are switched
        // off by an `ignore-previous-rules` after them, which only reaches rules in its own list
        // (as AdGuard's Safari converter does it).
        var genericList: [Rule] = []
        for batch in stride(from: 0, to: plainGeneric.count, by: Self.selectorsPerRule) {
            let selectors = plainGeneric[batch..<min(batch + Self.selectorsPerRule, plainGeneric.count)]
            genericList.append(["trigger": ["url-filter": "^https?://"], "action": ["type": "css-display-none", "selector": selectors.joined(separator: ", ")]])
        }
        if !genericList.isEmpty, !hideOff.isEmpty {
            genericList.append(["trigger": ["url-filter": "^https?://", "if-domain": hideOff.sorted().map { "*" + $0 }],
                                "action": ["type": "ignore-previous-rules"]])
        }
        if !genericList.isEmpty, !hideOffTopURLs.isEmpty {
            genericList.append(["trigger": ["url-filter": "^https?://", "if-top-url": hideOffTopURLs],
                                "action": ["type": "ignore-previous-rules"]])
        }
        for entry in complexGeneric.values {
            for batch in stride(from: 0, to: entry.selectors.count, by: Self.selectorsPerRule) {
                let chunk = entry.selectors[batch..<min(batch + Self.selectorsPerRule, entry.selectors.count)]
                cosmetic.append(["trigger": Self.domainTrigger(entry.variant, generic: true),
                                 "action": ["type": "css-display-none", "selector": chunk.joined(separator: ", ")]])
            }
        }
        var resolvedSpecific: [String: (variant: DomainVariant, selectors: [String])] = [:]
        for (_, entry) in specificSelectors.sorted(by: { $0.key < $1.key }) {
            for selector in Set(entry.selectors) where valid.contains(selector) {
                let variants = Self.domainVariants(
                    included: entry.domains, excluded: Set(entry.excluded),
                    exceptions: specificExceptions[selector] ?? []
                )
                for variant in variants {
                    let key = variant.included + "|" + variant.excluded.sorted().joined(separator: "|")
                    resolvedSpecific[key, default: (variant, [])].selectors.append(selector)
                }
            }
        }
        for entry in resolvedSpecific.values {
            let selectors = entry.selectors.sorted()
            for batch in stride(from: 0, to: selectors.count, by: Self.selectorsPerRule) {
                let chunk = selectors[batch..<min(batch + Self.selectorsPerRule, selectors.count)]
                cosmetic.append(["trigger": Self.domainTrigger(entry.variant, generic: false),
                                 "action": ["type": "css-display-none", "selector": chunk.joined(separator: ", ")]])
            }
        }

        // Every list carries all exceptions (they only cancel rules in their own list); blocks and
        // element hiding are shared out. Order: blocks with excluded subdomains (`scopedBlocks`),
        // hiding, blocks, exceptions, important, page exceptions.
        let tail = exceptions.count + important.count + pageExceptions.count
        let room = max(10_000, Self.rulesPerList - tail)
        let shared = scopedBlocks + cosmetic + blocks
        var lists: [String] = []
        var total = 0
        if !genericList.isEmpty {
            // Pages with a `$document` exception get no hiding either.
            let list = genericList + pageExceptions
            let json: String? = autoreleasepool {
                guard let data = try? JSONSerialization.data(withJSONObject: list) else { return nil }
                return String(data: data, encoding: .utf8)
            }
            if let json {
                lists.append(json)
                total += list.count
            }
        }
        var start = 0
        repeat {
            let chunk = shared[start..<min(start + room, shared.count)]
            let list = Array(chunk) + exceptions + important + pageExceptions
            // WebKit refuses an empty list (only generic hiding, which has its own, was given).
            let json: String? = list.isEmpty ? nil : autoreleasepool {
                guard let data = try? JSONSerialization.data(withJSONObject: list) else { return nil }
                return String(data: data, encoding: .utf8)
            }
            if let json {
                lists.append(json)
                total += list.count
            }
            start += room
        } while start < shared.count
        stats.lists = lists
        stats.webkitRules = total
        return stats
    }
}
