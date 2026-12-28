import WebKit

/// A session's `declarativeNetRequest` rules to block or allow requests that WebKit gets wrong. It refuses a
/// `regexFilter` with `a|b` in it, and every other rule of the call with it. The ones it takes it applies in every tab,
/// whatever their `tabIds` or `excludedTabIds`, and on every site, whatever their `requestDomains`. `ExtensionCompat`
/// picks them out, and Tuff makes content rule lists of its own for just the tabs they're about.
///
/// A rule for requests in no tab (`tabIds: [-1]`: a site's service worker) is kept but does nothing, as nothing says
/// which list such a request goes by.
final class ExtensionTabRules {
    static let shared = ExtensionTabRules()

    struct Rule {
        let raw: [String: Any]
        let id: Int
        let priority: Int
        let blocks: Bool
        let patterns: [String]
        let caseSensitive: Bool
        /// WebKit's names for the kinds of request it's for.
        let types: [String]
        let domains: [String]?
        let excludedDomains: [String]
        /// The tabs it's for, or not for.
        var tabs: [Weak]?
        var excludedTabs: [Weak] = []

        struct Weak { weak var tab: AnyObject? }

        func applies(to tab: AnyObject) -> Bool {
            tabs?.contains { $0.tab === tab } ?? true && !excludedTabs.contains { $0.tab === tab }
        }
    }

    private var rules: [String: [Rule]] = [:]
    /// Lists by their source: Claude changes which tabs its rules are for all the time, but not the rules.
    private var compiled: [String: WKContentRuleList] = [:]
    private var given = NSMapTable<WKUserContentController, NSArray>.weakToStrongObjects()
    private var generation = 0
    private var waiting: [(Error?) -> Void] = []

    // MARK: An extension's rules

    /// Changes an extension's rules, all or none: those with the IDs go, then the new ones are added. A rule's `tabs` /
    /// `excludedTabs` are places in the window, as the shim gives them. `done` is called once the tabs have them.
    func update(extensionID: String, remove: [Int], add: [[String: Any]], done: @escaping (Error?) -> Void) {
        let before = rules[extensionID], gone = Set(remove)
        var kept = (before ?? []).filter { !gone.contains($0.id) }
        do {
            for entry in add {
                guard let raw = entry["rule"] as? [String: Any] else { throw ExtensionAPISupport.APIError("Invalid rule.") }
                var rule = try Self.rule(raw)
                rule.tabs = Self.places(entry["tabs"])
                rule.excludedTabs = Self.places(entry["excludedTabs"]) ?? []
                guard !kept.contains(where: { $0.id == rule.id }) else { throw ExtensionAPISupport.APIError("Rule with id \(rule.id) does not have a unique ID.") }
                kept.append(rule)
            }
            _ = try Self.lists(for: kept)
        } catch { return done(error) }
        guard before != nil || !kept.isEmpty else { return done(nil) }
        rules[extensionID] = kept.isEmpty ? nil : kept
        refresh { [weak self] error in
            // A list WebKit won't have: as if it had never been asked.
            if error != nil { self?.rules[extensionID] = before; self?.refresh { _ in } }
            done(error)
        }
    }

    func list(extensionID: String) -> [[String: Any]] { (rules[extensionID] ?? []).map(\.raw) }

    func extensionUnloaded(_ id: String) {
        guard rules.removeValue(forKey: id) != nil else { return }
        refresh { _ in }
    }

    private static func places(_ value: Any?) -> [Rule.Weak]? {
        (value as? [Int])?.compactMap { try? ExtensionEventHost.page(at: $0).tab }.map { Rule.Weak(tab: $0 as AnyObject) }
    }

    // MARK: Tabs

    /// A tab has a new web view, which hasn't loaded anything yet.
    func webViewMade(_ webView: WKWebView, for tab: any WKWebExtensionTab) {
        guard !rules.isEmpty else { return }
        let sources = sources(for: tab as AnyObject)
        guard !sources.isEmpty else { return }
        let lists = sources.compactMap { compiled[$0] }
        guard lists.count == sources.count else { return refresh { _ in } }
        let controller = webView.configuration.userContentController
        give((given.object(forKey: controller) as? [WKContentRuleList] ?? []) + lists, to: controller)
    }

    private func sources(for tab: AnyObject) -> [String] {
        rules.values.flatMap { all in (try? Self.lists(for: all.filter { $0.applies(to: tab) })) ?? [] }
    }

    /// Brings every tab's lists in line with the rules.
    private func refresh(_ done: @escaping (Error?) -> Void) {
        generation += 1
        waiting.append(done)
        let started = generation
        var wanted: [(controller: WKUserContentController, sources: [String])] = []
        for page in ExtensionEventHost.webPages {
            guard let controller = page.webView?.configuration.userContentController, let tab = page.tab else { continue }
            let sources = sources(for: tab as AnyObject)
            // A pop-up may share its opener's.
            if let index = wanted.firstIndex(where: { $0.controller === controller }) { wanted[index].sources += sources } else { wanted.append((controller, sources)) }
        }
        let needed = Set(wanted.flatMap(\.sources)), group = DispatchGroup()
        var failure: Error?
        for source in needed where compiled[source] == nil {
            group.enter()
            let name = "tuff-tab-rules-" + UUID().uuidString, store = WKContentRuleListStore.default()
            guard let store else { group.leave(); continue }
            store.compileContentRuleList(forIdentifier: name, encodedContentRuleList: source) { list, error in
                DispatchQueue.main.async {
                    if let list { self.compiled[source] = list } else { failure = error ?? ExtensionAPISupport.APIError("The rules can’t be used.") }
                    // It's of no use to another run.
                    store.removeContentRuleList(forIdentifier: name) { _ in }
                    group.leave()
                }
            }
        }
        let finish = {
            // Rules changed meanwhile: whoever changed them sees to it.
            guard self.generation == started else { return }
            if failure == nil {
                for (controller, sources) in wanted { self.give(Set(sources).compactMap { self.compiled[$0] }, to: controller) }
                self.compiled = self.compiled.filter { needed.contains($0.key) }
            }
            let waiting = self.waiting
            self.waiting = []
            waiting.forEach { $0(failure) }
        }
        if needed.allSatisfy({ compiled[$0] != nil }) { finish() } else { group.notify(queue: .main, execute: finish) }
    }

    private func give(_ lists: [WKContentRuleList], to controller: WKUserContentController) {
        let have = given.object(forKey: controller) as? [WKContentRuleList] ?? []
        for list in lists where !have.contains(where: { $0 === list }) { controller.add(list) }
        for list in have where !lists.contains(where: { $0 === list }) { controller.remove(list) }
        given.setObject(lists.isEmpty ? nil : lists as NSArray, forKey: controller)
    }

    // MARK: Making lists of them

    static func rule(_ raw: [String: Any]) throws -> Rule {
        guard let id = raw["id"] as? Int, let condition = raw["condition"] as? [String: Any], let pattern = condition["regexFilter"] as? String,
              let action = (raw["action"] as? [String: Any])?["type"] as? String, ["block", "allow"].contains(action)
        else { throw ExtensionAPISupport.APIError("Invalid rule.") }
        guard let patterns = RuleExpression.simple(pattern) else {
            throw ExtensionAPISupport.APIError("Rule with id \(id) is invalid. `regexFilter` is not a supported regular expression.")
        }
        let domains = (condition["requestDomains"] as? [String])?.map { $0.lowercased() }
        let excluded = (condition["excludedRequestDomains"] as? [String] ?? []).map { $0.lowercased() }
        guard ((domains ?? []) + excluded).allSatisfy({ $0.range(of: "^[a-z0-9.-]+$", options: .regularExpression) != nil }) else {
            throw ExtensionAPISupport.APIError("Rule with id \(id) is invalid. It has a domain that isn’t one.")
        }
        // Chrome: a rule that names no kinds is for all but the page itself.
        let named = condition["resourceTypes"] as? [String], without = condition["excludedResourceTypes"] as? [String]
        let types = named ?? kinds.map(\.key).filter { without?.contains($0) == false || (without == nil && $0 != "main_frame") }
        return Rule(raw: raw, id: id, priority: raw["priority"] as? Int ?? 1, blocks: action == "block", patterns: patterns,
                    caseSensitive: condition["isUrlFilterCaseSensitive"] as? Bool ?? false,
                    types: Set(types.compactMap { kinds[$0] }).sorted(), domains: domains, excludedDomains: excluded)
    }

    private static let kinds = [
        "main_frame": "top-document", "sub_frame": "child-document", "stylesheet": "style-sheet", "script": "script", "image": "image", "font": "font",
        "xmlhttprequest": "fetch", "ping": "ping", "csp_report": "csp-report", "media": "media", "websocket": "websocket", "other": "other",
    ]

    /// The rules of one tab as content rule lists (JSON), for WebKit to block what any of them does.
    ///
    /// WebKit can't tie an expression to the domain a request goes to, but in a list what comes later wins. So a rule
    /// with `requestDomains` is followed by one that lets requests to every other domain go. For one that allows,
    /// "blocked, unless it's A on D" is "blocked, unless it's A" and "blocked, unless it's on D": two lists.
    static func lists(for rules: [Rule]) throws -> [String] {
        let allowing = rules.filter { !$0.blocks && !$0.types.isEmpty }
        struct Kind: Hashable { let domains: [String]?, excluded: [String], allowing: [Int] }
        var groups: [Kind: [Rule]] = [:]
        for rule in rules where rule.blocks && !rule.types.isEmpty {
            groups[Kind(domains: rule.domains?.sorted(), excluded: rule.excludedDomains.sorted(),
                        allowing: allowing.indices.filter { allowing[$0].priority >= rule.priority }), default: []].append(rule)
        }
        func isIn(_ domain: String, _ domains: [String]) -> Bool { domains.contains { domain == $0 || domain.hasSuffix("." + $0) } }
        var result: [String] = []
        for (kind, blocking) in groups {
            var list = blocking.flatMap { entries($0, "block") }
            if let domains = kind.domains { list += outside(domains).map(letGo) }
            list += kind.excluded.map { letGo(inside($0)) }
            var tied: [[String]: [Rule]] = [:]
            for rule in kind.allowing.map({ allowing[$0] }) {
                guard rule.excludedDomains.isEmpty else { throw ExtensionAPISupport.APIError("Rule with id \(rule.id) is invalid. `excludedRequestDomains` isn’t supported here.") }
                if let domains = rule.domains, !(kind.domains?.allSatisfy { isIn($0, domains) } ?? false) {
                    tied[domains.sorted(), default: []].append(rule)
                } else {
                    list += entries(rule, "ignore-previous-rules")
                }
            }
            guard tied.count <= 4 else { throw ExtensionAPISupport.APIError("Too many rules that allow requests to different domains.") }
            var lists = [list]
            for (domains, rules) in tied.sorted(by: { $0.key.lexicographicallyPrecedes($1.key) }) {
                lists = lists.flatMap { [$0 + rules.flatMap { entries($0, "ignore-previous-rules") }, $0 + domains.map { letGo(inside($0)) }] }
            }
            for list in lists {
                // `data:` and the like go to no server, so rules aren't about them.
                let data = try JSONSerialization.data(withJSONObject: list + [letGo("^[^:]+:[^/]")], options: [.sortedKeys, .withoutEscapingSlashes])
                result.append(String(decoding: data, as: UTF8.self))
            }
        }
        return result.sorted()
    }

    private static func entries(_ rule: Rule, _ action: String) -> [[String: Any]] {
        rule.patterns.map {
            ["trigger": ["url-filter": $0, "url-filter-is-case-sensitive": rule.caseSensitive, "resource-type": rule.types] as [String: Any], "action": ["type": action]]
        }
    }

    private static func letGo(_ pattern: String) -> [String: Any] {
        ["trigger": ["url-filter": pattern], "action": ["type": "ignore-previous-rules"]]
    }

    private static let end = "(:[0-9]*)?[/?#]"

    /// Matches addresses on the domain or one below it.
    static func inside(_ domain: String) -> String {
        "^[^:]+://([^/?#]*[.@])?" + domain.replacingOccurrences(of: ".", with: "\\.") + end
    }

    /// Expressions of which one matches any address on none of the domains. They go from the end of the host's name to
    /// where it stops being like a domain's: `[^m]`, `[^o]m`, `[^c]om`… for `.com`. (`[` starts an IPv6 address.)
    static func outside(_ domains: [String]) -> [String] {
        var next: [String: Set<Character>] = [:]
        for domain in domains {
            var rest = ""
            for character in domain.reversed() {
                next[rest, default: []].insert(character)
                rest = String(character) + rest
            }
        }
        return ["^[^:]+://([^/?#]*@)?\\["] + Set(next.keys).union(domains).sorted().flatMap { rest -> [String] in
            let isDomain = domains.contains(rest)
            // One of the domains is below another.
            if domains.contains(where: { rest.hasSuffix("." + $0) }) { return [] }
            var except = next[rest] ?? []
            if isDomain { except.insert(".") }
            let name = rest.replacingOccurrences(of: ".", with: "\\.") + end
            let letters = except.subtracting(["-", "."]).sorted().map(String.init).joined() + (except.contains(".") ? "." : "")
            let differs = "^[^:]+://([^/?#]*@)?[^/?#@:]*[^/?#@:" + letters + (except.contains("-") ? "-" : "") + "]" + name
            return isDomain || rest.isEmpty ? [differs] : [differs, "^[^:]+://([^/?#]*@)?" + name]
        }
    }
}

/// Regular expressions made simple enough for WebKit's content rules, which have no `a|b`, `{2,3}` or `\d`.
enum RuleExpression {
    /// Expressions that together match what this one does, or nil if there are none, or too many.
    static func simple(_ pattern: String) -> [String]? {
        var parser = Parser(rest: Array(pattern))
        guard let all = parser.alternatives(), parser.rest.isEmpty else { return nil }
        // `^` and `$` only work at the very ends.
        guard all.allSatisfy({ each in
            !each.dropFirst().contains("^") && !each.dropLast().contains("$")
        }) else { return nil }
        var seen = Set<String>()
        // One that matches nothing in particular matches every address.
        return all.map { $0.isEmpty ? ".*" : $0.joined() }.filter { seen.insert($0).inserted }
    }

    private static let most = 200

    /// An expression as its pieces: a character or class, one of those or a group with `*`, `+` or `?`, or `^` / `$`.
    private typealias Pieces = [String]

    private struct Parser {
        var rest: [Character]

        private mutating func take(_ character: Character) -> Bool {
            guard rest.first == character else { return false }
            rest.removeFirst()
            return true
        }

        mutating func alternatives() -> [Pieces]? {
            var all: [Pieces] = []
            repeat {
                guard let some = sequence() else { return nil }
                all += some
                if all.count > most { return nil }
            } while take("|")
            return all
        }

        private mutating func sequence() -> [Pieces]? {
            var all: [Pieces] = [[]]
            while let first = rest.first, first != "|", first != ")" {
                guard let some = atom(), let repeated = quantified(some), all.count * repeated.count <= most else { return nil }
                all = all.flatMap { start in repeated.map { start + $0 } }
            }
            return all
        }

        private mutating func atom() -> [Pieces]? {
            let character = rest.removeFirst()
            guard character.isASCII else { return nil }
            switch character {
            case "(":
                if take("?") { guard take(":") else { return nil } }
                guard let inner = alternatives(), take(")") else { return nil }
                return inner
            case "[": return set().map { [[$0]] }
            case "\\":
                guard let escaped = rest.first, escaped.isASCII else { return nil }
                rest.removeFirst()
                if let set = Self.sets[escaped] { return [["[" + set + "]"]] }
                if let set = Self.sets[Character(escaped.lowercased())] { return [["[^" + set + "]"]] }
                // `\b`, `\1`, `\x41`…
                return escaped.isLetter || escaped.isNumber ? nil : [["\\" + String(escaped)]]
            case "*", "+", "?": return nil
            case "{", "}", "]": return [["\\" + String(character)]]
            default: return [[String(character)]]
            }
        }

        private static let sets: [Character: String] = ["d": "0-9", "w": "A-Za-z0-9_", "s": " \\t\\n\\r\\f"]

        private mutating func set() -> String? {
            var text = "["
            if take("^") { text += "^" }
            guard rest.first != "]" else { return nil }
            while let character = rest.first {
                rest.removeFirst()
                guard character.isASCII else { return nil }
                if character == "]" { return text + "]" }
                if character == "\\" {
                    guard let escaped = rest.first, escaped.isASCII else { return nil }
                    rest.removeFirst()
                    if let set = Self.sets[escaped] { text += set } else if escaped.isLetter || escaped.isNumber { return nil } else { text += "\\" + String(escaped) }
                } else {
                    // `[[:alpha:]]`
                    if character == "[", rest.first == ":" { return nil }
                    text.append(character)
                }
            }
            return nil
        }

        private mutating func quantified(_ all: [Pieces]) -> [Pieces]? {
            var least = 1, most: Int? = 1
            if take("*") { (least, most) = (0, nil) } else if take("+") { most = nil } else if take("?") { least = 0 } else if let counts = counts() {
                (least, most) = counts
            } else { return all }
            // Lazy or not, it matches the same.
            _ = take("?")
            guard !["*", "+", "?"].contains(rest.first), all.allSatisfy({ !$0.contains("^") && !$0.contains("$") }) else { return nil }
            func times(_ count: Int) -> [Pieces]? {
                var result: [Pieces] = [[]]
                for _ in 0..<count {
                    guard result.count * all.count <= RuleExpression.most, (result.first?.count ?? 0) < 1000 else { return nil }
                    result = result.flatMap { start in all.map { start + $0 } }
                }
                return result
            }
            if let most {
                if least == 0, most == 1, all.count == 1 { return [[Self.group(all[0], "?")]] }
                guard most >= least, most <= 100 else { return nil }
                var result: [Pieces] = []
                for count in least...most {
                    guard let some = times(count) else { return nil }
                    result += some
                    if result.count > RuleExpression.most { return nil }
                }
                return result
            }
            // `(a|bc)*` would need an expression for every number of times.
            guard all.count == 1, least <= 100 else { return nil }
            if least == 0 { return [[Self.group(all[0], "*")]] }
            return times(least - 1).map { $0.map { $0 + [Self.group(all[0], "+")] } }
        }

        private static func group(_ pieces: Pieces, _ quantifier: String) -> String {
            if pieces.isEmpty { return "" }
            let text = pieces.joined()
            let isOne = pieces.count == 1 && (text.count == 1 || (text.first == "\\" && text.count == 2) || (text.first == "[" && text.last == "]"))
            return (isOne ? text : "(" + text + ")") + quantifier
        }

        /// `{2}`, `{2,}` or `{2,3}`; any other `{` stands for itself.
        private mutating func counts() -> (Int, Int?)? {
            guard rest.first == "{", let close = rest.firstIndex(of: "}") else { return nil }
            let parts = String(rest[1..<close]).split(separator: ",", omittingEmptySubsequences: false)
            guard let least = parts.first.flatMap({ Int($0) }), least >= 0, parts.count <= 2 else { return nil }
            if parts.count == 2, !parts[1].isEmpty, Int(parts[1]) == nil { return nil }
            rest.removeSubrange(0...close)
            return (least, parts.count == 1 ? least : Int(parts[1]))
        }
    }
}
