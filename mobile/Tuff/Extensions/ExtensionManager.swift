import Observation
import UIKit
import WebKit

/// Chrome's and Firefox's extensions, run by WebKit's `WKWebExtensionController`. As on the Mac (whose manager this one
/// follows), WebKit does most of it, `ExtensionCompat` adds the API calls WebKit lacks to the extension's own files, and
/// `ExtensionAPIBridge` answers those.
///
/// The class isn't on the main actor, since the shared code reads it from plain functions, but all of it runs there.
@Observable
final class ExtensionManager: ExtensionPackages {
    static let shared = ExtensionManager()

    fileprivate(set) var records: [ExtensionRecord] = []
    /// Counts what changes about extensions' buttons (icon, badge, whether they're on), so what shows them looks again.
    fileprivate(set) var revision = 0
    /// What an install is doing, e.g. "Downloading…".
    var status: String?

    @ObservationIgnored let controller: WKWebExtensionController
    @ObservationIgnored fileprivate(set) var contexts: [String: WKWebExtensionContext] = [:]
    /// Why an extension last started, for `runtime.onInstalled`.
    @ObservationIgnored var installReasons: [String: [String: Any]] = [:]
    @ObservationIgnored fileprivate var loading: Set<String> = []
    /// Their backgrounds wait until the first page has loaded.
    @ObservationIgnored fileprivate var waitingBackgrounds: Set<String> = []
    @ObservationIgnored fileprivate var firstPageFinished = false
    @ObservationIgnored fileprivate var socketRelays: [String: SocketRelay] = [:]
    @ObservationIgnored fileprivate var icons: [String: UIImage] = [:]
    /// The popup on screen.
    @ObservationIgnored weak var popup: UIViewController?
    @ObservationIgnored private(set) var popupExtensionID: String?
    @ObservationIgnored fileprivate var popupColor: NSKeyValueObservation?

    /// The browser extensions see. Nil until they're started.
    @ObservationIgnored weak var browser: Browser?
    @ObservationIgnored let window = ExtensionWindow(isPrivate: false)
    @ObservationIgnored let privateWindow = ExtensionWindow(isPrivate: true)
    @ObservationIgnored fileprivate var privateWindowIsOpen = false

    private let recordsFile = Paths.appSupport.appendingPathComponent("extensions.json")
    let folder = Paths.appSupport.appendingPathComponent("Extensions", isDirectory: true)

    private override init() {
        WKWebExtension.MatchPattern.registerCustomURLScheme("chrome-extension")
        let testing = NSClassFromString("XCTestCase") != nil
        let configuration = testing ? WKWebExtensionController.Configuration.nonPersistent() : .default()
        configuration.defaultWebsiteDataStore = testing ? .nonPersistent() : .default()
        // Extensions' own pages say what browser they're in, as pages do: some (Bitwarden) don't start without knowing.
        // Chrome, not Safari: in Safari, Bitwarden waits on the Mac app Safari's extensions come in, over and over
        // without a pause when nothing answers, and none of its pages ever opens.
        let pages = WKWebViewConfiguration()
        pages.applicationNameForUserAgent = "Chrome/\(BrowserVersions.chromeMajorVersion()).0.0.0 Safari/537.36"
        pages.allowsInlineMediaPlayback = true
        configuration.webViewConfiguration = pages
        controller = WKWebExtensionController(configuration: configuration)
        super.init()
        controller.delegate = self
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(grantedPermissionsWereRemoved(_:)),
            name: WKWebExtensionContext.grantedPermissionsWereRemovedNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(grantedPermissionMatchPatternsWereRemoved(_:)),
            name: WKWebExtensionContext.grantedPermissionMatchPatternsWereRemovedNotification,
            object: nil
        )
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    // MARK: What shared code asks (`shared/HostContract.swift`)

    func trace(_ message: @autoclosure () -> String) { tracer?(message()) }
    /// What extensions ask of Tuff, for tests.
    @ObservationIgnored var tracer: ((String) -> Void)?

    func context(forPage url: URL?) -> WKWebExtensionContext? {
        guard let url, Self.isExtensionPage(url) else { return nil }
        return controller.extensionContext(for: url)
    }

    /// The extension a page belongs to, running or not.
    func record(ofPage url: URL) -> ExtensionRecord? { Self.isExtensionPage(url) ? url.host().flatMap(record) : nil }

    /// Who a page is from, for people: its site, or its extension.
    func owner(of url: URL) -> String { record(ofPage: url)?.name ?? url.displayHost }

    func ensureBackgroundLoaded(_ id: String) {
        guard waitingBackgrounds.remove(id) != nil else { return }
        loadBackground(id)
    }

    fileprivate func loadBackground(_ id: String) {
        guard let context = contexts[id], context.webExtension.hasBackgroundContent else { return }
        Task {
            do { try await context.loadBackgroundContent() } catch { self.trace("background of \(id) failed: \(error.localizedDescription)") }
        }
    }

    func restartAfterFailedWorker(id: String) {
        trace("restarting \(id): its background failed to start")
        MainActor.assumeIsolated { reload(id: id) }
    }

    static func extensionPageConfiguration(_ base: WKWebViewConfiguration, store: WKWebsiteDataStore? = nil) -> WKWebViewConfiguration {
        let configuration = (base.copy() as? WKWebViewConfiguration) ?? base
        if let store { configuration.websiteDataStore = store }
        return configuration
    }

    /// iOS puts a page that's in no window to sleep, so it goes in Tuff's, behind everything.
    static func keepAwake(_ hidden: WKWebView) {
        MainActor.assumeIsolated {
            hidden.isUserInteractionEnabled = false
            hidden.accessibilityElementsHidden = true
            UIApplication.shared.mainWindow?.insertSubview(hidden, at: 0)
        }
    }

    func record(store: String, id: String) -> ExtensionRecord? {
        let installed = records.filter { $0.lastError == nil }
        return switch store {
        case "chrome": installed.first { $0.source == .chrome && ($0.storeID == id || $0.id == id) }
        // A Chromium extension's ID comes from its key, so the same one has the same ID in both stores.
        case "edge": installed.first { ($0.source == .edge || $0.source == .chrome) && $0.id == id }
        case "firefox": installed.first { $0.source == .firefox && $0.storeID == id }
        default: nil
        }
    }

    func setEnabled(_ enabled: Bool, id: String) {
        MainActor.assumeIsolated {
            update(id) { $0.enabled = enabled }
            guard let record = record(id) else { return }
            ExtensionEventPush.shared.emit(enabled ? "management.onEnabled" : "management.onDisabled",
                                           args: [ExtensionAPIBridge.shared.managementInfo(record)])
            if enabled {
                Task { await self.load(record) }
            } else {
                unload(id)
                ExtensionSettings.shared.extensionRemoved(id)
            }
        }
    }

    /// Whether a page of an extension's may be opened by a website: one it says so of (`web_accessible_resources`).
    func isWebAccessible(_ url: URL, from site: URL?) -> Bool {
        guard let context = context(forPage: url) else { return false }
        let path = url.path()
        func matches(_ pattern: String) -> Bool {
            let pattern = pattern.hasPrefix("/") ? pattern : "/" + pattern
            let expression = NSRegularExpression.escapedPattern(for: pattern).replacingOccurrences(of: "\\*", with: ".*")
            return path.range(of: "^\(expression)$", options: .regularExpression) != nil
        }
        return (context.webExtension.manifest["web_accessible_resources"] as? [Any] ?? []).contains { entry in
            if let pattern = entry as? String { return matches(pattern) }
            guard let entry = entry as? [String: Any], (entry["resources"] as? [String] ?? []).contains(where: matches) else { return false }
            return (entry["matches"] as? [String] ?? []).contains { (try? WKWebExtension.MatchPattern(string: $0))?.matches(site) == true }
        }
    }

    /// Extensions are kept out of Incognito altogether.
    func isAllowedInIncognito(_ id: String) -> Bool { false }

    func resourcesDirectory(forID id: String) -> URL? { record(id).map(directory) }

    func record(_ id: String?) -> ExtensionRecord? { records.first { $0.id == id } }

    func directory(for record: ExtensionRecord) -> URL { folder.appendingPathComponent(record.id, isDirectory: true) }

    fileprivate func saveRecords() {
        if let data = try? JSONEncoder().encode(records) { try? data.write(to: recordsFile, options: .atomic) }
    }

    fileprivate func readRecords() {
        if let list = DataFile.loadList(ExtensionRecord.self, from: recordsFile).value { records = list }
    }
}

// MARK: - Starting and stopping

@MainActor
extension ExtensionManager {
    /// Called once the last session's tabs are back.
    func start(_ browser: Browser) {
        guard self.browser == nil else { return }
        self.browser = browser
        readRecords()
        controller.didOpenWindow(window)
        controller.didFocusWindow(window)
        for record in records where record.enabled { Task { await self.load(record) } }
        // In case no page is opened, or none loads.
        Task {
            try? await Task.sleep(for: .seconds(5))
            self.firstPageDidFinish()
        }
        scheduleUpdateCheck()
    }

    /// Extensions' backgrounds start now, so as not to slow the first page down.
    func firstPageDidFinish() {
        guard !firstPageFinished else { return }
        firstPageFinished = true
        let waiting = waitingBackgrounds
        waitingBackgrounds = []
        waiting.forEach(loadBackground)
    }

    func update(_ id: String, _ change: (inout ExtensionRecord) -> Void) {
        guard let index = records.firstIndex(where: { $0.id == id }) else { return }
        var record = records[index]
        change(&record)
        guard record != records[index] else { return }
        records[index] = record
        saveRecords()
    }

    @discardableResult
    func load(_ record: ExtensionRecord, reloaded: Bool = false, firstInstall: Bool = false, checkingUpdate: Bool = false) async -> Error? {
        guard record.enabled else { return nil }
        guard contexts[record.id] == nil, loading.insert(record.id).inserted else { return InstallError.busy }
        defer { loading.remove(record.id) }
        if !firstInstall, !checkingUpdate { installReasons[record.id] = nil }
        do {
            let resources = directory(for: record)
            await Task.detached(priority: .userInitiated) { ExtensionCompat.refresh(extensionAt: resources) }.value
            let webExtension = try await WKWebExtension(resourceBaseURL: resources)
            // Turned off or removed meanwhile.
            if !firstInstall, self.record(record.id)?.enabled != true { return nil }
            let context = WKWebExtensionContext(for: webExtension)
            context.uniqueIdentifier = record.id
            // The same address every time. WebKit would make one up at each launch, and what the extension's pages
            // keep would be out of its reach.
            if let base = Self.baseURL(for: record) { context.baseURL = base }
            #if DEBUG
            context.isInspectable = true
            #endif
            Self.grantPermissions(to: context, webExtension: webExtension, record: record)
            try controller.load(context)
            if checkingUpdate { ExtensionEventPush.shared.forgetSavedSubscriptions(record.id) }
            if firstInstall {
                records.append(record)
                saveRecords()
            }
            contexts[record.id] = context
            ExtensionSyncStorage.shared.extensionLoaded(record.id, manifest: webExtension.manifest)
            ExtensionEventPush.shared.extensionLoaded(record.id, context: context)
            ExtensionWorkerRecovery.shared.extensionLoaded(record.id, context: context)
            ExtensionMenus.shared.extensionLoaded(record.id, manifest: webExtension.manifest)
            ExtensionTTS.shared.extensionLoaded(record.id, manifest: webExtension.manifest)
            ExtensionExternalMessaging.shared.extensionLoaded(record.id, manifest: webExtension.manifest)
            ExtensionContentScripts.shared.extensionLoaded(record.id, manifest: webExtension.manifest, resources: resources)
            // It's what hears of a notification the user taps.
            if context.currentPermissions.contains(.init(rawValue: "notifications")) { _ = ExtensionNotifications.shared }
            update(record.id) {
                $0.name = webExtension.displayName ?? $0.name
                $0.version = webExtension.version ?? $0.version
                $0.versionName = webExtension.displayVersion.flatMap { $0 == webExtension.version ? nil : $0 }
                $0.lastError = nil
            }
            // Its pages that were open, or came back with the last session before it was running.
            for tab in browser?.allTabs ?? [] where tab.url?.host() == record.id { tab.extensionStarted() }
            if webExtension.hasBackgroundContent {
                if checkingUpdate {
                    try await ExtensionReplacement.checkBackground(context)
                } else if firstPageFinished || reloaded || firstInstall {
                    loadBackground(record.id)
                } else {
                    waitingBackgrounds.insert(record.id)
                }
            }
            update(record.id) { Self.pruneOptionalGrants(of: webExtension, in: &$0) }
            revision += 1
            if !context.commands.isEmpty { UIMenuSystem.main.setNeedsRebuild() }
            return nil
        } catch {
            trace("failed to load \(record.name): \(error) \(contexts[record.id]?.errors ?? [])")
            update(record.id) { $0.lastError = error.localizedDescription }
            return error
        }
    }

    func unload(_ id: String) {
        guard let context = contexts.removeValue(forKey: id) else { return }
        ExtensionEventPush.shared.emit("runtime.onSuspend", args: [], to: id)
        socketRelays.removeValue(forKey: id)?.stop()
        waitingBackgrounds.remove(id)
        ExtensionClickAccess.shared.extensionUnloaded(id)
        ExtensionContentScripts.shared.extensionUnloaded(id)
        ExtensionExternalMessaging.shared.extensionUnloaded(id)
        ExtensionPageRedirects.shared.extensionUnloaded(id)
        ExtensionTabRules.shared.extensionUnloaded(id)
        ExtensionProxyRelay.shared.extensionUnloaded(id)
        ExtensionPasswordRequests.shared.extensionUnloaded(id)
        ExtensionDebugger.shared.extensionUnloaded(id)
        ExtensionOffscreen.shared.extensionUnloaded(id)
        ExtensionEventPush.shared.extensionUnloaded(id)
        ExtensionWorkerRecovery.shared.extensionUnloaded(id)
        ExtensionAPIBridge.shared.extensionUnloaded(id)
        if popupExtensionID == id { closePopup() }
        ExtensionSidePanel.shared.extensionUnloaded(id)
        // They'd go on running the old code.
        for tab in browser?.allTabs ?? [] where tab.url?.host() == id { tab.extensionStopped() }
        let hadCommands = !context.commands.isEmpty
        try? controller.unload(context)
        revision += 1
        if hadCommands { UIMenuSystem.main.setNeedsRebuild() }
    }

    func reload(id: String) {
        guard let record = record(id), record.enabled else { return }
        unload(id)
        icons[id] = nil
        Task {
            // WebKit takes a moment to end the old one's process, which could otherwise answer for the new one.
            try? await Task.sleep(for: .milliseconds(500))
            guard let current = self.record(id), current.enabled, self.contexts[id] == nil else { return }
            await self.load(current, reloaded: true)
        }
    }

    /// Keeps a choice from the extension's page in Settings, and starts it again with that.
    func changeAccess(id: String, _ change: (inout ExtensionRecord) -> Void) {
        update(id, change)
        revision += 1
        reload(id: id)
    }

    func uninstall(id: String) {
        guard let record = record(id) else { return }
        ExtensionEventPush.shared.emit("management.onUninstalled", args: [id])
        unload(id)
        ExtensionEventPush.shared.forgetSavedSubscriptions(id)
        ExtensionMenus.shared.set([], for: id)
        ExtensionPageRedirects.shared.extensionUninstalled(id)
        ExtensionSettings.shared.extensionRemoved(id)
        ExtensionSyncStorage.shared.extensionUninstalled(id, keepingSyncedData: Sync.isSignedIn)
        try? FileManager.default.removeItem(at: directory(for: record))
        icons[id] = nil
        records.removeAll { $0.id == id }
        saveRecords()
        for tab in browser?.allTabs ?? [] where tab.url?.host() == id { browser?.close(tab) }
    }

    func confirmUninstall(id: String) async -> Bool {
        guard let record = record(id) else { return true }
        guard await PromptPresenter.present(Prompt(
            icon: icon(for: record), symbol: "puzzlepiece.extension.fill", title: "Remove “\(record.name)”?",
            message: "What it saved on this device goes too.", confirmTitle: "Remove", destructive: true)) else { return false }
        uninstall(id: id)
        browser?.tell("trash", "Removed \(record.name)")
        return true
    }

    /// Puts an extension in the place of another in the list, which is the order of their buttons.
    func move(from source: IndexSet, to destination: Int) {
        records.move(fromOffsets: source, toOffset: destination)
        saveRecords()
        revision += 1
    }

    func icon(for record: ExtensionRecord) -> UIImage? {
        if let icon = icons[record.id] { return icon }
        let folder = directory(for: record)
        let icon = contexts[record.id]?.webExtension.icon(for: CGSize(width: 64, height: 64))
            ?? (try? Self.readManifest(in: folder)).flatMap { Self.manifestIcon($0, in: folder) }
        icons[record.id] = icon
        return icon
    }

    /// The extension's own picture of itself, around 64 pixels if it has one.
    static func manifestIcon(_ manifest: [String: Any], in folder: URL) -> UIImage? {
        let icons = (manifest["icons"] as? [String: Any] ?? [:]).compactMap { key, value -> (size: Int, path: String)? in
            guard let size = Int(key), let path = value as? String else { return nil }
            return (size, path)
        }.sorted { $0.size < $1.size }
        guard let pick = icons.first(where: { $0.size >= 64 }) ?? icons.last else { return nil }
        let base = folder.standardizedFileURL
        let file = base.appendingPathComponent(pick.path.hasPrefix("/") ? String(pick.path.dropFirst()) : pick.path).standardizedFileURL
        guard file.path.hasPrefix(base.path + "/") else { return nil }
        return UIImage(contentsOfFile: file.path)
    }
}

// MARK: - Installing

@MainActor
extension ExtensionManager {
    /// Installs, or updates, and says whether that worked. What went wrong has been explained to the user by then.
    @discardableResult
    func installNow(_ source: InstallSource, confirm: Bool = true) async -> Bool {
        defer { status = nil }
        do {
            try await performInstall(source, confirm: confirm)
            return true
        } catch InstallError.cancelled {
            return false
        } catch {
            status = nil
            await PromptPresenter.present(Prompt(
                symbol: "puzzlepiece.extension.fill", title: "Couldn’t add the extension", message: error.localizedDescription,
                confirmTitle: "OK", cancelTitle: nil))
            return false
        }
    }

    func performInstall(_ source: InstallSource, confirm: Bool) async throws {
        let package: Data, origin: String
        var kind: ExtensionRecord.Source, storeID: String?, id = "", file: URL?
        switch source {
        case .chrome(let chromeID):
            status = "Downloading from the Chrome Web Store…"
            package = try await Self.download(Self.chromeDownloadURL(id: chromeID))
            (kind, storeID, id, origin) = (.chrome, chromeID, chromeID, "the Chrome Web Store")
        case .edge(let edgeID):
            status = "Downloading from Edge Add-ons…"
            package = try await Self.download(Self.edgeDownloadURL(id: edgeID))
            guard CRXSignature.verify(package, id: edgeID) else { throw InstallError.badSignature }
            (kind, storeID, id, origin) = (.edge, edgeID, edgeID, "Edge Add-ons")
        case .firefox(let slug):
            status = "Downloading from Firefox Add-ons…"
            guard let url = Self.firefoxDownloadURL(slug: slug) else { throw InstallError.badResponse }
            package = try await Self.download(url)
            (kind, storeID, id, origin) = (.firefox, slug, Self.generatedID(from: "firefox:" + slug), "Firefox Add-ons")
        case .archive(let archive):
            let scoped = archive.startAccessingSecurityScopedResource()
            defer { if scoped { archive.stopAccessingSecurityScopedResource() } }
            package = try Data(contentsOf: archive)
            kind = archive.pathExtension.lowercased() == "xpi" ? .firefox : .chrome
            (file, origin) = (archive, "a file")
        case .folder:
            // Nothing on iOS gives Tuff a folder to keep reading from.
            throw InstallError.badArchive
        }

        status = "Unpacking…"
        guard let zip = Self.zipPayload(of: package) else { throw InstallError.badArchive }
        let manager = FileManager.default
        let staging = manager.temporaryDirectory.appendingPathComponent("extension-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: staging) }
        do { try await Task.detached(priority: .userInitiated) { try ZipArchive.unpack(zip, to: staging) }.value } catch {
            throw error is ZipArchive.Failure ? InstallError.badArchive : error
        }
        var root = staging
        // All of it may be in one folder.
        if !manager.fileExists(atPath: root.appendingPathComponent("manifest.json").path),
           let only = try? manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).filter(\.hasDirectoryPath), only.count == 1 {
            root = only[0]
        }
        let manifest = try Self.readManifest(in: root)
        if manifest["theme"] != nil { throw InstallError.theme }
        if let file {
            if kind == .chrome, Self.isGeckoManifest(manifest) { kind = .firefox }
            // Not the whole path, as on the Mac: the system copies a picked file somewhere new each time.
            id = Self.localArchiveID(manifest: manifest, file: URL(fileURLWithPath: "/" + Self.rawName(manifest) + "/" + file.pathExtension))
        }

        status = nil
        let name = Self.rawName(manifest), icon = Self.manifestIcon(manifest, in: root)
        if let existing = record(id) {
            let added = Self.addedGrants(previous: existing, previousManifest: try? Self.readManifest(in: directory(for: existing)), newManifest: manifest)
            if !added.permissions.isEmpty || !added.hosts.isEmpty {
                guard await PromptPresenter.present(Prompt(
                    icon: icon, symbol: "puzzlepiece.extension.fill", title: "Let “\(name)” do more?",
                    message: "Its update asks for permissions it didn’t have.", items: Self.permissionSummary(["permissions": added.permissions, "host_permissions": added.hosts]),
                    confirmTitle: "Update")) else { throw InstallError.cancelled }
            }
        } else if confirm {
            let permissions = manifest["permissions"] as? [Any] ?? []
            // It would install and open, and do nothing: better said now.
            let blocksRequests = permissions.contains { $0 as? String == "webRequestBlocking" }
            guard await PromptPresenter.present(Prompt(
                icon: icon, symbol: "puzzlepiece.extension.fill", title: "Add “\(name)”?",
                message: "From \(origin). It can:", items: Self.permissionSummary(manifest),
                note: blocksRequests ? "It blocks requests in a way iOS doesn’t allow, so that part of it won’t work." : nil,
                confirmTitle: "Add")) else { throw InstallError.cancelled }
        }

        let unpacked = root
        await Task.detached(priority: .userInitiated) { ExtensionCompat.patch(extensionAt: unpacked) }.value
        let grants = Self.manifestGrants(from: manifest)
        try await finishInstall(ExtensionRecord(
            id: id, source: kind, storeID: storeID, name: name, version: manifest["version"] as? String ?? "", enabled: true,
            grantedPermissions: grants.permissions, grantedHosts: grants.hosts), from: root)
    }

    /// Puts the unpacked extension in its place and starts it. If a new version won't start, the old one is put back.
    private func finishInstall(_ new: ExtensionRecord, from root: URL) async throws {
        let id = new.id, existing = record(id)
        guard !loading.contains(id) else { throw InstallError.busy }
        let destination = directory(for: new)
        guard let existing else {
            // Left from one that was never listed.
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: root, to: destination)
            installReasons[id] = ["reason": "install"]
            if let error = await load(new, firstInstall: true) {
                if record(id) == nil { try? FileManager.default.removeItem(at: destination) }
                throw error
            }
            // WebKit doesn't tell a newly added extension that it was installed.
            ExtensionEventPush.shared.emitWhenListening("runtime.onInstalled", args: [["reason": "install"]], to: id)
            if let record = record(id) {
                ExtensionEventPush.shared.emit("management.onInstalled", args: [ExtensionAPIBridge.shared.managementInfo(record)])
                browser?.tell("puzzlepiece.extension.fill", "Added \(record.name)")
            }
            return
        }

        // One that's turned off isn't started below. See that the new one can be read at least.
        if !existing.enabled { _ = try await WKWebExtension(resourceBaseURL: root) }
        let subscriptions = ExtensionEventPush.shared.savedEvents(for: id)
        if contexts[id] != nil {
            unload(id)
            try? await Task.sleep(for: .milliseconds(500))
        }
        guard record(id) != nil else { throw InstallError.cancelled }
        let replacement = try ExtensionReplacement(destination: destination, candidate: root)
        icons[id] = nil
        let updated = Self.preservingState(of: record(id), into: new)
        update(id) { $0 = updated }
        var reason: [String: Any] = ["reason": "update"]
        if !existing.version.isEmpty { reason["previousVersion"] = existing.version }
        installReasons[id] = reason
        // The new version makes its own.
        let menus = ExtensionMenus.shared.items(of: id)
        ExtensionMenus.shared.set([], for: id)
        if let error = await load(updated, reloaded: true, checkingUpdate: true) {
            unload(id)
            guard record(id) != nil else {
                replacement.commit()
                throw InstallError.cancelled
            }
            try replacement.rollBack()
            ExtensionEventPush.shared.restoreSavedEvents(subscriptions, for: id)
            ExtensionMenus.shared.set(menus, for: id)
            icons[id] = nil
            update(id) { $0 = Self.preservingState(of: $0, into: existing) }
            try? await Task.sleep(for: .milliseconds(500))
            if let record = record(id) { await load(record, reloaded: true) }
            throw InstallError.rolledBack(existing.shownVersion, error.localizedDescription)
        }
        replacement.commit()
        ExtensionEventPush.shared.emitWhenListening("runtime.onInstalled", args: [reason], to: id)
    }
}

// MARK: - Buttons

/// An extension's button, as it is for the showing tab.
struct ExtensionButton: Identifiable, Equatable {
    let id: String
    let name: String
    let icon: UIImage?
    let badge: String
    let badgeColor: UIColor?
    let badgeTextColor: UIColor?
    let isEnabled: Bool
}

@MainActor
extension ExtensionManager {
    /// Whether any enabled extension is explicitly approved for Incognito tabs.
    var hasIncognitoExtensions: Bool {
        records.contains { $0.enabled && $0.allowIncognito == true }
    }

    func buttons(for tab: WebTab?) -> [ExtensionButton] {
        _ = revision
        return records.compactMap { record in
            guard record.enabled, let context = contexts[record.id], tab?.isPrivate != true || record.allowIncognito == true else { return nil }
            let manifest = context.webExtension.manifest
            guard ["action", "browser_action", "page_action"].contains(where: { manifest[$0] != nil })
                    || ExtensionSidePanel.shared.hasPanel(record.id) else { return nil }
            let action = context.action(for: tab?.extensionTab), size = CGSize(width: 24, height: 24)
            let colors = ExtensionBadgeColors.shared.colors(for: record.id, tabID: tab?.id)
            let label = action?.label ?? ""
            return ExtensionButton(
                id: record.id, name: label.isEmpty ? record.name : label,
                icon: action?.icon(for: size) ?? context.webExtension.actionIcon(for: size) ?? icon(for: record),
                badge: action?.badgeText ?? "", badgeColor: colors.background, badgeTextColor: colors.text,
                isEnabled: action?.isEnabled ?? true)
        }
    }

    /// What tapping an extension's button does.
    func performAction(id: String) {
        guard let context = contexts[id], let browser else { return }
        let tab = browser.selectedTab
        guard tab?.isPrivate != true || context.hasAccessToPrivateData else { return }
        gaveAccess(to: context, on: tab)
        trace("performAction \(id)")
        if ExtensionSidePanel.shared.opensFromButton(id) { return ExtensionSidePanel.shared.toggle(id) }
        context.performAction(for: tab?.extensionTab)
    }

    /// The commands extensions have (`commands`), for the menu bar and the keyboard: each extension's under its name. Two
    /// may want the same keys; the first gets them, and `taken` are Tuff's.
    func commandMenus(taken: Set<[String]>, action: Selector) -> [UIMenu] {
        var taken = taken
        return records.compactMap { record in
            guard let context = contexts[record.id] else { return nil }
            let names = context.webExtension.manifest["commands"] as? [String: [String: Any]] ?? [:]
            let commands = context.commands.map { command -> UIMenuElement in
                let isButton = Self.buttonCommands.contains(command.id)
                let title = isButton || command.title.isEmpty ? (names[command.id]?["description"] as? String ?? "Open") : command.title
                guard let key = command.activationKey?.lowercased(), !key.isEmpty, taken.insert([key, "\(command.modifierFlags.rawValue)"]).inserted else {
                    return UICommand(title: title, action: action, propertyList: [record.id, command.id])
                }
                let item = UIKeyCommand(title: title, action: action, input: key, modifierFlags: command.modifierFlags, propertyList: [record.id, command.id])
                item.wantsPriorityOverSystemBehavior = true
                return item
            }
            return commands.isEmpty ? nil : UIMenu(title: record.name, children: commands)
        }
    }

    private static let buttonCommands: Set = ["_execute_action", "_execute_browser_action", "_execute_page_action"]

    func performCommand(_ name: String, of id: String) {
        guard let context = contexts[id], let command = context.commands.first(where: { $0.id == name }) else { return }
        let tab = browser?.selectedTab
        guard tab?.isPrivate != true || context.hasAccessToPrivateData else { return }
        if Self.buttonCommands.contains(name) { return performAction(id: id) }
        gaveAccess(to: context, on: tab)
        if name == "_execute_sidebar_action" { return ExtensionSidePanel.shared.toggle(id) }
        context.performCommand(command)
    }

    func usedMenu(of id: String, on tab: WebTab) {
        if let context = contexts[id] { gaveAccess(to: context, on: tab) }
    }

    /// The user turned to the extension on this page, which gives it the page if it only has it when asked.
    private func gaveAccess(to context: WKWebExtensionContext, on tab: WebTab?) {
        guard let tab, let record = record(context.uniqueIdentifier) else { return }
        ExtensionClickAccess.shared.invoked(context, record: record, tabID: tab.id, url: tab.url, isPrivate: tab.isPrivate)
        context.userGesturePerformed(in: tab.extensionTab)
    }

    /// The menu of an extension's button: what the extension puts in it, then Tuff's own.
    func menu(id: String) -> [UIMenuElement] {
        guard let context = contexts[id], let record = record(id), let browser else { return [] }
        var groups: [[UIMenuElement]] = []
        if let tab = browser.selectedTab?.extensionTab {
            groups = [context.action(for: tab)?.menuItems ?? [], context.menuItems(for: tab)]
            // WebKit shows the ones for every place itself.
            let known = Set(groups.joined().map(\.title))
            if let page = browser.selectedTab {
                groups.append(ExtensionMenus.shared.elements(of: id, for: .init(context: "page"), in: page).filter { !known.contains($0.title) || $0.title.isEmpty })
            }
        }
        var own: [UIMenuElement] = []
        let panel = ExtensionSidePanel.shared
        if panel.hasPanel(id) {
            let isOpen = panel.openID == id && panel.page != nil
            own.append(UIAction(title: isOpen ? "Close Side Panel" : "Open Side Panel", image: UIImage(systemName: "sidebar.right")) { [weak self] _ in
                browser.closePanel()
                if let self, let context = self.contexts[id] { self.gaveAccess(to: context, on: browser.selectedTab) }
                panel.toggle(id)
            })
            // Closed, it goes on.
            if AppSettings.shared.panelsKeepWorking, !panel.pages(of: id).isEmpty {
                own.append(UIAction(title: "Quit Side Panel", image: UIImage(systemName: "stop.circle")) { _ in panel.quit(id) })
            }
        }
        if optionsPage(id: id) != nil {
            own.append(UIAction(title: "Options", image: UIImage(systemName: "slider.horizontal.3")) { [weak self] _ in self?.openOptions(id: id) })
        }
        own.append(UIAction(title: "Manage “\(record.name)”", image: UIImage(systemName: "puzzlepiece.extension")) { _ in
            browser.closePanel()
            browser.openSettings(to: .extensions, .extensionDetail(id))
        })
        own.append(UIAction(title: "Remove…", image: UIImage(systemName: "trash"), attributes: .destructive) { [weak self] _ in
            browser.closePanel()
            Task { await self?.confirmUninstall(id: id) }
        })
        return (groups + [own]).filter { !$0.isEmpty }.map { UIMenu(options: .displayInline, children: $0) }
    }

    func optionsPage(id: String) -> URL? { contexts[id]?.optionsPageURL }

    func openOptions(id: String) {
        guard let url = optionsPage(id: id), let browser else { return }
        browser.closePanel()
        browser.showsSettings = false
        browser.showPage(url)
    }

    func closePopup() {
        popupExtensionID = nil
        popupColor = nil
        guard let popup else { return }
        self.popup = nil
        popup.presentingViewController?.dismiss(animated: true)
    }

    fileprivate func present(_ action: WKWebExtension.Action, of id: String) -> Bool {
        guard let controller = action.popupViewController, let presenter = UIApplication.shared.topController else { return false }
        browser?.closePanel()
        popup = controller
        popupExtensionID = id
        // The sheet is of the popup's colour, and its title goes by the app's: black on black over a dark one.
        func match(_ view: WKWebView?) {
            guard let view, let color = view.underPageBackgroundColor else { return }
            let style: UIUserInterfaceStyle = PageColor.brightness(color.resolvedColor(with: view.traitCollection)) < 0.5 ? .dark : .light
            // As a sheet it's in a navigation controller, whose the title is.
            controller.navigationController?.overrideUserInterfaceStyle = style
        }
        popupColor = action.popupWebView?.observe(\.underPageBackgroundColor) { view, _ in MainActor.assumeIsolated { match(view) } }
        // A sheet on a phone; in a wide window, a popover from the button.
        controller.modalPresentationStyle = .popover
        if let popover = controller.popoverPresentationController {
            popover.sourceView = presenter.view
            let bounds = presenter.view.bounds
            popover.sourceRect = CGRect(x: bounds.maxX - 60, y: presenter.view.safeAreaInsets.top + 44, width: 1, height: 1)
            popover.permittedArrowDirections = .up
        }
        // The page menu, say, may still be on its way out.
        if let leaving = presenter.presentedViewController, let coordinator = leaving.transitionCoordinator {
            coordinator.animate(alongsideTransition: nil) { _ in presenter.present(controller, animated: true) { match(action.popupWebView) } }
        } else {
            presenter.present(controller, animated: true) { match(action.popupWebView) }
            match(action.popupWebView)
        }
        fitPopup(action.popupWebView, tries: [0.05, 0.3, 0.6, 1.2, 2.5])
        return true
    }

    /// Popups are made for a window as wide as they like (300 points, say), and a phone's sheet is as wide as the
    /// screen: a narrower one is drawn larger, up to a point, and a wider one smaller. A few looks, since most put
    /// themselves together as they load. A popover takes the page's own size.
    private func fitPopup(_ view: WKWebView?, tries: [Double]) {
        guard let wait = tries.first else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self, weak view] in
            guard let self, let view, let popup, view.isDescendant(of: popup.view) else { return }
            defer { fitPopup(view, tries: Array(tries.dropFirst())) }
            guard popup.navigationController != nil || popup.view.window?.traitCollection.horizontalSizeClass == .compact else { return }
            let measure = """
            (() => {
              const body = document.body;
              if (!body || !body.childElementCount || document.readyState === 'loading') return null;
              const page = document.scrollingElement || document.documentElement;
              const margins = getComputedStyle(body), own = body.getBoundingClientRect().width;
              const width = page.scrollWidth > innerWidth + 4 ? page.scrollWidth : own + parseFloat(margins.marginLeft) * 2;
              return width > 80 ? width / innerWidth : null;
            })()
            """
            view.evaluateJavaScript(measure, in: nil, in: WebEngine.scriptWorld) { [weak view] result in
                guard let view, case .success(let value) = result, let share = value as? Double, share < 0.96 || share > 1.02 else { return }
                view.pageZoom = min(max(view.pageZoom / share, 0.55), 1.65)
            }
        }
    }
}

// MARK: - What happens in the browser

@MainActor
extension ExtensionManager {
    /// Only the browser on screen is extensions' to see.
    private func isSeen(_ browser: Browser?) -> Bool { browser != nil && browser === self.browser }

    /// Tells extensions of tabs that came, went or moved.
    func tabsChanged(in browser: Browser, from old: [WebTab], to new: [WebTab]) {
        guard isSeen(browser) else { return }
        let oldIDs = Set(old.map(ObjectIdentifier.init)), newIDs = Set(new.map(ObjectIdentifier.init))
        for tab in old where !newIDs.contains(ObjectIdentifier(tab)) {
            controller.didCloseTab(tab.extensionTab, windowIsClosing: false)
            ExtensionClickAccess.shared.tabClosed(tab.id)
            ExtensionSidePanel.shared.tabClosed(tab.id)
            ExtensionDebugger.shared.tabClosed(tab)
            ExtensionTabGroups.shared.tabClosed(tab)
        }
        let hasPrivate = new.contains(where: \.isPrivate)
        if hasPrivate, !privateWindowIsOpen {
            privateWindowIsOpen = true
            controller.didOpenWindow(privateWindow)
        } else if !hasPrivate, privateWindowIsOpen {
            privateWindowIsOpen = false
            controller.didCloseWindow(privateWindow)
        }
        for tab in new where !oldIDs.contains(ObjectIdentifier(tab)) { controller.didOpenTab(tab.extensionTab) }
        if old.count == new.count, oldIDs == newIDs, let first = old.indices.first(where: { old[$0] !== new[$0] }) {
            // Taking the one that moved out of both leaves the same list.
            for tab in [old[first], new[first]] where old.filter({ $0 !== tab }).elementsEqual(new.filter { $0 !== tab }, by: ===) {
                let before = old.filter { $0.isPrivate == tab.isPrivate }.firstIndex { $0 === tab } ?? 0
                controller.didMoveTab(tab.extensionTab, from: before, in: nil)
                break
            }
        }
    }

    func selectionChanged(in browser: Browser, from old: WebTab?) {
        guard isSeen(browser), let tab = browser.selectedTab else { return }
        controller.didActivateTab(tab.extensionTab, previousActiveTab: old?.extensionTab)
        controller.didFocusWindow(tab.isPrivate ? privateWindow : window)
        ExtensionSidePanel.shared.selectionChanged()
        revision += 1
    }

    func changed(_ properties: WKWebExtension.TabChangedProperties, of tab: WebTab) {
        guard isSeen(tab.browser), !tab.isPreview else { return }
        if properties.contains(.URL) { ExtensionClickAccess.shared.tabNavigated(tab.id, to: tab.url) }
        controller.didChangeTabProperties(properties, for: tab.extensionTab)
        // Buttons may be different on another page.
        if properties.contains(.URL), tab === tab.browser?.selectedTab { revision += 1 }
    }

    func badgesChanged() { revision += 1 }

    /// An extension put a page in front: nothing of Tuff's may be over it.
    fileprivate func clearTheWay() {
        closePopup()
        browser?.showsSettings = false
    }
}

// MARK: - What WebKit asks

@MainActor
extension ExtensionManager: WKWebExtensionControllerDelegate {
    func webExtensionController(_ controller: WKWebExtensionController, openWindowsFor context: WKWebExtensionContext) -> [any WKWebExtensionWindow] {
        privateWindowIsOpen && context.hasAccessToPrivateData ? [window, privateWindow] : [window]
    }

    func webExtensionController(_ controller: WKWebExtensionController, focusedWindowFor context: WKWebExtensionContext) -> (any WKWebExtensionWindow)? {
        browser?.selectedTab?.isPrivate == true && context.hasAccessToPrivateData ? privateWindow : window
    }

    func webExtensionController(
        _ controller: WKWebExtensionController, openNewTabUsing configuration: WKWebExtension.TabConfiguration,
        for context: WKWebExtensionContext, completionHandler: @escaping ((any WKWebExtensionTab)?, (any Error)?) -> Void
    ) {
        // Not tabs, but calls from `ExtensionCompat`.
        if let url = configuration.url, ExtensionAPIBridge.shared.answer(url, context: context, completion: { completionHandler(nil, $0) }) {
            return
        }
        guard let browser else { return completionHandler(nil, nil) }
        let opener = (configuration.parentTab as? ExtensionTab)?.tab
        let wantsPrivate = (configuration.window as? ExtensionWindow)?.isPrivate ?? opener?.isPrivate ?? false
        let tab = browser.open(configuration.url, forExtensionIn: wantsPrivate && context.hasAccessToPrivateData ? .incognito : .ordinary,
                               after: opener, at: configuration.index == NSNotFound ? nil : configuration.index)
        if configuration.shouldBeActive {
            clearTheWay()
            browser.showPage(tab)
        } else {
            // An extension waits for its page, and nothing else would load it.
            _ = tab.webView
        }
        completionHandler(tab.extensionTab, nil)
    }

    /// There's one window, so another's pages are tabs in it.
    func webExtensionController(
        _ controller: WKWebExtensionController, openNewWindowUsing configuration: WKWebExtension.WindowConfiguration,
        for context: WKWebExtensionContext, completionHandler: @escaping ((any WKWebExtensionWindow)?, (any Error)?) -> Void
    ) {
        guard let browser else { return completionHandler(nil, nil) }
        let inPrivate = configuration.shouldBePrivate
        var tabs = configuration.tabURLs.map { browser.open($0, forExtensionIn: inPrivate ? .incognito : .ordinary) }
        tabs += configuration.tabs.compactMap { ($0 as? ExtensionTab)?.tab }
        for tab in tabs.dropFirst() { _ = tab.webView }
        if let first = tabs.first {
            clearTheWay()
            browser.showPage(first)
        }
        completionHandler(!inPrivate ? window : context.hasAccessToPrivateData ? privateWindow : nil, nil)
    }

    func webExtensionController(_ controller: WKWebExtensionController, openOptionsPageFor context: WKWebExtensionContext,
                                completionHandler: @escaping ((any Error)?) -> Void) {
        clearTheWay()
        openOptions(id: context.uniqueIdentifier)
        completionHandler(nil)
    }

    private func ask(_ context: WKWebExtensionContext, _ items: [Prompt.Item]) async -> Bool {
        await PromptPresenter.present(Prompt(
            icon: context.webExtension.icon(for: CGSize(width: 64, height: 64)), symbol: "puzzlepiece.extension.fill",
            title: "Let “\(context.webExtension.displayName ?? "an extension")” do more?", message: "It’s asking to:", items: items,
            confirmTitle: "Allow", cancelTitle: "Don’t Allow"))
    }

    func recordOptionalPermissions(_ names: [String], for context: WKWebExtensionContext) {
        update(context.uniqueIdentifier) { Self.addOptionalPermissions(names, of: context.webExtension, to: &$0) }
    }

    func recordOptionalHosts(_ patterns: Set<WKWebExtension.MatchPattern>, for context: WKWebExtensionContext) {
        update(context.uniqueIdentifier) { Self.addOptionalHosts(patterns, of: context.webExtension, to: &$0) }
    }

    nonisolated func forgetOptionalPermissions(_ names: [String], id: String) {
        MainActor.assumeIsolated {
            update(id) { Self.removeOptionalPermissions(names, from: &$0) }
        }
    }

    func forgetOptionalHosts(_ patterns: Set<WKWebExtension.MatchPattern>, id: String) {
        update(id) { Self.removeOptionalHosts(patterns, from: &$0) }
    }

    @objc nonisolated private func grantedPermissionsWereRemoved(_ notification: Notification) {
        MainActor.assumeIsolated {
            guard let context = notification.object as? WKWebExtensionContext,
                  contexts[context.uniqueIdentifier] === context,
                  let permissions = notification.userInfo?[WKWebExtensionContext.NotificationUserInfoKey.permissions] as? Set<WKWebExtension.Permission> else { return }
            forgetOptionalPermissions(permissions.map(\.rawValue), id: context.uniqueIdentifier)
        }
    }

    @objc nonisolated private func grantedPermissionMatchPatternsWereRemoved(_ notification: Notification) {
        MainActor.assumeIsolated {
            guard !ExtensionClickAccess.shared.isEndingGrants,
                  let context = notification.object as? WKWebExtensionContext,
                  contexts[context.uniqueIdentifier] === context,
                  let patterns = notification.userInfo?[WKWebExtensionContext.NotificationUserInfoKey.matchPatterns] as? Set<WKWebExtension.MatchPattern> else { return }
            forgetOptionalHosts(patterns, id: context.uniqueIdentifier)
        }
    }

    nonisolated func requestNativePermissions(_ names: [String], context: WKWebExtensionContext, completion: @escaping (Bool) -> Void) {
        MainActor.assumeIsolated {
            let wanted = names.map { WKWebExtension.Permission(rawValue: $0) }
            if !names.isEmpty, wanted.allSatisfy(context.currentPermissions.contains) { return completion(true) }
            let optional = Self.declaredOptionalPermissions(of: context.webExtension)
            guard !names.isEmpty, Set(names).isSubset(of: optional) else { return completion(false) }
            let denied = Set(record(context.uniqueIdentifier)?.deniedPermissions ?? [])
            if names.contains(where: denied.contains) || wanted.contains(where: { context.permissionStatus(for: $0) == .deniedExplicitly }) {
                return completion(false)
            }
            Task {
                let granted = await ask(context, Self.items(for: names))
                if granted {
                    for permission in wanted { context.setPermissionStatus(.grantedExplicitly, for: permission) }
                    recordOptionalPermissions(names, for: context)
                }
                completion(granted)
            }
        }
    }

    /// Permissions in words, and any there are none for by name.
    static func items(for permissions: [String]) -> [Prompt.Item] {
        let described = Set(permissionDescriptions.flatMap(\.permissions))
        let others = permissions.filter { !described.contains($0) }.sorted()
        return permissionSummary(["permissions": permissions])
            + (others.isEmpty ? [] : [.init(symbol: "puzzlepiece.extension", text: "Use " + others.joined(separator: ", "))])
    }

    func webExtensionController(
        _ controller: WKWebExtensionController, promptForPermissions permissions: Set<WKWebExtension.Permission>,
        in tab: (any WKWebExtensionTab)?, for context: WKWebExtensionContext, completionHandler: @escaping (Set<WKWebExtension.Permission>, Date?) -> Void
    ) {
        Task {
            let granted = await ask(context, Self.items(for: permissions.map(\.rawValue)))
            if granted {
                recordOptionalPermissions(permissions.map(\.rawValue), for: context)
                let blocking = WKWebExtension.Permission(rawValue: "webRequestBlocking")
                if permissions.contains(.webRequest),
                   !context.currentPermissions.contains(blocking),
                   context.permissionStatus(for: blocking) != .deniedExplicitly {
                    context.setPermissionStatus(.grantedExplicitly, for: blocking)
                }
            }
            completionHandler(granted ? permissions : [], nil)
        }
    }

    func webExtensionController(
        _ controller: WKWebExtensionController, promptForPermissionToAccess urls: Set<URL>,
        in tab: (any WKWebExtensionTab)?, for context: WKWebExtensionContext, completionHandler: @escaping (Set<URL>, Date?) -> Void
    ) {
        // Sites the user has kept from it: tapping its button gives it those, not a question.
        if let record = record(context.uniqueIdentifier), record.access != .all { return completionHandler([], nil) }
        let hosts = Set(urls.compactMap { $0.host() }).sorted()
        let shown = hosts.prefix(4).joined(separator: ", ") + (hosts.count > 4 ? " and \(hosts.count - 4) more" : "")
        Task {
            let granted = await ask(context, [.init(symbol: "globe", text: "Read and change your data on \(shown)")])
            if granted {
                let patterns = Set(urls.compactMap { Self.optionalHostPattern(for: $0, in: context.webExtension) })
                recordOptionalHosts(patterns, for: context)
            }
            completionHandler(granted ? urls : [], nil)
        }
    }

    func webExtensionController(
        _ controller: WKWebExtensionController, promptForPermissionMatchPatterns patterns: Set<WKWebExtension.MatchPattern>,
        in tab: (any WKWebExtensionTab)?, for context: WKWebExtensionContext, completionHandler: @escaping (Set<WKWebExtension.MatchPattern>, Date?) -> Void
    ) {
        if let record = record(context.uniqueIdentifier), record.access != .all { return completionHandler([], nil) }
        var items = Self.permissionSummary(["host_permissions": patterns.map(\.string)])
        if items.isEmpty {
            items = [.init(symbol: "globe", text: "Read and change your data on " + patterns.map(\.string).sorted().prefix(4).joined(separator: ", "))]
        }
        Task {
            let granted = await ask(context, items)
            if granted { recordOptionalHosts(patterns, for: context) }
            completionHandler(granted ? patterns : [], nil)
        }
    }

    func webExtensionController(_ controller: WKWebExtensionController, didUpdate action: WKWebExtension.Action, forExtensionContext context: WKWebExtensionContext) {
        revision += 1
    }

    func webExtensionController(_ controller: WKWebExtensionController, presentActionPopup action: WKWebExtension.Action,
                                for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        let shown = present(action, of: context.uniqueIdentifier)
        completionHandler(shown ? nil : NSError(domain: "Tuff.Extensions", code: 1, userInfo: [NSLocalizedDescriptionKey: "The popup couldn’t be shown."]))
    }

    func webExtensionController(
        _ controller: WKWebExtensionController, sendMessage message: Any, toApplicationWithIdentifier application: String?,
        for context: WKWebExtensionContext, replyHandler: @escaping (Any?, (any Error)?) -> Void
    ) {
        switch application {
        case "tuff.socketrelay":
            let id = context.uniqueIdentifier
            if socketRelays[id] == nil, contexts[id] === context {
                socketRelays[id] = SocketRelay(configuration: context.webViewConfiguration, url: context.baseURL.appendingPathComponent(ExtensionCompat.socketRelayPage))
            }
            replyHandler(["started": true], nil)
        #if DEBUG
        case "tuff.debug":
            if let body = message as? [String: Any] { trace("console[\(body["level"] as? String ?? "?")] \(body["text"] as? String ?? "")") }
            replyHandler(nil, nil)
        #endif
        default: replyHandler(nil, Self.noApps)
        }
    }

    func webExtensionController(_ controller: WKWebExtensionController, connectUsing port: WKWebExtension.MessagePort,
                                for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        completionHandler(Self.noApps)
    }

    /// Chrome's own words for an app that isn't there, which extensions look for. No app on iOS can be one.
    private static let noApps = NSError(domain: "Tuff.Extensions", code: 2, userInfo: [NSLocalizedDescriptionKey: "Specified native messaging host not found."])
}

// MARK: - Updates

@MainActor
extension ExtensionManager {
    private static let lastCheckKey = "ExtensionsLastUpdateCheck"

    /// Once a day, a while after Tuff opens or is come back to.
    func scheduleUpdateCheck() {
        let last = UserDefaults.standard.object(forKey: Self.lastCheckKey) as? Date ?? .distantPast
        guard browser != nil, !records.isEmpty, last.timeIntervalSinceNow < -24 * 3600 else { return }
        UserDefaults.standard.set(Date(), forKey: Self.lastCheckKey)
        Task {
            try? await Task.sleep(for: .seconds(45))
            for record in self.records where record.enabled { await self.updateIfNewer(record) }
        }
    }

    enum UpdateResult {
        case current, updated
        /// The store had a newer one, which wasn't installed. The user knows why.
        case failed
        /// The store couldn't say.
        case unknown
    }

    /// Installs a newer version if the store has one.
    @discardableResult
    func updateIfNewer(_ record: ExtensionRecord) async -> UpdateResult {
        guard let storeID = record.storeID, let latest = await Self.latestVersion(of: record) else { return .unknown }
        guard Self.isVersion(latest, newerThan: record.version) else { return .current }
        let source: InstallSource? = switch record.source {
        case .chrome: .chrome(id: storeID)
        case .edge: .edge(id: storeID)
        case .firefox: .firefox(slug: storeID)
        case .unpacked: nil
        }
        guard let source else { return .current }
        return await installNow(source, confirm: false) ? .updated : .failed
    }
}

extension UIApplication {
    @MainActor var mainWindow: UIWindow? {
        let windows = connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        return windows.first(where: \.isKeyWindow) ?? windows.first { !$0.isHidden }
    }

    /// Whatever covers the app right now (a sheet, say).
    @MainActor var topController: UIViewController? {
        var top = mainWindow?.rootViewController
        while let next = top?.presentedViewController, !next.isBeingDismissed { top = next }
        return top
    }
}
