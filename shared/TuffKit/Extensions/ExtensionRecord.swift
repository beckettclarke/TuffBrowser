import Foundation

struct ExtensionRecord: Codable, Identifiable, Equatable {
    enum Source: String, Codable { case chrome, edge, firefox, unpacked }

    /// The store's ID for Chrome and Edge extensions; a stable generated ID otherwise.
    var id: String
    var source: Source
    /// Chrome / Edge ID or Firefox add-on slug — what we ask the store for when updating.
    var storeID: String?
    var name: String
    /// The manifest's `version`, which the stores compare when updating.
    var version: String
    /// The manifest's `version_name`, when it differs: what Chrome shows the user. Edge Add-ons
    /// repackages extensions as `2026.1127.77.4` with `version_name` `1.77.4`.
    var versionName: String?
    var enabled: Bool
    /// Only for unpacked extensions: the folder they are loaded from, in place.
    var path: String?
    var lastError: String?
    /// What the extension set through `chrome.sidePanel` that Chrome keeps across restarts.
    var sidePanel: SidePanelPrefs?
    /// On a Mac, whether its side panel goes on working out of sight once closed (nil: it does).
    var panelKeepsWorking: Bool?
    /// On a Mac, what it may do without asking (nil: it asks). See `ExtensionTrust`.
    var trust: ExtensionTrust?
    /// Profiles and spaces (by ID) the extension is limited to. Nil or empty: every space.
    var linkedTo: [UUID]?
    /// Whether its button sits in the sidebar (true) or only in the page menu (false, the
    /// default).
    var pinned: Bool?
    /// True for static Firefox themes installed through `management.install`.
    var isTheme: Bool?
    /// Gecko add-on ID from the manifest, kept as metadata (never used as a folder name).
    var geckoID: String?
    /// Permissions and host patterns approved when this version was installed, so updates that
    /// ask for more prompt the user instead of silently gaining them.
    var grantedPermissions: [String]?
    var grantedHosts: [String]?

    /// The user's choices from the extension's details page (all nil: what the extension asks for).
    var allowIncognito: Bool?
    /// Manifest permissions the user switched off.
    var deniedPermissions: [String]?
    /// Where it may run (nil: all the sites it asks for). See `SiteAccess`.
    var siteAccess: SiteAccess?
    /// Match patterns the extension may use when `siteAccess` is `.specific`.
    var allowedSites: [String]?
    /// Access to `file://` pages (on unless switched off).
    var fileAccess: Bool?
    /// Optional permissions the user granted at runtime (`chrome.permissions.request`).
    var optionalPermissions: [String]?
    /// Optional host match patterns the user granted at runtime.
    var optionalHosts: [String]?

    var isPinned: Bool { pinned ?? false }
    var shownVersion: String { versionName ?? version }
    var access: SiteAccess { siteAccess ?? .all }
    var isStaticTheme: Bool { isTheme == true }
}

/// "Access" in an extension's settings: what happens when it wants more than it was given, such as another
/// permission or a file on this Mac.
enum ExtensionTrust: String, Codable, CaseIterable {
    case limited, ask, full
    var title: String {
        switch self {
        case .limited: "Limited"
        case .ask: "Ask first"
        case .full: "Full access"
        }
    }
    var detail: String {
        switch self {
        case .limited: "Anything more it asks for is refused, and it can’t take files from your Mac."
        case .ask: "It asks before it takes a file from your Mac or gets a new permission."
        case .full: "It never asks. It can use every site, every permission it wants and any file on your Mac."
        }
    }
}

/// Chrome's "Site access" for an extension, plus "No sites". `onClick` ("When clicked") gives
/// it a tab's site only when the user clicks its button or presses its shortcut there
/// (`ExtensionClickAccess`).
enum SiteAccess: String, Codable, CaseIterable {
    case all, specific, onClick, none
    var title: String {
        switch self {
        case .all: "All sites"
        case .specific: "Specific sites"
        case .onClick: "When clicked"
        case .none: "No sites"
        }
    }

    /// The pattern Tuff adds for a whole site ("On this site").
    static func sitePattern(for host: String) -> String { "*://\(host)/*" }
}

struct SidePanelPrefs: Codable, Equatable {
    var path: String?
    var enabled: Bool?
    var openOnActionClick: Bool?
}
