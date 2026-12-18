import Foundation

/// Writes the reason of an Objective-C exception nobody caught to `last-exception.txt` in Tuff's data
/// folder, just before the process aborts.
///
/// macOS crash reports only say "abort() called" for these; the message that explains them (WebKit
/// raises "Related web view … has data store …" when a page's configuration doesn't fit the page it
/// shares a process with, for one) is printed to stderr, which a user running the app from Finder
/// never sees.
enum ExceptionLog {
    static var file: URL { Paths.appSupport.appendingPathComponent("last-exception.txt") }

    static func install() {
        NSSetUncaughtExceptionHandler { exception in
            ExceptionLog.write(exception, to: ExceptionLog.file)
        }
    }

    static func write(_ exception: NSException, to file: URL) {
        // userInfo can contain arbitrary application data. Keep just the
        // diagnostic fields, with the same redaction as the crash report.
        let text = CrashReports.scrub("""
        \(Date())
        \(exception.name.rawValue): \(exception.reason ?? "(no reason)")

        \(exception.callStackSymbols.joined(separator: "\n"))
        """)
        do {
            try text.write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        } catch {
            // Already handling a fatal exception. Don't log the original data again.
        }
    }
}
