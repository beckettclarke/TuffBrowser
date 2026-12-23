import AppKit

extension Bookmark {
    /// Pages that can be saved: not blank tabs or extensions' own pages.
    static func canSave(_ url: URL?) -> Bool {
        guard let url, let scheme = url.scheme?.lowercased() else { return false }
        return !ExtensionManager.isExtensionPage(url) && scheme != "about"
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
