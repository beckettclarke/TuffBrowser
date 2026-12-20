import Foundation
import WebKit

/// Restarts an extension whose background WebKit has given up on.
///
/// When a service worker fails to start, WebKit records `backgroundContentFailedToLoad` but keeps
/// the dead worker, and with it every event and message waiting for it. It won't start another
/// worker while that one exists, and lets it go only after 30 s in which nothing was sent to the
/// extension; each message restarts the wait. So an extension whose worker failed once stayed dead
/// for as long as pages kept talking to it. Dark Reader left every new page under its flat dark
/// placeholder (its content script waits for the worker to say whether to theme the page) until a
/// click on its button happened to come after a quiet spell, and the worker that click started
/// finally answered.
///
/// There is no public way to make WebKit drop the dead worker (a service worker's view can't be
/// given a page to load, and ending its process left WebKit waiting on it), so the extension is
/// restarted as the memory monitor restarts one. Extensions are told they were updated
/// (`runtime.onInstalled`), which is when they reach the tabs already open: Dark Reader answers
/// every page again.
final class ExtensionWorkerRecovery {
    static let shared = ExtensionWorkerRecovery()

    /// How long each restart in a spell of failures waits: one that failed for a moment (a busy
    /// Mac) is going again at once, and one that fails every time stops being restarted.
    private static let delays: [TimeInterval] = [1, 5, 20, 60]
    /// A spell of failures ends this long after it began.
    private static let spell: TimeInterval = 10 * 60

    private var observers: [String: NSObjectProtocol] = [:]
    /// Kept across the restarts themselves, so an extension that never starts isn't restarted forever.
    private var attempts: [String: (count: Int, since: Date)] = [:]
    private var scheduled: Set<String> = []

    func extensionLoaded(_ id: String, context: WKWebExtensionContext) {
        guard context.webExtension.hasBackgroundContent else { return }
        extensionUnloaded(id)
        observers[id] = NotificationCenter.default.addObserver(
            forName: WKWebExtensionContext.errorsDidUpdateNotification, object: context, queue: .main
        ) { [weak self, weak context] _ in
            guard let self, let context else { return }
            self.errorsChanged(id, context: context)
        }
        // Its first start may already have failed.
        errorsChanged(id, context: context)
    }

    func extensionUnloaded(_ id: String) {
        if let observer = observers.removeValue(forKey: id) { NotificationCenter.default.removeObserver(observer) }
        scheduled.remove(id)
    }

    static func workerFailed(_ context: WKWebExtensionContext) -> Bool {
        context.errors.contains {
            let error = $0 as NSError
            return error.domain == WKWebExtensionContext.errorDomain
                && error.code == WKWebExtensionContext.Error.backgroundContentFailedToLoad.rawValue
        }
    }

    private func errorsChanged(_ id: String, context: WKWebExtensionContext) {
        guard Self.workerFailed(context), !scheduled.contains(id) else { return }
        let manager = ExtensionManager.shared
        let now = Date()
        var entry = attempts[id] ?? (0, now)
        if now.timeIntervalSince(entry.since) > Self.spell { entry = (0, now) }
        guard entry.count < Self.delays.count else {
            manager.trace("worker recovery: \(id) keeps failing to start, left alone")
            return
        }
        let delay = Self.delays[entry.count]
        entry.count += 1
        attempts[id] = entry
        scheduled.insert(id)
        manager.trace("worker recovery: \(id) failed to start, restart \(entry.count) in \(delay)s")
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak context] in
            guard let self, self.scheduled.remove(id) != nil else { return }
            // Still the same load, and nothing has started the worker since (a later start clears the error).
            guard let context, manager.contexts[id] === context, Self.workerFailed(context) else { return }
            manager.restartAfterFailedWorker(id: id)
        }
    }
}
