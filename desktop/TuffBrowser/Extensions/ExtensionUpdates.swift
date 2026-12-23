import Foundation

/// Keeps store-installed extensions current, the way Chrome and Firefox do: a check shortly
/// after launch and then every few hours, asking each store for the latest version and
/// reinstalling (keeping the extension's data, links and pin) only when it is newer.
extension ExtensionManager {
    /// How often installed extensions are checked against their store.
    static let updateInterval: TimeInterval = 5 * 60 * 60

    private static let lastCheckKey = "ExtensionsLastUpdateCheck"

    /// Starts the periodic check. Safe to call more than once.
    func scheduleUpdateChecks() {
        guard updateTimer == nil else { return }
        #if DEBUG
        if ProcessInfo.processInfo.environment["TUFF_NO_EXTENSION_UPDATES"] != nil { return }
        #endif
        let last = UserDefaults.standard.object(forKey: Self.lastCheckKey) as? Date ?? .distantPast
        // Don't compete with launch: the first check waits a minute, or until the interval is up.
        let firstDelay = max(60, Self.updateInterval - Date().timeIntervalSince(last))
        let firstTimer = Timer.scheduledTimer(withTimeInterval: firstDelay, repeats: false) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in await self.checkForUpdates() }
            let repeating = Timer.scheduledTimer(withTimeInterval: Self.updateInterval, repeats: true) { [weak self] _ in
                Task { @MainActor in await self?.checkForUpdates() }
            }
            repeating.tolerance = Self.updateInterval * 0.15
            self.updateTimer = repeating
        }
        firstTimer.tolerance = min(60, firstDelay * 0.15)
        updateTimer = firstTimer
    }

    /// Checks every store extension and installs the newer ones, unless automatic updates are
    /// off in Settings. Returns the names updated.
    @MainActor @discardableResult
    func checkForUpdates() async -> [String] {
        guard AppSettings.shared.general.autoUpdateExtensions else { return [] }
        UserDefaults.standard.set(Date(), forKey: Self.lastCheckKey)
        var updated: [String] = []
        for record in records where record.storeID != nil && record.source != .unpacked {
            guard let latest = await Self.latestVersion(of: record),
                  Self.isVersion(latest, newerThan: record.version) else {
                Self.forgetAnnouncedUpdate(record.id)
                continue
            }
            if offerUpdate(record, version: latest) { continue }
            if await updateNow(record) { updated.append(record.name) }
        }
        return updated
    }

    // MARK: runtime.onUpdateAvailable

    private static let announcedKey = "ExtensionsAnnouncedUpdates"
    /// extension id -> the version it was told about this run, which waits for `runtime.reload()`.
    private static var waitingUpdates: [String: String] = [:]

    /// Chrome lets an extension that listens for `runtime.onUpdateAvailable` choose its moment: it
    /// is told about the new version, which is installed when it calls `runtime.reload()` or when
    /// the browser next starts. Returns whether the update waits.
    @MainActor
    func offerUpdate(_ record: ExtensionRecord, version: String) -> Bool {
        if Self.waitingUpdates[record.id] != nil { return true }
        var announced = UserDefaults.standard.dictionary(forKey: Self.announcedKey) as? [String: String] ?? [:]
        // Told before Tuff last quit: this is the restart it was waiting for.
        if announced[record.id] != nil {
            Self.forgetAnnouncedUpdate(record.id)
            return false
        }
        guard ExtensionEventPush.shared.isListening(extensionID: record.id, to: "runtime.onUpdateAvailable") else { return false }
        Self.waitingUpdates[record.id] = version
        announced[record.id] = version
        UserDefaults.standard.set(announced, forKey: Self.announcedKey)
        ExtensionEventPush.shared.emit("runtime.onUpdateAvailable", args: [["version": version]], to: record.id)
        return true
    }

    /// An extension with an update waiting reloaded itself (`runtime.reload()`): installs the
    /// update, which reloads it again on the new version. Returns whether there was one.
    func installWaitingUpdate(id: String) -> Bool {
        guard Self.waitingUpdates.removeValue(forKey: id) != nil,
              let record = records.first(where: { $0.id == id }) else { return false }
        Self.forgetAnnouncedUpdate(id)
        Task { @MainActor in await updateNow(record) }
        return true
    }

    private static func forgetAnnouncedUpdate(_ id: String) {
        guard var announced = UserDefaults.standard.dictionary(forKey: announcedKey) as? [String: String],
              announced.removeValue(forKey: id) != nil else { return }
        UserDefaults.standard.set(announced, forKey: announcedKey)
    }

    /// The menu's "Check for Update": installs a newer version if the store has one, and says
    /// so either way.
    func updateFromStore(id: String) {
        guard let record = records.first(where: { $0.id == id }) else { return }
        if record.source == .unpacked { reload(id: id); return }
        guard record.storeID != nil else { return }
        Task { @MainActor in
            status = "Checking for updates…"
            let latest = await Self.latestVersion(of: record)
            status = nil
            if let latest, !Self.isVersion(latest, newerThan: record.version) {
                BrowserState.shared.show(Toast(symbol: "checkmark.circle", text: "\(record.name) is up to date (\(record.shownVersion))"))
                return
            }
            // A newer version, or the store couldn't say: reinstall from the store.
            await updateNow(record)
        }
    }

    @MainActor @discardableResult
    private func updateNow(_ record: ExtensionRecord) async -> Bool {
        guard let storeID = record.storeID else { return false }
        switch record.source {
        case .chrome: return await installNow(.chrome(id: storeID), confirm: false)
        case .edge: return await installNow(.edge(id: storeID), confirm: false)
        case .firefox: return await installNow(.firefox(slug: storeID), confirm: false)
        case .unpacked: return false
        }
    }
}
