import Foundation

/// Two tabs shown side by side whenever either is the showing one, where the window is wide enough.
struct TabSplit: Codable, Equatable {
    var leading: UUID
    var trailing: UUID
    /// How much of the width the leading one has.
    var fraction = 0.5

    static let fractions = 0.25...0.75

    func contains(_ id: UUID) -> Bool { leading == id || trailing == id }
    func other(than id: UUID) -> UUID { leading == id ? trailing : leading }
}

extension Browser {
    /// The split a tab is in, as long as both its tabs are open in the same space.
    func split(of id: UUID?) -> TabSplit? {
        guard let id, let split = splits.first(where: { $0.contains(id) }),
              let one = allTabs.first(where: { $0.id == split.leading }), let two = allTabs.first(where: { $0.id == split.trailing }),
              one.spaceID == two.spaceID else { return nil }
        return split
    }

    /// The tab beside `tab`.
    func partner(of tab: WebTab) -> WebTab? {
        guard let split = split(of: tab.id) else { return nil }
        let id = split.other(than: tab.id)
        return allTabs.first { $0.id == id }
    }

    /// The panes on screen, leading first; nil when there's only one page.
    var shownSplit: (split: TabSplit, leading: WebTab, trailing: WebTab)? {
        guard isWide, let split = split(of: selectedID), let one = allTabs.first(where: { $0.id == split.leading }),
              let two = allTabs.first(where: { $0.id == split.trailing }) else { return nil }
        return (split, one, two)
    }

    /// Its page is on screen, whether or not it's the one the address bar is for.
    func isShowing(_ tab: WebTab) -> Bool {
        guard !showsTabs else { return false }
        return selectedID == tab.id || shownSplit?.split.contains(tab.id) == true
    }

    /// Shows `tab` beside the showing page, on the side asked for. In a split already, it takes the place of the
    /// page on that side.
    func openInSplit(_ tab: WebTab, leading: Bool = false) {
        guard let selectedID, tab.spaceID == selectedTab?.spaceID else { return }
        var stays = selectedID
        if let shown = split(of: selectedID) {
            stays = leading ? shown.trailing : shown.leading
            // The page dropped from the other side of the same split: the sides change over.
            if stays == tab.id { return swapSplit() }
        }
        guard stays != tab.id else { return }
        let fraction = split(of: selectedID)?.fraction ?? 0.5
        splits.removeAll { $0.contains(stays) || $0.contains(tab.id) }
        splits.append(TabSplit(leading: leading ? tab.id : stays, trailing: leading ? stays : tab.id, fraction: fraction))
        select(tab)
    }

    /// The showing page has the window to itself again. Both stay open.
    func leaveSplit() {
        guard let selectedID else { return }
        splits.removeAll { $0.contains(selectedID) }
        sessionChanged()
    }

    func swapSplit() { changeSplit { $0 = TabSplit(leading: $0.trailing, trailing: $0.leading, fraction: 1 - $0.fraction) } }

    func resizeSplit(to fraction: Double) {
        changeSplit { $0.fraction = min(max(fraction, TabSplit.fractions.lowerBound), TabSplit.fractions.upperBound) }
    }

    private func changeSplit(_ change: (inout TabSplit) -> Void) {
        guard let selectedID, let index = splits.firstIndex(where: { $0.contains(selectedID) }) else { return }
        change(&splits[index])
        sessionChanged()
    }

    /// Asks for the page to go beside the showing one: an open tab, or a new page.
    func askForSplit() {
        guard selectedTab?.url != nil else { return }
        openSearch()
        splitAsked = true
    }
}
