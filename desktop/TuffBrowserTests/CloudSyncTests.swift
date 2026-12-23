import XCTest
@testable import Tuff

/// `CloudStorage` against a stand-in for CloudKit, and the two stores working side by side.
final class CloudSyncTests: XCTestCase {
    // MARK: A stand-in for the user's private database

    private actor FakeCloud: CloudDatabase {
        struct Entry { var item: CloudItem?; var change: Int }
        private(set) var zones: [String: [String: Entry]] = [:]
        private var clock = 0
        private(set) var requests = 0
        /// Runs once, just before the next save: another device getting in first.
        private var beforeSave: (@Sendable (FakeCloud) async -> Void)?

        func interrupt(_ work: @escaping @Sendable (FakeCloud) async -> Void) { beforeSave = work }

        func changes(in wanted: [String: Data?], tagsOnly: Bool) async throws -> [String: CloudChanges] {
            requests += 1
            var result: [String: CloudChanges] = [:]
            for (name, token) in wanted {
                guard let zone = zones[name] else { continue }
                let since = token.flatMap { Int(String(decoding: $0, as: UTF8.self)) } ?? 0
                let changed = zone.filter { $0.value.change > since }
                result[name] = CloudChanges(
                    items: changed.values.compactMap(\.item),
                    deleted: changed.filter { $0.value.item == nil }.map(\.key), token: Data(String(clock).utf8)
                )
            }
            return result
        }

        func items(_ ids: [String], in zone: String) async throws -> [CloudItem] {
            requests += 1
            return ids.compactMap { zones[zone]?[$0]?.item }
        }

        func save(_ items: [SyncUpload], tags: [String: CloudTag], deleting: [String], in zone: String) async throws -> [CloudItem] {
            requests += 1
            if let work = beforeSave {
                beforeSave = nil
                await work(self)
            }
            guard zones[zone] != nil else { throw CloudDatabaseError.noZone }
            for item in items where zones[zone]?[item.id]?.item?.tag.version != tags[item.id]?.version { throw CloudDatabaseError.changed }
            var saved: [CloudItem] = []
            for item in items {
                clock += 1
                let new = CloudItem(id: item.id, payload: item.payload, ttl: item.ttl, modified: Date(), tag: CloudTag(version: "v\(clock)"))
                zones[zone]?[item.id] = Entry(item: new, change: clock)
                saved.append(new)
            }
            for id in deleting where zones[zone]?[id] != nil {
                clock += 1
                zones[zone]?[id] = Entry(item: nil, change: clock)
            }
            return saved
        }

        func createZone(_ zone: String) async throws { zones[zone] = zones[zone] ?? [:] }
        func deleteAllZones() async throws { zones = [:] }
        func live(_ zone: String) -> Set<String> { Set((zones[zone] ?? [:]).filter { $0.value.item != nil }.keys) }
    }

    private func assertConflict(_ work: () async throws -> Void, line: UInt = #line) async {
        do {
            try await work()
            XCTFail("expected a conflict", line: line)
        } catch SyncError.conflict {
        } catch { XCTFail("\(error)", line: line) }
    }

    private func up(_ id: String, _ payload: String = "x") -> SyncUpload { SyncUpload(id: id, payload: payload) }

    // MARK: Reading and writing

    func testChangesReachTheOtherDeviceOnceAndNotTheirMaker() async throws {
        let cloud = FakeCloud()
        let a = CloudStorage(database: cloud, device: "a"), b = CloudStorage(database: cloud, device: "b")
        _ = try await a.collections(since: ["bookmarks": 0])
        let empty = try await a.records("bookmarks", newer: 0)
        XCTAssertTrue(empty.records.isEmpty)
        let sent = try await a.upload("bookmarks", [up("1"), up("2")], ifUnmodifiedSince: nil)
        XCTAssertGreaterThan(sent.modified, 0)

        let echo = try await a.records("bookmarks", newer: sent.modified)
        XCTAssertTrue(echo.records.isEmpty, "what it sent doesn't come back")
        let first = try await b.records("bookmarks", newer: 0)
        XCTAssertEqual(Set(first.records.map(\.id)), ["1", "2"])
        let again = try await b.records("bookmarks", newer: first.modified)
        XCTAssertTrue(again.records.isEmpty)
        XCTAssertEqual(again.modified, first.modified)

        _ = try await b.upload("bookmarks", [up("1", "new")], ifUnmodifiedSince: first.modified)
        _ = try await a.collections(since: ["bookmarks": sent.modified])
        let back = try await a.records("bookmarks", newer: sent.modified)
        XCTAssertEqual(back.records.map(\.payload), ["new"])
        // An engine that failed before keeping its place is given the same again.
        let retried = try await a.records("bookmarks", newer: sent.modified)
        XCTAssertEqual(retried.records.map(\.payload), ["new"])
    }

    /// Nothing changed: one request answers for every collection.
    func testAQuietSyncIsOneRequest() async throws {
        let cloud = FakeCloud()
        let a = CloudStorage(database: cloud, device: "a")
        var positions: [String: Double] = [:]
        for name in ["bookmarks", "history", "spaces"] {
            positions[name] = try await a.upload(name, [up("1")], ifUnmodifiedSince: nil).modified
        }
        let before = await cloud.requests
        _ = try await a.collections(since: positions)
        for (name, time) in positions {
            let records = try await a.records(name, newer: time).records
            XCTAssertTrue(records.isEmpty)
        }
        _ = try await a.record("meta", "global")
        _ = try await a.records("clients", newer: nil)
        let after = await cloud.requests
        XCTAssertEqual(after - before, 1)
    }

    func testAPlaceIsKeptAcrossLaunchesAndMissesNothingWhenLost() async throws {
        let cloud = FakeCloud()
        final class Box: @unchecked Sendable { var cursors: [String: [CloudStorage.Cursor]] = [:] }
        let box = Box()
        let a = CloudStorage(database: cloud, device: "a") { box.cursors = $0 }
        let place = try await a.upload("history", [up("1")], ifUnmodifiedSince: nil).modified
        let relaunched = CloudStorage(database: cloud, device: "a", cursors: box.cursors)
        let kept = try await relaunched.records("history", newer: place).records
        XCTAssertTrue(kept.isEmpty)
        let lost = try await CloudStorage(database: cloud, device: "a").records("history", newer: place).records
        XCTAssertEqual(lost.map(\.id), ["1"])
    }

    // MARK: Conflicts

    func testAnUploadOverSomethingUnseenIsAConflict() async throws {
        let cloud = FakeCloud()
        let a = CloudStorage(database: cloud, device: "a"), b = CloudStorage(database: cloud, device: "b")
        let start = try await a.upload("bookmarks", [up("1")], ifUnmodifiedSince: nil).modified
        let seen = try await b.records("bookmarks", newer: 0).modified
        _ = try await b.upload("bookmarks", [up("1", "b")], ifUnmodifiedSince: seen)
        await assertConflict { _ = try await a.upload("bookmarks", [up("1", "a")], ifUnmodifiedSince: start) }

        // The same after a relaunch, when it no longer knows which version it had.
        let relaunched = CloudStorage(database: cloud, device: "a")
        await assertConflict { _ = try await relaunched.upload("bookmarks", [up("1", "a")], ifUnmodifiedSince: start) }
        let payload = try await b.records("bookmarks", newer: 0).records.map(\.payload)
        XCTAssertEqual(payload, ["b"])
    }

    func testAfterARelaunchAnUploadOverWhatItKnowsWorks() async throws {
        let cloud = FakeCloud()
        final class Box: @unchecked Sendable { var cursors: [String: [CloudStorage.Cursor]] = [:] }
        let box = Box()
        let place = try await CloudStorage(database: cloud, device: "a") { box.cursors = $0 }
            .upload("spaces", [up("1"), up("2")], ifUnmodifiedSince: nil).modified
        let relaunched = CloudStorage(database: cloud, device: "a", cursors: box.cursors)
        let result = try await relaunched.upload("spaces", [up("1", "later"), up("3")], ifUnmodifiedSince: place)
        XCTAssertGreaterThan(result.modified, place)
        let live = await cloud.live("spaces")
        XCTAssertEqual(live, ["1", "2", "3"])
    }

    /// Something else that arrived during an upload is still to be read afterwards.
    func testAChangeDuringAnUploadIsNotSkipped() async throws {
        let cloud = FakeCloud()
        let a = CloudStorage(database: cloud, device: "a")
        let place = try await a.upload("bookmarks", [up("1")], ifUnmodifiedSince: nil).modified
        await cloud.interrupt { cloud in _ = try? await cloud.save([SyncUpload(id: "other", payload: "x")], tags: [:], deleting: [], in: "bookmarks") }
        let result = try await a.upload("bookmarks", [up("2")], ifUnmodifiedSince: place)
        let next = try await a.records("bookmarks", newer: result.modified).records
        XCTAssertTrue(next.contains { $0.id == "other" })
    }

    func testABigUploadIsHiddenUntilItsAllThere() async throws {
        let cloud = FakeCloud()
        let a = CloudStorage(database: cloud, device: "a"), b = CloudStorage(database: cloud, device: "b")
        let many = (0..<450).map { up("r\($0)") }
        _ = try await a.upload("bookmarks", many, ifUnmodifiedSince: nil)
        let records = try await b.records("bookmarks", newer: 0)
        XCTAssertEqual(records.records.count, 450)

        // Another device's unfinished one makes this one wait, without losing its place.
        _ = try await cloud.save([SyncUpload(id: CloudStorage.uploading, payload: "a"), up("half")], tags: [:], deleting: [], in: "bookmarks")
        _ = try await b.collections(since: ["bookmarks": records.modified])
        await assertConflict { _ = try await b.records("bookmarks", newer: records.modified) }
        _ = try await cloud.save([up("rest")], tags: [:], deleting: [CloudStorage.uploading], in: "bookmarks")
        _ = try await b.collections(since: ["bookmarks": records.modified])
        let whole = try await b.records("bookmarks", newer: records.modified).records
        XCTAssertEqual(Set(whole.map(\.id)), ["half", "rest"])
    }

    func testTwoDevicesSettingUpAtOnceDontOverwriteEachOther() async throws {
        let cloud = FakeCloud()
        let a = CloudStorage(database: cloud, device: "a"), b = CloudStorage(database: cloud, device: "b")
        let none = try await a.record("meta", "global")
        XCTAssertNil(none)
        _ = try await b.record("meta", "global")
        try await a.put("meta", up("global", "a"))
        await assertConflict { try await b.put("meta", up("global", "b")) }
        _ = try await b.collections(since: [:])
        let meta = try await b.record("meta", "global")
        XCTAssertEqual(meta?.payload, "a")
    }

    func testDevicesThatStoppedSyncingFadeAway() async throws {
        let cloud = FakeCloud()
        let a = CloudStorage(database: cloud, device: "a"), b = CloudStorage(database: cloud, device: "b")
        try await a.put("clients", SyncUpload(id: "a", payload: "x", ttl: -1))
        let shown = try await b.records("clients", newer: nil).records
        XCTAssertTrue(shown.isEmpty)
        try await b.put("clients", SyncUpload(id: "b", payload: "x", ttl: 1000))
        let live = await cloud.live("clients")
        XCTAssertEqual(live, ["b"])
    }

    // MARK: Both stores at once

    private let profile = UUID(uuidString: "AAAAAAAA-0000-0000-0000-000000000001")!

    /// A tab pinned on one Mac gets one ID in both stores, and stays one tab on the other Mac
    /// whichever store brings it first.
    func testASidebarSyncedBothWaysIsNotDoubled() {
        typealias Record = SidebarSync.Record
        struct Side { var memory = SidebarSync.Memory(); var base: [String: Record] = [:] }
        struct Mac { var sidebar: SidebarSnapshot; var zen = Side(); var icloud = Side() }
        var zen: [String: Record] = [:], icloud: [String: Record] = [:]

        func sync(_ sidebar: inout SidebarSnapshot, _ side: inout Side, _ server: inout [String: Record], known: SidebarSync.Memory, exact: Bool) -> Int {
            let options = SidebarSync.Options(syncProfile: profile, includeTabs: false, exact: exact, known: known.ids)
            var incoming: [String: Record?] = [:]
            for (id, r) in server where SidebarSync.digest(r) != SidebarSync.digest(side.base[id]) { incoming[id] = .some(r) }
            for id in side.base.keys where server[id] == nil { incoming[id] = .some(nil) }
            if side.base.isEmpty { SidebarSync.match(sidebar, remote: server, memory: &side.memory, options: options) }
            let local = SidebarSync.project(sidebar, remote: server, memory: &side.memory, options: options)
            let merge = SidebarSync.merge(base: side.base, incoming: incoming, local: local, lastLocal: side.base.isEmpty ? [:] : side.memory.local, includeTabs: false)
            if !merge.remoteChanged.isEmpty,
               let plan = SidebarSync.plan(merge.merged, current: sidebar, memory: &side.memory, changed: merge.remoteChanged, options: options) { sidebar = plan }
            server = merge.merged
            side.base = merge.merged
            SidebarSync.remember(sidebar, in: &side.memory)
            side.memory.local = SidebarSync.project(sidebar, remote: merge.merged, memory: &side.memory, options: options).compactMapValues { SidebarSync.digest($0) }
            return merge.uploads.count
        }
        func syncZen(_ mac: inout Mac) -> Int { sync(&mac.sidebar, &mac.zen, &zen, known: mac.icloud.memory, exact: false) }
        func syncCloud(_ mac: inout Mac) -> Int { sync(&mac.sidebar, &mac.icloud, &icloud, known: mac.zen.memory, exact: true) }
        func home() -> SidebarSnapshot {
            SidebarSnapshot(profiles: [.init(id: profile, name: "Personal", icon: "person.fill", favorites: [])],
                            spaces: [.init(id: UUID(), name: "Home", icon: "hare.fill", colorHex: "#123456", profile: profile, pinned: [], tabs: [])])
        }
        func pinned(_ mac: Mac) -> [String] { mac.sidebar.spaces.flatMap { $0.pinned.compactMap { if case .tab(let t) = $0 { t.url } else { nil } } } }

        var one = Mac(sidebar: home()), two = Mac(sidebar: home())
        for _ in 0..<2 { _ = syncZen(&one); _ = syncCloud(&one); _ = syncCloud(&two); _ = syncZen(&two) }
        XCTAssertEqual(one.sidebar.spaces.count, 1)
        XCTAssertEqual(two.sidebar.spaces.count, 1)

        one.sidebar.spaces[0].pinned = [.tab(.init(id: UUID(), url: "https://new.example/", title: "New", customTitle: nil))]
        one.sidebar.spaces[0].colorHex = "#ABCDEF"
        _ = syncCloud(&one)
        // iCloud gets it to the second Mac, which tells Zen before the first one has.
        _ = syncCloud(&two)
        _ = syncZen(&two)
        _ = syncZen(&one)
        _ = syncCloud(&one)
        XCTAssertEqual(pinned(one), ["https://new.example/"])
        XCTAssertEqual(pinned(two), ["https://new.example/"])
        XCTAssertEqual(zen.values.filter { SidebarSync.kind($0) == "tab" }.count, 1)
        XCTAssertEqual(icloud.values.filter { SidebarSync.kind($0) == "tab" }.count, 1)

        // It settles: nobody has anything left to say, and the colour is still the one picked.
        for _ in 0..<2 { _ = syncZen(&one); _ = syncCloud(&one); _ = syncZen(&two); _ = syncCloud(&two) }
        let left = [syncZen(&one), syncCloud(&one), syncZen(&two), syncCloud(&two)]
        XCTAssertEqual(left, [0, 0, 0, 0])
        XCTAssertEqual(one.sidebar.spaces[0].colorHex, two.sidebar.spaces[0].colorHex)
        XCTAssertEqual(one.sidebar.spaces[0].icon, "hare.fill")

        // Unpinned on the second Mac: gone everywhere, and it doesn't come back.
        two.sidebar.spaces[0].pinned = []
        _ = syncCloud(&two)
        for _ in 0..<2 { _ = syncCloud(&one); _ = syncZen(&one); _ = syncZen(&two); _ = syncCloud(&two) }
        XCTAssertEqual(pinned(one), [])
        XCTAssertEqual(pinned(two), [])
    }

    func testABookmarkHasOneIDInBothStores() {
        let bookmark = Bookmark(title: "A", url: URL(string: "https://a.example/")!)
        var zen: [UUID: String] = [:], icloud: [UUID: String] = [:]
        _ = BookmarkMerge.localTree([bookmark], base: [:], ids: &zen)
        _ = BookmarkMerge.localTree([bookmark], base: [:], ids: &icloud)
        XCTAssertEqual(zen[bookmark.id], icloud[bookmark.id])

        // One that arrived from iCloud goes to Mozilla under the ID it came with.
        let arrived = Bookmark(title: "B", url: URL(string: "https://b.example/")!)
        var ids: [UUID: String] = [:]
        _ = BookmarkMerge.localTree([arrived], base: [:], ids: &ids, elsewhere: [arrived.id: "from-icloud"])
        XCTAssertEqual(ids[arrived.id], "from-icloud")
    }

    func testADeviceReachedBothWaysIsListedOnce() {
        func device(_ id: String, _ used: Double) -> SyncDevice {
            SyncDevice(id: id, name: id, type: "desktop", tabs: [.init(title: "", url: URL(string: "https://\(Int(used)).example/")!, lastUsed: Date(timeIntervalSince1970: used))])
        }
        let merged = Sync.merged([[device("mac", 10), device("zen", 5)], [device("mac", 20), device("phone", 30)]])
        XCTAssertEqual(merged.map(\.id), ["phone", "mac", "zen"])
        XCTAssertEqual(merged[1].tabs.first?.lastUsed, Date(timeIntervalSince1970: 20))
    }
}
