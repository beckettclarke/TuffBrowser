import CryptoKit
import Foundation
import Observation

/// The user's own filter rules ("My filter rules", Settings → Privacy & Security), in the
/// Adblock Plus / uBlock Origin syntax `FilterListParser` reads.
///
/// They're kept as plain text in `my-filters.txt` and compiled into rule lists of their own
/// (`ContentBlocker.applyUserFilters`), so a change takes a moment instead of the seconds the big
/// lists take. Exceptions can't stay only there: WebKit runs each rule list on its own, and an
/// `@@` or `#@#` (an `ignore-previous-rules`) only undoes rules in its own list. So the exception
/// lines also go into the built-in lists, which are built again from their copies on disk when
/// those lines change (`ContentBlocker.refreshIfNeeded(offline:)`).
@Observable
final class UserFilters {
    static let shared = UserFilters()

    enum State: Equatable { case idle, applying, applied, failed(String) }

    /// The rules as saved.
    private(set) var text: String
    /// Lines left out, and why.
    var problems: [FilterListParser.Problem] = []
    var state: State = .idle
    /// The built-in lists are being built again with changed exceptions.
    var rebuildingForExceptions = false
    /// The exception lines the lists were last asked to carry.
    @ObservationIgnored var appliedExceptions = ""
    /// Bumped by each apply, so an older one finishing late changes nothing.
    @ObservationIgnored var generation = 0

    static var file: URL { Paths.appSupport.appendingPathComponent("my-filters.txt") }

    init() {
        text = Self.read(Self.file)
    }

    /// The file's text; empty when there is none. One that isn't text Tuff can read is set aside
    /// (`DataFile.setAside`) rather than taken for no rules and saved over.
    static func read(_ url: URL) -> String {
        guard FileManager.default.fileExists(atPath: url.path) else { return "" }
        guard let data = try? Data(contentsOf: url), let text = String(data: data, encoding: .utf8) else {
            DataFile.setAside(url)
            return ""
        }
        return text
    }

    /// Saves the rules (no file for none). False if they couldn't be written.
    func write(_ newText: String) -> Bool {
        let url = Self.file
        do {
            if newText.trimmed.isEmpty {
                if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
            } else {
                try Data(newText.utf8).write(to: url, options: .atomic)
            }
        } catch {
            NSLog("Tuff: couldn’t save my-filters.txt: \(error.localizedDescription)")
            DataFile.reportSaveFailure(.settings, error: error)
            return false
        }
        text = newText
        DataFile.reportSaveSuccess(.settings)
        return true
    }

    /// Names a version of the rules (and of the parser that reads them).
    static func key(_ text: String) -> String {
        let digest = SHA256.hash(data: Data("v\(FilterListParser.version)\n\(text)".utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// The exception lines (`@@…`, `…#@#…`), which the other lists carry too.
    static func exceptionLines(of text: String) -> String {
        text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.hasPrefix("!") && ($0.hasPrefix("@@") || $0.contains("#@#")) }
            .joined(separator: "\n")
    }

    /// What the built-in lists' record keeps to tell which exceptions they were built with.
    static func exceptionsKey(_ exceptions: String) -> String {
        exceptions.isEmpty ? "" : String(key(exceptions).prefix(16))
    }
}
