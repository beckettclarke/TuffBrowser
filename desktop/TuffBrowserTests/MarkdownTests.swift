import Foundation
import Network
import WebKit
import XCTest
@testable import Tuff

final class MarkdownTests: XCTestCase {

    // MARK: - Response & URL detection

    func testMarkdownDetection() {
        let localMD = URL(fileURLWithPath: "/tmp/README.md")
        let localMarkdown = URL(fileURLWithPath: "/tmp/notes.markdown")
        let localHTML = URL(fileURLWithPath: "/tmp/index.html")
        XCTAssertTrue(MarkdownRenderer.isMarkdownURL(localMD))
        XCTAssertTrue(MarkdownRenderer.isMarkdownURL(localMarkdown))
        XCTAssertFalse(MarkdownRenderer.isMarkdownURL(localHTML))

        // Explicit text/markdown MIME type matches regardless of path extension.
        let mimeResp = HTTPURLResponse(
            url: URL(string: "https://example.com/raw/12345")!,
            statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "text/markdown; charset=utf-8"]
        )!
        XCTAssertTrue(MarkdownRenderer.isMarkdownResponse(mimeResp))

        // text/plain with .md URL (e.g. raw.githubusercontent.com) matches.
        let rawGithub = HTTPURLResponse(
            url: URL(string: "https://raw.githubusercontent.com/user/repo/main/README.md")!,
            statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "text/plain; charset=utf-8"]
        )!
        XCTAssertTrue(MarkdownRenderer.isMarkdownResponse(rawGithub))

        // text/plain with .txt does NOT match.
        let plainTxt = HTTPURLResponse(
            url: URL(string: "https://example.com/notes.txt")!,
            statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "text/plain"]
        )!
        XCTAssertFalse(MarkdownRenderer.isMarkdownResponse(plainTxt))

        // GitHub HTML page whose URL ends in .md must NEVER be hijacked.
        let githubHTML = HTTPURLResponse(
            url: URL(string: "https://github.com/beckettclarke/TuffBrowser/blob/main/README.md")!,
            statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "text/html; charset=utf-8"]
        )!
        XCTAssertFalse(MarkdownRenderer.isMarkdownResponse(githubHTML))

        // Local file:// .md matches even with generic MIME.
        let fileResp = URLResponse(
            url: localMD, mimeType: "application/octet-stream",
            expectedContentLength: 100, textEncodingName: nil
        )
        XCTAssertTrue(MarkdownRenderer.isMarkdownResponse(fileResp))
    }

    // MARK: - Block & Inline Parsing

    func testHeadingsAndTOCAndSlugs() {
        let md = """
        # Hello World
        ## Setup
        ### Setup
        Setext Heading
        --------------
        """
        let doc = MarkdownRenderer.parse(md)
        XCTAssertEqual(doc.title, "Hello World")
        XCTAssertEqual(doc.headings.map(\.id), ["hello-world", "setup", "setup-1", "setext-heading"])
        XCTAssertEqual(doc.headings.map(\.level), [1, 2, 3, 2])
        XCTAssertTrue(doc.bodyHTML.contains("<h1 id=\"hello-world\">"))
        XCTAssertTrue(doc.bodyHTML.contains("<h3 id=\"setup-1\">"))
    }

    func testFrontmatterTitleAndHorizontalRule() {
        let md = """
        ---
        title: Release Notes
        author: "Tuff Team"
        tags: [macOS, browser]
        ---

        # Heading

        ---

        Paragraph
        """
        let doc = MarkdownRenderer.parse(md)
        XCTAssertEqual(doc.title, "Release Notes")
        XCTAssertEqual(doc.frontmatter.count, 3)
        XCTAssertEqual(doc.frontmatter[2].value, "macOS, browser")
        XCTAssertTrue(doc.bodyHTML.contains("<hr>"))
        XCTAssertTrue(doc.bodyHTML.contains("<p>Paragraph</p>"))
    }

    func testInlineFormattingAndIntrawordUnderscores() {
        let md = "Use **bold**, *italic*, ***both***, ~~old~~, `code`, ``a `b` c``, and foo_bar_baz."
        let doc = MarkdownRenderer.parse(md)
        XCTAssertTrue(doc.bodyHTML.contains("<strong>bold</strong>"))
        XCTAssertTrue(doc.bodyHTML.contains("<em>italic</em>"))
        XCTAssertTrue(doc.bodyHTML.contains("<strong><em>both</em></strong>"))
        XCTAssertTrue(doc.bodyHTML.contains("<del>old</del>"))
        XCTAssertTrue(doc.bodyHTML.contains("<code>code</code>"))
        XCTAssertTrue(doc.bodyHTML.contains("<code>a `b` c</code>"))
        XCTAssertTrue(doc.bodyHTML.contains("foo_bar_baz"))
        XCTAssertFalse(doc.bodyHTML.contains("<em>bar</em>"))
    }

    func testLinksReferenceLinksAndAutolinks() {
        let md = """
        See [Swift](https://en.wikipedia.org/wiki/Swift_(programming_language) "Wiki"), [Ref][docs], and https://example.com/path.

        [docs]: https://example.org/docs "Documentation"
        """
        let doc = MarkdownRenderer.parse(md)
        XCTAssertTrue(doc.bodyHTML.contains("href=\"https://en.wikipedia.org/wiki/Swift_(programming_language)\""))
        XCTAssertTrue(doc.bodyHTML.contains("title=\"Wiki\""))
        XCTAssertTrue(doc.bodyHTML.contains("href=\"https://example.org/docs\""))
        XCTAssertTrue(doc.bodyHTML.contains("<a href=\"https://example.com/path\">https://example.com/path</a>"))
    }

    func testGFMTableWithEscapedPipesAndAlignment() {
        let md = """
        | Name | Type | Notes |
        | :--- | :---: | ---: |
        | `a\\|b` | `String` | Left \\| Right |
        """
        let doc = MarkdownRenderer.parse(md)
        XCTAssertTrue(doc.bodyHTML.contains("<table>"))
        XCTAssertTrue(doc.bodyHTML.contains("text-align:left"))
        XCTAssertTrue(doc.bodyHTML.contains("text-align:center"))
        XCTAssertTrue(doc.bodyHTML.contains("text-align:right"))
        XCTAssertTrue(doc.bodyHTML.contains("Left | Right"))
    }

    func testListsNestedAndTaskLists() {
        let md = """
        - [x] Done item
        - [ ] Todo item
          - Nested child

        3. Third
        4. Fourth
        """
        let doc = MarkdownRenderer.parse(md)
        XCTAssertTrue(doc.bodyHTML.contains("class=\"task-item\""))
        XCTAssertTrue(doc.bodyHTML.contains("type=\"checkbox\" disabled checked"))
        XCTAssertTrue(doc.bodyHTML.contains("type=\"checkbox\" disabled>"))
        XCTAssertTrue(doc.bodyHTML.contains("<li>Nested child</li>"))
        XCTAssertTrue(doc.bodyHTML.contains("<ol start=\"3\">"))
    }

    func testGitHubAlertsAndFootnotes() {
        let md = """
        > [!WARNING]
        > Careful with **this**[^1].

        [^1]: Footnote explanation.
        """
        let doc = MarkdownRenderer.parse(md)
        XCTAssertTrue(doc.bodyHTML.contains("md-alert-warning"))
        XCTAssertTrue(doc.bodyHTML.contains("<strong>this</strong>"))
        XCTAssertTrue(doc.bodyHTML.contains("href=\"#fn-1\""))
        XCTAssertTrue(doc.bodyHTML.contains("id=\"fn-1\""))
        XCTAssertTrue(doc.bodyHTML.contains("Footnote explanation."))
    }

    func testFencedCodeHighlightingAndDetailsWithMarkdown() {
        let md = """
        ```swift
        // Greet
        let msg = "hello"
        ```

        <details>
        <summary>More</summary>

        Inside **details**.

        </details>
        """
        let doc = MarkdownRenderer.parse(md)
        XCTAssertTrue(doc.bodyHTML.contains("class=\"language-swift\""))
        XCTAssertTrue(doc.bodyHTML.contains("tok-kw"))
        XCTAssertTrue(doc.bodyHTML.contains("tok-str"))
        XCTAssertTrue(doc.bodyHTML.contains("tok-com"))
        XCTAssertTrue(doc.bodyHTML.contains("<details>"))
        XCTAssertTrue(doc.bodyHTML.contains("<strong>details</strong>"))
    }

    // MARK: - Security & Local Images

    func testSanitizesScriptsEventHandlersAndJavascriptURLs() {
        let md = """
        <script>alert('xss')</script>
        <img src="https://example.com/a.png" onerror="alert(1)">
        [bad](javascript:alert(1))
        <a href="javascript:evil()" onclick="evil()">click</a>
        </script>
        """
        let url = URL(string: "https://example.com/doc.md")!
        let doc = MarkdownRenderer.parse(md, sourceURL: url)
        XCTAssertFalse(doc.bodyHTML.contains("<script"))
        XCTAssertFalse(doc.bodyHTML.contains("alert('xss')"))
        XCTAssertFalse(doc.bodyHTML.contains("onerror="))
        XCTAssertFalse(doc.bodyHTML.contains("onclick="))
        XCTAssertFalse(doc.bodyHTML.contains("javascript:"))

        let page = MarkdownRenderer.pageHTML(for: md, url: url)
        // Raw view HTML-escapes script tags; the raw source's literal escapes `<` and `>` so it cannot close the script element.
        XCTAssertTrue(page.contains("&lt;script&gt;alert('xss')&lt;/script&gt;"))
        XCTAssertTrue(page.contains("\\u003c\\/script\\u003e"))
        XCTAssertTrue(page.contains("script-src 'nonce-"))
    }

    func testLocalRelativeImageInlinedOnlyForLocalDocuments() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tuff-md-img-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Minimal 1×1 transparent PNG.
        let pngData = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=")!
        let imgURL = dir.appendingPathComponent("pixel.png")
        try pngData.write(to: imgURL)

        let localDoc = MarkdownRenderer.parse("![dot](pixel.png)", sourceURL: dir.appendingPathComponent("README.md"))
        XCTAssertTrue(localDoc.bodyHTML.contains("src=\"data:image/png;base64,"))

        // A remote Markdown file must NEVER inline a local file:// image.
        let remoteDoc = MarkdownRenderer.parse(
            "![leak](file://\(imgURL.path))",
            sourceURL: URL(string: "https://evil.example/README.md")!
        )
        XCTAssertFalse(remoteDoc.bodyHTML.contains("data:image/png;base64"))
    }

    // MARK: - Command Bar Path Resolution

    func testResolveLocalMarkdownPaths() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tuff-md-path-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let file = dir.appendingPathComponent("My Guide.md")
        try "# Guide".write(to: file, atomically: true, encoding: .utf8)

        let fromPath = BrowserState.resolve(file.path, engine: .duckduckgo)
        XCTAssertTrue(fromPath.isFileURL)
        XCTAssertEqual(fromPath.standardizedFileURL.path, file.standardizedFileURL.path)

        let fromUnencodedFileURL = BrowserState.resolve("file://" + file.path, engine: .duckduckgo)
        XCTAssertTrue(fromUnencodedFileURL.isFileURL)
        XCTAssertEqual(fromUnencodedFileURL.standardizedFileURL.path, file.standardizedFileURL.path)

        // Real .md TLD domain stays HTTPS.
        XCTAssertEqual(BrowserState.resolve("point.md", engine: .duckduckgo).absoluteString, "https://point.md")
    }

    // MARK: - WebView Integration Tests

    @MainActor
    func testTabRendersLocalMarkdownNavigatesRelativeLinkAndReloadsInPlace() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tuff-md-tab-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let first = dir.appendingPathComponent("first.md")
        let second = dir.appendingPathComponent("second.md")
        try "# First Page\n\nGo to [Second](second.md).\n".write(to: first, atomically: true, encoding: .utf8)
        try "# Second Page\n\n| A | B |\n|---|---|\n| 1 | 2 |\n".write(to: second, atomically: true, encoding: .utf8)

        let state = BrowserState.makeIncognito()
        let tab = state.newTab(url: first, select: true)
        defer { tab.tearDown() }

        let webView = tab.wake()
        try await waitUntil(timeout: 5) {
            tab.showingMarkdown && tab.title == "First Page" && !webView.isLoading
        }

        let initialHeading = try await webView.evaluateJavaScript("document.querySelector('#articleBody h1')?.textContent") as? String
        XCTAssertEqual(initialHeading, "First Page")
        XCTAssertEqual(webView.url?.standardizedFileURL.path, first.standardizedFileURL.path)

        // Toggle Raw / Rendered mode via the toolbar buttons and verify raw line spacing + fixed top bar.
        _ = try await webView.evaluateJavaScript("document.getElementById('modeRaw').click()")
        let rawMode = try await webView.evaluateJavaScript("document.documentElement.dataset.mode") as? String
        XCTAssertEqual(rawMode, "raw")
        let layoutMetrics = try await webView.evaluateJavaScript("""
        (() => {
          const spans = document.querySelectorAll('#rawPre > span');
          const r0 = spans[0].getBoundingClientRect();
          const r1 = spans[1].getBoundingClientRect();
          const bar = document.querySelector('.md-bar').getBoundingClientRect();
          const bodyOverflow = getComputedStyle(document.body).overflowY;
          const mainOverflow = getComputedStyle(document.getElementById('mdMain')).overflowY;
          return {
            gap: Math.abs(r1.top - r0.bottom),
            lineHeight: r0.height,
            barTop: bar.top,
            bodyOverflow,
            mainOverflow
          };
        })()
        """) as? [String: Any]
        XCTAssertEqual((layoutMetrics?["gap"] as? Double) ?? -1, 0, accuracy: 0.5)
        XCTAssertLessThan((layoutMetrics?["lineHeight"] as? Double) ?? 999, 25)
        XCTAssertEqual((layoutMetrics?["barTop"] as? Double) ?? -1, 0, accuracy: 0.5)
        XCTAssertEqual(layoutMetrics?["bodyOverflow"] as? String, "hidden")
        XCTAssertEqual(layoutMetrics?["mainOverflow"] as? String, "auto")

        _ = try await webView.evaluateJavaScript("document.getElementById('modeRendered').click()")
        let renderedMode = try await webView.evaluateJavaScript("document.documentElement.dataset.mode") as? String
        XCTAssertEqual(renderedMode, "rendered")

        // Modify file on disk and reload in place: DOM updates without pushing a duplicate history entry.
        let historyBeforeReload = webView.backForwardList.backList.count
        try "# Updated First\n\nFresh content.\n".write(to: first, atomically: true, encoding: .utf8)
        tab.reload()
        try await waitUntil(timeout: 5) {
            tab.title == "Updated First"
        }
        let updatedHeading = try await webView.evaluateJavaScript("document.querySelector('#articleBody h1')?.textContent") as? String
        XCTAssertEqual(updatedHeading, "Updated First")
        XCTAssertEqual(webView.backForwardList.backList.count, historyBeforeReload)

        // Click relative link to second.md (restore link first or navigate directly via click).
        try "# Updated First\n\nGo to [Second](second.md).\n".write(to: first, atomically: true, encoding: .utf8)
        tab.reload()
        try await waitUntil(timeout: 5) {
            let link = try? await webView.evaluateJavaScript("document.querySelector('#articleBody a[href=\"second.md\"]') != null") as? Bool
            return link == true
        }
        _ = try await webView.evaluateJavaScript("document.querySelector('#articleBody a[href=\"second.md\"]').click()")

        try await waitUntil(timeout: 5) {
            tab.showingMarkdown && tab.title == "Second Page" && !webView.isLoading
        }
        let hasTable = try await webView.evaluateJavaScript("document.querySelector('#articleBody table') != null") as? Bool
        XCTAssertEqual(hasTable, true)
        XCTAssertTrue(tab.canGoBack)

        // Back returns to first.md still rendered as Markdown.
        tab.goBack()
        try await waitUntil(timeout: 5) {
            tab.showingMarkdown && tab.url?.lastPathComponent == "first.md" && !webView.isLoading
        }
    }

    @MainActor
    func testTabRendersRemoteHTTPMarkdown() async throws {
        let server = try LocalMarkdownServer(body: "# Remote Doc\n\nServed over **HTTP**.\n", contentType: "text/markdown; charset=utf-8")
        defer { server.stop() }

        let state = BrowserState.makeIncognito()
        let url = URL(string: "http://127.0.0.1:\(server.port)/README.md")!
        let tab = state.newTab(url: url, select: true)
        defer { tab.tearDown() }

        let webView = tab.wake()
        try await waitUntil(timeout: 5) {
            tab.showingMarkdown && tab.title == "Remote Doc" && !webView.isLoading
        }
        let strong = try await webView.evaluateJavaScript("document.querySelector('#articleBody strong')?.textContent") as? String
        XCTAssertEqual(strong, "HTTP")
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

/// Tiny loopback HTTP server for testing remote `.md` responses.
private final class LocalMarkdownServer {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "tuff.test.md-server")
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
            throw NSError(domain: "LocalMarkdownServer", code: 1)
        }
        self.port = port
    }

    func stop() { listener.cancel() }
}

private final class ViewerPageWaiter: NSObject, WKNavigationDelegate {
    let loaded: XCTestExpectation
    init(_ loaded: XCTestExpectation) { self.loaded = loaded }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { loaded.fulfill() }
}

/// The source text goes into the viewers' own script as a string. `<!--` and then `<script` in
/// it once kept the HTML parser from ever ending that script, so the viewer's controls died.
final class ViewerScriptLiteralTests: XCTestCase {
    private static let tricky = "Use `<!--` to open a comment and `<script>` to add code. </script> \u{2028}end"

    func testLiteralHasNoAngleBracketsAndReadsBackTheSame() throws {
        let literal = Self.tricky.scriptStringLiteral
        XCTAssertFalse(literal.contains("<"))
        XCTAssertFalse(literal.contains(">"))
        let decoded = try JSONSerialization.jsonObject(with: Data("[\(literal)]".utf8)) as? [String]
        XCTAssertEqual(decoded, [Self.tricky])
    }

    private func pageScriptRan(_ html: String, check: String) throws -> Bool {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400), configuration: configuration)
        let loaded = expectation(description: "loaded")
        let waiter = ViewerPageWaiter(loaded)
        view.navigationDelegate = waiter
        view.loadHTMLString(html, baseURL: URL(string: "https://viewer.example/notes.md")!)
        wait(for: [loaded], timeout: 10)
        var ran = false
        let read = expectation(description: "read")
        view.evaluateJavaScript(check) { result, _ in
            ran = result as? Bool ?? false
            read.fulfill()
        }
        wait(for: [read], timeout: 10)
        view.navigationDelegate = nil
        return ran
    }

    func testMarkdownAndTextViewersScriptsRunWithCommentAndScriptInTheSource() throws {
        let url = URL(string: "https://viewer.example/notes.md")!
        let markdown = MarkdownRenderer.pageHTML(for: Self.tricky, url: url)
        XCTAssertTrue(try pageScriptRan(markdown, check: "typeof window.__tuffMarkdownUpdate === 'function'"))
        let text = TextRenderer.pageHTML(for: Self.tricky, url: URL(string: "https://viewer.example/notes.txt")!)
        XCTAssertTrue(try pageScriptRan(text, check: "typeof window.__tuffTextUpdate === 'function'"))
    }
}
