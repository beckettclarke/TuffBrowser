import AppKit

typealias SyncSidebar = WindowSidebars

/// Zen has one layout per device. Combine the normal windows for the wire, but
/// remember which window owns each space and favourite when applying a remote edit.
struct WindowSidebars {
    let windows: [BrowserState]
    private(set) var snapshot = SidebarSnapshot()
    private var spaceOwner: [UUID: Int] = [:]
    private var favoriteOwner: [UUID: Int] = [:]

    init(_ states: [BrowserState] = BrowserState.all) {
        windows = states.filter { !$0.isPrivate && $0.restored }
        var profiles: [UUID: Int] = [:]
        for (index, window) in windows.enumerated() {
            let local = window.sidebarSnapshot()
            for profile in local.profiles {
                for tab in profile.favorites { favoriteOwner[tab.id] = index }
                if let i = profiles[profile.id] {
                    snapshot.profiles[i].favorites += profile.favorites
                } else {
                    profiles[profile.id] = snapshot.profiles.count
                    snapshot.profiles.append(profile)
                }
            }
            for space in local.spaces { spaceOwner[space.id] = index }
            snapshot.spaces += local.spaces
        }
    }

    func sameLayout(as other: WindowSidebars) -> Bool {
        windows.elementsEqual(other.windows, by: { $0 === $1 })
            && spaceOwner == other.spaceOwner && favoriteOwner == other.favoriteOwner
            && snapshot.sameLayout(as: other.snapshot)
    }

    /// A tab's icon as other devices get it. Used off the main thread; each image is encoded once.
    func icons() -> (UUID) -> String? {
        let images = windows.flatMap(\.allTabs).reduce(into: [UUID: NSImage]()) { result, tab in
            if let image = tab.favicon { result[tab.id] = image }
        }
        return { images[$0].flatMap(BrowserState.cachedSyncIcon) }
    }

    /// `plan` would close a PDF with unsaved changes: asks what to do with one. The windows are all looked at
    /// before any is changed.
    @MainActor
    func question(before plan: SidebarSnapshot, includeTabs: Bool) -> (@MainActor () async -> Bool)? {
        for (window, part) in distribute(plan) {
            if let tab = window.editedPDFsAtRisk(in: part, includeTabs: includeTabs).first {
                return { await window.keepPDFChanges(in: [tab], before: "apply synced spaces") }
            }
        }
        return nil
    }

    func apply(_ plan: SidebarSnapshot, includeTabs: Bool, icons: [UUID: String]) {
        for (window, part) in distribute(plan) { window.applySidebar(part, includeTabs: includeTabs, icons: icons) }
    }

    /// New remote spaces and favourites start in the main window. Existing items
    /// stay in their own windows even when the server reorders the combined layout.
    func distribute(_ plan: SidebarSnapshot) -> [(BrowserState, SidebarSnapshot)] {
        var plans = Array(repeating: SidebarSnapshot(), count: windows.count)
        guard !plans.isEmpty else { return [] }
        for space in plan.spaces { plans[spaceOwner[space.id] ?? 0].spaces.append(space) }
        for profile in plan.profiles {
            var empty = profile
            empty.favorites = []
            for index in plans.indices { plans[index].profiles.append(empty) }
            let i = plans[0].profiles.count - 1
            for tab in profile.favorites {
                plans[favoriteOwner[tab.id] ?? 0].profiles[i].favorites.append(tab)
            }
        }
        for index in plans.indices where plans[index].spaces.isEmpty {
            // The server removed this window's last space. Leave a usable blank
            // space instead of retaining the deleted one or copying another window.
            let window = windows[index]
            plans[index].spaces = [.init(id: UUID(), name: "Home", icon: "bookmark.fill",
                                         colorHex: Space.palette[0], profile: window.currentProfile.id, pinned: [], tabs: [])]
        }
        return Array(zip(windows, plans))
    }
}

/// Sidebar sync on the live window: reading its spaces, tabs and favourites, and making them
/// match what the server has (`SidebarSync.plan`).
extension BrowserState {
    /// Only web pages sync; Tuff's own pages and blank tabs stay where they are.
    private static func syncable(_ url: URL?) -> URL? {
        guard let url, ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        return url
    }

    private func syncTab(_ tab: Tab, pinned: Bool) -> SidebarSnapshot.Tab? {
        guard let url = Self.syncable(pinned ? tab.homeURL ?? tab.url : tab.url) else { return nil }
        return SidebarSnapshot.Tab(id: tab.id, url: url.absoluteString, title: tab.title, customTitle: tab.customTitle)
    }

    /// A space's sidebar as sync sees it. In the unified tab area, folders and the tabs that were
    /// pinned (they keep their `homeURL`) live among the open tabs, but on the wire they are still
    /// pinned, as they are with the layout off: turning it on must not look to other devices as if
    /// the pinned tabs were deleted (or, with open tabs not synced, as if they were gone).
    func syncSections(of space: Space) -> (pinned: [PinnedItem], tabs: [Tab]) {
        var pinned = space.pinnedItems
        var tabs: [Tab] = []
        for item in space.tabItems {
            if let tab = item.tab, tab.homeURL == nil { tabs.append(tab) } else { pinned.append(item) }
        }
        return (pinned, tabs)
    }

    func sidebarSnapshot() -> SidebarSnapshot {
        func snapItem(_ item: PinnedItem) -> SidebarSnapshot.Item? {
            switch item {
            case .tab(let tab):
                return syncTab(tab, pinned: true).map(SidebarSnapshot.Item.tab)
            case .folder(let folder):
                return .folder(SidebarSnapshot.Folder(id: folder.id, name: folder.name, icon: folder.icon, color: folder.color, items: folder.items.compactMap(snapItem)))
            }
        }
        return SidebarSnapshot(
            profiles: profiles.filter { !$0.isPrivate }.map { profile in
                SidebarSnapshot.Profile(id: profile.id, name: profile.name, icon: profile.icon, favorites: profile.favorites.compactMap { syncTab($0, pinned: true) })
            },
            spaces: spaces.map { space in
                let sections = syncSections(of: space)
                return SidebarSnapshot.Space(
                    id: space.id, name: space.name, icon: space.icon, colorHex: space.colorHex, profile: space.profileID,
                    pinned: sections.pinned.compactMap(snapItem),
                    tabs: sections.tabs.compactMap { syncTab($0, pinned: false) }
                )
            }
        )
    }

    /// A tab's icon for another device: a small PNG as a data: URL.
    func syncIcon(for id: UUID) -> String? {
        guard let image = allTabs.first(where: { $0.id == id })?.favicon else { return nil }
        return Self.cachedSyncIcon(image)
    }

    /// `encodedSyncIcon`, done once per image: every Spaces sync asks again for the icons of
    /// tabs it uploads, and a tab's favicon is replaced, never changed in place. The cache holds
    /// on to the images it knows, so one can't be mistaken for another made at the same address.
    static func cachedSyncIcon(_ image: NSImage) -> String? {
        if let known = syncIconCache.object(forKey: image) { return known as String }
        guard let encoded = encodedSyncIcon(image) else { return nil }
        syncIconCache.setObject(encoded as NSString, forKey: image)
        return encoded
    }

    private static let syncIconCache: NSCache<NSImage, NSString> = {
        let cache = NSCache<NSImage, NSString>()
        cache.countLimit = 512
        return cache
    }()

    static func encodedSyncIcon(_ image: NSImage) -> String? {
        let size = NSSize(width: 32, height: 32)
        let small = NSImage(size: size, flipped: false) { rect in
            image.draw(in: rect)
            return true
        }
        guard let tiff = small.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return nil }
        return "data:image/png;base64," + png.base64EncodedString()
    }

    /// Tabs outside the sync model survive only if their containing space, folder
    /// or profile survives. A change of profile can also tear down a PDF's web view.
    func editedPDFsAtRisk(in plan: SidebarSnapshot, includeTabs: Bool) -> [Tab] {
        let edited = allTabs.filter { $0.pdf?.hasUnsavedChanges == true }
        guard !edited.isEmpty else { return [] }
        var owners: [UUID: UUID] = [:]
        var folders: [UUID: UUID] = [:]
        for profile in plan.profiles {
            for tab in profile.favorites { owners[tab.id] = profile.id }
        }
        func noteItem(_ item: SidebarSnapshot.Item, profile: UUID) {
            switch item {
            case .tab(let tab): owners[tab.id] = profile
            case .folder(let folder):
                folders[folder.id] = profile
                for child in folder.items { noteItem(child, profile: profile) }
            }
        }
        for space in plan.spaces {
            for item in space.pinned { noteItem(item, profile: space.profile) }
            if includeTabs { for tab in space.tabs { owners[tab.id] = space.profile } }
        }
        return edited.filter { tab in
            guard let owner = profile(containing: tab)?.id else { return true }
            if let next = owners[tab.id] { return next != owner }
            guard let space = space(containing: tab) else {
                return syncTab(tab, pinned: true) != nil || !plan.profiles.contains { $0.id == owner }
            }
            let open = syncSections(of: space).tabs.contains { $0 === tab }
            if (!open || includeTabs) && syncTab(tab, pinned: !open) != nil { return true }
            if let folder = space.folder(containing: tab) { return folders[folder.id] != owner }
            return !plan.spaces.contains { $0.id == space.id && $0.profile == owner }
        }
    }

    /// Makes the sidebar `plan`. Tabs that stay keep their pages and web views; tabs that sync
    /// can't carry (Tuff's own pages, blank tabs) stay where they were. `icons` are data: URLs
    /// for new tabs' icons.
    func applySidebar(_ plan: SidebarSnapshot, includeTabs: Bool, icons: [UUID: String]) {
        guard !plan.spaces.isEmpty else { return }
        let previous = selectedTab
        let shownSpace = currentSpace.id
        func visitTabs(_ visit: (Tab, UUID) -> Void) {
            for profile in profiles { for tab in profile.favorites { visit(tab, profile.id) } }
            for space in spaces { space.forEachTab { visit($0, space.profileID) } }
        }
        var before: [Tab] = []
        var pool: [UUID: (tab: Tab, profile: UUID?)] = [:]
        visitTabs { tab, owner in
            before.append(tab)
            pool[tab.id] = (tab, owner)
        }
        // Everything the plan places. Zen syncs pages Tuff doesn't send (about: addresses, say), so a tab
        // can be in the plan and also look like one sync can't carry: it must not be put back too.
        var kept = Set<UUID>()
        func notePlanned(_ items: [SidebarSnapshot.Item]) {
            for item in items {
                switch item {
                case .tab(let tab): kept.insert(tab.id)
                case .folder(let folder): notePlanned(folder.items)
                }
            }
        }
        for profile in plan.profiles { kept.formUnion(profile.favorites.map(\.id)) }
        for space in plan.spaces {
            notePlanned(space.pinned)
            if includeTabs { kept.formUnion(space.tabs.map(\.id)) }
        }
        var created: [Tab] = []

        func make(_ s: SidebarSnapshot.Tab, pinned: Bool) -> Tab {
            let url = URL(string: s.url)
            if let tab = pool[s.id]?.tab {
                if pinned {
                    if let url, tab.homeURL.map({ !Tab.samePage($0, url) }) ?? true {
                        tab.homeURL = url
                        tab.applySyncedPage(url, title: s.title)
                    }
                } else {
                    tab.homeURL = nil
                    if let url, !tab.isAwake, tab.url.map({ !Tab.samePage($0, url) }) ?? true {
                        tab.applySyncedPage(url, title: s.title)
                    }
                }
                tab.customTitle = s.customTitle
                return tab
            }
            let tab = Tab(id: s.id, url: url, title: s.title, homeURL: pinned ? url : nil)
            tab.customTitle = s.customTitle
            if tab.favicon == nil, let icon = icons[s.id], let image = Self.image(fromDataURL: icon) { tab.favicon = image }
            pool[s.id] = (tab, nil)
            created.append(tab)
            return tab
        }
        /// `new`, with the tabs sync doesn't carry put back where they were in `old`.
        func keeping(_ new: [Tab], from old: [Tab], pinned: Bool) -> [Tab] {
            var result = new
            for (index, tab) in old.enumerated() where syncTab(tab, pinned: pinned) == nil {
                guard kept.insert(tab.id).inserted else { continue }
                result.insert(tab, at: min(index, result.count))
            }
            return result
        }

        // Profiles: new ones for containers Tuff had no profile for; renamed ones.
        var profileByID: [UUID: Profile] = [:]
        for profile in profiles { profileByID[profile.id] = profile }
        for p in plan.profiles {
            if let profile = profileByID[p.id] {
                if profile.name != p.name {
                    profile.name = p.name
                    profileDidChange(profile)
                }
            } else {
                let profile = Profile(id: p.id, name: p.name, icon: p.icon)
                profileByID[p.id] = profile
                registerProfile(profile)
            }
            let profile = profileByID[p.id]!
            profile.favorites = keeping(p.favorites.map { make($0, pinned: true) }, from: profile.favorites, pinned: true)
        }

        var folderByID: [UUID: Folder] = [:]
        for space in spaces { for folder in space.folders { folderByID[folder.id] = folder } }
        var spaceByID: [UUID: Space] = [:]
        for space in spaces { spaceByID[space.id] = space }
        var next: [Space] = []
        for s in plan.spaces {
            let space = spaceByID[s.id] ?? Space(id: s.id, name: s.name, icon: s.icon, colorHex: s.colorHex, profileID: s.profile)
            space.name = s.name
            space.icon = s.icon
            space.colorHex = s.colorHex
            space.profileID = s.profile
            let current = syncSections(of: space)

            func buildItems(_ planned: [SidebarSnapshot.Item], from oldItems: [PinnedItem]) -> [PinnedItem] {
                var result: [PinnedItem] = planned.map { item in
                    switch item {
                    case .tab(let t):
                        return .tab(make(t, pinned: true))
                    case .folder(let f):
                        let folder = folderByID[f.id] ?? Folder(id: f.id, name: f.name, isOpen: false, color: f.color, icon: f.icon)
                        let oldChildren = folder.items
                        folder.name = f.name
                        folder.icon = f.icon
                        folder.color = f.color
                        folder.items = buildItems(f.items, from: oldChildren)
                        return .folder(folder)
                    }
                }
                for (index, item) in oldItems.enumerated() {
                    guard let tab = item.tab, syncTab(tab, pinned: true) == nil, kept.insert(tab.id).inserted else { continue }
                    result.insert(item, at: min(index, result.count))
                }
                return result
            }
            space.pinnedItems = buildItems(s.pinned, from: current.pinned)
            if includeTabs {
                space.tabs = keeping(s.tabs.map { make($0, pinned: false) }, from: current.tabs, pinned: false)
            } else {
                kept.formUnion(current.tabs.map(\.id))
                space.tabs = current.tabs
            }
            space.applyUnifiedTabArea(AppSettings.shared.tabs.unifiedTabArea)
            next.append(space)
        }

        // Whatever is gone from the server is gone here.
        for tab in before where !kept.contains(tab.id) {
            ext?.didClose(tab)
            tab.tearDown()
        }
        for space in next {
            if let id = space.selectedTabID, tab(withID: id, in: space) == nil {
                space.selectedTabID = (space.tabs.first ?? space.allPinned.first)?.id
            }
        }
        spaces = next
        // A tab can switch profiles without either space changing. A rebuilt view
        // looks up its store through the new layout, so install that layout first.
        visitTabs { tab, owner in
            if let old = pool[tab.id]?.profile, old != owner, let profile = profileByID[owner] {
                tab.moveToDataStore(profile.dataStore)
            }
        }
        pruneSplits()
        currentSpaceIndex = spaces.firstIndex { $0.id == shownSpace } ?? min(currentSpaceIndex, spaces.count - 1)
        pagerPosition = Double(currentSpaceIndex)
        if !created.isEmpty { adopt(created) }
        if selectedTab !== previous {
            spaceDidChange(previous: previous)
        } else {
            scheduleSave()
        }
    }

    private static func image(fromDataURL string: String) -> NSImage? {
        guard string.hasPrefix("data:"), let comma = string.firstIndex(of: ",") else { return nil }
        let header = string[..<comma]
        let body = String(string[string.index(after: comma)...])
        let data = header.hasSuffix(";base64") ? Data(base64Encoded: body) : body.removingPercentEncoding.map { Data($0.utf8) }
        return data.flatMap(NSImage.init(data:))
    }
}
