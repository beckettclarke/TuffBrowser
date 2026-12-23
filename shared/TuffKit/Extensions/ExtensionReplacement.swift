import Foundation
import WebKit

/// Keep the previous package beside the live one until WebKit accepts its replacement.
/// The installer's temporary staging directory can disappear as soon as installation returns.
struct ExtensionReplacement {
    let destination: URL
    private let backup: URL

    init(destination: URL, candidate: URL) throws {
        self.destination = destination
        backup = destination.deletingLastPathComponent().appendingPathComponent(".previous-" + UUID().uuidString)
        _ = try FileManager.default.replaceItemAt(destination, withItemAt: candidate,
                                                   backupItemName: backup.lastPathComponent,
                                                   options: [.withoutDeletingBackupItem])
    }

    func commit() { try? FileManager.default.removeItem(at: backup) }

    func rollBack() throws {
        _ = try FileManager.default.replaceItemAt(destination, withItemAt: backup)
    }
}

extension ExtensionReplacement {
    /// WebKit can report a failed worker through context.errors without ever
    /// completing loadBackgroundContent. Check both paths and bound the wait.
    @MainActor
    static func checkBackground(_ context: WKWebExtensionContext) async throws {
        var result: Result<Void, Error>?
        func startWorker() {
            context.loadBackgroundContent { error in
                result = error.map { .failure($0) } ?? .success(())
            }
        }
        startWorker()
        let deadline = ContinuousClock.now + .seconds(12)
        while true {
            // Worker script errors can arrive shortly after the load callback.
            let completed = result
            try await Task.sleep(for: .milliseconds(completed == nil ? 100 : 500))
            if let failure = context.errors.first(where: {
                ($0 as NSError).domain == WKWebExtensionContext.errorDomain &&
                ($0 as NSError).code == WKWebExtensionContext.Error.backgroundContentFailedToLoad.rawValue
            }) { throw failure }
            if let completed { return try completed.get() }
            if ContinuousClock.now >= deadline { throw URLError(.timedOut) }
        }
    }
}
