import Foundation
import XCTest
@testable import Tuff

final class NativeMessagingTests: XCTestCase {
    private let origin = "chrome-extension://aeblfdkhhhdcdjpifhhbdiojplfjncoa/"
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func register(_ folder: String, path: String = "/usr/bin/true", _ allowed: [String: [String]]) throws -> URL {
        let directory = root.appendingPathComponent(folder, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var manifest: [String: Any] = ["name": "com.example.host", "type": "stdio", "path": path]
        manifest.merge(allowed) { $1 }
        try JSONSerialization.data(withJSONObject: manifest).write(to: directory.appendingPathComponent("com.example.host.json"))
        return directory
    }

    /// What 1Password leaves on a Mac without Chrome: Firefox's folder, for its Firefox add-on, and Chrome Beta's.
    func testFindsAHostRegisteredOnlyForAnotherBrowser() throws {
        let missing = root.appendingPathComponent("Chrome")
        let firefox = try register("Mozilla", ["allowed_extensions": ["{someone-else}"]])
        let beta = try register("Chrome Beta", ["allowed_origins": [origin]])
        let found = NativeMessagingHost.find("com.example.host", chromeOrigin: origin, gecko: nil, in: [missing, firefox, beta])
        XCTAssertEqual(found?.executable.path, "/usr/bin/true")
        XCTAssertEqual(found?.origin, origin)
    }

    func testSkipsHostsThatDoNotAllowTheExtensionOrAreGone() throws {
        let others = try register("Others", ["allowed_origins": ["chrome-extension://other/"]])
        let gone = try register("Gone", path: "/nowhere/host", ["allowed_origins": [origin]])
        XCTAssertNil(NativeMessagingHost.find("com.example.host", chromeOrigin: origin, gecko: nil, in: [others, gone]))
        XCTAssertNil(NativeMessagingHost.find("../com.example.host", chromeOrigin: origin, gecko: nil, in: [others]))
    }

    func testLooksWhereChromiumBrowsersRegisterHosts() {
        let paths = NativeMessagingHost.searchDirectories.map(\.path)
        for browser in ["Google/Chrome", "Google/Chrome Beta", "Microsoft Edge", "Arc/User Data", "Vivaldi", "Mozilla"] {
            XCTAssertTrue(paths.contains { $0.hasSuffix("Application Support/\(browser)/NativeMessagingHosts") }, browser)
        }
    }
}
