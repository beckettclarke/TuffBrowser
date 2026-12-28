import Foundation
import UserNotifications
import WebKit

// What shared/TuffKit expects each app to provide. `make shared-check` type-checks the shared code
// against this file alone, so code that leans on anything else in one app fails the check. The
// apps' own definitions do the real work; these are only stand-ins with the same shape. Keep this
// list short: a new entry is a promise every app has to keep.

/// Where the app keeps its data and caches (desktop: Support/Utilities.swift).
enum Paths {
    static let appSupport = URL(fileURLWithPath: NSTemporaryDirectory())
    static let caches = URL(fileURLWithPath: NSTemporaryDirectory())
}

/// How the app tells the user that a data file couldn't be read in full or saved (desktop:
/// Support/DataFile+Reporting.swift). Called from any thread; does nothing under unit tests.
enum DataFileNotices {
    static func damaged(_ item: BackupItem, dropped: Int, resync: Bool) {}
    static func saveFailed(_ item: BackupItem, error: Error, retry: (@MainActor () -> Void)?) {}
    static func saveSucceeded(_ item: BackupItem) {}
}

/// What the app does around `HistoryStore` (desktop: Model/HistoryHost.swift): whether visits are
/// kept at all, and who hears about them (desktop's extensions).
enum HistoryHost {
    static var isRecording: Bool { true }
    static func visited(_ entry: HistoryEntry) {}
    static func removed(_ urls: [String]) {}
    static func removedAll() {}
}

/// What the content blocker asks of the app (desktop: Web/ContentBlocker+Host.swift): its settings, and how a
/// page script is made (for http and https pages only, in every frame, as the document starts).
enum ContentBlockerHost {
    static var blocksAds: Bool { true }
    /// The app has a switch for trackers beside the one for ads, so their lists are compiled apart.
    static var separatesTrackers: Bool { false }
    static var blocksTrackers: Bool { true }
    static var hidesCookieBanners: Bool { false }
    /// Hosts with ads allowed on every tab (an app may instead say so tab by tab: `ContentBlocker.prepare`).
    static var allowedSites: [String] { [] }
    static var regionalLists: [String] { [] }
    static var scriptWorld: WKContentWorld { .defaultClient }
    static func makeScript(_ source: String, in world: WKContentWorld) -> WKUserScript {
        WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: world)
    }
    static func trace(_ message: String) {}
}

/// Where `PasswordStore` keeps its key, and who else is told (desktop: Passwords/PasswordHost.swift).
enum PasswordHost {
    /// The app has no passwords of its own but uses another Tuff's.
    static var borrowedVault: BorrowedVault? { nil }
    /// The Keychain, for a store whose files are in `folder`; nil to keep the key in a file beside them.
    static func keychain(for folder: URL) -> VaultKeyBackend? { nil }
    /// The store was written. Called off the main thread.
    static func saved(_ vault: PasswordStore.Vault, in folder: URL, usingKeychain: Bool) {}
    /// The same for `AutofillStore`.
    static var borrowedAutofill: BorrowedAutofill? { nil }
    static func saved(addresses: [SavedAddress], cards: [SavedCard], in folder: URL, usingKeychain: Bool) {}
}

/// A proxy an extension set, or its answers to `proxy.onRequest`, changed (desktop: Extensions/ExtensionSettings.swift;
/// mobile: Extensions/ExtensionSettings.swift): puts it on the website data stores in use.
@MainActor
enum ExtensionProxyHost {
    static func apply() {}
}

/// The browser around `SyncManager` (desktop: Sync/SyncHost.swift).
@MainActor
enum SyncHost {
    /// What this app can sync. The rest is left to other devices.
    nonisolated static let kinds = SyncKind.allCases
    /// Whether open tabs sync with the spaces until the user says.
    static var includesOpenTabs: Bool { false }
    nonisolated static let didBecomeActive = Notification.Name("")
    static let didResignActive = Notification.Name("")
    static var isActive: Bool { true }
    static func registerForPushes() {}

    /// The last session is back, so what's missing really is.
    static var isReady: Bool { true }
    /// The profiles that may sync, the one to start with first.
    static var profiles: [UUID] { [] }
    static func openTabs(profile: UUID) -> [SyncDevice.OpenTab] { [] }
    /// Opens a page another device sent, without showing it.
    static func openPage(_ url: URL) {}
    /// A line for the user, gone in a moment.
    static func tell(_ symbol: String, _ text: String) {}

    /// Shows Mozilla's sign-in page, and says which tab it's in.
    static func openSignIn(_ url: URL) -> UUID { UUID() }
    /// That page is done: its tab goes. What it returns is called once the account is set up, or can't be.
    static func signInReturned(tab: UUID?) -> @MainActor (_ signedIn: Bool) -> Void { { _ in } }

    /// Extensions' `storage.sync`: extension → key → JSON.
    static var extensionStores: [String: [String: String]] { [:] }
    static func applyExtensionStores(_ stores: [String: [String: String]]) {}
}

/// The spaces, pinned tabs, favourites and open tabs as they are now, for `SidebarSync` (desktop: `WindowSidebars`).
struct SyncSidebar {
    let snapshot = SidebarSnapshot()
    func sameLayout(as other: SyncSidebar) -> Bool { snapshot.sameLayout(as: other.snapshot) }
    /// A tab's icon as a small PNG in a `data:` URL. What it returns is called off the main thread.
    func icons() -> (UUID) -> String? { { _ in nil } }
    /// Something only the user can decide before `plan` may be applied; nil if there's nothing. The answer says
    /// whether to go on.
    @MainActor func question(before plan: SidebarSnapshot, includeTabs: Bool) -> (@MainActor () async -> Bool)? { nil }
    /// Makes the sidebar `plan`. `icons` are for tabs that are new here, as `icons()` has them.
    @MainActor func apply(_ plan: SidebarSnapshot, includeTabs: Bool, icons: [UUID: String]) {}
}

/// The app's own card (each app's UI/Prompt.swift); shared code only makes lines for it.
struct Prompt {
    struct Item: Hashable {
        var symbol: String
        var text: String
    }
}

/// Installed extensions and their running contexts (each app's Extensions/ExtensionManager.swift).
final class ExtensionManager: ExtensionPackages {
    static let shared = ExtensionManager()
    let records: [ExtensionRecord] = []
    let contexts: [String: WKWebExtensionContext] = [:]
    /// The running extension an extension page belongs to.
    func context(forPage url: URL?) -> WKWebExtensionContext? { nil }
    /// The extension's background may be waiting for the first page to load.
    func ensureBackgroundLoaded(_ id: String) {}
    func restartAfterFailedWorker(id: String) {}
    func trace(_ message: @autoclosure () -> String) {}
    /// A context's configuration, as a web view of the app's own can take it.
    static func extensionPageConfiguration(_ base: WKWebViewConfiguration, store: WKWebsiteDataStore? = nil) -> WKWebViewConfiguration { base }
    /// Whatever a page nobody sees needs to go on running.
    static func keepAwake(_ hidden: WKWebView) {}
    func record(store: String, id: String) -> ExtensionRecord? { nil }
    /// Installs, asking first, and says whether it's installed now.
    @MainActor func installNow(_ source: InstallSource, confirm: Bool = true) async -> Bool { false }
    /// Asks, then removes. Whether it was removed.
    @MainActor func confirmUninstall(id: String) async -> Bool { false }
    func setEnabled(_ enabled: Bool, id: String) {}
    func isAllowedInIncognito(_ id: String) -> Bool { false }
    /// The folder an extension is loaded from.
    func resourcesDirectory(forID id: String) -> URL? { nil }
    /// Asks the user for permissions of the extension's own optional ones.
    func requestNativePermissions(_ names: [String], context: WKWebExtensionContext, completion: @escaping (Bool) -> Void) {}
    /// Forgets saved optional permissions after `chrome.permissions.remove()`.
    func forgetOptionalPermissions(_ names: [String], id: String) {}
}

/// What the app adds to extensions' service workers (each app's Extensions folder or the feature's own).
enum ExtensionShimHost {
    /// Runs in the worker, inside the shim, once the rest of it has.
    static let workerScript = ""
}

/// What the app does as extensions listen to events Tuff sends them (each app's Extensions/ExtensionEventHost.swift).
enum ExtensionEventHost {
    static func subscribed(to event: String, extensionID: String, context: WKWebExtensionContext) {}
    static func listenerAdded(for event: String, extensionID: String) {}
    static func unsubscribed(from event: String) {}
    /// The tab's place in the main window; nil for one extensions aren't told of.
    static func index(of tab: any WKWebExtensionTab) -> Int? { nil }
    /// The tab with this web view, as `index(of:)` has it.
    static func index(of webView: WKWebView) -> Int? { nil }
    /// Whether it's the extension's side panel, which is in no tab.
    static func isSidePanel(_ webView: WKWebView, of extensionID: String) -> Bool { false }
    /// The tab at one of those places, or the showing one for none.
    static func page(at index: Any?) throws -> ExtensionTargetPage { ExtensionTargetPage(addresses: []) }
    /// The tabs extensions are told of that have a website in them, not an extension's own page.
    static var webPages: [ExtensionTargetPage] { [] }
    /// Whose bookmarks and reading list extensions see.
    static var bookmarksProfileID: UUID? { nil }
    static let notificationSettingsName = "Settings"
    /// The user answered a notification that's the app's own, not an extension's.
    static func answered(_ response: UNNotificationResponse) -> Bool { false }
}

/// The page an extension signs in on (each app's Extensions/ExtensionSignIn.swift).
final class ExtensionSignIn: NSObject {
    let webView = WKWebView()
    /// The user closed it.
    var closed: (() -> Void)?
    func show() {}
    func close() {}
}
