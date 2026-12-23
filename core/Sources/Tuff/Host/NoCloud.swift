import Foundation

// iCloud as a Tuff without it sees it: there's none. The Windows app syncs through a Mozilla account, and a Mac with
// both on passes changes between the two (windows/PLAN.md, "iCloud").

enum TuffCloud {
    static let isAvailable = false
    static let settings = "Settings"
    static func userID() async throws -> String { throw CloudDatabaseError.noZone }
    static func subscribe() async throws { throw CloudDatabaseError.noZone }
}

final class CloudKitDatabase: CloudDatabase {
    func changes(in zones: [String: Data?], tagsOnly: Bool) async throws -> [String: CloudChanges] { [:] }
    func items(_ ids: [String], in zone: String) async throws -> [CloudItem] { [] }
    func save(_ items: [SyncUpload], tags: [String: CloudTag], deleting: [String], in zone: String) async throws -> [CloudItem] {
        throw CloudDatabaseError.noZone
    }
    func createZone(_ zone: String) async throws { throw CloudDatabaseError.noZone }
    func deleteAllZones() async throws {}
}

enum CloudPasswordsKey {
    static func load(_ id: String) -> SyncKeyBundle? { nil }
    static func make() -> (id: String, key: SyncKeyBundle)? { nil }
    static func remove(_ id: String) {}
}
