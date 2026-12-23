import CryptoKit
import XCTest
@testable import Tuff

/// The sync tests that need the Mac app itself. The rest also run on tuff-core (core/Tests).
final class SyncAppTests: XCTestCase {

    @MainActor
    func testTabsSyncCombinesNormalWindowsWithinOneProfile() {
        let windows = [BrowserState.makeWindow(from: .shared), BrowserState.makeWindow(from: .shared), BrowserState.makeIncognito()]
        defer { windows.forEach { $0.tearDownAll() } }
        let profile = UUID()
        for (i, state) in windows.enumerated() {
            state.profiles = [Profile(id: profile, name: "Sync", icon: "star")]
            state.currentSpace.profileID = profile
            let tab = Tab(url: URL(string: "https://example.org/\(i)"))
            tab.lastActive = Date(timeIntervalSince1970: Double(i))
            state.currentSpace.tabs = [tab, Tab(url: URL(string: "tuff://history"))]
        }
        let other = windows[1].addSpace(select: false)
        other.profileID = UUID()
        other.tabs = [Tab(url: URL(string: "https://other.example.org/"))]
        let records = SyncManager.records(of: SyncHost.openTabs(in: windows, profile: profile))
        XCTAssertEqual(records.compactMap { ($0["urlHistory"] as? [String])?.first }, ["https://example.org/1", "https://example.org/0"])
    }

    // MARK: Passwords

    /// The first password sync's pairing, indexed, gives exactly what the scan it replaced gave:
    /// on generated logins and records with duplicates, logins of other profiles, records already
    /// synced, ones paired before and ones that aren't for a web page.
    func testLoginPairingMatchesTheOldScan() {
        func origin(_ hostname: Any?) -> String? {
            (hostname as? String).flatMap { SitePermissions.origin(of: URL(string: $0)) }
        }
        func oldPairing(_ mine: [SavedLogin], known: [UUID: String], remote: [String: [String: Any]], base: [String: [String: Any]]) -> ([UUID: String], [String: UUID]) {
            var ids = known.filter { id, _ in mine.contains { $0.id == id } }
            var local: [String: SavedLogin] = [:]
            for login in mine { if let guid = ids[login.id] { local[guid] = login } }
            for login in mine where ids[login.id] == nil {
                let match = remote.first { guid, record in
                    local[guid] == nil && base[guid] == nil && record["password"] is String
                        && origin(record["hostname"]) == login.origin && (record["username"] as? String ?? "") == login.username
                }?.key
                let guid = match ?? "{\(login.id.uuidString.lowercased())}"
                ids[login.id] = guid
                local[guid] = login
            }
            return (ids, local.mapValues(\.id))
        }

        var generator = SystemRandomNumberGenerator()
        for round in 0..<20 {
            let hosts = ["https://a.example", "https://www.b.example", "http://c.example:8080", "https://d.example"]
            let users = ["", "ann", "bob"]
            var mine: [SavedLogin] = []
            for i in 0..<60 {
                let host = hosts[Int.random(in: 0..<hosts.count, using: &generator)]
                let origin = SitePermissions.origin(of: URL(string: host))!
                let user = users[Int.random(in: 0..<users.count, using: &generator)]
                mine.append(SavedLogin(origin: origin, username: user, password: "p\(i)"))
            }
            var remote: [String: [String: Any]] = [:]
            var base: [String: [String: Any]] = [:]
            for i in 0..<80 {
                let guid = "{r\(round)-\(i)}"
                let host = i % 13 == 0 ? "chrome://FirefoxAccounts" : hosts[Int.random(in: 0..<hosts.count, using: &generator)] + (i % 3 == 0 ? "/login" : "")
                var record: [String: Any] = ["id": guid, "hostname": host, "password": "x"]
                if i % 4 != 0 { record["username"] = users[Int.random(in: 0..<users.count, using: &generator)] }
                remote[guid] = record
                if i % 7 == 0 { base[guid] = record }
            }
            var known: [UUID: String] = [:]
            for login in mine.prefix(8) { known[login.id] = "{r\(round)-\(Int.random(in: 0..<80, using: &generator))}" }
            known[UUID()] = "{gone}"

            let expected = oldPairing(mine, known: known, remote: remote, base: base)
            let paired = SyncManager.pairLogins(mine, known: known, remote: remote, base: base)
            XCTAssertEqual(paired.ids, expected.0, "round \(round)")
            XCTAssertEqual(paired.local.mapValues(\.id), expected.1, "round \(round)")
        }
    }
}
