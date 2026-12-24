import AppKit
import NaturalLanguage
import WebKit

/// Tuff's answers to the API calls the shim passes on (`ExtensionAPISupport`), those that lean on the Mac app.
final class ExtensionAPIBridge: ExtensionAPISupport {
    static let shared = ExtensionAPIBridge()

    private var browser: BrowserState { .shared }
    override var profileID: UUID { browser.currentProfile.id }

    /// Answers one shim call. Always completes with an error whose message carries `{value}` or
    /// `{error}` as JSON after `replyMarker`; the shim unpacks it.
    func handle(_ url: URL, context: WKWebExtensionContext, sessionWindow: BrowserState? = nil, completion: @escaping (Error) -> Void) {
        let (namespace, method, args) = Self.parse(url)
        extensions.trace("api \(namespace).\(method)")

        let finish: (Any?) -> Void = { value in completion(Self.reply(["value": value ?? NSNull()])) }
        let fail: (Error) -> Void = { error in completion(Self.reply(["error": error.localizedDescription])) }
        do {
            try checkPermission(namespace: namespace, method: method, args: args, context: context)
            if namespace == "sessions", method != "getDevices", sessionWindow?.isPrivate != false {
                throw APIError("No normal browser window for this session.")
            }
            if try performShared(namespace: namespace, method: method, args: args, context: context, finish: finish, fail: fail) { return }
            try perform(namespace: namespace, method: method, args: args, context: context, sessionWindow: sessionWindow ?? browser, finish: finish, fail: fail)
        } catch {
            fail(error)
        }
    }

    // MARK: Routing

    private func perform(
        namespace: String, method: String, args: [String: Any], context: WKWebExtensionContext, sessionWindow: BrowserState,
        finish: @escaping (Any?) -> Void, fail: @escaping (Error) -> Void
    ) throws {
        switch (namespace, method) {
        // chrome.browsingData
        case ("browsingData", "remove"):
            removeBrowsingData(
                types: args["dataToRemove"] as? [String: Any] ?? [:],
                since: args["since"] as? Double ?? 0,
                origins: args["origins"] as? [String],
                excludeOrigins: args["excludeOrigins"] as? [String],
                finish: finish
            )
        case ("browsingData", "removeCache"):
            removeBrowsingData(types: ["cache": true], since: args["since"] as? Double ?? 0, finish: finish)
        case ("browsingData", "removeCookies"):
            removeBrowsingData(types: ["cookies": true], since: args["since"] as? Double ?? 0, finish: finish)
        case ("browsingData", "removeLocalStorage"):
            removeBrowsingData(types: ["localStorage": true], since: args["since"] as? Double ?? 0, finish: finish)
        case ("browsingData", "removeHistory"):
            let since = args["since"] as? Double ?? 0
            if since > 0 {
                HistoryStore.shared.deleteRange(startTime: since, endTime: Date().timeIntervalSince1970 * 1000)
            } else {
                HistoryStore.shared.clear()
            }
            finish(nil)
        case ("browsingData", "settings"):
            finish([
                "options": ["since": 0],
                "dataToRemove": Self.removableDataTypes,
                "dataRemovalPermitted": Self.removableDataTypes,
            ])

        // chrome.management
        case ("management", "install"):
            let themeURL = try Self.url(args["url"])
            let hash = args["hash"] as? String
            Task { @MainActor in
                do {
                    let id = try await self.extensions.installTheme(url: themeURL, hash: hash)
                    finish(["id": id])
                } catch {
                    fail(error)
                }
            }

        // chrome.sessions
        case ("sessions", "getRecentlyClosed"):
            finish(sessionWindow.recentlyClosedSessions(maxResults: args["maxResults"] as? Int ?? 25))
        case ("sessions", "restore"):
            // A tab from another device (getDevices): open it here.
            if let id = args["sessionId"] as? String, let remote = MainActor.assumeIsolated({ Self.syncedTab(sessionID: id) }) {
                sessionWindow.newTab(url: remote.url)
                finish(nil)
                break
            }
            guard let restored = sessionWindow.restoreSession(id: args["sessionId"] as? String) else {
                throw APIError("No recently closed session to restore.")
            }
            finish(restored)
        case ("sessions", "getDevices"):
            finish(MainActor.assumeIsolated { Self.syncedDevices(maxResults: args["maxResults"] as? Int ?? 25) })
        case ("sessions", "forgetClosedTab"):
            guard sessionWindow.forgetClosedTab(id: try Self.string(args["sessionId"])) else {
                throw APIError("Could not find closed tab using sessionId \(args["sessionId"] ?? "").")
            }
            finish(nil)
        case ("sessions", "forgetClosedWindow"):
            // Only closed tabs are retained.
            throw APIError("Could not find closed window using sessionId \(args["sessionId"] ?? "").")
        // Firefox's tab and window values (ExtensionSessionValues). No tab means the window.
        case ("sessions", "getValue"), ("sessions", "setValue"), ("sessions", "removeValue"):
            let tab: Tab?
            if let raw = args["tabIndex"] {
                guard let index = raw as? Int, sessionWindow.allTabs.indices.contains(index) else { throw APIError("Invalid tab id.") }
                tab = sessionWindow.allTabs[index]
            } else { tab = nil }
            let values = ExtensionSessionValues.shared
            let key = try Self.string(args["key"])
            switch method {
            case "getValue":
                finish(values.get(key, tab: tab, window: sessionWindow, extensionID: context.uniqueIdentifier))
            case "setValue":
                values.set(key, value: args["value"] ?? NSNull(), tab: tab, window: sessionWindow, extensionID: context.uniqueIdentifier)
                finish(nil)
            default:
                values.remove(key, tab: tab, window: sessionWindow, extensionID: context.uniqueIdentifier)
                finish(nil)
            }

        // chrome.notifications
        case ("notifications", "create"):
            ExtensionNotifications.shared.create(
                id: args["notificationId"] as? String,
                options: args["options"] as? [String: Any] ?? [:],
                extensionID: context.uniqueIdentifier,
                finish: finish, fail: fail
            )
        case ("notifications", "clear"):
            guard let id = args["notificationId"] as? String else { throw APIError("notificationId is required.") }
            ExtensionNotifications.shared.clear(id: id, extensionID: context.uniqueIdentifier, finish: finish)
        case ("notifications", "update"):
            guard let id = args["notificationId"] as? String else { throw APIError("notificationId is required.") }
            ExtensionNotifications.shared.update(
                id: id, options: args["options"] as? [String: Any] ?? [:], extensionID: context.uniqueIdentifier,
                finish: finish, fail: fail
            )
        case ("notifications", "getAll"):
            ExtensionNotifications.shared.getAll(extensionID: context.uniqueIdentifier, finish: finish)
        case ("notifications", "getPermissionLevel"):
            ExtensionNotifications.shared.getPermissionLevel(finish: finish)

        // chrome.identity (OAuth & Google account token cache)
        case ("identity", "launchWebAuthFlow"):
            guard args["url"] is String else { throw APIError("url is required.") }
            ExtensionIdentity.shared.launchWebAuthFlow(
                details: args, extensionID: context.uniqueIdentifier, finish: finish, fail: fail)
        case ("identity", "getAuthToken"):
            ExtensionIdentity.shared.getAuthToken(
                details: args["details"] as? [String: Any] ?? args,
                manifest: context.webExtension.manifest,
                extensionID: context.uniqueIdentifier,
                finish: finish, fail: fail
            )
        case ("identity", "removeCachedAuthToken"):
            ExtensionIdentity.shared.removeCachedAuthToken(
                token: try Self.string(args["token"]),
                extensionID: context.uniqueIdentifier
            )
            finish(nil)
        case ("identity", "clearAllCachedAuthTokens"):
            ExtensionIdentity.shared.clearAllCachedAuthTokens(extensionID: context.uniqueIdentifier)
            finish(nil)
        case ("identity", "getProfileUserInfo"):
            let permissions = (context.webExtension.manifest["permissions"] as? [Any] ?? []).compactMap { $0 as? String }
            finish(ExtensionIdentity.shared.getProfileUserInfo(
                extensionID: context.uniqueIdentifier, canSeeEmail: permissions.contains("identity.email"),
                accountStatus: args["accountStatus"] as? String))
        case ("identity", "getAccounts"):
            finish(ExtensionIdentity.shared.getAccounts(extensionID: context.uniqueIdentifier))

        // chrome.downloads
        case ("downloads", "download"):
            ExtensionDownloads.shared.download(options: args, context: context, finish: finish, fail: fail)
        case ("downloads", "search"):
            ExtensionDownloads.shared.search(query: args, finish: finish)
        case ("downloads", "erase"):
            ExtensionDownloads.shared.erase(query: args, finish: finish, fail: fail)
        case ("downloads", "cancel"):
            ExtensionDownloads.shared.cancel(id: try Self.int(args["id"]), finish: finish, fail: fail)
        case ("downloads", "open"):
            ExtensionDownloads.shared.open(id: try Self.int(args["id"]), finish: finish, fail: fail)
        case ("downloads", "show"):
            ExtensionDownloads.shared.show(id: try Self.int(args["id"]), finish: finish, fail: fail)
        case ("downloads", "pause"):
            ExtensionDownloads.shared.pause(id: try Self.int(args["id"]), finish: finish, fail: fail)
        case ("downloads", "resume"):
            ExtensionDownloads.shared.resume(id: try Self.int(args["id"]), finish: finish, fail: fail)
        case ("downloads", "removeFile"):
            ExtensionDownloads.shared.removeFile(id: try Self.int(args["id"]), finish: finish, fail: fail)
        case ("downloads", "getFileIcon"):
            ExtensionDownloads.shared.fileIcon(id: try Self.int(args["id"]), size: args["size"] as? Int ?? 32, finish: finish, fail: fail)
        case ("downloads", "showDefaultFolder"):
            NSWorkspace.shared.open(DownloadManager.downloadsFolder())
            finish(nil)
        case ("downloads", "drag"):
            ExtensionDownloads.shared.drag(id: try Self.int(args["id"]), finish: finish, fail: fail)
        case ("downloads", "suggestFilename"):
            ExtensionDownloads.shared.suggestFilename(
                requestID: try Self.int(args["requestId"]),
                extensionID: context.uniqueIdentifier,
                filename: args["filename"] as? String,
                conflictAction: args["conflictAction"] as? String
            )
            finish(nil)

        // chrome.system / power / idle
        case ("system.cpu", "getInfo"):
            finish(ExtensionSystem.shared.cpuInfo())
        case ("system.memory", "getInfo"):
            finish(ExtensionSystem.shared.memoryInfo())
        case ("system.storage", "getInfo"):
            finish(ExtensionSystem.shared.storageInfo())
        case ("system.storage", "getAvailableCapacity"):
            finish(try ExtensionSystem.shared.availableCapacity(id: try Self.string(args["id"])))
        case ("system.storage", "ejectDevice"):
            ExtensionSystem.shared.ejectDevice(id: try Self.string(args["id"]), finish: finish)
        case ("dns", "resolve"):
            let hostname = try Self.string(args["hostname"])
            guard !hostname.isEmpty else { throw APIError("A hostname is required.") }
            ExtensionSystem.shared.resolve(hostname, flags: args["flags"] as? [String] ?? [], finish: finish, fail: fail)
        case ("power", "requestKeepAwake"):
            ExtensionSystem.shared.requestKeepAwake(level: args["level"] as? String ?? "system", extensionID: context.uniqueIdentifier)
            finish(nil)
        case ("power", "releaseKeepAwake"):
            ExtensionSystem.shared.releaseKeepAwake(extensionID: context.uniqueIdentifier)
            finish(nil)
        case ("idle", "queryState"):
            finish(ExtensionSystem.shared.queryState(interval: args["detectionIntervalInSeconds"] as? Int ?? 60))
        case ("idle", "setDetectionInterval"):
            ExtensionSystem.shared.setDetectionInterval(args["intervalInSeconds"] as? Int ?? 60)
            finish(nil)

        // chrome.tts / chrome.ttsEngine
        case ("tts", "speak"):
            ExtensionTTS.shared.speak(options: args, extensionID: context.uniqueIdentifier, finish: finish, fail: fail)
        case ("tts", "stop"):
            ExtensionTTS.shared.stop(finish: finish)
        case ("tts", "pause"):
            ExtensionTTS.shared.pause(finish: finish)
        case ("tts", "resume"):
            ExtensionTTS.shared.resume(finish: finish)
        case ("tts", "isSpeaking"):
            ExtensionTTS.shared.isSpeaking(finish: finish)
        case ("tts", "getVoices"):
            ExtensionTTS.shared.getVoices(finish: finish)
        case ("ttsEngine", "updateVoices"):
            ExtensionTTS.shared.updateVoices(args["voices"] as? [[String: Any]] ?? [], extensionID: context.uniqueIdentifier)
            finish(nil)
        case ("ttsEngine", "sendTtsEvent"):
            try ExtensionTTS.shared.sendTtsEvent(
                requestID: try Self.int(args["requestId"]),
                event: args["event"] as? [String: Any] ?? [:],
                from: context.uniqueIdentifier
            )
            finish(nil)

        // Firefox browser.captivePortal
        case ("captivePortal", "getState"):
            ExtensionCaptivePortal.shared.getState(finish: finish)
        case ("captivePortal", "getLastChecked"):
            finish(ExtensionCaptivePortal.shared.getLastChecked())

        // chrome.search / Firefox browser.search
        case ("search", "query"):
            guard let text = args["text"] as? String else { throw APIError("text is required.") }
            let url = AppSettings.shared.general.searchEngine.searchURL(for: text)
            // The current tab unless asked otherwise, as in Chrome and Firefox.
            let disposition = args["disposition"] as? String ?? "CURRENT_TAB"
            if disposition == "CURRENT_TAB", let tab = args["tabIndex"] != nil ? try ExtensionFind.tab(args["tabIndex"]) : browser.selectedTab {
                tab.load(url)
            } else {
                browser.newTab(url: url)
            }
            finish(nil)
        case ("search", "get"):
            let engine = AppSettings.shared.general.searchEngine
            let name = engine == .custom ? "Custom" : engine.label
            let marker = "TUFF_SEARCH_TERMS"
            let searchURL = engine.searchURL(for: marker).absoluteString.replacingOccurrences(of: marker, with: "{searchTerms}")
            let suggestURL: Any = engine.suggestURL(for: marker)?.absoluteString.replacingOccurrences(of: marker, with: "{searchTerms}") ?? NSNull()
            finish([[
                "name": name,
                "isDefault": true,
                "searchUrl": searchURL,
                "suggestUrl": suggestURL,
            ]])

        // Firefox contentScripts / userScripts (MV2) and Chrome userScripts (MV3), with inline code.
        case ("contentScripts", "register"), ("userScripts", "registerLegacy"):
            let id = try ExtensionContentScripts.shared.register(
                args, extensionID: context.uniqueIdentifier,
                resources: extensions.resourcesDirectory(forID: context.uniqueIdentifier),
                defaultWorld: namespace == "userScripts" ? "USER_SCRIPT" : "ISOLATED",
                context: context)
            finish(id)
        case ("contentScripts", "unregister"):
            ExtensionContentScripts.shared.unregister(
                handle: args["id"] as? String ?? "",
                extensionID: context.uniqueIdentifier)
            finish(nil)
        case ("userScripts", "register"):
            try ExtensionContentScripts.shared.registerUserScripts(
                args["scripts"] as? [[String: Any]] ?? [], extensionID: context.uniqueIdentifier,
                resources: extensions.resourcesDirectory(forID: context.uniqueIdentifier),
                context: context)
            finish(nil)
        case ("userScripts", "update"):
            try ExtensionContentScripts.shared.updateUserScripts(
                args["scripts"] as? [[String: Any]] ?? [], extensionID: context.uniqueIdentifier,
                resources: extensions.resourcesDirectory(forID: context.uniqueIdentifier),
                context: context)
            finish(nil)
        case ("userScripts", "unregister"):
            ExtensionContentScripts.shared.unregisterUserScripts(ids: args["ids"] as? [String], extensionID: context.uniqueIdentifier)
            finish(nil)
        case ("userScripts", "getScripts"):
            finish(ExtensionContentScripts.shared.userScripts(ids: args["ids"] as? [String], extensionID: context.uniqueIdentifier))
        case ("userScripts", "configureWorld"):
            try ExtensionContentScripts.shared.configureWorld(args["properties"] as? [String: Any] ?? args, extensionID: context.uniqueIdentifier)
            finish(nil)
        case ("userScripts", "resetWorldConfiguration"):
            try ExtensionContentScripts.shared.resetWorldConfiguration(worldID: args["worldId"], extensionID: context.uniqueIdentifier)
            finish(nil)
        case ("userScripts", "getWorldConfigurations"):
            finish(ExtensionContentScripts.shared.getWorldConfigurations(extensionID: context.uniqueIdentifier))
        case ("userScripts", "execute"):
            ExtensionContentScripts.shared.execute(
                args, context: context, extensionID: context.uniqueIdentifier,
                resources: extensions.resourcesDirectory(forID: context.uniqueIdentifier),
                finish: finish, fail: fail
            )
        case ("__external", "reply"):
            ExtensionExternalMessaging.shared.reply(
                requestID: try Self.int(args["request"]), json: args["json"] as? String,
                error: args["error"] as? String, extensionID: context.uniqueIdentifier)
            finish(nil)
        case ("__external", "portMessage"):
            ExtensionExternalMessaging.shared.targetPortMessage(
                portID: try Self.string(args["portId"]),
                json: try Self.string(args["json"]),
                extensionID: context.uniqueIdentifier)
            finish(nil)
        case ("__external", "portDisconnect"):
            ExtensionExternalMessaging.shared.targetPortDisconnect(
                portID: try Self.string(args["portId"]),
                extensionID: context.uniqueIdentifier)
            finish(nil)
        case ("__external", "sendFromExtension"):
            ExtensionExternalMessaging.shared.sendFromExtension(
                targetID: try Self.string(args["id"]),
                json: try Self.string(args["json"]),
                senderContext: context,
                senderURL: args["senderUrl"] as? String,
                finish: finish,
                fail: fail)
        case ("__external", "connectFromExtension"):
            try ExtensionExternalMessaging.shared.connectFromExtension(
                targetID: try Self.string(args["id"]),
                portID: try Self.string(args["portId"]),
                name: args["name"] as? String ?? "",
                senderContext: context,
                senderURL: args["senderUrl"] as? String)
            finish(nil)
        case ("__external", "clientPortMessage"):
            try ExtensionExternalMessaging.shared.clientPortMessage(
                portID: try Self.string(args["portId"]),
                json: try Self.string(args["json"]),
                senderID: context.uniqueIdentifier)
            finish(nil)
        case ("__external", "clientPortDisconnect"):
            ExtensionExternalMessaging.shared.clientPortDisconnect(
                portID: try Self.string(args["portId"]),
                senderID: context.uniqueIdentifier)
            finish(nil)
        case ("userScripts", "replyMessage"):
            ExtensionContentScripts.shared.replyToUserScriptMessage(
                requestID: try Self.int(args["requestId"]),
                response: args["response"],
                error: args["error"] as? String
            )
            finish(nil)
        case ("userScripts", "portMessage"):
            ExtensionContentScripts.shared.sendToUserScriptPort(
                portID: try Self.string(args["portId"]),
                message: args["message"],
                extensionID: context.uniqueIdentifier
            )
            finish(nil)
        case ("userScripts", "portDisconnect"):
            ExtensionContentScripts.shared.disconnectUserScriptPort(
                portID: try Self.string(args["portId"]),
                extensionID: context.uniqueIdentifier
            )
            finish(nil)

        // chrome.tabGroups and tabs.group / ungroup, on folders (ExtensionGroups). Tabs come as
        // indexes in the window; the shim converts ids.
        case ("tabGroups", "get"):
            finish(try ExtensionTabGroups.shared.get(args))
        case ("tabGroups", "query"):
            finish(ExtensionTabGroups.shared.query(args))
        case ("tabGroups", "update"):
            finish(try ExtensionTabGroups.shared.update(args))
        case ("tabGroups", "move"):
            finish(try ExtensionTabGroups.shared.move(args))
        case ("tabs", "group"):
            finish(try ExtensionTabGroups.shared.group(args))
        case ("tabs", "ungroup"):
            try ExtensionTabGroups.shared.ungroup(args)
            finish(nil)
        case ("tabs", "extras"):
            // Fields WebKit's tab objects lack, per index: groupId, cookieStoreId, hidden, favIconUrl.
            let wantsGroups = (args["groups"] as? Bool) ?? true
            let wantsContainers = (args["containers"] as? Bool) ?? true
            let wantsHide = (args["hidden"] as? Bool) ?? true
            let wantsFavIcons = (args["favIcons"] as? Bool) ?? false
            var reply: [String: Any] = [:]
            if wantsGroups { reply["groupIds"] = ExtensionTabGroups.shared.groupIDs() }
            if wantsContainers { reply["cookieStoreIds"] = ExtensionContainers.shared.cookieStoreIDs() }
            if wantsHide { reply["hidden"] = ExtensionTabs.shared.hiddenFlags() }
            guard wantsFavIcons else {
                finish(reply)
                return
            }
            Self.favIconURLs(for: context, in: browser) { favIconURLs, privateFavIconURLs in
                reply["favIconUrls"] = favIconURLs
                if !privateFavIconURLs.isEmpty {
                    reply["privateFavIconUrls"] = privateFavIconURLs
                }
                finish(reply)
            }
        case ("tabs", "hide"):
            finish(ExtensionTabs.shared.hide(indexes: args["tabs"] as? [Int] ?? [], extensionID: context.uniqueIdentifier))
        case ("tabs", "show"):
            ExtensionTabs.shared.show(indexes: args["tabs"] as? [Int] ?? [])
            finish(nil)
        case ("tabs", "moveInSuccession"):
            try ExtensionTabs.shared.moveInSuccession(
                tabIndexes: args["tabs"] as? [Int] ?? [],
                targetIndex: args["targetIndex"] as? Int,
                append: args["append"] as? Bool ?? false,
                insert: args["insert"] as? Bool ?? false
            )
            finish(nil)

        // Firefox contextualIdentities, on profiles.
        case ("contextualIdentities", "query"):
            finish(ExtensionContainers.shared.query(args))
        case ("contextualIdentities", "get"):
            finish(try ExtensionContainers.shared.get(args))
        case ("contextualIdentities", "create"):
            finish(try ExtensionContainers.shared.create(args))
        case ("contextualIdentities", "update"):
            finish(try ExtensionContainers.shared.update(args))
        case ("contextualIdentities", "remove"):
            ExtensionContainers.shared.remove(
                args, extensionName: context.webExtension.displayName ?? "An extension", finish: finish, fail: fail)
        case ("contextualIdentities", "move"):
            try ExtensionContainers.shared.move(args)
            finish(nil)
        case ("contextualIdentities", "openTab"):
            finish(try ExtensionContainers.shared.openTab(args))

        // ChromeSetting-shaped settings: chrome.privacy, chrome.proxy.settings, Firefox
        // browserSettings, and fontSettings (ExtensionSettings).
        // An extension not allowed in Incognito can neither read nor change what Incognito uses.
        case ("settings", "get"):
            let incognito = args["incognito"] as? Bool ?? false
            if incognito, !context.hasAccessToPrivateData {
                throw APIError("You do not have permission to access incognito preferences.")
            }
            finish(try ExtensionSettings.shared.get(
                try Self.string(args["path"]), extensionID: context.uniqueIdentifier, incognito: incognito
            ))
        case ("settings", "set"):
            try ExtensionSettings.checkScope(args["scope"], allowedInIncognito: context.hasAccessToPrivateData)
            try ExtensionSettings.shared.set(
                try Self.string(args["path"]), value: args["value"] ?? NSNull(), extensionID: context.uniqueIdentifier,
                regularOnly: args["scope"] as? String == "regular_only"
            )
            finish(nil)
        case ("settings", "clear"):
            let scope = args["scope"] as? String
            if scope == "incognito_persistent" || scope == "incognito_session_only" {
                // Incognito has no values of its own to clear.
                guard context.hasAccessToPrivateData else {
                    throw APIError("You do not have permission to access incognito preferences.")
                }
                finish(nil)
                return
            }
            try ExtensionSettings.shared.clear(try Self.string(args["path"]), extensionID: context.uniqueIdentifier)
            finish(nil)
        case ("fontSettings", "getFontList"):
            finish(ExtensionSettings.shared.fontList())

        // chrome.contentSettings
        case ("contentSettings", "get"):
            if args["incognito"] as? Bool == true, !context.hasAccessToPrivateData {
                throw APIError("You do not have permission to access incognito preferences.")
            }
            finish(try ExtensionContentSettings.shared.get(type: try Self.string(args["type"]), args: args))
        case ("contentSettings", "set"):
            if args["scope"] as? String == "incognito_session_only", !context.hasAccessToPrivateData {
                throw APIError("You do not have permission to access incognito preferences.")
            }
            try ExtensionContentSettings.shared.set(type: try Self.string(args["type"]), args: args, extensionID: context.uniqueIdentifier)
            finish(nil)
        case ("contentSettings", "clear"):
            ExtensionContentSettings.shared.clear(type: try Self.string(args["type"]), extensionID: context.uniqueIdentifier)
            finish(nil)
        case ("contentSettings", "getResourceIdentifiers"):
            finish(try ExtensionContentSettings.shared.getResourceIdentifiers(type: try Self.string(args["type"])))

        // Firefox theme, clipboard and find.
        case ("theme", "getCurrent"):
            finish(ExtensionTheme.shared.current())
        case ("theme", "update"):
            try ExtensionTheme.shared.update(args["theme"] as? [String: Any] ?? [:], extensionID: context.uniqueIdentifier)
            finish(nil)
        case ("theme", "reset"):
            ExtensionTheme.shared.reset(extensionID: context.uniqueIdentifier)
            finish(nil)
        case ("clipboard", "setImageData"):
            try ExtensionClipboard.setImageData(base64: try Self.string(args["data"]), type: try Self.string(args["imageType"]))
            finish(nil)
        case ("find", "find"):
            ExtensionFind.find(args, context: context, finish: finish, fail: fail)
        case ("find", "highlightResults"):
            ExtensionFind.highlight(args, context: context, finish: finish, fail: fail)
        case ("find", "removeHighlighting"):
            ExtensionFind.removeHighlighting(args, context: context, finish: finish, fail: fail)

        // chrome.omnibox (the command bar asks; see ExtensionOmnibox).
        case ("omnibox", "setDefaultSuggestion"):
            ExtensionOmnibox.shared.setDefaultSuggestion(
                (args["suggestion"] as? [String: Any])?["description"] as? String ?? "", extensionID: context.uniqueIdentifier)
            finish(nil)
        case ("omnibox", "suggest"):
            ExtensionOmnibox.shared.suggest(request: try Self.int(args["request"]), results: args["suggestions"] as? [[String: Any]] ?? [])
            finish(nil)

        // chrome.bookmarks (ExtensionBookmarks)
        case ("bookmarks", "get"):
            let ids = (args["ids"] as? [Any] ?? []).map { "\($0)" }
            finish(try ExtensionBookmarks.shared.get(ids))
        case ("bookmarks", "getChildren"):
            finish(try ExtensionBookmarks.shared.getChildren(try Self.string(args["id"])))
        case ("bookmarks", "getRecent"):
            finish(try ExtensionBookmarks.shared.getRecent(args["numberOfItems"] as? Int ?? 0))
        case ("bookmarks", "getTree"):
            finish(try ExtensionBookmarks.shared.getTree())
        case ("bookmarks", "getSubTree"):
            finish(try ExtensionBookmarks.shared.getSubTree(try Self.string(args["id"])))
        case ("bookmarks", "search"):
            finish(try ExtensionBookmarks.shared.search(args["query"]))
        case ("bookmarks", "create"):
            finish(try ExtensionBookmarks.shared.create(args["bookmark"] as? [String: Any] ?? [:]))
        case ("bookmarks", "update"):
            finish(try ExtensionBookmarks.shared.update(try Self.string(args["id"]), changes: args["changes"] as? [String: Any] ?? [:]))
        case ("bookmarks", "move"):
            finish(try ExtensionBookmarks.shared.move(try Self.string(args["id"]), destination: args["destination"] as? [String: Any] ?? [:]))
        case ("bookmarks", "remove"), ("bookmarks", "removeTree"):
            try ExtensionBookmarks.shared.remove(try Self.string(args["id"]), recursive: method == "removeTree")
            finish(nil)

        // chrome.readingList (ExtensionReadingList)
        case ("readingList", "addEntry"):
            try ExtensionReadingList.shared.addEntry(args)
            finish(nil)
        case ("readingList", "removeEntry"):
            try ExtensionReadingList.shared.removeEntry(args)
            finish(nil)
        case ("readingList", "updateEntry"):
            try ExtensionReadingList.shared.updateEntry(args)
            finish(nil)
        case ("readingList", "query"):
            finish(try ExtensionReadingList.shared.query(args))

        // chrome.declarativeContent (ExtensionDeclarativeContent)
        case ("declarativeContent", "addRules"):
            finish(try ExtensionDeclarativeContent.shared.addRules(args["rules"] as? [[String: Any]] ?? [], extensionID: context.uniqueIdentifier))
        case ("declarativeContent", "removeRules"):
            ExtensionDeclarativeContent.shared.removeRules(args["ids"] as? [String], extensionID: context.uniqueIdentifier)
            finish(nil)
        case ("declarativeContent", "getRules"):
            finish(ExtensionDeclarativeContent.shared.getRules(args["ids"] as? [String], extensionID: context.uniqueIdentifier))

        // Badge colours & user settings (Tuff draws the badge and pins buttons).
        case ("action", "setBadgeColor"):
            let tab = args["tabIndex"] != nil ? try ExtensionFind.tab(args["tabIndex"]) : nil
            try ExtensionBadgeColors.shared.set(try Self.string(args["kind"]), value: args["color"], tab: tab, extensionID: context.uniqueIdentifier)
            finish(nil)
        case ("action", "getBadgeTextColor"):
            let tab = args["tabIndex"] != nil ? try ExtensionFind.tab(args["tabIndex"]) : nil
            finish(ExtensionBadgeColors.shared.textColor(for: context.uniqueIdentifier, tab: tab))
        case ("action", "getUserSettings"):
            let pinned = extensions.records.first(where: { $0.id == context.uniqueIdentifier })?.isPinned ?? false
            finish(["isOnToolbar": pinned])

        // chrome.cookies gaps
        case ("cookies", "getPartitionKey"):
            let tab = args["tabIndex"] != nil ? try ExtensionFind.tab(args["tabIndex"]) : browser.selectedTab
            finish(ExtensionCookies.partitionKey(for: tab?.url, frameID: args["frameId"] as? Int))

        // chrome.declarativeNetRequest gaps (ExtensionDNR)
        case ("declarativeNetRequest", "getAvailableStaticRuleCount"):
            let perms = context.currentPermissions
            guard perms.contains(.declarativeNetRequest) || perms.contains(.declarativeNetRequestWithHostAccess) else {
                throw APIError("This extension does not have the declarativeNetRequest permission.")
            }
            finish(ExtensionDNR.availableStaticRuleCount(
                manifest: context.webExtension.manifest,
                resources: extensions.resourcesDirectory(forID: context.uniqueIdentifier),
                enabledRulesetIDs: args["enabledRulesetIds"] as? [String],
                disabledByRuleset: ExtensionDNR.shared.disabledMap(for: context.uniqueIdentifier)
            ))
        case ("declarativeNetRequest", "testMatchOutcome"):
            let perms = context.currentPermissions
            guard perms.contains(.declarativeNetRequest) || perms.contains(.declarativeNetRequestWithHostAccess) || perms.contains(.declarativeNetRequestFeedback) else {
                throw APIError("This extension does not have the declarativeNetRequest permission.")
            }
            finish(try ExtensionDNR.testMatchOutcome(
                request: args["request"] as? [String: Any] ?? [:],
                manifest: context.webExtension.manifest,
                resources: extensions.resourcesDirectory(forID: context.uniqueIdentifier),
                enabledRulesetIDs: args["enabledRulesetIds"] as? [String],
                dynamicRules: args["dynamicRules"] as? [[String: Any]] ?? [],
                sessionRules: args["sessionRules"] as? [[String: Any]] ?? [],
                disabledByRuleset: ExtensionDNR.shared.disabledMap(for: context.uniqueIdentifier)
            ))
        case ("declarativeNetRequest", "updateStaticRules"):
            let perms = context.currentPermissions
            guard perms.contains(.declarativeNetRequest) || perms.contains(.declarativeNetRequestWithHostAccess) else {
                throw APIError("This extension does not have the declarativeNetRequest permission.")
            }
            try ExtensionDNR.shared.updateStaticRules(
                rulesetID: try Self.string(args["rulesetId"]),
                disableRuleIDs: args["disableRuleIds"] as? [Int] ?? [],
                enableRuleIDs: args["enableRuleIds"] as? [Int] ?? [],
                extensionID: context.uniqueIdentifier,
                manifest: context.webExtension.manifest,
                resources: extensions.resourcesDirectory(forID: context.uniqueIdentifier)
            )
            finish(nil)
        case ("declarativeNetRequest", "getDisabledRuleIds"):
            let perms = context.currentPermissions
            guard perms.contains(.declarativeNetRequest) || perms.contains(.declarativeNetRequestWithHostAccess) else {
                throw APIError("This extension does not have the declarativeNetRequest permission.")
            }
            finish(try ExtensionDNR.shared.disabledRuleIDs(
                rulesetID: try Self.string(args["rulesetId"]),
                extensionID: context.uniqueIdentifier,
                manifest: context.webExtension.manifest
            ))
        case ("declarativeNetRequest", "syncDebugRules"):
            guard context.currentPermissions.contains(.declarativeNetRequestFeedback) else {
                throw APIError("This extension does not have the declarativeNetRequestFeedback permission.")
            }
            ExtensionDNR.shared.syncDebugRules(
                extensionID: context.uniqueIdentifier,
                enabledRulesetIDs: args["enabledRulesetIds"] as? [String],
                dynamicRules: args["dynamicRules"] as? [[String: Any]] ?? [],
                sessionRules: args["sessionRules"] as? [[String: Any]] ?? []
            )
            finish(nil)

        // Firefox webRequest.getSecurityInfo & blocking onAuthRequired
        case ("webRequest", "getSecurityInfo"):
            let tab = args["tabIndex"] != nil ? (try? ExtensionFind.tab(args["tabIndex"])) : nil
            let requestURL = (args["url"] as? String).flatMap(URL.init(string:)) ?? tab?.url
            // As in Firefox: only for requests the extension has host access to.
            guard let requestURL, !ExtensionFind.isOffLimits(requestURL, for: context),
                  context.hasAccess(to: requestURL, in: tab) else {
                throw APIError("Missing host permission for the request’s site.")
            }
            ExtensionSecurityInfo.shared.securityInfo(
                for: requestURL,
                tab: tab,
                options: args["options"] as? [String: Any] ?? [:]
            ) { finish($0) }
        case ("webRequest", "registerBlockingAuth"):
            ExtensionWebRequestBlocking.shared.registerAuth(
                extensionID: context.uniqueIdentifier,
                urls: args["urls"] as? [String] ?? ["<all_urls>"],
                types: args["types"] as? [String]
            )
            finish(nil)
        case ("webRequest", "unregisterBlockingAuth"):
            ExtensionWebRequestBlocking.shared.unregisterAuth(extensionID: context.uniqueIdentifier)
            finish(nil)
        case ("webRequest", "replyBlockingAuth"):
            ExtensionWebRequestBlocking.shared.replyAuth(
                requestID: try Self.int(args["requestId"]),
                response: args["response"] as? [String: Any],
                extensionID: context.uniqueIdentifier
            )
            finish(nil)
        case ("webRequest", "registerBlocking"):
            guard let phaseName = args["phase"] as? String,
                  let phase = ExtensionWebRequestBlocking.Phase(rawValue: phaseName) else {
                throw APIError("Invalid webRequest phase.")
            }
            ExtensionWebRequestBlocking.shared.register(
                phase: phase,
                extensionID: context.uniqueIdentifier,
                urls: args["urls"] as? [String] ?? ["<all_urls>"],
                types: args["types"] as? [String],
                extraInfoSpec: args["extraInfoSpec"] as? [String] ?? []
            )
            finish(nil)
        case ("webRequest", "unregisterBlocking"):
            guard let phaseName = args["phase"] as? String,
                  let phase = ExtensionWebRequestBlocking.Phase(rawValue: phaseName) else {
                throw APIError("Invalid webRequest phase.")
            }
            ExtensionWebRequestBlocking.shared.unregister(phase: phase, extensionID: context.uniqueIdentifier)
            finish(nil)
        case ("webRequest", "replyBlocking"):
            ExtensionWebRequestBlocking.shared.replyBlocking(
                requestID: try Self.int(args["requestId"]),
                response: args["response"] as? [String: Any],
                extensionID: context.uniqueIdentifier
            )
            finish(nil)
        case ("webRequest", "attachResponseFilter"):
            let attached = ExtensionWebRequestBlocking.shared.attachResponseFilter(
                requestID: try Self.string(args["requestId"]),
                extensionID: context.uniqueIdentifier,
                context: context
            )
            guard attached else {
                throw APIError("Cannot attach response filter to unknown or unauthorized request.")
            }
            finish(nil)
        case ("webRequest", "finishResponseFilter"):
            ExtensionWebRequestBlocking.shared.finishResponseFilter(
                requestID: try Self.string(args["requestId"]),
                extensionID: context.uniqueIdentifier,
                mode: args["mode"] as? String ?? "passthrough",
                dataBase64: args["dataBase64"] as? String
            )
            finish(nil)

        // chrome.devtools (inspectedWindow resources, network HAR, openResource)
        case ("devtools", "watch"):
            let tab = try ExtensionFind.tab(args["tabIndex"])
            try ExtensionDevTools.authorize(context: context, tab: tab)
            ExtensionDevTools.shared.watch(tab: tab, extensionID: context.uniqueIdentifier)
            finish(nil)
        case ("devtools", "unwatch"):
            try ExtensionDevTools.authorize(context: context, requireInspector: false)
            if let tab = try? ExtensionFind.tab(args["tabIndex"]) {
                ExtensionDevTools.shared.unwatch(tabID: tab.id, extensionID: context.uniqueIdentifier)
            }
            finish(nil)
        case ("devtools", "getHAR"):
            let tab = try ExtensionFind.tab(args["tabIndex"])
            try ExtensionDevTools.authorize(context: context, tab: tab)
            ExtensionDevTools.shared.getHAR(tab: tab, finish: finish)
        case ("devtools", "getResources"):
            let tab = try ExtensionFind.tab(args["tabIndex"])
            try ExtensionDevTools.authorize(context: context, tab: tab)
            ExtensionDevTools.shared.getResources(tab: tab, finish: finish)
        case ("devtools", "getResourceContent"):
            let tab = try ExtensionFind.tab(args["tabIndex"])
            let urlString = try Self.string(args["url"])
            guard let resourceURL = URL(string: urlString) else { throw APIError("Invalid resource URL.") }
            try ExtensionDevTools.authorize(context: context, tab: tab, resourceURL: resourceURL)
            ExtensionDevTools.shared.getResourceContent(
                tab: tab,
                url: urlString,
                finish: finish,
                fail: fail
            )
        case ("devtools", "setResourceContent"):
            let tab = try ExtensionFind.tab(args["tabIndex"])
            try ExtensionDevTools.authorize(context: context, tab: tab)
            ExtensionDevTools.shared.setResourceContent(
                tab: tab,
                url: try Self.string(args["url"]),
                content: args["content"] as? String ?? "",
                commit: args["commit"] as? Bool ?? false,
                finish: finish,
                fail: fail
            )
        case ("devtools", "openResource"):
            let tab = args["tabIndex"] != nil ? (try? ExtensionFind.tab(args["tabIndex"])) : nil
            let urlString = try Self.string(args["url"])
            try ExtensionDevTools.authorize(context: context, tab: tab, resourceURL: URL(string: urlString), requireInspector: tab != nil)
            try ExtensionDevTools.shared.openResource(
                urlString: urlString,
                lineNumber: args["lineNumber"] as? Int ?? 0,
                columnNumber: args["columnNumber"] as? Int ?? 0,
                inspectedTab: tab
            )
            finish(nil)
        case ("devtools", "watchPerformance"):
            let tab = try ExtensionFind.tab(args["tabIndex"])
            try ExtensionDevTools.authorize(context: context, tab: tab)
            ExtensionDevTools.shared.watchPerformance(tab: tab, extensionID: context.uniqueIdentifier)
            finish(nil)
        case ("devtools", "unwatchPerformance"):
            try ExtensionDevTools.authorize(context: context, requireInspector: false)
            if let tab = try? ExtensionFind.tab(args["tabIndex"]) {
                ExtensionDevTools.shared.unwatchPerformance(tabID: tab.id, extensionID: context.uniqueIdentifier)
            }
            finish(nil)
        case ("devtools", "watchSourcesSelection"):
            let tab = try ExtensionFind.tab(args["tabIndex"])
            try ExtensionDevTools.authorize(context: context, tab: tab)
            ExtensionDevTools.shared.watchSourcesSelection(tab: tab, extensionID: context.uniqueIdentifier)
            finish(nil)
        case ("devtools", "unwatchSourcesSelection"):
            try ExtensionDevTools.authorize(context: context, requireInspector: false)
            if let tab = try? ExtensionFind.tab(args["tabIndex"]) {
                ExtensionDevTools.shared.unwatchSourcesSelection(tabID: tab.id, extensionID: context.uniqueIdentifier)
            }
            finish(nil)
        case ("devtools", "registerRecorderPlugin"):
            try ExtensionDevTools.authorize(context: context, requireInspector: false)
            _ = try ExtensionDevTools.shared.registerRecorderPlugin(
                id: try Self.string(args["id"]),
                extensionID: context.uniqueIdentifier,
                name: try Self.string(args["name"]),
                mediaType: args["mediaType"] as? String ?? "text/plain",
                capabilities: args["capabilities"] as? [String] ?? []
            )
            finish(nil)
        case ("devtools", "registerRecorderView"):
            try ExtensionDevTools.authorize(context: context, requireInspector: false)
            _ = try ExtensionDevTools.shared.registerRecorderView(
                id: try Self.string(args["id"]),
                extensionID: context.uniqueIdentifier,
                title: try Self.string(args["title"]),
                pagePath: try Self.string(args["pagePath"])
            )
            finish(nil)

        // chrome.tabCapture & chrome.desktopCapture
        case ("tabCapture", "startActive"):
            finish(try ExtensionCapture.shared.startActiveTabCapture(
                options: args,
                context: context
            ))
        case ("tabCapture", "getMediaStreamId"):
            finish(try ExtensionCapture.shared.mintTabStreamID(
                targetTabIndex: args["targetTabIndex"] as? Int,
                consumerTabIndex: args["consumerTabIndex"] as? Int,
                context: context
            ))
        case ("tabCapture", "getCapturedTabs"):
            finish(ExtensionCapture.shared.capturedTabs(for: context.uniqueIdentifier))
        case ("tabCapture", "startStream"):
            let perms = context.currentPermissions
            guard perms.contains(WKWebExtension.Permission(rawValue: "tabCapture"))
                || perms.contains(WKWebExtension.Permission(rawValue: "desktopCapture")) else {
                throw APIError("This extension does not have the tabCapture or desktopCapture permission.")
            }
            finish(try ExtensionCapture.shared.startStreamCapture(
                streamID: try Self.string(args["streamId"]),
                constraints: args["constraints"] as? [String: Any] ?? [:],
                extensionID: context.uniqueIdentifier
            ))
        case ("tabCapture", "frame"):
            ExtensionCapture.shared.captureFrame(
                captureID: try Self.string(args["captureId"]),
                extensionID: context.uniqueIdentifier,
                finish: finish,
                fail: fail
            )
        case ("tabCapture", "stop"):
            ExtensionCapture.shared.stopCapture(
                captureID: try Self.string(args["captureId"]),
                extensionID: context.uniqueIdentifier
            )
            finish(nil)
        case ("desktopCapture", "chooseDesktopMedia"):
            let name = context.webExtension.displayName ?? "An extension"
            let icon = context.webExtension.icon(for: CGSize(width: 64, height: 64))
            ExtensionCapture.shared.chooseDesktopMedia(
                requestID: try Self.int(args["requestId"]),
                sources: args["sources"] as? [String] ?? [],
                targetTabIndex: args["targetTabIndex"] as? Int,
                extensionID: context.uniqueIdentifier,
                extensionName: name,
                extensionIcon: icon,
                finish: finish
            )
        case ("desktopCapture", "cancelChooseDesktopMedia"):
            ExtensionCapture.shared.cancelChooseDesktopMedia(
                requestID: try Self.int(args["requestId"]),
                extensionID: context.uniqueIdentifier
            )
            finish(nil)

        // Firefox menus.overrideContext & custom tab/bookmark menu items
        case ("menus", "overrideContext"):
            try ExtensionMenus.shared.overrideContext(args, extensionID: context.uniqueIdentifier)
            finish(nil)
        case ("menus", "registerItem"):
            ExtensionMenus.shared.registerItem(args, extensionID: context.uniqueIdentifier)
            finish(nil)
        case ("menus", "noteTitle"):
            ExtensionMenus.shared.noteTitle(args, extensionID: context.uniqueIdentifier)
            finish(nil)
        case ("menus", "removeItem"):
            ExtensionMenus.shared.removeItem(id: args["id"] as? String, extensionID: context.uniqueIdentifier)
            finish(nil)

        // chrome.storage.managed / browser.storage.managed
        case ("storage.managed", "get"):
            finish(ExtensionManagedStorage.shared.get(
                keys: args["keys"],
                extensionID: context.uniqueIdentifier,
                manifest: context.webExtension.manifest
            ))
        case ("storage.managed", "getKeys"):
            finish(ExtensionManagedStorage.shared.getKeys(
                extensionID: context.uniqueIdentifier,
                manifest: context.webExtension.manifest
            ))
        case ("storage.managed", "getBytesInUse"):
            finish(ExtensionManagedStorage.shared.getBytesInUse(
                keys: args["keys"],
                extensionID: context.uniqueIdentifier,
                manifest: context.webExtension.manifest
            ))

        // chrome.gcm & chrome.instanceID (ExtensionGCM)
        case ("gcm", "register"):
            let senders = args["senderIds"] as? [String] ?? []
            let extID = context.uniqueIdentifier
            Task { @MainActor in
                do {
                    finish(try await ExtensionGCM.shared.register(extensionID: extID, senderIDs: senders))
                } catch {
                    fail(error)
                }
            }
        case ("gcm", "unregister"):
            let extID = context.uniqueIdentifier
            Task { @MainActor in
                do {
                    try await ExtensionGCM.shared.unregister(extensionID: extID)
                    finish(nil)
                } catch {
                    fail(error)
                }
            }
        case ("gcm", "send"):
            let message = args["message"] as? [String: Any] ?? args
            let extID = context.uniqueIdentifier
            Task { @MainActor in
                do {
                    finish(try await ExtensionGCM.shared.send(extensionID: extID, message: message))
                } catch {
                    fail(error)
                }
            }
        case ("instanceID", "getID"):
            finish(ExtensionGCM.shared.getID(extensionID: context.uniqueIdentifier))
        case ("instanceID", "getCreationTime"):
            finish(ExtensionGCM.shared.getCreationTime(extensionID: context.uniqueIdentifier))
        case ("instanceID", "getToken"):
            let entity = try Self.string(args["authorizedEntity"])
            let scope = try Self.string(args["scope"])
            let options = args["options"] as? [String: String] ?? [:]
            let extID = context.uniqueIdentifier
            Task { @MainActor in
                do {
                    finish(try await ExtensionGCM.shared.getToken(
                        extensionID: extID,
                        authorizedEntity: entity,
                        scope: scope,
                        options: options
                    ))
                } catch {
                    fail(error)
                }
            }
        case ("instanceID", "deleteToken"):
            let entity = try Self.string(args["authorizedEntity"])
            let scope = try Self.string(args["scope"])
            let extID = context.uniqueIdentifier
            Task { @MainActor in
                do {
                    try await ExtensionGCM.shared.deleteToken(
                        extensionID: extID,
                        authorizedEntity: entity,
                        scope: scope
                    )
                    finish(nil)
                } catch {
                    fail(error)
                }
            }
        case ("instanceID", "deleteID"):
            let extID = context.uniqueIdentifier
            Task { @MainActor in
                do {
                    try await ExtensionGCM.shared.deleteID(extensionID: extID)
                    finish(nil)
                } catch {
                    fail(error)
                }
            }

        // Firefox browser.pkcs11
        case ("pkcs11", "installModule"):
            try ExtensionPKCS11.shared.installModule(
                name: try Self.string(args["name"]),
                flags: args["flags"] as? Int ?? 0,
                extensionID: context.uniqueIdentifier,
                manifest: context.webExtension.manifest
            )
            finish(nil)
        case ("pkcs11", "uninstallModule"):
            try ExtensionPKCS11.shared.uninstallModule(
                name: try Self.string(args["name"]),
                extensionID: context.uniqueIdentifier,
                manifest: context.webExtension.manifest
            )
            finish(nil)
        case ("pkcs11", "isModuleInstalled"):
            finish(try ExtensionPKCS11.shared.isModuleInstalled(
                name: try Self.string(args["name"]),
                extensionID: context.uniqueIdentifier,
                manifest: context.webExtension.manifest
            ))
        case ("pkcs11", "getModuleSlots"):
            finish(try ExtensionPKCS11.shared.getModuleSlots(
                name: try Self.string(args["name"]),
                extensionID: context.uniqueIdentifier,
                manifest: context.webExtension.manifest
            ))

        // Firefox proxy.onRequest
        case ("proxy", "registerOnRequest"):
            ExtensionProxyRelay.shared.registerOnRequest(
                extensionID: context.uniqueIdentifier,
                urls: args["urls"] as? [String] ?? []
            )
            finish(nil)
        case ("proxy", "unregisterOnRequest"):
            ExtensionProxyRelay.shared.unregisterOnRequest(extensionID: context.uniqueIdentifier)
            finish(nil)
        case ("proxy", "replyOnRequest"):
            ExtensionProxyRelay.shared.replyOnRequest(
                requestID: try Self.int(args["requestId"]),
                result: args["result"],
                error: args["error"] as? String
            )
            finish(nil)

        // chrome.webAuthenticationProxy (ExtensionWebAuthn)
        case ("webAuthenticationProxy", "attach"):
            try ExtensionWebAuthn.shared.attach(extensionID: context.uniqueIdentifier)
            finish(nil)
        case ("webAuthenticationProxy", "detach"):
            try ExtensionWebAuthn.shared.detach(extensionID: context.uniqueIdentifier)
            finish(nil)
        case ("webAuthenticationProxy", "completeCreateRequest"):
            try ExtensionWebAuthn.shared.completeCreateRequest(args, extensionID: context.uniqueIdentifier)
            finish(nil)
        case ("webAuthenticationProxy", "completeGetRequest"):
            try ExtensionWebAuthn.shared.completeGetRequest(args, extensionID: context.uniqueIdentifier)
            finish(nil)
        case ("webAuthenticationProxy", "completeIsUvpaaRequest"):
            try ExtensionWebAuthn.shared.completeIsUvpaaRequest(args, extensionID: context.uniqueIdentifier)
            finish(nil)

        // Gaps in namespaces WebKit has.
        case ("system.display", "getInfo"):
            finish(ExtensionSystem.shared.displayInfo())
        case ("system.display", "getDisplayLayout"):
            finish(ExtensionSystem.shared.displayLayout())
        case ("tabs", "discard"):
            let tab = try ExtensionFind.tab(args["tabIndex"])
            guard !browser.isOnScreen(tab) else { throw APIError("Cannot discard the active tab.") }
            guard tab.pdf?.hasUnsavedChanges != true else { throw APIError("Cannot discard a PDF with unsaved changes.") }
            tab.sleep()
            finish(nil)
        case ("tabs", "highlight"):
            let indexes = (args["tabs"] as? [Int]) ?? (args["tabs"] as? Int).map { [$0] } ?? []
            guard let first = indexes.first else { throw APIError("No highlighted tab.") }
            browser.select(try ExtensionFind.tab(first))
            finish(nil)
        case ("tabs", "zoomSettings"):
            let tab = args["tabIndex"] != nil ? try ExtensionFind.tab(args["tabIndex"]) : browser.selectedTab
            finish(tab?.zoomSettingsDictionary ?? ["mode": "automatic", "scope": "per-origin", "defaultZoomFactor": SiteZoom.defaultZoom])
        case ("tabs", "setZoomSettings"):
            let tab = try ExtensionFind.tab(args["tabIndex"])
            try tab.setZoomSettings(mode: args["mode"] as? String, scope: args["scope"] as? String)
            finish(nil)
        case ("tabs", "print"):
            AppDelegate.shared?.printPage(nil)
            finish(nil)
        case ("tabs", "captureTab"):
            ExtensionPageCapture.captureTab(args, context: context, finish: finish, fail: fail)
        case ("tabs", "saveAsPDF"):
            ExtensionPageCapture.saveAsPDF(args, finish: finish, fail: fail)
        case ("pageCapture", "saveAsMHTML"):
            ExtensionPageCapture.saveAsMHTML(args, context: context, finish: finish, fail: fail)
        case ("runtime", "getContexts"):
            finish(extensionContexts(context))
        case ("runtime", "requestUpdateCheck"):
            // With automatic updates off, an extension can't update itself either.
            guard AppSettings.shared.general.autoUpdateExtensions,
                  let record = extensions.records.first(where: { $0.id == context.uniqueIdentifier }), record.source != .unpacked else {
                finish(["status": "no_update"])
                break
            }
            Task { @MainActor in
                guard let latest = await ExtensionManager.latestVersion(of: record),
                      ExtensionManager.isVersion(latest, newerThan: record.version) else {
                    finish(["status": "no_update"])
                    return
                }
                finish(["status": "update_available", "version": latest])
                // Straight away, unless the extension listens for onUpdateAvailable.
                if !self.extensions.offerUpdate(record, version: latest) { self.extensions.updateFromStore(id: record.id) }
            }
        case ("runtime", "installReason"):
            finish(extensions.installReasons[context.uniqueIdentifier])
        case ("runtime", "installWaitingUpdate"):
            finish(extensions.installWaitingUpdate(id: context.uniqueIdentifier))
        // chrome.debugger (ExtensionDebugger)
        case ("debugger", "attach"):
            try ExtensionDebugger.shared.attach(args, context: context)
            finish(nil)
        case ("debugger", "detach"):
            try ExtensionDebugger.shared.detach(args, context: context)
            finish(nil)
        case ("debugger", "sendCommand"):
            try ExtensionDebugger.shared.sendCommand(args, context: context, finish: finish, fail: fail)
        case ("debugger", "getTargets"):
            finish(ExtensionDebugger.shared.targets())

        case ("commands", "update"):
            try ExtensionCommands.shared.update(args["detail"] as? [String: Any] ?? [:], context: context, id: context.uniqueIdentifier)
            finish(nil)
        case ("commands", "reset"):
            try ExtensionCommands.shared.reset(args["name"] as? String ?? "", context: context, id: context.uniqueIdentifier)
            finish(nil)
        case ("commands", "descriptions"):
            finish(ExtensionCommands.shared.descriptions(id: context.uniqueIdentifier))
        case ("commands", "openShortcutSettings"):
            AppDelegate.shared?.showSettings(tab: .extensions)
            finish(nil)

        // Event subscriptions from the shim (see ExtensionEventPush).
        case ("__events", "subscribe"):
            if let event = args["event"] as? String {
                if event.hasPrefix("devtools.") {
                    try ExtensionDevTools.authorize(context: context, requireInspector: false)
                }
                ExtensionEventPush.shared.subscribe(extensionID: context.uniqueIdentifier, event: event, context: context)
            }
            finish(nil)
        default:
            throw APIError("Unsupported API call: \(namespace).\(method)")
        }
    }

    // MARK: sessions on other devices

    /// Open tabs on the other devices that sync (Settings → Sync), as Chrome's
    /// `sessions.Device`: each device has one window holding its tabs, most recent first.
    @MainActor
    private static func syncedDevices(maxResults: Int) -> [[String: Any]] {
        Sync.devices.map { device in
            let tabs: [[String: Any]] = device.tabs.prefix(max(1, maxResults)).enumerated().map { index, tab in
                [
                    "index": index, "windowId": -1, "url": tab.url.absoluteString, "title": tab.title,
                    "active": index == 0, "highlighted": index == 0, "selected": index == 0, "pinned": false,
                    "incognito": false, "discarded": false, "autoDiscardable": true, "groupId": -1,
                    "sessionId": "\(device.id):\(index)",
                ]
            }
            return [
                "deviceName": device.name,
                "sessions": [[
                    "lastModified": Int(device.tabs.first?.lastUsed.timeIntervalSince1970 ?? 0),
                    "window": [
                        "id": -1, "focused": false, "incognito": false, "alwaysOnTop": false,
                        "type": "normal", "state": "normal", "sessionId": device.id, "tabs": tabs,
                    ],
                ]],
            ]
        }
    }

    /// The synced tab a `sessionId` from `syncedDevices` names.
    @MainActor
    private static func syncedTab(sessionID: String) -> SyncDevice.OpenTab? {
        let parts = sessionID.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count >= 2, let index = Int(parts.last!) else { return nil }
        let deviceID = parts.dropLast().joined(separator: ":")
        guard let device = Sync.devices.first(where: { $0.id == deviceID }), device.tabs.indices.contains(index) else { return nil }
        return device.tabs[index]
    }

    // MARK: browsingData

    private func removeBrowsingData(
        types: [String: Any], since: Double, origins: [String]? = nil, excludeOrigins: [String]? = nil,
        finish: @escaping (Any?) -> Void
    ) {
        let dataTypes = Self.websiteDataTypes(for: types)
        if types["history"] as? Bool == true {
            if since > 0 {
                HistoryStore.shared.deleteRange(startTime: since, endTime: Date().timeIntervalSince1970 * 1000)
            } else {
                HistoryStore.shared.clear()
            }
        }
        // The downloads list (the files stay), as in Chrome.
        if types["downloads"] as? Bool == true { DownloadManager.shared.clearFinished(isPrivate: false, since: since > 0 ? Date(timeIntervalSince1970: since / 1000) : nil) }
        if types["passwords"] as? Bool == true {
            PasswordStore.shared.remove(
                since: since > 0 ? Date(timeIntervalSince1970: since / 1000) : nil,
                origins: origins.map(Set.init),
                excludeOrigins: excludeOrigins.map(Set.init)
            )
        }

        removeWebsiteData(
            dataTypes, since: since, origins: origins, excludeOrigins: excludeOrigins, stores: DataStores.all, finish: finish)
    }

    // MARK: runtime.getContexts

    /// The extension's open pages and background, in Chrome's `ExtensionContext` shape. Tabs go
    /// by their index in the window (`tabIndex`, -1 for none); the shim swaps in tab and window ids.
    /// Popups aren't listed: WebKit shows them, and doesn't say when one is open.
    private func extensionContexts(_ context: WKWebExtensionContext) -> [[String: Any]] {
        let id = context.uniqueIdentifier
        var origin = context.baseURL.absoluteString
        if origin.hasSuffix("/") { origin.removeLast() }
        func item(_ type: String, key: String, url: URL?, frameID: Int = 0, tabIndex: Int = -1) -> [String: Any] {
            var item: [String: Any] = [
                "contextType": type, "contextId": key, "tabIndex": tabIndex, "frameId": frameID, "incognito": false,
                "documentOrigin": origin,
            ]
            if let url { item["documentUrl"] = url.absoluteString }
            if frameID >= 0 { item["documentId"] = key }
            return item
        }
        var list: [[String: Any]] = []
        let manifest = context.webExtension.manifest
        if context.webExtension.hasBackgroundContent {
            let background = manifest["background"] as? [String: Any] ?? [:]
            if let worker = background["service_worker"] as? String {
                list.append(item("BACKGROUND", key: "\(id):background", url: URL(string: worker, relativeTo: context.baseURL)?.absoluteURL, frameID: -1))
            } else {
                let page = background["page"] as? String ?? "_generated_background_page.html"
                list.append(item("BACKGROUND", key: "\(id):background", url: URL(string: page, relativeTo: context.baseURL)?.absoluteURL))
            }
        }
        for (index, tab) in browser.allTabs.enumerated() where tab.url != nil && extensions.context(forPage: tab.url) === context {
            list.append(item("TAB", key: tab.id.uuidString, url: tab.url, tabIndex: index))
        }
        if let host = SidePanelManager.shared.host, host.extensionID == id {
            list.append(item("SIDE_PANEL", key: "\(id):side-panel", url: host.requestedURL))
        }
        if let popup = extensions.openPopup(for: id) {
            list.append(item("POPUP", key: "\(id):popup", url: popup.popupWebView?.url))
        }
        if let url = ExtensionOffscreen.shared.url(id: id) {
            list.append(item("OFFSCREEN_DOCUMENT", key: "\(id):offscreen", url: url))
        }
        return list
    }

    // MARK: tabs.favIconUrl

    /// Resolves `favIconUrl` per tab index for `tabs.query` / `tabs.get`. Awake tabs use their
    /// live `faviconURL` immediately; sleeping/unloaded tabs resolve from `FaviconStore` in a
    /// single background pass. Respects `tabs` permission and per-tab host/`activeTab` access.
    static func favIconURLs(
        for context: WKWebExtensionContext,
        in browser: BrowserState,
        store: FaviconStore = .shared,
        completion: @escaping ([Any], [String: String]) -> Void
    ) {
        let hasTabs = context.currentPermissions.contains(.tabs)
        let allowed: (Tab, URL?) -> Bool = { tab, pageURL in
            if hasTabs { return true }
            guard let pageURL else { return false }
            return context.hasAccess(to: pageURL, in: tab)
        }
        var privateFavs: [String: String] = [:]
        if context.hasAccessToPrivateData {
            for priv in ExtensionManager.shared.privateBrowsers {
                for tab in priv.allTabs {
                    guard let pageURL = tab.webView?.url ?? tab.url,
                          allowed(tab, pageURL),
                          let iconURL = FaviconStore.usableFavIconURL(tab.faviconURL) else { continue }
                    privateFavs[pageURL.absoluteString] = iconURL.absoluteString
                }
            }
        }
        resolveFavIconURLs(for: browser.allTabs, allowed: allowed, store: store) { urls in
            completion(urls, privateFavs)
        }
    }

    static func resolveFavIconURLs(
        for tabs: [Tab],
        allowed: (Tab, URL?) -> Bool,
        store: FaviconStore = .shared,
        completion: @escaping ([Any]) -> Void
    ) {
        enum Slot {
            case none
            case ready(String)
            case lookup(URL)
        }
        var slots: [Slot] = []
        slots.reserveCapacity(tabs.count)
        var lookupURLs: [URL] = []
        for tab in tabs {
            let pageURL = tab.webView?.url ?? tab.url
            guard allowed(tab, pageURL) else {
                slots.append(.none)
                continue
            }
            if let direct = FaviconStore.usableFavIconURL(tab.faviconURL) {
                slots.append(.ready(direct.absoluteString))
            } else if let pageURL, pageURL.scheme == "http" || pageURL.scheme == "https" {
                slots.append(.lookup(pageURL))
                lookupURLs.append(pageURL)
            } else {
                slots.append(.none)
            }
        }
        guard !lookupURLs.isEmpty else {
            let result: [Any] = slots.map { slot in
                if case .ready(let value) = slot { return value }
                return NSNull()
            }
            completion(result)
            return
        }
        store.cachedIconURLsBatch(for: lookupURLs) { resolved in
            let result: [Any] = slots.map { slot in
                switch slot {
                case .none: return NSNull()
                case .ready(let value): return value
                case .lookup(let url): return resolved[url] ?? NSNull()
                }
            }
            completion(result)
        }
    }
}