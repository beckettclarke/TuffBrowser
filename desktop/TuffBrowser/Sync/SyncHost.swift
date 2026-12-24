import AppKit

/// The Mac app's side of `SyncManager` (shared/HostContract.swift).
@MainActor
enum SyncHost {
    nonisolated static let kinds = SyncKind.allCases
    static let includesOpenTabs = false
    nonisolated static let didBecomeActive = NSApplication.didBecomeActiveNotification
    static let didResignActive = NSApplication.didResignActiveNotification
    static var isActive: Bool { NSApp.isActive }
    static func registerForPushes() { NSApp.registerForRemoteNotifications() }

    static var isReady: Bool { BrowserState.shared.restored }
    static var profiles: [UUID] { BrowserState.shared.profiles.filter { !$0.isPrivate }.map(\.id) }
    static func openTabs(profile: UUID) -> [SyncDevice.OpenTab] { openTabs(in: BrowserState.all, profile: profile) }

    /// Every restored normal window's, with their own favourites: Firefox has one tabs record per device.
    static func openTabs(in windows: [BrowserState], profile: UUID) -> [SyncDevice.OpenTab] {
        var open: [Tab] = []
        for window in windows where window.restored && !window.isPrivate {
            guard let owner = window.profiles.first(where: { $0.id == profile && !$0.isPrivate }) else { continue }
            open += owner.favorites
            for space in window.spaces where space.profileID == profile { open += space.allPinned + space.tabs }
        }
        return open.compactMap { tab in tab.url.map { SyncDevice.OpenTab(title: tab.displayTitle, url: $0, lastUsed: tab.lastActive) } }
    }

    static func openPage(_ url: URL) { BrowserState.shared.newTab(url: url, select: false) }
    static func tell(_ symbol: String, _ text: String) { BrowserState.shared.show(Toast(symbol: symbol, text: text)) }

    static func openSignIn(_ url: URL) -> UUID {
        AppDelegate.shared?.showMainWindow()
        return BrowserState.shared.newTab(url: url).id
    }

    static func signInReturned(tab id: UUID?) -> @MainActor (_ signedIn: Bool) -> Void {
        if let id, let (window, tab) = BrowserState.all.lazy.compactMap({ window in
            window.allTabs.first { $0.id == id }.map { (window, $0) }
        }).first {
            DispatchQueue.main.async { window.close(tab, force: true) }
        }
        let settingsWasOpen = AppDelegate.shared?.visibleSettingsWindow != nil
        return { signedIn in
            if settingsWasOpen || !signedIn { AppDelegate.shared?.showSettings(tab: .sync) }
        }
    }

    static var extensionStores: [String: [String: String]] { ExtensionSyncStorage.shared.allStores() }
    static func applyExtensionStores(_ stores: [String: [String: String]]) { ExtensionSyncStorage.shared.applySync(stores) }
}

extension SyncManager {
    func handleRedirect(_ url: URL, from tab: Tab?) -> Bool { handleRedirect(url, tab: tab?.id) }
}
