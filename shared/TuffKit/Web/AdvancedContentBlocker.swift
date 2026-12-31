import Foundation
import WebKit

/// The part of the built-in blocker that WebKit content rule lists cannot express: page-world
/// scriptlets, isolated-world scriptlets and procedural cosmetic filters. The scripts are the
/// maintained, precompiled uBlock Origin Lite rulesets, downloaded and cached like filter lists.
final class AdvancedContentBlocker {
    struct Sources {
        /// The page-world scriptlets: everything, for the sites named in it.
        var main: String
        var isolated: String
        var cosmetic: String
        /// The page-world scriptlets every site gets and nothing else: what a site with no
        /// entry of its own runs in place of `main`. Empty if there are none.
        var everywhere = ""
        /// Which sites each script has something for. nil when that isn't known (scripts cached
        /// by an older version): they then go to every site, as they used to.
        var needs: Needs?
    }

    /// The sites one of the scripts has entries for, in the forms uBO looks a frame up by.
    struct HostIndex: Codable, Equatable {
        struct Pattern: Codable, Equatable {
            /// Text every host the regex matches contains (uBO's own first test).
            var needle: String
            var pattern: String
            /// A regex the page's path must match as well, if any.
            var path: String?
        }

        /// Hostnames, and `name.*` for a name under any suffix.
        var hosts: Set<String> = []
        /// The same, for frames inside a page of that host (uBO's `host>>`).
        var ancestors: Set<String> = []
        var regexes: [Pattern] = []
        /// Couldn't be worked out, or has an entry for every site.
        var everywhere = false

        /// A host with its parent domains, then the `name.*` form of each: the lookups uBO's
        /// scripts make (`scriptletGlobals.origins`, and the cosmetic script's needles).
        static func names(of host: String) -> (hosts: [String], entities: [String]) {
            var hosts = [host]
            var rest = host[...]
            while let dot = rest.firstIndex(of: ".") {
                rest = rest[rest.index(after: dot)...]
                if !rest.isEmpty { hosts.append(String(rest)) }
            }
            var entities: [String] = []
            for name in hosts {
                var value = name[...]
                while let dot = value.lastIndex(of: ".") {
                    value = value[..<dot]
                    entities.append(value + ".*")
                }
            }
            return (hosts, entities)
        }

        private static var compiled: [String: NSRegularExpression?] = [:]

        private static func regex(_ pattern: String) -> NSRegularExpression? {
            if let known = compiled[pattern] { return known }
            let regex = try? NSRegularExpression(pattern: pattern)
            compiled[pattern] = regex
            return regex
        }

        /// Whether a frame at `host` (and `path`), in a page at `top` (nil for the page itself),
        /// may have an entry. Errs on the side of yes: the script then makes uBO's own, exact
        /// lookup.
        func has(host: String, top: String?, path: String? = nil) -> Bool {
            if everywhere { return true }
            let own = Self.names(of: host)
            if own.hosts.contains(where: hosts.contains) || own.entities.contains(where: hosts.contains) { return true }
            if !ancestors.isEmpty {
                // A page's own frames are looked up under it; so is the page (they come later).
                let above = Self.names(of: top ?? host)
                if above.hosts.contains(where: ancestors.contains) || above.entities.contains(where: ancestors.contains) { return true }
            }
            for entry in regexes {
                let candidates = own.hosts.filter { $0.contains(entry.needle) }
                if candidates.isEmpty { continue }
                // A pattern only JavaScript understands: leave it to the script.
                guard let regex = Self.regex(entry.pattern) else { return true }
                guard candidates.contains(where: { regex.firstMatch(in: $0, range: NSRange($0.startIndex..., in: $0)) != nil }) else { continue }
                guard let pathPattern = entry.path, let path, !path.isEmpty else { return true }
                guard let pathRegex = Self.regex(pathPattern) else { return true }
                if pathRegex.firstMatch(in: path, range: NSRange(path.startIndex..., in: path)) != nil { return true }
            }
            return false
        }
    }

    struct Needs: Codable, Equatable {
        var main = HostIndex()
        var isolated = HostIndex()
        var cosmetic = HostIndex()
    }

    /// Retained only when there is no disk cache folder (tests); in production the ~2.6 MB of raw
    /// JS strings are dropped right after building `WKUserScript`s and reloaded from `folder` if
    /// ad-block settings change.
    private var retainedSources: Sources?
    private var retainedGeneric: String?
    /// Per-host scriptlet index kept in memory for `wanted(for:top:)`.
    private var needs: Needs?
    private var genericAvailable = false
    /// "generic", "main", "everywhere", "isolated", "cosmetic".
    private var scripts: [String: WKUserScript] = [:]
    private static let order = ["generic", "everywhere", "main", "isolated", "cosmetic"]
    private let controllers = NSHashTable<WKUserContentController>.weakObjects()
    private let skipped = NSHashTable<WKUserContentController>.weakObjects()
    /// Which of the scripts each tab has now.
    private let attached = NSMapTable<WKUserContentController, NSSet>.weakToStrongObjects()
    /// Tabs that share their scripts with another (a pop-up and the page that opened it):
    /// scripts are added for the one and never taken away from the other.
    private let shared = NSHashTable<WKUserContentController>.weakObjects()
    private final class PreparedSites {
        var entries: [(url: URL, top: String?)] = []
    }
    /// Sites already prepared for each tab (main frame + subframes) so `applyBuiltScripts`
    /// restores only the bundles each tab actually needs instead of un-trimming all open tabs
    /// back to all ~2.6 MB on startup load, generic rebuilds, or 12-hour refreshes.
    private let preparedSites = NSMapTable<WKUserContentController, PreparedSites>.weakToStrongObjects()
    private var started = false
    private var folder: URL?
    private var settingsKey = ""
    private var cacheRevision = 0
    private var genericRevision = 0
    private var reloadRevision = 0
    private static let cacheQueue = DispatchQueue(label: "Tuff.AdvancedContentBlocker.cache", qos: .utility)

    private var enabled: Bool { ContentBlockerHost.blocksAds }

    /// Whether the generic hiding script is in place: without it, lists made for it hide much less.
    var hasGeneric: Bool { genericAvailable }

    func start(in folder: URL, then ready: @escaping () -> Void = {}) {
        guard !started else { return }
        started = true
        self.folder = folder
        let revision = cacheRevision, genericRevision = genericRevision
        Self.cacheQueue.async { [weak self] in
            let sources = Self.read(from: folder)
            let generic = try? String(contentsOf: folder.appendingPathComponent("generic.js"), encoding: .utf8)
            DispatchQueue.main.async {
                guard let self else { return }
                let useSources: Sources? = (self.cacheRevision == revision && self.needs == nil && self.scripts["main"] == nil) ? sources : nil
                let useGeneric: String? = (self.genericRevision == genericRevision && !self.genericAvailable) ? generic : nil
                if let useSources {
                    self.needs = useSources.needs
                }
                if let useGeneric, !useGeneric.isEmpty {
                    self.genericAvailable = true
                }
                if useSources != nil || (useGeneric != nil && !useGeneric!.isEmpty) {
                    self.applyBuiltScripts(sources: useSources, generic: useGeneric, replaceAll: false)
                }
                ready()
            }
        }
    }

    // MARK: Tabs

    func attach(_ controller: WKUserContentController) {
        controllers.add(controller)
        guard enabled, !skipped.contains(controller) else { return }
        // Everything, until the tab says where it is going (`prepare`).
        apply(everything, to: controller, trimming: false)
    }

    /// Before a tab's main frame navigates: off on sites the user allowed ads on, and otherwise
    /// only the scripts that have something for the site.
    func prepare(_ controller: WKUserContentController, for url: URL, allowed: Bool = false) {
        let sites = preparedSites.object(forKey: controller) ?? PreparedSites()
        if shared.contains(controller) {
            if sites.entries.count < 32 { sites.entries.append((url, nil)) }
        } else {
            sites.entries = [(url, nil)]
        }
        preparedSites.setObject(sites, forKey: controller)
        guard enabled else { return }
        if allowed {
            if !skipped.contains(controller) {
                apply([], to: controller, trimming: true)
                skipped.add(controller)
            }
            return
        }
        skipped.remove(controller)
        apply(wanted(for: url, top: nil), to: controller, trimming: !shared.contains(controller))
    }

    /// Before a frame inside a tab's page navigates: adds the scripts that have something for
    /// the frame's own site. Hostless frames (`about:srcdoc`, `about:blank`, `data:`, …) inherit
    /// their parent page's origin, which `prepare(_:for:)` has already handled.
    func prepareFrame(_ controller: WKUserContentController, for url: URL, in page: URL?) {
        guard Self.webHost(of: url) != nil else { return }
        let sites = preparedSites.object(forKey: controller) ?? PreparedSites()
        if sites.entries.count < 32 { sites.entries.append((url, page?.host)) }
        preparedSites.setObject(sites, forKey: controller)
        guard enabled, !skipped.contains(controller), needs != nil else { return }
        apply(wanted(for: url, top: page?.host), to: controller, trimming: false)
    }

    /// The tab's scripts are also another tab's (a pop-up takes its opener's).
    func share(_ controller: WKUserContentController) {
        shared.add(controller)
    }

    #if DEBUG
    func debugNames(of controller: WKUserContentController) -> [String] {
        let names = (attached.object(forKey: controller) as? Set<String>) ?? []
        return Self.order.filter(names.contains) + (needs == nil ? ["(no index)"] : [])
    }
    #endif

    private var everything: Set<String> {
        Set(["generic", "main", "isolated", "cosmetic"].filter { scripts[$0] != nil })
    }

    /// The web hostname of `url`, including the inner origin of a `blob:` URL; nil for hostless
    /// or non-web schemes (`about:srcdoc`, `about:blank`, `data:`, `file:`, `tuff:`, …).
    static func webHost(of url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased() else { return nil }
        if scheme == "http" || scheme == "https" {
            guard let host = url.host?.lowercased(), !host.isEmpty else { return nil }
            return host
        }
        if scheme == "blob", let inner = URL(string: String(url.absoluteString.dropFirst(5))) {
            return webHost(of: inner)
        }
        return nil
    }

    /// The scripts with something for a frame at `url` in a page at `top` (nil: the page itself).
    private func wanted(for url: URL, top: String?) -> Set<String> {
        guard Self.canRemove, let needs else { return everything }
        guard let host = Self.webHost(of: url) ?? top?.lowercased(), !host.isEmpty else { return [] }
        let top = top?.lowercased()
        // As `location.pathname` has it.
        let path = url.path(percentEncoded: true)
        var names: Set<String> = ["generic"]
        names.insert(needs.main.has(host: host, top: top, path: path) ? "main" : "everywhere")
        if needs.isolated.has(host: host, top: top, path: path) { names.insert("isolated") }
        if needs.cosmetic.has(host: host, top: top) { names.insert("cosmetic") }
        return names.filter { scripts[$0] != nil }
    }

    private func apply(_ names: Set<String>, to controller: WKUserContentController, trimming: Bool) {
        let have = (attached.object(forKey: controller) as? Set<String>) ?? []
        var names = trimming ? names : names.union(have)
        // `main` does what `everywhere` does, and more.
        if names.contains("main") { names.remove("everywhere") }
        guard names != have else { return }
        for name in have.subtracting(names) {
            if let script = scripts[name] { remove(script, from: controller) }
        }
        for name in Self.order where names.contains(name) && !have.contains(name) {
            if let script = scripts[name] { controller.addUserScript(script) }
        }
        attached.setObject(names as NSSet, forKey: controller)
    }

    // MARK: On / off

    func settingsChanged() {
        let key = "\(enabled)|\(ContentBlockerHost.allowedSites.joined(separator: ","))"
        guard key != settingsKey else { return }
        if !enabled {
            skipped.removeAllObjects()
            detachAllScripts()
            settingsKey = key
            return
        }
        if let folder {
            reloadRevision += 1
            let revision = reloadRevision
            Self.cacheQueue.async { [weak self] in
                let sources = Self.read(from: folder)
                let generic = try? String(contentsOf: folder.appendingPathComponent("generic.js"), encoding: .utf8)
                DispatchQueue.main.async {
                    guard let self, self.reloadRevision == revision else { return }
                    self.needs = sources?.needs ?? self.needs
                    self.genericAvailable = generic.map { !$0.isEmpty } ?? false
                    self.applyBuiltScripts(sources: sources, generic: generic, replaceAll: true)
                }
            }
        } else {
            applyBuiltScripts(sources: retainedSources, generic: retainedGeneric, replaceAll: true)
        }
    }

    func activate(_ sources: Sources) {
        cacheRevision += 1
        needs = sources.needs
        settingsKey = ""
        if folder == nil { retainedSources = sources }
        applyBuiltScripts(sources: sources, generic: nil, replaceAll: false)
        if let folder {
            Self.cacheQueue.async { Self.save(sources, to: folder) }
        }
        ContentBlockerHost.trace("blocker: advanced scripts active (main \(sources.main.count), everywhere \(sources.everywhere.count), isolated \(sources.isolated.count), cosmetic \(sources.cosmetic.count) chars)")
    }

    /// The generic hiding script that goes with the content rule lists now in use (nil: none).
    func activate(generic script: String?) {
        genericRevision += 1
        genericAvailable = script.map { !$0.isEmpty } ?? false
        settingsKey = ""
        if folder == nil { retainedGeneric = script }
        applyBuiltScripts(sources: nil, generic: script ?? "", replaceAll: false)
        if let folder {
            Self.cacheQueue.async {
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let file = folder.appendingPathComponent("generic.js")
                if let script {
                    try? script.write(to: file, atomically: true, encoding: .utf8)
                } else {
                    try? FileManager.default.removeItem(at: file)
                }
            }
        }
    }

    private func detachAllScripts() {
        for controller in controllers.allObjects {
            for name in (attached.object(forKey: controller) as? Set<String>) ?? [] {
                if let script = scripts[name] { remove(script, from: controller) }
            }
        }
        attached.removeAllObjects()
        scripts = [:]
    }

    private func applyBuiltScripts(sources: Sources?, generic: String?, replaceAll: Bool) {
        let updatedNames: Set<String>
        if replaceAll {
            updatedNames = Set(Self.order)
        } else {
            var set = Set<String>()
            if sources != nil { set.formUnion(["everywhere", "main", "isolated", "cosmetic"]) }
            if generic != nil { set.insert("generic") }
            updatedNames = set
        }
        for controller in controllers.allObjects {
            let have = (attached.object(forKey: controller) as? Set<String>) ?? []
            let dropping = have.intersection(updatedNames)
            guard !dropping.isEmpty else { continue }
            for name in dropping {
                if let script = scripts[name] { remove(script, from: controller) }
            }
            let remaining = have.subtracting(dropping)
            if remaining.isEmpty {
                attached.removeObject(forKey: controller)
            } else {
                attached.setObject(remaining as NSSet, forKey: controller)
            }
        }
        for name in updatedNames { scripts.removeValue(forKey: name) }

        settingsKey = "\(enabled)|\(ContentBlockerHost.allowedSites.joined(separator: ","))"
        guard enabled else {
            detachAllScripts()
            return
        }
        let guardPrefix = Self.allowlistGuard(ContentBlockerHost.allowedSites)
        #if DEBUG
        let disabled = Set((ProcessInfo.processInfo.environment["TUFF_BLOCKER_DISABLE"] ?? "").split(separator: ",").map(String.init))
        #endif
        var entries: [(name: String, source: String, world: WKContentWorld)] = []
        if let generic {
            entries.append((name: "generic", source: generic, world: ContentBlockerHost.scriptWorld))
        }
        if let sources {
            entries.append((name: "everywhere", source: sources.everywhere, world: WKContentWorld.page))
            entries.append((name: "main", source: sources.main, world: WKContentWorld.page))
            entries.append((name: "isolated", source: sources.isolated, world: ContentBlockerHost.scriptWorld))
            entries.append((name: "cosmetic", source: sources.cosmetic, world: ContentBlockerHost.scriptWorld))
        }
        for entry in entries where !entry.source.isEmpty {
            #if DEBUG
            // `main` off takes what it gives every site with it.
            if disabled.contains(entry.name) || (entry.name == "everywhere" && disabled.contains("main")) { continue }
            #endif
            scripts[entry.name] = ContentBlockerHost.makeScript(guardPrefix + entry.source + "\n})();\n", in: entry.world)
        }
        for controller in controllers.allObjects where !skipped.contains(controller) {
            if let sites = preparedSites.object(forKey: controller), !sites.entries.isEmpty {
                if !shared.contains(controller), let main = sites.entries.first,
                   ContentBlocker.shared.isAllowed(host: main.url.host) {
                    apply([], to: controller, trimming: true)
                    skipped.add(controller)
                    continue
                }
                var target = Set<String>()
                for entry in sites.entries { target.formUnion(wanted(for: entry.url, top: entry.top)) }
                apply(target, to: controller, trimming: !shared.contains(controller))
            } else {
                apply(everything, to: controller, trimming: false)
            }
        }
    }

    private func remove(_ script: WKUserScript, from controller: WKUserContentController) {
        guard Self.canRemove else { return }
        #if os(macOS)
        controller.perform(Self.removeSelector, with: script)
        #else
        // iOS apps keep to public API: every script comes off, and the others go back on.
        let others = controller.userScripts.filter { $0 !== script }
        controller.removeAllUserScripts()
        others.forEach(controller.addUserScript)
        #endif
    }

    #if os(macOS)
    private static let removeSelector = NSSelectorFromString("_removeUserScript:")
    /// Without WebKit's (private) way to take one script off a tab, every script stays on every tab.
    private static let canRemove = WKUserContentController.instancesRespond(to: removeSelector)
    #else
    private static let canRemove = true
    #endif

    private static func allowlistGuard(_ hosts: [String]) -> String {
        let data = try? JSONSerialization.data(withJSONObject: hosts.map { $0.lowercased() })
        let json = data.flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
        return """
        (() => {
        const allowed = \(json);
        let hostname = location.hostname.toLowerCase();
        try {
          const origins = document.location.ancestorOrigins;
          if (origins && origins.length) hostname = new URL(origins[origins.length - 1]).hostname.toLowerCase();
        } catch (e) {}
        for (const domain of allowed) {
          if (hostname === domain || hostname.endsWith('.' + domain)) return;
        }

        """
    }

    // MARK: Cached sources

    private static func read(from folder: URL) -> Sources? {
        func read(_ name: String) -> String? {
            try? String(contentsOf: folder.appendingPathComponent(name + ".js"), encoding: .utf8)
        }
        guard let main = read("main"), let isolated = read("isolated"), let cosmetic = read("cosmetic") else { return nil }
        var sources = Sources(main: main, isolated: isolated, cosmetic: cosmetic)
        // Written last (`save`): there only when the scripts beside it are the ones it describes.
        if let data = try? Data(contentsOf: folder.appendingPathComponent("needs.json")),
           let needs = try? JSONDecoder().decode(Needs.self, from: data) {
            sources.needs = needs
            if let everywhere = read("everywhere") {
                let slim = slimEverywhere(everywhere)
                sources.everywhere = slim
                if slim.count < everywhere.count {
                    try? slim.write(to: folder.appendingPathComponent("everywhere.js"), atomically: true, encoding: .utf8)
                }
            }
        }
        return sources
    }

    private static func save(_ sources: Sources, to folder: URL) {
        let files = FileManager.default
        try? files.createDirectory(at: folder, withIntermediateDirectories: true)
        let needsFile = folder.appendingPathComponent("needs.json")
        try? files.removeItem(at: needsFile)
        for (name, source) in [("main", sources.main), ("isolated", sources.isolated), ("cosmetic", sources.cosmetic), ("everywhere", sources.everywhere)] {
            try? source.write(to: folder.appendingPathComponent(name + ".js"), atomically: true, encoding: .utf8)
        }
        if let needs = sources.needs, let data = try? JSONEncoder().encode(needs) {
            try? data.write(to: needsFile, options: .atomic)
        }
    }

    // MARK: uBO Lite's maintained filtering scripts

    private static let root = "https://raw.githubusercontent.com/uBlockOrigin/uBOL-home/main/chromium/"
    private static let rulesetIDs = ["ublock-filters", "easyprivacy", "easylist", "ublock-badware", "ublock-unbreak"]

    static func download() async -> Sources? {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        guard let scriptletData = await fetch("rulesets/scriptlet-details.json", session: session),
              let rulesetData = await fetch("rulesets/ruleset-details.json", session: session),
              let availability = scriptletAvailability(scriptletData),
              let specific = specificRulesets(rulesetData) else { return nil }

        async let main = downloadWorld("main", available: availability["MAIN"] ?? [], session: session)
        async let isolated = downloadWorld("isolated", available: availability["ISOLATED"] ?? [], session: session)
        async let cosmetic = downloadCosmetic(specific: specific, session: session)
        guard let mainWorld = await main, let isolatedWorld = await isolated, let cosmeticWorld = await cosmetic else { return nil }
        var needs = Needs(main: mainWorld.index, isolated: isolatedWorld.index, cosmetic: cosmeticWorld.index)
        // Only the page's world has a lighter script for the sites with no entry.
        if !isolatedWorld.everywhere.isEmpty { needs.isolated.everywhere = true }
        return Sources(
            main: mainWorld.full, isolated: isolatedWorld.full, cosmetic: cosmeticWorld.script,
            everywhere: mainWorld.everywhere, needs: needs
        )
    }

    private static func fetch(_ path: String, session: URLSession) async -> Data? {
        guard let url = URL(string: root + path) else { return nil }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 45)
        request.setValue("Tuff", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              !data.isEmpty, data.count < 20_000_000 else { return nil }
        return data
    }

    private static func scriptletAvailability(_ data: Data) -> [String: Set<String>]? {
        guard let entries = try? JSONSerialization.jsonObject(with: data) as? [[Any]] else { return nil }
        var result: [String: Set<String>] = [:]
        for entry in entries {
            guard entry.count == 2, let id = entry[0] as? String,
                  let worlds = entry[1] as? [String: Any] else { continue }
            for world in ["MAIN", "ISOLATED"] {
                if let hosts = worlds[world] as? [String], !hosts.isEmpty {
                    result[world, default: []].insert(id)
                }
            }
        }
        return result
    }

    private static func specificRulesets(_ data: Data) -> Set<String>? {
        guard let entries = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return nil }
        return Set(entries.compactMap { entry in
            guard let id = entry["id"] as? String, rulesetIDs.contains(id),
                  let css = entry["css"] as? [String: Any],
                  let count = css["specific"] as? Int, count > 0 else { return nil }
            return id
        })
    }

    /// One line of a ruleset's data, `const name = /* count */ <json>;`, decoded.
    private static func dataLiteral(_ name: String, in lines: [Substring]) -> Any? {
        for line in lines where line.contains("const " + name + " = ") {
            guard let declaration = line.range(
                of: #"^\s*const "# + NSRegularExpression.escapedPattern(for: name) + #" = (/\* \d+ \*/ )?"#, options: .regularExpression
            ), line.hasSuffix(";") else { continue }
            let literal = line[declaration.upperBound..<line.index(before: line.endIndex)]
            guard let data = literal.data(using: .utf8) else { continue }
            return try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        }
        return nil
    }

    private static func flag(_ name: String, in source: String) -> Bool {
        source.contains("const $\(name)$ = true;")
    }

    /// One ruleset's scriptlets, taken apart.
    struct Ruleset {
        /// The ruleset behind a test of whether the frame has an entry in it.
        var guarded: String
        /// What it does on a site with no entry of its own (JavaScript; empty if nothing).
        var everywhere = ""
        var index = HostIndex()
    }

    static func guardingScriptlet(_ source: String) -> String { ruleset(source).guarded }

    /// Wraps one ruleset's scriptlets so that a frame they have nothing for skips them, and
    /// lists the sites they are for (so a tab elsewhere needn't be given them at all).
    ///
    /// Unwrapped, every frame of every page decodes the ruleset's tables to find that out: about
    /// 570 KB of JSON and 35,000 strings in the page's world and as much again in Tuff's, each
    /// time. The guard asks the same question (this host and its parents, their `name.*` forms,
    /// the top page's with `>>`, and the ruleset's host regexes) of a table of hashes that takes
    /// nothing to set up. A scriptlet the ruleset gives every site (`*`) is called directly, with
    /// its arguments worked out here, when nothing else applies; a host with an entry of its own
    /// runs the ruleset as uBO wrote it, exceptions and all.
    ///
    /// Anything not in the expected shape is left as it was, and goes to every site.
    static func ruleset(_ source: String) -> Ruleset {
        let unknown = Ruleset(guarded: source, index: HostIndex(everywhere: true))
        let lines = source.split(separator: "\n", omittingEmptySubsequences: false)
        guard let hosts = dataLiteral("scriptletHostnames", in: lines) as? [String], !hosts.isEmpty,
              let secret = scriptletSecret(source), !secret.contains("\""), !secret.contains("\\") else { return unknown }
        var index = HostIndex()
        var regexes = "null"
        if flag("hasRegexes", in: source) {
            // Kept as uBO wrote it; the guard runs the host regexes itself.
            guard let line = lines.first(where: { $0.contains("const scriptletFromRegexes = ") }),
                  let declaration = line.range(of: #"^\s*const scriptletFromRegexes = (/\* \d+ \*/ )?"#, options: .regularExpression),
                  line.hasSuffix(";") else { return unknown }
            let literal = String(line[declaration.upperBound..<line.index(before: line.endIndex)])
            guard let data = literal.data(using: .utf8), let entries = (try? JSONSerialization.jsonObject(with: data)) as? [Any] else { return unknown }
            for position in stride(from: 0, to: entries.count, by: 2) {
                guard let entry = entries[position] as? [String: Any], let needle = entry["needle"] as? String,
                      let pattern = entry["hn"] as? String else { return unknown }
                index.regexes.append(HostIndex.Pattern(needle: needle, pattern: pattern, path: entry["pn"] as? String))
            }
            regexes = literal
        }
        var everywhere = ""
        if let star = hosts.firstIndex(of: "*") {
            guard let calls = scriptletCalls(forHostAt: star, in: lines) else { return unknown }
            everywhere = """
            (function (id) {
            const globals = self[id];
            if (!globals || !globals.origins || globals.origins.length === 0) return;
            const f = globals.functionRefs;
            \(calls.map { "try { \($0); } catch (e) {}" }.joined(separator: "\n"))
            })("\(secret)");
            """
        }
        for host in hosts where host != "*" {
            if host.hasSuffix(">>") { index.ancestors.insert(String(host.dropLast(2)).lowercased()) } else { index.hosts.insert(host.lowercased()) }
        }
        let table = GenericHiding.table(hosts.filter { $0 != "*" })
        let ancestors = flag("hasAncestors", in: source)
        var guarded = "if (__tuffScriptletNeeds(\"\(secret)\", \"\(table)\", \(ancestors), \(regexes))) {\n" + source + "\n}"
        if !everywhere.isEmpty { guarded += " else {\n" + everywhere + "\n}" }
        return Ruleset(guarded: guarded, everywhere: everywhere, index: index)
    }

    /// The calls a ruleset makes for the host at `index` of its table, as JavaScript on
    /// `f` (its `functionRefs`). nil if they can't be worked out, or include an exception.
    private static func scriptletCalls(forHostAt index: Int, in lines: [Substring]) -> [String]? {
        func text(_ value: Any?) -> String? {
            if let value = value as? String { return value }
            if let value = value as? NSNumber { return value.stringValue }
            return nil
        }
        guard let refs = dataLiteral("arglistRefs", in: lines) as? [Any], refs.indices.contains(index),
              let arglists = dataLiteral("arglists", in: lines) as? [Any],
              let args = dataLiteral("args", in: lines) as? [Any],
              let own = text(refs[index]) else { return nil }
        var calls: [String] = []
        for token in own.split(separator: ",") {
            // 0 switches every scriptlet off and a negative number is an exception: neither
            // belongs to "every site".
            guard let ref = Int(token.trimmingCharacters(in: .whitespaces)), ref > 0, arglists.indices.contains(ref),
                  let arglist = text(arglists[ref]) else { return nil }
            let numbers = arglist.split(separator: ",").map { Int($0.trimmingCharacters(in: .whitespaces)) }
            guard let function = numbers.first ?? nil, function >= 0 else { return nil }
            var values: [String] = []
            for number in numbers.dropFirst() {
                guard let number, args.indices.contains(number),
                      let data = try? JSONSerialization.data(withJSONObject: args[number], options: [.fragmentsAllowed, .withoutEscapingSlashes]),
                      let literal = String(data: data, encoding: .utf8) else { return nil }
                values.append(literal)
            }
            calls.append("f[\(function)](\(values.joined(separator: ", ")))")
        }
        return calls
    }

    /// `__tuffScriptletNeeds(secret, table, ancestors, regexes)`: whether a ruleset has an entry
    /// for this frame, other than what it gives every site. The lookups are uBO's own
    /// (`indicesFromHostname` and the regex loop of each ruleset), on `GenericHiding.table`.
    private static let scriptletHostGuard = """
    const __tuffScriptletNeeds = (() => {
      \(GenericHiding.lookupSource)
      const hasKey = (t, key) => { hash(key); return has(t); };
      return (secret, table, ancestors, regexes) => {
        const globals = self[secret];
        const origins = globals && globals.origins;
        // Nothing runs in a frame with no origin; the ruleset says so itself.
        if (!origins || origins.length === 0) return true;
        const own = origins[0];
        for (const hn of own.hns) if (hn !== '*' && hasKey(table, hn)) return true;
        for (const en of own.ens) if (hasKey(table, en)) return true;
        if (ancestors) {
          for (const entry of origins) {
            if (entry.i === 0) continue;
            for (const hn of entry.hns) if (hasKey(table, hn + '>>')) return true;
            for (const en of entry.ens) if (hasKey(table, en + '>>')) return true;
          }
        }
        if (regexes) {
          const path = own.path;
          for (let i = 0; i < regexes.length; i += 2) {
            const { needle, hn, pn } = regexes[i];
            let pattern;
            for (const target of own.hns) {
              if (target.includes(needle) === false) continue;
              try {
                if (pattern === undefined) pattern = new RegExp(hn);
                if (pattern.test(target) === false) continue;
                if (pn && path && new RegExp(pn).test(path) === false) continue;
                return true;
              } catch (e) {
                return true;
              }
            }
          }
        }
        return false;
      };
    })();
    """

    /// One world's scriptlets: all of them (`full`), only what every site gets (`everywhere`,
    /// empty if nothing), and the sites the rest is for.
    private static func downloadWorld(
        _ world: String, available: Set<String>, session: URLSession
    ) async -> (full: String, everywhere: String, index: HostIndex)? {
        let base = "rulesets/scripting/scriptlet/\(world)/"
        guard let beginData = await fetch(base + "scriptlet-begin.js", session: session),
              let endData = await fetch(base + "scriptlet-end.js", session: session),
              let begin = String(data: beginData, encoding: .utf8),
              let end = String(data: endData, encoding: .utf8),
              begin.contains("scriptletGlobals.functionRefs"), end.contains("scriptletFrameworkEnd") else { return nil }
        var sources: [String] = []
        for id in rulesetIDs where available.contains(id) {
            guard let data = await fetch(base + id + ".js", session: session),
                  let source = String(data: data, encoding: .utf8), source.contains("const arglists") else { return nil }
            sources.append(source)
        }
        return assembleWorld(begin: begin, rulesets: sources, end: end)
    }

    static func assembleWorld(begin: String, rulesets sources: [String], end: String) -> (full: String, everywhere: String, index: HostIndex)? {
        let rulesets = sources.map(ruleset)
        let parts = [begin] + rulesets.map(\.guarded) + [end]
        let secrets = parts.compactMap(scriptletSecret)
        guard parts.count > 2, secrets.count == parts.count, Set(secrets).count == 1 else { return nil }
        var index = HostIndex()
        for ruleset in rulesets {
            index.hosts.formUnion(ruleset.index.hosts)
            index.ancestors.formUnion(ruleset.index.ancestors)
            index.regexes += ruleset.index.regexes
            if ruleset.index.everywhere { index.everywhere = true }
        }
        let full = compactingDataLiterals(([begin, scriptletHostGuard] + rulesets.map(\.guarded) + [end]).joined(separator: "\n"))
        let calls = rulesets.map(\.everywhere).filter { !$0.isEmpty }
        let everywhere = calls.isEmpty ? "" : slimEverywhere(([begin] + calls + [end]).joined(separator: "\n"))
        return (full, everywhere, index)
    }

    /// Drops top-level `function` and `class` declarations inside `uBOL_scriptletFrameworkBegin`
    /// that are unreachable from the `f[N](...)` calls in `everywhere.js`. uBO Lite's shared
    /// `scriptlet-begin.js` defines ~100 scriptlet helpers (~195 KB), while `everywhere.js`
    /// typically invokes only one or two of them (e.g. `preventClipboardWrite`). Returns `source`
    /// unchanged if the structure does not match expectations.
    static func slimEverywhere(_ source: String) -> String {
        guard let refsDeclRange = source.range(of: "scriptletGlobals.functionRefs = "),
              let refsOpen = source[refsDeclRange.upperBound...].firstIndex(of: "["),
              let refsClose = source[refsOpen...].firstIndex(of: "]"),
              let refsSemi = source[refsClose...].firstIndex(of: ";") else { return source }
        let refsRaw = source[source.index(after: refsOpen)..<refsClose]
        let refs = refsRaw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard !refs.isEmpty, refs.allSatisfy(isJSIdentifier) else { return source }

        // Collect all `f[N](` indices called after `functionRefs`.
        let tail = source[refsSemi...]
        var usedIndices = Set<Int>()
        var searchStart = tail.startIndex
        while let hit = tail.range(of: "f[", range: searchStart..<tail.endIndex) {
            let numStart = hit.upperBound
            var numEnd = numStart
            while numEnd < tail.endIndex, tail[numEnd].isASCII, tail[numEnd].isNumber {
                numEnd = tail.index(after: numEnd)
            }
            if numEnd > numStart, numEnd < tail.endIndex, tail[numEnd] == "]",
               let idx = Int(tail[numStart..<numEnd]), refs.indices.contains(idx) {
                usedIndices.insert(idx)
            }
            searchStart = numEnd
        }
        guard !usedIndices.isEmpty else { return source }

        guard let beginHeader = source.range(of: "function uBOL_scriptletFrameworkBegin("),
              let bodyOpen = source[beginHeader.upperBound...].firstIndex(of: "{") else { return source }
        let bytes = Array(source.utf8)
        let bodyStart = source.utf8.distance(from: source.startIndex, to: source.utf8.index(after: bodyOpen))
        let refsStart = source.utf8.distance(from: source.startIndex, to: refsDeclRange.lowerBound)
        guard bodyStart < refsStart else { return source }

        // Parse top-level `function <name>` and `class <name>` spans inside `uBOL_scriptletFrameworkBegin`.
        struct Decl {
            let name: String
            let start: Int
            let end: Int
        }
        var decls: [Decl] = []
        guard scanTopLevelDeclarations(in: bytes, from: bodyStart, to: refsStart, make: Decl.init, out: &decls), !decls.isEmpty else {
            return source
        }

        let declByName = Dictionary(decls.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        let allNames = Set(declByName.keys)

        // Seed reachability with directly called scriptlets + any declaration referenced by
        // non-declaration top-level code inside `begin` (excluding `functionRefs`).
        var keep = Set(usedIndices.map { refs[$0] })
        var cursor = bodyStart
        for d in decls {
            if cursor < d.start {
                keep.formUnion(referencedIdentifiers(in: bytes[cursor..<d.start], among: allNames))
            }
            cursor = d.end
        }
        if cursor < refsStart {
            keep.formUnion(referencedIdentifiers(in: bytes[cursor..<refsStart], among: allNames))
        }

        var queue = Array(keep)
        while let name = queue.popLast() {
            guard let decl = declByName[name] else { continue }
            for hit in referencedIdentifiers(in: bytes[decl.start..<decl.end], among: allNames) where keep.insert(hit).inserted {
                queue.append(hit)
            }
        }

        let dropped = decls.filter { !keep.contains($0.name) }
        guard !dropped.isEmpty else { return source }

        var out: [UInt8] = []
        out.reserveCapacity(bytes.count / 4)
        var pos = 0
        for decl in dropped {
            if pos < decl.start { out.append(contentsOf: bytes[pos..<decl.start]) }
            pos = decl.end
            while pos < refsStart, bytes[pos] == UInt8(ascii: "\n") || bytes[pos] == UInt8(ascii: "\r") { pos += 1 }
        }
        if pos < refsStart { out.append(contentsOf: bytes[pos..<refsStart]) }

        let slimRefs = refs.indices.map { usedIndices.contains($0) ? refs[$0] : "0" }.joined(separator: ",")
        let refsReplacement = "scriptletGlobals.functionRefs = [\(slimRefs)];"
        out.append(contentsOf: refsReplacement.utf8)
        let afterSemi = source.utf8.distance(from: source.startIndex, to: source.utf8.index(after: refsSemi))
        out.append(contentsOf: bytes[afterSemi...])
        return String(decoding: out, as: UTF8.self)
    }

    private static func isJSIdentifier(_ s: String) -> Bool {
        guard let first = s.utf8.first, isJSIdentStart(first) else { return false }
        return s.utf8.allSatisfy(isJSIdentContinue)
    }

    private static func isJSIdentStart(_ b: UInt8) -> Bool {
        (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || b == 95 || b == 36
    }

    private static func isJSIdentContinue(_ b: UInt8) -> Bool {
        isJSIdentStart(b) || (b >= 48 && b <= 57)
    }

    private static func referencedIdentifiers(in slice: ArraySlice<UInt8>, among targets: Set<String>) -> Set<String> {
        var found = Set<String>()
        var i = slice.startIndex
        let end = slice.endIndex
        while i < end {
            if isJSIdentStart(slice[i]) {
                let start = i
                i += 1
                while i < end, isJSIdentContinue(slice[i]) { i += 1 }
                let word = String(decoding: slice[start..<i], as: UTF8.self)
                if targets.contains(word) { found.insert(word) }
            } else {
                i += 1
            }
        }
        return found
    }

    /// Walks JS bytes from `start` (at brace depth 1 inside `uBOL_scriptletFrameworkBegin`) to
    /// `limit`, recording top-level `function <name>` and `class <name>` declarations. Returns
    /// false if brace depth ever falls below 1 or does not end at 1 (aborting safely).
    private static func scanTopLevelDeclarations<T>(
        in bytes: [UInt8], from start: Int, to limit: Int,
        make: (String, Int, Int) -> T, out: inout [T]
    ) -> Bool {
        // Track whether the previous non-trivia token allows a regex literal `/` (vs division).
        let regexKeywords: Set<String> = [
            "return", "case", "throw", "in", "of", "typeof", "void", "delete", "new", "yield", "await", "else", "do"
        ]
        var i = start
        var depth = 1
        var templateBraceDepths: [Int] = []
        var regexAllowed = true
        var pendingDecl: (name: String, start: Int, isFunction: Bool, parenDepth: Int, sawParams: Bool, sawBody: Bool)?

        func skipWS(_ idx: inout Int) {
            while idx < limit {
                let c = bytes[idx]
                if c == 32 || c == 9 || c == 10 || c == 13 { idx += 1 } else { break }
            }
        }

        while i < limit {
            let b = bytes[i]
            // Line comment
            if b == 47, i + 1 < limit, bytes[i + 1] == 47 {
                i += 2
                while i < limit, bytes[i] != 10 { i += 1 }
                continue
            }
            // Block comment
            if b == 47, i + 1 < limit, bytes[i + 1] == 42 {
                i += 2
                while i + 1 < limit, !(bytes[i] == 42 && bytes[i + 1] == 47) { i += 1 }
                i = min(limit, i + 2)
                continue
            }
            // Single or double quoted string
            if b == 39 || b == 34 {
                let q = b
                i += 1
                while i < limit {
                    if bytes[i] == 92 { i += 2; continue }
                    if bytes[i] == q { i += 1; break }
                    i += 1
                }
                regexAllowed = false
                continue
            }
            // Template literal
            if b == 96 {
                i += 1
                while i < limit {
                    if bytes[i] == 92 { i += 2; continue }
                    if bytes[i] == 96 { i += 1; regexAllowed = false; break }
                    if bytes[i] == 36, i + 1 < limit, bytes[i + 1] == 123 {
                        templateBraceDepths.append(depth)
                        depth += 1
                        i += 2
                        regexAllowed = true
                        break
                    }
                    i += 1
                }
                continue
            }
            // Regex literal
            if b == 47, regexAllowed {
                i += 1
                var inClass = false
                while i < limit {
                    let c = bytes[i]
                    if c == 92 { i += 2; continue }
                    if c == 91 { inClass = true }
                    else if c == 93 { inClass = false }
                    else if c == 47, !inClass { i += 1; break }
                    else if c == 10 { break }
                    i += 1
                }
                while i < limit, isJSIdentStart(bytes[i]) { i += 1 }
                regexAllowed = false
                continue
            }
            // Track parentheses inside a pending `function name(...)` header so default-object
            // parameters like `extraArgs = {}` are not mistaken for the function body `{`.
            if var decl = pendingDecl, decl.isFunction, !decl.sawBody {
                if b == 40 { // '('
                    decl.parenDepth += 1
                    decl.sawParams = true
                    pendingDecl = decl
                    i += 1
                    regexAllowed = true
                    continue
                }
                if b == 41 { // ')'
                    decl.parenDepth -= 1
                    if decl.parenDepth < 0 { return false }
                    pendingDecl = decl
                    i += 1
                    regexAllowed = false
                    continue
                }
            }
            // Closing brace: either resumes a template literal or pops a block.
            if b == 125 {
                depth -= 1
                if depth < 1 { return false }
                i += 1
                if let resumeDepth = templateBraceDepths.last, depth == resumeDepth {
                    templateBraceDepths.removeLast()
                    while i < limit {
                        if bytes[i] == 92 { i += 2; continue }
                        if bytes[i] == 96 { i += 1; regexAllowed = false; break }
                        if bytes[i] == 36, i + 1 < limit, bytes[i + 1] == 123 {
                            templateBraceDepths.append(depth)
                            depth += 1
                            i += 2
                            regexAllowed = true
                            break
                        }
                        i += 1
                    }
                    continue
                }
                if depth == 1, let decl = pendingDecl, decl.sawBody {
                    out.append(make(decl.name, decl.start, i))
                    pendingDecl = nil
                }
                regexAllowed = true
                continue
            }
            if b == 123 {
                if depth == 1, var decl = pendingDecl, !decl.sawBody,
                   (!decl.isFunction || (decl.sawParams && decl.parenDepth == 0)) {
                    decl.sawBody = true
                    pendingDecl = decl
                }
                depth += 1
                i += 1
                regexAllowed = true
                continue
            }
            if isJSIdentStart(b) {
                let wordStart = i
                i += 1
                while i < limit, isJSIdentContinue(bytes[i]) { i += 1 }
                let word = String(decoding: bytes[wordStart..<i], as: UTF8.self)
                if depth == 1, pendingDecl == nil, (word == "function" || word == "class") {
                    var peek = i
                    skipWS(&peek)
                    if peek < limit, bytes[peek] == 42 { // generator function*
                        peek += 1
                        skipWS(&peek)
                    }
                    if peek < limit, isJSIdentStart(bytes[peek]) {
                        let nameStart = peek
                        peek += 1
                        while peek < limit, isJSIdentContinue(bytes[peek]) { peek += 1 }
                        let name = String(decoding: bytes[nameStart..<peek], as: UTF8.self)
                        pendingDecl = (name, wordStart, word == "function", 0, false, false)
                        i = peek
                    }
                }
                regexAllowed = regexKeywords.contains(word)
                continue
            }
            if b >= 48 && b <= 57 {
                i += 1
                while i < limit, isJSIdentContinue(bytes[i]) || bytes[i] == 46 { i += 1 }
                regexAllowed = false
                continue
            }
            if b == 32 || b == 9 || b == 10 || b == 13 {
                i += 1
                continue
            }
            // Punctuation: `)` and `]` usually end an expression (division follows), except `if (...) /re/`
            // — in uBO scriptlets `)` is followed by `{`, `;`, `,`, `.`, `&&`, etc., never a regex without operator.
            regexAllowed = (b != 41 && b != 93)
            i += 1
        }
        return depth == 1 && templateBraceDepths.isEmpty && pendingDecl == nil
    }

    /// These scripts run in every frame of every page, and most of their bulk is data: arrays of
    /// thousands of hostnames and arguments (`const scriptletHostnames = /* 14236 */ ["*", …];`).
    /// JavaScriptCore turns each element of an array literal into a node of its own, twice (a
    /// syntax check when the script is read, a full parse when the function runs), for every
    /// frame. The same array as one JSON string handed to `JSON.parse` is a single token to the
    /// parser, and only built if the code reaches it. Only lines that are plain JSON change.
    static func compactingDataLiterals(_ source: String) -> String {
        var changed = false
        let lines = source.split(separator: "\n", omittingEmptySubsequences: false).map { line -> Substring in
            guard line.count > 2048, let replacement = compactDataLine(line) else { return line }
            changed = true
            return Substring(replacement)
        }
        return changed ? lines.joined(separator: "\n") : source
    }

    /// `const name = /* count */ [json];` → `const name = /* count */ JSON.parse("json");`
    private static func compactDataLine(_ line: Substring) -> String? {
        guard let declaration = line.range(of: #"^\s*const [A-Za-z_$][\w$]* = (/\* \d+ \*/ )?"#, options: .regularExpression),
              line.hasSuffix("];") else { return nil }
        let literal = line[declaration.upperBound..<line.index(before: line.endIndex)]
        guard literal.first == "[",
              let data = literal.data(using: .utf8),
              let array = try? JSONSerialization.jsonObject(with: data) as? [Any],
              array.allSatisfy({ $0 is String || $0 is NSNumber }),
              let encoded = try? JSONSerialization.data(withJSONObject: String(literal), options: [.fragmentsAllowed, .withoutEscapingSlashes]),
              let string = String(data: encoded, encoding: .utf8) else { return nil }
        return line[..<declaration.upperBound] + "JSON.parse(" + string + ");"
    }

    private static func scriptletSecret(_ source: String) -> String? {
        guard let start = source.range(of: "})(\"", options: .backwards)?.upperBound,
              let end = source[start...].firstIndex(of: "\"") else { return nil }
        return String(source[start..<end])
    }

    private static func downloadCosmetic(specific: Set<String>, session: URLSession) async -> (script: String, index: HostIndex)? {
        guard let apiData = await fetch("js/scripting/css-procedural-api.js", session: session),
              let api = String(data: apiData, encoding: .utf8), api.contains("self.ProceduralFiltererAPI") else { return nil }
        var sets: [String] = []
        for id in rulesetIDs where specific.contains(id) {
            guard let data = await fetch("rulesets/scripting/specific/\(id).json", session: session),
                  let filtered = proceduralOnly(data) else { return nil }
            if filtered.isEmpty { continue }
            sets.append(filtered)
        }
        return (cosmeticScript(api: api, dataSets: sets), cosmeticHosts(cosmeticIndex(sets)))
    }

    /// The sites the cosmetic script has filters for.
    static func cosmeticHosts(_ index: CosmeticIndex) -> HostIndex {
        var hosts = HostIndex(hosts: Set(index.hosts.keys.map { $0.lowercased() }))
        hosts.regexes = index.regexes.map { HostIndex.Pattern(needle: $0.needle, pattern: $0.pattern) }
        // The script looks `*` up too.
        if hosts.hosts.contains("*") { hosts.everywhere = true }
        return hosts
    }

    /// Drops ordinary selectors (already handled natively) and reindexes the compressed selector
    /// lists so the remaining procedural filters keep their exact per-host exceptions.
    static func proceduralOnly(_ data: Data) -> String? {
        guard var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let selectors = object["selectors"] as? [String],
              let lists = object["selectorLists"] as? [String] else { return nil }
        var remap: [Int: Int] = [:]
        var kept: [String] = []
        for (index, selector) in selectors.enumerated() where selector.hasPrefix("{") {
            remap[index] = kept.count
            kept.append(selector)
        }
        guard !kept.isEmpty else { return "" }
        let remapped = lists.map { list in
            list.split(separator: ",").compactMap { token -> String? in
                guard let ref = Int(token) else { return nil }
                let old = ref < 0 ? ~ref : ref
                guard let new = remap[old] else { return nil }
                return String(ref < 0 ? ~new : new)
            }.joined(separator: ",")
        }
        object["selectors"] = kept
        object["selectorLists"] = remapped
        guard let output = try? JSONSerialization.data(withJSONObject: object) else { return nil }
        return String(data: output, encoding: .utf8)
    }

    /// What the cosmetic script looks up, worked out once here instead of in every frame: the
    /// rulesets' hostname → selector-list indirection resolved and merged into one table.
    struct CosmeticIndex: Equatable {
        /// Procedural filters (uBO's JSON), each once.
        var selectors: [String] = []
        /// Hostname or entity (`example.*`) → selector indices; an exception is stored as `~index`.
        var hosts: [String: [Int]] = [:]
        /// Hostname substring, regex, selector indices.
        var regexes: [(needle: String, pattern: String, refs: [Int])] = []

        static func == (a: Self, b: Self) -> Bool {
            a.selectors == b.selectors && a.hosts == b.hosts
                && a.regexes.map { "\($0.needle)\t\($0.pattern)\t\($0.refs)" } == b.regexes.map { "\($0.needle)\t\($0.pattern)\t\($0.refs)" }
        }
    }

    /// Merges uBO Lite's per-ruleset data (as `proceduralOnly` leaves it).
    static func cosmeticIndex(_ dataSets: [String]) -> CosmeticIndex {
        var index = CosmeticIndex()
        var position: [String: Int] = [:]
        func number(_ value: Any?) -> Int? {
            if let n = value as? Int { return n }
            if let s = value as? String { return Int(s) }
            return nil
        }
        for text in dataSets {
            guard let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any],
                  let selectors = object["selectors"] as? [String],
                  let lists = object["selectorLists"] as? [String] else { continue }
            // One ruleset's list (by index) → signed indices into the merged selectors.
            func refs(_ listIndex: Int?) -> [Int] {
                guard let listIndex, lists.indices.contains(listIndex) else { return [] }
                return lists[listIndex].split(separator: ",").compactMap { token -> Int? in
                    guard let local = Int(token) else { return nil }
                    let exception = local < 0
                    let slot = exception ? ~local : local
                    guard selectors.indices.contains(slot) else { return nil }
                    let selector = selectors[slot]
                    let merged: Int
                    if let known = position[selector] {
                        merged = known
                    } else {
                        merged = index.selectors.count
                        position[selector] = merged
                        index.selectors.append(selector)
                    }
                    return exception ? ~merged : merged
                }
            }
            let hostnames = object["hostnames"] as? [String] ?? []
            let listRefs = object["selectorListRefs"] as? [Any] ?? []
            for (i, host) in hostnames.enumerated() where i < listRefs.count {
                guard !host.isEmpty, !host.contains("\n"), !host.contains("\t") else { continue }
                let found = refs(number(listRefs[i]))
                if !found.isEmpty { index.hosts[host, default: []].append(contentsOf: found) }
            }
            let regexes = object["regexes"] as? [Any] ?? []
            for i in stride(from: 0, to: regexes.count - 2, by: 3) {
                guard let needle = regexes[i] as? String, let pattern = regexes[i + 1] as? String else { continue }
                let found = refs(number(regexes[i + 2]))
                if !found.isEmpty { index.regexes.append((needle, pattern, found)) }
            }
        }
        return index
    }

    /// The isolated-world script that applies the procedural filters for the frame's host.
    ///
    /// It runs in every frame, and most frames have no such filters, so it is kept light: the
    /// table is one string searched for `\nhost\t`, the filters stay a JSON string until a host
    /// matches, and uBO's procedural engine is only evaluated then.
    static func cosmeticScript(api: String, dataSets: [String]) -> String {
        let index = cosmeticIndex(dataSets)
        func jsString(_ text: String) -> String {
            let data = try? JSONSerialization.data(withJSONObject: text, options: [.fragmentsAllowed, .withoutEscapingSlashes])
            return data.flatMap { String(data: $0, encoding: .utf8) } ?? "\"\""
        }
        func json(_ value: Any) -> String {
            let data = try? JSONSerialization.data(withJSONObject: value, options: [.withoutEscapingSlashes])
            return data.flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
        }
        func refs(_ list: [Int]) -> String { list.map(String.init).joined(separator: ",") }
        var table = "\n"
        for host in index.hosts.keys.sorted() {
            table += host + "\t" + refs(index.hosts[host]!) + "\n"
        }
        let regexes = index.regexes.flatMap { [$0.needle, $0.pattern, refs($0.refs)] }
        return """
        (() => {
        const table = \(jsString(table));
        const regexes = \(json(regexes));
        const hostname = location.hostname.toLowerCase();
        if (!hostname) return;
        const hostnames = [hostname];
        for (let pos = hostname.indexOf('.'); pos !== -1; pos = hostname.indexOf('.', pos + 1)) {
          hostnames.push(hostname.slice(pos + 1));
        }
        hostnames.push('*');
        const needles = hostnames.slice();
        for (const hn of hostnames) {
          let value = hn;
          for (;;) {
            const pos = value.lastIndexOf('.');
            if (pos === -1) break;
            value = value.slice(0, pos);
            needles.push(value + '.*');
          }
        }
        let refs = '';
        const add = (list) => { if (list) refs += (refs ? ',' : '') + list; };
        for (const needle of needles) {
          const key = '\\n' + needle + '\\t';
          const at = table.indexOf(key);
          if (at === -1) continue;
          const start = at + key.length;
          add(table.slice(start, table.indexOf('\\n', start)));
        }
        for (let i = 0; i < regexes.length; i += 3) {
          try {
            if (hostname.includes(regexes[i]) && new RegExp(regexes[i + 1]).test(hostname)) add(regexes[i + 2]);
          } catch (e) {}
        }
        if (!refs) return;
        const selectors = JSON.parse(\(jsString(json(index.selectors))));
        const selected = new Set();
        const exceptions = new Set();
        for (const token of refs.split(',')) {
          const ref = Number(token);
          const selector = selectors[ref < 0 ? ~ref : ref];
          if (selector === undefined) continue;
          (ref < 0 ? exceptions : selected).add(selector);
        }
        for (const selector of exceptions) selected.delete(selector);
        const filters = [];
        for (const encoded of selected) {
          try { filters.push(JSON.parse(encoded)); } catch (e) {}
        }
        if (!filters.length) return;
        if (!self.chrome) self.chrome = { dom: {}, runtime: { sendMessage: () => Promise.resolve() } };
        self.cssAPI = { insert(css) {
          try {
            const sheet = new CSSStyleSheet();
            sheet.replaceSync(css);
            document.adoptedStyleSheets.push(sheet);
          } catch (e) {
            const style = document.createElement('style');
            style.textContent = css;
            (document.head || document.documentElement).appendChild(style);
          }
        }};
        (() => {
        \(api)
        })();
        if (typeof self.ProceduralFiltererAPI !== 'function') return;
        const filterer = new self.ProceduralFiltererAPI();
        const declaratives = filters.filter(filter => filter.cssable);
        const procedurals = filters.filter(filter => !filter.cssable);
        if (declaratives.length) filterer.addDeclaratives(declaratives);
        if (procedurals.length) filterer.addProcedurals(procedurals);
        })();
        """
    }
}
