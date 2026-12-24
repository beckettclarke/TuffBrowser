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
                     "js/a.js": "importScripts('../lib/c.js')", "lib/b.js": "", "lib/c.js": "self.importScripts('a.js')", "js/fetches.js": "self.onfetch = answer"]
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
        // One that answers its pages' requests can't from a page, and its pages have to know.
        XCTAssertNil(background["__tuff_fetches"])
        background = ["service_worker": "js/fetches.js"]
        XCTAssertTrue(ExtensionCompat.runWorkerInPage(&background, in: folder))
        XCTAssertEqual(background["__tuff_fetches"] as? Bool, true)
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

    // MARK: What Tuff answers itself

    /// The calls WebKit has nothing for, from a page of an extension's.
    func testAnswersWhatWebKitDoesNot() async throws {
        let page = try await page(permissions: ["storage", "bookmarks", "readingList", "tts", "fontSettings", "privacy", "idle", "search", "dns", "system.cpu",
                                                "system.memory", "power", "identity", "tabs", "contextMenus"])
        func check(_ script: String, _ expected: String, line: UInt = #line) async throws {
            let answer = try await page.webView.callAsyncJavaScript("try { return JSON.stringify(await (async () => { \(script) })()) } catch (e) { return 'failed: ' + e.message }",
                                                                    contentWorld: .page) as? String
            XCTAssertEqual(answer, expected, line: line)
        }
        try await check("return (await chrome.fontSettings.getFontList()).some(f => f.fontId === 'Helvetica')", "true")
        try await check("return (await chrome.fontSettings.getDefaultFontSize()).pixelSize", "16")
        try await check("return (await chrome.privacy.websites.referrersEnabled.get({})).value", "true")
        try await check("return await chrome.storage.managed.get('policy')", "{}")
        try await check("return await chrome.idle.queryState(60)", #""active""#)
        try await check("return (await browser.search.get())[0].searchUrl.includes('{searchTerms}')", "true")
        try await check("return (await browser.dns.resolve('localhost')).addresses.length > 0", "true")
        try await check("return (await chrome.system.cpu.getInfo()).numOfProcessors > 0", "true")
        try await check("return (await chrome.tts.getVoices()).length > 0", "true")
        try await check("await chrome.power.requestKeepAwake('display'); await chrome.power.releaseKeepAwake(); return 1", "1")
        try await check("return (await chrome.identity.getProfileUserInfo()).email", #""""#)
        try await check("""
            const made = await chrome.bookmarks.create({ title: 'Here', url: 'https://example.com/' });
            const found = await chrome.bookmarks.search('Here');
            await chrome.bookmarks.remove(made.id);
            return [found.length, (await chrome.bookmarks.search('Here')).length]
            """, "[1,0]")
        try await check("""
            await chrome.readingList.addEntry({ title: 'Later', url: 'https://example.com/later', hasBeenRead: false });
            const found = await chrome.readingList.query({ url: 'https://example.com/later' });
            await chrome.readingList.removeEntry({ url: 'https://example.com/later' });
            return found.map(entry => entry.title)
            """, #"["Later"]"#)
        try await check("chrome.contextMenus.create({ id: 'a', title: 'A', contexts: ['page', 'tab'] }); return 1", "1")
        // The one window there is stands in for others.
        try await check("""
            const before = (await chrome.tabs.query({})).length, gone = new Promise(resolve => chrome.windows.onRemoved.addListener(resolve));
            const made = await chrome.windows.create({ url: chrome.runtime.getURL('page.html') + '#popup', type: 'popup' });
            const after = (await chrome.tabs.query({})).length, focused = await chrome.windows.update(made.id, { focused: true });
            await chrome.windows.remove(made.id);
            return [made.tabs.length, made.type, after - before, focused.id === made.id, await gone === made.id, (await chrome.tabs.query({})).length - before]
            """, #"[1,"popup",1,true,true,0]"#)
        try await check("return await chrome.permissions.contains({ origins: ['http://127.0.0.1:8080/*'] })", "false")
        // Not without its permission.
        try await check("return await chrome.downloads.search({})", "failed: This extension does not have the downloads permission.")
    }

    /// Code an extension brings at run time, as Tampermonkey does, and what it says to the extension.
    func testUserScripts() async throws {
        let page = try await page(permissions: ["userScripts"], hosts: ["http://127.0.0.1/*"])
        let done = try await page.webView.callAsyncJavaScript("""
            chrome.runtime.onUserScriptMessage.addListener((message, sender, reply) => { reply('heard ' + message); });
            chrome.runtime.onUserScriptConnect.addListener((port) => port.onMessage.addListener((message) => port.postMessage(port.name + ' ' + message)));
            await chrome.userScripts.configureWorld({ messaging: true });
            await chrome.userScripts.register([
                { id: 'one', matches: ['http://127.0.0.1/*'], excludeMatches: ['http://127.0.0.1/not*'], js: [{ code: `
                    document.documentElement.dataset.world = typeof window.pageWord;
                    chrome.runtime.onMessage.addListener(() => {});
                    const port = chrome.runtime.connect({ name: 'port' }), said = [];
                    port.onMessage.addListener(message => { said.push(message); document.documentElement.dataset.port = said.join(); });
                    port.postMessage(1);
                    port.postMessage(2);
                    chrome.runtime.sendMessage('hello').then(answer => { document.documentElement.dataset.heard = answer; });` }] },
                { id: 'two', matches: ['*://*/*'], world: 'MAIN', runAt: 'document_start', js: [{ code: 'window.pageWord = "main"' }] },
            ]);
            return (await chrome.userScripts.getScripts()).map(script => script.id).join()
            """, contentWorld: .page) as? String
        XCTAssertEqual(done, "one,two")
        let tab = browser.newTab(url: server.url("/page"))
        show(tab)
        let heard = try await text("document.documentElement.dataset.heard", in: tab)
        XCTAssertEqual(heard, "heard hello")
        try await wait { try await tab.webView.evaluateJavaScript("document.documentElement.dataset.port") as? String == "port 1,port 2" }
        let worlds = try await text("window.pageWord + ' ' + document.documentElement.dataset.world", in: tab)
        XCTAssertEqual(worlds, "main undefined")

        let excluded = browser.newTab(url: server.url("/not"))
        show(excluded)
        _ = try await text("window.pageWord", in: excluded)
        try await Task.sleep(for: .milliseconds(300))
        let world = try await excluded.webView.evaluateJavaScript("document.documentElement.dataset.world ?? 'none'") as? String
        XCTAssertEqual(world, "none")

        _ = try await page.webView.callAsyncJavaScript("await chrome.userScripts.unregister()", contentWorld: .page)
        tab.load(server.url("/again"))
        try await wait { tab.webView.url?.path() == "/again" && !tab.webView.isLoading }
        let gone = try await tab.webView.evaluateJavaScript("typeof window.pageWord") as? String
        XCTAssertEqual(gone, "undefined")
    }

    /// A worker, run as a page, talks to the extension's other pages as a real one does.
    func testWorkersTalkToPages() async throws {
        let id = try await install(["manifest.json": """
            { "manifest_version": 3, "name": "Talker", "version": "1.0", "key": "talker", "permissions": ["storage"], "options_ui": { "page": "page.html" },
              "background": { "service_worker": "worker.js" } }
            """, "worker.js": """
            self.addEventListener('message', async event => {
                const page = (await clients.matchAll()).find(client => client.url.endsWith('/page.html'));
                const { port1, port2 } = new MessageChannel();
                port1.onmessage = answer => event.ports[0].postMessage(event.data + ' ' + answer.data);
                page.postMessage('are you there?', [port2]);
            });
            """, "page.html": "<!doctype html><script src=page.js></script><body data-ready=yes>", "page.js": """
            navigator.serviceWorker.onmessage = event => event.ports[0].postMessage(event.data === 'are you there?' ? 'yes' : 'no');
            """])
        let tab = browser.newTab(url: try XCTUnwrap(manager.optionsPage(id: id)))
        show(tab)
        _ = try await text("document.body.dataset.ready", in: tab)
        let answer = try await tab.webView.callAsyncJavaScript("""
            const { port1, port2 } = new MessageChannel();
            const answer = new Promise(done => { port1.onmessage = event => done(event.data) });
            await new Promise(done => setTimeout(done, 1000));
            navigator.serviceWorker.controller.postMessage('page?', [port2]);
            return await Promise.race([answer, new Promise(done => setTimeout(done, 5000, 'nothing'))]);
            """, contentWorld: .page) as? String
        XCTAssertEqual(answer, "page? yes")
    }

    func testMenus() async throws {
        let id = try await install(["manifest.json": """
            { "manifest_version": 3, "name": "Menus", "version": "1.0", "key": "menus", "permissions": ["contextMenus", "storage"], "action": {}, "host_permissions": ["http://127.0.0.1/*"],
              "options_ui": { "page": "page.html" }, "background": { "scripts": ["background.js"] } }
            """, "page.html": "<!doctype html><body>", "background.js": """
            chrome.contextMenus.onClicked.addListener((info, tab) => {
              chrome.storage.local.set({ clicked: [info.menuItemId, info.linkUrl, info.selectionText, info.checked, new URL(tab.url).pathname].join(' ') });
            });
            chrome.runtime.onInstalled.addListener(() => {
              chrome.contextMenus.create({ id: 'link', title: 'Open && keep', contexts: ['link'], targetUrlPatterns: ['*://example.com/*'] });
              chrome.contextMenus.create({ id: 'text', title: 'Look up “%s”', contexts: ['selection'] });
              chrome.contextMenus.create({ id: 'more', title: 'More', contexts: ['page', 'selection'] });
              chrome.contextMenus.create({ id: 'tick', parentId: 'more', title: 'Tick', type: 'checkbox', contexts: ['page'] });
              chrome.contextMenus.create({ id: 'gone', title: 'Gone', contexts: ['page'] });
              chrome.contextMenus.update('tick', { title: 'Tick me' });
              chrome.contextMenus.remove('gone');
            });
            """])
        let menus = ExtensionMenus.shared, tab = browser.newTab(url: server.url("/page"))
        show(tab)
        try await wait { menus.items(of: id).count == 4 && menus.items(of: id).last?.title == "Tick me" && tab.url?.path() == "/page" && !tab.isLoading }
        func titles(_ elements: [UIMenuElement]) -> [String] { elements.map(\.title) }
        XCTAssertEqual(titles(menus.elements(for: .init(context: "link", link: URL(string: "https://example.com/a")), in: tab)), ["Open & keep"])
        XCTAssertEqual(titles(menus.elements(for: .init(context: "link", link: URL(string: "https://example.org/a")), in: tab)), [])
        let text = menus.elements(for: .init(context: "selection", text: "word"), in: tab)
        XCTAssertEqual(titles(text), ["Menus"])
        XCTAssertEqual(titles((text.first as? UIMenu)?.children ?? []), ["Look up “word”", "More"])
        let page = menus.elements(of: id, for: .init(context: "page"), in: tab)
        XCTAssertEqual(titles(page), ["More"])
        let tick = try XCTUnwrap((page.first as? UIMenu)?.children.first as? UIAction)
        XCTAssertEqual(tick.state, .off)
        tick.performWithSender(nil, target: nil)
        XCTAssertTrue(menus.items(of: id).last?.checked == true)
        let options = browser.newTab(url: try XCTUnwrap(manager.optionsPage(id: id)))
        show(options)
        let clicked = try await stored("clicked", in: options)
        XCTAssertEqual(clicked, "tick   true /page")
    }

    func testCommands() async throws {
        let id = try await install(["manifest.json": """
            { "manifest_version": 3, "name": "Keys", "version": "1.0", "key": "keys", "permissions": ["storage"], "options_ui": { "page": "page.html" },
              "commands": { "mine": { "suggested_key": { "default": "Ctrl+Shift+7", "mac": "Command+Shift+7" }, "description": "Do it" },
                            "same": { "suggested_key": { "default": "Ctrl+T", "mac": "Command+T" }, "description": "Clash" } },
              "background": { "scripts": ["background.js"] } }
            """, "page.html": "<!doctype html><body>", "background.js": "chrome.commands.onCommand.addListener((name) => chrome.storage.local.set({ name }));"])
        let menu = try XCTUnwrap(manager.commandMenus(taken: [["t", "\(UIKeyModifierFlags.command.rawValue)"]], action: #selector(AppDelegate.runExtensionCommand)).first)
        let commands = menu.children.compactMap { $0 as? UICommand }
        XCTAssertEqual(Set(commands.map(\.title)), ["Do it", "Clash"])
        let mine = commands.first { $0.title == "Do it" } as? UIKeyCommand
        XCTAssertEqual(mine?.input, "7")
        XCTAssertEqual(mine?.modifierFlags, [.command, .shift])
        XCTAssertFalse(commands.first { $0.title == "Clash" } is UIKeyCommand)
        let options = browser.newTab(url: try XCTUnwrap(manager.optionsPage(id: id)))
        show(options)
        try await wait { options.webView.title != nil && !options.isLoading }
        manager.performCommand("mine", of: id)
        let name = try await stored("name", in: options)
        XCTAssertEqual(name, "mine")
    }

    /// A field with small text isn't zoomed to as the keyboard comes up.
    func testPagesDontZoom() async throws {
        for meta in ["", "<meta name=viewport content='width=device-width, initial-scale=1, maximum-scale=5'>"] {
            let id = try await install(["manifest.json": """
                { "manifest_version": 3, "name": "Fields", "version": "1.0", "key": "fields", "options_ui": { "page": "page.html" } }
                """, "page.html": "<!doctype html>\(meta)<title>Fields</title><body data-ready=yes><input style='font-size: 11px'>"])
            let tab = browser.newTab(url: try XCTUnwrap(manager.optionsPage(id: id)))
            show(tab)
            _ = try await text("document.body.dataset.ready", in: tab)
            let content = try await text("document.querySelector('meta[name=viewport]')?.content", in: tab)
            XCTAssertTrue(content.hasSuffix("maximum-scale=1"), content)
            XCTAssertFalse(content.contains("=5"), content)
            print("viewport:", content, try await text("innerWidth + ' ' + document.documentElement.clientWidth", in: tab))
            try await wait { tab.webView.scrollView.maximumZoomScale <= 1 }
            manager.uninstall(id: id)
        }
    }

    func testSidePanel() async throws {
        let id = try await install(["manifest.json": """
            { "manifest_version": 3, "name": "Paneled", "version": "1.0", "key": "paneled", "permissions": ["sidePanel"], "host_permissions": ["http://127.0.0.1/*"], "action": {},
              "side_panel": { "default_path": "panel.html" }, "background": { "scripts": ["background.js"] } }
            """, "background.js": """
            // Both kinds of icon at once: WebKit refuses, Chrome doesn't.
            chrome.action.setIcon({ path: 'icon.png', imageData: new ImageData(16, 16) }).then(() => chrome.sidePanel.setPanelBehavior({ openPanelOnActionClick: true }));
            """,
            "panel.html": "<!doctype html><title>Panel</title><body><script src=panel.js></script>", "other.html": "<!doctype html><title>Other</title>",
            "panel.js": """
            (async () => {
              const contexts = await chrome.runtime.getContexts({ contextTypes: ['SIDE_PANEL'] });
              const [tab] = await chrome.tabs.query({ active: true });
              const bad = await chrome.sidePanel.setOptions({ path: 'https://example.com/' }).catch(() => 'refused');
              document.title = [contexts.length, (await chrome.sidePanel.getOptions({ tabId: tab.id })).path, bad].join(' ');
              addEventListener('next', () => chrome.sidePanel.setOptions({ tabId: tab.id, path: 'other.html' }));
            })().catch((error) => { document.title = String(error); });
            """])
        let panel = ExtensionSidePanel.shared
        let tab = browser.newTab(url: server.url("/page")), second = browser.newTab(url: server.url("/other"))
        show(second)
        show(tab)
        try await wait { self.manager.record(id)?.sidePanel?.openOnActionClick == true }
        manager.performAction(id: id)
        XCTAssertEqual(panel.openID, id)
        try await wait { panel.page?.webView.title == "1 panel.html refused" }
        // Extensions take what isn't Chrome or Firefox for Safari, whose extensions come with an app they wait on.
        let agent = try await panel.page?.webView.evaluateJavaScript("navigator.userAgent") as? String
        XCTAssertTrue(agent?.contains(" Chrome/") == true, agent ?? "none")
        // One tab's own.
        _ = try await panel.page?.webView.evaluateJavaScript("dispatchEvent(new Event('next'))")
        try await wait { panel.page?.webView.title == "Other" }
        show(second)
        try await wait { panel.page?.webView.title == "1 panel.html refused" }
        manager.performAction(id: id)
        XCTAssertNil(panel.openID)
        XCTAssertNil(panel.page)
        // Settings opens over nothing.
        show(tab)
        manager.performAction(id: id)
        try await wait { panel.page != nil }
        browser.showsSettings = true
        XCTAssertNil(panel.page)
        browser.showsSettings = false
        manager.performAction(id: id)
        manager.setEnabled(false, id: id)
        XCTAssertNil(panel.page)
    }

    /// Messages from a page the extension names in `externally_connectable`.
    func testPagesItNamesTalkToAnExtension() async throws {
        let id = try await install(["manifest.json": """
            { "manifest_version": 3, "name": "Reachable", "version": "1.0", "key": "reachable", "permissions": ["storage"],
              "externally_connectable": { "matches": ["http://127.0.0.1/reach*"] }, "background": { "scripts": ["background.js"] } }
            """, "background.js": "chrome.runtime.onMessageExternal.addListener((message, sender, reply) => reply(message + ' from ' + new URL(sender.url).pathname));"])
        let tab = browser.newTab(url: server.url("/reach"))
        show(tab)
        try await wait { tab.webView.title == "Page" }
        let answer = try await tab.webView.callAsyncJavaScript("return await chrome.runtime.sendMessage(id, 'hello')", arguments: ["id": id], contentWorld: .page) as? String
        XCTAssertEqual(answer, "hello from /reach")
        tab.load(server.url("/elsewhere"))
        try await wait { tab.webView.url?.path() == "/elsewhere" && !tab.webView.isLoading }
        let none = try await tab.webView.evaluateJavaScript("typeof chrome") as? String
        XCTAssertEqual(none, "undefined")
    }

    /// A rule with an expression WebKit refuses, as Tampermonkey's for scripts to install.
    func testRedirectsPages() async throws {
        let page = try await page(permissions: ["declarativeNetRequest"], hosts: ["http://127.0.0.1/*"])
        let ids = try await page.webView.callAsyncJavaScript(#"""
            const condition = { regexFilter: '^(?:https?)://[^\\#\\?]+/[^\\#\\?]+\\.(?:user|tamper)\\.js[^/]*$', requestMethods: ['get'], resourceTypes: ['main_frame'] };
            await chrome.declarativeNetRequest.updateSessionRules({ addRules: [
                { id: 1, priority: 3, condition, action: { type: 'redirect', redirect: { regexSubstitution: chrome.runtime.getURL('page.html') + '#url=\\0' } } },
                { id: 2, condition: { urlFilter: '/blocked', resourceTypes: ['image'] }, action: { type: 'block' } }] });
            return (await chrome.declarativeNetRequest.getSessionRules()).map(rule => rule.id).sort().join()
            """#, contentWorld: .page) as? String
        XCTAssertEqual(ids, "1,2")
        let tab = browser.newTab(url: server.url("/some.user.js"))
        show(tab)
        try await wait { tab.url?.fragment() == "url=" + self.server.url("/some.user.js").absoluteString }
        XCTAssertEqual(tab.url?.path(), "/page.html")
        _ = try await page.webView.callAsyncJavaScript("await chrome.declarativeNetRequest.updateSessionRules({ removeRuleIds: [1] })", contentWorld: .page)
        let other = browser.newTab(url: server.url("/some.user.js"))
        show(other)
        try await wait { !other.webView.isLoading && other.webView.title == "Page" }
        XCTAssertEqual(other.url?.path(), "/some.user.js")

        // By what the page turns out to be, and for good.
        _ = try await page.webView.callAsyncJavaScript(#"""
            const condition = (values) => ({ regexFilter: '^.*\\.user\\.(?:css|less)$', resourceTypes: ['main_frame'], responseHeaders: [{ header: 'content-type', ...values }] });
            const action = { type: 'redirect', redirect: { regexSubstitution: chrome.runtime.getURL('page.html') + '#css=\\0' } };
            await chrome.declarativeNetRequest.updateDynamicRules({ addRules: [
                { id: 1, priority: 2, condition: condition({ values: ['text/*'], excludedValues: ['text/html*'] }), action: { type: 'redirect', redirect: { url: 'http://127.0.0.1/wrong' } } }] });
            await chrome.declarativeNetRequest.updateDynamicRules({ addRules: [{ id: 2, condition: condition({ values: ['text/*'] }), action }] });
            """#, contentWorld: .page)
        let style = browser.newTab(url: server.url("/some.user.css"))
        show(style)
        try await wait { style.url?.fragment() == "css=" + self.server.url("/some.user.css").absoluteString }
        let id = try XCTUnwrap(manager.records.last?.id)
        XCTAssertEqual(ExtensionPageRedirects().list(extensionID: id, dynamic: true).compactMap { $0["id"] as? Int }, [1, 2])
        manager.uninstall(id: id)
        XCTAssertTrue(ExtensionPageRedirects().list(extensionID: id, dynamic: true).isEmpty)
    }

    /// An extension changes what's Tuff's, and where pages come from; both go back when it's turned off.
    func testSettingsAndProxies() async throws {
        let page = try await page(permissions: ["privacy", "proxy", "webRequest", "webRequestAuthProvider"], hosts: ["<all_urls>"])
        let id = try XCTUnwrap(manager.records.last?.id), port = try XCTUnwrap(server.url("/").port)
        func run(_ script: String) async throws -> String? {
            try await page.webView.callAsyncJavaScript("try { \(script) } catch (e) { return 'failed: ' + e.message }", contentWorld: .page) as? String
        }
        func title(of address: String) async throws -> String? {
            let tab = browser.newTab(url: URL(string: address)!)
            show(tab)
            let began = Date()
            while Date().timeIntervalSince(began) < 6, tab.webView.title?.isEmpty != false { try await Task.sleep(for: .milliseconds(50)) }
            defer { browser.close(tab) }
            return tab.webView.title
        }
        AppSettings.shared.fillPasswords = true
        defer { AppSettings.shared.fillPasswords = true }
        let first = try await run("const s = chrome.privacy.services.passwordSavingEnabled; await s.set({ value: false }); return (await s.get({})).levelOfControl")
        XCTAssertEqual(first, "controlled_by_this_extension")
        XCTAssertFalse(AppSettings.shared.fillPasswords)

        // By a script, through Tuff's own relay.
        let script = try await run("""
            await chrome.proxy.settings.set({ value: { mode: 'pac_script', pacScript: { data: "function FindProxyForURL(url, host) { return host === 'nowhere.test' ? 'PROXY 127.0.0.1:\(port)' : 'DIRECT'; }" } } });
            return (await chrome.proxy.settings.get({})).value.mode
            """)
        XCTAssertEqual(script, "pac_script")
        let scripted = try await title(of: "http://nowhere.test/")
        XCTAssertEqual(scripted, "Page")

        // A server, whose password the extension knows.
        let server = try await run("""
            chrome.webRequest.onAuthRequired.addListener((details) => ({ authCredentials: details.isProxy ? { username: 'me', password: 'open' } : undefined }), { urls: ['<all_urls>'] }, ['blocking']);
            await chrome.proxy.settings.set({ value: { mode: 'fixed_servers', rules: { singleProxy: { scheme: 'http', host: '127.0.0.1', port: \(port) } } } });
            return 'set'
            """)
        XCTAssertEqual(server, "set")
        let served = try await title(of: "http://elsewhere.test/")
        XCTAssertEqual(served, "Page")
        let locked = try await title(of: "http://locked.test/")
        XCTAssertEqual(locked, "Page")

        manager.setEnabled(false, id: id)
        XCTAssertTrue(AppSettings.shared.fillPasswords)
        let gone = try await title(of: "http://nowhere.test/")
        XCTAssertNotEqual(gone, "Page")
    }

    func testDownloads() async throws {
        let page = try await page(permissions: ["downloads"])
        let address = server.url("/file").absoluteString
        let answer = try await page.webView.callAsyncJavaScript("""
            const ends = new Promise(done => chrome.downloads.onChanged.addListener(change => { if (change.state?.current === 'complete') done(change.id) }));
            await new Promise(done => setTimeout(done, 500));
            const id = await chrome.downloads.download({ url: address, filename: 'folder/Notes.html' });
            const ended = await Promise.race([ends, new Promise(done => setTimeout(done, 10000))]);
            const [item] = await chrome.downloads.search({ id });
            await chrome.downloads.removeFile(id);
            await chrome.downloads.erase({ id });
            return [ended === id, item.state, item.filename.split('/').pop(), item.bytesReceived > 0, (await chrome.downloads.search({ query: ['Notes'] })).length].join(' ')
            """, arguments: ["address": address], contentWorld: .page) as? String
        XCTAssertEqual(answer, "true complete Notes.html true 0")
        // What the extension made itself.
        let blob = try await page.webView.callAsyncJavaScript("""
            const id = await chrome.downloads.download({ url: URL.createObjectURL(new Blob(['made here'])), filename: 'Made.txt' });
            for (let i = 0; i < 50; i++) {
                const [item] = await chrome.downloads.search({ id });
                if (item.state !== 'in_progress') { const text = item.state + ' ' + item.bytesReceived; await chrome.downloads.removeFile(id); return text; }
                await new Promise(done => setTimeout(done, 100));
            }
            return 'never'
            """, contentWorld: .page) as? String
        XCTAssertEqual(blob, "complete 9")
    }

    // MARK: Helpers

    /// A page of a new extension with these permissions.
    private func page(permissions: [String], hosts: [String] = []) async throws -> WebTab {
        func list(_ names: [String]) -> String { names.map { "\"\($0)\"" }.joined(separator: ", ") }
        let id = try await install(["manifest.json": """
            { "manifest_version": 3, "name": "Caller", "version": "1.0", "key": "caller", "permissions": [\(list(permissions))], "host_permissions": [\(list(hosts))], "options_ui": { "page": "page.html" },
              "background": { "scripts": ["background.js"] } }
            """, "background.js": "", "page.html": "<!doctype html><title>Caller</title><body data-ready=yes>"])
        let tab = browser.newTab(url: try XCTUnwrap(manager.optionsPage(id: id)))
        show(tab)
        _ = try await text("document.body.dataset.ready", in: tab)
        return tab
    }

    @discardableResult
    private func install(version: String = "1.0") async throws -> String { try await install(Self.files(version: version)) }

    private func install(_ files: [String: String]) async throws -> String {
        let file = try emptyFolder().appendingPathComponent("test.zip")
        try zip(files).write(to: file)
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

    /// What an extension keeps under a name, once it does.
    private func stored(_ key: String, in page: WebTab) async throws -> String {
        var found: String?
        try await wait {
            found = try? await page.webView.callAsyncJavaScript("return (await chrome.storage.local.get(key))[key]", arguments: ["key": key], contentWorld: .page) as? String
            return found != nil
        }
        return found ?? ""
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
            Self.answer(connection)
        }
        listener.start(queue: .main)
    }

    /// As a proxy it's every site, `locked.test` with a password.
    private static func answer(_ connection: NWConnection) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, _ in
                let request = String(decoding: data ?? Data(), as: UTF8.self)
                if request.hasPrefix("CONNECT ") {
                    let password = Data("me:open".utf8).base64EncodedString()
                    if request.hasPrefix("CONNECT locked.test"), !request.contains(password) {
                        let refusal = "HTTP/1.1 407 Proxy Authentication Required\r\nProxy-Authenticate: Basic realm=\"Test\"\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                        connection.send(content: Data(refusal.utf8), completion: .contentProcessed { _ in connection.cancel() })
                    } else {
                        connection.send(content: Data("HTTP/1.1 200 Connected\r\n\r\n".utf8), completion: .contentProcessed { _ in answer(connection) })
                    }
                    return
                }
                let page = "<!doctype html><title>Page</title><meta name=viewport content='width=device-width'><p>Hello</p>"
                let answer = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: \(page.utf8.count)\r\nConnection: close\r\n\r\n\(page)"
                connection.send(content: Data(answer.utf8), completion: .contentProcessed { _ in connection.cancel() })
            }
    }

    func url(_ path: String) -> URL { URL(string: "http://127.0.0.1:\(listener.port!.rawValue)\(path)")! }
    func stop() { listener.cancel() }
}
