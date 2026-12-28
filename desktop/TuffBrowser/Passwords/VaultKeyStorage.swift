import Foundation
import Security

/// Decides whether Tuff can safely store vault encryption keys in the macOS login Keychain.
///
/// Developer ID-signed builds share a stable designated requirement across updates, so the Keychain
/// grants silent access across updates while keeping keys off disk and out of reach of other apps.
/// Ad-hoc builds (local Debug runs, tests, web apps) change their cdhash on every rebuild and would
/// trigger login-password prompts, so they keep using 0600 key files beside the vault.
enum VaultKeyStorage {
    static let hasStableSigningIdentity: Bool = {
        guard NSClassFromString("XCTestCase") == nil,
              !WebAppMode.isActive, !TestCopy.isActive,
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
