import XCTest
@testable import Tuff

final class CrashReportsTests: XCTestCase {
    private let bundleID = "ca.example.tuff.test"

    private func ips(bundleID: String, bugType: String = "309", reason: String = "-[NSMenu submenuAction:]: unrecognized selector",
                     terminationOnly: Bool = false) -> Data {
        let header: [String: Any] = [
            "app_name": "Tuff", "timestamp": "2026-12-16 05:44:11.00 -0500", "app_version": "0.6.1",
            "build_version": "1", "bug_type": bugType, "os_version": "macOS 27.2 (26B123)", "bundleID": bundleID,
        ]
        var body: [String: Any] = [
            "modelCode": "MacBookAir10,1", "cpuType": "ARM-64",
            "crashReporterKey": "5279FFB9-SECRET", "storeInfo": ["deviceIdentifierForVendor": "3F22B530-SECRET"],
            "procPath": "/Users/someone/Applications/Tuff.app/Contents/MacOS/Tuff",
            "exception": ["type": "EXC_CRASH", "signal": "SIGABRT"],
            "termination": ["indicator": "Abort trap: 6"],
            "exceptionReason": ["composed_message": reason],
            "asi": ["libsystem_c.dylib": ["abort() called"]],
            "webkitMessageRingBuffer": ["ringBuffer": [333, 422]],
            "usedImages": [["name": "Tuff", "uuid": "56125525-D7F6"], ["name": "libsystem_kernel.dylib", "uuid": "X"]],
            "faultingThread": 0,
            "threads": [
                ["queue": "com.apple.main-thread", "frames": [
                    ["imageIndex": 1, "symbol": "__pthread_kill", "symbolLocation": 8],
                    ["imageIndex": 0, "imageOffset": 4660],
                ]],
                ["name": "WebCore: https://secret.example.com/page", "frames": [
                    ["imageIndex": 1, "symbol": "other_thread_symbol", "symbolLocation": 1],
                ]],
            ],
        ]
        if terminationOnly {
            body.removeValue(forKey: "exceptionReason")
            body.removeValue(forKey: "asi")
            body["termination"] = ["indicator": reason]
            body["usedImages"] = [["name": "/Users/alice/Example"]]
        }
        var data = try! JSONSerialization.data(withJSONObject: header)
        data.append(UInt8(ascii: "\n"))
        data.append(try! JSONSerialization.data(withJSONObject: body))
        return data
    }

    func testParsesTheCrashAndLeavesOutWhatIdentifiesTheUser() throws {
        let file = URL(fileURLWithPath: "/tmp/Tuff-2026-12-16-054411.ips")
        let report = try XCTUnwrap(CrashReports.parse(
            ips(bundleID: bundleID, reason: "Bad URL https://bank.example.com/account?id=7 for alice@example.org in /Users/alice/Documents"),
            file: file, bundleID: bundleID))
        XCTAssertTrue(report.text.contains("Tuff 0.6.1 (1), macOS 27.2 (26B123)"))
        XCTAssertTrue(report.text.contains("Exception: EXC_CRASH (SIGABRT)"))
        XCTAssertTrue(report.text.contains("__pthread_kill + 8"))
        XCTAssertTrue(report.text.contains("0x1234"))
        XCTAssertTrue(report.text.contains("Note: abort() called"))
        for secret in ["bank.example.com", "alice", "SECRET", "someone", "other_thread_symbol", "secret.example.com", "333"] {
            XCTAssertFalse(report.text.contains(secret), secret)
        }
        XCTAssertTrue(report.summary.contains("<address>"))
        XCTAssertEqual(report.date, ISO8601DateFormatter().date(from: "2026-12-16T10:44:11Z"))
    }

    func testRedactionAlsoCoversFallbackTitlesAndStackImageNames() throws {
        let data = ips(bundleID: bundleID, reason: "Failed at https://example.test/private", terminationOnly: true)
        let report = try XCTUnwrap(CrashReports.parse(data, file: URL(fileURLWithPath: "/tmp/report.ips"), bundleID: bundleID))
        XCTAssertEqual(report.summary, "Failed at <address>")
        XCTAssertTrue(report.text.contains("~/Example"))
        let url = try XCTUnwrap(CrashReports.issueURL(for: report))
        for value in [report.text, url.absoluteString] {
            XCTAssertFalse(value.contains("alice"))
            XCTAssertFalse(value.contains("example.test"))
        }
    }

    func testExceptionLogOmitsUserInfoAndRedactsTheReason() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let exception = NSException(name: .invalidArgumentException, reason: "Bad URL https://example.test/private",
                                    userInfo: ["details": "private contents"])
        ExceptionLog.write(exception, to: file)
        let text = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(text.contains("Bad URL <address>"))
        XCTAssertFalse(text.contains("example.test"))
        XCTAssertFalse(text.contains("private contents"))
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
    }

    func testIgnoresOtherAppsAndNonCrashes() {
        let file = URL(fileURLWithPath: "/tmp/Tuff-1.ips")
        XCTAssertNil(CrashReports.parse(ips(bundleID: "ca.example.other"), file: file, bundleID: bundleID))
        XCTAssertNil(CrashReports.parse(ips(bundleID: bundleID, bugType: "288"), file: file, bundleID: bundleID))
    }

    func testLoadsNewestFirstFromAFolder() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let process = Bundle.main.executableURL?.lastPathComponent ?? "Tuff"
        try ips(bundleID: bundleID).write(to: folder.appendingPathComponent("\(process)-2026-12-16-054411.ips"))
        try ips(bundleID: "ca.example.other").write(to: folder.appendingPathComponent("\(process)-2026-12-17-054411.ips"))
        try ips(bundleID: bundleID).write(to: folder.appendingPathComponent("ExcUserFault_\(process)-2026-12-18-054411.ips"))
        let reports = CrashReports.load(in: folder, bundleID: bundleID)
        XCTAssertEqual(reports.map(\.id), ["\(process)-2026-12-16-054411.ips"])
    }

    func testOversizedIssueLinksShrinkEvenWithOneLongLine() throws {
        let reason = "Exception: " + String(repeating: "🛑", count: 1_000)
        for lines in [0, 12, 14] {
            let report = CrashReports.Report(id: "test", file: URL(fileURLWithPath: "/tmp/report.ips"),
                                             date: Date(), summary: reason,
                                             text: reason + String(repeating: "\nFrame", count: lines))
            let url = try XCTUnwrap(CrashReports.issueURL(for: report))
            XCTAssertLessThanOrEqual(url.absoluteString.utf8.count, 7_000)
            let body = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "body" }?.value
            XCTAssertTrue(body?.contains("Exception: 🛑") == true)
            XCTAssertTrue(body?.contains("…") == true)
        }
    }

    func testIssueLinkFitsAndCarriesTheReport() throws {
        let report = try XCTUnwrap(CrashReports.parse(ips(bundleID: bundleID), file: URL(fileURLWithPath: "/tmp/Tuff-1.ips"), bundleID: bundleID))
        let long = CrashReports.Report(id: report.id, file: report.file, date: report.date, summary: report.summary,
                                       text: report.text + String(repeating: "\n0   SomeFramework   some_symbol + 12", count: 400))
        for item in [report, long] {
            let url = try XCTUnwrap(CrashReports.issueURL(for: item))
            XCTAssertLessThanOrEqual(url.absoluteString.count, 7_000)
            XCTAssertTrue(url.absoluteString.hasPrefix(CrashReports.issuesURL))
            let body = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "body" }?.value
            XCTAssertTrue(body?.contains("Exception: EXC_CRASH (SIGABRT)") == true)
        }
    }
}
