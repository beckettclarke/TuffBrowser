import AppKit
import Compression
import SQLite3
import SwiftUI

// Brings history, bookmarks, passwords, cookies, addresses, cards and spaces over from other
// browsers on this Mac.
//
// Everything is read from copies: a running browser holds its databases locked, and Tuff never
// writes to another browser's files. Reading happens off the main thread (`BrowserImporter.read`);
// what was read is then added to Tuff on the main thread (`BrowserImporter.apply`).
//
// What is encrypted, and how it is read (`ImportCrypto.swift`, `BrowserImportSecrets.swift`):
// - Chromium browsers encrypt passwords, cookies and cards with a key in the login Keychain
//   ("Chrome Safe Storage"); macOS asks the user once per import before handing it over.
// - Firefox and its forks encrypt passwords with NSS (`key4.db`), unlocked with the Primary
//   Password when there is one (Tuff asks for it). Their cookies and addresses aren't encrypted;
//   their cards are locked to Firefox itself and stay behind.
// - Safari's passwords and cards are in iCloud Keychain, which no other app can read: Safari's own
//   export (File › Export Browsing Data…) brings them, through `readExport`. Its history,
//   bookmarks and cookies are read directly with Full Disk Access.

// MARK: - Sources

enum ImportKind: String, CaseIterable, Identifiable {
    case history, bookmarks, passwords, cookies, autofill, tabs, spaces
    var id: String { rawValue }

    var title: String {
        switch self {
        case .history: "History"
        case .bookmarks: "Bookmarks"
        case .passwords: "Passwords"
        case .cookies: "Cookies"
        case .autofill: "Addresses & cards"
        case .tabs: "Open tabs & groups"
        case .spaces: "Spaces & pinned tabs"
        }
    }

    var symbol: String {
        switch self {
        case .history: "clock.arrow.circlepath"
        case .bookmarks: "bookmark"
        case .passwords: "key"
        case .cookies: "lock.open"
        case .autofill: "creditcard"
        case .tabs: "square.on.square"
        case .spaces: "square.stack.3d.up"
        }
    }

    /// The title as one browser's import offers it (Firefox brings addresses but not cards).
    func title(for source: BrowserSource) -> String {
        self == .autofill && source.engine == .firefox ? "Addresses" : title
    }

    /// Kinds that are encrypted with a Chromium browser's Keychain key.
    var needsChromiumKey: Bool { self == .passwords || self == .cookies || self == .autofill }
}

/// How an import went, in words for the person who asked for it.
enum ImportOutcome: Equatable {
    case done(String)
    case failed(String, needsAccess: Bool)
}

/// A browser Tuff knows how to read.
struct BrowserSource: Identifiable, Hashable {
    enum Engine { case chromium, firefox, safari }

    let id: String
    let name: String
    let engine: Engine
    /// Chromium's "User Data" folder, the folder holding Firefox's profiles.ini, or ~/Library/Safari.
    let root: URL
    let bundleIDs: [String]
    let kinds: [ImportKind]
    /// Opera keeps its one profile in `root` itself.
    var singleProfile = false
    /// A Chromium browser's Keychain item(s) holding its encryption password.
    var keychainServices: [String] = []

    var appURL: URL? {
        bundleIDs.lazy.compactMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }.first
    }

    var icon: NSImage {
        if let appURL { return NSWorkspace.shared.icon(forFile: appURL.path) }
        return bundledIcon ?? NSImage(systemSymbolName: "globe", accessibilityDescription: name) ?? NSImage()
    }

    /// The browser this is a channel of ("chrome" for Chrome Canary), or its own id.
    var familyID: String {
        switch id {
        case "chrome-beta", "chrome-canary": "chrome"
        case "edge-beta", "edge-dev", "edge-canary": "edge"
        case "vivaldi-snapshot": "vivaldi"
        default: id
        }
    }

    /// The copy of its app icon Tuff ships (`Browser-<family>` in Assets.xcassets), so it shows
    /// when the browser isn't installed. Sidekick has none: it was discontinued.
    var bundledIcon: NSImage? { NSImage(named: "Browser-\(familyID)") }

    /// The name used for things made from the import ("Chrome Bookmarks").
    var shortName: String {
        switch id {
        case "chrome", "chrome-beta", "chrome-canary": "Chrome"
        case "edge": "Edge"
        case "edge-beta": "Edge Beta"
        case "edge-dev": "Edge Dev"
        case "edge-canary": "Edge Canary"
        default: name
        }
    }

    static func == (a: BrowserSource, b: BrowserSource) -> Bool { a.id == b.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

/// One of a browser's profiles (Chrome's "Default" / "Profile 1", a Firefox profile folder).
struct BrowserProfile: Identifiable, Hashable {
    var id: String { dir.path }
    let name: String
    let dir: URL
}

enum ImportProblem: Error {
    /// macOS kept Tuff out (Safari always needs Full Disk Access; other browsers' folders can
    /// need "access data from other apps").
    case noAccess
    case missing
    case unreadable(String)
    /// The user didn't let Tuff read a Chromium browser's Keychain key.
    case keychainDenied
    /// A Firefox profile's Primary Password is set and wasn't given.
    case locked

    init(_ error: Error) {
        let ns = error as NSError
        let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError
        let posix = ns.domain == NSPOSIXErrorDomain ? ns.code : (underlying?.domain == NSPOSIXErrorDomain ? underlying!.code : 0)
        if ns.domain == NSCocoaErrorDomain, ns.code == NSFileReadNoPermissionError || ns.code == NSFileWriteNoPermissionError {
            self = .noAccess
        } else if posix == Int(EPERM) || posix == Int(EACCES) {
            self = .noAccess
        } else if ns.domain == NSCocoaErrorDomain, ns.code == NSFileReadNoSuchFileError || ns.code == NSFileNoSuchFileError {
            self = .missing
        } else if posix == Int(ENOENT) {
            self = .missing
        } else if let problem = error as? ImportProblem {
            self = problem
        } else {
            self = .unreadable(error.localizedDescription)
        }
    }
}

// MARK: - What was read

struct ImportedTab {
    var title: String
    var url: URL
}

struct ImportedFolder {
    var name: String
    var items: [ImportedPinned]
}

enum ImportedPinned {
    case tab(ImportedTab)
    case folder(ImportedFolder)
}

struct ImportedSpace {
    var name: String
    var colorHex: String?
    var pinned: [ImportedPinned]
}

/// A bookmark or a folder of them (`url == nil`).
struct ImportedBookmark {
    var title: String
    var url: URL?
    var children: [ImportedBookmark] = []

    var count: Int { url != nil ? 1 : children.reduce(0) { $0 + $1.count } }
}

struct ImportedBookmarks {
    /// The bookmarks bar / toolbar / Favourites bar.
    var bar: [ImportedBookmark] = []
    /// The other top-level collections ("Other Bookmarks", "Bookmarks Menu", "Reading List"…).
    var roots: [ImportedBookmark] = []

    var count: Int { bar.reduce(0) { $0 + $1.count } + roots.reduce(0) { $0 + $1.count } }
}

struct ImportedLayout {
    var spaces: [ImportedSpace] = []
    var favorites: [ImportedTab] = []
}

struct ImportedCookie {
    var name: String
    var value: String
    var domain: String
    var path: String
    var expires: Date?
    var isSecure: Bool
    var isHTTPOnly: Bool
    var sameSite: HTTPCookieStringPolicy?

    var httpCookie: HTTPCookie? {
        guard !name.isEmpty, !domain.isEmpty else { return nil }
        var props: [HTTPCookiePropertyKey: Any] = [
            .name: name,
            .value: value,
            .domain: domain,
            .path: path.isEmpty ? "/" : path,
        ]
        if let expires { props[.expires] = expires } else { props[.discard] = "TRUE" }
        if isSecure { props[.secure] = "TRUE" }
        if isHTTPOnly { props[HTTPCookiePropertyKey("HttpOnly")] = "TRUE" }
        if let sameSite { props[.sameSitePolicy] = sameSite }
        return HTTPCookie(properties: props)
    }
}

/// Everything read from one browser profile. A kind that couldn't be read is nil and has its
/// reason in `problems`.
struct ImportBundle {
    var history: [HistoryEntry]?
    var bookmarks: ImportedBookmarks?
    var cookies: [ImportedCookie]?
    var logins: [ImportedLogin]?
    var autofill: ImportedAutofill?
    var openTabs: ImportedOpenTabs?
    var layout: ImportedLayout?
    var problems: [ImportKind: ImportProblem] = [:]

    var needsAccess: Bool { problems.values.contains { if case .noAccess = $0 { true } else { false } } }
}

/// What an import added, for the summary in Settings.
struct ImportSummary {
    var pages = 0
    var bookmarks = 0
    var passwords = 0
    var cookies = 0
    var addresses = 0
    var cards = 0
    var openTabs = 0
    var tabGroups = 0
    var spaces = 0
    var pinnedTabs = 0
    var favorites = 0

    var isEmpty: Bool {
        pages == 0 && bookmarks == 0 && passwords == 0 && cookies == 0 && addresses == 0 && cards == 0 && openTabs == 0
            && spaces == 0 && favorites == 0
    }

    var text: String {
        func n(_ count: Int, _ one: String, _ many: String) -> String {
            "\(count.formatted()) \(count == 1 ? one : many)"
        }
        var parts: [String] = []
        if pages > 0 { parts.append(n(pages, "page of history", "pages of history")) }
        if bookmarks > 0 { parts.append(n(bookmarks, "bookmark", "bookmarks")) }
        if passwords > 0 { parts.append(n(passwords, "password", "passwords")) }
        if addresses > 0 { parts.append(n(addresses, "address", "addresses")) }
        if cards > 0 { parts.append(n(cards, "card", "cards")) }
        if openTabs > 0 {
            parts.append(n(openTabs, "open tab", "open tabs") + (tabGroups > 0 ? " (" + n(tabGroups, "tab group", "tab groups") + " as folders)" : ""))
        }
        if cookies > 0 { parts.append(n(cookies, "cookie", "cookies")) }
        if spaces > 0 { parts.append(n(spaces, "space", "spaces") + " with " + n(pinnedTabs, "pinned tab", "pinned tabs")) }
        if favorites > 0 { parts.append(n(favorites, "favorite", "favorites")) }
        guard !parts.isEmpty else { return "Nothing new to import." }
        if parts.count == 1 { return "Imported " + parts[0] + "." }
        return "Imported " + parts.dropLast().joined(separator: ", ") + " and " + parts.last! + "."
    }
}

// MARK: - Importer

enum BrowserImporter {
    /// How much history to bring over: the most recent pages, up to what `HistoryStore` keeps.
    static let historyLimit = 20000

    private static let home = FileManager.default.homeDirectoryForCurrentUser
    private static let support = home.appending(path: "Library/Application Support", directoryHint: .isDirectory)

    static let known: [BrowserSource] = {
        func at(_ path: String) -> URL { support.appending(path: path, directoryHint: .isDirectory) }
        let chromium: [ImportKind] = [.history, .bookmarks, .passwords, .cookies, .autofill, .tabs]
        let firefox: [ImportKind] = [.history, .bookmarks, .passwords, .cookies, .autofill]
        func blink(_ id: String, _ name: String, _ path: String, _ bundle: [String], keychain: [String], kinds: [ImportKind] = chromium, single: Bool = false) -> BrowserSource {
            BrowserSource(id: id, name: name, engine: .chromium, root: at(path), bundleIDs: bundle, kinds: kinds, singleProfile: single, keychainServices: keychain)
        }
        func gecko(_ id: String, _ name: String, _ path: String, _ bundle: [String], kinds: [ImportKind] = firefox) -> BrowserSource {
            BrowserSource(id: id, name: name, engine: .firefox, root: at(path), bundleIDs: bundle, kinds: kinds)
        }
        return [
            BrowserSource(id: "safari", name: "Safari", engine: .safari, root: home.appending(path: "Library/Safari", directoryHint: .isDirectory),
                          bundleIDs: ["com.apple.Safari"], kinds: [.history, .bookmarks, .cookies]),
            blink("chrome", "Google Chrome", "Google/Chrome", ["com.google.Chrome"], keychain: ["Chrome Safe Storage"]),
            blink("arc", "Arc", "Arc/User Data", ["company.thebrowser.Browser"], keychain: ["Arc Safe Storage"],
                  kinds: [.history, .passwords, .cookies, .autofill, .spaces]),
            gecko("zen", "Zen", "zen", ["app.zen-browser.zen"], kinds: firefox + [.spaces]),
            gecko("firefox", "Firefox", "Firefox", ["org.mozilla.firefox", "org.mozilla.firefoxdeveloperedition", "org.mozilla.nightly"]),
            blink("edge", "Microsoft Edge", "Microsoft Edge", ["com.microsoft.edgemac"], keychain: ["Microsoft Edge Safe Storage"]),
            blink("brave", "Brave", "BraveSoftware/Brave-Browser", ["com.brave.Browser"], keychain: ["Brave Safe Storage", "Brave Browser Safe Storage"]),
            blink("dia", "Dia", "Dia/User Data", ["company.thebrowser.dia"], keychain: ["Dia Safe Storage"]),
            blink("vivaldi", "Vivaldi", "Vivaldi", ["com.vivaldi.Vivaldi"], keychain: ["Vivaldi Safe Storage"]),
            blink("opera", "Opera", "com.operasoftware.Opera", ["com.operasoftware.Opera"], keychain: ["Opera Safe Storage"], single: true),
            blink("opera-gx", "Opera GX", "com.operasoftware.OperaGX", ["com.operasoftware.OperaGX"], keychain: ["Opera Safe Storage", "Opera GX Safe Storage"], single: true),
            blink("comet", "Comet", "Comet", ["ai.perplexity.comet"], keychain: ["Comet Safe Storage"]),
            blink("helium", "Helium", "net.imput.helium", ["net.imput.helium"], keychain: ["Helium Safe Storage", "Helium Storage Key"]),
            blink("thorium", "Thorium", "Thorium", ["org.chromium.Thorium"], keychain: ["Thorium Safe Storage"]),
            blink("sidekick", "Sidekick", "Sidekick", ["com.pushplaylabs.sidekick"], keychain: ["Sidekick Safe Storage"]),
            // Yandex adds a layer of its own over its passwords and cards.
            blink("yandex", "Yandex", "Yandex/YandexBrowser", ["ru.yandex.desktop.yandex-browser"], keychain: ["Yandex Safe Storage"],
                  kinds: [.history, .bookmarks, .cookies, .tabs]),
            gecko("waterfox", "Waterfox", "Waterfox", ["net.waterfox.waterfox"]),
            gecko("librewolf", "LibreWolf", "librewolf", ["org.mozilla.librewolf", "io.gitlab.librewolf-community.librewolf"]),
            gecko("floorp", "Floorp", "Floorp", ["one.ablaze.floorp"]),
            blink("chromium", "Chromium", "Chromium", ["org.chromium.Chromium"], keychain: ["Chromium Safe Storage"]),
            blink("chrome-beta", "Chrome Beta", "Google/Chrome Beta", ["com.google.Chrome.beta"], keychain: ["Chrome Safe Storage"]),
            blink("chrome-canary", "Chrome Canary", "Google/Chrome Canary", ["com.google.Chrome.canary"], keychain: ["Chrome Safe Storage"]),
            blink("edge-beta", "Microsoft Edge Beta", "Microsoft Edge Beta", ["com.microsoft.edgemac.Beta"], keychain: ["Microsoft Edge Safe Storage"]),
            blink("edge-dev", "Microsoft Edge Dev", "Microsoft Edge Dev", ["com.microsoft.edgemac.Dev"], keychain: ["Microsoft Edge Safe Storage"]),
            blink("edge-canary", "Microsoft Edge Canary", "Microsoft Edge Canary", ["com.microsoft.edgemac.Canary"], keychain: ["Microsoft Edge Safe Storage"]),
            blink("vivaldi-snapshot", "Vivaldi Snapshot", "Vivaldi Snapshot", ["com.vivaldi.Vivaldi.snapshot"], keychain: ["Vivaldi Safe Storage"]),
        ]
    }()

    /// Browsers that are installed or have left a profile on this Mac. (A folder alone isn't
    /// enough: password managers drop native-messaging files into browsers that aren't there.)
    static func detect() -> [BrowserSource] {
        let fm = FileManager.default
        return known.filter { source in
            if source.appURL != nil { return true }
            switch source.engine {
            case .safari: return false
            case .firefox: return fm.fileExists(atPath: source.root.appending(path: "profiles.ini").path)
            case .chromium:
                let marker = source.singleProfile ? "History" : "Local State"
                return fm.fileExists(atPath: source.root.appending(path: marker).path)
            }
        }
    }

    // MARK: Profiles

    static func profiles(for source: BrowserSource) -> [BrowserProfile] {
        switch source.engine {
        case .safari:
            return [BrowserProfile(name: "Safari", dir: source.root)]
        case .chromium:
            return chromiumProfiles(source)
        case .firefox:
            return firefoxProfiles(source)
        }
    }

    private static func chromiumProfiles(_ source: BrowserSource) -> [BrowserProfile] {
        if source.singleProfile { return [BrowserProfile(name: "Default", dir: source.root)] }
        let fm = FileManager.default
        var found: [BrowserProfile] = []
        // "Local State" names each profile folder.
        if let data = try? Data(contentsOf: source.root.appending(path: "Local State")),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let cache = (json["profile"] as? [String: Any])?["info_cache"] as? [String: Any] {
            for (folder, info) in cache {
                let dir = source.root.appending(path: folder, directoryHint: .isDirectory)
                guard fm.fileExists(atPath: dir.path) else { continue }
                let name = (info as? [String: Any])?["name"] as? String
                found.append(BrowserProfile(name: name?.isEmpty == false ? name! : folder, dir: dir))
            }
        }
        if found.isEmpty, let folders = try? fm.contentsOfDirectory(atPath: source.root.path) {
            for folder in folders where folder == "Default" || folder.hasPrefix("Profile ") {
                let dir = source.root.appending(path: folder, directoryHint: .isDirectory)
                if fm.fileExists(atPath: dir.appending(path: "History").path) || fm.fileExists(atPath: dir.appending(path: "Bookmarks").path) {
                    found.append(BrowserProfile(name: folder, dir: dir))
                }
            }
        }
        // Couldn't look inside (no access yet): offer the usual one, so trying it can ask.
        if found.isEmpty { found = [BrowserProfile(name: "Default", dir: source.root.appending(path: "Default", directoryHint: .isDirectory))] }
        return found.sorted { a, b in
            let aDefault = a.dir.lastPathComponent == "Default", bDefault = b.dir.lastPathComponent == "Default"
            if aDefault != bDefault { return aDefault }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    private static func firefoxProfiles(_ source: BrowserSource) -> [BrowserProfile] {
        let fm = FileManager.default
        guard let text = try? String(contentsOf: source.root.appending(path: "profiles.ini"), encoding: .utf8) else { return [] }
        var sections: [[String: String]] = []
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmed
            if line.hasPrefix("[") {
                sections.append(["#": line])
            } else if let eq = line.firstIndex(of: "="), !sections.isEmpty {
                sections[sections.count - 1][String(line[..<eq])] = String(line[line.index(after: eq)...])
            }
        }
        func dir(_ path: String, relative: Bool) -> URL {
            relative ? source.root.appending(path: path, directoryHint: .isDirectory) : URL(fileURLWithPath: path, isDirectory: true)
        }
        // The profile the browser actually opens is named in its [Install…] section.
        let installed = sections.first { $0["#"]?.hasPrefix("[Install") == true }?["Default"]
        var profiles: [(BrowserProfile, isDefault: Bool)] = []
        for section in sections where section["#"]?.hasPrefix("[Profile") == true {
            guard let path = section["Path"] else { continue }
            let folder = dir(path, relative: section["IsRelative"] != "0")
            let name = section["Name"] ?? folder.lastPathComponent
            let isDefault = installed.map { $0 == path } ?? (section["Default"] == "1")
            profiles.append((BrowserProfile(name: name, dir: folder), isDefault))
        }
        let used = profiles.filter { fm.fileExists(atPath: $0.0.dir.appending(path: "places.sqlite").path) }
        return (used.isEmpty ? profiles : used).sorted { $0.isDefault && !$1.isDefault }.map(\.0)
    }

    // MARK: Reading

    /// Reads the chosen kinds from a profile. Slow (copies databases); call off the main thread.
    /// For Chromium passwords, cookies and cards it asks macOS for the browser's key, which asks
    /// the user (and waits for them). `primaryPassword` unlocks a Firefox profile's passwords.
    static func read(_ source: BrowserSource, profile: BrowserProfile, kinds: Set<ImportKind>, primaryPassword: String? = nil) -> ImportBundle {
        var bundle = ImportBundle()
        func attempt<T>(_ kind: ImportKind, _ body: () throws -> T) -> T? {
            do { return try body() } catch {
                bundle.problems[kind] = ImportProblem(error)
                return nil
            }
        }
        // Asked for at most once, and only when something needs it.
        var keyResult: Result<ChromiumKey?, Error>?
        func chromiumKey() throws -> ChromiumKey? {
            if keyResult == nil { keyResult = Result { try Self.chromiumKey(source) } }
            return try keyResult!.get()
        }
        let wanted = kinds.intersection(source.kinds)
        if kinds.contains(.history) {
            bundle.history = attempt(.history) {
                switch source.engine {
                case .chromium: try chromiumHistory(profile.dir)
                case .firefox: try firefoxHistory(profile.dir)
                case .safari: try safariHistory(profile.dir)
                }
            }
        }
        if kinds.contains(.bookmarks), source.kinds.contains(.bookmarks) {
            bundle.bookmarks = attempt(.bookmarks) {
                switch source.engine {
                case .chromium: try chromiumBookmarks(profile.dir)
                case .firefox: try firefoxBookmarks(profile.dir)
                case .safari: try safariBookmarks(profile.dir)
                }
            }
        }
        if wanted.contains(.passwords) {
            bundle.logins = attempt(.passwords) {
                switch source.engine {
                case .chromium: try chromiumLogins(profile.dir, key: chromiumKey())
                case .firefox: try firefoxLogins(profile.dir, primaryPassword: primaryPassword)
                case .safari: []
                }
            }
        }
        if wanted.contains(.cookies) {
            bundle.cookies = attempt(.cookies) {
                switch source.engine {
                case .chromium: try chromiumCookies(profile.dir, key: chromiumKey())
                case .firefox: try firefoxCookies(profile.dir)
                case .safari: try safariCookies()
                }
            }
        }
        if wanted.contains(.autofill) {
            bundle.autofill = attempt(.autofill) {
                switch source.engine {
                case .chromium: try chromiumAutofill(profile.dir, key: chromiumKey())
                case .firefox: try firefoxAutofill(profile.dir)
                case .safari: ImportedAutofill()
                }
            }
        }
        if wanted.contains(.tabs), source.engine == .chromium {
            bundle.openTabs = attempt(.tabs) { try chromiumOpenTabs(profile.dir) }
        }
        if kinds.contains(.spaces), source.kinds.contains(.spaces) {
            bundle.layout = attempt(.spaces) {
                switch source.id {
                case "arc": try arcLayout(source, profile: profile)
                case "zen": try zenLayout(profile.dir)
                default: ImportedLayout()
                }
            }
        }
        return bundle
    }

    private static func isWeb(_ url: URL?) -> Bool {
        guard let scheme = url?.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    private static func webURL(_ string: String?) -> URL? {
        guard let string, let url = URL(string: string), isWeb(url) else { return nil }
        return url
    }

    // MARK: History

    private static func chromiumHistory(_ profile: URL) throws -> [HistoryEntry] {
        let db = try SQLiteCopy(profile.appending(path: "History"))
        var list: [HistoryEntry] = []
        // Chromium counts microseconds from 1601.
        try db.query("""
            SELECT url, title, visit_count, last_visit_time FROM urls
            WHERE hidden = 0 AND last_visit_time > 0 ORDER BY last_visit_time DESC LIMIT \(historyLimit)
            """) { row in
            guard let url = webURL(row.text(0)) else { return }
            let date = Date(timeIntervalSince1970: Double(row.int(3)) / 1_000_000 - 11_644_473_600)
            list.append(HistoryEntry(url: url, title: row.text(1), lastVisit: date, visits: max(1, row.int(2))))
        }
        return list
    }

    private static func firefoxHistory(_ profile: URL) throws -> [HistoryEntry] {
        let db = try SQLiteCopy(profile.appending(path: "places.sqlite"))
        var list: [HistoryEntry] = []
        try db.query("""
            SELECT url, IFNULL(title, ''), visit_count, last_visit_date FROM moz_places
            WHERE hidden = 0 AND visit_count > 0 AND last_visit_date IS NOT NULL
            ORDER BY last_visit_date DESC LIMIT \(historyLimit)
            """) { row in
            guard let url = webURL(row.text(0)) else { return }
            let date = Date(timeIntervalSince1970: Double(row.int(3)) / 1_000_000)
            list.append(HistoryEntry(url: url, title: row.text(1), lastVisit: date, visits: max(1, row.int(2))))
        }
        return list
    }

    private static func safariHistory(_ root: URL) throws -> [HistoryEntry] {
        let db = try SQLiteCopy(root.appending(path: "History.db"))
        var list: [HistoryEntry] = []
        // The title is the one from the latest visit (SQLite takes the other columns from the
        // row MAX() picked). Visit times count seconds from 2001.
        try db.query("""
            SELECT i.url, IFNULL(v.title, ''), i.visit_count, MAX(v.visit_time) FROM history_items i
            JOIN history_visits v ON v.history_item = i.id GROUP BY i.id ORDER BY 4 DESC LIMIT \(historyLimit)
            """) { row in
            guard let url = webURL(row.text(0)) else { return }
            let date = Date(timeIntervalSinceReferenceDate: row.double(3))
            list.append(HistoryEntry(url: url, title: row.text(1), lastVisit: date, visits: max(1, row.int(2))))
        }
        return list
    }

    // MARK: Bookmarks

    private static func chromiumBookmarks(_ profile: URL) throws -> ImportedBookmarks {
        let data: Data
        do { data = try Data(contentsOf: profile.appending(path: "Bookmarks")) } catch {
            // A profile that never saved a bookmark has no file.
            if case .missing = ImportProblem(error) { return ImportedBookmarks() }
            throw error
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let roots = json["roots"] as? [String: Any] else { throw ImportProblem.unreadable("Bookmarks isn’t in a format Tuff knows.") }
        func node(_ dict: [String: Any]) -> ImportedBookmark? {
            let name = dict["name"] as? String ?? ""
            if dict["type"] as? String == "url" {
                guard let url = webURL(dict["url"] as? String) else { return nil }
                return ImportedBookmark(title: name, url: url)
            }
            let children = (dict["children"] as? [[String: Any]] ?? []).compactMap(node)
            return ImportedBookmark(title: name, url: nil, children: children)
        }
        var result = ImportedBookmarks()
        if let bar = roots["bookmark_bar"] as? [String: Any] { result.bar = node(bar)?.children ?? [] }
        for (key, fallback) in [("other", "Other Bookmarks"), ("synced", "Mobile Bookmarks")] {
            guard let dict = roots[key] as? [String: Any], var root = node(dict), root.count > 0 else { continue }
            if root.title.isEmpty { root.title = fallback }
            result.roots.append(root)
        }
        return result
    }

    private static func firefoxBookmarks(_ profile: URL) throws -> ImportedBookmarks {
        let db = try SQLiteCopy(profile.appending(path: "places.sqlite"))
        struct Row { var id: Int; var parent: Int; var type: Int; var title: String; var url: String; var guid: String }
        var rows: [Row] = []
        try db.query("""
            SELECT b.id, b.parent, b.type, IFNULL(b.title, ''), IFNULL(p.url, ''), IFNULL(b.guid, '')
            FROM moz_bookmarks b LEFT JOIN moz_places p ON p.id = b.fk ORDER BY b.parent, b.position
            """) { row in
            rows.append(Row(id: row.int(0), parent: row.int(1), type: row.int(2), title: row.text(3), url: row.text(4), guid: row.text(5)))
        }
        let children = Dictionary(grouping: rows, by: \.parent)
        func node(_ row: Row) -> ImportedBookmark? {
            switch row.type {
            case 1:
                guard let url = webURL(row.url) else { return nil }
                return ImportedBookmark(title: row.title, url: url)
            case 2:
                return ImportedBookmark(title: row.title, url: nil, children: (children[row.id] ?? []).compactMap(node))
            default:
                return nil
            }
        }
        var result = ImportedBookmarks()
        for (guid, name) in [("menu________", "Bookmarks Menu"), ("unfiled_____", "Other Bookmarks"), ("mobile______", "Mobile Bookmarks")] {
            guard let row = rows.first(where: { $0.guid == guid }), var root = node(row), root.count > 0 else { continue }
            root.title = name
            result.roots.append(root)
        }
        if let toolbar = rows.first(where: { $0.guid == "toolbar_____" }) { result.bar = node(toolbar)?.children ?? [] }
        return result
    }

    private static func safariBookmarks(_ root: URL) throws -> ImportedBookmarks {
        let data = try Data(contentsOf: root.appending(path: "Bookmarks.plist"))
        guard let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw ImportProblem.unreadable("Bookmarks.plist isn’t in a format Tuff knows.")
        }
        func node(_ dict: [String: Any]) -> ImportedBookmark? {
            switch dict["WebBookmarkType"] as? String {
            case "WebBookmarkTypeLeaf":
                guard let url = webURL(dict["URLString"] as? String) else { return nil }
                let title = (dict["URIDictionary"] as? [String: Any])?["title"] as? String ?? ""
                return ImportedBookmark(title: title, url: url)
            case "WebBookmarkTypeList":
                let children = (dict["Children"] as? [[String: Any]] ?? []).compactMap(node)
                return ImportedBookmark(title: dict["Title"] as? String ?? "", url: nil, children: children)
            default:
                return nil
            }
        }
        var result = ImportedBookmarks()
        for child in plist["Children"] as? [[String: Any]] ?? [] {
            guard var list = node(child), list.url == nil else { continue }
            switch list.title {
            case "BookmarksBar": result.bar = list.children
            case "BookmarksMenu": list.title = "Bookmarks Menu"; if list.count > 0 { result.roots.append(list) }
            case "com.apple.ReadingList": list.title = "Reading List"; if list.count > 0 { result.roots.append(list) }
            default: if list.count > 0 { result.roots.append(list) }
            }
        }
        return result
    }

    // MARK: Arc

    /// Arc keeps its spaces, pinned tabs and favourites in StorableSidebar.json, beside "User Data".
    /// Ordered collections there are flat arrays that alternate keys and values, so lookups go by
    /// each object's own `id`.
    private static func arcLayout(_ source: BrowserSource, profile: BrowserProfile) throws -> ImportedLayout {
        let file = source.root.deletingLastPathComponent().appending(path: "StorableSidebar.json")
        let data = try Data(contentsOf: file)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let containers = (json["sidebar"] as? [String: Any])?["containers"] as? [Any],
              let main = dicts(containers).first(where: { $0["spaces"] != nil }) else {
            throw ImportProblem.unreadable("Arc’s sidebar file isn’t in a format Tuff knows.")
        }
        var items: [String: [String: Any]] = [:]
        for item in dicts(main["items"]) { if let id = item["id"] as? String { items[id] = item } }

        func children(_ item: [String: Any]) -> [[String: Any]] {
            strings(item["childrenIds"]).compactMap { items[$0] }
        }
        func tab(_ item: [String: Any]) -> ImportedTab? {
            guard let tab = (item["data"] as? [String: Any])?["tab"] as? [String: Any],
                  let url = webURL(tab["savedURL"] as? String) else { return nil }
            let custom = (item["title"] as? String)?.trimmed ?? ""
            return ImportedTab(title: custom.isEmpty ? (tab["savedTitle"] as? String ?? "") : custom, url: url)
        }
        func isFolder(_ item: [String: Any]) -> Bool { (item["data"] as? [String: Any])?["list"] != nil }
        func tabs(in item: [String: Any]) -> [ImportedTab] {
            if let t = tab(item) { return [t] }
            return children(item).flatMap(tabs(in:))
        }
        func importFolder(_ item: [String: Any]) -> ImportedFolder? {
            let title = (item["title"] as? String)?.trimmed ?? ""
            let name = title.isEmpty ? "Folder" : title
            var folderItems: [ImportedPinned] = []
            for child in children(item) {
                if isFolder(child) {
                    if let sub = importFolder(child) { folderItems.append(.folder(sub)) }
                } else {
                    folderItems += tabs(in: child).map { .tab($0) }
                }
            }
            return folderItems.isEmpty ? nil : ImportedFolder(name: name, items: folderItems)
        }

        // Spaces belong to Arc profiles; take the chosen profile's, or every space if none match.
        let chosen = profile.dir.lastPathComponent
        func profileFolder(_ value: Any?) -> String {
            if let dict = value as? [String: Any], dict["default"] != nil { return "Default" }
            return firstString(forKey: "directoryBasename", in: value) ?? "Default"
        }
        let allSpaces = dicts(main["spaces"])
        let mine = allSpaces.filter { profileFolder($0["profile"]) == chosen }
        var layout = ImportedLayout()
        for space in mine.isEmpty ? allSpaces : mine {
            let ids = strings(space["containerIDs"])
            var pinned: [ImportedPinned] = []
            if let i = ids.firstIndex(of: "pinned"), i + 1 < ids.count, let container = items[ids[i + 1]] {
                for child in children(container) {
                    if isFolder(child) {
                        if let folder = importFolder(child) { pinned.append(.folder(folder)) }
                    } else {
                        pinned += tabs(in: child).map { .tab($0) }
                    }
                }
            }
            let name = (space["title"] as? String)?.trimmed ?? ""
            layout.spaces.append(ImportedSpace(name: name.isEmpty ? "Arc Space" : name, colorHex: rgbHex(in: space["customInfo"]), pinned: pinned))
        }

        // Favourites: the top-apps container of each profile, listed as [profile, id, …].
        let topApps = (main["topAppsContainerIDs"] as? [Any]) ?? []
        var favoriteContainers: [(profile: String, id: String)] = []
        var lastProfile = "Default"
        for value in topApps {
            if let id = value as? String { favoriteContainers.append((lastProfile, id)) } else { lastProfile = profileFolder(value) }
        }
        let ownFavorites = favoriteContainers.filter { $0.profile == chosen }
        for container in (ownFavorites.isEmpty ? favoriteContainers : ownFavorites) {
            if let item = items[container.id] { layout.favorites += children(item).flatMap(tabs(in:)) }
        }
        return layout
    }

    // MARK: Zen

    /// Zen keeps workspaces, pinned tabs, folders and Essentials in zen-sessions.jsonlz4 (older
    /// versions: in the session file, with workspaces in places.sqlite).
    private static func zenLayout(_ profile: URL) throws -> ImportedLayout {
        let fm = FileManager.default
        let sessions = profile.appending(path: "zen-sessions.jsonlz4")
        var tabs: [[String: Any]] = []
        var spaces: [[String: Any]] = []
        var folders: [[String: Any]] = []
        if fm.fileExists(atPath: sessions.path) {
            let json = try JSONSerialization.jsonObject(with: try mozLZ4(Data(contentsOf: sessions))) as? [String: Any] ?? [:]
            tabs = dicts(json["tabs"])
            spaces = dicts(json["spaces"])
            folders = dicts(json["folders"])
        } else {
            let file = profile.appending(path: "sessionstore.jsonlz4")
            let json = try JSONSerialization.jsonObject(with: try mozLZ4(Data(contentsOf: file))) as? [String: Any] ?? [:]
            for window in dicts(json["windows"]) {
                tabs += dicts(window["tabs"])
                if spaces.isEmpty { spaces = dicts(window["spaces"]) }
                folders += dicts(window["folders"])
            }
            if spaces.isEmpty, let db = try? SQLiteCopy(profile.appending(path: "places.sqlite")), db.hasTable("zen_workspaces") {
                try? db.query("SELECT uuid, name FROM zen_workspaces ORDER BY position") { row in
                    spaces.append(["uuid": row.text(0), "name": row.text(1)])
                }
            }
        }

        var folderOrder: [String] = []
        var folderNames: [String: String] = [:]
        var folderParents: [String: String] = [:]
        var folderSpaces: [String: String] = [:]
        for folder in folders {
            guard let id = folder["id"] as? String else { continue }
            folderOrder.append(id)
            folderNames[id] = (folder["name"] as? String)?.trimmed
            if let parent = folder["parentId"] as? String, !parent.isEmpty { folderParents[id] = parent }
            if let ws = folder["workspaceId"] as? String, !ws.isEmpty { folderSpaces[id] = ws }
        }
        func validParent(of id: String) -> String? {
            guard let first = folderParents[id], folderNames[first] != nil else { return nil }
            var seen: Set<String> = [id]
            var next: String? = first
            while let current = next {
                guard seen.insert(current).inserted else { return nil }
                next = folderParents[current].flatMap { folderNames[$0] != nil ? $0 : nil }
            }
            return first
        }
        func rootFolder(of id: String) -> String {
            var current = id
            while let parent = validParent(of: current) { current = parent }
            return current
        }

        func pinnedTab(_ tab: [String: Any]) -> ImportedTab? {
            let entries = dicts(tab["entries"])
            let index = (tab["index"] as? NSNumber)?.intValue ?? entries.count
            let current = entries.indices.contains(index - 1) ? entries[index - 1] : entries.last
            // A pinned tab's home is the page it was pinned on.
            let initial = (tab["_zenPinnedInitialState"] as? [String: Any])?["entry"] as? [String: Any]
            guard let url = webURL(initial?["url"] as? String) ?? webURL(current?["url"] as? String) else { return nil }
            let label = (tab["zenStaticLabel"] as? String)?.trimmed ?? ""
            let title = label.isEmpty ? (initial?["title"] as? String ?? current?["title"] as? String ?? "") : label
            return ImportedTab(title: title, url: url)
        }

        var layout = ImportedLayout()
        var looseBySpace: [String: [ImportedTab]] = [:]
        var tabsByFolder: [String: [ImportedTab]] = [:]
        var folderSpaceFromTabs: [String: String] = [:]
        for tab in tabs where (tab["pinned"] as? Bool) == true || (tab["zenEssential"] as? Bool) == true {
            guard let imported = pinnedTab(tab) else { continue }
            if (tab["zenEssential"] as? Bool) == true {
                layout.favorites.append(imported)
                continue
            }
            let space = tab["zenWorkspace"] as? String ?? ""
            if let group = tab["groupId"] as? String, folderNames[group] != nil {
                tabsByFolder[group, default: []].append(imported)
                if folderSpaceFromTabs[rootFolder(of: group)] == nil { folderSpaceFromTabs[rootFolder(of: group)] = space }
            } else {
                looseBySpace[space, default: []].append(imported)
            }
        }

        var childFolders: [String: [String]] = [:]
        var rootFoldersBySpace: [String: [String]] = [:]
        for id in folderOrder {
            if let parent = validParent(of: id) {
                childFolders[parent, default: []].append(id)
            } else {
                let space = folderSpaces[id] ?? folderSpaceFromTabs[id] ?? ""
                rootFoldersBySpace[space, default: []].append(id)
            }
        }
        func buildImportedFolder(_ id: String) -> ImportedFolder? {
            let raw = folderNames[id] ?? ""
            let name = raw.isEmpty ? "Folder" : raw
            var items: [ImportedPinned] = (tabsByFolder[id] ?? []).map { .tab($0) }
            for sub in childFolders[id] ?? [] {
                if let built = buildImportedFolder(sub) { items.append(.folder(built)) }
            }
            return items.isEmpty ? nil : ImportedFolder(name: name, items: items)
        }
        var bySpace: [String: [ImportedPinned]] = [:]
        for (space, loose) in looseBySpace {
            bySpace[space, default: []].append(contentsOf: loose.map { .tab($0) })
        }
        for (space, roots) in rootFoldersBySpace {
            for root in roots {
                if let built = buildImportedFolder(root) { bySpace[space, default: []].append(.folder(built)) }
            }
        }

        var seen = Set<String>()
        for (n, space) in spaces.enumerated() {
            let id = space["uuid"] as? String ?? ""
            seen.insert(id)
            let name = (space["name"] as? String)?.trimmed ?? ""
            let color = ((space["theme"] as? [String: Any]).flatMap { dicts($0["gradientColors"]).first?["c"] as? [Any] })
                .flatMap { values -> String? in
                    let rgb = values.compactMap { ($0 as? NSNumber)?.doubleValue }
                    return rgb.count >= 3 ? hex(rgb[0] / 255, rgb[1] / 255, rgb[2] / 255) : nil
                }
            layout.spaces.append(ImportedSpace(name: name.isEmpty ? "Zen Space \(n + 1)" : name, colorHex: color, pinned: bySpace[id] ?? []))
        }
        // Pinned tabs whose workspace wasn't listed still come along.
        let orphans = bySpace.filter { !seen.contains($0.key) }.flatMap(\.value)
        if !orphans.isEmpty { layout.spaces.append(ImportedSpace(name: "Zen", colorHex: nil, pinned: orphans)) }
        return layout
    }

    /// Firefox's compressed JSON: "mozLz40\0", the decompressed size (little-endian UInt32), then
    /// one raw LZ4 block.
    static func mozLZ4(_ data: Data) throws -> Data {
        let magic = Data("mozLz40\0".utf8)
        guard data.count > 12, data.prefix(8) == magic else { throw ImportProblem.unreadable("Not a mozLz4 file.") }
        let bytes = [UInt8](data)
        let size = Int(bytes[8]) | Int(bytes[9]) << 8 | Int(bytes[10]) << 16 | Int(bytes[11]) << 24
        guard size > 0, size < 512 << 20 else { throw ImportProblem.unreadable("Unexpected mozLz4 size.") }
        var output = [UInt8](repeating: 0, count: size)
        let written = bytes.withUnsafeBufferPointer { src in
            output.withUnsafeMutableBufferPointer { dst in
                compression_decode_buffer(dst.baseAddress!, size, src.baseAddress! + 12, bytes.count - 12, nil, COMPRESSION_LZ4_RAW)
            }
        }
        guard written == size else { throw ImportProblem.unreadable("Couldn’t decompress a mozLz4 file.") }
        return Data(output)
    }

    // MARK: JSON helpers

    private static func dicts(_ value: Any?) -> [[String: Any]] {
        (value as? [Any])?.compactMap { $0 as? [String: Any] } ?? []
    }

    private static func strings(_ value: Any?) -> [String] {
        (value as? [Any])?.compactMap { $0 as? String } ?? []
    }

    private static func firstString(forKey key: String, in value: Any?) -> String? {
        if let dict = value as? [String: Any] {
            if let s = dict[key] as? String { return s }
            for v in dict.values { if let s = firstString(forKey: key, in: v) { return s } }
        } else if let list = value as? [Any] {
            for v in list { if let s = firstString(forKey: key, in: v) { return s } }
        }
        return nil
    }

    /// The first colour (an object with red / green / blue) anywhere in `value`.
    private static func rgbHex(in value: Any?) -> String? {
        if let dict = value as? [String: Any] {
            if let r = (dict["red"] as? NSNumber)?.doubleValue, let g = (dict["green"] as? NSNumber)?.doubleValue,
               let b = (dict["blue"] as? NSNumber)?.doubleValue {
                let scale = max(r, g, b) > 1 ? 255.0 : 1.0
                return hex(r / scale, g / scale, b / scale)
            }
            for key in dict.keys.sorted() { if let found = rgbHex(in: dict[key]) { return found } }
        } else if let list = value as? [Any] {
            for v in list { if let found = rgbHex(in: v) { return found } }
        }
        return nil
    }

    private static func hex(_ r: Double, _ g: Double, _ b: Double) -> String {
        func c(_ v: Double) -> Int { Int((max(0, min(1, v)) * 255).rounded()) }
        return String(format: "#%02X%02X%02X", c(r), c(g), c(b))
    }

    // MARK: Adding to Tuff

    /// Adds imported bookmarks to a profile's list: the bar's at the end of the bar, every other
    /// collection as a folder at the end. A page already bookmarked anywhere isn't added again,
    /// and a folder with the same name at the same place takes the new pages, so importing twice
    /// adds nothing. Folders left with nothing new aren't made.
    static func merge(_ imported: ImportedBookmarks, into list: [Bookmark], now: Date = Date()) -> (list: [Bookmark], added: Int) {
        var seen = Set<String>()
        func collect(_ items: [Bookmark]) {
            for item in items {
                if let url = item.url { seen.insert(Bookmark.matchKey(url)) }
                collect(item.children)
            }
        }
        collect(list)
        func add(_ items: [ImportedBookmark], into target: inout [Bookmark]) -> Int {
            var added = 0
            for item in items {
                if let url = item.url {
                    guard seen.insert(Bookmark.matchKey(url)).inserted else { continue }
                    target.append(Bookmark(title: item.title.trimmed, url: url, dateAdded: now))
                    added += 1
                    continue
                }
                let name = item.title.trimmed.isEmpty ? "Folder" : item.title.trimmed
                if let index = target.firstIndex(where: { $0.isFolder && $0.title.trimmed.caseInsensitiveCompare(name) == .orderedSame }) {
                    let count = add(item.children, into: &target[index].children)
                    if count > 0 { target[index].dateGroupModified = now }
                    added += count
                } else {
                    var folder = Bookmark(title: name, url: nil, dateAdded: now, dateGroupModified: now)
                    let count = add(item.children, into: &folder.children)
                    if count > 0 {
                        target.append(folder)
                        added += count
                    }
                }
            }
            return added
        }
        var result = list
        var added = add(imported.bar, into: &result)
        added += add(imported.roots, into: &result)
        return (result, added)
    }

    /// Where an import goes, decided when it starts: reading can take a while (and wait on a
    /// Keychain or Primary Password prompt), and switching profile or space meanwhile mustn't
    /// send what was read somewhere else.
    struct Target {
        let profile: Profile
        /// Passwords and autofill go where the Passwords settings and the page autofill look
        /// (an Incognito window's are the main window's profile's).
        let vaultProfileID: UUID
        /// Where open tabs go; nil when the profile has no space in the window (the import makes one).
        let space: Space?

        @MainActor init(_ state: BrowserState, profile chosenProfile: Profile? = nil) {
            let resolved = chosenProfile ?? state.currentProfile
            profile = resolved
            vaultProfileID = chosenProfile?.id ?? state.bookmarksProfileID ?? resolved.id
            // Never another profile's space: its tabs would open signed in as someone else.
            space = state.currentSpace.profileID == resolved.id
                ? state.currentSpace
                : state.spaces.first { $0.profileID == resolved.id }
        }

        @MainActor func isAvailable(in state: BrowserState) -> Bool {
            guard BrowserState.all.contains(where: { $0 === state }),
                  state.profiles.contains(where: { $0 === profile }) else { return false }
            return vaultProfileID == profile.id || BrowserState.shared.profiles.contains { $0.id == vaultProfileID }
        }
    }

    static let destinationGone = "Import stopped because the destination profile or window is no longer available. Choose a destination and try again."

    /// Adds what was read to the browser: history to `HistoryStore`, bookmarks to `BookmarkStore`,
    /// spaces as spaces on the target's profile (the current one if none is given), favourites
    /// to its favourites grid.
    @MainActor
    static func apply(_ bundle: ImportBundle, to state: BrowserState, target: Target) -> ImportSummary? {
        // Validate before changing any store. Never substitute the active profile.
        guard target.isAvailable(in: state) else { return nil }
        var summary = ImportSummary()
        let profile = target.profile
        if let history = bundle.history, !history.isEmpty {
            summary.pages = HistoryStore.shared.merge(history, profileID: profile.id)
        }
        let vaultProfile = target.vaultProfileID
        if let logins = bundle.logins, !logins.isEmpty {
            summary.passwords = PasswordStore.shared.importLogins(logins)
        }
        if let autofill = bundle.autofill {
            summary.addresses = AutofillStore.shared.importAddresses(autofill.addresses, profile: vaultProfile)
            summary.cards = AutofillStore.shared.importCards(autofill.cards, profile: vaultProfile)
        }

        var newTabs: [Tab] = []
        var newSpaces: [Space] = []
        var usedColors = Set(state.spaces.map(\.colorHex))
        var usedIcons = Set(state.spaces.map(\.icon))

        /// A pinned tab keeps the page as its home; a loose one has none.
        func makeTab(_ t: ImportedTab, pinned: Bool) -> Tab {
            let tab = Tab(url: t.url, title: t.title, homeURL: pinned ? t.url : nil)
            newTabs.append(tab)
            return tab
        }
        func makeTab(_ t: ImportedTab) -> Tab { makeTab(t, pinned: true) }
        func makeSpace(name: String, icon preferred: String?, color: String?) -> Space {
            let color = color ?? Space.palette.first { !usedColors.contains($0) } ?? Space.palette[(state.spaces.count + newSpaces.count) % Space.palette.count]
            usedColors.insert(color)
            let icon = preferred ?? Space.icons.first { !usedIcons.contains($0) } ?? "sparkles"
            usedIcons.insert(icon)
            let space = Space(name: name, icon: icon, colorHex: color, profileID: profile.id)
            newSpaces.append(space)
            return space
        }
        func uniqueName(_ name: String) -> String {
            let taken = Set(state.spaces.map(\.name) + newSpaces.map(\.name))
            guard taken.contains(name) else { return name }
            var n = 2
            while taken.contains("\(name) \(n)") { n += 1 }
            return "\(name) \(n)"
        }

        // Bookmarks go into Tuff's bookmarks: the bar's onto the bar, each other collection
        // ("Other Bookmarks", "Bookmarks Menu") a folder at its end, as the Firefox sync does.
        if let bookmarks = bundle.bookmarks, bookmarks.count > 0 {
            let store = BookmarkStore.shared
            let merged = merge(bookmarks, into: store.items(for: profile.id))
            if merged.added > 0 { store.replaceAll(merged.list, profile: profile.id) }
            summary.bookmarks = merged.added
        }

        if let layout = bundle.layout {
            func makeFolder(_ imported: ImportedFolder) -> Folder {
                let folder = Folder(name: imported.name, isOpen: true)
                folder.items = imported.items.map { item in
                    switch item {
                    case .tab(let t): .tab(makeTab(t))
                    case .folder(let sub): .folder(makeFolder(sub))
                    }
                }
                return folder
            }
            for imported in layout.spaces {
                let space = makeSpace(name: uniqueName(imported.name), icon: nil, color: imported.colorHex)
                space.pinnedItems = imported.pinned.map { item in
                    switch item {
                    case .tab(let t): .tab(makeTab(t))
                    case .folder(let f): .folder(makeFolder(f))
                    }
                }
                space.applyUnifiedTabArea(AppSettings.shared.tabs.unifiedTabArea)
                summary.spaces += 1
                summary.pinnedTabs += space.allPinned.count
            }
            for fav in layout.favorites where !profile.favorites.contains(where: { $0.url.map { Tab.samePage($0, fav.url) } ?? false }) {
                profile.favorites.append(makeTab(fav))
                summary.favorites += 1
            }
        }

        if let open = bundle.openTabs, !open.isEmpty {
            // The space the import started in, or (if it has gone since) one on the same profile.
            let space = state.spaces.first { $0 === target.space && $0.profileID == profile.id }
                ?? state.spaces.first { $0.profileID == profile.id }
                ?? newSpaces.first
                ?? makeSpace(name: uniqueName(profile.name), icon: nil, color: nil)
            let added = addOpenTabs(open, to: space, newTabsAtTop: AppSettings.shared.tabs.newTabPosition == .top, make: makeTab(_:pinned:))
            summary.openTabs = added.tabs
            summary.tabGroups = added.groups
        }

        if !newSpaces.isEmpty {
            withAnimation(Motion.smooth) { state.spaces.append(contentsOf: newSpaces) }
        }
        if !newTabs.isEmpty { state.adopt(newTabs) }
        return summary
    }

    /// Puts another browser's open tabs in a space: each tab group becomes a folder in the pinned
    /// section, pinned tabs stay pinned, and the rest join the space's tab list. A page already in
    /// the space isn't added again, and a group whose folder is there already adds to it, so
    /// importing twice changes nothing. Returns how many tabs and groups were added.
    @MainActor
    static func addOpenTabs(_ open: ImportedOpenTabs, to space: Space, newTabsAtTop: Bool, make: (ImportedTab, Bool) -> Tab) -> (tabs: Int, groups: Int) {
        var present = space.allPinned.compactMap(\.url) + space.tabs.compactMap(\.url)
        func isNew(_ tab: ImportedTab) -> Bool {
            guard !present.contains(where: { Tab.samePage($0, tab.url) }) else { return false }
            present.append(tab.url)
            return true
        }
        var tabs = 0, groups = 0
        var pinnedItems: [PinnedItem] = []
        for tab in open.pinned where isNew(tab) {
            pinnedItems.append(.tab(make(tab, true)))
            tabs += 1
        }
        for group in open.groups {
            let fresh = group.tabs.filter(isNew)
            guard !fresh.isEmpty else { continue }
            let name = group.title.trimmed.isEmpty ? "Tab Group" : group.title.trimmed
            let made = fresh.map { make($0, true) }
            if let folder = space.folders.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
                folder.tabs.append(contentsOf: made)
            } else {
                let folder = Folder(name: name, isOpen: !group.collapsed, color: group.color)
                folder.tabs = made
                pinnedItems.append(.folder(folder))
                groups += 1
            }
            tabs += made.count
        }
        var loose: [Tab] = []
        for tab in open.tabs where isNew(tab) {
            loose.append(make(tab, false))
        }
        tabs += loose.count
        withAnimation(Motion.smooth) {
            if AppSettings.shared.tabs.unifiedTabArea {
                let imported = pinnedItems + loose.map(TabItem.tab)
                if newTabsAtTop {
                    space.tabItems.insert(contentsOf: imported, at: 0)
                } else {
                    space.tabItems.append(contentsOf: imported)
                }
            } else {
                space.pinnedItems.append(contentsOf: pinnedItems)
                let looseItems = loose.map(TabItem.tab)
                if newTabsAtTop {
                    space.tabItems.insert(contentsOf: looseItems, at: 0)
                } else {
                    space.tabItems.append(contentsOf: looseItems)
                }
            }
        }
        return (tabs, groups)
    }

    /// Reads the chosen kinds (off the main thread), adds them to `state` and says how it went:
    /// what Settings › Import and the welcome screen's Import step run. A Firefox profile with a
    /// Primary Password is asked for it on a card over `host`.
    @MainActor
    static func run(_ source: BrowserSource, profile: BrowserProfile, kinds: Set<ImportKind>, into state: BrowserState,
                    target chosenTarget: Target? = nil, host: Prompt.Host = .browser) async -> ImportOutcome {
        let target = chosenTarget ?? Target(state)
        var bundle = await Task.detached(priority: .userInitiated) { read(source, profile: profile, kinds: kinds) }.value
        var wrong = false
        while case .locked? = bundle.problems[.passwords] {
            guard let password = await askPrimaryPassword(source, host: host, browser: state, wrong: wrong) else { break }
            let again = await Task.detached(priority: .userInitiated) {
                read(source, profile: profile, kinds: [.passwords], primaryPassword: password)
            }.value
            bundle.logins = again.logins
            bundle.problems[.passwords] = again.problems[.passwords]
            wrong = true
        }
        return await finish(bundle, source: source, chosen: kinds, into: state, target: target)
    }

    /// Imports a file another browser exported (Safari's ZIP, a CSV, HTML or JSON).
    @MainActor
    static func runExport(_ file: URL, into state: BrowserState, target chosenTarget: Target? = nil) async -> ImportOutcome {
        let target = chosenTarget ?? Target(state)
        let read = await Task.detached(priority: .userInitiated) { () -> Result<ImportBundle, ImportProblem> in
            do { return .success(try readExport(file)) } catch { return .failure(ImportProblem(error)) }
        }.value
        switch read {
        case .failure(.noAccess):
            return .failed("macOS kept Tuff out of “\(file.lastPathComponent)”.", needsAccess: false)
        case .failure(.unreadable(let why)):
            return .failed(why, needsAccess: false)
        case .failure:
            return .failed("Couldn’t read “\(file.lastPathComponent)”.", needsAccess: false)
        case .success(let bundle):
            let found = bundle.history != nil || bundle.bookmarks != nil || bundle.logins != nil || bundle.autofill != nil || bundle.cookies != nil
            guard found else {
                return .failed("“\(file.lastPathComponent)” has nothing Tuff can import. Choose Safari’s export (a ZIP), a passwords CSV, or a bookmarks HTML file.", needsAccess: false)
            }
            return await finish(bundle, source: nil, chosen: [], into: state, target: target)
        }
    }

    @MainActor
    private static func finish(_ bundle: ImportBundle, source: BrowserSource?, chosen: Set<ImportKind>, into state: BrowserState, target: Target) async -> ImportOutcome {
        guard var summary = apply(bundle, to: state, target: target) else {
            return .failed(destinationGone, needsAccess: false)
        }
        if let cookies = bundle.cookies, !cookies.isEmpty {
            guard let added = await applyCookies(cookies, to: target, in: state) else {
                return .failed(destinationGone, needsAccess: false)
            }
            summary.cookies = added
        }
        guard let source else { return .done(summary.text) }
        return outcome(of: bundle, summary: summary, source: source, chosen: chosen)
    }

    @MainActor
    private static func askPrimaryPassword(_ source: BrowserSource, host: Prompt.Host, browser: BrowserState, wrong: Bool) async -> String? {
        var prompt = Prompt(
            host: host,
            icon: source.appURL != nil ? source.icon : nil,
            symbol: "lock.fill",
            title: wrong ? "That isn’t \(source.name)’s Primary Password" : "\(source.name) has a Primary Password",
            message: wrong
                ? "Try again, or skip passwords: everything else is imported either way."
                : "Enter it to import your saved passwords. Tuff uses it only to read them, and doesn’t keep it.",
            confirmTitle: "Unlock"
        )
        prompt.cancelTitle = "Skip Passwords"
        prompt.fields = [Prompt.Field(placeholder: "Primary Password", secure: true)]
        if host == .browser { prompt.browser = browser }
        let result = await PromptPresenter.ask(prompt)
        guard result.confirmed, let password = result.fields.first, !password.isEmpty else { return nil }
        return password
    }

    static func outcome(of bundle: ImportBundle, summary: ImportSummary, source: BrowserSource, chosen: Set<ImportKind>) -> ImportOutcome {
        let failed = chosen.filter { bundle.problems[$0] != nil }
        if bundle.needsAccess, summary.isEmpty {
            let how = source.engine == .safari
                ? "Turn on Tuff in System Settings › Privacy & Security › Full Disk Access, then try again."
                : "macOS kept Tuff out of \(source.name)’s data. Allow it when asked, or turn on Tuff under Full Disk Access, then try again."
            return .failed(how, needsAccess: true)
        }
        let ordered = ImportKind.allCases.filter { failed.contains($0) }
        // A refused Keychain key is one problem however many kinds needed it.
        let denied = ordered.filter { if case .keychainDenied? = bundle.problems[$0] { true } else { false } }
        var reasons: [String] = ordered.compactMap { kind -> String? in
            switch bundle.problems[kind] {
            case .missing: "\(kind.title): \(source.name) hasn’t saved any yet in this profile."
            case .unreadable(let why): "\(kind.title): \(why)"
            case .noAccess: "\(kind.title): no access."
            case .locked: "Passwords skipped: \(source.name)’s Primary Password wasn’t entered."
            case .keychainDenied, nil: nil
            }
        }
        if !denied.isEmpty {
            let names = ListFormatter.localizedString(byJoining: denied.map { $0.title.lowercased() })
            reasons.append("No \(names): macOS didn’t hand over \(source.name)’s key. Import again and choose Allow when macOS asks for your login password.")
        }
        if !failed.isEmpty, summary.isEmpty {
            return .failed(reasons.joined(separator: " "), needsAccess: false)
        }
        var text = summary.text
        if !reasons.isEmpty { text += " " + reasons.joined(separator: " ") }
        if source.engine == .chromium || source.engine == .firefox, NSRunningApplication.runningApplications(withBundleIdentifier: source.bundleIDs.first ?? "").isEmpty == false {
            text += " \(source.name) is open, so changes from the last few seconds may be missing."
        }
        return .done(text)
    }

    /// System Settings › Privacy & Security › Full Disk Access, which Safari's data needs.
    static func openFullDiskAccess() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: Cookies (Firefox / Zen + Netscape cookies.txt)

    /// Reads non-expired cookies from Firefox / Zen's unencrypted `cookies.sqlite`.
    static func firefoxCookies(_ profileDir: URL) throws -> [ImportedCookie] {
        let file = profileDir.appending(path: "cookies.sqlite")
        guard FileManager.default.fileExists(atPath: file.path) else { throw ImportProblem.missing }
        let db = try SQLiteCopy(file)
        guard db.hasTable("moz_cookies") else { return [] }
        let now = Date()
        var out: [ImportedCookie] = []
        try db.query("SELECT name, value, host, path, expiry, isSecure, isHttpOnly, sameSite FROM moz_cookies") { row in
            let name = row.text(0)
            let value = row.text(1)
            let host = row.text(2)
            let path = row.text(3)
            let expirySeconds = row.double(4)
            let secure = row.int(5) != 0
            let httpOnly = row.int(6) != 0
            let sameSiteRaw = row.int(7)
            guard !name.isEmpty, !host.isEmpty else { return }
            let expires: Date?
            if expirySeconds > 0 {
                // Newer Firefox stores milliseconds (>1e12) or seconds.
                let seconds = expirySeconds > 1_000_000_000_000 ? expirySeconds / 1000 : expirySeconds
                let d = Date(timeIntervalSince1970: seconds)
                if d <= now { return }
                expires = d
            } else {
                expires = nil
            }
            let sameSite: HTTPCookieStringPolicy? = switch sameSiteRaw {
            case 1: .sameSiteLax
            case 2: .sameSiteStrict
            default: nil
            }
            out.append(ImportedCookie(
                name: name, value: value, domain: host, path: path,
                expires: expires, isSecure: secure, isHTTPOnly: httpOnly, sameSite: sameSite
            ))
        }
        return out
    }

    /// Parses a standard Netscape `cookies.txt` file (7 tab-separated columns).
    static func parseNetscapeCookies(_ text: String) -> [ImportedCookie] {
        let now = Date()
        var out: [ImportedCookie] = []
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            let httpOnly = line.hasPrefix("#HttpOnly_")
            let body = httpOnly ? String(line.dropFirst("#HttpOnly_".count)) : line
            if !httpOnly && body.hasPrefix("#") { continue }
            let fields = body.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard fields.count >= 7 else { continue }
            let domain = fields[0].trimmed
            let path = fields[2].trimmed
            let secure = fields[3].uppercased() == "TRUE"
            let expiryVal = Double(fields[4].trimmed) ?? 0
            let name = fields[5]
            let value = fields[6]
            guard !name.isEmpty, !domain.isEmpty else { continue }
            let expires: Date?
            if expiryVal > 0 {
                let d = Date(timeIntervalSince1970: expiryVal)
                if d <= now { continue }
                expires = d
            } else {
                expires = nil
            }
            out.append(ImportedCookie(
                name: name, value: value, domain: domain, path: path.isEmpty ? "/" : path,
                expires: expires, isSecure: secure, isHTTPOnly: httpOnly, sameSite: nil
            ))
        }
        return out
    }

    /// WebKit yields on each write. Stop if the destination goes away between cookies.
    @MainActor
    static func applyCookies(_ cookies: [ImportedCookie], to target: Target, in state: BrowserState) async -> Int? {
        guard target.isAvailable(in: state) else { return nil }
        let store = target.profile.dataStore.httpCookieStore
        var added = 0
        for item in cookies {
            guard let cookie = item.httpCookie else { continue }
            await store.setCookie(cookie)
            guard target.isAvailable(in: state) else { return nil }
            added += 1
        }
        return added
    }
}

// MARK: - SQLite

/// A read-only look at another app's SQLite database, through a private copy (the app may have
/// it open and locked). The copy is deleted with this object.
final class SQLiteCopy {
    struct Row {
        fileprivate let statement: OpaquePointer
        func text(_ column: Int32) -> String {
            sqlite3_column_text(statement, column).map { String(cString: $0) } ?? ""
        }
        func int(_ column: Int32) -> Int { Int(sqlite3_column_int64(statement, column)) }
        func double(_ column: Int32) -> Double { sqlite3_column_double(statement, column) }
        func blob(_ column: Int32) -> Data {
            guard let bytes = sqlite3_column_blob(statement, column) else { return Data() }
            return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, column)))
        }
        func isNull(_ column: Int32) -> Bool { sqlite3_column_type(statement, column) == SQLITE_NULL }
    }

    private var db: OpaquePointer?
    private let folder: URL

    init(_ file: URL) throws {
        let fm = FileManager.default
        folder = fm.temporaryDirectory.appending(path: "TuffImport-\(UUID().uuidString)", directoryHint: .isDirectory)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let copy = folder.appending(path: file.lastPathComponent)
        do {
            try fm.copyItem(at: file, to: copy)
        } catch {
            try? fm.removeItem(at: folder)
            throw ImportProblem(error)
        }
        // Recent changes may still be in the write-ahead log; SQLite folds it in on open.
        let wal = URL(fileURLWithPath: file.path + "-wal")
        if fm.fileExists(atPath: wal.path) { try? fm.copyItem(at: wal, to: URL(fileURLWithPath: copy.path + "-wal")) }
        guard sqlite3_open_v2(copy.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "Couldn’t open \(file.lastPathComponent)."
            sqlite3_close(db)
            db = nil
            try? fm.removeItem(at: folder)
            throw ImportProblem.unreadable(message)
        }
    }

    deinit {
        sqlite3_close(db)
        try? FileManager.default.removeItem(at: folder)
    }

    func query(_ sql: String, _ each: (Row) -> Void) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw ImportProblem.unreadable(db.map { String(cString: sqlite3_errmsg($0)) } ?? "SQLite error")
        }
        defer { sqlite3_finalize(statement) }
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_ROW { each(Row(statement: statement)); continue }
            if step == SQLITE_DONE { break }
            throw ImportProblem.unreadable(db.map { String(cString: sqlite3_errmsg($0)) } ?? "SQLite error")
        }
    }

    /// A table's column names (empty when there is no such table).
    func columns(_ table: String) -> Set<String> {
        var names = Set<String>()
        try? query("PRAGMA table_info('\(table.replacingOccurrences(of: "'", with: "''"))')") { names.insert($0.text(1)) }
        return names
    }

    func hasTable(_ name: String) -> Bool {
        var found = false
        try? query("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = '\(name.replacingOccurrences(of: "'", with: "''"))'") { _ in found = true }
        return found
    }
}
