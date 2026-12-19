import CryptoKit
import Foundation
import Security

/// Which encrypted vault a key belongs to.
enum VaultKeyKind: String {
    case passwords
    case autofill

    var account: String { rawValue }

    var label: String {
        switch self {
        case .passwords: "Tuff Passwords Vault Key"
        case .autofill: "Tuff Autofill Vault Key"
        }
    }
}

/// Outcome of reading a vault key from a key backend (such as the macOS Keychain).
enum VaultKeyReadResult: Equatable {
    case found(Data)
    case missing
    /// Keychain locked, denied or otherwise temporarily inaccessible: never treat as missing or damaged.
    case unavailable(OSStatus)
}

enum VaultKeyError: LocalizedError {
    case keychainUnavailable

    var errorDescription: String? {
        switch self {
        case .keychainUnavailable: "The Keychain couldn’t be read, so the key that encrypts this data isn’t available."
        }
    }
}

/// Storage backend for vault encryption keys. Implemented by `KeychainVaultKeyBackend` in production
/// and by an in-memory mock in unit tests.
protocol VaultKeyBackend {
    func read(kind: VaultKeyKind) -> VaultKeyReadResult
    func save(_ data: Data, kind: VaultKeyKind) -> Bool
    func delete(kind: VaultKeyKind)
}

/// Stores vault keys in the macOS login Keychain, bound by macOS code-signing ACLs to Tuff's
/// Developer ID team and bundle identifier so signed updates read them silently while other apps cannot.
final class KeychainVaultKeyBackend: VaultKeyBackend {
    static let shared = KeychainVaultKeyBackend()

    private let service: String

    init(service: String = (Bundle.main.bundleIdentifier ?? "ca.beckettclarke.TuffBrowser") + ".vault") {
        self.service = service
    }

    func read(kind: VaultKeyKind) -> VaultKeyReadResult {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: kind.account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data, data.count == 32 else { return .missing }
            return .found(data)
        case errSecItemNotFound:
            return .missing
        default:
            NSLog("Tuff: couldn’t read \(kind.rawValue) key from Keychain (status \(status))")
            return .unavailable(status)
        }
    }

    func save(_ data: Data, kind: VaultKeyKind) -> Bool {
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: kind.account,
        ]
        var addQuery = baseQuery
        addQuery[kSecAttrLabel as String] = kind.label
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        addQuery[kSecValueData as String] = data

        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        if addStatus == errSecSuccess { return true }
        if addStatus == errSecDuplicateItem {
            let update: [String: Any] = [
                kSecAttrLabel as String: kind.label,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
                kSecValueData as String: data,
            ]
            let updateStatus = SecItemUpdate(baseQuery as CFDictionary, update as CFDictionary)
            if updateStatus == errSecSuccess { return true }
            NSLog("Tuff: couldn’t update \(kind.rawValue) key in Keychain (status \(updateStatus))")
            return false
        }
        NSLog("Tuff: couldn’t save \(kind.rawValue) key to Keychain (status \(addStatus))")
        return false
    }

    func delete(kind: VaultKeyKind) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: kind.account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

/// Decides whether Tuff can safely store vault encryption keys in the macOS login Keychain.
///
/// Developer ID-signed builds share a stable designated requirement across updates, so the Keychain
/// grants silent access across updates while keeping keys off disk and out of reach of other apps.
/// Ad-hoc builds (local Debug runs, tests, web apps) change their cdhash on every rebuild and would
/// trigger login-password prompts, so they keep using 0600 key files beside the vault.
enum VaultKeyStorage {
    static let hasStableSigningIdentity: Bool = {
        guard NSClassFromString("XCTestCase") == nil,
              !WebAppMode.isActive,
              Paths.testDataDirectory == nil else {
            return false
        }
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return false }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return false }
        var infoCF: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &infoCF) == errSecSuccess,
              let info = infoCF as? [String: Any] else {
            return false
        }
        let flags = (info[kSecCodeInfoFlags as String] as? UInt32) ?? 0
        if (flags & SecCodeSignatureFlags.adhoc.rawValue) != 0 { return false }
        guard let teamID = info[kSecCodeInfoTeamIdentifier as String] as? String, !teamID.isEmpty else {
            return false
        }
        return true
    }()

    /// Returns the Keychain backend when running as a Developer ID-signed build against the real
    /// Application Support folder; nil for ad-hoc builds, tests and custom folders.
    static func defaultBackend(for folder: URL) -> VaultKeyBackend? {
        guard hasStableSigningIdentity,
              folder.standardizedFileURL == Paths.appSupport.standardizedFileURL else {
            return nil
        }
        return KeychainVaultKeyBackend.shared
    }
}
