import AppKit
import Combine
import Flint
import SwiftUI
import WebKit

extension Updater {
    /// Tuff's updater: it installs releases of this repo, stable or nightly
    /// (tagged like `v0.2.0-nightly.20261118`).
    static let app = Updater(source: GitHubSource("beckettclarke/TuffBrowser", assetPattern: "Tuff-*.zip"), channels: [.nightly])
}

final class AppDelegate: NSObject {
    private(set) static weak var shared: AppDelegate?

    /// The main window's state: the session that is saved and restored.
    let mainState = BrowserState.shared
    /// The state menu commands act on: the browser window in front, Incognito or not.
    var state: BrowserState { BrowserState.active }
    private var windowController: BrowserWindowController?
    /// Additional normal and Incognito windows.
    private var additionalControllers: [BrowserWindowController] = []
    private var settingsWindow: SettingsWindowController?
    private var taskManagerWindow: TaskManagerWindowController?

    /// All open browser states (the main window and all additional windows).
    var allBrowserStates: [BrowserState] {
        [mainState] + additionalControllers.map(\.state)
    }
    /// The quit card on screen, if any.
    private var quitPromptID: UUID?
    /// Set once the user has said yes, so the follow-up `terminate` goes straight through.
    private var quitConfirmed = false
    /// Save / Don't Save is being asked for PDFs with changes before quitting.
    private var askingAboutPDFs = false
    /// Running downloads have been stopped for quitting (`pauseDownloadsThenQuit`).
    private var downloadsPausedForQuit = false
    private var sessionCookiesCleared = false
    /// Debug scripts run with a test profile, which normally skips the quit card.
    static var confirmQuitInTests = false
    /// A web app (`WebAppMode`): the page it was asked to open before its first page was up.
    private var webAppPendingURL: URL?
    /// A web app's first page is up (its sign-in cookies are in).
    private var webAppStarted = false
    /// Set when another copy was already running; this one hands over and quits.
    private var runningCopy: NSRunningApplication?
    private lazy var startup = StartupRecovery(directory: Paths.testDataDirectory ?? Paths.caches)
    private var restoreFailure: Error?
    private var restoringCookies: [BackupCookieSet]?
    /// A backup restored this launch brought open tabs back: they come back even with "Reopen tabs" off.
    private var restoredOpenTabs = false
    /// Tells extensions (`runtime.onBrowserUpdateAvailable`) when an update of Tuff is ready to install.
    private var updateWatch: AnyCancellable?

    override init() {
        super.init()
        AppDelegate.shared = self
    }

    // MARK: Windows

    func showMainWindow() {
        guard restoringCookies == nil else { return }
        if windowController == nil {
            windowController = BrowserWindowController(state: mainState)
        }
        #if DEBUG
        LaunchClock.mark("windowBuilt")
        #endif
        windowController?.show()
        #if DEBUG
        LaunchClock.mark("windowOrdered")
        #endif
        if !TestCopy.isHidden { NSApp.activate(ignoringOtherApps: true) }
    }

    /// Opens a new Incognito window, with the command bar up to type where to go.
    @discardableResult
    func openIncognitoWindow(url: URL? = nil) -> BrowserState {
        let state = BrowserState.makeIncognito()
        ExtensionManager.shared.registerWindow(state)
        showAdditionalWindow(state)
        if let url { state.newTab(url: url) } else { state.openNewTab() }
        return state
    }

    @discardableResult
    func openWindow(urls: [URL] = [], focused: Bool = true, popup: Bool = false) -> BrowserState {
        let state = BrowserState.makeWindow(from: self.state)
        state.isPopup = popup
        ExtensionManager.shared.registerWindow(state)
        showAdditionalWindow(state, focused: focused)
        var previous: Tab?
        for url in urls {
            previous = state.newTab(url: url, select: previous == nil, after: previous)
        }
        if urls.isEmpty { state.openNewTab() }
        state.scheduleSave()
        return state
    }

    private func showAdditionalWindow(_ state: BrowserState, frame: CGRect? = nil, focused: Bool = true) {
        let controller = BrowserWindowController(state: state)
        if let frame, NSScreen.screens.contains(where: { $0.visibleFrame.intersects(frame) }) {
            controller.window.setFrame(controller.window.constrainFrameRect(frame, to: nil), display: false)
        }
        controller.onClose = { [weak self, weak controller] in
            self?.mainState.rememberWindow(state)
            ExtensionManager.shared.unregisterWindow(state)
            state.tearDownAll()
            self?.additionalControllers.removeAll { $0 === controller }
            if !state.isPrivate {
                self?.mainState.scheduleSave()
            } else if self?.additionalControllers.contains(where: { $0.state.isPrivate }) != true {
                SitePermissions.shared.forgetIncognito()
                DevicePermissions.shared.forgetIncognito()
                SiteSettings.shared.forgetIncognito()
                ExternalAppLinks.forgetIncognito()
                HTTPSUpgrade.forgetIncognito()
                SiteZoom.shared.forgetIncognito()
                // Incognito downloads leave the list with the last Incognito window.
                DownloadManager.shared.forgetPrivateItems()
            }
        }
        additionalControllers.append(controller)
        if focused {
            controller.show()
            if !TestCopy.isHidden { NSApp.activate(ignoringOtherApps: true) }
        } else {
            if TestCopy.isHidden { TestCopy.place(controller.window) } else { controller.window.orderBack(nil) }
            state.updateWindowTitle()
        }
    }

    /// Brings a browser window forward if none is: the main one.
    func ensureBrowserWindow() {
        if BrowserState.active === mainState { showMainWindow() }
    }

    /// The Settings window, if it is on screen (prompts raised from Settings are drawn in it).
    var visibleSettingsWindow: NSWindow? {
        settingsWindow.map(\.window).flatMap { $0.isVisible ? $0 : nil }
    }

    /// Opens Settings at `tab`, or with nil, at the page you last had open. `site` opens
    /// Websites on one site's settings; `mod` opens Mods on one mod; `anchor` scrolls to one
    /// setting (see `SettingsTarget`).
    func showSettings(tab: SettingsTab? = nil, anchor: String? = nil, site: String? = nil, profileID: UUID? = nil, mod: ModSection? = nil) {
        if settingsWindow == nil { settingsWindow = SettingsWindowController(state: mainState) }
        let active = BrowserState.active
        let source = active.isPrivate ? mainState : active
        let resolvedProfile = profileID ?? source.bookmarksProfileID ?? source.currentProfile.id
        settingsWindow?.show(tab, anchor: anchor, site: site, profileID: resolvedProfile, sourceWindow: source, mod: mod)
        NSApp.activate(ignoringOtherApps: true)
    }

    func showTaskManager() {
        if taskManagerWindow == nil { taskManagerWindow = TaskManagerWindowController(state: mainState) }
        taskManagerWindow?.show()
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: Menu actions

    @objc func showAbout(_ sender: Any?) { showSettings(tab: .about) }
    @objc func showSettingsWindow(_ sender: Any?) { showSettings() }
    @objc func showExtensions(_ sender: Any?) { showSettings(tab: .extensions) }
    @objc func showBrowserWindow(_ sender: Any?) { showMainWindow() }
    @objc func showTaskManager(_ sender: Any?) { showTaskManager() }

    @objc func showWelcome(_ sender: Any?) {
        showMainWindow()
        Onboarding.shared.show()
    }

    @objc func showWhatsNew(_ sender: Any?) {
        showMainWindow()
        WhatsNew.shared.show()
    }

    @objc func newTab(_ sender: Any?) {
        ensureBrowserWindow()
        state.openNewTab()
    }

    @objc func newWindow(_ sender: Any?) { openWindow() }
    @objc func newIncognitoWindow(_ sender: Any?) { openIncognitoWindow() }

    @objc func openLocation(_ sender: Any?) {
        ensureBrowserWindow()
        state.openCommandBar(.editCurrent)
    }

    @objc func newSpace(_ sender: Any?) {
        ensureBrowserWindow()
        state.addSpace()
    }

    @objc func newFolder(_ sender: Any?) {
        ensureBrowserWindow()
        state.addFolder()
    }

    @objc func closeTab(_ sender: Any?) {
        let state = self.state
        // ⌘W closes whichever auxiliary window is in front (Settings, inspector), else the tab.
        if let key = NSApp.keyWindow, key !== state.window {
            key.performClose(sender)
        } else if state.window?.isVisible != true {
            return
        } else if state.commandBar != nil {
            state.closeCommandBar()
        } else {
            state.closeSelectedTab()
        }
    }

    var closedWindowChoices: [(id: UUID, title: String)] {
        guard !state.isPrivate, !WebAppMode.isActive else { return [] }
        var choices = mainState.recentlyClosedWindows
        if let window = windowController?.window, !window.isVisible, !window.isMiniaturized {
            choices.append((mainState.sessionWindowID, "Main Window"))
        }
        return choices
    }

    @objc func reopenClosedWindow(_ sender: NSMenuItem) {
        guard !state.isPrivate, let id = sender.representedObject as? UUID ?? closedWindowChoices.first?.id else { return }
        if id == mainState.sessionWindowID { showMainWindow() }
        else if let (state, frame) = mainState.reopenWindow(id) { showAdditionalWindow(state, frame: frame) }
    }

    @objc func reopenClosedTab(_ sender: Any?) {
        ensureBrowserWindow()
        state.reopenClosedTab()
    }
    @objc func toggleSidebar(_ sender: Any?) { state.toggleSidebar() }
    @objc func toggleSidePanel(_ sender: Any?) { SidePanelManager.shared.toggleLast() }

    // MARK: Split view

    /// ⌘\: opens a page beside this one, or goes back to one page.
    @objc func toggleSplit(_ sender: Any?) { state.toggleSplit() }
    @objc func addSplitPane(_ sender: Any?) { state.addSplitPane() }
    /// ⌥⌘\: gives the keyboard to the next pane.
    @objc func focusOtherSplitSide(_ sender: Any?) { state.focusOtherSplitSide() }
    @objc func swapSplitSides(_ sender: Any?) { state.swapSplitSides() }
    @objc func reload(_ sender: Any?) { state.selectedTab?.reload() }
    @objc func reloadFromOrigin(_ sender: Any?) { state.selectedTab?.reload(fromOrigin: true) }
    @objc func stopLoading(_ sender: Any?) { state.selectedTab?.stop() }
    @objc func goBack(_ sender: Any?) { state.selectedTab?.goBack() }
    @objc func goForward(_ sender: Any?) { state.selectedTab?.goForward() }

    @objc func showHistory(_ sender: Any?) {
        ensureBrowserWindow()
        state.showHistory()
    }

    @objc func showImport(_ sender: Any?) { showSettings(tab: .importData) }
    @objc func copyLink(_ sender: Any?) { state.copyCurrentURL() }
    @objc func copyCleanLink(_ sender: Any?) { state.copyCurrentCleanURL() }
    @objc func copyMarkdownLink(_ sender: Any?) { state.copyCurrentMarkdownLink() }
    @objc func sharePage(_ sender: Any?) { state.shareCurrentPage() }
    @objc func takeScreenshot(_ sender: Any?) { Screenshotter.start(.area, in: state) }
    @objc func toggleReader(_ sender: Any?) { state.selectedTab?.toggleReader() }
    @objc func toggleTranslation(_ sender: Any?) { MainActor.assumeIsolated { state.selectedTab?.toggleTranslation() } }
    @objc func nextTab(_ sender: Any?) { state.selectAdjacentTab(offset: 1) }
    @objc func previousTab(_ sender: Any?) { state.selectAdjacentTab(offset: -1) }
    @objc func nextSpace(_ sender: Any?) { state.switchSpace(by: 1) }
    @objc func previousSpace(_ sender: Any?) { state.switchSpace(by: -1) }
    @objc func showInspector(_ sender: Any?) { state.selectedTab?.showInspector() }

    @objc func findInPage(_ sender: Any?) {
        guard state.selectedTab != nil else { return }
        if state.findVisible {
            // Already open: back into the field, with what was typed selected. (Hiding and
            // re-showing the bar to rebuild the field didn't always work: SwiftUI could merge
            // the two changes, leaving nothing rebuilt and the keyboard in the page.)
            state.focusFindField()
        } else {
            state.findVisible = true
        }
    }

    @objc func zoomIn(_ sender: Any?) {
        guard let tab = state.selectedTab else { return }
        if tab.reader != nil { ReaderSettings.shared.grow(); return }
        if let pdf = tab.pdf {
            if let image = pdf.image { if pdf.isReady { image.zoomIn() } } else if pdf.isPDFReady { pdf.zoomIn() }
            return
        }
        tab.setZoom(Tab.zoomStep(from: tab.pageZoom, up: true))
    }

    @objc func zoomOut(_ sender: Any?) {
        guard let tab = state.selectedTab else { return }
        if tab.reader != nil { ReaderSettings.shared.shrink(); return }
        if let pdf = tab.pdf {
            if let image = pdf.image { if pdf.isReady { image.zoomOut() } } else if pdf.isPDFReady { pdf.zoomOut() }
            return
        }
        tab.setZoom(Tab.zoomStep(from: tab.pageZoom, up: false))
    }

    @objc func zoomReset(_ sender: Any?) {
        if state.selectedTab?.reader != nil { ReaderSettings.shared.resetSize(); return }
        if let pdf = state.selectedTab?.pdf {
            if let image = pdf.image { if pdf.isReady { image.setZoom(.fit) } } else if pdf.isPDFReady { pdf.setZoom(.auto) }
            return
        }
        state.selectedTab?.setZoom(CGFloat(AppSettings.shared.advanced.defaultZoom))
    }

    @objc func toggleTextOnlyZoom(_ sender: Any?) {
        AppSettings.shared.advanced.textOnlyZoom.toggle()
        SiteZoom.shared.refreshOpenTabs()
    }

    @objc func togglePin(_ sender: Any?) {
        guard let tab = state.selectedTab, let section = state.section(of: tab) else { return }
        if AppSettings.shared.tabs.unifiedTabArea {
            state.move(tab, to: section == .favorites ? .tabs : .favorites, in: state.currentSpace)
            return
        }
        state.move(tab, to: section == .tabs ? .pinned : .tabs, in: state.currentSpace)
    }

    @objc func duplicateTab(_ sender: Any?) {
        if let tab = state.selectedTab { state.duplicate(tab) }
    }

    @objc func closeDuplicateTabs(_ sender: Any?) { state.closeDuplicateTabs() }

    @objc func toggleMute(_ sender: Any?) {
        if let tab = state.selectedTab { tab.setMuted(!tab.isMuted) }
    }

    @objc func togglePictureInPicture(_ sender: Any?) { state.togglePictureInPicture() }

    @objc func selectTabByNumber(_ sender: NSMenuItem) { state.selectTab(atOrdinal: sender.tag) }
    @objc func selectSpaceByNumber(_ sender: NSMenuItem) { state.switchSpace(to: sender.tag - 1) }

    @objc func printPage(_ sender: Any?) {
        if let pdf = state.selectedTab?.pdf {
            if pdf.isPDFReady { pdf.print() } else if pdf.isReady, let image = pdf.image { image.print() }
            return
        }
        // In reader mode, the article prints rather than the page.
        guard let webView = state.selectedTab?.reader?.view ?? state.selectedTab?.webView, let window = state.window else { return }
        let operation = webView.printOperation(with: NSPrintInfo.shared)
        operation.view?.frame = webView.bounds
        operation.runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
    }
}

// MARK: - Menu validation

extension AppDelegate: NSMenuItemValidation {
    /// Greys out commands that would do nothing right now (Back with no history, Print with no
    /// page…), and names the toggles for what they will do. A disabled item's shortcut also goes
    /// on to the page instead of being swallowed.
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        let state = self.state
        let windowVisible = state.window?.isVisible == true
        let tab = windowVisible ? state.selectedTab : nil
        // An office document in the viewer: no page to print, zoom or search.
        let document = tab?.pdf.map { !$0.format.isPDF } ?? false
        // A picture zooms; an office document doesn't.
        let fixedSize = tab?.pdf.map { !$0.format.isPDF && !$0.format.isImage } ?? false
        switch menuItem.action {
        case #selector(closeTab(_:)):
            if let key = NSApp.keyWindow, key !== state.window { return true }
            return windowVisible
        case #selector(goBack(_:)):
            return tab.map { $0.canGoBack || $0.pdfAwaitingCommit } ?? false
        case #selector(goForward(_:)):
            return tab?.canGoForward ?? false
        case #selector(reload(_:)), #selector(reloadFromOrigin(_:)):
            return tab?.url != nil
        case #selector(stopLoading(_:)):
            return tab.map { $0.isLoading || $0.pdf?.phase == .downloading } ?? false
        case #selector(printPage(_:)):
            if let pdf = tab?.pdf { return pdf.isPDFReady || (pdf.isReady && pdf.image?.canPrint == true) }
            return tab?.webView != nil
        case #selector(findInPage(_:)):
            return tab != nil && !document
        case #selector(zoomIn(_:)), #selector(zoomOut(_:)), #selector(zoomReset(_:)):
            return tab != nil && !fixedSize
        case #selector(toggleTextOnlyZoom(_:)):
            menuItem.state = AppSettings.shared.advanced.textOnlyZoom ? .on : .off
            return true
        case #selector(copyLink(_:)), #selector(copyCleanLink(_:)), #selector(copyMarkdownLink(_:)), #selector(duplicateTab(_:)):
            return tab?.url != nil
        case #selector(closeDuplicateTabs(_:)):
            return windowVisible && !state.duplicateTabsToClose().isEmpty
        case #selector(sharePage(_:)):
            return windowVisible && tab?.url != nil
        case #selector(takeScreenshot(_:)):
            return tab?.webView != nil && !(tab?.pdf?.isReady ?? false)
        case #selector(toggleReader(_:)):
            menuItem.title = tab?.reader != nil ? "Exit Reader Mode" : "Enter Reader Mode"
            return tab?.reader != nil || tab?.canUseReader == true
        case #selector(toggleTranslation(_:)):
            menuItem.title = tab?.translation != nil
                ? "Show Original"
                : "Translate to \(PageTranslation.name(of: PageTranslation.preferredTarget))"
            return tab?.translation != nil || (tab?.isAwake == true && tab?.pdf == nil && tab?.url != nil)
        case #selector(reopenClosedWindow(_:)):
            return !closedWindowChoices.isEmpty
        case #selector(reopenClosedTab(_:)):
            return state.hasClosedTabs
        case #selector(togglePin(_:)):
            guard let tab, let section = state.section(of: tab) else {
                menuItem.title = AppSettings.shared.tabs.unifiedTabArea ? "Add to Favourites" : "Pin Tab"
                return false
            }
            if AppSettings.shared.tabs.unifiedTabArea {
                menuItem.title = section == .favorites ? "Remove from Favourites" : "Add to Favourites"
                return true
            }
            menuItem.title = switch section {
            case .tabs: "Pin Tab"
            case .pinned: "Unpin Tab"
            case .favorites: "Remove from Favourites"
            }
            return true
        case #selector(toggleSplit(_:)):
            guard windowVisible else { return false }
            let showing = state.visibleSplit != nil
            menuItem.title = showing ? "Close Split View" : "New Split View…"
            return showing || tab != nil
        case #selector(addSplitPane(_:)):
            return windowVisible && state.visibleSplit?.canAddPane == true
        case #selector(focusOtherSplitSide(_:)), #selector(swapSplitSides(_:)):
            return windowVisible && state.visibleSplit != nil
        case #selector(toggleMute(_:)):
            menuItem.title = tab?.isMuted == true ? "Unmute Tab" : "Mute Tab"
            return tab != nil
        case #selector(showInspector(_:)):
            return tab?.webView != nil && AppSettings.shared.advanced.webInspector
        case #selector(togglePictureInPicture(_:)):
            return windowVisible && (tab?.isAwake == true || state.allTabs.contains { $0.isInPictureInPicture })
        case #selector(toggleSidebar(_:)):
            return windowVisible && state.tabLayout == .vertical
        case #selector(toggleSidePanel(_:)):
            return windowVisible
        case #selector(nextTab(_:)), #selector(previousTab(_:)):
            return windowVisible && state.orderedTabs(in: state.currentSpace).count > 1
        case #selector(selectTabByNumber(_:)):
            guard windowVisible else { return false }
            let count = state.orderedTabs(in: state.currentSpace).count
            return menuItem.tag >= 9 ? count > 0 : count >= menuItem.tag
        case #selector(nextSpace(_:)):
            return windowVisible && state.currentSpaceIndex + 1 < state.spaces.count
        case #selector(previousSpace(_:)):
            return windowVisible && state.currentSpaceIndex > 0
        case #selector(selectSpaceByNumber(_:)):
            return windowVisible && state.spaces.count >= menuItem.tag
        default:
            return validateMoreMenuItems(menuItem)
        }
    }
}

extension AppDelegate: NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        #if DEBUG
        LaunchClock.mark("willFinish")
        #endif
        if let other = Self.otherRunningCopy() {
            // Two copies on one profile run two sets of extensions over the same storage, and
            // they overwrite each other's state (1Password goes unresponsive after signing in).
            runningCopy = other
            other.activate()
            return
        }
        if let app = WebAppMode.current {
            NSApp.mainMenu = MainMenu.build(target: self)
            ExtensionManager.shared.start()
            mainState.startWebApp(app)
            SessionCookies.restore(into: mainState.profiles)
            return
        }
        startup.begin()
        if startup.shouldRecover, FileManager.default.fileExists(atPath: Paths.appSupport.appendingPathComponent("PendingRestore").path) {
            restoreFailure = BackupError.failed("Tuff stopped repeatedly while restoring a backup.")
            return
        }
        // A restore from a backup waits for this moment, before anything has read the files it replaces.
        do {
            restoredOpenTabs = try BackupRestore.applyPendingFiles().contains(.tabs)
            try BackupRestore.applyPendingProfiles()
            restoringCookies = try BackupRestore.pendingCookies()
            try BackupRestore.applyPendingSettings()
        } catch {
            restoreFailure = error
            return
        }
        #if DEBUG
        LaunchClock.mark("backupChecked")
        #endif
        if restoringCookies != nil {
            mainState.prepareRestore(recovery: startup, keepOpenTabs: restoredOpenTabs)
            return
        }
        startBrowser()
    }

    @MainActor private func startBrowser() {
        NSApp.mainMenu = MainMenu.build(target: self)
        #if DEBUG
        LaunchClock.mark("menu")
        #endif
        if restoringCookies == nil { mainState.prepareRestore(recovery: startup, keepOpenTabs: restoredOpenTabs) }
        ExtensionManager.shared.start(recovery: mainState.recoveryReason != nil)
        #if DEBUG
        LaunchClock.mark("extensions")
        #endif
        restoringCookies = nil
        mainState.finishRestore()
        #if DEBUG
        LaunchClock.mark("restored")
        #endif
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if runningCopy != nil {
            // Quit without saving anything: this copy never loaded the profile.
            exit(0)
        }
        if let sets = restoringCookies, restoreFailure == nil {
            Task { @MainActor in
                do {
                    try await BackupRestore.applyPendingCookies(sets)
                    startBrowser()
                } catch {
                    restoreFailure = error
                }
                finishLaunch()
            }
            return
        }
        finishLaunch()
    }

    @MainActor private func finishLaunch() {
        if let restoreFailure {
            // Host the card alone. Building a browser window would open the partial profile.
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 540),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.center()
            mainState.window = window
            Task { @MainActor in
                var reason = restoreFailure.localizedDescription
                while true {
                    let prompt = Prompt(browser: mainState, symbol: "exclamationmark.triangle.fill",
                                        symbolColor: .systemOrange, title: "Recovery Mode — Restore Paused",
                                        message: reason + " Quit to retry next time, or cancel the restore and restart in Recovery Mode.",
                                        note: "Cancelling keeps the backup files and puts back originals where the recovery plan allows. Settings and cookies already applied stay changed.",
                                        confirmTitle: "Cancel Restore & Restart", cancelTitle: "Quit", destructive: true)
                    window.contentView = NSHostingView(rootView: PromptOverlay(prompt: prompt).environment(mainState))
                    guard await PromptPresenter.present(prompt) else { startup.finish(); exit(1) }
                    do {
                        try BackupRestore.setAside()
                        startup.recoverOnRestart()
                        window.orderOut(nil)
                        BackupRestore.relaunch()
                        return
                    } catch {
                        reason = "Tuff couldn’t set the restore aside. " + error.localizedDescription
                    }
                }
            }
            return
        }
        if WebAppMode.isActive {
            finishLaunchingWebApp()
            return
        }
        #if DEBUG
        LaunchClock.mark("didFinish")
        #endif
        // Starts reading history from disk in the background, before the first page wants it.
        _ = HistoryStore.shared
        // Puts the compiled ad-blocking lists on (or builds them) before the first page loads.
        ContentBlocker.shared.start()
        #if DEBUG
        LaunchClock.mark("blockerStarted")
        #endif
        // Puts back saved torrents; the client stays off the network if there are none.
        TorrentBridge.setUp()
        #if DEBUG
        LaunchClock.mark("beforeWindow")
        #endif
        showMainWindow()
        for (state, frame) in mainState.restoredWindows {
            showAdditionalWindow(state, frame: frame, focused: false)
        }
        mainState.restoredWindows.removeAll()
        #if DEBUG
        LaunchClock.mark("windowShown")
        // The first frame is on screen once the first Core Animation transaction has gone out.
        DispatchQueue.main.async {
            LaunchClock.mark("firstTurn")
            CATransaction.setCompletionBlock { LaunchClock.mark("firstFrame") }
        }
        #endif
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in self?.startup.finish() }
        if let reason = mainState.recoveryReason {
            Task { @MainActor in
                let prompt = Prompt(browser: mainState, symbol: "lifepreserver.fill", title: "Recovery Mode",
                                    message: reason + " Extensions and sync are paused until you restart Tuff.",
                                    note: "You can review extensions in Settings or restore a backup.",
                                    confirmTitle: "Continue", cancelTitle: "Backup & Restore")
                if !(await PromptPresenter.present(prompt)) { showSettings(tab: .backup) }
            }
        } else if !TestCopy.isActive {
            Onboarding.shared.showIfNeeded()
            WhatsNew.shared.showIfNeeded()
            Sync.start()
            AutomaticBackups.shared.start()
        }
        TestCopy.stayAwake()
        ControlServer.shared.start()
        #if DEBUG
        if TestCopy.isActive { return DebugHooks.runIfRequested() }
        #else
        if TestCopy.isActive { return }
        #endif
        // Web apps made by an older Tuff are made again from this one.
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
            WebAppInstaller.refreshAll()
            #if !DEBUG
            ControlTool.installIfWanted()
            #endif
            // Passwords saved in web apps since Tuff last ran, and from now on as they come.
            WebAppPasswords.start()
            // After a crash, say so once (and offer the report). Reads files off the main thread.
            CrashReports.checkAfterLaunch()
        }
        #if DEBUG
        LaunchClock.mark("launched")
        DebugHooks.runIfRequested()
        #else
        // Checks shortly after launch, then daily. Debug builds have their own bundle ID, which a
        // release would never match.
        Updater.app.start()
        updateWatch = Updater.app.$phase.removeDuplicates().sink { phase in
            if case .ready = phase { ExtensionEventPush.shared.emit("runtime.onBrowserUpdateAvailable", args: []) }
        }
        #endif
        Analytics.start()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard restoreFailure == nil else { return }
        if let other = runningCopy {
            // Hand links to the copy that is already running, then leave.
            guard let app = other.bundleURL else { exit(0) }
            NSWorkspace.shared.open(urls, withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration()) { _, _ in exit(0) }
            return
        }
        if WebAppMode.isActive {
            // The app's own pages open in its window (the last of them, as it has one page);
            // the rest go to Tuff.
            WebAppMode.openInBrowser(urls.filter { !WebAppMode.keeps($0) })
            if let url = urls.last(where: WebAppMode.keeps) {
                if webAppStarted { mainState.openWebAppPage(url) } else { webAppPendingURL = url }
            }
            if windowController != nil { showMainWindow() }
            return
        }
        // Magnet links and .torrent files go to the torrent client's add sheet.
        let sender = LinkRouter.currentEventSender()
        let normalWindows = BrowserState.normalWindows.isEmpty ? [mainState] : BrowserState.normalWindows
        let active = BrowserState.active
        let fallback = (!active.isPrivate && normalWindows.contains(where: { $0 === active })) ? active : mainState
        var targetWindow: BrowserState?
        for url in urls where !TorrentBridge.open(url) {
            let targetURL = AppSettings.shared.mods.stripTrackingParams ? TrackingParameters.cleaned(url) : url
            let destination = LinkRouter.shared.routeDestination(
                for: targetURL,
                sourceAppBundleID: sender.bundleID,
                sourceAppName: sender.name,
                windows: normalWindows,
                fallback: fallback
            )
            if let space = destination.space {
                destination.browser.newTab(url: targetURL, select: true, in: space)
            } else {
                destination.browser.newTab(url: targetURL)
            }
            targetWindow = destination.browser
        }
        if let targetWindow, targetWindow !== mainState, let window = targetWindow.window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        } else if windowController != nil {
            showMainWindow()
        }
    }

    /// A web app's launch: the window, the ad blocker, its sign-in cookies, then its page. No
    /// sync, torrents, onboarding or updates: those are Tuff's.
    private func finishLaunchingWebApp() {
        guard let app = WebAppMode.current else { return }
        _ = HistoryStore.shared
        ContentBlocker.shared.start()
        showMainWindow()
        Task { @MainActor in
            await WebAppMode.importSeedCookies()
            webAppStarted = true
            let url = webAppPendingURL ?? app.start
            webAppPendingURL = nil
            if let url { mainState.openWebAppPage(url) }
        }
        #if DEBUG
        DebugHooks.runIfRequested()
        #endif
    }

    /// Right-clicking the Dock icon (`DockMenu`).
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        DockMenu.shared.make()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard restoreFailure == nil else { return false }
        if !flag { showMainWindow() }
        return true
    }

    /// A web app is its window: closing it quits.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { WebAppMode.isActive }

    /// Quits with no card: the user has already agreed (restoring a backup restarts Tuff).
    func quitWithoutAsking() {
        quitConfirmed = true
        NSApp.terminate(nil)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard restoreFailure == nil else { return .terminateNow }
        guard restoringCookies == nil else { return .terminateCancel }
        if quitConfirmed { return pauseDownloadsThenQuit() }
        // PDFs with marks or a form filled in: Save, Don't Save or Cancel for each first (on its
        // tab), then the quit goes on as usual.
        if BrowserState.all.contains(where: { $0.allTabs.contains { $0.pdf?.hasUnsavedChanges == true } }) {
            guard !askingAboutPDFs else { return .terminateCancel }
            askingAboutPDFs = true
            Task { @MainActor in
                var carryOn = true
                for browser in BrowserState.all where carryOn {
                    carryOn = await browser.keepPDFChanges(in: browser.allTabs, before: "quit")
                }
                self.askingAboutPDFs = false
                if carryOn { NSApp.terminate(nil) }
            }
            return .terminateCancel
        }
        let testing = Paths.testDataDirectory != nil && !Self.confirmQuitInTests
        let downloading = runningCopy == nil ? DownloadManager.shared.activeCount : 0
        // Downloads in progress are worth a card even with "confirm before quitting" off.
        // A web app asks only when downloads would stop.
        let confirm = AppSettings.shared.behavior.confirmQuit && !WebAppMode.isActive
        if TestCopy.isActive { return pauseDownloadsThenQuit() }
        guard runningCopy == nil, !testing, confirm || downloading > 0, !Self.isSystemQuit,
              !Self.updateInstalled
        else { return pauseDownloadsThenQuit() }

        // ⌘Q again while the card is up confirms it.
        if let id = quitPromptID {
            if PromptPresenter.currentID == id { PromptPresenter.resolve(true) }
            return .terminateCancel
        }

        let tabCount = BrowserState.all.flatMap(\.allTabs).filter { $0.url != nil }.count
        let tabsMessage = AppSettings.shared.general.restoreSession
            ? "Your tabs will be back next time you open Tuff."
            : "Your open tabs won’t be restored next time. Spaces, pinned tabs and favourites stay."
        let prompt = Prompt(
            icon: NSApp.applicationIconImage,
            title: "Quit \(WebAppMode.current?.name ?? "Tuff")?",
            subtitle: downloading > 0
                ? (downloading == 1 ? "1 download in progress" : "\(downloading) downloads in progress")
                : (tabCount == 1 ? "1 tab open" : "\(tabCount) tabs open"),
            message: downloading > 0
                ? "Downloads stop when \(WebAppMode.current?.name ?? "Tuff") quits. Next time, Resume in the downloads list carries on where each left off, if the site allows it."
                : tabsMessage,
            confirmTitle: "Quit",
            // "Don't ask again" is about the everyday quit card; downloads always ask.
            checkbox: downloading > 0 ? nil : "Don’t ask again",
            confirmKey: (KeyboardShortcut("q", modifiers: .command), "⌘Q")
        )
        quitPromptID = prompt.id
        ExtensionManager.shared.beginSuspendAll()
        Task { @MainActor in
            let result = await PromptPresenter.ask(prompt)
            quitPromptID = nil
            if result.checked { AppSettings.shared.behavior.confirmQuit = false }
            guard result.confirmed else {
                ExtensionManager.shared.cancelSuspendAll()
                return
            }
            quitConfirmed = true
            NSApp.terminate(nil)
        }
        // The card answers later; quitting again goes through `quitConfirmed`.
        return .terminateCancel
    }

    /// Quits now, or once running downloads have stopped and handed back what they need to
    /// carry on later (`pauseAllForQuit`): this quit is called off, and a new one made then.
    /// (`.terminateLater` can't be used: when the quit comes from a block on the main queue,
    /// as the quit card's does, the stop callbacks queue up behind it and the app hangs.)
    /// Logout and shutdown aren't held up; their downloads just stop.
    private func pauseDownloadsThenQuit() -> NSApplication.TerminateReply {
        guard runningCopy == nil, !downloadsPausedForQuit, !Self.isSystemQuit,
              DownloadManager.shared.activeCount > 0 else { return clearSessionCookiesThenQuit() }
        DownloadManager.shared.pauseAllForQuit { [weak self] in
            self?.downloadsPausedForQuit = true
            self?.quitConfirmed = true
            NSApp.terminate(nil)
        }
        return .terminateCancel
    }

    /// Quits once the cookies of sites set to "until quit" are deleted and the session cookies
    /// to keep are saved (`SessionCookies`), the same way as `pauseDownloadsThenQuit`, or after a
    /// few seconds whatever happens. Logout and shutdown don't wait: `applicationWillTerminate`
    /// starts the deletes, and the session cookies saved within the last minute are kept.
    private func clearSessionCookiesThenQuit() -> NSApplication.TerminateReply {
        guard runningCopy == nil, !sessionCookiesCleared, !Self.isSystemQuit else { return .terminateNow }
        sessionCookiesCleared = true
        var called = false
        let finish = { [weak self] in
            guard !called else { return }
            called = true
            self?.quitConfirmed = true
            NSApp.terminate(nil)
        }
        let group = DispatchGroup()
        group.enter()
        SiteSettings.shared.clearSessionOnlyCookies { group.leave() }
        group.enter()
        SessionCookies.save { group.leave() }
        group.notify(queue: .main, execute: finish)
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: finish)
        return .terminateCancel
    }

    /// Logout, restart and shutdown carry a quit reason; those shouldn't stop to ask.
    private static var isSystemQuit: Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              event.eventClass == kCoreEventClass, event.eventID == kAEQuitApplication else { return false }
        return event.attributeDescriptor(forKeyword: kAEQuitReason) != nil
    }

    /// An update has replaced the app on disk (Flint's Restart Now), so this quit reopens Tuff:
    /// no card, which would leave the restart waiting on it.
    private static var updateInstalled: Bool {
        let plist = Bundle.main.bundleURL.appendingPathComponent("Contents/Info.plist")
        let onDisk = NSDictionary(contentsOf: plist)?["CFBundleShortVersionString"] as? String
        return onDisk != nil && onDisk != Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
    }

    func applicationWillTerminate(_ notification: Notification) {
        guard restoreFailure == nil else { return }
        if !WebAppMode.isActive, runningCopy == nil { startup.finish() }
        ExtensionManager.shared.beginSuspendAll()
        mainState.saveNow(synchronously: true, refreshRecovery: AppSettings.shared.privacy.clearHistoryOnQuit)
        AppSettings.shared.saveNow()
        if AppSettings.shared.privacy.clearHistoryOnQuit {
            HistoryStore.shared.clear(synchronously: true)
        } else {
            HistoryStore.shared.saveNow(synchronously: true)
        }
        BookmarkStore.shared.saveNow(synchronously: true)
        ExtensionSessionValues.saveIfNeeded()
        PasswordStore.shared.flush()
        AutofillStore.shared.flush()
        DownloadManager.shared.saveNow(quitting: true)
        if !sessionCookiesCleared { SiteSettings.shared.clearSessionOnlyCookies() }
        TorrentSession.shared.shutdown()
    }

    /// iCloud: another device synced something.
    func application(_ application: NSApplication, didReceiveRemoteNotification userInfo: [String: Any]) {
        guard TuffCloud.isSyncNotification(userInfo) else { return }
        MainActor.assumeIsolated { SyncManager.icloud.remoteChanged() }
    }

    func application(_ application: NSApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        NSLog("Tuff: iCloud can't push changes here, so sync asks for them instead: \(error.localizedDescription)")
    }

    func application(
        _ application: NSApplication,
        continue userActivity: NSUserActivity,
        restorationHandler: @escaping ([any NSUserActivityRestoring]) -> Void
    ) -> Bool {
        guard restoreFailure == nil else { return false }
        guard userActivity.activityType == NSUserActivityTypeBrowsingWeb,
              let url = userActivity.webpageURL,
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return false
        }
        showMainWindow()
        mainState.newTab(url: url)
        return true
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    /// Another Tuff with this bundle ID (so the same profile) that is already running, e.g. the
    /// copy in /Applications while one from the build folder is open.
    private static func otherRunningCopy() -> NSRunningApplication? {
        if Paths.testDataDirectory != nil { return nil }  // test runs have a profile of their own
        guard let id = Bundle.main.bundleIdentifier else { return nil }
        let me = ProcessInfo.processInfo.processIdentifier
        return NSRunningApplication.runningApplications(withBundleIdentifier: id)
            .first { $0.processIdentifier != me && !$0.isTerminated }
    }
}
