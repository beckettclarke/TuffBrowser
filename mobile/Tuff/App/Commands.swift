import UIKit
import WebKit

/// What a keyboard's shortcuts and the iPad's menu bar do, with the Mac app's keys.
enum AppCommand: String, CaseIterable {
    case settings
    case newTab, newIncognitoTab, newSpace, openLocation, closeTab, reopenTab, share, print
    case find, findNext, findPrevious
    case toggleSidebar, split, otherSide, swapSides, reload, reloadFromOrigin, stop, zoomReset, zoomIn, zoomOut, reader, translate, pictureInPicture, downloads
    case back, forward, history
    case bookmark, bookmarks, bookmarksBar
    case nextTab, previousTab, nextTabByArrow, previousTabByArrow, pin, duplicate, copyLink
    case nextSpace, previousSpace

    /// Its name, and its keys.
    var item: (title: String, input: String, modifiers: UIKeyModifierFlags)? {
        switch self {
        case .settings: ("Settings…", ",", .command)
        case .newTab: ("New Tab", "t", .command)
        case .newIncognitoTab: ("New Incognito Tab", "n", [.command, .shift])
        case .newSpace: ("New Space…", "n", [.command, .control])
        case .openLocation: ("Open Location…", "l", .command)
        case .closeTab: ("Close Tab", "w", .command)
        case .reopenTab: ("Reopen Closed Tab", "t", [.command, .shift])
        case .share: ("Share…", "", [])
        case .print: ("Print…", "p", .command)
        case .find: ("Find in Page…", "f", .command)
        case .findNext: ("Find Next", "g", .command)
        case .findPrevious: ("Find Previous", "g", [.command, .shift])
        case .toggleSidebar: ("Toggle Sidebar", "s", .command)
        case .split: ("New Split View…", "\\", .command)
        case .otherSide: ("Switch Split Side", "\\", [.command, .alternate])
        case .swapSides: ("Swap Split Sides", "\\", [.command, .shift])
        case .reload: ("Reload Page", "r", .command)
        case .reloadFromOrigin: ("Reload From Origin", "r", [.command, .shift])
        case .stop: ("Stop", ".", .command)
        case .zoomReset: ("Actual Size", "0", .command)
        case .zoomIn: ("Zoom In", "=", .command)
        case .zoomOut: ("Zoom Out", "-", .command)
        case .reader: ("Reader Mode", "r", [.command, .alternate])
        case .translate: ("Translate Page", "t", [.command, .alternate])
        case .pictureInPicture: ("Picture in Picture", "p", [.command, .control])
        case .downloads: ("Show Downloads", "l", [.command, .alternate])
        case .back: ("Back", "[", .command)
        case .forward: ("Forward", "]", .command)
        case .history: ("Show All History", "y", .command)
        case .bookmark: ("Bookmark This Page", "d", [.command, .shift])
        case .bookmarks: ("Show All Bookmarks", "b", [.command, .alternate])
        case .bookmarksBar: ("Show Bookmarks Bar", "b", [.command, .shift])
        case .nextTab: ("Next Tab", "\t", .control)
        case .previousTab: ("Previous Tab", "\t", [.control, .shift])
        case .nextTabByArrow: ("Next Tab", UIKeyCommand.inputDownArrow, [.command, .alternate])
        case .previousTabByArrow: ("Previous Tab", UIKeyCommand.inputUpArrow, [.command, .alternate])
        case .pin: ("Pin Tab", "d", .command)
        case .duplicate: ("Duplicate Tab", "d", [.command, .alternate])
        case .copyLink: ("Copy Link", "c", [.command, .shift])
        case .nextSpace: ("Next Space", UIKeyCommand.inputRightArrow, [.command, .alternate])
        case .previousSpace: ("Previous Space", UIKeyCommand.inputLeftArrow, [.command, .alternate])
        }
    }

    @MainActor
    func isEnabled(in browser: Browser) -> Bool {
        let tab = browser.selectedTab, hasPage = tab?.url != nil
        switch self {
        case .settings, .newTab, .newIncognitoTab, .newSpace, .openLocation, .downloads, .history, .bookmarks: return true
        case .toggleSidebar: return browser.isWide && browser.settings.tabLayout == .sidebar
        case .split: return browser.isWide && hasPage
        case .otherSide, .swapSides: return browser.shownSplit != nil
        case .bookmarksBar: return browser.isWide && browser.settings.tabLayout == .horizontal
        case .closeTab: return tab != nil
        case .pictureInPicture: return tab?.video.hasPlayed == true
        case .reopenTab: return !browser.closedTabs.isEmpty
        case .stop: return tab?.isLoading == true
        case .back: return tab?.canGoBack == true
        case .forward: return tab?.canGoForward == true
        case .bookmark, .pin: return hasPage && tab?.isPrivate == false
        case .nextTab, .previousTab, .nextTabByArrow, .previousTabByArrow: return browser.tabs.count > 1
        case .nextSpace, .previousSpace: return browser.spaces.count > 1 || browser.isIncognito
        default: return hasPage
        }
    }

    /// What it's called now, when that depends on the page.
    @MainActor
    func title(in browser: Browser) -> String {
        let tab = browser.selectedTab
        switch self {
        case .split where browser.shownSplit != nil: return "Leave Split View"
        case .reader where tab?.reader != nil: return "Leave Reader Mode"
        case .translate where tab?.translation != nil: return "Show Original"
        case .pictureInPicture where tab?.video.isFloating == true: return "Leave Picture in Picture"
        case .pin where tab.map(browser.isPinned) == true: return "Unpin Tab"
        case .bookmark where tab.flatMap(browser.bookmark(of:)) != nil: return "Edit Bookmark…"
        case .bookmarksBar where browser.settings.showsBookmarksBar: return "Hide Bookmarks Bar"
        default: return item?.title ?? ""
        }
    }

    @MainActor
    func run(in browser: Browser) {
        let tab = browser.selectedTab
        switch self {
        case .settings: browser.openSettings()
        case .newTab: browser.openSearch()
        case .newIncognitoTab:
            browser.setIncognito(true)
            browser.openSearch()
        case .newSpace: browser.startSpace()
        case .openLocation: if tab?.url == nil { browser.openSearch() } else { browser.editAddress() }
        case .closeTab: if let tab { browser.close(tab) }
        case .reopenTab: browser.reopenClosedTab()
        case .share: if let tab { PageActions.share(tab) }
        case .print: if let tab { PageActions.print(tab) }
        case .find: tab?.shownWebView?.findInteraction?.presentFindNavigator(showingReplace: false)
        case .findNext: tab?.shownWebView?.findInteraction?.findNext()
        case .findPrevious: tab?.shownWebView?.findInteraction?.findPrevious()
        case .toggleSidebar: browser.settings.showsSidebar.toggle()
        case .split: if browser.shownSplit == nil { browser.askForSplit() } else { browser.leaveSplit() }
        case .otherSide: if let other = tab.flatMap(browser.partner(of:)) { browser.select(other) }
        case .swapSides: browser.swapSplit()
        case .reload: tab?.loadedWebView?.reload()
        case .reloadFromOrigin: tab?.reloadFromOrigin()
        case .stop: tab?.loadedWebView?.stopLoading()
        case .zoomReset:
            tab?.siteOptions.resetZoom(for: tab?.url)
            tab?.applyZoom()
        case .zoomIn, .zoomOut:
            _ = tab?.siteOptions.stepZoom(for: tab?.url, in: self == .zoomIn)
            tab?.applyZoom()
        case .reader: tab?.toggleReader()
        case .translate: tab?.toggleTranslation()
        case .pictureInPicture: tab?.togglePictureInPicture()
        case .downloads: browser.openSettings(to: .downloads)
        case .back: tab?.loadedWebView?.goBack()
        case .forward: tab?.loadedWebView?.goForward()
        case .history: browser.openSettings(to: .history)
        case .bookmark:
            guard let tab else { return }
            if browser.bookmark(of: tab) == nil { browser.addBookmark(of: tab) } else { browser.editBookmark(of: tab) }
        case .bookmarks: browser.openSettings(to: .bookmarks(nil))
        case .bookmarksBar: browser.settings.showsBookmarksBar.toggle()
        case .nextTab, .nextTabByArrow: browser.selectNext(1)
        case .previousTab, .previousTabByArrow: browser.selectNext(-1)
        case .pin:
            guard let tab else { return }
            if browser.isPinned(tab), let id = tab.savedID { browser.unsave(id) } else { browser.save(tab, in: browser.pinPlace(of: tab)) }
        case .duplicate: if let tab { browser.duplicate(tab) }
        case .copyLink:
            UIPasteboard.general.url = tab?.url
            browser.tell("link", "Link copied")
        case .nextSpace: browser.switchSpace(by: 1)
        case .previousSpace: browser.switchSpace(by: -1)
        }
    }
}

/// The system's own cards for a page.
@MainActor
enum PageActions {
    static func share(_ tab: WebTab) {
        guard let url = tab.url, let view = tab.loadedWebView, let presenter = view.window?.rootViewController else { return }
        let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        sheet.popoverPresentationController?.sourceView = view
        sheet.popoverPresentationController?.sourceRect = CGRect(x: view.bounds.midX, y: 0, width: 1, height: 1)
        presenter.present(sheet, animated: true)
    }

    static func print(_ tab: WebTab) {
        guard let view = tab.shownWebView else { return }
        let info = UIPrintInfo(dictionary: nil)
        info.outputType = .general
        info.jobName = tab.displayTitle
        let printer = UIPrintInteractionController.shared
        printer.printInfo = info
        printer.printFormatter = view.viewPrintFormatter()
        printer.present(animated: true)
    }
}

/// The app delegate is the last to be asked about a key, whatever has the keyboard, or if nothing has.
extension AppDelegate {
    override func buildMenu(with builder: any UIMenuBuilder) {
        super.buildMenu(with: builder)
        guard builder.system == .main else { return }
        // Tuff has one window, and its own ways to do these.
        for menu: UIMenu.Identifier in [.newItem, .close, .document, .find, .format, .toolbar, .preferences, .sidebar, .bringAllToFront] { builder.remove(menu: menu) }

        func group(_ commands: AppCommand...) -> UIMenu {
            UIMenu(options: .displayInline, children: commands.map(menuItem))
        }
        builder.insertSibling(group(.settings), afterMenu: .about)
        builder.replaceChildren(ofMenu: .file) { _ in
            [group(.newTab, .newIncognitoTab, .newSpace, .openLocation), group(.closeTab, .reopenTab), group(.share, .print)]
        }
        builder.insertChild(group(.find, .findNext, .findPrevious), atEndOfMenu: .edit)
        builder.insertChild(group(.copyLink), atEndOfMenu: .edit)
        builder.insertChild(group(.reader, .translate, .pictureInPicture, .downloads), atStartOfMenu: .view)
        builder.insertChild(group(.zoomReset, .zoomIn, .zoomOut), atStartOfMenu: .view)
        builder.insertChild(group(.reload, .reloadFromOrigin, .stop), atStartOfMenu: .view)
        builder.insertChild(group(.toggleSidebar, .split, .otherSide, .swapSides), atStartOfMenu: .view)
        let numbered = (1...9).map { (number: Int) in
            UIKeyCommand(title: number == 9 ? "Last Tab" : "Tab \(number)", action: #selector(selectNumberedTab), input: "\(number)",
                         modifierFlags: .command, propertyList: number)
        }
        let spaces = (1...9).map { (number: Int) in
            UIKeyCommand(title: "Space \(number)", action: #selector(selectNumberedSpace), input: "\(number)", modifierFlags: .control, propertyList: number)
        }
        for menu in [
            UIMenu(title: "Spaces", children: [group(.nextSpace, .previousSpace), UIMenu(options: .displayInline, children: spaces)]),
            UIMenu(title: "Tabs", children: [group(.nextTab, .previousTab, .nextTabByArrow, .previousTabByArrow), group(.pin, .duplicate),
                                             UIMenu(options: .displayInline, children: numbered)]),
            UIMenu(title: "Bookmarks", children: [group(.bookmark, .bookmarks, .bookmarksBar)]),
            UIMenu(title: "History", children: [group(.back, .forward), group(.history)]),
        ] { builder.insertSibling(menu, afterMenu: .view) }

        // Extensions' own, as long as Tuff has no use for the keys.
        let taken = Set(AppCommand.allCases.compactMap(\.item).map { [$0.input.lowercased(), "\($0.modifiers.rawValue)"] }
            + (numbered + spaces).map { [$0.input ?? "", "\($0.modifierFlags.rawValue)"] })
        let extensions = ExtensionManager.shared.commandMenus(taken: taken, action: #selector(runExtensionCommand))
        if !extensions.isEmpty { builder.insertSibling(UIMenu(title: "Extensions", children: extensions), beforeMenu: .window) }
    }

    private func menuItem(_ command: AppCommand) -> UIMenuElement {
        guard let item = command.item else { return UIMenu() }
        guard !item.input.isEmpty else { return UICommand(title: item.title, action: #selector(runCommand), propertyList: command.rawValue) }
        let key = UIKeyCommand(title: item.title, action: #selector(runCommand), input: item.input, modifierFlags: item.modifiers, propertyList: command.rawValue)
        // Tab and the arrows would otherwise move the focus, or the page.
        key.wantsPriorityOverSystemBehavior = true
        return key
    }

    /// Nothing is covering the browser that a command would act behind.
    private var commandedBrowser: Browser? {
        guard let browser = Browser.main, !browser.showsWelcome, PromptPresenter.current == nil,
              !browser.showsSettings, !browser.showsArchive, browser.editedSpace == nil, browser.siteInfoTab == nil else { return nil }
        return browser
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        switch action {
        case #selector(runCommand):
            guard let browser = commandedBrowser, let command = AppCommand(sender) else { return false }
            return command.isEnabled(in: browser)
        case #selector(selectNumberedTab):
            guard let browser = commandedBrowser, let number = (sender as? UICommand)?.propertyList as? Int else { return false }
            return number == 9 ? !browser.orderedTabs.isEmpty : browser.orderedTabs.count >= number
        case #selector(runExtensionCommand): return commandedBrowser != nil
        case #selector(selectNumberedSpace):
            guard let browser = commandedBrowser, let number = (sender as? UICommand)?.propertyList as? Int else { return false }
            return browser.spaces.count >= number
        default: return super.canPerformAction(action, withSender: sender)
        }
    }

    override func validate(_ command: UICommand) {
        super.validate(command)
        if let browser = commandedBrowser, let kind = AppCommand(command) { command.title = kind.title(in: browser) }
    }

    @objc func runCommand(_ sender: Any?) {
        guard let browser = commandedBrowser, let command = AppCommand(sender), command.isEnabled(in: browser) else { return }
        command.run(in: browser)
    }

    @objc func runExtensionCommand(_ sender: UICommand) {
        guard commandedBrowser != nil, let names = sender.propertyList as? [String], names.count == 2 else { return }
        ExtensionManager.shared.performCommand(names[1], of: names[0])
    }

    @objc func selectNumberedTab(_ sender: UICommand) {
        guard let browser = commandedBrowser, let number = sender.propertyList as? Int else { return }
        let tabs = browser.orderedTabs
        if let tab = number == 9 ? tabs.last : tabs.dropFirst(number - 1).first { browser.showPage(tab) }
    }

    @objc func selectNumberedSpace(_ sender: UICommand) {
        guard let browser = commandedBrowser, let number = sender.propertyList as? Int else { return }
        if let space = browser.spaces.dropFirst(number - 1).first { browser.switchSpace(to: space.id) }
    }
}

private extension AppCommand {
    init?(_ sender: Any?) {
        guard let name = (sender as? UICommand)?.propertyList as? String else { return nil }
        self.init(rawValue: name)
    }
}
