import AppKit
import Observation

/// One entry in a space's pinned section or general tab area: a tab or a folder.
enum PinnedItem: Identifiable {
    case tab(Tab)
    case folder(Folder)

    var id: UUID {
        switch self {
        case .tab(let tab): tab.id
        case .folder(let folder): folder.id
        }
    }

    var tab: Tab? { if case .tab(let tab) = self { tab } else { nil } }
    var folder: Folder? { if case .folder(let folder) = self { folder } else { nil } }
}

typealias TabItem = PinnedItem

/// Two to four tabs shown side by side. The split shows whenever the space's selected tab is one
/// of them; the selected one is the pane that has the keyboard (the "focused" pane).
struct SplitPair: Equatable, Codable {
    static let maxPanes = 4
    static let minPaneFraction = 0.15
    static let fractionRange = 0.2...0.8

    /// Ordered tab IDs from left to right (2...4 panes).
    var tabs: [UUID]
    /// Normalized width fractions for each pane (same count as `tabs`, sum == 1.0).
    var weights: [Double]

    init(leading: UUID, trailing: UUID, fraction: Double = 0.5) {
        let clamped = min(max(fraction, Self.fractionRange.lowerBound), Self.fractionRange.upperBound)
        tabs = [leading, trailing]
        weights = [clamped, 1 - clamped]
    }

    init(tabs: [UUID], weights: [Double]? = nil) {
        let capped = Array(tabs.prefix(Self.maxPanes))
        self.tabs = capped
        if let weights, weights.count == capped.count, weights.allSatisfy({ $0 > 0 }) {
            let sum = weights.reduce(0, +)
            self.weights = sum > 0 ? weights.map { $0 / sum } : Self.evenWeights(count: capped.count)
        } else {
            self.weights = Self.evenWeights(count: capped.count)
        }
    }

    static func evenWeights(count: Int) -> [Double] {
        guard count > 0 else { return [] }
        return Array(repeating: 1.0 / Double(count), count: count)
    }

    var leading: UUID {
        get { tabs.first ?? UUID() }
        set { if !tabs.isEmpty { tabs[0] = newValue } }
    }

    var trailing: UUID {
        get { tabs.count > 1 ? tabs[1] : (tabs.last ?? UUID()) }
        set { if tabs.count > 1 { tabs[1] = newValue } }
    }

    /// The leading pane's share of the width (exact for 2-pane splits).
    var fraction: Double {
        get { weights.first ?? 0.5 }
        set {
            guard tabs.count == 2 else { return }
            let clamped = min(max(newValue, Self.fractionRange.lowerBound), Self.fractionRange.upperBound)
            weights = [clamped, 1 - clamped]
        }
    }

    var canAddPane: Bool { tabs.count < Self.maxPanes }

    func contains(_ id: UUID?) -> Bool {
        guard let id else { return false }
        return tabs.contains(id)
    }

    /// The next pane after `id` (wrapping around), if `id` is in the split.
    func partner(of id: UUID?) -> UUID? {
        guard let id, let idx = tabs.firstIndex(of: id), tabs.count >= 2 else { return nil }
        return tabs[(idx + 1) % tabs.count]
    }

    /// Every pane in this split other than `id`.
    func others(excluding id: UUID?) -> [UUID] {
        tabs.filter { $0 != id }
    }

    /// Adjusts the boundary between pane `index` and `index + 1`, preserving both panes' minimum width.
    mutating func adjustDivider(at index: Int, delta: Double) {
        guard index >= 0, index + 1 < weights.count else { return }
        let pairSum = weights[index] + weights[index + 1]
        let minShare = min(Self.minPaneFraction, pairSum / 2)
        let nextLeft = min(max(weights[index] + delta, minShare), pairSum - minShare)
        weights[index] = nextLeft
        weights[index + 1] = pairSum - nextLeft
    }

    /// Removes `id` from the split; returns `false` if fewer than 2 panes remain.
    mutating func removing(_ id: UUID) -> Bool {
        guard let idx = tabs.firstIndex(of: id) else { return tabs.count >= 2 }
        tabs.remove(at: idx)
        if idx < weights.count { weights.remove(at: idx) }
        guard tabs.count >= 2 else { return false }
        let sum = weights.reduce(0, +)
        weights = sum > 0 ? weights.map { $0 / sum } : Self.evenWeights(count: tabs.count)
        return true
    }

    mutating func resetWeights() {
        weights = Self.evenWeights(count: tabs.count)
    }

    private enum CodingKeys: String, CodingKey {
        case leading, trailing, fraction, tabs, weights
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let decodedTabs = try c.decodeIfPresent([UUID].self, forKey: .tabs), decodedTabs.count >= 2 {
            let decodedWeights = try c.decodeIfPresent([Double].self, forKey: .weights)
            self.init(tabs: decodedTabs, weights: decodedWeights)
        } else {
            let leading = try c.decode(UUID.self, forKey: .leading)
            let trailing = try c.decode(UUID.self, forKey: .trailing)
            let fraction = try c.decodeIfPresent(Double.self, forKey: .fraction) ?? 0.5
            self.init(leading: leading, trailing: trailing, fraction: fraction)
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        if tabs.count == 2 {
            try c.encode(tabs[0], forKey: .leading)
            try c.encode(tabs[1], forKey: .trailing)
            try c.encode(fraction, forKey: .fraction)
        }
        try c.encode(tabs, forKey: .tabs)
        try c.encode(weights, forKey: .weights)
    }
}

@Observable
final class Space: Identifiable {
    let id: UUID
    var name: String
    /// SF Symbol name.
    var icon: String
    /// Window tint used while this space is showing.
    var colorHex: String
    /// The profile this space belongs to (see `Profile`).
    var profileID: UUID
    /// The pinned section in sidebar order: pinned tabs and folders of pinned tabs, mixed.
    var pinnedItems: [PinnedItem] = []
    /// The general tab area in sidebar / strip order: regular tabs, and (in unified tab area
    /// mode) folders of regular tabs mixed freely among them.
    var tabItems: [TabItem] = []
    var selectedTabID: UUID?
    /// Two of the space's tabs shown side by side (see `SplitPair`).
    var split: SplitPair?

    init(id: UUID = UUID(), name: String, icon: String, colorHex: String, profileID: UUID) {
        self.id = id
        self.name = name
        self.icon = icon
        self.colorHex = colorHex
        self.profileID = profileID
    }

    var color: NSColor { NSColor(hex: colorHex) }

    /// Every regular tab in the general tab area, in folders (including nested ones) or not, in visual order.
    /// Setting this replaces `tabItems` with loose tabs (use `tabItems` / `insertTab` / `removeTab`
    /// when preserving folders in the general tab area).
    var tabs: [Tab] {
        get {
            tabItems.flatMap { item -> [Tab] in
                switch item {
                case .tab(let tab): [tab]
                case .folder(let folder): folder.allTabs
                }
            }
        }
        set {
            tabItems = newValue.map(TabItem.tab)
        }
    }

    /// Regular tabs that are not in a folder.
    var looseTabs: [Tab] { tabItems.compactMap(\.tab) }

    /// Pinned tabs that are not in a folder.
    var pinned: [Tab] { pinnedItems.compactMap(\.tab) }

    /// All folders in the pinned section (including nested subfolders), in visual order.
    var pinnedFolders: [Folder] {
        pinnedItems.flatMap { item -> [Folder] in
            guard case .folder(let folder) = item else { return [] }
            return [folder] + folder.allSubfolders
        }
    }

    /// All folders in the general tab area (including nested subfolders), in visual order.
    var tabFolders: [Folder] {
        tabItems.flatMap { item -> [Folder] in
            guard case .folder(let folder) = item else { return [] }
            return [folder] + folder.allSubfolders
        }
    }

    var folders: [Folder] { pinnedFolders + tabFolders }

    /// Every pinned tab, in folders (including nested ones) or not, in sidebar order.
    var allPinned: [Tab] {
        pinnedItems.flatMap { item -> [Tab] in
            switch item {
            case .tab(let tab): [tab]
            case .folder(let folder): folder.allTabs
            }
        }
    }

    func tab(withID id: UUID) -> Tab? {
        for item in pinnedItems {
            switch item {
            case .tab(let tab): if tab.id == id { return tab }
            case .folder(let folder): if let tab = folder.tab(withID: id) { return tab }
            }
        }
        for item in tabItems {
            switch item {
            case .tab(let tab): if tab.id == id { return tab }
            case .folder(let folder): if let tab = folder.tab(withID: id) { return tab }
            }
        }
        return nil
    }

    func folder(withID id: UUID) -> Folder? {
        for item in pinnedItems {
            if case .folder(let folder) = item, let hit = folder.folder(withID: id) { return hit }
        }
        for item in tabItems {
            if case .folder(let folder) = item, let hit = folder.folder(withID: id) { return hit }
        }
        return nil
    }

    func containsPinned(_ tab: Tab) -> Bool {
        for item in pinnedItems {
            switch item {
            case .tab(let t): if t === tab { return true }
            case .folder(let f): if f.contains(tab: tab) { return true }
            }
        }
        return false
    }

    func containsRegular(_ tab: Tab) -> Bool {
        for item in tabItems {
            switch item {
            case .tab(let t): if t === tab { return true }
            case .folder(let f): if f.contains(tab: tab) { return true }
            }
        }
        return false
    }

    func containsTab(_ tab: Tab) -> Bool {
        containsPinned(tab) || containsRegular(tab)
    }

    func forEachTab(_ body: (Tab) -> Void) {
        for item in pinnedItems {
            switch item {
            case .tab(let tab): body(tab)
            case .folder(let folder): folder.forEachTab(body)
            }
        }
        for item in tabItems {
            switch item {
            case .tab(let tab): body(tab)
            case .folder(let folder): folder.forEachTab(body)
            }
        }
    }

    /// The innermost folder directly holding a tab, if it is in one.
    func folder(containing tab: Tab) -> Folder? {
        for item in pinnedItems {
            if case .folder(let folder) = item, let hit = folder.folder(containing: tab) { return hit }
        }
        for item in tabItems {
            if case .folder(let folder) = item, let hit = folder.folder(containing: tab) { return hit }
        }
        return nil
    }

    /// The direct parent folder of `folder`, or nil if `folder` sits at the top level of this space.
    func parentFolder(of folder: Folder) -> Folder? {
        for item in pinnedItems {
            if case .folder(let root) = item, let hit = root.parentFolder(of: folder) { return hit }
        }
        for item in tabItems {
            if case .folder(let root) = item, let hit = root.parentFolder(of: folder) { return hit }
        }
        return nil
    }

    /// All enclosing folders of `folder`, from outermost down to its direct parent.
    func ancestorFolders(of folder: Folder) -> [Folder] {
        var chain: [Folder] = []
        var current = parentFolder(of: folder)
        var seen: Set<UUID> = [folder.id]
        while let parent = current, seen.insert(parent.id).inserted {
            chain.append(parent)
            current = parentFolder(of: parent)
        }
        return chain.reversed()
    }

    /// All enclosing folders of `tab`, from outermost down to the folder directly holding it.
    func ancestorFolders(of tab: Tab) -> [Folder] {
        guard let direct = folder(containing: tab) else { return [] }
        return ancestorFolders(of: direct) + [direct]
    }

    /// Display path for a folder in flat menus, e.g. `"Work"` or `"Work › Q4"`.
    func folderPathLabel(for folder: Folder) -> String {
        (ancestorFolders(of: folder) + [folder]).map(\.name).joined(separator: " › ")
    }

    /// Whether `folder` lives in the general tab area (`tabItems`) rather than `pinnedItems`
    /// (including nested subfolders).
    func isTabFolder(_ folder: Folder) -> Bool {
        tabItems.contains { item in
            if case .folder(let root) = item { return root.contains(folder: folder) }
            return false
        }
    }

    /// Whether `folder` lives in the pinned section (`pinnedItems`), including nested subfolders.
    func isPinnedFolder(_ folder: Folder) -> Bool {
        pinnedItems.contains { item in
            if case .folder(let root) = item { return root.contains(folder: folder) }
            return false
        }
    }

    /// Where `folder` sits right now: its direct parent folder (nil if top-level), its section,
    /// and its index within that container's item list.
    func location(of folder: Folder) -> (parent: Folder?, section: TabSection, index: Int)? {
        if let index = pinnedIndex(of: folder.id) { return (nil, .pinned, index) }
        if let index = tabIndex(of: folder.id) { return (nil, .tabs, index) }
        if let parent = parentFolder(of: folder), let index = parent.itemIndex(of: folder.id) {
            return (parent, isTabFolder(parent) ? .tabs : .pinned, index)
        }
        return nil
    }

    /// The top-level index in `pinnedItems` of the root folder containing `folder` (or `folder` itself).
    func topLevelPinnedIndex(containing folder: Folder) -> Int? {
        pinnedItems.firstIndex { item in
            if case .folder(let root) = item { return root.contains(folder: folder) }
            return false
        }
    }

    /// The top-level index in `tabItems` of the root folder containing `folder` (or `folder` itself).
    func topLevelTabIndex(containing folder: Folder) -> Int? {
        tabItems.firstIndex { item in
            if case .folder(let root) = item { return root.contains(folder: folder) }
            return false
        }
    }

    /// Where a loose pinned tab or a top-level folder sits in `pinnedItems`.
    func pinnedIndex(of id: UUID) -> Int? {
        pinnedItems.firstIndex { $0.id == id }
    }

    /// Where a loose regular tab or a top-level unified folder sits in `tabItems`.
    func tabIndex(of id: UUID) -> Int? {
        tabItems.firstIndex { $0.id == id }
    }

    /// Takes a tab out of the pinned section, wherever it is in it (including nested folders).
    func removePinned(_ tab: Tab) {
        pinnedItems.removeAll { $0.tab === tab }
        for item in pinnedItems {
            if case .folder(let folder) = item { folder.removeTab(tab) }
        }
    }

    /// Takes a tab out of the general tab area, whether loose or inside a unified (or nested) folder.
    func removeTab(_ tab: Tab) {
        tabItems.removeAll { $0.tab === tab }
        for item in tabItems {
            if case .folder(let folder) = item { folder.removeTab(tab) }
        }
    }

    /// Removes `folder` from wherever it lives in this space (top-level or nested).
    @discardableResult
    func removeFolder(_ folder: Folder) -> Bool {
        if let index = pinnedItems.firstIndex(where: { $0.folder === folder }) {
            pinnedItems.remove(at: index)
            return true
        }
        if let index = tabItems.firstIndex(where: { $0.folder === folder }) {
            tabItems.remove(at: index)
            return true
        }
        for item in pinnedItems {
            if case .folder(let root) = item, root.removeFolder(folder) { return true }
        }
        for item in tabItems {
            if case .folder(let root) = item, root.removeFolder(folder) { return true }
        }
        return false
    }

    func insertTab(_ tab: Tab, at index: Int) {
        tabItems.insert(.tab(tab), at: min(max(0, index), tabItems.count))
    }

    func appendTab(_ tab: Tab) {
        tabItems.append(.tab(tab))
    }

    func removeAllTabs() {
        tabItems.removeAll()
    }

    /// Reconciles `pinnedItems` and `tabItems` when switching between separate pinned tabs and
    /// the unified tab area. Preserves each tab's `homeURL` when folding into `tabItems` so
    /// toggling back restores previously pinned tabs and folders cleanly.
    func applyUnifiedTabArea(_ unified: Bool) {
        if unified {
            guard !pinnedItems.isEmpty else { return }
            tabItems.insert(contentsOf: pinnedItems, at: 0)
            pinnedItems.removeAll()
        } else {
            var movedToPinned: [PinnedItem] = []
            var remaining: [TabItem] = []
            for item in tabItems {
                switch item {
                case .folder(let folder):
                    for tab in folder.allTabs where tab.homeURL == nil {
                        tab.homeURL = tab.url
                    }
                    movedToPinned.append(.folder(folder))
                case .tab(let tab):
                    if tab.homeURL != nil {
                        movedToPinned.append(.tab(tab))
                    } else {
                        remaining.append(.tab(tab))
                    }
                }
            }
            if !movedToPinned.isEmpty {
                pinnedItems.append(contentsOf: movedToPinned)
                tabItems = remaining
            }
        }
    }

    static let icons: [String] = [
        "bookmark.fill", "flask.fill", "book.fill", "house.fill", "briefcase.fill", "gamecontroller.fill",
        "music.note", "star.fill", "heart.fill", "graduationcap.fill", "cart.fill", "paintbrush.fill",
        "hammer.fill", "globe", "leaf.fill", "moon.fill", "bolt.fill", "film.fill",
        "terminal.fill", "airplane", "camera.fill", "cup.and.saucer.fill", "dumbbell.fill", "sparkles",
    ]

    /// Curated tints in pages of six: moody darks, deeper colours, muted mid-tones, then lights.
    static let presetPages: [[String]] = [
        ["#0E1A1C", "#111827", "#1C1329", "#26140F", "#0F2417", "#1A1A1D"],
        ["#2A1020", "#0B2233", "#1F2A44", "#2D2416", "#163028", "#2E1A3A"],
        ["#3E5266", "#4E6151", "#6B4E71", "#8A5A44", "#3F6663", "#76705F"],
        ["#E9E1D2", "#D3E4F0", "#F1D9DC", "#DDEBD8", "#E6DDF3", "#F3E7C9"],
    ]

    /// Every preset, darks first (new spaces take the first one not already in use).
    static let palette: [String] = presetPages.flatMap { $0 }
}
