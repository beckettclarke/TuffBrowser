import AppKit
import XCTest
@testable import Tuff

/// Installing pages as web apps: reading manifests by the spec's rules, what belongs to an app,
/// and the icon file.
final class WebAppTests: XCTestCase {
    private let page = URL(string: "https://mail.example.com/mail/u/0/#inbox")!
    private let manifestURL = URL(string: "https://mail.example.com/mail/manifest.json")!

    private func parse(_ json: String, document: URL? = nil) -> WebAppManifest? {
        WebAppManifest.parse(Data(json.utf8), manifestURL: manifestURL, documentURL: document ?? page)
    }

    func testManifestResolvesAgainstItsOwnAddress() throws {
        let manifest = try XCTUnwrap(parse("""
        {"name": "Example Mail", "short_name": "Mail", "start_url": "./?source=pwa", "scope": "./",
         "theme_color": "#c00", "background_color": "rgb(255, 255, 255)",
         "icons": [{"src": "icons/192.png", "sizes": "192x192"},
                   {"src": "/icons/512.png", "sizes": "512x512 256x256", "purpose": "any maskable"},
                   {"src": "mono.png", "sizes": "512x512", "purpose": "monochrome"}]}
        """))
        XCTAssertEqual(manifest.name, "Example Mail")
        XCTAssertEqual(manifest.startURL.absoluteString, "https://mail.example.com/mail/?source=pwa")
        XCTAssertEqual(manifest.scope.absoluteString, "https://mail.example.com/mail/")
        XCTAssertEqual(manifest.themeColor, "#CC0000")
        XCTAssertEqual(manifest.backgroundColor, "#FFFFFF")
        XCTAssertEqual(manifest.icons.map(\.url.absoluteString), [
            "https://mail.example.com/mail/icons/192.png", "https://mail.example.com/icons/512.png", "https://mail.example.com/mail/mono.png",
        ])
        XCTAssertEqual(manifest.icons.map(\.size), [192, 512, 512])
        XCTAssertEqual(manifest.icons.map(\.maskable), [false, true, false])
        XCTAssertEqual(manifest.icons.map(\.monochrome), [false, false, true])
    }

    func testStartURLOnAnotherOriginFallsBackToThePage() throws {
        let manifest = try XCTUnwrap(parse(#"{"start_url": "https://evil.example/"}"#))
        XCTAssertEqual(manifest.startURL.absoluteString, "https://mail.example.com/mail/u/0/")
        // The default scope is the start address's folder.
        XCTAssertEqual(manifest.scope.absoluteString, "https://mail.example.com/mail/u/0/")
    }

    func testScopeThatLeavesOutTheStartIsIgnored() throws {
        let manifest = try XCTUnwrap(parse(#"{"start_url": "/mail/", "scope": "/calendar/"}"#))
        XCTAssertEqual(manifest.scope.absoluteString, "https://mail.example.com/mail/")
    }

    func testNotAManifest() {
        XCTAssertNil(parse("<html></html>"))
        XCTAssertNil(parse("[1, 2]"))
    }

    func testScopeIsSameOriginAndPathPrefix() {
        let scope = "https://mail.example.com/mail/"
        XCTAssertTrue(WebAppConfig.scope(scope, contains: URL(string: "https://mail.example.com/mail/")!))
        XCTAssertTrue(WebAppConfig.scope(scope, contains: URL(string: "https://MAIL.example.com:443/mail/u/0/?x=1#y")!))
        XCTAssertFalse(WebAppConfig.scope(scope, contains: URL(string: "https://mail.example.com/mailbox")!))
        XCTAssertFalse(WebAppConfig.scope(scope, contains: URL(string: "https://mail.example.com/")!))
        XCTAssertFalse(WebAppConfig.scope(scope, contains: URL(string: "http://mail.example.com/mail/")!))
        XCTAssertFalse(WebAppConfig.scope(scope, contains: URL(string: "https://docs.example.com/mail/")!))
        XCTAssertFalse(WebAppConfig.scope(scope, contains: URL(string: "mailto:a@example.com")!))
        XCTAssertTrue(WebAppConfig.scope("https://example.com/", contains: URL(string: "https://example.com")!))
    }

    func testPlanFromManifestPrefersBigMaskableIcons() throws {
        let manifest = try XCTUnwrap(parse("""
        {"name": "Example Mail", "icons": [
          {"src": "small.png", "sizes": "48x48"},
          {"src": "any.png", "sizes": "512x512"},
          {"src": "mask.png", "sizes": "192x192", "purpose": "maskable"},
          {"src": "logo.svg", "sizes": "any", "type": "image/svg+xml"}]}
        """))
        var info = WebAppPageInfo(url: page, title: "Inbox - Example Mail", manifestURL: manifestURL)
        info.touchIcons = [.init(url: URL(string: "https://mail.example.com/apple.png")!, size: 180)]
        let plan = WebAppPlan.make(page: info, manifest: manifest)
        XCTAssertEqual(plan.name, "Example Mail")
        XCTAssertEqual(plan.manifestURL, manifestURL)
        XCTAssertEqual(plan.icons.map(\.url.lastPathComponent), ["mask.png", "any.png", "apple.png", "small.png"])
        XCTAssertEqual(plan.icons.map(\.fullBleed), [true, false, true, false])
    }

    func testPlanWithoutManifestCoversTheSite() {
        let info = WebAppPageInfo(url: URL(string: "https://www.example.org/news/today?x=1#top")!, title: "Today's news | Example News")
        let plan = WebAppPlan.make(page: info, manifest: nil)
        XCTAssertEqual(plan.name, "Example News")
        XCTAssertEqual(plan.startURL.absoluteString, "https://www.example.org/news/today?x=1")
        XCTAssertEqual(plan.scope.absoluteString, "https://www.example.org/")
        XCTAssertNil(plan.manifestURL)
        XCTAssertEqual(WebAppPlan.make(page: WebAppPageInfo(url: URL(string: "https://www.example.org/")!), manifest: nil).name, "example.org")
    }

    func testPageInfoReadsTheScriptsJSON() throws {
        let json = ##"{"title":"Example","manifest":"https://example.com/m.json","appName":"","themeColor":"#123456","touchIcons":[{"url":"https://example.com/t.png","size":180}],"icons":[]}"##
        let info = try XCTUnwrap(WebAppPageInfo(json: json, url: URL(string: "https://example.com/")!))
        XCTAssertEqual(info.manifestURL?.absoluteString, "https://example.com/m.json")
        XCTAssertNil(info.appName)
        XCTAssertEqual(info.themeColor, "#123456")
        XCTAssertEqual(info.touchIcons.first?.size, 180)
    }

    func testConfigRoundTripsThroughInfoPlist() throws {
        let config = WebAppConfig(
            id: "6290A9B0-67A9-494E-8287-E61042349516", name: "Mail", startURL: "https://mail.example.com/mail/",
            scope: "https://mail.example.com/mail/", themeColor: nil, manifestURL: nil, hostBundleID: "ca.example.Tuff",
            hostPath: "/Applications/Tuff.app", hostDataDir: "/tmp/Tuff", hostBuild: "1"
        )
        XCTAssertEqual(WebAppConfig(plistValue: config.plistValue), config)
        XCTAssertEqual(config.bundleIdentifier, "ca.example.Tuff.webapp.6290a9b067a9494e8287e61042349516")
        XCTAssertEqual(config.dataDir.path, "/tmp/Tuff/Web Apps/6290A9B0-67A9-494E-8287-E61042349516")
        XCTAssertNil(WebAppConfig(plistValue: ["name": "no id"]))
    }

    func testIconIsAnICNSOfEverySize() throws {
        let source = try XCTUnwrap(WebAppIcon.letterTile("Mail", color: .systemBlue))
        let rendered = try XCTUnwrap(WebAppIcon.render(source, fullBleed: true))
        XCTAssertEqual(rendered.width, 1024)
        let icns = try XCTUnwrap(WebAppIcon.icns(from: rendered))
        XCTAssertEqual(String(decoding: icns.prefix(4), as: UTF8.self), "icns")
        let length = icns.subdata(in: 4..<8).reduce(0) { $0 << 8 | Int($1) }
        XCTAssertEqual(length, icns.count)
        let image = try XCTUnwrap(NSImage(data: icns))
        XCTAssertGreaterThanOrEqual(image.representations.map(\.pixelsWide).max() ?? 0, 1024)
    }

    func testOpaqueSquaresAreToldFromLogos() throws {
        let square = try XCTUnwrap(WebAppIcon.letterTile("A", color: .red))
        // The tile has see-through margins round it, as a logo does.
        XCTAssertFalse(WebAppIcon.isOpaqueSquare(square))
        let context = try XCTUnwrap(CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(NSColor.white.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        let full = try XCTUnwrap(context.makeImage())
        XCTAssertTrue(WebAppIcon.isOpaqueSquare(full))
        XCTAssertGreaterThan(WebAppIcon.averageLuminance(full), 0.95)
    }
}
