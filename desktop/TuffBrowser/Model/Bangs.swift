import AppKit
import Observation

/// A DuckDuckGo "!bang": a shortcut that sends a search straight to one site (`!yt cats`).
struct Bang: Codable, Equatable, Hashable {
    /// What follows the `!`, e.g. "yt".
    let trigger: String
    /// The site's name, e.g. "YouTube".
    let name: String
    /// Search URL with `{{{s}}}` where the query goes.
    let template: String
    /// The site's host, e.g. "www.youtube.com". A bang with no query opens it.
    let domain: String

    var homeURL: URL? { URL(string: "https://" + domain) }

    func url(for query: String) -> URL? {
        let q = query.trimmed
        guard !q.isEmpty else { return homeURL }
        // encodeURIComponent's set: the query can't break out of the path or the parameter.
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-_.!~*'()")
        let encoded = q.addingPercentEncoding(withAllowedCharacters: allowed) ?? q
        return URL(string: template.replacingOccurrences(of: "{{{s}}}", with: encoded)) ?? homeURL
    }
}

/// A bang found in what was typed, and the search it applies to.
struct BangMatch: Equatable {
    enum Position { case leading, trailing }
    let bang: Bang
    /// What was typed, without the bang.
    let query: String
    let position: Position

    var url: URL? { bang.url(for: query) }
}

/// Memory-mapped sorted TSV index (`trigger\tname\ttemplate\tdomain\n`) for DuckDuckGo bangs.
/// Binary-searches the read-only file mapping directly so ~13k bangs consume ~0 bytes of Swift
/// heap / `phys_footprint` instead of a multi-megabyte `[String: Bang]` dictionary.
struct BangIndex: Sendable {
    let data: Data
    let count: Int

    init?(file: URL) {
        guard let mapped = try? Data(contentsOf: file, options: .mappedIfSafe), !mapped.isEmpty else { return nil }
        let lines = mapped.withUnsafeBytes { raw -> Int in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            var total = 0
            for i in 0..<raw.count where ptr[i] == 0x0A { total += 1 }
            return total
        }
        guard lines > 0 else { return nil }
        self.data = mapped
        self.count = lines
    }

    init(data: Data, count: Int) {
        self.data = data
        self.count = count
    }

    static func build(from list: [Bang]) -> (data: Data, count: Int) {
        var dedup: [String: Bang] = [:]
        dedup.reserveCapacity(list.count)
        for bang in list {
            let key = sanitize(bang.trigger.lowercased())
            guard !key.isEmpty, dedup[key] == nil else { continue }
            dedup[key] = Bang(
                trigger: key,
                name: sanitize(bang.name),
                template: sanitize(bang.template),
                domain: sanitize(bang.domain)
            )
        }
        let sorted = dedup.values.sorted { $0.trigger.utf8.lexicographicallyPrecedes($1.trigger.utf8) }
        var out = Data()
        out.reserveCapacity(sorted.count * 96)
        for bang in sorted {
            out.append(contentsOf: bang.trigger.utf8)
            out.append(0x09)
            out.append(contentsOf: bang.name.utf8)
            out.append(0x09)
            out.append(contentsOf: bang.template.utf8)
            out.append(0x09)
            out.append(contentsOf: bang.domain.utf8)
            out.append(0x0A)
        }
        return (out, sorted.count)
    }

    func lookup(_ trigger: String) -> Bang? {
        let target = Array(trigger.utf8)
        guard !target.isEmpty, !data.isEmpty else { return nil }
        return data.withUnsafeBytes { raw -> Bang? in
            let bytes = raw.bindMemory(to: UInt8.self)
            guard let base = bytes.baseAddress else { return nil }
            let total = bytes.count
            var lo = 0
            var hi = total
            while lo < hi {
                let mid = lo + (hi - lo) / 2
                var lineStart = mid
                while lineStart > lo && base[lineStart - 1] != 0x0A {
                    lineStart -= 1
                }
                var tab = lineStart
                while tab < hi && base[tab] != 0x09 && base[tab] != 0x0A {
                    tab += 1
                }
                var lineEnd = tab
                while lineEnd < hi && base[lineEnd] != 0x0A {
                    lineEnd += 1
                }
                let cmp = compare(base + lineStart, count: tab - lineStart, to: target)
                if cmp == 0 {
                    return decodeLine(base + lineStart, count: lineEnd - lineStart)
                } else if cmp < 0 {
                    lo = lineEnd < hi ? lineEnd + 1 : hi
                } else {
                    if lineStart == lo { break }
                    hi = lineStart
                }
            }
            return nil
        }
    }

    private func compare(_ ptr: UnsafePointer<UInt8>, count: Int, to target: [UInt8]) -> Int {
        let common = min(count, target.count)
        for i in 0..<common {
            let a = ptr[i]
            let b = target[i]
            if a != b { return a < b ? -1 : 1 }
        }
        if count == target.count { return 0 }
        return count < target.count ? -1 : 1
    }

    private func decodeLine(_ ptr: UnsafePointer<UInt8>, count: Int) -> Bang? {
        let slice = UnsafeBufferPointer(start: ptr, count: count)
        var splits: [Int] = []
        splits.reserveCapacity(3)
        for i in 0..<count where slice[i] == 0x09 {
            splits.append(i)
            if splits.count == 3 { break }
        }
        guard splits.count == 3 else { return nil }
        func str(_ start: Int, _ end: Int) -> String {
            String(decoding: slice[start..<end], as: UTF8.self)
        }
        return Bang(
            trigger: str(0, splits[0]),
            name: str(splits[0] + 1, splits[1]),
            template: str(splits[1] + 1, splits[2]),
            domain: str(splits[2] + 1, count)
        )
    }

    private static func sanitize(_ s: String) -> String {
        guard s.utf8.contains(where: { $0 == 0x09 || $0 == 0x0A || $0 == 0x0D }) else { return s }
        return s.replacingOccurrences(of: "\t", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
    }
}

/// DuckDuckGo's list of bangs, kept on disk as a memory-mapped sorted index and refreshed weekly,
/// plus a handful built in so the common ones work on first launch and offline. Bangs resolve
/// locally: the search goes straight to the site, without a stop at DuckDuckGo.
@Observable
final class BangStore {
    static let shared = BangStore()

    private(set) var count = 0
    private(set) var updated: Date?
    private(set) var isUpdating = false
    private(set) var lastError: String?
    /// User-defined bangs layered on top of DuckDuckGo's list (take precedence over built-in/DDG).
    private(set) var customBangs: [Bang] = []

    @ObservationIgnored private let builtInLookup: [String: Bang]
    @ObservationIgnored private var index: BangIndex?
    @ObservationIgnored private var customLookup: [String: Bang] = [:]
    @ObservationIgnored private var loaded = false

    private static let sourceURL = URL(string: "https://duckduckgo.com/bang.js")!
    private static let maxAge: TimeInterval = 7 * 24 * 3600
    private var indexFile: URL { Paths.caches.appendingPathComponent("bangs.tsv") }
    private var legacyCacheFile: URL { Paths.caches.appendingPathComponent("bangs.json") }
    private var customFile: URL { Paths.appSupport.appendingPathComponent("custom-bangs.json") }

    private init() {
        builtInLookup = Dictionary(Self.builtIn.map { ($0.trigger, $0) }, uniquingKeysWith: { a, _ in a })
        if let data = try? Data(contentsOf: customFile),
           let saved = try? JSONDecoder().decode([Bang].self, from: data) {
            customBangs = saved
            rebuildCustomLookup()
        }
        count = builtInLookup.count
    }

    private func rebuildCustomLookup() {
        customLookup = Dictionary(customBangs.map { ($0.trigger.lowercased(), $0) }, uniquingKeysWith: { _, latest in latest })
    }

    private func saveCustom() {
        guard let data = try? JSONEncoder().encode(customBangs) else { return }
        try? data.write(to: customFile, options: .atomic)
    }

    /// Adds or updates a user-defined bang. Accepts either `%s` or `{{{s}}}` as the query placeholder.
    @discardableResult
    func saveCustomBang(trigger rawTrigger: String, name rawName: String, template rawTemplate: String, replacing oldTrigger: String? = nil) -> Bang? {
        let trigger = rawTrigger.trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "!")).lowercased()
            .filter { !$0.isWhitespace }
        guard !trigger.isEmpty else { return nil }
        let normalizedTemplate = rawTemplate.trimmed.replacingOccurrences(of: "%s", with: "{{{s}}}")
        guard !normalizedTemplate.isEmpty else { return nil }
        let probeURL = URL(string: normalizedTemplate.replacingOccurrences(of: "{{{s}}}", with: "test"))
        guard let probeURL, ["http", "https"].contains(probeURL.scheme?.lowercased() ?? ""),
              let domain = probeURL.host(percentEncoded: false), !domain.isEmpty else { return nil }
        let name = rawName.trimmed.isEmpty ? domain : rawName.trimmed
        let bang = Bang(trigger: trigger, name: name, template: normalizedTemplate, domain: domain)
        if let old = oldTrigger?.lowercased(), old != trigger {
            customBangs.removeAll { $0.trigger.lowercased() == old }
        }
        if let idx = customBangs.firstIndex(where: { $0.trigger.lowercased() == trigger }) {
            customBangs[idx] = bang
        } else {
            customBangs.append(bang)
            customBangs.sort { $0.trigger < $1.trigger }
        }
        rebuildCustomLookup()
        saveCustom()
        return bang
    }

    func removeCustomBang(trigger: String) {
        let key = trigger.lowercased()
        customBangs.removeAll { $0.trigger.lowercased() == key }
        rebuildCustomLookup()
        saveCustom()
    }

    /// Maps the cached index (off the main thread) and refreshes it when it is a week old.
    /// Cheap to call again: only the first call does anything.
    func prepare() {
        guard !loaded else { return }
        loaded = true
        let indexFile = self.indexFile
        let legacyFile = self.legacyCacheFile
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var mapped = BangIndex(file: indexFile)
            var date = (try? indexFile.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if mapped == nil, let legacyData = try? Data(contentsOf: legacyFile), let parsed = Self.parse(legacyData) {
                date = (try? legacyFile.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                mapped = Self.writeAndMapIndex(from: parsed, to: indexFile)
                if mapped != nil { try? FileManager.default.removeItem(at: legacyFile) }
            }
            DispatchQueue.main.async {
                guard let self else { return }
                if let mapped { self.install(mapped, date: date) }
                if mapped == nil || date.map({ Date().timeIntervalSince($0) > Self.maxAge }) ?? true {
                    self.update()
                }
            }
        }
    }

    /// Downloads the list from DuckDuckGo now.
    func update() {
        guard !isUpdating else { return }
        isUpdating = true
        lastError = nil
        var request = URLRequest(url: Self.sourceURL)
        request.timeoutInterval = 30
        let indexFile = self.indexFile
        let legacyFile = self.legacyCacheFile
        URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            let ok = (response as? HTTPURLResponse).map { (200..<300).contains($0.statusCode) } ?? false
            let parsed = ok ? data.flatMap(Self.parse) : nil
            let mapped = parsed.flatMap { Self.writeAndMapIndex(from: $0, to: indexFile) }
            if mapped != nil { try? FileManager.default.removeItem(at: legacyFile) }
            DispatchQueue.main.async {
                guard let self else { return }
                self.isUpdating = false
                if let mapped {
                    self.install(mapped, date: Date())
                } else {
                    self.lastError = error?.localizedDescription ?? "DuckDuckGo’s list couldn’t be read."
                }
            }
        }.resume()
    }

    private static func writeAndMapIndex(from list: [Bang], to file: URL) -> BangIndex? {
        let built = BangIndex.build(from: list + builtIn)
        guard built.count > 0 else { return nil }
        if (try? built.data.write(to: file, options: .atomic)) != nil, let mapped = BangIndex(file: file) {
            return mapped
        }
        return BangIndex(data: built.data, count: built.count)
    }

    private func install(_ index: BangIndex, date: Date?) {
        self.index = index
        count = index.count
        updated = date
    }

    /// DuckDuckGo's format: `[{"t": trigger, "s": name, "u": template, "d": domain, …}, …]`.
    private static func parse(_ data: Data) -> [Bang]? {
        struct Raw: Decodable { let t: String; let s: String; let u: String; let d: String }
        guard let raw = try? JSONDecoder().decode([Raw].self, from: data), raw.count > 100 else { return nil }
        return raw.map { Bang(trigger: $0.t.lowercased(), name: $0.s, template: $0.u, domain: $0.d) }
    }

    func bang(for trigger: String) -> Bang? {
        let key = trigger.lowercased()
        if let custom = customLookup[key] { return custom }
        prepare()
        return index?.lookup(key) ?? builtInLookup[key]
    }

    /// The bang token at the start (`!yt cats`) or end (`cats !yt`) of what was typed.
    func match(_ input: String) -> BangMatch? {
        let tokens = input.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !tokens.isEmpty else { return nil }
        if let bang = bang(fromToken: tokens[0]) {
            return BangMatch(bang: bang, query: tokens.dropFirst().joined(separator: " "), position: .leading)
        }
        if tokens.count > 1, let bang = bang(fromToken: tokens[tokens.count - 1]) {
            return BangMatch(bang: bang, query: tokens.dropLast().joined(separator: " "), position: .trailing)
        }
        return nil
    }

    /// A leading bang finished with a space (`"!yt "`), ready to become a chip, and the rest.
    func leadingToken(_ input: String) -> (bang: Bang, rest: String)? {
        guard input.hasPrefix("!"),
              let space = input.firstIndex(where: \.isWhitespace),
              let bang = bang(fromToken: String(input[..<space])) else { return nil }
        let rest = input[space...].drop(while: \.isWhitespace)
        return (bang, String(rest))
    }

    private func bang(fromToken token: String) -> Bang? {
        guard token.count > 1, token.hasPrefix("!") else { return nil }
        return bang(for: String(token.dropFirst()))
    }

    /// The URL a typed search goes to, when it carries a bang and the Bangs mod is on.
    static func resolve(_ input: String) -> URL? {
        guard AppSettings.shared.mods.bangs else { return nil }
        return shared.match(input)?.url
    }

    // MARK: Built in

    static let builtIn: [Bang] = [
        Bang(trigger: "g", name: "Google", template: "https://www.google.com/search?q={{{s}}}", domain: "www.google.com"),
        Bang(trigger: "gi", name: "Google Images", template: "https://www.google.com/search?tbm=isch&q={{{s}}}", domain: "www.google.com"),
        Bang(trigger: "gm", name: "Google Maps", template: "https://www.google.com/maps/search/{{{s}}}", domain: "www.google.com"),
        Bang(trigger: "maps", name: "Google Maps", template: "https://www.google.com/maps/search/{{{s}}}", domain: "www.google.com"),
        Bang(trigger: "ddg", name: "DuckDuckGo", template: "https://duckduckgo.com/?q={{{s}}}", domain: "duckduckgo.com"),
        Bang(trigger: "yt", name: "YouTube", template: "https://www.youtube.com/results?search_query={{{s}}}", domain: "www.youtube.com"),
        Bang(trigger: "w", name: "Wikipedia", template: "https://en.wikipedia.org/wiki/Special:Search?search={{{s}}}", domain: "en.wikipedia.org"),
        Bang(trigger: "gh", name: "GitHub", template: "https://github.com/search?q={{{s}}}", domain: "github.com"),
        Bang(trigger: "a", name: "Amazon", template: "https://www.amazon.com/s?k={{{s}}}", domain: "www.amazon.com"),
        Bang(trigger: "r", name: "Reddit", template: "https://www.reddit.com/search?q={{{s}}}", domain: "www.reddit.com"),
        Bang(trigger: "x", name: "X", template: "https://x.com/search?q={{{s}}}", domain: "x.com"),
        Bang(trigger: "so", name: "Stack Overflow", template: "https://stackoverflow.com/search?q={{{s}}}", domain: "stackoverflow.com"),
        Bang(trigger: "mdn", name: "MDN", template: "https://developer.mozilla.org/search?q={{{s}}}", domain: "developer.mozilla.org"),
        Bang(trigger: "npm", name: "npm", template: "https://www.npmjs.com/search?q={{{s}}}", domain: "www.npmjs.com"),
        Bang(trigger: "imdb", name: "IMDb", template: "https://www.imdb.com/find?q={{{s}}}", domain: "www.imdb.com"),
        Bang(trigger: "spotify", name: "Spotify", template: "https://open.spotify.com/search/{{{s}}}", domain: "open.spotify.com"),
        Bang(trigger: "wa", name: "Wolfram Alpha", template: "https://www.wolframalpha.com/input/?i={{{s}}}", domain: "www.wolframalpha.com"),
        Bang(trigger: "t", name: "Thesaurus.com", template: "https://www.thesaurus.com/browse/{{{s}}}", domain: "www.thesaurus.com"),
        Bang(trigger: "d", name: "Dictionary.com", template: "https://www.dictionary.com/browse/{{{s}}}", domain: "www.dictionary.com"),
        Bang(trigger: "kagi", name: "Kagi", template: "https://kagi.com/search?q={{{s}}}", domain: "kagi.com"),
        Bang(trigger: "pplx", name: "Perplexity", template: "https://www.perplexity.ai/search?q={{{s}}}", domain: "www.perplexity.ai"),
        Bang(trigger: "hn", name: "Hacker News", template: "https://hn.algolia.com/?q={{{s}}}", domain: "news.ycombinator.com"),
    ]
}
