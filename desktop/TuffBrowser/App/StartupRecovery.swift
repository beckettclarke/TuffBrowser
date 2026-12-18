import Foundation

/// A short-lived marker per profile. A crash after startup or a normal quick quit
/// leaves no strike against the next launch. Web apps and duplicate processes opt out.
struct StartupRecovery {
    private let marker: URL
    private(set) var interruptions = 0

    init(directory: URL) {
        marker = directory.appendingPathComponent("startup-in-progress")
    }

    mutating func begin() {
        interruptions = min(3, Int((try? Data(contentsOf: marker))?.first ?? 0))
        mark(interruptions + 1)
    }

    var shouldRecover: Bool { interruptions >= 2 }
    /// Even constructing the restored models may have failed on the last attempt.
    var bypassSession: Bool { interruptions >= 3 }

    func recoverOnRestart() { mark(2) }

    private func mark(_ count: Int) {
        do { try Data([UInt8(count)]).write(to: marker, options: .atomic) }
        catch { NSLog("Tuff: couldn’t mark startup: %@", error.localizedDescription) }
    }

    func finish() { try? FileManager.default.removeItem(at: marker) }
}
