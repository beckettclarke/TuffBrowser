import AppKit
import WebKit

/// An installed web app, as its bundle's Info.plist (`TuffWebApp`) describes it.
///
/// A web app is a copy of Tuff in `~/Applications/Tuff Apps` with a bundle ID, name and icon of
/// its own (`WebAppInstaller`), so it has its own Dock icon, ⌘Tab entry and notifications. Run
/// from there it opens one page in a bare window (`WebAppMode`). Its cookies and site data are
/// its own, as Safari's web apps' are: macOS keeps WebKit's data per bundle ID.
struct WebAppConfig: Codable, Equatable {
    var id: String
    var name: String
    var startURL: String
    /// Pages under this address belong to the app; links elsewhere open in Tuff.
    var scope: String
    /// `#RRGGBB`, the window's colour until the page has painted.
    var themeColor: String?
    var manifestURL: String?
    /// The Tuff that made it: where links that leave the app go, and whose settings it follows.
    var hostBundleID: String
    var hostPath: String
    /// The host's Application Support folder. The app keeps its own files in `Web Apps/<id>`.
    var hostDataDir: String
    /// The host build the bundle was copied from (`WebAppInstaller.hostBuild`).
    var hostBuild: String
    /// The Tuff profile it was installed from, whose saved addresses and cards it uses
    /// (`WebAppPasswords`). Nil in apps made before it was kept: Tuff's first profile, then.
    var profileID: String?

    static let infoKey = "TuffWebApp"

    var start: URL? { URL(string: startURL) }

    var dataDir: URL {
        URL(fileURLWithPath: hostDataDir, isDirectory: true)
            .appendingPathComponent("Web Apps", isDirectory: true)
            .appendingPathComponent(id, isDirectory: true)
    }

    var bundleIdentifier: String {
        hostBundleID + ".webapp." + id.replacingOccurrences(of: "-", with: "").lowercased()
    }

    func contains(_ url: URL) -> Bool { Self.scope(scope, contains: url) }

    /// The manifest's rule: same origin, and the path starts with the scope's path.
    static func scope(_ scope: String, contains url: URL) -> Bool {
        guard let scopeURL = URL(string: scope), let a = Origin(scopeURL), let b = Origin(url), a == b else { return false }
        let scopePath = URLComponents(url: scopeURL, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? ""
        let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? ""
        return (path.isEmpty ? "/" : path).hasPrefix(scopePath.isEmpty ? "/" : scopePath)
    }

    struct Origin: Equatable {
        let scheme: String
        let host: String
        let port: Int

        init?(_ url: URL) {
            guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
                  let host = url.host?.lowercased(), !host.isEmpty else { return nil }
            self.scheme = scheme
            self.host = host
            port = url.port ?? (scheme == "https" ? 443 : 80)
        }
    }

    // MARK: Info.plist

    var plistValue: [String: Any] {
        guard let data = try? PropertyListEncoder().encode(self),
              let value = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return [:] }
        return value
    }

    init(id: String, name: String, startURL: String, scope: String, themeColor: String?, manifestURL: String?,
         hostBundleID: String, hostPath: String, hostDataDir: String, hostBuild: String) {
        self.id = id
        self.name = name
        self.startURL = startURL
        self.scope = scope
        self.themeColor = themeColor
        self.manifestURL = manifestURL
        self.hostBundleID = hostBundleID
        self.hostPath = hostPath
        self.hostDataDir = hostDataDir
        self.hostBuild = hostBuild
    }

    init?(plistValue: Any?) {
        guard let dict = plistValue as? [String: Any],
              let data = try? PropertyListSerialization.data(fromPropertyList: dict, format: .binary, options: 0),
              let config = try? PropertyListDecoder().decode(Self.self, from: data) else { return nil }
        self = config
    }

    /// The config of the app bundle at `url`, if it is one.
    static func read(bundle url: URL) -> WebAppConfig? {
        let plist = url.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plist),
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return nil }
        return WebAppConfig(plistValue: dict[infoKey])
    }
}

// MARK: - Running as a web app

/// What changes when this process is a web app rather than Tuff itself.
///
/// The app runs Tuff's code with a data folder of its own (`Paths.appSupport` is
/// `<Tuff's folder>/Web Apps/<id>`), so it never writes Tuff's session, history or settings. At
/// launch it takes a copy of Tuff's settings and compiled ad-blocking lists, so it looks and
/// blocks the same. Its window has no sidebar or tabs (`WebAppTitleBar`); a link the user follows
/// out of its pages opens in Tuff, and pop-ups (signing in with another site) open in a card.
enum WebAppMode {
    /// This app's description, or nil in Tuff itself.
    static let current: WebAppConfig? = WebAppConfig(plistValue: Bundle.main.object(forInfoDictionaryKey: WebAppConfig.infoKey))

    static var isActive: Bool { current != nil }

    /// Before anything reads settings or starts the ad blocker (`main`).
    static func prepareProcess() {
        guard let app = current else { return }
        try? FileManager.default.createDirectory(at: app.dataDir, withIntermediateDirectories: true)
        copyHostSettings(app)
        seedContentBlocker(app)
    }

    /// Tuff's settings (`tuff.*` in its defaults), over this app's own. The app has no Settings of
    /// its own, so it follows Tuff's: appearance, ad blocking, zoom, search engine.
    private static func copyHostSettings(_ app: WebAppConfig) {
        guard let host = UserDefaults.standard.persistentDomain(forName: app.hostBundleID) else { return }
        let own = UserDefaults.standard
        for (key, value) in host where key.hasPrefix("tuff.") {
            own.set(value, forKey: key)
        }
    }

    /// A copy of Tuff's compiled ad-blocking lists, when Tuff has newer ones than this app.
    /// Compiling them here instead takes several seconds and fetches every list again. On APFS
    /// the copy is a clone, so it takes no space until one of them changes.
    private static func seedContentBlocker(_ app: WebAppConfig) {
        let fm = FileManager.default
        // The user's own rules go with them: the lists carry their exceptions.
        let rules = URL(fileURLWithPath: app.hostDataDir).appendingPathComponent("my-filters.txt")
        let ownRules = app.dataDir.appendingPathComponent("my-filters.txt")
        if (try? Data(contentsOf: rules)) != (try? Data(contentsOf: ownRules)) {
            try? fm.removeItem(at: ownRules)
            try? fm.copyItem(at: rules, to: ownRules)
        }
        let source = URL(fileURLWithPath: app.hostDataDir).appendingPathComponent("ContentBlocker", isDirectory: true)
        let target = app.dataDir.appendingPathComponent("ContentBlocker", isDirectory: true)
        // The newest of the records of what was compiled: the built-in lists, the regional ones, the user's own.
        func stamp(_ folder: URL) -> Date? {
            ["compiled.json", "regional.json", "my-filters.json"].compactMap {
                (try? folder.appendingPathComponent($0).resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            }.max()
        }
        guard let hostStamp = stamp(source) else { return }
        if let ours = stamp(target), ours >= hostStamp { return }
        let staging = app.dataDir.appendingPathComponent(".ContentBlocker-\(UUID().uuidString)", isDirectory: true)
        do {
            try fm.copyItem(at: source, to: staging)
            if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
            try fm.moveItem(at: staging, to: target)
        } catch {
            try? fm.removeItem(at: staging)
        }
    }

    /// The Tuff this app was made by.
    static var hostURL: URL? {
        guard let app = current else { return nil }
        let path = URL(fileURLWithPath: app.hostPath, isDirectory: true)
        if FileManager.default.fileExists(atPath: path.path) { return path }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: app.hostBundleID)
    }

    /// Opens pages in Tuff (a link out of the app's pages, "Open in Tuff").
    static func openInBrowser(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        guard let host = hostURL else {
            // Tuff is gone: the default browser, then.
            urls.forEach { NSWorkspace.shared.open($0) }
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.open(urls, withApplicationAt: host, configuration: configuration)
    }

    /// Whether `url` belongs in the app window rather than in Tuff.
    static func keeps(_ url: URL) -> Bool {
        guard let app = current else { return true }
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return true }
        return app.contains(url)
    }

    // MARK: Sign-in

    /// Tuff's cookies for the app's site, left by the installer so the app starts signed in.
    static let seedCookiesFile = "seed-cookies.json"

    /// Puts the installer's cookies into the app's store, once. Before the first page loads.
    @MainActor
    static func importSeedCookies() async {
        let file = Paths.appSupport.appendingPathComponent(seedCookiesFile)
        guard let data = try? Data(contentsOf: file) else { return }
        try? FileManager.default.removeItem(at: file)
        guard let cookies = try? JSONDecoder().decode([BackupCookie].self, from: data) else { return }
        let store = DataStores.website.httpCookieStore
        for cookie in cookies.compactMap(\.httpCookie) { await store.setCookie(cookie) }
    }

    // MARK: Dock badge

    /// `navigator.setAppBadge` (`WebAppBadge`): a count, a dot for no count, nothing for 0.
    @MainActor
    static func setBadge(_ value: Int?) {
        let label: String? = switch value {
        case nil: nil
        case let n? where n < 0: "•"
        case 0: nil
        case let n?: n > 9999 ? "9999+" : String(n)
        }
        NSApp.dockTile.badgeLabel = label
    }

    // MARK: Uninstalling

    /// "Uninstall <App>…" in the app's own menu: asks, wipes the app's data and bundle, and quits.
    @MainActor
    static func uninstallSelf() async {
        guard let app = current else { return }
        let confirmed = await PromptPresenter.present(Prompt(
            icon: NSApp.applicationIconImage,
            title: "Uninstall \(app.name)?",
            message: "Removes the app and everything it keeps: its sign-ins, site data and settings. "
                + "You can still open the site in Tuff.",
            confirmTitle: "Uninstall",
            destructive: true
        ))
        guard confirmed else { return }
        await DataStores.website.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
        WebAppFiles.remove(app, bundle: Bundle.main.bundleURL)
        // Not `terminate`: quitting writes the app's state back into the folder just removed.
        exit(0)
    }
}

/// Where a web app's files are, for removing them (from Tuff's Settings, or the app itself).
enum WebAppFiles {
    static func remove(_ app: WebAppConfig, bundle: URL) {
        let fm = FileManager.default
        if fm.fileExists(atPath: bundle.path) {
            if (try? fm.trashItem(at: bundle, resultingItemURL: nil)) == nil { try? fm.removeItem(at: bundle) }
        }
        try? fm.removeItem(at: app.dataDir)
        removeLibraryData(of: app.bundleIdentifier)
    }

    /// What macOS and WebKit keep for a copy of Tuff by its bundle ID.
    static func removeLibraryData(of id: String) {
        let fm = FileManager.default
        // macOS writes settings it still has in memory back to the file.
        UserDefaults.standard.removePersistentDomain(forName: id)
        let library = fm.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        for path in ["WebKit/\(id)", "HTTPStorages/\(id)", "HTTPStorages/\(id).binarycookies", "Caches/\(id)",
                     "Saved Application State/\(id).savedState", "Preferences/\(id).plist"] {
            try? fm.removeItem(at: library.appendingPathComponent(path))
        }
        UserDefaults.standard.removePersistentDomain(forName: id)
    }
}
