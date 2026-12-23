import AppKit
import UniformTypeIdentifiers

// MARK: - Window actions

extension BrowserState {
    /// Bookmarks → Import Bookmarks… and Settings › Import: reads an HTML file off the main
    /// thread, says on a card where its bookmarks will go and how many, then adds them. Returns
    /// what happened, or nil when nothing was chosen or the card was cancelled.
    @MainActor
    func importBookmarksFile(host: Prompt.Host = .browser, profileID explicitProfileID: UUID? = nil, file chosen: URL? = nil) async -> String? {
        guard let profileID = explicitProfileID ?? bookmarksProfileID else { return nil }
        let owner = isPrivate ? BrowserState.shared : self
        let profileName = owner.profiles.first { $0.id == profileID }?.name ?? owner.currentProfile.name
        let file: URL
        if let chosen {
            file = chosen
        } else {
            let panel = NSOpenPanel()
            panel.allowedContentTypes = [.html]
            panel.allowsMultipleSelection = false
            panel.message = "Choose a bookmarks file exported from another browser."
            guard panel.runModal() == .OK, let url = panel.url else { return nil }
            file = url
        }

        let store = BookmarkStore.shared
        let snapshot = store.items(for: profileID)
        let folderName = "Imported " + Date().formatted(date: .abbreviated, time: .omitted)
        let work = Task.detached(priority: .userInitiated) { () -> (BookmarksHTML.Parsed, BookmarksHTML.Plan)? in
            guard let data = try? Data(contentsOf: file), let parsed = BookmarksHTML.parse(data) else { return nil }
            return (parsed, BookmarksHTML.plan(parsed, into: snapshot, folderName: folderName))
        }
        let fileName = file.lastPathComponent
        guard let read = await work.value, read.0.pageCount > 0 else {
            var notice = Prompt(
                host: host, symbol: "book.closed", title: "No bookmarks found",
                message: "“\(fileName)” has no bookmarks Tuff can read. Export them from your other browser as an HTML file.",
                confirmTitle: "OK"
            )
            notice.cancelTitle = nil
            notice.browser = self
            _ = await PromptPresenter.present(notice)
            return nil
        }
        let parsed = read.0
        var plan = read.1
        let total = parsed.pageCount
        if plan.added == 0 {
            var notice = Prompt(
                host: host, symbol: "bookmark.fill", symbolColor: .systemBlue, title: "Nothing new to import",
                message: "\(total == 1 ? "The bookmark" : "All \(total.formatted()) bookmarks") in “\(fileName)” \(total == 1 ? "is" : "are") already in “\(profileName)”.",
                confirmTitle: "OK"
            )
            notice.cancelTitle = nil
            notice.browser = self
            _ = await PromptPresenter.present(notice)
            return "No new bookmarks in \(fileName)."
        }
        var message: String
        if let folder = plan.folder {
            message = "They go in a new folder, “\(folder)”, after your other bookmarks in “\(profileName)”, keeping their folders."
        } else {
            message = "“\(profileName)” has no bookmarks yet, so they come in as they are: folders and all, the file’s bookmarks bar on Tuff’s."
        }
        if plan.skipped > 0 {
            message += " \(plan.skipped.formatted()) \(plan.skipped == 1 ? "is" : "are") already bookmarked and won’t be added again."
        }
        var prompt = Prompt(
            host: host, symbol: "bookmark.fill", symbolColor: .systemBlue,
            title: "Import \(plan.added.formatted()) \(plan.added == 1 ? "bookmark" : "bookmarks")?",
            message: message,
            confirmTitle: "Import"
        )
        prompt.subtitle = fileName
        prompt.browser = self
        guard await PromptPresenter.present(prompt) else { return nil }
        guard owner.profiles.contains(where: { $0.id == profileID }) else { return BrowserImporter.destinationGone }
        // Bookmarks changed while the card was up: work it out again on what's there now.
        let now = store.items(for: profileID)
        if now != snapshot { plan = BookmarksHTML.plan(parsed, into: now, folderName: folderName) }
        guard plan.added > 0 else { return "No new bookmarks in \(fileName)." }
        store.replaceAll(plan.list, profile: profileID)
        return "Imported \(plan.added.formatted()) \(plan.added == 1 ? "bookmark" : "bookmarks") into “\(profileName)”."
    }

    /// Bookmarks → Export Bookmarks… and Settings › Import: saves the profile's bookmarks as an
    /// HTML file other browsers can import. Returns what happened, or nil when cancelled.
    @MainActor
    func exportBookmarksFile(profileID explicitProfileID: UUID? = nil, to chosen: URL? = nil) async -> String? {
        guard let profileID = explicitProfileID ?? bookmarksProfileID else { return nil }
        let list = BookmarkStore.shared.items(for: profileID)
        let file: URL
        if let chosen {
            file = chosen
        } else {
            let panel = NSSavePanel()
            panel.allowedContentTypes = [.html]
            panel.nameFieldStringValue = "Tuff Bookmarks.html"
            panel.message = "Other browsers can import this file."
            guard panel.runModal() == .OK, let url = panel.url else { return nil }
            file = url
        }
        let count = list.reduce(0) { $0 + ($1.isFolder ? $1.pages.count : ($1.url == nil ? 0 : 1)) }
        let written = await Task.detached(priority: .userInitiated) {
            (try? Data(BookmarksHTML.export(list).utf8).write(to: file, options: .atomic)) != nil
        }.value
        guard written else { return "Couldn’t save \(file.lastPathComponent)." }
        return "Exported \(count.formatted()) \(count == 1 ? "bookmark" : "bookmarks") to \(file.lastPathComponent)."
    }
}
