import WebKit

/// Finds out whether a link leads to a file, for a page that asks before it is left (`beforeunload`).
///
/// WebKit asks the page as soon as a link is followed, before the server has said whether it is a
/// page or a file. A file doesn't take the page's place, so there is nothing to ask about. Letting
/// WebKit go on isn't harmless either: it stops everything the page is still fetching (another
/// download it is putting together, say), even when the answer turns out to be a file.
///
/// So the page stays, and the request is made as a download. A file is that download, carried on
/// with; for anything else it is dropped, and the user is asked.
final class LeaveCheck: NSObject, WKDownloadDelegate {
    enum Answer {
        /// A file. The closure hands the download to Tuff's downloads.
        case file((_ isPrivate: Bool) -> Void)
        /// A page, or no answer: the user decides.
        case page
    }

    /// Where a file goes on to; tests put their own here, to keep out of the Downloads folder.
    static var handOver: (WKDownload, URLResponse, String, Bool, @escaping (URL?) -> Void) -> Void = {
        download, response, name, isPrivate, completion in
        DownloadManager.shared.track(download, isPrivate: isPrivate)
        DownloadManager.shared.download(
            download, decideDestinationUsing: response, suggestedFilename: name, completionHandler: completion)
    }

    let request: URLRequest
    /// The "Leave this page?" card, once it is up.
    var promptID: UUID?
    private var answer: ((Answer) -> Void)?
    private var download: WKDownload?

    init(_ request: URLRequest, answer: @escaping (Answer) -> Void) {
        self.request = request
        self.answer = answer
    }

    /// The request as WebKit gave it carries the page's referrer and cookie rules (`SameSite`).
    func start(in webView: WKWebView) {
        webView.startDownload(using: request) { [weak self] download in
            guard let self, self.answer != nil else { download.cancel { _ in }; return }
            self.download = download
            download.delegate = self
        }
    }

    func cancel() {
        answer = nil
        download?.cancel { _ in }
        download = nil
        if let promptID { MainActor.assumeIsolated { PromptPresenter.withdraw(promptID) } }
    }

    private func finish(_ result: Answer) {
        let answer = answer
        self.answer = nil
        download = nil
        answer?(result)
    }

    func download(
        _ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String,
        completionHandler: @escaping (URL?) -> Void
    ) {
        guard answer != nil, Self.isFile(response) else {
            completionHandler(nil)
            finish(.page)
            return
        }
        finish(.file { isPrivate in Self.handOver(download, response, suggestedFilename, isPrivate, completionHandler) })
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        finish(.page)
    }

    // MARK: What can be checked, and what counts as a file

    /// Only a plain GET: a form sent twice could do its work twice.
    static func canCheck(_ action: WKNavigationAction, incognito: Bool) -> Bool {
        guard action.targetFrame?.isMainFrame ?? false, action.request.httpMethod ?? "GET" == "GET",
              action.navigationType != .reload, action.navigationType != .backForward,
              action.navigationType != .formResubmitted, let url = action.request.url else { return false }
        switch url.scheme?.lowercased() {
        case "https": return true
        // A download isn't moved to https as a page is.
        case "http": return HTTPSUpgrade.policy(for: url, incognito: incognito) == .keepAsRequested
        default: return false
        }
    }

    /// Whether the server asks for the response to be saved rather than shown.
    static func isAttachment(_ response: URLResponse) -> Bool {
        (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition")?
            .lowercased().hasPrefix("attachment") ?? false
    }

    /// Whether following a link to `response` would download it. When in doubt it is a page,
    /// which only means the user is asked.
    static func isFile(_ response: URLResponse) -> Bool {
        if isAttachment(response) { return true }
        // Shown by Tuff itself.
        if DocumentFormat.of(response) != nil || VideoFormat.isVideo(response) || RenderedFileKind.of(response: response) != nil {
            return false
        }
        guard let type = response.mimeType?.lowercased(), type.hasPrefix("application/"), !Tab.isRenderable(type) else { return false }
        return !["+xml", "+json", "script", "/ogg"].contains { type.hasSuffix($0) }
    }
}
