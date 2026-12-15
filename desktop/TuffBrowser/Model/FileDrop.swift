import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// What the sidebar's and tab strip's drop targets take: a tab or folder dragged within Tuff
/// (its ID as text), or files dragged in from Finder or another app.
let tabDropTypes: [UTType] = [.text, .fileURL]

/// Files dragged over the tab lists open as tabs where they're dropped. While the drag is over
/// the lists, each file is a preview tab (`Tab.isDropPreview`: no web view, unknown to
/// extensions) that rides the ordinary tab drag, so the rows make room where it would land, and
/// it can be dropped into a folder, favourites or beside a tab in a split like any tab. Dropped,
/// the files open; moved off the lists they leave again, and a cancelled drag takes them away.
extension BrowserState {
    /// Called by a drop target that a drag reached with no tab or folder being dragged. If the
    /// drag carries files, starts a tab drag with preview tabs for them (the same ones again
    /// when it comes back after leaving) and returns true.
    @discardableResult
    func joinFileDrag(_ info: DropInfo) -> Bool {
        guard draggingTab == nil, draggingFolder == nil, info.hasItemsConforming(to: [.fileURL]) else { return false }
        let urls = Self.draggedFileURLs()
        guard !urls.isEmpty else { return false }
        if fileDropTabs.map(\.url) != urls {
            discardFileDrop()
            fileDropTabs = urls.map(makeDropPreview)
        }
        beginSidebarDrag(tab: fileDropTabs[0])
        return true
    }

    /// The tabs a drag of `tab` moves: every dragged-in file, or the multi-selection it's part of.
    func draggedTabs(including tab: Tab) -> [Tab] {
        tab.isDropPreview && !fileDropTabs.isEmpty ? fileDropTabs : multiSelectedTabs(including: tab)
    }

    /// Puts the dragged-in files, in order, at `index` of a list that holds `ids` (as with
    /// `move(_:to:in:folder:at:)`, a place in that list without `dragged`).
    func placeFileDrop(
        _ dragged: Tab, at index: Int, among ids: [UUID],
        to section: TabSection, in space: Space, folder: Folder?
    ) {
        let previewIDs = fileDropTabs.map(\.id)
        let previews = Set(previewIDs)
        // The same place in the list without any of them.
        let others = ids.filter { $0 != dragged.id }
        let place = max(0, index - others.prefix(index).filter(previews.contains).count)
        var result = ids.filter { !previews.contains($0) }
        let at = min(place, result.count)
        result.insert(contentsOf: previewIDs, at: at)
        // Already there: moving them again would only shuffle the rows under the pointer.
        guard result != ids else { return }
        animate {
            removeFileDropPreviews()
            for (offset, tab) in fileDropTabs.enumerated() {
                move(tab, to: section, in: space, folder: folder, at: at + offset)
            }
        }
    }

    /// The drop: the dragged-in files that found a place open there (a .torrent goes to the
    /// torrent client instead), and the first of them is selected.
    func commitFileDrop() {
        let placed = fileDropTabs.filter { section(of: $0) != nil }
        fileDropTabs = []
        guard !placed.isEmpty else { return }
        var opened: [Tab] = []
        animate {
            for tab in placed {
                tab.isDropPreview = false
                if let url = tab.url, TorrentBridge.open(url) {
                    remove(tab)
                } else {
                    opened.append(tab)
                }
            }
            for tab in opened {
                tab.wake()
                ext?.didOpen(tab)
            }
        }
        if let first = opened.first { select(first) }
        scheduleSave()
    }

    /// The files were dragged off the tab lists: their rows go, ready to come back if the drag does.
    func withdrawFileDrop() {
        guard draggingTab?.isDropPreview == true else { return }
        cancelSpringOpen()
        closeSpringOpenedFolders()
        withAnimation(Motion.quick) {
            draggingTab = nil
            splitDropTargetID = nil
            folderDropTargetID = nil
        }
        if removeFileDropPreviews(animated: true) { scheduleSave() }
    }

    /// The drag ended anywhere but a drop target: the previews go for good.
    func discardFileDrop() {
        guard !fileDropTabs.isEmpty else { return }
        if removeFileDropPreviews(animated: true) { scheduleSave() }
        fileDropTabs = []
    }

    /// Takes the previews out of every list, telling nobody. Returns whether any was in one.
    @discardableResult
    private func removeFileDropPreviews(animated: Bool = false) -> Bool {
        let placed = fileDropTabs.filter { section(of: $0) != nil }
        guard !placed.isEmpty else { return false }
        let take = { for tab in placed { self.remove(tab) } }
        if animated { animate(Motion.quick, take) } else { take() }
        return true
    }

    private func remove(_ tab: Tab) {
        profiles.forEach { $0.favorites.removeAll { $0 === tab } }
        spaces.forEach { space in
            space.removePinned(tab)
            space.tabs.removeAll { $0 === tab }
        }
    }

    private func makeDropPreview(for url: URL) -> Tab {
        let tab = Tab(url: url, title: url.lastPathComponent)
        tab.browser = self
        tab.isDropPreview = true
        if tab.favicon == nil { tab.favicon = NSWorkspace.shared.icon(forFile: url.path) }
        return tab
    }

    /// The files (not folders) on the pasteboard of the drag going on now.
    private static func draggedFileURLs() -> [URL] {
        let objects = NSPasteboard(name: .drag).readObjects(
            forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]
        ) ?? []
        return objects.compactMap { ($0 as? URL)?.standardizedFileURL }.filter { url in
            (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory != true
        }
    }
}
