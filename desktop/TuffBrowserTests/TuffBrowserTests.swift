import AppKit
import JavaScriptCore
import Network
import WebKit
import XCTest
@testable import Tuff

/// Address handling: what typing into the command bar opens.
final class ResolveTests: XCTestCase {
    private func resolve(_ text: String) -> String {
        BrowserState.resolve(text, engine: .duckduckgo).absoluteString
    }

    func testFullURLsOpenAsTyped() {
        XCTAssertEqual(resolve("https://example.com/a?b=c"), "https://example.com/a?b=c")
        XCTAssertEqual(resolve("about:blank"), "about:blank")
    }

    func testBareDomainsGetHTTPS() {
        XCTAssertEqual(resolve("example.com"), "https://example.com")
        XCTAssertEqual(resolve("news.ycombinator.com/item?id=1"), "https://news.ycombinator.com/item?id=1")
    }

    func testLocalAddressesGetHTTP() {
        XCTAssertEqual(resolve("localhost:3000"), "http://localhost:3000")
        XCTAssertEqual(resolve("192.168.1.1"), "http://192.168.1.1")
        XCTAssertEqual(resolve("[::1]:8080"), "http://[::1]:8080")
    }

    /// What the address bar does with each kind of input: open it (as written) or search for it.
    func testAddressOrSearchTable() {
        let opens: [(String, String)] = [
            ("github.com", "https://github.com"),
            ("GitHub.com", "https://GitHub.com"),
            ("iCloud.com", "https://iCloud.com"),
            ("example.com?q=1", "https://example.com?q=1"),
            ("example.com#top", "https://example.com#top"),
            ("example.com/?q=hello world", "https://example.com/?q=hello%20world"),
            ("example.com.", "https://example.com."),
            ("www.example.co.uk/a", "https://www.example.co.uk/a"),
            ("foo.github.io", "https://foo.github.io"),
            ("xn--mnchen-3ya.de", "https://xn--mnchen-3ya.de"),
            ("example.com:8080", "http://example.com:8080"),
            ("https://example.com/a b", "https://example.com/a%20b"),
            ("http://intranet/x", "http://intranet/x"),
            ("mailto:a@b.com", "mailto:a@b.com"),
            ("about:blank", "about:blank"),
            ("tuff://downloads", "tuff://downloads"),
            ("localhost", "http://localhost"),
            ("localhost:3000", "http://localhost:3000"),
            ("app.localhost/x", "http://app.localhost/x"),
            ("192.168.1.1", "http://192.168.1.1"),
            ("1.1.1.1", "http://1.1.1.1"),
            ("10.0.0.2:8080/admin", "http://10.0.0.2:8080/admin"),
            ("[::1]:8080", "http://[::1]:8080"),
            ("[2001:db8::1]/path", "http://[2001:db8::1]/path"),
            ("printer.local", "http://printer.local"),
            ("foo.test", "http://foo.test"),
            ("foo.internal/status", "http://foo.internal/status"),
            ("router.lan", "http://router.lan"),
            ("nas:5000", "http://nas:5000"),
            ("nas:5000/admin", "http://nas:5000/admin"),
            ("nas/", "http://nas/"),
            ("www.array.map", "https://www.array.map"),
            ("array.map/x", "https://array.map/x"),
            ("readme.md", "https://readme.md"),
            ("docs.new", "https://docs.new"),
            ("example.page", "https://example.page"),
            ("example.link", "https://example.link"),
        ]
        for (text, url) in opens {
            XCTAssertEqual(resolve(text), url, text)
        }
        XCTAssertTrue(resolve("münchen.de").hasPrefix("https://"), "münchen.de")
        let searches = [
            "3.14", "9.99", "10.5", "v1.25", "12.31.2026", "1.5kg", "1.1.1", "array.map", "np.array",
            "useState.foo", "Mr.Smith", "node.js", "index.html", "window.open", "e.g.", "nas/admin", "and/or",
            "me@example.com", "std::vector", "John 3:16", "example.com is down", "how to cook rice",
            "javascript:alert(1)", "JavaScript:alert(document.cookie)", "javascript://%0aalert(1)",
            "data: science jobs", "swift", "1.2.3.400",
        ]
        for text in searches {
            XCTAssertTrue(resolve(text).hasPrefix("https://duckduckgo.com/"), "\(text) should be a search, got \(resolve(text))")
        }
        // A bookmarklet's address, edited in its card, stays a script.
        XCTAssertEqual(BrowserState.resolve("javascript:void(0)", engine: .duckduckgo, allowingScripts: true).scheme, "javascript")
    }

    func testFileNamesAndSentencesAreSearched() {
        for text in ["index.html", "node.js", "how to cook rice", "swift"] {
            XCTAssertFalse(resolve(text).hasPrefix("https://\(text)"), "\(text) should be a search")
            XCTAssertFalse(resolve(text).hasPrefix("http://\(text)"), "\(text) should be a search")
        }
    }
}

final class TabTests: XCTestCase {
    func testSamePageIgnoresFragmentSlashWWWAndScheme() {
        let a = URL(string: "http://www.example.com/page/#top")!
        let b = URL(string: "https://example.com/page")!
        XCTAssertTrue(Tab.samePage(a, b))
        XCTAssertFalse(Tab.samePage(b, URL(string: "https://example.com/other")!))
        XCTAssertFalse(Tab.samePage(b, URL(string: "https://example.com/page?x=1")!))
    }

    func testZoomStepsUpAndDown() {
        XCTAssertEqual(Tab.zoomStep(from: 1, up: true), 1.1)
        XCTAssertEqual(Tab.zoomStep(from: 1, up: false), 0.9)
        // Between steps (an old ×1.1 level): to the nearest step that way.
        XCTAssertEqual(Tab.zoomStep(from: 1.21, up: true), 1.25)
        XCTAssertEqual(Tab.zoomStep(from: 1.21, up: false), 1.1)
        // Clamped at the ends.
        XCTAssertEqual(Tab.zoomStep(from: 4, up: true), 4)
        XCTAssertEqual(Tab.zoomStep(from: 0.3, up: false), 0.3)
    }

    /// Google Docs works out page zoom as `outerWidth / innerWidth` before Safari 26.4, and drew a blurry
    /// document when WebKit had no window size to give.
    @MainActor
    func testPagesReadTheirZoomFromTheWindowSize() async throws {
        let state = BrowserState.makeIncognito()
        let tab = state.newTab(url: nil, select: false)
        tab.wake()
        defer { tab.sleep() }
        let webView = try XCTUnwrap(tab.webView)
        webView.frame.size = CGSize(width: 1200, height: 800)
        webView.loadHTMLString("<p>Page</p>", baseURL: URL(string: "https://zoom.example/")!)
        for zoom in [1, 1.5] {
            var ratio = 0.0
            let deadline = Date().addingTimeInterval(5)
            while Date() < deadline, abs(ratio - zoom) > 0.01 {
                webView.pageZoom = zoom // A page that commits puts the site's own level back.
                try await Task.sleep(nanoseconds: 25_000_000)
                ratio = (try? await webView.evaluateJavaScript("outerWidth / innerWidth")) as? Double ?? 0
            }
            XCTAssertEqual(ratio, zoom, accuracy: 0.01)
        }
    }

    func testExtensionTabPlacementAcrossSpacesAndPinnedSections() {
        let state = BrowserState.makeIncognito()
        let first = state.newTab(url: URL(string: "https://one.example"), select: false)
        let second = state.newTab(url: URL(string: "https://two.example"), select: false, extensionIndex: 0)
        XCTAssertTrue(state.allTabs[0] === second)
        XCTAssertTrue(state.allTabs[1] === first)

        let pinned = state.newTab(url: URL(string: "https://pin.example"), select: false, extensionIndex: 0, pinned: true)
        XCTAssertTrue(state.allTabs[0] === pinned)
        XCTAssertEqual(state.section(of: pinned), .pinned)

        let space = Space(name: "Other", icon: "folder", colorHex: "#000000", profileID: state.currentProfile.id)
        state.spaces.append(space)
        let other = state.newTab(url: URL(string: "https://other.example"), select: false, in: space)
        let index = state.allTabs.firstIndex { $0 === other }!
        let before = state.newTab(url: URL(string: "https://before.example"), select: false, extensionIndex: index)
        XCTAssertTrue(state.space(containing: before) === space)
        XCTAssertEqual(space.tabs.firstIndex { $0 === before }, space.tabs.firstIndex { $0 === other }! - 1)

        state.move(first, to: .pinned)
        XCTAssertEqual(state.section(of: first), .pinned)
        state.move(first, to: .tabs, at: 1)
        XCTAssertEqual(state.section(of: first), .tabs)
        XCTAssertEqual(space.tabs.contains { $0 === first }, false)
    }
}

final class VersionTests: XCTestCase {
    func testBrowserMajorVersionCountsFourWeeklyReleases() {
        let calendar = Calendar(identifier: .gregorian)
        let date = { (y: Int, m: Int, d: Int) in calendar.date(from: DateComponents(year: y, month: m, day: d))! }
        XCTAssertEqual(BrowserVersions.currentMajorVersion(known: 142, releasedOn: (2025, 10, 28), now: date(2025, 10, 1)), 142)
        XCTAssertEqual(BrowserVersions.currentMajorVersion(known: 142, releasedOn: (2025, 10, 28), now: date(2025, 11, 24)), 142)
        XCTAssertEqual(BrowserVersions.currentMajorVersion(known: 142, releasedOn: (2025, 10, 28), now: date(2025, 11, 25)), 143)
        XCTAssertEqual(BrowserVersions.currentMajorVersion(known: 142, releasedOn: (2025, 10, 28), now: date(2026, 10, 27)), 155)
    }

    func testChromeMajorVersionGoesTwoWeeklyFromChrome153() {
        let calendar = Calendar(identifier: .gregorian)
        let date = { (y: Int, m: Int, d: Int) in calendar.date(from: DateComponents(year: y, month: m, day: d, hour: 12))! }
        // Four-weekly before 8 September 2026.
        XCTAssertEqual(BrowserVersions.chromeMajorVersion(now: date(2025, 11, 25)), 143)
        XCTAssertEqual(BrowserVersions.chromeMajorVersion(now: date(2026, 9, 7)), 153)
        // Two-weekly since, each version counted from a week after its release.
        XCTAssertEqual(BrowserVersions.chromeMajorVersion(now: date(2026, 9, 8)), 153)
        XCTAssertEqual(BrowserVersions.chromeMajorVersion(now: date(2026, 9, 28)), 153)
        XCTAssertEqual(BrowserVersions.chromeMajorVersion(now: date(2026, 9, 29)), 154)
        XCTAssertEqual(BrowserVersions.chromeMajorVersion(now: date(2026, 12, 15)), 159)
        XCTAssertEqual(BrowserVersions.chromeMajorVersion(now: date(2026, 12, 22)), 160)
        XCTAssertTrue(BrowserVersions.chromeUserAgent.contains("Chrome/\(BrowserVersions.chromeMajorVersion()).0.0.0"))
        XCTAssertEqual(ExtensionManager.chromeProdVersion, "\(BrowserVersions.chromeMajorVersion()).0.0.0")
    }

    func testExtensionVersionComparison() {
        XCTAssertTrue(ExtensionManager.isVersion("1.10", newerThan: "1.9"))
        XCTAssertTrue(ExtensionManager.isVersion("2.0", newerThan: "1.99.99"))
        XCTAssertTrue(ExtensionManager.isVersion("1.0.1", newerThan: "1.0"))
        XCTAssertFalse(ExtensionManager.isVersion("1.0", newerThan: "1.0.0"))
        XCTAssertFalse(ExtensionManager.isVersion("1.2.3", newerThan: "1.2.3"))
        XCTAssertFalse(ExtensionManager.isVersion("1.2", newerThan: "1.10"))
        XCTAssertTrue(ExtensionManager.isVersion("2.1b1", newerThan: "2.0"))
    }
}

final class ExtensionInstallTests: XCTestCase {
    func testGeckoManifestDetection() {
        XCTAssertTrue(ExtensionManager.isGeckoManifest(["browser_specific_settings": ["gecko": ["id": "a@b"]]]))
        XCTAssertTrue(ExtensionManager.isGeckoManifest(["applications": ["gecko": ["id": "a@b"]]]))
        XCTAssertFalse(ExtensionManager.isGeckoManifest(["manifest_version": 3, "name": "x"]))
        XCTAssertFalse(ExtensionManager.isGeckoManifest(["browser_specific_settings": ["safari": [:]]]))
    }

    func testChromeDownloadURLUsesCurrentVersionAndArch() {
        let url = ExtensionManager.chromeDownloadURL(id: String(repeating: "a", count: 32)).absoluteString
        XCTAssertTrue(url.contains("prodversion=\(ExtensionManager.chromeProdVersion)"))
        XCTAssertTrue(url.contains("arch=\(ExtensionManager.chromeArch)"))
        XCTAssertFalse(url.contains("prodversion=140.0.0.0"))
    }

    func testShimGoesBeforeFirstScriptOrIntoHead() {
        func at(_ html: String) -> String {
            String(html[ExtensionCompat.shimInsertionPoint(in: html)...])
        }
        XCTAssertTrue(at("<html><head><title>x</title><script src=a.js></script>").hasPrefix("<script src=a.js>"))
        XCTAssertTrue(at("<html><head><title>x</title></head><body>hi</body>").hasPrefix("</head>"))
        XCTAssertTrue(at("<body>hi</body>").hasPrefix("<body>"))
        XCTAssertTrue(at("<!DOCTYPE html>hi").hasPrefix("hi"))
        XCTAssertEqual(at("hi"), "hi")
    }
}

final class ExtensionWebRequestTests: XCTestCase {
    func testOnActionIgnoredReportsDroppedBlockingModifications() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("compat-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try "{}".write(to: directory.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
        ExtensionCompat.patch(extensionAt: directory)
        let shim = try String(contentsOf: directory.appendingPathComponent(ExtensionCompat.shimName), encoding: .utf8)

        let context = try XCTUnwrap(JSContext())
        context.evaluateScript("""
        var self = this;
        var location = { protocol: 'chrome-extension:' };
        function makeEvent() {
          return {
            listeners: [],
            addListener(fn, filter, options) { this.listeners.push({ fn, filter, options }); },
            removeListener(fn) { this.listeners = this.listeners.filter((entry) => entry.fn !== fn); },
            hasListener(fn) { return this.listeners.some((entry) => entry.fn === fn); },
            fire(...args) { return this.listeners.slice().map((entry) => entry.fn(...args)); },
          };
        }
        var chrome = {
          tabs: {
            create: () => Promise.reject(new Error('__tuff_api__:{"value":null}')),
            onRemoved: makeEvent(),
          },
          runtime: { onMessage: makeEvent(), getManifest: () => ({}) },
          webRequest: {
            onBeforeRequest: makeEvent(),
            onBeforeSendHeaders: makeEvent(),
            onHeadersReceived: makeEvent(),
            onAuthRequired: makeEvent(),
          },
        };
        var browser = chrome;
        """)
        XCTAssertNil(context.exception)
        context.evaluateScript(shim)
        XCTAssertNil(context.exception)
        context.evaluateScript("""
        self.testDone = false;
        self.testError = null;
        (async () => {
          const ignored = [];
          const onIgnored = (details) => ignored.push(details);
          chrome.webRequest.onActionIgnored.addListener(onIgnored);
          const filter = { urls: ['<all_urls>'] };
          const request = (id, type = 'xmlhttprequest') => ({
            requestId: id, url: 'https://example.test/' + id, method: 'GET',
            tabId: 1, frameId: 0, parentFrameId: -1, type,
          });

          chrome.webRequest.onBeforeRequest.addListener((details) =>
            details.requestId === 'one' || details.requestId === 'after-removal'
              ? { redirectUrl: 'https://elsewhere.test/', cancel: true } : undefined, filter, ['blocking']);
          chrome.webRequest.onBeforeRequest.addListener((details) =>
            details.requestId === 'nonblocking' ? { redirectUrl: 'https://not-blocking.test/' } : undefined, filter, []);
          chrome.webRequest.onBeforeRequest.addListener((details) =>
            details.requestId === 'cancel' ? { cancel: true } : undefined, filter, ['blocking']);
          chrome.webRequest.onBeforeSendHeaders.addListener(
            () => Promise.resolve({ requestHeaders: [{ name: 'X-Test', value: 'yes' }] }), filter, ['asyncBlocking']);
          chrome.webRequest.onHeadersReceived.addListener(
            () => ({ redirectUrl: 'https://redirected.test/', responseHeaders: [] }), filter, ['blocking']);
          let answerAuth;
          chrome.webRequest.onAuthRequired.addListener((details, callback) => { answerAuth = callback; }, filter, ['asyncBlocking']);

          chrome.webRequest.onBeforeRequest.fire(request('one', 'main_frame'));
          chrome.webRequest.onBeforeRequest.fire(request('nonblocking'));
          chrome.webRequest.onBeforeRequest.fire(request('cancel'));
          const pending = chrome.webRequest.onBeforeSendHeaders.fire(request('two')).filter((value) => value && typeof value.then === 'function');
          chrome.webRequest.onHeadersReceived.fire(request('three'));
          chrome.webRequest.onAuthRequired.fire(request('four'), () => {});
          answerAuth({ authCredentials: { username: 'user', password: 'secret' } });
          await Promise.all(pending);
          await Promise.resolve();
          await Promise.resolve();

          const before = ignored.length;
          chrome.webRequest.onActionIgnored.removeListener(onIgnored);
          chrome.webRequest.onBeforeRequest.fire(request('after-removal', 'main_frame'));
          await Promise.resolve();
          self.testResult = JSON.stringify({
            actions: ignored.map((details) => details.requestId + ':' + details.action).sort(),
            before,
            after: ignored.length,
            hasListener: chrome.webRequest.onActionIgnored.hasListener(onIgnored),
            hasListeners: chrome.webRequest.onActionIgnored.hasListeners(),
          });
          self.testDone = true;
        })().catch((error) => {
          self.testError = String(error && error.stack || error);
          self.testDone = true;
        });
        """)
        XCTAssertNil(context.exception)

        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline && !context.objectForKeyedSubscript("testDone").toBool() {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertNil(context.exception)
        XCTAssertTrue(context.objectForKeyedSubscript("testError").isNull, context.objectForKeyedSubscript("testError").toString())
        XCTAssertTrue(context.objectForKeyedSubscript("testDone").toBool())
        let json = try XCTUnwrap(context.objectForKeyedSubscript("testResult").toString())
        let result = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        XCTAssertEqual(result["actions"] as? [String], [
            "four:auth_credentials", "one:redirect", "three:redirect", "three:response_headers", "two:request_headers",
        ])
        XCTAssertEqual(result["before"] as? Int, 5)
        XCTAssertEqual(result["after"] as? Int, 5)
        XCTAssertEqual(result["hasListener"] as? Bool, false)
        XCTAssertEqual(result["hasListeners"] as? Bool, false)
    }
}

final class ExtensionUpdateTests: XCTestCase {
    func testUpdatePreservesDisabledStateAndBrowserPreferences() {
        let links = [UUID(), UUID()]
        let existing = ExtensionRecord(
            id: "test", source: .chrome, storeID: "test", name: "Old", version: "1.0", enabled: false,
            path: nil, lastError: nil, sidePanel: SidePanelPrefs(path: "panel.html", enabled: true, openOnActionClick: true),
            linkedTo: links, pinned: true
        )
        let update = ExtensionRecord(
            id: "test", source: .chrome, storeID: "test", name: "New", version: "2.0", enabled: true, path: nil
        )
        let merged = ExtensionManager.preservingState(of: existing, into: update)
        XCTAssertFalse(merged.enabled)
        XCTAssertEqual(merged.linkedTo, links)
        XCTAssertEqual(merged.pinned, true)
        XCTAssertEqual(merged.sidePanel, existing.sidePanel)
        XCTAssertEqual(merged.version, "2.0")
        XCTAssertEqual(ExtensionManager.preservingState(of: nil, into: update), update)
    }

    func testReadsVersionFromChromeUpdateCheck() {
        let tag = #"<updatecheck _esbAllowlist="true" prodversion="1.2" status="ok" version="2026.1116.1650"/>"#
        XCTAssertEqual(ExtensionManager.updateCheckVersion(in: tag, installed: "1.0"), "2026.1116.1650")
        XCTAssertEqual(ExtensionManager.updateCheckVersion(in: #"<updatecheck status="noupdate"/>"#, installed: "1.0"), "1.0")
    }
}

final class ExtensionResourceTests: XCTestCase {
    func testPowerAssertionIsReleasedOnExtensionUnload() {
        let id = "power-cleanup-test"
        let system = ExtensionSystem.shared
        defer { system.releaseKeepAwake(extensionID: id) }
        system.requestKeepAwake(level: "display", extensionID: id)
        XCTAssertTrue(system.hasKeepAwakeAssertion(extensionID: id))
        system.extensionUnloaded(id)
        XCTAssertFalse(system.hasKeepAwakeAssertion(extensionID: id))
        system.requestKeepAwake(level: "system", extensionID: id)
        XCTAssertTrue(system.hasKeepAwakeAssertion(extensionID: id))
        system.extensionUnloaded(id)
        XCTAssertFalse(system.hasKeepAwakeAssertion(extensionID: id))
    }

    func testNotificationIdentifiersAreNamespaced() {
        let a = ExtensionNotifications.storageID("same", extensionID: "extension-a")
        let b = ExtensionNotifications.storageID("same", extensionID: "extension-b")
        XCTAssertNotEqual(a, b)
        XCTAssertEqual(ExtensionNotifications.parse(storageID: a)?.id, "same")
        XCTAssertEqual(ExtensionNotifications.parse(storageID: a)?.extensionID, "extension-a")
        XCTAssertNil(ExtensionNotifications.parse(storageID: "website-notification"))
    }

    func testPausedDownloadShape() {
        let item = DownloadItem(filename: "file")
        item.chromeID = 42
        item.state = .failed(DownloadItem.pausedReason)
        XCTAssertEqual(ExtensionDownloads.chromeState(item), "in_progress")
        XCTAssertEqual(ExtensionDownloads.chromeItem(item)["paused"] as? Bool, true)
        item.state = .failed("Server failed")
        XCTAssertEqual(ExtensionDownloads.chromeState(item), "interrupted")
        XCTAssertEqual(ExtensionDownloads.chromeItem(item)["paused"] as? Bool, false)
        XCTAssertEqual(ExtensionDownloads.chromeItem(item)["error"] as? String, "Server failed")
    }

    func testDownloadListAndPersistenceAvoidInlineURLPayloads() {
        let small = URL(string: "data:image/png;base64,AAAA")!
        XCTAssertEqual(DownloadManager.persistenceFields(url: small, retryable: true).url, small)

        let large = URL(string: "data:image/png;base64," + String(repeating: "A", count: 70 * 1024))!
        let fields = DownloadManager.persistenceFields(url: large, retryable: true)
        XCTAssertNil(fields.url)
        XCTAssertFalse(fields.retryable)

        let item = DownloadItem(filename: "image.png")
        item.url = large
        XCTAssertEqual(DownloadsWebPage.dict(item)["url"] as? String, "")
        let web = URL(string: "https://example.com/image.png")!
        item.url = web
        XCTAssertEqual(DownloadsWebPage.dict(item)["url"] as? String, web.absoluteString)
        XCTAssertEqual(DownloadManager.persistenceFields(url: web, retryable: true).url, web)
    }

    @MainActor
    func testQuittingDoesNotStartQueuedDownloads() {
        let manager = DownloadManager.shared
        let saved = manager.items
        defer { manager.items = saved }
        let queued = DownloadItem(filename: "next")
        queued.state = .failed(DownloadItem.queuedReason)
        queued.transferState = HTTPTransfer.State(url: URL(string: "https://example.invalid/next")!)
        let active = DownloadItem(filename: "first")
        active.transfer = HTTPTransfer(state: .init(url: URL(string: "https://example.invalid/first")!), connections: 1, limiter: nil)
        manager.items = [queued, active]
        manager.pauseAllForQuit {}
        XCTAssertTrue(manager.items.allSatisfy(\.isPaused))
        XCTAssertNil(queued.transfer)
        XCTAssertNotNil(queued.transferState)
    }

    func testLongDownloadHistoryKeepsUnfinishedFiles() {
        let history = (0..<110).map { i in
            let item = DownloadItem(filename: String(i))
            item.state = .finished
            return item
        }
        let paused = DownloadItem(filename: "paused")
        paused.state = .failed(DownloadItem.pausedReason)
        let interrupted = DownloadItem(filename: "interrupted")
        interrupted.state = .failed("Disconnected")
        interrupted.resumeData = Data([1])
        let hidden = DownloadItem(filename: "private")
        hidden.isPrivate = true
        let saved = DownloadManager.itemsToSave(history + [paused, hidden, interrupted])
        XCTAssertEqual(saved.map(\.id), history.prefix(100).map(\.id) + [paused.id, interrupted.id])
    }

    /// "Clear Finished" leaves downloads that are only waiting (and their part files) alone.
    func testOnlyFinishedAndFailedDownloadsAreCleared() {
        func item(_ state: DownloadItem.State) -> DownloadItem {
            let item = DownloadItem(filename: "file")
            item.state = state
            return item
        }
        XCTAssertTrue(item(.finished).isClearable)
        XCTAssertTrue(item(.failed("Server failed")).isClearable)
        XCTAssertFalse(item(.running).isClearable)
        XCTAssertFalse(item(.failed(DownloadItem.pausedReason)).isClearable)
        XCTAssertFalse(item(.failed("Paused when Tuff quit")).isClearable)
        XCTAssertFalse(item(.failed(DownloadItem.queuedReason)).isClearable)
        let starting = item(.failed("Server failed"))
        starting.startPending = true
        XCTAssertFalse(starting.isClearable)
    }

    /// Clearing a failed download that was replacing a file deletes only its temporary file,
    /// never the user's file at the destination, including after a relaunch from an older list.
    func testClearingFailedOverwriteKeepsOriginalFile() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tuff-overwrite-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let original = folder.appendingPathComponent("report.txt")
        let temp = folder.appendingPathComponent(".report.txt.1234.download")
        try Data("mine".utf8).write(to: original)
        try Data("part".utf8).write(to: temp)

        let replacing = DownloadItem(filename: "report.txt")
        replacing.destination = original
        replacing.partialFile = temp
        replacing.resumeData = Data([1])
        replacing.state = .failed("Failed")
        DownloadManager.discardIncompleteFile(replacing)
        XCTAssertTrue(FileManager.default.fileExists(atPath: original.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: temp.path))

        // Restored from a list that didn't record where the part was.
        let restored = DownloadItem(filename: "report.txt")
        restored.destination = original
        restored.resumeData = Data([1])
        restored.incompleteAtDestination = false
        restored.state = .failed("Failed")
        DownloadManager.discardIncompleteFile(restored)
        XCTAssertTrue(FileManager.default.fileExists(atPath: original.path))

        // A download that was writing straight to its destination: that file is the part.
        let direct = DownloadItem(filename: "report.txt")
        direct.destination = original
        direct.resumeData = Data([1])
        direct.state = .failed("Failed")
        DownloadManager.discardIncompleteFile(direct)
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
    }

    func testExtensionDownloadFilenameAndConflictAction() throws {
        XCTAssertTrue(ExtensionDownloadRequest.isValidFilename("folder/report.txt"))
        XCTAssertFalse(ExtensionDownloadRequest.isValidFilename("../report.txt"))
        XCTAssertFalse(ExtensionDownloadRequest.isValidFilename("/tmp/report.txt"))
        XCTAssertFalse(ExtensionDownloadRequest.isValidFilename("folder//report.txt"))

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tuff-downloads-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let original = AppSettings.shared.downloads
        defer {
            AppSettings.shared.downloads = original
            try? FileManager.default.removeItem(at: folder)
        }
        var downloads = original
        downloads.folderPath = folder.path
        AppSettings.shared.downloads = downloads

        let item = DownloadItem(filename: "report.txt")
        item.requestedFilename = "nested/report.txt"
        item.conflictAction = .overwrite
        let destination = DownloadManager.preferredDestination(for: item, suggested: "other.txt")
        XCTAssertEqual(destination, folder.appendingPathComponent("nested/report.txt"))
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("old".utf8).write(to: destination)
        XCTAssertEqual(DownloadManager.preferredDestination(for: item, suggested: "other.txt"), destination)
        item.conflictAction = .uniquify
        XCTAssertEqual(DownloadManager.preferredDestination(for: item, suggested: "other.txt").lastPathComponent, "report 2.txt")
        item.conflictAction = .prompt
        item.saveLocation = .downloadsFolder
        XCTAssertTrue(DownloadManager.shouldAsk(for: item, destination: destination))
        item.conflictAction = .overwrite
        XCTAssertFalse(DownloadManager.shouldAsk(for: item, destination: destination))
        item.saveLocation = .ask
        XCTAssertTrue(DownloadManager.shouldAsk(for: item, destination: destination))
    }

    func testTurboDownloadReferrerFollowsDefaultPolicy() {
        let page = URL(string: "https://user:pw@site.example/docs/page?id=7#top")!
        let referrer = { DownloadManager.referrer(from: $0, to: URL(string: $1)!) }
        XCTAssertEqual(referrer(page, "https://site.example/file.zip"), "https://site.example/docs/page?id=7")
        XCTAssertEqual(referrer(page, "https://cdn.example/file.zip"), "https://site.example/")
        XCTAssertEqual(referrer(page, "https://site.example:8443/file.zip"), "https://site.example/")
        XCTAssertNil(referrer(page, "http://site.example/file.zip"), "no Referer from HTTPS to HTTP")
        XCTAssertEqual(referrer(URL(string: "https://site.example/")!, "https://site.example/f"), "https://site.example/")
        XCTAssertNil(referrer(nil, "https://site.example/f"))
        XCTAssertNil(referrer(URL(string: "tuff://downloads")!, "https://site.example/f"))
    }
}

/// Favicon downloads carry the page profile's cookies for the icon's address, and no others.
final class FaviconCookieTests: XCTestCase {
    private func cookie(_ name: String, domain: String, path: String = "/", secure: Bool = false, expires: Date? = nil) -> HTTPCookie {
        var properties: [HTTPCookiePropertyKey: Any] = [.name: name, .value: "1", .domain: domain, .path: path]
        if secure { properties[.secure] = "TRUE" }
        if let expires { properties[.expires] = expires }
        return HTTPCookie(properties: properties)!
    }

    func testMatchesDomainPathSecureAndExpiry() {
        let cookies = [
            cookie("host", domain: "cdn.example.com"),
            cookie("domain", domain: ".example.com"),
            cookie("other", domain: "example.org"),
            cookie("path", domain: ".example.com", path: "/icons"),
            cookie("deep", domain: ".example.com", path: "/static"),
            cookie("secure", domain: ".example.com", secure: true),
            cookie("old", domain: ".example.com", expires: Date(timeIntervalSince1970: 1)),
        ]
        let names = { (url: String) in Set(FaviconStore.cookies(cookies, for: URL(string: url)!).map(\.name)) }
        XCTAssertEqual(names("https://cdn.example.com/icons/a.png"), ["host", "domain", "path", "secure"])
        XCTAssertEqual(names("http://example.com/favicon.ico"), ["domain"])
        XCTAssertEqual(names("https://example.com/iconsx/a.png"), ["domain", "secure"])
        XCTAssertEqual(names("https://notexample.com/"), [])
    }

    func testCookiePathBoundariesEmptyPathsAndExactExpiry() {
        let now = Date()
        let scoped = cookie("path", domain: ".example.com", path: "/foo")
        let expired = cookie("expired", domain: ".example.com", expires: now)
        XCTAssertEqual(FaviconStore.cookies([scoped], for: URL(string: "https://example.com/foo")!).map(\.name), ["path"])
        XCTAssertEqual(FaviconStore.cookies([scoped], for: URL(string: "https://example.com/foo/bar")!).map(\.name), ["path"])
        XCTAssertEqual(FaviconStore.cookies([scoped], for: URL(string: "https://example.com/foobar")!).map(\.name), [])
        let root = cookie("root", domain: ".example.com")
        XCTAssertEqual(FaviconStore.cookies([root], for: URL(string: "https://example.com")!).map(\.name), ["root"])
        XCTAssertEqual(FaviconStore.cookies([scoped], for: URL(string: "https://example.com")!).map(\.name), [])
        XCTAssertEqual(FaviconStore.cookies([expired], for: URL(string: "https://example.com/")!, now: now).map(\.name), [])
        XCTAssertEqual(FaviconStore.cookies([scoped], for: URL(string: "https://other.example.org/foo")!).map(\.name), [])
    }
}

/// Parsing for the extension APIs Tuff implements itself.
final class ExtensionAPITests: XCTestCase {
    func testNativeAPIPermissionPolicy() {
        for (namespace, permission) in ["history": "history", "downloads": "downloads", "management": "management", "browsingData": "browsingData"] {
            XCTAssertEqual(ExtensionAPIPermissions.required(namespace: namespace, method: "deleteAll"), permission)
        }
        XCTAssertEqual(ExtensionAPIPermissions.required(namespace: "settings", method: "set", args: ["path": "proxy.settings"]), "proxy")
        XCTAssertEqual(ExtensionAPIPermissions.required(namespace: "settings", method: "set", args: ["path": "privacy.services.safeBrowsingEnabled"]), "privacy")
        XCTAssertEqual(ExtensionAPIPermissions.required(namespace: "notifications", method: "getAll"), "notifications")
        XCTAssertEqual(ExtensionAPIPermissions.required(namespace: "userScripts", method: "register"), "userScripts")
        XCTAssertEqual(ExtensionAPIPermissions.required(namespace: "__events", method: "subscribe", args: ["event": "history.onVisited"]), "history")
        XCTAssertNil(ExtensionAPIPermissions.required(namespace: "__events", method: "subscribe", args: ["event": "tabs.onZoomChange"]))
        XCTAssertNil(ExtensionAPIPermissions.required(namespace: "tabs", method: "extras"))
        for method in ["getSelf", "uninstallSelf", "getPermissionWarningsByManifest"] {
            XCTAssertNil(ExtensionAPIPermissions.required(namespace: "management", method: method), method)
        }
        for method in ["getAll", "get", "getPermissionWarningsById", "setEnabled", "uninstall", "install"] {
            XCTAssertEqual(ExtensionAPIPermissions.required(namespace: "management", method: method), "management", method)
        }
    }

    func testExtensionDownloadRequestOptions() throws {
        let url = URL(string: "https://example.com/report")!
        let post = try ExtensionDownloadRequest.request(url: url, options: [
            "method": "post", "body": "a=1", "headers": [["name": "X-Token", "value": "abc"]],
        ])
        XCTAssertEqual(post.httpMethod, "POST")
        XCTAssertEqual(post.httpBody, Data("a=1".utf8))
        XCTAssertEqual(post.value(forHTTPHeaderField: "X-Token"), "abc")
        XCTAssertEqual(try ExtensionDownloadRequest.request(url: url, options: [:]).httpMethod, "GET")
        XCTAssertThrowsError(try ExtensionDownloadRequest.request(url: url, options: ["method": "PUT"]))
        XCTAssertThrowsError(try ExtensionDownloadRequest.request(url: url, options: ["body": "x"]))
        XCTAssertThrowsError(try ExtensionDownloadRequest.request(url: url, options: ["headers": [["name": "Cookie", "value": "a=b"]]]))
        XCTAssertThrowsError(try ExtensionDownloadRequest.request(url: url, options: ["headers": [["name": "Sec-Fetch-Mode", "value": "x"]]]))
        XCTAssertThrowsError(try ExtensionDownloadRequest.request(url: url, options: ["headers": [["name": "X-A", "value": "a\r\nB: c"]]]))
        XCTAssertThrowsError(try ExtensionDownloadRequest.request(url: URL(string: "file:///etc/passwd")!, options: [:]))
    }

    func testIncognitoSiteOverridesKeepFollowingNormalSettings() {
        let settings = SiteSettings.shared
        let key = "overlay-\(UUID().uuidString.prefix(8).lowercased()).example"
        let url = URL(string: "https://\(key)/page")
        defer {
            settings.remove(site: key)
            settings.forgetIncognito()
        }
        settings.update(key: key, incognito: false) { $0.javaScript = false }
        settings.update(key: key, incognito: true) { $0.images = false }
        // A later normal change still reaches Incognito; Incognito's own choice stays its own.
        settings.update(key: key, incognito: false) { $0.javaScript = true; $0.popups = false }
        let incognito = settings.entry(for: url, incognito: true)
        XCTAssertEqual(incognito.javaScript, true)
        XCTAssertEqual(incognito.popups, false)
        XCTAssertEqual(incognito.images, false)
        XCTAssertNil(settings.entry(for: url, incognito: false).images)
        XCTAssertEqual(settings.incognitoOverrides(for: url).images, false)
        XCTAssertNil(settings.incognitoOverrides(for: url).javaScript)
        // Incognito-only blocking never reaches normal windows' rules.
        let quoted = NSRegularExpression.escapedPattern(for: key)
        let mentions: ([[String: Any]]) -> Bool = { rules in
            rules.contains { (($0["trigger"] as? [String: Any])?["if-top-url"] as? [String])?.contains { $0.contains(quoted) } == true }
        }
        XCTAssertTrue(mentions(settings.contentRulesJSON(incognito: true)))
        XCTAssertFalse(mentions(settings.contentRulesJSON(incognito: false)))
        settings.forgetIncognito()
        XCTAssertNil(settings.entry(for: url, incognito: true).images)
        XCTAssertFalse(mentions(settings.contentRulesJSON(incognito: true)))
    }

    func testSessionOnlyCookieMatching() {
        func cookie(_ domain: String, secure: Bool) -> HTTPCookie {
            var properties: [HTTPCookiePropertyKey: Any] = [.domain: domain, .path: "/", .name: "a", .value: "b"]
            if secure { properties[.secure] = "TRUE" }
            return HTTPCookie(properties: properties)!
        }
        XCTAssertEqual(SiteSettings.cookieOrigin(cookie(".example.com", secure: true))?.absoluteString, "https://example.com/")
        XCTAssertEqual(SiteSettings.cookieOrigin(cookie("example.com", secure: false))?.absoluteString, "http://example.com/")

        let settings = SiteSettings.shared
        let base = "quit-\(UUID().uuidString.prefix(8).lowercased()).example"
        let httpOnlyRule = "http://\(base)/*"
        defer {
            settings.remove(site: httpOnlyRule)
            settings.remove(site: "keep.\(base)")
            settings.remove(site: base)
        }
        // An http:-only rule covers the site's non-Secure cookies, not its Secure ones.
        settings.update(key: httpOnlyRule, incognito: false) { $0.cookies = "session_only" }
        XCTAssertTrue(settings.clearsAtQuit(cookie(base, secure: false)))
        XCTAssertFalse(settings.clearsAtQuit(cookie(base, secure: true)))
        // A more specific "allow" wins over a broader "until quit".
        settings.update(key: base, incognito: false) { $0.cookies = "session_only" }
        settings.update(key: "keep.\(base)", incognito: false) { $0.cookies = "allow" }
        XCTAssertTrue(settings.clearsAtQuit(cookie(".shop.\(base)", secure: true)))
        XCTAssertFalse(settings.clearsAtQuit(cookie("keep.\(base)", secure: true)))
    }

    func testHeldExtensionEventsAreBoundedAndDropped() {
        let push = ExtensionEventPush.shared
        let id = "held-\(UUID().uuidString)"
        defer { push.extensionUnloaded(id) }
        for n in 0..<(ExtensionEventPush.heldLimit + 20) {
            push.emitWhenListening(ExtensionExternalMessaging.event, args: [n], to: id, extra: ["externalRequest": n])
        }
        XCTAssertEqual(push.heldCount(for: id), ExtensionEventPush.heldLimit)
        push.dropHeld(extensionID: id) { ($0.extra["externalRequest"] as? Int) == ExtensionEventPush.heldLimit + 19 }
        XCTAssertEqual(push.heldCount(for: id), ExtensionEventPush.heldLimit - 1)
        push.dropHeld(extensionID: id) { _ in true }
        XCTAssertEqual(push.heldCount(for: id), 0)
    }

    func testNavigationHeaderEffects() {
        let original = [["name": "Content-Type", "value": "text/plain"], ["name": "Content-Security-Policy", "value": "default-src 'self'"]]
        var modified = original.filter { $0["name"] != "Content-Security-Policy" }
        modified[0]["value"] = "text/html; charset=utf-8"
        modified.append(["name": "Set-Cookie", "value": "a=1; Path=/"])
        let effects = ExtensionWebRequestBlocking.navigationHeaderEffects(original: original, modified: modified)
        XCTAssertFalse(effects.download)
        XCTAssertEqual(effects.addedCookies, ["a=1; Path=/"])
        XCTAssertEqual(effects.contentType, "text/html; charset=utf-8")
        XCTAssertEqual(effects.ignored, ["content-security-policy"])

        let attachment = ExtensionWebRequestBlocking.navigationHeaderEffects(
            original: original, modified: original + [["name": "Content-Disposition", "value": "attachment; filename=a.txt"]])
        XCTAssertTrue(attachment.download)
        XCTAssertTrue(attachment.ignored.isEmpty)
        XCTAssertTrue(ExtensionWebRequestBlocking.navigationHeaderEffects(original: original, modified: original).ignored.isEmpty)
    }

    func testImportedBookmarksMergeIntoBookmarks() {
        let page = { (title: String, url: String) in ImportedBookmark(title: title, url: URL(string: url)) }
        var imported = ImportedBookmarks()
        imported.bar = [
            page("Apple", "https://apple.com/"),
            ImportedBookmark(title: "Work", url: nil, children: [page("Docs", "https://docs.example/a"), page("Wiki", "https://wiki.example/")]),
        ]
        imported.roots = [ImportedBookmark(title: "Other Bookmarks", url: nil, children: [page("News", "https://news.example/")])]
        let existing = [
            Bookmark(title: "Apple", url: URL(string: "https://APPLE.com")),
            Bookmark(title: "work", url: nil, children: [Bookmark(title: "Wiki", url: URL(string: "https://wiki.example"))]),
        ]
        let first = BrowserImporter.merge(imported, into: existing)
        XCTAssertEqual(first.added, 2)
        XCTAssertEqual(first.list.count, 3)
        XCTAssertEqual(first.list[1].children.compactMap(\.url?.absoluteString), ["https://wiki.example", "https://docs.example/a"])
        XCTAssertEqual(first.list[2].title, "Other Bookmarks")
        XCTAssertEqual(first.list[2].children.first?.url?.absoluteString, "https://news.example/")
        // Importing again adds nothing.
        let again = BrowserImporter.merge(imported, into: first.list)
        XCTAssertEqual(again.added, 0)
        XCTAssertEqual(again.list, first.list)
    }

    func testMenuBridgeNeedsMenusPermission() {
        for method in ["registerItem", "removeItem", "overrideContext"] {
            XCTAssertEqual(ExtensionAPIPermissions.required(namespace: "menus", method: method), "menus")
        }
        XCTAssertEqual(ExtensionAPIPermissions.event("menus.onShown"), "menus")
        XCTAssertFalse(ExtensionAPIPermissions.granted("menus", in: [.tabs, .storage]))
        XCTAssertTrue(ExtensionAPIPermissions.granted("menus", in: [.menus]))
        XCTAssertTrue(ExtensionAPIPermissions.granted("menus", in: [.contextMenus]))
        XCTAssertTrue(ExtensionAPIPermissions.granted("history", in: [WKWebExtension.Permission(rawValue: "history")]))
        XCTAssertFalse(ExtensionAPIPermissions.granted("history", in: [.contextMenus]))
    }

    func testContentSettingsPatterns() throws {
        XCTAssertNil(try ExtensionContentSettings.parse("<all_urls>"))
        XCTAssertNil(try ExtensionContentSettings.parse("*://*/*"))
        let site = try XCTUnwrap(try ExtensionContentSettings.parse("https://*.Example.com/*"))
        XCTAssertEqual(site.scheme, "https")
        XCTAssertEqual(site.host, "*.example.com")
        XCTAssertTrue(site.matches(URL(string: "https://example.com/a")))
        XCTAssertTrue(site.matches(URL(string: "https://mail.example.com/a")))
        XCTAssertFalse(site.matches(URL(string: "http://mail.example.com/a")))
        let wildcard = try XCTUnwrap(try ExtensionContentSettings.parse("*://example.org:8080/"))
        XCTAssertEqual(wildcard.scheme, "*")
        XCTAssertEqual(wildcard.port, "8080")
        XCTAssertTrue(wildcard.matches(URL(string: "http://example.org:8080/a")))
        XCTAssertTrue(wildcard.matches(URL(string: "https://example.org:8080/a")))
        XCTAssertFalse(wildcard.matches(URL(string: "https://example.org:8443/a")))
        XCTAssertFalse(wildcard.matches(URL(string: "https://sub.example.org:8080/a")))
        XCTAssertThrowsError(try ExtensionContentSettings.parse("file:///x"))
    }

    func testThemeColours() {
        XCTAssertEqual(ExtensionTheme.color("#f00")?.hexString.uppercased(), "#FF0000")
        XCTAssertEqual(ExtensionTheme.color("#00ff0080")?.hexString.uppercased(), "#00FF00")
        XCTAssertEqual(ExtensionTheme.color("rgb(0, 0, 255)")?.hexString.uppercased(), "#0000FF")
        XCTAssertEqual(ExtensionTheme.color([255, 255, 255])?.hexString.uppercased(), "#FFFFFF")
        XCTAssertNil(ExtensionTheme.color("nonsense"))
    }

    func testTabGroupTitlePatterns() {
        XCTAssertTrue(ExtensionTabGroups.titleMatches("Work stuff", pattern: "work*"))
        XCTAssertTrue(ExtensionTabGroups.titleMatches("Work", pattern: "Work"))
        XCTAssertFalse(ExtensionTabGroups.titleMatches("Homework", pattern: "Work"))
        XCTAssertTrue(ExtensionTabGroups.titleMatches("a.b", pattern: "a.b"))
        XCTAssertFalse(ExtensionTabGroups.titleMatches("axb", pattern: "a.b"))
    }

    func testContainerColours() {
        XCTAssertEqual(ExtensionContainers.colorName(for: NSColor(hex: "#2E6BE6")), "blue")
        XCTAssertEqual(ExtensionContainers.colorName(for: NSColor(hex: "#E53935")), "red")
        XCTAssertEqual(ExtensionContainers.colorName(for: NSColor(hex: "#777777")), "toolbar")
        XCTAssertEqual(ExtensionContainers.colorName(for: nil), "toolbar")
    }

    func testOmniboxDescriptionsLoseMarkup() {
        XCTAssertEqual(ExtensionOmnibox.plain("<match>React</match> &amp; <dim>docs</dim> &lt;3"), "React & docs <3")
    }

    func testDynamicScriptGlobConversion() {
        let include = ExtensionContentScripts.globRegex("https://*.example.com/path/*")
        let exclude = ExtensionContentScripts.globRegex("*secret?")
        XCTAssertNotNil(try? NSRegularExpression(pattern: include))
        let url = "https://sub.example.com/path/file"
        XCTAssertTrue((try? NSRegularExpression(pattern: include))?.firstMatch(in: url, range: NSRange(url.startIndex..., in: url)) != nil)
        XCTAssertEqual(exclude, "^.*secret.$")
    }

    func testProxyConfigs() throws {
        XCTAssertNil(try ExtensionProxyPlan.configurations(for: ["mode": "system"]))
        XCTAssertNotNil(try ExtensionProxyPlan.configurations(for: ["mode": "direct"]))
        XCTAssertNotNil(try ExtensionProxyPlan.configurations(for: ["proxyType": "none"]))
        let chrome = try ExtensionProxyPlan.configurations(for: [
            "mode": "fixed_servers",
            "rules": ["singleProxy": ["scheme": "socks5", "host": "127.0.0.1", "port": 1080], "bypassList": ["*.local", "<local>", "example.com"]],
        ])
        XCTAssertEqual(chrome?.count, 1)
        var excluded: [String] = []
        if let proxy = chrome?.first { nw_proxy_config_enumerate_excluded_domains(proxy) { excluded.append(String(cString: $0)) } }
        XCTAssertEqual(excluded, ["local", "example.com"])
        XCTAssertEqual(try ExtensionProxyPlan.configurations(for: ["proxyType": "manual", "http": "proxy.test:3128"])?.count, 1)
        XCTAssertNil(try ExtensionProxyPlan.configurations(for: ["proxyType": "system"]))
        XCTAssertThrowsError(try ExtensionProxyPlan.configurations(for: ["mode": "pac_script"]))
        XCTAssertNotNil(try ExtensionProxyPlan.configurations(for: ["mode": "fixed_servers", "rules": ["singleProxy": ["scheme": "socks4", "host": "x"]]]))
        XCTAssertNotNil(try ExtensionProxyPlan.configurations(for: ["proxyType": "manual", "socks": "x:1", "socksVersion": 4]))
        XCTAssertThrowsError(try ExtensionProxyPlan.configurations(for: ["mode": "fixed_servers", "rules": ["singleProxy": ["scheme": "quic", "host": "x"]]]))
        XCTAssertThrowsError(try ExtensionProxyPlan.configurations(for: ["mode": "bogus"]))
    }

    func testDeclarativeContentURLFilters() {
        let url = URL(string: "https://docs.example.com:8443/guide/intro?lang=en#top")!
        let match = { ExtensionDeclarativeContent.urlMatches(url, $0) }
        XCTAssertTrue(match([:]))
        XCTAssertTrue(match(["hostSuffix": "example.com", "schemes": ["https"]]))
        XCTAssertTrue(match(["hostEquals": "docs.example.com", "pathPrefix": "/guide"]))
        XCTAssertTrue(match(["hostContains": ".example."]))
        XCTAssertTrue(match(["queryContains": "lang=en", "urlSuffix": "lang=en"]))  // the fragment isn't part of the URL
        XCTAssertTrue(match(["ports": [80, [8000, 9000]]]))
        XCTAssertTrue(match(["urlMatches": "^https://docs\\.example\\.com"]))
        XCTAssertTrue(match(["originAndPathMatches": "example\\.com:8443/guide/"]))
        XCTAssertFalse(match(["hostSuffix": "example.org"]))
        XCTAssertFalse(match(["hostSuffix": "example.com", "schemes": ["http"]]))
        XCTAssertFalse(match(["ports": [443]]))
        XCTAssertFalse(match(["pathEquals": "/guide"]))
        XCTAssertEqual(ExtensionAPIPermissions.required(namespace: "declarativeContent", method: "addRules"), "declarativeContent")
        XCTAssertEqual(ExtensionAPIPermissions.required(namespace: "bookmarks", method: "create"), "bookmarks")
        XCTAssertNil(ExtensionAPIPermissions.required(namespace: "i18n", method: "detectLanguage"))
    }
}

final class HistoryStoreTests: XCTestCase {
    func testVisitsAreRetainedAndProfilesAreIndependent() throws {
        let original = AppSettings.shared.privacy
        var privacy = original
        privacy.saveHistory = true
        AppSettings.shared.privacy = privacy
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("tuff-history-\(UUID().uuidString)")
        var store: HistoryStore! = HistoryStore(file: file, loadInBackground: false)
        defer {
            store = nil
            AppSettings.shared.privacy = original
            try? FileManager.default.removeItem(at: file)
        }
        let home = UUID()
        let school = UUID()
        let url = URL(string: "https://example.com/page")!
        store.record(url: url, title: "Example", profileID: home)
        store.record(url: url, title: "Example", profileID: home)
        store.record(url: url, title: "School example", profileID: school)

        XCTAssertEqual(store.chromeVisits(for: url, profileID: home).count, 2)
        XCTAssertEqual(store.chromeVisits(for: url, profileID: school).count, 1)
        XCTAssertEqual(store.browse(HistoryStore.Filter(), offset: 0, limit: 20, profileID: home).total, 2)
        XCTAssertEqual(store.browse(HistoryStore.Filter(), offset: 0, limit: 20, profileID: school).total, 1)
        store.deleteUrl(url, profileID: home)
        XCTAssertEqual(store.chromeVisits(for: url, profileID: home).count, 0)
        XCTAssertEqual(store.chromeVisits(for: url, profileID: school).count, 1)

        store.saveNow(synchronously: true)
        let saved = try JSONDecoder().decode([HistoryEntry].self, from: Data(contentsOf: file))
        XCTAssertEqual(saved.count, 1)
        XCTAssertEqual(saved.first?.profileID, school)
    }

    func testDeletingARangeKeepsVisitsOutsideIt() {
        let original = AppSettings.shared.privacy
        var privacy = original
        privacy.saveHistory = true
        AppSettings.shared.privacy = privacy
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("tuff-history-\(UUID().uuidString)")
        var store: HistoryStore! = HistoryStore(file: file, loadInBackground: false)
        defer {
            store = nil
            AppSettings.shared.privacy = original
            try? FileManager.default.removeItem(at: file)
        }
        let profile = UUID()
        let url = URL(string: "https://example.com/repeated")!
        let yesterday = Date().addingTimeInterval(-86400)
        let today = Date()
        store.merge([HistoryEntry(url: url, title: "Repeated", lastVisit: today, visits: 2, visitDates: [yesterday, today])], profileID: profile)
        store.deleteRange(startTime: today.addingTimeInterval(-1).timeIntervalSince1970 * 1000, endTime: today.addingTimeInterval(1).timeIntervalSince1970 * 1000, profileID: profile)
        let visits = store.chromeVisits(for: url, profileID: profile)
        XCTAssertEqual(visits.count, 1)
        XCTAssertEqual(visits.first?["visitTime"] as? Double, yesterday.timeIntervalSince1970 * 1000)
        XCTAssertEqual(store.browse(HistoryStore.Filter(), offset: 0, limit: 20, profileID: profile).total, 1)
        store.deleteVisit(url: url, at: yesterday.timeIntervalSince1970 * 1000, profileID: profile)
        XCTAssertEqual(store.chromeVisits(for: url, profileID: profile).count, 0)
    }

    func testLegacyAdoptionWaitsForTheHistoryRead() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("tuff-history-\(UUID().uuidString)")
        var store: HistoryStore! = HistoryStore(file: file, loadInBackground: false)
        defer {
            store = nil
            try? FileManager.default.removeItem(at: file)
        }
        try Data("not ready".utf8).write(to: file)
        let profile = UUID()
        store.adoptLegacyEntries(profileID: profile)

        // If adoption had forced a read above, this later valid read would never happen.
        let entry = HistoryEntry(url: URL(string: "https://example.com/legacy")!, title: "Legacy", lastVisit: Date(), visits: 1)
        try JSONEncoder().encode([entry]).write(to: file)
        XCTAssertEqual(store.count(profileID: profile), 1)
        XCTAssertEqual(store.entries(profileID: profile).first?.title, "Legacy")
    }

    func testHistoryIndexStaysConsistentAndVisitDatesAreBounded() {
        let original = AppSettings.shared.privacy
        var privacy = original
        privacy.saveHistory = true
        AppSettings.shared.privacy = privacy
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("tuff-history-\(UUID().uuidString)")
        var store: HistoryStore! = HistoryStore(file: file, loadInBackground: false)
        defer {
            store = nil
            AppSettings.shared.privacy = original
            try? FileManager.default.removeItem(at: file)
        }
        let profile = UUID()
        let url = URL(string: "https://example.com/popular")!
        let now = Date()
        let dates = (0..<120).map { now.addingTimeInterval(TimeInterval(-$0)) }
        store.merge([HistoryEntry(url: url, title: "Original", lastVisit: now, visits: 120, visitDates: dates)], profileID: profile)
        XCTAssertEqual(store.entries(profileID: profile).first?.visits, 120)
        XCTAssertEqual(store.chromeVisits(for: url, profileID: profile).count, HistoryEntry.visitDateLimit)
        XCTAssertEqual(store.hostCompletion(for: "exam", profileID: profile), "example.com")
        XCTAssertEqual(store.search("Original", profileID: profile).count, 1)
        XCTAssertEqual(store.topSites(profileID: profile).count, 1)

        store.updateTitle(url: url, title: "Renamed", profileID: profile)
        XCTAssertEqual(store.search("Renamed", profileID: profile).count, 1)
        XCTAssertEqual(store.topSites(profileID: profile).first?["title"] as? String, "Renamed")
        store.deleteUrl(url, profileID: profile)
        XCTAssertNil(store.hostCompletion(for: "exam", profileID: profile))
        XCTAssertTrue(store.topSites(profileID: profile).isEmpty)
    }
}

final class SitePermissionDecisionTests: XCTestCase {
    func testCombinedCaptureAndIncognitoInheritance() {
        let permissions = SitePermissions.shared
        let origin = "https://\(UUID().uuidString).example"
        XCTAssertNil(permissions.decision(origin: origin, kind: .cameraAndMicrophone, incognito: false))
        permissions.record(origin: origin, kind: .camera, granted: false, remember: false, incognito: false)
        permissions.record(origin: origin, kind: .microphone, granted: false, remember: false, incognito: false)
        XCTAssertEqual(permissions.decision(origin: origin, kind: .cameraAndMicrophone, incognito: false), false)
        XCTAssertEqual(permissions.decision(origin: origin, kind: .camera, incognito: true), false)

        let allowed = "https://\(UUID().uuidString).example"
        permissions.record(origin: allowed, kind: .camera, granted: true, remember: false, incognito: false)
        XCTAssertNil(permissions.decision(origin: allowed, kind: .camera, incognito: true))
        permissions.record(origin: allowed, kind: .camera, granted: true, remember: true, incognito: true)
        XCTAssertEqual(permissions.decision(origin: allowed, kind: .camera, incognito: true), true)
    }

    func testPerSiteSettings() {
        let permissions = SitePermissions.shared
        let origin = "https://\(UUID().uuidString).example"
        defer { permissions.removeAll(origin: origin) }
        XCTAssertEqual(permissions.setting(origin: origin, kind: .camera, incognito: false), .ask)

        // Each device is set on its own; a request for both needs both allowed.
        permissions.set(.allow, origin: origin, kind: .camera, incognito: false)
        XCTAssertEqual(permissions.setting(origin: origin, kind: .camera, incognito: false), .allow)
        XCTAssertNil(permissions.decision(origin: origin, kind: .cameraAndMicrophone, incognito: false))
        permissions.set(.allow, origin: origin, kind: .microphone, incognito: false)
        XCTAssertEqual(permissions.decision(origin: origin, kind: .cameraAndMicrophone, incognito: false), true)
        permissions.set(.deny, origin: origin, kind: .camera, incognito: false)
        XCTAssertEqual(permissions.decision(origin: origin, kind: .cameraAndMicrophone, incognito: false), false)

        // Ask forgets the answer, including one given only for this session.
        permissions.record(origin: origin, kind: .location, granted: true, remember: false, incognito: false)
        XCTAssertEqual(permissions.setting(origin: origin, kind: .location, incognito: false), .allow)
        permissions.set(.ask, origin: origin, kind: .location, incognito: false)
        XCTAssertNil(permissions.decision(origin: origin, kind: .location, incognito: false))

        // A setting replaces a session answer that disagrees with it.
        permissions.record(origin: origin, kind: .notifications, granted: false, remember: false, incognito: false)
        permissions.set(.allow, origin: origin, kind: .notifications, incognito: false)
        XCTAssertEqual(permissions.decision(origin: origin, kind: .notifications, incognito: false), true)

        // A camera-and-microphone answer is kept for each device.
        let both = "https://\(UUID().uuidString).example"
        defer { permissions.removeAll(origin: both) }
        permissions.record(origin: both, kind: .cameraAndMicrophone, granted: true, remember: true, incognito: false)
        XCTAssertEqual(permissions.setting(origin: both, kind: .camera, incognito: false), .allow)
        XCTAssertEqual(permissions.setting(origin: both, kind: .microphone, incognito: false), .allow)
        XCTAssertTrue(permissions.origins.contains(both))

        // Incognito's settings stay there; it inherits Deny but not Allow.
        permissions.set(.allow, origin: both, kind: .location, incognito: true)
        XCTAssertEqual(permissions.setting(origin: both, kind: .location, incognito: true), .allow)
        XCTAssertEqual(permissions.setting(origin: both, kind: .location, incognito: false), .ask)
        XCTAssertEqual(permissions.setting(origin: both, kind: .camera, incognito: true), .ask)
        XCTAssertEqual(permissions.setting(origin: origin, kind: .camera, incognito: true), .deny)
        permissions.forgetIncognito()
    }

    func testOriginOfAddress() {
        XCTAssertEqual(SitePermissions.origin(of: URL(string: "https://Example.com/a?b")), "https://example.com")
        XCTAssertEqual(SitePermissions.origin(of: URL(string: "http://example.com:8080/")), "http://example.com:8080")
        XCTAssertEqual(SitePermissions.origin(of: URL(string: "https://example.com:443/")), "https://example.com")
        XCTAssertNil(SitePermissions.origin(of: URL(string: "about:blank")))
    }

    func testPerProfilePermissionIsolationAndLegacyAdoption() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tuff-perms-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("site-permissions.json")

        let work = UUID()
        let personal = UUID()
        let origin = "https://meet.example.com"

        // Pre-profile entries on disk are adopted into the primary profile, while wildcards stay global.
        let legacyJSON = """
        [
            {"host": "https://legacy.example.com", "kind": "camera", "granted": true},
            {"host": "https://*.global.example.com:*", "kind": "location", "granted": false}
        ]
        """
        try Data(legacyJSON.utf8).write(to: file)

        let permissions = SitePermissions(file: file)
        permissions.adoptLegacyEntries(profileID: personal)
        XCTAssertEqual(permissions.decision(origin: "https://legacy.example.com", kind: .camera, profileID: personal, incognito: false), true)
        XCTAssertNil(permissions.decision(origin: "https://legacy.example.com", kind: .camera, profileID: work, incognito: false))
        XCTAssertEqual(permissions.decision(origin: "https://sub.global.example.com", kind: .location, profileID: work, incognito: false), false)

        // Camera, microphone and location permissions never carry between normal profiles.
        permissions.record(origin: origin, kind: .camera, granted: true, remember: true, profileID: work, incognito: false)
        permissions.record(origin: origin, kind: .microphone, granted: true, remember: false, profileID: work, incognito: false)
        permissions.record(origin: origin, kind: .location, granted: false, remember: true, profileID: work, incognito: false)

        XCTAssertEqual(permissions.decision(origin: origin, kind: .camera, profileID: work, incognito: false), true)
        XCTAssertEqual(permissions.decision(origin: origin, kind: .microphone, profileID: work, incognito: false), true)
        XCTAssertEqual(permissions.decision(origin: origin, kind: .cameraAndMicrophone, profileID: work, incognito: false), true)
        XCTAssertEqual(permissions.decision(origin: origin, kind: .location, profileID: work, incognito: false), false)

        XCTAssertNil(permissions.decision(origin: origin, kind: .camera, profileID: personal, incognito: false))
        XCTAssertNil(permissions.decision(origin: origin, kind: .microphone, profileID: personal, incognito: false))
        XCTAssertNil(permissions.decision(origin: origin, kind: .cameraAndMicrophone, profileID: personal, incognito: false))
        XCTAssertNil(permissions.decision(origin: origin, kind: .location, profileID: personal, incognito: false))

        // Settings and origins list reflect only the requested profile.
        XCTAssertEqual(permissions.setting(origin: origin, kind: .camera, profileID: work, incognito: false), .allow)
        XCTAssertEqual(permissions.setting(origin: origin, kind: .camera, profileID: personal, incognito: false), .ask)
        XCTAssertTrue(permissions.origins(for: work).contains(origin))
        XCTAssertFalse(permissions.origins(for: personal).contains(origin))

        // Incognito inherits Deny from the given profile, never Allow.
        XCTAssertEqual(permissions.decision(origin: origin, kind: .location, profileID: work, incognito: true), false)
        XCTAssertNil(permissions.decision(origin: origin, kind: .camera, profileID: work, incognito: true))
        XCTAssertNil(permissions.decision(origin: origin, kind: .location, profileID: personal, incognito: true))

        // Reload from disk preserves profile ownership.
        let reloaded = SitePermissions(file: file)
        XCTAssertEqual(reloaded.decision(origin: origin, kind: .camera, profileID: work, incognito: false), true)
        XCTAssertNil(reloaded.decision(origin: origin, kind: .camera, profileID: personal, incognito: false))

        // Deleting a profile removes only its permissions.
        reloaded.removeAll(for: work)
        XCTAssertNil(reloaded.decision(origin: origin, kind: .camera, profileID: work, incognito: false))
        XCTAssertEqual(reloaded.decision(origin: "https://legacy.example.com", kind: .camera, profileID: personal, incognito: false), true)
    }
}

private final class PageWaiter: NSObject, WKNavigationDelegate {
    let loaded: XCTestExpectation
    init(_ loaded: XCTestExpectation) { self.loaded = loaded }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { loaded.fulfill() }
}

final class BrowserRegressionTests: XCTestCase {
    func testMiniPlayerOnlyShowsRepresentableTimes() throws {
        for duration: Double in [.nan, .infinity, .greatestFiniteMagnitude, Double(Int.max), 0, -1] {
            XCTAssertNil(MediaProgress(elapsed: 10, duration: duration))
        }
        XCTAssertNil(MediaProgress(elapsed: .infinity, duration: 10))
        let progress = try XCTUnwrap(MediaProgress(elapsed: 1.25, duration: 5))
        XCTAssertEqual(progress.fraction, 0.25)
        XCTAssertEqual(MediaProgress(elapsed: -1, duration: 5)?.elapsed, 0)
        XCTAssertEqual(MediaProgress(elapsed: 6, duration: 5)?.elapsed, 5)
    }

    func testAllowlistIsRecordedBeforeBlockerListsActivate() {
        let blocker = ContentBlocker.shared
        let controller = WKUserContentController()
        let original = AppSettings.shared.privacy
        defer {
            AppSettings.shared.privacy = original
            blocker.prepare(controller, for: URL(string: "https://outside.example")!)
        }
        var privacy = original
        privacy.blockAds = true
        privacy.adBlockAllowlist = ["allowed.example"]
        AppSettings.shared.privacy = privacy
        blocker.prepare(controller, for: URL(string: "https://allowed.example")!)
        XCTAssertTrue(blocker.isSkipping(controller))
        blocker.prepare(controller, for: URL(string: "https://outside.example")!)
        XCTAssertFalse(blocker.isSkipping(controller))
    }

    /// New visits wait for the 30 s save; a deletion goes to disk within a few seconds and takes
    /// the waiting visits with it.
    func testVisitsSaveLaterButDeletionsSoon() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["TUFF_SLOW_TESTS"] == "1", "waits 8 s; run make test-full")
        let original = AppSettings.shared.privacy
        var privacy = original
        privacy.saveHistory = true
        AppSettings.shared.privacy = privacy
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("tuff-history-\(UUID().uuidString)")
        var store: HistoryStore! = HistoryStore(file: file, loadInBackground: false)
        defer {
            store = nil
            AppSettings.shared.privacy = original
            try? FileManager.default.removeItem(at: file)
        }
        let profile = UUID()
        let kept = URL(string: "https://example.com/kept")!
        let gone = URL(string: "https://example.com/gone")!
        store.record(url: kept, title: "Kept", profileID: profile)
        store.record(url: gone, title: "Gone", profileID: profile)
        RunLoop.main.run(until: Date().addingTimeInterval(4))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))

        store.deleteUrl(gone, profileID: profile)
        RunLoop.main.run(until: Date().addingTimeInterval(4))
        let saved = try JSONDecoder().decode([HistoryEntry].self, from: Data(contentsOf: file))
        XCTAssertEqual(saved.map(\.url), [kept])
    }

    func testDelayedHistoryWriteCannotOverwriteNewerState() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("tuff-history-writer-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        let writer = HistoryWriter(label: "test.history-writer-\(UUID().uuidString)")
        let started = expectation(description: "old write started")
        let release = DispatchSemaphore(value: 0)
        writer.write {
            started.fulfill()
            _ = release.wait(timeout: .now() + 2)
            try? Data("old".utf8).write(to: file, options: .atomic)
        }
        wait(for: [started], timeout: 1)
        writer.write { try? Data("new".utf8).write(to: file, options: .atomic) }
        release.signal()
        writer.write(synchronously: true) {}
        XCTAssertEqual(String(decoding: try Data(contentsOf: file), as: UTF8.self), "new")
    }

    func testIncognitoDownloadsHideAndRejectPersistentTorrentState() {
        let browser = BrowserState.makeIncognito()
        let loaded = expectation(description: "private downloads state")
        DownloadsWebPage.handle("dl.state", [:], browser: browser) { value, error in
            let state = value as? [String: Any]
            XCTAssertNil(error)
            XCTAssertEqual((state?["torrents"] as? [[String: Any]])?.count, 0)
            XCTAssertEqual((state?["events"] as? [[String: Any]])?.count, 0)
            XCTAssertEqual((state?["pending"] as? [[String: Any]])?.count, 0)
            XCTAssertEqual(state?["torrentsEnabled"] as? Bool, false)
            loaded.fulfill()
        }
        wait(for: [loaded], timeout: 1)
        let rejected = expectation(description: "private torrent command rejected")
        DownloadsWebPage.handle("dl.torrent", ["action": "pause", "id": "not-present"], browser: browser) { value, error in
            XCTAssertNil(value)
            XCTAssertEqual(error, "Torrents aren’t available in Incognito")
            rejected.fulfill()
        }
        wait(for: [rejected], timeout: 1)
    }

    @MainActor
    func testUnsavedInputIncludesOrdinaryFieldsAndContenteditable() async {
        let loaded = expectation(description: "editor page loaded")
        let waiter = PageWaiter(loaded)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        Tab.installUnsavedInputTracking(into: configuration.userContentController)
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = waiter
        view.loadHTMLString("<input value='default'><div id='editor' contenteditable='true'>Initial</div>", baseURL: URL(string: "https://editor.example/")!)
        await fulfillment(of: [loaded], timeout: 2)

        func run(_ source: String) async {
            await withCheckedContinuation { continuation in
                view.evaluateJavaScript(source, in: nil, in: .page) { _ in continuation.resume() }
            }
        }
        func unsaved() async -> Tab.UnsavedInput {
            await withCheckedContinuation { continuation in
                Tab.checkUnsavedInput(in: view) { continuation.resume(returning: $0) }
            }
        }
        func dirty() async -> Bool { await unsaved() != .none }

        var value = await dirty()
        XCTAssertFalse(value)
        await run("document.querySelector('input').value = 'typed';")
        let kind = await unsaved()
        XCTAssertEqual(kind, .fields)
        await run("document.querySelector('input').value = 'default';")
        value = await dirty()
        XCTAssertFalse(value)

        await run("""
        var editor = document.getElementById('editor');
        editor.focus();
        editor.dispatchEvent(new InputEvent('beforeinput', { bubbles: true, inputType: 'insertText' }));
        editor.innerHTML = 'Edited';
        editor.dispatchEvent(new InputEvent('input', { bubbles: true, inputType: 'insertText' }));
        """)
        let editorKind = await unsaved()
        XCTAssertEqual(editorKind, .editor)
        await run("""
        var editor = document.getElementById('editor');
        editor.innerHTML = 'Initial';
        editor.dispatchEvent(new InputEvent('input', { bubbles: true, inputType: 'deleteContentBackward' }));
        """)
        value = await dirty()
        XCTAssertFalse(value)

        // Cleared rich-text editors (like Discord's Slate box after hitting Enter) leave empty
        // wrapper markup / zero-width spaces and must not trap a background tab awake forever.
        await run("""
        var editor = document.getElementById('editor');
        editor.innerHTML = 'Draft message';
        editor.dispatchEvent(new InputEvent('input', { bubbles: true, inputType: 'insertText' }));
        editor.innerHTML = '<span data-slate-zero-width="n">\\u200B<br></span>';
        editor.dispatchEvent(new InputEvent('input', { bubbles: true, inputType: 'deleteContentBackward' }));
        """)
        value = await dirty()
        XCTAssertFalse(value)

        // Search inputs are excluded from unsaved-form protection.
        await run("""
        var search = document.createElement('input');
        search.type = 'search';
        search.value = 'query';
        document.body.appendChild(search);
        """)
        value = await dirty()
        XCTAssertFalse(value)
        view.navigationDelegate = nil
    }

    /// Text typed into a field inside an iframe, same-origin or not, counts too.
    @MainActor
    func testUnsavedInputLooksInsideFrames() async {
        let loaded = expectation(description: "framed page loaded")
        let waiter = PageWaiter(loaded)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        Tab.installUnsavedInputTracking(into: configuration.userContentController)
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 400), configuration: configuration)
        view.navigationDelegate = waiter
        view.loadHTMLString("""
        <iframe id='same' srcdoc="<textarea></textarea>"></iframe>
        <iframe id='other' src="data:text/html,<input id=f value=start>"></iframe>
        """, baseURL: URL(string: "https://outer.example/"))
        await fulfillment(of: [loaded], timeout: 5)
        func unsaved() async -> Tab.UnsavedInput {
            await withCheckedContinuation { continuation in
                Tab.checkUnsavedInput(in: view) { continuation.resume(returning: $0) }
            }
        }
        func frames() async -> [WKFrameInfo] {
            await withCheckedContinuation { continuation in
                let selector = NSSelectorFromString("_frames:")
                typealias Frames = @convention(c) (AnyObject, Selector, @escaping @convention(block) (AnyObject?) -> Void) -> Void
                let method = class_getInstanceMethod(WKWebView.self, selector)!
                unsafeBitCast(method_getImplementation(method), to: Frames.self)(view, selector) { root in
                    let children = (root?.value(forKey: "childFrames") as? [AnyObject]) ?? []
                    continuation.resume(returning: children.compactMap { $0.value(forKey: "info") as? WKFrameInfo })
                }
            }
        }
        func run(_ source: String, in frame: WKFrameInfo) async {
            await withCheckedContinuation { continuation in
                view.evaluateJavaScript(source, in: frame, in: .page) { _ in continuation.resume() }
            }
        }
        var kind = await unsaved()
        XCTAssertEqual(kind, .none)
        let children = await frames()
        XCTAssertEqual(children.count, 2)
        for frame in children {
            await run("var f = document.querySelector('textarea, input'); f.value = 'typed in a frame';", in: frame)
            kind = await unsaved()
            XCTAssertEqual(kind, .fields, "\(frame.securityOrigin.host)")
            await run("var f = document.querySelector('textarea, input'); f.value = f.defaultValue;", in: frame)
            kind = await unsaved()
            XCTAssertEqual(kind, .none)
        }
        view.navigationDelegate = nil
    }

    /// Each frame learns only its own origin's notification decision, asked synchronously, and
    /// hears about a change at once; a page can't stop that or read anyone else's.
    @MainActor
    func testNotificationPermissionIsPerFrameAndFollowsChanges() async {
        final class Answers: NSObject, WKUIDelegate {
            var decisions: [String: String] = [:]
            var asked: [String] = []
            func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                         initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) {
                XCTAssertEqual(prompt, WebNotifications.permissionQuery)
                asked.append(frame.securityOrigin.host)
                completionHandler(decisions[frame.securityOrigin.host] ?? "default")
            }
        }
        let loaded = expectation(description: "framed page loaded")
        let waiter = PageWaiter(loaded)
        let answers = Answers()
        let listener = try! NWListener(using: .tcp, on: .any)
        let queue = DispatchQueue(label: "tuff.test.notify.frame")
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        let body = Data("<p>b</p>".utf8)
        let reply = Data("HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8) + body
        listener.newConnectionHandler = { conn in
            conn.start(queue: queue)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { _, _, _, _ in
                conn.send(content: reply, completion: .contentProcessed { _ in conn.cancel() })
            }
        }
        listener.start(queue: queue)
        defer { listener.cancel() }
        XCTAssertEqual(ready.wait(timeout: .now() + 3), .success)
        let port = listener.port!.rawValue

        // The frame is served from 127.0.0.1: a second HTTP origin.
        answers.decisions = ["a.example": "granted", "127.0.0.1": "denied"]
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        WebNotifications.install(into: configuration.userContentController)
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 400), configuration: configuration)
        view.navigationDelegate = waiter
        view.uiDelegate = answers
        view.loadHTMLString("<iframe src='http://127.0.0.1:\(port)/'></iframe>", baseURL: URL(string: "http://a.example/"))
        await fulfillment(of: [loaded], timeout: 5)

        func frames() async -> [WKFrameInfo] {
            await withCheckedContinuation { continuation in view.allFrames { continuation.resume(returning: $0 ?? []) } }
        }
        func run(_ source: String, in frame: WKFrameInfo) async -> String {
            await withCheckedContinuation { continuation in
                view.callAsyncJavaScript(source, arguments: [:], in: frame, in: .page) { result in
                    continuation.resume(returning: (try? result.get()).map { "\($0)" } ?? "error")
                }
            }
        }
        let all = await frames()
        XCTAssertEqual(all.count, 2)
        guard all.count == 2 else { return }
        let main = all[0], inner = all[1]
        var value = await run("return Notification.permission", in: main)
        XCTAssertEqual(value, "granted")
        value = await run("return Notification.permission", in: inner)
        XCTAssertEqual(value, "denied")
        value = await run("return Notification.permission", in: main)
        XCTAssertEqual(value, "granted")
        XCTAssertEqual(answers.asked.sorted(), ["127.0.0.1", "a.example"], "each frame asks once, for itself")

        // The old hook that carried every site's decisions is gone, and the new one can't be replaced.
        value = await run("return typeof window.__tuffNotifyUpdate", in: main)
        XCTAssertEqual(value, "undefined")
        value = await run("try { window.__tuffNotifyRefresh = function () {}; } catch (e) {} return 'ok'", in: inner)
        answers.decisions = ["a.example": "denied", "127.0.0.1": "granted"]
        WebNotifications.refreshPermission(in: view)
        try? await Task.sleep(nanoseconds: 300_000_000)
        value = await run("return Notification.permission", in: main)
        XCTAssertEqual(value, "denied")
        value = await run("return Notification.permission", in: inner)
        XCTAssertEqual(value, "granted")
        view.navigationDelegate = nil
        view.uiDelegate = nil
    }

    func testMemoryThresholdsScaleWithPhysicalRAM() {
        let gib: UInt64 = 1024 * 1024 * 1024
        let mib: UInt64 = 1024 * 1024

        XCTAssertEqual(ExtensionMemoryMonitor.limitBytes(physicalMemory: 8 * gib, underPressure: false), 384 * mib)
        XCTAssertEqual(ExtensionMemoryMonitor.limitBytes(physicalMemory: 8 * gib, underPressure: true), 256 * mib)
        XCTAssertEqual(ExtensionMemoryMonitor.limitBytes(physicalMemory: 16 * gib, underPressure: false), 512 * mib)
        XCTAssertEqual(ExtensionMemoryMonitor.limitBytes(physicalMemory: 32 * gib, underPressure: false), 768 * mib)

        XCTAssertEqual(BrowserState.maxAwakeBackgroundTabs(physicalMemory: 8 * gib), 6)
        XCTAssertEqual(BrowserState.maxAwakeBackgroundTabs(physicalMemory: 16 * gib), 12)
        XCTAssertEqual(BrowserState.maxAwakeBackgroundTabs(physicalMemory: 32 * gib), 20)

        XCTAssertEqual(BrowserState.heavyBackgroundTabBytes(physicalMemory: 8 * gib), 640 * mib)
        XCTAssertEqual(BrowserState.heavyBackgroundTabBytes(physicalMemory: 16 * gib), 1024 * mib)

        let ownFootprint = ProcessMemory.physicalFootprint(pid: getpid())
        XCTAssertNotNil(ownFootprint)
        XCTAssertGreaterThan(ownFootprint ?? 0, 0)
    }

    func testWebRequestShimSkipsFrameTrackerForAuthAndMainFrameOnlyListeners() throws {
        let context = try XCTUnwrap(JSContext())
        context.evaluateScript("""
        var self = this;
        var globalThis = this;
        var location = { protocol: 'chrome-extension:', href: 'chrome-extension://test/bg.js' };
        var makeEvent = () => {
          const list = [];
          return {
            addListener: (fn, filter) => list.push({ fn, filter }),
            removeListener: (fn) => { const i = list.findIndex((x) => x.fn === fn); if (i >= 0) list.splice(i, 1); },
            hasListener: (fn) => list.some((x) => x.fn === fn),
            hasListeners: () => list.length > 0,
            _list: list,
          };
        };
        var chrome = {
          tabs: {
            create: () => Promise.reject(new Error('__tuff_api__:{"value":null}')),
            onRemoved: makeEvent(),
          },
          runtime: { onMessage: makeEvent(), getManifest: () => ({}) },
          webRequest: {
            onBeforeRequest: makeEvent(),
            onBeforeRedirect: makeEvent(),
            onBeforeSendHeaders: makeEvent(),
            onAuthRequired: makeEvent(),
          },
        };
        var browser = chrome;
        """)
        XCTAssertNil(context.exception)
        context.evaluateScript(ExtensionCompat.shim)
        XCTAssertNil(context.exception)

        context.evaluateScript("""
        chrome.webRequest.onAuthRequired.addListener(() => {}, { urls: ['<all_urls>'] }, ['asyncBlocking']);
        chrome.webRequest.onBeforeRedirect.addListener(() => {}, { urls: ['<all_urls>'], types: ['main_frame'] });
        var beforeReqCountAfterMainFrameOnly = chrome.webRequest.onBeforeRequest._list.length;
        var redirectTypes = JSON.stringify(chrome.webRequest.onBeforeRedirect._list[0].filter.types);
        chrome.webRequest.onBeforeSendHeaders.addListener(() => {}, { urls: ['<all_urls>'], types: ['xmlhttprequest'] });
        var beforeReqCountAfterSubresource = chrome.webRequest.onBeforeRequest._list.length;
        """)
        XCTAssertNil(context.exception)
        XCTAssertEqual(context.objectForKeyedSubscript("beforeReqCountAfterMainFrameOnly")?.toInt32(), 0)
        XCTAssertEqual(context.objectForKeyedSubscript("redirectTypes")?.toString(), "[\"main_frame\"]")
        XCTAssertEqual(context.objectForKeyedSubscript("beforeReqCountAfterSubresource")?.toInt32(), 1)
    }
}


final class ContentBlockerFilterTests: XCTestCase {
    private func lists(_ filters: String) throws -> [[[String: Any]]] {
        let result = FilterListParser.parse([filters], validSelectors: { Set($0) })
        return try result.lists.map { source in
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data(source.utf8)) as? [[String: Any]])
        }
    }

    /// Every list's rules, in order.
    private func rules(_ filters: String) throws -> [[String: Any]] {
        try lists(filters).flatMap { $0 }
    }

    private func type(_ rule: [String: Any]) -> String? {
        (rule["action"] as? [String: Any])?["type"] as? String
    }

    private func trigger(_ rule: [String: Any]) -> [String: Any]? {
        rule["trigger"] as? [String: Any]
    }

    func testNetworkDomainExclusionDoesNotProduceAnInvalidTrigger() throws {
        let rules = try rules("||ads.example.test^$script,domain=news.example|~allowed.news.example")
        for rule in rules {
            let trigger = try XCTUnwrap(trigger(rule))
            XCTAssertFalse(trigger["if-domain"] != nil && trigger["unless-domain"] != nil)
        }
        let block = try XCTUnwrap(rules.first { ($0["action"] as? [String: Any])?["type"] as? String == "block" })
        XCTAssertEqual(trigger(block)?["if-domain"] as? [String], ["*news.example"])
        let exception = try XCTUnwrap(rules.first { ($0["action"] as? [String: Any])?["type"] as? String == "ignore-previous-rules" })
        XCTAssertEqual(trigger(exception)?["if-domain"] as? [String], ["*allowed.news.example"])
    }

    /// The exception that keeps a site-bound block off a subdomain comes before every other block,
    /// so it can't cancel an unrelated one for the same address there.
    func testExcludedSubdomainOnlyLiftsItsOwnBlock() throws {
        let list = try XCTUnwrap(lists("""
        ||ads.example.test^
        ||ads.example.test^$script,domain=news.example|~allowed.news.example
        """).first)
        let lift = try XCTUnwrap(list.firstIndex { (trigger($0)?["if-domain"] as? [String]) == ["*allowed.news.example"] })
        let scoped = try XCTUnwrap(list.firstIndex { (trigger($0)?["if-domain"] as? [String]) == ["*news.example"] })
        let everywhere = try XCTUnwrap(list.firstIndex { type($0) == "block" && trigger($0)?["if-domain"] == nil })
        XCTAssertEqual(type(list[lift]), "ignore-previous-rules")
        XCTAssertLessThan(scoped, lift)
        XCTAssertLessThan(lift, everywhere)
    }

    /// WebKit can't make an exception for a site but not its subdomain: skipped, not widened. A
    /// left-out site that isn't under an included one changes nothing.
    func testExceptionWithExcludedSubdomainIsSkipped() throws {
        XCTAssertTrue(try self.rules("@@||cdn.example^$domain=a.example|~b.a.example").isEmpty)
        let kept = try self.rules("@@||cdn.example^$domain=a.example|~other.example")
        XCTAssertFalse(kept.isEmpty)
        for rule in kept {
            XCTAssertEqual(trigger(rule)?["if-domain"] as? [String], ["*a.example"])
            XCTAssertNil(trigger(rule)?["unless-domain"])
        }
        XCTAssertTrue(try self.rules("||ads.example^$domain=~google.*|~b.example").isEmpty)
    }

    func testSpecificCosmeticExceptionOnlyCancelsTheNamedDomain() throws {
        let rules = try rules("""
        a.example,b.example##.advert
        a.example#@#.advert
        """)
        XCTAssertEqual(rules.count, 1)
        XCTAssertEqual(trigger(rules[0])?["if-domain"] as? [String], ["*b.example"])
    }

    func testCosmeticExclusionUsesOnlyOneWebKitDomainCondition() throws {
        let rules = try rules("a.example,~allowed.a.example##.advert")
        XCTAssertEqual(rules.count, 1)
        let trigger = try XCTUnwrap(trigger(rules[0]))
        XCTAssertNil(trigger["if-domain"])
        XCTAssertEqual(trigger["unless-domain"] as? [String], ["*allowed.a.example"])
        XCTAssertTrue((trigger["url-filter"] as? String)?.contains("a\\.example") == true)
    }

    func testGenericCosmeticExceptionRestoresItsExcludedSubdomain() throws {
        let rules = try rules("""
        ##[data-advert]
        a.example,~allowed.a.example#@#[data-advert]
        """)
        XCTAssertEqual(rules.count, 2)
        let generic = try XCTUnwrap(rules.first { trigger($0)?["unless-domain"] != nil })
        XCTAssertEqual(trigger(generic)?["unless-domain"] as? [String], ["*a.example"])
        let restored = try XCTUnwrap(rules.first { trigger($0)?["if-domain"] != nil })
        XCTAssertEqual(trigger(restored)?["if-domain"] as? [String], ["*allowed.a.example"])
    }

    /// Site-bound hiding fires on document loads only: as `url-filter: .*` rules on every load,
    /// each subresource a page fetched ran through all of them (Speedometer NewsSite, 3.5×).
    func testSiteBoundHidingOnlyTriggersOnDocumentLoads() throws {
        let rules = try rules("""
        news.example##.advert
        a.example,~allowed.a.example##.banner
        ##[data-sponsor]
        b.example#@#[data-sponsor]
        ##[data-plain]
        """)
        let hiding = rules.filter { type($0) == "css-display-none" && trigger($0)?.count ?? 0 > 1 }
        XCTAssertEqual(hiding.count, 3)
        for rule in hiding {
            XCTAssertEqual(trigger(rule)?["resource-type"] as? [String], ["document"])
        }
        // Unconditional generic hiding stays untouched (one shared style sheet per process).
        let generic = try XCTUnwrap(rules.first { type($0) == "css-display-none" && trigger($0)?.count == 1 })
        XCTAssertNil(trigger(generic)?["resource-type"])
    }

    func testUnsupportedEntityDomainCannotWidenRuleToEverySite() throws {
        let networkRules = try rules("*$script,1p,domain=~kat.ai|kat.*|kickass.*")
        XCTAssertTrue(networkRules.isEmpty)
        let cosmetic = try rules("kat.*,~allowed.example##.advert")
        XCTAssertTrue(cosmetic.isEmpty)
    }

    func testMixedDomainFiltersCompileInWebKit() throws {
        let result = FilterListParser.parse(["""
        ||ads.example.test^$script,domain=news.example|~allowed.news.example
        a.example,~allowed.a.example##.advert
        ##.advert
        ##.banner
        ##[data-banner]
        ##[data-advert]
        a.example,~allowed.a.example#@#.advert
        a.example,~allowed.a.example#@#[data-advert]
        @@||quiet.example^$generichide
        """], validSelectors: { Set($0) })
        XCTAssertEqual(result.lists.count, 2)
        XCTAssertEqual(result.generic.simple, [".banner"])
        XCTAssertEqual(result.generic.keyed[".advert"]?.map(\.selector), [".advert"])
        let store = try XCTUnwrap(WKContentRuleListStore.default())
        for source in result.lists {
            let id = "test.\(UUID().uuidString)"
            let compiled = expectation(description: "content rules compiled")
            store.compileContentRuleList(forIdentifier: id, encodedContentRuleList: source) { list, error in
                XCTAssertNil(error)
                XCTAssertNotNil(list)
                store.removeContentRuleList(forIdentifier: id) { _ in compiled.fulfill() }
            }
            wait(for: [compiled], timeout: 10)
        }
    }

    /// Generic hiding stays free of conditions (so WebKit makes it one shared style sheet), in a
    /// list of its own where `$generichide` can switch it off without touching network blocking.
    func testGenericHidingIsUnconditionalInAListOfItsOwn() throws {
        let lists = try lists("""
        ##[data-banner]
        ||ads.example^
        @@||quiet.example^$generichide
        """)
        let generic = try XCTUnwrap(lists.first { list in list.contains { type($0) == "css-display-none" } })
        let hiding = try XCTUnwrap(generic.first { type($0) == "css-display-none" })
        XCTAssertEqual(trigger(hiding)?.count, 1)
        XCTAssertEqual(trigger(hiding)?["url-filter"] as? String, "^https?://")
        let off = try XCTUnwrap(generic.last)
        XCTAssertEqual(type(off), "ignore-previous-rules")
        XCTAssertEqual(trigger(off)?["if-domain"] as? [String], ["*quiet.example"])
        XCTAssertFalse(generic.contains { type($0) == "block" })
        XCTAssertTrue(lists.contains { list in list.contains { type($0) == "block" } })
    }

    func testUnanchoredWildcardsAreNormalizedAndInnerWildcardsSkipped() throws {
        // Leading/trailing wildcards on unanchored edges collapse away; `://` anchors at scheme start.
        XCTAssertEqual(FilterListParser.urlRegexes("*_ad_"), ["_ad_"])
        XCTAssertEqual(FilterListParser.urlRegexes("/cmail2.com/t/*"), ["/cmail2\\.com/t/"])
        XCTAssertEqual(FilterListParser.urlRegexes("://analytics.*/collect"), ["^[^:]+://analytics\\..*/collect"])
        // Domain anchors require `://` so `blob:`, `about:srcdoc`, and `data:` never match.
        XCTAssertEqual(FilterListParser.urlRegexes("||ads.example^"), ["^[^:]+://([^/?#]*\\.)?ads\\.example[^-a-zA-Z0-9_.%]"])
        XCTAssertEqual(FilterListParser.urlRegexes("*"), ["^[^:]+://"])
        // Escaped literal dot + `*` at the end of a /regex/ is not stripped as `.*`.
        XCTAssertEqual(FilterListParser.urlRegexes("/foo\\.*/"), ["foo\\.*"])
        XCTAssertFalse(FilterListParser.hasDFASplittingWildcard("foo\\.*"))
        XCTAssertTrue(FilterListParser.hasDFASplittingWildcard("/track\\?.*&event="))
        XCTAssertTrue(FilterListParser.hasDFASplittingWildcard("^[^:]+://analytics\\..*/collect"))
        XCTAssertTrue(FilterListParser.hasDFASplittingWildcard("^[^:]+://([^/?#]*\\.)?ads\\.example/path.*file\\.js"))
        XCTAssertFalse(FilterListParser.hasDFASplittingWildcard("^[^:]+://([^/?#]*\\.)?ads\\.example/path/file\\.js"))

        let source = """
        *_ad_$script
        /cmail2.com/t/*$image
        ://analytics.*/collect$script
        ||ads.example^
        ||ads.example/path*file.js$script
        /track?*&event=$script
        @@||shop.example/assets/player-*/player.js$script
        @@||site.example^*/adverts.js$script
        @@||ads.example^*/keep.js$script
        """
        let builtIn = try rules(source)
        let blockURLs = builtIn.filter { type($0) == "block" }.compactMap { trigger($0)?["url-filter"] as? String }
        let excURLs = builtIn.filter { type($0) == "ignore-previous-rules" }.compactMap { trigger($0)?["url-filter"] as? String }
        XCTAssertTrue(blockURLs.contains("_ad_"))
        XCTAssertTrue(blockURLs.contains("/cmail2\\.com/t/"))
        XCTAssertFalse(blockURLs.contains { $0.contains("analytics") })
        XCTAssertFalse(blockURLs.contains { $0.contains("path.*file") })
        XCTAssertFalse(blockURLs.contains { $0.contains("track") })
        // Path-prefixed and unblocked-host exceptions narrow to their prefix; blocked ad-host exceptions stay exact.
        XCTAssertTrue(excURLs.contains("^[^:]+://([^/?#]*\\.)?shop\\.example/assets/player-"))
        XCTAssertTrue(excURLs.contains("^[^:]+://([^/?#]*\\.)?site\\.example[^-a-zA-Z0-9_.%]"))
        XCTAssertTrue(excURLs.contains("^[^:]+://([^/?#]*\\.)?ads\\.example[^-a-zA-Z0-9_.%].*/keep\\.js"))

        // User's own rules keep inner wildcards untouched.
        let own = FilterListParser.parse([source], scriptedGenericHiding: false, allowUnanchoredWildcards: true) { Set($0) }
        XCTAssertTrue(own.lists.joined().contains("track"))
        XCTAssertTrue(own.lists.joined().contains("path.*file"))
    }

    func testGenericSelectorsReadingStyleAttributeAreLeftOut() throws {
        for selector in [
            "html[lang] > body:not([style]) > div.captchaBody",
            ".wp-singular > div[data-sm][style*=\"2147483647\"] > iframe",
            "[STYLE] ~ div",
            "div:has([style])",
            ":not(.a [style]) .b",
            "div[style=\"position: fixed; inset: 0px; z-index: 2147483647;\"]",
            "[class^=\"div-gpt-ad\"]:not([style^=\"width: 1px; height: 1px; position: absolute;\"])",
            "#kt_player > div[style$=\"display: block;\"][style*=\"inset: 0px;\"]",
        ] {
            XCTAssertTrue(FilterListParser.readsStyleAttribute(selector), selector)
        }
        for selector in [
            ".ad > .banner",
            "a[href*=\"style\"] > img",
            "[data-style=\"1\"]",
            "div[title=\"[style]\"]",
        ] {
            XCTAssertFalse(FilterListParser.readsStyleAttribute(selector), selector)
        }
        let rules = try rules("""
        ##body:not([style]) > .gate
        ##.gate[style] > img
        ##div[style="position: fixed; inset: 0px;"]
        ##[data-banner]
        example.com##div[style="width: 300px;"]
        """)
        let selectors = rules.compactMap { ($0["action"] as? [String: Any])?["selector"] as? String }
        XCTAssertEqual(Set(selectors), ["[data-banner]", "div[style=\"width: 300px;\"]"])
        // Not handed to the script either.
        let parsed = FilterListParser.parse(["##.gate[style] > img\n##div[style=\"x\"]\n##.banner"], validSelectors: { Set($0) })
        XCTAssertEqual(parsed.generic.simple, [".banner"])
        XCTAssertTrue(parsed.generic.keyed.isEmpty)
    }

    /// In WebKit itself: generic hiding applies to an ordinary page and not to a `$generichide` one.
    func testGenericHidingAppliesExceptOnGenerichideSites() throws {
        // A selector that stays in the lists; hiding by class and id is `GenericHidingTests`.
        let result = FilterListParser.parse(["""
        ##[class="banner"]
        @@||quiet.example^$generichide
        @@||pahe.*^$ghide
        @@||search.example/results?$generichide
        """], validSelectors: { Set($0) })
        let store = try XCTUnwrap(WKContentRuleListStore.default())
        var compiled: [(id: String, list: WKContentRuleList)] = []
        for source in result.lists {
            let id = "test.\(UUID().uuidString)"
            let done = expectation(description: "compiled")
            store.compileContentRuleList(forIdentifier: id, encodedContentRuleList: source) { list, error in
                XCTAssertNil(error)
                if let list { compiled.append((id, list)) }
                done.fulfill()
            }
            wait(for: [done], timeout: 10)
        }
        defer {
            for entry in compiled { store.removeContentRuleList(forIdentifier: entry.id) { _ in } }
        }
        func display(on host: String) -> String? {
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = .nonPersistent()
            for entry in compiled { configuration.userContentController.add(entry.list) }
            let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), configuration: configuration)
            let loaded = expectation(description: "loaded \(host)")
            let waiter = PageWaiter(loaded)
            view.navigationDelegate = waiter
            view.loadHTMLString("<div class='banner'>ad</div>", baseURL: URL(string: "https://\(host)/")!)
            wait(for: [loaded], timeout: 10)
            var value: String?
            let read = expectation(description: "read \(host)")
            view.evaluateJavaScript("getComputedStyle(document.querySelector('.banner')).display") { result, _ in
                value = result as? String
                read.fulfill()
            }
            wait(for: [read], timeout: 10)
            view.navigationDelegate = nil
            return value
        }
        XCTAssertEqual(display(on: "news.example"), "none")
        XCTAssertEqual(display(on: "www.quiet.example"), "block")
        XCTAssertEqual(display(on: "pahe.li"), "block")
        XCTAssertEqual(display(on: "search.example/results?q=ad"), "block")
        XCTAssertEqual(display(on: "search.example/about"), "none")
    }

    func testProceduralRulesKeepTheirExceptionsWhenReindexed() throws {
        let input: [String: Any] = [
            "selectors": [".plain", "{\"selector\":\".one\"}", "{\"selector\":\".two\"}"],
            "selectorLists": ["0,1,-2", "2", "0"],
            "selectorListRefs": ["0", "1"],
            "hostnames": ["a.example", "b.example"],
            "regexes": [],
            "hasEntities": false,
        ]
        let output = try XCTUnwrap(AdvancedContentBlocker.proceduralOnly(JSONSerialization.data(withJSONObject: input)))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])
        XCTAssertEqual(object["selectors"] as? [String], ["{\"selector\":\".one\"}", "{\"selector\":\".two\"}"])
        XCTAssertEqual(object["selectorLists"] as? [String], ["0,-1", "1", ""])
    }

    /// The scriptlet bundles' data arrays become `JSON.parse` of a string, with the same values.
    func testScriptletDataLiteralsBecomeJSONParseWithTheSameValues() throws {
        let hosts = (0..<400).map { "host\($0).example" } + ["quote\"d", "back\\slash", "slash/"]
        let hostsJSON = String(data: try JSONSerialization.data(withJSONObject: hosts, options: [.withoutEscapingSlashes]), encoding: .utf8)!
        let source = """
        (function () {
        const scriptletHostnames = /* \(hosts.count) */ \(hostsJSON);
        const functionRefs = /* 2 */ [Math.min, Math.max];
        self.result = scriptletHostnames;
        })();
        """
        let compacted = AdvancedContentBlocker.compactingDataLiterals(source)
        XCTAssertTrue(compacted.contains("const scriptletHostnames = /* \(hosts.count) */ JSON.parse(\""))
        XCTAssertTrue(compacted.contains("const functionRefs = /* 2 */ [Math.min, Math.max];"))
        let context = try XCTUnwrap(JSContext())
        context.evaluateScript("var self = this;")
        context.evaluateScript(compacted)
        XCTAssertNil(context.exception)
        XCTAssertEqual(context.objectForKeyedSubscript("result").toArray() as? [String], hosts)
    }

    func testScriptletGuardFailsOpen() {
        let source = """
        (function uBOL_scriptlets($SECRET_ID$) {
        const scriptletHostnames = /* 2 */ ["example.com", "shop.*"];
        const arglists = [];
        })("secret-1");
        """
        let ruleset = AdvancedContentBlocker.ruleset(source)
        XCTAssertTrue(ruleset.guarded.hasPrefix("if (__tuffScriptletNeeds(\"secret-1\", "))
        XCTAssertTrue(ruleset.guarded.hasSuffix("\n}"))
        XCTAssertEqual(ruleset.index.hosts, ["example.com", "shop.*"])
        XCTAssertFalse(ruleset.index.everywhere)

        // No secret to find the framework by, or data that isn't there: left as it is, for every site.
        for unsupported in ["const scriptletHostnames = /* 1 */ [\"example.com\"];", "const scriptletHostnames = notJSON;\n})(\"s\");"] {
            let left = AdvancedContentBlocker.ruleset(unsupported)
            XCTAssertEqual(left.guarded, unsupported)
            XCTAssertTrue(left.index.everywhere)
        }
    }

    /// The cosmetic script finds a host's procedural filters (minus its exceptions), and doesn't
    /// load uBO's engine at all for a host that has none.
    func testCosmeticScriptAppliesOnlyTheFramesHostsFilters() throws {
        let one = #"{\"selector\":\".one\"}"#, two = #"{\"selector\":\".two\"}"#, three = #"{\"selector\":\".three\"}"#
        let dataSet = """
        {"selectors":["\(one)","\(two)","\(three)"],"selectorLists":["0,1","-2","2"],"selectorListRefs":[0,1,2],
         "hostnames":["a.example","sub.a.example","shop.*"],"regexes":[],"hasEntities":true}
        """
        let api = """
        self.apiLoaded = true;
        self.ProceduralFiltererAPI = class {
          addDeclaratives(list) { self.applied = (self.applied || []).concat(list.map(f => f.selector)); }
          addProcedurals(list) { self.applied = (self.applied || []).concat(list.map(f => f.selector)); }
        };
        """
        let script = AdvancedContentBlocker.cosmeticScript(api: api, dataSets: [dataSet])
        func run(on host: String) throws -> (loaded: Bool, applied: [String]) {
            let context = try XCTUnwrap(JSContext())
            context.evaluateScript("""
            var self = this;
            var location = { hostname: '\(host)' };
            var document = { adoptedStyleSheets: [] };
            """)
            context.evaluateScript(script)
            XCTAssertNil(context.exception, host)
            let loaded = context.objectForKeyedSubscript("apiLoaded").toBool()
            let applied = (context.objectForKeyedSubscript("applied").toArray() as? [String]) ?? []
            return (loaded, applied.sorted())
        }
        XCTAssertEqual(try run(on: "a.example").applied, [".one", ".two"])
        // The subdomain's exception takes `.two` away again.
        XCTAssertEqual(try run(on: "www.sub.a.example").applied, [".one"])
        XCTAssertEqual(try run(on: "shop.co.uk").applied, [".three"])
        let elsewhere = try run(on: "other.example")
        XCTAssertFalse(elsewhere.loaded)
        XCTAssertEqual(elsewhere.applied, [])
    }

    @MainActor
    func testAdvancedScriptsFollowAllowlistAndGlobalSwitch() {
        let blocker = AdvancedContentBlocker()
        let controller = WKUserContentController()
        let original = AppSettings.shared.privacy
        defer {
            AppSettings.shared.privacy = original
            blocker.settingsChanged()
        }
        var privacy = original
        privacy.blockAds = true
        privacy.adBlockAllowlist = ["allowed.example"]
        AppSettings.shared.privacy = privacy
        blocker.activate(.init(main: "void 0;", isolated: "void 0;", cosmetic: "void 0;"))
        blocker.attach(controller)
        XCTAssertEqual(controller.userScripts.count, 3)
        blocker.prepare(controller, for: URL(string: "https://sub.allowed.example")!, allowed: ContentBlocker.shared.isAllowed(host: "sub.allowed.example"))
        XCTAssertEqual(controller.userScripts.count, 0)
        blocker.prepare(controller, for: URL(string: "https://outside.example")!, allowed: ContentBlocker.shared.isAllowed(host: "outside.example"))
        XCTAssertEqual(controller.userScripts.count, 3)
        privacy.blockAds = false
        AppSettings.shared.privacy = privacy
        blocker.settingsChanged()
        XCTAssertEqual(controller.userScripts.count, 0)
    }
}

/// `pageCapture.saveAsMHTML`: a Web Archive repacked as MHTML.
final class PageCaptureTests: XCTestCase {
    func testWebArchiveBecomesMHTML() throws {
        let archive: [String: Any] = [
            "WebMainResource": [
                "WebResourceURL": "https://example.com/", "WebResourceMIMEType": "text/html",
                "WebResourceTextEncodingName": "UTF-8", "WebResourceData": Data("<p>hi</p>".utf8),
            ],
            "WebSubresources": [
                ["WebResourceURL": "https://example.com/a.png", "WebResourceMIMEType": "image/png", "WebResourceData": Data([1, 2, 3])],
            ],
            "WebSubframeArchives": [[
                "WebMainResource": [
                    "WebResourceURL": "https://frame.example/", "WebResourceMIMEType": "text/html", "WebResourceData": Data("<b>f</b>".utf8),
                ],
                // Already in the parent: listed once.
                "WebSubresources": [
                    ["WebResourceURL": "https://example.com/a.png", "WebResourceMIMEType": "image/png", "WebResourceData": Data([1, 2, 3])],
                ],
            ]],
        ]
        let mhtml = try XCTUnwrap(ExtensionPageCapture.mhtml(from: archive, title: "Café"))
        XCTAssertTrue(mhtml.hasPrefix("From: <Saved by Tuff>\r\nSnapshot-Content-Location: https://example.com/\r\n"))
        XCTAssertTrue(mhtml.contains("Subject: =?utf-8?B?\(Data("Café".utf8).base64EncodedString())?="))
        XCTAssertTrue(mhtml.contains("Content-Type: text/html; charset=UTF-8\r\nContent-Transfer-Encoding: base64\r\nContent-Location: https://example.com/\r\n\r\n\(Data("<p>hi</p>".utf8).base64EncodedString())"))
        XCTAssertEqual(mhtml.components(separatedBy: "Content-Location: https://example.com/a.png").count, 2)
        XCTAssertTrue(mhtml.contains("Content-Location: https://frame.example/"))
        let boundary = try XCTUnwrap(mhtml.range(of: "boundary=\"").map { mhtml[$0.upperBound...].prefix { $0 != "\"" } })
        XCTAssertEqual(mhtml.components(separatedBy: "--\(boundary)\r\n").count, 4)
        XCTAssertTrue(mhtml.hasSuffix("--\(boundary)--\r\n"))
    }
}

final class CommandShortcutTests: XCTestCase {
    func testFirefoxShortcutsBecomeWebKitKeys() throws {
        typealias Keys = ExtensionCommands.Keys
        XCTAssertEqual(try ExtensionCommands.parse("Ctrl+Shift+U"), Keys(key: "u", modifiers: [.command, .shift]))
        XCTAssertEqual(try ExtensionCommands.parse("MacCtrl+Alt+Comma"), Keys(key: ",", modifiers: [.control, .option]))
        XCTAssertEqual(try ExtensionCommands.parse("Command+Up"), Keys(key: String(Character(UnicodeScalar(NSUpArrowFunctionKey)!)), modifiers: [.command]))
        XCTAssertEqual(try ExtensionCommands.parse("F5"), Keys(key: String(Character(UnicodeScalar(NSF5FunctionKey)!)), modifiers: []))
        XCTAssertEqual(try ExtensionCommands.parse(""), Keys(key: nil, modifiers: []))
        // Shift alone isn't enough, and unknown keys or modifiers are refused.
        XCTAssertThrowsError(try ExtensionCommands.parse("Shift+K"))
        XCTAssertThrowsError(try ExtensionCommands.parse("Ctrl+Escape"))
        XCTAssertThrowsError(try ExtensionCommands.parse("Hyper+K"))
    }
}

final class DebuggerKeyTests: XCTestCase {
    /// CDP key events name keys as the DOM does; AppKit wants Mac key codes and characters.
    func testDOMKeysBecomeAppKitKeys() {
        XCTAssertEqual(CDPKeys.code(forKey: "a"), "KeyA")
        XCTAssertEqual(CDPKeys.code(forKey: "7"), "Digit7")
        XCTAssertEqual(CDPKeys.code(forKey: "?"), "Slash")
        XCTAssertEqual(CDPKeys.code(forKey: "Enter"), "Enter")
        XCTAssertEqual(CDPKeys.macKeyCodes["KeyA"], 0x00)
        XCTAssertEqual(CDPKeys.macKeyCodes["Enter"], 0x24)
        XCTAssertEqual(CDPKeys.macKeyCodes["ArrowLeft"], 0x7B)
        XCTAssertEqual(CDPKeys.characters(forKey: "Enter"), "\r")
        XCTAssertEqual(CDPKeys.characters(forKey: "Backspace"), "\u{7F}")
        XCTAssertEqual(CDPKeys.characters(forKey: "ArrowUp"), String(Character(UnicodeScalar(NSUpArrowFunctionKey)!)))
        XCTAssertEqual(CDPKeys.characters(forKey: "x"), "x")
        // CDP's bits: Alt 1, Ctrl 2, Meta 4, Shift 8.
        XCTAssertEqual(CDPKeys.modifierFlags(4 | 8), [.command, .shift])
        XCTAssertEqual(CDPKeys.modifierFlags(1 | 2), [.option, .control])
    }
}

final class DebuggerBackgroundTabTests: XCTestCase {
    @MainActor
    private func loadHTML(_ html: String, in tab: Tab) async {
        let loaded = expectation(description: "tab loaded")
        let waiter = PageWaiter(loaded)
        let webView = tab.wake()
        let previousDelegate = webView.navigationDelegate
        webView.navigationDelegate = waiter
        webView.loadHTMLString(html, baseURL: URL(string: "https://example.test/"))
        await fulfillment(of: [loaded], timeout: 5)
        webView.navigationDelegate = previousDelegate
    }

    @MainActor
    private func cdp(_ method: String, _ params: [String: Any] = [:], tabID: Int, extID: String = "bg-test") async throws -> Any? {
        try await withCheckedThrowingContinuation { continuation in
            do {
                try ExtensionDebugger.shared.sendCommandForTesting(
                    tabID: tabID, extensionID: extID, method: method, params: params,
                    finish: { continuation.resume(returning: $0) },
                    fail: { continuation.resume(throwing: $0) }
                )
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }

    @MainActor
    private func eval(_ expression: String, tabID: Int, extID: String = "bg-test") async throws -> Any? {
        let response = try await cdp("Runtime.evaluate", ["expression": expression], tabID: tabID, extID: extID) as? [String: Any]
        return (response?["result"] as? [String: Any])?["value"]
    }

    @MainActor
    func testBackgroundTabTrustedInputFocusEmulationScreenshotsAndTeardown() async throws {
        let browser = BrowserState.makeIncognito()
        let viewport = NSSize(width: 820, height: 610)
        let mainWindow = NSWindow(
            contentRect: NSRect(origin: NSPoint(x: 120, y: 120), size: viewport),
            styleMask: [.titled, .closable], backing: .buffered, defer: false
        )
        mainWindow.isReleasedWhenClosed = false
        let stack = WebStackView(frame: NSRect(origin: .zero, size: viewport))
        mainWindow.contentView?.addSubview(stack)
        browser.window = mainWindow
        mainWindow.orderFront(nil)

        let tabA = browser.newTab(url: nil, select: true)
        let tabB = browser.newTab(url: nil, select: false)
        let tabID = 4242
        let extID = "bg-test-\(UUID().uuidString)"
        defer {
            try? ExtensionDebugger.shared.detachForTesting(tabID: tabID, extensionID: extID)
            tabA.tearDown()
            tabB.tearDown()
            mainWindow.orderOut(nil)
            mainWindow.close()
        }

        let htmlA = """
        <!doctype html><html><body style="margin:0;height:2000px;background:#fff">
        <button id="btn" style="position:fixed;left:20px;top:20px;width:120px;height:40px;border:0;background:#0f0">Go</button>
        <input id="inp" style="position:fixed;left:20px;top:80px;width:220px;height:30px">
        <canvas id="cv" width="100" height="100" style="position:fixed;left:20px;top:130px;background:#00ff00"></canvas>
        <div id="scroller" style="position:fixed;left:260px;top:130px;width:200px;height:150px;overflow:auto">
          <div style="height:1000px">Scrollable</div>
        </div>
        <div id="drop" style="position:fixed;left:260px;top:20px;width:160px;height:80px;background:#eee">Drop</div>
        <script>
        window.log = [];
        window.raf = 0;
        function tick() { window.raf++; requestAnimationFrame(tick); }
        requestAnimationFrame(tick);
        const btn = document.getElementById('btn');
        btn.addEventListener('mousemove', e => window.log.push('move:' + e.isTrusted + ':' + Math.round(e.clientX) + ',' + Math.round(e.clientY)));
        btn.addEventListener('click', e => {
          window.log.push('click:' + e.isTrusted + ':' + Math.round(e.clientX) + ',' + Math.round(e.clientY));
          const ctx = document.getElementById('cv').getContext('2d');
          ctx.fillStyle = '#ff0000';
          ctx.fillRect(0, 0, 100, 100);
        });
        const inp = document.getElementById('inp');
        inp.addEventListener('keydown', e => window.log.push('kd:' + e.isTrusted + ':' + e.key));
        inp.addEventListener('keyup', e => window.log.push('ku:' + e.isTrusted + ':' + e.key));
        inp.addEventListener('input', e => window.log.push('in:' + e.isTrusted + ':' + inp.value));
        document.getElementById('scroller').addEventListener('wheel', e => {
          window.log.push('wheel:' + e.isTrusted + ':' + Math.round(e.clientX) + ',' + Math.round(e.clientY));
        });
        const drop = document.getElementById('drop');
        drop.addEventListener('dragover', e => { e.preventDefault(); window.log.push('dragover:' + e.isTrusted); });
        drop.addEventListener('drop', e => { e.preventDefault(); window.log.push('drop:' + e.isTrusted + ':' + e.dataTransfer.getData('text/plain')); });
        </script>
        </body></html>
        """
        await loadHTML(htmlA, in: tabA)
        await loadHTML("<!doctype html><html><body><input id='b'></body></html>", in: tabB)
        let webA = try XCTUnwrap(tabA.webView)
        let webB = try XCTUnwrap(tabB.webView)

        // Show Tab A on screen first, attach debugger, enable focus emulation.
        stack.show(webA, animated: false)
        mainWindow.makeFirstResponder(webA)
        try ExtensionDebugger.shared.attachForTesting(tab: tabA, tabID: tabID, extensionID: extID)
        _ = try await cdp("Emulation.setFocusEmulationEnabled", ["enabled": true], tabID: tabID, extID: extID)
        XCTAssertTrue(tabA.isBusy)

        // Switch user to Tab B in the same window.
        browser.select(tabB)
        stack.show(webB, animated: false)
        mainWindow.makeFirstResponder(webB)

        // Tab A moved seamlessly to its off-screen backing window; Tab B stays active in mainWindow.
        XCTAssertTrue(browser.selectedTab === tabB)
        XCTAssertTrue(webB.window === mainWindow)
        XCTAssertTrue(mainWindow.firstResponder === webB)
        XCTAssertTrue(webA.window is DebuggerBackingWindow)
        XCTAssertEqual(ExtensionDebugger.shared.backingWindowCount, 1)

        // Focus emulation keeps background Tab A visible, focused, sized to viewport, and ticking rAF.
        let rafBefore = (try await eval("window.raf", tabID: tabID, extID: extID) as? NSNumber)?.intValue ?? 0
        try await Task.sleep(nanoseconds: 120_000_000)
        let rawState = try await eval("[document.visibilityState, document.hasFocus(), innerWidth, innerHeight, window.raf]", tabID: tabID, extID: extID)
        let state = try XCTUnwrap(rawState as? [Any])
        XCTAssertEqual(state[0] as? String, "visible")
        XCTAssertEqual((state[1] as? NSNumber)?.boolValue, true)
        XCTAssertEqual((state[2] as? NSNumber)?.intValue, Int(viewport.width))
        XCTAssertEqual((state[3] as? NSNumber)?.intValue, Int(viewport.height))
        XCTAssertGreaterThan((state[4] as? NSNumber)?.intValue ?? 0, rafBefore)

        // Trusted mouseMoved + mousePressed + mouseReleased on button (CSS 60, 40).
        _ = try await cdp("Input.dispatchMouseEvent", ["type": "mouseMoved", "x": 60, "y": 40], tabID: tabID, extID: extID)
        _ = try await cdp("Input.dispatchMouseEvent", ["type": "mousePressed", "x": 60, "y": 40, "button": "left", "clickCount": 1], tabID: tabID, extID: extID)
        _ = try await cdp("Input.dispatchMouseEvent", ["type": "mouseReleased", "x": 60, "y": 40, "button": "left", "clickCount": 1], tabID: tabID, extID: extID)

        // Trusted mouseWheel inside #scroller (CSS 320, 180).
        _ = try await cdp("Input.dispatchMouseEvent", ["type": "mouseWheel", "x": 320, "y": 180, "deltaX": 0, "deltaY": 90], tabID: tabID, extID: extID)

        // Click #inp (CSS 80, 95), type 'a' via dispatchKeyEvent, then insertText 'bc', then ⌘A selectAll + replace.
        _ = try await cdp("Input.dispatchMouseEvent", ["type": "mousePressed", "x": 80, "y": 95, "button": "left", "clickCount": 1], tabID: tabID, extID: extID)
        _ = try await cdp("Input.dispatchMouseEvent", ["type": "mouseReleased", "x": 80, "y": 95, "button": "left", "clickCount": 1], tabID: tabID, extID: extID)
        _ = try await cdp("Input.dispatchKeyEvent", ["type": "keyDown", "key": "a", "text": "a"], tabID: tabID, extID: extID)
        _ = try await cdp("Input.dispatchKeyEvent", ["type": "keyUp", "key": "a"], tabID: tabID, extID: extID)
        _ = try await cdp("Input.insertText", ["text": "bc"], tabID: tabID, extID: extID)
        let typedValue = try await eval("document.getElementById('inp').value", tabID: tabID, extID: extID) as? String
        XCTAssertEqual(typedValue, "abc")
        _ = try await cdp("Input.dispatchKeyEvent", ["type": "rawKeyDown", "key": "a", "code": "KeyA", "modifiers": 4, "commands": ["selectAll"]], tabID: tabID, extID: extID)
        _ = try await cdp("Input.dispatchKeyEvent", ["type": "keyUp", "key": "a", "code": "KeyA", "modifiers": 4], tabID: tabID, extID: extID)
        _ = try await cdp("Input.insertText", ["text": "done"], tabID: tabID, extID: extID)
        let replacedValue = try await eval("document.getElementById('inp').value", tabID: tabID, extID: extID) as? String
        XCTAssertEqual(replacedValue, "done")

        // `rawKeyDown` is the key alone; what it types comes in a `char`, once.
        // The keys sent, how long each took and what the page made of it, for when one goes missing (macOS versions differ).
        var keys: [String] = []
        func press(_ params: [String: Any]) async throws {
            let start = Date()
            _ = try await cdp("Input.dispatchKeyEvent", params, tabID: tabID, extID: extID)
            let took = Int(Date().timeIntervalSince(start) * 1000)
            let seen = try await eval("[window.log.length, window.log.at(-1), document.hasFocus(), document.activeElement.id].join()", tabID: tabID, extID: extID) as? String ?? ""
            keys.append("\(params["type"] ?? "") \(params["key"] ?? params["text"] ?? "") \(params["modifiers"] ?? 0): \(took) ms, \(seen)")
        }
        for modifiers in [0, 1, 8] {
            try await press(["type": "rawKeyDown", "key": "x", "code": "KeyX", "modifiers": modifiers])
            try await press(["type": "keyUp", "key": "x", "code": "KeyX", "modifiers": modifiers])
        }
        let untouched = try await eval("document.getElementById('inp').value", tabID: tabID, extID: extID) as? String
        XCTAssertEqual(untouched, "done")
        try await press(["type": "rawKeyDown", "key": "x", "code": "KeyX"])
        try await press(["type": "char", "text": "x"])
        try await press(["type": "keyUp", "key": "x", "code": "KeyX"])
        try await press(["type": "rawKeyDown", "key": "Backspace", "code": "Backspace"])
        try await press(["type": "keyUp", "key": "Backspace", "code": "Backspace"])
        try await press(["type": "keyDown", "key": "y", "text": "y"])
        try await press(["type": "keyUp", "key": "y"])
        let rawTyped = try await eval("[document.getElementById('inp').value, window.log.filter(e => e === 'kd:true:x').length]", tabID: tabID, extID: extID) as? [Any]
        XCTAssertEqual(rawTyped?[0] as? String, "doney", keys.joined(separator: "\n"))
        XCTAssertEqual((rawTyped?[1] as? NSNumber)?.intValue, 4)
        try await press(["type": "rawKeyDown", "key": "Backspace", "code": "Backspace"])
        try await press(["type": "keyUp", "key": "Backspace", "code": "Backspace"])
        // Enter acts once, whether or not its `char` is sent too.
        _ = try await eval("(() => { const f = document.createElement('form'); window.sent = 0; f.onsubmit = e => { e.preventDefault(); window.sent++; }; const i = document.createElement('input'); f.append(i); document.body.append(f); i.focus(); })()", tabID: tabID, extID: extID)
        try await press(["type": "rawKeyDown", "key": "Enter", "code": "Enter"])
        try await press(["type": "char", "text": "\r"])
        try await press(["type": "keyUp", "key": "Enter", "code": "Enter"])
        let submits = try await eval("window.sent", tabID: tabID, extID: extID) as? NSNumber
        XCTAssertEqual(submits?.intValue, 1, keys.joined(separator: "\n"))

        // Trusted drag & drop onto #drop (CSS 320, 50).
        let dragData: [String: Any] = ["items": [["mimeType": "text/plain", "data": "payload"]], "dragOperationsMask": 1]
        _ = try await cdp("Input.dispatchDragEvent", ["type": "dragEnter", "x": 320, "y": 50, "data": dragData], tabID: tabID, extID: extID)
        _ = try await cdp("Input.dispatchDragEvent", ["type": "dragOver", "x": 320, "y": 50, "data": dragData], tabID: tabID, extID: extID)
        _ = try await cdp("Input.dispatchDragEvent", ["type": "drop", "x": 320, "y": 50, "data": dragData], tabID: tabID, extID: extID)

        // Verify all events were trusted and hit the exact coordinates, and Tab B never lost focus.
        let rawEvents = try await eval("window.log", tabID: tabID, extID: extID)
        let events = try XCTUnwrap(rawEvents as? [String])
        XCTAssertTrue(events.contains("move:true:60,40"), "Expected trusted mousemove, got \(events)")
        XCTAssertTrue(events.contains("click:true:60,40"), "Expected trusted click, got \(events)")
        XCTAssertTrue(events.contains("wheel:true:320,180"), "Expected trusted wheel, got \(events)")
        XCTAssertTrue(events.contains("kd:true:a"), "Expected trusted keydown, got \(events)")
        XCTAssertTrue(events.contains("ku:true:a"), "Expected trusted keyup, got \(events)")
        XCTAssertTrue(events.contains("in:true:abc"), "Expected trusted input, got \(events)")
        XCTAssertTrue(events.contains("dragover:true"), "Expected trusted dragover, got \(events)")
        XCTAssertTrue(events.contains("drop:true:payload"), "Expected trusted drop, got \(events)")
        let scrollTop = (try await eval("document.getElementById('scroller').scrollTop", tabID: tabID, extID: extID) as? NSNumber)?.doubleValue ?? 0
        XCTAssertGreaterThan(scrollTop, 0)
        XCTAssertTrue(browser.selectedTab === tabB)
        XCTAssertTrue(mainWindow.firstResponder === webB)

        // Screenshot captures the live red canvas updated by the background click without switching tabs.
        let rawShot = try await cdp("Page.captureScreenshot", ["format": "png"], tabID: tabID, extID: extID)
        let shot = try XCTUnwrap(rawShot as? [String: Any])
        let pngData = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(shot["data"] as? String)))
        let rep = try XCTUnwrap(NSBitmapImageRep(data: pngData))
        let scale = Double(rep.pixelsWide) / Double(viewport.width)
        let pixel = try XCTUnwrap(rep.colorAt(x: Int(60 * scale), y: Int(170 * scale)))
        XCTAssertGreaterThan(pixel.redComponent, 0.9)
        XCTAssertLessThan(pixel.greenComponent, 0.1)
        XCTAssertTrue(browser.selectedTab === tabB)

        // Disabling focus emulation sets document.hasFocus() back to false in background.
        _ = try await cdp("Emulation.setFocusEmulationEnabled", ["enabled": false], tabID: tabID, extID: extID)
        let focusedAfterDisable = (try await eval("document.hasFocus()", tabID: tabID, extID: extID) as? NSNumber)?.boolValue
        XCTAssertEqual(focusedAfterDisable, false)

        // Switching back to Tab A seamlessly reparents it into mainWindow and closes the backing window.
        browser.select(tabA)
        stack.show(webA, animated: false)
        mainWindow.makeFirstResponder(webA)
        XCTAssertTrue(webA.window === mainWindow)
        XCTAssertEqual(ExtensionDebugger.shared.backingWindowCount, 0)
        let preservedValue = try await eval("document.getElementById('inp').value", tabID: tabID, extID: extID) as? String
        XCTAssertEqual(preservedValue, "done")

        // Switch away again, then detach: backing window is cleaned up and normal hidden state returns.
        browser.select(tabB)
        stack.show(webB, animated: false)
        XCTAssertEqual(ExtensionDebugger.shared.backingWindowCount, 1)
        try ExtensionDebugger.shared.detachForTesting(tabID: tabID, extensionID: extID)
        XCTAssertEqual(ExtensionDebugger.shared.backingWindowCount, 0)
        XCTAssertNil(webA.window)
        XCTAssertFalse(tabA.isBusy)

        // Wait for WebKit to flush its post-detach activity-state update to the web process.
        try await Task.sleep(nanoseconds: 150_000_000)
        let hiddenState: [Any] = await withCheckedContinuation { continuation in
            webA.evaluateJavaScript("[document.visibilityState, document.hasFocus()]") { result, _ in
                continuation.resume(returning: (result as? [Any]) ?? [])
            }
        }
        XCTAssertEqual(hiddenState.first as? String, "hidden")
        XCTAssertEqual((hiddenState.last as? NSNumber)?.boolValue, false)
    }

    @MainActor
    func testTabCloseCleansUpBackgroundDebuggerBackingWindow() async throws {
        let browser = BrowserState.makeIncognito()
        let tabA = browser.newTab(url: nil, select: true)
        let tabB = browser.newTab(url: nil, select: false)
        let tabID = 4243
        let extID = "bg-close-\(UUID().uuidString)"
        defer {
            tabA.tearDown()
            tabB.tearDown()
        }

        await loadHTML("<!doctype html><html><body>hi</body></html>", in: tabA)
        browser.select(tabB)
        try ExtensionDebugger.shared.attachForTesting(tab: tabA, tabID: tabID, extensionID: extID)
        XCTAssertEqual(ExtensionDebugger.shared.backingWindowCount, 1)

        ExtensionDebugger.shared.tabClosed(tabA)
        XCTAssertEqual(ExtensionDebugger.shared.backingWindowCount, 0)
        XCTAssertNil(tabA.webView?.window)
    }
}

final class SidePanelDownloadTests: XCTestCase {
    @MainActor
    func testBlobAnchorDownloadSavesFileInsteadOfNavigatingPanel() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("tuff-sidepanel-dl-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let savedDownloads = AppSettings.shared.downloads
        AppSettings.shared.downloads.folderPath = tempDir.path
        AppSettings.shared.downloads.askWhereToSave = false
        AppSettings.shared.downloads.openSafeFiles = false
        AppSettings.shared.downloads.showPanelOnStart = false

        let manager = DownloadManager.shared
        let existingIDs = Set(manager.items.map(\.id))
        let host = SidePanelHost(extensionID: "test-panel", configuration: WKWebViewConfiguration(), url: URL(string: "about:blank")!)

        defer {
            host.tearDown()
            for item in manager.items where !existingIDs.contains(item.id) {
                manager.remove(item, deleteFile: true)
            }
            AppSettings.shared.downloads = savedDownloads
            try? FileManager.default.removeItem(at: tempDir)
        }

        host.webView.loadHTMLString("<!doctype html><html><body><div id='panel'>sidebar</div></body></html>", baseURL: nil)
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            let text = try? await host.webView.evaluateJavaScript("document.getElementById('panel')?.textContent") as? String
            if text == "sidebar" { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }

        _ = try await host.webView.evaluateJavaScript("""
            (() => {
              const blob = new Blob([JSON.stringify({ app: 'TuffAgent', ok: true })], { type: 'application/json' });
              const url = URL.createObjectURL(blob);
              const a = document.createElement('a');
              a.href = url;
              a.download = 'tuffagent-log.json';
              document.body.appendChild(a);
              a.click();
              a.remove();
              return true;
            })()
        """)

        var downloaded: DownloadItem?
        let dlDeadline = Date().addingTimeInterval(5)
        while Date() < dlDeadline {
            if let item = manager.items.first(where: { !existingIDs.contains($0.id) && $0.state == .finished }) {
                downloaded = item
                break
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }

        let item = try XCTUnwrap(downloaded, "Expected side panel blob anchor to complete a download")
        XCTAssertEqual(item.filename, "tuffagent-log.json")
        let destination = try XCTUnwrap(item.destination)
        XCTAssertEqual(destination.deletingLastPathComponent().standardizedFileURL, tempDir.standardizedFileURL)
        let contents = try String(contentsOf: destination, encoding: .utf8)
        XCTAssertEqual(contents, #"{"app":"TuffAgent","ok":true}"#)

        // The side panel must stay on its own page rather than replacing itself with the JSON text.
        let panelText = try await host.webView.evaluateJavaScript("document.getElementById('panel')?.textContent") as? String
        XCTAssertEqual(panelText, "sidebar")
    }

    @MainActor
    func testFileInputInSidePanelRunsOpenPanel() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("tuff-sidepanel-upload-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let sample = tempDir.appendingPathComponent("wallpaper.png")
        try Data("png-bytes".utf8).write(to: sample)

        let host = SidePanelHost(extensionID: "test-panel", configuration: WKWebViewConfiguration(), url: URL(string: "about:blank")!)
        defer {
            host.webView.filesToPick = nil
            host.tearDown()
            try? FileManager.default.removeItem(at: tempDir)
        }

        host.webView.loadHTMLString("""
            <!doctype html><html><body>
              <button id='pick' type='button'>Upload</button>
              <input id='file' type='file' accept='image/*' hidden>
              <script>
                window.picked = '';
                document.getElementById('pick').onclick = () => document.getElementById('file').click();
                document.getElementById('file').onchange = (e) => {
                  window.picked = Array.from(e.target.files).map((f) => f.name).join(',');
                };
              </script>
            </body></html>
        """, baseURL: nil)
        let loadDeadline = Date().addingTimeInterval(5)
        while Date() < loadDeadline {
            let ready = try? await host.webView.evaluateJavaScript("Boolean(document.getElementById('pick'))") as? Bool
            if ready == true { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }

        let picked = TuffWebView.FilesToPick(files: [sample], frame: nil)
        host.webView.filesToPick = picked
        _ = try await host.webView.evaluateJavaScript("document.getElementById('pick').click(); true")

        let pickDeadline = Date().addingTimeInterval(5)
        var result = ""
        while Date() < pickDeadline {
            result = (try? await host.webView.evaluateJavaScript("window.picked") as? String) ?? ""
            if !result.isEmpty { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }

        XCTAssertTrue(picked.taken, "Expected SidePanelHost to handle runOpenPanelWith for <input type=\"file\">")
        XCTAssertEqual(result, "wallpaper.png")
    }
}

final class ExtensionStartupShimTests: XCTestCase {
    private func makeDirectory(_ files: [String: String]) throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("compat-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (name, text) in files {
            let fileURL = directory.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: fileURL, atomically: true, encoding: .utf8)
        }
        return directory
    }

    private func worker(_ source: String) throws -> (directory: URL, workerURL: URL) {
        let directory = try makeDirectory([
            "manifest.json": #"{"manifest_version": 3, "background": {"service_worker": "loader.js", "type": "module"}}"#,
            "loader.js": source,
        ])
        return (directory, directory.appendingPathComponent("loader.js"))
    }

    func testStaticImportDetection() {
        func has(_ source: String) -> Bool { ExtensionCompat.hasStaticImports(Data(source.utf8)) }
        XCTAssertTrue(has("import './assets/service-worker.ts-D0eACUao.js';\n"))
        XCTAssertTrue(has("import{a as b}from\"./x.js\";console.log(b)"))
        XCTAssertTrue(has("var x=1;import y from './y.js';"))
        XCTAssertTrue(has("export * from './z.js';"))
        XCTAssertFalse(has("chrome.runtime.onInstalled.addListener(() => import('./lazy.js'));"))
        XCTAssertFalse(has("console.log(import.meta.url);"))
        XCTAssertFalse(has("const important = 1;"))
    }

    func testContentScriptsUseSmallShimAndMainWorldStaysUntouched() throws {
        let directory = try makeDirectory([
            "manifest.json": #"""
            {
              "manifest_version": 3,
              "background": { "scripts": ["background.js"] },
              "content_scripts": [
                { "js": ["content.js"] },
                { "world": "MAIN", "js": ["main.js"] },
                { "world": "ISOLATED", "js": ["isolated.js"] },
                { "js": [] }
              ]
            }
            """#,
            "background.js": "",
            "content.js": "",
            "main.js": "",
            "isolated.js": "",
            "popup.html": "<html><head><script src=\"popup.js\"></script></head></html>",
        ])
        defer { try? FileManager.default.removeItem(at: directory) }

        ExtensionCompat.patch(extensionAt: directory)
        let manifestData = try Data(contentsOf: directory.appendingPathComponent("manifest.json"))
        let manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: manifestData) as? [String: Any])
        let entries = try XCTUnwrap(manifest["content_scripts"] as? [[String: Any]])
        XCTAssertEqual(entries[0]["js"] as? [String], [ExtensionCompat.contentScriptShimName, "content.js"])
        XCTAssertEqual(entries[1]["js"] as? [String], ["main.js"])
        XCTAssertEqual(entries[2]["js"] as? [String], [ExtensionCompat.contentScriptShimName, "isolated.js"])
        XCTAssertEqual(entries[3]["js"] as? [String], [])
        let background = try XCTUnwrap(manifest["background"] as? [String: Any])
        XCTAssertEqual(background["scripts"] as? [String], [ExtensionCompat.shimName, "background.js"])

        let full = try String(contentsOf: directory.appendingPathComponent(ExtensionCompat.shimName), encoding: .utf8)
        let small = try String(contentsOf: directory.appendingPathComponent(ExtensionCompat.contentScriptShimName), encoding: .utf8)
        XCTAssertEqual(full, ExtensionCompat.shim)
        XCTAssertEqual(small, ExtensionCompat.contentScriptShim)
        XCTAssertLessThan(small.utf8.count, full.utf8.count / 4)
        XCTAssertFalse(small.contains("tuff-api://"))
        let html = try String(contentsOf: directory.appendingPathComponent("popup.html"), encoding: .utf8)
        XCTAssertTrue(html.contains(#"<script src="/__tuff_compat.js"></script>"#))
        XCTAssertFalse(html.contains(ExtensionCompat.contentScriptShimName))

        ExtensionCompat.patch(extensionAt: directory)
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("manifest.json")), manifestData)
        XCTAssertEqual(try String(contentsOf: directory.appendingPathComponent("popup.html"), encoding: .utf8), html)
    }

    func testRefreshReplacesOldFullContentScriptShim() throws {
        let directory = try makeDirectory([
            "manifest.json": #"""
            {
              "manifest_version": 3,
              "content_scripts": [
                { "js": ["__tuff_compat.js", "content.js", "__tuff_compat_cs.js"] },
                { "js": ["already.js", "__tuff_compat_cs.js"] },
                { "world": "MAIN", "js": ["main.js"] }
              ]
            }
            """#,
            "content.js": "",
            "already.js": "",
            "main.js": "",
            "__tuff_compat.level": "4",
        ])
        defer { try? FileManager.default.removeItem(at: directory) }

        ExtensionCompat.refresh(extensionAt: directory)
        let manifestURL = directory.appendingPathComponent("manifest.json")
        let manifestData = try Data(contentsOf: manifestURL)
        let manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: manifestData) as? [String: Any])
        let entries = try XCTUnwrap(manifest["content_scripts"] as? [[String: Any]])
        XCTAssertEqual(entries[0]["js"] as? [String], [ExtensionCompat.contentScriptShimName, "content.js"])
        XCTAssertEqual(entries[1]["js"] as? [String], [ExtensionCompat.contentScriptShimName, "already.js"])
        XCTAssertEqual(entries[2]["js"] as? [String], ["main.js"])
        XCTAssertNotEqual(try String(contentsOf: directory.appendingPathComponent("__tuff_compat.level"), encoding: .utf8), "4")
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent(ExtensionCompat.contentScriptShimName).path))

        ExtensionCompat.patch(extensionAt: directory)
        XCTAssertEqual(try Data(contentsOf: manifestURL), manifestData)
    }

    func testPatchReplacesLargeIsolatedContentScriptsWithLazyLoader() throws {
        let largeJS = String(repeating: "var x = 1;\n", count: 4000)
        let largeCSS = String(repeating: "body { color: red; }\n", count: 2000)
        let directory = try makeDirectory([
            "manifest.json": #"""
            {
              "manifest_version": 3,
              "content_scripts": [
                {
                  "matches": ["https://*.example.com/*"],
                  "js": ["__tuff_compat.js", "lib.js", "content.js"],
                  "css": ["styles/app.css"]
                },
                {
                  "matches": ["https://*.example.com/*"],
                  "js": ["small.js"]
                },
                {
                  "matches": ["https://*.example.com/*"],
                  "world": "MAIN",
                  "js": ["main-large.js"]
                }
              ]
            }
            """#,
            "lib.js": "window.libLoaded = true;\n",
            "content.js": largeJS,
            "styles/app.css": largeCSS,
            "small.js": "console.log('small');\n",
            "main-large.js": largeJS,
        ])
        defer { try? FileManager.default.removeItem(at: directory) }

        ExtensionCompat.patch(extensionAt: directory)
        let manifestURL = directory.appendingPathComponent("manifest.json")
        let manifestData = try Data(contentsOf: manifestURL)
        let manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: manifestData) as? [String: Any])
        let entries = try XCTUnwrap(manifest["content_scripts"] as? [[String: Any]])

        // Large isolated entry becomes a tiny loader and drops inline CSS.
        XCTAssertEqual(entries[0]["js"] as? [String], ["__tuff_cs_loader_0.js"])
        XCTAssertNil(entries[0]["css"])
        let loader = try String(contentsOf: directory.appendingPathComponent("__tuff_cs_loader_0.js"), encoding: .utf8)
        XCTAssertLessThan(loader.utf8.count, 2048)
        XCTAssertTrue(loader.contains(ExtensionCompat.contentScriptShimName))
        XCTAssertTrue(loader.contains("lib.js"))
        XCTAssertTrue(loader.contains("content.js"))
        XCTAssertTrue(loader.contains("styles/app.css"))

        // Small isolated entry and MAIN-world entry stay inline.
        XCTAssertEqual(entries[1]["js"] as? [String], [ExtensionCompat.contentScriptShimName, "small.js"])
        XCTAssertEqual(entries[2]["js"] as? [String], ["main-large.js"])

        // MV3 web_accessible_resources gets scoped to the entry's matches.
        let war = try XCTUnwrap(manifest["web_accessible_resources"] as? [[String: Any]])
        XCTAssertEqual(war.count, 1)
        XCTAssertEqual(
            war[0]["resources"] as? [String],
            [ExtensionCompat.contentScriptShimName, "lib.js", "content.js", "styles/app.css"]
        )
        XCTAssertEqual(war[0]["matches"] as? [String], ["https://*.example.com/*"])

        // Repeated patch / refresh is idempotent.
        ExtensionCompat.patch(extensionAt: directory)
        ExtensionCompat.refresh(extensionAt: directory)
        XCTAssertEqual(try Data(contentsOf: manifestURL), manifestData)
    }

    func testPatchLazyLoaderSupportsMV2WebAccessibleResources() throws {
        let largeJS = String(repeating: "var y = 2;\n", count: 4000)
        let directory = try makeDirectory([
            "manifest.json": #"""
            {
              "manifest_version": 2,
              "content_scripts": [
                {
                  "matches": ["<all_urls>"],
                  "js": ["/js/big.js"]
                }
              ],
              "web_accessible_resources": ["existing.png"]
            }
            """#,
            "js/big.js": largeJS,
        ])
        defer { try? FileManager.default.removeItem(at: directory) }

        ExtensionCompat.patch(extensionAt: directory)
        let manifestData = try Data(contentsOf: directory.appendingPathComponent("manifest.json"))
        let manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: manifestData) as? [String: Any])
        let entries = try XCTUnwrap(manifest["content_scripts"] as? [[String: Any]])
        XCTAssertEqual(entries[0]["js"] as? [String], ["__tuff_cs_loader_0.js"])
        let war = try XCTUnwrap(manifest["web_accessible_resources"] as? [String])
        XCTAssertEqual(war, ["existing.png", ExtensionCompat.contentScriptShimName, "js/big.js"])
    }

    /// Material Icons for GitHub lists `./main.js`: WebKit never matched that against `main.js`,
    /// so the lazy loader's request for it failed and the extension did nothing.
    func testPatchLazyLoaderDropsDotSegmentsFromWebAccessiblePaths() throws {
        let largeJS = String(repeating: "var z = 3;\n", count: 4000)
        let directory = try makeDirectory([
            "manifest.json": #"""
            {
              "manifest_version": 3,
              "content_scripts": [
                { "matches": ["*://github.com/*"], "js": ["./main.js"], "css": ["./styles.css"] }
              ],
              "web_accessible_resources": [
                { "resources": ["./icons/*.svg"], "matches": ["*://github.com/*"] }
              ]
            }
            """#,
            "main.js": largeJS,
            "styles.css": "a {}\n",
        ])
        defer { try? FileManager.default.removeItem(at: directory) }

        ExtensionCompat.patch(extensionAt: directory)
        let manifestURL = directory.appendingPathComponent("manifest.json")
        func resources() throws -> [[String]] {
            let manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any])
            let war = try XCTUnwrap(manifest["web_accessible_resources"] as? [[String: Any]])
            return war.map { $0["resources"] as? [String] ?? [] }
        }
        XCTAssertEqual(try resources(), [["icons/*.svg"], [ExtensionCompat.contentScriptShimName, "main.js", "styles.css"]])

        // An install patched by an older build (loader in place, `./` paths left in) is repaired.
        var manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any])
        manifest["web_accessible_resources"] = [
            ["resources": [ExtensionCompat.contentScriptShimName, "./main.js", "./styles.css"], "matches": ["*://github.com/*"]],
        ]
        try JSONSerialization.data(withJSONObject: manifest).write(to: manifestURL)
        try "6".write(to: directory.appendingPathComponent("__tuff_compat.level"), atomically: true, encoding: .utf8)
        ExtensionCompat.refresh(extensionAt: directory)
        XCTAssertEqual(try resources(), [[ExtensionCompat.contentScriptShimName, "main.js", "styles.css"]])
    }

    func testContentScriptShimMatchesFullShimsNonPrivilegedFixes() throws {
        func observed(_ shim: String) throws -> [String: Any] {
            let context = try XCTUnwrap(JSContext())
            var exception: String?
            context.exceptionHandler = { _, value in exception = value?.toString() }
            context.evaluateScript("""
            var self = this;
            var location = { protocol: 'https:' };
            var idleCallbacks = [];
            var setTimeout = (fn) => { idleCallbacks.push(fn); return idleCallbacks.length; };
            var clearTimeout = (id) => { idleCallbacks[id - 1] = null; };
            var sent = [];
            function makeEvent() {
              return {
                listeners: [],
                addListener(fn) { this.listeners.push(fn); },
                removeListener(fn) { this.listeners = this.listeners.filter((f) => f !== fn); },
                hasListener(fn) { return this.listeners.includes(fn); },
              };
            }
            var chrome = {
              runtime: {
                getURL(path) { return this === chrome.runtime ? 'extension://' + path : 'wrong'; },
                sendMessage(message) { return Promise.resolve(message); },
                onMessage: makeEvent(),
              },
              i18n: {
                getMessage(name) {
                  if (!name || name === 'missing') throw new Error('Unknown message');
                  return 'message:' + name;
                },
              },
              tabs: {
                sendMessage(...args) { sent.push(args); return Promise.resolve(); },
                query() { return Promise.resolve([]); },
              },
              storage: {},
              permissions: {
                contains(details) {
                  if (details.permissions.includes('clipboardRead')) throw new Error("'clipboardRead' is not a valid permission");
                  return Promise.resolve(true);
                },
              },
              contextMenus: {
                create(properties) {
                  if (properties.targetUrlPatterns.some((p) => p.startsWith('abp:'))) throw new Error('Unknown scheme');
                  return properties.id;
                },
              },
            };
            var browser = chrome;
            """)
            XCTAssertNil(exception, "Setup failed: \(exception ?? "")")
            context.evaluateScript(shim)
            XCTAssertNil(exception, "Shim failed: \(exception ?? "")")
            context.evaluateScript("""
            var detachedGetURL = chrome.runtime.getURL;
            chrome.tabs.sendMessage(1, { value: 1 }, { frameId: 3, documentId: 'document-1' });
            var permissionResult = chrome.permissions.contains({ permissions: ['clipboardRead'] });
            var menuID = chrome.contextMenus.create({ id: 'menu-1', targetUrlPatterns: ['abp:*'] });
            var idleID = requestIdleCallback(() => {});
            self.observed = JSON.stringify({
              bound: detachedGetURL('a.js'),
              emptyMessage: chrome.i18n.getMessage(''),
              unknownMessage: chrome.i18n.getMessage('missing'),
              knownMessage: chrome.i18n.getMessage('known'),
              frameOptions: sent[0][2],
              legacyRequests: typeof chrome.extension.sendRequest === 'function'
                && typeof chrome.extension.onRequest.addListener === 'function'
                && typeof chrome.tabs.sendRequest === 'function'
                && typeof chrome.tabs.getAllInWindow === 'function',
              enumValue: chrome.runtime.OnInstalledReason.UPDATE,
              managedStorage: typeof chrome.storage.managed.get === 'function',
              idle: idleID === 1 && idleCallbacks.length === 1 && typeof cancelIdleCallback === 'function',
              permissionPromise: typeof permissionResult.then === 'function',
              menuID,
              noPrivilegedAPIs: chrome.history === undefined && chrome.tabGroups === undefined && chrome.gcm === undefined,
            });
            """)
            XCTAssertNil(exception, "Checks failed: \(exception ?? "")")
            let json = try XCTUnwrap(context.evaluateScript("observed")?.toString())
            var result = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
            context.evaluateScript("var originalGetURL = chrome.runtime.getURL")
            context.evaluateScript(shim)
            result["oncePerWorld"] = context.evaluateScript("chrome.runtime.getURL === originalGetURL")?.toBool()
            return result
        }

        let small = try observed(ExtensionCompat.contentScriptShim)
        let full = try observed(ExtensionCompat.shim)
        XCTAssertEqual(small as NSDictionary, full as NSDictionary)
        XCTAssertEqual(small["bound"] as? String, "extension://a.js")
        XCTAssertEqual(small["emptyMessage"] as? String, "")
        XCTAssertEqual(small["unknownMessage"] as? String, "")
        XCTAssertEqual(small["knownMessage"] as? String, "message:known")
        XCTAssertEqual(small["frameOptions"] as? [String: String], ["documentId": "document-1"])
        XCTAssertEqual(small["enumValue"] as? String, "update")
        XCTAssertEqual(small["menuID"] as? String, "menu-1")
        for key in ["legacyRequests", "managedStorage", "idle", "permissionPromise", "noPrivilegedAPIs", "oncePerWorld"] {
            XCTAssertEqual(small[key] as? Bool, true, key)
        }
    }

    // A worker that is only `import './real.js'` (Vite / CRXJS) ran an inline shim after the whole
    // extension had loaded, so Claude's worker died at startup on APIs the shim fills in.
    func testWorkerWithImportsLoadsTheShimAsAModuleFirst() throws {
        let (directory, workerURL) = try worker("import './assets/real.js';\n")
        defer { try? FileManager.default.removeItem(at: directory) }
        ExtensionCompat.patch(extensionAt: directory)
        let patched = try String(contentsOf: workerURL, encoding: .utf8)
        XCTAssertTrue(patched.hasPrefix(#"import "/__tuff_compat.js";"#))
        XCTAssertTrue(patched.hasSuffix("import './assets/real.js';\n"))
        XCTAssertFalse(patched.contains("__tuff_compat_start__"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent(ExtensionCompat.shimName).path))
    }

    func testWorkerWithoutImportsKeepsTheShimInline() throws {
        let (directory, workerURL) = try worker("chrome.runtime.onMessage.addListener(() => {});\n")
        defer { try? FileManager.default.removeItem(at: directory) }
        ExtensionCompat.patch(extensionAt: directory)
        let patched = try String(contentsOf: workerURL, encoding: .utf8)
        XCTAssertTrue(patched.hasPrefix("// __tuff_compat_start__"))
        XCTAssertTrue(patched.hasSuffix("chrome.runtime.onMessage.addListener(() => {});\n"))
    }

    func testRefreshMovesAnInlineShimToTheImportWhenTheWorkerHasImports() throws {
        let (directory, workerURL) = try worker("import './assets/real.js';\n")
        defer { try? FileManager.default.removeItem(at: directory) }
        // What an older build wrote: the shim inline, ahead of the import.
        ExtensionCompat.patch(extensionAt: directory)
        var current = try String(contentsOf: workerURL, encoding: .utf8)
        let inline = try String(contentsOf: directory.appendingPathComponent(ExtensionCompat.shimName), encoding: .utf8)
        current = "// __tuff_compat_start__ (added by Tuff; replaced on update)\n" + inline + "\n// __tuff_compat_end__\n\nimport './assets/real.js';\n"
        try current.write(to: workerURL, atomically: true, encoding: .utf8)

        ExtensionCompat.refresh(extensionAt: directory)
        let refreshed = try String(contentsOf: workerURL, encoding: .utf8)
        XCTAssertTrue(refreshed.hasPrefix(#"import "/__tuff_compat.js";"#))
        XCTAssertTrue(refreshed.hasSuffix("import './assets/real.js';\n"))
        XCTAssertFalse(refreshed.contains("__tuff_compat_start__"))
        // Running it again changes nothing.
        ExtensionCompat.refresh(extensionAt: directory)
        XCTAssertEqual(try String(contentsOf: workerURL, encoding: .utf8), refreshed)
    }

    func testStorageAreasGetOnChangedAndAlarmsCreateReturnsAPromise() throws {
        let directory = try makeDirectory(["manifest.json": "{}"])
        defer { try? FileManager.default.removeItem(at: directory) }
        ExtensionCompat.patch(extensionAt: directory)
        let shim = try String(contentsOf: directory.appendingPathComponent(ExtensionCompat.shimName), encoding: .utf8)

        let context = try XCTUnwrap(JSContext())
        context.evaluateScript("""
        var self = this;
        var location = { protocol: 'chrome-extension:' };
        function makeEvent() {
          return {
            listeners: [],
            addListener(fn) { this.listeners.push(fn); },
            removeListener(fn) { this.listeners = this.listeners.filter((f) => f !== fn); },
            hasListener(fn) { return this.listeners.includes(fn); },
            fire(...args) { this.listeners.slice().forEach((f) => f(...args)); },
          };
        }
        var created = [];
        var chrome = {
          tabs: { create: () => Promise.reject(new Error('__tuff_api__:{"value":null}')), onRemoved: makeEvent(), getCurrent: () => Promise.resolve(null) },
          runtime: { onMessage: makeEvent(), getManifest: () => ({}) },
          storage: { onChanged: makeEvent(), local: {}, session: {}, sync: {} },
          alarms: { create: (...args) => { created.push(args); } },
        };
        var browser = chrome;
        """)
        XCTAssertNil(context.exception)
        context.evaluateScript(shim)
        XCTAssertNil(context.exception)
        context.evaluateScript("""
        self.seen = [];
        self.listener = (changes) => seen.push(Object.keys(changes).join());
        chrome.storage.session.onChanged.addListener(listener);
        chrome.storage.local.onChanged.addListener((changes) => seen.push('local:' + Object.keys(changes).join()));
        chrome.storage.onChanged.fire({ a: {} }, 'session');
        chrome.storage.onChanged.fire({ b: {} }, 'local');
        chrome.storage.onChanged.fire({ c: {} }, 'sync');
        self.hadListener = chrome.storage.session.onChanged.hasListener(listener);
        chrome.storage.session.onChanged.removeListener(listener);
        chrome.storage.onChanged.fire({ d: {} }, 'session');
        self.afterRemoval = chrome.storage.session.onChanged.hasListener(listener);
        self.promise = chrome.alarms.create('x', { when: 1 });
        self.promised = typeof promise.then === 'function' && created.length === 1;
        self.withCallback = chrome.alarms.create('y', { when: 1 }, () => {});
        self.current = 'pending';
        chrome.tabs.getCurrent().then((tab) => { self.current = tab === undefined ? 'undefined' : 'other'; });
        self.callbackCurrent = 'pending';
        chrome.tabs.getCurrent((tab) => { self.callbackCurrent = tab === undefined ? 'undefined' : 'other'; });
        """)
        XCTAssertNil(context.exception)
        XCTAssertEqual(context.evaluateScript("seen.join('|')")?.toString(), "a|local:b")
        XCTAssertEqual(context.evaluateScript("hadListener")?.toBool(), true)
        XCTAssertEqual(context.evaluateScript("afterRemoval")?.toBool(), false)
        XCTAssertEqual(context.evaluateScript("promised")?.toBool(), true)
        XCTAssertEqual(context.evaluateScript("withCallback === undefined")?.toBool(), true)
        // Outside a tab (a side panel) Chrome answers undefined, where WebKit answers null.
        XCTAssertEqual(context.evaluateScript("current")?.toString(), "undefined")
    }
}

final class ExtensionExternalMessagingTests: XCTestCase {
    func testMatchPatternsAndOrigins() throws {
        let url = try XCTUnwrap(URL(string: "https://claude.ai/oauth/authorize?x=1"))
        XCTAssertTrue(ExtensionExternalMessaging.matches("https://claude.ai/*", url))
        XCTAssertTrue(ExtensionExternalMessaging.matches("https://*.claude.ai/*", try XCTUnwrap(URL(string: "https://beta.claude.ai/chat"))))
        XCTAssertFalse(ExtensionExternalMessaging.matches("https://claude.ai/*", try XCTUnwrap(URL(string: "https://claude.ai.evil.test/"))))
        XCTAssertFalse(ExtensionExternalMessaging.matches("https://claude.ai/*", try XCTUnwrap(URL(string: "http://claude.ai/"))))
        XCTAssertFalse(ExtensionExternalMessaging.matches("not a pattern", url))
        XCTAssertEqual(ExtensionExternalMessaging.origin(of: url), "https://claude.ai")
        XCTAssertEqual(ExtensionExternalMessaging.origin(of: try XCTUnwrap(URL(string: "http://localhost:8123/x"))), "http://localhost:8123")
    }

    func testOnMessageExternalAnswersThroughSendResponse() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("compat-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try "{}".write(to: directory.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
        ExtensionCompat.patch(extensionAt: directory)
        let shim = try String(contentsOf: directory.appendingPathComponent(ExtensionCompat.shimName), encoding: .utf8)

        let context = try XCTUnwrap(JSContext())
        context.evaluateScript("""
        var self = this;
        var location = { protocol: 'chrome-extension:' };
        function makeEvent() {
          return {
            listeners: [],
            addListener(fn) { this.listeners.push(fn); },
            removeListener(fn) { this.listeners = this.listeners.filter((f) => f !== fn); },
            hasListener(fn) { return this.listeners.includes(fn); },
            hasListeners() { return this.listeners.length > 0; },
            fire(...args) { return this.listeners.slice().map((f) => f(...args)); },
          };
        }
        var calls = [];
        var chrome = {
          tabs: {
            create: (details) => { calls.push(decodeURIComponent(details.url)); return Promise.reject(new Error('__tuff_api__:{"value":null}')); },
            query: () => Promise.resolve([{ id: 5, index: 3 }]),
            onRemoved: makeEvent(),
          },
          runtime: { onMessage: makeEvent(), onMessageExternal: makeEvent(), getManifest: () => ({}), getURL: (p) => 'webkit-extension://ext/' + p },
        };
        var browser = chrome;
        """)
        XCTAssertNil(context.exception)
        context.evaluateScript(shim)
        XCTAssertNil(context.exception)
        context.evaluateScript("""
        self.seen = [];
        chrome.runtime.onMessageExternal.addListener((message, sender, sendResponse) => {
          seen.push(JSON.stringify([message, sender.origin, sender.tab && sender.tab.id]));
          if (message.later) { Promise.resolve().then(() => sendResponse({ later: true })); return true; }
          if (message.now) sendResponse({ now: true });
          return false;
        });
        function deliver(message, request, sender) {
          chrome.runtime.onMessage.fire({
            __tuffEvent: 'runtime.__externalMessage', __tuffDelivery: 'd' + request,
            args: [message, { origin: 'https://claude.ai', url: 'https://claude.ai/x' }],
            senderTabIndex: 3, externalRequest: request,
          }, sender || { id: 'ext', url: 'webkit-extension://ext/__tuff_events.html' });
        }
        // Not from Tuff's relay page: a content script passing on what a page posted, or
        // another extension page. Never delivered.
        deliver({ fake: 1 }, 90, { id: 'ext', url: 'https://evil.example/', tab: { id: 5 } });
        deliver({ fake: 2 }, 91, { id: 'ext', url: 'webkit-extension://ext/__tuff_events.html', tab: { id: 5 } });
        deliver({ fake: 3 }, 92, { id: 'ext', url: 'webkit-extension://ext/popup.html' });
        deliver({ fake: 4 }, 93, {});
        deliver({ now: 1 }, 1);
        deliver({ ignored: 1 }, 2);
        deliver({ later: 1 }, 3);
        """)
        XCTAssertNil(context.exception)
        // Subscribed with Tuff when the first listener was added.
        XCTAssertTrue(context.evaluateScript("calls.some((c) => c.indexOf('__events/subscribe') >= 0 && c.indexOf('runtime.__externalMessage') >= 0)")?.toBool() ?? false)
        XCTAssertEqual(context.evaluateScript("seen.length")?.toInt32(), 3)
        XCTAssertEqual(context.evaluateScript("seen[0]")?.toString(), #"[{"now":1},"https://claude.ai",5]"#)
        // Answered at once, answered with nothing (the listener neither replied nor kept the port open),
        // and the one that returned true replies later.
        let replies = context.evaluateScript("calls.filter((c) => c.indexOf('__external/reply') >= 0).length")?.toInt32()
        XCTAssertEqual(replies, 3)
        context.evaluateScript(#"""
        self.reply = (n) => {
          const call = calls.find((c) => c.indexOf('__external/reply') >= 0 && c.indexOf('"request":' + n) >= 0);
          return call && JSON.parse(call.slice(call.indexOf('?d=') + 3));
        };
        """#)
        XCTAssertEqual(context.evaluateScript("reply(1).json")?.toString(), #"{"now":true}"#)
        XCTAssertEqual(context.evaluateScript("'json' in reply(2)")?.toBool(), false)
        XCTAssertEqual(context.evaluateScript("reply(3).json")?.toString(), #"{"later":true}"#)
    }
}

final class ExtensionCookieAccessTests: XCTestCase {
    func testPairedSiteFromExternallyConnectablePattern() {
        XCTAssertEqual(ExtensionCookieAccess.domain(ofPattern: "https://claude.ai/*"), "claude.ai")
        XCTAssertEqual(ExtensionCookieAccess.domain(ofPattern: "https://*.claude.ai/*"), "claude.ai")
        XCTAssertEqual(ExtensionCookieAccess.domain(ofPattern: "https://App.Example.com:8443/path/*"), "app.example.com")
        // Patterns that name no particular site pair nothing.
        XCTAssertNil(ExtensionCookieAccess.domain(ofPattern: "<all_urls>"))
        XCTAssertNil(ExtensionCookieAccess.domain(ofPattern: "https://*/*"))
        XCTAssertNil(ExtensionCookieAccess.domain(ofPattern: "https://*.com/*"))
        XCTAssertNil(ExtensionCookieAccess.domain(ofPattern: "https://*.*.com/*"))
        XCTAssertNil(ExtensionCookieAccess.domain(ofPattern: "localhost"))
        // A public suffix would pair every site under it.
        XCTAssertNil(ExtensionCookieAccess.domain(ofPattern: "https://*.github.io/*"))
        XCTAssertNil(ExtensionCookieAccess.domain(ofPattern: "https://*.co.uk/*"))
        XCTAssertEqual(ExtensionCookieAccess.domain(ofPattern: "https://alice.github.io/*"), "alice.github.io")
        XCTAssertEqual(ExtensionCookieAccess.domain(ofPattern: "https://*.example.co.uk/*"), "example.co.uk")
    }

    func testSameSiteRecordIsBackedUp() {
        XCTAssertTrue(BackupItem.extensions.paths.contains(ExtensionCookieAccess.fileName))
    }

    /// WebKit never gives a service worker a website's cookies, so its requests for them to a paired site go to the
    /// relay page. Here the test's page stands in for that one, and says what reached it.
    @MainActor
    func testWorkerRequestsThatNeedCookiesGoThroughThePage() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("worker-cookies-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try #"{"manifest_version":3,"name":"Cookies","version":"1.0","background":{"service_worker":"worker.js"},"externally_connectable":{"matches":["https://*.paired.invalid/*"]}}"#
            .write(to: folder.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
        try "<!doctype html><title>Page</title>".write(to: folder.appendingPathComponent("page.html"), atomically: true, encoding: .utf8)
        try """
        const include = { credentials: 'include' }, site = 'https://a.paired.invalid';
        const attempt = async (input, init) => { try { return await fetch(input, init); } catch (e) { return e.name; } };
        const work = (async () => {
          const posted = await attempt(new Request(site + '/post', { method: 'POST', body: 'hello', headers: { 'X-Test': 'yes' }, ...include }));
          const copy = posted.clone();
          const moved = await attempt(site + '/moved', { ...include, redirect: 'manual' });
          return [
            posted.status, posted.ok, posted.url, await posted.text(), copy.url, await copy.text(),
            moved.status, moved.type, moved.ok,
            await attempt(site + '/broken', include),
            await attempt(site + '/slow', { ...include, signal: AbortSignal.timeout(200) }),
            await attempt(site + '/without'),
            await attempt('https://other.invalid/', include),
            await attempt('https://notpaired.invalid/', include),
          ].join('|');
        })();
        const results = new BroadcastChannel('results');
        const tell = async () => results.postMessage(await work);
        results.onmessage = tell;
        tell();
        """.write(to: folder.appendingPathComponent("worker.js"), atomically: true, encoding: .utf8)
        ExtensionCompat.patch(extensionAt: folder)
        ExtensionCompat.refresh(extensionAt: folder)

        let configuration = WKWebExtensionController.Configuration.nonPersistent()
        let store = WKWebsiteDataStore.nonPersistent()
        configuration.defaultWebsiteDataStore = store
        configuration.webViewConfiguration.websiteDataStore = store
        let controller = WKWebExtensionController(configuration: configuration)
        let context = WKWebExtensionContext(for: try await WKWebExtension(resourceBaseURL: folder))
        try controller.load(context)
        defer { try? controller.unload(context) }
        let view = WKWebView(frame: .zero, configuration: ExtensionManager.extensionPageConfiguration(try XCTUnwrap(context.webViewConfiguration)))
        let loaded = expectation(description: "page loaded")
        let waiter = PageWaiter(loaded)
        view.navigationDelegate = waiter
        view.load(URLRequest(url: context.baseURL.appendingPathComponent("page.html")))
        await fulfillment(of: [loaded], timeout: 5)
        _ = try await view.evaluateJavaScript("""
        window.seen = [];
        const relay = new BroadcastChannel('__tuff_socket_relay');
        relay.onmessage = ({ data: m }) => {
          const reply = (fields) => relay.postMessage({ session: m.session, id: m.id, ...fields });
          if (m.op === 'ping') return relay.postMessage({ op: 'ready', session: m.session });
          if (m.op === 'abort') return seen.push('abort');
          if (m.op !== 'fetch') return;
          const path = new URL(m.url).pathname, info = { url: m.url, type: 'basic', redirected: false, status: 201, statusText: '', headers: [] };
          seen.push([m.init.method, path, m.init.credentials, m.init.redirect, new Headers(m.init.headers).get('x-test'), m.init.body ? new TextDecoder().decode(m.init.body) : ''].join(' '));
          if (path === '/broken') return reply({ op: 'failed', message: 'no' });
          if (path === '/slow') return;
          if (path === '/moved') { reply({ op: 'response', hasBody: false, response: { ...info, type: 'opaqueredirect', status: 0 } }); return reply({ op: 'end' }); }
          reply({ op: 'response', hasBody: true, response: info });
          for (const part of ['wor', 'ked']) reply({ op: 'chunk', data: new TextEncoder().encode(part) });
          reply({ op: 'end' });
        };
        window.results = new BroadcastChannel('results');
        window.answer = new Promise((done) => { results.onmessage = (e) => done(e.data); });
        true;
        """)
        try await context.loadBackgroundContent()
        let answer = try await view.callAsyncJavaScript("""
        results.postMessage('?');
        return await Promise.race([answer, new Promise((r) => setTimeout(() => r('nothing'), 8000))]);
        """, contentWorld: .page) as? String
        XCTAssertEqual(answer, "201|true|https://a.paired.invalid/post|worked|https://a.paired.invalid/post|worked|0|opaqueredirect|false"
            + "|TypeError|TimeoutError|TypeError|TypeError|TypeError")
        let seen = try await view.evaluateJavaScript("seen") as? [String]
        XCTAssertEqual(seen, ["POST /post include follow yes hello", "GET /moved include manual  ", "GET /broken include follow  ", "GET /slow include follow  ", "abort"])
    }

    func testSameSitePolicyClassificationIgnoresNone() {
        XCTAssertTrue(ExtensionCookieAccess.isRestrictiveSameSite(.sameSiteLax))
        XCTAssertTrue(ExtensionCookieAccess.isRestrictiveSameSite(.sameSiteStrict))
        XCTAssertFalse(ExtensionCookieAccess.isRestrictiveSameSite(nil))
        XCTAssertFalse(ExtensionCookieAccess.isRestrictiveSameSite(HTTPCookieStringPolicy(rawValue: "none")))
        XCTAssertFalse(ExtensionCookieAccess.isRestrictiveSameSite(HTTPCookieStringPolicy(rawValue: "None")))

        XCTAssertTrue(ExtensionCookieAccess.isUnrestrictedSameSite(nil))
        XCTAssertTrue(ExtensionCookieAccess.isUnrestrictedSameSite(HTTPCookieStringPolicy(rawValue: "none")))
        XCTAssertTrue(ExtensionCookieAccess.isUnrestrictedSameSite(HTTPCookieStringPolicy(rawValue: "None")))
        XCTAssertFalse(ExtensionCookieAccess.isUnrestrictedSameSite(.sameSiteLax))
        XCTAssertFalse(ExtensionCookieAccess.isUnrestrictedSameSite(.sameSiteStrict))
    }
}

/// The 0.5.3 crash: an extension page's configuration related to a page in another profile's store (WebKit's
/// pick while the background page is asleep) made `WKWebView` init throw and the app abort.
@MainActor
final class ExtensionPageConfigurationTests: XCTestCase {
    private let related = NSSelectorFromString("_relatedWebView")
    private let setRelated = NSSelectorFromString("_setRelatedWebView:")

    private func relatedView(of configuration: WKWebViewConfiguration) -> WKWebView? {
        configuration.perform(related)?.takeUnretainedValue() as? WKWebView
    }

    func testRelatedWebViewInAnotherStoreIsDropped() throws {
        try XCTSkipUnless(WKWebViewConfiguration().responds(to: setRelated))
        let otherStore = WKWebsiteDataStore.nonPersistent()
        let foreignConfiguration = WKWebViewConfiguration()
        foreignConfiguration.websiteDataStore = otherStore
        let foreign = WKWebView(frame: .zero, configuration: foreignConfiguration)

        let base = WKWebViewConfiguration()
        base.websiteDataStore = .nonPersistent()
        base.processPool = foreignConfiguration.processPool
        let fixed = ExtensionManager.extensionPageConfiguration(base)
        base.perform(setRelated, with: foreign)
        XCTAssertNil(relatedView(of: base), "a relation that would make WKWebView throw is ignored")
        XCTAssertNil(relatedView(of: fixed))
        _ = WKWebView(frame: .zero, configuration: fixed)  // threw before the fix

        // Moved into the related view's store, the page keeps sharing its process.
        let same = ExtensionManager.extensionPageConfiguration(base, store: otherStore)
        same.perform(setRelated, with: foreign)
        XCTAssertTrue(same.websiteDataStore === otherStore)
        XCTAssertTrue(relatedView(of: same) === foreign)
        _ = WKWebView(frame: .zero, configuration: same)
    }

    /// Waits 35 s for WebKit to put the extension's background worker to sleep before the message
    /// below wakes it, so `make test` leaves it out: `make test-full` runs it.
    func testBackgroundWakeWithRelatedViewInAnotherStore() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["TUFF_SLOW_TESTS"] == "1", "waits 35 s; run make test-full")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("extension-wake-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try #"{"manifest_version":3,"name":"Background wake test","version":"1.0","background":{"service_worker":"worker.js"}}"#
            .write(to: directory.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
        try """
        chrome.runtime.onMessage.addListener((message, sender, sendResponse) => {
          sendResponse({ woke: message.wake === true });
        });
        """.write(to: directory.appendingPathComponent("worker.js"), atomically: true, encoding: .utf8)
        try "<!doctype html><title>Panel</title>".write(to: directory.appendingPathComponent("panel.html"), atomically: true, encoding: .utf8)

        let controllerConfiguration = WKWebExtensionController.Configuration.nonPersistent()
        controllerConfiguration.defaultWebsiteDataStore = .nonPersistent()
        let controller = WKWebExtensionController(configuration: controllerConfiguration)
        let webExtension = try await WKWebExtension(resourceBaseURL: directory)
        let context = WKWebExtensionContext(for: webExtension)
        context.uniqueIdentifier = "background-wake-\(UUID().uuidString)"
        try controller.load(context)
        var panel: WKWebView?
        defer {
            panel?.stopLoading()
            try? controller.unload(context)
        }
        try await context.loadBackgroundContent()

        let pageConfiguration = ExtensionManager.extensionPageConfiguration(
            try XCTUnwrap(context.webViewConfiguration), store: .nonPersistent()
        )
        let loaded = expectation(description: "extension panel loaded")
        let waiter = PageWaiter(loaded)
        let view = TuffWebView(frame: .zero, configuration: pageConfiguration)
        panel = view
        view.navigationDelegate = waiter
        view.load(URLRequest(url: context.baseURL.appendingPathComponent("panel.html")))
        await fulfillment(of: [loaded], timeout: 5)
        XCTAssertTrue(pageConfiguration.webExtensionController === controller)

        try await Task.sleep(nanoseconds: 35_000_000_000)
        let wakeConfiguration = try XCTUnwrap(context.webViewConfiguration)
        XCTAssertNil(relatedView(of: wakeConfiguration))

        // WebKit wakes its service worker in response to this message. It used to relate the new
        // background view to the panel above and abort because their data stores differ.
        _ = try await view.evaluateJavaScript("""
        window.wakeAnswer = null;
        window.wakeError = null;
        chrome.runtime.sendMessage({ wake: true }).then(
          answer => { window.wakeAnswer = answer; },
          error => { window.wakeError = String(error); }
        );
        true;
        """)
        var answer: [String: Bool]?
        for _ in 0..<50 where answer == nil {
            answer = try await view.evaluateJavaScript("window.wakeAnswer") as? [String: Bool]
            if answer == nil { try await Task.sleep(nanoseconds: 100_000_000) }
        }
        XCTAssertEqual(answer?["woke"], true)
    }

    /// Closing an Incognito window with a prompt card up (and another queued for it) cancels
    /// those cards instead of leaving `PromptPresenter` permanently stuck for the main window.
    @MainActor
    func testClosingIncognitoWindowUnblocksPromptPresenter() async {
        let incognito = BrowserState.makeIncognito()
        let incWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
            styleMask: [.titled, .closable], backing: .buffered, defer: false
        )
        incognito.window = incWindow

        let main = BrowserState.shared
        let oldMainWindow = main.window
        let mainWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
            styleMask: [.titled, .closable], backing: .buffered, defer: false
        )
        main.window = mainWindow
        defer {
            PromptPresenter.withdrawAll(for: incognito)
            PromptPresenter.withdrawAll(for: main)
            main.window = oldMainWindow
            incognito.window = nil
            // Showing the cards put both windows on screen; left open, one stays the key window
            // for the tests that follow.
            for window in [incWindow, mainWindow] {
                window.isReleasedWhenClosed = false
                window.close()
            }
        }

        let first = Task { @MainActor in
            await PromptPresenter.present(Prompt(browser: incognito, title: "Incognito alert", confirmTitle: "OK"))
        }
        let queuedIncognito = Task { @MainActor in
            await PromptPresenter.present(Prompt(browser: incognito, title: "Incognito queued", confirmTitle: "OK"))
        }
        let mainCard = Task { @MainActor in
            await PromptPresenter.present(Prompt(browser: main, title: "Main card", confirmTitle: "OK"))
        }

        await Task.yield()
        XCTAssertEqual(incognito.prompt?.title, "Incognito alert")
        XCTAssertNil(main.prompt)

        // Closing the Incognito window tears down its state and withdraws its cards.
        incognito.tearDownAll()

        let firstResult = await first.value
        let queuedResult = await queuedIncognito.value
        XCTAssertFalse(firstResult)
        XCTAssertFalse(queuedResult)
        XCTAssertNil(incognito.prompt)
        XCTAssertEqual(main.prompt?.title, "Main card")

        PromptPresenter.resolve(true)
        let mainResult = await mainCard.value
        XCTAssertTrue(mainResult)
    }

    /// Paused, queued and resumable downloads hold both their destination and `.tuffpart` path so
    /// a second download of the same name never shares one part file.
    @MainActor
    func testUniqueDestinationAndPartPathRespectPausedAndQueuedDownloads() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tuff-dl-part-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let manager = DownloadManager.shared
        let savedItems = manager.items
        defer {
            manager.items = savedItems
            try? FileManager.default.removeItem(at: dir)
        }

        let target = dir.appendingPathComponent("archive.zip")
        // 1. A paused multi-connection download with transferState (and no final file yet) reserves the name.
        let paused = DownloadItem(filename: "archive.zip")
        paused.destination = target
        paused.state = .failed(DownloadItem.pausedReason)
        var state = HTTPTransfer.State(url: URL(string: "https://example.com/archive.zip")!)
        state.destination = target.path
        state.partPath = target.path + ".tuffpart"
        paused.transferState = state
        manager.items = [paused]

        let secondDest = DownloadManager.uniqueDestination(at: target)
        XCTAssertEqual(secondDest.lastPathComponent, "archive 2.zip")

        // Even an explicit overwrite chooses a distinct `.tuffpart` path.
        let overwritePart = DownloadManager.uniquePartPath(for: target)
        XCTAssertNotEqual(overwritePart, target.path + ".tuffpart")

        // 2. An orphaned `.tuffpart` on disk also prevents collisions.
        manager.items = []
        let orphan = dir.appendingPathComponent("movie.mp4")
        try Data("partial".utf8).write(to: URL(fileURLWithPath: orphan.path + ".tuffpart"))
        let nextMovie = DownloadManager.uniqueDestination(at: orphan)
        XCTAssertEqual(nextMovie.lastPathComponent, "movie 2.mp4")
    }

    /// Selecting a favourite from another profile switches to a space in that profile so
    /// `selectedTab` resolves instead of showing a blank window.
    func testSelectingOtherProfilesFavouriteSwitchesToItsSpace() {
        let state = BrowserState.makeIncognito()
        defer { state.tearDownAll() }

        let profileA = state.profiles[0]
        let profileB = Profile(name: "Work", icon: "briefcase", privateStore: .nonPersistent())
        let spaceB = Space(name: "Work", icon: "briefcase", colorHex: Space.palette[1], profileID: profileB.id)
        let favB = Tab(url: URL(string: "https://work.example/")!, homeURL: URL(string: "https://work.example/")!)
        favB.browser = state
        profileB.favorites = [favB]
        state.profiles.append(profileB)
        state.spaces.append(spaceB)
        state.currentSpaceIndex = 0
        XCTAssertEqual(state.currentProfile.id, profileA.id)

        state.select(favB)
        XCTAssertEqual(state.currentSpaceIndex, 1)
        XCTAssertEqual(state.currentProfile.id, profileB.id)
        XCTAssertTrue(state.selectedTab === favB)
    }

    /// When the main window is hidden/closed, tab and page menu items are disabled so shortcuts
    /// cannot act on an invisible window.
    func testHiddenMainWindowDisablesTabAndPageMenuCommands() {
        let app = AppDelegate()
        let main = BrowserState.shared
        let savedWindow = main.window
        main.window = nil
        defer { main.window = savedWindow }

        let closeItem = NSMenuItem(title: "Close Tab", action: #selector(AppDelegate.closeTab(_:)), keyEquivalent: "w")
        let reloadItem = NSMenuItem(title: "Reload", action: #selector(AppDelegate.reload(_:)), keyEquivalent: "r")
        let nextTabItem = NSMenuItem(title: "Next Tab", action: #selector(AppDelegate.nextTab(_:)), keyEquivalent: "")
        let bookmarkItem = NSMenuItem(title: "Bookmark", action: #selector(AppDelegate.bookmarkPage(_:)), keyEquivalent: "d")
        XCTAssertFalse(app.validateMenuItem(closeItem))
        XCTAssertFalse(app.validateMenuItem(reloadItem))
        XCTAssertFalse(app.validateMenuItem(nextTabItem))
        XCTAssertFalse(app.validateMenuItem(bookmarkItem))
    }

    /// `HistoryStore.browse` uses a bounded heap returning exact newest-first slices, `saveNow`
    /// trims to ~90% of `limit` while keeping host completions consistent, and `topSites` ranks
    /// without sorting the whole table.
    func testHistoryBrowseHeapAndNinetyPercentCapTrim() {
        let original = AppSettings.shared.privacy
        var privacy = original
        privacy.saveHistory = true
        AppSettings.shared.privacy = privacy
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("tuff-hist-perf-\(UUID().uuidString)")
        var store: HistoryStore! = HistoryStore(file: file, loadInBackground: false, limit: 20)
        defer {
            store = nil
            AppSettings.shared.privacy = original
            try? FileManager.default.removeItem(at: file)
        }
        let profile = UUID()
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        var batch: [HistoryEntry] = []
        for i in 0..<25 {
            let url = URL(string: "https://site\(i).example/page")!
            let d1 = base.addingTimeInterval(TimeInterval(i * 10))
            let d2 = base.addingTimeInterval(TimeInterval(i * 10 + 5))
            batch.append(HistoryEntry(url: url, title: "Site \(i)", lastVisit: d2, visits: i + 1, visitDates: [d1, d2], profileID: profile))
        }
        store.merge(batch, profileID: profile)

        // Cap is 20 -> trimmed down to 90% (18 entries), keeping the newest 18 pages (site7..site24).
        XCTAssertEqual(store.count(profileID: profile), 18)
        XCTAssertNil(store.hostCompletion(for: "site0", profileID: profile))
        XCTAssertEqual(store.hostCompletion(for: "site24", profileID: profile), "site24.example")

        // browse returns exact newest-first page with accurate total (18 pages × 2 visits = 36).
        let page1 = store.browse(HistoryStore.Filter(), offset: 0, limit: 3, profileID: profile)
        XCTAssertEqual(page1.total, 36)
        XCTAssertEqual(page1.items.count, 3)
        XCTAssertEqual(page1.items[0].url.absoluteString, "https://site24.example/page")
        XCTAssertEqual(page1.items[1].url.absoluteString, "https://site24.example/page")
        XCTAssertEqual(page1.items[2].url.absoluteString, "https://site23.example/page")
        XCTAssertGreaterThan(page1.items[0].lastVisit, page1.items[1].lastVisit)

        let countOnly = store.browse(HistoryStore.Filter(), offset: 0, limit: 0, profileID: profile)
        XCTAssertEqual(countOnly.total, 36)
        XCTAssertTrue(countOnly.items.isEmpty)

        let top = store.topSites(limit: 3, profileID: profile)
        XCTAssertEqual(top.compactMap { $0["url"] as? String }, [
            "https://site24.example/page",
            "https://site23.example/page",
            "https://site22.example/page",
        ])
    }

    /// The downloads page refuses arbitrary filesystem paths not chosen through a native open panel.
    func testDownloadsPageRejectsUnpickedFolderPaths() {
        let arbitrary = "/tmp/tuff-unpicked-\(UUID().uuidString)"
        XCTAssertFalse(DownloadsWebPage.isApprovedFolder(arbitrary))
        let picked = URL(fileURLWithPath: "/tmp/tuff-picked-\(UUID().uuidString)", isDirectory: true)
        DownloadsWebPage.recordChosenFolder(picked)
        XCTAssertTrue(DownloadsWebPage.isApprovedFolder(picked.path))
    }
}

final class PopupBlockerTests: XCTestCase {
    /// Pages can only put web addresses (or a blank window) in the "Pop-up blocked" list.
    func testOnlyWebAddressesCanBeReported() {
        for text in ["https://example.com/a", "http://127.0.0.1:8080/", "about:blank"] {
            XCTAssertTrue(PopupBlocker.mayReport(URL(string: text)!), text)
        }
        for text in ["file:///etc/hosts", "tuff://settings", "javascript:alert(1)", "data:text/html,hi",
                     "blob:https://example.com/1", "about:srcdoc", "mailto:a@b.c"] {
            XCTAssertFalse(PopupBlocker.mayReport(URL(string: text)!), text)
        }
    }

    /// A null from `window.open` right after WebKit asked for the window (noopener) isn't a block.
    func testNullAfterAWindowRequestIsNotABlock() {
        let now = Date()
        XCTAssertFalse(PopupBlocker.windowWasRequested(at: nil, now: now))
        XCTAssertTrue(PopupBlocker.windowWasRequested(at: now.addingTimeInterval(-0.05), now: now))
        XCTAssertFalse(PopupBlocker.windowWasRequested(at: now.addingTimeInterval(-5), now: now))
    }
}

/// Links clicked in Tuff's viewers (PDF, Reader) open only web addresses in a tab.
final class ViewerLinkTests: XCTestCase {
    func testOnlyWebAddressesOpenInATab() throws {
        for link in ["https://example.com/a", "http://example.com", "HTTPS://EXAMPLE.COM/"] {
            XCTAssertTrue(ViewerLinks.opensInTab(try XCTUnwrap(URL(string: link))), link)
        }
        for link in ["tuff://history", "tuff://source?url=https://example.com", "file:///etc/hosts", "javascript:alert(1)",
                     "data:text/html,hi", "x-apple.systempreferences:", "ftp://example.com/"] {
            XCTAssertFalse(ViewerLinks.opensInTab(try XCTUnwrap(URL(string: link))), link)
        }
    }
}

final class EmptyMainFrameResponseTests: XCTestCase {
    func testDetectsOnlyEmptyUnshowableMainFrameResponse() {
        let empty = URLResponse()
        XCTAssertTrue(Tab.isEmptyMainFrameResponse(isMainFrame: true, canShowMIMEType: false, response: empty))
        XCTAssertFalse(Tab.isEmptyMainFrameResponse(isMainFrame: false, canShowMIMEType: false, response: empty))
        XCTAssertFalse(Tab.isEmptyMainFrameResponse(isMainFrame: true, canShowMIMEType: true, response: empty))

        let withURL = URLResponse(url: URL(string: "https://example.com/file.bin")!, mimeType: nil, expectedContentLength: 0, textEncodingName: nil)
        XCTAssertFalse(Tab.isEmptyMainFrameResponse(isMainFrame: true, canShowMIMEType: false, response: withURL))

        let html = HTTPURLResponse(url: URL(string: "https://www.youtube.com/")!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/html"])!
        XCTAssertFalse(Tab.isEmptyMainFrameResponse(isMainFrame: true, canShowMIMEType: false, response: html))
    }

    func testRecoveryReloadsCommittedItemOrLoadsPendingTargetOnce() {
        let youtube = URL(string: "https://www.youtube.com/")!
        let example = URL(string: "https://example.com/")!

        // When WebKit already committed the empty document, reload replaces it in place.
        XCTAssertEqual(
            Tab.emptyResponseRecovery(pendingURL: nil, currentItemURL: youtube, webViewURL: youtube, tabURL: youtube, alreadyRetried: nil),
            .reloadCurrent(youtube)
        )

        // When the empty response arrives before commit, load the pending destination instead of reloading the prior page.
        XCTAssertEqual(
            Tab.emptyResponseRecovery(pendingURL: youtube, currentItemURL: example, webViewURL: example, tabURL: youtube, alreadyRetried: nil),
            .load(youtube)
        )

        // Never retry the same URL twice.
        XCTAssertNil(
            Tab.emptyResponseRecovery(pendingURL: nil, currentItemURL: youtube, webViewURL: youtube, tabURL: youtube, alreadyRetried: youtube)
        )

        // Non-web schemes are never retried.
        let blank = URL(string: "about:blank")!
        XCTAssertNil(
            Tab.emptyResponseRecovery(pendingURL: nil, currentItemURL: blank, webViewURL: blank, tabURL: blank, alreadyRetried: nil)
        )
    }
}
