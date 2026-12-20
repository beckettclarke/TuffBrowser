import AppKit
import Observation

/// A saved page, a folder of them (`url == nil && !isSeparator`), or a separator.
struct Bookmark: Codable, Identifiable, Equatable {
    var id = UUID()
    /// Empty for a page shown as just its icon on the bookmarks bar, or for a separator.
    var title: String
    var url: URL?
    var children: [Bookmark] = []
    var dateAdded: Date? = nil
    var dateGroupModified: Date? = nil
    /// Firefox bookmark separator (`type: "separator"`). Nil for pages and folders so older JSON decodes cleanly.
    var separator: Bool? = nil

    var isSeparator: Bool { separator == true }
    var isFolder: Bool { url == nil && !isSeparator }

    /// The title, or the site's name when there is none.
    var displayTitle: String {
        if isSeparator { return "Separator" }
        let text = title.trimmed
        if !text.isEmpty { return text }
        return url?.displayHost ?? "Untitled Folder"
    }

    /// Every page in this folder and the folders inside it.
    var pages: [Bookmark] {
        children.flatMap { item -> [Bookmark] in
            if item.isSeparator { return [] }
            return item.isFolder ? item.pages : [item]
        }
    }

    /// Pages that can be saved: not blank tabs or extensions' own pages.
    static func canSave(_ url: URL?) -> Bool {
        guard let url, let scheme = url.scheme?.lowercased() else { return false }
        return !ExtensionManager.isExtensionPage(url) && scheme != "about"
    }

    /// The same page with or without a trailing slash counts as already bookmarked. Only the
    /// scheme and host are case-insensitive; paths, queries and fragments keep their case
    /// (`/Wiki/Apple` and `/wiki/apple` are different pages).
    static func matchKey(_ url: URL) -> String {
        var text = url.absoluteString
        if var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            parts.scheme = parts.scheme?.lowercased()
            if let host = parts.percentEncodedHost { parts.percentEncodedHost = host.lowercased() }
            text = parts.string ?? text
        }
        if text.hasSuffix("/") { text.removeLast() }
        return text
    }
}

extension Bookmark {
    /// A folder loses only the entries in it that can't be read, not itself (`LossyList`).
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        title = try container.decode(String.self, forKey: .title)
        url = try container.decodeIfPresent(URL.self, forKey: .url)
        children = try container.decodeLossyList(Bookmark.self, forKey: .children) ?? []
        dateAdded = try container.decodeIfPresent(Date.self, forKey: .dateAdded)
        dateGroupModified = try container.decodeIfPresent(Date.self, forKey: .dateGroupModified)
        separator = try container.decodeIfPresent(Bool.self, forKey: .separator)
    }
}

/// Each profile's bookmarks, in the order of the bookmarks bar, persisted as JSON. Incognito
/// windows use the main window's (as in Chrome). With "Same bookmarks in every profile" on
/// (Settings → Spaces & Profiles) there is one list, under `sharedKey`, and every profile reads
/// and changes that one: callers keep passing their profile and the store maps it.
@Observable
final class BookmarkStore {
    static let shared = BookmarkStore()

    /// The bookmarks bar of each profile, by profile ID, or just the one under `sharedKey`.
    private(set) var lists: [UUID: [Bookmark]] = [:]

    /// Where the bookmarks every profile shares are kept, in place of a profile ID.
    static let sharedKey = UUID(uuidString: "B00C3A4D-5A4E-4D00-8000-000000000000")!

    /// Every profile has the same bookmarks. Decided by the file itself (a list under
    /// `sharedKey`), so the setting and the bookmarks can never disagree.
    var isShared: Bool { lists[Self.sharedKey] != nil }

    /// The bookmarks a profile sees in a set of lists (this store's, or a snapshot of them).
    static func list(in lists: [UUID: [Bookmark]], for profile: UUID) -> [Bookmark] {
        lists[sharedKey] ?? lists[profile] ?? []
    }

    /// The list a profile reads and changes.
    private func key(_ profile: UUID) -> UUID { isShared ? Self.sharedKey : profile }
    @ObservationIgnored private let file: URL
    @ObservationIgnored private let saver = Debouncer(delay: 1)
    @ObservationIgnored private let writer = HistoryWriter(label: "tuff.bookmarks-save")
    @ObservationIgnored private var unsaved = false

    private struct IndexedPage {
        let bookmark: Bookmark
        let lowerTitle: String
        let lowerURL: String
        let urlLength: Int
    }
    private struct ProfileIndex {
        var byMatchKey: [String: Bookmark] = [:]
        var byID: [UUID: Bookmark] = [:]
        var pages: [IndexedPage] = []
    }
    @ObservationIgnored private var indexByProfile: [UUID: ProfileIndex] = [:]

    init(file: URL = Paths.appSupport.appendingPathComponent("bookmarks.json")) {
        self.file = file
        // A small file, read when first needed (the bookmarks bar, the menu or the command bar).
        // A bookmark that can't be read costs only itself; a damaged file is set aside.
        let loaded = DataFile.load([String: LossyList<Bookmark>].self, from: file)
        if loaded.damaged {
            loadDamaged = true
            DataFile.reportDamage(.bookmarks, dropped: loaded.dropped)
        }
        for (key, list) in loaded.value ?? [:] {
            if let id = UUID(uuidString: key) {
                lists[id] = list.items
                rebuildIndex(for: id)
            }
        }
    }

    /// The file was there but all or part of it couldn't be read (it was set aside).
    @ObservationIgnored private(set) var loadDamaged = false

    private func rebuildIndex(for profile: UUID) {
        guard let list = lists[profile] else {
            indexByProfile.removeValue(forKey: profile)
            return
        }
        var idx = ProfileIndex()
        func walk(_ items: [Bookmark]) {
            for item in items {
                idx.byID[item.id] = item
                if item.isSeparator { continue }
                if item.isFolder {
                    walk(item.children)
                } else if let url = item.url {
                    let key = Bookmark.matchKey(url)
                    if idx.byMatchKey[key] == nil { idx.byMatchKey[key] = item }
                    let abs = url.absoluteString
                    idx.pages.append(IndexedPage(
                        bookmark: item,
                        lowerTitle: item.title.lowercased(),
                        lowerURL: abs.lowercased(),
                        urlLength: abs.count
                    ))
                }
            }
        }
        walk(list)
        indexByProfile[profile] = idx
    }

    /// Re-populates `byID` after a move/reorder without re-parsing `URLComponents` or
    /// rebuilding `byMatchKey`/`pages`, since moving bookmarks never changes their URLs or titles.
    private func refreshIDIndex(for profile: UUID) {
        guard let list = lists[profile], var idx = indexByProfile[profile] else {
            rebuildIndex(for: profile)
            return
        }
        idx.byID.removeAll(keepingCapacity: true)
        func walk(_ items: [Bookmark]) {
            for item in items {
                idx.byID[item.id] = item
                if item.isFolder { walk(item.children) }
            }
        }
        walk(list)
        indexByProfile[profile] = idx
    }

    deinit {
        saver.cancel()
    }

    func items(for profile: UUID) -> [Bookmark] { Self.list(in: lists, for: profile) }

    /// The bookmark for this page, wherever it is.
    func bookmark(for url: URL, profile: UUID) -> Bookmark? {
        let profile = key(profile)
        _ = lists[profile]
        return indexByProfile[profile]?.byMatchKey[Bookmark.matchKey(url)]
    }

    func bookmark(withID id: UUID, profile: UUID) -> Bookmark? {
        let profile = key(profile)
        _ = lists[profile]
        return indexByProfile[profile]?.byID[id]
    }

    /// Pages whose title or address has every word typed, best first (title matches, then
    /// shorter addresses).
    func search(_ query: String, limit: Int, profile: UUID) -> [Bookmark] {
        guard limit > 0 else { return [] }
        let rawWords = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard !rawWords.isEmpty else { return [] }
        let needles = rawWords.map(ByteNeedle.init)
        let firstNeedle = needles[0]
        let profile = key(profile)
        _ = lists[profile]
        guard let pages = indexByProfile[profile]?.pages, !pages.isEmpty else { return [] }

        struct Hit {
            let bookmark: Bookmark
            let titleMatch: Bool
            let urlLength: Int
        }
        func better(_ a: Hit, _ b: Hit) -> Bool {
            if a.titleMatch != b.titleMatch { return a.titleMatch }
            return a.urlLength < b.urlLength
        }

        var top: [Hit] = []
        top.reserveCapacity(min(limit, 32))
        for page in pages {
            var matched = true
            for needle in needles {
                if !needle.isIn(page.lowerTitle) && !needle.isIn(page.lowerURL) {
                    matched = false
                    break
                }
            }
            guard matched else { continue }
            let hit = Hit(bookmark: page.bookmark, titleMatch: firstNeedle.isIn(page.lowerTitle), urlLength: page.urlLength)
            if top.count < limit {
                var pos = top.count
                while pos > 0 && better(hit, top[pos - 1]) { pos -= 1 }
                top.insert(hit, at: pos)
            } else if better(hit, top[limit - 1]) {
                var pos = limit - 1
                while pos > 0 && better(hit, top[pos - 1]) { pos -= 1 }
                top.removeLast()
                top.insert(hit, at: pos)
            }
        }
        return top.map(\.bookmark)
    }

    // MARK: Changes

    /// Adds a page at the end of the bar (or of `folder`), or at `index` there.
    @discardableResult
    func add(url: URL, title: String, profile: UUID, into folder: UUID? = nil, at index: Int? = nil) -> Bookmark {
        let now = Date()
        let bookmark = Bookmark(title: title.trimmed, url: url, dateAdded: now)
        insert(bookmark, into: folder, at: index, profile: profile)
        return bookmark
    }

    @discardableResult
    func addFolder(named name: String, profile: UUID, into parent: UUID? = nil, at index: Int? = nil) -> Bookmark {
        let now = Date()
        let folder = Bookmark(title: name.trimmed, url: nil, dateAdded: now, dateGroupModified: now)
        insert(folder, into: parent, at: index, profile: profile)
        return folder
    }

    @discardableResult
    func addSeparator(profile: UUID, into parent: UUID? = nil, at index: Int? = nil) -> Bookmark {
        let sep = Bookmark(title: "", url: nil, dateAdded: Date(), separator: true)
        insert(sep, into: parent, at: index, profile: profile)
        return sep
    }

    func update(_ id: UUID, title: String, url: URL?, profile: UUID) {
        change(profile) { list in
            _ = Self.modify(id, in: &list) { bookmark in
                guard !bookmark.isSeparator else { return }
                bookmark.title = title.trimmed
                // A folder stays a folder, a page stays a page.
                if !bookmark.isFolder, let url { bookmark.url = url }
            }
        }
    }

    func remove(_ id: UUID, profile: UUID) {
        change(profile) { list in _ = Self.take(id, from: &list) }
    }

    /// Where a bookmark is: the folder it is in (nil for the bar) and its place there.
    func location(of id: UUID, profile: UUID) -> (folder: UUID?, index: Int)? {
        func find(in list: [Bookmark], folder: UUID?) -> (UUID?, Int)? {
            if let index = list.firstIndex(where: { $0.id == id }) { return (folder, index) }
            for item in list where item.isFolder {
                if let found = find(in: item.children, folder: item.id) { return found }
            }
            return nil
        }
        return find(in: items(for: profile), folder: nil)
    }

    /// Puts a removed bookmark (a folder with what was in it) back where it was: Undo.
    func restore(_ bookmark: Bookmark, into folder: UUID?, at index: Int, profile: UUID) {
        guard self.bookmark(withID: bookmark.id, profile: profile) == nil else { return }
        insert(bookmark, into: folder, at: index, profile: profile)
    }

    /// Moves a bookmark to `index` in the bar (or in `folder`), counted with it already taken
    /// out; nil puts it at the end. A folder can't go inside itself.
    func move(_ id: UUID, into folder: UUID?, at index: Int?, profile: UUID) {
        let list = items(for: profile)
        guard let moving = Self.first(in: list, where: { $0.id == id }) else { return }
        if let folder {
            guard folder != id, Self.first(in: moving.children, where: { $0.id == folder }) == nil,
                  Self.first(in: list, where: { $0.id == folder })?.isFolder == true else { return }
        }
        change(profile, urlsChanged: false) { list in
            guard let taken = Self.take(id, from: &list) else { return }
            if !Self.insert(taken, into: folder, at: index, list: &list) { list.append(taken) }
        }
    }

    /// A deleted profile's bookmarks join the end of the profile its spaces went to (nothing to
    /// do when every profile shares them).
    func moveAll(from old: UUID, to new: UUID) {
        guard !isShared else { return }
        guard let moving = lists[old], !moving.isEmpty else {
            lists[old] = nil
            rebuildIndex(for: old)
            return
        }
        lists[new, default: []].append(contentsOf: moving)
        lists[old] = nil
        rebuildIndex(for: old)
        rebuildIndex(for: new)
        scheduleSave()
    }

    /// Replaces a profile's bookmarks with what sync merged.
    func replaceAll(_ list: [Bookmark], profile: UUID) {
        guard list != items(for: profile) else { return }
        let profile = key(profile)
        lists[profile] = list
        rebuildIndex(for: profile)
        scheduleSave(bulk: true)
    }

    /// Posted whenever bookmarks change (sync uploads the changes).
    static let didChange = Notification.Name("TuffBookmarksChanged")
    /// In `didChange`'s user info when many changes may have come at once (sync), not from one action.
    static let bulkKey = "bulk"

    private func insert(_ bookmark: Bookmark, into folder: UUID?, at index: Int?, profile: UUID) {
        change(profile) { list in
            if !Self.insert(bookmark, into: folder, at: index, list: &list) { list.append(bookmark) }
        }
    }

    private func change(_ profile: UUID, urlsChanged: Bool = true, _ body: (inout [Bookmark]) -> Void) {
        var list = items(for: profile)
        body(&list)
        guard list != items(for: profile) else { return }
        let profile = key(profile)
        lists[profile] = list
        if urlsChanged { rebuildIndex(for: profile) } else { refreshIDIndex(for: profile) }
        scheduleSave()
    }

    // MARK: Sharing between profiles

    /// Turns "Same bookmarks in every profile" on or off. On: every profile's bookmarks become one
    /// set, `profiles`' in that order (the first exactly as it was); a page another profile already
    /// has isn't added twice, and a folder with the same name at the same place takes the new
    /// pages. Off: each of `profiles` starts with its own copy of the shared set.
    func setShared(_ on: Bool, profiles: [UUID]) {
        guard on != isShared, !profiles.isEmpty else { return }
        if on {
            let others = lists.keys.filter { !profiles.contains($0) }.sorted { $0.uuidString < $1.uuidString }
            var merged: [Bookmark] = []
            var usedIDs = Set<UUID>()
            for profile in profiles + others {
                guard let list = lists[profile], !list.isEmpty else { continue }
                var known = Set<String>()
                Self.collectPages(merged, into: &known)
                Self.merge(list, into: &merged, known: known, usedIDs: &usedIDs)
            }
            lists = [Self.sharedKey: merged]
        } else {
            let list = lists[Self.sharedKey] ?? []
            lists = Dictionary(uniqueKeysWithValues: profiles.map { ($0, list) })
        }
        indexByProfile = [:]
        for key in lists.keys { rebuildIndex(for: key) }
        scheduleSave(bulk: true)
    }

    /// How many profiles have bookmarks of their own (sharing them would put those together).
    func profilesWithBookmarks(among profiles: [UUID]) -> Int {
        isShared ? 0 : profiles.filter { !(lists[$0] ?? []).isEmpty }.count
    }

    private static func collectPages(_ items: [Bookmark], into keys: inout Set<String>) {
        for item in items {
            if let url = item.url { keys.insert(Bookmark.matchKey(url)) }
            collectPages(item.children, into: &keys)
        }
    }

    /// Adds `items` to `target`, leaving out pages in `known`. A level that starts empty is
    /// copied as it is (separators too); into one that has bookmarks, folders join the folder of
    /// the same name. Every bookmark keeps its ID unless the merged set already uses it (profiles
    /// that were once shared hold copies with the same IDs).
    private static func merge(_ items: [Bookmark], into target: inout [Bookmark], known: Set<String>, usedIDs: inout Set<UUID>) {
        let copying = target.isEmpty
        func claim(_ item: Bookmark) -> Bookmark {
            var item = item
            if !usedIDs.insert(item.id).inserted {
                item.id = UUID()
                usedIDs.insert(item.id)
            }
            return item
        }
        for item in items {
            if item.isSeparator {
                if copying { target.append(claim(item)) }
                continue
            }
            if let url = item.url {
                guard !known.contains(Bookmark.matchKey(url)) else { continue }
                target.append(claim(item))
                continue
            }
            if !copying, let index = target.firstIndex(where: {
                $0.isFolder && $0.title.trimmed.caseInsensitiveCompare(item.title.trimmed) == .orderedSame
            }) {
                let before = target[index].children
                merge(item.children, into: &target[index].children, known: known, usedIDs: &usedIDs)
                if target[index].children != before { target[index].dateGroupModified = Date() }
                continue
            }
            var folder = item
            folder.children = []
            folder = claim(folder)
            merge(item.children, into: &folder.children, known: known, usedIDs: &usedIDs)
            // A folder whose pages were all there already isn't made again.
            if !folder.children.isEmpty || item.children.isEmpty { target.append(folder) }
        }
    }

    // MARK: Tree helpers

    private static func first(in list: [Bookmark], where match: (Bookmark) -> Bool) -> Bookmark? {
        for item in list {
            if match(item) { return item }
            if item.isFolder, let found = first(in: item.children, where: match) { return found }
        }
        return nil
    }

    /// Removes the bookmark with `id` from wherever it is in `list`, and returns it.
    private static func take(_ id: UUID, from list: inout [Bookmark]) -> Bookmark? {
        if let index = list.firstIndex(where: { $0.id == id }) { return list.remove(at: index) }
        for index in list.indices where list[index].isFolder {
            if let found = take(id, from: &list[index].children) {
                list[index].dateGroupModified = Date()
                return found
            }
        }
        return nil
    }

    private static func modify(_ id: UUID, in list: inout [Bookmark], _ body: (inout Bookmark) -> Void) -> Bool {
        for index in list.indices {
            if list[index].id == id {
                body(&list[index])
                return true
            }
            if list[index].isFolder, modify(id, in: &list[index].children, body) { return true }
        }
        return false
    }

    /// False when `folder` isn't in the list.
    private static func insert(_ bookmark: Bookmark, into folder: UUID?, at index: Int?, list: inout [Bookmark]) -> Bool {
        guard let folder else {
            list.insert(bookmark, at: min(max(0, index ?? list.count), list.count))
            return true
        }
        return modify(folder, in: &list) { target in
            target.children.insert(bookmark, at: min(max(0, index ?? target.children.count), target.children.count))
            target.dateGroupModified = Date()
        }
    }

    // MARK: Saving

    private func scheduleSave(bulk: Bool = false) {
        NotificationCenter.default.post(name: Self.didChange, object: self, userInfo: bulk ? [Self.bulkKey: true] : nil)
        unsaved = true
        saver.schedule { [weak self] in self?.saveNow() }
    }

    /// A save that failed (a full disk, a folder Tuff can't write to) is tried again, sooner at
    /// first, then less often; until one works the bookmarks stay unsaved, so quitting tries too.
    @ObservationIgnored private var failedSaves = 0
    @ObservationIgnored private var retry: DispatchWorkItem?

    func saveNow(synchronously: Bool = false) {
        saver.cancel()
        retry?.cancel()
        retry = nil
        guard unsaved else { return }
        unsaved = false
        let snapshot = Dictionary(uniqueKeysWithValues: lists.map { ($0.key.uuidString, $0.value) })
        let file = self.file
        let error = ErrorBox()
        writer.write(synchronously: synchronously) { [weak self] in
            do {
                try JSONEncoder().encode(snapshot).write(to: file, options: .atomic)
            } catch let failure {
                error.value = failure
            }
            guard !synchronously, let self else { return }
            DispatchQueue.main.async { [weak self] in self?.saved(error: error.value) }
        }
        if synchronously { saved(error: error.value) }
    }

    private final class ErrorBox: @unchecked Sendable { var value: Error? }

    private func saved(error: Error?) {
        guard let error else {
            failedSaves = 0
            DataFile.reportSaveSuccess(.bookmarks, file: file.lastPathComponent)
            return
        }
        NSLog("Tuff: couldn’t save bookmarks: \(error.localizedDescription)")
        unsaved = true
        failedSaves += 1
        if failedSaves == 1 {
            // Once until a save works again, not on every retry.
            DataFile.reportSaveFailure(.bookmarks, file: file.lastPathComponent, error: error, retry: { [weak self] in self?.saveNow() })
        }
        let delay = min(60, 2 * pow(2, Double(min(failedSaves - 1, 5))))
        let item = DispatchWorkItem { [weak self] in self?.saveNow() }
        retry = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }
}

// MARK: - Window actions

extension BrowserState {
    /// Whose bookmarks this window shows: its profile's, or for an Incognito window the main
    /// window's. Nil before the session is restored.
    var bookmarksProfileID: UUID? {
        let owner = isPrivate ? BrowserState.shared : self
        return owner.profiles.isEmpty ? nil : owner.currentProfile.id
    }

    /// The bar only exists in the horizontal layout; vertical tabs keep bookmarks out of sight
    /// (the Bookmarks menu and the command bar still find them).
    var bookmarksBarShowing: Bool { tabLayout == .horizontal && AppSettings.shared.tabs.showBookmarksBar }

    /// The bookmark for the page on screen, if it has one.
    var currentBookmark: Bookmark? {
        guard let url = selectedTab?.url, let profile = bookmarksProfileID else { return nil }
        return BookmarkStore.shared.bookmark(for: url, profile: profile)
    }

    var canBookmarkCurrentPage: Bool { Bookmark.canSave(selectedTab?.url) && bookmarksProfileID != nil }

    /// ⇧⌘D and the star in the address bar: bookmarks the page and asks for its name (as
    /// Chrome's bubble does), or edits the bookmark it already has.
    func bookmarkCurrentPage() {
        guard let tab = selectedTab, let url = tab.url, Bookmark.canSave(url), let profile = bookmarksProfileID else { return }
        if let existing = BookmarkStore.shared.bookmark(for: url, profile: profile) {
            Task { @MainActor in await self.edit(existing) }
            return
        }
        let added = BookmarkStore.shared.add(url: url, title: tab.displayTitle, profile: profile)
        Task { @MainActor in
            guard await self.edit(added, justAdded: true) else { return }
            if self.tabLayout == .horizontal, !self.bookmarksBarShowing {
                self.show(Toast(symbol: "star.fill", text: "Bookmarked" + (MenuShortcuts.keys(#selector(AppDelegate.toggleBookmarksBar(_:))).map { " · \($0) shows the bar" } ?? "")))
            }
        }
    }

    func bookmark(_ tab: Tab, into folder: UUID? = nil, at index: Int? = nil) {
        guard let url = tab.url, Bookmark.canSave(url), let profile = bookmarksProfileID else { return }
        BookmarkStore.shared.add(url: url, title: tab.displayTitle, profile: profile, into: folder, at: index)
    }

    func toggleBookmarksBar() {
        AppSettings.shared.tabs.showBookmarksBar.toggle()
    }

    /// Opens a bookmarked page in the tab on screen, or in a new tab.
    func open(_ bookmark: Bookmark, inNewTab: Bool = false, select: Bool = true) {
        guard let url = bookmark.url else { return }
        if !inNewTab, let tab = selectedTab, !tab.isExtensionPage {
            tab.load(url)
            focusWebView()
        } else {
            newTab(url: url, select: select)
        }
    }

    /// The folder's pages in new tabs, showing the first.
    func openAll(in folder: Bookmark) {
        for (index, page) in folder.pages.enumerated() {
            open(page, inNewTab: true, select: index == 0)
        }
    }

    /// Edits a bookmark's name and address (a folder's name) on a card, which can also remove it.
    /// `justAdded`: the page was bookmarked a moment ago; the card names it, and leaving it with
    /// Esc keeps the bookmark as it is. Returns false when the bookmark was removed.
    @MainActor
    @discardableResult
    func edit(_ bookmark: Bookmark, justAdded: Bool = false) async -> Bool {
        guard let profile = bookmarksProfileID else { return true }
        var prompt = Prompt(
            symbol: bookmark.isFolder ? "folder.fill" : "star.fill",
            title: bookmark.isFolder ? "Rename Folder" : (justAdded ? "Bookmark Added" : "Edit Bookmark"),
            confirmTitle: justAdded ? "Done" : "Save"
        )
        // Nothing to cancel: the page is already bookmarked, and Remove undoes it.
        if justAdded { prompt.cancelTitle = nil }
        prompt.browser = self
        if bookmark.isFolder {
            prompt.fields = [Prompt.Field(placeholder: "Folder name", text: bookmark.title)]
        } else {
            prompt.icon = bookmark.url.flatMap { FaviconStore.shared.cachedIcon(for: $0) }
            prompt.symbolColor = .systemYellow
            prompt.message = "Leave the name empty to show just the site’s icon on the bookmarks bar."
            prompt.fields = [
                Prompt.Field(placeholder: "Name", text: bookmark.title),
                Prompt.Field(placeholder: "Address", text: bookmark.url?.absoluteString ?? ""),
            ]
            prompt.alternateTitle = "Remove"
        }
        let result = await PromptPresenter.ask(prompt)
        if result.alternate {
            BookmarkStore.shared.remove(bookmark.id, profile: profile)
            show(Toast(symbol: "star.slash", text: "Bookmark removed"))
            return false
        }
        guard result.confirmed else { return true }
        let title = result.fields.first ?? bookmark.title
        let address = result.fields.count > 1 ? result.fields[1].trimmed : ""
        let url = address.isEmpty ? bookmark.url : Self.resolve(address, engine: AppSettings.shared.general.searchEngine, allowingScripts: true)
        BookmarkStore.shared.update(bookmark.id, title: title, url: url, profile: profile)
        return true
    }

    /// Asks for a name, then adds an empty folder at the end of the bar or of `parent` (or at `index`).
    @MainActor
    func addBookmarkFolder(into parent: UUID? = nil, at index: Int? = nil) async {
        guard let profile = bookmarksProfileID else { return }
        var prompt = Prompt(
            symbol: "folder.badge.plus", title: "New Bookmark Folder", confirmTitle: "Add Folder",
            fields: [Prompt.Field(placeholder: "Folder name", text: "New Folder")]
        )
        prompt.browser = self
        let result = await PromptPresenter.ask(prompt)
        guard result.confirmed else { return }
        let name = result.fields.first?.trimmed ?? ""
        BookmarkStore.shared.addFolder(named: name.isEmpty ? "New Folder" : name, profile: profile, into: parent, at: index)
    }

    /// Removes a bookmark; a folder with pages in it asks first.
    @MainActor
    func delete(_ bookmark: Bookmark) async {
        guard let profile = bookmarksProfileID else { return }
        if bookmark.isFolder, !bookmark.children.isEmpty {
            let count = bookmark.pages.count
            var prompt = Prompt(
                symbol: "folder.fill",
                title: "Delete “\(bookmark.displayTitle)”?",
                message: "The folder and the \(count == 1 ? "bookmark" : "\(count) bookmarks") in it will be deleted. This can’t be undone.",
                confirmTitle: "Delete Folder",
                destructive: true
            )
            prompt.browser = self
            guard await PromptPresenter.present(prompt) else { return }
        }
        BookmarkStore.shared.remove(bookmark.id, profile: profile)
    }
}
