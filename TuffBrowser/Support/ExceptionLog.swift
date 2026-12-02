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
            let text = """
            \(Date())
            \(exception.name.rawValue): \(exception.reason ?? "(no reason)")
            \(exception.userInfo.map { "\($0)" } ?? "")

            \(exception.callStackSymbols.joined(separator: "\n"))
            """
            try? text.write(to: ExceptionLog.file, atomically: true, encoding: .utf8)
        }
    }
}
