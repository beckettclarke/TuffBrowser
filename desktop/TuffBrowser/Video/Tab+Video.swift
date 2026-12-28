import AppKit
import WebKit

/// How a tab shows a video opened on its own: a file on this Mac, or a link straight to one.
///
/// WebKit would put it on its bare player page. Instead the load is stopped and Tuff's page
/// (`VideoPage`) is committed at the video's own address with `loadSimulatedRequest`, as the
/// document viewers do (`Tab+Markdown`), so the address bar, history and Reload are the video's.
///
/// Back and Forward to one are different: committing a page would add an entry and lose the ones
/// after it. If WebKit no longer has the page, its load of the video is left to fail, and the page
/// goes into the entry it was for, as an error page would (`refillVideo`).
extension Tab {
    /// Whether the page in this tab may read `source` (`VideoStream`).
    func owns(_ source: VideoSource) -> Bool { videos.values.contains { $0 === source } }

    /// From `decidePolicyFor navigationAction`, for main-frame navigations.
    func videoActionPolicy(for action: WKNavigationAction, in webView: WKWebView, preferences: WKWebpagePreferences) -> WKNavigationActionPolicy? {
        guard let url = action.request.url else { return nil }
        if committingVideo == Self.markdownKey(url) {
            // The page is Tuff's own: it works on a site whose scripts are turned off too.
            preferences.allowsContentJavaScript = true
            return .allow
        }
        committingVideo = nil
        refillingVideo = nil
        let isFile = VideoFormat.isVideo(url) && FileManager.default.isReadableFile(atPath: url.path)
        if action.navigationType == .backForward {
            guard isFile || videos[Self.markdownKey(url)] != nil else { return nil }
            cancelPendingMarkdown()
            preferences.allowsContentJavaScript = true
            if isFile { refillingVideo = url }
            return isFile ? .allow : nil
        }
        guard isFile else { return nil }
        showVideo(VideoSource(url: url), in: webView)
        return .cancel
    }

    /// From `decidePolicyFor navigationResponse`: a link straight to a video.
    func videoResponsePolicy(for navigationResponse: WKNavigationResponse, in webView: WKWebView) -> WKNavigationResponsePolicy? {
        let response = navigationResponse.response
        guard navigationResponse.isForMainFrame, let url = response.url else { return nil }
        if refillingVideo != nil, url.isFileURL { return .cancel }
        guard navigationResponse.canShowMIMEType, VideoFormat.isVideo(response),
              // The page asks for the address again, which only gives the same thing after a GET.
              lastMainNavigationType != .formSubmitted, lastMainNavigationType != .formResubmitted else { return nil }
        let shown = pendingURL.flatMap { Self.markdownKey($0) == Self.markdownKey(url) ? $0 : nil } ?? url
        let source = VideoSource(url: shown, response: response)
        if lastMainNavigationType == .backForward {
            refillingVideo = shown
            videos[Self.markdownKey(shown)] = source
        } else {
            showVideo(source, in: webView)
        }
        return .cancel
    }

    private func videoPage(for source: VideoSource, autoplay: Bool) -> String {
        let accent = (browser ?? BrowserState.active).baseTint.derivedAccent.hexString
        return VideoPage.html(for: source, accentHex: accent, autoplay: autoplay)
    }

    private func showVideo(_ source: VideoSource, in webView: WKWebView) {
        cancelPendingMarkdown()
        let html = videoPage(for: source, autoplay: true)
        let key = Self.markdownKey(source.url)
        // Once WebKit has finished with the load this one takes the place of.
        DispatchQueue.main.async { [weak self, weak webView] in
            guard let self, let webView, self.webView === webView,
                  let response = HTTPURLResponse(
                      url: source.url, statusCode: 200, httpVersion: "HTTP/1.1",
                      headerFields: ["Content-Type": "text/html; charset=utf-8"]
                  ) else { return }
            self.committingVideo = key
            self.videos[key] = source
            VideoStream.shared.add(source)
            webView.loadSimulatedRequest(URLRequest(url: source.url), response: response, responseData: Data(html.utf8))
        }
    }

    /// From `didFailProvisionalNavigation`: puts the page into the history entry that Back, Forward
    /// or a restored session went to. WebKit keeps the entry only for a page given to it here, as
    /// the load fails, and only by this private call (Safari's for error pages).
    func refillVideo(in webView: WKWebView) -> Bool {
        guard let url = refillingVideo else { return false }
        refillingVideo = nil
        let key = Self.markdownKey(url)
        let source = url.isFileURL ? VideoSource(url: url) : videos[key] ?? VideoSource(url: url)
        let selector = NSSelectorFromString("_loadAlternateHTMLString:baseURL:forUnreachableURL:")
        guard let method = webView.method(for: selector), webView.responds(to: selector) else {
            showVideo(source, in: webView)
            return true
        }
        committingVideo = key
        videos[key] = source
        VideoStream.shared.add(source)
        typealias Load = @convention(c) (AnyObject, Selector, NSString, NSURL, NSURL) -> Void
        let page = videoPage(for: source, autoplay: false) as NSString
        unsafeBitCast(method, to: Load.self)(webView, selector, page, url as NSURL, url as NSURL)
        return true
    }

    /// From `didCommit`: whether the page now showing is one of Tuff's video pages.
    func videoDidCommit(_ url: URL) {
        let key = Self.markdownKey(url)
        let isNew = committingVideo == key
        committingVideo = nil
        // Without a response of its own, it came back from WebKit's back / forward cache.
        video = isNew || !mainResponseSeen ? videos[key] : nil
        if video != nil, url.isFileURL || favicon == nil { favicon = VideoFormat.favicon }
    }

    func forgetVideos() {
        committingVideo = nil
        refillingVideo = nil
        video = nil
        videos.removeAll()
    }
}

/// Answers the video page: what it needs to know of its file, and the things only the app can do.
final class VideoPageHandler: NSObject, WKScriptMessageHandlerWithReply {
    static let shared = VideoPageHandler()
    static let name = "tuffVideo"

    static func install(into controller: WKUserContentController) {
        controller.addScriptMessageHandler(shared, contentWorld: .page, name: name)
    }

    func userContentController(
        _ controller: WKUserContentController, didReceive message: WKScriptMessage, replyHandler: @escaping (Any?, String?) -> Void
    ) {
        // Every page can see this handler: only the one with the token gets an answer.
        guard message.frameInfo.isMainFrame, let webView = message.webView as? TuffWebView, let tab = webView.tab,
              let body = message.body as? [String: Any], let source = tab.video, body["token"] as? String == source.token else {
            replyHandler(nil, "Not available")
            return
        }
        switch body["type"] as? String {
        case "info":
            source.whenReady { replyHandler(Self.info(source), nil) }
        case "copy":
            guard let text = body["png"] as? String, let data = Data(base64Encoded: text), NSImage(data: data) != nil else {
                replyHandler("Couldn’t copy the frame", nil)
                return
            }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setData(data, forType: .png)
            replyHandler("Frame copied", nil)
        case "clip":
            guard let start = body["start"] as? Double, let end = body["end"] as? Double, start >= 0, end > start, end <= MediaIndex.longest else {
                replyHandler(nil, "Bad range")
                return
            }
            Task { @MainActor in replyHandler(await Self.saveClip(source, span: start...end, in: webView), nil) }
        case "download":
            webView.startDownload(using: URLRequest(url: source.url)) { download in
                DownloadManager.shared.track(download, isPrivate: tab.browser?.isPrivate ?? false)
            }
            replyHandler("Downloading", nil)
        case "reveal" where source.isLocal:
            NSWorkspace.shared.activateFileViewerSelecting([source.url])
            replyHandler(nil, nil)
        case "open" where source.isLocal:
            if let app = Self.otherApp(for: source.url) {
                NSWorkspace.shared.open([source.url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
            }
            replyHandler(nil, nil)
        default:
            replyHandler(nil, "Unknown request")
        }
    }

    private static func info(_ source: VideoSource) -> [String: Any] {
        let details = source.details
        var info: [String: Any] = ["size": source.size, "clips": !source.isPlaylist]
        info["fps"] = details.frameRate
        info["duration"] = details.duration
        info["note"] = details.note
        info["problem"] = details.problem
        info["app"] = source.isLocal ? otherApp(for: source.url).map { FileManager.default.displayName(atPath: $0.path) } : nil
        info["subtitles"] = details.subtitles.map { track -> [String: Any] in
            let language = Locale.current.localizedString(forLanguageCode: track.language) ?? track.language
            let unknown = track.language.isEmpty || track.language == "und"
            return [
                "label": track.name.isEmpty ? (unknown ? "Subtitles" : language) : track.name,
                "cues": track.cues.map { [$0.start, $0.end, $0.text] as [Any] },
            ]
        }
        return info
    }

    /// The app that opens the file, or the first other one when that is Tuff, or QuickTime Player,
    /// which plays no more than Tuff does.
    private static func otherApp(for url: URL) -> URL? {
        let passedOver = [Bundle.main.bundleIdentifier, "com.apple.QuickTimePlayerX"]
        let apps = [NSWorkspace.shared.urlForApplication(toOpen: url)].compactMap { $0 } + NSWorkspace.shared.urlsForApplications(toOpen: url)
        return apps.first { !passedOver.contains(Bundle(url: $0)?.bundleIdentifier) }
    }

    @MainActor
    private static func saveClip(_ source: VideoSource, span: ClosedRange<Double>, in webView: WKWebView) async -> String {
        do {
            let made = try await VideoClip.make(from: source, span: span, in: webView)
            defer { try? FileManager.default.removeItem(at: made) }
            var destination = DownloadManager.uniqueDestination(for: VideoClip.filename(for: source, span: span, ext: made.pathExtension))
            if AppSettings.shared.downloads.askWhereToSave {
                let panel = NSSavePanel()
                panel.directoryURL = destination.deletingLastPathComponent()
                panel.nameFieldStringValue = destination.lastPathComponent
                let answer = if let window = webView.window { await panel.beginSheetModal(for: window) } else { panel.runModal() }
                guard answer == .OK, let chosen = panel.url else { return "" }
                destination = chosen
                // The panel has asked about replacing it.
                if FileManager.default.fileExists(atPath: chosen.path) { _ = try FileManager.default.replaceItemAt(chosen, withItemAt: made); return "Clip saved" }
            }
            DownloadManager.prepareDestination(destination)
            try FileManager.default.moveItem(at: made, to: destination)
            return "Clip saved to \(destination.deletingLastPathComponent().lastPathComponent)"
        } catch {
            return "Couldn’t save the clip"
        }
    }
}
