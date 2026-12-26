import WebKit

/// "When clicked" site access (`SiteAccess.onClick`, Chrome's "On click"): the extension isn't
/// granted the sites it asks for (`ExtensionManager.grantPermissions`), and clicking its button
/// or pressing its shortcut on a tab grants it that tab's site, until the tab goes to another
/// site or closes. As in Chrome, the sites left out of "Specific sites" work the same way.
///
/// The grant is a match pattern for the site (`scheme://host/*`) rather than WebKit's per-tab
/// `activeTab` grant: a pattern is what WebKit's own content scripts and every host check in
/// Tuff (`hasAccess(to:in:)`, the Mac's `ExtensionContentScripts` and webRequest emulation) already go
/// by. While it lasts, other tabs on the same site can be reached too.
final class ExtensionClickAccess {
    static let shared = ExtensionClickAccess()

    private struct Grant {
        let extensionID: String
        let tabID: UUID
        let pattern: String
        let context: WKWebExtensionContext
        /// The "Specific sites" list when granted (a change of access reloads the extension,
        /// which ends its grants).
        let chosenSites: [String]
    }

    private var grants: [Grant] = []
    /// True while revoking temporary click grants so `ExtensionManager` doesn't mistake those
    /// removals for an extension calling `chrome.permissions.remove()`.
    private(set) var isEndingGrants = false

    /// The pattern a click grants for a page, if it is one an extension can be given.
    static func sitePattern(for url: URL?) -> String? {
        guard let url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host(percentEncoded: false)?.lowercased(), !host.isEmpty else { return nil }
        let bracketed = host.contains(":") ? "[\(host)]" : host
        return "\(scheme)://\(bracketed)/*"
    }

    /// Whether the extension asks for a page in its manifest (only those can be granted).
    static func asksFor(_ url: URL, in webExtension: WKWebExtension) -> Bool {
        webExtension.allRequestedMatchPatterns.contains { $0.matches(url) }
    }

    static func grantsOnClick(_ access: SiteAccess) -> Bool { access == .onClick || access == .specific }

    /// The user clicked the extension's button or pressed its shortcut on a tab showing `url`.
    func invoked(_ context: WKWebExtensionContext, record: ExtensionRecord, tabID: UUID, url: URL?, isPrivate: Bool) {
        guard Self.grantsOnClick(record.access), !isPrivate || record.allowIncognito == true else { return }
        guard let url, let text = Self.sitePattern(for: url), Self.asksFor(url, in: context.webExtension),
              let pattern = try? WKWebExtension.MatchPattern(string: text) else { return }
        let id = context.uniqueIdentifier
        if !grants.contains(where: { $0.extensionID == id && $0.tabID == tabID && $0.pattern == text }) {
            let chosen = record.access == .specific ? record.allowedSites ?? [] : []
            grants.append(Grant(extensionID: id, tabID: tabID, pattern: text, context: context, chosenSites: chosen))
        }
        if !context.hasAccess(to: url) {
            ExtensionManager.shared.trace("click access \(id) gets \(text)")
            context.setPermissionStatus(.grantedExplicitly, for: pattern)
        }
    }

    /// The sites clicks have given an extension, for now.
    func patterns(for extensionID: String) -> [String] {
        Array(Set(grants.filter { $0.extensionID == extensionID }.map(\.pattern))).sorted()
    }

    /// A tab's address changed: grants it held for another site end.
    func tabNavigated(_ tabID: UUID, to url: URL?) {
        guard grants.contains(where: { $0.tabID == tabID }) else { return }
        let current = Self.sitePattern(for: url)
        end { $0.tabID == tabID && $0.pattern != current }
    }

    func tabClosed(_ tabID: UUID) {
        end { $0.tabID == tabID }
    }

    /// The extension's context is gone (turned off, reloaded, its access changed): so are its grants.
    func extensionUnloaded(_ id: String) {
        grants.removeAll { $0.extensionID == id }
    }

    private func end(where ending: (Grant) -> Bool) {
        let ended = grants.filter(ending)
        guard !ended.isEmpty else { return }
        isEndingGrants = true
        defer { isEndingGrants = false }
        grants.removeAll(where: ending)
        for (id, gone) in Dictionary(grouping: ended, by: \.extensionID) {
            guard let context = gone.first?.context else { continue }
            let kept = Set(grants.filter { $0.extensionID == id }.map(\.pattern))
            let lost = Set(gone.map(\.pattern)).subtracting(kept)
            guard !lost.isEmpty else { continue }
            for text in lost {
                guard let pattern = try? WKWebExtension.MatchPattern(string: text) else { continue }
                ExtensionManager.shared.trace("click access \(id) loses \(text)")
                context.setPermissionStatus(.unknown, for: pattern)
            }
            // Clearing a pattern can clear an equal one picked in "Specific sites"; grant those
            // again, and the grants still held.
            for text in (gone.first?.chosenSites ?? []) + Array(kept) {
                if let pattern = try? WKWebExtension.MatchPattern(string: text) {
                    context.setPermissionStatus(.grantedExplicitly, for: pattern)
                }
            }
        }
    }
}
