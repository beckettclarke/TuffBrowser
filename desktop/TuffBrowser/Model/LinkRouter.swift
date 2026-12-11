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

/// Manages link-routing rules persisted in `link-routes.json`.
@Observable
final class LinkRouter {
    static let shared = LinkRouter()

    private(set) var rules: [LinkRouteRule] = []
    @ObservationIgnored private let file: URL

    init(file: URL = Paths.appSupport.appendingPathComponent("link-routes.json")) {
        self.file = file
        if let data = try? Data(contentsOf: file),
           let decoded = try? JSONDecoder().decode([LinkRouteRule].self, from: data) {
            rules = decoded
        }
    }

    func add(_ rule: LinkRouteRule) {
        guard !rule.sourceApp.trimmed.isEmpty || !rule.hostPattern.trimmed.isEmpty else { return }
        rules.append(rule)
        save()
    }

    func update(_ rule: LinkRouteRule) {
        guard let idx = rules.firstIndex(where: { $0.id == rule.id }) else { return }
        rules[idx] = rule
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

    private func save() {
        guard let data = try? JSONEncoder().encode(rules) else { return }
        try? data.write(to: file, options: .atomic)
    }

    /// Returns the destination space ID of the first enabled rule matching `url` and the sending app.
    func matchingSpaceID(for url: URL, sourceAppBundleID: String?, sourceAppName: String?) -> UUID? {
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
            return rule.spaceID
        }
        return nil
    }

    static func matchesApp(pattern: String, bundleID: String?, name: String?) -> Bool {
        let needle = pattern.lowercased()
        if let b = bundleID?.lowercased(), b == needle || b.contains(needle) { return true }
        if let n = name?.lowercased(), n == needle || n.contains(needle) { return true }
        return false
    }

    static func matchesURL(pattern rawPattern: String, url: URL) -> Bool {
        var pattern = rawPattern.lowercased()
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
            return globMatch(pattern: pathPat, text: path)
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
}
