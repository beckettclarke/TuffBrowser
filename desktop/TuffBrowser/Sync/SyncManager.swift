import AppKit
import CloudKit
import CryptoKit
import Observation

/// What can be synced, by Firefox Sync's collection names.
enum SyncKind: String, CaseIterable, Identifiable, Codable {
    case bookmarks, history, passwords, tabs, spaces
    case extensionStorage = "extension-storage"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .bookmarks: "Bookmarks"
        case .history: "History"
        case .passwords: "Passwords"
        case .tabs: "Open tabs"
        case .spaces: "Spaces"
        case .extensionStorage: "Extension settings"
        }
    }

    var detail: String {
        switch self {
        case .bookmarks: "Your bookmarks bar, and Firefox’s Bookmarks Menu, Other Bookmarks and Mobile Bookmarks."
        case .history: "Pages you visit. Clearing all history here doesn’t clear it on other devices."
        case .passwords: "Saved sign-ins, end-to-end encrypted with your account’s key."
        case .tabs: "See the tabs open on your other devices in the History menu, and let them see yours."
        case .spaces: "Your spaces, pinned tabs, folders and favorites, kept the same as Zen’s sidebar. Zen’s containers match profiles by name."
        case .extensionStorage: "Settings extensions save in storage.sync, kept in sync across your devices."
        }
    }

    /// `detail` for iCloud, which only other copies of Tuff share.
    var cloudDetail: String {
        switch self {
        case .bookmarks: "Everything in your bookmarks bar and its folders."
        case .history: "Pages you visit. Clearing all history here doesn’t clear it on other devices."
        case .passwords: "Saved sign-ins, end-to-end encrypted with a key only your iCloud Keychain has."
        case .tabs: detail
        case .spaces: "Your spaces, pinned tabs, folders and favorites. Profiles match by name."
        case .extensionStorage: detail
        }
    }

    var symbol: String {
        switch self {
        case .bookmarks: "star.fill"
        case .history: "clock.fill"
        case .passwords: "key.fill"
        case .tabs: "macwindow.on.rectangle"
        case .spaces: "sidebar.left"
        case .extensionStorage: "puzzlepiece.extension"
        }
    }

    /// The record format version Tuff writes (meta/global's engine versions).
    var version: Int {
        switch self {
        case .bookmarks: 2
        case .spaces: 3
        default: 1
        }
    }
}

/// Another device on the account and the tabs it has open.
struct SyncDevice: Identifiable, Equatable {
    struct OpenTab: Equatable {
        var title: String
        var url: URL
        var lastUsed: Date
    }

    let id: String
    var name: String
    /// "desktop", "mobile", "tablet"…
    var type: String
    var tabs: [OpenTab] = []

    var symbol: String {
        switch type {
        case "mobile", "phone": "iphone"
        case "tablet": "ipad"
        default: "laptopcomputer"
        }
    }
}

/// Another device on the account that takes sent tabs (Send Tab).
struct SendTarget: Identifiable, Equatable {
    let id: String
    var name: String
    var type: String
    /// Its key, as the device list has it (`SendTab.receiver`).
    var commandData: String
    var store = SyncManager.Store.mozilla

    var symbol: String {
        switch type {
        case "mobile", "phone": "iphone"
        case "tablet": "ipad"
        default: "laptopcomputer"
        }
    }
}

/// What sync keeps between launches besides the account: per-engine progress, the ID mapping
/// between Tuff's items and the server's, and the server's last-agreed copy of each bookmark and
/// password (sealed with the account, since that includes passwords).
struct SyncState: Codable {
    struct Engine: Codable {
        var syncID: String?
        /// Server time of the last change this device has seen.
        var lastSync: Double = 0
    }

    var profileID: UUID?
    /// A missing saved ID is a deleted profile, never a new, empty local replica.
    func syncProfile(available: [UUID], needsChoice: Bool) throws -> UUID? {
        if let profileID {
            guard available.contains(profileID) else { throw SyncError.chooseProfile }
            return profileID
        }
        if needsChoice && available.count != 1 { throw SyncError.chooseProfile }
        return available.first
    }

    /// This browser's record in the clients and tabs collections.
    var clientID = SyncGUID.make()
    var globalSyncID: String?
    var engines: [String: Engine] = [:]
    /// Each kind's switch; missing until the first sync decides it from the account.
    var enabled: [String: Bool] = [:]
    var lastSynced: Date?

    var bookmarkIDs: [UUID: String] = [:]
    /// GUID → the record's cleartext JSON.
    var bookmarkMirror: [String: String] = [:]

    var loginIDs: [UUID: String] = [:]
    var loginMirror: [String: String] = [:]

    /// Address → GUID.
    var historyGUIDs: [String: String] = [:]
    /// Address → the latest visit the server has (seconds).
    var historySynced: [String: Double] = [:]
    /// GUIDs of pages deleted here, still to delete on the server.
    var historyRemoved: [String] = []

    var tabsHash: String?
    var clientHash: String?
    var clientUploaded: Date?

    /// Sidebar sync (`SidebarSync`); optional so state saved before it existed still reads.
    var sidebar: SidebarSync.Memory?
    /// Sidebar sync includes open tabs, not only pinned ones (Zen's "Include unpinned tabs").
    var sidebarTabs: Bool?

    /// `extension-storage` (Firefox Sync's `storage.sync` collection): optional so older saved states still decode.
    var extensionStorageGUIDs: [String: String]?
    /// syncGUID -> cleartext JSON record last agreed with the server.
    var extensionStorageMirror: [String: String]?

    /// Records that didn't decrypt: collection → record ID → syncs that tried. `lastSync` stays
    /// before them so they're fetched again (with crypto/keys read afresh), until one has failed
    /// `SyncManager.maxDecryptTries` times and is taken to be broken.
    var undecryptable: [String: [String: Int]]?

    /// Resets the Sync engines whose local data files were replaced by a backup restore, keeping
    /// the GUID maps so the next sync performs a first-sync merge rather than uploading tombstones
    /// for items created after the backup was taken.
    mutating func resetForRestore(_ items: Set<BackupItem>) {
        if items.contains(.bookmarks) {
            bookmarkMirror = [:]
            engines[SyncKind.bookmarks.rawValue]?.lastSync = 0
        }
        if items.contains(.passwords) {
            loginMirror = [:]
            engines[SyncKind.passwords.rawValue]?.lastSync = 0
        }
        if items.contains(.spaces) {
            sidebar?.mirror = [:]
            sidebar?.local = [:]
            engines[SyncKind.spaces.rawValue]?.lastSync = 0
        }
        if items.contains(.history) {
            historyRemoved = []
            historySynced = [:]
            engines[SyncKind.history.rawValue]?.lastSync = 0
        }
        if items.contains(.extensions) {
            extensionStorageMirror = [:]
            engines[SyncKind.extensionStorage.rawValue]?.lastSync = 0
        }
    }
}

/// Syncing with iCloud, as kept between launches.
struct CloudAccountState: Codable, Equatable {
    /// iCloud's ID for the user in Tuff's container. Another one means another Apple Account.
    var userID: String
    /// iCloud was asked to push other devices' changes.
    var subscribed: Bool?
    /// The passwords key in iCloud Keychain (`CloudPasswordsKey`), to delete with the rest.
    var passwordsKey: String?
}

/// Syncs Tuff's bookmarks, history, passwords, open tabs and spaces through one of two stores, each
/// with a manager of its own (the user may turn on either or both): Firefox Sync, end-to-end encrypted on Mozilla's servers and shared
/// with Firefox, Zen and every other browser signed in to the same Mozilla account; or the user's own
/// iCloud (`CloudStorage`), shared with Tuff on their other Macs and iPhones. The records and the
/// merging are the same for both. iCloud needs no account made, is asked about everything in one
/// request, and pushes other devices' changes.
///
/// With both on, neither knows of the other's records: what one brings in, the other sees as a change
/// made here and passes on. So that a thing arriving both ways is one thing, they use the same ID
/// for it (`other`'s, or `SyncIDs`), and a change that came from the other store waits a while, to give
/// the device it was made on the time to send it there itself.
///
/// Syncs a little after launch, every ten minutes, when Tuff comes forward after a while, and
/// shortly after bookmarks, passwords or the sidebar change. One profile's bookmarks, history and
/// passwords sync (Settings → Sync); spaces sync for every profile.
@MainActor
@Observable
final class SyncManager {
    /// Firefox Sync.
    static let shared = SyncManager(.mozilla)
    static let icloud = SyncManager(.icloud)

    enum Store { case mozilla, icloud }

    let store: Store
    private var other: SyncManager { store == .mozilla ? .icloud : .shared }

    enum Status: Equatable {
        case idle
        case syncing
        case failed(String)
    }

    private(set) var account: MozillaAccountState?
    /// Set while Tuff syncs with iCloud (only ever `icloud`'s, as `account` is only `shared`'s).
    private(set) var cloud: CloudAccountState?
    /// The account syncs passwords, but iCloud Keychain hasn't brought their key here.
    private(set) var waitingForPasswordsKey = false
    private(set) var status: Status = .idle
    private(set) var lastSynced: Date?
    /// The sign-in tab finished and Tuff is setting the account up.
    private(set) var finishingSignIn = false
    /// The account's token was revoked (password changed, signed out from the web).
    private(set) var needsSignIn = false
    /// The other devices on the account, with their open tabs, newest first.
    private(set) var devices: [SyncDevice] = []
    /// Sync's saved state couldn't be read, so which profile syncs isn't known: nothing syncs
    /// until the user chooses one (Settings → Sync) rather than Tuff guessing.
    private(set) var needsProfile = false
    /// Bumped when the switches or profile change, so views re-read them.
    private(set) var revision = 0
    /// Devices a tab can be sent to (Send to Device).
    private(set) var sendTargets: [SendTarget] = []

    @ObservationIgnored private var state = SyncState()
    @ObservationIgnored private var signIn: MozillaAccount.SignIn?
    @ObservationIgnored private var signInTabID: UUID?
    @ObservationIgnored private var storage: (any SyncServer)?
    /// The iCloud account was checked against `cloud` since launch or since it last changed.
    @ObservationIgnored private var cloudChecked = false
    @ObservationIgnored private let cloudPushes = Debouncer(delay: 0.5, maximumWait: 3)
    @ObservationIgnored private let openTabChanges = Debouncer(delay: 6, maximumWait: 30)
    /// Mozilla's device IDs → client IDs, which are the same in both stores.
    @ObservationIgnored fileprivate private(set) var clientIDs: [String: String] = [:]
    /// Sent pages already opened, in case taking them off this device's record fails.
    @ObservationIgnored private var handledPages: Set<String> = []
    @ObservationIgnored private var limitsLoaded = false
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var started = false
    @ObservationIgnored private var running = false
    @ObservationIgnored private var runAgain = false
    /// Set while sync itself changes the stores, so those changes don't start another sync.
    @ObservationIgnored private var applying = false {
        didSet { if !applying { lastApplied = Date() } }
    }
    @ObservationIgnored private var lastApplied = Date.distantPast
    /// iCloud pushes what other devices change, so changes here go there quickly too.
    @ObservationIgnored private let changes: Debouncer
    /// For changes `other` brought in.
    @ObservationIgnored private let relayedChanges: Debouncer
    @ObservationIgnored private var sidebarCache: [String: SidebarSync.Record]?
    /// Device IDs → names, for "Opened a tab from …".
    @ObservationIgnored private var deviceNames: [String: String] = [:]
    @ObservationIgnored private var commandTimer: Timer?
    @ObservationIgnored private var receiving = false
    @ObservationIgnored private let vault = SealedFolder(folder: Paths.appSupport.appendingPathComponent("Sync", isDirectory: true))
    nonisolated private static let stateWriter = DispatchQueue(label: "Tuff.Sync.state", qos: .utility)

    nonisolated private static let accountFile = "account.sealed"
    nonisolated private static let cloudFile = "icloud.sealed"
    nonisolated private static let stateFiles: [Store: String] = [.mozilla: "state.sealed", .icloud: "icloud-state.sealed"]
    nonisolated private static let cursorsFile = "icloud-cursors.sealed"
    /// Clients and tabs records expire after three weeks without a refresh, as Firefox's do.
    private static let recordTTL = 21 * 24 * 3600

    private init(_ store: Store) {
        self.store = store
        changes = store == .mozilla ? Debouncer(delay: 15) : Debouncer(delay: 2, maximumWait: 10)
        relayedChanges = store == .mozilla ? Debouncer(delay: 45, maximumWait: 180) : Debouncer(delay: 8, maximumWait: 30)
    }

    private var stateFile: String { Self.stateFiles[store]! }

    /// Resets the Sync engines whose backing files were replaced by a backup restore, before
    /// `start()` loads `state.sealed`.
    nonisolated static func resetForRestore(
        _ items: Set<BackupItem>,
        folder: URL = Paths.appSupport.appendingPathComponent("Sync", isDirectory: true)
    ) {
        let vault = SealedFolder(folder: folder)
        for file in stateFiles.values {
            guard let data = vault.read(file),
                  var saved = try? JSONDecoder().decode(SyncState.self, from: data) else { continue }
            saved.resetForRestore(items)
            if let encoded = try? JSONEncoder().encode(saved) { vault.write(encoded, to: file) }
        }
    }

    // MARK: Lifecycle

    /// At launch: syncs soon, then on a timer, when Tuff comes forward, and after local changes.
    func start() {
        guard !started, NSClassFromString("XCTestCase") == nil else { return }
        started = true
        let center = NotificationCenter.default
        for name in [BookmarkStore.didChange, PasswordStore.didChange, ExtensionSyncStorage.didChange] {
            center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { self.localChanged() }
            }
        }
        center.addObserver(forName: HistoryStore.pagesRemoved, object: nil, queue: .main) { note in
            let urls = note.userInfo?["urls"] as? [URL] ?? []
            let profile = note.userInfo?["profileID"] as? UUID
            MainActor.assumeIsolated { self.historyRemoved(urls, profile: profile) }
        }
        center.addObserver(forName: HistoryStore.visitsRemoved, object: nil, queue: .main) { note in
            let urls = note.userInfo?["urls"] as? [URL] ?? []
            let profile = note.userInfo?["profileID"] as? UUID
            MainActor.assumeIsolated { self.historyTrimmed(urls, profile: profile) }
        }
        center.addObserver(forName: BrowserState.didSave, object: BrowserState.shared, queue: .main) { note in
            MainActor.assumeIsolated { self.sidebarSaved(dirty: note.userInfo?["sidebar"] as? Bool ?? true) }
        }
        center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                let manager = self
                manager.startCommandTimerIfNeeded()
                let wait: TimeInterval = manager.cloud == nil ? 5 * 60 : 15
                if (manager.lastSynced ?? .distantPast).timeIntervalSinceNow < -wait { manager.syncNow() } else { manager.receiveTabs() }
            }
        }
        center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { self.stopCommandTimer() }
        }
        if store == .icloud {
            center.addObserver(forName: .CKAccountChanged, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    self.cloudChecked = false
                    self.remoteChanged()
                }
            }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 10 * 60, repeats: true) { _ in
            MainActor.assumeIsolated { self.syncNow() }
        }
        timer?.tolerance = 90
        // Mozilla would push sent tabs to Firefox; Tuff asks for them every couple of minutes
        // while active (`didBecomeActive` catches up when Tuff comes back to the foreground).
        if NSApp.isActive { startCommandTimerIfNeeded() }
        let vault = vault, store = store, file = stateFile
        Task.detached(priority: .userInitiated) {
            let account = store != .mozilla ? nil : vault.read(Self.accountFile).flatMap { try? JSONDecoder().decode(MozillaAccountState.self, from: $0) }
            // A build that can't use iCloud leaves its sync as it is, for one that can.
            let cloud = store == .icloud && TuffCloud.isAvailable
                ? vault.read(Self.cloudFile).flatMap { try? JSONDecoder().decode(CloudAccountState.self, from: $0) } : nil
            let signedIn = account != nil || cloud != nil
            let state = signedIn ? vault.read(file).flatMap { try? JSONDecoder().decode(SyncState.self, from: $0) } : nil
            // There but unreadable: kept aside, and the user picks the profile again.
            let stateFile = vault.folder.appendingPathComponent(file)
            let stateLost = signedIn && state == nil && FileManager.default.fileExists(atPath: stateFile.path)
            if stateLost { DataFile.setAside(stateFile, keepingOriginal: true) }
            await MainActor.run {
                guard !self.isSignedIn, signedIn else { return }
                self.account = account
                self.cloud = cloud
                if let state { self.state = state }
                self.needsProfile = stateLost
                if !self.freshMerges.isEmpty {
                    self.state.resetForRestore(self.freshMerges)
                    self.saveState()
                }
                self.lastSynced = self.state.lastSynced
                self.revision += 1
                if cloud != nil { NSApp.registerForRemoteNotifications() }
                DispatchQueue.main.asyncAfter(deadline: .now() + (cloud == nil ? 4 : 1.5)) { self.syncNow() }
            }
        }
    }

    /// Kinds whose local file couldn't be read this launch (`DataFile.reportDamage`).
    @ObservationIgnored private var freshMerges: Set<BackupItem> = []

    /// A local file of `item` couldn't be read in full, so Tuff has less of it than the account
    /// does. Its next sync merges as if for the first time (as after a restore), so the gap is
    /// never uploaded as deletions and the account's copy comes back.
    func localDataUnreadable(_ item: BackupItem) {
        freshMerges.insert(item)
        // Written before going on (a rare path), so it holds even if Tuff quits straight away:
        // the store saves its smaller copy soon, and a sync from the old state would then
        // upload the difference as deletions.
        if isSignedIn {
            state.resetForRestore([item])
            let snapshot = state
            let vault = vault, file = stateFile
            Self.stateWriter.sync {
                if let data = try? JSONEncoder().encode(snapshot) { vault.write(data, to: file) }
            }
        } else {
            // Not read yet (or signed out): on disk, and again once it is read (`start`).
            Self.stateWriter.sync { Self.resetForRestore([item]) }
        }
    }

    private func startCommandTimerIfNeeded() {
        guard commandTimer == nil else { return }
        let t = Timer.scheduledTimer(withTimeInterval: 2 * 60, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard NSApp.isActive else { return }
                // iCloud's pushes are only a promise; asking it costs one small request.
                if self.cloud != nil { self.syncNow() } else { self.receiveTabs() }
            }
        }
        t.tolerance = 20
        commandTimer = t
    }

    private func stopCommandTimer() {
        commandTimer?.invalidate()
        commandTimer = nil
    }

    private func localChanged() {
        guard isSignedIn, !applying else { return }
        let relayed = other.isSignedIn && (other.applying || other.lastApplied.timeIntervalSinceNow > -5)
        (relayed ? relayedChanges : changes).schedule { self.syncNow() }
    }

    /// iCloud says another device changed something.
    func remoteChanged() {
        guard cloud != nil else { return }
        cloudPushes.schedule { self.syncNow() }
    }

    /// With iCloud, the tabs open here show on other devices within seconds, not at the next timed sync.
    private func openTabsMayHaveChanged() {
        guard cloud != nil, !applying, isEnabled(.tabs) else { return }
        openTabChanges.schedule {
            let sync = self
            guard sync.cloud != nil, let profile = sync.state.profileID,
                  Self.tabsHash(Self.openTabs(in: BrowserState.all, profile: profile)) != sync.state.tabsHash else { return }
            sync.syncNow()
        }
    }

    /// The session was saved: syncs soon if the sidebar is different from the last sync.
    private func sidebarSaved(dirty: Bool) {
        openTabsMayHaveChanged()
        guard dirty, isSignedIn, !applying, isEnabled(.spaces), !skipped.contains(.spaces), let memory = state.sidebar,
              !memory.mirror.isEmpty, let profile = state.profileID else { return }
        let snapshot = WindowSidebars().snapshot
        let options = sidebarOptions(profile)
        let cached = sidebarCache
        let previous = memory.local
        Task.detached(priority: .utility) {
            var memory = memory
            let remote = cached?.count == memory.mirror.count ? cached! : memory.mirror.compactMapValues { text in
                (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? SidebarSync.Record
            }
            let local = SidebarSync.project(snapshot, remote: remote, memory: &memory, options: options)
            let digests = local.compactMapValues { SidebarSync.digest($0) }
            if digests != previous {
                await MainActor.run { self.localChanged() }
            }
        }
    }

    private func historyRemoved(_ urls: [URL], profile: UUID?) {
        guard isSignedIn, !applying, profile == state.profileID, isEnabled(.history) else { return }
        let guids = urls.compactMap { state.historyGUIDs[$0.absoluteString] }
        guard !guids.isEmpty else { return }
        state.historyRemoved += guids
        for url in urls {
            state.historyGUIDs[url.absoluteString] = nil
            state.historySynced[url.absoluteString] = nil
        }
        saveState()
        localChanged()
    }

    /// Pages that lost some visits are sent again with the visits they have left. (Other
    /// devices merge visits, so they keep theirs, as with Firefox.)
    private func historyTrimmed(_ urls: [URL], profile: UUID?) {
        guard isSignedIn, !applying, profile == state.profileID, isEnabled(.history) else { return }
        let known = urls.map(\.absoluteString).filter { state.historyGUIDs[$0] != nil }
        guard !known.isEmpty else { return }
        for address in known { state.historySynced[address] = 0 }
        saveState()
        localChanged()
    }

    // MARK: Settings

    var isSignedIn: Bool { account != nil || cloud != nil }

    func isEnabled(_ kind: SyncKind) -> Bool {
        _ = revision
        return state.enabled[kind.rawValue] ?? true
    }

    func setEnabled(_ kind: SyncKind, _ on: Bool) {
        guard isEnabled(kind) != on else { return }
        state.enabled[kind.rawValue] = on
        if !on, kind == .tabs { devices = [] }
        revision += 1
        saveState()
        if on { syncNow() }
    }

    /// Sidebar sync carries each space's open tabs too, not only pinned tabs and favourites.
    var includesOpenTabs: Bool {
        get {
            _ = revision
            return state.sidebarTabs ?? false
        }
        set {
            guard newValue != includesOpenTabs else { return }
            state.sidebarTabs = newValue
            // Records that were only passed along are Tuff's to show now (or the other way
            // round): go through everything again, as on a first sync.
            reset(.spaces)
            revision += 1
            saveState()
            syncNow()
        }
    }

    /// The profile whose bookmarks and history sync.
    var profileID: UUID? {
        get {
            _ = revision
            return state.profileID
        }
        set {
            guard newValue != state.profileID else { return }
            state.profileID = newValue
            needsProfile = false
            // Another profile's items are new to the account: merge them in from scratch.
            for kind in SyncKind.allCases where kind != .passwords && kind != .extensionStorage { reset(kind) }
            state.bookmarkIDs = [:]
            state.historyGUIDs = [:]
            revision += 1
            saveState()
            syncNow()
        }
    }

    // MARK: Signing in

    /// Opens Mozilla's sign-in page in a new tab of the browser window.
    func beginSignIn() {
        let request = MozillaAccount.SignIn()
        signIn = request
        AppDelegate.shared?.showMainWindow()
        let tab = BrowserState.shared.newTab(url: request.url)
        signInTabID = tab.id
    }

    /// Test helper: sets up a pending sign-in associated with `tabID`.
    func prepareSignInForTesting(_ request: MozillaAccount.SignIn, tabID: UUID) {
        signIn = request
        signInTabID = tabID
    }

    var hasPendingSignIn: Bool { signIn != nil }

    /// The sign-in page finished: takes the redirect (which never loads), closes its tab and
    /// sets up the account. False for any other address or any tab other than the sign-in tab.
    func handleRedirect(_ url: URL, from tab: Tab?) -> Bool {
        guard MozillaAccount.isRedirect(url), let request = signIn else { return false }
        if let expectedTabID = signInTabID, tab?.id != expectedTabID { return false }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let returnedState = query.first { $0.name == "state" }?.value
        guard returnedState == request.state else { return false }
        signIn = nil
        signInTabID = nil
        if let tab { DispatchQueue.main.async { tab.browser?.close(tab, force: true) } }
        finishingSignIn = true
        status = .idle
        let settingsWasOpen = AppDelegate.shared?.visibleSettingsWindow != nil
        Task { @MainActor in
            do {
                let account = try await MozillaAccount.finish(request, redirect: url)
                self.finishingSignIn = false
                self.signedIn(account)
                BrowserState.shared.show(Toast(symbol: "arrow.triangle.2.circlepath", text: account.email.isEmpty ? "Signed in · Syncing" : "Signed in as \(account.email)"))
                if settingsWasOpen { AppDelegate.shared?.showSettings(tab: .sync) }
            } catch {
                self.status = .failed(error.localizedDescription)
                BrowserState.shared.show(Toast(symbol: "exclamationmark.triangle.fill", text: "Couldn’t sign in to sync"))
                AppDelegate.shared?.showSettings(tab: .sync)
            }
            self.finishingSignIn = false
        }
        return true
    }

    private func signedIn(_ new: MozillaAccountState) {
        let sameAccount = account?.uid != nil && account?.uid == new.uid
        account = new
        needsSignIn = false
        storage = nil
        limitsLoaded = false
        if !sameAccount {
            // A different account (or the first): start over, keeping the switches.
            let enabled = state.enabled
            state = SyncState()
            state.enabled = enabled
            adoptChoices()
            sidebarCache = nil
            lastSynced = nil
            needsProfile = false
        }
        // Signing in again after the saved state was lost still waits for the user's choice.
        if state.profileID == nil, !needsProfile { state.profileID = BrowserState.shared.profiles.first?.id }
        saveAccount()
        saveState()
        revision += 1
        syncNow()
    }

    #if DEBUG
    /// Signs in to `scripts/fake-sync-server.py` with its fixed key, without the web sign-in.
    func debugSignIn(syncKey: String) {
        signedIn(MozillaAccountState(uid: "debug", email: "sync@example.com", refreshToken: "debug", syncKey: syncKey, keyID: "1-debug"))
    }
    #endif

    // MARK: iCloud

    /// Starts syncing with the iCloud account this Mac is signed in to. What's here and what's there are
    /// merged. Syncing with a Mozilla account goes on as it was.
    func turnOnCloud() {
        guard store == .icloud, TuffCloud.isAvailable, cloud == nil, !finishingSignIn else { return }
        finishingSignIn = true
        status = .idle
        Task { @MainActor in
            defer { finishingSignIn = false }
            do {
                let userID = try await TuffCloud.userID()
                await finishRunning()
                state = SyncState()
                sidebarCache = nil
                needsProfile = false
                adoptChoices()
                state.profileID = state.profileID ?? BrowserState.shared.profiles.first?.id
                cloud = CloudAccountState(userID: userID)
                cloudChecked = true
                storage = nil
                saveCloud()
                saveState()
                revision += 1
                NSApp.registerForRemoteNotifications()
                finishingSignIn = false
                syncNow()
            } catch {
                status = .failed(error.localizedDescription)
            }
        }
    }

    /// Deletes what Tuff keeps in iCloud and stops syncing with it, here and (once they notice) on
    /// every other device. What's on them stays.
    func deleteCloudData() async throws {
        guard let cloud, let storage = server() as? CloudStorage else { return }
        try await storage.deleteEverything()
        if let key = cloud.passwordsKey { CloudPasswordsKey.remove(key) }
        signOut()
    }

    /// Waits for a sync that's under way: what it still writes down belongs to the account it began with.
    /// `finishingSignIn` keeps the next one from starting.
    private func finishRunning() async {
        while running { try? await Task.sleep(for: .milliseconds(100)) }
    }

    private func saveCloud() {
        guard let cloud else { return }
        let vault = vault
        Self.stateWriter.async {
            guard let data = try? JSONEncoder().encode(cloud) else { return }
            vault.write(data, to: Self.cloudFile)
        }
    }

    /// Makes sure iCloud is still signed in to the account Tuff synced with, and that it pushes.
    private func checkCloud() async throws {
        guard let expected = cloud?.userID, !cloudChecked || cloud?.subscribed != true else { return }
        guard try await TuffCloud.userID() == expected else { throw SyncError.cloudAccountChanged }
        cloudChecked = true
        guard cloud?.subscribed != true else { return }
        do {
            try await TuffCloud.subscribe()
            cloud?.subscribed = true
            saveCloud()
        } catch {
            // Syncing works without; it's asked for again next time.
            NSLog("Tuff: iCloud push: \(error.localizedDescription)")
        }
    }

    /// The store the signed-in account syncs with.
    private func server() -> (any SyncServer)? {
        if let storage { return storage }
        if let account {
            storage = SyncStorage(account: account)
        } else if cloud != nil {
            let vault = vault
            let cursors = Self.stateWriter.sync { vault.read(Self.cursorsFile) }
                .flatMap { try? JSONDecoder().decode([String: [CloudStorage.Cursor]].self, from: $0) }
            storage = CloudStorage(database: CloudKitDatabase(), device: state.clientID, cursors: cursors ?? [:]) { cursors in
                Self.stateWriter.async {
                    // One last write from a sync that was turned off meanwhile isn't kept.
                    guard FileManager.default.fileExists(atPath: vault.folder.appendingPathComponent(Self.cloudFile).path),
                          let data = try? JSONEncoder().encode(cursors) else { return }
                    vault.write(data, to: Self.cursorsFile)
                }
            }
        }
        return storage
    }

    /// Forgets the account on this Mac and takes this browser off its device list. What was
    /// synced stays.
    func signOut() {
        if let account { Task { await MozillaAccount.signOut(account) } }
        if let storage = storage as? CloudStorage { Task { await storage.removeDevice() } }
        account = nil
        cloud = nil
        cloudChecked = false
        waitingForPasswordsKey = false
        storage = nil
        signIn = nil
        signInTabID = nil
        state = SyncState()
        sidebarCache = nil
        lastSynced = nil
        devices = []
        sendTargets = []
        status = .idle
        needsSignIn = false
        needsProfile = false
        Self.stateWriter.sync {
            vault.remove(Self.accountFile)
            vault.remove(Self.cloudFile)
            vault.remove(Self.cursorsFile)
            vault.remove(stateFile)
        }
        revision += 1
    }

    // Keep the missing ID on disk so relaunching cannot silently select a different profile.
    func profileDeleted(_ id: UUID) {
        guard state.profileID == id else { return }
        needsProfile = true
        status = .failed(SyncError.chooseProfile.localizedDescription)
    }

    /// A profile can disappear or change while a fetch or merge is suspended.
    private func checkProfile(_ id: UUID) throws {
        guard state.profileID == id, !needsProfile,
              BrowserState.shared.profiles.contains(where: { $0.id == id && !$0.isPrivate })
        else { throw SyncError.chooseProfile }
    }

    // MARK: Syncing

    func syncNow() {
        guard isSignedIn, !needsSignIn, !finishingSignIn else { return }
        if running {
            runAgain = true
            return
        }
        running = true
        Task { @MainActor in
            repeat {
                runAgain = false
                status = .syncing
                do {
                    try await run()
                    status = .idle
                    state.lastSynced = Date()
                    lastSynced = state.lastSynced
                } catch SyncError.conflict {
                    // Someone else was writing; go again in a moment.
                    status = .idle
                    DispatchQueue.main.asyncAfter(deadline: .now() + (cloud == nil ? 20 : 4)) { self.syncNow() }
                } catch SyncError.cloudKeysReset {
                    // Nobody can read what's there any more: this device's copy takes its place.
                    status = .idle
                    if let storage = storage as? CloudStorage, (try? await storage.deleteEverything()) != nil {
                        state.globalSyncID = nil
                        runAgain = true
                    } else {
                        status = .failed(SyncError.cloudKeysReset.localizedDescription)
                    }
                } catch let error as SyncError where error.endsCloudSync {
                    if cloud != nil { signOut() }
                    status = .failed(error.localizedDescription)
                } catch SyncError.cloud(let message, let wait) {
                    status = .failed(message)
                    if let wait { DispatchQueue.main.asyncAfter(deadline: .now() + min(max(wait, 5), 600)) { self.syncNow() } }
                } catch SyncError.signedOut {
                    needsSignIn = true
                    status = .failed(SyncError.signedOut.localizedDescription)
                } catch {
                    status = .failed(error.localizedDescription)
                }
                saveState()
            } while runAgain && isSignedIn && !needsSignIn && !finishingSignIn
            running = false
        }
    }

    private func saveState() {
        guard isSignedIn else { return }
        let snapshot = state
        let vault = vault, file = stateFile
        Self.stateWriter.async {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            vault.write(data, to: file)
        }
    }

    /// Everything one sync does.
    private func run() async throws {
        guard let storage = server() else { return }
        if cloud != nil { try await checkCloud() }
        if !limitsLoaded {
            await storage.loadLimits()
            limitsLoaded = true
        }
        var positions: [String: Double] = [:]
        for kind in SyncKind.allCases where isEnabled(kind) { positions[kind.rawValue] = engine(kind).lastSync }
        let info = try await storage.collections(since: positions)
        let (keys, prepared) = try await prepare(storage)
        let session = Session(storage: storage, keys: keys, info: info)

        await refreshSendTab()
        let clients = try await syncClients(session)
        let browser = BrowserState.shared
        guard browser.restored, isSignedIn else { return }
        let profile: UUID
        do {
            guard let id = try state.syncProfile(available: browser.profiles.filter { !$0.isPrivate }.map(\.id),
                                                 needsChoice: needsProfile) else { return }
            profile = id
        } catch {
            needsProfile = true
            throw error
        }
        if state.profileID != profile {
            state.profileID = profile
            revision += 1
        }
        needsProfile = false
        uploadFailures = 0
        for kind in SyncKind.allCases where prepared.contains(kind) && isEnabled(kind) && !skipped.contains(kind) {
            try checkProfile(profile)
            switch kind {
            case .bookmarks: try await syncBookmarks(session, profile: profile)
            case .history: try await syncHistory(session, profile: profile)
            case .passwords: try await syncPasswords(session)
            case .tabs: try await syncTabs(session, profile: profile, clients: clients)
            case .spaces: try await syncSpaces(session, profile: profile)
            case .extensionStorage: try await syncExtensionStorage(session)
            }
            saveState()
        }
        if uploadFailures > 0 { throw SyncError.partialUpload(uploadFailures) }
    }

    /// Records the server didn't take during this run; reported once every engine has had its turn.
    private var uploadFailures = 0

    /// Uploads, counting the records that didn't make it.
    private func uploadCounted(_ session: Session, _ collection: String, _ uploads: [SyncUpload], since lastSync: Double) async throws -> SyncStorage.UploadResult {
        let result = try await session.storage.upload(collection, uploads, ifUnmodifiedSince: Self.since(lastSync))
        uploadFailures += result.failed.count
        return result
    }

    /// The keys that open each collection, from crypto/keys. With iCloud only passwords have one;
    /// the rest is left to iCloud's own encryption.
    struct Keys {
        var fallback: SyncKeyBundle?
        var collections: [String: SyncKeyBundle] = [:]
        func bundle(for collection: String) -> SyncKeyBundle? { collections[collection] ?? fallback }
    }

    private struct Session {
        let storage: any SyncServer
        let keys: Keys
        let info: [String: Double]

        struct Outgoing {
            let id: String
            let cleartext: [String: Any]
            var sortindex: Int?
            var ttl: Int?
        }

        nonisolated func decrypt(_ record: SyncRecord, _ collection: String) -> [String: Any]? {
            let bundle = keys.bundle(for: collection)
            guard let data = bundle == nil ? Data(record.payload.utf8) : try? bundle?.decrypt(record.payload) else { return nil }
            return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        }

        nonisolated func decrypted(_ records: [SyncRecord], _ collection: String) async -> [String: [String: Any]] {
            await Task.detached(priority: .userInitiated) {
                var objects: [String: [String: Any]] = [:]
                for record in records {
                    if let object = decrypt(record, collection) { objects[record.id] = object }
                }
                return objects
            }.value
        }

        nonisolated func encrypt(_ cleartext: [String: Any], _ collection: String) throws -> String {
            let data = try JSONSerialization.data(withJSONObject: cleartext)
            return try keys.bundle(for: collection)?.encrypt(data) ?? String(decoding: data, as: UTF8.self)
        }

        nonisolated func encrypted(_ cleartext: [String: Any], _ collection: String) async throws -> String {
            try await Task.detached(priority: .userInitiated) { try encrypt(cleartext, collection) }.value
        }

        nonisolated func encrypted(_ outgoing: [Outgoing], _ collection: String) async throws -> [SyncUpload] {
            try await Task.detached(priority: .userInitiated) {
                try outgoing.map {
                    SyncUpload(id: $0.id, payload: try encrypt($0.cleartext, collection), sortindex: $0.sortindex, ttl: $0.ttl)
                }
            }.value
        }
    }

    /// Kinds the account stores in a newer format than Tuff writes; left alone.
    @ObservationIgnored private var skipped: Set<SyncKind> = []

    // MARK: meta/global and crypto/keys

    /// Reads (or, for an account that has never synced, creates) meta/global and crypto/keys,
    /// starts over any kind another device reset, and adds the kinds this device syncs that the
    /// account doesn't have yet.
    private func prepare(_ storage: any SyncServer) async throws -> (Keys, Set<SyncKind>) {
        // iCloud has no account key, and so no crypto/keys.
        let syncKey = self.syncKey
        if cloud == nil, syncKey == nil { throw SyncError.wrongKey }
        waitingForPasswordsKey = false
        guard let metaRecord = try await storage.record("meta", "global") else {
            // It was there before: deleted on purpose, and not to be put back without asking.
            if cloud != nil, state.globalSyncID != nil { throw SyncError.cloudDeleted }
            return try await freshStart(storage, syncKey: syncKey)
        }
        guard var meta = (try? JSONSerialization.jsonObject(with: Data(metaRecord.payload.utf8))) as? [String: Any] else {
            throw SyncError.badRecord
        }
        let version = (meta["storageVersion"] as? NSNumber)?.intValue ?? 0
        if version > 5 { throw SyncError.newerStorage }
        if version < 5 { return try await freshStart(storage, syncKey: syncKey) }
        var keys = Keys()
        if let syncKey {
            guard let keysRecord = try await storage.record("crypto", "keys") else {
                return try await freshStart(storage, syncKey: syncKey)
            }
            keys = try await Task.detached(priority: .userInitiated) {
                try Self.keys(from: keysRecord, syncKey: syncKey)
            }.value
        }

        let syncID = meta["syncID"] as? String
        if syncID != state.globalSyncID {
            // The account was started over somewhere: everything is new again.
            for kind in SyncKind.allCases { reset(kind) }
            state.globalSyncID = syncID
        }

        var engines = meta["engines"] as? [String: Any] ?? [:]
        var declined = meta["declined"] as? [String] ?? []
        var changed = false
        var prepared: Set<SyncKind> = []
        skipped = []
        for kind in SyncKind.allCases {
            // The first time, follow what the account's other devices chose.
            if state.enabled[kind.rawValue] == nil { state.enabled[kind.rawValue] = !declined.contains(kind.rawValue) }
            guard isEnabled(kind) else { continue }
            if cloud != nil, kind == .passwords {
                let known = meta["passwordsKey"] as? String
                guard let bundle = cloudPasswordsKey(in: &meta) else { continue }
                keys.collections[kind.rawValue] = bundle
                if known == nil { changed = true }
            }
            if let entry = engines[kind.rawValue] as? [String: Any] {
                if ((entry["version"] as? NSNumber)?.intValue ?? 0) > kind.version {
                    skipped.insert(kind)
                    continue
                }
                let engineID = entry["syncID"] as? String
                if engineID != state.engines[kind.rawValue]?.syncID {
                    reset(kind)
                    state.engines[kind.rawValue] = SyncState.Engine(syncID: engineID)
                }
            } else {
                let engineID = SyncGUID.make()
                engines[kind.rawValue] = ["version": kind.version, "syncID": engineID]
                declined.removeAll { $0 == kind.rawValue }
                reset(kind)
                state.engines[kind.rawValue] = SyncState.Engine(syncID: engineID)
                changed = true
            }
            prepared.insert(kind)
        }
        if engines["clients"] == nil {
            engines["clients"] = ["version": 1, "syncID": SyncGUID.make()]
            changed = true
        }
        if changed {
            meta["engines"] = engines
            meta["declined"] = declined
            let payload = String(decoding: try JSONSerialization.data(withJSONObject: meta), as: UTF8.self)
            try await storage.put("meta", SyncUpload(id: "global", payload: payload), ifUnmodifiedSince: metaRecord.modified)
        }
        revision += 1
        return (keys, prepared)
    }

    /// The key passwords are encrypted with in iCloud, made now if the account has none yet. Nil until
    /// iCloud Keychain brings it here: passwords wait, and the rest syncs.
    private func cloudPasswordsKey(in meta: inout [String: Any]) -> SyncKeyBundle? {
        var bundle: SyncKeyBundle?
        if let id = meta["passwordsKey"] as? String {
            bundle = CloudPasswordsKey.load(id)
            // One made here while another device set the account up first: nothing uses it.
            if let unused = cloud?.passwordsKey, unused != id { CloudPasswordsKey.remove(unused) }
        } else if let id = cloud?.passwordsKey, let key = CloudPasswordsKey.load(id) {
            // Made by a sync that then failed.
            meta["passwordsKey"] = id
            bundle = key
        } else if let made = CloudPasswordsKey.make() {
            meta["passwordsKey"] = made.id
            bundle = made.key
        }
        waitingForPasswordsKey = bundle == nil
        if let id = meta["passwordsKey"] as? String, cloud?.passwordsKey != id {
            cloud?.passwordsKey = id
            saveCloud()
        }
        return bundle
    }

    nonisolated private static func keys(from record: SyncRecord, syncKey: SyncKeyBundle) throws -> Keys {
        let data = try syncKey.decrypt(record.payload)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let fallback = (object["default"] as? [Any]).flatMap(SyncKeyBundle.init(base64Pair:)) else { throw SyncError.badRecord }
        var keys = Keys(fallback: fallback)
        for (name, pair) in object["collections"] as? [String: Any] ?? [:] {
            if let bundle = (pair as? [Any]).flatMap(SyncKeyBundle.init(base64Pair:)) { keys.collections[name] = bundle }
        }
        return keys
    }

    /// An account with nothing usable on the server: clears it, then sets it up with new keys. In iCloud
    /// there's nothing to clear, and if two devices do this at once, the second gets `.conflict`.
    private func freshStart(_ storage: any SyncServer, syncKey: SyncKeyBundle?) async throws -> (Keys, Set<SyncKind>) {
        var keys = Keys()
        if let syncKey, let server = storage as? SyncStorage {
            try await server.wipe()
            let fallback = SyncKeyBundle.random()
            keys.fallback = fallback
            let keysPayload = try await Task.detached(priority: .userInitiated) {
                try syncKey.encrypt(JSONSerialization.data(withJSONObject: [
                    "id": "keys", "collection": "crypto", "default": fallback.base64Pair, "collections": [String: Any](),
                ]))
            }.value
            try await storage.put("crypto", SyncUpload(id: "keys", payload: keysPayload))
        }

        var meta: [String: Any] = [:]
        let syncID = SyncGUID.make()
        var engines: [String: Any] = ["clients": ["version": 1, "syncID": SyncGUID.make()]]
        var declined: [String] = []
        var prepared: Set<SyncKind> = []
        for kind in SyncKind.allCases {
            reset(kind)
            if isEnabled(kind) {
                if cloud != nil, kind == .passwords {
                    guard let bundle = cloudPasswordsKey(in: &meta) else { continue }
                    keys.collections[kind.rawValue] = bundle
                }
                let engineID = SyncGUID.make()
                engines[kind.rawValue] = ["version": kind.version, "syncID": engineID]
                state.engines[kind.rawValue] = SyncState.Engine(syncID: engineID)
                state.enabled[kind.rawValue] = true
                prepared.insert(kind)
            } else {
                declined.append(kind.rawValue)
            }
        }
        meta.merge(["syncID": syncID, "storageVersion": 5, "engines": engines, "declined": declined]) { $1 }
        let payload = String(decoding: try JSONSerialization.data(withJSONObject: meta), as: UTF8.self)
        try await storage.put("meta", SyncUpload(id: "global", payload: payload))
        state.globalSyncID = syncID
        state.clientHash = nil
        skipped = []
        revision += 1
        return (keys, prepared)
    }

    /// Turned on beside the other store: the same choices, and the same ID for this device, so it's
    /// one device to the others whichever way they hear of it.
    private func adoptChoices() {
        guard other.isSignedIn else { return }
        state.clientID = other.state.clientID
        state.enabled = other.state.enabled
        state.sidebarTabs = other.state.sidebarTabs
        state.profileID = other.state.profileID
    }

    /// Forgets a kind's progress, so its next sync merges everything (IDs already matched stay).
    private func reset(_ kind: SyncKind) {
        state.engines[kind.rawValue] = nil
        switch kind {
        case .bookmarks: state.bookmarkMirror = [:]
        case .passwords: state.loginMirror = [:]
        case .history:
            state.historySynced = [:]
            state.historyRemoved = []
        case .tabs: state.tabsHash = nil
        case .spaces:
            // Pairings stay, so a restart doesn't double the sidebar.
            state.sidebar = SidebarSync.Memory(ids: state.sidebar?.ids ?? [:])
            sidebarCache = nil
        case .extensionStorage:
            state.extensionStorageMirror = [:]
        }
    }

    private func engine(_ kind: SyncKind) -> SyncState.Engine { state.engines[kind.rawValue] ?? SyncState.Engine() }

    /// How many syncs a record that won't decrypt is fetched again before it's skipped.
    nonisolated static let maxDecryptTries = 5

    /// Where `lastSync` may move to after fetching `records`: no further than just before the
    /// oldest one that didn't decrypt, so the next sync fetches it again. One that has failed
    /// `maxDecryptTries` times no longer holds it back.
    private func lastSync(_ proposed: Double, _ collection: String, records: [SyncRecord], decrypted: Set<String>, previous: Double) -> Double {
        var tries = state.undecryptable ?? [:]
        let result = Self.holdBack(proposed, records: records, decrypted: decrypted, previous: previous, tries: tries[collection] ?? [:])
        if result.gaveUp > 0 {
            NSLog("Tuff: \(result.gaveUp) \(collection) records still don’t decrypt after \(Self.maxDecryptTries) tries; skipping them")
        }
        tries[collection] = result.tries.isEmpty ? nil : result.tries
        state.undecryptable = tries.isEmpty ? nil : tries
        return result.lastSync
    }

    nonisolated static func holdBack(
        _ proposed: Double, records: [SyncRecord], decrypted: Set<String>, previous: Double, tries: [String: Int]
    ) -> (lastSync: Double, tries: [String: Int], gaveUp: Int) {
        var next: [String: Int] = [:]
        var oldest: Double?
        var gaveUp = 0
        for record in records where !decrypted.contains(record.id) {
            let count = (tries[record.id] ?? 0) + 1
            guard count < maxDecryptTries else {
                gaveUp += 1
                continue
            }
            next[record.id] = count
            oldest = min(oldest ?? record.modified, record.modified)
        }
        guard let oldest else { return (proposed, next, gaveUp) }
        // The server is asked for records newer than a time with two decimals.
        let before = ((oldest * 100).rounded(.down) - 1) / 100
        return (max(previous, min(proposed, before)), next, gaveUp)
    }

    /// The time to make uploads conditional on: the collection's, as last seen.
    private static func since(_ values: Double...) -> Double? {
        let value = values.max() ?? 0
        return value > 0 ? value : nil
    }

    // MARK: Send Tab

    private var usesRealAccount: Bool {
        #if DEBUG
        return MozillaAccount.debugServer == nil
        #else
        return true
        #endif
    }

    private var syncKey: SyncKeyBundle? {
        account.flatMap { Data(base64URL: $0.syncKey) }.flatMap(SyncKeyBundle.init(syncKey:))
    }

    private func saveAccount() {
        guard let account else { return }
        let vault = vault
        Self.stateWriter.async {
            guard let data = try? JSONEncoder().encode(account) else { return }
            vault.write(data, to: Self.accountFile)
        }
    }

    /// Lists this browser's Send Tab key with the account (once), learns which devices take
    /// tabs, and opens any sent here. Best effort: syncing goes on without it.
    private func refreshSendTab() async {
        guard usesRealAccount, var current = account, let syncKey else { return }
        do {
            if current.sendTab == nil || current.sendTabListed != true {
                let keys = current.sendTab ?? .make()
                let device = try await MozillaAccount.listSendTab(current, commandData: try keys.commandData(syncKey: syncKey, keyID: current.keyID))
                guard account?.refreshToken == current.refreshToken else { return }
                current.sendTab = keys
                current.sendTabListed = true
                current.deviceID = device
                account?.sendTab = keys
                account?.sendTabListed = true
                account?.deviceID = device
                saveAccount()
            }
            var targets: [SendTarget] = []
            for device in try await MozillaAccount.devices(refreshToken: current.refreshToken) {
                guard let id = device["id"] as? String else { continue }
                let name = device["name"] as? String ?? "Unnamed device"
                deviceNames[id] = name
                guard device["isCurrentDevice"] as? Bool != true, id != current.deviceID,
                      let data = (device["availableCommands"] as? [String: Any])?[SendTab.command] as? String,
                      (try? SendTab.receiver(data, syncKey: syncKey, keyID: current.keyID)) != nil else { continue }
                targets.append(SendTarget(id: id, name: name, type: device["type"] as? String ?? "desktop", commandData: data))
            }
            sendTargets = targets.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        } catch {
            NSLog("Tuff: Send Tab: \(error.localizedDescription)")
        }
        receiveTabs()
    }

    /// Opens tabs other devices sent here since last time.
    func receiveTabs() {
        guard usesRealAccount, !receiving, !needsSignIn, let current = account, let keys = current.sendTab, current.sendTabListed == true else { return }
        receiving = true
        Task { @MainActor in
            defer { receiving = false }
            guard let (messages, index) = try? await MozillaAccount.commands(refreshToken: current.refreshToken, after: current.commandIndex),
                  account?.refreshToken == current.refreshToken else { return }
            let ordered = messages.sorted { ($0["index"] as? NSNumber)?.intValue ?? 0 < ($1["index"] as? NSNumber)?.intValue ?? 0 }
            for message in ordered {
                guard let data = message["data"] as? [String: Any], data["command"] as? String == SendTab.command,
                      let payload = data["payload"] as? [String: Any], let page = try? SendTab.page(from: payload, keys: keys),
                      ["http", "https"].contains(page.url.scheme?.lowercased() ?? "") else { continue }
                BrowserState.shared.newTab(url: page.url, select: false)
                let from = (data["sender"] as? String).flatMap { deviceNames[$0] }
                BrowserState.shared.show(Toast(symbol: "arrow.down.forward.and.arrow.up.backward", text: from.map { "Opened a tab from \($0)" } ?? "Opened a tab sent from another device"))
            }
            if index != current.commandIndex {
                account?.commandIndex = index
                saveAccount()
            }
        }
    }

    /// Sends a page to another device's browser.
    func send(_ url: URL, title: String, to target: SendTarget) {
        if cloud != nil { return sendByCloud(url, title: title, to: target) }
        guard let current = account, let syncKey else { return }
        Task { @MainActor in
            do {
                let payload = try SendTab.payload(url: url, title: title, to: target.commandData, syncKey: syncKey, keyID: current.keyID)
                try await MozillaAccount.invoke(refreshToken: current.refreshToken, target: target.id, payload: payload)
                BrowserState.shared.show(Toast(symbol: "paperplane.fill", text: "Sent to \(target.name)"))
            } catch {
                BrowserState.shared.show(Toast(symbol: "exclamationmark.triangle.fill", text: "Couldn’t send to \(target.name)"))
            }
        }
    }

    /// With iCloud, a page goes in the other device's own record, which the push has it read.
    private func sendByCloud(_ url: URL, title: String, to target: SendTarget) {
        guard let storage = server() else { return }
        let command: [String: Any] = ["command": "displayURI", "args": [url.absoluteString, state.clientID, title], "flowID": SyncGUID.make()]
        Task { @MainActor in
            for attempt in 0..<4 {
                do {
                    if attempt > 0 { try await Task.sleep(for: .seconds(1)) }
                    _ = try await storage.collections(since: [:])
                    guard let current = try await storage.record("clients", target.id),
                          var record = (try? JSONSerialization.jsonObject(with: Data(current.payload.utf8))) as? [String: Any] else { break }
                    record["commands"] = (record["commands"] as? [[String: Any]] ?? []) + [command]
                    let payload = String(decoding: try JSONSerialization.data(withJSONObject: record), as: UTF8.self)
                    try await storage.put("clients", SyncUpload(id: target.id, payload: payload, ttl: Self.recordTTL), ifUnmodifiedSince: current.modified)
                    BrowserState.shared.show(Toast(symbol: "paperplane.fill", text: "Sent to \(target.name)"))
                    return
                } catch SyncError.conflict {
                    continue
                } catch {
                    break
                }
            }
            BrowserState.shared.show(Toast(symbol: "exclamationmark.triangle.fill", text: "Couldn’t send to \(target.name)"))
        }
    }

    // MARK: Clients

    /// Reads the account's devices, carries out what they asked of this one (open a page), and
    /// keeps this browser's own record fresh. Returns the other devices by client ID.
    private func syncClients(_ session: Session) async throws -> [String: SyncDevice] {
        let (records, modified) = try await session.storage.records("clients", newer: nil)
        let objects = await session.decrypted(records, "clients")
        var others: [String: SyncDevice] = [:]
        var commands: [[String: Any]] = []
        for record in records {
            guard let object = objects[record.id], object["deleted"] as? Bool != true else { continue }
            if record.id == state.clientID {
                commands = object["commands"] as? [[String: Any]] ?? []
                continue
            }
            let name = object["name"] as? String ?? "Unnamed device"
            others[record.id] = SyncDevice(id: record.id, name: name, type: object["type"] as? String ?? "desktop")
            if let device = object["fxaDeviceId"] as? String { clientIDs[device] = record.id }
        }

        for command in commands where command["command"] as? String == "displayURI" {
            if let id = command["flowID"] as? String, !handledPages.insert(id).inserted { continue }
            let args = command["args"] as? [Any] ?? []
            if let address = args.first as? String, let url = URL(string: address), ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
                BrowserState.shared.newTab(url: url, select: false)
                BrowserState.shared.show(Toast(symbol: "arrow.down.forward.and.arrow.up.backward", text: (args.dropFirst().first as? String).flatMap { others[$0]?.name }.map { "Opened a tab from \($0)" } ?? "Opened a tab sent from another device"))
            }
        }
        if cloud != nil {
            sendTargets = others.values.map { SendTarget(id: $0.id, name: $0.name, type: $0.type, commandData: "", store: .icloud) }
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }

        let info = Bundle.main.infoDictionary
        var record: [String: Any] = [
            "id": state.clientID,
            "name": MozillaAccount.deviceName,
            "type": "desktop",
            "commands": [Any](),
            "version": info?["CFBundleShortVersionString"] as? String ?? "0",
            "protocols": ["1.5"],
            "os": "Darwin",
            "appPackage": info?["CFBundleIdentifier"] as? String ?? "ca.beckettclarke.TuffBrowser",
            "application": "Tuff",
            "formfactor": "desktop",
        ]
        if let device = account?.deviceID { record["fxaDeviceId"] = device }
        let hash = Self.hash(record)
        let stale = (state.clientUploaded ?? .distantPast).timeIntervalSinceNow < -7 * 24 * 3600
        if hash != state.clientHash || stale || !commands.isEmpty {
            let upload = SyncUpload(id: state.clientID, payload: try await session.encrypted(record, "clients"), ttl: Self.recordTTL)
            try await session.storage.put("clients", upload, ifUnmodifiedSince: Self.since(modified, session.info["clients"] ?? 0))
            state.clientHash = hash
            state.clientUploaded = Date()
        }
        return others
    }

    private static func hash(_ object: Any) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: .sortedKeys)) ?? Data()
        return Data(SHA256.hash(data: data)).base64URL
    }

    // MARK: Tabs

    /// Firefox stores one tabs record per device. Apply the recency limit across
    /// all restored normal windows, including their own favourites.
    static func openTabs(in windows: [BrowserState], profile: UUID) -> [[String: Any]] {
        var open: [Tab] = []
        for window in windows where window.restored && !window.isPrivate {
            guard let owner = window.profiles.first(where: { $0.id == profile && !$0.isPrivate }) else { continue }
            open += owner.favorites
            for space in window.spaces where space.profileID == profile { open += space.allPinned + space.tabs }
        }
        return open
            .filter { $0.url.map { ["http", "https"].contains($0.scheme?.lowercased() ?? "") } == true }
            .sorted { $0.lastActive > $1.lastActive }
            .prefix(250)
            .map { tab in
                [
                    "title": String(tab.displayTitle.prefix(512)),
                    "urlHistory": [tab.url!.absoluteString],
                    "icon": "",
                    "lastUsed": Int(tab.lastActive.timeIntervalSince1970),
                ]
            }
    }

    /// Changes at least weekly, so the record is sent again well before it expires.
    private static func tabsHash(_ tabs: [[String: Any]]) -> String {
        hash([tabs, Int(Date().timeIntervalSince1970 / (7 * 24 * 3600))])
    }

    private func syncTabs(_ session: Session, profile: UUID, clients: [String: SyncDevice]) async throws {
        let (records, _) = try await session.storage.records("tabs", newer: nil)
        let objects = await session.decrypted(records, "tabs")
        try checkProfile(profile)
        var found: [SyncDevice] = []
        for record in records where record.id != state.clientID {
            guard var device = clients[record.id], let object = objects[record.id], object["deleted"] as? Bool != true else { continue }
            for tab in object["tabs"] as? [[String: Any]] ?? [] {
                guard let address = (tab["urlHistory"] as? [String])?.first, let url = URL(string: address),
                      ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { continue }
                let used = Date(timeIntervalSince1970: (tab["lastUsed"] as? NSNumber)?.doubleValue ?? 0)
                device.tabs.append(SyncDevice.OpenTab(title: tab["title"] as? String ?? "", url: url, lastUsed: used))
            }
            guard !device.tabs.isEmpty else { continue }
            device.tabs.sort { $0.lastUsed > $1.lastUsed }
            found.append(device)
        }
        devices = found.sorted { ($0.tabs.first?.lastUsed ?? .distantPast) > ($1.tabs.first?.lastUsed ?? .distantPast) }

        let tabs = Self.openTabs(in: BrowserState.all, profile: profile)
        let hash = Self.tabsHash(tabs)
        guard hash != state.tabsHash else { return }
        let record: [String: Any] = ["id": state.clientID, "clientName": MozillaAccount.deviceName, "tabs": tabs]
        let upload = SyncUpload(id: state.clientID, payload: try await session.encrypted(record, "tabs"), ttl: Self.recordTTL)
        try checkProfile(profile)
        // Only this browser writes its own tabs record, so no precondition on the collection.
        try await session.storage.put("tabs", upload)
        state.tabsHash = hash
    }

    // MARK: Bookmarks

    private func syncBookmarks(_ session: Session, profile: UUID) async throws {
        // Read first: a damaged file found now resets this engine before it starts.
        let store = BookmarkStore.shared
        let progress = engine(.bookmarks)
        let (records, modified) = try await session.storage.records("bookmarks", newer: progress.lastSync)
        let objects = await session.decrypted(records, "bookmarks")
        try checkProfile(profile)

        var baseRecords: [String: [String: Any]] = [:]
        for (id, text) in state.bookmarkMirror {
            if let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] { baseRecords[id] = object }
        }
        var remoteRecords = baseRecords
        for record in records {
            guard let object = objects[record.id] else { continue }
            if object["deleted"] as? Bool == true { remoteRecords[record.id] = nil } else { remoteRecords[record.id] = object }
        }
        remoteRecords[BookmarkMerge.places] = nil
        let base = BookmarkMerge.tree(from: baseRecords)
        let remote = BookmarkMerge.tree(from: remoteRecords)

        let current = store.items(for: profile)
        var ids = state.bookmarkIDs
        var local = BookmarkMerge.localTree(current, base: base, ids: &ids, elsewhere: other.state.bookmarkIDs)
        let renames = BookmarkMerge.duplicates(base: base, local: local, remote: remote)
        if !renames.isEmpty {
            local = BookmarkMerge.renamed(local, renames)
            for (uuid, guid) in ids { if let new = renames[guid] { ids[uuid] = new } }
        }
        let merged = BookmarkMerge.merge(base: base, local: local, remote: remote)

        // Tuff shows the result straight away; the server gets the difference.
        let list = BookmarkMerge.tuffList(merged, previous: current, ids: &ids)
        applying = true
        store.replaceAll(list, profile: profile)
        applying = false
        state.bookmarkIDs = ids

        var outgoing: [Session.Outgoing] = []
        var mirror: [String: [String: Any]] = [:]
        for (id, node) in merged {
            let existing = remoteRecords[id] ?? baseRecords[id]
            if remote[id] == node, let existing {
                mirror[id] = existing
                continue
            }
            let record = BookmarkMerge.record(id, node, in: merged, existing: existing)
            mirror[id] = record
            outgoing.append(Session.Outgoing(id: id, cleartext: record, sortindex: node.kind == .folder ? 1_000_000 : nil))
        }
        for id in remote.keys where merged[id] == nil {
            outgoing.append(Session.Outgoing(id: id, cleartext: ["id": id, "deleted": true]))
        }
        let uploads = try await session.encrypted(outgoing, "bookmarks")
        try checkProfile(profile)
        var lastSync = max(modified, session.info["bookmarks"] ?? 0, progress.lastSync)
        if !uploads.isEmpty {
            let result = try await uploadCounted(session, "bookmarks", uploads, since: lastSync)
            try checkProfile(profile)
            lastSync = result.modified
            // The server still has what it had, so the next sync sees the change again.
            for id in result.failed { mirror[id] = remoteRecords[id] }
        }
        state.bookmarkMirror = mirror.compactMapValues { object in
            (try? JSONSerialization.data(withJSONObject: object)).map { String(decoding: $0, as: UTF8.self) }
        }
        lastSync = self.lastSync(lastSync, "bookmarks", records: records, decrypted: Set(objects.keys), previous: progress.lastSync)
        state.engines[SyncKind.bookmarks.rawValue] = SyncState.Engine(syncID: progress.syncID, lastSync: lastSync)
    }

    // MARK: History

    private func syncHistory(_ session: Session, profile: UUID) async throws {
        // Read first: a damaged file found now resets this engine before it starts.
        HistoryStore.shared.ensureLoaded()
        let progress = engine(.history)
        let first = progress.lastSync == 0
        let (records, modified) = try await session.storage.records("history", newer: progress.lastSync, limit: first ? 5000 : 20000)
        let objects = await session.decrypted(records, "history")
        try checkProfile(profile)

        var guidToURL: [String: String] = [:]
        for (url, guid) in state.historyGUIDs { guidToURL[guid] = url }
        var incoming: [HistoryEntry] = []
        var deleted: [URL] = []
        for record in records {
            guard let object = objects[record.id] else { continue }
            if object["deleted"] as? Bool == true {
                if let address = guidToURL[record.id], let url = URL(string: address) {
                    deleted.append(url)
                    state.historyGUIDs[address] = nil
                    state.historySynced[address] = nil
                }
                continue
            }
            guard let address = object["histUri"] as? String, let url = URL(string: address),
                  ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { continue }
            let dates = (object["visits"] as? [[String: Any]] ?? [])
                .compactMap { ($0["date"] as? NSNumber)?.doubleValue }
                .map { Date(timeIntervalSince1970: $0 / 1_000_000) }
                .sorted()
            guard let latest = dates.last else { continue }
            if let old = state.historyGUIDs[address], old != record.id { guidToURL[old] = nil }
            state.historyGUIDs[address] = record.id
            guidToURL[record.id] = address
            state.historySynced[address] = max(state.historySynced[address] ?? 0, latest.timeIntervalSince1970)
            incoming.append(HistoryEntry(url: url, title: object["title"] as? String ?? "", lastVisit: latest, visits: dates.count, visitDates: dates))
        }
        applying = true
        if !incoming.isEmpty { HistoryStore.shared.merge(incoming, profileID: profile) }
        if !deleted.isEmpty { HistoryStore.shared.delete(deleted, profileID: profile) }
        applying = false

        // Pages visited here since the server last heard about them, found off the main thread
        // (up to 20,000 pages to filter and sort). Only this sync changes the maps it reads.
        let changes = await Self.historyChanges(
            HistoryStore.shared.entries(profileID: profile), synced: state.historySynced, guids: state.historyGUIDs, known: other.state.historyGUIDs
        )
        var outgoing = changes.0
        let assigned = changes.1
        let removed = state.historyRemoved
        for guid in Set(removed) {
            outgoing.append(Session.Outgoing(id: guid, cleartext: ["id": guid, "deleted": true]))
        }
        let uploads = try await session.encrypted(outgoing, "history")
        try checkProfile(profile)
        var lastSync = max(modified, session.info["history"] ?? 0, progress.lastSync)
        if !uploads.isEmpty {
            let result = try await uploadCounted(session, "history", uploads, since: lastSync)
            try checkProfile(profile)
            lastSync = result.modified
            for (address, guid, latest) in assigned where !result.failed.contains(guid) {
                state.historyGUIDs[address] = guid
                state.historySynced[address] = latest
            }
            state.historyRemoved.removeAll { removed.contains($0) && !result.failed.contains($0) }
        }
        lastSync = self.lastSync(lastSync, "history", records: records, decrypted: Set(objects.keys), previous: progress.lastSync)
        state.engines[SyncKind.history.rawValue] = SyncState.Engine(syncID: progress.syncID, lastSync: lastSync)
    }

    /// The records to upload for pages visited since the server last heard about them (newest
    /// 5,000), and the (address, GUID, last visit) each one settles once uploaded.
    nonisolated private static func historyChanges(
        _ entries: [HistoryEntry], synced: [String: Double], guids: [String: String], known: [String: String]
    ) async -> ([Session.Outgoing], [(String, String, Double)]) {
        await Task.detached(priority: .userInitiated) {
            let changed = entries
                .filter { $0.lastVisit.timeIntervalSince1970 > (synced[$0.url.absoluteString] ?? 0) + 1 }
                .sorted { $0.lastVisit > $1.lastVisit }
                .prefix(5000)
            var outgoing: [Session.Outgoing] = []
            var assigned: [(String, String, Double)] = []
            for entry in changed {
                let address = entry.url.absoluteString
                guard address.utf8.count <= 65536 else { continue }
                let guid = guids[address] ?? known[address] ?? SyncIDs.id(for: address, make: SyncGUID.make)
                let visits = entry.visitDates.sorted(by: >).prefix(20).map { ["date": Int64($0.timeIntervalSince1970 * 1_000_000), "type": 1] }
                let record: [String: Any] = ["id": guid, "histUri": address, "title": String(entry.title.prefix(2000)), "visits": Array(visits)]
                outgoing.append(Session.Outgoing(id: guid, cleartext: record))
                assigned.append((address, guid, entry.lastVisit.timeIntervalSince1970))
            }
            return (outgoing, assigned)
        }.value
    }

    // MARK: Spaces

    private struct SpacesWork {
        var memory: SidebarSync.Memory
        var merge: SidebarSync.Merge
        var remote: [String: SidebarSync.Record]
        var plan: SidebarSnapshot?
        var icons: [UUID: String]
        var uploads: [SyncUpload]
        /// IDs of the fetched records that decrypted.
        var decrypted: Set<String>
    }

    nonisolated private static func prepareSpaces(
        _ session: Session, records: [SyncRecord], current: SidebarSnapshot, memory: SidebarSync.Memory,
        options: SidebarSync.Options, lastSync: Double, cached: [String: SidebarSync.Record]?,
        iconImages: [UUID: NSImage]
    ) async throws -> SpacesWork {
        try await Task.detached(priority: .userInitiated) {
            var memory = memory
            var base: [String: SidebarSync.Record] = [:]
            if lastSync != 0 {
                base = cached?.count == memory.mirror.count ? cached! : memory.mirror.compactMapValues { text in
                    (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? SidebarSync.Record
                }
            }
            var incoming: [String: SidebarSync.Record?] = [:]
            var decrypted = Set<String>()
            for record in records {
                guard let object = session.decrypt(record, SidebarSync.collection) else { continue }
                decrypted.insert(record.id)
                incoming[record.id] = object["deleted"] as? Bool == true ? .some(nil) : .some(object)
            }
            var remote = base
            for (id, record) in incoming { remote[id] = record }

            if base.isEmpty { SidebarSync.match(current, remote: remote, memory: &memory, options: options) }
            // Only the tabs whose record changes page need an icon, and each image is encoded once.
            let local = SidebarSync.project(current, remote: remote, memory: &memory, options: options, icon: { id in
                iconImages[id].flatMap(BrowserState.cachedSyncIcon)
            })
            let merge = SidebarSync.merge(base: base, incoming: incoming, local: local, lastLocal: base.isEmpty ? [:] : memory.local, includeTabs: options.includeTabs)
            let plan = merge.remoteChanged.isEmpty ? nil : SidebarSync.plan(merge.merged, current: current, memory: &memory, changed: merge.remoteChanged, options: options)
            var icons: [UUID: String] = [:]
            if plan != nil {
                for (uuid, rid) in memory.ids {
                    if let icon = SidebarSync.data(merge.merged[rid])?["icon"] as? String, icon.hasPrefix("data:") { icons[uuid] = icon }
                }
            }
            var uploads: [SyncUpload] = []
            for (id, record) in merge.uploads.sorted(by: { $0.key < $1.key }) {
                let cleartext: [String: Any] = record ?? ["id": id, "deleted": true]
                uploads.append(SyncUpload(id: id, payload: try session.encrypt(cleartext, SidebarSync.collection)))
            }
            return SpacesWork(memory: memory, merge: merge, remote: remote, plan: plan, icons: icons, uploads: uploads, decrypted: decrypted)
        }.value
    }

    nonisolated private static func finalizeSpaces(
        _ after: SidebarSnapshot, memory: SidebarSync.Memory, merged: [String: SidebarSync.Record], options: SidebarSync.Options
    ) async -> SidebarSync.Memory {
        await Task.detached(priority: .userInitiated) {
            var memory = memory
            memory.mirror = merged.compactMapValues { record in
                (try? JSONSerialization.data(withJSONObject: record)).map { String(decoding: $0, as: UTF8.self) }
            }
            SidebarSync.remember(after, in: &memory)
            memory.local = SidebarSync.project(after, remote: merged, memory: &memory, options: options).compactMapValues { SidebarSync.digest($0) }
            return memory
        }.value
    }

    private func sidebarOptions(_ profile: UUID) -> SidebarSync.Options {
        SidebarSync.Options(syncProfile: profile, includeTabs: includesOpenTabs, exact: store == .icloud, known: other.state.sidebar?.ids ?? [:])
    }

    /// Zen's sidebar sync (`SidebarSync`): spaces, pinned tabs, folders and favourites.
    private func syncSpaces(_ session: Session, profile: UUID) async throws {
        let browser = BrowserState.shared
        // Before the session is read the sidebar looks empty, which would delete everything.
        guard browser.restored, !browser.spaces.isEmpty else { return }
        let progress = engine(.spaces)
        let savedMemory = state.sidebar ?? SidebarSync.Memory()
        let (records, modified) = try await session.storage.records(SidebarSync.collection, newer: progress.lastSync)
        var options = sidebarOptions(profile)
        // The plan is made from a snapshot while other work waits (decrypting, icons), and
        // applying it closes every tab it doesn't list. So the sidebar is looked at again right
        // before applying, with no wait in between: if the user changed it meanwhile, plan again.
        var prepared: SpacesWork
        var plans: [(BrowserState, SidebarSnapshot)] = []
        var attempts = 0
        while true {
            let current = WindowSidebars()
            // Read along with the sidebar: the other store may have just added to both.
            options.known = other.state.sidebar?.ids ?? [:]
            let iconImages = current.windows.flatMap(\.allTabs).reduce(into: [UUID: NSImage]()) { result, tab in
                if let image = tab.favicon { result[tab.id] = image }
            }
            prepared = try await Self.prepareSpaces(
                session, records: records, current: current.snapshot, memory: savedMemory, options: options,
                lastSync: progress.lastSync, cached: sidebarCache, iconImages: iconImages
            )
            guard browser.restored, !browser.spaces.isEmpty else { return }
            try checkProfile(profile)
            if WindowSidebars().sameLayout(as: current) {
                plans = prepared.plan.map(current.distribute) ?? []
                // Preflight every window before changing any. Cancel keeps the
                // incoming edits pending without advancing the collection cursor.
                let pending = plans.lazy.compactMap { window, plan -> (BrowserState, Tab)? in
                    guard let tab = window.editedPDFsAtRisk(in: plan, includeTabs: options.includeTabs).first else { return nil }
                    return (window, tab)
                }.first
                if let (window, tab) = pending {
                    guard await window.keepPDFChanges(in: [tab], before: "apply synced spaces") else { return }
                    try checkProfile(profile)
                    guard includesOpenTabs == options.includeTabs, isEnabled(.spaces) else { return }
                    continue
                }
                break
            }
            attempts += 1
            if attempts >= 3 {
                // Still changing: leave Spaces for a moment rather than apply an old picture.
                NSLog("Tuff: the sidebar kept changing during sync; trying Spaces again shortly")
                DispatchQueue.main.asyncAfter(deadline: .now() + 30) { self.syncNow() }
                return
            }
        }
        var memory = prepared.memory
        let merge = prepared.merge

        if !plans.isEmpty {
            applying = true
            for (window, plan) in plans {
                window.applySidebar(plan, includeTabs: options.includeTabs, icons: prepared.icons)
            }
            applying = false
        }
        // Tuff's records as of the sync: changes made while uploading are left for the next one
        // (taken later, they'd count as synced without having been sent).
        let after = WindowSidebars().snapshot
        // The pairings are kept now, before uploading: the sidebar already uses them, and if the
        // upload fails the next sync would otherwise pair everything again under new IDs and
        // make every space, folder and tab twice. Only the IDs: what was sent isn't recorded
        // as on the server until it is.
        var paired = savedMemory
        paired.ids = memory.ids
        state.sidebar = paired
        saveState()

        var lastSync = max(modified, session.info[SidebarSync.collection] ?? 0, progress.lastSync)
        var failed = Set<String>()
        if !prepared.uploads.isEmpty {
            let result = try await uploadCounted(session, SidebarSync.collection, prepared.uploads, since: lastSync)
            lastSync = result.modified
            failed = result.failed
        }

        // What the server has now, and Tuff's own records as they are after applying it.
        sidebarCache = merge.merged
        memory = await Self.finalizeSpaces(after, memory: memory, merged: merge.merged, options: options)
        // Not on the server: it keeps its old record, and Tuff's side counts as changed again
        // (a digest nothing matches), so the next sync sends it once more.
        for id in failed {
            memory.mirror[id] = prepared.remote[id].flatMap { record in
                (try? JSONSerialization.data(withJSONObject: record)).map { String(decoding: $0, as: UTF8.self) }
            }
            memory.local[id] = "unsynced"
        }
        if !failed.isEmpty { sidebarCache = nil }
        state.sidebar = memory
        lastSync = self.lastSync(lastSync, SidebarSync.collection, records: records, decrypted: prepared.decrypted, previous: progress.lastSync)
        state.engines[SyncKind.spaces.rawValue] = SyncState.Engine(syncID: progress.syncID, lastSync: lastSync)
    }

    // MARK: Passwords

    private func syncPasswords(_ session: Session) async throws {
        // Read first: a damaged file found now resets this engine before it starts.
        let store = PasswordStore.shared
        // Saved passwords that can't be opened right now look like none: never sync that.
        guard !store.unavailable else { return }
        let progress = engine(.passwords)
        let (records, modified) = try await session.storage.records("passwords", newer: progress.lastSync)
        let objects = await session.decrypted(records, "passwords")

        // Worked out off the main thread from copies (a first sync pairs every login with the
        // account's), and applied only if the logins didn't change meanwhile.
        var plan: PasswordPlan
        var attempts = 0
        while true {
            let logins = store.logins
            plan = await Self.planPasswords(
                logins: logins, knownIDs: state.loginIDs, mirror: state.loginMirror,
                records: records, objects: objects
            )
            if store.logins == logins { break }
            attempts += 1
            if attempts >= 3 {
                NSLog("Tuff: passwords kept changing during sync; trying again shortly")
                DispatchQueue.main.asyncAfter(deadline: .now() + 30) { self.syncNow() }
                return
            }
        }
        var mirror = plan.mirror
        let remote = plan.remote
        let outgoing = plan.outgoing

        applying = true
        store.applySync(plan.upserts, removing: plan.removals)
        applying = false
        state.loginIDs = plan.ids

        let uploads = try await session.encrypted(outgoing, "passwords")
        var lastSync = max(modified, session.info["passwords"] ?? 0, progress.lastSync)
        if !uploads.isEmpty {
            let result = try await uploadCounted(session, "passwords", uploads, since: lastSync)
            lastSync = result.modified
            for guid in result.failed { mirror[guid] = remote[guid] }
        }
        state.loginMirror = mirror.compactMapValues { object in
            (try? JSONSerialization.data(withJSONObject: object)).map { String(decoding: $0, as: UTF8.self) }
        }
        lastSync = self.lastSync(lastSync, "passwords", records: records, decrypted: Set(objects.keys), previous: progress.lastSync)
        state.engines[SyncKind.passwords.rawValue] = SyncState.Engine(syncID: progress.syncID, lastSync: lastSync)
    }

    private struct PasswordPlan {
        var ids: [UUID: String]
        var upserts: [SavedLogin]
        var removals: Set<UUID>
        var outgoing: [Session.Outgoing]
        var mirror: [String: [String: Any]]
        /// The account's logins as they stand: the mirror's, with what was fetched on top.
        var remote: [String: [String: Any]]
    }

    /// What a password sync does, from copies: Tuff's `logins`, the IDs paired with the account's
    /// before (`knownIDs`), the last-synced records (`mirror`) and the fetched ones.
    nonisolated private static func planPasswords(
        logins: [SavedLogin], knownIDs: [UUID: String], mirror mirrorText: [String: String],
        records: [SyncRecord], objects: [String: [String: Any]]
    ) async -> PasswordPlan {
        await Task.detached(priority: .userInitiated) {
            var base: [String: [String: Any]] = [:]
            for (id, text) in mirrorText {
                if let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] { base[id] = object }
            }
            var remote = base
            for record in records {
                guard let object = objects[record.id] else { continue }
                remote[record.id] = object["deleted"] as? Bool == true ? nil : object
            }

            let allIDs = Set(logins.map(\.id))
            let paired = pairLogins(logins, known: knownIDs, remote: remote, base: base)
            var ids = paired.ids
            let local = paired.local

            var upserts: [SavedLogin] = []
            var removals = Set<UUID>()
            var outgoing: [Session.Outgoing] = []
            var mirror: [String: [String: Any]] = [:]
            let now = Date()

            func upload(_ guid: String, _ login: SavedLogin, over existing: [String: Any]?) {
                var record = existing ?? [:]
                let previous = existing.flatMap(Self.fields)
                record["id"] = guid
                record.removeValue(forKey: "deleted")
                record["hostname"] = login.origin
                if record["formSubmitURL"] == nil && record["httpRealm"] == nil { record["formSubmitURL"] = login.origin }
                if record["httpRealm"] == nil { record["httpRealm"] = NSNull() }
                record["username"] = login.username
                record["password"] = login.password
                record["usernameField"] = record["usernameField"] ?? ""
                record["passwordField"] = record["passwordField"] ?? ""
                let ms = { (date: Date) in Int64(date.timeIntervalSince1970 * 1000) }
                if record["timeCreated"] == nil { record["timeCreated"] = ms(login.created) }
                if previous?.password != login.password || record["timePasswordChanged"] == nil { record["timePasswordChanged"] = ms(now) }
                record["timeLastUsed"] = ms(login.lastUsed ?? login.created)
                if record["timesUsed"] == nil { record["timesUsed"] = 1 }
                mirror[guid] = record
                outgoing.append(Session.Outgoing(id: guid, cleartext: record))
            }
            func adopt(_ guid: String, _ record: [String: Any], replacing old: SavedLogin?) {
                guard let fields = Self.fields(record) else { return }
                // The GUID's own UUID unless another login already has it.
                let fromGUID = Self.uuid(fromGUID: guid).flatMap { allIDs.contains($0) ? nil : $0 }
                let id = old?.id ?? ids.first { $0.value == guid }?.key ?? fromGUID ?? UUID()
                let date = { (key: String) in (record[key] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) } }
                var login = old ?? SavedLogin(id: id, origin: fields.origin, username: fields.username, password: fields.password)
                login.origin = fields.origin
                login.username = fields.username
                login.password = fields.password
                if old == nil, let created = date("timeCreated") { login.created = created }
                if let used = date("timeLastUsed"), used > (login.lastUsed ?? .distantPast) { login.lastUsed = used }
                ids[login.id] = guid
                upserts.append(login)
                mirror[guid] = record
            }

            for guid in Set(local.keys).union(remote.keys) {
                let l = local[guid], r = remote[guid], b = base[guid]
                let lf = l.map(Self.fields), rf = r.flatMap(Self.fields), bf = b.flatMap(Self.fields)
                // Logins Tuff can't use (not for a web page): left as they are.
                if let r, rf == nil, l == nil {
                    mirror[guid] = r
                    continue
                }
                switch (l, r) {
                case let (l?, r?):
                    if bf != nil, rf == bf {
                        if lf != bf { upload(guid, l, over: r) } else { mirror[guid] = r }
                    } else if rf != lf {
                        // Matched on a first sync with different passwords: the newer one.
                        let remoteChanged = (r["timePasswordChanged"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) }
                        if bf == nil, let remoteChanged, (l.lastUsed ?? l.created) > remoteChanged {
                            upload(guid, l, over: r)
                        } else {
                            adopt(guid, r, replacing: l)
                        }
                    } else {
                        mirror[guid] = r
                    }
                case let (l?, nil):
                    if let bf, lf == bf { removals.insert(l.id) } else { upload(guid, l, over: b) }
                case let (nil, r?):
                    if let bf, rf == bf {
                        outgoing.append(Session.Outgoing(id: guid, cleartext: ["id": guid, "deleted": true]))
                    } else {
                        adopt(guid, r, replacing: nil)
                    }
                case (nil, nil):
                    break
                }
            }

            for id in removals { ids[id] = nil }
            return PasswordPlan(ids: ids, upserts: upserts, removals: removals, outgoing: outgoing, mirror: mirror, remote: remote)
        }.value
    }

    /// Pairs each of `mine` with an account record: the one it was paired with before, or, the
    /// first time, a record nothing else claims for the same origin and username; otherwise a
    /// new GUID. Records are indexed once (each one's URL parsed once), then taken in
    /// `remote`'s own order, as a scan of `remote` per login would find them.
    nonisolated static func pairLogins(
        _ mine: [SavedLogin], known: [UUID: String], remote: [String: [String: Any]], base: [String: [String: Any]]
    ) -> (ids: [UUID: String], local: [String: SavedLogin]) {
        let mineIDs = Set(mine.map(\.id))
        var ids = known.filter { mineIDs.contains($0.key) }
        var local: [String: SavedLogin] = [:]
        for login in mine { if let guid = ids[login.id] { local[guid] = login } }
        struct Key: Hashable { var origin: String; var username: String }
        var candidates: [Key: [String]] = [:]
        if mine.contains(where: { ids[$0.id] == nil }) {
            for (guid, record) in remote where base[guid] == nil {
                guard let fields = fields(record) else { continue }
                candidates[Key(origin: fields.origin, username: fields.username), default: []].append(guid)
            }
        }
        // The first time, a login Tuff and the account both have is the same login.
        for login in mine where ids[login.id] == nil {
            let match = candidates[Key(origin: login.origin, username: login.username)]?.first { local[$0] == nil }
            let guid = match ?? "{\(login.id.uuidString.lowercased())}"
            ids[login.id] = guid
            local[guid] = login
        }
        return (ids, local)
    }

    private struct LoginFields: Equatable {
        var origin: String
        var username: String
        var password: String
    }

    nonisolated private static func fields(_ login: SavedLogin) -> LoginFields {
        LoginFields(origin: login.origin, username: login.username, password: login.password)
    }

    /// What a password record says, for a web page's sign-in; nil for anything else.
    nonisolated private static func fields(_ record: [String: Any]) -> LoginFields? {
        guard let hostname = record["hostname"] as? String, let origin = SitePermissions.origin(of: URL(string: hostname)),
              let password = record["password"] as? String else { return nil }
        return LoginFields(origin: origin, username: record["username"] as? String ?? "", password: password)
    }

    /// Firefox's login GUIDs are UUIDs in braces; reusing them keeps the two sides' IDs alike.
    nonisolated private static func uuid(fromGUID guid: String) -> UUID? {
        UUID(uuidString: guid.trimmingCharacters(in: CharacterSet(charactersIn: "{}")))
    }

    // MARK: Extension storage (`storage.sync`)

    /// Syncs `chrome.storage.sync` / `browser.storage.sync` via Firefox Sync's `extension-storage`
    /// collection (one BSO per extension: `{ id, extId, data: "<json>" }`).
    private func syncExtensionStorage(_ session: Session) async throws {
        let collection = SyncKind.extensionStorage.rawValue
        // Read first: a damaged file found now resets this engine before it starts.
        let storage = ExtensionSyncStorage.shared
        let progress = engine(.extensionStorage)
        let (records, modified) = try await session.storage.records(collection, newer: progress.lastSync)
        let objects = await session.decrypted(records, collection)

        var baseByGUID: [String: [String: Any]] = [:]
        for (guid, text) in state.extensionStorageMirror ?? [:] {
            if let obj = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] {
                baseByGUID[guid] = obj
            }
        }
        var remoteByGUID = baseByGUID
        for record in records {
            guard let obj = objects[record.id] else { continue }
            if obj["deleted"] as? Bool == true {
                remoteByGUID.removeValue(forKey: record.id)
            } else {
                remoteByGUID[record.id] = obj
            }
        }

        var guidsByExt = state.extensionStorageGUIDs ?? [:]
        var baseByExt: [String: [String: String]] = [:]
        var remoteByExt: [String: [String: String]] = [:]
        var remoteRecordByExt: [String: [String: Any]] = [:]

        for (guid, obj) in baseByGUID {
            guard let extID = obj["extId"] as? String, !extID.isEmpty else { continue }
            guidsByExt[extID] = guid
            if let dataStr = obj["data"] as? String, let decoded = ExtensionSyncStorage.deserializeStore(dataStr) {
                baseByExt[extID] = decoded
            }
        }
        for (guid, obj) in remoteByGUID {
            guard let extID = obj["extId"] as? String, !extID.isEmpty else { continue }
            guidsByExt[extID] = guid
            remoteRecordByExt[extID] = obj
            if let dataStr = obj["data"] as? String, let decoded = ExtensionSyncStorage.deserializeStore(dataStr) {
                remoteByExt[extID] = decoded
            } else {
                // Data Tuff can't read says nothing about what changed: not "everything deleted".
                remoteByExt[extID] = baseByExt[extID]
            }
        }

        let localByExt = storage.allStores()
        let allExtIDs = Set(baseByExt.keys).union(localByExt.keys).union(remoteByExt.keys)

        var mergedAll: [String: [String: String]] = [:]
        var outgoing: [Session.Outgoing] = []
        var nextMirror: [String: [String: Any]] = [:]

        for extID in allExtIDs.sorted() {
            let base = baseByExt[extID] ?? [:]
            let local = localByExt[extID] ?? [:]
            let remote = remoteByExt[extID] ?? [:]
            let (merged, needsUpload) = ExtensionSyncStorage.merge(base: base, local: local, remote: remote)
            if !merged.isEmpty { mergedAll[extID] = merged }

            let guid = guidsByExt[extID] ?? other.state.extensionStorageGUIDs?[extID] ?? SyncIDs.id(for: extID, make: SyncGUID.make)
            guidsByExt[extID] = guid

            if merged.isEmpty {
                if remoteRecordByExt[extID] != nil {
                    outgoing.append(Session.Outgoing(id: guid, cleartext: ["id": guid, "deleted": true]))
                }
            } else if needsUpload || remoteRecordByExt[extID] == nil {
                var rec = remoteRecordByExt[extID] ?? [:]
                rec["id"] = guid
                rec["extId"] = extID
                rec["data"] = try ExtensionSyncStorage.serializeStore(merged)
                rec.removeValue(forKey: "deleted")
                nextMirror[guid] = rec
                outgoing.append(Session.Outgoing(id: guid, cleartext: rec))
            } else if let existing = remoteRecordByExt[extID] {
                nextMirror[guid] = existing
            }
        }

        applying = true
        storage.applySync(mergedAll)
        applying = false

        let uploads = try await session.encrypted(outgoing, collection)
        var lastSync = max(modified, session.info[collection] ?? 0, progress.lastSync)
        if !uploads.isEmpty {
            let result = try await uploadCounted(session, collection, uploads, since: lastSync)
            lastSync = result.modified
            for guid in result.failed { nextMirror[guid] = remoteByGUID[guid] }
        }
        state.extensionStorageGUIDs = guidsByExt
        state.extensionStorageMirror = nextMirror.compactMapValues { obj in
            (try? JSONSerialization.data(withJSONObject: obj)).map { String(decoding: $0, as: UTF8.self) }
        }
        lastSync = self.lastSync(lastSync, collection, records: records, decrypted: Set(objects.keys), previous: progress.lastSync)
        state.engines[collection] = SyncState.Engine(syncID: progress.syncID, lastSync: lastSync)
    }
}

// MARK: - Both stores

/// Sync as the rest of Tuff sees it: Firefox Sync and iCloud together.
@MainActor
enum Sync {
    static var managers: [SyncManager] { [.shared, .icloud] }
    private static var active: [SyncManager] { managers.filter(\.isSignedIn) }

    static var isSignedIn: Bool { !active.isEmpty }

    static func start() { managers.forEach { $0.start() } }

    static func localDataUnreadable(_ item: BackupItem) { managers.forEach { $0.localDataUnreadable(item) } }

    static func profileDeleted(_ id: UUID) { active.forEach { $0.profileDeleted(id) } }

    // What syncs is one choice for both.

    /// The manager whose choices are shown.
    static var lead: SyncManager { SyncManager.shared.isSignedIn ? .shared : .icloud }

    static func setEnabled(_ kind: SyncKind, _ on: Bool) { active.forEach { $0.setEnabled(kind, on) } }
    static func setIncludesOpenTabs(_ on: Bool) { active.forEach { $0.includesOpenTabs = on } }
    static func setProfile(_ id: UUID) { active.forEach { $0.profileID = id } }
    static var needsProfile: Bool { active.contains(where: \.needsProfile) }

    /// The other devices with their open tabs. One reached both ways is listed once, with its newer tabs.
    static var devices: [SyncDevice] { merged(active.map(\.devices)) }

    nonisolated static func merged(_ lists: [[SyncDevice]]) -> [SyncDevice] {
        func used(_ device: SyncDevice) -> Date { device.tabs.first?.lastUsed ?? .distantPast }
        var found: [String: SyncDevice] = [:]
        for device in lists.joined() where found[device.id].map({ used($0) < used(device) }) ?? true { found[device.id] = device }
        return found.values.sorted { used($0) > used($1) }
    }

    /// Devices a tab can be sent to, by iCloud (which gets there sooner) when it reaches them.
    static var sendTargets: [SendTarget] {
        let cloud = SyncManager.icloud.sendTargets, reached = Set(cloud.map(\.id))
        let mozilla = SyncManager.shared.sendTargets.filter { target in
            SyncManager.shared.clientIDs[target.id].map { !reached.contains($0) } ?? true
        }
        return (cloud + mozilla).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func send(_ url: URL, title: String, to target: SendTarget) {
        (target.store == .icloud ? SyncManager.icloud : .shared).send(url, title: title, to: target)
    }
}

/// IDs for new things to sync, so that both stores call a thing by the same one even when they come
/// across it at the same moment.
enum SyncIDs {
    private static let lock = NSLock()
    private static var made: [String: String] = [:]

    static func id(for key: String, make: () -> String) -> String {
        lock.withLock {
            if let id = made[key] { return id }
            let id = make()
            made[key] = id
            return id
        }
    }
}
