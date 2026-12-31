import CryptoKit
import Foundation
import Observation
import WebKit

/// Tuff's built-in ad and tracker blocker.
///
/// WebKit can only block a request before it goes out through a content rule list: extension
/// `webRequest` listeners hear about requests after they've been sent, so blockers built on them
/// (full uBlock Origin, most Firefox blockers) can't stop anything. This downloads the standard
/// filter lists, translates them (`FilterListParser`), compiles them with `WKContentRuleListStore`
/// and adds them to every tab. `AdvancedContentBlocker` supplies the maintained uBO Lite scriptlet
/// and procedural-cosmetic rulesets that WebKit's rule lists cannot express. Everything is cached;
/// the lists and advanced rules are refreshed twice a day and recompiled when they change.
final class ContentBlocker {
    static let shared = ContentBlocker()

    struct FilterList {
        let id: String
        let name: String
        let url: URL
        /// Languages (ISO 639-1) whose sites a regional list is for.
        var languages: [String] = []
        /// Who keeps a regional list.
        var source = ""
    }

    /// Roughly uBlock Origin's default selection.
    static let lists: [FilterList] = [
        FilterList(id: "easylist", name: "EasyList", url: URL(string: "https://easylist.to/easylist/easylist.txt")!),
        FilterList(id: "easyprivacy", name: "EasyPrivacy", url: URL(string: "https://easylist.to/easylist/easyprivacy.txt")!),
        FilterList(id: "ublock-filters", name: "uBlock filters – Ads", url: URL(string: "https://ublockorigin.github.io/uAssets/filters/filters.txt")!),
        FilterList(id: "ublock-privacy", name: "uBlock filters – Privacy", url: URL(string: "https://ublockorigin.github.io/uAssets/filters/privacy.txt")!),
        FilterList(id: "ublock-badware", name: "uBlock filters – Badware risks", url: URL(string: "https://ublockorigin.github.io/uAssets/filters/badware.txt")!),
        FilterList(id: "ublock-unbreak", name: "uBlock filters – Unbreak", url: URL(string: "https://ublockorigin.github.io/uAssets/filters/unbreak.txt")!),
        FilterList(id: "ublock-quick-fixes", name: "uBlock filters – Quick fixes", url: URL(string: "https://ublockorigin.github.io/uAssets/filters/quick-fixes.txt")!),
        FilterList(id: "plowe", name: "Peter Lowe’s Ad and tracking server list",
                   url: URL(string: "https://pgl.yoyo.org/adservers/serverlist.php?hostformat=adblockplus&showintro=1&mimetype=plaintext")!),
    ]

    /// Optional cookie-consent / annoyances lists (off by default in Settings → Mods).
    /// Compiled through the exact same `FilterListParser` + `GenericHiding` pipeline so generic
    /// selectors never inflate WebKit's shared stylesheet.
    static let cookieBannerLists: [FilterList] = [
        FilterList(
            id: "ublock-annoyances-cookies",
            name: "uBlock filters – Cookie Notices",
            url: URL(string: "https://ublockorigin.github.io/uAssets/filters/annoyances-cookies.txt")!
        ),
        FilterList(
            id: "easylist-cookies",
            name: "EasyList – Cookie Notices",
            url: URL(string: "https://secure.fanboy.co.nz/fanboy-cookiemonster.txt")!
        ),
    ]

    /// Lists for sites in other languages, off unless the user turns one on (Settings → Privacy).
    /// Each is compiled into lists of its own; its generic hiding by class and id joins the
    /// built-in lists' in the one script (`GenericHiding`). The ones uBlock Origin offers.
    static let regionalLists: [FilterList] = [
        FilterList(id: "de", name: "German", url: URL(string: "https://easylist.to/easylistgermany/easylistgermany.txt")!,
                   languages: ["de", "lb", "rm"], source: "EasyList Germany"),
        FilterList(id: "fr", name: "French", url: URL(string: "https://filters.adtidy.org/extension/ublock/filters/16.txt")!,
                   languages: ["fr", "br", "oc"], source: "AdGuard French"),
        FilterList(id: "es", name: "Spanish", url: URL(string: "https://easylist-downloads.adblockplus.org/easylistspanish.txt")!,
                   languages: ["es", "ca", "gl", "eu"], source: "EasyList Spanish"),
        FilterList(id: "es-pt", name: "Spanish and Portuguese", url: URL(string: "https://filters.adtidy.org/extension/ublock/filters/9.txt")!,
                   languages: ["es", "pt"], source: "AdGuard Spanish/Portuguese"),
        FilterList(id: "it", name: "Italian", url: URL(string: "https://easylist-downloads.adblockplus.org/easylistitaly.txt")!,
                   languages: ["it"], source: "EasyList Italy"),
        FilterList(id: "nl", name: "Dutch", url: URL(string: "https://filters.adtidy.org/extension/ublock/filters/8.txt")!,
                   languages: ["nl", "fy", "af"], source: "AdGuard Dutch"),
        FilterList(id: "pl", name: "Polish", url: URL(string: "https://raw.githubusercontent.com/MajkiIT/polish-ads-filter/master/polish-adblock-filters/adblock.txt")!,
                   languages: ["pl"], source: "Polish Filters"),
        FilterList(id: "cs", name: "Czech and Slovak", url: URL(string: "https://raw.githubusercontent.com/tomasko126/easylistczechandslovak/master/filters.txt")!,
                   languages: ["cs", "sk"], source: "EasyList Czech and Slovak"),
        FilterList(id: "nordic", name: "Norwegian, Danish and Icelandic", url: URL(string: "https://raw.githubusercontent.com/DandelionSprout/adfilt/master/NorwegianList.txt")!,
                   languages: ["nb", "nn", "no", "da", "is", "fo"], source: "Dandelion Sprout’s Nordic Filters"),
        FilterList(id: "sv", name: "Swedish", url: URL(string: "https://raw.githubusercontent.com/lassekongo83/Frellwits-filter-lists/master/Frellwits-Swedish-Filter.txt")!,
                   languages: ["sv"], source: "Frellwit’s Swedish Filter"),
        FilterList(id: "ru", name: "Russian", url: URL(string: "https://raw.githubusercontent.com/easylist/ruadlist/master/RuAdList-uBO.txt")!,
                   languages: ["ru", "be", "kk", "uz"], source: "RU AdList"),
        FilterList(id: "uk", name: "Ukrainian", url: URL(string: "https://filters.adtidy.org/extension/ublock/filters/23.txt")!,
                   languages: ["uk"], source: "AdGuard Ukrainian"),
        FilterList(id: "tr", name: "Turkish", url: URL(string: "https://filters.adtidy.org/extension/ublock/filters/13.txt")!,
                   languages: ["tr"], source: "AdGuard Turkish"),
        FilterList(id: "zh", name: "Chinese", url: URL(string: "https://filters.adtidy.org/extension/ublock/filters/224.txt")!,
                   languages: ["zh"], source: "AdGuard Chinese"),
        FilterList(id: "ja", name: "Japanese", url: URL(string: "https://filters.adtidy.org/extension/ublock/filters/7.txt")!,
                   languages: ["ja"], source: "AdGuard Japanese"),
        FilterList(id: "ko", name: "Korean", url: URL(string: "https://cdn.jsdelivr.net/npm/@filteringdev/filterslists-ko@latest/dist/filterslist-uBlockOrigin-classic.txt")!,
                   languages: ["ko"], source: "List-KR"),
    ]

    /// The regional lists for the languages in `preferred` (the Mac's, by default), most
    /// preferred first.
    static func suggestedRegionalLists(for preferred: [String] = Locale.preferredLanguages) -> [FilterList] {
        var out: [FilterList] = []
        for identifier in preferred {
            guard let language = Locale(identifier: identifier).language.languageCode?.identifier else { continue }
            for list in regionalLists where list.languages.contains(language) && !out.contains(where: { $0.id == list.id }) {
                out.append(list)
            }
        }
        return out
    }

    private var activeLists: [FilterList] {
        Self.lists + (ContentBlockerHost.hidesCookieBanners ? Self.cookieBannerLists : [])
    }

    private static let refreshInterval: TimeInterval = 12 * 3600
    private static let cleanupQueue = DispatchQueue(label: "tuff.content-blocker-cleanup", qos: .utility)

    private struct Saved: Codable {
        var fingerprint: String
        var identifiers: [String]
        var updated: Date
        var parserVersion: Int?
        /// The lists leave generic hiding by class and id to a script (`GenericHiding`).
        var generic: Bool?
        /// `UserFilters.exceptionsKey` of the user's exceptions built into the lists.
        var exceptions: String?
    }

    /// The built-in lists.
    private var active: [WKContentRuleList] = []
    /// The user's own rules and the regional lists, by slot (`user`, `region.<id>`): each is
    /// compiled on its own, so changing one doesn't rebuild the others.
    private var extra: [String: [WKContentRuleList]] = [:]
    /// Every list in use, for a tab with nothing allowed.
    private var installed: [WKContentRuleList] { lists(ads: true, trackers: true) }

    private func lists(ads: Bool, trackers: Bool) -> [WKContentRuleList] {
        var lists: [WKContentRuleList] = []
        if ads, ContentBlockerHost.blocksAds {
            lists += active + extra.keys.sorted().filter { $0 != Self.trackersSlot }.flatMap { extra[$0] ?? [] }
        }
        if trackers, ContentBlockerHost.separatesTrackers, ContentBlockerHost.blocksTrackers { lists += extra[Self.trackersSlot] ?? [] }
        return lists
    }
    /// The slot of the tracker lists, where the app has a switch of its own for them
    /// (`ContentBlockerHost.separatesTrackers`); elsewhere they're among the built-in ones.
    private static let trackersSlot = "trackers"
    private static let trackerListIDs: Set<String> = ["easyprivacy", "ublock-privacy", "plowe"]
    private let advanced = AdvancedContentBlocker()
    private let controllers = NSHashTable<WKUserContentController>.weakObjects()
    /// Controllers whose tab is showing a site the user allowed ads on (lists taken out).
    private let skipped = NSHashTable<WKUserContentController>.weakObjects()
    /// The same, for the tracker lists.
    private let trackersSkipped = NSHashTable<WKUserContentController>.weakObjects()
    /// The lists each tab has now.
    private let given = NSMapTable<WKUserContentController, NSArray>.weakToStrongObjects()
    private var started = false
    private var building = false {
        didSet {
            guard !building else { return }
            if let texts = pendingTrackers {
                pendingTrackers = nil
                Task.detached(priority: .utility) { await self.buildTrackers(from: texts) }
            }
            if rebuildQueued {
                rebuildQueued = false
                DispatchQueue.main.async { [weak self] in self?.refreshIfNeeded(offline: true) }
            } else {
                UserFilters.shared.rebuildingForExceptions = false
            }
        }
    }
    /// A rebuild asked for while one was under way (the user's exceptions changed).
    private var rebuildQueued = false
    /// The tracker lists' text, to compile once the others are done: two at a time take twice the memory.
    private var pendingTrackers: [String]?
    private var regionalBusy = false
    private var regionalQueued = false
    private var timer: Timer?

    private var enabled: Bool {
        ContentBlockerHost.blocksAds || (ContentBlockerHost.separatesTrackers && ContentBlockerHost.blocksTrackers)
    }

    private let folder: URL = {
        let url = Paths.appSupport.appendingPathComponent("ContentBlocker", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()
    private let listsFolder: URL = {
        let url = Paths.appSupport.appendingPathComponent("ContentBlocker/Lists", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()
    private var advancedFolder: URL { folder.appendingPathComponent("Advanced", isDirectory: true) }
    private var savedURL: URL { folder.appendingPathComponent("compiled.json") }
    private lazy var store: WKContentRuleListStore? = WKContentRuleListStore(url: folder.appendingPathComponent("Compiled", isDirectory: true))
    private var userRecordURL: URL { folder.appendingPathComponent("my-filters.json") }
    private var trackersRecordURL: URL { folder.appendingPathComponent("trackers.json") }
    private var regionalRecordURL: URL { folder.appendingPathComponent("regional.json") }
    /// The built-in lists' generic hiding rules, to make the script again with regional lists' rules.
    private var mainRulesURL: URL { folder.appendingPathComponent("generic-rules.json") }
    private func regionalRulesURL(_ id: String) -> URL { folder.appendingPathComponent("generic-rules-\(id).json") }

    private var savedLoaded = false
    private var cachedSaved: Saved?
    private var saved: Saved? {
        if !savedLoaded {
            savedLoaded = true
            cachedSaved = (try? Data(contentsOf: savedURL)).flatMap { try? JSONDecoder().decode(Saved.self, from: $0) }
        }
        return cachedSaved
    }

    // MARK: Tabs

    /// Every web view configuration (Incognito ones too) gets the lists.
    func attach(_ controller: WKUserContentController) {
        start()
        controllers.add(controller)
        advanced.attach(controller)
        give(controller)
    }

    /// Brings the lists a tab has in line with the ones it should have.
    private func give(_ controller: WKUserContentController) {
        let have = (given.object(forKey: controller) as? [WKContentRuleList]) ?? []
        let want = lists(ads: !skipped.contains(controller), trackers: !trackersSkipped.contains(controller))
        for list in have where !want.contains(where: { $0 === list }) { controller.remove(list) }
        for list in want where !have.contains(where: { $0 === list }) { controller.add(list) }
        given.setObject(want as NSArray, forKey: controller)
    }

    /// Before a frame inside a tab's page navigates (`AdvancedContentBlocker.prepareFrame`).
    func prepareFrame(_ controller: WKUserContentController, for url: URL, in page: URL?) {
        advanced.prepareFrame(controller, for: url, in: page)
    }

    /// The tab's scripts and lists are also another tab's (a pop-up takes its opener's).
    func share(_ controller: WKUserContentController) {
        advanced.share(controller)
    }

    /// Before a tab's main frame navigates: lists off on sites the user allowed ads on. An app that keeps such
    /// choices elsewhere (the iPhone app's `SiteOptions`) says what's allowed itself.
    func prepare(_ controller: WKUserContentController, for url: URL, allowingAds: Bool? = nil, allowingTrackers: Bool = false) {
        guard enabled else { return }
        let allowed = allowingAds ?? isAllowed(host: url.host)
        advanced.prepare(controller, for: url, allowed: allowed)
        guard allowed != skipped.contains(controller) || allowingTrackers != trackersSkipped.contains(controller) else { return }
        if allowed { skipped.add(controller) } else { skipped.remove(controller) }
        if allowingTrackers { trackersSkipped.add(controller) } else { trackersSkipped.remove(controller) }
        give(controller)
    }

    func isSkipping(_ controller: WKUserContentController) -> Bool { skipped.contains(controller) }

    /// A rule list of the blocker's (built-in, regional or the user's), not an extension's or a
    /// site setting's.
    static func isOwnList(_ identifier: String) -> Bool {
        identifier.hasPrefix("tuff.blocker.") || identifier.hasPrefix("tuff.region.") || identifier.hasPrefix("tuff.user.")
            || identifier.hasPrefix("tuff.trackers.")
    }

    #if DEBUG
    /// Nothing is being fetched or compiled, and there are lists.
    var debugReady: Bool { !building && pendingTrackers == nil && !active.isEmpty && (!ContentBlockerHost.separatesTrackers || extra[Self.trackersSlot] != nil) }
    /// What a tab carries of the blocker, for `blockerscripts` in a debug script.
    func debugSummary(of controller: WKUserContentController) -> String {
        "lists=\((given.object(forKey: controller) ?? []).count) scripts=[\(advanced.debugNames(of: controller).joined(separator: ","))] generic=\(advanced.hasGeneric)"
    }
    #endif

    // MARK: Sites the user allows ads on

    private var cachedAllowlist: [String]?
    private var allowedHosts: Set<String> = []
    private var lastOn: [Bool]?
    private var lastCookieBanners: Bool?

    func isAllowed(host: String?) -> Bool {
        guard var candidate = host?.lowercased(), !candidate.isEmpty else { return false }
        let list = ContentBlockerHost.allowedSites
        if cachedAllowlist != list {
            cachedAllowlist = list
            allowedHosts = Set(list)
        }
        while true {
            if allowedHosts.contains(candidate) { return true }
            guard let dot = candidate.firstIndex(of: ".") else { return false }
            candidate = String(candidate[candidate.index(after: dot)...])
        }
    }

    // MARK: On / off

    func settingsChanged() {
        cachedAllowlist = ContentBlockerHost.allowedSites
        allowedHosts = Set(cachedAllowlist ?? [])
        advanced.settingsChanged()
        let cookieBanners = ContentBlockerHost.hidesCookieBanners
        let cookieBannersChanged = lastCookieBanners != nil && lastCookieBanners != cookieBanners
        lastCookieBanners = cookieBanners
        let on = [ContentBlockerHost.blocksAds, ContentBlockerHost.blocksTrackers]
        let switched = lastOn != on
        lastOn = on
        if !enabled {
            skipped.removeAllObjects()
            trackersSkipped.removeAllObjects()
        }
        controllers.allObjects.forEach(give)
        if enabled, switched || cookieBannersChanged { refreshIfNeeded(force: cookieBannersChanged) }
        if enabled, started { refreshRegional() }
    }

    private func activate(_ lists: [WKContentRuleList]) {
        replaceLists { active = lists }
    }

    /// Makes a change to the lists in use and passes it on to every tab: the lists that went
    /// out come off, the new ones go on, and the rest stay as they are.
    private func replaceLists(_ change: () -> Void) {
        change()
        guard enabled else { return }
        controllers.allObjects.forEach(give)
    }

    // MARK: Startup and updates

    private func sweepOrphanedStores() {
        let files = FileManager.default
        let legacy = Paths.appSupport.appendingPathComponent("ContentRuleLists", isDirectory: true)
        let compiled = folder.appendingPathComponent("Compiled", isDirectory: true)
        let live = Set((saved?.identifiers ?? []) + (userRecord?.identifiers ?? []) + regionalRecords.values.flatMap(\.identifiers)
            + (trackersRecord?.identifiers ?? []))
        Self.cleanupQueue.async {
            try? files.removeItem(at: legacy)
            guard !live.isEmpty, let enumerator = files.enumerator(
                at: compiled, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]
            ) else { return }
            for case let url as URL in enumerator {
                guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
                let name = url.lastPathComponent
                let owned = ["tuff.blocker.", "tuff.ubo.", "tuff.user.", "tuff.region.", "tuff.trackers."].contains { name.hasPrefix($0) || name.hasPrefix("ContentRuleList-" + $0) }
                guard owned else { continue }
                let current = live.contains { name == $0 || name == "ContentRuleList-" + $0 || name.contains($0 + ".") }
                if !current { try? files.removeItem(at: url) }
            }
        }
    }

    func start() {
        guard !started else { return }
        started = true
        sweepOrphanedStores()
        // Lists from an older version of the parser go on working (they need nothing beside
        // them) until the ones this version makes are ready; without them nothing would be
        // blocked for the first half minute after an update.
        let current = saved?.parserVersion == FilterListParser.version
        var scriptsRead = false, listsRead = saved == nil
        let finish = { [weak self] in
            guard let self, scriptsRead, listsRead else { return }
            // Lists made for the generic hiding script, and no script: make both again.
            if current, !self.active.isEmpty, !self.advanced.hasGeneric, self.saved?.generic == true {
                self.refreshIfNeeded(force: true)
            } else {
                self.refreshIfNeeded()
            }
            self.refreshRegional()
        }
        advanced.start(in: advancedFolder) {
            scriptsRead = true
            finish()
        }
        startUserFilters()
        startRegional()
        startTrackers()
        if let saved, let store {
            lookUp(saved.identifiers, in: store) { [weak self] lists in
                guard let self else { return }
                if let lists { self.activate(lists) }
                listsRead = true
                finish()
            }
        } else {
            listsRead = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.refreshIfNeeded() }
        }
        let t = Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { [weak self] _ in
            self?.refreshIfNeeded()
            self?.refreshRegional()
        }
        t.tolerance = 3600
        timer = t
    }

    /// Downloads the lists when they're missing or older than `refreshInterval`, and rebuilds
    /// when the compiled lists don't match them.
    /// `offline`: from the cached copies of the lists, without fetching them (the user's
    /// exceptions changed).
    func refreshIfNeeded(force: Bool = false, offline: Bool = false) {
        guard enabled else {
            UserFilters.shared.rebuildingForExceptions = false
            return
        }
        guard !building else {
            if offline { rebuildQueued = true }
            return
        }
        let missing = active.isEmpty || (ContentBlockerHost.separatesTrackers && extra[Self.trackersSlot] == nil)
        let stale = force || missing || saved.map {
            $0.fingerprint.isEmpty || $0.parserVersion != FilterListParser.version
                || Date().timeIntervalSince($0.updated) > Self.refreshInterval
        } ?? true
        // The user's exceptions go into every list; when they changed, the lists are built again
        // from the copies on disk.
        let exceptions = UserFilters.shared.appliedExceptions
        let exceptionsChanged = saved.map { ($0.exceptions ?? "") != UserFilters.exceptionsKey(exceptions) } ?? false
        guard stale || exceptionsChanged else {
            UserFilters.shared.rebuildingForExceptions = false
            return
        }
        let offline = offline || !stale
        // A rebuild from the cached copies doesn't count as checking for new ones.
        let checked = offline ? (saved?.updated ?? .distantPast) : Date()
        building = true
        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            async let advancedSources = Self.advancedSources(offline: offline)
            let lists = await self.download(offline: offline)
            var texts = lists.map(\.text), trackers: [String]?
            if ContentBlockerHost.separatesTrackers {
                // An exception in one list undoes blocks in any, but only within a compiled list: each part
                // gets the other's.
                let mine = lists.filter { Self.trackerListIDs.contains($0.id) }.map(\.text)
                texts = lists.filter { !Self.trackerListIDs.contains($0.id) }.map(\.text)
                if !mine.isEmpty {
                    trackers = mine + [UserFilters.exceptionLines(of: (texts + [exceptions]).joined(separator: "\n"))]
                    texts.append(UserFilters.exceptionLines(of: mine.joined(separator: "\n")))
                }
            }
            if !texts.isEmpty, !exceptions.isEmpty { texts.append(exceptions) }
            let all = texts, trackerTexts = trackers
            let fingerprint = Self.fingerprint(all)
            if let sources = await advancedSources {
                await MainActor.run { self.advanced.activate(sources) }
            }
            await MainActor.run {
                self.pendingTrackers = trackerTexts
                self.build(from: all, fingerprint: fingerprint, exceptions: UserFilters.exceptionsKey(exceptions), checked: checked)
            }
        }
    }

    private static func advancedSources(offline: Bool) async -> AdvancedContentBlocker.Sources? {
        offline ? nil : await AdvancedContentBlocker.download()
    }

    /// The lists' text, from the network when it can be had and the cached copy otherwise.
    private func download(offline: Bool = false) async -> [(id: String, text: String)] {
        var texts: [(id: String, text: String)] = []
        let chosen = await MainActor.run { self.activeLists }
        for list in chosen {
            let file = listsFolder.appendingPathComponent(list.id + ".txt")
            if !offline, let text = await fetch(list.url, depth: 0) {
                try? text.write(to: file, atomically: true, encoding: .utf8)
                texts.append((list.id, text))
            } else if let cached = try? String(contentsOf: file, encoding: .utf8) {
                texts.append((list.id, cached))
            }
        }
        return texts
    }

    /// One list, with uBO's `!#include file` lines replaced by the files they name.
    private func fetch(_ url: URL, depth: Int) async -> String? {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.setValue("Tuff", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let text = String(data: data, encoding: .utf8), Self.looksLikeFilterList(text) else { return nil }
        guard depth < 2, text.contains("!#include ") else { return text }
        var out: [String] = []
        for line in text.components(separatedBy: .newlines) {
            if line.hasPrefix("!#include "), let included = URL(string: String(line.dropFirst(10)).trimmingCharacters(in: .whitespaces), relativeTo: url),
               included.host == url.host {
                // A part that can't be had fails the whole list, so the last full copy is used
                // instead of one missing that part until the next refresh.
                guard let body = await fetch(included.absoluteURL, depth: depth + 1) else { return nil }
                out.append(body)
            } else {
                out.append(line)
            }
        }
        return out.joined(separator: "\n")
    }

    /// A 200 that is a web page (a Wi-Fi sign-in page, a CDN's error page) isn't a list: taken
    /// for one, it would replace the last good copy and switch blocking off until the next refresh.
    static func looksLikeFilterList(_ text: String) -> Bool {
        let start = text.prefix(512).drop { $0.isWhitespace || $0 == "\u{FEFF}" }
        guard !start.isEmpty else { return false }
        return !start.hasPrefix("<")
    }

    @MainActor
    private func build(from texts: [String], fingerprint: String, exceptions: String, checked: Date) {
        guard !texts.isEmpty, let store else { building = false; return }
        // A regional list's generic hiding joins these lists' in one script, made from both their rules.
        let rulesKept = enabledRegional.isEmpty || FileManager.default.fileExists(atPath: mainRulesURL.path)
        if let saved, saved.fingerprint == fingerprint, saved.parserVersion == FilterListParser.version, !active.isEmpty,
           saved.generic != true || advanced.hasGeneric, rulesKept {
            // Unchanged: just note that it was checked.
            save(Saved(
                fingerprint: fingerprint, identifiers: saved.identifiers, updated: checked,
                parserVersion: FilterListParser.version, generic: saved.generic, exceptions: exceptions
            ))
            building = false
            return
        }
        let started = Date()
        let rulesURL = mainRulesURL
        let regionalRules = enabledRegional.map { regionalRulesURL($0.id) }
        SelectorValidator.shared.prepare { [weak self] in
            Task.detached(priority: .utility) {
                let result = FilterListParser.parse(texts) { selectors in
                    SelectorValidator.shared.validSync(selectors)
                }
                if let data = try? JSONEncoder().encode(result.generic) { try? data.write(to: rulesURL, options: .atomic) }
                let generic = GenericHiding.script(for: Self.merging(result.generic, with: regionalRules))
                await MainActor.run {
                    guard let self else { return }
                    let seconds = String(format: "%.1f", Date().timeIntervalSince(started))
                    NSLog("Tuff: content blocker translated \(result.networkFilters) network and \(result.cosmeticFilters) cosmetic filters (\(result.skipped) skipped) into \(result.webkitRules) rules in \(result.lists.count) lists (\(seconds)s)")
                    ContentBlockerHost.trace("blocker: \(result.networkFilters) network + \(result.cosmeticFilters) cosmetic filters, \(result.skipped) skipped, \(result.webkitRules) rules in \(result.lists.count) lists (\(seconds)s)")
                    self.compile(result.lists, generic: generic, fingerprint: fingerprint, exceptions: exceptions, checked: checked, in: store)
                }
            }
        }
    }

    private func compile(
        _ sources: [String], generic: String?, fingerprint: String, exceptions: String, checked: Date, in store: WKContentRuleListStore
    ) {
        let started = Date()
        let prefix = "tuff.blocker.\(fingerprint.prefix(12))."
        guard !sources.isEmpty else { building = false; return }
        var remaining = sources
        var compiled: [WKContentRuleList?] = Array(repeating: nil, count: sources.count)
        var failures: [String] = []

        // Compile one rule list at a time so WebKit's DFA compiler doesn't stack four
        // multi-hundred-MB compilation heaps simultaneously in the main process.
        func compileNext(_ index: Int) {
            if index >= remaining.count {
                self.building = false
                let lists = compiled.compactMap { $0 }
                let seconds = String(format: "%.1f", Date().timeIntervalSince(started))
                ContentBlockerHost.trace("blocker: compiled \(lists.count) of \(remaining.count) lists in \(seconds)s \(failures)")
                if !failures.isEmpty { NSLog("Tuff: some filter rules did not compile: \(failures)") }
                guard !lists.isEmpty else { return }
                let old = self.saved
                // The lists and the script that hides what they leave to it change together.
                self.advanced.activate(generic: generic)
                self.activate(lists)
                let identifiers = compiled.enumerated().compactMap { $0.element == nil ? nil : prefix + String($0.offset) }
                // With a failure the fingerprint isn't kept, so the next check tries again.
                self.save(Saved(
                    fingerprint: failures.isEmpty ? fingerprint : "", identifiers: identifiers, updated: checked,
                    parserVersion: FilterListParser.version, generic: generic != nil, exceptions: exceptions
                ))
                for identifier in old?.identifiers ?? [] where !identifiers.contains(identifier) {
                    store.removeContentRuleList(forIdentifier: identifier) { _ in }
                }
                return
            }

            let source = remaining[index]
            remaining[index] = ""
            store.compileContentRuleList(forIdentifier: prefix + String(index), encodedContentRuleList: source) { [weak self] list, error in
                compiled[index] = list
                if let error { failures.append("list \(index + 1): \(error.localizedDescription)") }
                guard self != nil else { return }
                compileNext(index + 1)
            }
        }

        compileNext(0)
    }

    private func save(_ record: Saved) {
        cachedSaved = record
        savedLoaded = true
        if let data = try? JSONEncoder().encode(record) { try? data.write(to: savedURL, options: .atomic) }
    }

    private func lookUp(_ identifiers: [String], in store: WKContentRuleListStore, completion: @escaping ([WKContentRuleList]?) -> Void) {
        guard !identifiers.isEmpty else { completion(nil); return }
        var found: [WKContentRuleList?] = Array(repeating: nil, count: identifiers.count)
        var remaining = identifiers.count
        for (index, identifier) in identifiers.enumerated() {
            store.lookUpContentRuleList(forIdentifier: identifier) { list, _ in
                found[index] = list
                remaining -= 1
                if remaining == 0 { completion(found.contains { $0 == nil } ? nil : found.compactMap { $0 }) }
            }
        }
    }

    private static func fingerprint(_ texts: [String]) -> String {
        var hasher = SHA256()
        hasher.update(data: Data("v\(FilterListParser.version)".utf8))
        for text in texts { hasher.update(data: Data(text.utf8)) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Tracker lists, on a switch of their own

extension ContentBlocker {
    private var trackersRecord: RegionRecord? {
        (try? Data(contentsOf: trackersRecordURL)).flatMap { try? JSONDecoder().decode(RegionRecord.self, from: $0) }
    }

    /// At launch: the tracker lists, as they were compiled.
    private func startTrackers() {
        guard ContentBlockerHost.separatesTrackers, let store, let record = trackersRecord else { return }
        lookUpUserLists(record.identifiers, in: store) { [weak self] lists in
            guard let self, let lists else { return }
            self.replaceLists { self.extra[Self.trackersSlot] = lists }
        }
    }

    /// Compiles the tracker lists, if they changed.
    private func buildTrackers(from texts: [String]) async {
        let hash = Self.fingerprint(texts)
        let (old, store, current) = await MainActor.run {
            let record = self.trackersRecord
            return (record, self.store, record?.fingerprint == hash && self.extra[Self.trackersSlot] != nil)
        }
        guard !current, let store else { return }
        await withCheckedContinuation { continuation in SelectorValidator.shared.prepare { continuation.resume() } }
        let result = FilterListParser.parse(texts, scriptedGenericHiding: false) { SelectorValidator.shared.validSync($0) }
        let prefix = "tuff.trackers.\(hash.prefix(12))."
        guard let lists = await Self.compileAll(result.lists, prefix: prefix, in: store), !lists.isEmpty else {
            NSLog("Tuff: the tracker lists didn’t compile; keeping the last ones")
            return
        }
        let record = RegionRecord(fingerprint: hash, identifiers: lists.indices.map { prefix + String($0) }, updated: Date(), exceptions: "")
        await MainActor.run {
            if let data = try? JSONEncoder().encode(record) { try? data.write(to: self.trackersRecordURL, options: .atomic) }
            self.replaceLists { self.extra[Self.trackersSlot] = lists }
            for identifier in old?.identifiers ?? [] where !record.identifiers.contains(identifier) {
                store.removeContentRuleList(forIdentifier: identifier) { _ in }
            }
            ContentBlockerHost.trace("blocker: trackers \(result.networkFilters) network filters in \(lists.count) lists")
        }
    }
}

// MARK: - Regional lists

extension ContentBlocker {
    /// What a regional list was last compiled into (`regional.json`, by list).
    struct RegionRecord: Codable {
        var fingerprint: String
        var identifiers: [String]
        /// When it was last fetched (or found unchanged).
        var updated: Date
        /// `UserFilters.exceptionsKey` of the user's exceptions it carries.
        var exceptions: String
    }

    var regionalRecords: [String: RegionRecord] {
        (try? Data(contentsOf: regionalRecordURL)).flatMap { try? JSONDecoder().decode([String: RegionRecord].self, from: $0) } ?? [:]
    }

    private func saveRegional(_ records: [String: RegionRecord]) {
        if let data = try? JSONEncoder().encode(records) { try? data.write(to: regionalRecordURL, options: .atomic) }
    }

    /// The regional lists switched on.
    var enabledRegional: [FilterList] {
        let on = Set(ContentBlockerHost.regionalLists)
        return Self.regionalLists.filter { on.contains($0.id) }
    }

    /// At launch: the regional lists switched on, as they were compiled.
    func startRegional() {
        guard let store else { return }
        let records = regionalRecords
        for list in enabledRegional {
            guard let record = records[list.id] else { continue }
            lookUpUserLists(record.identifiers, in: store) { [weak self] lists in
                guard let self, let lists, self.enabledRegional.contains(where: { $0.id == list.id }) else { return }
                self.replaceLists { self.extra["region." + list.id] = lists }
            }
        }
    }

    /// Brings the regional lists in line with the settings: takes out the ones switched off, and
    /// fetches and compiles the ones switched on that are missing, out of date or made with other
    /// exceptions. A list that can't be fetched keeps its last copy.
    func refreshRegional() {
        guard enabled, let store else { return }
        guard !regionalBusy else { regionalQueued = true; return }
        var records = regionalRecords
        let wanted = Set(enabledRegional.map(\.id))
        // Switched off: its lists, copy and rules go.
        let off = Set(records.keys).union(extra.keys.filter { $0.hasPrefix("region.") }.map { String($0.dropFirst(7)) })
            .subtracting(wanted)
        // A list switched off before it was ever compiled leaves only its copy (and a failure noted).
        for list in Self.regionalLists where !wanted.contains(list.id) && !off.contains(list.id) {
            RegionalListsStatus.shared.failed.remove(list.id)
            let copy = listsFolder.appendingPathComponent("region-\(list.id).txt")
            if FileManager.default.fileExists(atPath: copy.path) { try? FileManager.default.removeItem(at: copy) }
        }
        if !off.isEmpty {
            replaceLists { for id in off { extra["region." + id] = nil } }
            for id in off {
                RegionalListsStatus.shared.failed.remove(id)
                for identifier in records[id]?.identifiers ?? [] { store.removeContentRuleList(forIdentifier: identifier) { _ in } }
                records[id] = nil
                try? FileManager.default.removeItem(at: listsFolder.appendingPathComponent("region-\(id).txt"))
                try? FileManager.default.removeItem(at: regionalRulesURL(id))
            }
            saveRegional(records)
            remakeGenericScript()
        }
        let exceptions = UserFilters.shared.appliedExceptions
        let exceptionsKey = UserFilters.exceptionsKey(exceptions)
        var work: [(list: FilterList, fetch: Bool)] = []
        for list in enabledRegional {
            guard let record = records[list.id], extra["region." + list.id] != nil else {
                work.append((list, true))
                continue
            }
            if Date().timeIntervalSince(record.updated) > Self.refreshInterval {
                work.append((list, true))
            } else if record.exceptions != exceptionsKey || !record.fingerprint.hasPrefix("v\(FilterListParser.version).") {
                work.append((list, false))
            }
        }
        guard !work.isEmpty else { return }
        regionalBusy = true
        RegionalListsStatus.shared.building = Set(work.map(\.list.id))
        let folder = listsFolder
        Task.detached(priority: .utility) {
            for item in work {
                await self.buildRegional(item.list, fetch: item.fetch, exceptions: exceptions, exceptionsKey: exceptionsKey, folder: folder, store: store)
            }
            await MainActor.run {
                self.regionalBusy = false
                RegionalListsStatus.shared.building = []
                if self.regionalQueued {
                    self.regionalQueued = false
                    self.refreshRegional()
                }
            }
        }
    }

    /// Fetches (or reads the copy of) one regional list and compiles it if it changed.
    private func buildRegional(
        _ list: FilterList, fetch: Bool, exceptions: String, exceptionsKey: String, folder: URL, store: WKContentRuleListStore
    ) async {
        let file = folder.appendingPathComponent("region-\(list.id).txt")
        var text: String?
        if fetch { text = await self.fetch(list.url, depth: 0) }
        if let text {
            try? text.write(to: file, atomically: true, encoding: .utf8)
        } else {
            text = try? String(contentsOf: file, encoding: .utf8)
        }
        let fetched = fetch && text != nil
        guard let text else {
            await MainActor.run { _ = RegionalListsStatus.shared.failed.insert(list.id) }
            return
        }
        let texts = exceptions.isEmpty ? [text] : [text, exceptions]
        let hash = Self.fingerprint(texts)
        let fingerprint = "v\(FilterListParser.version)." + hash
        let unchanged: Bool = await MainActor.run {
            RegionalListsStatus.shared.failed.remove(list.id)
            guard var record = self.regionalRecords[list.id], record.fingerprint == fingerprint,
                  self.extra["region." + list.id] != nil else { return false }
            if fetched { record.updated = Date() }
            var records = self.regionalRecords
            records[list.id] = record
            self.saveRegional(records)
            return true
        }
        guard !unchanged else { return }
        // Generic hiding by class and id joins the built-in lists' in the script, as theirs does.
        await withCheckedContinuation { continuation in SelectorValidator.shared.prepare { continuation.resume() } }
        let result = FilterListParser.parse(texts) { SelectorValidator.shared.validSync($0) }
        let prefix = "tuff.region.\(list.id).\(hash.prefix(12))."
        var compiled = await Self.compileAll(result.lists, prefix: prefix, in: store)
        if compiled == nil {
            // One rule WebKit refuses fails its whole list: look for it by halves and leave it out.
            var sources: [String] = []
            for source in result.lists {
                guard let rules = (try? JSONSerialization.jsonObject(with: Data(source.utf8))) as? [Any] else { continue }
                let usable = await Self.usableRules(rules, in: store)
                NSLog("Tuff: \(rules.count - usable.count) rules of the \(list.source) list didn’t compile and were left out")
                if !usable.isEmpty, let data = try? JSONSerialization.data(withJSONObject: usable), let json = String(data: data, encoding: .utf8) {
                    sources.append(json)
                }
            }
            compiled = await Self.compileAll(sources, prefix: prefix, in: store)
        }
        guard let lists = compiled else {
            NSLog("Tuff: the \(list.source) list didn’t compile; keeping the last one")
            await MainActor.run { _ = RegionalListsStatus.shared.failed.insert(list.id) }
            return
        }
        if let data = try? JSONEncoder().encode(result.generic) { try? data.write(to: regionalRulesURL(list.id), options: .atomic) }
        await MainActor.run {
            // Switched off meanwhile.
            guard self.enabledRegional.contains(where: { $0.id == list.id }) else {
                for list in lists { store.removeContentRuleList(forIdentifier: list.identifier) { _ in } }
                return
            }
            var records = self.regionalRecords
            let old = records[list.id]
            let identifiers = lists.indices.map { prefix + String($0) }
            records[list.id] = RegionRecord(
                fingerprint: fingerprint, identifiers: identifiers,
                updated: fetched ? Date() : (old?.updated ?? .distantPast), exceptions: exceptionsKey
            )
            self.saveRegional(records)
            self.replaceLists { self.extra["region." + list.id] = lists }
            for identifier in old?.identifiers ?? [] where !identifiers.contains(identifier) {
                store.removeContentRuleList(forIdentifier: identifier) { _ in }
            }
            ContentBlockerHost.trace("blocker: regional \(list.id) \(result.networkFilters) network + \(result.cosmeticFilters) cosmetic filters in \(lists.count) lists")
            self.remakeGenericScript()
        }
    }

    /// The rules of a list WebKit refused, without the ones it refuses (found by halves).
    private static func usableRules(_ rules: [Any], in store: WKContentRuleListStore) async -> [Any] {
        guard !rules.isEmpty, let data = try? JSONSerialization.data(withJSONObject: rules),
              let json = String(data: data, encoding: .utf8) else { return [] }
        if await compileAll([json], prefix: "tuff.region.check.", in: store, keep: false) != nil { return rules }
        guard rules.count > 1 else { return [] }
        let half = rules.count / 2
        return await usableRules(Array(rules[..<half]), in: store) + usableRules(Array(rules[half...]), in: store)
    }

    /// The built-in lists' generic hiding rules with those of the regional lists switched on.
    static func merging(_ main: GenericHiding.Rules, with files: [URL]) -> GenericHiding.Rules {
        files.reduce(main) { rules, file in
            guard let data = try? Data(contentsOf: file), let other = try? JSONDecoder().decode(GenericHiding.Rules.self, from: data) else { return rules }
            return rules.merging(other)
        }
    }

    /// Makes the generic hiding script again from the built-in lists' rules and the regional
    /// lists' (one switched on or off). Without the built-in lists' rules on disk (lists made by
    /// an older Tuff), those lists are made again, which writes them.
    private func remakeGenericScript() {
        guard saved?.generic == true else { return }
        let rulesURL = mainRulesURL
        let files = enabledRegional.map { regionalRulesURL($0.id) }
        guard FileManager.default.fileExists(atPath: rulesURL.path) else {
            if !files.isEmpty { refreshIfNeeded(force: true, offline: true) }
            return
        }
        Task.detached(priority: .utility) {
            guard let data = try? Data(contentsOf: rulesURL), let main = try? JSONDecoder().decode(GenericHiding.Rules.self, from: data) else { return }
            let script = GenericHiding.script(for: Self.merging(main, with: files))
            await MainActor.run { self.advanced.activate(generic: script) }
        }
    }
}

/// Which regional lists are being fetched and compiled, or couldn't be fetched, for Settings.
@Observable
final class RegionalListsStatus {
    static let shared = RegionalListsStatus()
    var building: Set<String> = []
    var failed: Set<String> = []
}

// MARK: - The user's own rules

extension ContentBlocker {
    /// What the user's rules were last compiled into (`my-filters.json` beside the lists).
    struct UserRecord: Codable {
        /// `UserFilters.key` of the text compiled.
        var source: String
        var identifiers: [String]
        var problems: [FilterListParser.Problem]
        /// The exception lines that compiled, which the other lists carry too.
        var exceptions: String
    }

    var userRecord: UserRecord? {
        (try? Data(contentsOf: userRecordURL)).flatMap { try? JSONDecoder().decode(UserRecord.self, from: $0) }
    }

    /// At launch: the user's list as it was compiled, or compiled again if the file changed
    /// meanwhile (a restored backup).
    func startUserFilters() {
        let filters = UserFilters.shared
        let text = filters.text
        let record = userRecord
        if let record, record.source == UserFilters.key(text) {
            filters.appliedExceptions = record.exceptions
            filters.problems = record.problems
            guard let store, !record.identifiers.isEmpty else { return }
            lookUpUserLists(record.identifiers, in: store) { [weak self] lists in
                guard let self else { return }
                if let lists {
                    self.replaceLists { self.extra["user"] = lists }
                } else {
                    self.compileUserFilters(text)
                }
            }
        } else if !text.trimmed.isEmpty || record != nil {
            filters.appliedExceptions = record?.exceptions ?? ""
            compileUserFilters(text)
        }
    }

    private func lookUpUserLists(_ identifiers: [String], in store: WKContentRuleListStore, completion: @escaping ([WKContentRuleList]?) -> Void) {
        var found: [WKContentRuleList?] = Array(repeating: nil, count: identifiers.count)
        var remaining = identifiers.count
        for (index, identifier) in identifiers.enumerated() {
            store.lookUpContentRuleList(forIdentifier: identifier) { list, _ in
                found[index] = list
                remaining -= 1
                if remaining == 0 { completion(found.contains { $0 == nil } ? nil : found.compactMap { $0 }) }
            }
        }
    }

    /// Saves the user's rules and compiles them into their own list. Lines Tuff can't use are
    /// left out and listed (`UserFilters.problems`). When the exceptions among them change, the
    /// other lists are built again with them, from their copies on disk.
    func applyUserFilters(_ text: String) {
        let filters = UserFilters.shared
        guard filters.write(text) else {
            filters.state = .failed("Couldn’t save the rules.")
            return
        }
        compileUserFilters(text)
    }

    private func compileUserFilters(_ text: String) {
        let filters = UserFilters.shared
        filters.generation += 1
        let generation = filters.generation
        filters.state = .applying
        let source = UserFilters.key(text)
        let old = userRecord
        guard !text.trimmed.isEmpty else {
            finishUserFilters(lists: [], record: nil, problems: [], generation: generation, replacing: old)
            return
        }
        let lineProblems = FilterListParser.problems(in: text)
        var usable = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        for problem in lineProblems { usable[problem.line - 1] = "" }
        let usableLines = usable
        guard let store else {
            filters.state = .failed("The ad blocker’s storage couldn’t be opened.")
            return
        }
        SelectorValidator.shared.prepare {
            Task.detached(priority: .userInitiated) {
                var problems = lineProblems
                var lines = usableLines
                // Selectors WebKit's CSS parser refuses would take the rest of their batch down.
                var invalid = Set<String>()
                var result = FilterListParser.parse(
                    [lines.joined(separator: "\n")], scriptedGenericHiding: false, allowUnanchoredWildcards: true
                ) { selectors in
                    let valid = SelectorValidator.shared.validSync(selectors)
                    invalid = Set(selectors).subtracting(valid)
                    return valid
                }
                if !invalid.isEmpty {
                    for (index, line) in lines.enumerated() {
                        guard let selector = FilterListParser.hidingSelector(of: line.trimmingCharacters(in: .whitespaces)[...]),
                              invalid.contains(selector) else { continue }
                        problems.append(.init(line: index + 1, text: line.trimmed, reason: "Not a selector WebKit understands"))
                        lines[index] = ""
                    }
                }
                let prefix = "tuff.user.\(source.prefix(12))."
                var compiled = await Self.compileAll(result.lists, prefix: prefix, in: store)
                if compiled == nil {
                    let trialPrefix = "tuff.user.check.\(UUID().uuidString)."
                    let rejected = await Self.rejectedUserFilters(lines) { sources in
                        await Self.compileAll(sources, prefix: trialPrefix, in: store, keep: false) != nil
                    }
                    problems += rejected
                    for problem in rejected { lines[problem.line - 1] = "" }
                    result = FilterListParser.parse(
                        [lines.joined(separator: "\n")], scriptedGenericHiding: false, allowUnanchoredWildcards: true
                    ) { Set($0) }
                    compiled = await Self.compileAll(result.lists, prefix: prefix, in: store)
                }
                let exceptions = UserFilters.exceptionLines(of: lines.joined(separator: "\n"))
                let lists = compiled ?? []
                let record = UserRecord(
                    source: source, identifiers: lists.indices.map { prefix + String($0) },
                    problems: problems.sorted { $0.line < $1.line }, exceptions: exceptions
                )
                let failed = compiled == nil
                await MainActor.run {
                    if failed {
                        filters.problems = record.problems
                        filters.state = .failed("WebKit couldn’t compile these rules.")
                        return
                    }
                    self.finishUserFilters(lists: lists, record: record, problems: record.problems, generation: generation, replacing: old)
                }
            }
        }
    }

    /// Parse each line on its own so exceptions and $badfilter can't hide another line from
    /// the check. Batch the resulting JSON arrays for WebKit, splitting only failed batches.
    /// A failure of the combination alone is left to the final compile of the reparsed list.
    static func rejectedUserFilters(_ lines: [String], compiles: ([String]) async -> Bool) async -> [FilterListParser.Problem] {
        typealias Trial = (index: Int, lists: [String])
        var rejected: [FilterListParser.Problem] = []
        func check(_ batch: ArraySlice<Trial>) async {
            guard let first = batch.first else { return }
            if batch.count == 1 {
                if await compiles(first.lists) { return }
                rejected.append(.init(line: first.index + 1, text: lines[first.index].trimmed, reason: "WebKit couldn’t compile this rule"))
                return
            }
            let rules = batch.flatMap(\.lists).map { $0.dropFirst().dropLast() }
            if await compiles(["[" + rules.joined(separator: ",") + "]"]) { return }
            let half = batch.count / 2
            await check(batch.prefix(half))
            await check(batch.dropFirst(half))
        }

        // Bound the amount of JSON retained and recompiled. A line can expand into many rules.
        var batch: [Trial] = []
        var ruleCount = 0
        for (index, line) in lines.enumerated() {
            let text = line.trimmed
            guard !text.isEmpty, !text.hasPrefix("!") else { continue }
            let alone = FilterListParser.parse([line], scriptedGenericHiding: false, allowUnanchoredWildcards: true) { Set($0) }
            guard !alone.lists.isEmpty else { continue }
            if ruleCount + alone.webkitRules > 512 {
                await check(batch[...])
                batch.removeAll(keepingCapacity: true)
                ruleCount = 0
            }
            batch.append((index, alone.lists))
            ruleCount += alone.webkitRules
        }
        await check(batch[...])
        return rejected
    }

    private func finishUserFilters(
        lists: [WKContentRuleList], record: UserRecord?, problems: [FilterListParser.Problem], generation: Int, replacing old: UserRecord?
    ) {
        let filters = UserFilters.shared
        guard filters.generation == generation else { return }
        replaceLists { extra["user"] = lists.isEmpty ? nil : lists }
        if let record, let data = try? JSONEncoder().encode(record) {
            try? data.write(to: userRecordURL, options: .atomic)
        } else {
            try? FileManager.default.removeItem(at: userRecordURL)
        }
        let current = Set(record?.identifiers ?? [])
        for identifier in old?.identifiers ?? [] where !current.contains(identifier) {
            store?.removeContentRuleList(forIdentifier: identifier) { _ in }
        }
        filters.problems = problems
        filters.state = .applied
        let exceptions = record?.exceptions ?? ""
        if exceptions != filters.appliedExceptions {
            filters.appliedExceptions = exceptions
            // Built again with them; tabs keep the lists they have until then.
            filters.rebuildingForExceptions = enabled
            refreshIfNeeded(offline: true)
            refreshRegional()
        }
    }

    /// Compiles `sources` as `prefix` + index; nil if WebKit refused any of them. With `keep`
    /// false they're removed again (a trial).
    private static func compileAll(_ sources: [String], prefix: String, in store: WKContentRuleListStore, keep: Bool = true) async -> [WKContentRuleList]? {
        var lists: [WKContentRuleList] = []
        for (index, source) in sources.enumerated() {
            let identifier = prefix + String(index)
            let list: WKContentRuleList? = await withCheckedContinuation { continuation in
                DispatchQueue.main.async {
                    store.compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: source) { list, _ in
                        continuation.resume(returning: list)
                    }
                }
            }
            guard let list else { return nil }
            if !keep {
                await withCheckedContinuation { continuation in
                    DispatchQueue.main.async {
                        store.removeContentRuleList(forIdentifier: identifier) { _ in continuation.resume() }
                    }
                }
            }
            lists.append(list)
        }
        return lists
    }
}

/// Checks element-hiding selectors with WebKit's own CSS parser: one invalid selector would
/// make WebKit drop the whole batch it was grouped with.
final class SelectorValidator {
    static let shared = SelectorValidator()
    private var webView: WKWebView?
    /// Builds that have asked for the web view and not used it yet (the built-in lists and the
    /// user's own rules can be built at the same time).
    private var holds = 0

    /// Creates the (main-thread) web view used for checking. Each call is followed by one
    /// `validSync`, which lets it go.
    func prepare(_ then: @escaping () -> Void) {
        DispatchQueue.main.async {
            self.holds += 1
            if self.webView == nil {
                let configuration = WKWebViewConfiguration()
                configuration.websiteDataStore = .nonPersistent()
                self.webView = WKWebView(frame: .zero, configuration: configuration)
                self.webView?.loadHTMLString("<!doctype html><title>selectors</title>", baseURL: nil)
            }
            then()
        }
    }

    /// Called off the main thread; waits for the main thread to check them.
    func validSync(_ selectors: [String]) -> Set<String> {
        guard !selectors.isEmpty else {
            DispatchQueue.main.async { self.release() }
            return []
        }
        let semaphore = DispatchSemaphore(value: 0)
        var valid = Set(selectors)
        DispatchQueue.main.async {
            guard let webView = self.webView else { semaphore.signal(); return }
            let script = """
            const ok = [];
            for (const s of list) { try { document.querySelector(s); ok.push(s); } catch (e) {} }
            return ok;
            """
            webView.callAsyncJavaScript(script, arguments: ["list": selectors], in: nil, in: .page) { result in
                if case .success(let value) = result, let ok = value as? [String] { valid = Set(ok) }
                semaphore.signal()
            }
        }
        _ = semaphore.wait(timeout: .now() + 60)
        DispatchQueue.main.async { self.release() }
        return valid
    }

    /// Done with it until the next build.
    private func release() {
        holds = max(0, holds - 1)
        if holds == 0 { webView = nil }
    }
}
