import NaturalLanguage
import WebKit

/// Native implementations of WebExtension APIs that WebKit does not provide, exposed to the
/// compatibility shim through the same private-URL bridge the side panel uses: the shim calls
/// `tabs.create({url: 'tuff-api://<namespace>/<method>/?d=<json>'})`, Tuff intercepts it before a
/// tab is made, and the answer travels back as JSON carried in the call's error (see
/// `ExtensionCompat`). `tabs.create` is the one browser call every extension context can make
/// without a permission, service workers included.
///
/// Unlike the side-panel bridge this one is asynchronous: a handler may take time (clearing website
/// data, say) and calls `completion` when it has an answer; the shim's `tabs.create` promise settles
/// then. Methods that WebKit itself implements are never routed here — the shim only supplies the
/// namespaces the engine lacks.
///
/// Here is what doesn't depend on the app; each app's `ExtensionAPIBridge` adds the rest.
class ExtensionAPISupport {
    static let scheme = "tuff-api"
    /// Prefix of the error message that carries a reply back to the shim.
    static let replyMarker = "__tuff_api__:"

    var extensions: ExtensionManager { .shared }
    /// Whose history and most visited sites extensions see.
    var profileID: UUID { fatalError("each app says") }

    struct APIError: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    /// What a call from the shim asks for.
    static func parse(_ url: URL) -> (namespace: String, method: String, args: [String: Any]) {
        var args: [String: Any] = [:]
        if let text = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "d" })?.value,
           let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] {
            args = object
        }
        return (url.host ?? "", url.pathComponents.dropFirst().first ?? "", args)
    }

    static func reply(_ object: [String: Any]) -> Error {
        let json = (try? JSONSerialization.data(withJSONObject: object)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        return NSError(domain: "Tuff.API", code: 0, userInfo: [NSLocalizedDescriptionKey: replyMarker + json])
    }

    func checkPermission(namespace: String, method: String, args: [String: Any], context: WKWebExtensionContext) throws {
        if let permission = ExtensionAPIPermissions.required(namespace: namespace, method: method, args: args),
           !ExtensionAPIPermissions.granted(permission, in: context.currentPermissions) {
            // Firefox MV2 `browser.contentScripts` has no named permission; it is gated by
            // host permissions (checked and intersected in `ExtensionContentScripts`).
            let mv2ContentScripts = namespace == "contentScripts"
                && context.webExtension.manifestVersion < 3
                && !context.currentPermissionMatchPatterns.isEmpty
            if !mv2ContentScripts {
                throw APIError("This extension does not have the \(permission) permission.")
            }
        }
    }

    // MARK: Routing

    /// Answers a call that needs nothing of the app. False if it isn't one of those.
    func performShared(
        namespace: String, method: String, args: [String: Any], context: WKWebExtensionContext,
        finish: @escaping (Any?) -> Void, fail: @escaping (Error) -> Void
    ) throws -> Bool {
        switch (namespace, method) {
        // chrome.topSites
        case ("topSites", "get"):
            finish(HistoryStore.shared.topSites(profileID: profileID))

        // chrome.history
        case ("history", "search"):
            finish(HistoryStore.shared.chromeSearch(
                text: args["text"] as? String ?? "",
                startTime: args["startTime"] as? Double,
                endTime: args["endTime"] as? Double,
                maxResults: args["maxResults"] as? Int ?? 100,
                profileID: profileID
            ))
        case ("history", "getVisits"):
            finish(HistoryStore.shared.chromeVisits(for: try Self.url(args["url"]), profileID: profileID))
        case ("history", "addUrl"):
            HistoryStore.shared.record(url: try Self.url(args["url"]), title: "", profileID: profileID)
            finish(nil)
        case ("history", "deleteUrl"):
            HistoryStore.shared.deleteUrl(try Self.url(args["url"]), profileID: profileID)
            finish(nil)
        case ("history", "deleteRange"):
            guard let start = args["startTime"] as? Double, let end = args["endTime"] as? Double else {
                throw APIError("startTime and endTime are required.")
            }
            HistoryStore.shared.deleteRange(startTime: start, endTime: end, profileID: profileID)
            finish(nil)
        case ("history", "deleteAll"):
            HistoryStore.shared.clear(profileID: profileID)
            finish(nil)

        // chrome.management
        case ("management", "getAll"):
            finish(extensions.records.map(managementInfo))
        case ("management", "get"):
            guard let id = args["id"] as? String, let record = extensions.records.first(where: { $0.id == id }) else {
                throw APIError("No extension with id: \(args["id"] ?? "?").")
            }
            finish(managementInfo(record))
        case ("management", "getSelf"):
            guard let record = extensions.records.first(where: { $0.id == context.uniqueIdentifier }) else {
                throw APIError("Unknown extension.")
            }
            finish(managementInfo(record))
        case ("management", "getPermissionWarningsById"):
            guard let id = args["id"] as? String, let other = extensions.contexts[id] else {
                throw APIError("No extension with id: \(args["id"] ?? "?").")
            }
            finish(ExtensionManager.permissionSummary(other.webExtension.manifest).map(\.text))
        case ("management", "getPermissionWarningsByManifest"):
            guard let text = args["manifest"] as? String,
                  let manifest = (try? JSONSerialization.jsonObject(with: Data(text.utf8), options: [.json5Allowed])) as? [String: Any] else {
                throw APIError("Manifest is not valid JSON.")
            }
            finish(ExtensionManager.permissionSummary(manifest).map(\.text))
        case ("management", "uninstall"):
            guard let id = args["id"] as? String, extensions.records.contains(where: { $0.id == id }) else {
                throw APIError("No extension with id: \(args["id"] ?? "?").")
            }
            // Removing another extension always asks, whatever the caller passes.
            Task { @MainActor in
                if await self.extensions.confirmUninstall(id: id) {
                    finish(nil)
                } else {
                    fail(APIError("User cancelled uninstall request."))
                }
            }
        case ("management", "setEnabled"):
            guard let id = args["id"] as? String, let enabled = args["enabled"] as? Bool else {
                throw APIError("id and enabled are required.")
            }
            extensions.setEnabled(enabled, id: id)
            finish(nil)
        case ("management", "uninstallSelf"):
            let id = context.uniqueIdentifier
            Task { @MainActor in
                if await self.extensions.confirmUninstall(id: id) {
                    finish(nil)
                } else {
                    fail(APIError("The extension wasn’t removed."))
                }
            }

        // chrome.offscreen (MV3)
        case ("offscreen", "createDocument"):
            guard let path = args["url"] as? String,
                  let url = URL(string: path, relativeTo: context.baseURL)?.absoluteURL else {
                throw APIError("url is required.")
            }
            ExtensionOffscreen.shared.create(url: url, context: context, finish: finish, fail: fail)
        case ("offscreen", "closeDocument"):
            ExtensionOffscreen.shared.close(id: context.uniqueIdentifier, finish: finish, fail: fail)
        case ("offscreen", "hasDocument"):
            ExtensionOffscreen.shared.has(id: context.uniqueIdentifier, finish: finish)

        // chrome.storage.sync / browser.storage.sync (ExtensionSyncStorage + Firefox Sync)
        case ("storage.sync", "isMigrated"):
            finish(ExtensionSyncStorage.shared.isMigrated(extensionID: context.uniqueIdentifier))
        case ("storage.sync", "seedIfNeeded"):
            ExtensionSyncStorage.shared.seedFromLocalIfNeeded(
                args["items"] as? [String: Any] ?? [:],
                extensionID: context.uniqueIdentifier,
                manifest: context.webExtension.manifest
            )
            finish(nil)
        case ("storage.sync", "get"):
            finish(ExtensionSyncStorage.shared.get(
                keys: args["keys"],
                extensionID: context.uniqueIdentifier,
                manifest: context.webExtension.manifest
            ))
        case ("storage.sync", "set"):
            _ = try ExtensionSyncStorage.shared.set(
                items: args["items"] as? [String: Any] ?? [:],
                extensionID: context.uniqueIdentifier,
                manifest: context.webExtension.manifest
            )
            finish(nil)
        case ("storage.sync", "remove"):
            let keys: [String]
            if let single = args["keys"] as? String { keys = [single] }
            else if let list = args["keys"] as? [String] { keys = list }
            else { keys = [] }
            _ = ExtensionSyncStorage.shared.remove(
                keys: keys,
                extensionID: context.uniqueIdentifier,
                manifest: context.webExtension.manifest
            )
            finish(nil)
        case ("storage.sync", "clear"):
            _ = ExtensionSyncStorage.shared.clear(
                extensionID: context.uniqueIdentifier,
                manifest: context.webExtension.manifest
            )
            finish(nil)
        case ("storage.sync", "getKeys"):
            finish(ExtensionSyncStorage.shared.getKeys(
                extensionID: context.uniqueIdentifier,
                manifest: context.webExtension.manifest
            ))
        case ("storage.sync", "getBytesInUse"):
            finish(ExtensionSyncStorage.shared.getBytesInUse(
                keys: args["keys"],
                extensionID: context.uniqueIdentifier,
                manifest: context.webExtension.manifest
            ))

        // Gaps in namespaces WebKit has.
        case ("i18n", "detectLanguage"):
            finish(Self.detectLanguage(args["text"] as? String ?? ""))
        case ("runtime", "getBrowserInfo"):
            let info = Bundle.main.infoDictionary ?? [:]
            finish([
                "name": "Tuff", "vendor": "Tuff",
                "version": info["CFBundleShortVersionString"] as? String ?? "",
                "buildID": info["CFBundleVersion"] as? String ?? "",
            ])
        case ("runtime", "packageStat"):
            finish(try Self.packageStat(path: args["path"] as? String ?? "/", in: extensions.resourcesDirectory(forID: context.uniqueIdentifier)))
        case ("runtime", "packageList"):
            finish(try Self.packageList(path: args["path"] as? String ?? "/", in: extensions.resourcesDirectory(forID: context.uniqueIdentifier)))

        // Internal permission calls for native-only names WebKit rejects in permissions.*.
        case ("__permissions", "contains"):
            let names = args["permissions"] as? [String] ?? []
            finish(names.allSatisfy { context.currentPermissions.contains(WKWebExtension.Permission(rawValue: $0)) })
        case ("__permissions", "request"):
            extensions.requestNativePermissions(args["permissions"] as? [String] ?? [], context: context, completion: finish)
        case ("__permissions", "remove"):
            let names = args["permissions"] as? [String] ?? []
            let optional = ExtensionPackages.declaredOptionalPermissions(of: context.webExtension)
            guard !names.isEmpty, Set(names).isSubset(of: optional) else { finish(false); break }
            for name in names {
                context.setPermissionStatus(.unknown, for: WKWebExtension.Permission(rawValue: name))
            }
            extensions.forgetOptionalPermissions(names, id: context.uniqueIdentifier)
            finish(true)
        // Event subscriptions from the shim (see ExtensionEventPush).
        case ("__events", "unsubscribe"):
            if let event = args["event"] as? String {
                ExtensionEventPush.shared.unsubscribe(extensionID: context.uniqueIdentifier, event: event)
            }
            finish(nil)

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

        // The device (ExtensionDevice)
        case ("system.cpu", "getInfo"):
            finish(ExtensionDevice.cpuInfo())
        case ("system.memory", "getInfo"):
            finish(ExtensionDevice.memoryInfo())
        case ("dns", "resolve"):
            let hostname = try Self.string(args["hostname"])
            guard !hostname.isEmpty else { throw APIError("A hostname is required.") }
            ExtensionDevice.resolve(hostname, flags: args["flags"] as? [String] ?? [], finish: finish, fail: fail)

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

        // Rules that send a page elsewhere, which WebKit can't take (ExtensionPageRedirects)
        case ("declarativeNetRequest", "updatePageRedirects"):
            guard context.currentPermissions.contains(.declarativeNetRequest) || context.currentPermissions.contains(.declarativeNetRequestWithHostAccess) else {
                throw APIError("This extension does not have the declarativeNetRequest permission.")
            }
            try ExtensionPageRedirects.shared.update(extensionID: context.uniqueIdentifier, dynamic: args["dynamic"] as? Bool ?? false,
                                                     remove: args["remove"] as? [Int] ?? [],
                                                     add: args["add"] as? [[String: Any]] ?? [])
            finish(nil)
        case ("declarativeNetRequest", "pageRedirects"):
            finish(ExtensionPageRedirects.shared.list(extensionID: context.uniqueIdentifier, dynamic: args["dynamic"] as? Bool ?? false))
        // Rules for some tabs, and others WebKit gets wrong (ExtensionTabRules)
        case ("declarativeNetRequest", "updateTabRules"):
            guard context.currentPermissions.contains(.declarativeNetRequest) || context.currentPermissions.contains(.declarativeNetRequestWithHostAccess) else {
                throw APIError("This extension does not have the declarativeNetRequest permission.")
            }
            ExtensionTabRules.shared.update(extensionID: context.uniqueIdentifier, remove: args["remove"] as? [Int] ?? [], add: args["add"] as? [[String: Any]] ?? []) { error in
                if let error { fail(error) } else { finish(nil) }
            }
        case ("declarativeNetRequest", "tabRules"):
            finish(ExtensionTabRules.shared.list(extensionID: context.uniqueIdentifier))

        // Messages between extensions, and from pages an extension names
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

        default:
            return false
        }
        return true
    }

    static func url(_ value: Any?) throws -> URL {
        guard let string = value as? String, let url = URL(string: string) else { throw APIError("Invalid url.") }
        return url
    }

    static func string(_ value: Any?) throws -> String {
        guard let string = value as? String else { throw APIError("A string argument is missing.") }
        return string
    }

    static func int(_ value: Any?) throws -> Int {
        guard let id = value as? Int else { throw APIError("id is required.") }
        return id
    }

    // MARK: i18n.detectLanguage

    /// Chrome's answer shape: up to three languages with a percentage each.
    static func detectLanguage(_ text: String) -> [String: Any] {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        let hypotheses = recognizer.languageHypotheses(withMaximum: 3).sorted { $0.value > $1.value }
        let languages = hypotheses.map { ["language": $0.key.rawValue, "percentage": Int(($0.value * 100).rounded())] }
        return ["isReliable": (hypotheses.first?.value ?? 0) >= 0.8, "languages": languages.isEmpty ? [["language": "und", "percentage": 100]] : languages]
    }

    // MARK: browsingData

    /// The data types Tuff can actually remove, for `browsingData.settings`.
    static let removableDataTypes: [String: Bool] = [
        "cache": true, "cookies": true, "localStorage": true, "sessionStorage": true,
        "indexedDB": true, "webSQL": true, "serviceWorkers": true, "fileSystems": true, "history": true,
        "cacheStorage": true, "appcache": true,
        "downloads": true, "formData": true, "passwords": true,
    ]

    static func websiteDataTypes(for types: [String: Any]) -> Set<String> {
        var dataTypes = Set<String>()
        if types["cache"] as? Bool == true {
            dataTypes.formUnion([WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache, WKWebsiteDataTypeFetchCache])
        }
        if types["cookies"] as? Bool == true { dataTypes.insert(WKWebsiteDataTypeCookies) }
        if types["localStorage"] as? Bool == true { dataTypes.insert(WKWebsiteDataTypeLocalStorage) }
        if types["sessionStorage"] as? Bool == true { dataTypes.insert(WKWebsiteDataTypeSessionStorage) }
        if types["indexedDB"] as? Bool == true { dataTypes.insert(WKWebsiteDataTypeIndexedDBDatabases) }
        if types["webSQL"] as? Bool == true { dataTypes.insert(WKWebsiteDataTypeWebSQLDatabases) }
        if types["serviceWorkers"] as? Bool == true { dataTypes.insert(WKWebsiteDataTypeServiceWorkerRegistrations) }
        if types["fileSystems"] as? Bool == true { dataTypes.insert(WKWebsiteDataTypeFileSystem) }
        if types["cacheStorage"] as? Bool == true { dataTypes.insert(WKWebsiteDataTypeFetchCache) }
        if types["appcache"] as? Bool == true { dataTypes.insert(WKWebsiteDataTypeOfflineWebApplicationCache) }
        if types["formData"] as? Bool == true { dataTypes.insert(WKWebsiteDataTypeSearchFieldRecentSearches) }
        return dataTypes
    }

    /// Removes sites' data, never an installed extension's own.
    func removeWebsiteData(
        _ dataTypes: Set<String>, since: Double, origins: [String]?, excludeOrigins: [String]?, stores: [WKWebsiteDataStore],
        finish: @escaping (Any?) -> Void
    ) {
        guard !dataTypes.isEmpty else { finish(nil); return }
        // Exclude installed extensions' own origins so removing Fetch caches / service workers
        // never terminates the calling extension's own service worker.
        let protectedHosts = Set(extensions.records.map { $0.id.lowercased() })
        let originHosts = origins.map { Set($0.compactMap { URL(string: $0)?.host?.lowercased() }) }
        let excludedHosts = excludeOrigins.map { Set($0.compactMap { URL(string: $0)?.host?.lowercased() }) }
        let group = DispatchGroup()
        if since > 0 {
            removeWebsiteData(
                dataTypes, since: Date(timeIntervalSince1970: since / 1000), stores: stores,
                protectedHosts: protectedHosts, originHosts: originHosts, excludedHosts: excludedHosts, group: group
            )
            group.notify(queue: .main) { finish(nil) }
            return
        }
        for store in stores {
            group.enter()
            store.fetchDataRecords(ofTypes: dataTypes) { records in
                let targets = records.filter {
                    Self.browsingDataHostMatches(
                        $0.displayName, protected: protectedHosts, origins: originHosts, excluded: excludedHosts
                    )
                }
                if targets.isEmpty {
                    group.leave()
                } else {
                    store.removeData(ofTypes: dataTypes, for: targets) { group.leave() }
                }
            }
        }
        group.notify(queue: .main) { finish(nil) }
    }

    /// Whether `browsingData` may remove a host's data: never an installed extension's own, and
    /// only the hosts `origins` names (or those `excludeOrigins` doesn't), subdomains included.
    static func browsingDataHostMatches(
        _ host: String, protected: Set<String>, origins: Set<String>?, excluded: Set<String>?
    ) -> Bool {
        var name = host.lowercased()
        if name.hasPrefix(".") { name.removeFirst() }
        if protected.contains(name) || name.hasSuffix("-extension") { return false }
        func covers(_ hosts: Set<String>) -> Bool {
            hosts.contains { $0 == name || $0.hasSuffix("." + name) || name.hasSuffix("." + $0) }
        }
        if let origins, !covers(origins) { return false }
        if let excluded, covers(excluded) { return false }
        return true
    }

    /// Website data types WebKit limits by date (`removeData(ofTypes:modifiedSince:)`): an origin's
    /// storage of that type goes if any of it changed since then. Checked on a persistent store:
    /// local storage, IndexedDB and Cache Storage written before the date stay. Service worker
    /// registrations don't: WebKit removes every one whatever the date, so a dated call leaves them.
    static let datedStorageTypes: Set<String> = [
        WKWebsiteDataTypeLocalStorage, WKWebsiteDataTypeSessionStorage, WKWebsiteDataTypeIndexedDBDatabases,
        WKWebsiteDataTypeWebSQLDatabases, WKWebsiteDataTypeFileSystem, WKWebsiteDataTypeFetchCache,
    ]
    /// The HTTP caches. A dated removal can't hurt an extension, so it needs no host check.
    static let datedCacheTypes: Set<String> = [WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache]

    /// The cookies a dated removal takes: those created at or after `since` (WebKit keeps the
    /// creation time in the cookie's `Created` property), on the hosts that match. A cookie with no
    /// creation time is kept.
    static func cookiesToRemove(
        _ cookies: [HTTPCookie], since: Date, protected: Set<String>, origins: Set<String>?, excluded: Set<String>?
    ) -> [HTTPCookie] {
        let created = HTTPCookiePropertyKey("Created")
        return cookies.filter { cookie in
            guard let value = cookie.properties?[created] as? NSNumber,
                  value.doubleValue >= since.timeIntervalSinceReferenceDate
            else { return false }
            return browsingDataHostMatches(cookie.domain, protected: protected, origins: origins, excluded: excluded)
        }
    }

    /// `browsingData` with `since`. WebKit's one dated call can't be told which sites to leave, and
    /// a sweeping removal signs the user out everywhere, so each kind takes what can be limited to
    /// the time asked for and nothing more:
    /// - cookies: only those created since then, read one by one (origins honoured);
    /// - HTTP cache: the dated call;
    /// - site storage: the dated call, on a store where no extension holds that kind of data (the
    ///   extensions' own pages share the main store); where one does, or with `origins` /
    ///   `excludeOrigins`, it's left alone;
    /// - service workers: left alone (WebKit can't remove them by date).
    private func removeWebsiteData(
        _ dataTypes: Set<String>, since date: Date, stores: [WKWebsiteDataStore], protectedHosts: Set<String>,
        originHosts: Set<String>?, excludedHosts: Set<String>?, group: DispatchGroup
    ) {
        let filtered = originHosts != nil || excludedHosts != nil
        for store in stores {
            if dataTypes.contains(WKWebsiteDataTypeCookies) {
                group.enter()
                let cookieStore = store.httpCookieStore
                cookieStore.getAllCookies { cookies in
                    let doomed = Self.cookiesToRemove(
                        cookies, since: date, protected: protectedHosts, origins: originHosts, excluded: excludedHosts
                    )
                    for cookie in doomed {
                        group.enter()
                        cookieStore.delete(cookie) { group.leave() }
                    }
                    group.leave()
                }
            }
            guard !filtered else { continue }
            let cache = dataTypes.intersection(Self.datedCacheTypes)
            if !cache.isEmpty {
                group.enter()
                store.removeData(ofTypes: cache, modifiedSince: date) { group.leave() }
            }
            let storage = dataTypes.intersection(Self.datedStorageTypes)
            guard !storage.isEmpty else { continue }
            group.enter()
            store.fetchDataRecords(ofTypes: storage) { records in
                let held = records.filter {
                    !Self.browsingDataHostMatches($0.displayName, protected: protectedHosts, origins: nil, excluded: nil)
                }.reduce(into: Set<String>()) { $0.formUnion($1.dataTypes) }
                let safe = storage.subtracting(held)
                if safe.isEmpty {
                    group.leave()
                } else {
                    store.removeData(ofTypes: safe, modifiedSince: date) { group.leave() }
                }
            }
        }
    }

    // MARK: runtime.getPackageDirectoryEntry

    static func resolvePackageURL(_ rawPath: String, in root: URL?) throws -> (url: URL, fullPath: String) {
        guard let root else { throw APIError("Extension package directory is unavailable.") }
        let base = root.standardizedFileURL
        let trimmed = rawPath.trimmingCharacters(in: .whitespaces)
        let components = trimmed.split(separator: "/").map(String.init)
        var resolved: [String] = []
        for part in components {
            if part.isEmpty || part == "." { continue }
            if part == ".." {
                if !resolved.isEmpty { resolved.removeLast() }
                continue
            }
            resolved.append(part)
        }
        let target = resolved.reduce(base) { $0.appendingPathComponent($1) }.standardizedFileURL
        guard target.path == base.path || target.path.hasPrefix(base.path + "/") else {
            throw APIError("Path is outside the extension package.")
        }
        let fullPath = resolved.isEmpty ? "/" : "/" + resolved.joined(separator: "/")
        return (target, fullPath)
    }

    static func packageStat(path: String, in root: URL?) throws -> [String: Any] {
        let (target, fullPath) = try resolvePackageURL(path, in: root)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: target.path, isDirectory: &isDir) else {
            throw APIError("NotFoundError: Entry not found.")
        }
        if target.lastPathComponent.hasPrefix("__tuff_") {
            throw APIError("NotFoundError: Entry not found.")
        }
        let attrs = (try? FileManager.default.attributesOfItem(atPath: target.path)) ?? [:]
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = ((attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0) * 1000
        return [
            "name": fullPath == "/" ? "" : target.lastPathComponent,
            "fullPath": fullPath,
            "isDirectory": isDir.boolValue,
            "isFile": !isDir.boolValue,
            "size": size,
            "modificationTime": mtime,
        ]
    }

    static func packageList(path: String, in root: URL?) throws -> [[String: Any]] {
        let (target, fullPath) = try resolvePackageURL(path, in: root)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: target.path, isDirectory: &isDir), isDir.boolValue else {
            throw APIError("NotFoundError: Directory not found.")
        }
        let items = (try? FileManager.default.contentsOfDirectory(at: target, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey], options: [.skipsHiddenFiles])) ?? []
        return items.compactMap { item -> [String: Any]? in
            let name = item.lastPathComponent
            if name.hasPrefix("__tuff_") { return nil }
            let values = try? item.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey])
            let dir = values?.isDirectory ?? false
            let entryPath = fullPath == "/" ? "/\(name)" : "\(fullPath)/\(name)"
            return [
                "name": name,
                "fullPath": entryPath,
                "isDirectory": dir,
                "isFile": !dir,
                "size": values?.fileSize ?? 0,
                "modificationTime": (values?.contentModificationDate?.timeIntervalSince1970 ?? 0) * 1000,
            ]
        }.sorted { ($0["name"] as? String ?? "") < ($1["name"] as? String ?? "") }
    }

    // MARK: management

    func managementInfo(_ record: ExtensionRecord) -> [String: Any] {
        let context = extensions.contexts[record.id]
        var info: [String: Any] = [
            "id": record.id,
            "name": record.name,
            "version": record.version,
            "enabled": record.enabled,
            "type": record.isStaticTheme ? "theme" : "extension",
            "installType": record.source == .unpacked ? "development" : "normal",
            "mayDisable": true,
            "isApp": false,
            "disabledReason": record.enabled ? "unknown" : "user",
        ]
        if let name = record.versionName { info["versionName"] = name }
        if let optionsURL = context?.optionsPageURL { info["optionsUrl"] = optionsURL.absoluteString }
        if let homepage = context?.webExtension.manifest["homepage_url"] as? String { info["homepageUrl"] = homepage }
        return info
    }
}
