import CryptoKit
import Foundation
import Observation

/// Another Tuff's addresses and cards, for an app that has none of its own.
struct BorrowedAutofill {
    /// Where the other keeps them.
    var folder: URL
    /// The file to read now, and its key.
    var source: () -> (file: URL, keyFile: URL)
    /// Whose to show.
    var profile: () -> UUID?
}

/// Saved addresses and payment cards, per profile (Incognito windows use the main window's, as for
/// passwords). Sealed as passwords are (`PasswordStore`): AES-GCM in `autofill.sealed`, with the
/// key in the Keychain where the app has one (`PasswordHost.keychain`), or in `autofill.key` (0600)
/// beside it. Nothing here syncs.
///
/// A borrowing store (desktop's web apps: `BorrowedAutofill`) reads another Tuff's file read-only
/// (refreshed when that writes it) and never writes it.
@Observable
final class AutofillStore {
    static let shared: AutofillStore = PasswordHost.borrowedAutofill.map { AutofillStore(borrowing: $0) } ?? AutofillStore()

    static let fileName = "autofill.sealed"
    static let keyName = "autofill.key"

    private(set) var addresses: [SavedAddress] = []
    private(set) var cards: [SavedCard] = []

    @ObservationIgnored private let file: URL
    @ObservationIgnored private let keyFile: URL
    @ObservationIgnored private let keychain: VaultKeyBackend?
    @ObservationIgnored private var key: SymmetricKey?
    @ObservationIgnored private let queue = DispatchQueue(label: "tuff.autofill-save")
    @ObservationIgnored private let readOnly: Bool
    @ObservationIgnored private let borrowed: BorrowedAutofill?
    @ObservationIgnored private var stamp: Date?
    /// The file is there but couldn't be read just now: nothing is written over it.
    @ObservationIgnored private(set) var unavailable = false

    struct Vault: Codable {
        var addresses: [SavedAddress] = []
        var cards: [SavedCard] = []

        init(addresses: [SavedAddress], cards: [SavedCard]) {
            self.addresses = addresses
            self.cards = cards
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            addresses = try c.decodeLossyList(SavedAddress.self, forKey: .addresses) ?? []
            cards = try c.decodeLossyList(SavedCard.self, forKey: .cards) ?? []
        }
    }

    convenience init(folder: URL = Paths.appSupport) {
        self.init(folder: folder, keychain: PasswordHost.keychain(for: folder))
    }

    init(folder: URL, keychain: VaultKeyBackend?) {
        file = folder.appendingPathComponent(Self.fileName)
        keyFile = folder.appendingPathComponent(Self.keyName)
        self.keychain = keychain
        readOnly = false
        borrowed = nil
        load()
    }

    init(borrowing other: BorrowedAutofill) {
        file = other.folder.appendingPathComponent(Self.fileName)
        keyFile = other.folder.appendingPathComponent(Self.keyName)
        keychain = nil
        readOnly = true
        borrowed = other
        load()
    }

    private var readSource: (file: URL, keyFile: URL) { borrowed?.source() ?? (file, keyFile) }

    private func load() {
        let (file, keyFile) = readSource
        stamp = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        switch PasswordStore.openSealed(file: file, keyFile: keyFile, keychain: keychain, kind: .autofill, as: Vault.self) {
        case .missing:
            if readOnly { addresses = []; cards = [] }
        case let .opened(vault, key, dropped):
            if let borrowed {
                let profile = borrowed.profile()
                addresses = vault.addresses.filter { $0.profile == profile }
                cards = vault.cards.filter { $0.profile == profile }
                return
            }
            self.key = key
            addresses = vault.addresses
            cards = vault.cards
            if dropped > 0, !readOnly { setAside(keepingOriginal: true) }
        case .unavailable:
            unavailable = true
        case .unreadable:
            if readOnly { addresses = []; cards = [] } else { setAside(keepingOriginal: false) }
        }
    }

    /// A borrowed file is read again if it has been written since (one look at its date).
    private func refreshIfReadOnly() {
        guard readOnly else { return }
        let now = (try? readSource.file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        if now != stamp { load() }
    }

    private func setAside(keepingOriginal: Bool) {
        let stamp = DataFile.stamp()
        DataFile.setAside(file, keepingOriginal: keepingOriginal, stamp: stamp)
        if FileManager.default.fileExists(atPath: keyFile.path) {
            DataFile.setAside(keyFile, keepingOriginal: keepingOriginal, stamp: stamp)
        } else if let keychain, case .found(let data) = keychain.read(kind: .autofill) {
            let asideKey = keyFile.deletingLastPathComponent().appendingPathComponent("autofill-unreadable-\(stamp).key")
            try? data.write(to: asideKey, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: asideKey.path)
        }
        if !keepingOriginal { keychain?.delete(kind: .autofill) }
        NSLog("Tuff: autofill.sealed couldn’t be read in full; set aside")
    }

    var canWrite: Bool { !readOnly && !unavailable }

    // MARK: Lookup

    private static func recent(_ a: Date?, _ ac: Date, _ b: Date?, _ bc: Date) -> Bool { (a ?? ac) > (b ?? bc) }

    func addresses(for profile: UUID) -> [SavedAddress] {
        refreshIfReadOnly()
        return addresses.filter { $0.profile == profile }.sorted { Self.recent($0.lastUsed, $0.created, $1.lastUsed, $1.created) }
    }

    func cards(for profile: UUID) -> [SavedCard] {
        refreshIfReadOnly()
        return cards.filter { $0.profile == profile }.sorted { Self.recent($0.lastUsed, $0.created, $1.lastUsed, $1.created) }
    }

    // MARK: Changes

    /// Adds the address, or replaces the one with its ID.
    func save(_ address: SavedAddress) {
        guard canWrite else { return }
        var address = address
        address.contactsLabel = nil
        if let index = addresses.firstIndex(where: { $0.id == address.id }) { addresses[index] = address } else { addresses.append(address) }
        persist()
    }

    /// Adds the card, or replaces the one with its ID. The number must pass `CardNumber.isValid`.
    @discardableResult
    func save(_ card: SavedCard) -> Bool {
        guard canWrite, CardNumber.isValid(card.number), (1...12).contains(card.expMonth) else { return false }
        if let index = cards.firstIndex(where: { $0.id == card.id }) { cards[index] = card } else { cards.append(card) }
        persist()
        return true
    }

    func removeCard(_ id: UUID) {
        guard canWrite else { return }
        cards.removeAll { $0.id == id }
        persist()
    }

    func markCardUsed(_ id: UUID) {
        guard canWrite, let index = cards.firstIndex(where: { $0.id == id }) else { return }
        cards[index].lastUsed = Date()
        persist()
    }

    func removeAddress(_ id: UUID) {
        guard canWrite else { return }
        addresses.removeAll { $0.id == id }
        persist()
    }

    func markAddressUsed(_ id: UUID) {
        guard canWrite, let index = addresses.firstIndex(where: { $0.id == id }) else { return }
        addresses[index].lastUsed = Date()
        persist()
    }

    // MARK: Import

    /// Adds addresses brought over from another browser to `profile`, skipping ones it already
    /// has (the same name and street, or the same contact details for an address with no street).
    /// Returns how many were added.
    @discardableResult
    func importAddresses(_ imported: [SavedAddress], profile: UUID) -> Int {
        guard canWrite else { return 0 }
        func key(_ a: SavedAddress) -> String {
            let parts = a.line1.trimmed.isEmpty ? [a.name, a.email, a.phone] : [a.name, a.line1, a.postalCode]
            return parts.map { AutofillValues.normalized($0) }.joined(separator: "|")
        }
        var seen = Set(addresses.filter { $0.profile == profile }.map(key))
        var added = 0
        for var address in imported where !address.isEmpty {
            guard seen.insert(key(address)).inserted else { continue }
            address.id = UUID()
            address.profile = profile
            address.created = Date()
            address.contactsLabel = nil
            addresses.append(address)
            added += 1
        }
        if added > 0 { persist() }
        return added
    }

    /// Adds cards brought over from another browser to `profile`. A card it already has (the
    /// same number) only takes a later expiry date. Returns how many were added or renewed.
    @discardableResult
    func importCards(_ imported: [SavedCard], profile: UUID) -> Int {
        guard canWrite else { return 0 }
        var changed = 0
        for var card in imported where CardNumber.isValid(card.number) && (1...12).contains(card.expMonth) {
            if let index = cards.firstIndex(where: { $0.profile == profile && $0.number == card.number }) {
                let old = cards[index]
                guard (card.expYear, card.expMonth) > (old.expYear, old.expMonth) else { continue }
                cards[index].expYear = card.expYear
                cards[index].expMonth = card.expMonth
                changed += 1
                continue
            }
            card.id = UUID()
            card.profile = profile
            card.created = Date()
            cards.append(card)
            changed += 1
        }
        if changed > 0 { persist() }
        return changed
    }

    func removeAll(for profile: UUID) {
        guard canWrite, addresses.contains(where: { $0.profile == profile }) || cards.contains(where: { $0.profile == profile }) else { return }
        addresses.removeAll { $0.profile == profile }
        cards.removeAll { $0.profile == profile }
        persist()
    }

    /// Transfer only when the user explicitly chooses the destination.
    func moveAll(from old: UUID, to new: UUID) {
        guard canWrite, addresses.contains(where: { $0.profile == old }) || cards.contains(where: { $0.profile == old }) else { return }
        for i in addresses.indices where addresses[i].profile == old { addresses[i].profile = new }
        for i in cards.indices where cards[i].profile == old { cards[i].profile = new }
        persist()
    }

    // MARK: Disk

    private func persist() {
        guard !readOnly, !unavailable else { return }
        if key == nil { key = makeKey() }
        let (addresses, cards) = (addresses, cards)
        guard let key, let data = try? JSONEncoder().encode(Vault(addresses: addresses, cards: cards)),
              let sealed = try? AES.GCM.seal(data, using: key).combined else { return }
        let file = file
        let usingKeychain = keychain != nil
        queue.async { [weak self] in
            DataFile.write(sealed, to: file, item: .passwords, permissions: 0o600, retry: { [weak self] in self?.persist() })
            PasswordHost.saved(addresses: addresses, cards: cards, in: file.deletingLastPathComponent(), usingKeychain: usingKeychain)
        }
    }

    var usesKeychain: Bool { keychain != nil }

    /// The raw 32-byte encryption key for backups, if the vault has one.
    func exportKeyData() -> Data? {
        if let key { return key.withUnsafeBytes { Data($0) } }
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        if let keychain, case .found(let data) = keychain.read(kind: .autofill), data.count == 32 { return data }
        if let data = try? Data(contentsOf: keyFile), data.count == 32 { return data }
        return nil
    }

    /// Waits for writes already queued (quitting, making a backup).
    func flush() { queue.sync {} }

    private func makeKey() -> SymmetricKey? {
        var keychainLocked = false
        if let keychain {
            switch keychain.read(kind: .autofill) {
            case .found(let data) where data.count == 32:
                return SymmetricKey(data: data)
            case .unavailable:
                keychainLocked = true
            case .found, .missing:
                break
            }
        }
        if let data = try? Data(contentsOf: keyFile), data.count == 32 {
            if let keychain, !keychainLocked, keychain.save(data, kind: .autofill) {
                try? FileManager.default.removeItem(at: keyFile)
            }
            return SymmetricKey(data: data)
        }
        // A sealed file without its key can't be read again; never replace that key.
        if FileManager.default.fileExists(atPath: file.path) {
            if keychainLocked {
                DataFile.reportSaveFailure(.passwords, file: file.lastPathComponent, error: VaultKeyError.keychainUnavailable,
                                           retry: { [weak self] in self?.persist() })
            }
            return nil
        }
        let key = SymmetricKey(size: .bits256)
        let data = key.withUnsafeBytes { Data($0) }
        // With the Keychain locked, the first key waits beside the vault; opening the vault once
        // the Keychain can be read moves it in (`openSealed`).
        if let keychain, !keychainLocked, keychain.save(data, kind: .autofill) {
            return key
        }
        do {
            try FileManager.default.createDirectory(at: keyFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: keyFile, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyFile.path)
        } catch {
            NSLog("Tuff: couldn't save the autofill key: \(error.localizedDescription)")
            DataFile.reportSaveFailure(.passwords, file: file.lastPathComponent, error: error, retry: { [weak self] in self?.persist() })
            return nil
        }
        return key
    }
}
