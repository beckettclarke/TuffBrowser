import WebKit

/// `declarativeNetRequest` session rules that send a page elsewhere by a regular expression. WebKit refuses most
/// expressions (`(?:a|b)`, say), and with them userscript managers' "install this script" page, so Tuff applies these
/// itself as a tab is about to go somewhere. `ExtensionCompat` picks them out; every other rule stays WebKit's.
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
        /// The tabs it's for, or not for.
        var tabs: [Weak]?
        var excludedTabs: [Weak]

        struct Weak { weak var tab: AnyObject? }
    }

    private var rules: [String: [Rule]] = [:]

    /// Changes an extension's rules, all or none: those with the IDs go, then the new ones are added. A rule's
    /// `tabs` / `excludedTabs` are places in the window, as the shim gives them.
    func update(extensionID: String, remove: [Int], add: [[String: Any]]) throws {
        let gone = Set(remove)
        var kept = (rules[extensionID] ?? []).filter { !gone.contains($0.id) }
        for entry in add {
            guard let raw = entry["rule"] as? [String: Any], let rule = Self.rule(raw, tabs: entry["tabs"], excludedTabs: entry["excludedTabs"]) else {
                throw ExtensionAPISupport.APIError("Tuff can’t use the rule.")
            }
            guard !kept.contains(where: { $0.id == rule.id }) else { throw ExtensionAPISupport.APIError("Rule with id \(rule.id) does not have a unique ID.") }
            kept.append(rule)
        }
        rules[extensionID] = kept.isEmpty ? nil : kept
    }

    func list(extensionID: String) -> [[String: Any]] { (rules[extensionID] ?? []).map(\.raw) }

    func extensionUnloaded(_ id: String) { rules[id] = nil }

    private static func rule(_ raw: [String: Any], tabs: Any?, excludedTabs: Any?) -> Rule? {
        guard let id = raw["id"] as? Int, let condition = raw["condition"] as? [String: Any], let pattern = condition["regexFilter"] as? String,
              let redirect = (raw["action"] as? [String: Any])?["redirect"] as? [String: Any],
              let expression = try? NSRegularExpression(pattern: pattern, options: condition["isUrlFilterCaseSensitive"] as? Bool == true ? [] : .caseInsensitive)
        else { return nil }
        func places(_ value: Any?) -> [Rule.Weak]? {
            (value as? [Int])?.compactMap { try? ExtensionEventHost.page(at: $0).tab }.map { Rule.Weak(tab: $0 as AnyObject) }
        }
        return Rule(raw: raw, id: id, priority: raw["priority"] as? Int ?? 1, expression: expression,
                    requestDomains: condition["requestDomains"] as? [String], excludedDomains: condition["excludedRequestDomains"] as? [String] ?? [],
                    redirect: redirect, tabs: places(tabs), excludedTabs: places(excludedTabs) ?? [])
    }

    /// Where an extension wants a page's load to go instead. Only an extension with access to the site has a say.
    func destination(for request: URLRequest, in tab: (any WKWebExtensionTab)?) -> URL? {
        guard !rules.isEmpty, let url = request.url, url.scheme?.lowercased().hasPrefix("http") == true, request.httpMethod ?? "GET" == "GET" else { return nil }
        var best: (priority: Int, url: URL)?
        for (id, list) in rules {
            guard let context = ExtensionManager.shared.contexts[id], context.hasAccess(to: url, in: tab) else { continue }
            for rule in list where rule.priority > best?.priority ?? 0 {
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
