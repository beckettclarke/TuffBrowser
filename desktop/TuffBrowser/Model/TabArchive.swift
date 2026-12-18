import Foundation

/// A tab that "Close tabs I haven’t viewed in" closed: kept for 30 days, listed in History
/// (tuff://history › Archived Tabs) and found by the command bar, so nothing it closes is lost.
struct ArchivedTab: Codable, Identifiable {
    var id: UUID
    var url: URL
    var title: String
    /// The space it was in, so restoring puts it back there.
    var spaceID: UUID
    var archivedAt: Date
    var profileID: UUID?

    static let keptFor: TimeInterval = 30 * 24 * 3600
    /// Plenty for 30 days, and a bound on what the session file carries.
    static let limit = 2000

    /// Drops what is older than 30 days, and the oldest past the limit.
    static func pruned(_ list: [ArchivedTab], now: Date = Date()) -> [ArchivedTab] {
        let cutoff = now.addingTimeInterval(-keptFor)
        return Array(list.filter { $0.archivedAt >= cutoff }.suffix(limit))
    }
}

extension BrowserState {
    /// Keeps a tab that is being closed automatically.
    func archive(_ tab: Tab) {
        guard !isPrivate, let url = tab.url, let space = space(containing: tab) else { return }
        archivedTabs.removeAll { $0.url == url && $0.spaceID == space.id && ($0.profileID ?? space.profileID) == space.profileID }
        archivedTabs.append(ArchivedTab(
            id: UUID(), url: url, title: tab.displayTitle, spaceID: space.id, archivedAt: Date(), profileID: space.profileID
        ))
        archivedTabs = ArchivedTab.pruned(archivedTabs)
        scheduleSave()
    }

    /// The archive for one profile, newest first: tabs from its spaces, and from spaces since
    /// deleted. `query` matches every word in the title or address.
    func archived(profileID: UUID, query: String = "", limit: Int = .max) -> [ArchivedTab] {
        let pruned = ArchivedTab.pruned(archivedTabs)
        if pruned.count != archivedTabs.count {
            archivedTabs = pruned
            scheduleSave()
        }
        let owned = Set(spaces.filter { $0.profileID == profileID }.map(\.id))
        let words = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        var result: [ArchivedTab] = []
        for entry in archivedTabs.reversed() where entry.profileID.map({ $0 == profileID }) ?? owned.contains(entry.spaceID) {
            if !words.isEmpty {
                let haystack = entry.title.lowercased() + " " + entry.url.absoluteString.lowercased()
                guard words.allSatisfy(haystack.contains) else { continue }
            }
            result.append(entry)
            if result.count >= limit { break }
        }
        return result
    }

    /// Opens an archived tab again in its space (or the current one, if that space is gone),
    /// takes it out of the archive, and shows it.
    @discardableResult
    func restoreArchived(id: UUID) -> Tab? {
        guard let index = archivedTabs.firstIndex(where: { $0.id == id }) else { return nil }
        guard let space = reopeningSpace(original: archivedTabs[index].spaceID, owner: archivedTabs[index].profileID) else { return nil }
        let entry = archivedTabs.remove(at: index)
        if space !== currentSpace, let i = spaces.firstIndex(where: { $0 === space }) { switchSpace(to: i) }
        let tab = Tab(url: entry.url, title: entry.title)
        tab.browser = self
        let at = AppSettings.shared.tabs.newTabPosition == .top ? 0 : space.tabItems.count
        animate { space.insertTab(tab, at: at) }
        tab.wake()
        ext?.didOpen(tab)
        select(tab)
        scheduleSave()
        return tab
    }

    /// Removes one tab from the archive.
    func forgetArchived(id: UUID) {
        archivedTabs.removeAll { $0.id == id }
        scheduleSave()
    }
}
