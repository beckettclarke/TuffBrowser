import CloudKit
import Foundation

/// Tuff's part of the user's iCloud: the container both apps share.
enum TuffCloud {
    static let containerID = "iCloud.ca.beckettclarke.TuffBrowser"
    static let subscriptionID = "tuff-sync"

    /// Whether this build may use iCloud. Asking CloudKit without the entitlement ends the app, and
    /// only builds signed with Tuff's provisioning profile have it (desktop: scripts/icloud-sign.sh).
    static let isAvailable: Bool = {
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil),
              let ids = SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-container-identifiers" as CFString, nil) as? [String]
        else { return false }
        return ids.contains(containerID)
        #else
        // Nothing tells an iOS app its own entitlements: the build says so in its Info.plist.
        return Bundle.main.object(forInfoDictionaryKey: "TuffICloud") as? String == "YES"
        #endif
    }()

    #if os(macOS)
    static let settings = "System Settings"
    #else
    static let settings = "Settings"
    #endif

    static var container: CKContainer { CKContainer(identifier: containerID) }

    /// The iCloud account signed in on this device, as an ID that says nothing about whose it is.
    static func userID() async throws -> String {
        do {
            switch try await container.accountStatus() {
            case .available: break
            case .noAccount: throw SyncError.cloud("Sign in to iCloud in \(settings) to sync with it.")
            case .restricted: throw SyncError.cloud("iCloud isn’t allowed on this device.")
            default: throw SyncError.cloud("iCloud isn’t ready yet. Tuff will try again soon.", retryAfter: 60)
            }
            return try await container.userRecordID().recordName
        } catch {
            throw CloudKitDatabase.readable(error)
        }
    }

    /// Asks iCloud to tell this account's devices about each other's changes (a silent push).
    static func subscribe() async throws {
        let subscription = CKDatabaseSubscription(subscriptionID: subscriptionID)
        let info = CKSubscription.NotificationInfo()
        info.shouldSendContentAvailable = true
        subscription.notificationInfo = info
        do {
            _ = try await container.privateCloudDatabase.save(subscription)
        } catch {
            throw CloudKitDatabase.readable(error)
        }
    }

    static func isSyncNotification(_ userInfo: [AnyHashable: Any]) -> Bool {
        CKNotification(fromRemoteNotificationDictionary: userInfo)?.subscriptionID == subscriptionID
    }
}

/// `CloudDatabase` on CloudKit: a zone per collection in the user's private database, one record per
/// item, its contents in an encrypted field.
final class CloudKitDatabase: CloudDatabase {
    private static let recordType = "Item"
    private static let payload = "payload"
    private static let ttl = "ttl"

    private let database: CKDatabase

    init(database: CKDatabase = TuffCloud.container.privateCloudDatabase) {
        self.database = database
    }

    private static func zoneID(_ name: String) -> CKRecordZone.ID { CKRecordZone.ID(zoneName: name, ownerName: CKCurrentUserDefaultName) }

    /// CloudKit takes no record name that starts with an underscore, and sync's IDs may.
    private static func recordID(_ id: String, _ zone: String) -> CKRecord.ID { CKRecord.ID(recordName: "i" + id, zoneID: zoneID(zone)) }
    private static func itemID(_ id: CKRecord.ID) -> String { String(id.recordName.dropFirst()) }

    private static func configuration() -> CKOperation.Configuration {
        let configuration = CKOperation.Configuration()
        configuration.qualityOfService = .userInitiated
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 180
        return configuration
    }

    private static func item(_ record: CKRecord) -> CloudItem {
        CloudItem(
            id: itemID(record.recordID),
            // One that doesn't decrypt comes out empty, which no engine can read: they ask for it again.
            payload: record.encryptedValues[payload] as? String ?? "",
            ttl: record[ttl] as? Int,
            modified: record.modificationDate ?? Date(),
            tag: CloudTag(version: record.recordChangeTag ?? "", handle: record)
        )
    }

    // MARK: Reading

    /// Collects an operation's callbacks, which CloudKit makes one at a time.
    private final class Gathered: @unchecked Sendable {
        var changes: [String: CloudChanges] = [:]
        var items: [String: [CloudItem]] = [:]
        var deleted: [String: [String]] = [:]
        var expired: [String] = []
        var error: Error?
    }

    func changes(in zones: [String: Data?], tagsOnly: Bool) async throws -> [String: CloudChanges] {
        guard !zones.isEmpty else { return [:] }
        let gathered = try await fetch(zones, tagsOnly: tagsOnly)
        var changes = gathered.changes
        if !gathered.expired.isEmpty {
            // Too long since the last look for iCloud to say what changed: read those whole.
            let again = try await fetch(Dictionary(uniqueKeysWithValues: gathered.expired.map { ($0, nil) }), tagsOnly: tagsOnly)
            changes.merge(again.changes) { $1 }
        }
        return changes
    }

    private func fetch(_ zones: [String: Data?], tagsOnly: Bool) async throws -> Gathered {
        var configurations: [CKRecordZone.ID: CKFetchRecordZoneChangesOperation.ZoneConfiguration] = [:]
        for (name, token) in zones {
            let configuration = CKFetchRecordZoneChangesOperation.ZoneConfiguration()
            configuration.previousServerChangeToken = token.flatMap(Self.token)
            if tagsOnly { configuration.desiredKeys = [] }
            configurations[Self.zoneID(name)] = configuration
        }
        let operation = CKFetchRecordZoneChangesOperation(recordZoneIDs: Array(configurations.keys), configurationsByRecordZoneID: configurations)
        operation.fetchAllChanges = true
        operation.configuration = Self.configuration()
        let gathered = Gathered()
        operation.recordWasChangedBlock = { id, result in
            if case .success(let record) = result { gathered.items[id.zoneID.zoneName, default: []].append(Self.item(record)) }
            // One record that can't be read would otherwise be passed over for good.
            if case .failure(let error) = result { gathered.error = error }
        }
        operation.recordWithIDWasDeletedBlock = { id, _ in
            gathered.deleted[id.zoneID.zoneName, default: []].append(Self.itemID(id))
        }
        operation.recordZoneFetchResultBlock = { id, result in
            let name = id.zoneName
            switch result {
            case .success(let (token, _, _)):
                guard let data = try? NSKeyedArchiver.archivedData(withRootObject: token, requiringSecureCoding: true) else { return }
                gathered.changes[name] = CloudChanges(items: gathered.items[name] ?? [], deleted: gathered.deleted[name] ?? [], token: data)
            case .failure(let error):
                switch (error as? CKError)?.code {
                case .changeTokenExpired: gathered.expired.append(name)
                case .zoneNotFound, .userDeletedZone:
                    if Self.keysWereReset(error) { gathered.error = SyncError.cloudKeysReset }
                default: gathered.error = error
                }
            }
        }
        return try await withCheckedThrowingContinuation { continuation in
            operation.fetchRecordZoneChangesResultBlock = { result in
                if let error = gathered.error { return continuation.resume(throwing: Self.readable(error)) }
                if case .failure(let error) = result, (error as? CKError)?.code != .partialFailure {
                    // Asking for a single zone can report its error as the operation's.
                    switch (error as? CKError)?.code {
                    case .zoneNotFound, .userDeletedZone, .changeTokenExpired: break
                    default: return continuation.resume(throwing: Self.readable(error))
                    }
                }
                continuation.resume(returning: gathered)
            }
            database.add(operation)
        }
    }

    private static func token(_ data: Data) -> CKServerChangeToken? {
        try? NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: data)
    }

    func items(_ ids: [String], in zone: String) async throws -> [CloudItem] {
        do {
            let found = try await database.records(for: ids.map { Self.recordID($0, zone) })
            return try found.compactMap { _, result in
                do {
                    return Self.item(try result.get())
                } catch let error as CKError where error.code == .unknownItem {
                    return nil
                }
            }
        } catch {
            throw Self.readable(error)
        }
    }

    // MARK: Writing

    func save(_ items: [SyncUpload], tags: [String: CloudTag], deleting: [String], in zone: String) async throws -> [CloudItem] {
        let records = items.map { item in
            // A copy: if the save fails, the version it was made from is still as it was read.
            let record = (tags[item.id]?.handle as? CKRecord)?.copy() as? CKRecord
                ?? CKRecord(recordType: Self.recordType, recordID: Self.recordID(item.id, zone))
            record.encryptedValues[Self.payload] = item.payload
            record[Self.ttl] = item.ttl
            return record
        }
        do {
            let (saved, deleted) = try await database.modifyRecords(
                saving: records, deleting: deleting.map { Self.recordID($0, zone) },
                savePolicy: .ifServerRecordUnchanged, atomically: true
            )
            // All or nothing: the one that failed says why, the others only that one did.
            let errors = saved.values.compactMap(Self.failure) + deleted.values.compactMap(Self.failure)
            if let error = errors.first(where: { ($0 as? CKError)?.code != .batchRequestFailed }) ?? errors.first { throw error }
            return try saved.values.map { Self.item(try $0.get()) }
        } catch {
            throw Self.writeError(error)
        }
    }

    private static func failure<T>(_ result: Result<T, Error>) -> Error? {
        guard case .failure(let error) = result, (error as? CKError)?.code != .unknownItem else { return nil }
        return error
    }

    private static func writeError(_ error: Error) -> Error {
        guard let error = error as? CKError else { return error }
        switch error.code {
        case .partialFailure:
            let all = error.partialErrorsByItemID.map { Array($0.values) } ?? []
            guard let real = all.first(where: { ($0 as? CKError)?.code != .batchRequestFailed }) else { return readable(error) }
            return writeError(real)
        case .serverRecordChanged: return CloudDatabaseError.changed
        case .zoneNotFound, .userDeletedZone:
            return keysWereReset(error) ? SyncError.cloudKeysReset : CloudDatabaseError.noZone
        // A record it was to be saved over is gone.
        case .unknownItem: return SyncError.conflict
        default: return readable(error)
        }
    }

    func createZone(_ zone: String) async throws {
        do {
            _ = try await database.save(CKRecordZone(zoneID: Self.zoneID(zone)))
        } catch {
            throw Self.readable(error)
        }
    }

    func deleteAllZones() async throws {
        do {
            let ids = try await database.allRecordZones().map(\.zoneID).filter { $0 != CKRecordZone.default().zoneID }
            guard !ids.isEmpty else { return }
            let (_, deleted) = try await database.modifyRecordZones(saving: [], deleting: ids)
            for result in deleted.values { try result.get() }
        } catch {
            throw Self.readable(error)
        }
    }

    // MARK: Errors

    /// The user reset their iCloud Keychain, and with it the keys to every encrypted field.
    private static func keysWereReset(_ error: Error) -> Bool {
        ((error as NSError).userInfo[CKErrorUserDidResetEncryptedDataKey] as? NSNumber)?.boolValue ?? false
    }

    /// What to tell the user, and how long iCloud asks to be left alone.
    static func readable(_ error: Error) -> Error {
        guard let error = error as? CKError else { return error }
        let wait = error.retryAfterSeconds
        switch error.code {
        case .networkUnavailable, .networkFailure: return SyncError.network("Couldn’t reach iCloud. Check your internet connection.")
        case .notAuthenticated: return SyncError.cloud("Sign in to iCloud in \(TuffCloud.settings) to sync with it.")
        case .accountTemporarilyUnavailable: return SyncError.cloud("iCloud needs your attention: check your Apple Account in \(TuffCloud.settings).", retryAfter: wait)
        case .quotaExceeded: return SyncError.cloud("Your iCloud storage is full, so nothing new can sync.")
        case .requestRateLimited, .zoneBusy, .serviceUnavailable: return SyncError.cloud("iCloud is busy. Tuff will try again soon.", retryAfter: wait ?? 30)
        case .partialFailure:
            if let first = error.partialErrorsByItemID?.values.first { return readable(first) }
            return SyncError.cloud(error.localizedDescription, retryAfter: wait)
        default:
            NSLog("Tuff: iCloud error \(error.errorCode): \(error.localizedDescription)")
            return SyncError.cloud("iCloud couldn’t sync just now (error \(error.errorCode)). Tuff will try again.", retryAfter: wait)
        }
    }
}

/// The key saved passwords are encrypted with before they go to iCloud. iCloud encrypts everything
/// Tuff stores there, but unless the user turned on Advanced Data Protection Apple can open it. This
/// key travels only through iCloud Keychain, which is always end-to-end encrypted.
enum CloudPasswordsKey {
    private static let service = "Tuff iCloud Sync"

    private static func query(_ id: String) -> [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: id,
            kSecAttrSynchronizable: true,
            kSecUseDataProtectionKeychain: true,
        ]
    }

    /// The key called `id`, once iCloud Keychain has brought it to this device.
    static func load(_ id: String) -> SyncKeyBundle? {
        var query = query(id)
        query[kSecReturnData] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return SyncKeyBundle(syncKey: data)
    }

    /// A new key, kept in iCloud Keychain. Nil if it couldn't be.
    static func make() -> (id: String, key: SyncKeyBundle)? {
        let id = SyncGUID.make()
        let key = SyncKeyBundle.random()
        var item = query(id)
        item[kSecValueData] = key.encryption + key.hmac
        item[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlock
        item[kSecAttrLabel] = "Tuff saved passwords (iCloud sync)"
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else {
            NSLog("Tuff: couldn't keep the passwords key in iCloud Keychain (\(status))")
            return nil
        }
        return (id, key)
    }

    static func remove(_ id: String) { SecItemDelete(query(id) as CFDictionary) }
}
