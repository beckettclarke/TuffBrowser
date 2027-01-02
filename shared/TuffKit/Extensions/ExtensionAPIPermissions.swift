import WebKit

/// The permission an extension needs for each call the compatibility shim sends to Tuff, and each event Tuff sends back.
enum ExtensionAPIPermissions {
    private static let namespaces = [
        "topSites": "topSites", "history": "history", "browsingData": "browsingData",
        "management": "management", "sessions": "sessions", "notifications": "notifications",
        "offscreen": "offscreen", "identity": "identity", "downloads": "downloads",
        "system.cpu": "system.cpu", "system.memory": "system.memory", "system.storage": "system.storage",
        "power": "power", "idle": "idle", "tts": "tts", "ttsEngine": "ttsEngine", "search": "search",
        "userScripts": "userScripts", "contentScripts": "scripting",
        "tabGroups": "tabGroups", "contextualIdentities": "contextualIdentities",
        "contentSettings": "contentSettings", "clipboard": "clipboardWrite", "find": "find",
        "omnibox": "omnibox", "theme": "theme", "bookmarks": "bookmarks", "readingList": "readingList",
        "declarativeContent": "declarativeContent", "captivePortal": "captivePortal",
        "system.display": "system.display", "dns": "dns", "pageCapture": "pageCapture", "debugger": "debugger",
        "webAuthenticationProxy": "webAuthenticationProxy",
        "pkcs11": "pkcs11", "proxy": "proxy", "storage.managed": "storage", "storage.sync": "storage",
        "gcm": "gcm", "instanceID": "gcm",
        "tabCapture": "tabCapture", "desktopCapture": "desktopCapture", "webRequest": "webRequest",
        "menus": "menus", "contextMenus": "menus",
    ]

    /// Whether `permissions` covers `permission`. Chrome's `contextMenus` and Firefox's `menus`
    /// are the same API, so either one grants it.
    static func granted(_ permission: String, in permissions: Set<WKWebExtension.Permission>) -> Bool {
        if permission == "menus" { return permissions.contains(.menus) || permissions.contains(.contextMenus) }
        return permissions.contains(WKWebExtension.Permission(rawValue: permission))
    }

    static func setting(_ path: String) -> String? {
        if path.hasPrefix("privacy.") { return "privacy" }
        if path.hasPrefix("proxy.") { return "proxy" }
        if path.hasPrefix("fontSettings.") { return "fontSettings" }
        if path.hasPrefix("browserSettings.") { return "browserSettings" }
        return nil
    }

    static func event(_ name: String) -> String? {
        if name.hasPrefix("settings.onChange.") { return setting(String(name.dropFirst("settings.onChange.".count))) }
        if name == "storage.managed.onChanged" || name == ExtensionSyncStorage.changedEvent { return "storage" }
        if name == "declarativeNetRequest.onRuleMatchedDebug" { return "declarativeNetRequestFeedback" }
        let parts = name.split(separator: ".")
        // system.cpu, system.storage…: the namespace is the first two parts.
        let namespace = parts.prefix(parts.first == "system" ? 2 : 1).joined(separator: ".")
        return namespaces[namespace]
    }

    static func required(namespace: String, method: String, args: [String: Any] = [:]) -> String? {
        if namespace == "__events" { return (args["event"] as? String).map(event) ?? nil }
        if namespace == "settings" { return (args["path"] as? String).flatMap(setting) }
        if namespace == "tabs" {
            if ["group", "ungroup"].contains(method) { return "tabGroups" }
            if ["hide", "show"].contains(method) { return "tabHide" }
            return nil
        }
        if namespace == "cookies" { return "cookies" }
        // Chrome lets every extension ask about and remove itself; the rest is about other extensions.
        if namespace == "management", ["getSelf", "uninstallSelf", "getPermissionWarningsByManifest"].contains(method) { return nil }
        if namespace == "userScripts", ["replyMessage", "portMessage", "portDisconnect"].contains(method) { return nil }
        if namespace == "tabCapture", ["startStream", "frame", "stop"].contains(method) { return nil }
        return namespaces[namespace]
    }
}
