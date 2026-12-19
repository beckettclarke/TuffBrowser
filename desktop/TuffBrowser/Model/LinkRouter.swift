import AppKit
import Observation

/// A link-routing rule (Arc's Air Traffic Control): sends external links matching a sending app
/// and/or host pattern into a specific space.
struct LinkRouteRule: Codable, Identifiable, Equatable {
    var id = UUID()
    /// Optional app name or bundle ID (e.g. "Slack", "com.tinyspeck.slackmacgap"). Empty matches any app.
    var sourceApp: String = ""
    /// Optional host or host/path glob (e.g. "*.figma.com", "github.com/org/*"). Empty matches any URL.
    var hostPattern: String = ""
    /// Destination space ID.
    var spaceID: UUID
    var enabled: Bool = true

    var summary: String {
        var parts: [String] = []
        if !sourceApp.trimmed.isEmpty { parts.append("from \(sourceApp.trimmed)") }
        if !hostPattern.trimmed.isEmpty { parts.append(hostPattern.trimmed) }
        return parts.isEmpty ? "Any link" : parts.joined(separator: " · ")
    }
}

/// An app installed or running on this Mac that can be picked as a link-routing source.
struct RoutableApp: Identifiable, Hashable {
    let name: String
    let bundleID: String
    let path: String
    let isRunning: Bool

    var id: String { bundleID.isEmpty ? path : bundleID }

    /// A 16×16 copy of the app's icon for macOS menus (mutating `NSWorkspace`'s shared image would resize it globally).
    var menuIcon: NSImage {
        Self.sizedIcon(forFile: path, side: 16)
    }

    static func sizedIcon(forFile path: String, side: CGFloat) -> NSImage {
        let copy = (NSWorkspace.shared.icon(forFile: path).copy() as? NSImage) ?? NSImage()
        copy.size = NSSize(width: side, height: side)
        return copy
    }
}

/// Manages link-routing rules persisted in `link-routes.json`.
@Observable
final class LinkRouter {
    static let shared = LinkRouter()

    private(set) var rules: [LinkRouteRule] = []
    @ObservationIgnored private let file: URL

    init(file: URL = Paths.appSupport.appendingPathComponent("link-routes.json")) {
        self.file = file
        if let decoded = DataFile.loadList(LinkRouteRule.self, from: file).value {
            rules = decoded
        }
    }

    func add(_ rule: LinkRouteRule) {
        var cleaned = rule
        cleaned.sourceApp = rule.sourceApp.trimmed
        cleaned.hostPattern = rule.hostPattern.trimmed
        guard !cleaned.sourceApp.isEmpty || !cleaned.hostPattern.isEmpty else { return }
        rules.append(cleaned)
        save()
    }

    func update(_ rule: LinkRouteRule) {
        var cleaned = rule
        cleaned.sourceApp = rule.sourceApp.trimmed
        cleaned.hostPattern = rule.hostPattern.trimmed
        guard !cleaned.sourceApp.isEmpty || !cleaned.hostPattern.isEmpty else { return }
        guard let idx = rules.firstIndex(where: { $0.id == rule.id }) else { return }
        rules[idx] = cleaned
        save()
    }

    func remove(id: UUID) {
        rules.removeAll { $0.id == id }
        save()
    }

    func toggle(id: UUID) {
        guard let idx = rules.firstIndex(where: { $0.id == id }) else { return }
        rules[idx].enabled.toggle()
        save()
    }

    func move(from source: Int, to destination: Int) {
        guard rules.indices.contains(source), rules.indices.contains(destination), source != destination else { return }
        let rule = rules.remove(at: source)
        rules.insert(rule, at: destination)
        save()
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(rules) else { return }
        DataFile.write(data, to: file, item: .spaces, retry: { [weak self] in self?.save() })
    }

    /// Returns the first enabled rule matching `url` and the sending app.
    func matchingRule(for url: URL, sourceAppBundleID: String?, sourceAppName: String?) -> LinkRouteRule? {
        for rule in rules where rule.enabled {
            let app = rule.sourceApp.trimmed
            let host = rule.hostPattern.trimmed
            guard !app.isEmpty || !host.isEmpty else { continue }
            if !app.isEmpty && !Self.matchesApp(pattern: app, bundleID: sourceAppBundleID, name: sourceAppName) {
                continue
            }
            if !host.isEmpty && !Self.matchesURL(pattern: host, url: url) {
                continue
            }
            return rule
        }
        return nil
    }

    /// Returns the destination space ID of the first enabled rule matching `url` and the sending app.
    func matchingSpaceID(for url: URL, sourceAppBundleID: String?, sourceAppName: String?) -> UUID? {
        matchingRule(for: url, sourceAppBundleID: sourceAppBundleID, sourceAppName: sourceAppName)?.spaceID
    }

    /// Resolves which open normal browser window and space an external link should open in.
    /// Searches all normal windows so rules targeting spaces in secondary windows route there;
    /// otherwise falls back to `fallback`.
    @MainActor
    func routeDestination(
        for url: URL,
        sourceAppBundleID: String?,
        sourceAppName: String?,
        windows: [BrowserState],
        fallback: BrowserState
    ) -> (browser: BrowserState, space: Space?) {
        if let spaceID = matchingSpaceID(for: url, sourceAppBundleID: sourceAppBundleID, sourceAppName: sourceAppName) {
            for window in windows where !window.isPrivate {
                if let space = window.spaces.first(where: { $0.id == spaceID }) {
                    return (window, space)
                }
            }
        }
        return (fallback, nil)
    }

    static func matchesApp(pattern: String, bundleID: String?, name: String?) -> Bool {
        let needle = pattern.lowercased()
        if let b = bundleID?.lowercased(), b == needle || b.contains(needle) { return true }
        if let n = name?.lowercased(), n == needle || n.contains(needle) { return true }
        return false
    }

    static func matchesURL(pattern rawPattern: String, url: URL) -> Bool {
        var pattern = rawPattern.trimmed.lowercased()
        if let range = pattern.range(of: "://") {
            pattern = String(pattern[range.upperBound...])
        }
        guard let host = url.host(percentEncoded: false)?.lowercased(), !host.isEmpty else { return false }
        let parts = pattern.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        let hostPat = String(parts[0])
        let pathPat = parts.count > 1 ? "/" + String(parts[1]) : nil

        let hostMatched: Bool
        if hostPat.hasPrefix("*.") {
            let suffix = String(hostPat.dropFirst(2))
            hostMatched = host == suffix || host.hasSuffix("." + suffix)
        } else if hostPat.contains("*") {
            hostMatched = globMatch(pattern: hostPat, text: host)
        } else {
            hostMatched = host == hostPat || host.hasSuffix("." + hostPat)
        }
        guard hostMatched else { return false }
        if let pathPat, !pathPat.isEmpty, pathPat != "/*" && pathPat != "/" {
            let path = url.path.lowercased()
            if pathPat.contains("*") || pathPat.contains("?") {
                return globMatch(pattern: pathPat, text: path)
            }
            let normalized = pathPat.hasSuffix("/") ? String(pathPat.dropLast()) : pathPat
            return path == normalized || path.hasPrefix(normalized + "/")
        }
        return true
    }

    private static func globMatch(pattern: String, text: String) -> Bool {
        let escaped = NSRegularExpression.escapedPattern(for: pattern)
            .replacingOccurrences(of: "\\*", with: ".*")
            .replacingOccurrences(of: "\\?", with: ".")
        return text.range(of: "^\(escaped)$", options: .regularExpression) != nil
    }

    /// Reads the sending app from the current Apple Event (`application(_:open:)`).
    static func currentEventSender() -> (bundleID: String?, name: String?) {
        guard let event = NSAppleEventManager.shared().currentAppleEvent else { return (nil, nil) }
        // `keySenderPIDAttr` = 'spid' = 0x73706964.
        let spid = AEKeyword(0x73706964)
        if let desc = event.attributeDescriptor(forKeyword: spid) {
            let pid = pid_t(desc.int32Value)
            if pid > 0, let app = NSRunningApplication(processIdentifier: pid) {
                return (app.bundleIdentifier, app.localizedName)
            }
        }
        return (nil, nil)
    }

    /// Lists running and installed GUI apps on this Mac (excluding Tuff itself) for the rule picker.
    static func discoverApps() -> [RoutableApp] {
        let ownBundleID = Bundle.main.bundleIdentifier?.lowercased()
        var byKey: [String: RoutableApp] = [:]

        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            guard let url = app.bundleURL else { continue }
            let bundleID = app.bundleIdentifier ?? ""
            if let ownBundleID, bundleID.lowercased() == ownBundleID { continue }
            let name = app.localizedName ?? url.deletingPathExtension().lastPathComponent
            let key = (bundleID.isEmpty ? name : bundleID).lowercased()
            byKey[key] = RoutableApp(name: name, bundleID: bundleID, path: url.path, isRunning: true)
        }

        let fm = FileManager.default
        let roots = [
            URL(fileURLWithPath: "/Applications"),
            URL(fileURLWithPath: "/System/Applications"),
            fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications"),
        ]
        for root in roots {
            guard let items = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { continue }
            for url in items where url.pathExtension.lowercased() == "app" {
                let bundle = Bundle(url: url)
                let bundleID = bundle?.bundleIdentifier ?? ""
                if let ownBundleID, bundleID.lowercased() == ownBundleID { continue }
                let name = (bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                    ?? (bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String)
                    ?? url.deletingPathExtension().lastPathComponent
                let key = (bundleID.isEmpty ? name : bundleID).lowercased()
                if byKey[key] == nil {
                    byKey[key] = RoutableApp(name: name, bundleID: bundleID, path: url.path, isRunning: false)
                }
            }
        }

        return byKey.values.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    /// Resolves an app's icon for a stored `sourceApp` name or bundle ID.
    static func appIcon(for sourceApp: String, in apps: [RoutableApp], side: CGFloat = 20) -> NSImage? {
        let needle = sourceApp.trimmed.lowercased()
        guard !needle.isEmpty else { return nil }
        if let match = apps.first(where: { $0.name.lowercased() == needle || $0.bundleID.lowercased() == needle }) {
            return RoutableApp.sizedIcon(forFile: match.path, side: side)
        }
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: sourceApp.trimmed) {
            return RoutableApp.sizedIcon(forFile: url.path, side: side)
        }
        return nil
    }
}
