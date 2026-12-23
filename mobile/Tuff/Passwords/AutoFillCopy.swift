import AuthenticationServices
import Foundation

/// What the AutoFill extension goes by (`mobile/AutoFill`): a copy of the sealed passwords in the shared folder, and
/// the list of sites and usernames iOS suggests from over the keyboard. The passwords aren't in that list.
enum AutoFillCopy {
    private static let queue = DispatchQueue(label: "tuff.autofill-copy", qos: .utility)

    /// After each save, and at launch.
    static func update(_ vault: PasswordStore.Vault, from sealed: URL) {
        guard let copy = SharedVault.file else { return }
        queue.async {
            guard let data = try? Data(contentsOf: sealed) else { return }
            if (try? Data(contentsOf: copy)) != data {
                try? data.write(to: copy, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            }
            let store = ASCredentialIdentityStore.shared
            store.getState { state in
                // Off until the user turns Tuff on in iOS's settings.
                guard state.isEnabled else { return }
                store.replaceCredentialIdentities(vault.logins.flatMap(identities)) { _, _ in }
            }
        }
    }

    static func updateAtLaunch() {
        let store = PasswordStore.shared
        guard !store.unavailable else { return }
        update(.init(logins: store.logins, never: store.never), from: Paths.appSupport.appendingPathComponent("passwords.sealed"))
    }

    private static func identities(_ login: SavedLogin) -> [any ASCredentialIdentity] {
        let site = ASCredentialServiceIdentifier(identifier: login.host, type: .domain), id = login.id.uuidString
        var found: [any ASCredentialIdentity] = [ASPasswordCredentialIdentity(serviceIdentifier: site, user: login.username, recordIdentifier: id)]
        if login.totpSecret.flatMap(TOTP.parse) != nil {
            found.append(ASOneTimeCodeCredentialIdentity(serviceIdentifier: site, label: login.username, recordIdentifier: id))
        }
        return found
    }
}
