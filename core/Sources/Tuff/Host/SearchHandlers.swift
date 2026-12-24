import Foundation

@MainActor
enum CoreHandlers {
    static let basics: [String: CoreServer.Handler] = [
        "ping": { _ in "pong" },
        /// What the app's settings mean for the core.
        "host.settings": { p in
            HostState.shared.update { settings in
                settings.savesHistory = p.bool("savesHistory", or: settings.savesHistory)
                settings.includesOpenTabs = p.bool("includesOpenTabs", or: settings.includesOpenTabs)
            }
            return nil
        },
        /// The site each host belongs to: "mail.google.com" → "google.com".
        "sites.names": { p in
            Dictionary(p.strings("hosts").map { ($0, PublicSuffix.registrableDomain(of: $0) ?? $0) }, uniquingKeysWith: { a, _ in a })
        },
        "host.save": { _ in saveEverything(); return nil },
    ]

    /// Everything still waiting to be written goes to disk now.
    static func saveEverything() {
        HistoryStore.shared.saveNow(synchronously: true)
        BookmarkStore.shared.saveNow(synchronously: true)
        PasswordStore.shared.flush()
        AutofillStore.shared.flush()
    }

    // MARK: The command bar

    private static func engine(_ p: Params) -> (engine: SearchEngine, template: String) {
        (SearchEngine(rawValue: p.text("engine")) ?? .google, p.text("template"))
    }

    static let search: [String: CoreServer.Handler] = [
        "links.tracking": { _ in
            ["prefixes": TrackingParameters.globalPrefixes, "names": Array(TrackingParameters.globalExact),
             "hosts": TrackingParameters.hostSpecific.map { ["host": $0.suffix, "names": Array($0.params)] as [String: Any] }] as [String: Any]
        },
        "search.engines": { _ in SearchEngine.allCases.map { ["id": $0.rawValue, "label": $0.label, "suggests": $0.suggestURL(for: "a") != nil] } },
        /// The address that typed text names, or a search for it. A bang in it wins.
        "search.resolve": { p in
            let (engine, template) = engine(p)
            let input = try p.string("text")
            if p.bool("bangs", or: true), let match = BangStore.shared.match(input), let url = match.url { return url.absoluteString }
            return AddressResolver.resolve(input) { engine.searchURL(for: $0, customTemplate: template) }.absoluteString
        },
        "search.url": { p in
            let (engine, template) = engine(p)
            return engine.searchURL(for: try p.string("query"), customTemplate: template).absoluteString
        },
        "search.validTemplate": { p in SearchEngine.isValidTemplate(p.text("template")) },
        /// A bang finished with a space at the start of the text ("!yt "): it becomes a chip.
        "search.leadingBang": { p in
            guard let token = BangStore.shared.leadingToken(p.text("text")) else { return nil }
            return bang(token.bang).merging(["rest": token.rest]) { $1 }
        },
        "search.prepare": { _ in
            BangStore.shared.prepare()
            HistoryStore.shared.ensureLoaded()
            return nil
        },
        "search.suggest": suggest,
        "bangs.custom": { _ in BangStore.shared.customBangs.map(bang) },
        "bangs.save": { p in
            BangStore.shared.saveCustomBang(trigger: p.text("trigger"), name: p.text("name"), template: p.text("template"),
                                            replacing: p["replacing"] as? String).map(bang)
        },
        "bangs.remove": { p in BangStore.shared.removeCustomBang(trigger: try p.string("trigger")); return nil },
        "bangs.find": { p in BangStore.shared.bang(for: p.text("trigger")).map(bang) },
        "bangs.update": { _ in BangStore.shared.update(); return nil },
        "bangs.status": { _ in
            ["count": BangStore.shared.count, "updating": BangStore.shared.isUpdating,
             "updated": json(BangStore.shared.updated?.timeIntervalSince1970), "error": json(BangStore.shared.lastError)]
        },
    ]

    private static func bang(_ bang: Bang) -> [String: Any] {
        ["trigger": bang.trigger, "name": bang.name, "template": bang.template, "domain": bang.domain]
    }

    /// What the command bar shows for typed text, in the order the Mac's does (`CommandBarView.refresh`), apart from what the
    /// app knows itself: its commands, open tabs, archived tabs and own pages.
    private static func suggest(_ p: Params) async throws -> Any? {
        let (engine, template) = engine(p)
        let input = p.text("text"), profile = try p.uuid("profile")
        let usesHistory = p.bool("history", or: true)
        let chip = (p["chip"] as? String).flatMap { BangStore.shared.bang(for: $0) }
        let match = chip.map { BangMatch(bang: $0, query: input.trimmed, position: .leading) }
            ?? (p.bool("bangs", or: true) ? BangStore.shared.match(input) : nil)
        let query = (match?.query ?? input).trimmed
        var items: [[String: Any]] = []
        var out: [String: Any] = ["query": query]
        func add(_ kind: String, _ id: String, _ title: String, _ subtitle: String, url: URL? = nil, value: String? = nil) {
            var item: [String: Any] = ["kind": kind, "id": id, "title": title, "subtitle": subtitle]
            if let url { item["url"] = url.absoluteString }
            if let value { item["value"] = value }
            items.append(item)
        }

        if match == nil, query.isEmpty {
            if usesHistory {
                for site in HistoryStore.shared.topSites(limit: 8, profileID: profile) {
                    guard let address = site["url"] as? String, let url = URL(string: address) else { continue }
                    let title = (site["title"] as? String)?.trimmed ?? ""
                    add("history", "history:" + address, title.isEmpty ? url.displayHost : title, "Top Site", url: url)
                }
            }
            out["items"] = items
            return out
        }

        // Inline completion: only while typing forwards, and not over a bang.
        var completed: String?
        if match == nil, usesHistory, p.bool("completes", or: true), input == input.trimmed {
            completed = HistoryStore.shared.hostCompletion(for: input, profileID: profile)
        }
        if let completed { out["completion"] = completed }

        if match == nil, let result = CommandBarCalculator.evaluate(query) {
            add("copy", "calc:" + result.copyValue, "= " + result.formatted, result.subtitle, value: result.copyValue)
        }
        if let match {
            out["bang"] = bang(match.bang).merging(["trailing": match.position == .trailing]) { $1 }
            if query.isEmpty, let home = match.bang.homeURL {
                add("go", "go:" + home.absoluteString, match.bang.name, match.bang.domain, url: home)
                out["items"] = items
                return out
            }
            add("search", "bang:" + query, query, "Search " + match.bang.name, url: match.bang.url(for: query))
        } else {
            let text = completed ?? query
            let search = engine.searchURL(for: text, customTemplate: template)
            let resolved = AddressResolver.resolve(text) { engine.searchURL(for: $0, customTemplate: template) }
            if resolved == search, completed == nil {
                add("search", "search:" + query, query, "Search \(engine == .custom ? "the web" : engine.label)", url: resolved)
            } else {
                add("go", "go:" + resolved.absoluteString, text, "Open", url: resolved)
            }
        }
        out["first"] = items.count  // The app's own commands and tabs go in after these.

        var seen = Set<String>()
        if p.bool("bookmarks", or: true) {
            for bookmark in BookmarkStore.shared.search(query, limit: 3, profile: profile) {
                guard let url = bookmark.url, seen.insert(url.absoluteString).inserted else { continue }
                add("bookmark", "bookmark:" + url.absoluteString, bookmark.displayTitle, "Bookmark · " + place(url), url: url)
            }
        }
        if usesHistory {
            for entry in HistoryStore.shared.search(query, limit: 3, profileID: profile) where seen.insert(entry.url.absoluteString).inserted {
                add("history", "history:" + entry.url.absoluteString, entry.title.isEmpty ? entry.url.displayHost : entry.title,
                    place(entry.url), url: entry.url)
            }
        }
        out["items"] = items
        // The search engine's own suggestions the app fetches itself, when the text may be sent at all.
        if match == nil, query.count >= 2, SearchSuggestions.mayAsk(for: query), let url = engine.suggestURL(for: query) {
            out["suggestURL"] = url.absoluteString
        }
        return out
    }

    private static func place(_ url: URL) -> String { url.displayHost + (url.path.count > 1 ? url.path : "") }
}
