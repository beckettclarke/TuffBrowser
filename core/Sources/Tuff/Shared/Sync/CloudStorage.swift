import Foundation

/// One item as iCloud keeps it.
struct CloudItem: Sendable {
    let id: String
    let payload: String
    var ttl: Int?
    var modified: Date
    var tag: CloudTag

    var isExpired: Bool { ttl.map { modified.addingTimeInterval(Double($0)) < Date() } ?? false }
}

/// Which version of an item this device last saw. Saving over an item needs the current one.
struct CloudTag: @unchecked Sendable {
    let version: String
    /// What the database needs to save over that version (a `CKRecord`).
    var handle: AnyObject?
}

/// The little of a database `CloudStorage` needs: `CloudKitDatabase`, or a stand-in in tests.
/// Each collection is a zone of its own.
protocol CloudDatabase: Sendable {
    /// What changed in each zone since a token (everything for nil). A zone that doesn't exist is
    /// left out. `tagsOnly` leaves the payloads behind.
    func changes(in zones: [String: Data?], tagsOnly: Bool) async throws -> [String: CloudChanges]
    /// The items that exist among `ids`.
    func items(_ ids: [String], in zone: String) async throws -> [CloudItem]
    /// Saves and deletes all or nothing. Items are saved over the version in `tags`, or as new.
    func save(_ items: [SyncUpload], tags: [String: CloudTag], deleting: [String], in zone: String) async throws -> [CloudItem]
    func createZone(_ zone: String) async throws
    func deleteAllZones() async throws
}

struct CloudChanges: Sendable {
    var items: [CloudItem] = []
    var deleted: [String] = []
    var token: Data
}

enum CloudDatabaseError: Error {
    /// An item isn't the version it was to be saved over.
    case changed
    case noZone
}

/// The sync store in the user's own iCloud: the same collections and records as Mozilla's server,
/// so the same code merges them, but with no account to make, nothing fetched that hasn't changed
/// (one request asks about every collection) and pushes when another device writes.
///
/// iCloud hands out changes by token, not by time. The times this gives out stand for the tokens
/// (`Cursor`): asking for records newer than one looks its token up, or reads everything when it's
/// gone.
actor CloudStorage: SyncServer {
    struct Cursor: Codable, Equatable, Sendable {
        var time: Double
        var token: Data
    }

    /// Collections with a few records that are always wanted whole: kept in memory.
    static let small: Set<String> = ["meta", "clients", "tabs"]
    /// In a collection while a device uploads to it in several parts, so nobody merges half of it.
    static let uploading = "tuff-uploading"
    private static let uploadingFor: TimeInterval = 5 * 60
    /// CloudKit takes 400 items and 2 MB a request, and 1 MB an item, with its own overhead.
    static let limits = SyncStorage.Limits(maxPostRecords: 200, maxPostBytes: 1_200_000, maxTotalRecords: .max, maxRecordPayloadBytes: 700_000)

    private struct Small {
        var items: [String: CloudItem] = [:]
        var token: Data?
        var time = 0.0
    }

    private struct Fetched {
        /// The time it was read from (0: from the start).
        var from: Double
        var items: [CloudItem]
        var time: Double
    }

    private let database: any CloudDatabase
    private let device: String
    private let store: @Sendable ([String: [Cursor]]) -> Void
    private var cursors: [String: [Cursor]]
    private var smalls: [String: Small] = [:]
    private var fetched: [String: Result<Fetched, Error>] = [:]
    private var tags: [String: [String: CloudTag]] = [:]

    /// `cursors` are the ones `store` was last given.
    init(database: any CloudDatabase, device: String, cursors: [String: [Cursor]] = [:],
         store: @escaping @Sendable ([String: [Cursor]]) -> Void = { _ in }) {
        self.database = database
        self.device = device
        self.cursors = cursors
        self.store = store
    }

    func loadLimits() async {}

    // MARK: Reading

    func collections(since positions: [String: Double]) async throws -> [String: Double] {
        var bases: [String: Cursor?] = [:]
        for (name, time) in positions where !Self.small.contains(name) { bases[name] = .some(cursor(name, at: time)) }
        var zones = bases.mapValues { $0?.token }
        for name in Self.small { zones[name] = .some(smalls[name]?.token) }
        fetched = [:]
        let changes = try await database.changes(in: zones, tagsOnly: false)
        for name in Self.small { take(changes[name], small: name) }
        for (name, base) in bases {
            fetched[name] = Result { try take(changes[name], name, from: base) }
        }
        return [:]
    }

    func record(_ collection: String, _ id: String) async throws -> SyncRecord? {
        try await loadSmall(collection)
        guard let small = smalls[collection], let item = small.items[id], !item.isExpired else { return nil }
        return SyncRecord(id: id, modified: small.time, payload: item.payload)
    }

    func records(_ collection: String, newer: Double?, limit: Int?) async throws -> (records: [SyncRecord], modified: Double) {
        if Self.small.contains(collection) {
            try await loadSmall(collection)
            let small = smalls[collection] ?? Small()
            return (small.items.values.filter { !$0.isExpired }.map { SyncRecord(id: $0.id, modified: small.time, payload: $0.payload) }, small.time)
        }
        let base = cursor(collection, at: newer ?? 0)
        let result: Fetched
        if let ready = fetched[collection], (try? ready.get())?.from ?? base?.time ?? 0 == base?.time ?? 0 {
            result = try ready.get()
        } else {
            let changes = try await database.changes(in: [collection: base?.token], tagsOnly: false)
            result = try take(changes[collection], collection, from: base)
            fetched[collection] = .success(result)
        }
        let newest = result.items.sorted { $0.modified > $1.modified }.prefix(limit ?? .max)
        return (newest.map { SyncRecord(id: $0.id, modified: result.time, payload: $0.payload) }, result.time)
    }

    private func loadSmall(_ name: String) async throws {
        guard smalls[name] == nil else { return }
        take(try await database.changes(in: [name: nil], tagsOnly: false)[name], small: name)
    }

    private func take(_ changes: CloudChanges?, small name: String) {
        // No zone: nothing has been synced yet, or it was all deleted.
        guard let changes else { smalls[name] = Small(); return }
        var small = smalls[name] ?? Small()
        for item in changes.items { small.items[item.id] = item }
        for id in changes.deleted { small.items[id] = nil }
        small.token = changes.token
        if !changes.items.isEmpty || small.time == 0 { small.time = Self.tick(after: small.time) }
        smalls[name] = small
    }

    private func take(_ changes: CloudChanges?, _ name: String, from base: Cursor?) throws -> Fetched {
        guard let changes else {
            tags[name] = nil
            return Fetched(from: base?.time ?? 0, items: [], time: 0)
        }
        for item in changes.items { tags[name, default: [:]][item.id] = item.tag }
        for id in changes.deleted { tags[name]?[id] = nil }
        if let marker = changes.items.first(where: { $0.id == Self.uploading }), marker.payload != device,
           marker.modified.timeIntervalSinceNow > -Self.uploadingFor {
            throw SyncError.conflict
        }
        let items = changes.items.filter { $0.id != Self.uploading }
        if items.isEmpty, let base {
            remember(Cursor(time: base.time, token: changes.token), name)
            return Fetched(from: base.time, items: [], time: base.time)
        }
        let time = nextTime(name)
        remember(Cursor(time: time, token: changes.token), name)
        return Fetched(from: base?.time ?? 0, items: items, time: time)
    }

    // MARK: Cursors

    /// The latest place to read from that misses nothing after `time`; nil: from the start.
    private func cursor(_ name: String, at time: Double) -> Cursor? {
        guard time > 0 else { return nil }
        return cursors[name]?.last { $0.time <= time + 0.001 }
    }

    private func remember(_ cursor: Cursor, _ name: String) {
        var list = (cursors[name] ?? []).filter { abs($0.time - cursor.time) > 0.001 }
        list.append(cursor)
        list.sort { $0.time < $1.time }
        list = list.suffix(8)
        guard list != cursors[name] else { return }
        cursors[name] = list
        store(cursors)
    }

    private func nextTime(_ name: String) -> Double { Self.tick(after: cursors[name]?.last?.time ?? 0) }

    /// Now, to the hundredth of a second (as Mozilla's server tells time), but always later than `time`.
    private static func tick(after time: Double) -> Double {
        let now = (Date().timeIntervalSince1970 * 100).rounded()
        return max(now, (time * 100).rounded() + 1) / 100
    }

    // MARK: Writing

    @discardableResult
    func put(_ collection: String, _ record: SyncUpload, ifUnmodifiedSince: Double?) async throws -> Double {
        try await loadSmall(collection)
        // This device's own tabs are the one record nobody else writes to.
        let overwrite = collection == "tabs"
        for attempt in 0..<3 {
            let small = smalls[collection] ?? Small()
            let expired = small.items.values.filter { $0.isExpired && $0.id != record.id }.map(\.id)
            do {
                let known = small.items[record.id].map { [record.id: $0.tag] } ?? [:]
                let saved = try await database.save([record], tags: known, deleting: expired, in: collection)
                for item in saved { smalls[collection, default: Small()].items[item.id] = item }
                for id in expired { smalls[collection]?.items[id] = nil }
                return smalls[collection]?.time ?? 0
            } catch CloudDatabaseError.noZone where attempt < 2 {
                smalls[collection] = Small()
                try await database.createZone(collection)
            } catch CloudDatabaseError.changed {
                guard overwrite, attempt < 2 else { throw SyncError.conflict }
                let current = try await database.items([record.id], in: collection)
                smalls[collection, default: Small()].items[record.id] = current.first
            }
        }
        throw SyncError.conflict
    }

    func upload(_ collection: String, _ records: [SyncUpload], ifUnmodifiedSince since: Double?) async throws -> SyncStorage.UploadResult {
        guard !records.isEmpty else { return SyncStorage.UploadResult(modified: since ?? 0) }
        let (batches, tooBig) = SyncStorage.plan(records, limits: Self.limits)
        if !tooBig.isEmpty { NSLog("Tuff: \(tooBig.count) \(collection) record(s) too big to sync") }
        let chunks = batches.flatMap { $0 }
        var result = SyncStorage.UploadResult(modified: since ?? 0, failed: tooBig)
        guard !chunks.isEmpty else { return result }

        // In several parts, it's marked as unfinished until the last one is in.
        let marked = chunks.count > 1
        var mine: [String: String] = [:]
        do {
            for (index, chunk) in chunks.enumerated() {
                var items = chunk
                if marked, index == 0 { items.append(SyncUpload(id: Self.uploading, payload: device)) }
                let deleting = marked && index == chunks.count - 1 ? [Self.uploading] : []
                try await save(items, deleting: deleting, in: collection, since: since, mine: &mine)
            }
        } catch {
            if marked, mine[Self.uploading] != nil {
                _ = try? await database.save([], tags: [:], deleting: [Self.uploading], in: collection)
            }
            throw error
        }
        fetched[collection] = nil
        // Reading goes on from after these, unless something else came in between: then the next
        // sync reads these back along with it.
        let base = cursor(collection, at: since ?? 0)
        if let changes = try? await database.changes(in: [collection: base?.token], tagsOnly: true)[collection],
           Self.onlyMine(changes, mine) {
            result.modified = nextTime(collection)
            remember(Cursor(time: result.modified, token: changes.token), collection)
        }
        return result
    }

    private static func onlyMine(_ changes: CloudChanges, _ mine: [String: String]) -> Bool {
        changes.items.allSatisfy { mine[$0.id] == $0.tag.version }
    }

    /// Saves one part of an upload. An item this device hasn't read since it was started has no known
    /// version; if one of those turns out to exist, its version is taken only once it's certain
    /// that nothing changed since `since`, which is what the upload was merged with.
    private func save(_ items: [SyncUpload], deleting: [String], in zone: String, since: Double?, mine: inout [String: String]) async throws {
        for attempt in 0..<3 {
            let known = tags[zone] ?? [:]
            do {
                let saved = try await database.save(items, tags: known, deleting: deleting, in: zone)
                for item in saved {
                    tags[zone, default: [:]][item.id] = item.tag
                    mine[item.id] = item.tag.version
                }
                for id in deleting { tags[zone]?[id] = nil }
                return
            } catch CloudDatabaseError.noZone where attempt < 2 {
                tags[zone] = nil
                try await database.createZone(zone)
            } catch CloudDatabaseError.changed {
                let unknown = items.map(\.id).filter { known[$0] == nil }
                guard attempt < 2, !unknown.isEmpty else { throw SyncError.conflict }
                let current = try await database.items(unknown, in: zone)
                let changes = try await database.changes(in: [zone: cursor(zone, at: since ?? 0)?.token], tagsOnly: true)[zone]
                guard let changes, Self.onlyMine(changes, mine), !current.isEmpty else { throw SyncError.conflict }
                for item in current { tags[zone, default: [:]][item.id] = item.tag }
            }
        }
        throw SyncError.conflict
    }

    /// Takes this device's records out when it stops syncing. Best effort.
    func removeDevice() async {
        for zone in ["tabs", "clients"] { _ = try? await database.save([], tags: [:], deleting: [device], in: zone) }
    }

    /// Deletes everything Tuff keeps in the user's iCloud.
    func deleteEverything() async throws {
        try await database.deleteAllZones()
        cursors = [:]
        smalls = [:]
        fetched = [:]
        tags = [:]
        store(cursors)
    }
}
