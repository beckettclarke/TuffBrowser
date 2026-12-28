import CryptoKit
import Foundation
import WebKit

/// What the apps' `ExtensionManager`s have in common: finding extensions in the stores, reading their packages and
/// manifests, and what an extension may do. Nothing here keeps any state.
class ExtensionPackages: NSObject {
    enum InstallSource {
        case chrome(id: String)
        case edge(id: String)
        case firefox(slug: String)
        case archive(URL)
        case folder(URL)
    }

    enum InstallError: LocalizedError {
        case badResponse, badSignature, badArchive, noManifest, theme, busy, cancelled, recovery
        case rolledBack(String, String)
        var errorDescription: String? {
            switch self {
            case .recovery: "Restart Tuff outside Recovery Mode to install extensions."
            case .rolledBack(let version, let reason): "The update failed. Tuff restored version \(version). \(reason)"
            case .badResponse: "The store didn’t return an extension package."
            case .badSignature: "The extension package wasn’t signed by its developer, so it may have been changed on the way. Try again on another network."
            case .badArchive: "The extension package couldn’t be unpacked."
            case .noManifest: "No manifest.json was found in the extension."
            case .theme: "This is a browser theme, which Tuff can’t use. Tuff’s own look is set in Settings › Appearance."
            case .busy: "The extension is still starting or stopping. Try again in a moment."
            case .cancelled: "Cancelled."
            }
        }
    }

    /// The Chrome version Tuff claims to the Web Store. It must be at least an extension's
    /// `minimum_chrome_version` or the store refuses to serve it, so it follows Chrome's
    /// releases (the same count the Chrome user agent uses).
    static var chromeProdVersion: String {
        "\(BrowserVersions.chromeMajorVersion()).0.0.0"
    }

    /// This Mac's architecture as the Chrome update service names it.
    static var chromeArch: String {
        #if arch(arm64)
        "arm64"
        #else
        "x86-64"
        #endif
    }

    static func chromeDownloadURL(id: String) -> URL {
        let x = "id%3D\(id)%26installsource%3Dondemand%26uc"
        return URL(string: "https://clients2.google.com/service/update2/crx?response=redirect&os=mac&arch=\(chromeArch)&os_arch=\(chromeArch)&prod=chromecrx&prodchannel=stable&prodversion=\(chromeProdVersion)&lang=en-US&acceptformat=crx2,crx3&x=\(x)")!
    }

    /// Edge Add-ons' update service, as Edge itself asks it. It redirects to a CDN that only
    /// serves plain HTTP, so the package's signature is checked before it is used (`CRXSignature`).
    static func edgeDownloadURL(id: String) -> URL {
        let x = "id%3D\(id)%26installsource%3Dondemand%26uc"
        return URL(string: "https://edge.microsoft.com/extensionwebstorebase/v1/crx?response=redirect&prod=chromiumcrx&prodchannel=&x=\(x)")!
    }

    /// Whether a manifest was written for Firefox: it names a Gecko ID (or the older
    /// `applications.gecko`), which Chrome extensions never do.
    static func isGeckoManifest(_ manifest: [String: Any]) -> Bool {
        for key in ["browser_specific_settings", "applications"] {
            if (manifest[key] as? [String: Any])?["gecko"] != nil { return true }
        }
        return false
    }

    static func firefoxDownloadURL(slug: String) -> URL? {
        let encoded = slug.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? slug
        return URL(string: "https://addons.mozilla.org/firefox/downloads/latest/\(encoded)/latest.xpi")
    }

    /// Accepts a Chrome Web Store / Edge Add-ons / Firefox Add-ons URL, or a bare Chrome extension ID.
    static func source(from text: String) -> InstallSource? {
        let input = text.trimmed
        if input.range(of: "^[a-p]{32}$", options: .regularExpression) != nil { return .chrome(id: input) }
        guard let url = URL(string: input), let host = url.host else { return nil }
        if host.contains("chromewebstore.google.com") || host.contains("chrome.google.com") {
            if let id = url.pathComponents.last(where: { $0.range(of: "^[a-p]{32}$", options: .regularExpression) != nil }) {
                return .chrome(id: id)
            }
        }
        if host == "microsoftedge.microsoft.com",
           let id = url.pathComponents.last(where: { $0.range(of: "^[a-p]{32}$", options: .regularExpression) != nil }) {
            return .edge(id: id)
        }
        if host == "addons.mozilla.org", let i = url.pathComponents.firstIndex(of: "addon"), i + 1 < url.pathComponents.count {
            return .firefox(slug: url.pathComponents[i + 1])
        }
        return nil
    }

    /// `chrome-extension://<id>/` for Chrome and unpacked extensions (what they expect their
    /// origin to look like), `webkit-extension://<id>/` for Firefox ones. Firefox's own
    /// `moz-extension:` is avoided on purpose: extensions read it as "running in Firefox" and
    /// switch on Gecko-only code paths.
    static func baseURL(for record: ExtensionRecord) -> URL? {
        let scheme = record.source == .firefox ? "webkit-extension" : "chrome-extension"
        return URL(string: "\(scheme)://\(record.id)/")
    }

    static func isExtensionPage(_ url: URL?) -> Bool {
        url?.scheme?.hasSuffix("-extension") ?? false
    }

    /// Optional named permissions listed in the manifest (excluding MV2 host patterns).
    static func declaredOptionalPermissions(of webExtension: WKWebExtension) -> Set<String> {
        let fromManifest = (webExtension.manifest["optional_permissions"] as? [Any] ?? [])
            .compactMap { $0 as? String }
            .filter { $0 != "<all_urls>" && !$0.contains("://") }
        return Set(fromManifest).union(webExtension.optionalPermissions.map(\.rawValue))
    }

    /// Optional host match patterns listed in the manifest (`optional_host_permissions` in MV3,
    /// host patterns in `optional_permissions` in MV2).
    static func declaredOptionalMatchPatterns(of webExtension: WKWebExtension) -> Set<WKWebExtension.MatchPattern> {
        var patterns = webExtension.optionalPermissionMatchPatterns
        let manifestHosts = ((webExtension.manifest["optional_host_permissions"] as? [Any] ?? [])
            + (webExtension.manifest["optional_permissions"] as? [Any] ?? []))
            .compactMap { $0 as? String }
            .filter { $0 == "<all_urls>" || $0.contains("://") }
        for text in manifestHosts {
            if let pattern = try? WKWebExtension.MatchPattern(string: text) {
                patterns.insert(pattern)
            }
        }
        return patterns
    }

    /// The broadest optional match pattern for `url` that is covered by `webExtension`'s declared
    /// optional host patterns (`scheme://host/*`, falling back to `url`'s path if narrowed).
    static func optionalHostPattern(for url: URL, in webExtension: WKWebExtension) -> WKWebExtension.MatchPattern? {
        guard let scheme = url.scheme?.lowercased(), !scheme.isEmpty else { return nil }
        let optional = declaredOptionalMatchPatterns(of: webExtension)
        if scheme == "file" {
            if let allFiles = try? WKWebExtension.MatchPattern(string: "file:///*"),
               optional.contains(where: { $0.matches(allFiles) }) {
                return allFiles
            }
            if let exact = try? WKWebExtension.MatchPattern(scheme: "file", host: "", path: url.path.isEmpty ? "/*" : url.path),
               optional.contains(where: { $0.matches(exact) }) {
                return exact
            }
            return nil
        }
        guard let host = url.host(percentEncoded: false)?.lowercased(), !host.isEmpty else { return nil }
        let bracketed = host.contains(":") ? "[\(host)]" : host
        if let origin = try? WKWebExtension.MatchPattern(scheme: scheme, host: bracketed, path: "/*"),
           optional.contains(where: { $0.matches(origin) }) {
            return origin
        }
        let path = url.path.isEmpty ? "/" : url.path
        if let exact = try? WKWebExtension.MatchPattern(scheme: scheme, host: bracketed, path: path),
           optional.contains(where: { $0.matches(exact) }) {
            return exact
        }
        return nil
    }

    /// Records optional named permissions the user explicitly allowed, filtering to those the
    /// manifest declares as optional and the user has not switched off.
    static func addOptionalPermissions(_ names: [String], of webExtension: WKWebExtension, to record: inout ExtensionRecord) {
        let optional = declaredOptionalPermissions(of: webExtension)
        let denied = Set(record.deniedPermissions ?? [])
        var saved = Set(record.optionalPermissions ?? [])
        for name in names where optional.contains(name) && !denied.contains(name) {
            saved.insert(name)
        }
        record.optionalPermissions = saved.isEmpty ? nil : saved.sorted()
    }

    /// Records optional host match patterns the user explicitly allowed, filtering to those
    /// covered by the manifest's optional host patterns.
    static func addOptionalHosts(_ patterns: Set<WKWebExtension.MatchPattern>, of webExtension: WKWebExtension, to record: inout ExtensionRecord) {
        guard record.access == .all else { return }
        let optional = declaredOptionalMatchPatterns(of: webExtension)
        var saved = Set(record.optionalHosts ?? [])
        for pattern in patterns {
            if record.fileAccess == false, pattern.scheme == "file" { continue }
            if optional.contains(where: { $0.matches(pattern) }) {
                saved.insert(pattern.string)
            }
        }
        record.optionalHosts = saved.isEmpty ? nil : saved.sorted()
    }

    /// Forgets optional named permissions that were revoked or switched off.
    static func removeOptionalPermissions(_ names: [String], from record: inout ExtensionRecord) {
        guard var saved = record.optionalPermissions, !saved.isEmpty else { return }
        let drop = Set(names)
        saved.removeAll { drop.contains($0) }
        record.optionalPermissions = saved.isEmpty ? nil : saved
    }

    /// Forgets optional host patterns that were revoked (`chrome.permissions.remove`).
    static func removeOptionalHosts(_ removed: Set<WKWebExtension.MatchPattern>, from record: inout ExtensionRecord) {
        guard !removed.isEmpty, var saved = record.optionalHosts, !saved.isEmpty else { return }
        let removedStrings = Set(removed.map(\.string))
        saved.removeAll { text in
            if removedStrings.contains(text) { return true }
            guard let pattern = try? WKWebExtension.MatchPattern(string: text) else { return false }
            return removed.contains { $0.matches(pattern) }
        }
        record.optionalHosts = saved.isEmpty ? nil : saved
    }

    /// Drops saved optional grants that the current manifest no longer lists as optional.
    static func pruneOptionalGrants(of webExtension: WKWebExtension, in record: inout ExtensionRecord) {
        if let saved = record.optionalPermissions {
            let optional = declaredOptionalPermissions(of: webExtension)
            let kept = saved.filter { optional.contains($0) }
            record.optionalPermissions = kept.isEmpty ? nil : kept
        }
        if let saved = record.optionalHosts {
            let optional = declaredOptionalMatchPatterns(of: webExtension)
            let kept = saved.filter { text in
                guard let pattern = try? WKWebExtension.MatchPattern(string: text) else { return false }
                return optional.contains { $0.matches(pattern) }
            }
            record.optionalHosts = kept.isEmpty ? nil : kept
        }
    }

    /// Like Chrome, permissions listed in the manifest are granted at install time (the user
    /// already confirmed them in the install prompt), then previously allowed optional grants
    /// and the choices from the extension's details page are applied on top.
    static func grantPermissions(to context: WKWebExtensionContext, webExtension: WKWebExtension, record: ExtensionRecord) {
        let denied = Set(record.deniedPermissions ?? [])
        for name in webExtension.manifest["permissions"] as? [String] ?? []
        where name != "<all_urls>" && !name.contains("://") {
            context.setPermissionStatus(.grantedExplicitly, for: WKWebExtension.Permission(rawValue: name))
        }
        for permission in webExtension.requestedPermissions {
            context.setPermissionStatus(.grantedExplicitly, for: permission)
        }
        let optionalNamed = declaredOptionalPermissions(of: webExtension)
        for name in record.optionalPermissions ?? [] where optionalNamed.contains(name) && !denied.contains(name) {
            context.setPermissionStatus(.grantedExplicitly, for: WKWebExtension.Permission(rawValue: name))
        }
        // WebKit only delivers webRequest events to an extension that also holds
        // webRequestBlocking (it can't block either way). Chrome and Firefox deliver them with
        // webRequest alone, which is all a request-watching extension asks for.
        let blocking = WKWebExtension.Permission(rawValue: "webRequestBlocking")
        if context.currentPermissions.contains(.webRequest),
           !context.currentPermissions.contains(blocking),
           !denied.contains("webRequest"),
           !denied.contains("webRequestBlocking") {
            context.setPermissionStatus(.grantedExplicitly, for: blocking)
        }
        switch record.access {
        case .all:
            for pattern in webExtension.allRequestedMatchPatterns {
                context.setPermissionStatus(.grantedExplicitly, for: pattern)
            }
            let optionalHosts = declaredOptionalMatchPatterns(of: webExtension)
            for text in record.optionalHosts ?? [] {
                guard let pattern = try? WKWebExtension.MatchPattern(string: text) else { continue }
                if record.fileAccess == false, pattern.scheme == "file" { continue }
                if optionalHosts.contains(where: { $0.matches(pattern) }) {
                    context.setPermissionStatus(.grantedExplicitly, for: pattern)
                }
            }
        case .none:
            for pattern in webExtension.allRequestedMatchPatterns {
                context.setPermissionStatus(.deniedExplicitly, for: pattern)
            }
            for pattern in declaredOptionalMatchPatterns(of: webExtension) {
                context.setPermissionStatus(.deniedExplicitly, for: pattern)
            }
        case .specific, .onClick:
            // Left asked-for but not granted: WebKit lets a denial win over any narrower grant,
            // so denying `<all_urls>` would also undo the sites picked below and those a click
            // gives (ExtensionClickAccess). WebKit's own requests to ask the user are declined.
            if record.access == .specific {
                for text in record.allowedSites ?? [] {
                    if let pattern = try? WKWebExtension.MatchPattern(string: text) {
                        context.setPermissionStatus(.grantedExplicitly, for: pattern)
                    }
                }
            }
        }
        if record.fileAccess == false, let files = try? WKWebExtension.MatchPattern(string: "file:///*") {
            context.setPermissionStatus(.deniedExplicitly, for: files)
        }
        for name in denied {
            context.setPermissionStatus(.deniedExplicitly, for: WKWebExtension.Permission(rawValue: name))
        }
        context.hasAccessToPrivateData = record.allowIncognito == true
    }

    /// What an extension's manifest asks for, in its own order.
    struct DeclaredAccess {
        var permissions: [String] = []
        var optionalPermissions: [String] = []
        var hosts: [String] = []
    }

    static func declaredAccess(in folder: URL) -> DeclaredAccess {
        guard let manifest = try? readManifest(in: folder) else { return DeclaredAccess() }
        func strings(_ key: String) -> [String] { (manifest[key] as? [Any] ?? []).compactMap { $0 as? String } }
        func isHost(_ text: String) -> Bool { text == "<all_urls>" || text.contains("://") }
        var access = DeclaredAccess(), seen = Set<String>()
        access.permissions = strings("permissions").filter { !isHost($0) }
        access.optionalPermissions = strings("optional_permissions").filter { !isHost($0) }
        access.hosts = (strings("permissions").filter(isHost) + strings("host_permissions")).filter { seen.insert($0).inserted }
        return access
    }

    /// What the user typed as a site to let an extension on, as a pattern. A bare host becomes "any page on it".
    static func sitePattern(from text: String) -> String? {
        let text = text.trimmed
        guard !text.isEmpty else { return nil }
        let full = text.contains("://") || text == "<all_urls>" ? text : "*://\(text)/*"
        return (try? WKWebExtension.MatchPattern(string: full)) == nil ? nil : full
    }

    /// Extracts the sorted named permissions and host patterns a manifest requests.
    static func manifestGrants(from manifest: [String: Any]) -> (permissions: [String], hosts: [String]) {
        func isHost(_ text: String) -> Bool { text == "<all_urls>" || text.contains("://") }
        let rawPerms = manifest["permissions"] as? [String] ?? []
        let perms = Array(Set(rawPerms.filter { !isHost($0) })).sorted()
        var hostSet = Set(rawPerms.filter(isHost))
        for h in manifest["host_permissions"] as? [String] ?? [] { hostSet.insert(h) }
        for cs in manifest["content_scripts"] as? [[String: Any]] ?? [] {
            for m in cs["matches"] as? [String] ?? [] { hostSet.insert(m) }
        }
        return (perms, Array(hostSet).sorted())
    }

    /// Returns any named permissions or host patterns in `newManifest` that were not approved in
    /// the previously installed record (or its manifest on disk for older records).
    static func addedGrants(
        previous: ExtensionRecord?,
        previousManifest: [String: Any]?,
        newManifest: [String: Any]
    ) -> (permissions: [String], hosts: [String]) {
        guard let previous else { return ([], []) }
        let oldPerms: Set<String>
        let oldHosts: Set<String>
        if let savedPerms = previous.grantedPermissions, let savedHosts = previous.grantedHosts {
            oldPerms = Set(savedPerms)
            oldHosts = Set(savedHosts)
        } else if let previousManifest {
            let old = manifestGrants(from: previousManifest)
            oldPerms = Set(old.permissions)
            oldHosts = Set(old.hosts)
        } else {
            return ([], [])
        }
        let next = manifestGrants(from: newManifest)
        let addedPerms = next.permissions.filter { !oldPerms.contains($0) }
        let addedHosts = next.hosts.filter { !oldHosts.contains($0) }
        return (addedPerms, addedHosts)
    }

    /// Derives an ID for a local archive from its manifest `key` (when present) or its full
    /// standardized path rather than just the filename, preventing unrelated `extension.zip` files
    /// from silently overwriting each other and inheriting grants.
    static func localArchiveID(manifest: [String: Any], file: URL) -> String {
        if let key = manifest["key"] as? String {
            let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return Self.generatedID(from: "key:" + trimmed) }
        }
        return Self.generatedID(from: "file:" + file.standardizedFileURL.path)
    }

    /// Verifies an optional `"sha256:<hex>"` or `"sha512:<hex>"` digest (as in Firefox `management.install`).
    static func verifyHash(_ hash: String, of data: Data) -> Bool {
        let parts = hash.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return false }
        let algo = parts[0].lowercased()
        let expected = parts[1].lowercased()
        let actual: String
        switch algo {
        case "sha256":
            actual = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        case "sha512":
            actual = SHA512.hash(data: data).map { String(format: "%02x", $0) }.joined()
        default:
            return false
        }
        return actual == expected
    }

    static func preservingState(of existing: ExtensionRecord?, into new: ExtensionRecord) -> ExtensionRecord {
        guard let existing else { return new }
        var record = new
        record.enabled = existing.enabled
        record.linkedTo = existing.linkedTo
        record.pinned = existing.pinned
        record.sidePanel = existing.sidePanel
        // Chosen again on the card, if it was installed by hand.
        record.panelKeepsWorking = new.panelKeepsWorking ?? existing.panelKeepsWorking
        record.uploadsWithoutAsking = existing.uploadsWithoutAsking
        record.allowIncognito = existing.allowIncognito
        record.deniedPermissions = existing.deniedPermissions
        record.siteAccess = existing.siteAccess
        record.allowedSites = existing.allowedSites
        record.fileAccess = existing.fileAccess
        record.optionalPermissions = existing.optionalPermissions
        record.optionalHosts = existing.optionalHosts
        return record
    }

    static let permissionDescriptions: [(permissions: [String], symbol: String, text: String)] = [
        (["history", "tabs", "webNavigation", "declarativeNetRequestFeedback"], "clock.arrow.circlepath", "Read your browsing history"),
        (["declarativeNetRequest"], "hand.raised", "Block content on any page"),
        (["bookmarks"], "bookmark", "Read and change your bookmarks"),
        (["readingList"], "eyeglasses", "Read and change your reading list"),
        (["userScripts"], "applescript", "Run user scripts on websites"),
        (["downloads"], "arrow.down.circle", "Manage your downloads"),
        (["clipboardRead"], "doc.on.clipboard", "Read data you copy and paste"),
        (["clipboardWrite"], "doc.on.clipboard", "Change data you copy and paste"),
        (["notifications"], "bell", "Show notifications"),
        (["nativeMessaging"], "app.connected.to.app.below.fill", "Talk to apps installed on this Mac"),
        (["management"], "puzzlepiece.extension", "Manage your other extensions"),
        (["privacy", "contentSettings", "proxy"], "gearshape", "Change your privacy and site settings"),
        (["geolocation"], "location", "Know your location"),
        (["topSites"], "square.grid.2x2", "See the sites you visit most"),
        (["tabCapture", "desktopCapture"], "rectangle.dashed.badge.record", "Capture what’s on your screen"),
        (["debugger"], "wrench.and.screwdriver", "Inspect and control pages using the debugger"),
        (["cookies"], "lock.shield", "Read and change cookies on sites it can access"),
    ]

    /// Plain-language lines for what an extension asks to do, in the spirit of Chrome's install prompt.
    static func permissionSummary(_ manifest: [String: Any]) -> [Prompt.Item] {
        var wanted: [String] = []
        for key in ["permissions", "host_permissions"] {
            wanted += (manifest[key] as? [Any] ?? []).compactMap { $0 as? String }
        }
        #if os(iOS)
        // There are no apps there for it to talk to.
        wanted.removeAll { $0 == "nativeMessaging" }
        #endif
        let scripts = (manifest["content_scripts"] as? [[String: Any]] ?? []).flatMap { $0["matches"] as? [String] ?? [] }
        let patterns = (wanted + scripts).filter { $0 == "<all_urls>" || $0.contains("://") }

        var items: [Prompt.Item] = []
        let allSites = patterns.contains {
            $0 == "<all_urls>" || $0.hasPrefix("*://*/") || $0.hasPrefix("http://*/") || $0.hasPrefix("https://*/")
        }
        if allSites {
            items.append(.init(symbol: "globe", text: "Read and change your data on all websites"))
        } else {
            var hosts: [String] = []
            for pattern in patterns {
                guard let range = pattern.range(of: "://") else { continue }
                var host = String(pattern[range.upperBound...].prefix { $0 != "/" })
                if host.hasPrefix("*.") { host.removeFirst(2) }
                if !host.isEmpty, host != "*", !hosts.contains(host) { hosts.append(host) }
            }
            if hosts.count == 1 {
                items.append(.init(symbol: "globe", text: "Read and change your data on \(hosts[0])"))
            } else if hosts.count > 1, hosts.count <= 3 {
                items.append(.init(symbol: "globe", text: "Read and change your data on \(hosts.joined(separator: ", "))"))
            } else if hosts.count > 3 {
                items.append(.init(symbol: "globe", text: "Read and change your data on \(hosts.count) websites"))
            }
        }

        for entry in permissionDescriptions where entry.permissions.contains(where: wanted.contains) {
            // "Read your browsing history" covers several permissions; list each line once.
            if !items.contains(where: { $0.text == entry.text }) {
                items.append(.init(symbol: entry.symbol, text: entry.text))
            }
        }
        return items
    }

    static func download(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.setValue(BrowserVersions.chromeUserAgent, forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode), data.count > 64 else {
            throw InstallError.badResponse
        }
        return data
    }

    /// A .crx is a zip with a signed header in front; .xpi and .zip are plain zips.
    static func zipPayload(of data: Data) -> Data? {
        func le32(_ offset: Int) -> Int {
            Int(data[data.startIndex + offset]) | Int(data[data.startIndex + offset + 1]) << 8
                | Int(data[data.startIndex + offset + 2]) << 16 | Int(data[data.startIndex + offset + 3]) << 24
        }
        guard data.count > 16 else { return nil }
        if data.prefix(2) == Data("PK".utf8) { return data }
        guard data.prefix(4) == Data("Cr24".utf8) else { return nil }
        let offset: Int
        switch le32(4) {
        case 2: offset = 16 + le32(8) + le32(12)
        case 3: offset = 12 + le32(8)
        default: return nil
        }
        guard offset < data.count else { return nil }
        return data.subdata(in: (data.startIndex + offset)..<data.endIndex)
    }

    static func readManifest(in folder: URL) throws -> [String: Any] {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("manifest.json")) else { throw InstallError.noManifest }
        // Manifests in the wild contain comments and BOMs, which JSONSerialization rejects.
        let options: JSONSerialization.ReadingOptions = [.json5Allowed]
        guard let object = try? JSONSerialization.jsonObject(with: data, options: options) as? [String: Any] else {
            throw InstallError.noManifest
        }
        var manifest = object
        // Resolve "__MSG_name__" so the install prompt shows a real name.
        if let name = manifest["name"] as? String, name.hasPrefix("__MSG_"), name.hasSuffix("__") {
            let key = String(name.dropFirst(6).dropLast(2))
            let locale = manifest["default_locale"] as? String ?? "en"
            let file = folder.appendingPathComponent("_locales/\(locale)/messages.json")
            if let d = try? Data(contentsOf: file),
               let messages = try? JSONSerialization.jsonObject(with: d, options: options) as? [String: Any] {
                let match = messages.first { $0.key.lowercased() == key.lowercased() }?.value as? [String: Any]
                if let text = match?["message"] as? String { manifest["name"] = text }
            }
        }
        return manifest
    }

    static func rawName(_ manifest: [String: Any]) -> String {
        (manifest["name"] as? String) ?? "Extension"
    }

    /// A Chrome-style ID (32 letters a–p) derived from a seed, for extensions that have no store ID.
    static func generatedID(from seed: String) -> String {
        let digest = SHA256.hash(data: Data(seed.utf8))
        let letters = Array("abcdefghijklmnop")
        return digest.prefix(16).map { "\(letters[Int($0 >> 4)])\(letters[Int($0 & 0x0F)])" }.joined()
    }

    // MARK: Asking the stores

    /// The version the extension's store currently offers, or nil if it couldn't be found out.
    static func latestVersion(of record: ExtensionRecord) async -> String? {
        guard let storeID = record.storeID else { return nil }
        switch record.source {
        case .chrome: return await chromeLatestVersion(id: storeID, installed: record.version)
        case .edge: return await edgeLatestVersion(id: storeID, installed: record.version)
        case .firefox: return await firefoxLatestVersion(slug: storeID)
        case .unpacked: return nil
        }
    }

    /// Chrome's update service answers an `updatecheck` with XML naming the newest version
    /// (`status="ok" version="…"`) or `status="noupdate"`.
    static func chromeLatestVersion(id: String, installed: String) async -> String? {
        let v = installed.isEmpty ? "0.0.0.0" : installed
        let x = "id%3D\(id)%26v%3D\(v.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? v)%26installsource%3Dondemand%26uc"
        guard let url = URL(string: "https://clients2.google.com/service/update2/crx?response=updatecheck&os=mac&arch=\(chromeArch)&os_arch=\(chromeArch)&prod=chromecrx&prodchannel=stable&prodversion=\(chromeProdVersion)&acceptformat=crx3&x=\(x)"),
              let xml = await fetchText(url) else { return nil }
        guard let check = xml.range(of: "<updatecheck[^>]*>", options: .regularExpression).map({ String(xml[$0]) }) else { return nil }
        return updateCheckVersion(in: check, installed: installed)
    }

    /// Edge Add-ons speaks the same update protocol as Chrome's (it says nothing without `v`).
    static func edgeLatestVersion(id: String, installed: String) async -> String? {
        let v = installed.isEmpty ? "0.0.0.0" : installed
        let x = "id%3D\(id)%26v%3D\(v.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? v)%26installsource%3Dondemand%26uc"
        guard let url = URL(string: "https://edge.microsoft.com/extensionwebstorebase/v1/crx?response=updatecheck&prod=chromiumcrx&prodchannel=&x=\(x)"),
              let xml = await fetchText(url) else { return nil }
        guard let check = xml.range(of: "<updatecheck[^>]*>", options: .regularExpression).map({ String(xml[$0]) }) else { return nil }
        return updateCheckVersion(in: check, installed: installed)
    }

    /// The version an `<updatecheck …>` tag offers (the installed one for `noupdate`).
    static func updateCheckVersion(in tag: String, installed: String) -> String? {
        if tag.contains("status=\"noupdate\"") { return installed }
        return attribute("version", in: tag)
    }

    /// addons.mozilla.org's API reports the listed add-on's current version.
    static func firefoxLatestVersion(slug: String) async -> String? {
        let encoded = slug.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? slug
        guard let url = URL(string: "https://addons.mozilla.org/api/v5/addons/addon/\(encoded)/"),
              let text = await fetchText(url),
              let json = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let current = json["current_version"] as? [String: Any] else { return nil }
        return current["version"] as? String
    }

    static func fetchText(_ url: URL) async -> String? {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue(BrowserVersions.chromeUserAgent, forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func attribute(_ name: String, in tag: String) -> String? {
        // A whole attribute name: `version=`, not the end of `prodversion=`.
        guard let range = tag.range(of: "\\s\(name)=\"[^\"]*\"", options: .regularExpression) else { return nil }
        return String(tag[range].dropFirst(name.count + 3).dropLast())
    }

    // MARK: Versions

    /// Compares dotted versions part by part as numbers ("1.10" is newer than "1.9"). Firefox
    /// suffixes such as "2.0b1" compare by their leading number; a missing part counts as 0.
    static func isVersion(_ a: String, newerThan b: String) -> Bool {
        func parts(_ s: String) -> [Int] {
            s.split(separator: ".").map { part in Int(part.prefix(while: \.isNumber)) ?? 0 }
        }
        let x = parts(a), y = parts(b)
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0
            if l != r { return l > r }
        }
        return false
    }
}
