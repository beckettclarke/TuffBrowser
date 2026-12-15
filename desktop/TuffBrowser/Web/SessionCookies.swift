import Foundation
import WebKit

/// Keeps cookies with no expiry date ("session" cookies) across a quit, as Chrome and Firefox do
/// when they reopen last time's tabs. Many sites sign you in with one (Schoology and other
/// school portals, some banks), and WebKit keeps them only in its network process's memory, so
/// without this every quit signs you out of them.
///
/// With Settings → General → "Reopen tabs" on, each profile's session cookies are written at quit
/// and once a minute (AES-GCM sealed, like passwords), and put back at launch before the first page
/// loads. Cookies of sites set to clear at quit are left out; Incognito keeps nothing.
/// Deliberately not in backups: a backup's `cookies.json` already has them, read from the live store.
enum SessionCookies {
    private static let fileName = "session-cookies.sealed"
    private static let vault = SealedFolder(folder: Paths.appSupport, keyName: "session-cookies.key")
    /// What was last read or written, so an unchanged minute writes nothing.
    private static var lastSaved: Data?
    private static var timer: Timer?
    /// Set by `restore`: until then the profiles aren't loaded, and a save would wipe the file.
    private static var started = false

    private static var enabled: Bool { AppSettings.shared.general.restoreSession }

    /// Puts last time's session cookies back into the profiles' stores, then starts saving them.
    /// Called once the profiles are known and before any tab loads: the cookies are handed to
    /// WebKit's network process ahead of the first page's requests, so nothing waits on them.
    static func restore(into profiles: [Profile]) {
        guard !started else { return }
        started = true
        startTimer()
        guard enabled else {
            forget()
            return
        }
        guard let data = vault.read(fileName),
              let sets = try? JSONDecoder().decode([BackupCookieSet].self, from: data) else { return }
        lastSaved = data
        let kept = profiles.filter { !$0.isPrivate }
        for set in sets {
            // A web app's profile is new each launch; it always uses the shared store.
            guard let profile = kept.first(where: { $0.id == set.profile }) ?? (set.shared ? kept.first(where: \.usesSharedStore) : nil)
            else { continue }
            let store = profile.dataStore.httpCookieStore
            for cookie in set.cookies.compactMap(\.httpCookie) { store.setCookie(cookie) }
        }
    }

    /// Writes every profile's session cookies, then calls `done`.
    static func save(then done: @escaping () -> Void = {}) {
        guard started else {
            done()
            return
        }
        guard enabled else {
            forget()
            done()
            return
        }
        let profiles = BrowserState.shared.profiles.filter { !$0.isPrivate }
        var sets: [BackupCookieSet] = []
        let group = DispatchGroup()
        for profile in profiles {
            group.enter()
            profile.dataStore.httpCookieStore.getAllCookies { cookies in
                let session = cookies
                    .filter { $0.isSessionOnly && !SiteSettings.shared.clearsAtQuit($0) }
                    .sorted { ($0.domain, $0.name, $0.path) < ($1.domain, $1.name, $1.path) }
                    .map(BackupCookie.init)
                if !session.isEmpty {
                    sets.append(BackupCookieSet(profile: profile.id, shared: profile.usesSharedStore, cookies: session))
                }
                group.leave()
            }
        }
        group.notify(queue: .main) {
            defer { done() }
            sets.sort { $0.profile.uuidString < $1.profile.uuidString }
            guard let data = try? JSONEncoder().encode(sets), data != lastSaved else { return }
            if sets.isEmpty {
                vault.remove(fileName)
            } else {
                vault.write(data, to: fileName)
            }
            lastSaved = data
        }
    }

    private static func forget() {
        guard lastSaved != nil || FileManager.default.fileExists(atPath: Paths.appSupport.appendingPathComponent(fileName).path) else { return }
        vault.remove(fileName)
        lastSaved = nil
    }

    /// Once a minute, so a crash or a logout (which doesn't wait for the save at quit) loses
    /// little. A save asks the network process for the cookies and writes only when they changed.
    private static func startTimer() {
        guard timer == nil else { return }
        let t = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { _ in save() }
        t.tolerance = 15
        timer = t
    }
}
