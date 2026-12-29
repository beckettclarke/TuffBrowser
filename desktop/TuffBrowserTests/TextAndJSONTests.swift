import Foundation
import Network
import WebKit
import XCTest
@testable import Tuff

final class TextAndJSONTests: XCTestCase {

    // MARK: - Size limits

    /// Past `maxSourceBytes` nothing is rendered; ⌘R on Markdown past `maxRenderBytes` builds the
    /// raw page rather than parsing it for an update; a small file updates in place.
    func testBigFilesAreNotRendered() {
        let url = URL(string: "https://example.com/notes.md")!
        let huge = Data(repeating: UInt8(ascii: "a"), count: RenderedFileKind.maxSourceBytes + 1)
        for kind in [RenderedFileKind.markdown, .json, .text] {
            guard case .plain(let data, let charset) = kind.render(huge, url: url, textEncodingName: nil, accentHex: "#000000", inPlace: true) else {
                return XCTFail("\(kind) rendered a file past the limit")
            }
            XCTAssertEqual(data.count, huge.count)
            XCTAssertEqual(charset, "utf-8")
        }
        XCTAssertEqual(RenderedFileKind.charset(of: Data([0xFF, 0xFE, 0x41, 0x00]), textEncodingName: nil), "utf-16le")
        XCTAssertEqual(RenderedFileKind.charset(of: huge, textEncodingName: "iso-8859-1"), "iso-8859-1")

        let big = String(repeating: "# a\n", count: MarkdownRenderer.maxRenderBytes / 4 + 1)
        XCTAssertNil(MarkdownRenderer.updatePayload(for: big, url: url))

        let small = Data("# Title\n\nHello".utf8)
        guard case .update(let payload, let page) = RenderedFileKind.markdown.render(small, url: url, textEncodingName: nil, accentHex: "#000000", inPlace: true) else {
            return XCTFail("a small file didn't update in place")
        }
        XCTAssertEqual(payload["title"] as? String, "Title")
        XCTAssertTrue(page().contains("Hello"))
        guard case .page = RenderedFileKind.markdown.render(small, url: url, textEncodingName: nil, accentHex: "#000000", inPlace: false) else {
            return XCTFail("a first load didn't build the page")
        }
    }

    /// JSON steps down by its cost in the page: tree, then Pretty, then its indented text in one
    /// block, then (past `maxRenderBytes`) WebKit's plain text. Lines carry their numbers, no CSS counter.
    func testJSONViewerStepsDownWithSize() {
        func array(_ count: Int) -> String { "[" + (0..<count).map(String.init).joined(separator: ",") + "]" }
        let tree = JSONRenderer.render(array(JSONRenderer.maxTreeNodes - 1))
        XCTAssertEqual(tree.defaultMode, "tree")
        XCTAssertFalse(tree.simplifiedLarge)
        let pretty = JSONRenderer.render(array(JSONRenderer.maxTreeNodes + 1))
        XCTAssertEqual(pretty.defaultMode, "pretty")
        XCTAssertTrue(pretty.prettyLinesHTML.hasPrefix("<span data-n=\"1\">"))
        let light = JSONRenderer.render(array(JSONRenderer.maxPrettyNodes + 1))
        XCTAssertEqual(light.defaultMode, "pretty")
        XCTAssertTrue(light.simplifiedLarge)
        XCTAssertTrue(light.prettyLinesHTML.hasPrefix("<div class=\"raw-plain\">[\n"))
        XCTAssertTrue(light.prettyText.hasPrefix("[\n"))
        // Valid, but past its size once indented: the text as it came.
        let wide = JSONRenderer.render("[" + String(repeating: "[[[[[[[[1]]]]]]]],", count: 40_000) + "1]")
        XCTAssertEqual(wide.defaultMode, "raw")
        XCTAssertFalse(wide.hasPretty)
        // Big and not valid: the text as it came.
        let broken = JSONRenderer.render("[" + String(repeating: " ", count: JSONRenderer.maxViewerBytes) + "}")
        XCTAssertEqual(broken.defaultMode, "raw")
        XCTAssertFalse(broken.valid)
        let manyLines = JSONRenderer.render("[\n" + String(repeating: "\n", count: JSONRenderer.maxRawLines) + "1]")
        XCTAssertTrue(manyLines.simplifiedLarge)
        let invalid = JSONRenderer.render("{\n\"a\": }")
        XCTAssertTrue(invalid.rawLinesHTML.contains("<span class=\"err-line\" data-n=\"2\">"))
        XCTAssertFalse(JSONRenderer.pageHTML(for: "[1]", url: URL(string: "https://example.com/a.json")!).contains("counter("))

        let url = URL(string: "https://example.com/a.json")!
        let big = Data(repeating: UInt8(ascii: " "), count: JSONRenderer.maxRenderBytes + 1)
        guard case .plain = RenderedFileKind.json.render(big, url: url, textEncodingName: nil, accentHex: "#000000", inPlace: false) else {
            return XCTFail("JSON past its own limit was rendered")
        }
        guard case .page = RenderedFileKind.text.render(big, url: url, textEncodingName: nil, accentHex: "#000000", inPlace: false) else {
            return XCTFail("text under the general limit wasn't rendered")
        }
    }

    // MARK: - Detection & Priority

    func testRenderedFileKindDetectionAndPriority() {
        // Local file URLs
        XCTAssertEqual(RenderedFileKind.of(localURL: URL(fileURLWithPath: "/tmp/readme.md")), .markdown)
        XCTAssertEqual(RenderedFileKind.of(localURL: URL(fileURLWithPath: "/tmp/package.json")), .json)
        XCTAssertEqual(RenderedFileKind.of(localURL: URL(fileURLWithPath: "/tmp/map.geojson")), .json)
        XCTAssertEqual(RenderedFileKind.of(localURL: URL(fileURLWithPath: "/tmp/notes.txt")), .text)
        XCTAssertEqual(RenderedFileKind.of(localURL: URL(fileURLWithPath: "/tmp/server.log")), .text)
        XCTAssertNil(RenderedFileKind.of(localURL: URL(fileURLWithPath: "/tmp/index.html")))

        // Remote text/plain priority: .md -> markdown, .json -> json, .txt / generic -> text
        let rawMD = HTTPURLResponse(
            url: URL(string: "https://raw.githubusercontent.com/u/r/main/README.md")!,
            statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "text/plain; charset=utf-8"]
        )!
        XCTAssertEqual(RenderedFileKind.of(response: rawMD), .markdown)

        let rawJSON = HTTPURLResponse(
            url: URL(string: "https://raw.githubusercontent.com/u/r/main/package.json")!,
            statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "text/plain; charset=utf-8"]
        )!
        XCTAssertEqual(RenderedFileKind.of(response: rawJSON), .json)

        let robotsTxt = HTTPURLResponse(
            url: URL(string: "https://example.com/robots.txt")!,
            statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "text/plain"]
        )!
        XCTAssertEqual(RenderedFileKind.of(response: robotsTxt), .text)

        // Explicit JSON & +json MIME types without .json path extension
        let apiJSON = HTTPURLResponse(
            url: URL(string: "https://api.example.com/v1/users")!,
            statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/vnd.api+json; charset=utf-8"]
        )!
        XCTAssertEqual(RenderedFileKind.of(response: apiJSON), .json)

        // HTML pages whose URLs end in .json or .txt must NEVER be hijacked
        let htmlJSON = HTTPURLResponse(
            url: URL(string: "https://github.com/u/r/blob/main/package.json")!,
            statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "text/html; charset=utf-8"]
        )!
        XCTAssertNil(RenderedFileKind.of(response: htmlJSON))

        let htmlTxt = HTTPURLResponse(
            url: URL(string: "https://github.com/u/r/blob/main/notes.txt")!,
            statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "text/html; charset=utf-8"]
        )!
        XCTAssertNil(RenderedFileKind.of(response: htmlTxt))

        // blob: URLs must NEVER be hijacked
        let blobJSON = URLResponse(
            url: URL(string: "blob:https://example.com/12345")!,
            mimeType: "application/json",
            expectedContentLength: 20,
            textEncodingName: nil
        )
        XCTAssertNil(RenderedFileKind.of(response: blobJSON))
    }

    /// Tabs draw their icons into a square, which stretched the ones that weren't.
    func testFileIconsAreSquare() {
        let icons = [RenderedFileKind.markdown, .json, .text, .mail].map(\.favicon) + [VideoFormat.favicon]
        for icon in icons {
            XCTAssertGreaterThan(icon.size.width, 0)
            XCTAssertEqual(icon.size.width, icon.size.height)
        }
    }

    // MARK: - TextRenderer Unit Tests

    func testTextRendererStatsLinkificationAndEscaping() {
        let input = "\u{FEFF}Hello <script>alert(1)</script>\r\nSee (https://example.com/a_(b)).\r\n"
        let url = URL(fileURLWithPath: "/tmp/notes.txt")
        let info = TextRenderer.inspect(input, sourceURL: url)
        XCTAssertEqual(info.filename, "notes.txt")
        XCTAssertEqual(info.lineCount, 3)

        let linked = TextRenderer.linkifyAndEscape("Visit (https://example.com/a_(b)).")
        XCTAssertTrue(linked.contains("<a href=\"https://example.com/a_(b)\">https://example.com/a_(b)</a>)."))

        let html = TextRenderer.pageHTML(for: input, url: url)
        XCTAssertTrue(html.contains("&lt;script&gt;alert(1)&lt;/script&gt;"))
        XCTAssertTrue(html.contains("\\u003c\\/script\\u003e"))
        XCTAssertTrue(html.contains("script-src 'nonce-"))
    }

    /// Line numbers are written into each line, not counted by CSS: WebKit's counters made a
    /// long file's layout quadratic (40,000 lines took over a minute to show).
    func testLineNumbersAreAttributesNotCounters() {
        let text = "one\ntwo\nthree"
        let page = TextRenderer.pageHTML(for: text, url: URL(fileURLWithPath: "/tmp/a.txt"))
        XCTAssertTrue(page.contains("<span data-n=\"3\">three</span>"))
        let markdown = MarkdownRenderer.pageHTML(for: "# A\n\nb", url: URL(fileURLWithPath: "/tmp/a.md"))
        XCTAssertTrue(markdown.contains("<span data-n=\"3\">b</span>"))
        let source = SourcePage.html(for: nil, text: "<p>\n</p>")
        XCTAssertTrue(source.contains("<span data-n=\"2\">&lt;/p&gt;</span>"))
        for html in [page, markdown, source] {
            XCTAssertFalse(html.contains("counter("))
            XCTAssertTrue(html.contains("content: attr(data-n)"))
        }
    }

    // MARK: - JSONRenderer Parser & Rendering Tests

    func testJSONParserPreservesKeyOrderNumberPrecisionAndSurrogates() throws {
        let source = #"""
        {
          "zebra": 9007199254740993,
          "alpha": 1.00,
          "emoji": "\uD83D\uDE00",
          "flags": [true, false, null],
          "link": "https://example.com/docs",
          "badLink": "javascript:alert(1)"
        }
        """#
        let value = try JSONRenderer.parseValue(source).get()
        guard case .object(let pairs) = value else {
            XCTFail("Expected root object")
            return
        }
        XCTAssertEqual(pairs.map(\.key), ["zebra", "alpha", "emoji", "flags", "link", "badLink"])
        XCTAssertEqual(pairs[0].value, .number("9007199254740993"))
        XCTAssertEqual(pairs[1].value, .number("1.00"))
        XCTAssertEqual(pairs[2].value, .string("😀"))

        let doc = JSONRenderer.render(source, sourceURL: URL(fileURLWithPath: "/tmp/data.json"))
        XCTAssertTrue(doc.valid)
        XCTAssertEqual(doc.defaultMode, "tree")
        XCTAssertTrue(doc.treeHTML.contains("9007199254740993"))
        XCTAssertTrue(doc.treeHTML.contains("href=\"https://example.com/docs\""))
        XCTAssertFalse(doc.treeHTML.contains("href=\"javascript:"))
        XCTAssertTrue(doc.prettyText.contains("\"zebra\": 9007199254740993"))
    }

    func testJSONParserReportsLineAndColumnErrors() {
        let broken = "{\n  \"ok\": 1,\n  \"bad\": 01\n}"
        switch JSONRenderer.parseValue(broken) {
        case .success:
            XCTFail("Expected parse error for leading zero")
        case .failure(let err):
            XCTAssertEqual(err.line, 3)
            XCTAssertGreaterThan(err.column, 1)
        }

        let doc = JSONRenderer.render(broken, sourceURL: URL(fileURLWithPath: "/tmp/broken.json"))
        XCTAssertFalse(doc.valid)
        XCTAssertEqual(doc.defaultMode, "raw")
        XCTAssertEqual(doc.errorLine, 3)
        XCTAssertTrue(doc.rawLinesHTML.contains("class=\"err-line\""))
        XCTAssertTrue(doc.errorBannerText?.contains("Line 3") == true)
    }

    func testJSONSanitizesHTMLInKeysAndValues() {
        let xss = #"{"<img onerror=alert(1)>": "</script><script>evil()</script>"}"#
        let url = URL(string: "https://api.example/x.json")!
        let doc = JSONRenderer.render(xss, sourceURL: url)
        XCTAssertFalse(doc.treeHTML.contains("<img onerror="))
        XCTAssertFalse(doc.prettyLinesHTML.contains("<img onerror="))
        XCTAssertFalse(doc.rawLinesHTML.contains("<img onerror="))
        let page = JSONRenderer.pageHTML(for: xss, url: url)
        XCTAssertFalse(page.contains("<img onerror="))
        XCTAssertFalse(page.contains("<script>evil()"))
        XCTAssertTrue(page.contains("&lt;img onerror=alert(1)&gt;"))
        XCTAssertTrue(page.contains("\\u003c\\/script\\u003e"))
        XCTAssertTrue(page.contains("script-src 'nonce-"))
    }

    // MARK: - WebView Integration Tests

    @MainActor
    func testTabRendersLocalTextFileTogglesControlsAndReloadsInPlace() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tuff-txt-tab-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let file = dir.appendingPathComponent("notes.txt")
        try "Line one\nLine two https://example.com\nLine three\n".write(to: file, atomically: true, encoding: .utf8)

        let state = BrowserState.makeIncognito()
        let tab = state.newTab(url: file, select: true)
        defer { tab.tearDown() }

        let webView = tab.wake()
        try await waitUntil(timeout: 5) {
            tab.renderedFileKind == .text && tab.title == "notes.txt" && !webView.isLoading
        }

        let metrics = try await webView.evaluateJavaScript("""
        (() => {
          const spans = document.querySelectorAll('#txtPre > span');
          const r0 = spans[0].getBoundingClientRect();
          const r1 = spans[1].getBoundingClientRect();
          const link = document.querySelector('#txtPre a')?.getAttribute('href');
          return {
            gap: Math.abs(r1.top - r0.bottom),
            lineHeight: r0.height,
            bodyOverflow: getComputedStyle(document.body).overflowY,
            mainOverflow: getComputedStyle(document.getElementById('txtMain')).overflowY,
            link
          };
        })()
        """) as? [String: Any]
        XCTAssertEqual((metrics?["gap"] as? Double) ?? -1, 0, accuracy: 0.5)
        XCTAssertLessThan((metrics?["lineHeight"] as? Double) ?? 999, 25)
        XCTAssertEqual(metrics?["bodyOverflow"] as? String, "hidden")
        XCTAssertEqual(metrics?["mainOverflow"] as? String, "auto")
        XCTAssertEqual(metrics?["link"] as? String, "https://example.com")

        // Toggle Wrap & Lines
        _ = try await webView.evaluateJavaScript("document.getElementById('wrapBtn').click(); document.getElementById('linesBtn').click();")
        let wrapState = try await webView.evaluateJavaScript("document.documentElement.dataset.wrap + ':' + document.documentElement.dataset.lines") as? String
        XCTAssertEqual(wrapState, "off:off")

        // Reload in place after modifying disk file
        let historyBefore = webView.backForwardList.backList.count
        try "Updated line\n".write(to: file, atomically: true, encoding: .utf8)
        tab.reload()
        try await waitUntil(timeout: 5) {
            let text = try? await webView.evaluateJavaScript("document.querySelector('#txtPre > span')?.textContent") as? String
            return text == "Updated line"
        }
        XCTAssertEqual(webView.backForwardList.backList.count, historyBefore)
    }

    @MainActor
    func testTabRendersLocalJSONTreeFilterModesAndInvalidReload() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tuff-json-tab-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let file = dir.appendingPathComponent("config.json")
        try #"{"app":"Tuff","nested":{"port":8080,"enabled":true},"tags":["fast","clean"]}"#.write(to: file, atomically: true, encoding: .utf8)

        let state = BrowserState.makeIncognito()
        let tab = state.newTab(url: file, select: true)
        defer { tab.tearDown() }

        let webView = tab.wake()
        try await waitUntil(timeout: 5) {
            tab.renderedFileKind == .json && tab.title == "config.json" && !webView.isLoading
        }

        // Verify tree mode, collapse/expand, and fixed title bar
        let initial = try await webView.evaluateJavaScript("""
        (() => {
          const mode = document.documentElement.dataset.mode;
          const nested = document.querySelector('.j-branch[data-k="nested"]');
          nested.querySelector(':scope > .j-row > .j-tog').click();
          const collapsedAfterClick = nested.classList.contains('collapsed');
          nested.querySelector(':scope > .j-row > .j-sum').click();
          const expandedAfterSummaryClick = !nested.classList.contains('collapsed');
          return {
            mode,
            collapsedAfterClick,
            expandedAfterSummaryClick,
            bodyOverflow: getComputedStyle(document.body).overflowY,
            mainOverflow: getComputedStyle(document.getElementById('jMain')).overflowY
          };
        })()
        """) as? [String: Any]
        XCTAssertEqual(initial?["mode"] as? String, "tree")
        XCTAssertEqual(initial?["collapsedAfterClick"] as? Bool, true)
        XCTAssertEqual(initial?["expandedAfterSummaryClick"] as? Bool, true)
        XCTAssertEqual(initial?["bodyOverflow"] as? String, "hidden")
        XCTAssertEqual(initial?["mainOverflow"] as? String, "auto")

        // Filter for "8080" -> matches nested.port and hides unrelated siblings
        _ = try await webView.evaluateJavaScript("""
        (() => {
          const input = document.getElementById('filterInput');
          input.value = '8080';
          input.dispatchEvent(new Event('input'));
        })()
        """)
        try await waitUntil(timeout: 2) {
            let count = try? await webView.evaluateJavaScript("document.getElementById('filterCount').textContent") as? String
            return count == "1"
        }
        let appHidden = try await webView.evaluateJavaScript("document.querySelector('.j-item[data-k=\"app\"]').classList.contains('j-hide')") as? Bool
        XCTAssertEqual(appHidden, true)

        // Switch to Pretty and verify zero inter-line gap
        _ = try await webView.evaluateJavaScript("document.getElementById('modePretty').click()")
        let prettyGap = try await webView.evaluateJavaScript("""
        (() => {
          const spans = document.querySelectorAll('#prettyPre > span');
          return Math.abs(spans[1].getBoundingClientRect().top - spans[0].getBoundingClientRect().bottom);
        })()
        """) as? Double
        XCTAssertEqual(prettyGap ?? -1, 0, accuracy: 0.5)

        // Overwrite with invalid JSON and reload in place -> falls back to raw + error banner
        try "{\n  \"broken\": \n}".write(to: file, atomically: true, encoding: .utf8)
        tab.reload()
        try await waitUntil(timeout: 5) {
            let mode = try? await webView.evaluateJavaScript("document.documentElement.dataset.mode") as? String
            let valid = try? await webView.evaluateJavaScript("document.documentElement.dataset.valid") as? String
            return mode == "raw" && valid == "false"
        }
        let bannerText = try await webView.evaluateJavaScript("document.getElementById('banner').textContent") as? String
        XCTAssertTrue(bannerText?.contains("Invalid JSON") == true)
    }

    @MainActor
    func testTabRendersRemoteHTTPJSONAndPlainText() async throws {
        let jsonServer = try LocalLoopbackServer(body: #"{"ok":true,"count":42}"#, contentType: "application/json; charset=utf-8")
        defer { jsonServer.stop() }
        let txtServer = try LocalLoopbackServer(body: "User-agent: *\nDisallow:\n", contentType: "text/plain; charset=utf-8")
        defer { txtServer.stop() }

        let state = BrowserState.makeIncognito()

        let jsonTab = state.newTab(url: URL(string: "http://127.0.0.1:\(jsonServer.port)/api/status")!, select: true)
        defer { jsonTab.tearDown() }
        let jsonWeb = jsonTab.wake()
        try await waitUntil(timeout: 5) {
            jsonTab.renderedFileKind == .json && !jsonWeb.isLoading
        }
        let countText = try await jsonWeb.evaluateJavaScript("document.querySelector('.j-item[data-k=\"count\"] .j-num')?.textContent") as? String
        XCTAssertEqual(countText, "42")

        let txtTab = state.newTab(url: URL(string: "http://127.0.0.1:\(txtServer.port)/robots.txt")!, select: true)
        defer { txtTab.tearDown() }
        let txtWeb = txtTab.wake()
        try await waitUntil(timeout: 5) {
            txtTab.renderedFileKind == .text && !txtWeb.isLoading
        }
        let firstLine = try await txtWeb.evaluateJavaScript("document.querySelector('#txtPre > span')?.textContent") as? String
        XCTAssertEqual(firstLine, "User-agent: *")
    }

    @MainActor
    private func waitUntil(timeout: TimeInterval, condition: @escaping () async -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return }
            try await Task.sleep(nanoseconds: 40_000_000)
        }
        XCTFail("Timed out waiting for condition")
    }
}

private final class LocalLoopbackServer {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "tuff.test.loopback")
    let port: UInt16

    init(body: String, contentType: String) throws {
        let listener = try NWListener(using: .tcp, on: .any)
        self.listener = listener
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.signal() }
        }
        let bodyData = Data(body.utf8)
        let header = "HTTP/1.1 200 OK\r\nContent-Type: \(contentType)\r\nContent-Length: \(bodyData.count)\r\nConnection: close\r\n\r\n"
        let response = Data(header.utf8) + bodyData

        let queue = self.queue
        listener.newConnectionHandler = { conn in
            conn.start(queue: queue)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { _, _, _, _ in
                conn.send(content: response, completion: .contentProcessed { _ in conn.cancel() })
            }
        }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 3) == .success, let port = listener.port?.rawValue else {
            listener.cancel()
            throw NSError(domain: "LocalLoopbackServer", code: 1)
        }
        self.port = port
    }

    func stop() { listener.cancel() }
}
