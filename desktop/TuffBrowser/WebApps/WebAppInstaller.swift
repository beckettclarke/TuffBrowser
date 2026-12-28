import AppKit
import CoreServices
import WebKit

/// Installs pages as web apps, from Tuff (File → Install Page as App…).
///
/// An app is a copy of this Tuff (`Contents/MacOS`, its resources and frameworks; on APFS the
/// copies are clones and take no room) with an Info.plist of its own: its own bundle ID, name
/// and icon, no claim on web links or documents, and its description under `TuffWebApp`
/// (`WebAppConfig`). It is signed ad hoc, so macOS will run it from `~/Applications/Tuff Apps`.
/// When Tuff updates, its apps are made again from the new copy at the next launch (`refreshAll`).
@MainActor
enum WebAppInstaller {
    struct Installed: Identifiable, Equatable {
        let config: WebAppConfig
        let bundle: URL
        var id: String { config.id }
        var icon: NSImage { NSWorkspace.shared.icon(forFile: bundle.path) }
        var isRunning: Bool { !NSRunningApplication.runningApplications(withBundleIdentifier: config.bundleIdentifier).isEmpty }
    }

    enum Failure: LocalizedError {
        case signing(String)
        case noIcon

        var errorDescription: String? {
            switch self {
            case let .signing(output): "Couldn't sign the app: \(output)"
            case .noIcon: "Couldn't make the app's icon."
            }
        }
    }

    /// Where the apps go: their own folder in the user's Applications, which Spotlight and
    /// Launchpad search. Debug builds and test runs keep theirs apart.
    nonisolated static var folder: URL {
        if let test = Paths.testDataDirectory { return test.appendingPathComponent("Applications", isDirectory: true) }
        #if DEBUG
        let name = "Tuff Apps (Debug)"
        #else
        let name = "Tuff Apps"
        #endif
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications", isDirectory: true)
            .appendingPathComponent(name, isDirectory: true)
    }

    /// The apps this Tuff made, by name.
    nonisolated static func installed() -> [Installed] {
        let fm = FileManager.default
        let hostID = Bundle.main.bundleIdentifier
        let dataDir = Paths.appSupport.path
        let items = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return items.filter { $0.pathExtension == "app" }.compactMap { url in
            guard let config = WebAppConfig.read(bundle: url), config.hostBundleID == hostID, config.hostDataDir == dataDir else { return nil }
            return Installed(config: config, bundle: url)
        }
        .sorted { $0.config.name.localizedStandardCompare($1.config.name) == .orderedAscending }
    }

    /// The installed app whose pages include `url` (the narrowest, if several do).
    static func app(for url: URL) -> Installed? {
        installed().filter { $0.config.contains(url) }.max { $0.config.scope.count < $1.config.scope.count }
    }

    /// Tells this Tuff build from another, so apps are made again after an update.
    nonisolated static var hostBuild: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = "\(info["CFBundleShortVersionString"] ?? "")-\(info["CFBundleVersion"] ?? "")"
        let code = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS", isDirectory: true)
        let newest = ((try? FileManager.default.contentsOfDirectory(at: code, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
            .compactMap { try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }
            .max()
        return version + "-" + String(Int(newest?.timeIntervalSince1970 ?? 0))
    }

    // MARK: Installing

    /// Asks about installing the tab's page as an app, and does it.
    static func install(from tab: Tab, in state: BrowserState) async {
        guard !state.isPrivate, !WebAppMode.isActive, let webView = tab.webView, let url = tab.url,
              ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
            state.show(Toast(symbol: "exclamationmark.triangle.fill", text: "Only a website can be installed as an app"))
            return
        }
        let host = url.host ?? url.absoluteString

        var existing = app(for: url)
        if let found = existing {
            let answer = await PromptPresenter.ask(Prompt(
                browser: state,
                icon: found.icon,
                title: "\(found.config.name) is already installed",
                message: "It opens \(host) in a window of its own. Install it again to pick up the site's new name or icon.",
                confirmTitle: "Open",
                alternateTitle: "Install Again"
            ))
            if answer.alternate {
                existing = found
            } else {
                if answer.confirmed { open(found, url: url) }
                return
            }
        }

        let page = await pageInfo(of: webView, url: url) ?? WebAppPageInfo(url: url, title: tab.displayTitle)
        let manifest = await manifest(for: page, in: webView)
        let plan = WebAppPlan.make(page: page, manifest: manifest)
        let icon = await renderIcon(for: plan, favicon: tab.favicon)
        guard let icon, let icns = WebAppIcon.icns(from: icon) else {
            state.show(Toast(symbol: "exclamationmark.triangle.fill", text: Failure.noIcon.localizedDescription))
            return
        }

        let scopeLabel = (plan.scope.host ?? host) + (plan.scope.path == "/" ? "" : plan.scope.path)
        let answer = await PromptPresenter.ask(Prompt(
            browser: state,
            icon: NSImage(cgImage: icon, size: NSSize(width: 128, height: 128)),
            title: "Install \(plan.name) as an app?",
            subtitle: scopeLabel,
            message: "It gets a window and a Dock icon of its own, and you'll find it in Applications. "
                + "You stay signed in: your cookies for \(PublicSuffix.registrableDomain(of: host) ?? host) are copied into it. "
                + "Links to other sites open in Tuff.",
            confirmTitle: "Install",
            fields: [Prompt.Field(placeholder: "Name", text: plan.name)]
        ))
        guard answer.confirmed else { return }
        let name = answer.fields.first?.trimmed.nilIfEmpty ?? plan.name

        let profile = state.profile(containing: tab) ?? state.profiles.first
        var config = WebAppConfig(
            id: existing?.config.id ?? UUID().uuidString,
            name: String(name.prefix(60)),
            startURL: plan.startURL.absoluteString,
            scope: plan.scope.absoluteString,
            themeColor: plan.themeColor,
            manifestURL: plan.manifestURL?.absoluteString,
            hostBundleID: Bundle.main.bundleIdentifier ?? "",
            hostPath: Bundle.main.bundlePath,
            hostDataDir: Paths.appSupport.path,
            hostBuild: hostBuild
        )
        config.profileID = profile?.id.uuidString
        state.show(Toast(symbol: "app.badge", text: "Installing \(config.name)…"))

        if let existing { await quit(existing) }
        if let profile { await seedCookies(from: profile, for: config, site: host) }

        let destination = bundleURL(for: config.name, replacing: existing)
        do {
            try await Task.detached(priority: .userInitiated) {
                try build(config, icns: icns, at: destination)
            }.value
        } catch {
            state.show(Toast(symbol: "exclamationmark.triangle.fill", text: error.localizedDescription))
            return
        }
        if let existing, existing.bundle != destination {
            try? FileManager.default.trashItem(at: existing.bundle, resultingItemURL: nil)
        }
        // Its saved passwords and addresses, before it first opens.
        WebAppPasswords.refreshSnapshots(synchronously: true)
        state.show(Toast(symbol: "checkmark.circle.fill", text: "Installed \(config.name) in Applications"))
        open(Installed(config: config, bundle: destination), url: nil)
    }

    /// Opens the app, on `url` if given (it must be one of its pages).
    static func open(_ app: Installed, url: URL?) {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        if let url {
            NSWorkspace.shared.open([url], withApplicationAt: app.bundle, configuration: configuration)
        } else {
            NSWorkspace.shared.openApplication(at: app.bundle, configuration: configuration)
        }
    }

    /// Asks, then quits the app and removes it with its data. Returns whether it went.
    static func uninstall(_ app: Installed, host: Prompt.Host = .settings) async -> Bool {
        let confirmed = await PromptPresenter.present(Prompt(
            host: host,
            icon: app.icon,
            title: "Uninstall \(app.config.name)?",
            message: "Removes the app from Applications, with its sign-ins, site data and settings. You can still open the site in Tuff.",
            confirmTitle: "Uninstall",
            destructive: true
        ))
        guard confirmed else { return false }
        await quit(app)
        WebAppFiles.remove(app.config, bundle: app.bundle)
        return true
    }

    /// Quits the app if it is running, waiting up to three seconds for it to go.
    private static func quit(_ app: Installed) async {
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: app.config.bundleIdentifier)
        guard !running.isEmpty else { return }
        running.forEach { $0.terminate() }
        for _ in 0..<30 where running.contains(where: { !$0.isTerminated }) {
            try? await Task.sleep(for: .milliseconds(100))
        }
        running.filter { !$0.isTerminated }.forEach { $0.forceTerminate() }
    }

    /// `<name>.app` in the folder, numbered if another app has the name.
    private static func bundleURL(for name: String, replacing existing: Installed?) -> URL {
        let safe = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-").trimmed
        let base = safe.isEmpty ? "Web App" : safe
        var candidate = folder.appendingPathComponent(base + ".app", isDirectory: true)
        var n = 2
        while FileManager.default.fileExists(atPath: candidate.path), candidate.standardizedFileURL != existing?.bundle.standardizedFileURL {
            candidate = folder.appendingPathComponent("\(base) \(n).app", isDirectory: true)
            n += 1
        }
        return candidate
    }

    // MARK: Reading the site

    private static func pageInfo(of webView: WKWebView, url: URL) async -> WebAppPageInfo? {
        guard let json = try? await webView.evaluateJavaScript(WebAppPageInfo.script, in: nil, contentWorld: WebEngine.scriptWorld) as? String
        else { return nil }
        return WebAppPageInfo(json: json, url: url)
    }

    /// The page's manifest: fetched directly, else by the page itself (one that needs the
    /// site's cookies, `crossorigin=use-credentials`).
    private static func manifest(for page: WebAppPageInfo, in webView: WKWebView) async -> WebAppManifest? {
        guard let manifestURL = page.manifestURL else { return nil }
        if let data = await fetch(manifestURL),
           let manifest = WebAppManifest.parse(data, manifestURL: manifestURL, documentURL: page.url) {
            return manifest
        }
        let script = "const r = await fetch(href, {credentials: 'include'}); return r.ok ? await r.text() : null;"
        guard let text = try? await webView.callAsyncJavaScript(
            script, arguments: ["href": manifestURL.absoluteString], in: nil, contentWorld: WebEngine.scriptWorld
        ) as? String else { return nil }
        return WebAppManifest.parse(Data(text.utf8), manifestURL: manifestURL, documentURL: page.url)
    }

    private static func fetch(_ url: URL) async -> Data? {
        var request = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 12)
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) " + WebEngine.userAgentApplicationName,
                         forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: request) else { return nil }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) { return nil }
        return data.count < 10_000_000 ? data : nil
    }

    /// The first of the plan's icons that loads and is big enough, drawn as a Mac icon; else
    /// the tab's favicon, else a letter.
    private static func renderIcon(for plan: WebAppPlan, favicon: NSImage?) async -> CGImage? {
        let background = plan.backgroundColor.map(NSColor.init(hex:)) ?? plan.themeColor.map(NSColor.init(hex:))
        var fallback: (CGImage, Bool)?
        for source in plan.icons.prefix(8) {
            guard let data = await fetch(source.url), let image = NSImage(data: data),
                  let bitmap = WebAppIcon.bitmap(image) else { continue }
            if min(bitmap.width, bitmap.height) >= 120 {
                return WebAppIcon.render(bitmap, fullBleed: source.fullBleed, background: background)
            }
            if fallback == nil || min(bitmap.width, bitmap.height) > min(fallback!.0.width, fallback!.0.height) {
                fallback = (bitmap, source.fullBleed)
            }
        }
        if let (bitmap, fullBleed) = fallback { return WebAppIcon.render(bitmap, fullBleed: fullBleed, background: background) }
        if let favicon, let bitmap = WebAppIcon.bitmap(favicon) {
            return WebAppIcon.render(bitmap, fullBleed: false, background: background)
        }
        return WebAppIcon.letterTile(plan.name, color: plan.themeColor.map(NSColor.init(hex:)))
    }

    /// The profile's cookies for the site, for the app to take in at its next launch
    /// (`WebAppMode.importSeedCookies`): it starts signed in.
    private static func seedCookies(from profile: Profile, for config: WebAppConfig, site host: String) async {
        let site = PublicSuffix.registrableDomain(of: host) ?? host.lowercased()
        let cookies = await profile.dataStore.httpCookieStore.allCookies().filter { cookie in
            let domain = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return domain == site || domain.hasSuffix("." + site)
        }
        guard !cookies.isEmpty, let data = try? JSONEncoder().encode(cookies.map(BackupCookie.init)) else { return }
        try? FileManager.default.createDirectory(at: config.dataDir, withIntermediateDirectories: true)
        try? data.write(to: config.dataDir.appendingPathComponent(WebAppMode.seedCookiesFile), options: .atomic)
    }

    // MARK: Building the bundle

    /// Info.plist keys of Tuff's that an app must not have: it opens no web links, documents or
    /// AppleScript of its own, and draws its icon from `WebApp.icns`.
    nonisolated private static let droppedInfoKeys = [
        "CFBundleURLTypes", "CFBundleDocumentTypes", "UTImportedTypeDeclarations", "UTExportedTypeDeclarations",
        "OSAScriptingDefinition", "NSAppleScriptEnabled", "CFBundleIconName", "CFBundleIcons", "NSServices",
        "NSUserActivityTypes",
    ]

    /// Makes the app's bundle beside the destination, signs it, and puts it in place.
    nonisolated static func build(_ config: WebAppConfig, icns: Data, at destination: URL) throws {
        try copyTuff(to: destination, icon: icns) { info in
            info["CFBundleIdentifier"] = config.bundleIdentifier
            info["CFBundleName"] = config.name
            info["CFBundleDisplayName"] = config.name
            info["NSCameraUsageDescription"] = "\(config.name) wants to use your camera."
            info["NSMicrophoneUsageDescription"] = "\(config.name) wants to use your microphone."
            info["NSLocationUsageDescription"] = "\(config.name) wants to use your location."
            info["NSBluetoothAlwaysUsageDescription"] = "\(config.name) wants to connect to a Bluetooth device."
            info["NSContactsUsageDescription"] = "\(config.name) reads your Me card from Contacts to fill in forms."
            info[WebAppConfig.infoKey] = config.plistValue
        }
    }

    /// A copy of this Tuff as an app of its own, with what `describe` puts in its Info.plist. `icon` nil: Tuff's.
    nonisolated static func copyTuff(to destination: URL, icon: Data?, describe: (inout [String: Any]) -> Void) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let scratch = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination, create: true)
        defer { try? fm.removeItem(at: scratch) }
        let staging = scratch.appendingPathComponent(destination.lastPathComponent, isDirectory: true)

        let host = Bundle.main.bundleURL.appendingPathComponent("Contents", isDirectory: true)
        let contents = staging.appendingPathComponent("Contents", isDirectory: true)
        try fm.createDirectory(at: contents, withIntermediateDirectories: true)
        for folder in ["MacOS", "Frameworks"] {
            let source = host.appendingPathComponent(folder, isDirectory: true)
            if fm.fileExists(atPath: source.path) { try fm.copyItem(at: source, to: contents.appendingPathComponent(folder)) }
        }
        let resources = contents.appendingPathComponent("Resources", isDirectory: true)
        try fm.createDirectory(at: resources, withIntermediateDirectories: true)
        let hostResources = host.appendingPathComponent("Resources", isDirectory: true)
        for item in (try? fm.contentsOfDirectory(at: hostResources, includingPropertiesForKeys: nil)) ?? []
        where icon == nil || item.lastPathComponent != "AppIcon.icns" {
            try fm.copyItem(at: item, to: resources.appendingPathComponent(item.lastPathComponent))
        }
        try icon?.write(to: resources.appendingPathComponent("WebApp.icns"))
        let pkgInfo = host.appendingPathComponent("PkgInfo")
        if fm.fileExists(atPath: pkgInfo.path) { try fm.copyItem(at: pkgInfo, to: contents.appendingPathComponent("PkgInfo")) }

        let hostInfo = try Data(contentsOf: host.appendingPathComponent("Info.plist"))
        guard var info = try PropertyListSerialization.propertyList(from: hostInfo, format: nil) as? [String: Any] else {
            throw CocoaError(.propertyListReadCorrupt)
        }
        droppedInfoKeys.forEach { info.removeValue(forKey: $0) }
        info["CFBundleIconFile"] = icon == nil ? "AppIcon" : "WebApp"
        describe(&info)
        let infoData = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try infoData.write(to: contents.appendingPathComponent("Info.plist"))

        // A Tuff downloaded from the web carries the quarantine flag, and so would its copy:
        // Gatekeeper would then refuse the ad-hoc signed app.
        removeQuarantine(staging)
        try sign(staging)

        if fm.fileExists(atPath: destination.path) {
            _ = try fm.replaceItemAt(destination, withItemAt: staging)
        } else {
            try fm.moveItem(at: staging, to: destination)
        }
        LSRegisterURL(destination as CFURL, true)
    }

    nonisolated private static func removeQuarantine(_ root: URL) {
        let paths = [root.path] + (FileManager.default.enumerator(atPath: root.path)?.compactMap { $0 as? String }
            .map { root.appendingPathComponent($0).path } ?? [])
        for path in paths { removexattr(path, "com.apple.quarantine", XATTR_NOFOLLOW) }
    }

    nonisolated private static func sign(_ bundle: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        process.arguments = ["--force", "--deep", "--sign", "-", bundle.path]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw Failure.signing(String(decoding: output, as: UTF8.self).trimmed)
        }
    }

    // MARK: Keeping apps current

    /// Makes apps again from this Tuff when they came from another build (after an update).
    /// Apps that are running are left until the next launch.
    static func refreshAll() {
        let current = hostBuild
        let hostPath = Bundle.main.bundlePath
        Task.detached(priority: .utility) {
            for app in installed() where app.config.hostBuild != current || app.config.hostPath != hostPath {
                guard NSRunningApplication.runningApplications(withBundleIdentifier: app.config.bundleIdentifier).isEmpty,
                      let icns = try? Data(contentsOf: app.bundle.appendingPathComponent("Contents/Resources/WebApp.icns")) else { continue }
                var config = app.config
                config.hostBuild = current
                config.hostPath = hostPath
                do {
                    try build(config, icns: icns, at: app.bundle)
                } catch {
                    NSLog("Tuff: couldn't update the web app \(config.name): \(error.localizedDescription)")
                }
            }
        }
    }
}
