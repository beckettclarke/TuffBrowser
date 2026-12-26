import UIKit
import WebKit

/// Tuff's answers to the API calls `ExtensionCompat` passes on, those that lean on the iPhone app. A call that isn't
/// here fails, as it does in a browser without it.
final class ExtensionAPIBridge: ExtensionAPISupport {
    static let shared = ExtensionAPIBridge()

    override var profileID: UUID { MainActor.assumeIsolated { extensions.browser?.shownProfileID ?? AppSettings.shared.profileID } }

    /// Answers a call, if that's what the address is. False if it's a page to open.
    @MainActor
    func answer(_ url: URL, context: WKWebExtensionContext, completion: @escaping (Error) -> Void) -> Bool {
        if url.scheme == ExtensionSidePanel.scheme {
            completion(ExtensionSidePanel.shared.answer(url, context: context))
            return true
        }
        guard url.scheme == Self.scheme else { return false }
        let (namespace, method, args) = Self.parse(url)
        extensions.trace("api \(namespace).\(method)")
        let finish: (Any?) -> Void = { completion(Self.reply(["value": $0 ?? NSNull()])) }
        let fail: (Error) -> Void = { completion(Self.reply(["error": $0.localizedDescription])) }
        do {
            try checkPermission(namespace: namespace, method: method, args: args, context: context)
            if try performShared(namespace: namespace, method: method, args: args, context: context, finish: finish, fail: fail) { return true }
            try perform(namespace: namespace, method: method, args: args, context: context, finish: finish, fail: fail)
        } catch {
            fail(error)
        }
        return true
    }

    @MainActor
    func extensionUnloaded(_ id: String) {
        ExtensionBadgeColors.shared.extensionUnloaded(id)
        ExtensionNotifications.shared.extensionUnloaded(id)
        ExtensionIdentity.shared.extensionUnloaded(id)
        ExtensionTTS.shared.extensionUnloaded(id)
        ExtensionPresence.shared.keepAwake(false, extensionID: id)
    }

    /// The tab at an index the shim gave (see `ExtensionEventHost.index`), or the showing one.
    @MainActor
    func tab(_ index: Any?) throws -> WebTab {
        let tabs = extensions.window.tabs
        guard let index, !(index is NSNull) else {
            guard let tab = extensions.window.activeTab else { throw APIError("There is no tab.") }
            return tab
        }
        guard let index = index as? Int, tabs.indices.contains(index) else { throw APIError("No tab with that id.") }
        return tabs[index]
    }

    @MainActor
    private func perform(
        namespace: String, method: String, args: [String: Any], context: WKWebExtensionContext,
        finish: @escaping (Any?) -> Void, fail: @escaping (Error) -> Void
    ) throws {
        let id = context.uniqueIdentifier
        guard let browser = extensions.browser else { throw APIError("Tuff is still starting.") }
        switch (namespace, method) {
        case ("__events", "subscribe"):
            if let event = args["event"] as? String { ExtensionEventPush.shared.subscribe(extensionID: id, event: event, context: context) }
            finish(nil)

        case ("browsingData", "remove"): removeData(args["dataToRemove"] as? [String: Any] ?? [:], args, finish)
        case ("browsingData", "removeCache"): removeData(["cache": true], args, finish)
        case ("browsingData", "removeCookies"): removeData(["cookies": true], args, finish)
        case ("browsingData", "removeLocalStorage"): removeData(["localStorage": true], args, finish)
        case ("browsingData", "removeHistory"): removeData(["history": true], args, finish)
        case ("browsingData", "settings"):
            finish(["options": ["since": 0], "dataToRemove": Self.removableDataTypes, "dataRemovalPermitted": Self.removableDataTypes])

        case ("management", "setEnabled"):
            guard let enabled = args["enabled"] as? Bool else { throw APIError("id and enabled are required.") }
            extensions.setEnabled(enabled, id: try Self.string(args["id"]))
            finish(nil)

        case ("search", "query"):
            guard let url = browser.destination(for: try Self.string(args["text"]), mode: .engine) else { throw APIError("text is required.") }
            if args["disposition"] as? String ?? "CURRENT_TAB" == "CURRENT_TAB", let tab = try? tab(args["tabIndex"]) { tab.load(url) } else { browser.showPage(url) }
            finish(nil)

        case ("search", "get"):
            let engine = browser.settings.searchEngine, marker = "TUFF_SEARCH_TERMS"
            func template(_ url: URL?) -> Any { url?.absoluteString.replacingOccurrences(of: marker, with: "{searchTerms}") ?? NSNull() }
            finish([["name": engine == .custom ? "Custom" : engine.label, "isDefault": true,
                     "searchUrl": template(browser.settings.searchURL(for: marker)), "suggestUrl": template(engine.suggestURL(for: marker))]])

        case ("tabs", "extras"):
            var reply: [String: Any] = [:]
            let tabs = extensions.window.tabs
            if args["groups"] as? Bool ?? true { reply["groupIds"] = ExtensionTabGroups.shared.ids(of: tabs) }
            if args["containers"] as? Bool ?? true { reply["cookieStoreIds"] = tabs.map { _ in "firefox-default" } }
            if args["hidden"] as? Bool ?? true { reply["hidden"] = tabs.map { _ in false } }
            if args["favIcons"] as? Bool == true { reply["favIconUrls"] = tabs.map { iconAddress(of: $0, for: context) ?? NSNull() as Any } }
            finish(reply)
        case ("tabs", "group"): finish(try ExtensionTabGroups.shared.group(args))
        case ("tabs", "ungroup"):
            try ExtensionTabGroups.shared.ungroup(args)
            finish(nil)
        case ("tabGroups", "get"): finish(try ExtensionTabGroups.shared.get(args))
        case ("tabGroups", "query"): finish(ExtensionTabGroups.shared.query(args))
        case ("tabGroups", "update"): finish(try ExtensionTabGroups.shared.update(args))
        case ("tabGroups", "move"): finish(try ExtensionTabGroups.shared.move(args))
        case ("tabs", "captureTab"): try captureTab(args, context: context, finish: finish, fail: fail)
        case ("sessions", "getRecentlyClosed"): finish(ExtensionSessions.recentlyClosed(in: browser, limit: args["maxResults"] as? Int ?? 25))
        case ("sessions", "restore"): finish(try ExtensionSessions.restore(args["sessionId"] as? String, in: browser))
        case ("sessions", "forgetClosedTab"):
            guard let closed = browser.closedTabs.first(where: { $0.id.uuidString == args["sessionId"] as? String }) else { throw APIError("Could not find closed tab using sessionId \(args["sessionId"] ?? "").") }
            browser.forgetClosedTab(closed.id)
            finish(nil)
        case ("sessions", "getDevices"): finish(ExtensionSessions.devices(limit: args["maxResults"] as? Int ?? 25))
        case ("system.display", "getInfo"): finish(Self.display())
        case ("system.display", "getDisplayLayout"): finish([Any]())
        case ("tabs", "highlight"):
            let first = (args["tabs"] as? [Int])?.first ?? args["tabs"] as? Int
            guard let first else { throw APIError("No highlighted tab.") }
            browser.showPage(try tab(first))
            finish(nil)
        case ("tabs", "discard"):
            let tab = try tab(args["tabIndex"])
            guard !browser.isShowing(tab) else { throw APIError("Cannot discard the active tab.") }
            tab.unload()
            finish(nil)
        case ("tabs", "zoomSettings"):
            finish(["mode": "automatic", "scope": "per-origin", "defaultZoomFactor": 1])

        case ("action", "setBadgeColor"):
            let tab = args["tabIndex"] == nil ? nil : try tab(args["tabIndex"])
            try ExtensionBadgeColors.shared.set(try Self.string(args["kind"]), value: args["color"], tabID: tab?.id, extensionID: id)
            finish(nil)
        case ("action", "getBadgeTextColor"):
            let tab = args["tabIndex"] == nil ? nil : try tab(args["tabIndex"])
            finish(ExtensionBadgeColors.shared.textColor(for: id, tabID: tab?.id))
        case ("action", "getUserSettings"): finish(["isOnToolbar": true])

        case ("runtime", "installReason"): finish(extensions.installReasons[id])
        case ("runtime", "installWaitingUpdate"): finish(false)
        case ("runtime", "requestUpdateCheck"): finish(["status": "no_update"])
        case ("runtime", "getContexts"): finish(contextsOpen(of: context))
        case ("commands", "descriptions"):
            let commands = context.webExtension.manifest["commands"] as? [String: [String: Any]] ?? [:]
            finish(commands.compactMapValues { $0["description"] as? String })

        case ("downloads", _):
            guard try ExtensionDownloads.shared.perform(method, args, context: context, finish: finish) else { throw APIError("Unsupported API call: downloads.\(method)") }

        // Nothing manages an iPhone's extensions, so every policy is empty.
        case ("storage.managed", "get"): finish(args["keys"] as? [String: Any] ?? [String: Any]())
        case ("storage.managed", "getKeys"): finish([String]())
        case ("storage.managed", "getBytesInUse"): finish(0)

        case ("settings", "get"): finish(try ExtensionSettings.shared.get(try Self.string(args["path"]), extensionID: id))
        case ("settings", "set"):
            try ExtensionSettings.shared.set(try Self.string(args["path"]), to: args["value"] ?? NSNull(), scope: args["scope"] as? String, extensionID: id)
            finish(nil)
        case ("settings", "clear"):
            ExtensionSettings.shared.clear(try Self.string(args["path"]), extensionID: id)
            finish(nil)
        case ("proxy", "registerOnRequest"):
            ExtensionProxyRelay.shared.registerOnRequest(extensionID: id, urls: args["urls"] as? [String] ?? [])
            finish(nil)
        case ("proxy", "unregisterOnRequest"):
            ExtensionProxyRelay.shared.unregisterOnRequest(extensionID: id)
            finish(nil)
        case ("proxy", "replyOnRequest"):
            ExtensionProxyRelay.shared.replyOnRequest(requestID: try Self.int(args["requestId"]), result: args["result"], error: args["error"] as? String)
            finish(nil)
        case ("webRequest", "registerBlockingAuth"):
            ExtensionPasswordRequests.shared.register(id, urls: args["urls"] as? [String] ?? [])
            finish(nil)
        case ("webRequest", "unregisterBlockingAuth"):
            ExtensionPasswordRequests.shared.extensionUnloaded(id)
            finish(nil)
        case ("webRequest", "replyBlockingAuth"):
            ExtensionPasswordRequests.shared.reply(try Self.int(args["requestId"]), args["response"] as? [String: Any], from: id)
            finish(nil)
        case ("fontSettings", "getFontList"): finish(ExtensionSettings.fontList())

        case ("debugger", "attach"):
            try ExtensionDebugger.shared.attach(args, context: context)
            finish(nil)
        case ("debugger", "detach"):
            try ExtensionDebugger.shared.detach(args, context: context)
            finish(nil)
        case ("debugger", "sendCommand"): try ExtensionDebugger.shared.sendCommand(args, context: context, finish: finish, fail: fail)
        case ("debugger", "getTargets"): finish(ExtensionDebugger.shared.targets(for: context))

        case ("idle", "queryState"): finish(ExtensionPresence.shared.queryState())
        case ("idle", "setDetectionInterval"): finish(nil)
        case ("power", "requestKeepAwake"), ("power", "releaseKeepAwake"):
            ExtensionPresence.shared.keepAwake(method == "requestKeepAwake", extensionID: id)
            finish(nil)

        case ("clipboard", "setImageData"):
            guard let data = Data(base64Encoded: try Self.string(args["data"])), let image = UIImage(data: data) else { throw APIError("Tuff can’t read the image.") }
            UIPasteboard.general.image = image
            finish(nil)

        case ("menus", "registerItem"):
            ExtensionMenus.shared.add(args, extensionID: id)
            finish(nil)
        case ("menus", "updateItem"):
            ExtensionMenus.shared.update(args["id"], args["changes"] as? [String: Any] ?? [:], extensionID: id)
            finish(nil)
        case ("menus", "removeItem"):
            ExtensionMenus.shared.remove(args["id"], extensionID: id)
            finish(nil)
        case ("menus", "noteTitle"), ("menus", "overrideContext"): finish(nil)

        default: throw APIError("Unsupported API call: \(namespace).\(method)")
        }
    }

    /// The screen, as Chrome's `DisplayUnitInfo`.
    @MainActor
    private static func display() -> [[String: Any]] {
        guard let screen = UIApplication.shared.mainWindow?.screen else { return [] }
        let area = ["left": 0, "top": 0, "width": Int(screen.bounds.width), "height": Int(screen.bounds.height)], dpi = 163 * screen.scale
        return [["id": "0", "name": "Built-in Display", "isPrimary": true, "isInternal": true, "isEnabled": true, "isUnified": false, "dpiX": dpi, "dpiY": dpi, "rotation": 0,
                 "bounds": area, "workArea": area, "overscan": ["left": 0, "top": 0, "right": 0, "bottom": 0], "mirroringSourceId": "", "mirroringDestinationIds": [String](),
                 "displayZoomFactor": 1, "availableDisplayZoomFactors": [1], "hasTouchSupport": true, "hasAccelerometerSupport": true, "modes": [[String: Any]]()]]
    }

    /// Firefox's `tabs.captureTab`: a picture of any tab that's loaded.
    @MainActor
    private func captureTab(_ args: [String: Any], context: WKWebExtensionContext, finish: @escaping (Any?) -> Void, fail: @escaping (Error) -> Void) throws {
        let tab = try tab(args["tabIndex"]), options = args["options"] as? [String: Any] ?? [:]
        guard let url = tab.url, context.hasAccess(to: url, in: tab.extensionTab) else { throw APIError("Missing activeTab permission, or permission for the tab’s site.") }
        guard let view = tab.loadedWebView else { throw APIError("The tab isn’t loaded.") }
        let scale = (options["scale"] as? NSNumber)?.doubleValue, jpeg = options["format"] as? String == "jpeg", quality = (options["quality"] as? NSNumber)?.doubleValue ?? 92
        Task {
            let configuration = WKSnapshotConfiguration(), page = await ExtensionTab.pageArea(of: view)
            configuration.rect = page.area
            // Counted from where the page begins, wherever it's scrolled to.
            if let rect = options["rect"] as? [String: Any], !page.area.isNull {
                let zoom = view.pageZoom * view.scrollView.zoomScale
                func number(_ key: String) -> Double { ((rect[key] as? NSNumber)?.doubleValue ?? 0) * zoom }
                configuration.rect = CGRect(x: number("x") - page.scroll.x + page.area.minX, y: number("y") - page.scroll.y + page.area.minY, width: number("width"), height: number("height"))
            }
            let image: UIImage
            do { image = try await view.takeSnapshot(configuration: configuration) } catch { return fail(error) }
            let format = UIGraphicsImageRendererFormat()
            format.scale = min(max(scale ?? image.scale, 0.1), 4)
            let drawn = UIGraphicsImageRenderer(size: image.size, format: format).image { _ in image.draw(at: .zero) }
            guard let data = jpeg ? drawn.jpegData(compressionQuality: quality / 100) : drawn.pngData() else { return fail(APIError("The picture couldn’t be encoded.")) }
            finish("data:image/\(jpeg ? "jpeg" : "png");base64," + data.base64EncodedString())
        }
    }

    /// A tab's icon as a `data:` address, for an extension that may know what the tab shows.
    @MainActor
    private func iconAddress(of tab: WebTab, for context: WKWebExtensionContext) -> String? {
        guard let url = tab.url, context.currentPermissions.contains(.tabs) || context.hasAccess(to: url),
              let icon = tab.favicons.icon(for: url) else { return nil }
        if let known = iconAddresses.object(forKey: icon) { return known as String }
        guard let data = icon.pngData() else { return nil }
        let address = "data:image/png;base64," + data.base64EncodedString()
        iconAddresses.setObject(address as NSString, forKey: icon)
        return address
    }
    private let iconAddresses = NSCache<UIImage, NSString>()

    @MainActor
    private func removeData(_ types: [String: Any], _ args: [String: Any], _ finish: @escaping (Any?) -> Void) {
        let since = args["since"] as? Double ?? 0, date = since > 0 ? Date(timeIntervalSince1970: since / 1000) : nil
        let origins = args["origins"] as? [String], excluded = args["excludeOrigins"] as? [String]
        if types["history"] as? Bool == true {
            if since > 0 {
                HistoryStore.shared.deleteRange(startTime: since, endTime: Date().timeIntervalSince1970 * 1000)
            } else {
                HistoryStore.shared.clear()
            }
            extensions.browser?.historyChanged()
        }
        if types["passwords"] as? Bool == true {
            PasswordStore.shared.remove(since: date, origins: origins.map(Set.init), excludeOrigins: excluded.map(Set.init))
        }
        let stores = (extensions.browser?.profiles ?? []).compactMap { extensions.browser?.dataStore(profile: $0.id) }
        removeWebsiteData(Self.websiteDataTypes(for: types), since: since, origins: origins, excludeOrigins: excluded,
                          stores: stores.isEmpty ? [.default()] : stores, finish: finish)
    }

    /// `runtime.getContexts`: the extension's background and its open pages, as Chrome lists them.
    @MainActor
    private func contextsOpen(of context: WKWebExtensionContext) -> [[String: Any]] {
        let id = context.uniqueIdentifier, base = context.baseURL
        func item(_ type: String, _ key: String, _ url: URL?, frame: Int = 0, tab: Int = -1) -> [String: Any] {
            var item: [String: Any] = ["contextType": type, "contextId": key, "tabIndex": tab, "frameId": frame, "incognito": false,
                                       "documentOrigin": base.absoluteString.hasSuffix("/") ? String(base.absoluteString.dropLast()) : base.absoluteString]
            if let url { item["documentUrl"] = url.absoluteString }
            if frame >= 0 { item["documentId"] = key }
            return item
        }
        var list: [[String: Any]] = []
        if context.webExtension.hasBackgroundContent {
            let background = context.webExtension.manifest["background"] as? [String: Any] ?? [:]
            let worker = background["service_worker"] as? String
            let page = worker ?? background["page"] as? String ?? "_generated_background_page.html"
            list.append(item("BACKGROUND", "\(id):background", URL(string: page, relativeTo: base)?.absoluteURL, frame: worker == nil ? 0 : -1))
        }
        for (index, tab) in extensions.window.tabs.enumerated() where extensions.context(forPage: tab.url) === context {
            list.append(item("TAB", tab.id.uuidString, tab.url, tab: index))
        }
        if extensions.popupExtensionID == id, extensions.popup != nil {
            list.append(item("POPUP", "\(id):popup", context.action(for: extensions.window.activeTab?.extensionTab)?.popupWebView?.url))
        }
        for page in ExtensionSidePanel.shared.pages(of: id) {
            list.append(item("SIDE_PANEL", "\(id):sidepanel" + (page.tabID.map { ":\($0)" } ?? ""), page.webView.url))
        }
        if let url = ExtensionOffscreen.shared.url(id: id) { list.append(item("OFFSCREEN_DOCUMENT", "\(id):offscreen", url)) }
        return list
    }
}

/// The colours of extensions' badges, which WebKit either keeps to itself (`setBadgeBackgroundColor`) or doesn't know
/// (`setBadgeTextColor`). One set for a tab goes before the extension's own.
@MainActor
final class ExtensionBadgeColors {
    static let shared = ExtensionBadgeColors()

    struct Colors {
        var background: UIColor?
        var text: UIColor?
    }

    private struct Key: Hashable {
        var extensionID: String
        var tabID: UUID?
    }

    private var colors: [Key: Colors] = [:]

    func set(_ kind: String, value: Any?, tabID: UUID?, extensionID: String) throws {
        var color: UIColor?
        if let value, !(value is NSNull) {
            color = Self.color(value)
            guard color != nil else { throw ExtensionAPISupport.APIError("Tuff can’t read the colour \(value).") }
        }
        let key = Key(extensionID: extensionID, tabID: tabID)
        if kind == "text" { colors[key, default: Colors()].text = color } else { colors[key, default: Colors()].background = color }
        ExtensionManager.shared.badgesChanged()
    }

    func colors(for extensionID: String, tabID: UUID?) -> Colors {
        let own = tabID.flatMap { colors[Key(extensionID: extensionID, tabID: $0)] }, general = colors[Key(extensionID: extensionID)]
        let background = own?.background ?? general?.background
        // Whichever can be read on it, as in Chrome.
        let text = own?.text ?? general?.text ?? background.map { PageColor.brightness($0) > 0.6 ? .black : .white }
        return Colors(background: background, text: text)
    }

    /// As Chrome's `[r, g, b, a]`.
    func textColor(for extensionID: String, tabID: UUID?) -> [Int] {
        var (r, g, b, a): (CGFloat, CGFloat, CGFloat, CGFloat) = (1, 1, 1, 1)
        colors(for: extensionID, tabID: tabID).text?.getRed(&r, green: &g, blue: &b, alpha: &a)
        return [r, g, b, a].map { Int((min(max($0, 0), 1) * 255).rounded()) }
    }

    func extensionUnloaded(_ id: String) { colors = colors.filter { $0.key.extensionID != id } }

    /// Chrome's list of numbers, or CSS as `#rgb`, `#rrggbb` or `#rrggbbaa`, `rgb(…)` or one of a few names.
    static func color(_ value: Any) -> UIColor? {
        if let parts = value as? [NSNumber], parts.count >= 3 {
            func part(_ index: Int) -> CGFloat { parts.count > index ? CGFloat(truncating: parts[index]) / 255 : 1 }
            return UIColor(red: part(0), green: part(1), blue: part(2), alpha: part(3))
        }
        guard let text = (value as? String)?.trimmed.lowercased() else { return nil }
        if text.hasPrefix("#") {
            var hex = String(text.dropFirst())
            if hex.count < 6 { hex = hex.map { "\($0)\($0)" }.joined() }
            guard let color = PageColor.color(hex: String(hex.prefix(6))) else { return nil }
            guard hex.count == 8, let alpha = Int(hex.suffix(2), radix: 16) else { return color }
            return color.withAlphaComponent(CGFloat(alpha) / 255)
        }
        if text.hasPrefix("rgb"), let open = text.firstIndex(of: "(") {
            let parts = text[text.index(after: open)...].split { !"0123456789.".contains($0) }.compactMap { Double($0) }
            guard parts.count >= 3 else { return nil }
            return UIColor(red: parts[0] / 255, green: parts[1] / 255, blue: parts[2] / 255, alpha: parts.count > 3 ? parts[3] : 1)
        }
        let names: [String: UIColor] = ["red": .red, "green": UIColor(red: 0, green: 0.5, blue: 0, alpha: 1), "blue": .blue, "black": .black, "white": .white,
                                        "gray": .gray, "grey": .gray, "orange": .orange, "yellow": .yellow, "purple": .purple, "transparent": .clear]
        return names[text]
    }
}
