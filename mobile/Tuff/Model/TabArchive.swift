import Foundation

/// The tabs closed for being left unviewed, oldest first, in `archived-tabs.json` for 30 days. (The desktop
/// keeps its own in its session.)
enum TabArchive {
    static let url = Paths.appSupport.appendingPathComponent("archived-tabs.json")

    static func load(from file: URL = url) -> [ArchivedTab] {
        ArchivedTab.pruned(DataFile.loadList(ArchivedTab.self, from: file).value ?? [])
    }

    static func save(_ list: [ArchivedTab], to file: URL = url) {
        guard let data = try? JSONEncoder().encode(list) else { return }
        DataFile.write(data, to: file, item: .tabs)
    }
}

extension Browser {
    /// Puts tabs not viewed for as long as the setting says in the archive. Never the showing one, private
    /// ones, or those of pinned tabs and favourites.
    func archiveIdleTabs(now: Date = Date()) {
        // With the open tabs synced they're other devices' too, which may be using them.
        let shared = Sync.sharesOpenTabs
        guard settings.archiveAfterHours > 0, hasOwnTabs || !shared else { return }
        let cutoff = now.addingTimeInterval(-Double(settings.archiveAfterHours) * 3600)
        let keptID = sessionSelectedID
        let idle = allTabs.filter {
            $0.lastActive < cutoff && $0.savedID == nil && !$0.isPrivate && $0.id != selectedID && $0.id != keptID
                && !isShowing($0) && !$0.video.isFloating && $0.debugger == nil && !(shared && $0.spaceID != Self.ownID)
        }
        guard !idle.isEmpty else { return }
        for tab in idle {
            guard let url = tab.url else { continue }
            let profile = profileID(of: tab)
            archivedTabs.removeAll { $0.url == url && $0.spaceID == tab.spaceID && $0.profileID == profile }
            archivedTabs.append(ArchivedTab(id: UUID(), url: url, title: tab.displayTitle, spaceID: tab.spaceID, archivedAt: now, profileID: profile))
        }
        // On disk there before they're gone from the session.
        archivedTabs = ArchivedTab.pruned(archivedTabs, now: now)
        archiveChanged()
        idle.forEach(close)
    }

    /// Opens an archived tab again, in its space if that's still there.
    func restore(_ entry: ArchivedTab) {
        guard archivedTabs.contains(where: { $0.id == entry.id }) else { return }
        archivedTabs.removeAll { $0.id == entry.id }
        archiveChanged()
        if isIncognito { setIncognito(false) }
        if !hasOwnTabs, spaces.contains(where: { $0.id == entry.spaceID }) { switchSpace(to: entry.spaceID) }
        let tab = WebTab(url: entry.url, title: entry.title)
        takeBack(tab, space: entry.spaceID, profile: entry.profileID)
        if showsTabs { tabSwitcher?.close(to: tab) } else { select(tab) }
    }

    func forget(_ entries: [ArchivedTab]) {
        let gone = Set(entries.map(\.id))
        archivedTabs.removeAll { gone.contains($0.id) }
        archiveChanged()
    }
}
