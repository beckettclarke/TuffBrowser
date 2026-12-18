import AppKit
import SwiftUI

/// Tuff's crash reports, as macOS writes them: `~/Library/Logs/DiagnosticReports/Tuff-<date>.ips`.
///
/// macOS writes one for every crash of every app, signed with a Developer ID or not, and they are
/// readable without any permission. (MetricKit's crash diagnostics need no file reading, but come a
/// day late at best and only on the next launch macOS feels like, so the file is what Tuff uses.)
///
/// Nothing is sent automatically. After a crash the next launch says so once, in a toast; the report can be
/// read, copied, or turned into a GitHub issue that opens in a tab for the user to read and submit.
/// Settings → About lists the recent ones. What Tuff shows and shares is `Report.text`, not the file:
/// the app, the OS, the exception and the stack of the thread that crashed, with anything that looks
/// like an address or a path in a home folder taken out. The file's other parts (other threads,
/// WebKit's message log, IDs of this Mac) are left out.
enum CrashReports {
    struct Report: Identifiable, Equatable {
        let id: String
        let file: URL
        let date: Date
        /// One line: what went wrong, for a list.
        let summary: String
        /// What Tuff shows, copies and shares.
        let text: String
    }

    static let folder = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/DiagnosticReports", isDirectory: true)
    static let issuesURL = "https://github.com/beckettclarke/TuffBrowser/issues/new"
    /// Crashes up to this date have been told about (or happened before Tuff first looked).
    private static let seenKey = "TuffCrashReportsSeen"

    // MARK: Reading

    /// Tuff's crash reports, newest first. Reads files: call it off the main thread.
    static func load(in folder: URL = folder, bundleID: String? = Bundle.main.bundleIdentifier,
                     limit: Int = 10) -> [Report] {
        guard let bundleID,
              let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return [] }
        let process = Bundle.main.executableURL?.lastPathComponent ?? "Tuff"
        // `Tuff-2026-12-16-054411.ips`; `ExcUserFault_…` and `….diag` files aren't crashes.
        let candidates = names
            .filter { $0.hasPrefix(process + "-") && $0.hasSuffix(".ips") }
            .sorted(by: >)
        var reports: [Report] = []
        for name in candidates {
            let file = folder.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: file),
                  let report = parse(data, file: file, bundleID: bundleID) else { continue }
            reports.append(report)
            if reports.count == limit { break }
        }
        return reports.sorted { $0.date > $1.date }
    }

    /// One `.ips` file: a line of JSON about it, then the report as JSON. Nil when it's not a crash
    /// of this app (another build of Tuff, a web app, a hang).
    static func parse(_ data: Data, file: URL, bundleID: String) -> Report? {
        guard let newline = data.firstIndex(of: UInt8(ascii: "\n")),
              let header = try? JSONSerialization.jsonObject(with: data[..<newline]) as? [String: Any],
              header["bundleID"] as? String == bundleID,
              header["bug_type"] as? String == "309",
              let body = try? JSONSerialization.jsonObject(with: data[data.index(after: newline)...]) as? [String: Any]
        else { return nil }

        let date = (header["timestamp"] as? String).flatMap(parseDate) ?? fileDate(file) ?? .distantPast
        let version = header["app_version"] as? String ?? "?"
        let build = header["build_version"] as? String ?? "?"
        let os = header["os_version"] as? String ?? "macOS ?"
        let exception = body["exception"] as? [String: Any]
        let type = [exception?["type"] as? String, (exception?["signal"] as? String).map { "(\($0))" }]
            .compactMap { $0 }.joined(separator: " ")
        let termination = (body["termination"] as? [String: Any])?["indicator"] as? String
        let reason = (body["exceptionReason"] as? [String: Any])?["composed_message"] as? String
        let asi = (body["asi"] as? [String: [String]])?.values.flatMap { $0 } ?? []
        let images = (body["usedImages"] as? [[String: Any]]) ?? []
        let mainImage = images.first

        var lines = [
            "Tuff \(version) (\(build)), \(os), \(body["modelCode"] as? String ?? "Mac"), \(body["cpuType"] as? String ?? "")",
            "Crashed: \(stamp(date))",
            "Exception: \(type.isEmpty ? "unknown" : type)",
        ]
        if let termination { lines.append("Termination: \(termination)") }
        if let reason { lines.append("Reason: \(reason)") }
        for line in asi { lines.append("Note: \(line)") }
        if let uuid = mainImage?["uuid"] as? String { lines.append("Binary: \(uuid)") }

        if let frames = body["lastExceptionBacktrace"] as? [[String: Any]], !frames.isEmpty {
            lines.append("")
            lines.append("Last exception backtrace:")
            lines += describe(frames, images: images)
        }
        let threads = body["threads"] as? [[String: Any]] ?? []
        if let index = body["faultingThread"] as? Int, threads.indices.contains(index),
           let frames = threads[index]["frames"] as? [[String: Any]] {
            lines.append("")
            let queue = threads[index]["queue"] as? String ?? threads[index]["name"] as? String
            lines.append("Crashed thread \(index)" + (queue.map { " (\($0))" } ?? "") + ":")
            lines += describe(frames, images: images)
        }

        let summary = reason ?? asi.first ?? termination ?? (type.isEmpty ? "Tuff quit unexpectedly" : type)
        // Redact the finished report so new fields and the issue title are covered too.
        return Report(id: file.lastPathComponent, file: file, date: date, summary: scrub(summary),
                      text: scrub(lines.joined(separator: "\n")))
    }

    private static func describe(_ frames: [[String: Any]], images: [[String: Any]], limit: Int = 40) -> [String] {
        var lines = frames.prefix(limit).enumerated().map { number, frame -> String in
            let index = frame["imageIndex"] as? Int
            let image = index.flatMap { images.indices.contains($0) ? images[$0]["name"] as? String : nil } ?? "???"
            let column = image.padding(toLength: max(image.count, 26), withPad: " ", startingAt: 0)
            let place: String
            if let symbol = frame["symbol"] as? String {
                place = symbol + " + \(frame["symbolLocation"] as? Int ?? 0)"
            } else {
                place = String(format: "0x%llx", (frame["imageOffset"] as? Int).map(Int64.init) ?? 0)
            }
            return "\(String(number).padding(toLength: 3, withPad: " ", startingAt: 0)) \(column) \(place)"
        }
        if frames.count > limit { lines.append("… \(frames.count - limit) more") }
        return lines
    }

    /// Takes out what could say where the user was or who they are: addresses (an exception's
    /// message can carry a URL), e-mail addresses and paths in a home folder.
    static func scrub(_ text: String) -> String {
        var text = text
        let patterns: [(String, String)] = [
            (#"[A-Za-z][A-Za-z0-9+.\-]*://[^\s"'<>)\]]+"#, "<address>"),
            (#"\b(?:about|blob|data|javascript|mailto):[^\s"'<>)\]]+"#, "<address>"),
            (#"[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}"#, "<email>"),
            (#"\b(?:www\.)?(?:[A-Za-z0-9\-]+\.)+(?:com|org|net|edu|gov|io|co|app|dev|ca|uk|de|fr|jp|ru|cn|info|me|tv|ai)\b(?:/[^\s"'<>)\]]*)?"#, "<address>"),
            (#"/Users/[^/\s]+"#, "~"),
        ]
        for (pattern, replacement) in patterns {
            text = text.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
        }
        return text
    }

    private static func stamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
        return formatter.string(from: date)
    }

    private static func parseDate(_ text: String) -> Date? {
        // "2026-12-16 05:44:11.00 -0500"
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        for format in ["yyyy-MM-dd HH:mm:ss.SS Z", "yyyy-MM-dd HH:mm:ss Z"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: text) { return date }
        }
        return nil
    }

    private static func fileDate(_ file: URL) -> Date? {
        (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }

    // MARK: After a crash

    /// Once the window is up: looks for a crash since the last look and, if there is one, says so in
    /// a toast. The first look only marks the time, so crashes from before Tuff looked aren't news.
    static func checkAfterLaunch() {
        guard !WebAppMode.isActive else { return }
        let defaults = UserDefaults.standard
        DispatchQueue.global(qos: .utility).async {
            let seen = defaults.object(forKey: seenKey) as? Date
            let newest = load(limit: 1).first
            DispatchQueue.main.async {
                defaults.set(max(newest?.date ?? .distantPast, seen ?? Date()), forKey: seenKey)
                guard let seen, let newest, newest.date > seen,
                      let state = AppDelegate.shared?.mainState else { return }
                state.show(Toast(
                    symbol: "exclamationmark.triangle.fill",
                    text: "Tuff quit unexpectedly last time",
                    action: .init(title: "View Report") { present(newest, host: .browser) },
                    duration: 9
                ))
            }
        }
    }

    // MARK: Showing one

    /// The report in a card: copy it, or open a GitHub issue filled in with it.
    @MainActor
    static func present(_ report: Report, host: Prompt.Host) {
        Task { @MainActor in
            let result = await PromptPresenter.ask(Prompt(
                host: host,
                symbol: "exclamationmark.triangle.fill",
                symbolColor: .systemOrange,
                title: "Tuff quit unexpectedly",
                subtitle: report.date.formatted(date: .abbreviated, time: .shortened),
                message: "Check the report for private details. Report Issue sends the report to GitHub to fill in a draft. You can edit the draft before posting it.",
                confirmTitle: "Report Issue",
                cancelTitle: "Close",
                alternateTitle: "Copy Report",
                accessory: AnyView(ReportText(text: report.text))
            ))
            if result.alternate {
                copy(report)
            } else if result.confirmed {
                openIssue(for: report)
            }
        }
    }

    static func copy(_ report: Report) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(report.text, forType: .string)
    }

    /// Opening the draft sends the report in the request URL. Only the user can post it.
    @MainActor
    static func openIssue(for report: Report) {
        guard let url = issueURL(for: report) else { return }
        let state = AppDelegate.shared?.mainState
        AppDelegate.shared?.showMainWindow()
        state?.newTab(url: url)
        NSApp.activate(ignoringOtherApps: true)
    }

    static func issueURL(for report: Report) -> URL? {
        let title = "Crash: " + String(report.summary.unicodeScalars.prefix(90))
        func body(_ text: String) -> String {
            """
            **What I was doing:**
            <!-- What were you doing when Tuff quit? Leave out anything private. -->


            **Crash report:**
            ```
            \(text)
            ```
            """
        }
        // Measure the encoded address. Shorten by scalars so even one long line
        // shrinks, and keep the ellipsis out of the part we're shortening.
        let limit = 7_000
        var excerpt = report.text.unicodeScalars.prefix(limit)
        while true {
            let suffix = excerpt.endIndex == report.text.endIndex ? "" : "\n…"
            var components = URLComponents(string: issuesURL)
            components?.queryItems = [URLQueryItem(name: "title", value: title),
                                      URLQueryItem(name: "body", value: body(String(excerpt) + suffix))]
            guard let url = components?.url else { return nil }
            if url.absoluteString.utf8.count <= limit { return url }
            guard !excerpt.isEmpty else { return nil }
            excerpt = excerpt.dropLast(max(1, excerpt.count / 8))
        }
    }
}

/// The report, scrollable and selectable, in the card.
private struct ReportText: View {
    let text: String

    var body: some View {
        ScrollView {
            Text(text)
                .font(.system(size: 10.5, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
        }
        .frame(height: 220)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(.primary.opacity(0.05)))
    }
}

// MARK: - Settings → About

/// The recent crash reports, newest first, each one a click from the card.
struct CrashReportsGroup: View {
    @State private var reports: [CrashReports.Report]?

    var body: some View {
        SettingsGroup(title: "Crash reports",
                      footer: "Crash reports come from macOS and stay on this Mac unless you share them. Report Issue opens a draft on GitHub with the report filled in.") {
            if let reports {
                if reports.isEmpty {
                    SettingsRow(title: "No crashes", detail: "macOS hasn’t kept a report of Tuff crashing.") { EmptyView() }
                } else {
                    ForEach(reports.prefix(3)) { report in
                        SettingsRow(title: report.date.formatted(date: .abbreviated, time: .shortened),
                                    detail: report.summary) {
                            Button("View…") { CrashReports.present(report, host: .settings) }
                                .buttonStyle(TuffButtonStyle())
                        }
                    }
                }
            } else {
                SettingsRow(title: "Looking…") { EmptyView() }
            }
        }
        .task {
            let found = await Task.detached(priority: .utility) { CrashReports.load(limit: 3) }.value
            reports = found
        }
    }
}
