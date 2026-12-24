import SwiftUI
import UIKit

/// The iPhone app's side of `SyncManager` (shared/HostContract.swift).
@MainActor
enum SyncHost {
    nonisolated static let kinds: [SyncKind] = [.bookmarks, .history, .passwords, .tabs, .spaces, .extensionStorage]
    /// An iPhone's own tabs aren't in the spaces, so nothing of it is mixed in with the other devices'.
    static var includesOpenTabs: Bool { browser?.hasOwnTabs == true }
    nonisolated static let didBecomeActive = UIApplication.didBecomeActiveNotification
    static let didResignActive = UIApplication.willResignActiveNotification
    static var isActive: Bool { UIApplication.shared.applicationState == .active }
    static func registerForPushes() { UIApplication.shared.registerForRemoteNotifications() }

    private static var browser: Browser? { Browser.main }

    static var isReady: Bool { browser?.isRestored == true }
    static var profiles: [UUID] { browser?.profiles.map(\.id) ?? [] }

    static func openTabs(profile: UUID) -> [SyncDevice.OpenTab] {
        guard let browser else { return [] }
        return browser.allTabs.filter { !$0.isPrivate && browser.profileID(of: $0) == profile }
            .compactMap { tab in tab.url.map { SyncDevice.OpenTab(title: tab.displayTitle, url: $0, lastUsed: tab.lastActive) } }
    }

    static func openPage(_ url: URL) { browser?.takeIn(url) }
    static func tell(_ symbol: String, _ text: String) { browser?.tell(symbol, text) }

    static func openSignIn(_ url: URL) -> UUID {
        guard let browser else { return UUID() }
        browser.showsSettings = false
        if browser.isIncognito { browser.setIncognito(false) }
        let tab = browser.newTab(url: url, select: false)
        browser.showPage(tab)
        return tab.id
    }

    static func signInReturned(tab id: UUID?) -> @MainActor (_ signedIn: Bool) -> Void {
        if let browser, let tab = browser.allTabs.first(where: { $0.id == id }) { DispatchQueue.main.async { browser.close(tab) } }
        return { _ in browser?.openSettings(to: .sync) }
    }

    static var extensionStores: [String: [String: String]] { ExtensionSyncStorage.shared.allStores() }
    static func applyExtensionStores(_ stores: [String: [String: String]]) { ExtensionSyncStorage.shared.applySync(stores) }

    /// The app is going to the background: what changed here is sent before iOS suspends it, if that takes no
    /// longer than iOS gives.
    static func finishInBackground() {
        guard Sync.isSignedIn else { return }
        var work = UIBackgroundTaskIdentifier.invalid
        let end = { @MainActor in
            guard work != .invalid else { return }
            UIApplication.shared.endBackgroundTask(work)
            work = .invalid
        }
        work = UIApplication.shared.beginBackgroundTask { MainActor.assumeIsolated { end() } }
        Task {
            // The session has just been saved: sync looks whether it's different.
            try? await Task.sleep(for: .seconds(0.7))
            await finish(within: 20)
            end()
        }
    }

    /// Waits for a sync that's running or due.
    static func finish(within seconds: Double) async {
        let start = Date()
        while Sync.finish(), start.timeIntervalSinceNow > -seconds { try? await Task.sleep(for: .seconds(0.25)) }
    }
}

/// The spaces, pinned tabs, favourites and open tabs, for `SidebarSync`.
@MainActor
struct SyncSidebar {
    let snapshot: SidebarSnapshot

    init() { snapshot = Browser.main?.sidebarSnapshot() ?? SidebarSnapshot() }

    func sameLayout(as other: SyncSidebar) -> Bool { snapshot.sameLayout(as: other.snapshot) }

    func icons() -> (UUID) -> String? {
        var images: [UUID: UIImage] = [:]
        func note(_ tab: SidebarSnapshot.Tab) { images[tab.id] = URL(string: tab.url).flatMap(Favicons.shared.known) }
        func note(_ item: SidebarSnapshot.Item) {
            switch item {
            case .tab(let tab): note(tab)
            case .folder(let folder): folder.allTabs.forEach(note)
            }
        }
        snapshot.profiles.flatMap(\.favorites).forEach(note)
        for space in snapshot.spaces {
            space.pinned.forEach(note)
            space.tabs.forEach(note)
        }
        return { [images] id in images[id].flatMap(Self.encoded) }
    }

    /// Nothing here is lost that can't be opened again.
    func question(before plan: SidebarSnapshot, includeTabs: Bool) -> (@MainActor () async -> Bool)? { nil }

    func apply(_ plan: SidebarSnapshot, includeTabs: Bool, icons: [UUID: String]) {
        Browser.main?.applySidebar(plan, includeTabs: includeTabs, icons: icons)
    }

    /// As the desktop app sends them: 32 pixels, a PNG in a data: URL.
    private nonisolated static func encoded(_ image: UIImage) -> String? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let png = UIGraphicsImageRenderer(size: CGSize(width: 32, height: 32), format: format)
            .pngData { _ in image.draw(in: CGRect(x: 0, y: 0, width: 32, height: 32)) }
        return "data:image/png;base64," + png.base64EncodedString()
    }

    nonisolated static func image(fromDataURL string: String) -> UIImage? {
        guard string.hasPrefix("data:"), let comma = string.firstIndex(of: ",") else { return nil }
        let body = String(string[string.index(after: comma)...])
        let data = string[..<comma].hasSuffix(";base64") ? Data(base64Encoded: body) : body.removingPercentEncoding.map { Data($0.utf8) }
        return data.flatMap { UIImage(data: $0, scale: 3) }
    }
}

extension Browser {
    /// Only web pages sync.
    private static func syncs(_ url: URL?) -> Bool { ["http", "https"].contains(url?.scheme?.lowercased() ?? "") }

    private static func snapshot(_ site: SavedSite) -> SidebarSnapshot.Tab? {
        guard syncs(site.url) else { return nil }
        return .init(id: site.id, url: site.url.absoluteString, title: site.title, customTitle: site.name)
    }

    func sidebarSnapshot() -> SidebarSnapshot {
        func planned(_ item: PinnedItem) -> SidebarSnapshot.Item? {
            switch item {
            case .site(let site): Self.snapshot(site).map(SidebarSnapshot.Item.tab)
            case .folder(let folder): .folder(.init(id: folder.id, name: folder.name, icon: folder.icon, color: folder.color, items: folder.items.compactMap(planned)))
            }
        }
        return SidebarSnapshot(
            profiles: profiles.map {
                .init(id: $0.id, name: $0.name, icon: $0.icon ?? "person.fill", favorites: $0.favourites.compactMap(Self.snapshot))
            },
            spaces: spaces.map { space in
                .init(id: space.id, name: space.name, icon: space.icon, colorHex: space.colorHex, profile: space.profileID,
                      pinned: space.items.compactMap(planned),
                      tabs: allTabs.filter { $0.spaceID == space.id && $0.savedID == nil && Self.syncs($0.url) }
                        .map { .init(id: $0.id, url: $0.url!.absoluteString, title: $0.title, customTitle: nil) })
            })
    }

    /// Makes the spaces, pinned tabs and favourites `plan`, and with `includeTabs` the open tabs. Pages that stay
    /// open keep their web views.
    func applySidebar(_ plan: SidebarSnapshot, includeTabs: Bool, icons: [UUID: String]) {
        guard !plan.spaces.isEmpty else { return }
        func site(_ tab: SidebarSnapshot.Tab) -> SavedSite? {
            guard let url = URL(string: tab.url) else { return nil }
            if let icon = icons[tab.id], let image = SyncSidebar.image(fromDataURL: icon) { Favicons.shared.adopt(image, for: url) }
            return SavedSite(id: tab.id, url: url, title: tab.title, name: tab.customTitle)
        }
        let planned = Set(plan.spaces.flatMap { $0.pinned.flatMap(\.allIDs) } + plan.profiles.flatMap { $0.favorites.map(\.id) })
        /// `new`, with what sync can't carry put back where it was in `old`.
        func keeping<T>(_ new: [T], from old: [T], _ stays: (T) -> Bool) -> [T] {
            var result = new
            for (index, item) in old.enumerated() where stays(item) { result.insert(item, at: min(index, result.count)) }
            return result
        }
        let openFolders = Set(spaces.flatMap { $0.items.folders }.filter(\.isOpen).map(\.id))
        func items(_ planned: [SidebarSnapshot.Item]) -> [PinnedItem] {
            planned.compactMap { item in
                switch item {
                case .tab(let tab): site(tab).map(PinnedItem.site)
                case .folder(let folder):
                    .folder(SavedFolder(id: folder.id, name: folder.name, icon: folder.icon, color: folder.color, items: items(folder.items),
                                        isOpen: openFolders.contains(folder.id)))
                }
            }
        }

        var profiles = profiles
        for profile in plan.profiles {
            let favourites = profile.favorites.compactMap(site)
            if let index = profiles.firstIndex(where: { $0.id == profile.id }) {
                profiles[index].name = profile.name
                profiles[index].favourites = keeping(favourites, from: profiles[index].favourites) { !planned.contains($0.id) && !Self.syncs($0.url) }
            } else {
                profiles.append(Profile(id: profile.id, name: profile.name, icon: profile.icon, favourites: favourites))
            }
        }
        let spaces = plan.spaces.map { space in
            let old = self.spaces.first { $0.id == space.id }
            return Space(id: space.id, name: space.name, icon: space.icon, colorHex: space.colorHex, profileID: space.profile,
                         items: keeping(items(space.pinned), from: old?.items ?? []) {
                             if case .site(let site) = $0 { !planned.contains(site.id) && !Self.syncs(site.url) } else { false }
                         })
        }
        var tabs: [UUID: [WebTab]]?
        if includeTabs {
            // Older than what's open here, so that they aren't the cards in front.
            let before = Date(timeIntervalSinceNow: -3600)
            let known = Dictionary(allTabs.map { ($0.id, $0) }) { first, _ in first }
            tabs = [:]
            for space in plan.spaces {
                tabs![space.id] = space.tabs.enumerated().compactMap { index, planned in
                    guard let url = URL(string: planned.url) else { return nil }
                    if let tab = known[planned.id] {
                        if !tab.isLoaded, tab.url.map({ !$0.isSamePage(as: url) }) ?? true { tab.move(to: url, title: planned.title) }
                        return tab
                    }
                    if let icon = icons[planned.id], let image = SyncSidebar.image(fromDataURL: icon) { Favicons.shared.adopt(image, for: url) }
                    // It was a pinned tab, open here: that page goes on as the ordinary tab it now is.
                    if let open = allTabs.first(where: { $0.savedID == planned.id }) {
                        return WebTab(id: planned.id, url: open.url, title: open.title, restoring: open.interactionState, lastActive: open.lastActive)
                    }
                    return WebTab(id: planned.id, url: url, title: planned.title, lastActive: before.addingTimeInterval(-Double(index)))
                }
            }
        }
        replace(profiles: profiles, spaces: spaces, tabs: tabs)
    }
}

extension Sync {
    /// The open tabs in the spaces are other devices' too.
    static var sharesOpenTabs: Bool { isSignedIn && lead.isEnabled(.spaces) && lead.includesOpenTabs }
    /// The same, and it was the user's own choice: so it was before iPhones had tabs of their own.
    static var choseToShareOpenTabs: Bool { sharesOpenTabs && lead.choseOpenTabs }
}
