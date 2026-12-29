import Foundation

// Sync's side of the pipe. The app sends its sidebar whenever it changes (`sidebar.update`) and the core keeps the last
// one, so `SyncManager` can look at it at any moment. What sync brings in goes back whole (`sidebar.apply`).

/// The app's sidebar as last sent, and the other things about it `SyncManager` asks for.
@MainActor
enum SidebarState {
    static var snapshot = SidebarSnapshot()
    /// Profiles in the app's order, the main window's first. Never Incognito's.
    static var profiles: [UUID] = []
    static var isRestored = false
    /// When each open tab was last used.
    static var lastUsed: [UUID: Date] = [:]
    static var openTabs: Set<UUID> = []
    static var icons: [UUID: String] = [:]
    /// Counts what sync has applied: an update the app sent before it had seen the last one is out of date.
    static var applied = 0

    static func update(_ p: Params) {
        guard p.int("applied", or: 0) >= applied else { return }
        snapshot = SidebarJSON.snapshot(p.values)
        profiles = snapshot.profiles.map(\.id)
        lastUsed = [:]
        openTabs = []
        for (id, time) in p["lastUsed"] as? [String: Double] ?? [:] {
            guard let id = UUID(uuidString: id) else { continue }
            lastUsed[id] = Date(timeIntervalSince1970: time)
            openTabs.insert(id)
        }
        if let new = p["icons"] as? [String: String] {
            for (id, icon) in new { if let id = UUID(uuidString: id) { icons[id] = icon } }
        }
        isRestored = true
    }
}

/// `SidebarSnapshot` as JSON.
enum SidebarJSON {
    static func snapshot(_ o: [String: Any]) -> SidebarSnapshot {
        var out = SidebarSnapshot()
        out.profiles = (o["profiles"] as? [[String: Any]] ?? []).compactMap { p in
            id(p).map { .init(id: $0, name: text(p, "name"), icon: text(p, "icon"), favorites: tabs(p["favorites"])) }
        }
        out.spaces = (o["spaces"] as? [[String: Any]] ?? []).compactMap { s in
            guard let id = id(s), let profile = (s["profile"] as? String).flatMap(UUID.init(uuidString:)) else { return nil }
            return .init(id: id, name: text(s, "name"), icon: text(s, "icon"), colorHex: text(s, "color"), profile: profile,
                         pinned: items(s["pinned"]), tabs: tabs(s["tabs"]))
        }
        return out
    }

    private static func id(_ o: [String: Any]) -> UUID? { (o["id"] as? String).flatMap(UUID.init(uuidString:)) }
    private static func text(_ o: [String: Any], _ name: String) -> String { o[name] as? String ?? "" }
    private static func tab(_ o: [String: Any]) -> SidebarSnapshot.Tab? {
        id(o).map { .init(id: $0, url: text(o, "url"), title: text(o, "title"), customTitle: o["customTitle"] as? String) }
    }
    private static func tabs(_ list: Any?) -> [SidebarSnapshot.Tab] { (list as? [[String: Any]] ?? []).compactMap(tab) }
    private static func items(_ list: Any?) -> [SidebarSnapshot.Item] {
        (list as? [[String: Any]] ?? []).compactMap { o in
            guard let children = o["items"] else { return tab(o).map(SidebarSnapshot.Item.tab) }
            return id(o).map {
                .folder(.init(id: $0, name: text(o, "name"), icon: o["icon"] as? String, color: o["color"] as? String, items: items(children)))
            }
        }
    }

    static func object(_ s: SidebarSnapshot) -> [String: Any] {
        ["profiles": s.profiles.map { ["id": $0.id.uuidString, "name": $0.name, "icon": $0.icon, "favorites": $0.favorites.map(object)] as [String: Any] },
         "spaces": s.spaces.map {
             ["id": $0.id.uuidString, "name": $0.name, "icon": $0.icon, "color": $0.colorHex, "profile": $0.profile.uuidString,
              "pinned": $0.pinned.map(object), "tabs": $0.tabs.map(object)] as [String: Any]
         }]
    }

    private static func object(_ t: SidebarSnapshot.Tab) -> [String: Any] {
        var out: [String: Any] = ["id": t.id.uuidString, "url": t.url, "title": t.title]
        if let custom = t.customTitle { out["customTitle"] = custom }
        return out
    }

    private static func object(_ item: SidebarSnapshot.Item) -> [String: Any] {
        switch item {
        case .tab(let tab): return object(tab)
        case .folder(let f):
            var out: [String: Any] = ["id": f.id.uuidString, "name": f.name, "items": f.items.map(object)]
            if let icon = f.icon { out["icon"] = icon }
            if let color = f.color { out["color"] = color }
            return out
        }
    }
}

struct SyncSidebar {
    let snapshot: SidebarSnapshot

    @MainActor init() { snapshot = SidebarState.snapshot }

    func sameLayout(as other: SyncSidebar) -> Bool { snapshot.sameLayout(as: other.snapshot) }

    func icons() -> (UUID) -> String? {
        let icons = MainActor.assumeIsolated { SidebarState.icons }
        return { icons[$0] }
    }

    @MainActor func question(before plan: SidebarSnapshot, includeTabs: Bool) -> (@MainActor () async -> Bool)? { nil }

    @MainActor func apply(_ plan: SidebarSnapshot, includeTabs: Bool, icons: [UUID: String]) {
        var plan = plan
        if !includeTabs {
            // Open tabs aren't sync's to change: the ones here stay.
            let mine = Dictionary(SidebarState.snapshot.spaces.map { ($0.id, $0.tabs) }) { first, _ in first }
            for i in plan.spaces.indices { plan.spaces[i].tabs = mine[plan.spaces[i].id] ?? [] }
        }
        let before = SidebarState.snapshot
        SidebarState.applied += 1
        SidebarState.snapshot = plan
        SidebarState.icons.merge(icons) { $1 }
        var data = SidebarJSON.object(plan)
        data["revision"] = SidebarState.applied
        // The app may have opened or pinned a tab that it hasn't told of yet, and needs to tell those from what sync takes away.
        data["before"] = SidebarJSON.object(before)
        data["includesTabs"] = includeTabs
        data["icons"] = Dictionary(icons.map { ($0.key.uuidString, $0.value) }) { first, _ in first }
        CoreEvents.send("sidebar.apply", data)
    }
}

@MainActor
enum SyncHost {
    nonisolated static let kinds: [SyncKind] = [.bookmarks, .history, .passwords, .tabs, .spaces]
    static var includesOpenTabs: Bool { HostState.shared.current.includesOpenTabs }
    static let didBecomeActive = Notification.Name("TuffAppActive")
    static let didResignActive = Notification.Name("TuffAppInactive")
    static var isActive: Bool { HostState.shared.current.isActive }
    static func registerForPushes() {}

    static var isReady: Bool { SidebarState.isRestored }
    static var profiles: [UUID] { SidebarState.profiles }

    static func openTabs(profile: UUID) -> [SyncDevice.OpenTab] {
        var tabs = SidebarState.snapshot.profiles.first { $0.id == profile }?.favorites ?? []
        for space in SidebarState.snapshot.spaces where space.profile == profile {
            tabs += space.pinned.flatMap(Self.tabs) + space.tabs
        }
        return tabs.filter { SidebarState.openTabs.contains($0.id) }.compactMap { tab in
            URL(string: tab.url).map { .init(title: tab.customTitle ?? tab.title, url: $0, lastUsed: SidebarState.lastUsed[tab.id] ?? .distantPast) }
        }
    }

    private static func tabs(_ item: SidebarSnapshot.Item) -> [SidebarSnapshot.Tab] {
        switch item {
        case .tab(let tab): [tab]
        case .folder(let folder): folder.allTabs
        }
    }

    static func openPage(_ url: URL) { CoreEvents.send("tabs.open", ["url": url.absoluteString]) }
    static func tell(_ symbol: String, _ text: String) { CoreEvents.send("toast", ["symbol": symbol, "text": text]) }

    static func openSignIn(_ url: URL) -> UUID {
        let id = UUID()
        CoreEvents.send("sync.signIn", ["url": url.absoluteString, "tab": id.uuidString])
        return id
    }

    static func signInReturned(tab: UUID?) -> @MainActor (_ signedIn: Bool) -> Void {
        if let tab { CoreEvents.send("sync.signInReturned", ["tab": tab.uuidString]) }
        return { CoreEvents.send("sync.signedIn", ["ok": $0]) }
    }

    static var extensionStores: [String: [String: String]] { [:] }
    static func applyExtensionStores(_ stores: [String: [String: String]]) {}
}

extension CoreHandlers {
    static let sync: [String: CoreServer.Handler] = [
        "sidebar.update": { p in
            let first = !SidebarState.isRestored
            SidebarState.update(p)
            Sync.sessionSaved(sidebarChanged: p.bool("changed", or: true))
            if first { Sync.start() }
            return nil
        },
        "sidebar.profileDeleted": { p in
            let id = try p.uuid("id")
            AutofillStore.shared.removeAll(for: id)
            Sync.profileDeleted(id)
            return nil
        },
        "app.active": { p in
            let on = p.bool("on", or: true)
            HostState.shared.update { $0.isActive = on }
            NotificationCenter.default.post(name: on ? SyncHost.didBecomeActive : SyncHost.didResignActive, object: nil)
            return nil
        },
        "sync.signIn": { _ in SyncManager.shared.beginSignIn(); return nil },
        /// True when that was the sign-in page's way back, which must not load.
        "sync.redirect": { p in SyncManager.shared.handleRedirect(try p.url("url"), tab: p.optionalUUID("tab")) },
        "sync.signOut": { _ in SyncManager.shared.signOut(); return nil },
        "sync.now": { _ in SyncManager.shared.syncNow(); return nil },
        "sync.finish": { _ in Sync.finish() },
        "sync.status": { _ in
            let sync = SyncManager.shared
            var out: [String: Any] = [
                "signedIn": sync.isSignedIn, "finishing": sync.finishingSignIn, "needsSignIn": sync.needsSignIn,
                "needsProfile": sync.needsProfile, "syncing": sync.status == .syncing,
                "includesOpenTabs": sync.includesOpenTabs,
                "kinds": SyncHost.kinds.map { ["id": $0.rawValue, "title": $0.title, "on": sync.isEnabled($0)] as [String: Any] },
                "devices": sync.devices.map { d in
                    ["id": d.id, "name": d.name, "type": d.type,
                     "tabs": d.tabs.map { ["title": $0.title, "url": $0.url.absoluteString, "lastUsed": $0.lastUsed.timeIntervalSince1970] as [String: Any] }]
                        as [String: Any]
                },
                "targets": sync.sendTargets.map { ["id": $0.id, "name": $0.name, "type": $0.type] },
            ]
            if case .failed(let why) = sync.status { out["error"] = why }
            if let account = sync.account { out["email"] = account.email }
            if let last = sync.lastSynced { out["lastSynced"] = last.timeIntervalSince1970 }
            if let profile = sync.profileID { out["profile"] = profile.uuidString }
            return out
        },
        "sync.setKind": { p in
            guard let kind = SyncKind(rawValue: try p.string("kind")) else { throw CoreError("There’s no such kind") }
            Sync.setEnabled(kind, p.bool("on"))
            return nil
        },
        "sync.setOpenTabs": { p in Sync.setIncludesOpenTabs(p.bool("on")); return nil },
        "sync.setProfile": { p in Sync.setProfile(try p.uuid("profile")); return nil },
        "sync.send": { p in
            let id = try p.string("target")
            guard let target = Sync.sendTargets.first(where: { $0.id == id }) else { throw CoreError("That device is gone") }
            Sync.send(try p.url("url"), title: p.text("title"), to: target)
            return nil
        },
    ]
}
