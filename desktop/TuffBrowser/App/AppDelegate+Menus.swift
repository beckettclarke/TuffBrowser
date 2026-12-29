import AppKit
import UniformTypeIdentifiers
import WebKit

/// Menu commands beyond tabs and navigation: files, page source, downloads, history, find
/// again, and the keyboard shortcuts card.
extension AppDelegate {
    // MARK: File

    /// ⌘O: opens files from the Mac (web pages, PDFs, office documents, pictures, text) in new tabs.
    @objc func openFile(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.html, .image, .plainText, .svg, .webArchive, .xml, .json, .movie, .audio]
            + MarkdownRenderer.contentTypes + JSONRenderer.contentTypes + TextRenderer.contentTypes + MailRenderer.contentTypes + DocumentFormat.contentTypes + VideoFormat.contentTypes
        panel.allowsOtherFileTypes = true
        let state = self.state
        let open: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK else { return }
            panel.urls.forEach { state.newTab(url: $0) }
        }
        if let window = state.window {
            panel.beginSheetModal(for: window, completionHandler: open)
        } else {
            open(panel.runModal())
        }
    }

    /// ⇧⌘W: closes the window in front (an Incognito one closes for good; the main one comes back
    /// from the Dock with its tabs).
    @objc func closeWindow(_ sender: Any?) {
        (NSApp.keyWindow ?? state.window)?.performClose(sender)
    }

    /// ⇧⌘S: saves the page as a Web Archive (the whole page, pictures and all), or as HTML (its
    /// source) or PDF when given that ending.
    @objc func savePageAs(_ sender: Any?) {
        guard let tab = state.selectedTab, let webView = tab.webView, let window = state.window else { return }
        let panel = NSSavePanel()
        let base = tab.displayTitle.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-").trimmed
        panel.nameFieldStringValue = (base.isEmpty ? "Page" : base) + ".webarchive"
        panel.allowedContentTypes = [.webArchive, .html, .pdf]
        panel.allowsOtherFileTypes = false
        panel.canSelectHiddenExtension = true
        panel.message = "A Web Archive keeps the whole page. Name it .html for the source only, or .pdf for a PDF."
        panel.directoryURL = AppSettings.shared.downloads.folder
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            let fail: (Error?) -> Void = { error in
                guard let error else { return }
                self?.state.show(Toast(symbol: "exclamationmark.triangle", text: "Couldn’t save: \(error.localizedDescription)"))
            }
            switch url.pathExtension.lowercased() {
            case "html", "htm":
                webView.evaluateJavaScript("document.documentElement.outerHTML") { result, error in
                    guard let html = result as? String else { fail(error); return }
                    do { try ("<!doctype html>\n" + html).write(to: url, atomically: true, encoding: .utf8) } catch { fail(error) }
                }
            case "pdf":
                webView.createPDF { result in
                    switch result {
                    case .success(let data): do { try data.write(to: url, options: .atomic) } catch { fail(error) }
                    case .failure(let error): fail(error)
                    }
                }
            default:
                webView.createWebArchiveData { result in
                    switch result {
                    case .success(let data): do { try data.write(to: url, options: .atomic) } catch { fail(error) }
                    case .failure(let error): fail(error)
                    }
                }
            }
        }
    }

    // MARK: View

    /// ⌥⌘U: the page's HTML in a new tab beside it.
    @objc func viewSource(_ sender: Any?) {
        guard let tab = state.selectedTab, let url = tab.url,
              var components = URLComponents(string: "\(InternalPage.scheme)://\(InternalPage.source.rawValue)") else { return }
        components.queryItems = [URLQueryItem(name: "url", value: url.absoluteString)]
        guard let source = components.url else { return }
        state.newTab(url: source, after: tab)
    }

    /// ⌥⌘L: opens the downloads page (web downloads and torrents) in a tab.
    @objc func showDownloads(_ sender: Any?) {
        state.downloadsVisible = false
        state.showDownloadsPage()
    }

    /// Edit → Paste and Go: opens what's on the clipboard in the current tab.
    @objc func pasteAndGo(_ sender: Any?) {
        ensureBrowserWindow()
        state.pasteAndGo()
    }

    // MARK: History

    /// History → Clear History…: this profile's History and recently closed tabs. Cookies and
    /// website data stay (Settings → Privacy clears those).
    @objc func clearHistory(_ sender: Any?) {
        let state = self.state
        let profileID = state.currentProfile.id
        let pages = HistoryStore.shared.count(profileID: profileID)
        let prompt = Prompt(
            symbol: "clock.arrow.circlepath",
            title: "Clear all history?",
            subtitle: pages == 1 ? "1 page" : "\(pages) pages",
            message: "Removes this profile’s pages from History and its recently closed tabs. Cookies and website data stay.",
            confirmTitle: "Clear History",
            destructive: true,
            checkbox: "Also clear the downloads list"
        )
        Task { @MainActor in
            let result = await PromptPresenter.ask(prompt)
            guard result.confirmed else { return }
            HistoryStore.shared.clear(profileID: profileID)
            state.forgetClosedTabs(profileID: profileID)
            if result.checked { DownloadManager.shared.clearFinished() }
            state.show(Toast(symbol: "checkmark", text: "History cleared"))
        }
    }

    // MARK: Edit

    /// ⌘G / ⇧⌘G.
    @objc func findNext(_ sender: Any?) { state.findAgain(forward: true) }
    @objc func findPrevious(_ sender: Any?) { state.findAgain(forward: false) }

    // MARK: Help

    /// Help → Keyboard Shortcuts: the main ones on a card, as they are now (Settings →
    /// Shortcuts changes them).
    @objc func showKeyboardShortcuts(_ sender: Any?) {
        func keys(_ action: Selector) -> String { MenuShortcuts.text(action) }
        /// "⌘T  New tab · ⌘L  Edit address", leaving out commands with no shortcut.
        func line(_ pairs: [(String, String)]) -> String {
            pairs.filter { !$0.0.isEmpty }.map { "\($0.0)  \($0.1)" }.joined(separator: " · ")
        }
        let tabs = MenuShortcuts.numberedText(#selector(selectTabByNumber(_:)))
        let spaces = MenuShortcuts.numberedText(#selector(selectSpaceByNumber(_:)))
        let shortcuts: [(String, String)] = [
            ("magnifyingglass", line([(keys(#selector(newTab(_:))), "New tab"), (keys(#selector(openLocation(_:))), "Edit address")])),
            ("xmark.square", line([(keys(#selector(closeTab(_:))), "Close tab"), (keys(#selector(reopenClosedTab(_:))), "Reopen closed tab")])),
            ("sidebar.left", line([(keys(#selector(toggleSidebar(_:))), "Toggle sidebar"), (keys(#selector(toggleSidePanel(_:))), "Extension panel")])),
            ("rectangle.split.2x1", line([(keys(#selector(toggleSplit(_:))), "Split view"), (keys(#selector(focusOtherSplitSide(_:))), "Switch side")])),
            ("rectangle.stack", line([(tabs, "Tabs"), (spaces, "Spaces"), (keys(#selector(nextSpace(_:))), "Next space")])),
            ("pin", line([(keys(#selector(togglePin(_:))), "Pin tab"), (keys(#selector(toggleMute(_:))), "Mute tab")])),
            ("star", line([(keys(#selector(bookmarkPage(_:))), "Bookmark page"), (keys(#selector(toggleBookmarksBar(_:))), "Bookmarks bar")])),
            ("text.magnifyingglass", line([(keys(#selector(findInPage(_:))), "Find"), (keys(#selector(findNext(_:))), "Next match"), (keys(#selector(findPrevious(_:))), "Previous match")])),
            ("arrow.down.circle", line([(keys(#selector(showDownloads(_:))), "Downloads"), (keys(#selector(showHistory(_:))), "History")])),
            ("chevron.left.forwardslash.chevron.right", line([(keys(#selector(viewSource(_:))), "View source"), (keys(#selector(showInspector(_:))), "Web Inspector")])),
            ("camera.viewfinder", line([(keys(#selector(takeScreenshot(_:))), "Take screenshot")])),
            ("eyeglasses", line([(keys(#selector(newIncognitoWindow(_:))), "New Incognito window")])),
        ].filter { !$0.1.isEmpty }
        Task { @MainActor in
            await PromptPresenter.present(Prompt(
                symbol: "keyboard",
                title: "Keyboard Shortcuts",
                items: shortcuts.map { Prompt.Item(symbol: $0.0, text: $0.1) },
                confirmTitle: "Done",
                cancelTitle: nil
            ))
        }
    }

    // MARK: Validation

    /// The commands above, for `validateMenuItem`.
    func validateMoreMenuItems(_ menuItem: NSMenuItem) -> Bool {
        let windowVisible = state.window?.isVisible == true
        let tab = windowVisible ? state.selectedTab : nil
        let isWebPage = tab?.webView != nil && !(tab?.pdf?.isReady ?? false)
        switch menuItem.action {
        case #selector(savePageAs(_:)):
            return isWebPage
        case #selector(viewSource(_:)):
            return isWebPage && ["http", "https"].contains(tab?.url?.scheme?.lowercased() ?? "")
        case #selector(findNext(_:)), #selector(findPrevious(_:)):
            return tab != nil
        case #selector(pasteAndGo(_:)):
            return windowVisible && state.pasteAndGoText != nil && !WebAppMode.isActive
        case #selector(installAsApp(_:)):
            return isWebPage && !state.isPrivate && ["http", "https"].contains(tab?.url?.scheme?.lowercased() ?? "")
        case #selector(openPageInTuff(_:)):
            return tab?.url != nil
        case #selector(clearHistory(_:)):
            return HistoryStore.shared.count(profileID: state.currentProfile.id) > 0 || state.hasClosedTabs
        default:
            return validateBookmarkMenuItem(menuItem)
        }
    }
}
