import Foundation
import Observation

enum BackupFrequency: String, CaseIterable {
    case off = "Off", daily = "Daily", weekly = "Weekly"

    func due(last: Date?, now: Date) -> Bool {
        guard self != .off else { return false }
        guard let last else { return true }
        return now.timeIntervalSince(last) >= (self == .daily ? 1 : 7) * 86_400
    }
}

/// Local to this Mac. Restoring somebody else's settings must never opt a user in.
/// Only files created by this schedule participate in rotation.
@MainActor @Observable
final class AutomaticBackups {
    static let shared = AutomaticBackups()
    static let items: Set<BackupItem> = [.settings, .spaces, .tabs, .bookmarks]
    private static let preference = "TuffAutomaticBackupFrequency"
    private static let limit = 7
    let directory = Paths.appSupport.appendingPathComponent("Automatic Backups", isDirectory: true)
    private(set) var last: Date?
    private(set) var failure: String?
    private(set) var working = false
    @ObservationIgnored private var timer: Timer?

    var frequency = BackupFrequency(rawValue: UserDefaults.standard.string(forKey: preference) ?? "") ?? .off {
        didSet {
            UserDefaults.standard.set(frequency.rawValue, forKey: Self.preference)
            failure = nil
            schedule(delay: 0)
        }
    }

    func start() {
        refresh()
        schedule(delay: 45)
    }

    private func schedule(delay: TimeInterval) {
        timer?.invalidate()
        timer = nil
        guard frequency != .off, BrowserState.shared.recoveryReason == nil, !WebAppMode.isActive else { return }
        // Also catches up after sleep and retries failures without waiting another day.
        let timer = Timer(fire: Date().addingTimeInterval(delay), interval: 900, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.runIfDue() }
        }
        timer.tolerance = 30
        RunLoop.main.add(timer, forMode: .default)
        self.timer = timer
    }

    static func filename(at date: Date) -> String {
        "Tuff Auto \(Int(date.timeIntervalSince1970)) \(UUID().uuidString).tuffbackup"
    }

    static func copies(in directory: URL) throws -> [(url: URL, date: Date)] {
        let urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey])
        return urls.compactMap { url -> (URL, Date)? in
            guard url.pathExtension == "tuffbackup",
                  (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return nil }
            let parts = url.deletingPathExtension().lastPathComponent.components(separatedBy: " ")
            guard parts.count == 4, parts[0] == "Tuff", parts[1] == "Auto",
                  let seconds = Int(parts[2]), UUID(uuidString: parts[3]) != nil else { return nil }
            return (url, Date(timeIntervalSince1970: Double(seconds)))
        }.sorted { $0.1 > $1.1 }
    }

    static func prune(in directory: URL) throws {
        for copy in try copies(in: directory).dropFirst(limit) {
            try FileManager.default.removeItem(at: copy.url)
        }
    }

    func refresh() {
        last = try? Self.copies(in: directory).first?.date
    }

    func runIfDue() async {
        guard !working, frequency != .off, BrowserState.shared.restored,
              BrowserState.shared.recoveryReason == nil, !WebAppMode.isActive else { return }
        working = true
        defer { working = false }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
            last = try Self.copies(in: directory).first?.date
            let now = Date()
            if frequency.due(last: last, now: now) {
                let file = directory.appendingPathComponent(Self.filename(at: now))
                try await BackupBuilder.create(items: Self.items, to: file, password: nil)
                last = now
            }
            try Self.prune(in: directory)
            failure = nil
        } catch {
            failure = error.localizedDescription
        }
    }
}
