import Foundation
import Security

/// The favourites Tuff leaves for its widgets. In the Keychain, in a group only the two are in (the passwords' key is in
/// another): they're small, and it asks nothing of the extension's signing that every development profile doesn't have.
struct WidgetSite: Codable, Equatable, Identifiable {
    var title: String
    var url: URL
    /// A small PNG.
    var icon: Data?
    var id: URL { url }

    static let limit = 5

    /// Each Tuff's own: a Debug build may be beside a released one.
    private static let query: [CFString: Any] = [
        kSecClass: kSecClassGenericPassword,
        kSecAttrService: "Tuff widgets",
        kSecAttrAccount: SharedVault.appID,
        kSecAttrAccessGroup: (Bundle.main.object(forInfoDictionaryKey: "TuffWidgetGroup") as? String) ?? "",
        kSecUseDataProtectionKeychain: true,
    ]

    static func load() -> [WidgetSite] {
        var query = query
        query[kSecReturnData] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return [] }
        return (try? JSONDecoder().decode([WidgetSite].self, from: data)) ?? []
    }

    @discardableResult
    static func save(_ sites: [WidgetSite]) -> Bool {
        guard let data = try? JSONEncoder().encode(sites) else { return false }
        SecItemDelete(query as CFDictionary)
        var item = query
        item[kSecValueData] = data
        // The Lock Screen's widgets are drawn while it's locked.
        item[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }
}
