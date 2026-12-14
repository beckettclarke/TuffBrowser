import AppKit

// AppleScript (`Resources/Tuff.sdef`): each browser window's tabs, the one showing, and a few
// commands, shaped like Chrome's and Arc's dictionaries so tools written for them work as is:
//
//     tell application "Tuff"
//         get {URL, title} of active tab of front window
//         make new tab at end of tabs of front window with properties {URL:"https://example.com"}
//         set URL of tab 2 of front window to "https://apple.com"
//     end tell
//
// Windows come from the Standard Suite (NSWindow); the extension below gives them tabs.

/// A tab as AppleScript sees it. Made fresh for each request and found again by its id.
@objc(ScriptTab)
final class ScriptTab: NSObject {
    private(set) weak var tab: Tab?
    private weak var window: NSWindow?
    /// Set by `make new tab with properties {URL: …}` before the tab exists.
    private var pendingURL: URL?

    /// For `make new tab`: the tab itself is made when it is put in a window.
    override init() { super.init() }

    init(_ tab: Tab, window: NSWindow) {
        self.tab = tab
        self.window = window
        super.init()
    }

    @objc var uniqueID: String { tab?.id.uuidString ?? "" }
    @objc var title: String { tab?.displayTitle ?? "" }
    @objc var loading: Bool { tab?.isLoading ?? false }

    @objc var scriptURL: String {
        get { tab?.url?.absoluteString ?? pendingURL?.absoluteString ?? "" }
        set {
            // An address as typed in the address bar: "example.com" works, and so does a search.
            let url = BrowserState.resolve(newValue, engine: AppSettings.shared.general.searchEngine)
            if let tab { tab.load(url) } else { pendingURL = url }
        }
    }

    /// Puts a tab made by `make new tab` into a window's current space.
    func attach(to state: BrowserState, window: NSWindow) {
        guard tab == nil else { return }
        self.window = window
        tab = state.newTab(url: pendingURL, select: true)
    }

    override var objectSpecifier: NSScriptObjectSpecifier? {
        guard let tab, let window, let container = window.objectSpecifier,
              let description = NSScriptClassDescription(for: NSWindow.self) else { return nil }
        return NSUniqueIDSpecifier(
            containerClassDescription: description, containerSpecifier: container,
            key: "scriptTabs", uniqueID: tab.id.uuidString
        )
    }

    // MARK: Commands

    @objc func handleCloseScriptCommand(_ command: NSScriptCommand) -> Any? {
        if let tab { tab.browser?.close(tab) }
        return nil
    }

    @objc func handleReloadCommand(_ command: NSScriptCommand) -> Any? {
        tab?.reload()
        return nil
    }

    @objc func handleGoBackCommand(_ command: NSScriptCommand) -> Any? {
        tab?.goBack()
        return nil
    }

    @objc func handleGoForwardCommand(_ command: NSScriptCommand) -> Any? {
        tab?.goForward()
        return nil
    }

    @objc func handleSelectCommand(_ command: NSScriptCommand) -> Any? {
        guard let tab, let state = tab.browser else { return nil }
        state.select(tab)
        state.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        return nil
    }
}

extension NSWindow {
    /// The browser window's state; nil for other windows (Settings, the Task Manager).
    private var scriptState: BrowserState? {
        BrowserState.all.first { $0.window === self }
    }

    @objc var scriptTabs: [ScriptTab] {
        guard let state = scriptState else { return [] }
        return state.allTabs.map { ScriptTab($0, window: self) }
    }

    @objc(valueInScriptTabsWithUniqueID:)
    func valueInScriptTabs(withUniqueID id: String) -> ScriptTab? {
        guard let state = scriptState, let tab = state.allTabs.first(where: { $0.id.uuidString == id }) else { return nil }
        return ScriptTab(tab, window: self)
    }

    // `make new tab`. Cocoa scripting looks for these names; the new tab always goes where a
    // new tab would, in the window's current space.
    @objc(insertInScriptTabs:atIndex:)
    func insertInScriptTabs(_ tab: ScriptTab, at index: Int) {
        insertInScriptTabs(tab)
    }

    @objc(removeFromScriptTabsAtIndex:)
    func removeFromScriptTabs(at index: Int) {
        guard let state = scriptState else { return }
        let tabs = state.allTabs
        if tabs.indices.contains(index) { state.close(tabs[index]) }
    }

    @objc(insertInScriptTabs:)
    func insertInScriptTabs(_ tab: ScriptTab) {
        guard let state = scriptState else {
            NSScriptCommand.current()?.scriptErrorNumber = errAEEventNotHandled
            NSScriptCommand.current()?.scriptErrorString = "This window has no tabs."
            return
        }
        tab.attach(to: state, window: self)
    }

    @objc var scriptActiveTab: ScriptTab? {
        get { scriptState?.selectedTab.map { ScriptTab($0, window: self) } }
        set {
            guard let state = scriptState, let tab = newValue?.tab, state.allTabs.contains(where: { $0 === tab }) else { return }
            state.select(tab)
        }
    }

    @objc var scriptActiveTabIndex: Int {
        get {
            guard let state = scriptState, let selected = state.selectedTab else { return 0 }
            return (state.allTabs.firstIndex { $0 === selected } ?? -1) + 1
        }
        set {
            guard let state = scriptState else { return }
            let tabs = state.allTabs
            guard tabs.indices.contains(newValue - 1) else { return }
            state.select(tabs[newValue - 1])
        }
    }

    @objc var scriptMode: String {
        scriptState.map { $0.isPrivate ? "incognito" : "normal" } ?? ""
    }
}
