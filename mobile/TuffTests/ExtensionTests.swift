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
        let old = browser.allTabs
        for tab in old {
            tab.loadedWebView?.removeFromSuperview()
            tab.unload()
        }
        manager.tabsChanged(in: browser, from: old, to: [])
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

    /// What an agent does to a page, through the DevTools protocol: looks at it, clicks, types, and goes on to others.
    func testDebugsPages() async throws {
        let port = try XCTUnwrap(server.url("/").port)
        defer { TestServer.pages = [:] }
        TestServer.pages["/form"] = """
            <!doctype html><title>Form</title><meta name=viewport content='width=device-width'><style>body { margin: 0 } div, input, button, select, iframe { position: absolute; border: 0; padding: 0 }</style>
            <meta http-equiv=Content-Security-Policy content="script-src 'unsafe-inline'">
            <div id=mark style='position: fixed; left: 10px; top: 20px; width: 40px; height: 40px; background: #f00'></div>
            <form action=/sent onsubmit='log.push("submit " + who.value); event.preventDefault()'>
            <input id=who aria-label=Name style='left: 100px; top: 100px; width: 200px; height: 30px' onfocus='log.push("focus")' oninput='log.push("input")' onchange='log.push("change")'>
            <button id=go style='left: 100px; top: 150px; width: 100px; height: 30px'>Send</button></form>
            <input id=range type=range min=0 max=100 value=0 style='left: 100px; top: 200px; width: 200px; height: 20px'>
            <iframe src='http://localhost:\(port)/frame' style='left: 20px; top: 300px; width: 300px; height: 100px'></iframe>
            <a id=next href=/next style='position: absolute; left: 100px; top: 420px'>Next page</a>
            <p style='position: absolute; top: 2000px'>End</p>
            <script>var log = []; const kept = { deep: [1, 2, { three: 3 }] }; go.addEventListener('click', (e) => log.push('click ' + e.detail)); addEventListener('mousemove', () => { window.moved = true })</script>
            """
        TestServer.pages["/frame"] = "<!doctype html><title>Frame</title><body style='margin: 0'><input id=inner style='position: absolute; left: 0; top: 0; width: 200px; height: 40px'>"
        let agent = try await page(permissions: ["debugger", "tabs"], hosts: ["<all_urls>"])
        let tab = browser.newTab(url: server.url("/form"))
        show(tab)
        try await wait { !tab.isLoading && tab.title == "Form" }
        // Another is in front: the page works on where it is.
        show(agent)
        func run(_ script: String, line: UInt = #line) async throws -> Any? {
            let answer = try await agent.webView.callAsyncJavaScript("""
                window.target ||= { tabId: (await chrome.tabs.query({})).find((tab) => tab.url.endsWith('/form')).id };
                window.send ||= (method, params) => chrome.debugger.sendCommand(target, method, params);
                window.value ||= async (expression, more) => (await send('Runtime.evaluate', { expression, returnByValue: true, ...more })).result.value;
                window.click ||= async (x, y, clickCount = 1) => { for (const type of ['mousePressed', 'mouseReleased']) await send('Input.dispatchMouseEvent', { type, x, y, button: 'left', clickCount }); };
                window.type ||= async (text) => { for (const key of text) for (const type of ['keyDown', 'keyUp']) await send('Input.dispatchKeyEvent', { type, key, text: type === 'keyDown' ? key : undefined }); };
                window.press ||= async (key, modifiers = 0) => { for (const type of ['rawKeyDown', 'keyUp']) await send('Input.dispatchKeyEvent', { type, key, modifiers }); };
                try { \(script) } catch (e) { return 'failed: ' + e.message }
                """, contentWorld: .page)
            if let text = answer as? String, text.hasPrefix("failed") { print("debugger:", line, text) }
            return answer
        }
        func text(_ script: String, line: UInt = #line) async throws -> String { try await run(script, line: line).map { "\($0)" } ?? "" }
        func check(_ script: String, _ expected: String, line: UInt = #line) async throws {
            let found = try await text(script, line: line)
            XCTAssertEqual(found, expected, line: line)
        }

        try await check("await send('Page.enable')", "failed: Debugger is not attached to the tab with id: \(try await text("return target.tabId")).")
        try await check("window.events = []; chrome.debugger.onEvent.addListener((source, method, params) => events.push([method, params])); chrome.debugger.onDetach.addListener((source, reason) => { window.detached = reason }); await chrome.debugger.attach(target, '1.3'); return (await chrome.debugger.getTargets()).filter((t) => t.attached && t.tabId === target.tabId).length", "1")
        XCTAssertEqual(tab.debugger, "Caller")
        XCTAssertNotNil(tab.webView.window)
        try await check("await chrome.debugger.attach(target, '1.3')", "failed: Another debugger is already attached to the tab with id: \(try await text("return target.tabId")).")

        // It can tell the hold is its own, and let go of it to take it again.
        try await check("const mine = (await chrome.debugger.getTargets()).find((t) => t.tabId === target.tabId).extensionId === chrome.runtime.id; await chrome.debugger.detach(target); await chrome.debugger.attach(target, '1.3'); return mine", "1")

        // Values: by value, by handle, promises, statements, and what goes wrong.
        try await check("return await value('1 + 1')", "2")
        try await check("return JSON.stringify(await value('kept.deep'))", "[1,2,{\"three\":3}]")
        try await check("return await value('Promise.resolve(5)', { awaitPromise: true })", "5")
        try await check("return (await send('Runtime.evaluate', { expression: 'Promise.resolve(5)' })).result.subtype", "promise")
        try await check("return await value('var total = 0; for (const n of [1, 2]) total += n; total')", "3")
        try await check("return (await send('Runtime.evaluate', { expression: 'missing.thing' })).exceptionDetails.exception.className", "ReferenceError")
        try await check("const { result } = await send('Runtime.evaluate', { expression: 'document.querySelector(\"#who\")' }); return [result.subtype, result.description, (await send('Runtime.callFunctionOn', { objectId: result.objectId, functionDeclaration: 'function (word) { return this.id + word }', arguments: [{ value: '!' }], returnByValue: true })).result.value].join()", "node,input#who,who!")
        try await check("const { root } = await send('DOM.getDocument', {}); const { nodeId } = await send('DOM.querySelector', { nodeId: root.nodeId, selector: '#go' }); return JSON.stringify((await send('DOM.getBoxModel', { nodeId })).model.border)", "[100,150,200,150,200,180,100,180]")
        try await check("const { nodes } = await send('Accessibility.getFullAXTree', {}); return nodes.filter((n) => ['textbox', 'button', 'link', 'slider'].includes(n.role.value)).map((n) => n.role.value + ' ' + n.name.value).join()", "textbox Name,button Send,slider ,link Next page")

        // A picture as large as the page's pixels, with things where the page has them.
        let shot = try await run("""
            const { data } = await send('Page.captureScreenshot', { format: 'png' }), image = await createImageBitmap(await (await fetch('data:image/png;base64,' + data)).blob());
            const size = await value('[innerWidth, innerHeight, devicePixelRatio]'), canvas = new OffscreenCanvas(image.width, image.height), context = canvas.getContext('2d');
            context.drawImage(image, 0, 0);
            const at = (x, y) => context.getImageData(x * size[2], y * size[2], 1, 1).data[1] < 60;
            return [Math.abs(image.width - size[0] * size[2]) <= 1, Math.abs(image.height - size[1] * size[2]) <= 1, at(12, 22), at(48, 58), at(8, 18), at(52, 62)].join()
            """) as? String
        XCTAssertEqual(shot, "true,true,true,true,false,false")
        try await check("const { data } = await send('Page.captureScreenshot', { format: 'jpeg', captureBeyondViewport: true, clip: { x: 0, y: 0, width: 200, height: 2020, scale: 1 } }); const image = await createImageBitmap(await (await fetch('data:image/jpeg;base64,' + data)).blob()); return Math.round(image.height / image.width * 10)", "101")

        // Clicking, typing, and the keys that do things.
        try await check("await click(150, 115); await type('Hi yu'); await press('ArrowLeft'); await type('o'); return await value('who.value')", "Hi you")
        // A field an extension clicks doesn't call up the phone's keyboard, which would move the page.
        try await check("await click(5, 250); return await value('document.activeElement.localName')", "body")
        XCTAssertTrue(tab.webView.becomeFirstResponder())
        try await Task.sleep(for: .seconds(1.5))
        var keyboards = 0
        #if targetEnvironment(simulator)
        let watch = NotificationCenter.default.addObserver(forName: UIResponder.keyboardWillShowNotification, object: nil, queue: nil) { note in
            let height = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect)?.height ?? 0
            // iPadOS Simulator shows the ~55pt hardware-keyboard shortcut bar on focus, not the software keyboard.
            if height > 150 { keyboards += 1 }
        }
        #else
        let watch = NotificationCenter.default.addObserver(forName: Notification.Name("UITextInputResponderDidChangeNotification"), object: nil, queue: nil) { _ in keyboards += 1 }
        #endif
        try await check("await click(150, 115); return await value('document.activeElement.id')", "who")
        try await Task.sleep(for: .milliseconds(500))
        NotificationCenter.default.removeObserver(watch)
        XCTAssertEqual(keyboards, 0)
        window.endEditing(true)
        try await check("await send('Input.dispatchMouseEvent', { type: 'mouseMoved', x: 150, y: 116 }); await press('a', 2); await press('Backspace'); await send('Input.insertText', { text: 'Ada' }); return await value('who.value + \" \" + document.activeElement.id + \" \" + (log[0] === \"focus\") + moved')", "Ada who truetrue")
        try await check("await click(150, 115, 3); await type('Bo'); await value('log.length = 0'); await send('Input.dispatchKeyEvent', { type: 'keyDown', key: 'Enter', text: '\\r' }); return await value('log.join()')", "change,click 0,submit Bo")
        try await check("await value('log.length = 0'); await click(150, 165); return await value('log.join()')", "click 1,submit Bo")
        try await check("await click(200, 210); return Math.abs(await value('Number(range.value)') - 50) < 4", "1")
        // Sent past its end twice, WebKit has a page think it's further down than it is.
        try await check("for (let i = 0; i < 2; i++) { await value('scrollTo(0, 99999)'); await new Promise((r) => setTimeout(r, 400)); } const right = await value('scrollY <= document.documentElement.scrollHeight - innerHeight + 1'); await value('scrollTo(0, 0)'); return right", "1")
        // What captures the pointer goes on hearing of it off to the side, and gets the click.
        try await check("""
            await value(`(() => {
              const knob = document.createElement('div'); knob.id = 'knob'; knob.style.cssText = 'left: 20px; top: 460px; width: 30px; height: 30px; background: blue'; document.body.append(knob); window.heard = [];
              knob.onpointerdown = (e) => { knob.setPointerCapture(e.pointerId); heard.push('down ' + knob.hasPointerCapture(e.pointerId)); };
              for (const name of ['gotpointercapture', 'pointermove', 'pointerup', 'lostpointercapture', 'click']) knob.addEventListener(name, (e) => heard.push(name + (name === 'pointermove' ? ' ' + e.clientX : '')));
            })()`);
            const mouse = (type, x, y) => send('Input.dispatchMouseEvent', { type, x, y, button: 'left', buttons: type === 'mouseReleased' ? 0 : 1, clickCount: 1 });
            await mouse('mousePressed', 30, 470); await mouse('mouseMoved', 250, 480); await mouse('mouseReleased', 250, 480);
            const found = await value('heard.join() + "," + knob.hasPointerCapture(1)'); await value('knob.remove()'); return found
            """, "down true,gotpointercapture,pointermove 250,pointerup,lostpointercapture,click,false")
        try await check("await send('Input.dispatchMouseEvent', { type: 'mouseWheel', x: 200, y: 500, deltaX: 0, deltaY: 300 }); const y = await value('scrollY'); await value('scrollTo(0, 0)'); return y", "300")
        try await check("await click(150, 115); await click(5, 250); return await value('document.activeElement.localName')", "body")
        try await check("const { stream } = await send('Page.printToPDF', { transferMode: 'ReturnAsStream' }); return atob((await send('IO.read', { handle: stream, size: 4 })).data)", "%PDF")
        // In a frame of another site.
        try await check("await click(50, 320); await type('in'); const tree = (await send('Page.getFrameTree')).frameTree, frame = tree.childFrames[0].frame; const { executionContextId } = await send('Page.createIsolatedWorld', { frameId: frame.id, worldName: 'mine' }); return [await value('inner.value', { contextId: executionContextId }), frame.parentId === tree.frame.id].join()", "in,true")

        // Going on: events on the way, scripts ahead of the page's own, requests and the console.
        TestServer.pages["/next"] = "<!doctype html><title>Next</title><script>console.log('early', window.ahead, { a: 1 }); fetch('/data').then((r) => r.text()).then((t) => { document.title = t; setTimeout(() => { document.body.dataset.said = String(confirm('Sure?')); }, 50); })</script><body>"
        TestServer.pages["/data"] = "Fetched"
        try await check("await send('Page.enable'); await send('Page.setLifecycleEventsEnabled', { enabled: true }); await send('Runtime.enable'); await send('Network.enable'); await send('Page.addScriptToEvaluateOnNewDocument', { source: 'window.ahead = 7' }); await new Promise((r) => setTimeout(r, 400)); events.length = 0; await click(110, 428); return 'clicked'", "clicked")
        try await wait { try await text("return events.some((e) => e[0] === 'Page.javascriptDialogOpening') ? 'yes' : ''") == "yes" }
        try await check("await send('Page.handleJavaScriptDialog', { accept: true }); return await value('document.body.dataset.said')", "true")
        try await wait { try await text("return events.some((e) => e[0] === 'Page.loadEventFired') ? 'yes' : ''") == "yes" }
        let heard = try await text("""
            const find = (name, test = () => true) => (events.find((e) => e[0] === name && test(e[1])) || [])[1];
            const answer = find('Network.responseReceived', (p) => p.response.url.endsWith('/data')), said = find('Runtime.consoleAPICalled'), context = find('Runtime.executionContextCreated').context;
            const order = ['Runtime.executionContextsCleared', 'Page.frameNavigated', 'Runtime.executionContextCreated', 'Page.domContentEventFired', 'Page.loadEventFired'].map((name) => events.findIndex((e) => e[0] === name));
            return [order.every((at, i) => at >= 0 && (!i || at > order[i - 1])), said.args.map((a) => a.value ?? a.className).join('/'), said.executionContextId === context.id, answer.response.status,
              (await send('Network.getResponseBody', { requestId: answer.requestId })).body].join()
            """)
        XCTAssertEqual(heard, "true,early/7/Object,true,200,Fetched")

        // Its own requests can be answered for it.
        try await check("""
            await send('Fetch.enable', { patterns: [{ urlPattern: '*/data*' }] }); events.length = 0;
            const asked = value("fetch('/data?2').then((r) => r.text())", { awaitPromise: true });
            while (!events.some((e) => e[0] === 'Fetch.requestPaused')) await new Promise((r) => setTimeout(r, 20));
            await send('Fetch.fulfillRequest', { requestId: events.find((e) => e[0] === 'Fetch.requestPaused')[1].requestId, responseCode: 200, body: btoa('Made up') });
            return await asked
            """, "Made up")
        try await check("const { loaderId, errorText } = await send('Page.navigate', { url: '\(server.url("/form"))' }); return [!!loaderId, errorText, await value('document.title')].join()", "true,,Form")
        try await check("await send('Page.navigate', { url: 'file:///etc/passwd' })", #"failed: {"code":-32000,"message":"Cannot navigate to a file:// URL."}"#)
        try await check("await send('No.such')", #"failed: {"code":-32601,"message":"'No.such' wasn't found"}"#)

        // The user has the last word.
        ExtensionDebugger.shared.cancel(tab)
        XCTAssertNil(tab.debugger)
        try await wait { try await text("return window.detached ?? ''") == "canceled_by_user" }
        XCTAssertNil(tab.webView.window)
    }

    func testReopensClosedTabs() async throws {
        let one = browser.newTab(url: server.url("/one")), two = browser.newTab(url: server.url("/two"))
        show(one)
        try await wait { one.title == "Page" }
        let agent = try await page(permissions: ["sessions", "tabs", "system.display"], hosts: ["<all_urls>"])
        browser.close(one)
        browser.close(two)
        func run(_ script: String) async throws -> String? { try await agent.webView.callAsyncJavaScript(script, contentWorld: .page) as? String }
        let listed = try await run("return (await chrome.sessions.getRecentlyClosed()).slice(0, 2).map((s) => new URL(s.tab.url).pathname).join()")
        XCTAssertEqual(listed, "/two,/one")
        let back = try await run("""
            const [two, one] = await chrome.sessions.getRecentlyClosed();
            const restored = await chrome.sessions.restore(one.tab.sessionId);
            const left = (await chrome.sessions.getRecentlyClosed())[0].tab.sessionId === two.tab.sessionId;
            const none = await chrome.sessions.restore('nothing').catch(() => 'refused');
            return [new URL(restored.tab.url).pathname, left, none, (await chrome.system.display.getInfo())[0].bounds.width > 0].join();
            """)
        XCTAssertEqual(back, "/one,true,refused,true")
        XCTAssertEqual(browser.selectedTab?.url?.path(), "/one")
        show(try XCTUnwrap(browser.selectedTab))
        try await wait { self.browser.selectedTab?.loadedWebView.map { !$0.isLoading && $0.title == "Page" } == true }
        let shot = try await run("const tab = (await chrome.tabs.query({})).find((t) => t.url.endsWith('/one')); return (await chrome.tabs.captureTab(tab.id, { format: 'jpeg' })).slice(0, 22)")
        XCTAssertEqual(shot, "data:image/jpeg;base64")
        // Under Tuff's bars or not, a picture is of the page as it measures itself: where something is in one, it is in the page.
        let view = try XCTUnwrap(browser.selectedTab?.loadedWebView)
        view.obscuredContentInsets = UIEdgeInsets(top: 0, left: 0, bottom: 90, right: 0)
        try await wait { (try await view.evaluateJavaScript("innerHeight") as? Int ?? 0) <= Int(view.bounds.height) - 90 }
        _ = try await view.evaluateJavaScript("document.body.insertAdjacentHTML('beforeend', '<div style=\"position: absolute; left: 50px; top: 500px; width: 40px; height: 40px; background: #f00\"></div><p style=\"position: absolute; top: 3000px\">End</p>'); scrollTo(0, 200)")
        try await Task.sleep(for: .milliseconds(500))
        let width = try await view.evaluateJavaScript("innerWidth") as? Double ?? 0, height = try await view.evaluateJavaScript("innerHeight") as? Double ?? 0
        for call in ["captureVisibleTab({ format: 'png' })", "captureTab((await chrome.tabs.query({ active: true }))[0].id)"] {
            let seen = try await run("""
                const image = await createImageBitmap(await (await fetch(await chrome.tabs.\(call))).blob()), canvas = new OffscreenCanvas(image.width, image.height), context = canvas.getContext('2d');
                context.drawImage(image, 0, 0);
                const at = (x, y) => { const [r, g] = context.getImageData(x * image.width / \(width), y * image.height / \(height), 1, 1).data; return r > 200 && g < 80; };
                return [at(52, 302), at(88, 338), at(52, 296), at(52, 344)].join();
                """)
            XCTAssertEqual(seen, "true,true,false,false", call)
        }
    }

    func testGroupsTabs() async throws {
        let one = browser.newTab(url: server.url("/one")), two = browser.newTab(url: server.url("/two"))
        show(one)
        try await wait { one.title == "Page" }
        let agent = try await page(permissions: ["tabGroups", "tabs"], hosts: ["<all_urls>"])
        let answer = try await agent.webView.callAsyncJavaScript("""
            window.seen = [];
            for (const name of ['onCreated', 'onUpdated', 'onRemoved']) chrome.tabGroups[name].addListener((g) => seen.push(name + ' ' + g.title));
            const tabs = await chrome.tabs.query({}), id = (path) => tabs.find((t) => t.url.endsWith(path)).id;
            window.group = await chrome.tabs.group({ tabIds: id('/one') });
            const { title, color, windowId } = await chrome.tabGroups.update(group, { title: 'Work', color: 'cyan' });
            const bad = await chrome.tabGroups.update(group, { color: 'beige' }).catch((e) => 'refused');
            await chrome.tabs.group({ groupId: group, tabIds: [id('/two')] });
            const inside = (await chrome.tabs.query({ groupId: group })).length;
            await chrome.tabs.ungroup(id('/two'));
            return [title, color, windowId === tabs[0].windowId, bad, inside, (await chrome.tabs.get(id('/two'))).groupId, (await chrome.tabs.get(id('/one'))).groupId === group, (await chrome.tabGroups.query({ title: 'Wo*' })).length].join();
            """, contentWorld: .page) as? String
        XCTAssertEqual(answer, "Work,cyan,true,refused,2,-1,true,1")
        // What its page opens joins it; it goes with its last tab.
        _ = try await one.webView.evaluateJavaScript("window.open('/three'); 1")
        try await wait { (try? await agent.webView.callAsyncJavaScript("return (await chrome.tabs.query({ groupId: group })).length", contentWorld: .page) as? Int) == 2 }
        try await wait { self.browser.tabs.contains { $0.url?.path() == "/three" } }
        browser.tabs.filter { $0 === one || $0.url?.path() == "/three" }.forEach { browser.close($0) }
        try await wait { (try? await agent.webView.evaluateJavaScript("seen.join()") as? String) == "onCreated ,onUpdated Work,onRemoved Work" }
        _ = two
    }

    /// What WebKit's own `webNavigation` leaves out.
    func testTellsOfNavigation() async throws {
        defer { TestServer.pages = [:] }
        TestServer.pages["/app"] = "<!doctype html><title>App</title><script>history.replaceState(null, '', '/app?at=start')</script>"
        let listener = try await page(permissions: ["webNavigation", "tabs"], hosts: ["<all_urls>"])
        _ = try await listener.webView.callAsyncJavaScript("""
            window.seen = [];
            for (const name of ['onCommitted', 'onHistoryStateUpdated', 'onReferenceFragmentUpdated'])
              chrome.webNavigation[name].addListener((d) => { if (d.frameId === 0) seen.push([name.slice(2, 5), d.url.replace(/^.*?:\\d+/, ''), d.transitionType, d.transitionQualifiers.join(), d.tabId > 0].join(' ')); });
            chrome.webNavigation.onCreatedNavigationTarget.addListener((d) => seen.push(['Cre', d.url.replace(/^.*?:\\d+/, ''), d.tabId !== d.sourceTabId].join(' ')));
            """, contentWorld: .page)
        let tab = browser.newTab(url: server.url("/app"))
        show(tab)
        func expect(_ events: [String], line: UInt = #line) async throws {
            var found: [String] = []
            for _ in 0..<60 {
                found = try await listener.webView.evaluateJavaScript("seen") as? [String] ?? []
                if found.count >= events.count { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            try await Task.sleep(for: .milliseconds(400))
            found = try await listener.webView.evaluateJavaScript("seen.splice(0)") as? [String] ?? []
            XCTAssertEqual(found.sorted(), events.sorted(), line: line)
        }
        func run(_ script: String) async throws { _ = try await tab.webView.evaluateJavaScript(script + "; 1") }
        try await wait { tab.title == "App" && !tab.isLoading }
        try await expect(["Com /app link  true", "His /app?at=start link  true"])
        try await run("history.pushState(null, '', '/app/two')")
        try await expect(["His /app/two link  true"])
        try await run("location.hash = 'part'")
        try await expect(["Ref /app/two#part link  true"])
        tab.webView.goBack()
        try await expect(["Ref /app/two link forward_back true"])
        tab.webView.goBack()
        try await expect(["His /app?at=start link forward_back true"])
        tab.load(server.url("/other"))
        try await wait { tab.title == "Page" && !tab.isLoading }
        try await expect(["Com /other link  true"])
        try await run("window.open('/opened')")
        try await expect(["Cre /opened true", "Com /opened link  true"])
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

    /// A closed panel goes on as it was, and comes back so; with the setting off it ends.
    func testPanelsGoOnWhenClosed() async throws {
        defer { AppSettings.shared.panelsKeepWorking = true }
        let id = try await install(["manifest.json": """
            { "manifest_version": 3, "name": "Agent", "version": "1.0", "key": "agent", "permissions": ["sidePanel"], "action": {}, "side_panel": { "default_path": "panel.html" } }
            """, "panel.html": "<!doctype html><title>Panel</title><body><script src=panel.js></script>", "own.html": "<!doctype html><title>Own</title><body>",
            "panel.js": "window.count = 0; setInterval(() => { count += 1 }, 50); window.own = async () => { const [tab] = await chrome.tabs.query({ active: true }); await chrome.sidePanel.setOptions({ tabId: tab.id, path: 'own.html' }) }"])
        let panel = ExtensionSidePanel.shared
        let tab = browser.newTab(url: server.url("/page")), second = browser.newTab(url: server.url("/other"))
        show(tab)
        func count(_ page: SidePanelPage) async throws -> Int { try await page.webView.evaluateJavaScript("window.count ?? -1") as? Int ?? -1 }
        XCTAssertTrue(panel.open(id))
        let page = try XCTUnwrap(panel.page)
        try await wait { try await count(page) > 2 }
        panel.close()
        XCTAssertNil(panel.page)
        XCTAssertEqual(panel.pages(of: id).count, 1)
        try await wait { page.webView.superview === self.window.rootViewController?.view }
        let before = try await count(page)
        try await Task.sleep(for: .seconds(2))
        let after = try await count(page)
        XCTAssertGreaterThan(after, before + 25)
        let state = try await page.webView.evaluateJavaScript("document.visibilityState") as? String
        XCTAssertEqual(state, "visible")
        // The same page again.
        panel.open(id)
        XCTAssertTrue(panel.page === page)
        XCTAssertTrue(page.webView.superview === page.view)
        let back = try await count(page)
        XCTAssertGreaterThanOrEqual(back, after)
        // One tab's own is another, and ends with the tab.
        _ = try await page.webView.callAsyncJavaScript("await own()", contentWorld: .page)
        try await wait { panel.page?.webView.title == "Own" }
        XCTAssertEqual(panel.pages(of: id).count, 2)
        show(second)
        XCTAssertTrue(panel.page === page)
        browser.close(tab)
        XCTAssertEqual(panel.pages(of: id).count, 1)
        panel.quit(id)
        XCTAssertTrue(panel.pages(of: id).isEmpty)
        // Turned off, a closed one ends.
        panel.open(id)
        AppSettings.shared.panelsKeepWorking = false
        panel.close()
        XCTAssertTrue(panel.pages(of: id).isEmpty)
        manager.uninstall(id: id)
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

    func testOptionalPermissionsPersistAcrossReloadUpdateAndRevoke() async throws {
        func archive(version: String, optionalPermissions: [String], optionalHosts: [String]) -> [String: String] {
            let perms = optionalPermissions.map { "\"\($0)\"" }.joined(separator: ", ")
            let hosts = optionalHosts.map { "\"\($0)\"" }.joined(separator: ", ")
            return [
                "manifest.json": """
                { "manifest_version": 3, "name": "Optional Mobile", "version": "\(version)", "key": "opt-mobile",
                  "permissions": ["storage"], "optional_permissions": [\(perms)], "optional_host_permissions": [\(hosts)],
                  "options_ui": { "page": "options.html" }, "background": { "scripts": ["background.js"] } }
                """,
                "background.js": "",
                "options.html": "<!doctype html><body data-ready=yes>",
            ]
        }

        func answerPrompt(_ allow: Bool, line: UInt = #line) async throws {
            try await wait(line: line) { PromptPresenter.current?.viewIfLoaded?.window != nil }
            PromptPresenter.current?.answer(allow)
            try await wait(line: line) { PromptPresenter.current == nil }
        }

        func openOptions(id: String) async throws -> WebTab {
            let tab = browser.newTab(url: try XCTUnwrap(manager.optionsPage(id: id)))
            show(tab)
            _ = try await text("document.body.dataset.ready", in: tab)
            return tab
        }

        func waitForReload(id: String, previous: WKWebExtensionContext, line: UInt = #line) async throws -> WKWebExtensionContext {
            try await wait(line: line) {
                guard let current = self.manager.contexts[id] else { return false }
                return current !== previous
            }
            return try XCTUnwrap(manager.contexts[id])
        }

        let id = try await install(archive(version: "1.0", optionalPermissions: ["tabs", "history", "bookmarks"], optionalHosts: ["https://*.example.com/*", "https://other.org/*"]))
        let ctx1 = try XCTUnwrap(manager.contexts[id])
        let apiPattern = try XCTUnwrap(WKWebExtension.MatchPattern(string: "https://api.example.com/*"))

        // Refuse saves nothing.
        let refusePerm = Task {
            await withCheckedContinuation { (cont: CheckedContinuation<Set<WKWebExtension.Permission>, Never>) in
                manager.webExtensionController(manager.controller, promptForPermissions: [.tabs], in: nil, for: ctx1) { allowed, _ in
                    cont.resume(returning: allowed)
                }
            }
        }
        try await answerPrompt(false)
        let refusedPerms = await refusePerm.value
        XCTAssertTrue(refusedPerms.isEmpty)
        XCTAssertNil(manager.record(id)?.optionalPermissions)

        let refuseNative = Task {
            await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                manager.requestNativePermissions(["history"], context: ctx1) { cont.resume(returning: $0) }
            }
        }
        try await answerPrompt(false)
        let refusedNative = await refuseNative.value
        XCTAssertFalse(refusedNative)
        XCTAssertNil(manager.record(id)?.optionalPermissions)

        let refuseHost = Task {
            await withCheckedContinuation { (cont: CheckedContinuation<Set<WKWebExtension.MatchPattern>, Never>) in
                manager.webExtensionController(manager.controller, promptForPermissionMatchPatterns: [apiPattern], in: nil, for: ctx1) { allowed, _ in
                    cont.resume(returning: allowed)
                }
            }
        }
        try await answerPrompt(false)
        let refusedHosts = await refuseHost.value
        XCTAssertTrue(refusedHosts.isEmpty)
        XCTAssertNil(manager.record(id)?.optionalHosts)

        // Allow saves WebKit permission, native permission, and optional host.
        let allowPerm = Task {
            await withCheckedContinuation { (cont: CheckedContinuation<Set<WKWebExtension.Permission>, Never>) in
                manager.webExtensionController(manager.controller, promptForPermissions: [.tabs], in: nil, for: ctx1) { allowed, _ in
                    for p in allowed { ctx1.setPermissionStatus(.grantedExplicitly, for: p) }
                    cont.resume(returning: allowed)
                }
            }
        }
        try await answerPrompt(true)
        let allowedPerms = await allowPerm.value
        XCTAssertEqual(allowedPerms, [.tabs])

        let allowNative = Task {
            await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                manager.requestNativePermissions(["history"], context: ctx1) { cont.resume(returning: $0) }
            }
        }
        try await answerPrompt(true)
        let allowedNative = await allowNative.value
        XCTAssertTrue(allowedNative)

        let allowHost = Task {
            await withCheckedContinuation { (cont: CheckedContinuation<Set<WKWebExtension.MatchPattern>, Never>) in
                manager.webExtensionController(manager.controller, promptForPermissionMatchPatterns: [apiPattern], in: nil, for: ctx1) { allowed, _ in
                    for p in allowed { ctx1.setPermissionStatus(.grantedExplicitly, for: p) }
                    cont.resume(returning: allowed)
                }
            }
        }
        try await answerPrompt(true)
        let allowedHosts = await allowHost.value
        XCTAssertEqual(allowedHosts, [apiPattern])

        XCTAssertEqual(manager.record(id)?.optionalPermissions, ["history", "tabs"])
        XCTAssertEqual(manager.record(id)?.optionalHosts, ["https://api.example.com/*"])

        // Reload restores allowed optional grants without prompting.
        manager.reload(id: id)
        let ctx2 = try await waitForReload(id: id, previous: ctx1)
        XCTAssertNil(PromptPresenter.current)
        XCTAssertTrue(ctx2.hasPermission(.tabs))
        XCTAssertTrue(ctx2.currentPermissions.contains(.init(rawValue: "history")))
        XCTAssertFalse(ctx2.currentPermissions.contains(.init(rawValue: "bookmarks")))
        XCTAssertTrue(ctx2.hasAccess(to: URL(string: "https://api.example.com/a")!))

        let optionsTab = try await openOptions(id: id)
        let contains = try await optionsTab.webView.callAsyncJavaScript("""
            return [
              await chrome.permissions.contains({ permissions: ['tabs'] }),
              await chrome.permissions.contains({ permissions: ['history'] }),
              await chrome.permissions.contains({ origins: ['https://api.example.com/*'] })
            ];
            """, contentWorld: .page) as? [Bool]
        XCTAssertEqual(contains, [true, true, true])

        // chrome.permissions.remove() forgets them across reload.
        let removed = try await optionsTab.webView.callAsyncJavaScript("""
            return [
              await chrome.permissions.remove({ permissions: ['tabs'] }),
              await chrome.permissions.remove({ permissions: ['history'] }),
              await chrome.permissions.remove({ origins: ['https://api.example.com/*'] })
            ];
            """, contentWorld: .page) as? [Bool]
        XCTAssertEqual(removed, [true, true, true])
        XCTAssertNil(manager.record(id)?.optionalPermissions)
        XCTAssertNil(manager.record(id)?.optionalHosts)

        manager.reload(id: id)
        let ctx3 = try await waitForReload(id: id, previous: ctx2)
        XCTAssertFalse(ctx3.hasPermission(.tabs))
        XCTAssertFalse(ctx3.currentPermissions.contains(.init(rawValue: "history")))
        XCTAssertFalse(ctx3.hasAccess(to: URL(string: "https://api.example.com/a")!))

        // Re-grant, then update to a manifest dropping `history` and `other.org`.
        manager.recordOptionalPermissions(["tabs", "history"], for: ctx3)
        manager.recordOptionalHosts([apiPattern], for: ctx3)
        _ = try await install(archive(version: "2.0", optionalPermissions: ["tabs"], optionalHosts: ["https://*.example.com/*"]))
        let ctx4 = try XCTUnwrap(manager.contexts[id])
        XCTAssertTrue(ctx4.hasPermission(.tabs))
        XCTAssertFalse(ctx4.currentPermissions.contains(.init(rawValue: "history")))
        XCTAssertTrue(ctx4.hasAccess(to: URL(string: "https://api.example.com/v2")!))
        XCTAssertEqual(manager.record(id)?.optionalPermissions, ["tabs"])

        // Switching off in Details page prevents restoring it.
        manager.changeAccess(id: id) {
            $0.deniedPermissions = ["tabs"]
            ExtensionManager.removeOptionalPermissions(["tabs"], from: &$0)
        }
        let ctx5 = try await waitForReload(id: id, previous: ctx4)
        XCTAssertFalse(ctx5.hasPermission(.tabs))
        XCTAssertEqual(ctx5.permissionStatus(for: .tabs), .deniedExplicitly)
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
        let id = try XCTUnwrap(manager.records.first?.id)
        if let context = manager.contexts[id], context.webExtension.hasBackgroundContent {
            try? await context.loadBackgroundContent()
        }
        return id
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
    /// Pages of a test's own, by path.
    nonisolated(unsafe) static var pages: [String: String] = [:]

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
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { (data: Data?, _, _, _) in
                let request = String(decoding: data ?? Data(), as: UTF8.self)
                if request.hasPrefix("CONNECT ") {
                    let password = Data("me:open".utf8).base64EncodedString()
                    if request.hasPrefix("CONNECT locked.test"), !request.contains(password) {
                        let refusal = "HTTP/1.1 407 Proxy Authentication Required\r\nProxy-Authenticate: Basic realm=\"Test\"\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                        connection.send(content: Data(refusal.utf8), completion: .contentProcessed { _ in connection.cancel() })
                    } else {
                        connection.send(content: Data("HTTP/1.1 200 Connected\r\n\r\n".utf8), completion: .contentProcessed { _ in Self.answer(connection) })
                    }
                    return
                }
                let path = request.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
                let page = pages[path] ?? "<!doctype html><title>Page</title><meta name=viewport content='width=device-width'><p>Hello</p>"
                let response = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: \(page.utf8.count)\r\nConnection: close\r\n\r\n\(page)"
                connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
            }
    }

    func url(_ path: String) -> URL { URL(string: "http://127.0.0.1:\(listener.port!.rawValue)\(path)")! }
    func stop() { listener.cancel() }
}
