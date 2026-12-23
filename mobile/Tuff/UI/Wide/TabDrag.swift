import CoreTransferable
import SwiftUI
import UniformTypeIdentifiers

/// A tab, pinned tab or folder being dragged: Tuff knows it by its ID, other apps get its address. One of
/// theirs dropped in Tuff has only that.
struct DraggedTab: Codable, Transferable {
    var id: UUID?
    var url: URL?

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .tuffTab)
        ProxyRepresentation { (tab: DraggedTab) in
            guard let url = tab.url else { throw CocoaError(.fileNoSuchFile) }
            return url
        } importing: { DraggedTab(url: $0) }
    }
}

extension UTType {
    static let tuffTab = UTType(exportedAs: "ca.beckettclarke.tuffbrowser.tab")
}

extension View {
    func dragsTab(_ tab: DraggedTab) -> some View { draggable(tab) }

    /// Takes tabs, and links, dropped on it. `action` says whether it could use one.
    func takesTabs(_ action: @escaping (DraggedTab) -> Bool, isTargeted: @escaping (Bool) -> Void) -> some View {
        dropDestination(for: DraggedTab.self) { dropped, _ in
            guard let tab = dropped.first else { return false }
            return withAnimation(.snappy(duration: 0.25)) {
                guard action(tab) else { return false }
                Haptics.select()
                return true
            }
        } isTargeted: { isTargeted($0) }
    }
}

extension Browser {
    /// Keeps what was dropped in `place`, before another or at its end: a pinned tab or favourite moves there, a
    /// folder too, and an open tab becomes one.
    func drop(_ dropped: DraggedTab, in place: SavedPlace, before other: UUID?) -> Bool {
        guard !isIncognito else { return false }
        guard let id = dropped.id else {
            guard let url = dropped.url, ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return false }
            save(newTab(url: url, select: false), in: place, before: other)
            return true
        }
        if self.place(of: id) != nil {
            moveSaved(id, to: place, before: other)
        } else if space.items.folders.contains(where: { $0.id == id }) {
            guard place == .pinned else { return false }
            moveFolder(id, before: other)
        } else {
            guard let tab = tabs.first(where: { $0.id == id }), tab.url != nil else { return false }
            save(tab, in: place, before: other)
        }
        return true
    }

    func drop(_ dropped: DraggedTab, intoFolder folder: UUID) -> Bool {
        if let id = dropped.id, id == folder { return false }
        if let id = dropped.id, place(of: id) != nil || space.items.folders.contains(where: { $0.id == id }) {
            move(id, intoFolder: folder)
            return true
        }
        guard drop(dropped, in: .pinned, before: nil), let id = space.items.last?.id else { return false }
        move(id, intoFolder: folder)
        return true
    }

    /// Puts what was dropped among the ordinary tabs, before another or last. A pinned tab or favourite stops being
    /// one, and its page stays open.
    func dropAmongTabs(_ dropped: DraggedTab, before other: UUID?) -> Bool {
        guard let id = dropped.id else {
            guard let url = dropped.url, ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return false }
            moveTab(newTab(url: url, select: false).id, before: other)
            return true
        }
        if let site = (favourites + pinned).first(where: { $0.id == id }) {
            let tab = tab(for: site)
            unsave(id)
            moveTab(tab.id, before: other)
            return true
        }
        guard id != other, openTabs.contains(where: { $0.id == id }) else { return false }
        moveTab(id, before: other)
        return true
    }
}
