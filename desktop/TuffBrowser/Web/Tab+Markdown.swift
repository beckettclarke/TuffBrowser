import AppKit
import Foundation
import WebKit

/// Handles opening local (`file://`) and remote (`http(s)://`) Markdown documents in a tab.
///
/// 1. Local `.md` files are intercepted before WebKit tries to display them as raw text (or
///    rejects cross-file links), read off the main thread, rendered to HTML, and committed at the
///    file's own `file://` URL via `loadSimulatedRequest`.
/// 2. Remote Markdown responses (`text/markdown`, or `text/plain` for `.md` URLs) are turned into
///    a one-shot `WKDownload` (reusing WebKit's in-flight response, cookies and TLS trust), read
///    from a short-lived temp file that is immediately deleted, rendered to HTML, and committed
///    at the document's real URL.
/// 3. Reloading (`⌘R`) a Markdown page updates the rendered DOM in place when possible, keeping
///    scroll position, view mode (Rendered / Raw), and a clean back/forward history.
extension Tab {
    private static let markdownQueue = DispatchQueue(label: "tuff.markdown", qos: .userInitiated)

    /// URL without `#fragment`, used to match a simulated commit to the URL that started it.
    static func markdownKey(_ url: URL) -> String {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url.absoluteString }
        parts.fragment = nil
        return parts.string ?? url.absoluteString
    }

    // MARK: Navigation hooks

    /// From `decidePolicyFor navigationAction` for main-frame navigations.
    /// Returns a policy when Markdown handling takes over, or `nil` to carry on normally.
    func markdownActionPolicy(for navigationAction: WKNavigationAction, in webView: WKWebView) -> WKNavigationActionPolicy? {
        guard let url = navigationAction.request.url else { return nil }
        let key = Self.markdownKey(url)

        // Our own simulated HTML commit passes straight through.
        if committingMarkdown == key {
            return .allow
        }

        // Same-document #fragment jump inside an already-rendered Markdown page.
        if showingMarkdown,
           navigationAction.navigationType != .reload,
           let current = webView.url,
           Self.markdownKey(current) == key,
           url.fragment != nil {
            return .allow
        }

        cancelPendingMarkdown()

        // Local `.md` files: render directly when the file exists and is readable so relative
        // links between local `.md` files always work and there is no wasted plain-text load.
        // Missing files fall through so WebKit triggers Tuff's normal error page.
        if url.isFileURL, MarkdownRenderer.isMarkdownURL(url) {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir),
               !isDir.boolValue,
               FileManager.default.isReadableFile(atPath: url.path) {
                renderLocalMarkdown(url: url, in: webView, reloadInPlace: false)
                return .cancel
            }
        }
        return nil
    }

    /// From `decidePolicyFor navigationResponse`. Returns `.download` / `.cancel` when the
    /// response is a Markdown document that Tuff renders, or `nil` to carry on normally.
    func markdownResponsePolicy(for navigationResponse: WKNavigationResponse, in webView: WKWebView) -> WKNavigationResponsePolicy? {
        guard navigationResponse.isForMainFrame else { return nil }
        let response = navigationResponse.response
        guard MarkdownRenderer.isMarkdownResponse(response), let responseURL = response.url else { return nil }

        let key = Self.markdownKey(responseURL)
        let shown = pendingURL.flatMap { Self.markdownKey($0) == key ? $0 : nil } ?? responseURL
        let reloadInPlace = markdownReloadInPlace && showingMarkdown && webView.url.map { Self.markdownKey($0) == key } == true
        markdownReloadInPlace = false

        if responseURL.isFileURL {
            renderLocalMarkdown(url: shown, in: webView, reloadInPlace: reloadInPlace)
            return .cancel
        }

        cancelPendingMarkdown()
        markdownGeneration += 1
        let gen = markdownGeneration
        let accent = (browser ?? BrowserState.active).baseTint.derivedAccent.hexString
        let transfer = MarkdownDownload(
            url: shown,
            textEncodingName: response.textEncodingName,
            accentHex: accent,
            reloadInPlace: reloadInPlace
        ) { [weak self, weak webView] outcome in
            guard let self, let webView, self.webView === webView, self.markdownGeneration == gen else { return }
            self.markdownDownload = nil
            switch outcome {
            case .rendered(let html, let payload, let inPlace):
                if inPlace, let payload {
                    self.applyMarkdownUpdate(payload, fallbackHTML: html, url: shown, in: webView)
                } else {
                    self.commitMarkdownPage(html: html, url: shown, in: webView)
                }
            case .failed(let error):
                self.pendingURL = nil
                self.showErrorPage(WebEngine.errorPage(for: error, url: shown), at: shown, in: webView)
            }
        }
        markdownDownload = transfer
        return .download
    }

    /// From `navigationResponse:didBecome:`. Returns `true` when the download is a Markdown fetch.
    func adoptMarkdownDownload(_ download: WKDownload) -> Bool {
        guard let transfer = markdownDownload, !transfer.attached else { return false }
        transfer.attach(download)
        return true
    }

    /// From `didCommit`. Tracks whether the committed document is a rendered Markdown page.
    func markdownDidCommit(_ url: URL) {
        let key = Self.markdownKey(url)
        if committingMarkdown == key {
            committingMarkdown = nil
            showingMarkdown = true
            if url.isFileURL || favicon == nil {
                favicon = MarkdownRenderer.favicon
            }
            return
        }
        // Restored from WebKit's back/forward cache.
        if !mainResponseSeen, renderedMarkdownKeys.contains(key) {
            showingMarkdown = true
            if url.isFileURL || favicon == nil {
                favicon = MarkdownRenderer.favicon
            }
            return
        }
        showingMarkdown = false
    }

    /// Reloads a currently displayed Markdown page (re-reading from disk or origin).
    func reloadMarkdown(in webView: WKWebView) {
        guard let url = webView.url ?? self.url else { return }
        if url.isFileURL {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
                showingMarkdown = false
                webView.load(URLRequest(url: url))
                return
            }
            renderLocalMarkdown(url: url, in: webView, reloadInPlace: true)
        } else {
            markdownReloadInPlace = true
            webView.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
        }
    }

    func cancelPendingMarkdown() {
        markdownGeneration += 1
        markdownReloadInPlace = false
        markdownDownload?.cancel()
        markdownDownload = nil
    }

    // MARK: Rendering & Committing

    private func renderLocalMarkdown(url: URL, in webView: WKWebView, reloadInPlace: Bool) {
        cancelPendingMarkdown()
        markdownGeneration += 1
        let gen = markdownGeneration
        let accent = (browser ?? BrowserState.active).baseTint.derivedAccent.hexString

        Self.markdownQueue.async { [weak self, weak webView] in
            do {
                let data = try Data(contentsOf: url)
                let text = MarkdownRenderer.decodeText(data)
                let html = MarkdownRenderer.pageHTML(for: text, url: url, accentHex: accent)
                let payload = reloadInPlace ? MarkdownRenderer.updatePayload(for: text, url: url) : nil
                DispatchQueue.main.async {
                    guard let self, let webView, self.webView === webView, self.markdownGeneration == gen else { return }
                    if reloadInPlace, let payload {
                        self.applyMarkdownUpdate(payload, fallbackHTML: html, url: url, in: webView)
                    } else {
                        self.commitMarkdownPage(html: html, url: url, in: webView)
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    guard let self, let webView, self.webView === webView, self.markdownGeneration == gen else { return }
                    self.pendingURL = nil
                    self.showErrorPage(WebEngine.errorPage(for: error, url: url), at: url, in: webView)
                }
            }
        }
    }

    private func commitMarkdownPage(html: String, url: URL, in webView: WKWebView) {
        let key = Self.markdownKey(url)
        committingMarkdown = key
        renderedMarkdownKeys.insert(key)
        let data = Data(html.utf8)
        guard let response = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: [
                "Content-Type": "text/html; charset=utf-8",
                "Content-Length": String(data.count),
            ]
        ) else {
            committingMarkdown = nil
            return
        }
        webView.loadSimulatedRequest(URLRequest(url: url), response: response, responseData: data)
    }

    private func applyMarkdownUpdate(_ payload: [String: Any], fallbackHTML: String, url: URL, in webView: WKWebView) {
        let js = """
        if (typeof window.__tuffMarkdownUpdate === 'function') {
          window.__tuffMarkdownUpdate(payload);
          return true;
        }
        return false;
        """
        webView.callAsyncJavaScript(js, arguments: ["payload": payload], in: nil, in: .page) { [weak self, weak webView] result in
            guard let self, let webView, self.webView === webView else { return }
            if case .success(let value) = result, (value as? Bool) == true {
                if let newTitle = payload["title"] as? String, !newTitle.isEmpty, newTitle != self.title {
                    self.title = newTitle
                    self.browser?.tabDidChange(self, properties: .title)
                }
            } else {
                self.commitMarkdownPage(html: fallbackHTML, url: url, in: webView)
            }
        }
    }
}

// MARK: - Remote Markdown download

/// Streams a remote Markdown response to a short-lived temporary file, renders it off the main
/// thread, and deletes the temporary file immediately.
final class MarkdownDownload: NSObject, WKDownloadDelegate {
    enum Outcome {
        case rendered(html: String, payload: [String: Any]?, inPlace: Bool)
        case failed(Error)
    }

    private let url: URL
    private let textEncodingName: String?
    private let accentHex: String
    private let reloadInPlace: Bool
    private var completion: ((Outcome) -> Void)?
    private weak var download: WKDownload?
    private var tempFile: URL?
    private(set) var attached = false
    private var cancelled = false

    private static let renderQueue = DispatchQueue(label: "tuff.markdown.download", qos: .userInitiated)

    init(
        url: URL,
        textEncodingName: String?,
        accentHex: String,
        reloadInPlace: Bool,
        completion: @escaping (Outcome) -> Void
    ) {
        self.url = url
        self.textEncodingName = textEncodingName
        self.accentHex = accentHex
        self.reloadInPlace = reloadInPlace
        self.completion = completion
    }

    func attach(_ download: WKDownload) {
        attached = true
        self.download = download
        download.delegate = self
    }

    func cancel() {
        cancelled = true
        completion = nil
        download?.cancel { _ in }
        download = nil
        removeTempFile()
    }

    func download(
        _ download: WKDownload,
        decideDestinationUsing response: URLResponse,
        suggestedFilename: String,
        completionHandler: @escaping (URL?) -> Void
    ) {
        guard !cancelled else { completionHandler(nil); return }
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("tuff-md-\(UUID().uuidString).md")
        tempFile = file
        completionHandler(file)
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard !cancelled, let file = tempFile else { removeTempFile(); return }
        let url = self.url
        let encoding = self.textEncodingName
        let accent = self.accentHex
        let inPlace = self.reloadInPlace
        let finish = self.completion
        self.completion = nil
        self.tempFile = nil

        Self.renderQueue.async {
            defer { try? FileManager.default.removeItem(at: file) }
            do {
                let data = try Data(contentsOf: file)
                let text = MarkdownRenderer.decodeText(data, textEncodingName: encoding)
                let html = MarkdownRenderer.pageHTML(for: text, url: url, accentHex: accent)
                let payload = inPlace ? MarkdownRenderer.updatePayload(for: text, url: url) : nil
                DispatchQueue.main.async { finish?(.rendered(html: html, payload: payload, inPlace: inPlace)) }
            } catch {
                DispatchQueue.main.async { finish?(.failed(error)) }
            }
        }
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        removeTempFile()
        guard !cancelled else { return }
        let finish = completion
        completion = nil
        finish?(.failed(error))
    }

    private func removeTempFile() {
        guard let file = tempFile else { return }
        tempFile = nil
        try? FileManager.default.removeItem(at: file)
    }
}
