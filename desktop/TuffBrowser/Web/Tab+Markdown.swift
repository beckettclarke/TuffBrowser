import AppKit
import Foundation
import WebKit

/// File formats Tuff renders directly as styled HTML pages in a tab.
enum RenderedFileKind: Equatable {
    case markdown
    case json
    case text
    case mail

    static func of(localURL url: URL) -> RenderedFileKind? {
        guard url.isFileURL else { return nil }
        if MarkdownRenderer.isMarkdownURL(url) { return .markdown }
        if JSONRenderer.isJSONURL(url) { return .json }
        if MailRenderer.isMailURL(url) { return .mail }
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
        if MailRenderer.isMailResponse(response) { return .mail }
        if TextRenderer.isTextResponse(response) { return .text }
        return nil
    }

    var favicon: NSImage {
        switch self {
        case .markdown: MarkdownRenderer.favicon
        case .json: JSONRenderer.favicon
        case .text: TextRenderer.favicon
        case .mail: MailRenderer.favicon
        }
    }

    var symbolName: String {
        switch self {
        case .markdown: "doc.text.fill"
        case .json: "curlybraces"
        case .text: "doc.plaintext.fill"
        case .mail: "envelope.fill"
        }
    }

    var updateFunctionName: String {
        switch self {
        case .markdown: "__tuffMarkdownUpdate"
        case .json: "__tuffJSONUpdate"
        case .text: "__tuffTextUpdate"
        // Never updated in place: a saved email doesn't change.
        case .mail: ""
        }
    }

    var tempFileExtension: String {
        switch self {
        case .markdown: "md"
        case .json: "json"
        case .text: "txt"
        case .mail: "eml"
        }
    }

    func pageHTML(for text: String, url: URL, accentHex: String) -> String {
        switch self {
        case .markdown: MarkdownRenderer.pageHTML(for: text, url: url, accentHex: accentHex)
        case .json: JSONRenderer.pageHTML(for: text, url: url, accentHex: accentHex)
        case .text: TextRenderer.pageHTML(for: text, url: url, accentHex: accentHex)
        case .mail: Self.mailPage(Data(text.utf8), url: url, accentHex: accentHex).html
        }
    }

    /// Nil when the page already showing can't be updated in place and has to be built again.
    func updatePayload(for text: String, url: URL) -> [String: Any]? {
        switch self {
        case .markdown: MarkdownRenderer.updatePayload(for: text, url: url)
        case .json: JSONRenderer.updatePayload(for: text, url: url)
        case .text: TextRenderer.updatePayload(for: text, url: url)
        case .mail: nil
        }
    }

    /// Past this, a file isn't rendered at all: WebKit shows it as plain text. Rendering makes
    /// copies many times the file's size (16 MB of JSON: 3.7 s and 370 MB; 50 MB of text: 6 s,
    /// a 111 MB page and 555 MB), and the viewers' own raw mode for a big file is no lighter in
    /// the page (11 MB of Markdown kept its web process busy for over a minute). The same as
    /// `MarkdownRenderer.maxRenderBytes`: where it stops formatting, WebKit's plain text does the
    /// same job. JSON has a lower one of its own (`maxSourceBytes` on the kind).
    static let maxSourceBytes = 10 * 1024 * 1024

    /// This kind's limit: JSON's viewer costs more a megabyte, so it stops sooner
    /// (`JSONRenderer.maxRenderBytes`). An email is mostly attachments, which aren't rendered.
    var maxSourceBytes: Int {
        switch self {
        case .json: JSONRenderer.maxRenderBytes
        case .mail: MailRenderer.maxSourceBytes
        case .markdown, .text: Self.maxSourceBytes
        }
    }

    private static func mailPage(_ data: Data, url: URL, accentHex: String) -> (html: String, file: MailFile) {
        let message = MailMessage(data)
        let content = message.content()
        let file = MailFile(url: url, data: data, content: content)
        return (MailRenderer.pageHTML(for: message, content: content, url: url, accentHex: accentHex, token: file.token), file)
    }

    /// What the file in `data` becomes: the page, an in-place update for ⌘R (`inPlace`), or, past
    /// `maxSourceBytes`, the bytes for WebKit's plain-text display. Slow: off the main thread.
    func render(_ data: Data, url: URL, textEncodingName: String?, accentHex: String, inPlace: Bool) -> RenderedFileResult {
        if data.count > maxSourceBytes {
            return .plain(data, charset: Self.charset(of: data, textEncodingName: textEncodingName))
        }
        // An email's parts each have a character set of their own.
        if self == .mail {
            let (html, file) = Self.mailPage(data, url: url, accentHex: accentHex)
            return .mail(html, file)
        }
        let text = MarkdownRenderer.decodeText(data, textEncodingName: textEncodingName)
        if inPlace, let payload = updatePayload(for: text, url: url) {
            // The whole page only if the update can't be used.
            return .update(payload, page: { self.pageHTML(for: text, url: url, accentHex: accentHex) })
        }
        return .page(pageHTML(for: text, url: url, accentHex: accentHex))
    }

    /// The charset to show a too-big file in, without decoding it.
    static func charset(of data: Data, textEncodingName: String?) -> String {
        if let name = textEncodingName, !name.isEmpty { return name }
        if data.starts(with: [0xFF, 0xFE]) { return "utf-16le" }
        if data.starts(with: [0xFE, 0xFF]) { return "utf-16be" }
        return "utf-8"
    }
}

/// A Markdown, JSON, text or email file made ready for its tab (`RenderedFileKind.render`).
enum RenderedFileResult {
    /// The whole page.
    case page(String)
    /// The whole page of an email, and the email for its attachments.
    case mail(String, MailFile)
    /// An update for the page already showing; `page` builds the whole page if it can't be used.
    case update([String: Any], page: () -> String)
    /// Too big to render: the file's bytes, for WebKit's own plain-text display.
    case plain(Data, charset: String)
}

/// Handles opening local (`file://`) and remote (`http(s)://`) Markdown, JSON, plain-text and
/// email documents in a tab.
///
/// 1. Local `.md`, `.json`, `.txt` and `.eml` files are intercepted before WebKit displays raw text (or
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

        // Too big to render, and WebKit can show it as it comes: leave it to WebKit. A big
        // response without a length (or a compressed one) is caught once it has downloaded.
        if !responseURL.isFileURL, response.expectedContentLength > kind.maxSourceBytes,
           navigationResponse.canShowMIMEType {
            return nil
        }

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
            case .rendered(let result):
                self.show(result, kind: kind, url: shown, in: webView, generation: gen)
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
                let data = try Data(contentsOf: url, options: .mappedIfSafe)
                let result = kind.render(data, url: url, textEncodingName: nil, accentHex: accent, inPlace: reloadInPlace)
                DispatchQueue.main.async {
                    guard let self, let webView, self.webView === webView, self.markdownGeneration == gen else { return }
                    self.show(result, kind: kind, url: url, in: webView, generation: gen)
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

    private func show(_ result: RenderedFileResult, kind: RenderedFileKind, url: URL, in webView: WKWebView, generation gen: Int) {
        switch result {
        case .page(let html):
            commitRenderedFilePage(Data(html.utf8), kind: kind, url: url, in: webView)
        case .mail(let html, let file):
            mails[Self.markdownKey(url)] = file
            commitRenderedFilePage(Data(html.utf8), kind: kind, url: url, in: webView)
        case .plain(let data, let charset):
            commitRenderedFilePage(data, contentType: "text/plain; charset=\(charset)", kind: kind, url: url, in: webView)
        case .update(let payload, let page):
            applyRenderedFileUpdate(payload, kind: kind, url: url, in: webView) { [weak self, weak webView] in
                Self.renderedFileQueue.async {
                    let html = page()
                    DispatchQueue.main.async {
                        guard let self, let webView, self.webView === webView, self.markdownGeneration == gen else { return }
                        self.commitRenderedFilePage(Data(html.utf8), kind: kind, url: url, in: webView)
                    }
                }
            }
        }
    }

    private func commitRenderedFilePage(
        _ data: Data, contentType: String = "text/html; charset=utf-8",
        kind: RenderedFileKind, url: URL, in webView: WKWebView
    ) {
        let key = Self.markdownKey(url)
        committingRenderedFile = (key, kind)
        renderedFileKeys[key] = kind
        guard let response = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: [
                "Content-Type": contentType,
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
        url: URL,
        in webView: WKWebView,
        fallback: @escaping () -> Void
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
                fallback()
            }
        }
    }
}

// MARK: - Remote text-file download

/// Streams a remote Markdown, JSON, or plain-text response to a short-lived temporary file,
/// renders it off the main thread, and deletes the temporary file immediately.
final class MarkdownDownload: NSObject, WKDownloadDelegate {
    enum Outcome {
        case rendered(RenderedFileResult)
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
                // Mapped: a file too big to render goes to WebKit as it is, and stays readable
                // once the file is deleted.
                let data = try Data(contentsOf: file, options: .alwaysMapped)
                let result = kind.render(data, url: url, textEncodingName: encoding, accentHex: accent, inPlace: inPlace)
                DispatchQueue.main.async { finish?(.rendered(result)) }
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
