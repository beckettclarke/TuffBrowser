import Network
import WebKit
import XCTest
@testable import Tuff

/// Extensions as they're installed and run, with a small one made here and a page of a server of the test's own.
@MainActor
final class ExtensionTests: XCTestCase {
    private var browser: Browser!
    private var server: TestServer!
    private var window: UIWindow!
    private var manager: ExtensionManager { .shared }

    override func setUp() async throws {
        server = try await TestServer.start()
        browser = Browser()
        manager.tracer = { print("extensions:", $0) }
        manager.browser = nil
        manager.start(browser)
        manager.firstPageDidFinish()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 400, height: 700)
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
    }

    override func tearDown() async throws {
        for record in manager.records { manager.uninstall(id: record.id) }
        window.isHidden = true
        server.stop()
    }

    // MARK: Packages

    func testUnpacksWhatZipMakes() throws {
        let archive = try XCTUnwrap(Data(base64Encoded: "UEsDBAoAAAAAANiZl10AAAAAAAAAAAAAAAACABwAYS9VVAkAA/hjLGv4YyxrdXgLAAEE9QEAAAQUAAAAUEsDBBQAAAAIANiZl13BSEJZDAAAACwBAAALABwAYS9oZWxsby50eHRVVAkAA/hjLGv4YyxrdXgLAAEE9QEAAAQUAAAAy0jNyclXyBgliSABUEsDBAoAAAAAANiZl12DFtyMAQAAAAEAAAAFABwAYi50eHRVVAkAA/hjLGv4YyxrdXgLAAEE9QEAAAQUAAAAeFBLAQIeAwoAAAAAANiZl10AAAAAAAAAAAAAAAACABgAAAAAAAAAEADtQQAAAABhL1VUBQAD+GMsa3V4CwABBPUBAAAEFAAAAFBLAQIeAxQAAAAIANiZl13BSEJZDAAAACwBAAALABgAAAAAAAEAAACkgTwAAABhL2hlbGxvLnR4dFVUBQAD+GMsa3V4CwABBPUBAAAEFAAAAFBLAQIeAwoAAAAAANiZl12DFtyMAQAAAAEAAAAFABgAAAAAAAEAAACkgY0AAABiLnR4dFVUBQAD+GMsa3V4CwABBPUBAAAEFAAAAFBLBQYAAAAAAwADAOQAAADNAAAAAAA="))
        let folder = try emptyFolder()
        try ZipArchive.unpack(archive, to: folder)
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("a/hello.txt"), encoding: .utf8), String(repeating: "hello ", count: 50))
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("b.txt"), encoding: .utf8), "x")
        XCTAssertThrowsError(try ZipArchive.unpack(archive.prefix(archive.count - 30), to: folder))
        var damaged = archive
        damaged[135] ^= 0xFF
        XCTAssertThrowsError(try ZipArchive.unpack(damaged, to: folder))
    }

    func testNeverUnpacksOutsideItsFolder() throws {
        let folder = try emptyFolder()
        for path in ["../out.txt", "a/../../out.txt", "/out.txt", "a\\..\\..\\out.txt"] {
            XCTAssertThrowsError(try ZipArchive.unpack(zip([path: "x"]), to: folder), path)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.deletingLastPathComponent().appendingPathComponent("out.txt").path))
    }

    /// iOS runs no service workers, so a worker becomes a page's scripts, with those it imports ahead of it.
    func testWorkersRunInAPage() throws {
        let folder = try emptyFolder()
        let files = ["js/worker.js": "importScripts('./a.js', \"/lib/b.js\"); importScripts(`missing.js`); importScripts(name);",
                     "js/a.js": "importScripts('../lib/c.js')", "lib/b.js": "", "lib/c.js": "importScripts('a.js')"]
        for (path, text) in files {
            let file = folder.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: file, atomically: true, encoding: .utf8)
        }
        XCTAssertEqual(ExtensionCompat.importedScripts(of: "js/worker.js", in: folder), ["lib/c.js", "js/a.js", "lib/b.js"])
        var background: [String: Any] = ["service_worker": "/js/worker.js"]
        XCTAssertTrue(ExtensionCompat.runWorkerInPage(&background, in: folder))
        XCTAssertNil(background["service_worker"])
        XCTAssertEqual(background["scripts"] as? [String], ["__tuff_worker_page.js", "lib/c.js", "js/a.js", "lib/b.js", "js/worker.js"])
        // An extension that also has scripts for browsers without workers runs those.
        background = ["service_worker": "js/worker.js", "scripts": ["lib/b.js"]]
        XCTAssertTrue(ExtensionCompat.runWorkerInPage(&background, in: folder))
        XCTAssertEqual(background["scripts"] as? [String], ["lib/b.js"])
    }

    func testWorkersWaitForTheirChunks() {
        XCTAssertEqual(ExtensionCompat.waitingForChunks("i.f.i=(t,r)=>{e[t]||importScripts(i.p+i.u(t))};var t=1"),
                       "i.f.i=(t,r)=>{e[t]||r.push(importScripts(i.p+i.u(t)))};var t=1")
        XCTAssertEqual(ExtensionCompat.waitingForChunks("i.f.i=(t)=>{e[t]||importScripts(i.p+i.u(t))};"),
                       "i.f.i=(t, __tuffPromises)=>{e[t]||__tuffPromises.push(importScripts(i.p+i.u(t)))};")
        XCTAssertNil(ExtensionCompat.waitingForChunks("importScripts('a.js'); function f(a) { importScripts(a) }"))
    }

    // MARK: Running

    func testRunsAnExtension() async throws {
        let id = try await install()
        XCTAssertEqual(manager.records.first?.name, "Test Extension")
        let tab = browser.newTab(url: server.url("/page"))
        show(tab)
        // The content script asked the background, which asked Tuff for what WebKit hasn't got.
        let answer = try await text("document.documentElement.dataset.answer", in: tab)
        XCTAssertEqual(answer, #"{"synced":"kept","tabs":1,"self":"Test Extension","native":"no"}"#)

        // Its button and badge.
        let button = try XCTUnwrap(manager.buttons(for: tab).first)
        XCTAssertEqual(button.id, id)
        XCTAssertEqual(button.badge, "7")
        XCTAssertEqual(button.badgeColor.map(PageColor.hex), "FF0000")

        // A page of its own opens in a web view of its own, and a website after it in another.
        let first = tab.webView
        tab.load(try XCTUnwrap(manager.optionsPage(id: id)))
        show(tab)
        XCTAssertFalse(tab.webView === first)
        let options = try await text("document.body.dataset.ready", in: tab)
        XCTAssertEqual(options, "Test Extension")
        tab.load(server.url("/page"))
        show(tab)
        let again = try await text("document.documentElement.dataset.answer", in: tab)
        XCTAssertFalse(again.isEmpty)

        // Off means gone, from the next page on.
        manager.setEnabled(false, id: id)
        XCTAssertTrue(manager.buttons(for: tab).isEmpty)
        tab.load(server.url("/other"))
        try await wait { tab.url?.path() == "/other" && !tab.isLoading }
        let left = try await tab.webView.evaluateJavaScript("document.documentElement.dataset.answer ?? ''") as? String
        XCTAssertEqual(left, "")
    }

    func testAnExtensionSeesTabsComeAndGo() async throws {
        _ = try await install()
        let first = browser.newTab(url: server.url("/page"))
        show(first)
        _ = try await text("document.documentElement.dataset.answer", in: first)
        let opened = browser.newTab(url: server.url("/other"))
        show(opened)
        try await wait { !opened.isLoading && opened.url != nil }
        browser.close(opened)
        show(first)
        first.loadedWebView?.reload()
        try await Task.sleep(for: .milliseconds(500))
        let log = try await text("document.documentElement.dataset.log", in: first)
        XCTAssertTrue(log.contains("created") && log.contains("removed"), log)

        // It opens and closes them too.
        _ = try await first.webView.evaluateJavaScript("window.postMessage({ open: '\(server.url("/opened").absoluteString)' }, '*'); 1")
        try await wait { self.browser.allTabs.contains { $0.url?.path() == "/opened" } }
        try await wait { !self.browser.allTabs.contains { $0.url?.path() == "/opened" } }
    }

    func testUpdatesKeepWhatTheUserChose() async throws {
        let id = try await install()
        manager.changeAccess(id: id) {
            $0.siteAccess = .specific
            $0.allowedSites = ["*://example.com/*"]
        }
        try await wait { self.manager.contexts[id] != nil }
        try await install(version: "1.1")
        let record = try XCTUnwrap(manager.record(id))
        XCTAssertEqual(record.version, "1.1")
        XCTAssertEqual(record.allowedSites, ["*://example.com/*"])
        XCTAssertNotNil(manager.contexts[id])
        // Kept from this site, it does nothing there…
        let tab = browser.newTab(url: server.url("/page"))
        show(tab)
        try await wait { !tab.isLoading && tab.loadedWebView?.url != nil }
        try await Task.sleep(for: .milliseconds(300))
        let left = try await tab.webView.evaluateJavaScript("document.documentElement.dataset.answer ?? ''") as? String
        XCTAssertEqual(left, "")
        // …until its button is tapped.
        manager.performAction(id: id)
        XCTAssertTrue(try XCTUnwrap(manager.contexts[id]).hasAccess(to: server.url("/page")))
        manager.closePopup()
    }

    func testIncognitoIsKeptFromExtensions() async throws {
        let id = try await install()
        browser.setIncognito(true)
        let tab = browser.newTab(url: server.url("/page"))
        XCTAssertTrue(tab.isPrivate)
        show(tab)
        try await wait { !tab.isLoading && tab.loadedWebView?.url != nil }
        try await Task.sleep(for: .milliseconds(300))
        let left = try await tab.webView.evaluateJavaScript("document.documentElement.dataset.answer ?? ''") as? String
        XCTAssertEqual(left, "")
        XCTAssertTrue(manager.buttons(for: tab).isEmpty)
        XCTAssertNil(ExtensionEventHost.index(of: tab.extensionTab))
        XCTAssertEqual(manager.window.tabs.count, 0)
        manager.update(id) { $0.allowIncognito = true }
        XCTAssertEqual(manager.buttons(for: tab).count, 1)
    }

    func testColours() {
        func hex(_ value: Any) -> String? { ExtensionBadgeColors.color(value).map(PageColor.hex) }
        XCTAssertEqual(hex([255, 0, 128, 255]), "FF0080")
        XCTAssertEqual(hex("#f08"), "FF0088")
        XCTAssertEqual(hex("#12345680"), "123456")
        XCTAssertEqual(hex("rgb(1, 2, 3)"), "010203")
        XCTAssertNil(hex("nonsense"))
    }

    // MARK: Helpers

    @discardableResult
    private func install(version: String = "1.0") async throws -> String {
        let file = try emptyFolder().appendingPathComponent("test.zip")
        try zip(Self.files(version: version)).write(to: file)
        try await manager.performInstall(.archive(file), confirm: false)
        return try XCTUnwrap(manager.records.first?.id)
    }

    private func show(_ tab: WebTab) {
        browser.select(tab)
        let view = tab.webView
        guard view.window !== window else { return }
        view.frame = window.bounds
        window.rootViewController?.view.addSubview(view)
    }

    /// What a script comes to, once it comes to something.
    private func text(_ script: String, in tab: WebTab) async throws -> String {
        var found = ""
        try await wait {
            found = (try? await tab.webView.evaluateJavaScript(script + " ?? ''") as? String) ?? ""
            return !found.isEmpty
        }
        return found
    }

    private func wait(seconds: Double = 15, for condition: () async throws -> Bool, line: UInt = #line) async throws {
        let end = Date(timeIntervalSinceNow: seconds)
        while Date() < end {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        for context in manager.contexts.values { print("extensions: errors", context.errors.map { ($0 as NSError).userInfo }) }
        XCTFail("Nothing came of it in \(seconds) seconds", line: line)
        throw CancellationError()
    }

    private func emptyFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("extension-test-\(UUID())/in", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private static func files(version: String) -> [String: String] {
        ["manifest.json": """
        { "manifest_version": 3, "name": "Test Extension", "version": "\(version)", "key": "test",
          "permissions": ["storage", "tabs", "management"], "host_permissions": ["http://127.0.0.1/*"],
          "action": { "default_popup": "popup.html" }, "options_ui": { "page": "options.html" },
          "background": { "service_worker": "background.js" },
          "content_scripts": [{ "matches": ["http://127.0.0.1/*"], "js": ["content.js"] }] }
        """,
         "lib.js": "self.libWord = 'kept';",
         "background.js": """
        importScripts('lib.js');
        self.addEventListener('install', event => event.waitUntil(self.skipWaiting()));
        const log = [];
        chrome.tabs.onCreated.addListener(() => log.push('created'));
        chrome.tabs.onRemoved.addListener(() => log.push('removed'));
        chrome.runtime.onMessage.addListener((message, sender, reply) => {
            (async () => {
                if (message.open) {
                    const tab = await chrome.tabs.create({ url: message.open, active: false });
                    setTimeout(() => chrome.tabs.remove(tab.id), 1000);
                    return reply({});
                }
                await chrome.storage.sync.set({ word: libWord });
                const synced = (await chrome.storage.sync.get('word')).word;
                chrome.action.setBadgeText({ text: '7' });
                chrome.action.setBadgeBackgroundColor({ color: '#ff0000' });
                const tabs = (await chrome.tabs.query({})).length;
                const self = (await chrome.management.getSelf()).name;
                let native = 'yes';
                try { await chrome.runtime.sendNativeMessage('com.example.app', {}); } catch { native = 'no'; }
                reply({ answer: { synced, tabs, self, native }, log: log.join(' ') || 'nothing' });
            })();
            return true;
        });
        """,
         "content.js": """
        chrome.runtime.sendMessage({ hello: 1 }, reply => {
            document.documentElement.dataset.log = reply.log;
            document.documentElement.dataset.answer = JSON.stringify(reply.answer);
        });
        window.addEventListener('message', event => { if (event.data.open) chrome.runtime.sendMessage(event.data); });
        """,
         "popup.html": "<!doctype html><p>Popup</p>",
         "options.html": "<!doctype html><body><script src=options.js></script>",
         "options.js": "chrome.management.getSelf().then(self => { document.body.dataset.ready = self.name; });"]
    }

    /// A ZIP of files as they are, uncompressed.
    private func zip(_ files: [String: String]) -> Data {
        var archive = Data(), list = Data()
        func bytes(_ values: [(Int, Int)]) -> Data {
            values.reduce(into: Data()) { data, value in for index in 0..<value.1 { data.append(UInt8(value.0 >> (8 * index) & 0xFF)) } }
        }
        for (path, text) in files {
            let name = Data(path.utf8), contents = Data(text.utf8), crc = Int(ZipArchive.crc32(contents)), offset = archive.count
            let shared = bytes([(20, 2), (0, 2), (0, 2), (0, 4), (crc, 4), (contents.count, 4), (contents.count, 4), (name.count, 2), (0, 2)])
            archive += bytes([(0x0403_4b50, 4)]) + shared + name + contents
            list += bytes([(0x0201_4b50, 4), (20, 2)]) + shared + bytes([(0, 2), (0, 2), (0, 2), (0, 4), (offset, 4)]) + name
        }
        let end = bytes([(0x0605_4b50, 4), (0, 4), (files.count, 2), (files.count, 2), (list.count, 4), (archive.count, 4), (0, 2)])
        return archive + list + end
    }
}

/// Answers every address on 127.0.0.1 with a small page.
final class TestServer {
    private let listener: NWListener

    static func start() async throws -> TestServer {
        let server = try TestServer()
        while server.listener.port?.rawValue ?? 0 == 0 { try await Task.sleep(for: .milliseconds(10)) }
        return server
    }

    private init() throws {
        listener = try NWListener(using: .tcp)
        listener.newConnectionHandler = { connection in
            connection.start(queue: .main)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { _, _, _, _ in
                let page = "<!doctype html><title>Page</title><meta name=viewport content='width=device-width'><p>Hello</p>"
                let answer = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: \(page.utf8.count)\r\nConnection: close\r\n\r\n\(page)"
                connection.send(content: Data(answer.utf8), completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        listener.start(queue: .main)
    }

    func url(_ path: String) -> URL { URL(string: "http://127.0.0.1:\(listener.port!.rawValue)\(path)")! }
    func stop() { listener.cancel() }
}
