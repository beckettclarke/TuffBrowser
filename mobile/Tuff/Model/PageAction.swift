import UIKit

/// What the user can put on the bar, have a held button do, or have as a tile in the page menu (Settings).
enum PageAction: String, Codable, CaseIterable, Identifiable {
    case back, forward, reload, share, copyLink, find, reader, translate, pin, bookmark, duplicate, print, closeTab, reopenTab
    case newIncognitoTab, voiceSearch, bookmarks, history, downloads, passwords
    var id: String { rawValue }

    /// Of the bar's buttons.
    static let forBar = allCases.filter { $0 != .print }
    /// Those about the page. (Back, forward, reload and the link are in the menu's own row already.)
    static let forMenu: [PageAction] = [.find, .reader, .translate, .pin, .share, .bookmark, .duplicate, .print, .closeTab]
    static let standardTiles: [PageAction] = [.find, .reader, .translate, .pin, .share]
    static let mostTiles = 5

    /// The same thing from a keyboard.
    private var command: AppCommand? { AppCommand(rawValue: rawValue) }

    var title: String {
        switch self {
        case .back: "Back"
        case .forward: "Forward"
        case .reload: "Reload"
        case .share: "Share"
        case .copyLink: "Copy Link"
        case .find: "Find"
        case .reader: "Reader"
        case .translate: "Translate"
        case .pin: "Pin"
        case .bookmark: "Bookmark"
        case .duplicate: "Duplicate"
        case .print: "Print"
        case .closeTab: "Close Tab"
        case .reopenTab: "Reopen Closed Tab"
        case .newIncognitoTab: "New Incognito Tab"
        case .voiceSearch: "Voice Search"
        case .bookmarks: "Bookmarks"
        case .history: "History"
        case .downloads: "Downloads"
        case .passwords: "Passwords"
        }
    }

    var symbol: String {
        switch self {
        case .back: "chevron.left"
        case .forward: "chevron.right"
        case .reload: "arrow.clockwise"
        case .share: "square.and.arrow.up"
        case .copyLink: "link"
        case .find: "doc.text.magnifyingglass"
        case .reader: "doc.plaintext"
        case .translate: "translate"
        case .pin: "pin"
        case .bookmark: "bookmark"
        case .duplicate: "plus.square.on.square"
        case .print: "printer"
        case .closeTab: "xmark"
        case .reopenTab: "arrow.uturn.backward"
        case .newIncognitoTab: "sunglasses"
        case .voiceSearch: "mic"
        case .bookmarks: "book"
        case .history: "clock"
        case .downloads: "arrow.down.circle"
        case .passwords: "key"
        }
    }

    /// Its symbol for the showing page: filled in for what's done already.
    @MainActor
    func symbol(in browser: Browser) -> String {
        let tab = browser.selectedTab
        switch self {
        case .reload where tab?.isLoading == true: return "xmark"
        case .pin where tab.map(browser.isPinned) == true: return "pin.fill"
        case .bookmark where tab.flatMap(browser.bookmark(of:)) != nil: return "bookmark.fill"
        default: return symbol
        }
    }

    @MainActor
    func isOn(in browser: Browser) -> Bool {
        switch self {
        case .reader: browser.selectedTab?.reader != nil
        case .translate: browser.selectedTab?.translation != nil
        default: false
        }
    }

    @MainActor
    func isEnabled(in browser: Browser) -> Bool {
        switch self {
        case .voiceSearch, .passwords: true
        default: command?.isEnabled(in: browser) ?? false
        }
    }

    @MainActor
    func run(in browser: Browser) {
        switch self {
        case .reload: browser.selectedTab?.reloadOrStop()
        case .voiceSearch:
            browser.voiceAsked = true
            browser.openSearch()
        case .passwords: browser.openSettings(to: .passwords)
        default: command?.run(in: browser)
        }
    }
}
