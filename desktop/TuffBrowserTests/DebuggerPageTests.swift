import Network
import WebKit
import XCTest
@testable import Tuff

/// What `ExtensionDebugger` does inside a page: files, frames, its console, tall pictures, waiting for it and the trace.
@MainActor
final class DebuggerPageTests: XCTestCase {
    private let tabID = 77
    private let owner = "page-test"
    private var browser: BrowserState!
    private var tab: Tab!
    private var events: [(String, [String: Any])] = []

    override func setUp() async throws {
        browser = BrowserState.makeIncognito()
        tab = browser.newTab(url: nil, select: false)
        events = []
        ExtensionDebugger.shared.testEventSink = { [weak self] _, method, params in self?.events.append((method, params)) }
    }

    override func tearDown() async throws {
        try? ExtensionDebugger.shared.detachForTesting(tabID: tabID, extensionID: owner)
        ExtensionDebugger.shared.testEventSink = nil
        tab.tearDown()
    }

    private func open(_ html: String) async throws {
        let webView = tab.wake()
        try ExtensionDebugger.shared.attachForTesting(tab: tab, tabID: tabID, extensionID: owner)
        webView.loadHTMLString(html, baseURL: URL(string: "http://example.test/"))
        for _ in 0..<200 {
            try await Task.sleep(nanoseconds: 20_000_000)
            if !webView.isLoading, webView.url?.host == "example.test" { return }
        }
        XCTFail("The page didn’t load")
    }

    @discardableResult
    private func cdp(_ method: String, _ params: [String: Any] = [:]) async throws -> [String: Any] {
        let value: Any? = try await withCheckedThrowingContinuation { continuation in
            do {
                try ExtensionDebugger.shared.sendCommandForTesting(
                    tabID: tabID, extensionID: owner, method: method, params: params,
                    finish: { continuation.resume(returning: $0) }, fail: { continuation.resume(throwing: $0) }
                )
            } catch { continuation.resume(throwing: error) }
        }
        return value as? [String: Any] ?? [:]
    }

    private func value(_ expression: String) async throws -> Any? {
        (try await cdp("Runtime.evaluate", ["expression": expression, "returnByValue": true])["result"] as? [String: Any])?["value"]
    }

    private func handle(_ expression: String, context: Int? = nil) async throws -> String? {
        var params: [String: Any] = ["expression": expression, "returnByValue": false]
        if let context { params["contextId"] = context }
        return (try await cdp("Runtime.evaluate", params)["result"] as? [String: Any])?["objectId"] as? String
    }

    private func file(_ name: String, _ text: String) throws -> String {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent(name)
        try Data(text.utf8).write(to: file)
        return file.path
    }

    func testFilesByPath() async throws {
        try await open("""
        <meta http-equiv="Content-Security-Policy" content="script-src 'unsafe-inline'"><input type=file id=f style="display:none"><input id=t>
        <script>log = []; for (const n of ['click', 'input', 'change']) f.addEventListener(n, async (e) => log.push(n + e.isTrusted + f.files.length + (await f.files[0].text())))</script>
        """)
        let path = try file("note.txt", "hello")
        let object = try await handle("document.getElementById('f')")
        XCTAssertNotNil(object)
        let node = try await cdp("DOM.requestNode", ["objectId": object ?? ""])["nodeId"] as? Int
        XCTAssertNotNil(node)
        try await cdp("DOM.setFileInputFiles", ["nodeId": node ?? 0, "files": [path]])
        try await Task.sleep(nanoseconds: 100_000_000)
        let log = try await value("log.join() + ' ' + f.files[0].name") as? String
        XCTAssertEqual(log, "inputtrue1hello,changetrue1hello note.txt", "Real files and events, and no click the page never got")

        for (params, message) in [
            (["nodeId": node ?? 0, "files": [path, path]], "Non-multiple"),
            (["nodeId": node ?? 0, "files": ["/nowhere/at/all"]], "File not found"),
            (["objectId": try await handle("t") ?? "", "files": [path]], "not a file input"),
        ] as [([String: Any], String)] {
            do {
                try await cdp("DOM.setFileInputFiles", params)
                XCTFail("Should be refused: \(message)")
            } catch { XCTAssertTrue(error.localizedDescription.contains(message), error.localizedDescription) }
        }
        try await cdp("DOM.setFileInputFiles", ["nodeId": node ?? 0, "files": [String]()])
        let left = try await value("f.files.length") as? Int
        XCTAssertEqual(left, 0)
        // A function runs even where the page forbids making code from text.
        let called = try await cdp("Runtime.callFunctionOn", ["functionDeclaration": "function (a) { return this.id + a }", "objectId": object ?? "", "arguments": [["value": "!"]]])
        XCTAssertEqual((called["result"] as? [String: Any])?["value"] as? String, "f!")
    }

    func testFilesInAnotherSitesFrame() async throws {
        try await open("""
        <input type=file id=f><iframe src="data:text/html,<input type=file id=f><script>f.onchange = () => parent.postMessage(f.files[0].name, '*')</script>"></iframe>
        <script>onmessage = (e) => { window.told = e.data }</script>
        """)
        let tree = try await cdp("Page.getFrameTree")["frameTree"] as? [String: Any]
        let children = tree?["childFrames"] as? [[String: Any]]
        let frame = children?.first?["frame"] as? [String: Any]
        XCTAssertEqual(children?.count, 1)
        XCTAssertTrue((frame?["url"] as? String)?.hasPrefix("data:text/html") == true)
        let world = try await cdp("Page.createIsolatedWorld", ["frameId": frame?["id"] as? String ?? "", "worldName": "up"])["executionContextId"] as? Int
        let object = try await handle("document.getElementById('f')", context: world)
        let node = try await cdp("DOM.requestNode", ["objectId": object ?? ""])["nodeId"] as? Int
        try await cdp("DOM.setFileInputFiles", ["nodeId": node ?? 0, "files": [try file("kid.txt", "x")]])
        try await Task.sleep(nanoseconds: 200_000_000)
        let told = try await value("window.told") as? String
        XCTAssertEqual(told, "kid.txt")
        let outside = try await value("f.files.length") as? Int
        XCTAssertEqual(outside, 0, "The page’s own input is left alone")
    }

    func testConsoleAndErrors() async throws {
        try await open("<p>page")
        try await cdp("Runtime.enable")
        _ = try await value("console.warn('careful', { a: 1 }); setTimeout(() => { throw new TypeError('oops') }); Promise.reject(new Error('late')); 1")
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(events.contains { $0.0 == "Runtime.executionContextCreated" })
        let call = events.first { $0.0 == "Runtime.consoleAPICalled" }?.1
        XCTAssertEqual(call?["type"] as? String, "warning")
        XCTAssertEqual((call?["args"] as? [[String: Any]])?.compactMap { $0["value"] as? String }, ["careful", "{\"a\":1}"])
        let thrown = events.filter { $0.0 == "Runtime.exceptionThrown" }.compactMap { (($0.1["exceptionDetails"] as? [String: Any])?["exception"] as? [String: Any])?["description"] as? String }
        XCTAssertTrue(thrown.contains { $0.contains("TypeError: oops") }, "\(thrown)")
        XCTAssertTrue(thrown.contains { $0.contains("late") }, "\(thrown)")
        try await cdp("Runtime.disable")
        events = []
        _ = try await value("console.log('quiet'); 1")
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(events.isEmpty)
        let clean = try await value("typeof window.__tuffConsoleOff") as? String
        XCTAssertEqual(clean, "undefined")
    }

    func testPictureOfTheWholePage() async throws {
        try await open("""
        <body style="margin:0"><div style="height:1000px;background:#0a0"></div><div id=v style="height:100vh;background:#00f"></div>
        <div style="height:1000px;background:#f00"></div>
        """)
        _ = try await value("scrollTo(0, 500); 1")
        let height = try await value("innerHeight") as? Double ?? 0
        let shot = try await cdp("Page.captureScreenshot", ["format": "png", "captureBeyondViewport": true])
        let picture = try XCTUnwrap((shot["data"] as? String).flatMap { Data(base64Encoded: $0) }.flatMap(NSBitmapImageRep.init(data:)))
        let whole = 2000 + height
        func colour(_ y: Double) -> [Int] {
            let colour = picture.colorAt(x: picture.pixelsWide / 3, y: Int(y / whole * Double(picture.pixelsHigh)))?.usingColorSpace(.sRGB)
            return [colour?.redComponent, colour?.greenComponent, colour?.blueComponent].map { ($0 ?? 0) > 0.55 ? 1 : 0 }
        }
        XCTAssertEqual([colour(400), colour(1000 + height / 2), colour(1000 + height + 500), colour(whole - 5)], [[0, 1, 0], [0, 0, 1], [1, 0, 0], [1, 0, 0]])
        let after = try await value("[scrollY, innerHeight, v.offsetHeight].join()") as? String
        XCTAssertEqual(after, "500,\(Int(height)),\(Int(height))", "The page is as it was")
        // Sections as tall as the window still follow its size.
        let webView = try XCTUnwrap(tab.webView)
        webView.setFrameSize(NSSize(width: webView.frame.width, height: height - 100))
        try await Task.sleep(nanoseconds: 200_000_000)
        let smaller = try await value("v.offsetHeight") as? Int
        XCTAssertEqual(smaller, Int(height) - 100)
    }

    func testWaitsForRequestsAndChanges() async throws {
        // Answers after 300 ms; "/never" doesn't.
        let server = try NWListener(using: .tcp, on: .any)
        server.newConnectionHandler = { connection in
            connection.start(queue: .main)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
                guard let data, !String(decoding: data, as: UTF8.self).hasPrefix("GET /never") else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    connection.send(content: Data("HTTP/1.1 200 OK\r\nAccess-Control-Allow-Origin: *\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok".utf8), completion: .idempotent)
                }
            }
        }
        server.start(queue: .main)
        defer { server.cancel() }
        for _ in 0..<50 where server.port?.rawValue ?? 0 == 0 { try await Task.sleep(nanoseconds: 10_000_000) }
        let base = "http://127.0.0.1:\(server.port?.rawValue ?? 0)"

        try await open("<p id=p>page")
        let idle = try await cdp("Tuff.waitForSettled", ["quiet": 50])
        XCTAssertEqual(idle["settled"] as? Bool, true)
        XCTAssertLessThan(idle["elapsed"] as? Double ?? 9999, 400)

        try await cdp("Tuff.startTrace", ["screenshots": false])
        try await cdp("Runtime.evaluate", ["expression": "fetch('\(base)/a').then(r => r.text()).then(t => setTimeout(() => { p.textContent = t }, 30)); 1", "returnByValue": true])
        let settled = try await cdp("Tuff.waitForSettled", ["quiet": 80, "timeout": 5000])
        XCTAssertEqual(settled["settled"] as? Bool, true)
        let text = try await value("p.textContent") as? String
        XCTAssertEqual(text, "ok", "Waited for the request and what the page did with it")
        let trace = try await cdp("Tuff.stopTrace")["events"] as? [[String: Any]] ?? []
        XCTAssertTrue(trace.contains { $0["kind"] as? String == "request" && ($0["name"] as? String)?.hasSuffix("/a") == true }, "\(trace)")
        XCTAssertTrue(trace.contains { $0["kind"] as? String == "settled" })

        _ = try await value("void fetch('\(base)/never')")
        let busy = try await cdp("Tuff.waitForSettled", ["quiet": 50, "timeout": 500])
        XCTAssertEqual(busy["settled"] as? Bool, false)
        XCTAssertEqual(busy["requests"] as? [String], ["\(base)/never"])
        let again = try await cdp("Tuff.waitForSettled", ["quiet": 50, "timeout": 3000])
        XCTAssertEqual(again["settled"] as? Bool, true, "It isn’t waited for twice")
    }

    // MARK: Keys

    private static let typingPage = """
    <input id=i><script>k=[];onkeydown=e=>k.push(e.key);onkeypress=e=>k.push('p')</script>
    """

    /// `rawKeyDown` types nothing, also in a field that has only just got the focus, and no key is lost when they come one after another.
    func testRawKeysTypeNothing() async throws {
        try await open(Self.typingPage)
        _ = try await cdp("Emulation.setFocusEmulationEnabled", ["enabled": true])
        for round in 0..<20 {
            _ = try await value("document.activeElement.blur(); k = []; i.value = ''; i.focus(); 1")
            for modifiers in [0, 1, 8, 0] {
                try await cdp("Input.dispatchKeyEvent", ["type": "rawKeyDown", "key": "x", "code": "KeyX", "modifiers": modifiers])
                try await cdp("Input.dispatchKeyEvent", ["type": "keyUp", "key": "x", "code": "KeyX", "modifiers": modifiers])
            }
            try await cdp("Input.dispatchKeyEvent", ["type": "char", "text": "z"])
            for type in ["keyDown", "keyUp"] { try await cdp("Input.dispatchKeyEvent", ["type": type, "key": "y", "code": "KeyY", "text": "y"]) }
            let seen = try await value("i.value + ' ' + k.join()") as? String
            XCTAssertEqual(seen, "zy x,x,x,x,y,p", "round \(round)")
        }
    }

    /// Sent without waiting for the answers, as some extensions do.
    func testKeysKeepTheirOrder() async throws {
        try await open(Self.typingPage)
        _ = try await cdp("Emulation.setFocusEmulationEnabled", ["enabled": true])
        _ = try await value("onkeyup = (e) => k.push('u' + e.key); i.focus(); 1")
        let answered = expectation(description: "answered")
        answered.expectedFulfillmentCount = 12
        for key in ["a", "b", "c"] {
            for params in [["type": "rawKeyDown", "key": key], ["type": "char", "text": key], ["type": "keyUp", "key": key], ["type": "char", "text": "."]] {
                try ExtensionDebugger.shared.sendCommandForTesting(
                    tabID: tabID, extensionID: owner, method: "Input.dispatchKeyEvent", params: params, finish: { _ in answered.fulfill() }, fail: { XCTFail("\($0)") }
                )
            }
        }
        await fulfillment(of: [answered], timeout: 5)
        let seen = try await value("i.value + ' ' + k.join()") as? String
        XCTAssertEqual(seen, "a.b.c. a,ua,b,ub,c,uc")
    }

    func testRawKeysTypeNothingInAFrame() async throws {
        let inner = Self.typingPage.replacingOccurrences(of: "\"", with: "&quot;")
        try await open("<iframe id=f srcdoc=\"\(inner)\"></iframe>")
        _ = try await cdp("Emulation.setFocusEmulationEnabled", ["enabled": true])
        for _ in 0..<100 {
            if try await value("!!f.contentDocument?.getElementById('i')") as? Bool == true { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        _ = try await value("f.contentDocument.getElementById('i').focus(); 1")
        try await cdp("Input.dispatchKeyEvent", ["type": "rawKeyDown", "key": "x", "code": "KeyX"])
        try await cdp("Input.dispatchKeyEvent", ["type": "char", "text": "z"])
        let seen = try await value("f.contentDocument.getElementById('i').value + ' ' + f.contentWindow.k.join()") as? String
        XCTAssertEqual(seen, "z x")
    }
}
