import WebKit

/// `declarativeNetRequest` rules that send a page elsewhere by a regular expression. WebKit refuses most
/// expressions (`(?:a|b)`, say), and with them userscript managers' "install this script" page, so Tuff applies these
/// itself as a tab is about to go somewhere, or, for a rule about the answer's headers, as the answer comes in.
/// `ExtensionCompat` picks them out; every other rule stays WebKit's.
final class ExtensionPageRedirects {
    static let shared = ExtensionPageRedirects()

    struct Rule {
        let raw: [String: Any]
        let id: Int
        let priority: Int
        let expression: NSRegularExpression
        let requestDomains: [String]?
        let excludedDomains: [String]
        let redirect: [String: Any]
        /// One of `updateDynamicRules`, which stay until they're removed, unlike a session's.
        let dynamic: Bool
        let headers: [Header]?, excludedHeaders: [Header]
        /// The tabs it's for, or not for.
        var tabs: [Weak]?
        var excludedTabs: [Weak]

        struct Weak { weak var tab: AnyObject? }

        /// A header the answer has, with one of `values` (`*` and `?` stand for anything) and none of `excluded`.
        struct Header {
            let name: String
            let values: [String]?, excluded: [String]

            init?(_ raw: [String: Any]) {
                guard let name = raw["header"] as? String else { return nil }
                self.name = name
                values = raw["values"] as? [String]
                excluded = raw["excludedValues"] as? [String] ?? []
            }

            func matches(_ response: HTTPURLResponse) -> Bool {
                guard let value = response.value(forHTTPHeaderField: name) else { return false }
                func fits(_ pattern: String) -> Bool {
                    let expression = NSRegularExpression.escapedPattern(for: pattern).replacingOccurrences(of: "\\*", with: ".*").replacingOccurrences(of: "\\?", with: ".")
                    return value.range(of: "^(?:\(expression))$", options: [.regularExpression, .caseInsensitive]) != nil
                }
                return values?.contains(where: fits) ?? true && !excluded.contains(where: fits)
            }
        }

        var needsResponse: Bool { headers != nil || !excludedHeaders.isEmpty }
    }

    private var rules: [String: [Rule]] = [:]
    private let file: URL

    init(file: URL = Paths.appSupport.appendingPathComponent("extension-redirects.json")) {
        self.file = file
        // Extension ID -> its dynamic rules, each as JSON.
        for (id, saved) in DataFile.load([String: [String]].self, from: file).value ?? [:] {
            rules[id] = saved.compactMap { text in
                ((try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]).flatMap { Self.rule($0, dynamic: true, tabs: nil, excludedTabs: nil) }
            }
        }
    }

    private func save() {
        let saved = rules.compactMapValues { list in
            let texts = list.filter(\.dynamic).compactMap { rule in
                (try? JSONSerialization.data(withJSONObject: rule.raw, options: [.sortedKeys])).map { String(decoding: $0, as: UTF8.self) }
            }
            return texts.isEmpty ? nil : texts
        }
        if saved.isEmpty { try? FileManager.default.removeItem(at: file); return }
        try? JSONEncoder().encode(saved).write(to: file, options: .atomic)
    }

    /// Changes an extension's rules, all or none: those with the IDs go, then the new ones are added. A rule's
    /// `tabs` / `excludedTabs` are places in the window, as the shim gives them.
    func update(extensionID: String, dynamic: Bool = false, remove: [Int], add: [[String: Any]]) throws {
        let gone = Set(remove)
        var kept = (rules[extensionID] ?? []).filter { $0.dynamic != dynamic || !gone.contains($0.id) }
        for entry in add {
            guard let raw = entry["rule"] as? [String: Any], let rule = Self.rule(raw, dynamic: dynamic, tabs: entry["tabs"], excludedTabs: entry["excludedTabs"]) else {
                throw ExtensionAPISupport.APIError("Tuff can’t use the rule.")
            }
            guard !kept.contains(where: { $0.dynamic == dynamic && $0.id == rule.id }) else { throw ExtensionAPISupport.APIError("Rule with id \(rule.id) does not have a unique ID.") }
            kept.append(rule)
        }
        rules[extensionID] = kept.isEmpty ? nil : kept
        if dynamic { save() }
    }

    func list(extensionID: String, dynamic: Bool = false) -> [[String: Any]] {
        (rules[extensionID] ?? []).filter { $0.dynamic == dynamic }.map(\.raw)
    }

    /// A session's rules go with it; the dynamic ones do nothing while the extension isn't running.
    func extensionUnloaded(_ id: String) { rules[id]?.removeAll { !$0.dynamic } }

    func extensionUninstalled(_ id: String) {
        guard rules.removeValue(forKey: id) != nil else { return }
        save()
    }

    private static func rule(_ raw: [String: Any], dynamic: Bool, tabs: Any?, excludedTabs: Any?) -> Rule? {
        guard let id = raw["id"] as? Int, let condition = raw["condition"] as? [String: Any], let pattern = condition["regexFilter"] as? String,
              let redirect = (raw["action"] as? [String: Any])?["redirect"] as? [String: Any],
              let expression = try? NSRegularExpression(pattern: pattern, options: condition["isUrlFilterCaseSensitive"] as? Bool == true ? [] : .caseInsensitive)
        else { return nil }
        func places(_ value: Any?) -> [Rule.Weak]? {
            (value as? [Int])?.compactMap { try? ExtensionEventHost.page(at: $0).tab }.map { Rule.Weak(tab: $0 as AnyObject) }
        }
        return Rule(raw: raw, id: id, priority: raw["priority"] as? Int ?? 1, expression: expression,
                    requestDomains: condition["requestDomains"] as? [String], excludedDomains: condition["excludedRequestDomains"] as? [String] ?? [],
                    redirect: redirect, dynamic: dynamic,
                    headers: (condition["responseHeaders"] as? [[String: Any]])?.compactMap(Rule.Header.init),
                    excludedHeaders: (condition["excludedResponseHeaders"] as? [[String: Any]])?.compactMap(Rule.Header.init) ?? [],
                    tabs: places(tabs), excludedTabs: places(excludedTabs) ?? [])
    }

    /// Where an extension wants a page's load to go instead. Only an extension with access to the site has a say.
    func destination(for request: URLRequest, in tab: (any WKWebExtensionTab)?) -> URL? {
        guard !rules.isEmpty, let url = request.url, url.scheme?.lowercased().hasPrefix("http") == true, request.httpMethod ?? "GET" == "GET" else { return nil }
        return destination(for: url, in: tab) { !$0.needsResponse }
    }

    /// The same once the page's answer is in, for the rules that go by its headers.
    func destination(for response: URLResponse, in tab: (any WKWebExtensionTab)?) -> URL? {
        guard !rules.isEmpty, let response = response as? HTTPURLResponse, let url = response.url else { return nil }
        return destination(for: url, in: tab) { rule in
            rule.needsResponse && rule.headers?.contains { $0.matches(response) } ?? true && !rule.excludedHeaders.contains { $0.matches(response) }
        }
    }

    private func destination(for url: URL, in tab: (any WKWebExtensionTab)?, where applies: (Rule) -> Bool) -> URL? {
        var best: (priority: Int, url: URL)?
        for (id, list) in rules {
            guard let context = ExtensionManager.shared.contexts[id], context.hasAccess(to: url, in: tab) else { continue }
            for rule in list where rule.priority > best?.priority ?? 0 && applies(rule) {
                if let goal = Self.destination(for: url, by: rule, in: tab as AnyObject?, base: context.baseURL), goal != url { best = (rule.priority, goal) }
            }
        }
        return best?.url
    }

    static func destination(for url: URL, by rule: Rule, in tab: AnyObject?, base: URL) -> URL? {
        let host = url.host()?.lowercased() ?? ""
        func covers(_ domains: [String]) -> Bool { domains.contains { host == $0.lowercased() || host.hasSuffix("." + $0.lowercased()) } }
        if let wanted = rule.requestDomains, !covers(wanted) { return nil }
        if covers(rule.excludedDomains) { return nil }
        if let tabs = rule.tabs, !tabs.contains(where: { $0.tab != nil && $0.tab === tab }) { return nil }
        if rule.excludedTabs.contains(where: { $0.tab != nil && $0.tab === tab }) { return nil }
        let address = url.absoluteString as NSString
        guard let match = rule.expression.firstMatch(in: address as String, range: NSRange(location: 0, length: address.length)) else { return nil }
        if let path = rule.redirect["extensionPath"] as? String { return URL(string: path, relativeTo: base)?.absoluteURL }
        var target = rule.redirect["url"] as? String ?? ""
        if let template = rule.redirect["regexSubstitution"] as? String {
            // `\0` is all that matched and `\1` to `\9` its groups. What's around the match stays, as in Chrome.
            var piece = "", escaped = false
            for character in template {
                if escaped, let group = character.wholeNumberValue, group < match.numberOfRanges {
                    let range = match.range(at: group)
                    if range.location != NSNotFound { piece += address.substring(with: range) }
                    escaped = false
                } else if character == "\\", !escaped {
                    escaped = true
                } else {
                    piece.append(character)
                    escaped = false
                }
            }
            target = address.replacingCharacters(in: match.range, with: piece)
        }
        guard let goal = URL(string: target), ["http", "https"].contains(goal.scheme?.lowercased()) || (goal.scheme == base.scheme && goal.host() == base.host()) else { return nil }
        return goal
    }
}
