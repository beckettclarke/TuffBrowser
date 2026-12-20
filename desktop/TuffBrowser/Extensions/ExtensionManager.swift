import AppKit
import CryptoKit
import Observation
import WebKit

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

    var isPinned: Bool { pinned ?? false }
    var shownVersion: String { versionName ?? version }
    var access: SiteAccess { siteAccess ?? .all }
    var isStaticTheme: Bool { isTheme == true }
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

struct ExtensionActionInfo: Identifiable {
    let id: String
    let name: String
    let icon: NSImage?
    let badge: String
    /// Set by the extension (`setBadgeBackgroundColor` / `setBadgeTextColor`); nil for Tuff's own.
    var badgeColor: NSColor? = nil
    var badgeTextColor: NSColor? = nil
    let enabled: Bool
    /// Whether the extension has a side panel, and whether it is the one open now.
    let hasPanel: Bool
    let panelOpen: Bool
    /// Shown in the sidebar rather than only in the page menu.
    let pinned: Bool
}

/// Hosts WebExtensions (Chrome MV2/MV3 and Firefox) on top of WebKit's `WKWebExtensionController`.
@Observable
final class ExtensionManager: NSObject {
    static let shared = ExtensionManager()

    var records: [ExtensionRecord] = []
    /// Bumped when toolbar actions change (icon, badge, enabled state) so the sidebar refreshes.
    var revision = 0
    /// Human readable progress for an install in flight, e.g. "Downloading…".
    var status: String?

    @ObservationIgnored let controller: WKWebExtensionController
    @ObservationIgnored let windowAdapter = BrowserWindowAdapter()
    /// Each additional window needs its own stable WebKit identity.
    @ObservationIgnored private var additionalWindowAdapters: [ObjectIdentifier: BrowserWindowAdapter] = [:]
    @ObservationIgnored private(set) var contexts: [String: WKWebExtensionContext] = [:]
    @ObservationIgnored private let anchors = NSMapTable<NSString, NSView>.strongToWeakObjects()
    @ObservationIgnored private var nativePorts: [ObjectIdentifier: (extensionID: String, host: NativeMessagingHost)] = [:]
    /// Hidden pages that open WebSockets for extensions' service workers (see ExtensionCompat).
    @ObservationIgnored private var socketRelays: [String: SocketRelay] = [:]
    @ObservationIgnored private var started = false
    /// Extensions whose `load` is in flight.
    @ObservationIgnored private var loading: Set<String> = []
    /// What `runtime.onInstalled` should say for an extension's current load, when it was
    /// installed or updated (`["reason": "install"]`, or `"update"` with `previousVersion`).
    /// Absent for every other load (launch, Reload, recycling, switching it on, a space change):
    /// WebKit still says "install" for those, and the shim asks here (`runtime.installReason`).
    @ObservationIgnored private(set) var installReasons: [String: [String: Any]] = [:]
    /// Extensions whose background pages wait until after the first page finishes loading.
    @ObservationIgnored private var deferredBackgroundIDs: Set<String> = []
    @ObservationIgnored private var firstPageFinished = false
    /// Extensions notified of an impending suspend (`runtime.onSuspend`) that can still be cancelled.
    @ObservationIgnored private var suspending: Set<String> = []
    @ObservationIgnored private let linkDebouncer = Debouncer(delay: 0.25)
    @ObservationIgnored private var iconCache: [String: NSImage] = [:]
    /// Drives the periodic store update check (`ExtensionUpdates.swift`).
    @ObservationIgnored var updateTimer: Timer?
    /// Action popups currently shown, so `runtime.getContexts` can report `POPUP`.
    @ObservationIgnored private var openPopups: [String: WKWebExtension.Action] = [:]
    @ObservationIgnored private var popupObservers: [String: NSObjectProtocol] = [:]

    private let recordsFile = Paths.appSupport.appendingPathComponent("extensions.json")
    let extensionsDirectory = Paths.appSupport.appendingPathComponent("Extensions", isDirectory: true)

    private var browser: BrowserState { .shared }

    private override init() {
        WKWebExtension.MatchPattern.registerCustomURLScheme("chrome-extension")
        let configuration = DataStores.extensionControllerConfiguration()
        configuration.defaultWebsiteDataStore = DataStores.website
        controller = WKWebExtensionController(configuration: configuration)
        super.init()
        controller.delegate = self
        try? FileManager.default.createDirectory(at: extensionsDirectory, withIntermediateDirectories: true)
    }

    /// Debug-build hook for watching what extensions ask the browser to do.
    @ObservationIgnored var tracer: ((String) -> Void)?
    func trace(_ message: @autoclosure () -> String) {
        if let tracer { tracer(message()) }
    }

    // MARK: Startup

    @ObservationIgnored private var recoveryMode = false

    func start(recovery: Bool = false) {
        guard !started else { return }
        started = true
        recoveryMode = recovery
        // One record that can't be read costs only that extension; a damaged file is set aside.
        if let list = DataFile.loadList(ExtensionRecord.self, from: recordsFile).value {
            records = list
        }
        controller.didOpenWindow(windowAdapter)
        controller.didFocusWindow(windowAdapter)
        guard !recovery else { return }
        for record in records where shouldRun(record) {
            Task { @MainActor in await self.load(record) }
        }
        // Fallback so extensions still wake if Tuff opens to a blank/offline start.
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            self?.firstPageDidFinish()
        }
        scheduleUpdateChecks()
        ExtensionMemoryMonitor.shared.start()
    }

    /// Called once the first tab finishes loading so extension background pages don't compete
    /// with initial startup and first paint.
    func firstPageDidFinish() {
        guard !firstPageFinished else { return }
        firstPageFinished = true
        let pending = deferredBackgroundIDs
        deferredBackgroundIDs.removeAll()
        for id in pending {
            loadBackgroundContentIfNeeded(id)
        }
    }

    /// Wakes a deferred extension's background page on demand (e.g. when a subscribed event fires).
    func ensureBackgroundLoaded(_ id: String) {
        guard deferredBackgroundIDs.remove(id) != nil else { return }
        loadBackgroundContentIfNeeded(id)
    }

    private func loadBackgroundContentIfNeeded(_ id: String) {
        guard let context = contexts[id], context.webExtension.hasBackgroundContent else { return }
        let name = records.first(where: { $0.id == id })?.name ?? id
        Task {
            do { try await context.loadBackgroundContent() } catch {
                NSLog("Tuff: background content failed for \(name): \(error.localizedDescription)")
            }
        }
    }

    // MARK: Profiles and spaces

    /// Whether the extension runs in `space`. Links to profiles or spaces that no longer exist
    /// are ignored, and an extension left with none runs everywhere.
    func isLinked(_ record: ExtensionRecord, to space: Space?) -> Bool {
        let live = liveLinks(record)
        guard !live.isEmpty else { return true }
        guard let space else { return false }
        return live.contains(space.id) || live.contains(space.profileID)
    }

    /// The record's links that still name a profile or space.
    func liveLinks(_ record: ExtensionRecord) -> Set<UUID> {
        guard let ids = record.linkedTo, !ids.isEmpty else { return [] }
        let known = Set(browser.profiles.map(\.id) + browser.spaces.map(\.id))
        return Set(ids).intersection(known)
    }

    private func shouldRun(_ record: ExtensionRecord) -> Bool {
        guard !recoveryMode, record.enabled else { return false }
        return isLinked(record, to: browser.spaces.isEmpty ? nil : browser.currentSpace)
    }

    private func shouldRun(id: String) -> Bool {
        records.first { $0.id == id }.map(shouldRun) ?? false
    }

    /// Starts extensions linked to the space now showing and stops ones that aren't.
    func applyLinks() {
        guard started else { return }
        for record in records {
            let running = contexts[record.id] != nil || loading.contains(record.id)
            if shouldRun(record) {
                cancelSuspend(id: record.id)
                if !running {
                    Task { @MainActor in await self.load(record) }
                }
            } else if contexts[record.id] != nil {
                trace("unloading \(record.name): not linked to this space")
                unload(record.id)
            }
        }
    }

    /// Called whenever the space on screen (or its profile) changes. Waits a moment so
    /// flicking through several spaces doesn't start and stop extensions on each one.
    func spaceDidChange() {
        if started {
            for record in records where contexts[record.id] != nil {
                if shouldRun(record) {
                    cancelSuspend(id: record.id)
                } else {
                    beginSuspend(id: record.id)
                }
            }
        }
        linkDebouncer.schedule { [weak self] in self?.applyLinks() }
    }

    /// Notifies an extension that it is about to suspend/unload (`runtime.onSuspend`).
    func beginSuspend(id: String) {
        guard suspending.insert(id).inserted else { return }
        ExtensionEventPush.shared.emit("runtime.onSuspend", args: [], to: id)
    }

    /// Cancels a pending suspend (`runtime.onSuspendCanceled`) if one was sent for `id`.
    func cancelSuspend(id: String) {
        guard suspending.remove(id) != nil else { return }
        ExtensionEventPush.shared.emit("runtime.onSuspendCanceled", args: [], to: id)
    }

    /// Notifies every loaded extension that the browser is preparing to quit (`runtime.onSuspend`).
    func beginSuspendAll() {
        for id in contexts.keys { beginSuspend(id: id) }
    }

    /// Cancels a pending quit suspend (`runtime.onSuspendCanceled`) for every notified extension.
    func cancelSuspendAll() {
        for id in Array(suspending) { cancelSuspend(id: id) }
    }

    /// Limits an extension to these profiles / spaces; nil or empty runs it everywhere.
    func setLinks(_ ids: [UUID]?, id: String) {
        update(id) { $0.linkedTo = (ids?.isEmpty ?? true) ? nil : ids }
        revision += 1
        applyLinks()
    }

    func toggleLink(_ target: UUID, id: String) {
        guard let record = records.first(where: { $0.id == id }) else { return }
        var links = liveLinks(record)
        if links.contains(target) { links.remove(target) } else { links.insert(target) }
        setLinks(Array(links), id: id)
    }

    /// Drops links to a profile or space that was deleted.
    func forgetLinks(to target: UUID) {
        for record in records where record.linkedTo?.contains(target) ?? false {
            update(record.id) { r in
                r.linkedTo?.removeAll { $0 == target }
                if r.linkedTo?.isEmpty ?? false { r.linkedTo = nil }
            }
        }
        applyLinks()
    }

    func profileDeleted(_ id: UUID) { forgetLinks(to: id) }

    /// "Home, School" — where a linked extension runs; nil when it runs everywhere.
    func linkSummary(_ record: ExtensionRecord) -> String? {
        let live = liveLinks(record)
        guard !live.isEmpty else { return nil }
        let names = browser.profiles.filter { live.contains($0.id) }.map(\.name)
            + browser.spaces.filter { live.contains($0.id) }.map(\.name)
        return names.joined(separator: ", ")
    }

    /// The extension's icon, read from its manifest when it isn't loaded.
    func icon(for record: ExtensionRecord) -> NSImage? {
        if let icon = contexts[record.id]?.webExtension.icon(for: CGSize(width: 32, height: 32)) { return icon }
        if let icon = iconCache[record.id] { return icon }
        let folder = directory(for: record)
        guard let manifest = try? Self.readManifest(in: folder), let icon = Self.manifestIcon(manifest, in: folder) else { return nil }
        iconCache[record.id] = icon
        return icon
    }

    private func saveRecords() {
        if let data = try? JSONEncoder().encode(records) { try? data.write(to: recordsFile, options: .atomic) }
    }

    /// Where the extension's files are: its own folder for unpacked extensions.
    func directory(for record: ExtensionRecord) -> URL {
        if let path = record.path { return URL(fileURLWithPath: path, isDirectory: true) }
        return extensionsDirectory.appendingPathComponent(record.id, isDirectory: true)
    }

    /// The folder an extension is actually loaded from (the staged copy for unpacked ones).
    func resourcesDirectory(forID id: String) -> URL? {
        guard let record = records.first(where: { $0.id == id }) else { return nil }
        return record.path == nil ? directory(for: record) : unpackedCopiesDirectory.appendingPathComponent(id, isDirectory: true)
    }

    /// Copies of unpacked extensions, which is what actually gets loaded (see `stageUnpacked`).
    private var unpackedCopiesDirectory: URL { Paths.appSupport.appendingPathComponent("Unpacked", isDirectory: true) }

    /// Unpacked extensions are developed in place, so Tuff never writes into their folder.
    /// They are loaded from a copy instead, synced from the folder on every load (launch,
    /// enable, Reload), with the compatibility shim added like any other extension's. Without
    /// it they would miss everything the shim provides, `chrome.sidePanel` included.
    @MainActor
    private func stageUnpacked(_ record: ExtensionRecord) async throws -> URL {
        let source = directory(for: record)
        let copy = unpackedCopiesDirectory.appendingPathComponent(record.id, isDirectory: true)
        return try await Task.detached(priority: .userInitiated) {
            guard FileManager.default.fileExists(atPath: source.appendingPathComponent("manifest.json").path) else {
                throw InstallError.noManifest
            }
            try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: true)
            // Only changed files are copied; the shim's edits from last time are undone (rsync sees
            // them as changed) and then made again by `patch`.
            try await Self.runTool("/usr/bin/rsync", ["-a", "--delete", "--exclude", ".git", source.path + "/", copy.path + "/"])
            ExtensionCompat.patch(extensionAt: copy)
            return copy
        }.value
    }

    private static func runTool(_ path: String, _ arguments: [String]) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            process.terminationHandler = { p in
                if p.terminationStatus == 0 {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: CocoaError(.fileWriteUnknown))
                }
            }
            do { try process.run() } catch { continuation.resume(throwing: error) }
        }
    }

    func updateSidePanelPrefs(_ id: String, _ change: (inout SidePanelPrefs) -> Void) {
        update(id) { record in
            var prefs = record.sidePanel ?? SidePanelPrefs()
            change(&prefs)
            record.sidePanel = prefs
        }
    }

    private func update(_ id: String, _ change: (inout ExtensionRecord) -> Void) {
        guard let index = records.firstIndex(where: { $0.id == id }) else { return }
        let old = records[index]
        change(&records[index])
        guard records[index] != old else { return }
        saveRecords()
    }

    // MARK: Loading

    @MainActor
    @discardableResult
    private func load(_ record: ExtensionRecord, reloaded: Bool = false, firstInstall: Bool = false, checkingUpdate: Bool = false) async -> Error? {
        guard !recoveryMode else { return InstallError.busy }
        guard record.enabled else { return nil }
        guard contexts[record.id] == nil, !loading.contains(record.id) else { return InstallError.busy }
        loading.insert(record.id)
        defer { loading.remove(record.id) }
        if !firstInstall, !checkingUpdate { installReasons[record.id] = nil }
        do {
            if record.isStaticTheme {
                let folder = directory(for: record)
                let manifest = try Self.readManifest(in: folder)
                guard let theme = manifest["theme"] as? [String: Any] else { throw InstallError.noManifest }
                try ExtensionTheme.shared.update(theme, extensionID: record.id, resources: folder)
                update(record.id) { $0.lastError = nil }
                return nil
            }
            let resources: URL
            if record.path == nil {
                resources = directory(for: record)
                await Task.detached(priority: .userInitiated) {
                    ExtensionCompat.refresh(extensionAt: resources)
                }.value
            } else {
                resources = try await stageUnpacked(record)
            }
            let disabledRules = ExtensionDNR.shared.disabledMap(for: record.id)
            if !disabledRules.isEmpty {
                await Task.detached(priority: .userInitiated) {
                    if let rawManifest = try? Self.readManifest(in: resources) {
                        ExtensionDNR.applyDisabledRules(disabledRules, manifest: rawManifest, resources: resources)
                    }
                }.value
            }
            let webExtension = try await WKWebExtension(resourceBaseURL: resources)
            let context = WKWebExtensionContext(for: webExtension)
            context.uniqueIdentifier = record.id
            // A fixed address per extension. Left to itself WebKit picks a random one on every
            // launch, which strands restored tabs and the extension's page storage
            // (localStorage, IndexedDB) under an origin that no longer exists.
            if let base = Self.baseURL(for: record) { context.baseURL = base }
            context.isInspectable = true

            Self.grantPermissions(to: context, webExtension: webExtension, record: record)

            // The space changed while the files were being read.
            if !firstInstall, !shouldRun(id: record.id) { return nil }
            try controller.load(context)
            if checkingUpdate { ExtensionEventPush.shared.forgetSavedSubscriptions(record.id) }
            // Store pages and onboarding observe records directly. A new install
            // becomes visible only after WebKit accepts its context.
            if firstInstall {
                records.append(record)
                saveRecords()
            }
            contexts[record.id] = context
            ExtensionCommands.shared.extensionLoaded(context, id: record.id)
            ExtensionTTS.shared.extensionLoaded(record.id, manifest: webExtension.manifest)
            ExtensionContentScripts.shared.extensionLoaded(record.id, manifest: webExtension.manifest, resources: resources)
            ExtensionExternalMessaging.shared.extensionLoaded(record.id, manifest: webExtension.manifest)
            ExtensionCookieAccess.shared.extensionLoaded(record.id, manifest: webExtension.manifest)
            ExtensionSyncStorage.shared.extensionLoaded(record.id, manifest: webExtension.manifest)
            ExtensionEventPush.shared.extensionLoaded(record.id, context: context)
            ExtensionWorkerRecovery.shared.extensionLoaded(record.id, context: context)
            update(record.id) {
                $0.name = webExtension.displayName ?? $0.name
                $0.version = webExtension.version ?? $0.version
                $0.versionName = webExtension.displayVersion.flatMap { $0 == webExtension.version ? nil : $0 }
                $0.lastError = nil
            }
            // Tabs restored on this extension's pages woke up before it was available.
            let visibleWindows = BrowserState.all.filter { !$0.isPrivate || context.hasAccessToPrivateData }
            for tab in visibleWindows.flatMap(\.allTabs) where tab.isAwake && self.context(forPage: tab.url) === context {
                // After Reload, pages already open (options, popup, new tab) still run the old
                // code against the old context, so they are rebuilt too.
                if tab.awaitingExtension || tab.webView?.url == nil || reloaded { tab.rebuildForExtension() }
            }
            if webExtension.hasBackgroundContent {
                if checkingUpdate {
                    // A context can load successfully even when its worker cannot start.
                    try await ExtensionReplacement.checkBackground(context)
                } else if firstPageFinished || reloaded {
                    loadBackgroundContentIfNeeded(record.id)
                } else {
                    deferredBackgroundIDs.insert(record.id)
                }
            }
            SidePanelManager.shared.extensionLoaded(record.id)
            revision += 1
        } catch {
            NSLog("Tuff: failed to load extension \(record.name): \(error)")
            update(record.id) { $0.lastError = error.localizedDescription }
            return error
        }
        return nil
    }

    /// Like Chrome, permissions listed in the manifest are granted at install time (the user
    /// already confirmed them in the install prompt), then the choices from the extension's
    /// details page are applied on top.
    static func grantPermissions(to context: WKWebExtensionContext, webExtension: WKWebExtension, record: ExtensionRecord) {
        let denied = Set(record.deniedPermissions ?? [])
        for name in webExtension.manifest["permissions"] as? [String] ?? []
        where name != "<all_urls>" && !name.contains("://") {
            context.setPermissionStatus(.grantedExplicitly, for: WKWebExtension.Permission(rawValue: name))
        }
        for permission in webExtension.requestedPermissions {
            context.setPermissionStatus(.grantedExplicitly, for: permission)
        }
        // WebKit only delivers webRequest events to an extension that also holds
        // webRequestBlocking (it can't block either way). Chrome and Firefox deliver them with
        // webRequest alone, which is all a request-watching extension asks for.
        let blocking = WKWebExtension.Permission(rawValue: "webRequestBlocking")
        if webExtension.requestedPermissions.contains(.webRequest), !webExtension.requestedPermissions.contains(blocking) {
            context.setPermissionStatus(.grantedExplicitly, for: blocking)
        }
        switch record.access {
        case .all:
            for pattern in webExtension.allRequestedMatchPatterns {
                context.setPermissionStatus(.grantedExplicitly, for: pattern)
            }
        case .none:
            for pattern in webExtension.allRequestedMatchPatterns {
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

    /// What the manifest asks for, for the details page.
    struct DeclaredAccess {
        var permissions: [String] = []
        var optionalPermissions: [String] = []
        var hosts: [String] = []
    }

    func declaredAccess(for record: ExtensionRecord) -> DeclaredAccess {
        guard let manifest = try? Self.readManifest(in: directory(for: record)) else { return DeclaredAccess() }
        func strings(_ key: String) -> [String] { manifest[key] as? [String] ?? [] }
        func isHost(_ text: String) -> Bool { text == "<all_urls>" || text.contains("://") }
        var access = DeclaredAccess()
        access.permissions = strings("permissions").filter { !isHost($0) }
        access.optionalPermissions = strings("optional_permissions").filter { !isHost($0) }
        var seen = Set<String>()
        access.hosts = (strings("permissions").filter(isHost) + strings("host_permissions")).filter { seen.insert($0).inserted }
        return access
    }

    /// Saves a choice from the details page and starts the extension over so it applies.
    func changeAccess(id: String, _ change: (inout ExtensionRecord) -> Void) {
        update(id, change)
        ExtensionSettings.shared.incognitoAccessChanged()
        revision += 1
        reload(id: id)
    }

    private func unload(_ id: String) {
        if contexts[id] != nil, suspending.remove(id) == nil {
            ExtensionEventPush.shared.emit("runtime.onSuspend", args: [], to: id)
        }
        socketRelays.removeValue(forKey: id)?.stop()
        for (portKey, entry) in nativePorts where entry.extensionID == id {
            entry.host.stop()
            nativePorts.removeValue(forKey: portKey)
        }
        deferredBackgroundIDs.remove(id)
        ExtensionSystem.shared.extensionUnloaded(id)
        ExtensionClickAccess.shared.extensionUnloaded(id)
        ExtensionNotifications.shared.extensionUnloaded(id)
        ExtensionOffscreen.shared.extensionUnloaded(id)
        ExtensionEventPush.shared.extensionUnloaded(id)
        ExtensionContentScripts.shared.extensionUnloaded(id)
        ExtensionExternalMessaging.shared.extensionUnloaded(id)
        ExtensionCookieAccess.shared.extensionUnloaded(id)
        ExtensionCapture.shared.extensionUnloaded(id)
        ExtensionDNR.shared.extensionUnloaded(id)
        ExtensionWebRequestBlocking.shared.extensionUnloaded(id)
        ExtensionDevTools.shared.extensionUnloaded(id)
        ExtensionIdentity.shared.extensionUnloaded(id)
        SidePanelManager.shared.extensionUnloaded(id)
        ExtensionDeclarativeContent.shared.extensionUnloaded(id)
        ExtensionBadgeColors.shared.extensionUnloaded(id)
        ExtensionDebugger.shared.extensionUnloaded(id)
        ExtensionTTS.shared.extensionUnloaded(id)
        ExtensionWorkerRecovery.shared.extensionUnloaded(id)
        ExtensionWebAuthn.shared.extensionUnloaded(id)
        ExtensionTabs.shared.extensionUnloaded(id)
        ExtensionMenus.shared.extensionUnloaded(id)
        ExtensionManagedStorage.shared.extensionUnloaded(id)
        ExtensionGCM.shared.extensionUnloaded(id)
        ExtensionProxyRelay.shared.extensionUnloaded(id)
        openPopups.removeValue(forKey: id)
        if let observer = popupObservers.removeValue(forKey: id) {
            NotificationCenter.default.removeObserver(observer)
        }
        guard let context = contexts.removeValue(forKey: id) else { return }
        try? controller.unload(context)
        revision += 1
    }

    func setEnabled(_ enabled: Bool, id: String) {
        if enabled, records.first(where: { $0.id == id })?.isStaticTheme == true {
            for other in records where other.isStaticTheme && other.id != id && other.enabled {
                setEnabled(false, id: other.id)
            }
        }
        update(id) { $0.enabled = enabled }
        guard let record = records.first(where: { $0.id == id }) else { return }
        ExtensionEventPush.shared.emit(enabled ? "management.onEnabled" : "management.onDisabled", args: [ExtensionAPIBridge.shared.managementInfo(record)])
        if enabled {
            guard shouldRun(record) else { return }
            Task { @MainActor in await self.load(record) }
        } else {
            unload(id)
            extensionRemoved(id)
        }
    }

    func uninstall(id: String) {
        guard let record = records.first(where: { $0.id == id }) else { return }
        ExtensionEventPush.shared.emit("management.onUninstalled", args: [id])
        unload(id)
        extensionRemoved(id)
        ExtensionDeclarativeContent.shared.extensionUninstalled(id)
        ExtensionCommands.shared.extensionUninstalled(id)
        ExtensionSessionValues.shared.extensionUninstalled(id)
        ExtensionDNR.shared.extensionUninstalled(id)
        ExtensionEventPush.shared.forgetSavedSubscriptions(id)
        ExtensionSyncStorage.shared.extensionUninstalled(id, keepingSyncedData: MainActor.assumeIsolated { SyncManager.shared.isSignedIn })
        ExtensionGCM.shared.extensionUninstalled(id)
        if record.path == nil {
            try? FileManager.default.removeItem(at: directory(for: record))
        } else {
            try? FileManager.default.removeItem(at: unpackedCopiesDirectory.appendingPathComponent(record.id, isDirectory: true))
        }
        records.removeAll { $0.id == id }
        saveRecords()
    }

    /// An extension was turned off or removed: browser settings, site settings and the theme it
    /// changed go back to how they were (as in Chrome and Firefox).
    private func extensionRemoved(_ id: String) {
        ExtensionSettings.shared.extensionRemoved(id)
        ExtensionContentSettings.shared.extensionRemoved(id)
        ExtensionTheme.shared.reset(extensionID: id)
    }

    func reload(id: String) {
        guard let record = records.first(where: { $0.id == id }), record.enabled else { return }
        unload(id)
        guard shouldRun(record) else { return }
        iconCache[id] = nil
        Task { @MainActor in
            // Pages of the extension are cached by WebKit under their own address (the HTTP and
            // memory caches), so the old scripts and styles would be served again.
            await self.clearCaches(forExtension: id)
            await self.load(record, reloaded: true)
        }
    }

    /// Whether an extension is idle enough to recycle its WebContent process without disrupting
    /// visible UI, active debugging, screen capture, or an in-flight WebAuthn prompt.
    func canSafelyRecycle(id: String) -> Bool {
        guard contexts[id] != nil, !loading.contains(id) else { return false }
        if openPopups[id] != nil { return false }
        if SidePanelManager.shared.isShowing, SidePanelManager.shared.openID == id { return false }
        if ExtensionDebugger.shared.isDebugging(extensionID: id) { return false }
        if ExtensionCapture.shared.hasActiveCapture(extensionID: id) { return false }
        if ExtensionWebAuthn.shared.hasPendingRequest(extensionID: id) { return false }
        if BrowserState.all.flatMap(\.allTabs).contains(where: {
            $0.isAwake && $0.browser?.isOnScreen($0) == true && context(forPage: $0.url)?.uniqueIdentifier == id
        }) {
            return false
        }
        return true
    }

    /// Unloads and restarts an idle extension whose WebKit WebContent process has leaked past the
    /// memory ceiling, freeing its process cleanly without clearing its persisted storage.
    func recycleForMemory(id: String, footprintMB: Int) {
        guard let record = records.first(where: { $0.id == id }), record.enabled, canSafelyRecycle(id: id) else { return }
        NSLog("Tuff: recycling extension \(record.name) (memory footprint \(footprintMB) MB)")
        trace("recycling \(record.name) for memory (\(footprintMB) MB)")
        restart(record)
    }

    /// Unloads and restarts an extension whose service worker failed to start, which WebKit
    /// otherwise holds on to with every message sent to it (`ExtensionWorkerRecovery`).
    func restartAfterFailedWorker(id: String) {
        guard let record = records.first(where: { $0.id == id }), record.enabled,
              contexts[id] != nil, !loading.contains(id) else { return }
        NSLog("Tuff: restarting extension \(record.name): its background failed to start")
        trace("restarting \(record.name): its background failed to start")
        restart(record)
    }

    private func restart(_ record: ExtensionRecord) {
        let id = record.id
        unload(id)
        guard shouldRun(record) else { return }
        Task { @MainActor in
            // Let WebKit finish terminating the old extension WebContent process before loading a fresh one.
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard let current = self.records.first(where: { $0.id == id }),
                  current.enabled, self.shouldRun(current), self.contexts[id] == nil else { return }
            await self.load(current, reloaded: true)
        }
    }

    func checkMemoryPressure(critical: Bool) {
        ExtensionMemoryMonitor.shared.checkNow(underPressure: true)
    }

    @MainActor
    private func clearCaches(forExtension id: String) async {
        let types: Set<String> = [WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache,
                                  WKWebsiteDataTypeFetchCache, WKWebsiteDataTypeOfflineWebApplicationCache]
        for store in [DataStores.website] {
            let records = await store.dataRecords(ofTypes: types).filter { $0.displayName.contains(id) }
            if !records.isEmpty { await store.removeData(ofTypes: types, for: records) }
        }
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

    /// The extension that owns an extension page URL, if it is loaded.
    func context(forPage url: URL?) -> WKWebExtensionContext? {
        guard let url, Self.isExtensionPage(url) else { return nil }
        return controller.extensionContext(for: url)
    }

    func displayName(forPage url: URL?) -> String? {
        if let context = context(forPage: url) { return context.webExtension.displayName }
        // Not loaded (yet): every extension's address uses its ID as the host, so fall back to our record.
        return records.first { $0.id == url?.host }?.name
    }

    func icon(forPage url: URL?) -> NSImage? {
        context(forPage: url)?.webExtension.icon(for: CGSize(width: 32, height: 32))
    }

    /// Web views that display an extension's own pages must use that extension's configuration.
    func configuration(forExtensionPage url: URL?) -> WKWebViewConfiguration? {
        guard let url, let scheme = url.scheme, scheme.hasSuffix("-extension") else { return nil }
        let configuration = (controller.extensionContext(for: url)?.webViewConfiguration).map { Self.extensionPageConfiguration($0) }
        configuration.map(ExtensionCookieAccess.prepareExtensionPages)
        return configuration
    }

    // MARK: Installing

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
        "\(AdvancedSettings.chromeMajorVersion()).0.0.0"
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

    func install(_ source: InstallSource, confirm: Bool = true) {
        Task { @MainActor in await self.installNow(source, confirm: confirm) }
    }

    /// Installs and reports whether the extension ended up installed (false if the user
    /// cancelled or it failed; failures are explained to the user here).
    @MainActor @discardableResult
    func installNow(_ source: InstallSource, confirm: Bool = true) async -> Bool {
        defer { status = nil }
        do {
            try await performInstall(source, confirm: confirm)
            return true
        } catch InstallError.rolledBack(let version, let reason) {
            await PromptPresenter.present(Prompt(
                symbol: "arrow.uturn.backward.circle", title: "Extension update rolled back",
                message: InstallError.rolledBack(version, reason).localizedDescription,
                confirmTitle: "OK", cancelTitle: nil
            ))
            return false
        } catch InstallError.cancelled {
            return false
        } catch {
            status = nil
            await PromptPresenter.present(Prompt(
                title: "Couldn’t add the extension", message: error.localizedDescription,
                confirmTitle: "OK", cancelTitle: nil
            ))
            return false
        }
    }

    /// The installed extension a store page is about, if any.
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

    /// Asks, then removes. Returns whether it was removed.
    @MainActor
    func confirmUninstall(id: String) async -> Bool {
        guard let record = records.first(where: { $0.id == id }) else { return true }
        let icon = contexts[id]?.webExtension.icon(for: CGSize(width: 64, height: 64))
        let confirmed = await PromptPresenter.present(Prompt(
            icon: icon, title: "Remove “\(record.name)”?", subtitle: "From Tuff",
            confirmTitle: "Remove", destructive: true
        ))
        guard confirmed else { return false }
        uninstall(id: id)
        browser.show(Toast(symbol: "trash", text: "Removed \(record.name)"))
        return true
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

    @MainActor
    func performInstall(_ source: InstallSource, confirm: Bool) async throws {
        guard !recoveryMode else { throw InstallError.recovery }
        let fm = FileManager.default

        if case .folder(let folder) = source {
            let manifest = try Self.readManifest(in: folder)
            let id = Self.generatedID(from: folder.path)
            if confirm, !(await confirmInstall(manifest: manifest, in: folder, origin: "a folder on this Mac")) {
                throw InstallError.cancelled
            }
            let grants = Self.manifestGrants(from: manifest)
            try await finishInstall(ExtensionRecord(
                id: id, source: .unpacked, storeID: nil, name: Self.rawName(manifest),
                version: manifest["version"] as? String ?? "", enabled: true, path: folder.path,
                grantedPermissions: grants.permissions, grantedHosts: grants.hosts
            ))
            return
        }

        // 1. Get the package.
        let package: Data
        var recordSource: ExtensionRecord.Source
        let storeID: String?
        var id: String
        let origin: String
        var localArchiveFile: URL?
        switch source {
        case .chrome(let chromeID):
            status = "Downloading from the Chrome Web Store…"
            package = try await Self.download(Self.chromeDownloadURL(id: chromeID))
            recordSource = .chrome; storeID = chromeID; id = chromeID; origin = "the Chrome Web Store"
        case .edge(let edgeID):
            status = "Downloading from Edge Add-ons…"
            package = try await Self.download(Self.edgeDownloadURL(id: edgeID))
            guard CRXSignature.verify(package, id: edgeID) else { throw InstallError.badSignature }
            recordSource = .edge; storeID = edgeID; id = edgeID; origin = "Edge Add-ons"
        case .firefox(let slug):
            status = "Downloading from Firefox Add-ons…"
            guard let url = Self.firefoxDownloadURL(slug: slug) else { throw InstallError.badResponse }
            package = try await Self.download(url)
            recordSource = .firefox; storeID = slug; id = Self.generatedID(from: "firefox:" + slug); origin = "Firefox Add-ons"
        case .archive(let file):
            package = try Data(contentsOf: file)
            let isFirefox = file.pathExtension.lowercased() == "xpi"
            recordSource = isFirefox ? .firefox : .chrome
            storeID = nil; id = ""; origin = "a file on this Mac"; localArchiveFile = file
        case .folder:
            return
        }

        // 2. Unpack into a staging folder.
        status = "Unpacking…"
        guard let zip = Self.zipPayload(of: package) else { throw InstallError.badArchive }
        let staging = fm.temporaryDirectory.appendingPathComponent("tuff-ext-\(UUID().uuidString)", isDirectory: true)
        let zipFile = staging.appendingPathComponent("package.zip")
        let unpacked = staging.appendingPathComponent("contents", isDirectory: true)
        try fm.createDirectory(at: unpacked, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }
        try zip.write(to: zipFile)
        try await Self.unzip(zipFile, to: unpacked)

        var root = unpacked
        if !fm.fileExists(atPath: root.appendingPathComponent("manifest.json").path),
           let only = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).filter({ $0.hasDirectoryPath }),
           only.count == 1 {
            root = only[0]
        }
        let manifest = try Self.readManifest(in: root)
        if manifest["theme"] != nil { throw InstallError.theme }
        // A Firefox add-on handed over as a .zip (how AMO's source downloads and most build
        // tools name them) is still a Firefox add-on: it gets Firefox's origin and APIs.
        if case .archive = source, recordSource == .chrome, Self.isGeckoManifest(manifest) { recordSource = .firefox }
        if let file = localArchiveFile { id = Self.localArchiveID(manifest: manifest, file: file) }

        // 3. Ask, then move into place.
        status = nil
        let existing = records.first { $0.id == id }
        if let existing {
            let oldManifest = try? Self.readManifest(in: directory(for: existing))
            let added = Self.addedGrants(previous: existing, previousManifest: oldManifest, newManifest: manifest)
            if !added.permissions.isEmpty || !added.hosts.isEmpty {
                let approved = await confirmPermissionUpdate(
                    name: Self.rawName(manifest), manifest: manifest, added: added, in: root, origin: origin
                )
                guard approved else { throw InstallError.cancelled }
            }
        } else if confirm, !(await confirmInstall(manifest: manifest, in: root, origin: origin)) {
            throw InstallError.cancelled
        }

        ExtensionCompat.patch(extensionAt: root)
        let grants = Self.manifestGrants(from: manifest)
        let trustedGecko = (recordSource == .firefox && storeID != nil) ? ExtensionManagedStorage.geckoID(from: manifest) : nil
        try await finishInstall(ExtensionRecord(
            id: id, source: recordSource, storeID: storeID, name: Self.rawName(manifest),
            version: manifest["version"] as? String ?? "", enabled: true, path: nil,
            geckoID: trustedGecko, grantedPermissions: grants.permissions, grantedHosts: grants.hosts
        ), replacingWith: root)
    }

    @MainActor
    private func confirmPermissionUpdate(
        name: String,
        manifest: [String: Any],
        added: (permissions: [String], hosts: [String]),
        in folder: URL,
        origin: String
    ) async -> Bool {
        var addedManifest: [String: Any] = ["permissions": added.permissions]
        if !added.hosts.isEmpty { addedManifest["host_permissions"] = added.hosts }
        return await PromptPresenter.present(Prompt(
            icon: Self.manifestIcon(manifest, in: folder),
            title: "Update “\(name)” with new permissions?",
            subtitle: "From \(origin)",
            message: "This update asks for permissions the previous version did not have.",
            itemsHeading: "New permissions:",
            items: Self.permissionSummary(addedManifest),
            confirmTitle: "Allow and Update"
        ))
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

    /// Derives a safe storage/record ID for a static theme and rejects non-HTTPS URLs or
    /// collisions with non-theme extensions. Never uses the manifest's Gecko ID as a folder name.
    static func themeRecordID(geckoID: String?, url: URL, existing: [ExtensionRecord]) throws -> String {
        guard url.scheme?.lowercased() == "https" else {
            throw NSError(domain: "Tuff.Extensions", code: 1, userInfo: [NSLocalizedDescriptionKey: "Theme URL must use HTTPS."])
        }
        let seed = geckoID.map { "theme-gecko:" + $0 } ?? ("theme:" + url.absoluteString)
        let id = Self.generatedID(from: seed)
        let collides = existing.contains { other in
            guard !other.isStaticTheme else { return false }
            if other.id == id { return true }
            if let geckoID, !geckoID.isEmpty, other.id == geckoID || other.geckoID == geckoID { return true }
            return false
        }
        guard !collides else {
            throw NSError(domain: "Tuff.Extensions", code: 4, userInfo: [NSLocalizedDescriptionKey: "Theme ID collides with an installed extension."])
        }
        return id
    }

    /// Firefox `management.install({ url, hash })`: downloads and installs a static theme `.xpi`.
    @MainActor
    func installTheme(url: URL, hash: String?, confirm: Bool = true) async throws -> String {
        guard url.scheme?.lowercased() == "https" else {
            throw NSError(domain: "Tuff.Extensions", code: 1, userInfo: [NSLocalizedDescriptionKey: "Theme URL must use HTTPS."])
        }
        let package = try await Self.download(url)
        if let hash, !hash.isEmpty {
            guard Self.verifyHash(hash, of: package) else {
                throw NSError(domain: "Tuff.Extensions", code: 2, userInfo: [NSLocalizedDescriptionKey: "Downloaded theme did not match the expected hash."])
            }
        }
        guard let zip = Self.zipPayload(of: package) else { throw InstallError.badArchive }
        let fm = FileManager.default
        let staging = fm.temporaryDirectory.appendingPathComponent("tuff-theme-\(UUID().uuidString)", isDirectory: true)
        let zipFile = staging.appendingPathComponent("theme.zip")
        let unpacked = staging.appendingPathComponent("contents", isDirectory: true)
        try fm.createDirectory(at: unpacked, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }
        try zip.write(to: zipFile)
        try await Self.unzip(zipFile, to: unpacked)

        var root = unpacked
        if !fm.fileExists(atPath: root.appendingPathComponent("manifest.json").path),
           let only = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).filter({ $0.hasDirectoryPath }),
           only.count == 1 {
            root = only[0]
        }
        let manifest = try Self.readManifest(in: root)
        guard let theme = manifest["theme"] as? [String: Any] else {
            throw NSError(domain: "Tuff.Extensions", code: 3, userInfo: [NSLocalizedDescriptionKey: "management.install only installs static themes."])
        }
        let name = Self.rawName(manifest)
        let gecko = ExtensionManagedStorage.geckoID(from: manifest)
        let id = try Self.themeRecordID(geckoID: gecko, url: url, existing: records)
        if confirm {
            let ok = await PromptPresenter.present(Prompt(
                icon: Self.manifestIcon(manifest, in: root),
                symbol: "paintpalette.fill",
                title: "Install theme “\(name)”?",
                message: "The window’s colours and appearance will switch to this theme.",
                confirmTitle: "Install Theme"
            ))
            guard ok else { throw InstallError.cancelled }
        }

        let destination = extensionsDirectory.appendingPathComponent(id, isDirectory: true).standardizedFileURL
        guard destination.deletingLastPathComponent().path == extensionsDirectory.standardizedFileURL.path else {
            throw NSError(domain: "Tuff.Extensions", code: 4, userInfo: [NSLocalizedDescriptionKey: "Invalid theme storage path."])
        }
        try? fm.removeItem(at: destination)
        try fm.moveItem(at: root, to: destination)

        for other in records where other.isStaticTheme && other.id != id && other.enabled {
            setEnabled(false, id: other.id)
        }
        let record = ExtensionRecord(
            id: id, source: .firefox, storeID: nil, name: name,
            version: manifest["version"] as? String ?? "", enabled: true, path: nil, isTheme: true, geckoID: gecko
        )
        try ExtensionTheme.shared.update(theme, extensionID: id, resources: destination)
        records.removeAll { $0.id == id }
        records.append(record)
        saveRecords()
        ExtensionEventPush.shared.emit("management.onInstalled", args: [ExtensionAPIBridge.shared.managementInfo(record)])
        return id
    }

    static func preservingState(of existing: ExtensionRecord?, into new: ExtensionRecord) -> ExtensionRecord {
        guard let existing else { return new }
        var record = new
        record.enabled = existing.enabled
        record.linkedTo = existing.linkedTo
        record.pinned = existing.pinned
        record.sidePanel = existing.sidePanel
        record.allowIncognito = existing.allowIncognito
        record.deniedPermissions = existing.deniedPermissions
        record.siteAccess = existing.siteAccess
        record.allowedSites = existing.allowedSites
        record.fileAccess = existing.fileAccess
        return record
    }

    /// WebKit detaches a context synchronously, but its worker can still answer
    /// messages under the same origin until the old WebContent process has exited.
    @MainActor
    private func stopForUpdate(_ id: String) async throws {
        guard let context = contexts[id] else { return }
        let pid = ProcessMemory.backgroundWebProcessPID(of: context)
        let pages = BrowserState.all.flatMap(\.allTabs).filter { $0.isAwake && $0.hostExtension === context }
        trace("update: worker \(pid ?? 0), pages \(pages.compactMap { $0.webView.flatMap(ProcessMemory.webContentPID) })")
        unload(id)
        // Open options pages can keep the old process alive. Park them on the same
        // placeholder used at session restore until the replacement loads.
        for tab in pages { tab.rebuildForExtension() }
        if let pid, ProcessMemory.sample(pid: pid) != nil {
            let stopped = await withCheckedContinuation { (reply: CheckedContinuation<Bool, Never>) in
                let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
                func finish(_ success: Bool) {
                    guard !source.isCancelled else { return }
                    source.cancel()
                    reply.resume(returning: success)
                }
                source.setEventHandler { finish(true) }
                source.setRegistrationHandler {
                    if ProcessMemory.sample(pid: pid) == nil { finish(true) }
                }
                source.activate()
                // A timeout fails the update. It never permits loading over a live worker.
                DispatchQueue.main.asyncAfter(deadline: .now() + 15) { finish(false) }
            }
            guard stopped else { throw InstallError.busy }
        }
        trace("update: stopped worker for \(id)")
        await clearCaches(forExtension: id)
    }

    @MainActor
    private func finishInstall(_ newRecord: ExtensionRecord, replacingWith folder: URL? = nil) async throws {
        let id = newRecord.id
        let existing = records.first { $0.id == id }
        let isUpdate = existing != nil
        // Keep space changes and concurrent installs from starting another load during teardown.
        guard loading.insert(id).inserted else { throw InstallError.busy }
        var replacement: ExtensionReplacement?
        var fileWasInstalled = false
        var stopped = false
        let subscriptions = ExtensionEventPush.shared.savedEvents(for: id)
        let record: ExtensionRecord
        do {
            if let existing {
                // Disabled extensions won't reach load(). Still check the new package.
                if !existing.enabled, let folder { _ = try await WKWebExtension(resourceBaseURL: folder) }
                try await stopForUpdate(id)
                stopped = true
                guard records.contains(where: { $0.id == id }) else { throw InstallError.cancelled }
            }
            if let folder {
                let destination = extensionsDirectory.appendingPathComponent(id, isDirectory: true)
                let fm = FileManager.default
                if fm.fileExists(atPath: destination.path) {
                    replacement = try ExtensionReplacement(destination: destination, candidate: folder)
                } else {
                    try fm.moveItem(at: folder, to: destination)
                    fileWasInstalled = true
                }
            }
            record = Self.preservingState(of: records.first { $0.id == id }, into: newRecord)
            iconCache[id] = nil
            if let index = records.firstIndex(where: { $0.id == id }) {
                records[index] = record
                saveRecords()
            }
            loading.remove(id)
            var reason: [String: Any] = ["reason": isUpdate ? "update" : "install"]
            if isUpdate, let previous = existing?.version, !previous.isEmpty { reason["previousVersion"] = previous }
            installReasons[id] = reason
            if let error = await load(record, reloaded: isUpdate, firstInstall: !isUpdate, checkingUpdate: isUpdate) { throw error }
            guard records.contains(where: { $0.id == id }) else { throw InstallError.cancelled }
            replacement?.commit()
        } catch {
            defer { loading.remove(id) }
            guard let existing else {
                if let replacement { try replacement.rollBack() }
                else if folder == nil { try? FileManager.default.removeItem(at: unpackedCopiesDirectory.appendingPathComponent(id)) }
                else if fileWasInstalled { try? FileManager.default.removeItem(at: directory(for: newRecord)) }
                throw error
            }
            guard stopped else { throw error }
            loading.insert(id)
            var workerStopped = true
            if contexts[id] != nil {
                do { try await stopForUpdate(id) }
                catch { workerStopped = false }
            }
            // If the user uninstalled during load, never resurrect it.
            guard let index = records.firstIndex(where: { $0.id == id }) else {
                replacement?.commit()
                throw InstallError.cancelled
            }
            try replacement?.rollBack()
            ExtensionEventPush.shared.restoreSavedEvents(subscriptions, for: id)
            let previous = Self.preservingState(of: records[index], into: existing)
            records[index] = previous
            saveRecords()
            iconCache[id] = nil
            // Never attach another worker over one still exiting under the same origin.
            guard workerStopped else { throw InstallError.busy }
            loading.remove(id)
            if let loadError = await load(previous, reloaded: true) {
                throw loadError
            }
            if replacement != nil { throw InstallError.rolledBack(previous.shownVersion, error.localizedDescription) }
            throw error
        }
        // WebKit doesn't tell a newly added extension it was installed (it does say onStartup).
        var installed: [String: Any] = ["reason": isUpdate ? "update" : "install"]
        if isUpdate, let previous = existing?.version, !previous.isEmpty { installed["previousVersion"] = previous }
        ExtensionEventPush.shared.emitWhenListening("runtime.onInstalled", args: [installed], to: record.id)
        if !isUpdate {
            SidePanelManager.shared.extensionInstalled(record.id)
            ExtensionEventPush.shared.emit("management.onInstalled", args: [ExtensionAPIBridge.shared.managementInfo(record)])
        }
        let name = self.records.first { $0.id == record.id }?.name ?? record.name
        self.browser.show(Toast(symbol: "puzzlepiece.extension.fill", text: isUpdate ? "Updated \(name)" : "Added \(name)"))
    }

    @MainActor
    private func confirmInstall(manifest: [String: Any], in folder: URL, origin: String) async -> Bool {
        var wanted: [String] = []
        for key in ["permissions", "host_permissions"] {
            wanted += (manifest[key] as? [Any] ?? []).compactMap { $0 as? String }
        }

        // WebKit lets extensions observe requests but not block or rewrite them from script, so
        // an extension built on that (uBlock Origin, most Firefox blockers) installs and opens
        // but does not filter anything. Better to say so now than to look broken later.
        var note: String?
        if wanted.contains("webRequestBlocking") {
            note = "This extension blocks requests in a way Tuff’s engine (WebKit) doesn’t support, "
                + "so that part of it won’t work. Tuff’s own blocker (Settings › Privacy) already stops ads and trackers."
        }

        return await PromptPresenter.present(Prompt(
            icon: Self.manifestIcon(manifest, in: folder),
            title: "Add “\(Self.rawName(manifest))”?",
            subtitle: "From \(origin)",
            itemsHeading: "It can:",
            items: Self.permissionSummary(manifest),
            note: note,
            confirmTitle: "Add Extension"
        ))
    }

    private static let permissionDescriptions: [(permissions: [String], symbol: String, text: String)] = [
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

    /// The extension's own icon from its manifest, around 64 px if available.
    static func manifestIcon(_ manifest: [String: Any], in folder: URL) -> NSImage? {
        let icons = (manifest["icons"] as? [String: Any] ?? [:]).compactMap { key, value -> (Int, String)? in
            guard let size = Int(key), let path = value as? String else { return nil }
            return (size, path)
        }
        let sorted = icons.sorted { $0.0 < $1.0 }
        guard let pick = sorted.first(where: { $0.0 >= 64 }) ?? sorted.last else { return nil }
        let base = folder.standardizedFileURL
        let file = base.appendingPathComponent(pick.1.hasPrefix("/") ? String(pick.1.dropFirst()) : pick.1).standardizedFileURL
        guard file.path.hasPrefix(base.path + "/"),
              let raw = NSImage(contentsOf: file) else { return nil }
        return rasterizeIcon(raw, pixels: 64) ?? raw
    }

    /// Rasterizes vector (SVG) or oversized extension icons into a compact bitmap so CoreSVG DOM
    /// trees and large PNGs aren't retained in memory.
    private static func rasterizeIcon(_ image: NSImage, pixels: Int) -> NSImage? {
        var rect = CGRect(x: 0, y: 0, width: pixels, height: pixels)
        guard let cg = image.cgImage(forProposedRect: &rect, context: nil, hints: nil),
              let ctx = CGContext(
                data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: pixels, height: pixels))
        guard let scaled = ctx.makeImage() else { return nil }
        let points = CGFloat(pixels) / 2
        return NSImage(cgImage: scaled, size: NSSize(width: points, height: points))
    }

    // MARK: Package helpers

    private static func download(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.setValue(AdvancedSettings.chromeUserAgent, forHTTPHeaderField: "User-Agent")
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

    private static func unzip(_ zip: URL, to destination: URL) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            process.arguments = ["-x", "-k", zip.path, destination.path]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            process.terminationHandler = { p in
                if p.terminationStatus == 0 {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: InstallError.badArchive)
                }
            }
            do { try process.run() } catch { continuation.resume(throwing: error) }
        }
    }

    private static func readManifest(in folder: URL) throws -> [String: Any] {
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

    private static func rawName(_ manifest: [String: Any]) -> String {
        (manifest["name"] as? String) ?? "Extension"
    }

    /// A Chrome-style ID (32 letters a–p) derived from a seed, for extensions that have no store ID.
    static func generatedID(from seed: String) -> String {
        let digest = SHA256.hash(data: Data(seed.utf8))
        let letters = Array("abcdefghijklmnop")
        return digest.prefix(16).map { "\(letters[Int($0 >> 4)])\(letters[Int($0 & 0x0F)])" }.joined()
    }

    /// Whether the extension has been explicitly approved by the user to run in Incognito windows.
    func isAllowedInIncognito(_ id: String) -> Bool {
        records.first(where: { $0.id == id })?.allowIncognito == true
    }

    /// Whether any enabled extension is explicitly approved for Incognito windows.
    var hasIncognitoExtensions: Bool {
        records.contains { $0.enabled && $0.allowIncognito == true }
    }

    /// All live Incognito windows registered with the extension controller.
    var privateBrowsers: [BrowserState] {
        additionalWindowAdapters.values.compactMap(\.browserRef).filter(\.isPrivate)
    }

    /// Returns the window adapter representing `state`.
    func windowAdapter(for state: BrowserState?) -> BrowserWindowAdapter {
        guard let state, state !== browser else { return windowAdapter }
        let key = ObjectIdentifier(state)
        if let existing = additionalWindowAdapters[key] { return existing }
        let created = BrowserWindowAdapter(browser: state)
        additionalWindowAdapters[key] = created
        return created
    }

    func registerWindow(_ state: BrowserState) {
        controller.didOpenWindow(windowAdapter(for: state))
    }

    func unregisterWindow(_ state: BrowserState) {
        for tab in state.allTabs { didClose(tab, windowIsClosing: true) }
        if let adapter = additionalWindowAdapters.removeValue(forKey: ObjectIdentifier(state)) {
            controller.didCloseWindow(adapter)
        }
    }

    // MARK: Toolbar actions

    func actions(for tab: Tab?) -> [ExtensionActionInfo] {
        let panels = SidePanelManager.shared
        let isPrivate = tab?.browser?.isPrivate ?? false
        return records.compactMap { record in
            guard record.enabled, let context = contexts[record.id] else { return nil }
            if isPrivate && record.allowIncognito != true { return nil }
            let manifest = context.webExtension.manifest
            let hasPanel = (tab?.browser ?? BrowserState.active) === browser && panels.hasPanel(record.id)
            // A Firefox extension whose only button is its sidebar still gets one here.
            guard hasPanel || manifest["action"] != nil || manifest["browser_action"] != nil || manifest["page_action"] != nil else { return nil }
            let action = context.action(for: tab)
            let size = CGSize(width: 18, height: 18)
            let icon = action?.icon(for: size) ?? context.webExtension.actionIcon(for: size) ?? context.webExtension.icon(for: size)
            let colors = ExtensionBadgeColors.shared.colors(for: record.id, tab: tab)
            return ExtensionActionInfo(
                id: record.id,
                name: action?.label.isEmpty == false ? action!.label : record.name,
                icon: icon,
                badge: action?.badgeText ?? "",
                badgeColor: colors.background,
                badgeTextColor: colors.text,
                enabled: action?.isEnabled ?? true,
                hasPanel: hasPanel,
                panelOpen: hasPanel && panels.openID == record.id && panels.isShowing,
                pinned: record.isPinned
            )
        }
    }

    /// Puts the buttons whose IDs are given in that order (dragged in the sidebar or toolbar).
    /// They swap among the places they already hold in `records`; other extensions stay put.
    func reorderActions(_ ids: [String]) {
        let slots = records.indices.filter { ids.contains(records[$0].id) }
        guard slots.count == ids.count else { return }
        var reordered = records
        for (slot, id) in zip(slots, ids) {
            guard let record = records.first(where: { $0.id == id }) else { return }
            reordered[slot] = record
        }
        guard reordered.map(\.id) != records.map(\.id) else { return }
        records = reordered
        saveRecords()
        revision += 1
    }

    /// Moves an extension's button between the sidebar and the page menu.
    func setPinned(_ pinned: Bool, id: String) {
        let wasPinned = records.first(where: { $0.id == id })?.isPinned ?? false
        update(id) { $0.pinned = pinned }
        revision += 1
        if wasPinned != pinned {
            ExtensionEventPush.shared.emit("action.onUserSettingsChanged", args: [["isOnToolbar": pinned]], to: id)
        }
    }

    func openPopup(for id: String) -> WKWebExtension.Action? {
        guard let action = openPopups[id] else { return nil }
        if action.popupPopover?.isShown == true { return action }
        openPopups.removeValue(forKey: id)
        if let observer = popupObservers.removeValue(forKey: id) {
            NotificationCenter.default.removeObserver(observer)
        }
        return nil
    }

    /// Runs an extension's action from somewhere other than its own button (the page menu), with
    /// any popup it opens hanging off `anchor`.
    func performAction(id: String, anchoredTo anchor: NSView?) {
        if let anchor { setAnchor(anchor, for: id) }
        performAction(id: id)
    }

    func setAnchor(_ view: NSView, for id: String) {
        anchors.setObject(view, forKey: id as NSString)
    }

    /// The view an action's button last handed over (for debug scripts).
    func anchor(for id: String) -> NSView? {
        anchors.object(forKey: id as NSString)
    }

    func performAction(id: String) {
        guard let context = contexts[id] else { return }
        let activeState = BrowserState.active
        if activeState.isPrivate {
            guard isAllowedInIncognito(id) else { return }
        }
        if let record = records.first(where: { $0.id == id }) {
            ExtensionClickAccess.shared.invoked(context, record: record, in: activeState.selectedTab)
        }
        if activeState === browser, SidePanelManager.shared.actionTogglesPanel(id) {
            trace("performAction \(id) toggles side panel")
            SidePanelManager.shared.toggle(id)
            return
        }
        let tab = activeState.selectedTab
        if let tab { context.userGesturePerformed(in: tab) }
        trace("performAction \(id) presentsPopup=\(context.action(for: tab)?.presentsPopup ?? false)")
        context.performAction(for: tab)
    }

    func openOptions(id: String) {
        guard let context = contexts[id], let url = context.optionsPageURL else { return }
        browser.newTab(url: url)
    }

    func hasOptions(id: String) -> Bool { contexts[id]?.optionsPageURL != nil }

    func contextMenuItems(for tab: Tab) -> [NSMenuItem] {
        contexts.values.flatMap { $0.menuItems(for: tab) }
    }

    func contextMenuItemsByExtension(for tab: Tab) -> [(extensionID: String, items: [NSMenuItem])] {
        let isPrivate = tab.browser?.isPrivate ?? false
        return contexts.compactMap { id, context in
            if isPrivate && !context.hasAccessToPrivateData { return nil }
            let items = context.menuItems(for: tab)
            return items.isEmpty ? nil : (id, items)
        }
    }

    /// Gives extensions a chance to handle a keyboard shortcut they registered.
    ///
    /// When several extensions claim the same keys, the one installed first wins (Chrome keeps
    /// the first registration too), so the outcome doesn't depend on dictionary order.
    func handleKeyEvent(_ event: NSEvent) -> Bool {
        let order = records.map(\.id)
        let ranked = contexts.sorted { a, b in
            (order.firstIndex(of: a.key) ?? .max, a.key) < (order.firstIndex(of: b.key) ?? .max, b.key)
        }
        for (id, context) in ranked {
            guard let command = context.command(for: event) else { continue }
            // A shortcut counts as a click for "When clicked" site access, as in Chrome.
            if let record = records.first(where: { $0.id == id }) {
                ExtensionClickAccess.shared.invoked(context, record: record, in: BrowserState.active.selectedTab)
            }
            // WebKit would run the action itself, skipping the side panel; send it the same
            // way a click on the toolbar button goes.
            let panels = SidePanelManager.shared
            // MV2 page actions are toolbar actions in Tuff, so `_execute_page_action` works like
            // the other two.
            let isAction = ["_execute_action", "_execute_browser_action", "_execute_page_action"].contains(command.id)
            if isAction, BrowserState.active === browser, panels.actionTogglesPanel(id) {
                panels.toggle(id)
                return true
            }
            if command.id == "_execute_sidebar_action", BrowserState.active === browser, panels.hasPanel(id) {
                panels.toggle(id)
                return true
            }
            if isAction, command.id == "_execute_page_action" {
                // WebKit may not know this MV2 name; run the action the same way a click does.
                context.performAction(for: BrowserState.active.selectedTab)
                return true
            }
            context.performCommand(command)
            return true
        }
        return false
    }

    // MARK: Tab events (browser → extensions)

    func didOpen(_ tab: Tab) { controller.didOpenTab(tab) }
    func didMove(_ tab: Tab, fromIndex: Int, from source: BrowserState? = nil) {
        controller.didMoveTab(tab, from: fromIndex, in: source.map { windowAdapter(for: $0) })
    }
    func didClose(_ tab: Tab, windowIsClosing: Bool = false) {
        controller.didCloseTab(tab, windowIsClosing: windowIsClosing)
        ExtensionClickAccess.shared.tabClosed(tab)
        guard tab.browser?.isPrivate != true else { return }
        SidePanelManager.shared.tabClosed(tab)
        ExtensionDebugger.shared.tabClosed(tab)
        ExtensionCapture.shared.tabClosed(tab)
        ExtensionDevTools.shared.tabClosed(tab)
        ExtensionWebAuthn.shared.cancelRequests(for: tab.webView)
    }
    func didActivate(_ tab: Tab, previous: Tab?) {
        controller.didActivateTab(tab, previousActiveTab: previous)
        if tab.browser === browser {
            SidePanelManager.shared.selectedTabChanged()
        }
    }
    func didChange(_ tab: Tab, properties: WKWebExtension.TabChangedProperties) {
        if properties.contains(.URL) { ExtensionClickAccess.shared.tabNavigated(tab) }
        controller.didChangeTabProperties(properties, for: tab)
        // The toolbar shows the selected tab's actions; a background tab navigating changes
        // nothing in it, and shouldn't make it rebuild every extension's button.
        if tab === tab.browser?.selectedTab, properties.contains(.URL) || properties.contains(.loading) { revision += 1 }
    }
    func didChangeFavicon(_ tab: Tab, url: String) {
        ExtensionEventPush.shared.emitFavIconUpdated(tab, favIconURL: url)
    }
}

extension ExtensionManager {
    /// Starts (once) the hidden page an extension's service worker uses to open WebSockets.
    fileprivate func startSocketRelay(for context: WKWebExtensionContext) {
        let id = context.uniqueIdentifier
        guard socketRelays[id] == nil, contexts[id] === context else { return }
        let url = context.baseURL.appendingPathComponent(ExtensionCompat.socketRelayPage)
        trace("socket relay starting for \(context.webExtension.displayName ?? id)")
        socketRelays[id] = SocketRelay(configuration: context.webViewConfiguration, url: url)
    }
}

private enum ExtensionRelatedWebViewGuard {
    static let install: Void = {
        let original = NSSelectorFromString("_setRelatedWebView:")
        let replacement = NSSelectorFromString("tuff_setRelatedWebView:")
        guard let originalMethod = class_getInstanceMethod(WKWebViewConfiguration.self, original),
              let replacementMethod = class_getInstanceMethod(ExtensionRelatedWebViewConfiguration.self, replacement),
              class_addMethod(
                WKWebViewConfiguration.self, replacement,
                method_getImplementation(replacementMethod), method_getTypeEncoding(replacementMethod)
              ),
              let addedMethod = class_getInstanceMethod(WKWebViewConfiguration.self, replacement) else { return }
        method_exchangeImplementations(originalMethod, addedMethod)
    }()
}

private final class ExtensionRelatedWebViewConfiguration: WKWebViewConfiguration {
    @objc(tuff_setRelatedWebView:)
    dynamic func setRelatedWebView(_ related: WKWebView?) {
        // WebKit also makes this assignment for its own background and popup views. Ignoring an invalid
        // relation lets those views use a separate process instead of aborting in WKWebView's initializer.
        if let related, related.configuration.websiteDataStore !== websiteDataStore { return }
        setRelatedWebView(related)
    }
}

extension ExtensionManager {
    /// A copy of an extension context's `webViewConfiguration` that WebKit will accept for a new web view,
    /// in `store` when given (the configuration's own store otherwise).
    ///
    /// WebKit relates every extension page to one already open so they share a web process: the background
    /// page, or, while that isn't running (an MV3 worker asleep), any other open page of the extension
    /// (`WebExtensionContext::relatedWebView`). That can be a side panel shown in another profile's store,
    /// and `WKWebView` init throws "Related web view … has data store … but configuration specifies a
    /// different data store", which aborts the app. A page whose related view is in another store gets a
    /// process of its own instead; the extension APIs work there all the same.
    static func extensionPageConfiguration(_ base: WKWebViewConfiguration, store: WKWebsiteDataStore? = nil) -> WKWebViewConfiguration {
        _ = ExtensionRelatedWebViewGuard.install
        let configuration = (base.copy() as? WKWebViewConfiguration) ?? base
        if let store { configuration.websiteDataStore = store }
        // Voice input in an extension's pages (TuffAgent's side panel) uses Tuff's speech recognition.
        PageSpeech.install(into: configuration.userContentController)
        let getter = NSSelectorFromString("_relatedWebView")
        let setter = NSSelectorFromString("_setRelatedWebView:")
        guard configuration.responds(to: getter), configuration.responds(to: setter),
              let related = configuration.perform(getter)?.takeUnretainedValue() as? WKWebView,
              related.configuration.websiteDataStore !== configuration.websiteDataStore else { return configuration }
        configuration.perform(setter, with: nil)
        return configuration
    }

    /// A configuration for a hidden, never-throttled extension page (socket relay, event relay,
    /// offscreen document). A copied `WKWebViewConfiguration` still shares its `WKPreferences`
    /// with the original, so setting the scheduling policy on it would also stop WebKit from
    /// throttling every other page of the extension (its popups, side panel, options tab).
    /// The relay gets preferences of its own instead.
    static func hiddenPageConfiguration(_ base: WKWebViewConfiguration) -> WKWebViewConfiguration {
        let configuration = extensionPageConfiguration(base)
        let shared = configuration.preferences
        let own: WKPreferences
        if shared.responds(to: #selector(NSCopying.copy(with:))), let copy = shared.copy() as? WKPreferences, copy !== shared {
            own = copy
        } else {
            own = WKPreferences()
            own.javaScriptCanOpenWindowsAutomatically = shared.javaScriptCanOpenWindowsAutomatically
            own.isFraudulentWebsiteWarningEnabled = shared.isFraudulentWebsiteWarningEnabled
        }
        own.inactiveSchedulingPolicy = .none
        configuration.preferences = own
        return configuration
    }
}

/// An off-screen web view showing an extension's socket relay page. It never sleeps, and comes
/// back if its web content process dies, since the extension's open sockets live in it.
final class SocketRelay: NSObject, WKNavigationDelegate {
    private var webView: WKWebView?
    private let url: URL

    init(configuration: WKWebViewConfiguration?, url: URL) {
        self.url = url
        super.init()
        guard let configuration = configuration.map(ExtensionManager.hiddenPageConfiguration) else { return }
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 10, height: 10), configuration: configuration)
        view.navigationDelegate = self
        webView = view
        view.load(URLRequest(url: url))
    }

    func stop() {
        webView?.stopLoading()
        webView?.navigationDelegate = nil
        webView = nil
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        webView.load(URLRequest(url: url))
    }
}

// MARK: - WKWebExtensionControllerDelegate

extension ExtensionManager: WKWebExtensionControllerDelegate {
    func webExtensionController(
        _ controller: WKWebExtensionController, openWindowsFor extensionContext: WKWebExtensionContext
    ) -> [any WKWebExtensionWindow] {
        [windowAdapter] + additionalWindowAdapters.values.filter { adapter in
            guard let state = adapter.browserRef else { return false }
            return !state.isPrivate || extensionContext.hasAccessToPrivateData
        }
    }

    func webExtensionController(
        _ controller: WKWebExtensionController, focusedWindowFor extensionContext: WKWebExtensionContext
    ) -> (any WKWebExtensionWindow)? {
        if !BrowserState.active.isPrivate || extensionContext.hasAccessToPrivateData {
            return windowAdapter(for: BrowserState.active)
        }
        return windowAdapter
    }

    func webExtensionController(
        _ controller: WKWebExtensionController, openNewTabUsing configuration: WKWebExtension.TabConfiguration,
        for extensionContext: WKWebExtensionContext, completionHandler: @escaping ((any WKWebExtensionTab)?, (any Error)?) -> Void
    ) {
        // chrome.sidePanel / browser.sidebarAction calls from the compatibility shim.
        if let url = configuration.url, url.scheme == SidePanelManager.bridgeScheme {
            completionHandler(nil, SidePanelManager.shared.handleBridge(url, context: extensionContext))
            return
        }
        // Native API calls from the compatibility shim (history, topSites, browsingData, management).
        if let url = configuration.url, url.scheme == ExtensionAPIBridge.scheme {
            let window = (configuration.window as? BrowserWindowAdapter)?.browser
            ExtensionAPIBridge.shared.handle(url, context: extensionContext, sessionWindow: window) { error in
                completionHandler(nil, error)
            }
            return
        }
        trace("openNewTab \(configuration.url?.absoluteString ?? "-")")
        let parent = configuration.parentTab as? Tab
        let index = configuration.index == NSNotFound ? nil : configuration.index
        let targetBrowser: BrowserState = {
            let state = (configuration.window as? BrowserWindowAdapter)?.browser ?? parent?.browser ?? BrowserState.active
            if !state.isPrivate || extensionContext.hasAccessToPrivateData { return state }
            return browser
        }()
        let tab = targetBrowser.newTab(
            url: configuration.url, select: configuration.shouldBeActive, after: parent?.browser === targetBrowser ? parent : nil,
            extensionIndex: index, pinned: configuration.shouldBePinned
        )
        tab.readerModeRequested = configuration.shouldReaderModeBeActive
        if configuration.shouldBeMuted { tab.setMuted(true) }
        completionHandler(tab, nil)
    }

    func webExtensionController(
        _ controller: WKWebExtensionController, openNewWindowUsing configuration: WKWebExtension.WindowConfiguration,
        for extensionContext: WKWebExtensionContext, completionHandler: @escaping ((any WKWebExtensionWindow)?, (any Error)?) -> Void
    ) {
        trace("openNewWindow type=\(configuration.windowType.rawValue) urls=\(configuration.tabURLs) tabs=\(configuration.tabs.count) private=\(configuration.shouldBePrivate)")
        if configuration.shouldBePrivate {
            if let delegate = AppDelegate.shared {
                let urls = configuration.tabURLs
                let incognito = delegate.openIncognitoWindow(url: urls.first)
                for url in urls.dropFirst() { incognito.newTab(url: url, select: false) }
                completionHandler(extensionContext.hasAccessToPrivateData ? windowAdapter(for: incognito) : nil, nil)
                return
            }
            completionHandler(nil, nil)
            return
        }
        guard configuration.tabs.isEmpty else {
            completionHandler(nil, NSError(domain: "Tuff.Extensions", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Moving existing tabs between windows isn’t supported."
            ]))
            return
        }
        guard let state = AppDelegate.shared?.openWindow(urls: configuration.tabURLs, focused: configuration.shouldBeFocused) else {
            completionHandler(nil, nil)
            return
        }
        let adapter = windowAdapter(for: state)
        adapter.setFrame(configuration.frame, for: extensionContext) { _ in }
        adapter.setWindowState(configuration.windowState, for: extensionContext) { _ in }
        completionHandler(adapter, nil)
    }

    func webExtensionController(
        _ controller: WKWebExtensionController, openOptionsPageFor extensionContext: WKWebExtensionContext,
        completionHandler: @escaping ((any Error)?) -> Void
    ) {
        if let url = extensionContext.optionsPageURL { browser.newTab(url: url) }
        completionHandler(nil)
    }

    private func ask(_ context: WKWebExtensionContext, _ items: [Prompt.Item], answer: @escaping (Bool) -> Void) {
        let prompt = Prompt(
            icon: context.webExtension.icon(for: CGSize(width: 64, height: 64)),
            title: "“\(context.webExtension.displayName ?? "An extension")” wants additional access",
            itemsHeading: "It’s asking to:",
            items: items,
            confirmTitle: "Allow",
            cancelTitle: "Don’t Allow"
        )
        Task { @MainActor in answer(await PromptPresenter.present(prompt)) }
    }

    func requestNativePermissions(
        _ names: [String], context: WKWebExtensionContext, completion: @escaping (Bool) -> Void
    ) {
        guard !names.isEmpty else { completion(false); return }
        let current = context.currentPermissions
        if names.allSatisfy({ current.contains(WKWebExtension.Permission(rawValue: $0)) }) { completion(true); return }
        let optional = Set(context.webExtension.manifest["optional_permissions"] as? [String] ?? [])
        guard Set(names).isSubset(of: optional) else { completion(false); return }
        var items = Self.permissionSummary(["permissions": names])
        if items.isEmpty { items = [.init(symbol: "puzzlepiece.extension", text: "Use " + names.joined(separator: ", "))] }
        ask(context, items) { granted in
            if granted {
                for name in names {
                    context.setPermissionStatus(.grantedExplicitly, for: WKWebExtension.Permission(rawValue: name))
                }
            }
            completion(granted)
        }
    }

    func webExtensionController(
        _ controller: WKWebExtensionController, promptForPermissions permissions: Set<WKWebExtension.Permission>,
        in tab: (any WKWebExtensionTab)?, for extensionContext: WKWebExtensionContext,
        completionHandler: @escaping (Set<WKWebExtension.Permission>, Date?) -> Void
    ) {
        var items = Self.permissionSummary(["permissions": permissions.map(\.rawValue)])
        let described = Set(Self.permissionDescriptions.flatMap(\.permissions))
        let others = permissions.map(\.rawValue).filter { !described.contains($0) }.sorted()
        if !others.isEmpty { items.append(.init(symbol: "puzzlepiece.extension", text: "Use " + others.joined(separator: ", "))) }
        ask(extensionContext, items) { completionHandler($0 ? permissions : [], nil) }
    }

    func webExtensionController(
        _ controller: WKWebExtensionController, promptForPermissionToAccess urls: Set<URL>,
        in tab: (any WKWebExtensionTab)?, for extensionContext: WKWebExtensionContext,
        completionHandler: @escaping (Set<URL>, Date?) -> Void
    ) {
        // Sites the user kept from it in its site access settings: as in Chrome, a click on its
        // button grants them, not a card.
        if let record = records.first(where: { $0.id == extensionContext.uniqueIdentifier }), record.access != .all {
            completionHandler([], nil)
            return
        }
        let hosts = Set(urls.compactMap { $0.host }).sorted()
        let shown = hosts.prefix(4).joined(separator: ", ") + (hosts.count > 4 ? " and \(hosts.count - 4) more" : "")
        ask(extensionContext, [.init(symbol: "globe", text: "Read and change your data on \(shown)")]) {
            completionHandler($0 ? urls : [], nil)
        }
    }

    func webExtensionController(
        _ controller: WKWebExtensionController, promptForPermissionMatchPatterns matchPatterns: Set<WKWebExtension.MatchPattern>,
        in tab: (any WKWebExtensionTab)?, for extensionContext: WKWebExtensionContext,
        completionHandler: @escaping (Set<WKWebExtension.MatchPattern>, Date?) -> Void
    ) {
        var items = Self.permissionSummary(["host_permissions": matchPatterns.map(\.string)])
        if items.isEmpty {
            items = [.init(symbol: "globe", text: "Read and change your data on " + matchPatterns.map(\.string).sorted().prefix(4).joined(separator: ", "))]
        }
        ask(extensionContext, items) { completionHandler($0 ? matchPatterns : [], nil) }
    }

    func webExtensionController(
        _ controller: WKWebExtensionController, didUpdate action: WKWebExtension.Action,
        forExtensionContext context: WKWebExtensionContext
    ) {
        revision += 1
    }

    func webExtensionController(
        _ controller: WKWebExtensionController, presentActionPopup action: WKWebExtension.Action,
        for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void
    ) {
        trace("presentActionPopup popover=\(action.popupPopover != nil)")
        guard let popover = action.popupPopover else {
            completionHandler(NSError(domain: "Tuff", code: 1, userInfo: [NSLocalizedDescriptionKey: "No popup"]))
            return
        }
        popover.behavior = .transient
        let id = context.uniqueIdentifier
        openPopups[id] = action
        if let old = popupObservers.removeValue(forKey: id) {
            NotificationCenter.default.removeObserver(old)
        }
        popupObservers[id] = NotificationCenter.default.addObserver(
            forName: NSPopover.didCloseNotification, object: popover, queue: .main
        ) { [weak self] _ in
            self?.openPopups.removeValue(forKey: id)
            if let obs = self?.popupObservers.removeValue(forKey: id) {
                NotificationCenter.default.removeObserver(obs)
            }
        }
        if let anchor = anchors.object(forKey: id as NSString), anchor.window != nil {
            popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
        } else if let content = browser.window?.contentView {
            let rect = NSRect(x: 24, y: content.bounds.maxY - 60, width: 1, height: 1)
            popover.show(relativeTo: rect, of: content, preferredEdge: .maxX)
        }
        completionHandler(nil)
    }

    func webExtensionController(
        _ controller: WKWebExtensionController, sendMessage message: Any,
        toApplicationWithIdentifier applicationIdentifier: String?, for extensionContext: WKWebExtensionContext,
        replyHandler: @escaping (Any?, (any Error)?) -> Void
    ) {
        if applicationIdentifier == "tuff.socketrelay" {
            startSocketRelay(for: extensionContext)
            replyHandler(["started": true], nil)
            return
        }
        #if DEBUG
        if applicationIdentifier == "tuff.debug" {
            if let body = message as? [String: Any] {
                trace("console[\(body["level"] as? String ?? "?")] \(body["text"] as? String ?? "")")
            }
            replyHandler(nil, nil)
            return
        }
        #endif
        trace("sendNativeMessage to \(applicationIdentifier ?? "-")")
        guard let name = applicationIdentifier,
              let host = NativeMessagingHost(application: name, context: extensionContext) else {
            replyHandler(nil, NativeMessagingHost.notFound(applicationIdentifier))
            return
        }
        var finished = false
        host.onMessage = { reply in
            guard !finished else { return }
            finished = true
            replyHandler(reply, nil)
            host.stop()
        }
        host.onExit = { error in
            guard !finished else { return }
            finished = true
            replyHandler(nil, error ?? NativeMessagingHost.error(3, "Native host has exited."))
        }
        host.start()
        do {
            try host.send(message)
        } catch {
            guard !finished else { return }
            finished = true
            host.stop()
            replyHandler(nil, error)
        }
    }

    func webExtensionController(
        _ controller: WKWebExtensionController, connectUsing port: WKWebExtension.MessagePort,
        for extensionContext: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void
    ) {
        trace("connectNative to \(port.applicationIdentifier ?? "-")")
        guard let name = port.applicationIdentifier,
              let host = NativeMessagingHost(application: name, context: extensionContext) else {
            completionHandler(NativeMessagingHost.notFound(port.applicationIdentifier))
            return
        }
        let key = ObjectIdentifier(port)
        nativePorts[key] = (extensionID: extensionContext.uniqueIdentifier, host: host)
        host.onMessage = { [weak port] message in port?.sendMessage(message, completionHandler: nil) }
        host.onExit = { [weak self, weak port] error in
            port?.disconnect(throwing: error)
            self?.nativePorts[key] = nil
        }
        port.messageHandler = { [weak self, weak host, weak port] message, _ in
            guard let message, let host else { return }
            do {
                try host.send(message)
            } catch {
                host.stop()
                port?.disconnect(throwing: error)
                self?.nativePorts[key] = nil
            }
        }
        port.disconnectHandler = { [weak self, weak host] _ in
            host?.stop()
            self?.nativePorts[key] = nil
        }
        host.start()
        completionHandler(nil)
    }
}
