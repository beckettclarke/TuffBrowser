import CryptoKit
import Foundation
import Observation

// MARK: - History

struct HistoryEntry: Codable {
    var url: URL
    var title: String
    var lastVisit: Date
    var visits: Int
    /// `nil` represents `[lastVisit]`, avoiding a heap-allocated `[Date]` buffer for single-visit pages.
    private var storedVisitDates: [Date]?
    var profileID: UUID?

    static let visitDateLimit = 100

    var visitDates: [Date] {
        get { storedVisitDates ?? [lastVisit] }
        set {
            if newValue.count == 1 && newValue[0] == lastVisit {
                storedVisitDates = nil
            } else {
                storedVisitDates = newValue
            }
        }
    }

    var visitDateCount: Int { storedVisitDates?.count ?? 1 }

    func forEachVisitDate(_ body: (Date) -> Void) {
        if let storedVisitDates {
            for date in storedVisitDates { body(date) }
        } else {
            body(lastVisit)
        }
    }

    mutating func appendVisitDate(_ date: Date) {
        if storedVisitDates == nil {
            storedVisitDates = [lastVisit, date]
        } else {
            storedVisitDates?.append(date)
        }
    }

    mutating func capVisitDates() {
        guard var dates = storedVisitDates else { return }
        if dates.count > Self.visitDateLimit {
            dates = Array(dates.sorted().suffix(Self.visitDateLimit))
        }
        if dates.count == 1 && dates[0] == lastVisit {
            storedVisitDates = nil
        } else {
            storedVisitDates = dates
        }
    }

    init(url: URL, title: String, lastVisit: Date, visits: Int, visitDates: [Date] = [], profileID: UUID? = nil) {
        self.url = url
        self.title = title
        self.lastVisit = lastVisit
        self.visits = visits
        self.profileID = profileID
        if visitDates.isEmpty || (visitDates.count == 1 && visitDates[0] == lastVisit) {
            storedVisitDates = nil
        } else {
            storedVisitDates = visitDates
        }
        capVisitDates()
    }

    private enum CodingKeys: String, CodingKey { case url, title, lastVisit, visits, visitDates, profileID }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        url = try values.decode(URL.self, forKey: .url)
        title = try values.decode(String.self, forKey: .title)
        lastVisit = try values.decode(Date.self, forKey: .lastVisit)
        visits = try values.decode(Int.self, forKey: .visits)
        let decodedDates = try values.decodeIfPresent([Date].self, forKey: .visitDates)
        if let decodedDates, !(decodedDates.count == 1 && decodedDates[0] == lastVisit) {
            storedVisitDates = decodedDates
        } else {
            storedVisitDates = nil
        }
        profileID = try values.decodeIfPresent(UUID.self, forKey: .profileID)
        capVisitDates()
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(url, forKey: .url)
        try container.encode(title, forKey: .title)
        try container.encode(lastVisit, forKey: .lastVisit)
        try container.encode(visits, forKey: .visits)
        try container.encode(visitDates, forKey: .visitDates)
        try container.encodeIfPresent(profileID, forKey: .profileID)
    }

    var storageKey: String { Self.storageKey(url: url, profileID: profileID) }

    static func storageKey(url: URL, profileID: UUID?) -> String {
        (profileID?.uuidString ?? "legacy") + "|" + url.absoluteString
    }
}

/// A small in-memory history index, persisted as JSON. Used for command bar suggestions and
/// the History page (tuff://history), and filled by imports from other browsers.
///
/// The file is read on a background queue at launch, so a long history (an import can bring
/// tens of thousands of pages) doesn't block the first page. Visits recorded before it is in
/// are merged with it; anything that needs the whole history first calls `ensureLoaded()`.
final class HistoryWriter {
    private let queue: DispatchQueue

    init(label: String = "tuff.history-save") {
        queue = DispatchQueue(label: label, qos: .utility)
    }

    func write(synchronously: Bool = false, _ body: @escaping () -> Void) {
        if synchronously { queue.sync(execute: body) } else { queue.async(execute: body) }
    }
}

final class HistoryStore {
    static let shared = HistoryStore()

    private var entries: [String: HistoryEntry] = [:] {
        didSet { lastSearch = nil }
    }

    /// A longer query can promote any match, even one outside the result limit. Keep
    /// them in dictionary order for ties and reuse only the time-independent path cost.
    private struct SearchMatches {
        let profileID: UUID
        let query: String
        var pages: [(entry: HistoryEntry, pathPenalty: Double)] = []
    }
    private var lastSearch: SearchMatches?

    private let file: URL
    /// New visits and titles: the whole file is rewritten (24 ms for 2,000 pages, 225 ms for
    /// 20,000), so at most once every 30 s however often pages change their titles, and a crash
    /// loses no more than that. Quitting saves at once.
    private let saver = Debouncer(delay: 30, maximumWait: 30)
    /// Deletions go to disk sooner, so deleted history doesn't linger in the file.
    private let deletionSaver = Debouncer(delay: 3)
    private let writer = HistoryWriter()
    private let limit: Int
    private var loaded = false
    private let backgroundLoadStarted: Bool
    private let loadGroup = DispatchGroup()
    private var backgroundLoaded: LoadedHistory?
    private var pendingLegacyProfileID: UUID?
    private var hostVisits = HostIndex()
    private var topSitesCache: [UUID: [HistoryEntry]] = [:]

    private struct LoadedHistory {
        var entries: [String: HistoryEntry]
        var hostVisits: HostIndex
    }

    /// Keep the display host intact. A keystroke only searches hosts in this profile starting
    /// with the same Character, so canonically equivalent spellings share a bucket.
    private struct HostIndex {
        private struct Bucket: Hashable {
            let profileID: UUID?
            let initial: Character
        }

        private var counts: [Bucket: [String: Int]] = [:]

        mutating func add(_ entry: HistoryEntry, visits: Int? = nil) {
            let host = entry.url.displayHost.lowercased()
            guard let initial = host.first else { return }
            let bucket = Bucket(profileID: entry.profileID, initial: initial)
            counts[bucket, default: [:]][host, default: 0] += visits ?? entry.visits
        }

        mutating func remove(_ entry: HistoryEntry, visits: Int? = nil) {
            let host = entry.url.displayHost.lowercased()
            guard let initial = host.first else { return }
            let bucket = Bucket(profileID: entry.profileID, initial: initial)
            let remaining = (counts[bucket]?[host] ?? 0) - (visits ?? entry.visits)
            counts[bucket]?[host] = remaining > 0 ? remaining : nil
            if counts[bucket]?.isEmpty == true { counts[bucket] = nil }
        }

        func completion(for prefix: String, profileID: UUID) -> String? {
            guard let initial = prefix.first,
                  let hosts = counts[Bucket(profileID: profileID, initial: initial)] else { return nil }
            // A percent-encoded host can start with a combining mark. As with the old
            // profile separator, it must start a new character after a delimiter.
            guard initial.isASCII || ".\(initial)".count == 2 else { return nil }
            var best: (host: String, visits: Int)?
            for (host, visits) in hosts {
                if let best, visits < best.visits || (visits == best.visits && host > best.host) { continue }
                if host.hasPrefix(prefix), host != prefix { best = (host, visits) }
            }
            return best?.host
        }
    }

    private func rebuildIndexes() {
        hostVisits = HostIndex()
        topSitesCache.removeAll()
        for key in entries.keys {
            entries[key]?.capVisitDates()
            if let entry = entries[key] { hostVisits.add(entry) }
        }
    }

    init(file: URL = Paths.appSupport.appendingPathComponent("history.json"), loadInBackground: Bool = true, limit: Int = 20000) {
        self.file = file
        self.limit = limit
        self.backgroundLoadStarted = loadInBackground
        guard loadInBackground else { return }
        loadGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let indexed = Self.loadIndexed(from: file)
            self.backgroundLoaded = indexed
            self.loadGroup.leave()
            DispatchQueue.main.async { self.absorbBackgroundLoad() }
        }
    }

    deinit {
        saver.cancel()
        deletionSaver.cancel()
    }

    /// Entry by entry: one that can't be read is left out, and a damaged file is set aside
    /// before the next save, so it never costs the rest of the history.
    private static func read(_ file: URL) -> [HistoryEntry] {
        let loaded = DataFile.loadList(HistoryEntry.self, from: file)
        if loaded.damaged { DataFile.reportDamage(.history, dropped: loaded.dropped) }
        return loaded.value ?? []
    }

    /// Decodes `history.json` and builds the entry and host-visit dictionaries off the main thread
    /// so `absorb` does an O(1) swap on launch instead of 20k URL parses and dictionary inserts on main.
    private static func loadIndexed(from file: URL) -> LoadedHistory {
        let list = read(file)
        var map: [String: HistoryEntry] = [:]
        map.reserveCapacity(list.count)
        var hosts = HostIndex()
        for old in list {
            let key = old.storageKey
            if var e = map[key] {
                e.visits += old.visits
                e.lastVisit = max(e.lastVisit, old.lastVisit)
                e.visitDates = Array(Set(e.visitDates + old.visitDates)).sorted()
                e.capVisitDates()
                if e.title.isEmpty, !old.title.isEmpty { e.title = old.title }
                map[key] = e
            } else {
                map[key] = old
            }
            hosts.add(old)
        }
        return LoadedHistory(entries: map, hostVisits: hosts)
    }

    /// Waits for the in-flight background read (or reads once if background loading was disabled)
    /// without reading/decoding `history.json` a second time.
    func ensureLoaded() {
        guard !loaded else { return }
        if backgroundLoadStarted {
            loadGroup.wait()
            absorbBackgroundLoad()
        } else {
            absorb(Self.loadIndexed(from: file))
        }
    }

    private func absorbBackgroundLoad() {
        guard !loaded, let disk = backgroundLoaded else { return }
        backgroundLoaded = nil
        absorb(disk)
    }

    /// Takes in the pre-indexed history read from disk, merging any early visits recorded in the meantime.
    private func absorb(_ disk: LoadedHistory) {
        guard !loaded else { return }
        loaded = true
        if entries.isEmpty {
            entries = disk.entries
            hostVisits = disk.hostVisits
        } else {
            let early = entries
            entries = disk.entries
            hostVisits = disk.hostVisits
            for (key, recent) in early {
                if var e = entries[key] {
                    e.visits += recent.visits
                    e.lastVisit = max(e.lastVisit, recent.lastVisit)
                    e.visitDates = Array(Set(e.visitDates + recent.visitDates)).sorted()
                    e.capVisitDates()
                    if !recent.title.isEmpty { e.title = recent.title }
                    entries[key] = e
                    hostVisits.add(e, visits: recent.visits)
                } else {
                    entries[key] = recent
                    hostVisits.add(recent)
                }
            }
        }
        topSitesCache.removeAll()
        adoptLegacyEntriesIfNeeded()
    }

    /// History saved before per-profile storage belongs to the original profile. Restoration
    /// only queues the migration; the background read adopts it after merging any early visits.
    func adoptLegacyEntries(profileID: UUID) {
        pendingLegacyProfileID = profileID
        adoptLegacyEntriesIfNeeded()
    }

    private func adoptLegacyEntriesIfNeeded() {
        guard loaded, let profileID = pendingLegacyProfileID else { return }
        pendingLegacyProfileID = nil
        let legacy = entries.values.filter { $0.profileID == nil }
        guard !legacy.isEmpty else { return }
        for var old in legacy {
            entries.removeValue(forKey: old.storageKey)
            old.profileID = profileID
            let key = old.storageKey
            if var existing = entries[key] {
                existing.visits += old.visits
                existing.lastVisit = max(existing.lastVisit, old.lastVisit)
                existing.visitDates = Array(Set(existing.visitDates + old.visitDates)).sorted()
                if existing.title.isEmpty { existing.title = old.title }
                entries[key] = existing
            } else {
                entries[key] = old
            }
        }
        rebuildIndexes()
        saveNow()
    }

    func record(url: URL, title: String, profileID: UUID?) {
        guard HistoryHost.isRecording else { return }
        guard let scheme = url.scheme, scheme == "http" || scheme == "https" else { return }
        let key = HistoryEntry.storageKey(url: url, profileID: profileID)
        let now = Date()
        if var e = entries[key] {
            e.visits += 1
            e.appendVisitDate(now)
            e.lastVisit = now
            e.capVisitDates()
            if !title.isEmpty { e.title = title }
            entries[key] = e
            hostVisits.add(e, visits: 1)
        } else {
            let entry = HistoryEntry(url: url, title: title, lastVisit: now, visits: 1, profileID: profileID)
            entries[key] = entry
            hostVisits.add(entry)
        }
        topSitesCache.removeAll()
        saver.schedule { [weak self] in self?.saveNow() }
        if let e = entries[key] { HistoryHost.visited(e) }
    }

    /// Gives a page already in history the title it settled on. Single-page apps change their
    /// title after their address, so the visit is recorded with the old one first.
    func updateTitle(url: URL, title: String, profileID: UUID?) {
        let key = HistoryEntry.storageKey(url: url, profileID: profileID)
        guard !title.isEmpty, var e = entries[key], e.title != title else { return }
        e.title = title
        entries[key] = e
        topSitesCache.removeAll()
        saver.schedule { [weak self] in self?.saveNow() }
    }

    /// Moves every history entry of a deleted profile into its replacement, merging duplicates.
    func moveAll(from oldProfileID: UUID, to newProfileID: UUID) {
        guard oldProfileID != newProfileID else { return }
        ensureLoaded()
        let moving = entries.values.filter { $0.profileID == oldProfileID }
        guard !moving.isEmpty else { return }
        for var old in moving {
            entries.removeValue(forKey: old.storageKey)
            hostVisits.remove(old)
            old.profileID = newProfileID
            let key = old.storageKey
            if var existing = entries[key] {
                hostVisits.remove(existing)
                existing.visits += old.visits
                if old.lastVisit > existing.lastVisit {
                    existing.lastVisit = old.lastVisit
                    if !old.title.isEmpty { existing.title = old.title }
                }
                existing.visitDates = Array(Set(existing.visitDates + old.visitDates)).sorted()
                existing.capVisitDates()
                if existing.title.isEmpty { existing.title = old.title }
                entries[key] = existing
                hostVisits.add(existing)
            } else {
                entries[key] = old
                hostVisits.add(old)
            }
        }
        topSitesCache.removeValue(forKey: oldProfileID)
        topSitesCache.removeValue(forKey: newProfileID)
        saveNow()
    }

    /// Adds history brought over from another browser. A page already here keeps the later
    /// visit and the higher count, so importing the same browser twice doesn't double anything.
    /// Returns how many pages were new.
    @discardableResult
    func merge(_ imported: [HistoryEntry], profileID: UUID) -> Int {
        ensureLoaded()
        var added = 0
        for var item in imported {
            guard let scheme = item.url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { continue }
            item.profileID = profileID
            let key = item.storageKey
            if var e = entries[key] {
                if item.lastVisit > e.lastVisit {
                    e.lastVisit = item.lastVisit
                    if !item.title.isEmpty { e.title = item.title }
                }
                e.visits = max(e.visits, item.visits)
                e.visitDates = Array(Set(e.visitDates + item.visitDates)).sorted()
                e.capVisitDates()
                if e.title.isEmpty { e.title = item.title }
                entries[key] = e
            } else {
                item.capVisitDates()
                entries[key] = item
                added += 1
            }
        }
        rebuildIndexes()
        saveNow()
        return added
    }

    /// What the History page is showing: a search, one site, a stretch of time, or all of them.
    struct Filter {
        var query = ""
        /// A site as `URL.displayHost` gives it (no "www.").
        var host: String?
        var start: Date?
        var end: Date?

        /// Whether a page is one to show, whenever it was visited.
        func matchesPage(_ e: HistoryEntry, words: [ByteNeedle]) -> Bool {
            if let host, !ByteNeedle.matchesDisplayHost(host, of: e.url) { return false }
            if words.isEmpty { return true }
            let rawURL = e.url.absoluteString
            return words.allSatisfy { $0.isInCaseInsensitive(e.title) || $0.isInCaseInsensitive(rawURL) }
        }

        func includes(_ visit: Date) -> Bool {
            if let start, visit < start { return false }
            if let end, visit > end { return false }
            return true
        }
    }

    /// One page of the History page's list: one row per visit, newest first, filtered. Every word
    /// of the query has to appear in the title or the address. Uses a bounded min-heap of
    /// `(date, key)` tuples so only the requested page of `HistoryEntry` values is materialized.
    func browse(_ filter: Filter, offset: Int, limit: Int, profileID: UUID) -> (items: [HistoryEntry], total: Int) {
        ensureLoaded()
        let words = filter.query.lowercased().split(whereSeparator: \.isWhitespace).map { ByteNeedle(String($0)) }
        let safeOffset = max(0, offset)
        let safeLimit = max(0, limit)
        let need = safeOffset + safeLimit

        var total = 0
        var heap: [(date: TimeInterval, key: String)] = []
        if need > 0 { heap.reserveCapacity(min(need + 1, 1024)) }

        @inline(__always)
        func siftUp(_ startIndex: Int) {
            var child = startIndex
            while child > 0 {
                let parent = (child - 1) >> 1
                if heap[child].date < heap[parent].date {
                    heap.swapAt(child, parent)
                    child = parent
                } else {
                    break
                }
            }
        }

        @inline(__always)
        func siftDown(_ startIndex: Int) {
            var parent = startIndex
            let count = heap.count
            while true {
                let left = (parent << 1) + 1
                guard left < count else { break }
                let right = left + 1
                var smallest = left
                if right < count && heap[right].date < heap[left].date { smallest = right }
                if heap[smallest].date < heap[parent].date {
                    heap.swapAt(parent, smallest)
                    parent = smallest
                } else {
                    break
                }
            }
        }

        let unboundedDate = filter.start == nil && filter.end == nil
        for (key, entry) in entries where entry.profileID == profileID {
            if let start = filter.start, entry.lastVisit < start { continue }
            // The words are the page's, whichever visit it is.
            guard filter.matchesPage(entry, words: words) else { continue }
            if unboundedDate {
                total += entry.visitDateCount
                guard need > 0 else { continue }
                if heap.count >= need && entry.lastVisit.timeIntervalSinceReferenceDate <= heap[0].date {
                    continue
                }
                entry.forEachVisitDate { date in
                    let t = date.timeIntervalSinceReferenceDate
                    if heap.count < need {
                        heap.append((t, key))
                        siftUp(heap.count - 1)
                    } else if t > heap[0].date {
                        heap[0] = (t, key)
                        siftDown(0)
                    }
                }
            } else {
                entry.forEachVisitDate { date in
                    guard filter.includes(date) else { return }
                    total += 1
                    guard need > 0 else { return }
                    let t = date.timeIntervalSinceReferenceDate
                    if heap.count < need {
                        heap.append((t, key))
                        siftUp(heap.count - 1)
                    } else if t > heap[0].date {
                        heap[0] = (t, key)
                        siftDown(0)
                    }
                }
            }
        }

        guard safeLimit > 0, safeOffset < heap.count else { return ([], total) }
        heap.sort { $0.date > $1.date }
        let slice = heap[safeOffset..<min(heap.count, need)]
        let items: [HistoryEntry] = slice.compactMap { row in
            guard var entry = entries[row.key] else { return nil }
            let d = Date(timeIntervalSinceReferenceDate: row.date)
            entry.lastVisit = d
            entry.visitDates = [d]
            return entry
        }
        return (items, total)
    }

    /// For the History page's sidebar: how many visits fall in each named stretch of time, and
    /// the sites visited most.
    func overview(ranges: [String: (start: Date, end: Date)], siteLimit: Int, profileID: UUID) -> (total: Int, counts: [String: Int], sites: [(host: String, pages: Int, visits: Int)]) {
        ensureLoaded()
        let scoped = entries.values.filter { $0.profileID == profileID }
        var counts = ranges.mapValues { _ in 0 }
        var sites: [String: (pages: Int, visits: Int)] = [:]
        for e in scoped {
            e.forEachVisitDate { date in
                for (name, range) in ranges where date >= range.start && date <= range.end {
                    counts[name, default: 0] += 1
                }
            }
            let host = e.url.displayHost.lowercased()
            let old = sites[host] ?? (0, 0)
            sites[host] = (old.pages + 1, old.visits + e.visits)
        }
        let top = sites.sorted { $0.value.visits != $1.value.visits ? $0.value.visits > $1.value.visits : $0.key < $1.key }
            .prefix(siteLimit)
            .map { (host: $0.key, pages: $0.value.pages, visits: $0.value.visits) }
        return (scoped.reduce(0) { $0 + $1.visitDateCount }, counts, Array(top))
    }

    /// Removes every page from one site (`URL.displayHost`). Returns how many went.
    @discardableResult
    func deleteHost(_ host: String, profileID: UUID) -> Int {
        ensureLoaded()
        let host = host.lowercased()
        let urls = entries.values.filter { $0.profileID == profileID && $0.url.displayHost.lowercased() == host }.map(\.url)
        delete(urls, profileID: profileID)
        return urls.count
    }

    /// Removes these pages, for the History page's delete buttons.
    func delete(_ urls: [URL], profileID: UUID) {
        ensureLoaded()
        let keys = urls.map { HistoryEntry.storageKey(url: $0, profileID: profileID) }.filter { entries[$0] != nil }
        guard !keys.isEmpty else { return }
        for key in keys {
            if let old = entries.removeValue(forKey: key) { hostVisits.remove(old) }
        }
        topSitesCache.removeValue(forKey: profileID)
        deletionSaver.schedule { [weak self] in self?.saveNow() }
        let gone = Set(keys)
        scrubRecoveryCopies { gone.contains($0.storageKey) ? nil : $0 }
        HistoryHost.removed(urls.map(\.absoluteString))
        Self.postRemoved(urls, profileID: profileID)
    }

    func deleteVisit(url: URL, at time: Double, profileID: UUID) {
        ensureLoaded()
        let key = HistoryEntry.storageKey(url: url, profileID: profileID)
        guard var entry = entries[key] else { return }
        let date = Date(timeIntervalSince1970: time / 1000)
        let oldCount = entry.visitDates.count
        entry.visitDates.removeAll { abs($0.timeIntervalSince(date)) < 0.001 }
        guard entry.visitDates.count != oldCount else { return }
        let oldVisits = entry.visits
        entry.visits = max(entry.visitDates.count, entry.visits - 1)
        if entry.visitDates.isEmpty {
            entries.removeValue(forKey: key)
            hostVisits.remove(entry, visits: oldVisits)
            HistoryHost.removed([url.absoluteString])
            Self.postRemoved([url], profileID: profileID)
        } else {
            entry.lastVisit = entry.visitDates.max() ?? entry.lastVisit
            entries[key] = entry
            let dropped = oldVisits - entry.visits
            if dropped > 0 { hostVisits.remove(entry, visits: dropped) }
            Self.postTrimmed([url], profileID: profileID)
        }
        topSitesCache.removeValue(forKey: profileID)
        deletionSaver.schedule { [weak self] in self?.saveNow() }
        scrubRecoveryCopies { copy in
            guard copy.storageKey == key else { return copy }
            var copy = copy
            copy.visitDates.removeAll { abs($0.timeIntervalSince(date)) < 0.001 }
            return copy.visitDates.isEmpty ? nil : copy
        }
    }

    /// The site to complete a partly typed address to, inline in the command bar: the most
    /// visited host (without "www.") that starts with what was typed. Only for something that
    /// could be the start of a host (no spaces or slashes).
    func hostCompletion(for typed: String, profileID: UUID) -> String? {
        ensureLoaded()
        let prefix = typed.lowercased()
        guard !prefix.isEmpty, !prefix.contains(" "), !prefix.contains("/"), !prefix.contains(":") else { return nil }
        return hostVisits.completion(for: prefix, profileID: profileID)
    }

    func search(_ query: String, limit: Int = 4, profileID: UUID) -> [HistoryEntry] {
        ensureLoaded()
        let q = query.lowercased().trimmed
        guard !q.isEmpty, limit > 0 else {
            lastSearch = nil
            return []
        }
        let now = Date()
        let needle = ByteNeedle(q)
        var best: [(Double, HistoryEntry)] = []
        best.reserveCapacity(limit + 1)
        var cutoff = -Double.infinity

        // ByteNeedle switches to Unicode lowercasing for non-ASCII queries, which can
        // introduce matches even when the new text starts with the old query.
        var matches = q.utf8.count <= 256 && q.utf8.allSatisfy { $0 < 128 }
            ? SearchMatches(profileID: profileID, query: q) : nil

        func consider(_ e: HistoryEntry, penalty: Double? = nil) {
            var score = 0.0
            let hostMatch = needle.matchDisplayHost(of: e.url)
            if hostMatch.isPrefix { score += 60 } else if hostMatch.isIn { score += 30 }
            if needle.isPrefixCaseInsensitive(of: e.title) { score += 25 } else if needle.isInCaseInsensitive(e.title) { score += 14 }
            if score == 0, needle.isInCaseInsensitive(e.url.absoluteString) { score += 8 }
            guard score > 0 else { return }
            let pathPenalty = penalty ?? min(12, Double(e.url.path.count) / 6)
            // Drop broad searches entirely. A partial list could miss the next winner.
            if matches?.pages.count == 4096 { matches = nil }
            matches?.pages.append((e, pathPenalty))

            score += min(20, Double(e.visits) * 2)
            let days = now.timeIntervalSince(e.lastVisit) / 86400
            score += max(0, 10 - days)
            score -= pathPenalty

            // Every result left in best scored at least as high as the last one removed.
            // A tie still matters because the earliest entry with that score drops out.
            if score < cutoff { return }
            best.append((score, e))
            if best.count > limit {
                var lowest = 0
                for index in 1..<best.count where best[index].0 < best[lowest].0 { lowest = index }
                cutoff = best.remove(at: lowest).0
            }
        }

        if matches != nil, let previous = lastSearch, previous.profileID == profileID,
           q.utf8.starts(with: previous.query.utf8) {
            for page in previous.pages { consider(page.entry, penalty: page.pathPenalty) }
        } else {
            for entry in entries.values where entry.profileID == profileID { consider(entry) }
        }
        lastSearch = matches
        return best.sorted { $0.0 > $1.0 }.map(\.1)
    }

    var count: Int {
        ensureLoaded()
        return entries.count
    }

    func count(profileID: UUID) -> Int {
        ensureLoaded()
        return entries.values.filter { $0.profileID == profileID }.count
    }

    /// Every page in a profile's history, for sync.
    func entries(profileID: UUID) -> [HistoryEntry] {
        ensureLoaded()
        return entries.values.filter { $0.profileID == profileID }
    }

    /// Posted when pages are deleted (one by one, or every visit of theirs in a stretch of
    /// time, or all of a profile's history), so sync can delete them on other devices too.
    /// `userInfo`: "urls", "profileID".
    static let pagesRemoved = Notification.Name("TuffHistoryPagesRemoved")
    /// Some of a page's visits were deleted but the page stays (`urls`, `profileID`), so Sync
    /// sends the server its remaining visits.
    static let visitsRemoved = Notification.Name("TuffHistoryVisitsRemoved")

    private static func postRemoved(_ urls: [URL], profileID: UUID) {
        NotificationCenter.default.post(name: pagesRemoved, object: nil, userInfo: ["urls": urls, "profileID": profileID])
    }

    private static func postTrimmed(_ urls: [URL], profileID: UUID) {
        NotificationCenter.default.post(name: visitsRemoved, object: nil, userInfo: ["urls": urls, "profileID": profileID])
    }

    func clear(profileID: UUID, synchronously: Bool = false) {
        ensureLoaded()
        let urls = entries.values.filter { $0.profileID == profileID }.map(\.url)
        entries = entries.filter { $0.value.profileID != profileID }
        rebuildIndexes()
        saveNow(synchronously: synchronously)
        scrubRecoveryCopies(synchronously: synchronously) { $0.profileID == profileID ? nil : $0 }
        // Other devices delete them too; otherwise the next sync brings them back.
        if !urls.isEmpty { Self.postRemoved(urls, profileID: profileID) }
        HistoryHost.removedAll()
    }

    func clear(synchronously: Bool = false) {
        // What sync knows of is on disk: read it, so other devices are told what went.
        ensureLoaded()
        var gone: [UUID: [URL]] = [:]
        for entry in entries.values {
            if let owner = entry.profileID { gone[owner, default: []].append(entry.url) }
        }
        entries.removeAll()
        rebuildIndexes()
        saveNow(synchronously: synchronously)
        scrubRecoveryCopies(synchronously: synchronously) { _ in nil }
        for (owner, urls) in gone { Self.postRemoved(urls, profileID: owner) }
        HistoryHost.removedAll()
    }

    /// The copies of a damaged history file that `DataFile` set aside hold pages too: what is
    /// deleted from history goes from them as well (`keep` returns the entry as it stays, or nil).
    /// A copy that can't be read can't be checked, so it goes whole.
    private func scrubRecoveryCopies(synchronously: Bool = false, keep: @escaping (HistoryEntry) -> HistoryEntry?) {
        let file = self.file
        writer.write(synchronously: synchronously) {
            for copy in DataFile.setAsideCopies(of: file) {
                let counter = DropCounter()
                let decoder = JSONDecoder()
                decoder.userInfo[DropCounter.key] = counter
                guard let data = try? Data(contentsOf: copy),
                      let list = try? decoder.decode(LossyList<HistoryEntry>.self, from: data) else {
                    try? FileManager.default.removeItem(at: copy)
                    continue
                }
                let kept = list.items.compactMap(keep)
                if kept.isEmpty {
                    try? FileManager.default.removeItem(at: copy)
                } else if counter.count > 0 || kept.count != list.items.count || kept.map(\.visitDates) != list.items.map(\.visitDates) {
                    // Entries this Tuff can't read could be ones just deleted: they don't stay either.
                    // Written whole and readable now; if that fails, the old copy mustn't stay.
                    if (try? JSONEncoder().encode(kept).write(to: copy, options: .atomic)) == nil {
                        try? FileManager.default.removeItem(at: copy)
                    }
                }
            }
        }
    }

    func saveNow(synchronously: Bool = false) {
        // Writing before the file was read would replace it with only this run's visits.
        ensureLoaded()
        saver.cancel()
        deletionSaver.cancel()
        if entries.count > limit {
            // Trim down to ~90% of the cap so we don't re-sort on every subsequent page visit,
            // updating `hostVisits` incrementally without rebuilding the whole index.
            let target = max(1, (limit * 9) / 10)
            let dropCount = entries.count - target
            let ranked = entries.map { (key: $0.key, lastVisit: $0.value.lastVisit) }
                .sorted { $0.lastVisit < $1.lastVisit }
            for item in ranked.prefix(dropCount) {
                if let removed = entries.removeValue(forKey: item.key) {
                    hostVisits.remove(removed)
                }
            }
            topSitesCache.removeAll()
        }
        let snapshot = Array(entries.values)
        let file = self.file
        let write = { [weak self] in
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            DataFile.write(data, to: file, item: .history, retry: { [weak self] in self?.saveNow() })
        }
        writer.write(synchronously: synchronously, write)
    }

    // MARK: WebExtension API shapes (chrome.history / chrome.topSites)

    /// Most-visited pages, for `chrome.topSites.get`. Keeps only the top `k` entries in a linear
    /// scan instead of sorting every page in history.
    func topSites(limit: Int = 20, profileID: UUID) -> [[String: Any]] {
        ensureLoaded()
        guard limit > 0 else { return [] }
        let wanted = max(limit, 20)
        let cached: [HistoryEntry]
        if let existing = topSitesCache[profileID], existing.count >= limit || existing.count == entries.count {
            cached = existing
        } else {
            var best: [HistoryEntry] = []
            best.reserveCapacity(wanted + 1)
            for entry in entries.values where entry.profileID == profileID {
                if best.count < wanted {
                    best.append(entry)
                } else {
                    var minIdx = 0
                    for idx in 1..<best.count where best[idx].visits < best[minIdx].visits { minIdx = idx }
                    if entry.visits > best[minIdx].visits { best[minIdx] = entry }
                }
            }
            best.sort { $0.visits > $1.visits }
            topSitesCache[profileID] = best
            cached = best
        }
        return cached.prefix(limit).map { ["url": $0.url.absoluteString, "title": $0.title] }
    }

    /// `chrome.history.search`: text match over url / title within a time range, newest first.
    func chromeSearch(text: String, startTime: Double?, endTime: Double?, maxResults: Int, profileID: UUID) -> [[String: Any]] {
        ensureLoaded()
        let q = ByteNeedle(text.lowercased().trimmed)
        let start = startTime.map { Date(timeIntervalSince1970: $0 / 1000) } ?? .distantPast
        let end = endTime.map { Date(timeIntervalSince1970: $0 / 1000) } ?? .distantFuture
        return entries.values
            .filter { e in
                guard e.profileID == profileID, e.lastVisit >= start, e.lastVisit <= end else { return false }
                return q.isInCaseInsensitive(e.url.absoluteString) || q.isInCaseInsensitive(e.title)
            }
            .sorted { $0.lastVisit > $1.lastVisit }
            .prefix(max(0, maxResults))
            .map(chromeItem)
    }

    /// `chrome.history.getVisits`: every visit still retained for this page, newest first.
    func chromeVisits(for url: URL, profileID: UUID) -> [[String: Any]] {
        ensureLoaded()
        guard let e = entries[HistoryEntry.storageKey(url: url, profileID: profileID)] else { return [] }
        return e.visitDates.sorted(by: >).map { date in
            [
                "id": e.url.absoluteString,
                "visitId": String(Int(date.timeIntervalSince1970 * 1000)),
                "visitTime": date.timeIntervalSince1970 * 1000,
                "referringVisitId": "0",
                "transition": "link",
            ]
        }
    }

    private func chromeItem(_ e: HistoryEntry) -> [String: Any] {
        [
            "id": e.url.absoluteString,
            "url": e.url.absoluteString,
            "title": e.title,
            "lastVisitTime": e.lastVisit.timeIntervalSince1970 * 1000,
            "visitCount": e.visits,
            "typedCount": 0,
        ]
    }

    func deleteUrl(_ url: URL, profileID: UUID) {
        ensureLoaded()
        if let old = entries.removeValue(forKey: HistoryEntry.storageKey(url: url, profileID: profileID)) {
            hostVisits.remove(old)
            topSitesCache.removeValue(forKey: profileID)
        }
        deletionSaver.schedule { [weak self] in self?.saveNow() }
        let key = HistoryEntry.storageKey(url: url, profileID: profileID)
        scrubRecoveryCopies { $0.storageKey == key ? nil : $0 }
        HistoryHost.removed([url.absoluteString])
        Self.postRemoved([url], profileID: profileID)
    }

    func deleteRange(startTime: Double, endTime: Double, profileID: UUID? = nil) {
        ensureLoaded()
        let start = Date(timeIntervalSince1970: startTime / 1000)
        let end = Date(timeIntervalSince1970: endTime / 1000)
        var removed: [String] = []
        var changed = false
        // Per profile, for Sync: pages gone entirely, and pages that lost some visits.
        var gone: [UUID: [URL]] = [:]
        var trimmed: [UUID: [URL]] = [:]
        for (key, var entry) in entries where profileID == nil || entry.profileID == profileID {
            let remaining = entry.visitDates.filter { $0 < start || $0 > end }
            let count = entry.visitDates.count - remaining.count
            guard count > 0 else { continue }
            changed = true
            let oldVisits = entry.visits
            if remaining.isEmpty {
                entries.removeValue(forKey: key)
                hostVisits.remove(entry, visits: oldVisits)
                removed.append(entry.url.absoluteString)
                if let owner = entry.profileID { gone[owner, default: []].append(entry.url) }
            } else {
                if let owner = entry.profileID { trimmed[owner, default: []].append(entry.url) }
                entry.visitDates = remaining
                entry.visits = max(remaining.count, entry.visits - count)
                entry.lastVisit = remaining.max() ?? entry.lastVisit
                entries[key] = entry
                let dropped = oldVisits - entry.visits
                if dropped > 0 { hostVisits.remove(entry, visits: dropped) }
            }
        }
        guard changed else { return }
        if let profileID { topSitesCache.removeValue(forKey: profileID) } else { topSitesCache.removeAll() }
        deletionSaver.schedule { [weak self] in self?.saveNow() }
        scrubRecoveryCopies { copy in
            guard profileID == nil || copy.profileID == profileID else { return copy }
            var copy = copy
            copy.visitDates.removeAll { $0 >= start && $0 <= end }
            return copy.visitDates.isEmpty ? nil : copy
        }
        if !removed.isEmpty {
            HistoryHost.removed(removed)
        }
        for (owner, urls) in gone { Self.postRemoved(urls, profileID: owner) }
        for (owner, urls) in trimmed { Self.postTrimmed(urls, profileID: owner) }
    }
}
