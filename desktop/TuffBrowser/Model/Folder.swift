import Foundation
import Observation
import SwiftUI

/// A named group of tabs (and nested subfolders) in a space's sidebar, like Arc's folders.
/// In pinned mode its tabs behave like any other pinned tab (they keep a home page and are
/// unloaded rather than closed); in unified mode it groups regular tabs.
@Observable
final class Folder: Identifiable {
    struct ColorOption: Identifiable {
        let name: String
        let label: String
        let color: Color
        var id: String { name }
    }

    /// The Chrome `tabGroups` colour names, paired with display tints for `FolderIcon`.
    static let colorOptions: [ColorOption] = [
        ColorOption(name: "grey", label: "Grey", color: Color(red: 0.56, green: 0.58, blue: 0.62)),
        ColorOption(name: "blue", label: "Blue", color: Color(red: 0.25, green: 0.56, blue: 0.98)),
        ColorOption(name: "red", label: "Red", color: Color(red: 0.94, green: 0.34, blue: 0.34)),
        ColorOption(name: "yellow", label: "Yellow", color: Color(red: 0.95, green: 0.76, blue: 0.22)),
        ColorOption(name: "green", label: "Green", color: Color(red: 0.24, green: 0.76, blue: 0.44)),
        ColorOption(name: "pink", label: "Pink", color: Color(red: 0.94, green: 0.44, blue: 0.68)),
        ColorOption(name: "purple", label: "Purple", color: Color(red: 0.68, green: 0.44, blue: 0.96)),
        ColorOption(name: "cyan", label: "Cyan", color: Color(red: 0.20, green: 0.74, blue: 0.86)),
        ColorOption(name: "orange", label: "Orange", color: Color(red: 0.96, green: 0.56, blue: 0.22)),
    ]

    static func tintColor(for name: String?) -> Color? {
        guard let name = name?.lowercased() else { return nil }
        return colorOptions.first { $0.name == name }?.color
    }

    /// Curated SF Symbols offered in the folder icon picker (paired with the default folder cell
    /// to form a 6×6 grid).
    static let icons: [String] = [
        "star.fill", "heart.fill", "bookmark.fill", "bolt.fill", "sparkles", "flame.fill",
        "house.fill", "briefcase.fill", "graduationcap.fill", "book.fill", "doc.fill", "tray.fill",
        "terminal.fill", "hammer.fill", "wrench.and.screwdriver.fill", "flask.fill", "lightbulb.fill", "paintbrush.fill",
        "globe", "envelope.fill", "bubble.left.fill", "person.2.fill", "newspaper.fill", "calendar",
        "cart.fill", "creditcard.fill", "airplane", "map.fill", "cup.and.saucer.fill", "leaf.fill",
        "music.note", "film.fill", "camera.fill", "gamecontroller.fill", "lock.fill",
    ]

    let id: UUID
    var name: String
    var isOpen: Bool
    var color: String?
    /// Optional SF Symbol name overriding the default animated folder glyph.
    var icon: String?
    /// Ordered entries inside this folder: direct tabs and nested subfolders, mixed freely.
    var items: [PinnedItem] = []

    /// Direct tabs in this folder (excluding tabs inside subfolders).
    /// Setting this replaces `items` with loose tabs.
    var tabs: [Tab] {
        get { items.compactMap(\.tab) }
        set { items = newValue.map(PinnedItem.tab) }
    }

    /// Direct child folders inside this folder.
    var subfolders: [Folder] { items.compactMap(\.folder) }

    var isEmpty: Bool { items.isEmpty }

    /// Every tab inside this folder and all nested subfolders, in visual order.
    var allTabs: [Tab] {
        var result: [Tab] = []
        forEachTab { result.append($0) }
        return result
    }

    /// Every descendant folder inside this folder (not including `self`), in visual order.
    var allSubfolders: [Folder] {
        var result: [Folder] = []
        for item in items {
            if case .folder(let sub) = item {
                result.append(sub)
                result.append(contentsOf: sub.allSubfolders)
            }
        }
        return result
    }

    var tintColor: Color? { Self.tintColor(for: color) }

    init(id: UUID = UUID(), name: String, isOpen: Bool = true, color: String? = nil, icon: String? = nil) {
        self.id = id
        self.name = name
        self.isOpen = isOpen
        self.color = color
        self.icon = icon
    }

    func forEachTab(_ body: (Tab) -> Void) {
        for item in items {
            switch item {
            case .tab(let tab): body(tab)
            case .folder(let sub): sub.forEachTab(body)
            }
        }
    }

    func tab(withID id: UUID) -> Tab? {
        for item in items {
            switch item {
            case .tab(let tab): if tab.id == id { return tab }
            case .folder(let sub): if let hit = sub.tab(withID: id) { return hit }
            }
        }
        return nil
    }

    func folder(withID id: UUID) -> Folder? {
        if self.id == id { return self }
        for item in items {
            if case .folder(let sub) = item, let hit = sub.folder(withID: id) { return hit }
        }
        return nil
    }

    func contains(tab target: Tab) -> Bool {
        for item in items {
            switch item {
            case .tab(let tab): if tab === target { return true }
            case .folder(let sub): if sub.contains(tab: target) { return true }
            }
        }
        return false
    }

    func containsDirect(tab target: Tab) -> Bool {
        items.contains { $0.tab === target }
    }

    func containsAnyTab(in ids: Set<UUID>) -> Bool {
        guard !ids.isEmpty else { return false }
        for item in items {
            switch item {
            case .tab(let tab): if ids.contains(tab.id) { return true }
            case .folder(let sub): if sub.containsAnyTab(in: ids) { return true }
            }
        }
        return false
    }

    /// True if `target` is `self` or any descendant folder of `self`.
    func contains(folder target: Folder) -> Bool {
        if target === self { return true }
        for item in items {
            if case .folder(let sub) = item, sub.contains(folder: target) { return true }
        }
        return false
    }

    /// The innermost folder directly containing `target`, if it is anywhere in this folder's subtree.
    func folder(containing target: Tab) -> Folder? {
        for item in items {
            switch item {
            case .tab(let tab): if tab === target { return self }
            case .folder(let sub): if let hit = sub.folder(containing: target) { return hit }
            }
        }
        return nil
    }

    /// The direct parent folder of `target` inside this folder's subtree, if any.
    func parentFolder(of target: Folder) -> Folder? {
        for item in items {
            if case .folder(let sub) = item {
                if sub === target { return self }
                if let hit = sub.parentFolder(of: target) { return hit }
            }
        }
        return nil
    }

    func itemIndex(of id: UUID) -> Int? {
        items.firstIndex { $0.id == id }
    }

    func insertItem(_ item: PinnedItem, at index: Int? = nil) {
        let clamped = min(max(0, index ?? items.count), items.count)
        items.insert(item, at: clamped)
    }

    func removeTab(_ target: Tab) {
        items.removeAll { $0.tab === target }
        for item in items {
            if case .folder(let sub) = item { sub.removeTab(target) }
        }
    }

    @discardableResult
    func removeFolder(_ target: Folder) -> Bool {
        if let index = items.firstIndex(where: { $0.folder === target }) {
            items.remove(at: index)
            return true
        }
        for item in items {
            if case .folder(let sub) = item, sub.removeFolder(target) { return true }
        }
        return false
    }
}
