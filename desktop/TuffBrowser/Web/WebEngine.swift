import AppKit
import UniformTypeIdentifiers
import WebKit

/// The web view used for every tab.
final class TuffWebView: WKWebView {
    weak var tab: Tab?
    /// Retained from `init` so hot paths (`decidePolicyFor`, `applyLiveSettings`) don't access
    /// `webView.configuration`, which invokes `-[WKWebViewConfiguration copyWithZone:]`.
    let contentController: WKUserContentController
    let websiteDataStore: WKWebsiteDataStore
    /// System uptime of the last real mouse or keyboard event on this web view (clickjacking guard).
    var lastUserInteractionAt: TimeInterval = 0

    override init(frame: CGRect, configuration: WKWebViewConfiguration) {
        self.contentController = configuration.userContentController
        self.websiteDataStore = configuration.websiteDataStore
        super.init(frame: frame, configuration: configuration)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    /// "Save Image As…" / "Save Linked File As…" was just picked from the page's context menu:
    /// the download WebKit creates next asks where to save.
    var contextSaveAsRequested: Date?

    func takeContextSaveAsRequest() -> Bool {
        let asks = contextSaveAsRequested.map { Date().timeIntervalSince($0) < 10 } ?? false
        contextSaveAsRequested = nil
        return asks
    }

    /// "Download Image › JPEG" (or another format) was just picked from Tuff's right-click menu:
    /// the download WebKit creates next is saved in that format.
    private var contextFormatRequested: (format: ImageFormat, at: Date)?

    func takeContextFormatRequest() -> ImageFormat? {
        defer { contextFormatRequested = nil }
        return contextFormatRequested.flatMap { Date().timeIntervalSince($0.at) < 10 ? $0.format : nil }
    }

    var filesToPick: FilesToPick?
    /// The view is as tall as its page for a picture of it (`ExtensionDebugger.captureBeyondViewport`).
    var isStretched = false
    var viewportUnitsPinned = false

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if viewportUnitsPinned, !isStretched { pinViewportUnits(to: newSize) }
    }

    /// While Tuff's PDF viewer covers the page, the keyboard belongs to it, not to the empty
    /// placeholder page underneath (WebKit takes focus on its own when a page comes back from
    /// the back / forward cache).
    override var acceptsFirstResponder: Bool {
        if tab?.pdf?.isReady == true { return false }
        return super.acceptsFirstResponder
    }

    // A click in the other side of a split makes it the selected tab (see `pageWasClicked`).
    // Synthetic clicks from `chrome.debugger` never switch the active tab or steal focus.
    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) { lastMenuClick = (event.locationInWindow, event.timestamp) }
        if !ExtensionDebugger.isSynthetic(event) {
            lastUserInteractionAt = ProcessInfo.processInfo.systemUptime
            if let tab { tab.browser?.pageWasClicked(tab) }
        }
        super.mouseDown(with: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        lastMenuClick = (event.locationInWindow, event.timestamp)
        if !ExtensionDebugger.isSynthetic(event) {
            lastUserInteractionAt = ProcessInfo.processInfo.systemUptime
            if let tab { tab.browser?.pageWasClicked(tab) }
        }
        super.rightMouseDown(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if !ExtensionDebugger.isSynthetic(event) {
            lastUserInteractionAt = ProcessInfo.processInfo.systemUptime
        }
        super.keyDown(with: event)
    }

    // A drag begun by an extension's synthetic mouse is the extension's to play back.
    override func beginDraggingSession(with items: [NSDraggingItem], event: NSEvent, source: NSDraggingSource) -> NSDraggingSession {
        if ExtensionDebugger.isSynthetic(event), let tab {
            return ExtensionDebugger.shared.syntheticDragBegan(in: tab, webView: self, event: event, source: source)
        }
        return super.beginDraggingSession(with: items, event: event, source: source)
    }

    override func otherMouseDown(with event: NSEvent) {
        if !ExtensionDebugger.isSynthetic(event), let tab { tab.browser?.pageWasClicked(tab) }
        super.otherMouseDown(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        // WebKit doesn't always report "no link" when the mouse leaves straight off a link.
        if tab?.hoveredLink != nil { tab?.hoveredLink = nil }
    }

    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        // An extension's right-click (chrome.debugger) gets the page's contextmenu event, not a
        // menu that would wait on screen for the user.
        if ExtensionDebugger.takesContextMenu() {
            DispatchQueue.main.async { menu.cancelTrackingWithoutAnimation() }
            return
        }
        let extensionItems = addTuffItems(to: menu)
        ExtensionMenus.shared.menuWillOpen(menu, in: self, tab: tab, extensionItems: extensionItems)
        #if DEBUG
        DebugHooks.pickFromContextMenu(menu)
        #endif
    }

    override func didCloseMenu(_ menu: NSMenu, with event: NSEvent?) {
        super.didCloseMenu(menu, with: event)
        ExtensionMenus.shared.menuDidClose()
    }

    /// Link and image URLs from the latest WebKit context-menu hit test (`proposedMenu`).
    private var lastContextLinkURL: URL?
    private var lastContextImageURL: URL?

    /// Tuff's changes to the menu WebKit made for the page: clearer titles, "Save … As…",
    /// extra link actions, and extensions' items. Returns the extensions' items (for `menus.onShown`).
    private func addTuffItems(to menu: NSMenu, element: AnyObject? = nil) -> [(extensionID: String, items: [NSMenuItem])] {
        let linkURL = Self.linkURL(element) ?? lastContextLinkURL ?? tab?.hoveredLink
        let imageURL = Self.imageURL(element) ?? lastContextImageURL
        // "Open Link" does what clicking the link does, so it is left out.
        menu.items.removeAll { $0.identifier?.rawValue == "WKMenuItemIdentifierOpenLink" }
        addPageItems(to: menu)
        // "New Window" requests land in `createWebViewWith`, which opens a tab — so say so.
        // (A web app has no tabs: they open in a card over the page.)
        let destination = WebAppMode.isActive ? "Peek" : "New Tab"
        for item in menu.items {
            switch item.identifier?.rawValue {
            case "WKMenuItemIdentifierOpenLinkInNewWindow": item.title = "Open Link in \(destination)"
            case "WKMenuItemIdentifierOpenImageInNewWindow": item.title = "Open Image in \(destination)"
            case "WKMenuItemIdentifierOpenFrameInNewWindow": item.title = "Open Frame in \(destination)"
            case "WKMenuItemIdentifierOpenMediaInNewWindow": item.title = "Open Video in \(destination)"
            default: break
            }
        }
        // A web app has no tabs: a link opens in Tuff, or in a card over the page.
        if WebAppMode.isActive {
            if let linkURL, ["http", "https"].contains(linkURL.scheme?.lowercased() ?? ""),
               let openIndex = menu.items.firstIndex(where: { $0.identifier?.rawValue == "WKMenuItemIdentifierOpenLinkInNewWindow" }) {
                menu.removeItem(at: openIndex)
                let tuffItem = NSMenuItem(title: "Open Link in Tuff", action: #selector(openContextLinkInTuff(_:)), keyEquivalent: "")
                tuffItem.target = self
                tuffItem.representedObject = linkURL
                menu.insertItem(tuffItem, at: openIndex)
                if tab?.browser?.peekTab !== tab {
                    let peekItem = NSMenuItem(title: "Open Link in Peek", action: #selector(openContextLinkInPeek(_:)), keyEquivalent: "")
                    peekItem.target = self
                    peekItem.representedObject = linkURL
                    menu.insertItem(peekItem, at: openIndex + 1)
                }
            }
        // Extra link actions: Split View, Incognito Window, Space submenu, and Copy Clean Link.
        } else if let linkURL, ["http", "https", "file"].contains(linkURL.scheme?.lowercased() ?? ""),
           let openIndex = menu.items.firstIndex(where: { $0.identifier?.rawValue == "WKMenuItemIdentifierOpenLinkInNewWindow" }) {
            var insertAt = openIndex + 1
            let splitItem = NSMenuItem(title: "Open Link in Split View", action: #selector(openContextLinkInSplit(_:)), keyEquivalent: "")
            splitItem.target = self
            splitItem.representedObject = linkURL
            menu.insertItem(splitItem, at: insertAt)
            insertAt += 1

            if ["http", "https"].contains(linkURL.scheme?.lowercased() ?? ""), tab?.browser?.peekTab !== tab {
                let peekItem = NSMenuItem(title: "Open Link in Peek", action: #selector(openContextLinkInPeek(_:)), keyEquivalent: "")
                peekItem.target = self
                peekItem.representedObject = linkURL
                menu.insertItem(peekItem, at: insertAt)
                insertAt += 1
            }

            if tab?.browser?.isPrivate == false {
                let item = NSMenuItem(title: "Open Link in New Window", action: #selector(openContextLinkInWindow(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = linkURL
                menu.insertItem(item, at: insertAt)
                insertAt += 1
            }

            let incognitoItem = NSMenuItem(title: "Open Link in Incognito Window", action: #selector(openContextLinkInIncognito(_:)), keyEquivalent: "")
            incognitoItem.target = self
            incognitoItem.representedObject = linkURL
            menu.insertItem(incognitoItem, at: insertAt)
            insertAt += 1

            if let browser = tab?.browser, browser.spaces.count > 1 {
                let spaceParent = NSMenuItem(title: "Open Link in Space", action: nil, keyEquivalent: "")
                let sub = NSMenu(title: "Open Link in Space")
                sub.autoenablesItems = false
                for space in browser.spaces {
                    let entry = NSMenuItem(title: space.name, action: #selector(openContextLinkInSpace(_:)), keyEquivalent: "")
                    entry.target = self
                    entry.representedObject = ContextSpaceLink(url: linkURL, spaceID: space.id)
                    entry.image = NSImage(systemSymbolName: space.icon, accessibilityDescription: space.name)
                    sub.addItem(entry)
                }
                spaceParent.submenu = sub
                menu.insertItem(spaceParent, at: insertAt)
            }
        }
        if let linkURL, ["http", "https"].contains(linkURL.scheme?.lowercased() ?? ""),
           let copyIndex = menu.items.firstIndex(where: { $0.identifier?.rawValue == "WKMenuItemIdentifierCopyLink" }) {
            let cleanItem = NSMenuItem(title: "Copy Clean Link", action: #selector(copyCleanContextLink(_:)), keyEquivalent: "")
            cleanItem.target = self
            cleanItem.representedObject = linkURL
            menu.insertItem(cleanItem, at: copyIndex + 1)
        }
        // "Download Image" / "Download Linked File" save straight to the downloads folder; each
        // gets a "Save … As…" beside it that asks for a name and place.
        for (identifier, title) in [
            ("WKMenuItemIdentifierDownloadImage", "Save Image As…"),
            ("WKMenuItemIdentifierDownloadLinkedFile", "Save Linked File As…"),
        ] {
            guard let index = menu.items.firstIndex(where: { $0.identifier?.rawValue == identifier }) else { continue }
            let saveAs = NSMenuItem(title: title, action: #selector(saveContextDownloadAs(_:)), keyEquivalent: "")
            saveAs.target = self
            saveAs.representedObject = menu.items[index]
            menu.insertItem(saveAs, at: index + 1)
        }
        // WebKit's image menu has Copy Image (the picture itself), not its URL.
        if let imageURL, !imageURL.absoluteString.isEmpty,
           let anchor = menu.items.firstIndex(where: { $0.identifier?.rawValue == "WKMenuItemIdentifierCopyImage" })
               ?? menu.items.firstIndex(where: { $0.title == "Save Image As…" })
               ?? menu.items.firstIndex(where: { $0.identifier?.rawValue == "WKMenuItemIdentifierDownloadImage" })
               ?? menu.items.firstIndex(where: { $0.identifier?.rawValue == "WKMenuItemIdentifierOpenImageInNewWindow" }) {
            let copyAddress = NSMenuItem(title: "Copy Image Address", action: #selector(copyContextImageAddress(_:)), keyEquivalent: "")
            copyAddress.target = self
            copyAddress.representedObject = imageURL
            menu.insertItem(copyAddress, at: anchor + 1)
        }
        guard let tab else { return [] }
        let extensionItems = ExtensionManager.shared.contextMenuItemsByExtension(for: tab)
        let extra = extensionItems.filter { !Self.menu(menu, listsItemsOf: $0.extensionID, $0.items) }.flatMap(\.items)
        if !extra.isEmpty {
            if menu.items.last?.isSeparatorItem == false { menu.addItem(.separator()) }
            extra.forEach { menu.addItem($0) }
        }
        Self.giveExtensionIcons(menu, extensionItems)
        Self.moveDeveloperItemsLast(menu)
        return extensionItems
    }

    /// What a right click on the page itself (not a link, picture or selection) offers besides
    /// Back / Forward / Reload, as in Chrome: saving, printing, Reader, sending, translating and
    /// the source. WebKit only puts Reload in that menu, so it marks the page's own menu.
    private func addPageItems(to menu: NSMenu) {
        let navigation = ["WKMenuItemIdentifierGoBack", "WKMenuItemIdentifierGoForward",
                          "WKMenuItemIdentifierReload", "WKMenuItemIdentifierStop"]
        guard let tab, tab.pdf == nil, let url = tab.url,
              ["http", "https", "file"].contains(url.scheme?.lowercased() ?? ""),
              let last = menu.items.lastIndex(where: { navigation.contains($0.identifier?.rawValue ?? "") }) else { return }
        let app = AppDelegate.shared
        var items: [NSMenuItem] = [.separator()]
        items.append(TuffMenuItem("Save Page As…", symbol: "square.and.arrow.down") {
            app?.savePageAs(nil)
        })
        items.append(TuffMenuItem("Print…", symbol: "printer") { app?.printPage(nil) })
        if ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
            if WebAppMode.isActive {
                items.append(TuffMenuItem("Open Page in Tuff", symbol: "arrow.up.forward.square") { [weak tab] in
                    if let url = tab?.url { WebAppMode.openInBrowser([url]) }
                })
            } else if tab.browser?.isPrivate == false {
                items.append(TuffMenuItem("Install Page as App…", symbol: "app.badge") { app?.installAsApp(nil) })
            }
        }
        let reading = tab.reader != nil
        items.append(TuffMenuItem(
            reading ? "Exit Reader Mode" : "Open in Reader Mode",
            symbol: reading ? "doc.plaintext.fill" : "doc.plaintext",
            enabled: reading || tab.canUseReader
        ) { [weak tab] in tab?.toggleReader() })
        items.append(.separator())
        if ["http", "https"].contains(url.scheme?.lowercased() ?? ""), !Sync.sendTargets.isEmpty {
            let targets = Sync.sendTargets.map { target in
                TuffMenuItem(target.name, symbol: target.symbol) { [weak tab] in
                    guard let tab, let url = tab.url else { return }
                    Sync.send(url, title: tab.displayTitle, to: target)
                }
            }
            items.append(TuffMenuItem(submenu: "Send to Device", symbol: "paperplane", items: targets))
        }
        items.append(TuffMenuItem(
            tab.translation != nil ? "Show Original" : "Translate to \(PageTranslation.name(of: PageTranslation.preferredTarget))",
            symbol: "translate"
        ) { [weak tab] in tab?.toggleTranslation() })
        if items.last?.isSeparatorItem == false { items.append(.separator()) }
        for (offset, item) in items.enumerated() { menu.insertItem(item, at: last + 1 + offset) }
        let source = TuffMenuItem("View Page Source", symbol: "chevron.left.forwardslash.chevron.right") {
            app?.viewSource(nil)
        }
        source.identifier = Self.viewSourceID
        let inspect = menu.items.firstIndex { $0.identifier?.rawValue == "WKMenuItemIdentifierInspectElement" }
        menu.insertItem(source, at: inspect ?? menu.items.count)
    }

    private static let viewSourceID = NSUserInterfaceItemIdentifier("TuffViewPageSource")

    /// View Page Source and Inspect Element go last, below extensions' items, as in Chrome.
    private static func moveDeveloperItemsLast(_ menu: NSMenu) {
        let tail = menu.items.filter { $0.identifier == viewSourceID || $0.identifier?.rawValue == "WKMenuItemIdentifierInspectElement" }
        guard let lastTail = tail.last, menu.items.last !== lastTail else { return }
        tail.forEach(menu.removeItem)
        // No separators left doubled up, or at the end, where those items were.
        var previousWasSeparator = true
        for item in menu.items {
            if item.isSeparatorItem, previousWasSeparator { menu.removeItem(item) } else { previousWasSeparator = item.isSeparatorItem }
        }
        if menu.items.last?.isSeparatorItem == false { menu.addItem(.separator()) }
        tail.forEach(menu.addItem)
    }

    /// Puts each extension's icon beside its items in the page's menu (its one item, or the
    /// submenu named after it), as Chrome does. WebKit leaves them without one, unless the
    /// extension gave an item an icon of its own.
    private static func giveExtensionIcons(_ menu: NSMenu, _ extensionItems: [(extensionID: String, items: [NSMenuItem])]) {
        let performAction = NSSelectorFromString("_performAction:")
        let reported = Dictionary(extensionItems.map { ($0.extensionID, $0.items) }, uniquingKeysWith: +)
        for (extensionID, context) in ExtensionManager.shared.contexts {
            let webExtension = context.webExtension
            let items = reported[extensionID] ?? []
            var titles = Set(items.map(\.title))
            if let name = webExtension.displayShortName { titles.insert(name) }
            if let name = webExtension.displayName { titles.insert(name) }
            let own = menu.items.filter { item in
                item.image == nil && (items.contains { $0 === item }
                    || (titles.contains(item.title) || ExtensionMenus.shared.hasItem(titled: item.title, from: extensionID))
                    && (item.action == performAction || item.hasSubmenu))
            }
            guard !own.isEmpty, let icon = webExtension.icon(for: CGSize(width: 16, height: 16)) else { continue }
            for item in own {
                let image = icon.copy() as? NSImage ?? icon
                image.size = NSSize(width: 16, height: 16)
                item.image = image
            }
        }
    }

    /// Whether WebKit already put this extension's items in the page's menu. It does for an
    /// extension with access to the site, under the extension's short name when it has several;
    /// Tuff adds the items of the others (Chrome shows them whatever the site access), and
    /// adding them again showed an extension twice.
    private static func menu(_ menu: NSMenu, listsItemsOf extensionID: String, _ items: [NSMenuItem]) -> Bool {
        let webExtension = ExtensionManager.shared.contexts[extensionID]?.webExtension
        var titles = Set(items.map(\.title))
        if let name = webExtension?.displayShortName { titles.insert(name) }
        if let name = webExtension?.displayName { titles.insert(name) }
        let performAction = NSSelectorFromString("_performAction:")
        return menu.items.contains { $0.action == performAction && titles.contains($0.title) }
    }

    /// Where the last right click (or Control-click) was, in the window: the menu WebKit opens
    /// for it comes later, with an event of its own whose location isn't the click's.
    private var lastMenuClick: (location: NSPoint, time: TimeInterval)?

    /// The menu WebKit is about to show (`Tab`'s `getContextMenuFromProposedMenu`), or nil for
    /// none. With "Native right-click menu" off, Tuff's card (`PageContextMenu`) takes its items
    /// and shows right away, and WebKit shows nothing: opening even an empty native menu held
    /// the card back by 100–200 ms. The items keep WebKit's actions, which still work.
    func proposedMenu(_ menu: NSMenu, element: AnyObject?) -> NSMenu? {
        lastContextLinkURL = Self.linkURL(element)
        lastContextImageURL = Self.imageURL(element)
        guard !AppSettings.shared.behavior.nativeContextMenu, let window, let state = tab?.browser,
              state.window === window else { return menu }
        #if DEBUG
        if DebugHooks.contextMenuPick != nil { return menu }
        #endif
        // An extension's synthetic right-click shows no menu at all.
        if ExtensionDebugger.takesContextMenu() { return nil }
        let extensionItems = addTuffItems(to: menu, element: element)
        ExtensionMenus.shared.menuWillOpen(menu, in: self, tab: tab, extensionItems: extensionItems)
        #if DEBUG
        DebugHooks.pickFromContextMenu(menu)
        #endif
        guard menu.items.contains(where: { !$0.isSeparatorItem && !$0.isHidden }) else { return menu }

        // Enabled states are worked out now, while the items are still in the menu WebKit made.
        menu.update()
        addImageFormats(to: menu, element: element)
        addMissingHistoryItems(to: menu)
        let click = lastMenuClick.flatMap { ProcessInfo.processInfo.systemUptime - $0.time < 5 ? $0.location : nil }
        showContextCard(menu, click: click, state: state)
        return nil
    }

    /// WebKit leaves out Back or Forward when there's nowhere to go; the card's row of icons
    /// shows both, the one that can't be used greyed out, so they stay where the hand expects.
    private func addMissingHistoryItems(to menu: NSMenu) {
        func index(_ name: String) -> Int? {
            menu.items.firstIndex { $0.identifier?.rawValue == "WKMenuItemIdentifier" + name }
        }
        func unavailable(_ title: String, _ name: String) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.identifier = NSUserInterfaceItemIdentifier("WKMenuItemIdentifier" + name)
            item.isEnabled = false
            return item
        }
        guard let first = index("GoBack") ?? index("GoForward") ?? index("Reload") ?? index("Stop") else { return }
        if index("GoBack") == nil { menu.insertItem(unavailable("Back", "GoBack"), at: first) }
        if index("GoForward") == nil, let back = index("GoBack") { menu.insertItem(unavailable("Forward", "GoForward"), at: back + 1) }
    }

    /// Makes "Download Image" (in Tuff's card) download the image as it is when clicked, and
    /// offer other formats in a submenu.
    private func addImageFormats(to menu: NSMenu, element: AnyObject?) {
        guard let index = menu.items.firstIndex(where: { $0.identifier?.rawValue == "WKMenuItemIdentifierDownloadImage" }) else { return }
        let original = menu.items[index]
        let split = SplitMenuItem(title: original.title, action: #selector(downloadImage(_:)), keyEquivalent: "")
        split.identifier = original.identifier
        split.target = self
        split.representedObject = original
        split.isEnabled = original.isEnabled
        let formats = NSMenu(title: original.title)
        formats.autoenablesItems = false
        let asIs = NSMenuItem(
            title: Self.imageFileExtension(element).map { "Original (.\($0))" } ?? "Original",
            action: #selector(downloadImage(_:)), keyEquivalent: ""
        )
        asIs.target = self
        asIs.representedObject = original
        formats.addItem(asIs)
        formats.addItem(.separator())
        for (tag, format) in ImageFormat.allCases.enumerated() {
            let item = NSMenuItem(title: format.title, action: #selector(downloadImage(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = original
            item.tag = tag + 1
            formats.addItem(item)
        }
        split.submenu = formats
        menu.removeItem(at: index)
        menu.insertItem(split, at: index)
    }

    /// The right-clicked image's file extension, from WebKit's hit test: its type if WebKit
    /// knows it, else its address.
    private static func imageFileExtension(_ element: AnyObject?) -> String? {
        if let mime = hitTestValue(element, "imageMIMEType") as? String, let type = UTType(mimeType: mime),
           let ext = type.preferredFilenameExtension {
            return ext == "jpeg" ? "jpg" : ext
        }
        if let url = imageURL(element), ["http", "https", "file"].contains(url.scheme ?? ""),
           let type = UTType(filenameExtension: url.pathExtension), type.conforms(to: .image) {
            return url.pathExtension.lowercased()
        }
        return nil
    }

    /// Runs WebKit's Download Image, in a format of its own when the item's tag names one
    /// (`ImageFormat.allCases[tag - 1]`).
    @objc private func downloadImage(_ sender: NSMenuItem) {
        guard let original = sender.representedObject as? NSMenuItem, let action = original.action else { return }
        let formats = ImageFormat.allCases
        contextFormatRequested = formats.indices.contains(sender.tag - 1) ? (formats[sender.tag - 1], Date()) : nil
        NSApp.sendAction(action, to: original.target, from: original)
    }

    private final class ContextSpaceLink: NSObject {
        let url: URL
        let spaceID: UUID
        init(url: URL, spaceID: UUID) {
            self.url = url
            self.spaceID = spaceID
        }
    }

    private static func hitTestValue(_ element: AnyObject?, _ key: String) -> Any? {
        guard let object = element as? NSObject, object.responds(to: NSSelectorFromString("hitTestResult")),
              let hit = object.value(forKey: "hitTestResult") as? NSObject,
              hit.responds(to: NSSelectorFromString(key)) else { return nil }
        return hit.value(forKey: key)
    }

    private static func linkURL(_ element: AnyObject?) -> URL? {
        hitTestValue(element, "absoluteLinkURL") as? URL
    }

    static func imageURL(_ element: AnyObject?) -> URL? {
        hitTestValue(element, "absoluteImageURL") as? URL
    }

    @objc private func openContextLinkInSplit(_ sender: NSMenuItem) {
        guard let rawURL = sender.representedObject as? URL, let tab, let browser = tab.browser else { return }
        let url = AppSettings.shared.mods.stripTrackingParams ? TrackingParameters.cleaned(rawURL) : rawURL
        let created = browser.newTab(url: url, select: false, after: tab)
        browser.split(with: created)
    }

    @objc private func openContextLinkInTuff(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        WebAppMode.openInBrowser([url])
    }

    @objc private func openContextLinkInPeek(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL, let tab, let browser = tab.browser else { return }
        browser.peek(url, from: tab)
    }

    @objc private func openContextLinkInWindow(_ sender: NSMenuItem) {
        guard let rawURL = sender.representedObject as? URL else { return }
        let url = AppSettings.shared.mods.stripTrackingParams ? TrackingParameters.cleaned(rawURL) : rawURL
        AppDelegate.shared?.openWindow(urls: [url])
    }

    @objc private func openContextLinkInIncognito(_ sender: NSMenuItem) {
        guard let rawURL = sender.representedObject as? URL else { return }
        let url = AppSettings.shared.mods.stripTrackingParams ? TrackingParameters.cleaned(rawURL) : rawURL
        AppDelegate.shared?.openIncognitoWindow(url: url)
    }

    @objc private func openContextLinkInSpace(_ sender: NSMenuItem) {
        guard let payload = sender.representedObject as? ContextSpaceLink, let browser = tab?.browser,
              let space = browser.spaces.first(where: { $0.id == payload.spaceID }) else { return }
        let url = AppSettings.shared.mods.stripTrackingParams ? TrackingParameters.cleaned(payload.url) : payload.url
        browser.newTab(url: url, select: false, in: space)
        browser.show(Toast(symbol: "square.stack", text: "Opened in \(space.name)"))
    }

    @objc private func copyCleanContextLink(_ sender: NSMenuItem) {
        guard let rawURL = sender.representedObject as? URL else { return }
        let cleaned = TrackingParameters.cleaned(rawURL)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(cleaned.absoluteString, forType: .string)
        tab?.browser?.show(Toast(symbol: "sparkles", text: cleaned == rawURL ? "Copied link" : "Copied clean link"))
    }

    @objc private func copyContextImageAddress(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.absoluteString, forType: .string)
        tab?.browser?.show(Toast(symbol: "link", text: "Copied image address"))
    }

    /// Runs WebKit's own Download Image / Download Linked File (which handles blob: and data:
    /// images, and the page's cookies), marking the download it creates as one to ask about
    /// (`Tab.webView(_:contextMenuDidCreateDownload:)`).
    @objc private func saveContextDownloadAs(_ sender: NSMenuItem) {
        guard let original = sender.representedObject as? NSMenuItem, let action = original.action else { return }
        contextSaveAsRequested = Date()
        NSApp.sendAction(action, to: original.target, from: original)
    }
}

enum WebEngine {
    /// We present as Safari: it is the same engine, and it is what sites (and FairPlay DRM
    /// players such as Netflix, Spotify, Disney+) expect from WebKit on a Mac.
    static let userAgentApplicationName: String = {
        var version = "18.6"
        let plist = URL(fileURLWithPath: "/Applications/Safari.app/Contents/Info.plist")
        if let dict = NSDictionary(contentsOf: plist), let v = dict["CFBundleShortVersionString"] as? String, !v.isEmpty {
            version = v
        }
        return "Version/\(version) Safari/605.1.15"
    }()

    // MARK: Caches

    /// Tells WebKit this app is a multi-page browser without the unbounded back/forward process
    /// retention of `PrimaryWebBrowser` (`2`).
    ///
    /// WebKit sizes its caches by "cache model": `0` (`DocumentViewer`) is for single-page embeds,
    /// `1` (`DocumentBrowser`) keeps a moderate disk/decoded-resource cache and small back/forward
    /// cache, and `2` (`PrimaryWebBrowser`) keeps large suspended cross-origin processes and view
    /// snapshots alive for hours. `DocumentBrowser` keeps revisits fast without pinning hundreds of
    /// megabytes of idle `SuspendedPageProxy` processes and unmapped snapshots.
    ///
    /// Two related switches were tried and deliberately left off: a spare web content process
    /// kept warm for the next tab, and a cache of the processes of sites just left. WebKit
    /// parks such processes suspended, and attaching a page to a suspended process blocks the
    /// main thread while it issues sandbox extensions to it: 0.3–0.6 s in about half the
    /// tries measured, and occasionally 5 s. A fresh process costs about 40 ms.
    /// Shared `WKProcessPool` across standard web views so each `WKWebViewConfiguration()` does not
    /// allocate its own C++ `WebProcessPool` and timer set (prewarming and process cache stay off).
    private static let sharedProcessPool: AnyObject? = WKWebViewConfiguration().value(forKey: "processPool") as AnyObject?

    private static let cacheModel: Void = {
        typealias SetCacheModel = @convention(c) (UnsafeRawPointer?, UInt32) -> Void
        guard let symbol = dlsym(dlopen(nil, RTLD_NOW), "WKContextSetCacheModel"),
              let pool = sharedProcessPool as? NSObject else { return }
        let apiObject = NSSelectorFromString("_apiObject")
        guard pool.responds(to: apiObject), let context = pool.perform(apiObject)?.toOpaque() else { return }
        let documentBrowser: UInt32 = 1
        unsafeBitCast(symbol, to: SetCacheModel.self)(context, documentBrowser)
    }()
    private static let closeWebViewSelector = NSSelectorFromString("_close")
    private static let clearBackForwardCacheSelector = NSSelectorFromString("_clearBackForwardCache")

    /// Explicitly tears down a web view's `WebPageProxy`, back/forward list, and view snapshots
    /// immediately rather than waiting for WebKit/autorelease cleanup.
    static func closeWebView(_ view: WKWebView) {
        view.stopLoading()
        view.navigationDelegate = nil
        view.uiDelegate = nil
        (view as? TuffWebView)?.tab = nil
        if view.responds(to: closeWebViewSelector) {
            view.perform(closeWebViewSelector)
        } else {
            view.loadHTMLString("", baseURL: nil)
        }
    }

    /// Drops suspended back/forward pages (and their parked `WebContent` processes) from `view`
    /// without affecting the page currently on screen.
    static func clearBackForwardCache(of view: WKWebView) {
        guard view.responds(to: clearBackForwardCacheSelector) else { return }
        view.perform(clearBackForwardCacheSelector)
    }

    // MARK: Web views

    /// The content world Tuff's own page scripts share (picture in picture, passwords, the live
    /// favicon, translation, unsaved-input tracking). Pages can't see into it. Each world is a
    /// whole JavaScript global object of its own in every frame a script runs in, so they share
    /// one rather than having a world each; every script keeps to its own `__tuff…` global.
    static let scriptWorld = WKContentWorld.world(name: "Tuff")

    /// URL match patterns for subframe user scripts that only apply to HTTP(S) web frames.
    /// Unscoped subframe scripts make WebKit parse and run them (and instantiate their content
    /// world) inside every `about:srcdoc`, `about:blank`, `data:`, and `blob:` iframe.
    static let webURLPatterns = ["http://*/*", "https://*/*"]
    /// HTTP(S) web frames plus local `file://` documents.
    static let webAndFileURLPatterns = ["http://*/*", "https://*/*", "file:///*"]
    /// Secure web origins (HTTPS and loopback HTTP) for APIs gated on `isSecureContext`.
    static let secureWebURLPatterns = [
        "https://*/*", "http://localhost/*", "http://*.localhost/*", "http://127.0.0.1/*", "http://[::1]/*",
    ]

    static func makeConfiguration(dataStore: WKWebsiteDataStore = DataStores.website) -> WKWebViewConfiguration {
        let settings = AppSettings.shared
        _ = cacheModel
        let config = WKWebViewConfiguration()
        if let pool = sharedProcessPool {
            config.setValue(pool, forKey: "processPool")
        }
        config.websiteDataStore = dataStore
        WebCryptoKey.attach(to: dataStore)
        config.applicationNameForUserAgent = userAgentApplicationName
        config.allowsAirPlayForMediaPlayback = true
        config.upgradeKnownHostsToHTTPS = settings.privacy.upgradeToHTTPS
        switch settings.privacy.autoplay {
        case .allow: config.mediaTypesRequiringUserActionForPlayback = []
        case .muted: config.mediaTypesRequiringUserActionForPlayback = .audio
        case .never: config.mediaTypesRequiringUserActionForPlayback = .all
        }
        config.preferences.isElementFullscreenEnabled = true
        PictureInPicture.enable(config.preferences)
        config.preferences.isFraudulentWebsiteWarningEnabled = settings.privacy.fraudWarnings
        config.preferences.minimumFontSize = settings.advanced.minimumFontSize
        config.preferences.javaScriptCanOpenWindowsAutomatically = !settings.privacy.blockPopups
        if config.preferences.responds(to: NSSelectorFromString("_setDeveloperExtrasEnabled:")) {
            config.preferences.setValue(settings.advanced.webInspector, forKey: "developerExtrasEnabled")
        }
        config.defaultWebpagePreferences.allowsContentJavaScript = settings.privacy.javaScript
        // Pages get the system's fonts, not ones the user installed themselves — as in Safari,
        // where it also stops sites fingerprinting you by your font list. It is here for
        // speed: giving each new web content process access to those font files blocks the
        // main thread (46 ms per new tab and per cross-site navigation with three Adobe fonts
        // installed, and seconds if the process had been parked). Private preference; skipped
        // if this version of WebKit doesn't have it.
        if config.preferences.responds(to: NSSelectorFromString("_setShouldAllowUserInstalledFonts:")) {
            config.preferences.setValue(false, forKey: "shouldAllowUserInstalledFonts")
        }
        // Fonts and a proxy set by extensions (chrome.fontSettings, chrome.proxy).
        let extensionSettings = ExtensionSettings.shared
        if extensionSettings.hasFontChoices { extensionSettings.applyFonts(to: config.preferences) }
        if extensionSettings.hasProxy { extensionSettings.applyProxy(to: [dataStore]) }
        // Only attach the extension controller to Incognito web views when at least one enabled
        // extension is explicitly approved for Incognito: otherwise WebKit sends every Incognito
        // subresource load through `WKWebExtensionController` on the main thread, scanning every
        // open tab in the main window (and deep-copying its `WKWebViewConfiguration`) looking for
        // a tab that isn't visible to extensions.
        if dataStore.isPersistent || ExtensionManager.shared.hasIncognitoExtensions {
            config.webExtensionController = ExtensionManager.shared.controller
        }
        // Extension URLs read back as themselves, as in Chrome. WebKit otherwise turns an
        // extension URL put into a page (an <img src>, a link) into "webkit-masked-url://hidden/"
        // when read, even for the extension's own content script, and extensions that copy it
        // (Material Icons for GitHub moves an <img>'s src into a CSS background) end up pointing
        // at nothing. Hiding them bought little: extension IDs are Chrome's, so pages can already
        // probe for an extension's web-accessible files, as they can in Chrome.
        if config.responds(to: NSSelectorFromString("_setMaskedURLSchemes:")) {
            config.setValue(NSSet(), forKey: "maskedURLSchemes")
        }
        if dataStore.isPersistent { ExtensionCookieAccess.shared.watch(dataStore) }
        config.setURLSchemeHandler(InternalPageHandler.shared, forURLScheme: InternalPage.scheme)
        config.setURLSchemeHandler(VideoStream.shared, forURLScheme: VideoStream.scheme)
        fillUserContent(config.userContentController, dataStore: dataStore)
        return config
    }

    /// Tuff's page scripts, message handlers and rule lists, in a new tab's controller.
    static func fillUserContent(_ controller: WKUserContentController, dataStore: WKWebsiteDataStore) {
        ExtensionStoreBridge.install(into: controller)
        PictureInPicture.install(into: controller)
        MediaSessionHook.install(into: controller)
        PageSpeech.install(into: controller)
        PageDevices.install(into: controller)
        VideoPageHandler.install(into: controller)
        MailPageHandler.install(into: controller)
        LiveFavicon.install(into: controller)
        WebAppBadge.install(into: controller)
        PopupBlocker.install(into: controller)
        GlobalPrivacyControl.install(into: controller)
        Passkeys.install(into: controller)
        PasswordAutofill.install(into: controller)
        ContactAutofill.install(into: controller)
        PageTranslator.install(into: controller) { ($0 as? TuffWebView)?.tab }
        WebNotifications.install(into: controller, isPrivate: !dataStore.isPersistent)
        EmbeddedSignIn.install(into: controller)
        Tab.installUnsavedInputTracking(into: controller)
        // Scripts extensions register at run time. Incognito windows only receive dynamic content
        // scripts from extensions explicitly approved for Incognito (`allowIncognito == true`).
        if dataStore.isPersistent {
            ExtensionContentScripts.shared.attach(controller, incognito: false)
            ExtensionExternalMessaging.shared.attach(controller)
            ExtensionWebAuthn.shared.attach(controller)
            ExtensionWebRequestBlocking.shared.attach(controller)
            ExtensionMenus.shared.attach(controller)
            ExtensionCapture.shared.attach(controller)
        } else {
            ExtensionContentScripts.shared.attach(controller, incognito: true)
        }
        SiteSettings.shared.attachContentRules(to: controller, incognito: !dataStore.isPersistent)
        SiteMods.shared.attach(controller)
        ContentBlocker.shared.attach(controller)
        InternalPageHandler.shared.attach(controller)
        controller.add(CertificateErrorHandler.shared, contentWorld: .page, name: CertificateErrorHandler.name)
        controller.add(HTTPSWarningHandler.shared, contentWorld: .page, name: HTTPSWarningHandler.name)
        #if DEBUG
        DebugHooks.installPageTracer(into: controller)
        #endif
    }

    /// Gives a pop-up (`window.open`, a link with a target) a controller of its own, filled like
    /// a new tab's. WebKit hands `createWebViewWith` a copy of the opener's configuration, and the
    /// copy shares the opener's controller: the blocker's lists and scripts, set for each page's
    /// site before it loads (`ContentBlocker.prepare`), would then follow whichever of the two
    /// navigated last. WebKit only requires the configuration to be the one it gave (the opener
    /// it is related to); `window.opener` and `postMessage` don't depend on the controller.
    static func giveOwnUserContent(to configuration: WKWebViewConfiguration) {
        let controller = WKUserContentController()
        configuration.userContentController = controller
        fillUserContent(controller, dataStore: configuration.websiteDataStore)
    }

    static func makeWebView(configuration: WKWebViewConfiguration? = nil, dataStore: WKWebsiteDataStore = DataStores.website) -> TuffWebView {
        let config = configuration ?? makeConfiguration(dataStore: dataStore)
        #if DEBUG
        LaunchClock.mark("configuration")
        #endif
        let view = TuffWebView(frame: NSRect(x: 0, y: 0, width: 1024, height: 768), configuration: config)
        view.allowsMagnification = true
        view.autoresizingMask = [.width, .height]
        applyLiveSettings(to: view)
        if TestCopy.isInBackground { ExtensionDebugger.setWindowOcclusionDetectionEnabled(false, on: view) }
        ExtensionDNR.shared.attachIfMonitoring(view, isPrivate: !dataStore.isPersistent)
        return view
    }

    /// Settings a web view can take on without being rebuilt. Called for new web views and
    /// for every open one whenever these settings change.
    static func applyLiveSettings(to view: WKWebView) {
        let settings = AppSettings.shared
        let tab = (view as? TuffWebView)?.tab
        view.customUserAgent = SiteSettings.shared.resolvedUserAgent(for: tab?.url, incognito: tab?.browser?.isPrivate ?? false)
        view.allowsBackForwardNavigationGestures = settings.advanced.swipeNavigation
        view.allowsLinkPreview = settings.advanced.linkPreviews
        view.isInspectable = settings.advanced.webInspector
        let preferences = view.configuration.preferences
        // WebKit's own pop-up blocker: off by default on macOS, where any script could open
        // tabs (and take the window over) without a click. With it on, `window.open` still
        // works from a click or key handler, and target=_blank links are unaffected.
        preferences.javaScriptCanOpenWindowsAutomatically = !settings.privacy.blockPopups
        let dataStore = (view as? TuffWebView)?.websiteDataStore ?? view.configuration.websiteDataStore
        SiteSettings.applyCookiePolicy(to: [dataStore])
        preferences.minimumFontSize = settings.advanced.minimumFontSize
        PictureInPicture.enable(preferences)
        preferences.isFraudulentWebsiteWarningEnabled = settings.privacy.fraudWarnings
        if preferences.responds(to: NSSelectorFromString("_setDeveloperExtrasEnabled:")) {
            preferences.setValue(settings.advanced.webInspector, forKey: "developerExtrasEnabled")
        }
    }

    static func errorPage(for error: Error, url: URL?) -> String {
        let ns = error as NSError
        let host = url?.displayHost ?? "this page"
        let (icon, title, message) = describe(ns, host: host)
        let code = ns.domain == NSURLErrorDomain ? "NSURLError \(ns.code)" : "\(ns.domain) \(ns.code)"
        return statusPage(
            title: title,
            heading: title,
            message: message,
            detail: [url?.absoluteString, code].compactMap { $0 }.joined(separator: "  ·  "),
            icon: icon,
            tone: .neutral,
            buttons: [
                .init(label: "Try Again", primary: true, key: "↩", action: "location.reload()"),
                .init(label: "Go Back", primary: false, key: nil, action: "history.back()", needsHistory: true),
            ]
        )
    }

    /// A friendlier title, message and icon for the errors people actually hit.
    private static func describe(_ error: NSError, host: String) -> (StatusIcon, String, String) {
        guard error.domain == NSURLErrorDomain else {
            return (.warning, "Can’t open \(host)", error.localizedDescription)
        }
        switch URLError.Code(rawValue: error.code) {
        case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed, .internationalRoamingOff:
            return (.offline, "You’re offline", "Tuff couldn’t reach \(host) because this Mac isn’t connected to the internet. Check Wi-Fi or your network cable, then try again.")
        case .cannotFindHost, .dnsLookupFailed:
            return (.notFound, "Can’t find \(host)", "No server answers to that address. Check the spelling, or the site may be down or no longer exist.")
        case .timedOut:
            return (.clock, "\(host) took too long to respond", "The site may be busy or down. Try again in a moment.")
        case .cannotConnectToHost:
            return (.unplugged, "\(host) refused to connect", "The server is there but isn’t accepting connections right now.")
        case .fileDoesNotExist, .noPermissionsToReadFile:
            return (.document, "This page doesn’t exist", "There’s nothing at this address.")
        case .badURL, .unsupportedURL:
            return (.warning, "Can’t open this address", "Tuff doesn’t know how to open it. Check that it’s typed correctly.")
        default:
            return (.warning, "Can’t open \(host)", error.localizedDescription)
        }
    }

    enum StatusIcon {
        case offline, notFound, clock, unplugged, document, warning, shield

        /// 24×24 stroke paths, drawn in the page's icon tile.
        var path: String {
            switch self {
            case .offline: return #"<path d="M2 8.8a15 15 0 0 1 20 0M5 12.6a10 10 0 0 1 9.5-2.4M8.5 16.1a5 5 0 0 1 4.6-1.3"/><path d="M12 20h.01"/><path d="m3 3 18 18"/>"#
            case .notFound: return #"<circle cx="11" cy="11" r="7"/><path d="m20 20-3.5-3.5"/><path d="M9.2 9.2a2 2 0 1 1 2.6 2.1c-.5.2-.8.6-.8 1.1v.4"/><path d="M11 15h.01"/>"#
            case .clock: return #"<circle cx="12" cy="12" r="9"/><path d="M12 7v5l3 2"/>"#
            case .unplugged: return #"<path d="m19 5 3-3M2 22l3-3"/><path d="M6.3 20.3a2.4 2.4 0 0 0 3.4 0L12 18l-6-6-2.3 2.3a2.4 2.4 0 0 0 0 3.4z"/><path d="M7.5 13.5 10 11M10.5 16.5 13 14"/><path d="m12 6 6 6 2.3-2.3a2.4 2.4 0 0 0 0-3.4l-2.6-2.6a2.4 2.4 0 0 0-3.4 0z"/>"#
            case .document: return #"<path d="M14 3H7a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V8z"/><path d="M14 3v5h5"/><path d="m9.5 12.5 5 5M14.5 12.5l-5 5"/>"#
            case .warning: return #"<path d="M10.3 3.9 1.8 18a2 2 0 0 0 1.7 3h17a2 2 0 0 0 1.7-3L13.7 3.9a2 2 0 0 0-3.4 0z"/><path d="M12 9v4M12 17h.01"/>"#
            case .shield: return #"<path d="M12 3 4 6v6c0 4.5 3.4 8.2 8 9 4.6-.8 8-4.5 8-9V6z"/><path d="M12 8v4M12 16h.01"/>"#
            }
        }
    }

    enum StatusTone { case neutral, warning }

    struct StatusButton {
        var label: String
        var primary: Bool
        /// A key chip shown inside the button; ↩ also presses it from the keyboard.
        var key: String?
        /// JavaScript run on click.
        var action: String
        /// Hidden when there's no page to go back to.
        var needsHistory = false
    }

    /// The shared look of Tuff's error pages: an icon tile, a heading, a message, an optional
    /// small detail line (address, error code) and a row of buttons. Takes the accent of the
    /// space in front, like `tuff://history`.
    static func statusPage(
        title: String, heading: String, message: String, detail: String?,
        icon: StatusIcon, tone: StatusTone, buttons: [StatusButton], script: String = ""
    ) -> String {
        func escape(_ s: String) -> String {
            s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
        }
        let accent = BrowserState.active.baseTint.derivedAccent.hexString
        let iconColor = tone == .warning ? "var(--warn)" : "var(--accent)"
        let buttonHTML = buttons.map { b in
            let classes = [b.primary ? "primary" : "quiet", b.needsHistory ? "needs-history" : nil].compactMap { $0 }.joined(separator: " ")
            let key = b.key.map { "<kbd>\(escape($0))</kbd>" } ?? ""
            let enter = b.key == "↩" ? " data-enter" : ""
            return "<button class=\"\(classes)\"\(enter) onclick=\"\(escape(b.action))\">\(escape(b.label))\(key)</button>"
        }.joined(separator: "\n      ")
        return """
        <!doctype html><html><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>\(escape(title))</title>
        <style>
          :root {
            color-scheme: light dark;
            --accent: \(accent); --warn: #d9822b;
            --fg: #1d1d1f; --dim: rgba(0,0,0,.56); --faint: rgba(0,0,0,.36);
            --bg: #f6f5f3; --field: rgba(0,0,0,.055); --hover: rgba(0,0,0,.08); --line: rgba(0,0,0,.08);
          }
          @media (prefers-color-scheme: dark) {
            :root {
              --warn: #f0a04b;
              --fg: #f2f2f4; --dim: rgba(255,255,255,.58); --faint: rgba(255,255,255,.34);
              --bg: #1b1b1e; --field: rgba(255,255,255,.07); --hover: rgba(255,255,255,.11); --line: rgba(255,255,255,.08);
            }
          }
          * { box-sizing: border-box; }
          html, body { height: 100%; }
          body { margin: 0; display: grid; place-items: center; padding: 24px;
                 font: 14px/1.5 -apple-system, system-ui; background: var(--bg); color: var(--fg);
                 -webkit-font-smoothing: antialiased; }
          main { width: 100%; max-width: 460px; text-align: center; animation: in .35s cubic-bezier(.2,.8,.2,1) both; }
          @keyframes in { from { opacity: 0; transform: translateY(6px); } }
          @media (prefers-reduced-motion: reduce) { main { animation: none; } }
          .tile { width: 64px; height: 64px; margin: 0 auto 22px; border-radius: 18px; display: grid; place-items: center;
                  color: \(iconColor); background: color-mix(in srgb, \(iconColor) 14%, transparent);
                  box-shadow: inset 0 0 0 1px color-mix(in srgb, \(iconColor) 22%, transparent); }
          .tile svg { width: 30px; height: 30px; }
          h1 { font-size: 21px; font-weight: 650; letter-spacing: -0.015em; line-height: 1.25; margin: 0 0 8px;
               overflow-wrap: anywhere; }
          p { color: var(--dim); margin: 0 auto; max-width: 400px; }
          .detail { margin: 14px auto 0; max-width: 100%; color: var(--faint); font: 11.5px/1.4 ui-monospace, SFMono-Regular, Menlo, monospace;
                    white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
          .buttons { display: flex; gap: 8px; justify-content: center; flex-wrap: wrap; margin-top: 26px; }
          button { font: 600 13px -apple-system, system-ui; height: 32px; padding: 0 14px; border-radius: 9px; border: 0;
                   display: inline-flex; align-items: center; gap: 8px; cursor: pointer; color: var(--fg); background: var(--field);
                   transition: background .12s, transform .12s, filter .12s; }
          button:hover { background: var(--hover); }
          button:active { transform: scale(.97); }
          button.primary { background: var(--accent); color: #fff; }
          button.primary:hover { filter: brightness(1.08); background: var(--accent); }
          button.quiet { background: none; color: var(--dim); }
          button.quiet:hover { background: var(--field); color: var(--fg); }
          button:focus-visible { outline: 2px solid color-mix(in srgb, var(--accent) 70%, transparent); outline-offset: 2px; }
          kbd { font: 600 11px -apple-system, system-ui; padding: 1px 5px; border-radius: 5px; background: rgba(255,255,255,.22); }
          button:not(.primary) kbd { background: var(--field); }
          body.no-history .needs-history { display: none; }
        </style></head>
        <body><main>
          <div class="tile"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round">\(icon.path)</svg></div>
          <h1>\(escape(heading))</h1>
          <p>\(escape(message))</p>
          \(detail.map { "<div class=\"detail\" title=\"\(escape($0))\">\(escape($0))</div>" } ?? "")
          <div class="buttons">
            \(buttonHTML)
          </div>
        </main>
        <script>
          if (history.length <= 1) document.body.classList.add('no-history');
          addEventListener('keydown', e => {
            if (e.key === 'Enter' && !e.metaKey && !e.ctrlKey && !e.altKey && document.activeElement === document.body) {
              const b = document.querySelector('button[data-enter]'); if (b) { e.preventDefault(); b.click(); }
            }
          });
          \(script)
        </script>
        </body></html>
        """
    }
}

extension WKWebView {
    /// Every frame of the page, the main one first, cross-origin ones included (WebKit's
    /// private `_frames:`). Nil when that isn't there; then only the main frame can be reached.
    func allFrames(_ completion: @escaping ([WKFrameInfo]?) -> Void) {
        frameTree { root in
            var frames: [WKFrameInfo] = []
            func walk(_ node: AnyObject?) {
                guard let node else { return }
                if let info = node.value(forKey: "info") as? WKFrameInfo { frames.append(info) }
                for child in node.value(forKey: "childFrames") as? [AnyObject] ?? [] { walk(child) }
            }
            walk(root)
            completion(frames.isEmpty ? nil : frames)
        }
    }

    /// The page's `_WKFrameTreeNode`, which has `info` and `childFrames`.
    func frameTree(_ completion: @escaping (AnyObject?) -> Void) {
        let selector = NSSelectorFromString("_frames:")
        typealias Frames = @convention(c) (AnyObject, Selector, @escaping @convention(block) (AnyObject?) -> Void) -> Void
        guard let method = class_getInstanceMethod(WKWebView.self, selector) else { completion(nil); return }
        unsafeBitCast(method_getImplementation(method), to: Frames.self)(self, selector, completion)
    }

    /// Shows the items of a menu WebKit made in Tuff's card (`PageContextMenu`), at `click` (a
    /// point in the window) or else the mouse. The items move to the card and keep their actions.
    func showContextCard(_ menu: NSMenu, click: NSPoint?, state: BrowserState) {
        guard let window else { return }
        let holder = NSMenu(title: menu.title)
        holder.autoenablesItems = false
        let items = menu.items
        menu.removeAllItems()
        items.forEach(holder.addItem)

        let location = click ?? window.mouseLocationOutsideOfEventStream
        let bounds = window.contentView?.bounds ?? window.frame
        state.pageContextMenu?.close()
        let card = PageContextMenu(
            items: holder, point: CGPoint(x: location.x, y: bounds.height - location.y), areaWidth: bounds.width, state: state
        )
        card.onClose = { ExtensionMenus.shared.menuDidClose() }
        state.pageContextMenu = card
    }
}
