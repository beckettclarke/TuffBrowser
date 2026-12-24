import Foundation

/// `chrome.tabGroups` and `tabs.group` / `ungroup`. Open tabs have no groups of the user's here, so these are extensions'
/// own: what ones that browse for you mark their tabs with. They last until Tuff quits, as Chrome's group numbers do.
/// Tabs come by their place among the ordinary ones (`ExtensionWindow.tabs`); the shim knows their ids.
@MainActor
final class ExtensionTabGroups {
    static let shared = ExtensionTabGroups()
    private static let colors = ["grey", "blue", "red", "yellow", "green", "pink", "purple", "cyan", "orange"]

    private typealias APIError = ExtensionAPISupport.APIError

    private struct Group {
        let id: Int
        var title = ""
        var color: String
        var collapsed = false
        var tabs: [UUID] = []

        /// As Chrome describes it. The shim fills in the window.
        var info: [String: Any] { ["id": id, "title": title, "color": color, "collapsed": collapsed, "shared": false, "windowId": -1] }
    }

    private var groups: [Group] = []
    private var nextID = 1

    /// Each tab's group, or -1, in the window's order.
    func ids(of tabs: [WebTab]) -> [Int] { tabs.map { tab in groups.first { $0.tabs.contains(tab.id) }?.id ?? -1 } }

    private func index(_ id: Any?) throws -> Int {
        guard let index = groups.firstIndex(where: { $0.id == id as? Int }) else { throw APIError("No group with id: \(id ?? "?").") }
        return index
    }

    private func tabs(_ value: Any?) throws -> [WebTab] {
        try (value as? [Int] ?? (value as? Int).map { [$0] } ?? []).map(ExtensionAPIBridge.shared.tab)
    }

    func get(_ args: [String: Any]) throws -> [String: Any] { groups[try index(args["groupId"])].info }

    func query(_ args: [String: Any]) -> [[String: Any]] {
        groups.filter { group in
            if let collapsed = args["collapsed"] as? Bool, collapsed != group.collapsed { return false }
            if let color = args["color"] as? String, color != group.color { return false }
            // `*` and `?` stand for anything, as in Chrome.
            if let title = args["title"] as? String, !NSPredicate(format: "SELF LIKE %@", title).evaluate(with: group.title) { return false }
            return true
        }.map(\.info)
    }

    func update(_ args: [String: Any]) throws -> [String: Any] {
        let index = try index(args["groupId"]), changes = args["updateProperties"] as? [String: Any] ?? [:]
        if let color = changes["color"] as? String {
            guard Self.colors.contains(color) else { throw APIError("Invalid color: \(color).") }
            groups[index].color = color
        }
        if let title = changes["title"] as? String { groups[index].title = title }
        if let collapsed = changes["collapsed"] as? Bool { groups[index].collapsed = collapsed }
        emit("onUpdated", groups[index])
        return groups[index].info
    }

    func move(_ args: [String: Any]) throws -> [String: Any] {
        let group = groups[try index(args["groupId"])]
        guard let place = (args["moveProperties"] as? [String: Any])?["index"] as? Int else { throw APIError("index is required.") }
        let window = ExtensionManager.shared.window, others = window.tabs.filter { !group.tabs.contains($0.id) }
        let next = others.indices.contains(place) ? others[place].id : nil
        for tab in window.tabs where group.tabs.contains(tab.id) { ExtensionManager.shared.browser?.moveTab(tab.id, before: next) }
        emit("onMoved", group)
        return group.info
    }

    /// Puts tabs in a group, a new one unless it's named, and answers its number.
    func group(_ args: [String: Any]) throws -> Int {
        let tabs = try tabs(args["tabs"])
        guard !tabs.isEmpty else { throw APIError("No tabs to group.") }
        let id: Int
        if let named = args["groupId"], !(named is NSNull) {
            id = groups[try index(named)].id
        } else {
            id = nextID
            nextID += 1
            let group = Group(id: id, color: Self.colors[(id - 1) % Self.colors.count])
            groups.append(group)
            emit("onCreated", group)
        }
        let there = groups[try index(id)].tabs, joining = tabs.map(\.id).filter { !there.contains($0) }
        remove(joining, except: id)
        groups[try index(id)].tabs += joining
        return id
    }

    func ungroup(_ args: [String: Any]) throws { remove(try tabs(args["tabs"]).map(\.id)) }

    private func remove(_ tabs: [UUID], except kept: Int? = nil) {
        for index in groups.indices { groups[index].tabs.removeAll(where: tabs.contains) }
        let empty = groups.filter { $0.tabs.isEmpty && $0.id != kept }
        groups.removeAll { group in empty.contains { $0.id == group.id } }
        for group in empty { emit("onRemoved", group) }
    }

    func tabClosed(_ tab: WebTab) { if groups.contains(where: { $0.tabs.contains(tab.id) }) { remove([tab.id]) } }

    /// What a page opens is in its group.
    func opened(_ tab: WebTab, by opener: WebTab) {
        if let index = groups.firstIndex(where: { $0.tabs.contains(opener.id) }) { groups[index].tabs.append(tab.id) }
    }

    private func emit(_ event: String, _ group: Group) {
        ExtensionEventPush.shared.emit("tabGroups." + event, args: [group.info], extra: ["groupWindow": true])
    }
}
