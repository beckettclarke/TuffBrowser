#if DEBUG
import AppKit
import PDFKit
import SwiftUI
import WebKit

/// Debug-build-only automation used to test the app without a human at the keyboard.
///
///     TUFF_DATA_DIR=/tmp/tuff-test \
///     TUFF_DEBUG_SCRIPT="wait 1; open https://example.com; wait 3; snap /tmp/a.png; quit" \
///     Tuff.app/Contents/MacOS/Tuff
///
/// Tuff runs out of sight then and never takes the focus (`TestCopy.isUnseenRun`), unless TUFF_DEBUG_SHOW=1.
/// Commands are separated by ";". Nothing here is compiled into release builds.
enum DebugHooks {
    private static var logURL: URL? {
        ProcessInfo.processInfo.environment["TUFF_DEBUG_LOG"].map { URL(fileURLWithPath: $0) }
    }

    static func runIfRequested() {
        guard let script = ProcessInfo.processInfo.environment["TUFF_DEBUG_SCRIPT"] else { return }
        // One command per line when the script has several lines (lets commands contain ";").
        let separator: Character = script.contains("\n") ? "\n" : ";"
        let commands = script.split(separator: separator).map { String($0).trimmed }.filter { !$0.isEmpty && !$0.hasPrefix("#") }
        ExtensionManager.shared.tracer = { log("trace " + $0) }
        run(commands[...])
    }

    /// The context menu item `rightclick` picks when the menu opens (`pickFromContextMenu`).
    static var contextMenuPick: String?

    /// Called by the page's context menu as it opens: logs its items, and picks the one a
    /// `rightclick` command named.
    /// Returns whether it picked one (the menu then stays native, whatever the setting).
    @discardableResult
    static func pickFromContextMenu(_ menu: NSMenu) -> Bool {
        guard ProcessInfo.processInfo.environment["TUFF_DEBUG_SCRIPT"] != nil else { return false }
        log("contextmenu \(menu.items.map(\.title).filter { !$0.isEmpty })")
        log("contextmenu ids \(menu.items.compactMap { $0.identifier?.rawValue })")
        guard let title = contextMenuPick else { return false }
        contextMenuPick = nil
        guard let index = menu.items.firstIndex(where: { $0.title == title }) else {
            log("contextmenu: no item \(title)")
            return false
        }
        DispatchQueue.main.async {
            menu.performActionForItem(at: index)
            menu.cancelTracking()
        }
        return true
    }

    private static func log(_ line: String) {
        NSLog("TuffDebug: %@", line)
        guard let logURL else { return }
        let data = Data((line + "\n").utf8)
        if let handle = try? FileHandle(forWritingTo: logURL) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            try? data.write(to: logURL)
        }
    }

    /// The window later commands act on: an Incognito one after `incognito`, until `main`.
    private static var target: BrowserState?

    private static func run(_ commands: ArraySlice<String>) {
        guard let command = commands.first else { return }
        let rest = commands.dropFirst()
        let parts = command.split(separator: " ", maxSplits: 1).map(String.init)
        let name = parts[0]
        let argument = parts.count > 1 ? parts[1] : ""
        let state = target ?? BrowserState.shared
        var delay = 0.05

        switch name {
        case "newwindow":
            target = AppDelegate.shared?.openWindow(urls: URL(string: argument).map { [$0] } ?? [])
        case "windows":
            for (index, browser) in BrowserState.all.enumerated() {
                log("window \(index) private=\(browser.isPrivate) visible=\(browser.window?.isVisible == true) tabs=\(browser.allTabs.compactMap { $0.url?.absoluteString })")
            }
        case "incognito":
            // incognito [url] — opens an Incognito window; later commands act on it.
            target = AppDelegate.shared?.openIncognitoWindow(url: URL(string: argument))
            if !argument.isEmpty { target?.closeCommandBar() }
        case "main":
            target = nil
        case "layout":
            // layout vertical|horizontal [incognito]
            let words = argument.split(separator: " ")
            let value = TabLayout(rawValue: words.first.map(String.init) ?? "") ?? .vertical
            if words.count > 1 { AppSettings.shared.tabs.incognitoLayout = value } else { AppSettings.shared.tabs.layout = value }
        case "style":
            // style glass|vibrancy|solid|seamless [animated] (as the Settings tiles do it), or
            // style incognito-seamless on|off
            if let style = BackgroundStyle(rawValue: argument.split(separator: " ").first.map(String.init) ?? "") {
                if argument.hasSuffix(" animated") { withAnimation(Motion.smooth) { AppSettings.shared.theme.style = style } }
                else { AppSettings.shared.theme.style = style }
            }
            if argument.hasPrefix("incognito-seamless") { AppSettings.shared.theme.incognitoSeamless = argument.hasSuffix("on") }
        case "webstate":
            // webstate — whether the selected tab's web view is in the window, and where.
            let view = state.selectedTab?.webView
            log("webstate window=\(view?.window != nil) superview=\(view?.superview.map { "\(ObjectIdentifier($0))" } ?? "nil") superwindow=\(view?.superview?.window != nil) alpha=\(view?.alphaValue ?? -1)")
        case "headercolor":
            log("headercolor \(state.selectedTab?.headerColor.map { "\($0)" } ?? "nil") tint=\(state.currentTint)")
        case "webapp":
            // webapp install — File → Install Page as App… on the tab on screen (answer its cards
            // with `prompt yes`); webapp list; webapp open <name>; webapp uninstall <name> (no card);
            // webapp mode — whether this process is a web app, and which.
            let words = argument.split(separator: " ", maxSplits: 1).map(String.init)
            let named = words.count > 1 ? WebAppInstaller.installed().first { $0.config.name == words[1] } : nil
            switch words.first ?? "" {
            case "install":
                if let tab = state.selectedTab { Task { @MainActor in await WebAppInstaller.install(from: tab, in: state) } }
            case "list":
                let apps = WebAppInstaller.installed()
                if apps.isEmpty { log("webapp none") }
                for app in apps {
                    log("webapp \(app.config.name) bundle=\(app.bundle.path) id=\(app.config.bundleIdentifier) start=\(app.config.startURL) scope=\(app.config.scope) theme=\(app.config.themeColor ?? "-") build=\(app.config.hostBuild)")
                }
            case "open":
                if let named { MainActor.assumeIsolated { WebAppInstaller.open(named, url: nil) } } else { log("webapp: no app \(words.dropFirst().first ?? "")") }
            case "uninstall":
                if let named { WebAppFiles.remove(named.config, bundle: named.bundle); log("webapp removed \(named.config.name)") }
            case "mode":
                log("webapp mode \(WebAppMode.current.map { "\($0.name) \($0.bundleIdentifier) data=\(Paths.appSupport.path)" } ?? "off") badge=\(NSApp.dockTile.badgeLabel ?? "-") page=\(state.selectedTab?.url?.absoluteString ?? "-") peek=\(state.peekTab?.url?.absoluteString ?? "-")")
            default:
                log("webapp: install | list | open <name> | uninstall <name> | mode")
            }
        case "wait":
            delay = Double(argument) ?? 1
        case "open":
            if let url = URL(string: argument) { state.newTab(url: url) }
        case "thinking":
            // thinking — opens the Page Summary card as it looks while the model works, without asking it.
            let assistant = PageAssistant(title: "", url: nil, text: "")
            assistant.isWorking = true
            state.selectedTab?.pageAssistant = assistant
        case "history":
            state.showHistory()
        case "bookmark":
            // bookmark — bookmarks the page on screen; bookmark folder <name>; bookmark bar on|off;
            // bookmark add <url> <title>; bookmark remove <title>; bookmark rename <title>=<new>;
            // bookmark list; bookmark importfile <path> (asks on the card); bookmark exportfile <path>
            let words = argument.split(separator: " ", maxSplits: 1).map(String.init)
            let profile = state.bookmarksProfileID
            switch words.first {
            case "folder":
                if let profile { BookmarkStore.shared.addFolder(named: words.count > 1 ? words[1] : "Folder", profile: profile) }
            case "bar":
                AppSettings.shared.tabs.showBookmarksBar = words.count > 1 && words[1] == "on"
            case "add":
                // bookmark add <url> <title>
                let parts = (words.count > 1 ? words[1] : "").split(separator: " ", maxSplits: 1).map(String.init)
                if let profile, let url = parts.first.flatMap(URL.init(string:)) {
                    BookmarkStore.shared.add(url: url, title: parts.count > 1 ? parts[1] : url.displayHost, profile: profile)
                }
            case "remove", "rename":
                // bookmark remove <title>; bookmark rename <title>=<new title>
                let pair = (words.count > 1 ? words[1] : "").split(separator: "=", maxSplits: 1).map(String.init)
                func find(_ items: [Bookmark]) -> Bookmark? {
                    for item in items {
                        if item.displayTitle == pair.first { return item }
                        if let found = find(item.children) { return found }
                    }
                    return nil
                }
                if let profile, let item = find(BookmarkStore.shared.items(for: profile)) {
                    if words[0] == "remove" { BookmarkStore.shared.remove(item.id, profile: profile) }
                    else if pair.count > 1 { BookmarkStore.shared.update(item.id, title: pair[1], url: item.url, profile: profile) }
                }
            case "importfile", "exportfile":
                let path = URL(fileURLWithPath: words.count > 1 ? words[1] : "")
                Task { @MainActor in
                    let done = words[0] == "importfile"
                        ? await state.importBookmarksFile(file: path)
                        : await state.exportBookmarksFile(to: path)
                    log("\(words[0]): \(done ?? "cancelled")")
                }
            case "list":
                let items = profile.map { BookmarkStore.shared.items(for: $0) } ?? []
                log("bookmarks \(items.map { $0.isFolder ? "[\($0.displayTitle): \($0.children.count)]" : $0.displayTitle })")
            default:
                state.bookmarkCurrentPage()
            }
        case "import":
            // import <browser id> [history,bookmarks,passwords,cookies,autofill,spaces] — e.g. "import zen spaces";
            // import file <path> — a Safari export ZIP, passwords CSV, bookmarks HTML or history JSON;
            // import all <browser id> [kinds] — every profile the browser has, each into one of its own
            let words = argument.split(separator: " ").map(String.init)
            if words.first == "all", words.count > 1, let source = BrowserImporter.known.first(where: { $0.id == words[1] }) {
                let kinds = words.count > 2
                    ? Set(words[2].split(separator: ",").compactMap { ImportKind(rawValue: String($0)) })
                    : Set(source.kinds)
                let all = BrowserImporter.profiles(for: source)
                Task { @MainActor in
                    let outcome = await BrowserImporter.run(source, profiles: all, of: all, kinds: kinds, into: state)
                    log("import all \(source.id): \(outcome); spaces=\(state.spaces.map { space in "\(space.name)@\(state.profiles.first { $0.id == space.profileID }?.name ?? "?")" })")
                }
            } else if words.first == "file", words.count > 1 {
                let path = words.dropFirst().joined(separator: " ")
                do {
                    let bundle = try BrowserImporter.readExport(URL(fileURLWithPath: path))
                    let summary = MainActor.assumeIsolated { BrowserImporter.apply(bundle, to: state, target: .init(state)) }
                    log("import file \(path) history=\(bundle.history?.count ?? 0) bookmarks=\(bundle.bookmarks?.count ?? 0) "
                        + "logins=\(bundle.logins?.count ?? 0) cards=\(bundle.autofill?.cards.count ?? 0) — \(summary?.text ?? BrowserImporter.destinationGone)")
                } catch {
                    log("import file: \(ImportProblem(error))")
                }
            } else if let source = BrowserImporter.known.first(where: { $0.id == words.first }),
               let profile = BrowserImporter.profiles(for: source).first {
                let kinds = words.count > 1
                    ? Set(words[1].split(separator: ",").compactMap { ImportKind(rawValue: String($0)) })
                    : Set(source.kinds)
                let started = Date()
                let bundle = BrowserImporter.read(source, profile: profile, kinds: kinds)
                let summary = MainActor.assumeIsolated { BrowserImporter.apply(bundle, to: state, target: .init(state)) }
                log("import \(source.id) profile=\(profile.name) took=\(String(format: "%.2f", Date().timeIntervalSince(started)))s "
                    + "problems=\(bundle.problems) — \(summary?.text ?? BrowserImporter.destinationGone)")
            } else {
                log("import: unknown browser \(argument)")
            }
        case "zoom":
            // zoom [level|reload] — sets the selected tab's zoom (or reloads it), then logs it.
            if argument == "reload" { state.selectedTab?.webView?.reload() }
            else if let level = Double(argument) { state.selectedTab?.setZoom(CGFloat(level)) }
            let tab = state.selectedTab
            log("zoom \(tab?.url?.absoluteString ?? "-") tab=\(tab?.pageZoom ?? 0) view=\(tab?.webView?.pageZoom ?? 0)")
        case "load":
            if let url = URL(string: argument) { state.selectedTab?.load(url) }
        case "taburl":
            // taburl — the selected tab's address, its web view's, and the history's current item.
            let tab = state.selectedTab
            log("taburl tabs=\(state.allTabs.count) tab=\(tab?.url?.absoluteString ?? "-") view=\(tab?.webView?.url?.absoluteString ?? "-") "
                + "item=\(tab?.webView?.backForwardList.currentItem?.url.absoluteString ?? "-") pending=\(tab?.pendingURL?.absoluteString ?? "-")")
        case "tablist":
            // tablist — the current space's favourites, pinned and tabs in order; `~` marks a
            // file still being dragged in, `*` the selected tab.
            let space = state.currentSpace
            let name = { (tab: Tab) in
                (tab.isDropPreview ? "~" : "") + (tab === state.selectedTab ? "*" : "") + tab.displayTitle
            }
            func formatItem(_ item: TabItem) -> String {
                switch item {
                case .tab(let tab): name(tab)
                case .folder(let folder): "[\(folder.name): \(folder.items.map(formatItem).joined(separator: ", "))]"
                }
            }
            let pinned = space.pinnedItems.map(formatItem)
            let tabs = space.tabItems.map(formatItem)
            log("tablist fav=\(state.favorites.map(name)) pinned=\(pinned) tabs=\(tabs) "
                + "dragging=\(state.draggingTab.map(name) ?? "-") files=\(state.fileDropTabs.count) split=\(state.visibleSplit != nil)")
        case "macappearance":
            // macappearance light|dark|system — the whole app (pages and reader included) as if the
            // Mac were in that mode.
            NSApp.appearance = argument == "light" ? NSAppearance(named: .aqua) : argument == "dark" ? NSAppearance(named: .darkAqua) : nil
        case "front":
            // front — brings Tuff forward with its window key, so snaps show it active.
            NSApp.activate(ignoringOtherApps: true)
            state.window?.makeKeyAndOrderFront(nil)
        case "snap":
            // snap <path> [2x] — the window as on screen; 2x keeps the display's full resolution.
            let fullResolution = argument.hasSuffix(" 2x")
            snapshot(window: state.window, to: fullResolution ? String(argument.dropLast(3)) : argument, fullResolution: fullResolution)
        case "favicon":
            // favicon <path> — writes the selected tab's icon as a PNG (and logs whether it has one).
            let icon = state.selectedTab?.favicon
            if let png = icon?.pngData { try? png.write(to: URL(fileURLWithPath: argument)) }
            log("favicon \(icon.map { "\($0.size)" } ?? "nil") -> \(argument)")
        case "pagesnap":
            // pagesnap <path> — the selected tab's page as WebKit draws it. Unlike `snap`, this
            // works while the screen is locked (window capture comes back white then).
            let rest2 = rest
            guard let view = state.selectedTab?.webView else {
                log("pagesnap: no web view")
                break
            }
            view.takeSnapshot(with: nil) { image, error in
                if let png = image?.pngData {
                    try? png.write(to: URL(fileURLWithPath: argument))
                    log("pagesnap \(argument) \(Int(image!.size.width))x\(Int(image!.size.height))")
                } else {
                    log("pagesnap failed: \(error?.localizedDescription ?? "no image")")
                }
                run(rest2)
            }
            return
        case "snapall":
            // snapall <path prefix> [2x] — every visible window, as <prefix>-<n>.png.
            let fullResolution = argument.hasSuffix(" 2x")
            let prefix = fullResolution ? String(argument.dropLast(3)) : argument
            for (i, window) in NSApp.windows.enumerated() where window.isVisible && !(window is DebuggerBackingWindow) {
                snapshot(window: window, to: "\(prefix)-\(i).png", fullResolution: fullResolution)
            }
        case "newtab":
            // ⌘T: the New Tab page or the command bar, as the settings say.
            state.openNewTab()
        case "cmdbar":
            // cmdbar [edit|close]
            if argument == "close" { state.closeCommandBar() } else { state.openCommandBar(argument == "edit" ? .editCurrent : .newTab) }
        case "type":
            if let editor = (NSApp.keyWindow ?? state.window)?.firstResponder as? NSTextView {
                // "␣" types a space (script lines are trimmed, so a trailing space would be lost).
                editor.insertText(argument.replacingOccurrences(of: "␣", with: " "), replacementRange: editor.selectedRange())
            } else {
                log("type: no text editor focused (\(String(describing: (NSApp.keyWindow ?? state.window)?.firstResponder)))")
            }
        case "key":
            let selectors: [String: Selector] = [
                "enter": #selector(NSResponder.insertNewline(_:)), "esc": #selector(NSResponder.cancelOperation(_:)),
                "down": #selector(NSResponder.moveDown(_:)), "up": #selector(NSResponder.moveUp(_:)),
                "tab": #selector(NSResponder.insertTab(_:)), "backspace": #selector(NSResponder.deleteBackward(_:)),
            ]
            if let selector = selectors[argument], let editor = (NSApp.keyWindow ?? state.window)?.firstResponder as? NSTextView {
                editor.doCommand(by: selector)
            }
        case "sidebar":
            state.toggleSidebar()
        case "peek":
            state.setPeeking(argument != "off")
        case "osa":
            // osa <file> — runs an AppleScript file inside the app (events to itself need no
            // Automation permission) and logs its result.
            var error: NSDictionary?
            let source = (try? String(contentsOfFile: argument, encoding: .utf8)) ?? ""
            let result = NSAppleScript(source: source)?.executeAndReturnError(&error)
            log("osa \(result?.stringValue ?? result.map { "\($0)" } ?? "nil") \(error.map { "ERR \($0)" } ?? "")")
        case "peeklink":
            // peeklink <url>|close|tab|split — Peek: a link in a card over the page.
            switch argument {
            case "close": state.closePeek()
            case "tab": state.openPeekAsTab()
            case "split": state.openPeekAsTab(split: true)
            default: if let url = URL(string: argument) { state.peek(url, from: state.selectedTab) }
            }
        case "space":
            state.switchSpace(to: Int(argument) ?? 0)
        case "newspace":
            state.addSpace()
        case "editspace":
            state.editingSpaceID = argument == "off" ? nil : state.currentSpace.id
        case "spacecolor":
            state.currentSpace.colorHex = argument
        case "spacename":
            // spacename <name> / spaceicon <SF Symbol> — the current space's name and icon.
            state.currentSpace.name = argument
        case "spaceicon":
            state.currentSpace.icon = argument
        case "tabicon":
            // tabicon <image url> [tab name] — a tab's icon (the selected one's, or the current space's
            // tab of that name), from that image: for screenshots of pages that only show their own
            // icon after signing in.
            let rest2 = rest
            let words = argument.split(separator: " ", maxSplits: 1).map(String.init)
            let tab = words.count > 1 ? state.orderedTabs(in: state.currentSpace).first { $0.displayTitle == words[1] }
                ?? state.currentSpace.folders.flatMap(\.tabs).first { $0.displayTitle == words[1] } : state.selectedTab
            guard let url = words.first.flatMap(URL.init(string:)) else { log("tabicon: bad URL"); break }
            URLSession.shared.dataTask(with: url) { data, _, _ in
                DispatchQueue.main.async {
                    if let data, let image = NSImage(data: data) { tab?.favicon = image }
                    log("tabicon \(data?.count ?? 0) bytes for \(tab?.displayTitle ?? "-")")
                    run(rest2)
                }
            }.resume()
            return
        case "tabname":
            // tabname <name> — the selected tab's own name in the sidebar, as Rename Tab… gives it.
            if let tab = state.selectedTab { state.rename(tab, to: argument) }
        case "swipe":
            state.updateSwipe(deltaX: CGFloat(Double(argument) ?? 0), width: CGFloat(AppSettings.shared.general.sidebarWidth))
        case "swipeend":
            state.endSwipe(velocityX: CGFloat(Double(argument) ?? 0))
        case "cleartabs":
            // Clears the current space's tab list as the divider's Clear button does, and logs what's left.
            let space = state.currentSpace
            state.clearTabs(in: space)
            log("cleartabs left=\(space.tabs.map(\.displayTitle)) selected=\(state.selectedTab?.displayTitle ?? "nil")")
        case "select":
            let list = state.orderedTabs(in: state.currentSpace)
            if let i = Int(argument), list.indices.contains(i) { state.select(list[i]) }
        case "split":
            // split <url> — opens url beside the selected tab; split <n> — puts tab n (as `select`
            // counts) beside it; split off|toggle|swap|other|fraction <0–1>; split state — logs the split.
            let words = argument.split(separator: " ").map(String.init)
            switch words.first ?? "" {
            case "off": state.closeSplit()
            case "toggle": state.toggleSplit()
            case "pair":
                // split pair <dragged n> <target n> — as dropping one tab's row onto another's.
                let list = state.orderedTabs(in: state.currentSpace)
                let n = words.dropFirst().compactMap { Int($0) }
                if n.count == 2, list.indices.contains(n[0]), list.indices.contains(n[1]) { state.pair(list[n[0]], with: list[n[1]]) }
            case "leave":
                let list = state.orderedTabs(in: state.currentSpace)
                if words.count > 1, let n = Int(words[1]), list.indices.contains(n) { state.leaveSplit(list[n]) }
            case "swap": state.swapSplitSides()
            case "other": state.focusOtherSplitSide()
            case "responder":
                // Hands the keyboard to the other side's page directly, as a click into it would.
                if let view = state.splitPartner?.webView { state.window?.makeFirstResponder(view) }
            case "fraction": state.setSplitFraction(Double(words.count > 1 ? words[1] : "") ?? 0.5)
            case "state":
                let split = state.visibleSplit
                let name = { (id: UUID?) in id.flatMap { id in state.allTabs.first { $0.id == id }?.displayTitle } ?? "nil" }
                log("split key=\(state.window?.isKeyWindow ?? false) active=\(NSApp.isActive) stored=\(state.currentSpace.split.map { "\(name($0.leading))|\(name($0.trailing))" } ?? "nil") frame=\(state.window?.contentView?.frame.size ?? .zero) showing=\(split != nil) leading=\(name(split?.leading)) trailing=\(name(split?.trailing)) fraction=\(split?.fraction ?? 0) selected=\(state.selectedTab?.displayTitle ?? "nil") partner=\(state.splitPartner?.displayTitle ?? "nil") partnerAwake=\(state.splitPartner?.isAwake ?? false) firstResponder=\(state.window?.firstResponder.map { String(describing: type(of: $0)) } ?? "nil") selectedInWindow=\(state.selectedTab?.webView?.window != nil) partnerInWindow=\(state.splitPartner?.webView?.window != nil) webViewsInWindow=\(state.allTabs.filter { $0.webView?.window != nil }.map(\.displayTitle))")
            default:
                if let n = Int(argument) {
                    let list = state.orderedTabs(in: state.currentSpace)
                    if list.indices.contains(n) { state.split(with: list[n]) }
                } else if let url = URL(string: argument) {
                    state.open(url: url, mode: .splitTab)
                }
            }
        case "drag":
            // drag <n> — as if tab n (as `select` counts) were being dragged; drag off — the drag ended.
            if argument == "off" {
                endSidebarDrag(state)
            } else if let n = Int(argument) {
                let list = state.orderedTabs(in: state.currentSpace)
                if list.indices.contains(n) { state.draggingTab = list[n] }
            }
        case "viewsnap":
            // viewsnap <path> — draws the window's views into a picture in-process, which (unlike
            // `snap`) needs no screen capture. Web pages may come out blank.
            guard let view = state.window?.contentView?.superview ?? state.window?.contentView,
                  let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { log("viewsnap: no view"); break }
            view.cacheDisplay(in: view.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: argument))
            log("viewsnap \(argument) \(rep.pixelsWide)x\(rep.pixelsHigh)")
        case "pagedrop":
            // pagedrop x y [hover] — feeds the page's drop view (`PageDropView`) a dragged tab at a
            // point in its own coordinates (top-left origin), hovering only or dropping too.
            let words = argument.split(separator: " ").map(String.init)
            let xy = words.prefix(2).compactMap { Double($0) }
            func find(_ view: NSView) -> PageDropView? {
                if let view = view as? PageDropView { return view }
                for sub in view.subviews { if let hit = find(sub) { return hit } }
                return nil
            }
            guard xy.count == 2, let root = state.window?.contentView, let view = find(root) else {
                log("pagedrop: no drop view")
                break
            }
            let point = CGPoint(x: xy[0], y: xy[1])
            let accepted = view.update?(point) ?? false
            log("pagedrop size=\(view.bounds.size) accepted=\(accepted)")
            if words.count < 3 { _ = view.drop?(point) }
        case "pin":
            if let tab = state.selectedTab { state.move(tab, to: .pinned) }
        case "folder":
            // folder [name] — new folder holding the selected tab (if any), named at once.
            let folder = state.addFolder(with: state.selectedTab)
            if !argument.isEmpty { state.rename(folder, to: argument) }
        case "subfolder":
            // subfolder <parentIndex> [name] — new folder nested inside an existing folder.
            let parts = argument.split(separator: " ", maxSplits: 1).map(String.init)
            let folders = state.currentSpace.folders
            if let first = parts.first, let i = Int(first), folders.indices.contains(i) {
                let sub = state.addFolder(in: state.currentSpace, into: folders[i])
                if parts.count > 1, !parts[1].isEmpty { state.rename(sub, to: parts[1]) }
            }
        case "folderstyle":
            // folderstyle dropdown|sideways — horizontal tab strip folder style.
            if let value = HorizontalFolderStyle(rawValue: argument) {
                AppSettings.shared.tabs.horizontalFolderStyle = value
            }
        case "taboverflow":
            // taboverflow scroll|shrink — horizontal tab strip overflow behaviour.
            if let value = HorizontalTabOverflow(rawValue: argument) {
                AppSettings.shared.tabs.horizontalTabOverflow = value
            }
        case "unified":
            // unified on|off [animated] — toggle unified tab area (disables separate pinned tabs
            // section); `animated` changes it as the Layout tiles do.
            let words = argument.lowercased().split(separator: " ")
            let lower = words.first.map(String.init) ?? ""
            let value: Bool? = ["on", "true", "1"].contains(lower) ? true : ["off", "false", "0"].contains(lower) ? false : nil
            if let value {
                if words.contains("animated") {
                    withAnimation(Motion.snappy) { AppSettings.shared.tabs.unifiedTabArea = value }
                } else {
                    AppSettings.shared.tabs.unifiedTabArea = value
                }
            }
        case "foldercolor":
            // foldercolor <index> <color|none> — sets a folder's colour tint.
            let parts = argument.split(separator: " ", maxSplits: 1).map(String.init)
            let folders = state.currentSpace.folders
            if let first = parts.first, let i = Int(first), folders.indices.contains(i) {
                let raw = parts.count > 1 ? parts[1] : ""
                state.setColor(raw == "none" || raw.isEmpty ? nil : raw, for: folders[i])
            }
        case "foldericon":
            // foldericon <index> <symbol|none> — sets a folder's custom SF Symbol icon.
            let parts = argument.split(separator: " ", maxSplits: 1).map(String.init)
            let folders = state.currentSpace.folders
            if let first = parts.first, let i = Int(first), folders.indices.contains(i) {
                let raw = parts.count > 1 ? parts[1] : ""
                state.setIcon(raw == "none" || raw.isEmpty ? nil : raw, for: folders[i])
            }
        case "editfoldericon":
            // editfoldericon <index|off> — opens or closes the folder icon picker popover.
            let folders = state.currentSpace.folders
            if argument == "off" {
                state.editingFolderIconID = nil
            } else if let i = Int(argument), folders.indices.contains(i) {
                state.editingFolderIconID = folders[i].id
            }
        case "foldertoggle":
            // foldertoggle <index>
            let folders = state.currentSpace.folders
            if let i = Int(argument), folders.indices.contains(i) { state.toggle(folders[i]) }
        case "foldertospace":
            // foldertospace <folder> <space> — moves a folder of the current space to another space.
            let parts = argument.split(separator: " ").compactMap { Int($0) }
            let folders = state.currentSpace.folders
            if parts.count == 2, folders.indices.contains(parts[0]), state.spaces.indices.contains(parts[1]) {
                state.move(folders[parts[0]], toSpace: state.spaces[parts[1]])
            }
            log("folders " + state.spaces.map { "\($0.name)=\($0.folders.map { "\($0.name)(\($0.allTabs.count))" })" }.joined(separator: " "))
        case "tofolder":
            // tofolder <index> — moves the selected tab into that folder of the current space.
            let folders = state.currentSpace.folders
            if let tab = state.selectedTab, let i = Int(argument), folders.indices.contains(i) {
                let targetSection: TabSection = state.currentSpace.isTabFolder(folders[i]) ? .tabs : .pinned
                state.move(tab, to: targetSection, in: state.currentSpace, folder: folders[i])
            }
        case "fav":
            if let tab = state.selectedTab { state.move(tab, to: .favorites) }
        case "close":
            state.closeSelectedTab()
        case "closewindow":
            // closewindow — the red button of the window the script acts on.
            state.window?.performClose(nil)
            log("closewindow visible=\(state.window?.isVisible ?? false)")
        case "back":
            state.selectedTab?.goBack()
        case "navmenu":
            // navmenu back|forward [n] — logs the pages Back / Forward list when held, and with
            // n, goes to the nth (from 0).
            let parts = argument.split(separator: " ")
            let steps = state.selectedTab?.historySteps(forward: parts.first == "forward") ?? []
            log("navmenu \(steps.map(HistoryStripMenu.title))")
            if parts.count > 1, let n = Int(parts[1]), steps.indices.contains(n) {
                state.selectedTab?.go(to: steps[n])
            }
        case "mouse":
            // mouse down|drag|up x y — one left-button event at a window point (origin bottom-left),
            // posted through the event queue (a press held across `wait`s, as in a hold).
            let parts = argument.split(separator: " ")
            let types: [Substring: NSEvent.EventType] = ["down": .leftMouseDown, "drag": .leftMouseDragged, "up": .leftMouseUp]
            if parts.count == 3, let type = types[parts[0]], let x = Double(parts[1]), let y = Double(parts[2]),
               let window = state.window,
               let event = NSEvent.mouseEvent(
                   with: type, location: NSPoint(x: x, y: y), modifierFlags: [],
                   timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                   context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1
               ) {
                let hit = window.contentView?.superview?.hitTest(NSPoint(x: x, y: y))
                log("mouse \(parts[0]) hit=\(hit.map { String(describing: Swift.type(of: $0)) } ?? "nil") movable=\(window.isMovable) key=\(window.isKeyWindow) height=\(window.frame.height)")
                NSApp.postEvent(event, atStart: false)
            }
        case "reopen":
            state.reopenClosedTab()
        case "tabhistory":
            let tab = state.selectedTab
            let list = tab?.webView?.backForwardList
            log("history url=\(tab?.url?.absoluteString ?? "-") back=\(list?.backList.map(\.url.absoluteString) ?? []) forward=\(list?.forwardList.map(\.url.absoluteString) ?? []) index=\(state.currentSpace.tabs.firstIndex { $0 === tab } ?? -1) notSecure=\(tab?.isNotSecure ?? false)")
        case "sleep":
            state.allTabs.filter { !state.isOnScreen($0) }.forEach { $0.sleep() }
        case "idlesleep":
            // idlesleep <minutes> [pressure|critical] — ages every background tab by that many minutes,
            // runs the idle-sleep pass (or the memory pressure one), then logs which tabs are awake and
            // what each has unsaved. Pages can take seconds to answer under load: `wait`, then `idlesleep 0`.
            let words = argument.split(separator: " ").map(String.init)
            let minutes = Double(words.first ?? "") ?? 0
            for tab in state.allTabs where !state.isOnScreen(tab) { tab.lastActive = Date().addingTimeInterval(-minutes * 60) }
            switch words.dropFirst().first {
            case "pressure": state.sleepForMemoryPressure(critical: false)
            case "critical": state.sleepForMemoryPressure(critical: true)
            default: state.sleepIdleTabs()
            }
            let rest2 = rest
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                log("idlesleep awake: \(state.allTabs.map { "\($0.url?.lastPathComponent ?? "-")=\($0.isAwake)\($0.isBusy ? " busy" : "")\(state.isOnScreen($0) ? " shown" : "")" })")
                for tab in state.allTabs where tab.isAwake {
                    tab.checkUnsavedInput { log("idlesleep unsaved \(tab.url?.lastPathComponent ?? "-")=\($0)") }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { run(rest2) }
            }
            return
        case "idleclose":
            // idleclose — ages every background tab by a week and runs "Close tabs I haven't viewed
            // in" (as if set to 1 hour), which moves them to the archive.
            for tab in state.allTabs where !state.isOnScreen(tab) { tab.lastActive = Date().addingTimeInterval(-7 * 24 * 3600) }
            let hours = AppSettings.shared.tabs.closeIdleAfterHours
            AppSettings.shared.tabs.closeIdleAfterHours = 1
            state.sleepIdleTabs()
            AppSettings.shared.tabs.closeIdleAfterHours = hours
        case "archive":
            log("archive \(state.archived(profileID: state.currentProfile.id).map { $0.url.absoluteString })")
        case "find":
            // find [query|next|prev|off] — opens the find bar (searching for query), steps
            // through matches, or closes it.
            switch argument {
            case "off": state.closeFind()
            case "next": state.findAgain(forward: true)
            case "prev": state.findAgain(forward: false)
            default:
                state.findVisible = true
                if !argument.isEmpty { state.findQuery = argument }
            }
        case "findstatus":
            log("findstatus \(state.findStatus)")
        case "action":
            // action <selector> — runs a menu command, e.g. "action viewSource".
            let sent = NSApp.sendAction(Selector(argument + ":"), to: AppDelegate.shared, from: nil)
            log("action \(argument) sent=\(sent)")
        case "site":
            // site js|popups|awake on|off|default — this tab's site settings (awake on: never unloaded).
            let words = argument.split(separator: " ").map(String.init)
            let value: Bool? = words.last == "default" ? nil : words.last == "on"
            SiteSettings.shared.update(state.selectedTab?.url, incognito: state.isPrivate) { entry in
                switch words.first {
                case "js": entry.javaScript = value
                case "awake": entry.neverSleep = value == true ? true : nil
                default: entry.popups = value
                }
            }
        case "complete":
            log("complete \(argument) => \(HistoryStore.shared.hostCompletion(for: argument, profileID: BrowserState.shared.currentProfile.id) ?? "-")")
        case "forward":
            state.selectedTab?.goForward()
        case "reload":
            state.selectedTab?.reload()
        case "pdf":
            // pdf sidebar|more|zoommenu|close|rotate|log, pdf zoom <level|fit|width|auto>,
            // pdf find <text>, pdf page <n>, pdf scroll <page|vertical|horizontal>,
            // pdf spreads <none|odd|even>, pdf tool <hand|select>, pdf select <a-b>,
            // pdf form [file], pdf fill <field>=<text>, pdf save
            let words = argument.split(separator: " ", maxSplits: 1).map(String.init)
            let value = words.count > 1 ? words[1] : ""
            guard let pdf = state.selectedTab?.pdf else {
                let list = state.selectedTab?.webView?.backForwardList
                log("pdf: no PDF showing url=\(state.selectedTab?.url?.absoluteString ?? "-") web=\(state.selectedTab?.webView?.url?.absoluteString ?? "-") "
                    + "back=\(list?.backList.map(\.url.absoluteString) ?? []) forward=\(list?.forwardList.map(\.url.absoluteString) ?? [])")
                break
            }
            switch words.first ?? "" {
            case "sidebar": pdf.sidebarVisible = value != "off"
            case "more": pdf.dropdown = .more
            case "zoommenu": pdf.dropdown = .zoom
            case "close": pdf.dropdown = nil
            case "rotate": pdf.rotate(clockwise: true)
            case "props": pdf.showProperties()
            case "export": pdf.exportPages()
            case "present": pdf.startPresentation()
            case "contents": pdf.sidebarPane = .outline
            case "focus":
                state.focusWebView()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    log("pdf focus inWindow=\(pdf.view.window === state.window) superview=\(pdf.view.superview != nil) responder=\(String(describing: state.window?.firstResponder))")
                }
            case "page": pdf.go(to: (Int(value) ?? 1) - 1)
            case "scroll": pdf.setScrollMode(PDFViewer.ScrollMode(rawValue: value) ?? .vertical)
            case "spreads": pdf.setSpreads(PDFViewer.Spreads(rawValue: value) ?? .none)
            case "tool": pdf.setTool(value == "hand" ? .hand : .select)
            case "select": pdf.selectedPages = Set(PageRanges.parse(value, count: pdf.pageCount) ?? [])
            case "form":
                // pdf form — the form's fields (value, and where they are in the window), and
                // whether it counts as filled in; pdf form file — the file Save / Open in would use.
                if value == "file" {
                    pdf.withCurrentFile { file, written in
                        let values = PDFDocument(url: file).map { PDFViewer.formValues(of: $0) } ?? []
                        log("pdf form file=\(file.path) written=\(written) values=\(values)")
                    }
                    break
                }
                var fields: [String] = []
                if let document = pdf.document {
                    for index in 0..<document.pageCount {
                        guard let page = document.page(at: index) else { continue }
                        for a in page.annotations where a.type == "Widget" {
                            let inView = pdf.view.convert(a.bounds, from: page)
                            let inWindow = pdf.view.convert(inView, to: nil)
                            fields.append("\(a.fieldName ?? "-")=\(a.widgetStringValue ?? "")|\(a.buttonWidgetState.rawValue) at \(Int(inWindow.midX)),\(Int(inWindow.midY))")
                        }
                    }
                }
                log("pdf form changed=\(pdf.formChanged) editing=\(pdf.view.isEditingField) \(fields)")
            case "save": pdf.saveCopy()
            // Markup: pdf markup on|off, pdf markupmenu, pdf style <highlight|underline|strikeOut>,
            // pdf color <yellow|green|blue|pink|purple>, pdf selecttext <text>, pdf mark <text>
            // (selects its first match and marks it, as the tool does), pdf marks, pdf clickmark <n>
            // (a click on the nth mark with the tool on), pdf menu <n> (the right-click menu there),
            // pdf undo|redo|changes|savechanges, pdf printto <path>
            case "markup": pdf.setTool(value == "off" ? .select : .markup)
            case "markupmenu": pdf.dropdown = .markup
            case "style": pdf.markupStyle = MarkupStyle(rawValue: value) ?? .highlight
            case "color": pdf.markupColor = MarkupColor(rawValue: value) ?? .yellow
            case "selecttext", "mark":
                // Looked for in each page's text (`findString` would also feed the find bar's highlights).
                let document = pdf.document
                let found = (0..<(document?.pageCount ?? 0)).lazy.compactMap { index -> PDFSelection? in
                    guard let page = document?.page(at: index), let text = page.string,
                          let range = text.range(of: value, options: .caseInsensitive) else { return nil }
                    return page.selection(for: NSRange(range, in: text))
                }.first
                if let found { pdf.view.setCurrentSelection(found, animate: false) }
                if words.first == "mark" { pdf.markSelection() }
                log("pdf \(words.first!) \(found == nil ? "not found" : "done") marks=\(pdf.allMarks().count) edits=\(pdf.edits)")
            case "marks":
                let marks = pdf.allMarks().map { mark -> String in
                    let page = mark.page.flatMap { pdf.document?.index(for: $0) } ?? -1
                    return "\(mark.type ?? "-")@p\(page + 1) \(mark.color.usingColorSpace(.sRGB).map { String(format: "#%02X%02X%02X", Int($0.redComponent * 255), Int($0.greenComponent * 255), Int($0.blueComponent * 255)) } ?? "-") quads=\((mark.quadrilateralPoints ?? []).count / 4) \(Int(mark.bounds.minX)),\(Int(mark.bounds.minY)) \(Int(mark.bounds.width))x\(Int(mark.bounds.height))"
                }
                log("pdf marks \(marks)")
            case "clickmark", "menu":
                let marks = pdf.allMarks()
                let index = (Int(value) ?? 1) - 1
                guard marks.indices.contains(index), let page = marks[index].page else { log("pdf \(words[0]): no mark \(value)"); break }
                let mark = marks[index]
                let quads = (mark.quadrilateralPoints ?? []).map(\.pointValue)
                let onPage = quads.count >= 4
                    ? NSPoint(x: mark.bounds.minX + (quads[0].x + quads[3].x) / 2, y: mark.bounds.minY + (quads[0].y + quads[3].y) / 2)
                    : NSPoint(x: mark.bounds.midX, y: mark.bounds.midY)
                let point = pdf.view.convert(onPage, from: page)
                if words[0] == "clickmark" {
                    let hit = pdf.mark(atViewPoint: point)
                    if pdf.tool == .markup, let hit { pdf.removeMark(hit) }
                    log("pdf clickmark hit=\(hit === mark) marks=\(pdf.allMarks().count) edits=\(pdf.edits)")
                } else if let event = NSEvent.mouseEvent(
                    with: .rightMouseDown, location: pdf.view.convert(point, to: nil), modifierFlags: [], timestamp: 0,
                    windowNumber: pdf.view.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
                ) {
                    log("pdf menu \(pdf.view.menu(for: event)?.items.map { $0.isSeparatorItem ? "—" : "\($0.title)|\($0.action.map(NSStringFromSelector) ?? "-")|\($0.view.map { "\(type(of: $0))" } ?? "")" } ?? [])")
                }
            case "drag", "clickon":
                // pdf drag <text> — a real mouse drag across that text (as the user selects it);
                // pdf clickon <text> — a real click on its middle.
                let document = pdf.document
                let found = (0..<(document?.pageCount ?? 0)).lazy.compactMap { index -> (PDFPage, NSRange)? in
                    guard let page = document?.page(at: index), let text = page.string,
                          let range = text.range(of: value, options: .caseInsensitive) else { return nil }
                    return (page, NSRange(range, in: text))
                }.first
                guard let (page, range) = found, let window = pdf.view.window else { log("pdf \(words[0]): not found"); break }
                func point(_ index: Int) -> NSPoint {
                    let r = page.characterBounds(at: index)
                    return pdf.view.convert(pdf.view.convert(NSPoint(x: r.midX, y: r.midY), from: page), to: nil)
                }
                let start = words[0] == "drag" ? point(range.location) : {
                    let a = point(range.location), b = point(NSMaxRange(range) - 1)
                    return NSPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
                }()
                let end = words[0] == "drag" ? point(NSMaxRange(range) - 1) : start
                func event(_ type: NSEvent.EventType, _ at: NSPoint) -> NSEvent? {
                    NSEvent.mouseEvent(with: type, location: at, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                       windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
                }
                // The rest go in the queue first: PDFKit may follow the press itself.
                if words[0] == "drag" {
                    for step in 1...6 {
                        let t = CGFloat(step) / 6
                        if let e = event(.leftMouseDragged, NSPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)) { NSApp.postEvent(e, atStart: false) }
                    }
                }
                if let up = event(.leftMouseUp, end) { NSApp.postEvent(up, atStart: false) }
                // Straight to the PDF view: a window in the background (as in a script) takes a
                // click only as bringing it forward.
                if let down = event(.leftMouseDown, start) { pdf.view.mouseDown(with: down) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    log("pdf \(words[0]) \(value): selection=\(pdf.view.currentSelection?.string ?? "-") marks=\(pdf.allMarks().count) edits=\(pdf.edits)")
                }
            // Notes: pdf notetool on|off, pdf note <x> <y> <text> (page 1, page points, top left),
            // pdf notes, pdf editnote <n> <text>, pdf deletenote <n>, pdf clicknote <n> (a click on
            // it: the edit card), pdf addnoteat <x> <y> (a click there with the note tool: the add card)
            case "notetool": pdf.setTool(value == "off" ? .select : .note)
            case "note", "addnoteat":
                let parts = value.split(separator: " ", maxSplits: 2).map(String.init)
                guard parts.count >= 2, let x = Double(parts[0]), let y = Double(parts[1]),
                      let page = pdf.document?.page(at: pdf.pageIndex) else { log("pdf \(words[0]): bad arguments"); break }
                if words[0] == "note" {
                    pdf.addNote(parts.count > 2 ? parts[2] : "Note", at: CGPoint(x: x, y: y), on: page)
                } else if let window = pdf.view.window, let down = NSEvent.mouseEvent(
                    with: .leftMouseDown, location: pdf.view.convert(pdf.view.convert(CGPoint(x: x, y: y), from: page), to: nil),
                    modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
                ) {
                    pdf.view.mouseDown(with: down)
                }
                log("pdf \(words[0]) notes=\(pdf.allNotes().count) edits=\(pdf.edits)")
            case "layerscale":
                // pdf layerscale — the pixels per point of PDFKit's annotation layers (see `sharpenAnnotations`).
                var found: [String] = []
                func visit(_ layer: CALayer) {
                    if NSStringFromClass(type(of: layer)).hasSuffix("AnnotationEffect") {
                        found.append("\(Int(layer.frame.minX)),\(Int(layer.frame.minY)) \(Int(layer.bounds.width))x\(Int(layer.bounds.height)) @\(String(format: "%.2f", layer.contentsScale))")
                    }
                    layer.sublayers?.forEach(visit)
                }
                if let root = pdf.view.documentView?.layer { visit(root) }
                log("pdf layerscale zoom=\(String(format: "%.2f", pdf.view.scaleFactor)) \(found)")
            case "notes":
                log("pdf notes \(pdf.allNotes().map { "\($0.type ?? "-")@p\(($0.page.flatMap { pdf.document?.index(for: $0) } ?? -1) + 1) \"\($0.contents ?? "")\" \(Int($0.bounds.minX)),\(Int($0.bounds.minY)) \(Int($0.bounds.width))x\(Int($0.bounds.height))" })")
            case "editnote", "deletenote", "clicknote":
                let parts = value.split(separator: " ", maxSplits: 1).map(String.init)
                let notes = pdf.allNotes()
                guard let n = parts.first.flatMap(Int.init), notes.indices.contains(n - 1) else { log("pdf \(words[0]): no such note"); break }
                let note = notes[n - 1]
                switch words[0] {
                case "editnote": pdf.setNote(note, text: parts.count > 1 ? parts[1] : "")
                case "deletenote": pdf.removeNote(note)
                default:
                    if let page = note.page, let window = pdf.view.window, let down = NSEvent.mouseEvent(
                        with: .leftMouseDown, location: pdf.view.convert(pdf.view.convert(CGPoint(x: note.bounds.midX, y: note.bounds.midY), from: page), to: nil),
                        modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
                    ) {
                        pdf.view.mouseDown(with: down)
                    }
                }
                log("pdf \(words[0]) notes=\(pdf.allNotes().count) edits=\(pdf.edits)")
            // Signatures: pdf sigmenu, pdf sigdraw (the drawing card), pdf sigtest (a made-up
            // signature, saved and placed), pdf sigplace (the saved one), pdf sigs,
            // pdf sigdrag <n> <dx> <dy> [corner] (a real drag of it, in view points), pdf sigforget
            case "sigmenu": pdf.dropdown = .signature
            case "sigdraw": pdf.drawSignature()
            case "sigtest":
                let pad = SignaturePadModel()
                pad.strokes = [(0...40).map { i in CGPoint(x: 30 + Double(i) * 7, y: 80 - 30 * sin(Double(i) / 4)) },
                               [CGPoint(x: 60, y: 100), CGPoint(x: 280, y: 95)]]
                if let image = pad.image().flatMap(PDFSignature.normalized) {
                    SavedSignature.save(image)
                    pdf.whenMarkingAllowed { pdf.placeSignature(image) }
                }
                log("pdf sigtest saved=\(SavedSignature.exists) sigs=\(pdf.allSignatures().count) edits=\(pdf.edits)")
            case "sigplace":
                if let image = SavedSignature.load() { pdf.whenMarkingAllowed { pdf.placeSignature(image) } }
                log("pdf sigplace saved=\(SavedSignature.exists) sigs=\(pdf.allSignatures().count)")
            case "sigforget":
                SavedSignature.delete()
                log("pdf sigforget saved=\(SavedSignature.exists)")
            case "sigs":
                log("pdf sigs saved=\(SavedSignature.exists) \(pdf.allSignatures().map { "\($0.type ?? "-")@p\(($0.page.flatMap { pdf.document?.index(for: $0) } ?? -1) + 1) \(Int($0.bounds.minX)),\(Int($0.bounds.minY)) \(Int($0.bounds.width))x\(Int($0.bounds.height))" })")
            case "sigdrag":
                let parts = value.split(separator: " ").map(String.init)
                let sigs = pdf.allSignatures()
                guard parts.count >= 3, let n = Int(parts[0]), sigs.indices.contains(n - 1), let page = sigs[n - 1].page,
                      let dx = Double(parts[1]), let dy = Double(parts[2]), let window = pdf.view.window else { log("pdf sigdrag: bad arguments"); break }
                let b = sigs[n - 1].bounds
                let onPage = parts.count > 3 ? CGPoint(x: b.maxX - 1, y: b.minY + 1) : CGPoint(x: b.midX, y: b.midY)
                let start = pdf.view.convert(pdf.view.convert(onPage, from: page), to: nil)
                func event(_ type: NSEvent.EventType, _ at: NSPoint) -> NSEvent? {
                    NSEvent.mouseEvent(with: type, location: at, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                       context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
                }
                let end = NSPoint(x: start.x + dx, y: start.y + dy)
                if let e = event(.leftMouseDown, start) { pdf.view.mouseDown(with: e) }
                if let e = event(.leftMouseDragged, NSPoint(x: start.x + dx / 2, y: start.y + dy / 2)) { pdf.view.mouseDragged(with: e) }
                if let e = event(.leftMouseDragged, end) { pdf.view.mouseDragged(with: e) }
                if let e = event(.leftMouseUp, end) { pdf.view.mouseUp(with: e) }
                log("pdf sigdrag \(Int(sigs[n - 1].bounds.minX)),\(Int(sigs[n - 1].bounds.minY)) \(Int(sigs[n - 1].bounds.width))x\(Int(sigs[n - 1].bounds.height)) undo=\(pdf.marks.undoActionName) edits=\(pdf.edits)")
            case "undo": pdf.undoMark(); log("pdf undo marks=\(pdf.allMarks().count) edits=\(pdf.edits)")
            case "redo": pdf.redoMark(); log("pdf redo marks=\(pdf.allMarks().count) edits=\(pdf.edits)")
            case "changes":
                log("pdf changes unsaved=\(pdf.hasUnsavedChanges) edits=\(pdf.edits) saved=\(pdf.savedEdits) undo=\(pdf.marks.undoActionName) canUndo=\(pdf.marks.canUndo) tool=\(pdf.tool) signed=\(pdf.isSigned)")
            case "savechanges":
                pdf.saveChanges { ok in log("pdf savechanges ok=\(ok) unsaved=\(pdf.hasUnsavedChanges) marks=\(pdf.allMarks().count) file=\(pdf.fileURL?.path ?? "-")") }
            case "printto":
                pdf.print(toPDF: URL(fileURLWithPath: value))
                log("pdf printto \(value) exists=\(FileManager.default.fileExists(atPath: value))")
            case "fill":
                // pdf fill <field>=<text> — as if typed into that form field.
                let parts = value.split(separator: "=", maxSplits: 1).map(String.init)
                pdf.willInteract()
                let field = (0..<(pdf.document?.pageCount ?? 0)).lazy
                    .flatMap { pdf.document?.page(at: $0)?.annotations ?? [] }
                    .first { $0.fieldName == parts.first }
                field?.widgetStringValue = parts.count > 1 ? parts[1] : ""
                log("pdf fill \(field == nil ? "no such field" : "done") changed=\(pdf.formChanged)")
            case "find":
                state.findVisible = true
                pdf.find(value)
            case "zoom":
                switch value {
                case "fit": pdf.setZoom(.pageFit)
                case "width": pdf.setZoom(.pageWidth)
                case "auto": pdf.setZoom(.auto)
                default: pdf.setZoom(.custom, scale: CGFloat(Double(value) ?? 1))
                }
            default:
                let tab = state.selectedTab
                let list = tab?.webView?.backForwardList
                log("pdf phase=\(pdf.phase) url=\(pdf.url.absoluteString) title=\(pdf.displayTitle) pages=\(pdf.pageCount) page=\(pdf.pageIndex + 1) "
                    + "zoom=\(pdf.zoomLabel) mode=\(pdf.zoomMode) matches=\(pdf.matchCount) file=\(pdf.fileURL?.path ?? "-") "
                    + "tabURL=\(tab?.url?.absoluteString ?? "-") webURL=\(tab?.webView?.url?.absoluteString ?? "-") "
                    + "back=\(list?.backList.map(\.url.absoluteString) ?? []) forward=\(list?.forwardList.map(\.url.absoluteString) ?? []) "
                    + "firstResponder=\(String(describing: state.window?.firstResponder.map { type(of: $0) }))")
            }
        case "image":
            // image [info], image zoom <fit|fill|n>, image tool <picker|text|none>, image pick <x> <y>,
            // image inspector [on|off], image rotate [left], image flip [v], image grid, image play|pause,
            // image frame <n>, image markup, image crop <x> <y> <w> <h>, image zoommenu|save|more|close,
            // image key <chars>, image lens, image appearance light|dark, image print <pdf path>
            // (prints to that file without the print panel)
            let words = argument.split(separator: " ").map(String.init)
            let value = words.count > 1 ? words[1] : ""
            guard let pdf = state.selectedTab?.pdf, let image = pdf.image else {
                log("image: no image showing url=\(state.selectedTab?.url?.absoluteString ?? "-")")
                break
            }
            switch words.first ?? "info" {
            case "zoom":
                switch value {
                case "fit": image.setZoom(.fit)
                case "fill": image.setZoom(.fill)
                default: image.setZoom(.custom, scale: CGFloat(Double(value) ?? 1))
                }
            case "tool": image.setTool(value == "picker" ? .picker : value == "text" ? .liveText : .none)
            case "pick":
                if words.count > 2, let x = Double(words[1]), let y = Double(words[2]) { image.pick(at: CGPoint(x: x, y: y)) }
            case "inspector": image.inspectorVisible = value != "off"
            case "rotate": image.rotate(clockwise: value != "left")
            case "flip": image.flip(horizontal: value != "v")
            case "grid": image.transparencyGrid.toggle()
            case "play": image.play()
            case "pause": image.pause()
            case "frame": image.seek(to: (Int(value) ?? 1) - 1)
            case "markup": image.markup()
            case "crop":
                if words.count > 4, let x = Double(words[1]), let y = Double(words[2]), let w = Double(words[3]), let h = Double(words[4]) {
                    state.screenshot?.crop = CGRect(x: x, y: y, width: w, height: h)
                    state.screenshot?.cropping = true
                }
            case "zoommenu": image.dropdown = .zoom
            case "save": image.dropdown = .save
            case "more": image.dropdown = .more
            case "close": image.dropdown = nil
            case "lens": image.searchWithGoogleLens()
            case "print":
                let started = Date()
                image.print(toPDF: URL(fileURLWithPath: value))
                log("image print returned after \(Int(Date().timeIntervalSince(started) * 1000)) ms")
            case "appearance": AppSettings.shared.theme.appearance = value == "light" ? .light : .dark
            case "key":
                for ch in value {
                    if let event = NSEvent.keyEvent(
                        with: .keyDown, location: .zero, modifierFlags: ch.isUppercase ? [.shift] : [], timestamp: 0,
                        windowNumber: state.window?.windowNumber ?? 0, context: nil, characters: String(ch),
                        charactersIgnoringModifiers: String(ch), isARepeat: false, keyCode: 0
                    ) { _ = image.handleKey(event) }
                }
            default:
                let info = image.info
                log("image phase=\(pdf.phase) title=\(pdf.displayTitle) size=\(info?.dimensions ?? "-") format=\(info?.formatName ?? "-") "
                    + "alpha=\(info?.hasAlpha ?? false) frames=\(image.frameCount) frame=\(image.frameIndex + 1) playing=\(image.playing) "
                    + "zoom=\(image.zoomLabel) mode=\(image.zoomMode) fit=\(image.fitScale) viewport=\(String(describing: image.viewport)) "
                    + "turns=\(image.orientation.quarterTurns) tool=\(image.tool) liveText=\(image.liveText) "
                    + "sample=\(image.sample.map { "\($0.hex)@\($0.x),\($0.y)" } ?? "-") chrome=\(image.chromeVisible) "
                    + "colors=\(image.appearance?.keyColors.map(\.hex) ?? []) edge=\(image.appearance?.edgeLuminance ?? -1) "
                    + "backdrop=\(image.backdrop != nil) favicon=\(state.selectedTab?.favicon === pdf.favicon) "
                    + "firstResponder=\(String(describing: state.window?.firstResponder.map { type(of: $0) }))")
            }
        case "taskmanager":
            AppDelegate.shared?.showTaskManager()
        case "dockmenu":
            // dockmenu — logs the Dock icon's menu; dockmenu <title> — picks that item (in it or in
            // its Recently Closed submenu).
            MainActor.assumeIsolated {
                let menu = DockMenu.shared.make()
                let items = (menu?.items ?? []) + (menu?.items.compactMap(\.submenu).flatMap(\.items) ?? [])
                if argument.isEmpty {
                    log("dockmenu \(menu?.items.map { $0.isSeparatorItem ? "—" : $0.title + ($0.state == .on ? " ✓" : "") + ($0.submenu.map { " [\($0.items.map(\.title).joined(separator: ", "))]" } ?? "") } ?? ["none"])")
                } else if let item = items.first(where: { $0.title == argument && $0.submenu == nil }), let action = item.action {
                    NSApp.sendAction(action, to: item.target, from: item)
                } else {
                    log("dockmenu: no item \(argument)")
                }
            }
        case "crashes":
            // crashes — logs Tuff's crash reports and the newest one's text; crashes check — the
            // after-launch check; crashes view — the newest in its card; crashes issue — its GitHub link.
            let reports = CrashReports.load()
            switch argument {
            case "check": CrashReports.checkAfterLaunch()
            case "view":
                if let report = reports.first { MainActor.assumeIsolated { CrashReports.present(report, host: .browser) } }
            case "issue": log("crashes issue \(reports.first.flatMap(CrashReports.issueURL(for:))?.absoluteString ?? "none")")
            default:
                log("crashes \(reports.map { "\($0.id): \($0.summary)" })")
                if let report = reports.first { log("crashes newest:\n\(report.text)") }
            }
        case "shortcuts":
            // shortcuts list | set <id> <[cmd+][shift+][opt+][ctrl+]key> | clear <id> | reset — Settings →
            // Shortcuts without the recorder (`id` is MenuShortcuts' "newTab:", "selectTabByNumber:#3"…).
            let words = argument.split(separator: " ").map(String.init)
            var table = MenuShortcuts.table
            switch words.first ?? "" {
            case "set" where words.count == 3:
                var flags: NSEvent.ModifierFlags = []
                let parts = words[2].split(separator: "+").map(String.init)
                for part in parts.dropLast() {
                    switch part {
                    case "cmd": flags.insert(.command)
                    case "shift": flags.insert(.shift)
                    case "opt", "alt": flags.insert(.option)
                    case "ctrl": flags.insert(.control)
                    default: break
                    }
                }
                let combo = KeyCombo(key: parts.last ?? "", flags: flags)
                log("shortcuts set \(words[1]) \(combo.text) system=\(combo.systemUse ?? "-") owner=\(MenuShortcuts.command(using: combo, except: words[1])?.id ?? "-")")
                table.assign(combo, to: words[1])
                AppSettings.shared.shortcuts.overrides = table.overrides
            case "press" where words.count == 2:
                // shortcuts press <combo> — hands the key to the menu bar as AppKit would (works while
                // the app isn't frontmost, unlike `press`), and says whether a page could have taken it.
                var flags: NSEvent.ModifierFlags = []
                let parts = words[1].split(separator: "+").map(String.init)
                for part in parts.dropLast() {
                    switch part {
                    case "cmd": flags.insert(.command)
                    case "shift": flags.insert(.shift)
                    case "opt", "alt": flags.insert(.option)
                    case "ctrl": flags.insert(.control)
                    default: break
                    }
                }
                let key = parts.last ?? ""
                let letters = "asdfhgzxcv bqweryt123465=97-80]ou[ip lj'k;\\,/nm.\t"
                let code = letters.firstIndex(of: Character(key)).map { UInt16(letters.distance(from: letters.startIndex, to: $0)) } ?? 0
                // Made as the keyboard makes it, so the characters are the layout's.
                let cgEvent = CGEvent(keyboardEventSource: CGEventSource(stateID: .privateState), virtualKey: code, keyDown: true)
                var cgFlags: CGEventFlags = []
                if flags.contains(.command) { cgFlags.insert(.maskCommand) }
                if flags.contains(.shift) { cgFlags.insert(.maskShift) }
                if flags.contains(.option) { cgFlags.insert(.maskAlternate) }
                if flags.contains(.control) { cgFlags.insert(.maskControl) }
                cgEvent?.flags = cgFlags
                if let event = cgEvent.flatMap(NSEvent.init(cgEvent:)) {
                    let reserved = MenuShortcuts.isReserved(event, modifiers: flags)
                    var sent = "-"
                    let observer = NotificationCenter.default.addObserver(forName: NSMenu.didSendActionNotification, object: nil, queue: nil) { note in
                        sent = (note.userInfo?["MenuItem"] as? NSMenuItem)?.title ?? "?"
                    }
                    let used = NSApp.mainMenu?.performKeyEquivalent(with: event) ?? false
                    NotificationCenter.default.removeObserver(observer)
                    log("shortcuts press \(words[1]) reserved=\(reserved) menu=\(used) item=\(sent)")
                }
            case "record" where words.count == 2:
                // shortcuts record <id> — Settings → Shortcuts, recording that command's shortcut
                // (then `press` types one).
                ShortcutsPage.debugRecord = words[1]
                AppDelegate.shared?.showSettings(tab: .shortcuts)
            case "clear" where words.count == 2:
                table.assign(.none, to: words[1])
                AppSettings.shared.shortcuts.overrides = table.overrides
            case "reset":
                AppSettings.shared.shortcuts.overrides = [:]
            default:
                for command in MenuShortcuts.commands {
                    log("shortcut \(command.id) \(command.title) [\(MenuShortcuts.table.effective(command.id).map(\.text).joined(separator: " "))]\(MenuShortcuts.table.isChanged(command.id) ? " changed" : "")\(command.customizable ? "" : " fixed")")
                }
                log("shortcuts reserved \(MenuShortcuts.reserved.map(\.text).sorted().joined(separator: " "))")
            }
        case "settings":
            // settings <page> [origin|mod] — Websites opens on that site, Mods on that mod.
            let words = argument.split(separator: " ", maxSplits: 1).map(String.init)
            let tab = SettingsTab(rawValue: words.first ?? "") ?? .general
            let detail = words.count > 1 ? words[1] : nil
            AppDelegate.shared?.showSettings(
                tab: tab,
                site: tab == .mods ? nil : detail,
                mod: tab == .mods ? detail.flatMap(ModSection.init(rawValue:)) : nil
            )
        case "settingsquery", "settingsfind":
            // settingsquery <words> types into the Settings search field; settingsfind also
            // presses Return (opens the best result and scrolls to it).
            if SettingsWindowController.current == nil { AppDelegate.shared?.showSettings() }
            SettingsWindowController.current?.debugSearch(argument, open: name == "settingsfind")
        case "permreq":
            // permreq host — shows the camera / microphone card on the selected tab.
            if let tab = state.selectedTab {
                withAnimation(Motion.snappy) {
                    tab.permissionRequest = PermissionRequest(host: argument, kind: .cameraAndMicrophone) { granted, remember in
                        log("permreq answered granted=\(String(describing: granted)) remember=\(remember)")
                        if let granted {
                            let profileID = state.isPrivate ? state.bookmarksProfileID : state.currentProfile.id
                            SitePermissions.shared.record(origin: "https://" + argument, kind: .cameraAndMicrophone, granted: granted, remember: remember, profileID: profileID, incognito: state.isPrivate)
                        }
                    }
                }
            }
        case "permanswer":
            // permanswer yes|no|none — answers (and remembers) the permission card on the selected tab.
            let request = state.selectedTab?.permissionRequest
            log("permanswer \(request.map { "\($0.host) \($0.kind.rawValue)" } ?? "no request")")
            state.selectedTab?.resolvePermission(granted: argument == "none" ? nil : argument != "no", remember: true)
        case "preset":
            if let style = BackgroundStyle(rawValue: argument) { AppSettings.shared.theme.style = style }
        case "loadingbackdrop":
            // loadingbackdrop blank|clear|color|logoGlow|logoShimmer|logoFill|logoBreathe [#hex] — what a
            // page shows before it has drawn; with no argument, logs whether the selected tab is still waiting.
            let words = argument.split(separator: " ").map(String.init)
            if let backdrop = words.first.flatMap(LoadingBackdrop.init(rawValue:)) {
                AppSettings.shared.theme.loadingBackdrop = backdrop
                if words.count > 1 { AppSettings.shared.theme.loadingColorHex = words[1] }
            }
            log("loadingbackdrop \(AppSettings.shared.theme.loadingBackdrop.rawValue) waiting=\(state.selectedTab?.awaitingFirstPaint ?? false)")
        case "theme":
            // theme key=value, e.g. "theme grain=0.8"
            let pair = argument.split(separator: "=").map(String.init)
            if pair.count == 2, let value = Double(pair[1]) {
                switch pair[0] {
                case "grain": AppSettings.shared.theme.grain = value
                case "blur": AppSettings.shared.theme.blurRadius = value
                case "opacity": AppSettings.shared.theme.tintOpacity = value
                case "radius": AppSettings.shared.theme.cardRadius = value
                case "inset": AppSettings.shared.theme.cardInset = value
                default: break
                }
            }
        case "install":
            if let source = ExtensionManager.source(from: argument) { ExtensionManager.shared.install(source, confirm: false) }
        case "installask":
            // Like "install", but with the confirmation card.
            if let source = ExtensionManager.source(from: argument) { ExtensionManager.shared.install(source) }
        case "whatsnew":
            // whatsnew [<previous version>|done] — shows the upgrade card, as if coming from that version.
            if argument == "done" { WhatsNew.shared.dismiss() } else { WhatsNew.shared.show(from: argument.isEmpty ? nil : argument) }
        case "onboarding":
            // onboarding [next|back|done|<step>] — shows the welcome screen, or moves it on.
            let onboarding = Onboarding.shared
            switch argument {
            case "": onboarding.show()
            case "next": onboarding.next()
            case "back": onboarding.back()
            case "done": onboarding.finish()
            default:
                let step = Onboarding.Step.allCases.first { "\($0)".lowercased() == argument.lowercased() }
                if let step { onboarding.go(to: step) } else { log("onboarding: no step \(argument)") }
            }
        case "password":
            // password add <origin> <username> <password>; password list
            let words = argument.split(separator: " ").map(String.init)
            if words.first == "add", words.count == 4 {
                PasswordStore.shared.save(origin: words[1], username: words[2], password: words[3])
            } else {
                log("passwords \(PasswordStore.shared.logins.map { "\($0.origin) \($0.username) \($0.password)" })")
            }
        case "address":
            // address add <name|line1|line2|city|state|postal code|country|phone|email>; address list
            let profile = state.selectedTab?.passwordProfileID ?? state.profiles.first?.id
            if argument.hasPrefix("add "), let profile {
                let f = argument.dropFirst(4).components(separatedBy: "|") + Array(repeating: "", count: 9)
                AutofillStore.shared.save(SavedAddress(profile: profile, name: f[0], line1: f[1], line2: f[2], city: f[3], state: f[4],
                                                       postalCode: f[5], country: f[6], phone: f[7], email: f[8]))
            }
            if argument == "editor", let profile {
                // address editor — the add-an-address card, over the browser window.
                Task { @MainActor in await AddressEditor.edit(SavedAddress(profile: profile, name: "Ada Lovelace", line1: "12 Example Street"), host: .browser) }
            }
            log("addresses \(AutofillStore.shared.addresses.map { "\($0.title) / \($0.summary)" })")
        case "card":
            // card add <number> <MM/YY> <name>; card noauth — fills skip Touch ID from now on; card
            // list. Logs only brands and last four digits, never a number.
            let words = argument.split(separator: " ", maxSplits: 3).map(String.init)
            if words.first == "add", words.count >= 3, let profile = state.selectedTab?.passwordProfileID ?? state.profiles.first?.id,
               let date = CardNumber.parseExpiry(words[2]) {
                let saved = AutofillStore.shared.save(SavedCard(profile: profile, number: words[1], name: words.count > 3 ? words[3] : "",
                                                                expMonth: date.month, expYear: date.year))
                log("card saved=\(saved)")
            } else if words.first == "noauth" {
                CardAutofill.skipAuthenticationForTesting = true
            } else if words.first == "editor", let profile = state.selectedTab?.passwordProfileID ?? state.profiles.first?.id {
                // card editor — the add-a-card card, over the browser window.
                Task { @MainActor in await CardEditor.edit(nil, profile: profile, host: .browser) }
            }
            log("cards \(AutofillStore.shared.cards.map(\.label))")
        case "autofill":
            // autofill focus <css selector> — focuses that field in every frame, as a click would;
            // autofill pick <row> — picks a row of the address suggestions; autofill on|off; autofill — what they show.
            let words = argument.split(separator: " ", maxSplits: 1).map(String.init)
            if words.first == "on" || words.first == "off" {
                // autofill on|off — address autofill (the Me card stays off: no Contacts prompt).
                AppSettings.shared.privacy.contactsMeCard = false
                AppSettings.shared.privacy.contactAutofill = words.first == "on"
                break
            }
            guard let tab = state.selectedTab, let webView = tab.webView else { log("autofill: no page"); break }
            if words.first == "focus", words.count == 2 {
                let rest2 = rest
                webView.lastUserInteractionAt = ProcessInfo.processInfo.systemUptime
                webView.allFrames { frames in
                    let frames = frames ?? []
                    var left = frames.count
                    if left == 0 { run(rest2); return }
                    for frame in frames {
                        webView.callAsyncJavaScript("const el = document.querySelector(sel); if (el) el.focus(); return !!el",
                                                    arguments: ["sel": words[1]], in: frame, in: .page) { _ in
                            left -= 1
                            if left == 0 { DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { run(rest2) } }
                        }
                    }
                }
                return
            } else if words.first == "pick", words.count == 2, let row = Int(words[1]) {
                if tab.cardSuggestions != nil { tab.pickCardSuggestion(row) } else { tab.pickContactSuggestion(row) }
            }
            let contact = tab.contactSuggestions
            let card = tab.cardSuggestions
            log("autofill card=\(card.map { "\($0.field) to=\($0.siteName) page=\($0.pageName) crossSite=\($0.crossSite) cards=\($0.cards.map(\.label)) interactive=\($0.isInteractive)" } ?? "none")")
            log("autofill contact=\(contact.map { "\($0.field) sources=\($0.sources.map(\.title)) only=\($0.fieldValue ?? "-") interactive=\($0.isInteractive)" } ?? "none")")
        case "sync":
            // sync icloud|icloudoff|iclouddelete — syncing with iCloud: on, off here, and its data deleted;
            // sync bookmark <url>|send <url> — a bookmark made here, a page
            // sent to the first other device.
            // sync signin|fake|now|status|dump|sidebar|opentabs — Settings → Sync's sign-in tab,
            // signing in to scripts/fake-sync-server.py (TUFF_SYNC_SERVER), a sync, where sync is
            // at, this profile's bookmarks as a tree, the spaces / favourites, or turning on
            // sidebar sync's open tabs.
            MainActor.assumeIsolated {
                let sync = SyncManager.shared
                let words = argument.split(separator: " ").map(String.init)
                switch words.first ?? "" {
                case "icloud": SyncManager.icloud.turnOnCloud()
                case "icloudoff": SyncManager.icloud.signOut()
                case "iclouddelete":
                    Task { @MainActor in
                        do { try await SyncManager.icloud.deleteCloudData(); log("iCloud data deleted") } catch { log("iCloud delete failed \(error.localizedDescription)") }
                    }
                case "bookmark":
                    if let profile = state.profiles.first?.id, let address = words.last, let url = URL(string: address) {
                        BookmarkStore.shared.replaceAll(BookmarkStore.shared.items(for: profile) + [Bookmark(title: address, url: url)], profile: profile)
                    }
                case "send":
                    if let target = Sync.sendTargets.first, let address = words.last, let url = URL(string: address) { Sync.send(url, title: "", to: target) }
                case "signin": sync.beginSignIn()
                case "fake": sync.debugSignIn(syncKey: "dHVmZi1mYWtlLXN5bmMta2V5LWZvci10ZXN0aW5nLW9ubHktMDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYg")
                case "dump":
                    func lines(_ items: [Bookmark], _ depth: Int) -> [String] {
                        items.flatMap { [String(repeating: "  ", count: depth) + $0.displayTitle] + lines($0.children, depth + 1) }
                    }
                    let profile = Sync.lead.profileID ?? state.profiles.first?.id
                    log("bookmarks " + lines(profile.map { BookmarkStore.shared.items(for: $0) } ?? [], 0).joined(separator: " | "))
                case "now": Sync.managers.forEach { $0.syncNow() }
                case "opentabs": sync.includesOpenTabs = true
                case "sidebar":
                    func tab(_ t: Tab) -> String { (t.customTitle ?? t.homeURL?.host() ?? t.url?.host() ?? "?") }
                    for profile in state.profiles {
                        log("profile \(profile.name) favorites=\(profile.favorites.map(tab))")
                    }
                    for space in state.spaces {
                        let profile = state.profiles.first { $0.id == space.profileID }?.name ?? "?"
                        func formatPinned(_ item: PinnedItem) -> String {
                            switch item {
                            case .tab(let t): tab(t)
                            case .folder(let f): "[\(f.name): \(f.items.map(formatPinned).joined(separator: ", "))]"
                            }
                        }
                        let pinned = space.pinnedItems.map(formatPinned)
                        log("space \(space.name) (\(profile), \(space.icon), \(space.colorHex)) pinned=\(pinned) tabs=\(space.tabs.map(tab))")
                    }
                default:
for (name, sync) in [("mozilla", sync), ("icloud", SyncManager.icloud)] {
                        log("sync \(name) signedIn=\(sync.isSignedIn) status=\(sync.status) last=\(sync.lastSynced.map { "\($0)" } ?? "-") passwordsWait=\(sync.waitingForPasswordsKey)")
                    }
                    log("sync devices=\(Sync.devices.map { "\($0.name):\($0.tabs.map(\.url.absoluteString))" }) targets=\(Sync.sendTargets.map { "\($0.name) \($0.store)" })")
                }
            }
        case "backup":
            // backup <path> [password] — writes a backup of everything; "restore <path> [password]"
            // stages one for the next launch and quits (a relaunch would lose TUFF_DATA_DIR).
            let words = argument.split(separator: " ").map(String.init)
            guard let path = words.first else { break }
            let password = words.dropFirst().first
            Task { @MainActor in
                do {
                    try await BackupBuilder.create(
                        items: Set(BackupItem.allCases), to: URL(fileURLWithPath: path),
                        password: password, allowUnencryptedSensitive: true
                    )
                    log("backup written \(path)")
                } catch {
                    log("backup failed \(error.localizedDescription)")
                }
            }
        case "restore":
            let words = argument.split(separator: " ").map(String.init)
            guard let path = words.first else { break }
            let password = words.dropFirst().first
            Task { @MainActor in
                do {
                    let backup = try await BackupReader.open(URL(fileURLWithPath: path), password: password)
                    log("restore opened \(backup.manifest.items.map(\.rawValue)) \(backup.manifest.summaries)")
                    defer { backup.discard() }
                    let items = Set(backup.manifest.items)
                    let mapping = BackupRestore.missingProfiles(in: backup, restoring: items)
                    guard try await BackupRestore.stage(backup, items: items, approved: mapping) else { return }
                    AppDelegate.shared?.quitWithoutAsking()
                } catch {
                    log("restore failed \(error.localizedDescription)")
                }
            }
        case "prompt":
            // prompt yes|no|alt|tick — answers the card on screen (alt: its second way to say yes; tick: only ticks its checkbox).
            if argument == "tick" {
                MainActor.assumeIsolated { if let id = PromptPresenter.currentID { PromptPresenter.update(id) { $0.checked = true } } }
                break
            }
            log("prompt \(state.prompt?.title ?? "-") items=\(state.prompt?.items.map(\.text) ?? []) note=\(state.prompt?.note != nil)")
            MainActor.assumeIsolated {
                if argument == "alt" { PromptPresenter.resolve(false, alternate: true) } else { PromptPresenter.resolve(argument != "no") }
            }
        case "choose":
            // choose <n> — picks the nth row of the card on screen (then `prompt yes`).
            MainActor.assumeIsolated {
                let choices = state.prompt?.choices ?? []
                log("choose \(choices.map { [$0.title, $0.subtitle].compactMap { $0 }.joined(separator: " · ") })")
                if let index = Int(argument), choices.indices.contains(index - 1) { state.prompt?.selectedChoiceID = choices[index - 1].id }
            }
        case "snapview":
            // snapview <path> [settings] — draws the window's views without screen capture (works
            // without Screen Recording permission; blur and web content come out blank).
            let words = argument.split(separator: " ").map(String.init)
            let window = words.contains("settings") ? AppDelegate.shared?.visibleSettingsWindow : state.window
            if let path = words.first, let view = window?.contentView?.superview ?? window?.contentView,
               let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                view.cacheDisplay(in: view.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                log("snapview \(path)")
            }
        case "askquit":
            // Quit as ⌘Q would, with the confirmation card (answer with "prompt yes|no").
            AppDelegate.confirmQuitInTests = true
            AppSettings.shared.behavior.confirmQuit = true
            NSApp.terminate(nil)
        case "alert", "confirm", "jsprompt":
            // Runs a page dialog in the selected tab and logs what the page got back.
            let call = name == "alert" ? "alert" : name == "confirm" ? "confirm" : "prompt"
            let js = "String(\(call)(\(String(reflecting: argument)), 'default text'))"
            state.selectedTab?.webView?.evaluateJavaScript(js) { value, error in
                log("\(name) -> \(value.map { "\($0)" } ?? "error \(error?.localizedDescription ?? "")")")
            }
        case "spaces":
            log("spaces " + state.spaces.map(\.name).joined(separator: ","))
        case "deletespace":
            // deletespace <index> [settings] — asks to delete a space (answer with "prompt yes|no").
            let words = argument.split(separator: " ")
            if let index = words.first.flatMap({ Int($0) }), state.spaces.indices.contains(index) {
                state.confirmDelete(state.spaces[index], from: words.contains("settings") ? .settings : .browser)
            }
        case "installfile":
            ExtensionManager.shared.install(.archive(URL(fileURLWithPath: argument)), confirm: false)
        case "installdir":
            ExtensionManager.shared.install(.folder(URL(fileURLWithPath: argument, isDirectory: true)), confirm: false)
        case "installdirask":
            ExtensionManager.shared.install(.folder(URL(fileURLWithPath: argument, isDirectory: true)))
        case "offerupdate":
            // offerupdate <version> — offers the first extension an update (runtime.onUpdateAvailable).
            MainActor.assumeIsolated {
                if let record = ExtensionManager.shared.records.first {
                    log("offerupdate waits=\(ExtensionManager.shared.offerUpdate(record, version: argument))")
                }
            }
        case "exticon":
            // exticon <path> — writes the first extension action's icon for the selected tab as a PNG.
            let icon = ExtensionManager.shared.actions(for: state.selectedTab).first?.icon
            if let png = icon?.pngData { try? png.write(to: URL(fileURLWithPath: argument)) }
            log("exticon \(icon.map { "\($0.size)" } ?? "nil") -> \(argument)")
        case "extmenu":
            // extmenu <action index> — shows that extension button's menu as Tuff's card and logs it.
            let actions = ExtensionManager.shared.actions(for: state.selectedTab)
            guard let i = Int(argument), actions.indices.contains(i) else { log("extmenu: no action"); break }
            func describe(_ items: [NSMenuItem]) -> String {
                items.filter { !$0.isSeparatorItem }.map {
                    ($0.state == .on ? "*" : "") + $0.title + ($0.submenu.map { " [" + describe($0.items) + "]" } ?? "")
                }.joined(separator: ", ")
            }
            MainActor.assumeIsolated {
                let items = SidebarMenus.extensionAction(actions[i], state: state, extensions: .shared)
                log("extmenu " + describe(items))
                PageContextMenu.present(TuffMenuItem.menu(items), at: CGPoint(x: 140, y: 120), in: state, nativeAllowed: false)
            }
        case "extmenuopen":
            // extmenuopen <title> — opens that submenu of the card on screen.
            if let card = state.pageContextMenu, let item = card.items.items.first(where: { $0.title == argument }) {
                card.open(item, at: 0)
            } else {
                log("extmenuopen: no \(argument)")
            }
        case "extmenupick":
            // extmenupick <action index> <title> — runs a row (at any depth) of that button's menu.
            let words = argument.split(separator: " ", maxSplits: 1).map(String.init)
            let actions = ExtensionManager.shared.actions(for: state.selectedTab)
            guard words.count == 2, let i = Int(words[0]), actions.indices.contains(i) else { log("extmenupick: no action"); break }
            func find(_ items: [NSMenuItem]) -> TuffMenuItem? {
                for item in items {
                    if item.title == words[1], let tuff = item as? TuffMenuItem, tuff.handler != nil { return tuff }
                    if let found = find(item.submenu?.items ?? []) { return found }
                }
                return nil
            }
            MainActor.assumeIsolated {
                let row = find(SidebarMenus.extensionAction(actions[i], state: state, extensions: .shared))
                log("extmenupick \(words[1]) found=\(row != nil)")
                state.pageContextMenu?.close()
                row?.handler?()
            }
        case "extsites":
            // extsites — each extension's site access and what WebKit has granted it.
            for record in ExtensionManager.shared.records {
                let granted = ExtensionManager.shared.contexts[record.id].map { $0.grantedPermissionMatchPatterns.keys.map(\.string).sorted() } ?? []
                log("extsites \(record.name) access=\(record.access.rawValue) sites=\(record.allowedSites ?? []) granted=\(granted)")
            }
        case "appearance":
            // appearance light|dark|auto
            AppSettings.shared.theme.appearance = argument == "light" ? .light : argument == "dark" ? .dark : .auto
        case "extdetail":
            // extdetail <index> — opens Settings → Extensions on that extension's page.
            let records = ExtensionManager.shared.records
            if let i = Int(argument), records.indices.contains(i) { ExtensionsPage.debugDetailID = records[i].id }
            AppDelegate.shared?.showSettings(tab: .extensions)
        case "extaction":
            let actions = ExtensionManager.shared.actions(for: state.selectedTab)
            log("actions: \(actions.map { "\($0.name) badge=\($0.badge) icon=\($0.icon != nil)" })")
            if let i = Int(argument), actions.indices.contains(i) { ExtensionManager.shared.performAction(id: actions[i].id) }
        case "panel":
            // panel <action index> | close | quit | last — opens / closes an extension side panel.
            let panels = SidePanelManager.shared
            if argument == "close" { panels.close() } else if argument == "quit" { panels.kept.first.map { panels.quit($0.extensionID) } } else if argument == "last" { panels.toggleLast() } else {
                let actions = ExtensionManager.shared.actions(for: state.selectedTab)
                if let i = Int(argument), actions.indices.contains(i) { panels.toggle(actions[i].id) }
            }
        case "panelframejs":
            // panelframejs <async function body> — runs in every subframe of the open side panel's page.
            let rest2 = rest
            guard let webView = SidePanelManager.shared.host?.webView else { log("panelframejs: no panel"); break }
            let selector = NSSelectorFromString("_frames:")
            typealias Frames = @convention(c) (AnyObject, Selector, @escaping @convention(block) (AnyObject?) -> Void) -> Void
            guard let method = class_getInstanceMethod(WKWebView.self, selector) else { log("panelframejs: no SPI"); break }
            unsafeBitCast(method_getImplementation(method), to: Frames.self)(webView, selector) { root in
                var infos: [WKFrameInfo] = []
                func walk(_ node: AnyObject?) {
                    guard let node else { return }
                    if let info = node.value(forKey: "info") as? WKFrameInfo, !info.isMainFrame { infos.append(info) }
                    for child in node.value(forKey: "childFrames") as? [AnyObject] ?? [] { walk(child) }
                }
                walk(root)
                var left = infos.count
                if left == 0 { log("panelframejs: no subframes"); run(rest2); return }
                for info in infos {
                    webView.callAsyncJavaScript(argument, arguments: [:], in: info, in: .page) { result in
                        log("panelframejs \(info.request.url?.absoluteString.prefix(60) ?? "-") => \(result)")
                        left -= 1
                        if left == 0 { run(rest2) }
                    }
                }
            }
            return
        case "cookies":
            // cookies <domain> — names and attributes (never values) of the current profile's cookies for a domain.
            let rest2 = rest
            BrowserState.shared.currentProfile.dataStore.httpCookieStore.getAllCookies { cookies in
                for c in cookies where c.domain.hasSuffix(argument) {
                    log("cookie \(c.domain) \(c.name) sameSite=\(c.sameSitePolicy?.rawValue ?? "none") secure=\(c.isSecure) httpOnly=\(c.isHTTPOnly) session=\(c.isSessionOnly) props=\(c.properties?.keys.map(\.rawValue).sorted() ?? [])")
                }
                run(rest2)
            }
            return
        case "panelinfo":
            let panels = SidePanelManager.shared
            if let config = panels.host?.webView.configuration {
                let sel = NSSelectorFromString("_shouldRelaxThirdPartyCookieBlocking")
                typealias GetBool = @convention(c) (AnyObject, Selector) -> Bool
                let relax = class_getInstanceMethod(WKWebViewConfiguration.self, sel).map { unsafeBitCast(method_getImplementation($0), to: GetBool.self)(config, sel) }
                log("panel relaxThirdPartyCookieBlocking=\(relax.map { "\($0)" } ?? "?") store=\(ObjectIdentifier(config.websiteDataStore)) website=\(ObjectIdentifier(DataStores.website)) profile=\(ObjectIdentifier(BrowserState.shared.currentProfile.dataStore))")
            }
            log("panel kept=\(panels.kept.map { "\($0.extensionID) visible=\($0.webView.window != nil)" }) working=\(panels.kept.map { panels.worksOutOfSight($0.extensionID) })")
            log("panel open=\(panels.openID ?? "-") showing=\(panels.isShowing) url=\(panels.host?.webView.url?.absoluteString ?? "-") available=\(panels.panelExtensionIDs) width=\(AppSettings.shared.general.sidePanelWidth)")
            for action in ExtensionManager.shared.actions(for: state.selectedTab) {
                log("panel action \(action.name) hasPanel=\(action.hasPanel) open=\(action.panelOpen)")
            }
        case "paneljs":
            // paneljs <async function body> — runs in the open side panel's page.
            let rest2 = rest
            guard let webView = (SidePanelManager.shared.host ?? SidePanelManager.shared.kept.first)?.webView else { log("paneljs: no panel"); break }
            webView.callAsyncJavaScript(argument, arguments: [:], in: nil, in: .page) { result in
                log("paneljs => \(result)")
                run(rest2)
            }
            return
        case "extreload":
            // extreload <index> [memory] — reloads that extension as Settings does, or as the
            // memory monitor recycles one (`memory`).
            let words = argument.split(separator: " ").map(String.init)
            let records = ExtensionManager.shared.records
            if let i = words.first.flatMap(Int.init), records.indices.contains(i) {
                if words.dropFirst().first == "memory" {
                    ExtensionManager.shared.recycleForMemory(id: records[i].id, footprintMB: 0)
                } else {
                    ExtensionManager.shared.reload(id: records[i].id)
                }
            }
        case "extensions":
            for record in ExtensionManager.shared.records {
                let context = ExtensionManager.shared.contexts[record.id]
                log("ext \(record.id) \(record.name) v\(record.version) enabled=\(record.enabled) loaded=\(context != nil) links=\(ExtensionManager.shared.linkSummary(record) ?? "all") error=\(record.lastError ?? "-") base=\(context?.baseURL.absoluteString ?? "-") errors=\(context?.errors.map(\.localizedDescription) ?? [])")
            }
        case "blocker":
            // blocker on|off|allow — switches the built-in blocker, or allows the selected site.
            var privacy = AppSettings.shared.privacy
            if argument == "on" || argument == "off" {
                privacy.blockAds = argument == "on"
                AppSettings.shared.privacy = privacy
            } else if argument == "allow", let host = state.selectedTab?.url?.host {
                ContentBlocker.shared.toggleAllowed(host: host, reloading: state.selectedTab)
            }
            log("blocker enabled=\(AppSettings.shared.privacy.blockAds) allowed=\(AppSettings.shared.privacy.adBlockAllowlist)")
        case "regional":
            // regional on|off <id> | status — a regional filter list (Settings → Privacy).
            let words = argument.split(separator: " ").map(String.init)
            var privacy = AppSettings.shared.privacy
            if words.count == 2 {
                privacy.regionalFilterLists.removeAll { $0 == words[1] }
                if words[0] == "on" { privacy.regionalFilterLists.append(words[1]) }
                AppSettings.shared.privacy = privacy
            }
            let status = RegionalListsStatus.shared
            log("regional on=\(AppSettings.shared.privacy.regionalFilterLists) building=\(status.building.sorted()) failed=\(status.failed.sorted()) records=\(ContentBlocker.shared.regionalRecords.mapValues(\.identifiers)) suggested=\(ContentBlocker.suggestedRegionalLists().map(\.id))")
        case "blockedcount":
            // blockedcount — requests blocked on the selected tab's page, and the time spent on WebKit's reports.
            log(String(format: "blockedcount tab=%d reports=%d reportTime=%.3fms", state.selectedTab?.blockedRequests ?? -1,
                       Tab.blockReports, Tab.blockReportTime * 1000))
        case "myfilters":
            // myfilters set <rules, lines split by \n> | status — the user's own rules (Settings → Privacy).
            let filters = UserFilters.shared
            if argument.hasPrefix("set ") {
                ContentBlocker.shared.applyUserFilters(String(argument.dropFirst(4)).replacingOccurrences(of: "\\n", with: "\n"))
            }
            let problems = filters.problems.map { "\($0.line): \($0.text) — \($0.reason)" }
            log("myfilters state=\(filters.state) rebuilding=\(filters.rebuildingForExceptions) exceptions=\(filters.appliedExceptions.debugDescription) problems=\(problems)")
        case "https":
            // https only|upgrade|off — "Always use secure connections", "Upgrade to HTTPS", or neither.
            // https status — what the selected tab shows. https proceed — its warning page's "Continue to Site".
            var privacy = AppSettings.shared.privacy
            switch argument {
            case "only", "upgrade", "off":
                privacy.httpsOnly = argument == "only"
                privacy.upgradeToHTTPS = argument != "off"
                AppSettings.shared.privacy = privacy
            case "proceed":
                state.selectedTab?.webView?.evaluateJavaScript("tuffHTTPS()")
            default:
                break
            }
            let tab = state.selectedTab
            log("https only=\(privacy.httpsOnly) upgrade=\(privacy.upgradeToHTTPS) url=\(tab?.webView?.url?.absoluteString ?? "-") warning=\(tab?.httpsWarningURL?.absoluteString ?? "-") title=\(tab?.webView?.title ?? "")")
        case "translate":
            // translate on|off|status — Translate Page / Show Original on the selected tab, or what it is doing.
            let tab = state.selectedTab
            if argument == "on" { Task { @MainActor in await tab?.translatePage() } }
            if argument == "off" { MainActor.assumeIsolated { tab?.showOriginal() } }
            let t = tab?.translation
            log("translate \(t.map { "\($0.sourceName)→\($0.targetName) \($0.phase)" } ?? "none") keep=\(tab?.keepTranslating.map { $0.source.minimalIdentifier } ?? "-") title=\(tab?.webView?.title ?? "")")
        case "passwords":
            // passwords — the saved logins (sites and usernames) and what the selected tab suggests.
            let suggestions = state.selectedTab?.passwordSuggestions
            log("passwords saved=\(PasswordStore.shared.logins.map { "\($0.origin) \($0.username)" }) never=\(PasswordStore.shared.never) suggestions=\(suggestions.map { "\($0.field.rawValue) \($0.logins.map(\.username)) strong=\($0.strongPassword != nil) highlighted=\(String(describing: $0.highlighted)) rect=\(String(describing: $0.rect))" } ?? "none")")
        case "popups":
            // popups — what the pop-up blocker stopped on the selected tab.
            let tab = state.selectedTab
            log("popups blocked=\(tab?.blockedPopups.map(\.absoluteString) ?? []) allowed=\(tab?.popupsAllowed ?? false)")
        case "historymenu":
            // historymenu — fills the History menu as if it opened, and logs its items.
            if let menu = NSApp.mainMenu?.item(withTitle: "History")?.submenu {
                HistoryMenuFiller.shared.populate(menu)
                let closed = menu.item(withTitle: "Recently Closed")?.submenu?.items.map(\.title) ?? []
                log("historymenu items=\(menu.items.map { $0.isSeparatorItem ? "—" : $0.title }) closed=\(closed)")
            }
        case "pasteandgo":
            // pasteandgo <text> — puts text on the clipboard and runs Paste and Go.
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(argument, forType: .string)
            state.pasteAndGo()
        case "fsbanner":
            log("fsbanner \(FullScreenBanner.shared.debugState)")
        case "inspect":
            // inspect — opens Web Inspector for the selected tab (private _WKInspector.show).
            if let inspector = state.selectedTab?.webView?.value(forKey: "_inspector") as? NSObject,
               inspector.responds(to: NSSelectorFromString("show")) {
                inspector.perform(NSSelectorFromString("show"))
                log("inspect: shown")
            } else {
                log("inspect: no inspector")
            }
        case "capture":
            // capture — the selected tab's camera / microphone / full-screen state.
            let tab = state.selectedTab
            log("capture camera=\(tab?.cameraInUse ?? false) mic=\(tab?.microphoneInUse ?? false) fullscreen=\(tab?.isFullScreen ?? false)")
        case "gpc":
            // gpc on|off — Settings → Privacy & Security → Global Privacy Control.
            AppSettings.shared.privacy.globalPrivacyControl = argument == "on"
            log("gpc \(AppSettings.shared.privacy.globalPrivacyControl)")
        case "js":
            let rest2 = rest
            state.selectedTab?.webView?.evaluateJavaScript(argument) { result, error in
                log("js \(argument.prefix(60)) => \(result.map { "\($0)" } ?? "nil") \(error.map { "ERR \($0.localizedDescription)" } ?? "")")
                run(rest2)
            }
            return
        case "speechmic":
            // speechmic [uid,uid,system…] — sets the speech-to-text microphone order (Settings →
            // Websites → Speech to text), then logs the microphones and the one that would be used.
            if !argument.isEmpty {
                AppSettings.shared.privacy.speechMicrophones = argument.split(separator: ",").map {
                    $0 == SpeechMicrophone.systemID ? .system : SpeechMicrophone(id: String($0), name: String($0))
                }
            }
            let order = AppSettings.shared.privacy.speechMicrophones
            log("speechmic inputs=\(Microphones.inputs().map { "\($0.name) [\($0.uid)]" }) default=\(Microphones.systemDefault()?.name ?? "-") using=\(Microphones.preferred(order: order)?.name ?? "-")")
        case "engine":
            // engine — what WebKit's process pool is doing for the selected tab.
            if let pool = state.selectedTab?.webView?.configuration.value(forKey: "processPool") as? NSObject {
                func read(_ key: String) -> String { pool.responds(to: NSSelectorFromString(key)) ? "\(pool.value(forKey: key) ?? "nil")" : "n/a" }
                log("engine custom=\(pool !== (WKWebViewConfiguration().value(forKey: "processPool") as? NSObject)) cacheCapacity=\(read("_processCacheCapacity")) cached=\(read("_processCacheSize")) prewarmed=\(read("_hasPrewarmedWebProcess")) processes=\(read("_webProcessCount"))")
            } else {
                log("engine: no web view")
            }
        case "timeopen":
            // timeopen <url> — how long the main thread spends opening and closing a tab.
            guard let url = URL(string: argument) else { break }
            func ms(_ body: () -> Void) -> String {
                let start = CACurrentMediaTime()
                body()
                return String(format: "%.1f", (CACurrentMediaTime() - start) * 1000)
            }
            var configuration: WKWebViewConfiguration!
            let config = ms { configuration = WebEngine.makeConfiguration() }
            var view: TuffWebView!
            let create = ms { view = WebEngine.makeWebView(configuration: configuration) }
            let load = ms { view.load(URLRequest(url: url)) }
            let drop = ms { view.stopLoading(); view = nil; configuration = nil }
            var tab: Tab!
            let open = ms { tab = state.newTab(url: url) }
            let close = ms { state.close(tab) }
            log("timeopen config=\(config) webview=\(create) load=\(load) drop=\(drop) | newTab=\(open) close=\(close) ms")
        case "timeload":
            // timeload <url> — opens a tab and logs how long until the page has finished loading.
            guard let url = URL(string: argument) else { break }
            let rest2 = rest
            let start = CACurrentMediaTime()
            let tab = state.newTab(url: url)
            var observation: NSKeyValueObservation?
            var began = false
            observation = tab.webView?.observe(\.isLoading, options: [.initial, .new]) { view, _ in
                if view.isLoading { began = true; return }
                guard began else { return }
                observation?.invalidate()
                observation = nil
                log(String(format: "timeload %.0f ms  %@", (CACurrentMediaTime() - start) * 1000, url.host ?? url.lastPathComponent))
                DispatchQueue.main.async { run(rest2) }
            }
            return
        case "loadstat":
            // loadstat <url> — opens a tab, waits for the page to finish, and logs how long it took,
            // the CPU time its web process has used, and the page's own timings; then closes the tab.
            guard let url = URL(string: argument) else { break }
            let rest2 = rest
            let start = CACurrentMediaTime()
            let tab = state.newTab(url: url)
            var observation: NSKeyValueObservation?
            var began = false
            observation = tab.webView?.observe(\.isLoading, options: [.initial, .new]) { view, _ in
                if view.isLoading { began = true; return }
                guard began else { return }
                observation?.invalidate()
                observation = nil
                let finish = (CACurrentMediaTime() - start) * 1000
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    let pid = (view.value(forKey: "_webProcessIdentifier") as? NSNumber)?.int32Value ?? 0
                    let cpu = PerfProbe.cpuMillis(of: pid)
                    view.evaluateJavaScript(PerfProbe.pageTimings) { result, _ in
                        log(String(format: "loadstat %@ finish=%.0f cpu=%.0f page=%@", url.lastPathComponent, finish, cpu, "\(result ?? "nil")"))
                        state.close(tab)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { run(rest2) }
                    }
                }
            }
            return
        case "launchclock":
            // launchclock — how long after the process started each step of launching came.
            log("launchclock " + LaunchClock.report())
        case "blockerscripts":
            // blockerscripts — which of the blocker's scripts and lists the selected tab carries.
            if let controller = state.selectedTab?.webView?.configuration.userContentController {
                log("blockerscripts " + ContentBlocker.shared.debugSummary(of: controller) + " userScripts=\(controller.userScripts.count)")
            }
        case "dumpscripts":
            // dumpscripts <folder> — writes the user scripts of the selected tab, one file each.
            guard let controller = state.selectedTab?.webView?.configuration.userContentController else { break }
            try? FileManager.default.createDirectory(atPath: argument, withIntermediateDirectories: true)
            var lines: [String] = []
            for (index, script) in controller.userScripts.enumerated() {
                let world = (script.value(forKey: "_contentWorld") as? WKContentWorld).map { $0 === WKContentWorld.page ? "page" : ($0.name ?? "client") } ?? "?"
                let name = String(format: "%02d", index) + ".js"
                try? script.source.write(toFile: argument + "/" + name, atomically: true, encoding: .utf8)
                lines.append("\(name)\t\(script.injectionTime == .atDocumentStart ? "start" : "end")\t\(script.isForMainFrameOnly ? "main" : "all")\t\(world)\t\(script.source.utf16.count)")
            }
            try? lines.joined(separator: "\n").write(toFile: argument + "/index.tsv", atomically: true, encoding: .utf8)
            log("dumpscripts \(lines.count) scripts -> \(argument)")
        case "pattern":
            // pattern — puts a high-contrast test pattern behind the window, to judge the glass.
            PerfProbe.showPattern(behind: state.window)
        case "snapscreen":
            // snapscreen <path> — the window as composited on screen, with whatever shows
            // through it (unlike `snap`, which captures the window alone).
            log("snapscreen \(argument) " + PerfProbe.captureScreen(under: state.window, to: argument))
        case "hitch":
            // hitch start | hitch stop <label> — main-thread frame timing (see PerfProbe).
            let words = argument.split(separator: " ", maxSplits: 1).map(String.init)
            if words.first == "start" {
                PerfProbe.startHitchMeter(in: state.window)
            } else {
                log("hitch \(words.count > 1 ? words[1] : "-"): " + PerfProbe.stopHitchMeter())
            }
        case "layers":
            // layers <path> — writes the browser window's layer tree.
            let tree = PerfProbe.layerTree(of: state.window)
            try? tree.write(toFile: argument, atomically: true, encoding: .utf8)
            log("layers \(tree.split(separator: "\n").first ?? "")")
        case "swipeanim":
            // swipeanim <pages> <seconds> — a scripted two-finger swipe across the sidebar.
            let v = argument.split(separator: " ").compactMap { Double($0) }
            guard v.count == 2 else { log("swipeanim: bad arguments"); break }
            let rest2 = rest
            PerfProbe.animateSwipe(pages: v[0], seconds: v[1], in: state.window) { run(rest2) }
            return
        case "faketabs":
            // faketabs <count> — fills the current space with unloaded tabs (sidebar stress test).
            let space = state.currentSpace
            for i in 0..<(Int(argument) ?? 20) {
                let hosts = ["example.com", "apple.com", "wikipedia.org", "github.com", "news.ycombinator.com"]
                let tab = Tab(url: URL(string: "https://\(hosts[i % hosts.count])/page/\(i)"), title: "Sample tab \(i) with a title long enough to fade out")
                tab.browser = state
                space.appendTab(tab)
            }
        case "resize":
            // resize <width> <height> — animated window resize.
            let v = argument.split(separator: " ").compactMap { Double($0) }
            if v.count == 2, let window = state.window {
                var frame = window.frame
                frame.origin.y += frame.height - v[1]
                frame.size = NSSize(width: v[0], height: v[1])
                window.setFrame(frame, display: true, animate: true)
            }
        case "press":
            // press [cmd+][shift+][opt+]<letter|tab|return|esc|down|up> — a real key press through the event queue, so it
            // takes the same path as the keyboard (the focused web view sees it first).
            var flags: NSEvent.ModifierFlags = []
            let words = argument.lowercased().split(separator: "+").map(String.init)
            for word in words.dropLast() {
                switch word {
                case "cmd": flags.insert(.command)
                case "shift": flags.insert(.shift)
                case "opt", "alt": flags.insert(.option)
                case "ctrl": flags.insert(.control)
                default: break
                }
            }
            let letters = "asdfhgzxcv bqweryt123465=97-80]ou[ip lj'k;\\,/nm.\t"
            // Named keys: their key code and the character AppKit gives them.
            let named: [String: (UInt16, String)] = [
                "return": (36, "\r"), "esc": (53, "\u{1B}"), "down": (125, "\u{F701}"), "up": (126, "\u{F700}"),
            ]
            var key = words.last.map({ $0 == "tab" ? "\t" : $0 }) ?? ""
            var code: UInt16
            if let (namedCode, character) = named[key] {
                code = namedCode
                key = character
            } else {
                guard key.count == 1, let index = letters.firstIndex(of: Character(key)) else { log("press: bad key \(argument)"); break }
                code = UInt16(letters.distance(from: letters.startIndex, to: index))
            }
            guard let window = state.window else { log("press: no window"); break }
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                if let event = NSEvent.keyEvent(
                    with: type, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, characters: key, charactersIgnoringModifiers: key,
                    isARepeat: false, keyCode: code
                ) { NSApp.postEvent(event, atStart: false) }
            }
        case "responder":
            let window = NSApp.keyWindow ?? state.window
            let editor = window?.firstResponder as? NSTextView
            let text = editor.map {
                let owner = ($0.delegate as? NSView)?.identifier?.rawValue ?? String(describing: $0.delegate.map { type(of: $0) })
                return " text=\"\($0.string)\" selected=\(NSStringFromRange($0.selectedRange())) field=\(owner)"
            } ?? ""
            log("responder tabs=\(state.allTabs.count) selected=\(state.selectedTab?.url?.absoluteString ?? "-") key=\(window?.isKeyWindow ?? false) active=\(NSApp.isActive) \(window?.firstResponder.map { String(describing: type(of: $0)) } ?? "nil")\(text)")        case "waitjs":
            // waitjs <timeout seconds> <expression> — polls the selected page until the
            // expression is truthy (benchmarks: wait for the score), then logs it.
            let words = argument.split(separator: " ", maxSplits: 1).map(String.init)
            guard words.count == 2, let timeout = Double(words[0]) else { log("waitjs: bad arguments"); break }
            let rest2 = rest
            let deadline = Date().addingTimeInterval(timeout)
            func poll() {
                guard let webView = state.selectedTab?.webView else { log("waitjs: no page"); run(rest2); return }
                webView.evaluateJavaScript(words[1]) { result, _ in
                    let text = result.map { "\($0)" } ?? ""
                    if !text.isEmpty, text != "0", text != "false", text != "<null>" {
                        log("waitjs => \(text)")
                        run(rest2)
                    } else if Date() > deadline {
                        log("waitjs timed out")
                        run(rest2)
                    } else {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { poll() }
                    }
                }
            }
            poll()
            return
        case "framejs":
            // framejs <async function body> — runs in every frame of the selected tab's page (page world).
            let rest2 = rest
            guard let webView = state.selectedTab?.webView else { log("framejs: no page"); break }
            webView.allFrames { frames in
                let frames = frames ?? []
                var left = frames.count
                if left == 0 { log("framejs: no frames"); run(rest2); return }
                for frame in frames {
                    webView.callAsyncJavaScript(argument, arguments: [:], in: frame, in: .page) { result in
                        log("framejs \(frame.isMainFrame ? "main" : "sub") \(frame.securityOrigin.protocol)://\(frame.securityOrigin.host):\(frame.securityOrigin.port) => \(result)")
                        left -= 1
                        if left == 0 { run(rest2) }
                    }
                }
            }
            return
        case "sitepermission":
            // sitepermission <origin> <kind> ask|allow|deny — as the site's settings would set it.
            let words = argument.split(separator: " ").map(String.init)
            if words.count == 3, let kind = SitePermissionKind(rawValue: words[1]), let setting = PermissionSetting(rawValue: words[2]) {
                let profileID = state.isPrivate ? state.bookmarksProfileID : state.currentProfile.id
                SitePermissions.shared.set(setting, origin: words[0], kind: kind, profileID: profileID, incognito: state.isPrivate)
            } else {
                log("sitepermission: <origin> <kind> ask|allow|deny")
            }
        case "asyncjs":
            let rest2 = rest
            state.selectedTab?.webView?.callAsyncJavaScript(argument, arguments: [:], in: nil, in: .page) { result in
                log("asyncjs => \(result)")
                run(rest2)
            }
            return
        case "pagemenu":
            // pagemenu [off|screenshot|site] — opens / closes the page menu off the address bar
            // (the toolbar's ⋯ menu in the horizontal layout, which has the page actions there).
            if argument == "screenshot" { PageMenu.openOn = .screenshot }
            if argument == "site" { PageMenu.openOn = .site }
            if state.tabLayout == .horizontal {
                state.toolbarMenuVisible = argument != "off"
            } else {
                state.pageMenuVisible = argument != "off"
            }
        case "pagemenutip":
            // pagemenutip <n> — shows the open page menu's tip for its nth tile (top to bottom, left to right).
            MainActor.assumeIsolated {
                log("pagemenutip " + (PageMenuTip.live?.debugShow(Int(argument) ?? 0) ?? "none"))
            }
        case "readersnap":
            // readersnap <path> — reader mode's article as WebKit draws it (works with the screen locked).
            let rest2 = rest
            guard let view = state.selectedTab?.reader?.view else { log("readersnap: not in reader mode"); run(rest2); return }
            view.takeSnapshot(with: nil) { image, error in
                if let image, let tiff = image.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: argument))
                    log("readersnap \(argument) \(Int(image.size.width))x\(Int(image.size.height))")
                } else {
                    log("readersnap failed \(error.map { "\($0)" } ?? "")")
                }
                run(rest2)
            }
            return
        case "readerjs":
            // readerjs <js> — evaluates in reader mode's own web view.
            let rest2 = rest
            if let view = state.selectedTab?.reader?.view {
                view.evaluateJavaScript(argument) { result, error in
                    log("readerjs \(argument.prefix(60)) => \(result.map { "\($0)" } ?? "nil") \(error.map { "ERR \($0)" } ?? "")")
                    run(rest2)
                }
            } else {
                log("readerjs: not in reader mode")
                run(rest2)
            }
            return
        case "readerprobe":
            // readerprobe — runs reader mode's article extraction and logs what came back (or the error).
            let rest2 = rest
            let started = Date()
            state.selectedTab?.webView?.callAsyncJavaScript(ReaderScript.extract, arguments: ["debug": true], in: nil, in: .defaultClient) { result in
                switch result {
                case .success(let value):
                    let dict = value as? [String: Any]
                    log("readerprobe \(Int(Date().timeIntervalSince(started) * 1000))ms title=\(dict?["title"] ?? "-") html=\((dict?["html"] as? String)?.count ?? 0) failed=\(dict?["failed"] ?? "-") \(dict.map { d in d.filter { $0.key != "html" } }.map { "\($0)" } ?? "nil")")
                case .failure(let error):
                    log("readerprobe ERR \(error)")
                }
                run(rest2)
            }
            return
        case "reader":
            // reader [on|off|toggle|theme …|font …] — reader mode on the selected tab, then logs what it found.
            let tab = state.selectedTab
            switch argument {
            case "on": tab?.openReader()
            case "off": tab?.closeReader()
            case "toggle": tab?.toggleReader()
            default:
                // reader theme <auto|light|sepia|dark> / reader font <serif|sans>
                let words = argument.split(separator: " ").map(String.init)
                if words.count == 2, words[0] == "theme", let theme = ReaderTheme(rawValue: words[1]) { ReaderSettings.shared.prefs.theme = theme }
                if words.count == 2, words[0] == "font", let font = ReaderFont(rawValue: words[1]) { ReaderSettings.shared.prefs.font = font }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                let a = tab?.reader?.article
                log("reader active=\(tab?.reader != nil) available=\(tab?.canUseReader ?? false) title=\(a?.title ?? "-") byline=\(a?.byline ?? "-") site=\(a?.siteName ?? "-") date=\(a?.published ?? "-") minutes=\(a?.minutes ?? 0) html=\(a?.html.count ?? 0)")
                run(rest)
            }
            return
        case "extpin":
            // extpin <action index> on|off — pins an extension to the sidebar or the page menu.
            let words = argument.split(separator: " ").map(String.init)
            let actions = ExtensionManager.shared.actions(for: state.selectedTab)
            if let i = words.first.flatMap({ Int($0) }), actions.indices.contains(i) {
                ExtensionManager.shared.setPinned(words.last != "off", id: actions[i].id)
            }
            log("extpin " + ExtensionManager.shared.actions(for: state.selectedTab).map { "\($0.name)=\($0.pinned)" }.joined(separator: ","))
        case "extframes":
            // extframes — each pinned extension button's centre in window points (origin bottom-left).
            let actions = ExtensionManager.shared.actions(for: state.selectedTab).filter(\.pinned)
            log("extframes " + actions.map { action in
                guard let view = ExtensionManager.shared.anchor(for: action.id), view.window != nil else { return "\(action.name)=-" }
                let frame = view.convert(view.bounds, to: nil)
                return "\(action.name)=\(Int(frame.midX)),\(Int(frame.midY))"
            }.joined(separator: " "))
        case "clickpage":
            // clickpage <expression> — clicks the page element the expression gives as if the user
            // had, for things a page may only do after a click (works while Tuff isn't in front).
            let rest2 = rest
            state.selectedTab?.webView?.lastUserInteractionAt = ProcessInfo.processInfo.systemUptime
            state.selectedTab?.webView?.evaluateJavaScript("(e => e ? (e.click(), e.outerHTML.slice(0, 80)) : null)(\(argument))") { result, error in
                log("clickpage \(result as? String ?? "no element \(error?.localizedDescription ?? "")")")
                run(rest2)
            }
            return
        case "mousedrag":
            // mousedrag x1 y1 x2 y2 — presses the left button at one window point, drags to the
            // other in small steps and lets go there.
            let xy = argument.split(separator: " ").compactMap { Double($0) }
            guard xy.count == 4, let window = state.window else { break }
            func send(_ type: NSEvent.EventType, _ x: Double, _ y: Double) {
                if let event = NSEvent.mouseEvent(
                    with: type, location: NSPoint(x: x, y: y), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1
                ) {
                    window.sendEvent(event)
                }
            }
            send(.leftMouseDown, xy[0], xy[1])
            let steps = 12
            for step in 1...steps {
                let t = Double(step) / Double(steps)
                send(.leftMouseDragged, xy[0] + (xy[2] - xy[0]) * t, xy[1] + (xy[3] - xy[1]) * t)
            }
            send(.leftMouseUp, xy[2], xy[3])
        case "screenshot":
            // screenshot visible|full|select | area x y w h — captures into the editor.
            let words = argument.split(separator: " ").map(String.init)
            switch words.first {
            case "full": Screenshotter.start(.fullPage, in: state)
            case "select": Screenshotter.start(.area, in: state)
            case "area":
                let v = words.dropFirst().compactMap { Double($0) }
                if v.count == 4, let tab = state.selectedTab, let webView = tab.webView {
                    Screenshotter.snap(webView, rect: CGRect(x: v[0], y: v[1], width: v[2], height: v[3]), mode: .area, tab: tab, state: state)
                }
            default: Screenshotter.start(.visible, in: state)
            }
            delay = 1
        case "shot":
            // shot info | save <path> | markup | tool <name> | close
            let words = argument.split(separator: " ", maxSplits: 1).map(String.init)
            guard let session = state.screenshot else { log("shot: no screenshot"); break }
            switch words.first {
            case "save":
                if words.count > 1, let png = session.pngData { try? png.write(to: URL(fileURLWithPath: words[1])) }
                log("shot saved \(words.last ?? "")")
            case "markup":
                // A sample of every tool, to look at.
                let w = session.pointSize.width, h = min(session.pointSize.height, 700)
                let colors = ScreenshotSession.palette
                session.commit(Annotation(tool: .arrow, color: colors[0], width: 4.5, points: [CGPoint(x: w * 0.15, y: h * 0.2), CGPoint(x: w * 0.4, y: h * 0.45)]))
                session.commit(Annotation(tool: .box, color: colors[3], width: 4.5, points: [CGPoint(x: w * 0.5, y: h * 0.15), CGPoint(x: w * 0.85, y: h * 0.4)]))
                session.commit(Annotation(tool: .highlighter, color: colors[1], width: 4.5, points: stride(from: 0.1, through: 0.6, by: 0.05).map { CGPoint(x: w * $0, y: h * 0.62) }))
                session.commit(Annotation(tool: .pen, color: colors[2], width: 4.5, points: stride(from: 0.0, through: 6.3, by: 0.3).map { CGPoint(x: w * 0.7 + cos($0) * 40, y: h * 0.7 + sin($0) * 40) }))
                var text = Annotation(tool: .text, color: colors[5], width: 4.5, points: [CGPoint(x: w * 0.15, y: h * 0.8)])
                text.text = "Look here"
                session.commit(text)
            case "tool":
                session.tool = AnnotationTool(rawValue: words.last ?? "") ?? session.tool
            case "pick":
                // shot pick x y — what the Select tool would pick at an image point.
                let v = (words.count > 1 ? words[1] : "").split(separator: " ").compactMap { Double($0) }
                session.tool = .select
                if v.count == 2 { session.select(AnnotationGeometry.hit(session.annotations, at: CGPoint(x: v[0], y: v[1]), tolerance: 5)?.id) }
                log("shot picked \(session.selected.map { "\($0.tool.rawValue) frame=\(AnnotationGeometry.frame($0))" } ?? "nothing")")
            case "edit":
                // shot edit move dx dy | edit <handle> x y — drags the selection, as one undo step.
                let v = (words.count > 1 ? words[1] : "").split(separator: " ").map(String.init)
                if let a = session.selected, v.count == 3, let x = Double(v[1]), let y = Double(v[2]) {
                    let handles: [String: AnnotationHandle] = ["start": .start, "end": .end, "tl": .topLeading, "tr": .topTrailing, "bl": .bottomLeading, "br": .bottomTrailing]
                    session.update(a.id) { item in
                        if v[0] == "move" { item = AnnotationGeometry.moved(a, by: CGSize(width: x, height: y)) }
                        else if let h = handles[v[0]] { item = AnnotationGeometry.resized(a, handle: h, to: CGPoint(x: x, y: y)) }
                    }
                    log("shot edited \(session.selected.map { "\($0.points.prefix(2)) frame=\(AnnotationGeometry.frame($0))" } ?? "-")")
                }
            case "delete":
                if let id = session.selectedID { session.delete(id) }
            case "undo":
                session.undo()
            case "redo":
                session.redo()
            case "close":
                state.screenshot = nil
            default: break
            }
            log("shot \(session.mode.rawValue) \(session.image.width)x\(session.image.height) points=\(session.pointSize) annotations=\(session.annotations.count)")
        case "pip":
            state.togglePictureInPicture()
        case "pipinfo":
            for tab in state.allTabs where tab.isAwake {
                log("pip \(tab.displayTitle.prefix(30)) selected=\(tab === state.selectedTab) pip=\(tab.isInPictureInPicture) auto=\(tab.enteredPictureInPictureAutomatically) audio=\(tab.isPlayingAudio)")
            }
            let pm = PictureInPicturePanel.shared.model
            log("pippanel installed=\(PictureInPicturePanel.isInterceptorInstalled) showing=\(PictureInPicturePanel.shared.isShowing) playing=\(pm.isPlaying) time=\(String(format: "%.1f", pm.currentTime))/\(String(format: "%.1f", pm.duration)) rate=\(pm.playbackRate) muted=\(pm.isMuted)")
        case "pipctl":
            switch argument {
            case "hover": PictureInPicturePanel.shared.model.isHovering = true
            case "play": PictureInPicturePanel.shared.togglePlayPause()
            case "skip": PictureInPicturePanel.shared.skip(by: 10)
            case "speed": (PictureInPicturePanel.shared.model.isHovering, PictureInPicturePanel.shared.model.isChoosingSpeed) = (true, true)
            case let rate where rate.hasPrefix("rate "): PictureInPicturePanel.shared.setPlaybackRate(Double(rate.dropFirst(5)) ?? 1)
            case "mute": PictureInPicturePanel.shared.toggleMute()
            case let drag where drag.hasPrefix("drag "):
                // pipctl drag x1 x2 y — drags the mouse across its window, over half a second.
                let xy = drag.split(separator: " ").compactMap { Double($0) }
                guard xy.count == 3, let window = PictureInPicturePanel.shared.window else { break }
                for step in 0...31 {
                    let type: NSEvent.EventType = step == 0 ? .leftMouseDown : step == 31 ? .leftMouseUp : .leftMouseDragged
                    let x = xy[0] + (xy[1] - xy[0]) * min(1, Double(step) / 30)
                    DispatchQueue.main.asyncAfter(deadline: .now() + Double(step) / 60) {
                        guard let event = NSEvent.mouseEvent(
                            with: type, location: NSPoint(x: x, y: xy[2]), modifierFlags: [],
                            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                            context: nil, eventNumber: 0, clickCount: 1, pressure: 1
                        ) else { return }
                        window.sendEvent(event)
                    }
                }
            case "return": PictureInPicturePanel.shared.returnToTab()
            case "close": PictureInPicturePanel.shared.closePictureInPicture()
            default: break
            }
        case "newprofile":
            // newprofile [name] [@<SF Symbol>]
            var words = argument.split(separator: " ").map(String.init)
            let icon = words.last?.hasPrefix("@") == true ? String(words.removeLast().dropFirst()) : nil
            let name = words.joined(separator: " ")
            state.addProfile(name: name.isEmpty ? "New Profile" : name, icon: icon)
        case "setprofile":
            // setprofile <profile index> — moves the current space to that profile.
            if let i = Int(argument), state.profiles.indices.contains(i) { state.setProfile(state.profiles[i], for: state.currentSpace) }
        case "link":
            // link <extension index> <profile index | s<space index> | all>
            let words = argument.split(separator: " ").map(String.init)
            let records = ExtensionManager.shared.records
            guard words.count == 2, let e = Int(words[0]), records.indices.contains(e) else { break }
            let id = records[e].id
            if words[1] == "all" {
                ExtensionManager.shared.setLinks(nil, id: id)
            } else if words[1].hasPrefix("s"), let i = Int(words[1].dropFirst()), state.spaces.indices.contains(i) {
                ExtensionManager.shared.toggleLink(state.spaces[i].id, id: id)
            } else if let i = Int(words[1]), state.profiles.indices.contains(i) {
                ExtensionManager.shared.toggleLink(state.profiles[i].id, id: id)
            }
        case "delprofile":
            // delprofile <profile index> — deletes it without asking.
            if let i = Int(argument), state.profiles.indices.contains(i) {
                let profile = state.profiles[i]
                log("delprofile \(profile.name) store=\(profile.dataStore.identifier?.uuidString ?? "shared")")
                Task { @MainActor in await state.delete(profile) }
            }
        case "profiles":
            for profile in state.profiles {
                log("profile \(profile.name) spaces=\(state.spaces(in: profile).map(\.name)) favs=\(profile.favorites.map { $0.url?.host() ?? "-" }) store=\(profile.dataStore.identifier?.uuidString ?? "shared")")
            }
        case "info":
            let tab = state.selectedTab
            log("info space=\(state.currentSpaceIndex)/\(state.spaces.count) profile=\(state.currentProfile.name) tabs=\(state.currentSpace.tabs.count) pinned=\(state.currentSpace.pinned.count) favs=\(state.favorites.count) selected=\(tab?.displayTitle ?? "-") url=\(tab?.url?.absoluteString ?? "-") awake=\(state.allTabs.filter(\.isAwake).count) favicon=\(tab?.favicon != nil) loading=\(tab?.isLoading ?? false)")
            if let window = state.window {
                let buttons = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].compactMap { window.standardWindowButton($0) }
                log("window frame=\(window.frame) visible=\(window.occlusionState.contains(.visible)) lights=\(buttons.map { $0.convert($0.bounds, to: nil) }) firstResponder=\(type(of: window.firstResponder as Any))")
            }
        case "rightclick":
            // rightclick x y [item title] — a real right-click at a window point; the page's
            // context menu opens, its items are logged, and the titled one (if any) is picked.
            let words = argument.split(separator: " ", maxSplits: 2).map(String.init)
            let xy = words.prefix(2).compactMap { Double($0) }
            contextMenuPick = words.count > 2 ? words[2] : nil
            if xy.count == 2, let window = state.window {
                for type in [NSEvent.EventType.rightMouseDown, .rightMouseUp] {
                    if let event = NSEvent.mouseEvent(
                        with: type, location: NSPoint(x: xy[0], y: xy[1]), modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                        context: nil, eventNumber: 0, clickCount: 1, pressure: 1
                    ) {
                        window.sendEvent(event)
                    }
                }
            }
        case "apprightclick":
            // apprightclick x y — a right click sent through the app rather than straight to the
            // window, so event monitors see it (rows of an open Tuff card with menus of their own).
            let xy = argument.split(separator: " ").compactMap { Double($0) }
            if xy.count == 2, let window = state.window {
                for type in [NSEvent.EventType.rightMouseDown, .rightMouseUp] {
                    if let event = NSEvent.mouseEvent(
                        with: type, location: NSPoint(x: xy[0], y: xy[1]), modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                        context: nil, eventNumber: 0, clickCount: 1, pressure: 1
                    ) {
                        NSApp.sendEvent(event)
                    }
                }
            }
        case "rightmenu":
            // rightmenu native|tuff — which right-click menu pages get; rightmenu list — the
            // open Tuff card's rows; rightmenu pick <title> — chooses one; rightmenu key <code>.
            let words = argument.split(separator: " ", maxSplits: 1).map(String.init)
            let card = state.pageContextMenu
            switch words.first ?? "" {
            case "native": AppSettings.shared.behavior.nativeContextMenu = true
            case "tuff": AppSettings.shared.behavior.nativeContextMenu = false
            case "downloads":
                // rightmenu downloads <folder> — where downloads go (not saved under TUFF_DATA_DIR).
                AppSettings.shared.downloads.folderPath = words.count > 1 ? words[1] : ""
            case "list":
                let rows = card.map { $0.entries(at: $0.activeLevel) }?.map { entry -> String in
                    switch entry {
                    case .divider: "—"
                    case .icons(let items): "[icons \(items.map { PageContextMenu.title(of: $0) + "<" + PageContextMenu.iconSymbol(for: $0) + ">" + (PageContextMenu.isEnabled($0) ? "" : "(off)") })]"
                    case .header(let title): "[\(title)]"
                    case .item(let item):
                        "\(PageContextMenu.title(of: item))\(PageContextMenu.isEnabled(item) ? "" : " (off)")\(item.hasSubmenu ? " ›" : "") <\(PageContextMenu.symbol(for: item) ?? "-")>"
                    }
                }
                log("rightmenu \(card == nil ? "closed" : "open at \(card!.point) level=\(card!.activeLevel) highlighted=\(card!.highlights[card!.activeLevel].map(String.init) ?? "-") cards=\(card!.cardFrames.sorted { $0.key < $1.key }.map { "\($0.value)" })") \(rows ?? [])")
            case "pick", "open":
                // pick clicks the row; open opens its submenu (a split row's click doesn't).
                let title = words.count > 1 ? words[1] : ""
                // The deepest open level that has it (the real pointer may have opened a submenu).
                let found = card.flatMap { card in
                    (0...card.activeLevel).reversed().lazy.compactMap { level in
                        card.menu(at: level)?.items.first { PageContextMenu.title(of: $0) == title }.map { (level, $0) }
                    }.first
                }
                guard let card, let (level, item) = found else {
                    log("rightmenu: no item \(title)")
                    break
                }
                if words[0] == "open" { card.open(item, at: level) } else { card.choose(item, at: level) }
            case "key":
                let code = UInt16(words.count > 1 ? words[1] : "") ?? 0
                if let card, let event = NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                    characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code
                ) {
                    log("rightmenu key \(code) used=\(card.handleKey(event))")
                }
            default: break
            }
        case "resolve":
            // resolve <text> — what typing it in the command bar would open.
            log("resolve \(argument) => \(BrowserState.resolve(argument, engine: AppSettings.shared.general.searchEngine).absoluteString)")
        case "sheet":
            // sheet — logs the sheet on the browser window (a save panel, say) and cancels it.
            let sheet = state.window?.attachedSheet
            log("sheet \(sheet.map { "\(type(of: $0)) name=\(($0 as? NSSavePanel)?.nameFieldStringValue ?? "-")" } ?? "none")")
            if let panel = sheet as? NSSavePanel {
                panel.cancel(nil)
            } else if let sheet {
                state.window?.endSheet(sheet, returnCode: .cancel)
            }
        case "downloads":
            // downloads fake <name> <fraction|unknown> — a pretend running download (no transfer behind
            // it; "unknown": the server didn't say its size), for looking at the downloads UI; downloads finish — marks the pretend ones finished.
            let words = argument.split(separator: " ").map(String.init)
            if words.first == "fake" {
                let item = DownloadItem(filename: words.count > 1 ? words[1] : "Example.zip")
                item.isPrivate = state.isPrivate
                item.totalBytes = 48_000_000
                item.fraction = words.count > 2 ? Double(words[2]) ?? 0.4 : 0.4
                item.bytesReceived = Int64(Double(item.totalBytes) * item.fraction)
                if words.count > 2, words[2] == "unknown" {
                    item.totalBytes = -1
                    item.fraction = 0
                }
                item.bytesPerSecond = 3_200_000
                DownloadManager.shared.items.insert(item, at: 0)
            } else if words.first == "finish" {
                for item in DownloadManager.shared.items where item.state == .running && item.download == nil && item.transfer == nil {
                    item.fraction = 1
                    item.bytesReceived = item.totalBytes
                    item.finishedAt = Date()
                    item.state = .finished
                }
            }
            if argument == "retry", let item = DownloadManager.shared.items.first(where: { DownloadManager.shared.canRetry($0) }) {
                log("downloads retry \(item.filename) resume=\(item.resumeData != nil)")
                DownloadManager.shared.retry(item)
            }
            for item in DownloadManager.shared.items {
                log("download \(item.filename) state=\(item.state) dest=\(item.destination?.path ?? "-") bytes=\(item.bytesReceived)")
            }
        case "click":
            // click x y [shift] — a real mouse click delivered through the window's event path.
            let xy = argument.split(separator: " ").compactMap { Double($0) }
            let clickFlags: NSEvent.ModifierFlags = argument.hasSuffix(" shift") ? .shift : []
            if xy.count == 2, let window = state.window {
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    if let event = NSEvent.mouseEvent(
                        with: type, location: NSPoint(x: xy[0], y: xy[1]), modifierFlags: clickFlags,
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                        context: nil, eventNumber: 0, clickCount: 1, pressure: 1
                    ) {
                        window.sendEvent(event)
                    }
                }
            }
        case "move", "middleclick":
            // move x y — the pointer moves to a window point (origin bottom-left);
            // middleclick x y — a middle-button click there. Both go through the event queue,
            // so the app's event monitors see them (`onMiddleClick`).
            let xy = argument.split(separator: " ").compactMap { Double($0) }
            if xy.count == 2, let window = state.window {
                let types: [NSEvent.EventType] = name == "move" ? [.mouseMoved] : [.otherMouseDown, .otherMouseUp]
                for type in types {
                    guard let cg = CGEvent(
                        mouseEventSource: nil,
                        mouseType: type == .mouseMoved ? .mouseMoved : type == .otherMouseDown ? .otherMouseDown : .otherMouseUp,
                        mouseCursorPosition: .zero, mouseButton: .center
                    ) else { continue }
                    cg.setIntegerValueField(.mouseEventButtonNumber, value: 2)
                    cg.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(window.windowNumber))
                    let screen = window.convertPoint(toScreen: NSPoint(x: xy[0], y: xy[1]))
                    cg.location = CGPoint(x: screen.x, y: (NSScreen.screens.first?.frame.height ?? 0) - screen.y)
                    if let event = NSEvent(cgEvent: cg) { NSApp.postEvent(event, atStart: false) }
                }
            }
        case "scroll":
            // scroll x y dy [settings] — a pixel-precise wheel event at a point in the window (or Settings).
            let v = argument.split(separator: " ").compactMap { Double($0) }
            let scrolled = argument.hasSuffix("settings") ? AppDelegate.shared?.visibleSettingsWindow : state.window
            if v.count == 3, let window = scrolled,
               let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: Int32(v[2]), wheel2: 0, wheel3: 0) {
                let screenPoint = window.convertPoint(toScreen: NSPoint(x: v[0], y: v[1]))
                let height = NSScreen.screens.first?.frame.height ?? 0
                cg.location = CGPoint(x: screenPoint.x, y: height - screenPoint.y)
                if let event = NSEvent(cgEvent: cg) {
                    let target = window.contentView?.hitTest(NSPoint(x: v[0], y: v[1]))
                    log("scroll target=\(target.map { String(describing: type(of: $0)) } ?? "nil")")
                    target?.scrollWheel(with: event)
                }
            }
        case "hittest":
            // hittest x y — which view would receive a mouse event at this window point (origin bottom-left)?
            let xy = argument.split(separator: " ").compactMap { Double($0) }
            if xy.count == 2, let content = state.window?.contentView {
                let point = NSPoint(x: xy[0], y: xy[1])
                let hit = content.hitTest(content.superview?.convert(point, from: nil) ?? point)
                var chain: [String] = []
                var view = hit
                while let v = view, chain.count < 6 {
                    chain.append(String(describing: type(of: v)))
                    view = v.superview
                }
                log("hittest \(argument) => \(chain.joined(separator: " < "))")
            }
        case "quit":
            NSApp.terminate(nil)
            return
        case "tryquit":
            // tryquit — asks to quit and carries on with the script (to answer a card it raises).
            NSApp.terminate(nil)
        default:
            log("unknown command: \(command)")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { run(rest) }
    }

    /// Captures one of our own windows via the window server (works without Screen Recording
    /// permission because the window belongs to this process).
    private static func snapshot(window: NSWindow?, to path: String, fullResolution: Bool = false) {
        guard let window, window.windowNumber > 0 else { log("snap: no window"); return }
        typealias CaptureFn = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
        guard let symbol = dlsym(dlopen(nil, RTLD_NOW), "CGWindowListCreateImage") else { log("snap: no capture API"); return }
        let capture = unsafeBitCast(symbol, to: CaptureFn.self)
        // .null rect, kCGWindowListOptionIncludingWindow (1 << 3), bounds-ignore-framing | nominal resolution.
        // Without nominal resolution (1 << 4) the capture is at the display's scale.
        guard let image = capture(.null, 1 << 3, UInt32(window.windowNumber), fullResolution ? (1 << 0) : (1 << 0) | (1 << 4))?.takeRetainedValue() else {
            log("snap: capture failed")
            return
        }
        let rep = NSBitmapImageRep(cgImage: image)
        guard let png = rep.representation(using: .png, properties: [:]) else { return }
        try? png.write(to: URL(fileURLWithPath: path))
        log("snap \(path) \(image.width)x\(image.height)")
    }
}
// MARK: - Page tracing (TUFF_EXT_DEBUG)

extension DebugHooks {
    /// Logs how the 1Password website and the extension's content script talk to each other:
    /// the B5… DOM events each side fires and listens for, with the *names* of their fields
    /// only (the sign-in event carries the account password), plus the page's own errors.
    static func installPageTracer(into controller: WKUserContentController) {
        guard ProcessInfo.processInfo.environment["TUFF_EXT_DEBUG"] != nil else { return }
        controller.addUserScript(WKUserScript(source: pageTracer, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        controller.add(PageTraceHandler.shared, name: "tuffPageTrace")
    }

    private static let pageTracer = #"""
    (function () {
      if (!/(^|\.)1password\.(com|ca|eu)$/.test(location.hostname)) return;
      var post = function (t) { try { window.webkit.messageHandlers.tuffPageTrace.postMessage(location.host + location.pathname + ' ' + String(t).slice(0, 500)); } catch (e) {} };
      var shape = function (d) {
        if (d === null || d === undefined) return String(d);
        if (typeof d !== 'object') return typeof d;
        try { return '{' + Object.keys(d).join(',') + '}'; } catch (e) { return 'object'; }
      };
      var interesting = /^(B5|b5|share-save|test-managed|open-extension|Check)/;
      var dispatch = EventTarget.prototype.dispatchEvent;
      EventTarget.prototype.dispatchEvent = function (event) {
        if (event && interesting.test(event.type)) post('page fires ' + event.type + ' detail=' + shape(event.detail));
        return dispatch.call(this, event);
      };
      var listen = EventTarget.prototype.addEventListener;
      var seen = {};
      EventTarget.prototype.addEventListener = function (type, fn, options) {
        if (interesting.test(type) && !seen[type]) { seen[type] = 1; post('page listens ' + type); }
        return listen.call(this, type, fn, options);
      };
      // Events the extension fires at the page (dispatched from its own world, so the hook
      // above can't see them).
      ['B5OPXReady', 'B5InitializeDevice', 'B5InitializeSession', 'B5RequestDelegatedSession', 'B5ExtensionPinStatusResponse',
       'B5TrustedDeviceUpgradeRequest', 'B5ForwardIAPReceiptToB5', 'B5ExtensionCanEnrollDesktopAppResponse', 'B5xCredentialHydrationResponse']
        .forEach(function (type) {
          listen.call(document, type, function (e) { post('extension fires ' + type + ' detail=' + shape(e.detail)); }, true);
        });
      ['error', 'warn'].forEach(function (level) {
        var original = console[level];
        console[level] = function () {
          try { post('console.' + level + ' ' + Array.prototype.map.call(arguments, function (a) { return a instanceof Error ? a.name + ': ' + a.message : (typeof a === 'string' ? a : shape(a)); }).join(' ')); } catch (e) {}
          return original.apply(this, arguments);
        };
      });
      window.addEventListener('error', function (e) { post('uncaught ' + e.message + ' @ ' + e.filename + ':' + e.lineno); });
      document.addEventListener('DOMContentLoaded', function () {
        setTimeout(function () { post('marker b5xBuildNumber=' + (document.body && document.body.dataset.b5xBuildNumber)); }, 3000);
      });
      post('tracer on');
    })();
    """#
}

private final class PageTraceHandler: NSObject, WKScriptMessageHandler {
    static let shared = PageTraceHandler()
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        ExtensionManager.shared.trace("page " + String(describing: message.body))
    }
}
#endif
