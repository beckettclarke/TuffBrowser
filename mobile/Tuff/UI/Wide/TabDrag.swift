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

/// While it's dragged, the page's edges take it too (`PagePanes`).
private struct DragsTab: ViewModifier {
    @Environment(Browser.self) private var browser
    let tab: DraggedTab

    func body(content: Content) -> some View {
        content.onDrag { [weak browser] in
            let provider = NSItemProvider()
            provider.register(tab)
            if tab.url != nil {
                browser?.isDraggingTab = true
                // iOS 26 doesn't say when a drag is over, but lets go of what was dragged then.
                let end = DragEnd { browser?.isDraggingTab = false }
                objc_setAssociatedObject(provider, &DragEnd.key, end, .OBJC_ASSOCIATION_RETAIN)
            }
            return provider
        }
    }

    private final class DragEnd {
        nonisolated(unsafe) static var key = 0
        let action: @MainActor () -> Void

        init(action: @escaping @MainActor () -> Void) { self.action = action }

        deinit {
            let action = action
            DispatchQueue.main.async { action() }
        }
    }
}

extension View {
    func dragsTab(_ tab: DraggedTab) -> some View { modifier(DragsTab(tab: tab)) }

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
        if let from = self.place(of: id) {
            // A phone's own pins and the spaces' don't mix.
            guard (from == .own) == (place == .own) else { return false }
            moveSaved(id, to: place, before: other)
        } else if space.items.folders.contains(where: { $0.id == id }) {
            guard place == .pinned else { return false }
            moveFolder(id, before: other)
        } else {
            guard let tab = openTabs(in: place == .own ? Self.ownID : sidebarID).first(where: { $0.id == id }), tab.url != nil else { return false }
            save(tab, in: place, before: other)
        }
        return true
    }

    /// Opens what was dropped at one of the page's edges beside it.
    func dropBesidePage(_ dropped: DraggedTab, leading: Bool) -> Bool {
        isDraggingTab = false
        var tab = tabs.first { $0.id == dropped.id }
        if tab == nil { tab = (favourites + pinned).first { $0.id == dropped.id }.map(self.tab(for:)) }
        if tab == nil, let url = dropped.url, ["http", "https"].contains(url.scheme?.lowercased() ?? "") { tab = newTab(url: url, select: false) }
        guard let tab, tab.id != selectedID || split(of: tab.id) != nil else { return false }
        openInSplit(tab, leading: leading)
        return true
    }

    func drop(_ dropped: DraggedTab, intoFolder folder: UUID) -> Bool {
        if let id = dropped.id, id == folder || place(of: id) == .own { return false }
        if let id = dropped.id, place(of: id) != nil || space.items.folders.contains(where: { $0.id == id }) {
            move(id, intoFolder: folder)
            return true
        }
        guard drop(dropped, in: .pinned, before: nil), let id = space.items.last?.id else { return false }
        move(id, intoFolder: folder)
        return true
    }

    /// On a space's icon: another space goes there in the row, and a tab, pinned tab or folder moves to it.
    func drop(_ dropped: DraggedTab, onSpace space: UUID) -> Bool {
        guard let id = dropped.id, id != space else { return false }
        if spaces.contains(where: { $0.id == id }) {
            moveSpace(id, to: space)
        } else if self.space(with: id) != nil {
            moveItem(id, toSpace: space)
        } else {
            guard let tab = allTabs.first(where: { $0.id == id }), !tab.isPrivate, tab.spaceID != space else { return false }
            // It goes, and the user stays.
            let next = selectedID == id ? tabs.filter { $0.id != id }.max { $0.lastActive < $1.lastActive } : nil
            if let next { select(next) }
            move(tab, to: space)
        }
        return true
    }

    /// Puts what was dropped among the ordinary tabs, before another or last. A pinned tab or favourite stops being
    /// one, and its page stays open.
    func dropAmongTabs(_ dropped: DraggedTab, before other: UUID?) -> Bool {
        guard let id = dropped.id else {
            guard let url = dropped.url, ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return false }
            moveTab(newTab(url: url, in: sidebarID, select: false).id, before: other)
            return true
        }
        if let site = (favourites + pinned).first(where: { $0.id == id }) {
            let tab = tab(for: site)
            unsave(id)
            moveTab(tab.id, before: other)
            return true
        }
        guard id != other, openTabs(in: sidebarID).contains(where: { $0.id == id }) else { return false }
        moveTab(id, before: other)
        return true
    }
}
