import AppKit
import CryptoKit
import Foundation

/// Saved passwords inside installed web apps (`WebApps/`).
///
/// An app offers the logins of the profile it was installed from, for its own site, and a login
/// saved or changed in the app ends up in Tuff's own vault, which syncs and is backed up. Two
/// processes never write the same file:
///
/// - **Reading.** The app opens Tuff's `passwords.sealed` with Tuff's `passwords.key`, read-only
///   (`PasswordStore(webApp:)`). It never writes, moves or sets aside either file, whatever state
///   they are in: a missing, damaged or unreadable vault just offers nothing. Tuff writes the
///   vault atomically (a whole new file renamed over the old one), so the app never reads half of
///   one. The app looks at the file's date again before each lookup and re-reads it when Tuff has
///   changed it.
/// - **Writing.** The app hands each change to Tuff as a file of its own in an inbox,
///   `<Tuff's folder>/Password Inbox/<app id>/<time>-<uuid>.sealed`, sealed with the inbox's own key
///   (`inbox.key`, made by that app, 0600 like Tuff's). An entry is written once, whole (atomic
///   rename), and never touched again by the app; Tuff reads an entry, applies it to its vault
///   through `PasswordStore` as if the user had saved it in Tuff, and only then deletes it. So
///   Tuff and the app never write the same file, and an entry is lost by neither side.
/// - **Tuff running or not.** The app pings Tuff (a distributed notification, no contents) after
///   each entry; a running Tuff takes the inbox in at once, otherwise at its next launch. Until
///   then the app lays its own entries over what it read, so a password saved in it is offered
///   there straight away.
/// - **The inbox outlives the app.** It is outside the app's data folder, so uninstalling the app
///   (from Tuff or from itself) doesn't lose what Tuff hasn't taken in yet. Tuff removes an app's
///   inbox folder only once it is empty and the app is gone; while the app is installed its
///   folder and key stay, so an entry is never sealed with a key that is about to go.
/// - **Profiles.** Entries carry the profile the app was installed from (`WebAppConfig.profileID`;
///   apps made before it was recorded use Tuff's first profile). Entries for missing profiles stay in the app inbox.
/// - **Tuff's vault unreadable.** While `PasswordStore.unavailable` (a read error that may pass),
///   nothing is taken in and the entries wait.
/// - **Apps made before this.** They kept their own vault in their data folder
///   (`Web Apps/<id>/passwords.sealed`). Tuff brings those logins over when the app isn't running,
///   then removes the old pair.
/// - **Backups.** Tuff takes the inboxes in before it makes a backup, so they needn't be in one.
enum WebAppPasswords {
    /// One change made in an app.
    struct Entry: Codable, Equatable {
        enum Kind: String, Codable { case save, used, never }
        var kind: Kind
        var origin: String
        var username = ""
        var password = ""
        var totpSecret: String?
        /// The host profile it belongs to.
        var profile: UUID?
        var date = Date()
    }

    static let inboxFolderName = "Password Inbox"
    static let keyFileName = "inbox.key"
    static let hostSnapshotFileName = "host-passwords.sealed"
    static let hostSnapshotKeyName = "host-passwords.key"

    static func hostSnapshotFile(for app: WebAppConfig) -> URL {
        dataDir(of: app.id, hostDataDir: URL(fileURLWithPath: app.hostDataDir, isDirectory: true))
            .appendingPathComponent(hostSnapshotFileName)
    }

    static func hostSnapshotKeyFile(for app: WebAppConfig) -> URL {
        dataDir(of: app.id, hostDataDir: URL(fileURLWithPath: app.hostDataDir, isDirectory: true))
            .appendingPathComponent(hostSnapshotKeyName)
    }

    static let hostAutofillFileName = "host-autofill.sealed"
    static let hostAutofillKeyName = "host-autofill.key"

    static func hostAutofillFile(for app: WebAppConfig) -> URL {
        dataDir(of: app.id, hostDataDir: URL(fileURLWithPath: app.hostDataDir, isDirectory: true))
            .appendingPathComponent(hostAutofillFileName)
    }

    static func hostAutofillKeyFile(for app: WebAppConfig) -> URL {
        dataDir(of: app.id, hostDataDir: URL(fileURLWithPath: app.hostDataDir, isDirectory: true))
            .appendingPathComponent(hostAutofillKeyName)
    }

    /// The host profile an app's passwords and autofill come from: the one it was installed from,
    /// or for apps made before that was recorded, Tuff's first.
    static func hostProfile(of app: WebAppConfig) -> UUID? {
        app.profileID.flatMap(UUID.init(uuidString:))
            ?? firstProfile(hostDataDir: URL(fileURLWithPath: app.hostDataDir, isDirectory: true))
    }

    /// Writes a snapshot of `logins` and `never` for each installed web app, cut down to the app's
    /// site and the profile it was installed from, so ad-hoc web app bundles can still fill their
    /// own site's passwords while Tuff's vault key stays in the Keychain and off disk.
    static func syncHostSnapshots(logins: [SavedLogin], never: [NeverSave], hostDataDir: URL = Paths.appSupport, apps: [WebAppConfig]? = nil) {
        guard !WebAppMode.isActive else { return }
        for app in apps ?? Array(installedApps(hostDataDir: hostDataDir).values) {
            let folder = dataDir(of: app.id, hostDataDir: hostDataDir)
            let profile = hostProfile(of: app)
            let siteLogins = logins.filter { $0.profile == profile && belongs($0.origin, to: app) }
            let siteNever = never.filter { $0.applies(to: profile) && belongs($0.origin, to: app) }
            let vault = siteLogins.isEmpty && siteNever.isEmpty ? nil : PasswordStore.Vault(logins: siteLogins, never: siteNever)
            writeSnapshot(vault, file: folder.appendingPathComponent(hostSnapshotFileName),
                          keyFile: folder.appendingPathComponent(hostSnapshotKeyName), folder: folder, app: app)
        }
    }

    /// The same for addresses and cards: each installed app gets those of the profile it was
    /// installed from, which it reads (`AutofillStore(webApp:)`) when Tuff's key isn't on disk.
    static func syncAutofillSnapshots(addresses: [SavedAddress], cards: [SavedCard], hostDataDir: URL = Paths.appSupport, apps: [WebAppConfig]? = nil) {
        guard !WebAppMode.isActive else { return }
        for app in apps ?? Array(installedApps(hostDataDir: hostDataDir).values) {
            let folder = dataDir(of: app.id, hostDataDir: hostDataDir)
            let profile = hostProfile(of: app)
            let mine = AutofillStore.Vault(addresses: addresses.filter { $0.profile == profile }, cards: cards.filter { $0.profile == profile })
            let vault = mine.addresses.isEmpty && mine.cards.isEmpty ? nil : mine
            writeSnapshot(vault, file: folder.appendingPathComponent(hostAutofillFileName),
                          keyFile: folder.appendingPathComponent(hostAutofillKeyName), folder: folder, app: app)
        }
    }

    /// Seals `contents` into an app's snapshot file under the snapshot's own key (made if needed);
    /// with nothing to hold, the file goes.
    private static func writeSnapshot<Contents: Encodable>(_ contents: Contents?, file: URL, keyFile: URL, folder: URL, app: WebAppConfig) {
        let fm = FileManager.default
        guard let contents else {
            try? fm.removeItem(at: file)
            return
        }
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let key: SymmetricKey
            if let existing = try? Data(contentsOf: keyFile), existing.count == 32 {
                key = SymmetricKey(data: existing)
            } else {
                let made = SymmetricKey(size: .bits256)
                try made.withUnsafeBytes { Data($0) }.write(to: keyFile, options: .atomic)
                try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyFile.path)
                key = made
            }
            let data = try JSONEncoder().encode(contents)
            guard let sealed = try AES.GCM.seal(data, using: key).combined else { return }
            try sealed.write(to: file, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        } catch {
            NSLog("Tuff: couldn’t update \(file.lastPathComponent) for \(app.name): \(error.localizedDescription)")
        }
    }

    /// Writes every app's password and autofill snapshots from Tuff's vaults, when their keys are
    /// in the Keychain (otherwise apps read the vaults themselves). At launch and after an install.
    @MainActor
    static func refreshSnapshots(synchronously: Bool = false) {
        guard !WebAppMode.isActive else { return }
        let passwords = PasswordStore.shared, autofill = AutofillStore.shared
        let logins = passwords.logins, never = passwords.never
        let addresses = autofill.addresses, cards = autofill.cards
        let (withPasswords, withAutofill) = (passwords.usesKeychain, autofill.usesKeychain)
        let write: @Sendable () -> Void = {
            if withPasswords { syncHostSnapshots(logins: logins, never: never) }
            if withAutofill { syncAutofillSnapshots(addresses: addresses, cards: cards) }
        }
        if synchronously { write() } else { DispatchQueue.global(qos: .utility).async(execute: write) }
    }

    /// `<host folder>/Password Inbox`.
    static func inboxRoot(hostDataDir: URL) -> URL {
        hostDataDir.appendingPathComponent(inboxFolderName, isDirectory: true)
    }

    /// The distributed notification an app posts after writing an entry (no contents).
    static func notificationName(hostBundleID: String) -> Notification.Name {
        Notification.Name(hostBundleID + ".webAppPasswordInbox")
    }

    // MARK: In a web app

    /// The host profile whose passwords this app uses: the one it was installed from, or for apps
    /// made before that was recorded, Tuff's first.
    static let profileID: UUID? = WebAppMode.current.flatMap(hostProfile(of:))

    /// Tuff's first profile, read from its session file (read-only).
    static func firstProfile(hostDataDir: URL) -> UUID? {
        struct Session: Decodable {
            struct Profile: Decodable { var id: UUID }
            var profiles: [Profile]?
        }
        guard let data = try? Data(contentsOf: hostDataDir.appendingPathComponent("session.json")),
              let session = try? JSONDecoder().decode(Session.self, from: data) else { return nil }
        return session.profiles?.first?.id
    }

    /// Whether a login's site is the app's: the same site as its scope, by the Public Suffix List.
    static func belongs(_ origin: String, to app: WebAppConfig) -> Bool {
        guard let host = URL(string: origin)?.host(percentEncoded: false),
              let appHost = URL(string: app.scope)?.host(percentEncoded: false) ?? app.start?.host(percentEncoded: false) else { return false }
        return host == appHost || PublicSuffix.sameSite(host, appHost)
    }

    /// Hands a change to Tuff. Off the main thread; never touches Tuff's own files.
    static func send(_ entry: Entry, from app: WebAppConfig) {
        let root = inboxRoot(hostDataDir: URL(fileURLWithPath: app.hostDataDir, isDirectory: true))
        let folder = root.appendingPathComponent(app.id, isDirectory: true)
        queue.async {
            do {
                try write(entry, to: folder)
                DistributedNotificationCenter.default().postNotificationName(
                    notificationName(hostBundleID: app.hostBundleID), object: nil, userInfo: nil, deliverImmediately: true
                )
            } catch {
                NSLog("Tuff: couldn't hand a password to Tuff: \(error.localizedDescription)")
            }
        }
    }

    private static let queue = DispatchQueue(label: "tuff.webapp-password-inbox")

    /// Writes one entry into an app's inbox folder, making the folder and its key if needed.
    static func write(_ entry: Entry, to folder: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let key = try inboxKey(in: folder, create: true)
        let sealed = try AES.GCM.seal(JSONEncoder().encode(entry), using: key).combined ?? Data()
        let stamp = String(format: "%015.0f", Date().timeIntervalSince1970 * 1000)
        let file = folder.appendingPathComponent("\(stamp)-\(UUID().uuidString).sealed")
        try sealed.write(to: file, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    private static func inboxKey(in folder: URL, create: Bool) throws -> SymmetricKey {
        let file = folder.appendingPathComponent(keyFileName)
        if let data = try? Data(contentsOf: file), data.count == 32 { return SymmetricKey(data: data) }
        guard create, !FileManager.default.fileExists(atPath: file.path) else { throw CocoaError(.fileReadCorruptFile) }
        let key = SymmetricKey(size: .bits256)
        try key.withUnsafeBytes { Data($0) }.write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        return key
    }

    /// The entries of an inbox folder that open, oldest first, with their files.
    static func entries(in folder: URL) -> [(file: URL, entry: Entry?)] {
        let files = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "sealed" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard !files.isEmpty else { return [] }
        let key = try? inboxKey(in: folder, create: false)
        return files.map { file in
            guard let key, let data = try? Data(contentsOf: file), let box = try? AES.GCM.SealedBox(combined: data),
                  let plain = try? AES.GCM.open(box, using: key) else { return (file, nil) }
            return (file, try? JSONDecoder().decode(Entry.self, from: plain))
        }
    }

    /// This app's own entries Tuff hasn't taken in yet, to lay over what was read from Tuff.
    static func pendingEntries(of app: WebAppConfig) -> [Entry] {
        let folder = inboxRoot(hostDataDir: URL(fileURLWithPath: app.hostDataDir, isDirectory: true))
            .appendingPathComponent(app.id, isDirectory: true)
        return entries(in: folder).compactMap(\.entry)
    }

    // MARK: In Tuff

    private static var observer: NSObjectProtocol?

    /// Listens for apps' pings and takes in whatever is waiting. After launch, once the session
    /// (and with it the profiles) is back.
    @MainActor
    static func start() {
        guard !WebAppMode.isActive, observer == nil, let id = Bundle.main.bundleIdentifier else { return }
        observer = DistributedNotificationCenter.default().addObserver(
            forName: notificationName(hostBundleID: id), object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { takeIn() }
        }
        takeIn()
        refreshSnapshots()
    }

    /// Applies every app's waiting entries to Tuff's vault, and brings over the vaults apps
    /// kept before this. Also before a backup, so the backup has them.
    @MainActor
    static func takeIn(store: PasswordStore = .shared, hostDataDir: URL = Paths.appSupport,
                       profiles: [UUID]? = nil, isRunning: (String) -> Bool = isAppRunning) {
        guard !WebAppMode.isActive else { return }
        let known = profiles ?? BrowserState.shared.profiles.map(\.id)
        guard let fallback = known.first else { return }
        let installed = installedApps(hostDataDir: hostDataDir)
        func profile(_ id: UUID?) -> UUID? {
            guard let id else { return fallback }
            return known.contains(id) ? id : nil
        }

        let fm = FileManager.default
        let root = inboxRoot(hostDataDir: hostDataDir)
        for folder in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
            guard (try? folder.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { continue }
            var taken: [URL] = []
            var waiting = false
            for (file, entry) in entries(in: folder) {
                guard let entry else {
                    // Can't be opened (damaged, or its key is gone): keep it aside, out of the way.
                    try? fm.moveItem(at: file, to: file.appendingPathExtension("unreadable"))
                    continue
                }
                guard let owner = profile(entry.profile) else { continue }
                guard apply(entry, profile: owner, to: store) else { waiting = true; break }
                taken.append(file)
            }
            // Only once Tuff's vault is on disk with them.
            if !taken.isEmpty { store.flush() }
            for file in taken { try? fm.removeItem(at: file) }
            if waiting { return }
            // The folder and its key stay while the app is installed (it may be writing).
            let appID = folder.lastPathComponent
            let left = ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0 != keyFileName }
            if left.isEmpty, !installed.keys.contains(appID), !fm.fileExists(atPath: dataDir(of: appID, hostDataDir: hostDataDir).path) {
                try? fm.removeItem(at: folder)
            }
        }

        // Vaults apps kept themselves before they used Tuff's.
        let apps = hostDataDir.appendingPathComponent("Web Apps", isDirectory: true)
        for folder in (try? fm.contentsOfDirectory(at: apps, includingPropertiesForKeys: nil)) ?? [] {
            let vault = folder.appendingPathComponent("passwords.sealed")
            let key = folder.appendingPathComponent("passwords.key")
            guard fm.fileExists(atPath: vault.path) else { continue }
            let config = installed[folder.lastPathComponent]
            if let config, isRunning(config.bundleIdentifier) { continue }
            guard case let .opened(old, _, _) = PasswordStore.open(file: vault, keyFile: key) else { continue }
            guard let owner = profile(config?.profileID.flatMap(UUID.init(uuidString:))) else { continue }
            for login in old.logins {
                // The same login in Tuff, used since: its password is the newer one.
                if let mine = store.logins.first(where: { $0.origin == login.origin && $0.username == login.username && $0.profile == owner }),
                   (mine.lastUsed ?? mine.created) >= (login.lastUsed ?? login.created) { continue }
                let entry = Entry(kind: .save, origin: login.origin, username: login.username, password: login.password,
                                  totpSecret: login.totpSecret, profile: owner, date: login.lastUsed ?? login.created)
                guard apply(entry, profile: owner, to: store) else { return }
            }
            store.flush()
            try? fm.removeItem(at: vault)
            try? fm.removeItem(at: key)
        }
    }

    /// False when Tuff's vault can't be written just now (the entry waits).
    @MainActor
    private static func apply(_ entry: Entry, profile: UUID, to store: PasswordStore) -> Bool {
        guard store.canWrite else { return false }
        switch entry.kind {
        case .save:
            guard !entry.password.isEmpty else { return true }
            let existing = store.logins.first { $0.origin == entry.origin && $0.username == entry.username && $0.profile == profile }
            // Already there (taken in before, or saved in Tuff too): only a change counts.
            if let existing, existing.password == entry.password, entry.totpSecret == nil || existing.totpSecret == entry.totpSecret { return true }
            store.save(origin: entry.origin, username: entry.username, password: entry.password, profile: profile, totpSecret: entry.totpSecret)
        case .used:
            if let login = store.logins.first(where: { $0.origin == entry.origin && $0.username == entry.username && $0.profile == profile }),
               (login.lastUsed ?? .distantPast) < entry.date {
                store.markUsed(login.id)
            }
        case .never:
            store.neverSave(entry.origin, profile: profile)
        }
        return true
    }

    private static func isAppRunning(_ bundleID: String) -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty
    }

    /// The apps made from this data folder, by id (any build, any copy of Tuff).
    private static func installedApps(hostDataDir: URL) -> [String: WebAppConfig] {
        let configs = (try? FileManager.default.contentsOfDirectory(at: WebAppInstaller.folder, includingPropertiesForKeys: nil)) ?? []
        var result: [String: WebAppConfig] = [:]
        for url in configs where url.pathExtension == "app" {
            if let config = WebAppConfig.read(bundle: url), config.hostDataDir == hostDataDir.path { result[config.id] = config }
        }
        return result
    }

    private static func dataDir(of id: String, hostDataDir: URL) -> URL {
        hostDataDir.appendingPathComponent("Web Apps", isDirectory: true).appendingPathComponent(id, isDirectory: true)
    }
}
