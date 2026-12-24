import Foundation

/// The kinds of data Tuff keeps, as Backup & Restore offers them and as `DataFile` reports trouble
/// with them. What a backup does with each one is the desktop app's (`Backup/Backup.swift`).
enum BackupItem: String, CaseIterable, Identifiable, Codable {
    case settings, spaces, tabs, bookmarks, history, passwords, cookies, extensions, sites, downloads
    var id: String { rawValue }

    var title: String {
        switch self {
        case .settings: "Settings & appearance"
        case .spaces: "Spaces, profiles & pinned tabs"
        case .tabs: "Open tabs"
        case .bookmarks: "Bookmarks"
        case .history: "History"
        case .passwords: "Passwords"
        case .cookies: "Cookies & logins"
        case .extensions: "Extensions"
        case .sites: "Site permissions & settings"
        case .downloads: "Downloads list"
        }
    }

    var symbol: String {
        switch self {
        case .settings: "gearshape"
        case .spaces: "square.stack.3d.up"
        case .tabs: "square.on.square"
        case .bookmarks: "bookmark"
        case .history: "clock.arrow.circlepath"
        case .passwords: "key"
        case .cookies: "lock.open"
        case .extensions: "puzzlepiece.extension"
        case .sites: "hand.raised"
        case .downloads: "arrow.down.circle"
        }
    }
}
