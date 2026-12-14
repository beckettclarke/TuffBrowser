import CryptoKit
import Foundation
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

    private var activeLists: [FilterList] {
        Self.lists + (AppSettings.shared.mods.hideCookieBanners ? Self.cookieBannerLists : [])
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
    }

    private var active: [WKContentRuleList] = []
    private let advanced = AdvancedContentBlocker()
    private let controllers = NSHashTable<WKUserContentController>.weakObjects()
    /// Controllers whose tab is showing a site the user allowed ads on (lists taken out).
    private let skipped = NSHashTable<WKUserContentController>.weakObjects()
    private var started = false
    private var building = false
    private var timer: Timer?

    private var enabled: Bool { AppSettings.shared.privacy.blockAds }

    private var folder: URL {
        let url = Paths.appSupport.appendingPathComponent("ContentBlocker", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    private var listsFolder: URL {
        let url = folder.appendingPathComponent("Lists", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    private var advancedFolder: URL { folder.appendingPathComponent("Advanced", isDirectory: true) }
    private var savedURL: URL { folder.appendingPathComponent("compiled.json") }
    private lazy var store: WKContentRuleListStore? = WKContentRuleListStore(url: folder.appendingPathComponent("Compiled", isDirectory: true))

    private var saved: Saved? {
        (try? Data(contentsOf: savedURL)).flatMap { try? JSONDecoder().decode(Saved.self, from: $0) }
    }

    // MARK: Tabs

    /// Every web view configuration (Incognito ones too) gets the lists.
    func attach(_ controller: WKUserContentController) {
        start()
        controllers.add(controller)
        advanced.attach(controller)
        if enabled { active.forEach(controller.add) }
    }

    /// Before a frame inside a tab's page navigates (`AdvancedContentBlocker.prepareFrame`).
    func prepareFrame(_ controller: WKUserContentController, for url: URL, in page: URL?) {
        advanced.prepareFrame(controller, for: url, in: page)
    }

    /// The tab's scripts and lists are also another tab's (a pop-up takes its opener's).
    func share(_ controller: WKUserContentController) {
        advanced.share(controller)
    }

    /// Before a tab's main frame navigates: lists off on sites the user allowed ads on.
    func prepare(_ controller: WKUserContentController, for url: URL) {
        guard enabled else { return }
        advanced.prepare(controller, for: url)
        let allowed = isAllowed(host: url.host)
        if allowed, !skipped.contains(controller) {
            active.forEach(controller.remove)
            skipped.add(controller)
        } else if !allowed, skipped.contains(controller) {
            active.forEach(controller.add)
            skipped.remove(controller)
        }
    }

    func isSkipping(_ controller: WKUserContentController) -> Bool { skipped.contains(controller) }

    #if DEBUG
    /// What a tab carries of the blocker, for `blockerscripts` in a debug script.
    func debugSummary(of controller: WKUserContentController) -> String {
        "lists=\(skipped.contains(controller) ? 0 : active.count) scripts=[\(advanced.debugNames(of: controller).joined(separator: ","))] generic=\(advanced.hasGeneric)"
    }
    #endif

    // MARK: Sites the user allows ads on

    private var cachedAllowlist: [String]?
    private var allowedHosts: Set<String> = []
    private var lastEnabled: Bool?
    private var lastCookieBanners: Bool?

    func isAllowed(host: String?) -> Bool {
        guard var candidate = host?.lowercased(), !candidate.isEmpty else { return false }
        let list = AppSettings.shared.privacy.adBlockAllowlist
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

    /// Flips blocking for `host` (and its subdomains) and reloads the tab showing it.
    func toggleAllowed(host: String, reloading tab: Tab?) {
        let host = host.lowercased().replacingOccurrences(of: "^www\\.", with: "", options: .regularExpression)
        var list = AppSettings.shared.privacy.adBlockAllowlist
        if isAllowed(host: host) {
            list.removeAll { host == $0 || host.hasSuffix("." + $0) }
        } else {
            list.append(host)
        }
        AppSettings.shared.privacy.adBlockAllowlist = list.sorted()
        if let view = tab?.webView, let url = view.url {
            prepare(view.configuration.userContentController, for: url)
            view.reload()
        }
    }

    // MARK: On / off

    func settingsChanged() {
        cachedAllowlist = AppSettings.shared.privacy.adBlockAllowlist
        allowedHosts = Set(cachedAllowlist ?? [])
        advanced.settingsChanged()
        let cookieBanners = AppSettings.shared.mods.hideCookieBanners
        let cookieBannersChanged = lastCookieBanners != nil && lastCookieBanners != cookieBanners
        lastCookieBanners = cookieBanners
        if lastEnabled != enabled {
            lastEnabled = enabled
            if enabled {
                for controller in controllers.allObjects where !skipped.contains(controller) {
                    active.forEach(controller.remove)
                    active.forEach(controller.add)
                }
                refreshIfNeeded(force: cookieBannersChanged)
            } else {
                for controller in controllers.allObjects { active.forEach(controller.remove) }
                skipped.removeAllObjects()
            }
        } else if cookieBannersChanged, enabled {
            refreshIfNeeded(force: true)
        }
    }

    private func activate(_ lists: [WKContentRuleList]) {
        let old = active
        active = lists
        guard enabled else { return }
        for controller in controllers.allObjects {
            old.forEach(controller.remove)
            if !skipped.contains(controller) { lists.forEach(controller.add) }
        }
    }

    // MARK: Startup and updates

    private func sweepOrphanedStores() {
        let files = FileManager.default
        let legacy = Paths.appSupport.appendingPathComponent("ContentRuleLists", isDirectory: true)
        let compiled = folder.appendingPathComponent("Compiled", isDirectory: true)
        let live = Set(saved?.identifiers ?? [])
        Self.cleanupQueue.async {
            try? files.removeItem(at: legacy)
            guard !live.isEmpty, let enumerator = files.enumerator(
                at: compiled, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]
            ) else { return }
            for case let url as URL in enumerator {
                guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
                let name = url.lastPathComponent
                let owned = name.hasPrefix("tuff.blocker.") || name.hasPrefix("tuff.ubo.")
                    || name.hasPrefix("ContentRuleList-tuff.blocker.") || name.hasPrefix("ContentRuleList-tuff.ubo.")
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
        }
        advanced.start(in: advancedFolder) {
            scriptsRead = true
            finish()
        }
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
        let t = Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { [weak self] _ in self?.refreshIfNeeded() }
        t.tolerance = 3600
        timer = t
    }

    /// Downloads the lists when they're missing or older than `refreshInterval`, and rebuilds
    /// when the compiled lists don't match them.
    func refreshIfNeeded(force: Bool = false) {
        guard enabled, !building else { return }
        let stale = force || active.isEmpty || saved.map {
            $0.fingerprint.isEmpty || $0.parserVersion != FilterListParser.version
                || Date().timeIntervalSince($0.updated) > Self.refreshInterval
        } ?? true
        guard stale else { return }
        building = true
        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            async let advancedSources = AdvancedContentBlocker.download()
            let texts = await self.download()
            let fingerprint = Self.fingerprint(texts)
            if let sources = await advancedSources {
                await MainActor.run { self.advanced.activate(sources) }
            }
            await MainActor.run { self.build(from: texts, fingerprint: fingerprint) }
        }
    }

    /// The lists' text, from the network when it can be had and the cached copy otherwise.
    private func download() async -> [String] {
        var texts: [String] = []
        let chosen = await MainActor.run { self.activeLists }
        for list in chosen {
            let file = listsFolder.appendingPathComponent(list.id + ".txt")
            if let text = await fetch(list.url, depth: 0) {
                try? text.write(to: file, atomically: true, encoding: .utf8)
                texts.append(text)
            } else if let cached = try? String(contentsOf: file, encoding: .utf8) {
                texts.append(cached)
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
              let text = String(data: data, encoding: .utf8) else { return nil }
        guard depth < 2, text.contains("!#include ") else { return text }
        var out: [String] = []
        for line in text.components(separatedBy: .newlines) {
            if line.hasPrefix("!#include "), let included = URL(string: String(line.dropFirst(10)).trimmingCharacters(in: .whitespaces), relativeTo: url),
               included.host == url.host, let body = await fetch(included.absoluteURL, depth: depth + 1) {
                out.append(body)
            } else {
                out.append(line)
            }
        }
        return out.joined(separator: "\n")
    }

    @MainActor
    private func build(from texts: [String], fingerprint: String) {
        guard !texts.isEmpty, let store else { building = false; return }
        if let saved, saved.fingerprint == fingerprint, saved.parserVersion == FilterListParser.version, !active.isEmpty,
           saved.generic != true || advanced.hasGeneric {
            // Unchanged: just note that it was checked.
            save(Saved(fingerprint: fingerprint, identifiers: saved.identifiers, updated: Date(), parserVersion: FilterListParser.version, generic: saved.generic))
            building = false
            return
        }
        let started = Date()
        SelectorValidator.shared.prepare { [weak self] in
            Task.detached(priority: .utility) {
                let result = FilterListParser.parse(texts) { selectors in
                    SelectorValidator.shared.validSync(selectors)
                }
                let generic = GenericHiding.script(for: result.generic)
                await MainActor.run {
                    guard let self else { return }
                    let seconds = String(format: "%.1f", Date().timeIntervalSince(started))
                    NSLog("Tuff: content blocker translated \(result.networkFilters) network and \(result.cosmeticFilters) cosmetic filters (\(result.skipped) skipped) into \(result.webkitRules) rules in \(result.lists.count) lists (\(seconds)s)")
                    ExtensionManager.shared.trace("blocker: \(result.networkFilters) network + \(result.cosmeticFilters) cosmetic filters, \(result.skipped) skipped, \(result.webkitRules) rules in \(result.lists.count) lists (\(seconds)s)")
                    self.compile(result.lists, generic: generic, fingerprint: fingerprint, in: store)
                }
            }
        }
    }

    private func compile(_ sources: [String], generic: String?, fingerprint: String, in store: WKContentRuleListStore) {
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
                ExtensionManager.shared.trace("blocker: compiled \(lists.count) of \(remaining.count) lists in \(seconds)s \(failures)")
                if !failures.isEmpty { NSLog("Tuff: some filter rules did not compile: \(failures)") }
                guard !lists.isEmpty else { return }
                let old = self.saved
                // The lists and the script that hides what they leave to it change together.
                self.advanced.activate(generic: generic)
                self.activate(lists)
                let identifiers = compiled.enumerated().compactMap { $0.element == nil ? nil : prefix + String($0.offset) }
                // With a failure the fingerprint isn't kept, so the next check tries again.
                self.save(Saved(
                    fingerprint: failures.isEmpty ? fingerprint : "", identifiers: identifiers, updated: Date(),
                    parserVersion: FilterListParser.version, generic: generic != nil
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

/// Checks element-hiding selectors with WebKit's own CSS parser: one invalid selector would
/// make WebKit drop the whole batch it was grouped with.
final class SelectorValidator {
    static let shared = SelectorValidator()
    private var webView: WKWebView?

    /// Creates the (main-thread) web view used for checking.
    func prepare(_ then: @escaping () -> Void) {
        DispatchQueue.main.async {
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
        guard !selectors.isEmpty else { return [] }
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
        // Done with it until the next build.
        DispatchQueue.main.async { self.webView = nil }
        return valid
    }
}
