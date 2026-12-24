import UIKit
import WebKit

/// The menu items extensions make (`contextMenus`, `menus`) for pages, links and selected text. On iOS WebKit shows only those
/// for an extension's own button, so `ExtensionCompat` tells Tuff about each, and Tuff shows them: in the menu of a link,
/// beside Copy over selected text, and in the menu of the extension's button. Kept across launches, as an extension with a
/// worker makes them once, when it's installed.
@MainActor
final class ExtensionMenus {
    static let shared = ExtensionMenus()

    /// An item's ID, a string or a number: the extension gets back what it gave.
    enum ItemID: Codable, Hashable {
        case text(String), number(Int)

        init?(_ value: Any?) {
            switch value {
            case let text as String: self = .text(text)
            case let number as Int: self = .number(number)
            default: return nil
            }
        }
        var value: Any {
            switch self {
            case .text(let text): text
            case .number(let number): number
            }
        }
    }

    struct Item: Codable, Equatable {
        var id: ItemID
        var title = ""
        var type = "normal"
        var contexts = ["page"]
        var parent: ItemID?
        var enabled = true
        var visible = true
        var checked = false
        var pagePatterns: [String] = []
        var targetPatterns: [String] = []

        mutating func change(_ properties: [String: Any]) {
            if let title = properties["title"] as? String { self.title = title }
            if let type = properties["type"] as? String { self.type = type }
            if let contexts = properties["contexts"] as? [String], !contexts.isEmpty { self.contexts = contexts }
            if let parent = ItemID(properties["parentId"]) { self.parent = parent }
            if let enabled = properties["enabled"] as? Bool { self.enabled = enabled }
            if let visible = properties["visible"] as? Bool { self.visible = visible }
            if let checked = properties["checked"] as? Bool { self.checked = checked }
            if let patterns = properties["documentUrlPatterns"] as? [String] { pagePatterns = patterns }
            if let patterns = properties["targetUrlPatterns"] as? [String] { targetPatterns = patterns }
        }
    }

    /// What was touched.
    struct Target {
        var context: String
        var link: URL?
        var text: String?
    }

    /// Far more than any extension has. One that never stops making them mustn't fill the device.
    private static let limit = 1000
    private var items: [String: [Item]]
    private let file: URL
    private var saving: Task<Void, Never>?

    init(file: URL = Paths.appSupport.appendingPathComponent("extension-menus.json")) {
        self.file = file
        items = DataFile.load([String: [Item]].self, from: file).value ?? [:]
    }

    // MARK: What extensions make

    func items(of id: String) -> [Item] { items[id] ?? [] }

    func add(_ properties: [String: Any], extensionID: String) {
        guard let id = ItemID(properties["id"]) else { return }
        var item = Item(id: id), list = items(of: extensionID)
        item.change(properties)
        // One made again at each start stays where it was.
        if let index = list.firstIndex(where: { $0.id == id }) { list[index] = item } else if list.count < Self.limit { list.append(item) }
        set(list, for: extensionID)
    }

    func update(_ id: Any?, _ changes: [String: Any], extensionID: String) {
        var list = items(of: extensionID)
        guard let id = ItemID(id), let index = list.firstIndex(where: { $0.id == id }) else { return }
        list[index].change(changes)
        if changes["checked"] as? Bool == true { check(index, in: &list) }
        set(list, for: extensionID)
    }

    /// All of them, without an ID. What's under an item goes with it.
    func remove(_ id: Any?, extensionID: String) {
        guard let id, !(id is NSNull) else { return set([], for: extensionID) }
        var list = items(of: extensionID)
        // The shim gives a number as text.
        guard let found = list.first(where: { "\($0.id.value)" == "\(id)" }) else { return }
        var gone: Set<ItemID> = [found.id], count = 0
        while count != gone.count {
            count = gone.count
            gone.formUnion(list.filter { $0.parent.map(gone.contains) == true }.map(\.id))
        }
        list.removeAll { gone.contains($0.id) }
        set(list, for: extensionID)
    }

    func set(_ list: [Item], for extensionID: String) {
        guard list != items(of: extensionID) else { return }
        items[extensionID] = list.isEmpty ? nil : list
        guard saving == nil else { return }
        saving = Task {
            try? await Task.sleep(for: .seconds(1))
            saving = nil
            try? JSONEncoder().encode(items).write(to: file, options: .atomic)
        }
    }

    func extensionLoaded(_ id: String, manifest: [String: Any]) {
        // A background page that's always there makes its items anew at each start; Chrome keeps none of those.
        guard manifest["manifest_version"] as? Int ?? 2 < 3, (manifest["background"] as? [String: Any])?["persistent"] as? Bool != false else { return }
        set([], for: id)
    }

    // MARK: Showing them

    /// The items of every extension for what was touched, each extension's under its name if it has several.
    func elements(for target: Target, in tab: WebTab) -> [UIMenuElement] {
        let manager = ExtensionManager.shared
        guard !tab.isPrivate, tab.browser === manager.browser else { return [] }
        return manager.records.compactMap { record -> UIMenuElement? in
            let own = elements(of: record.id, for: target, in: tab), icon = manager.icon(for: record).map { Self.small($0) }
            guard own.count == 1 else { return own.isEmpty ? nil : UIMenu(title: record.name, image: icon, children: own) }
            if let action = own[0] as? UIAction, action.image == nil { action.image = icon }
            return own[0]
        }
    }

    func elements(of id: String, for target: Target, in tab: WebTab) -> [UIMenuElement] {
        guard ExtensionManager.shared.contexts[id] != nil, !tab.isPrivate else { return [] }
        return elements(under: nil, among: items(of: id), of: id, for: target, in: tab)
    }

    private func elements(under parent: ItemID?, among list: [Item], of id: String, for target: Target, in tab: WebTab, depth: Int = 0) -> [UIMenuElement] {
        guard depth < 6 else { return [] }
        var groups: [[UIMenuElement]] = [[]]
        for item in list where item.parent == parent && item.visible && Self.shows(item, for: target, on: tab.url) {
            if item.type == "separator" { groups.append([]); continue }
            let title = Self.title(item, text: target.text)
            let children = elements(under: item.id, among: list, of: id, for: target, in: tab, depth: depth + 1)
            if !children.isEmpty {
                groups[groups.count - 1].append(UIMenu(title: title, children: children))
            } else if !title.isEmpty {
                groups[groups.count - 1].append(UIAction(
                    title: title, attributes: item.enabled ? [] : .disabled, state: ["checkbox", "radio"].contains(item.type) && item.checked ? .on : .off
                ) { [weak self, weak tab] _ in
                    guard let self, let tab else { return }
                    self.picked(item.id, of: id, target: target, in: tab)
                })
            }
        }
        groups.removeAll(where: \.isEmpty)
        return groups.count < 2 ? groups.first ?? [] : groups.map { UIMenu(options: .displayInline, children: $0) }
    }

    static func shows(_ item: Item, for target: Target, on page: URL?) -> Bool {
        guard item.contexts.contains(target.context) || item.contexts.contains("all") else { return false }
        func matches(_ patterns: [String], _ url: URL?) -> Bool {
            guard !patterns.isEmpty else { return true }
            guard let url else { return false }
            return patterns.contains { (try? WKWebExtension.MatchPattern(string: $0))?.matches(url) == true }
        }
        return matches(item.pagePatterns, page) && (target.link == nil || matches(item.targetPatterns, target.link))
    }

    /// `%s` is the selected text, and `&` marks a key on a PC (`&&` is one to show).
    static func title(_ item: Item, text: String?) -> String {
        let plain = item.title.replacingOccurrences(of: "&&", with: "\u{0}").replacingOccurrences(of: "&", with: "").replacingOccurrences(of: "\u{0}", with: "&")
        guard let text else { return plain }
        let short = text.count > 32 ? text.prefix(32) + "…" : text[...]
        return plain.replacingOccurrences(of: "%s", with: short)
    }

    // MARK: Picking one

    private func check(_ index: Int, in list: inout [Item]) {
        list[index].checked = true
        guard list[index].type == "radio" else { return }
        // One of the radio items beside it is checked at a time.
        let siblings = list.indices.filter { list[$0].parent == list[index].parent }
        guard let place = siblings.firstIndex(of: index) else { return }
        for run in [siblings[..<place].reversed(), Array(siblings[(place + 1)...])] {
            for other in run.prefix(while: { list[$0].type == "radio" }) { list[other].checked = false }
        }
    }

    private func picked(_ itemID: ItemID, of id: String, target: Target, in tab: WebTab) {
        let manager = ExtensionManager.shared
        var list = items(of: id)
        guard manager.contexts[id] != nil, let index = list.firstIndex(where: { $0.id == itemID }) else { return }
        var info: [String: Any] = ["menuItemId": itemID.value, "editable": false, "frameId": 0, "modifiers": [String]()]
        if let parent = list[index].parent { info["parentMenuItemId"] = parent.value }
        if ["checkbox", "radio"].contains(list[index].type) {
            info["wasChecked"] = list[index].checked
            if list[index].type == "radio" { check(index, in: &list) } else { list[index].checked.toggle() }
            info["checked"] = list[index].checked
            set(list, for: id)
        }
        info["pageUrl"] = tab.url?.absoluteString
        info["linkUrl"] = target.link?.absoluteString
        info["selectionText"] = target.text
        manager.usedMenu(of: id, on: tab)
        var extra: [String: Any] = [:]
        if let place = ExtensionEventHost.index(of: tab.extensionTab) { extra["menuTabIndex"] = place }
        ExtensionEventPush.shared.emit("menus.onCustomClicked", args: [info], extra: extra, to: id)
    }

    /// As big as a menu's own symbols.
    private static func small(_ icon: UIImage) -> UIImage {
        let size = CGSize(width: 22, height: 22)
        return UIGraphicsImageRenderer(size: size).image { _ in icon.draw(in: CGRect(origin: .zero, size: size)) }
    }
}

extension PageWebView {
    /// The menu over selected text: extensions' items for it, after the system's own.
    override func buildMenu(with builder: any UIMenuBuilder) {
        super.buildMenu(with: builder)
        guard builder.system == .context, let tab, !tab.isPrivate else { return }
        let menus = UIDeferredMenuElement.uncached { [weak self, weak tab] done in
            guard let self, let tab else { return done([]) }
            self.evaluateJavaScript("String(getSelection())") { result, _ in
                MainActor.assumeIsolated {
                    let text = (result as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    done(text.isEmpty ? [] : ExtensionMenus.shared.elements(for: .init(context: "selection", text: text), in: tab))
                }
            }
        }
        guard ExtensionMenus.shared.hasItems(for: "selection") else { return }
        builder.insertChild(UIMenu(options: .displayInline, children: [menus]), atEndOfMenu: .root)
    }
}

extension ExtensionMenus {
    func hasItems(for context: String) -> Bool {
        ExtensionManager.shared.contexts.keys.contains { items(of: $0).contains { $0.visible && ($0.contexts.contains(context) || $0.contexts.contains("all")) } }
    }
}
