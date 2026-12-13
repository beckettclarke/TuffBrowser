import AppKit
import Foundation
import WebKit

/// Text-based file formats Tuff renders directly as styled HTML pages in a tab.
enum RenderedFileKind: Equatable {
    case markdown
    case json
    case text

    static func of(localURL url: URL) -> RenderedFileKind? {
        guard url.isFileURL else { return nil }
        if MarkdownRenderer.isMarkdownURL(url) { return .markdown }
        if JSONRenderer.isJSONURL(url) { return .json }
        if TextRenderer.isTextURL(url) { return .text }
        return nil
    }

    static func of(response: URLResponse) -> RenderedFileKind? {
        guard let url = response.url,
              let scheme = url.scheme?.lowercased(),
              scheme == "file" || scheme == "http" || scheme == "https" else {
            return nil
        }
        if MarkdownRenderer.isMarkdownResponse(response) { return .markdown }
        if JSONRenderer.isJSONResponse(response) { return .json }
        if TextRenderer.isTextResponse(response) { return .text }
        return nil
    }

    var favicon: NSImage {
        switch self {
        case .markdown: MarkdownRenderer.favicon
        case .json: JSONRenderer.favicon
        case .text: TextRenderer.favicon
        }
    }

    var symbolName: String {
        switch self {
        case .markdown: "doc.text.fill"
        case .json: "curlybraces"
        case .text: "doc.plaintext.fill"
        }
    }

    var updateFunctionName: String {
        switch self {
        case .markdown: "__tuffMarkdownUpdate"
        case .json: "__tuffJSONUpdate"
        case .text: "__tuffTextUpdate"
        }
    }

    var tempFileExtension: String {
        switch self {
        case .markdown: "md"
        case .json: "json"
        case .text: "txt"
        }
    }

    func pageHTML(for text: String, url: URL, accentHex: String) -> String {
        switch self {
        case .markdown: MarkdownRenderer.pageHTML(for: text, url: url, accentHex: accentHex)
        case .json: JSONRenderer.pageHTML(for: text, url: url, accentHex: accentHex)
        case .text: TextRenderer.pageHTML(for: text, url: url, accentHex: accentHex)
        }
    }

    func updatePayload(for text: String, url: URL) -> [String: Any] {
        switch self {
        case .markdown: MarkdownRenderer.updatePayload(for: text, url: url)
        case .json: JSONRenderer.updatePayload(for: text, url: url)
        case .text: TextRenderer.updatePayload(for: text, url: url)
        }
    }
}

/// Handles opening local (`file://`) and remote (`http(s)://`) Markdown, JSON, and plain-text
/// documents in a tab.
///
/// 1. Local `.md`, `.json`, and `.txt` files are intercepted before WebKit displays raw text (or
///    rejects cross-file links), read off the main thread, rendered to HTML, and committed at the
///    file's own `file://` URL via `loadSimulatedRequest`.
/// 2. Remote Markdown, JSON, and plain-text responses are turned into a one-shot `WKDownload`
///    (reusing WebKit's in-flight response, cookies and TLS trust), read from a short-lived temp
///    file that is immediately deleted, rendered to HTML, and committed at the document's real URL.
/// 3. Reloading (`⌘R`) updates the rendered DOM in place when possible, keeping scroll position,
///    view mode, and a clean back/forward history.
extension Tab {
    private static let renderedFileQueue = DispatchQueue(label: "tuff.rendered-file", qos: .userInitiated)

    /// URL without `#fragment`, used to match a simulated commit to the URL that started it.
    static func markdownKey(_ url: URL) -> String {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url.absoluteString }
        parts.fragment = nil
        return parts.string ?? url.absoluteString
    }

    // MARK: Navigation hooks

    /// From `decidePolicyFor navigationAction` for main-frame navigations.
    /// Returns a policy when a rendered file viewer takes over, or `nil` to carry on normally.
    func markdownActionPolicy(for navigationAction: WKNavigationAction, in webView: WKWebView) -> WKNavigationActionPolicy? {
        guard let url = navigationAction.request.url else { return nil }
        let key = Self.markdownKey(url)

        // Our own simulated HTML commit passes straight through.
        if committingRenderedFile?.key == key {
            return .allow
        }

        // Same-document #fragment jump inside an already-rendered document.
        if showingRenderedFile,
           navigationAction.navigationType != .reload,
           let current = webView.url,
           Self.markdownKey(current) == key,
           url.fragment != nil {
            return .allow
        }

        cancelPendingMarkdown()

        // Local `.md`, `.json`, and `.txt` files: render directly when the file exists and is
        // readable so relative links between local files always work with no wasted plain-text load.
        // Missing files fall through so WebKit triggers Tuff's normal error page.
        if let kind = RenderedFileKind.of(localURL: url) {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir),
               !isDir.boolValue,
               FileManager.default.isReadableFile(atPath: url.path) {
                renderLocalFile(url: url, kind: kind, in: webView, reloadInPlace: false)
                return .cancel
            }
        }
        return nil
    }

    /// From `decidePolicyFor navigationResponse`. Returns `.download` / `.cancel` when the
    /// response is a Markdown, JSON, or plain-text document that Tuff renders, or `nil` otherwise.
    func markdownResponsePolicy(for navigationResponse: WKNavigationResponse, in webView: WKWebView) -> WKNavigationResponsePolicy? {
        guard navigationResponse.isForMainFrame else { return nil }
        let response = navigationResponse.response
        guard let kind = RenderedFileKind.of(response: response), let responseURL = response.url else { return nil }

        let key = Self.markdownKey(responseURL)
        let shown = pendingURL.flatMap { Self.markdownKey($0) == key ? $0 : nil } ?? responseURL
        let reloadInPlace = markdownReloadInPlace
            && renderedFileKind == kind
            && webView.url.map { Self.markdownKey($0) == key } == true
        markdownReloadInPlace = false

        if responseURL.isFileURL {
            renderLocalFile(url: shown, kind: kind, in: webView, reloadInPlace: reloadInPlace)
            return .cancel
        }

        cancelPendingMarkdown()
        markdownGeneration += 1
        let gen = markdownGeneration
        let accent = (browser ?? BrowserState.active).baseTint.derivedAccent.hexString
        let transfer = MarkdownDownload(
            url: shown,
            kind: kind,
            textEncodingName: response.textEncodingName,
            accentHex: accent,
            reloadInPlace: reloadInPlace
        ) { [weak self, weak webView] outcome in
            guard let self, let webView, self.webView === webView, self.markdownGeneration == gen else { return }
            self.markdownDownload = nil
            switch outcome {
            case .rendered(let html, let payload, let inPlace):
                if inPlace, let payload {
                    self.applyRenderedFileUpdate(payload, kind: kind, fallbackHTML: html, url: shown, in: webView)
                } else {
                    self.commitRenderedFilePage(html: html, kind: kind, url: shown, in: webView)
                }
            case .failed(let error):
                self.pendingURL = nil
                self.showErrorPage(WebEngine.errorPage(for: error, url: shown), at: shown, in: webView)
            }
        }
        markdownDownload = transfer
        return .download
    }

    /// From `navigationResponse:didBecome:`. Returns `true` when the download is a rendered text fetch.
    func adoptMarkdownDownload(_ download: WKDownload) -> Bool {
        guard let transfer = markdownDownload, !transfer.attached else { return false }
        transfer.attach(download)
        return true
    }

    /// From `didCommit`. Tracks whether the committed document is a rendered text file.
    func markdownDidCommit(_ url: URL) {
        let key = Self.markdownKey(url)
        if let pending = committingRenderedFile, pending.key == key {
            committingRenderedFile = nil
            renderedFileKind = pending.kind
            if url.isFileURL || favicon == nil {
                favicon = pending.kind.favicon
            }
            return
        }
        // Restored from WebKit's back/forward cache.
        if !mainResponseSeen, let kind = renderedFileKeys[key] {
            renderedFileKind = kind
            if url.isFileURL || favicon == nil {
                favicon = kind.favicon
            }
            return
        }
        renderedFileKind = nil
    }

    /// Reloads a currently displayed Markdown, JSON, or plain-text page (re-reading from disk or origin).
    func reloadMarkdown(in webView: WKWebView) {
        guard let url = webView.url ?? self.url, let kind = renderedFileKind else { return }
        if url.isFileURL {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
                renderedFileKind = nil
                webView.load(URLRequest(url: url))
                return
            }
            renderLocalFile(url: url, kind: kind, in: webView, reloadInPlace: true)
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

    private func renderLocalFile(url: URL, kind: RenderedFileKind, in webView: WKWebView, reloadInPlace: Bool) {
        cancelPendingMarkdown()
        markdownGeneration += 1
        let gen = markdownGeneration
        let accent = (browser ?? BrowserState.active).baseTint.derivedAccent.hexString

        Self.renderedFileQueue.async { [weak self, weak webView] in
            do {
                let data = try Data(contentsOf: url)
                let text = MarkdownRenderer.decodeText(data)
                let html = kind.pageHTML(for: text, url: url, accentHex: accent)
                let payload = reloadInPlace ? kind.updatePayload(for: text, url: url) : nil
                DispatchQueue.main.async {
                    guard let self, let webView, self.webView === webView, self.markdownGeneration == gen else { return }
                    if reloadInPlace, let payload {
                        self.applyRenderedFileUpdate(payload, kind: kind, fallbackHTML: html, url: url, in: webView)
                    } else {
                        self.commitRenderedFilePage(html: html, kind: kind, url: url, in: webView)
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

    private func commitRenderedFilePage(html: String, kind: RenderedFileKind, url: URL, in webView: WKWebView) {
        let key = Self.markdownKey(url)
        committingRenderedFile = (key, kind)
        renderedFileKeys[key] = kind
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
            committingRenderedFile = nil
            return
        }
        webView.loadSimulatedRequest(URLRequest(url: url), response: response, responseData: data)
    }

    private func applyRenderedFileUpdate(
        _ payload: [String: Any],
        kind: RenderedFileKind,
        fallbackHTML: String,
        url: URL,
        in webView: WKWebView
    ) {
        let fn = kind.updateFunctionName
        let js = """
        if (typeof window.\(fn) === 'function') {
          window.\(fn)(payload);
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
                self.commitRenderedFilePage(html: fallbackHTML, kind: kind, url: url, in: webView)
            }
        }
    }
}

// MARK: - Remote text-file download

/// Streams a remote Markdown, JSON, or plain-text response to a short-lived temporary file,
/// renders it off the main thread, and deletes the temporary file immediately.
final class MarkdownDownload: NSObject, WKDownloadDelegate {
    enum Outcome {
        case rendered(html: String, payload: [String: Any]?, inPlace: Bool)
        case failed(Error)
    }

    private let url: URL
    private let kind: RenderedFileKind
    private let textEncodingName: String?
    private let accentHex: String
    private let reloadInPlace: Bool
    private var completion: ((Outcome) -> Void)?
    private weak var download: WKDownload?
    private var tempFile: URL?
    private(set) var attached = false
    private var cancelled = false

    private static let renderQueue = DispatchQueue(label: "tuff.rendered-file.download", qos: .userInitiated)

    init(
        url: URL,
        kind: RenderedFileKind,
        textEncodingName: String?,
        accentHex: String,
        reloadInPlace: Bool,
        completion: @escaping (Outcome) -> Void
    ) {
        self.url = url
        self.kind = kind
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
            .appendingPathComponent("tuff-view-\(UUID().uuidString).\(kind.tempFileExtension)")
        tempFile = file
        completionHandler(file)
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard !cancelled, let file = tempFile else { removeTempFile(); return }
        let url = self.url
        let kind = self.kind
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
                let html = kind.pageHTML(for: text, url: url, accentHex: accent)
                let payload = inPlace ? kind.updatePayload(for: text, url: url) : nil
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
