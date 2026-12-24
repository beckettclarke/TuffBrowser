import UIKit
import WebKit

/// Picture in picture for page video: from the page menu, and by itself when a tab with a video playing is left for
/// another, or Tuff is for the Home Screen (the script and the rules are the Mac app's, `PictureInPictureScript`).
///
/// WebKit doesn't float a video in a page as the app is left, and iOS takes the window away again if the app stops being
/// active within about 0.1 s of asking for it. So it's asked for as the finger sets off (`TuffApplication`).
///
/// A page off the screen is taken for hidden: WebKit pauses its video, which has nowhere to come back to either. So
/// while its video floats, the web view stays in the window, behind everything (`WebTab.stayBehind`).
@MainActor
enum PictureInPicture {
    static let world = WebEngine.scriptWorld
    private static let handler = Handler()
    private static let script = WKUserScript(source: PictureInPictureScript.source, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: world)

    static func install(into controller: WKUserContentController) {
        controller.addUserScript(script)
        controller.add(handler, contentWorld: world, name: PictureInPictureScript.handlerName)
    }

    private final class Handler: NSObject, WKScriptMessageHandler {
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let tab = (message.webView as? PageWebView)?.tab, let body = message.body as? [String: Any] else { return }
            let playing = body["playing"] as? Bool ?? false
            if let active = body["pip"] as? Bool {
                tab.pictureInPictureChanged(active: active, playing: playing, in: message.frameInfo)
            } else if playing {
                tab.videoStarted(in: message.frameInfo)
            }
        }
    }
}

/// What a tab knows of its page's video.
struct TabVideo {
    /// One has played since the page opened.
    var hasPlayed = false
    /// The last frame inside the page where one did.
    var frame: WKFrameInfo?
    var isFloating = false
    /// The frame whose video is floating.
    var floatingFrame: WKFrameInfo?
    /// It floats because its tab was left, so it goes back when the tab is shown again.
    var floatsByItself = false
    /// Asked to float, for a swipe to the Home Screen.
    var isLeaving = false
}

extension WebTab {
    /// Floats the page's video, or puts it back.
    func togglePictureInPicture() {
        Task {
            let outcome = await runPictureInPicture(.toggle)
            if outcome == .entered { video.floatsByItself = false }
            if outcome == .none || outcome == .failed {
                browser?.tell("pip", outcome == .none ? "There’s no video on this page to show" : "This video can’t be shown in Picture in Picture")
            }
        }
    }

    /// Another tab is about to show in its place.
    func leftScreen() {
        // An extension at work in it goes on.
        ExtensionDebugger.shared.stayInWindow(self)
        guard video.hasPlayed, let view = loadedWebView else { return }
        if video.isFloating { return stayBehind() }
        guard browser?.settings.autoPictureInPicture == true else { return }
        stayBehind()
        Task {
            // Not kept waiting by a page that doesn't answer.
            let giveUp = Task {
                try? await Task.sleep(for: .seconds(2))
                if !Task.isCancelled { stopStayingBehind(view) }
            }
            let outcome = await runPictureInPicture(.auto)
            giveUp.cancel()
            guard outcome == .entered else { return stopStayingBehind(view) }
            video.floatsByItself = true
            // Back on it before the video had left.
            if browser?.isShowing(self) == true { cameOnScreen() }
        }
    }

    /// A swipe to the Home Screen may have begun.
    func floatOnLeaving() {
        guard video.hasPlayed, !video.isFloating, !video.isLeaving else { return }
        video.isLeaving = true
        Task {
            let outcome = await runPictureInPicture(.auto)
            video.isLeaving = false
            if outcome == .entered { video.floatsByItself = true }
        }
    }

    func cameOnScreen() {
        guard video.floatsByItself else { return }
        video.floatsByItself = false
        Task { _ = await runPictureInPicture(.exit) }
    }

    func videoStarted(in frame: WKFrameInfo) {
        if !video.hasPlayed { video.hasPlayed = true }
        if !frame.isMainFrame { video.frame = frame }
    }

    func pictureInPictureChanged(active: Bool, playing: Bool, in frame: WKFrameInfo) {
        if active { video.floatingFrame = frame }
        guard active != video.isFloating else { return }
        video.isFloating = active
        guard !active else { return }
        video.floatingFrame = nil
        video.floatsByItself = false
        guard let browser, let view = loadedWebView, !browser.isShowing(self) else { return }
        // Closed, the video has been paused; still playing, it was sent back to its page.
        if playing, browser.allTabs.contains(where: { $0 === self }) {
            browser.showPage(self)
            Task { _ = await runPictureInPicture(.resume) }
        } else {
            stopStayingBehind(view)
        }
    }

    /// In the page, then the frame the floating video is in, then the last frame that played one.
    private func runPictureInPicture(_ mode: PictureInPictureScript.Mode) async -> PictureInPictureScript.Outcome {
        guard let view = loadedWebView else { return .none }
        var frames: [WKFrameInfo?] = [nil]
        if let frame = video.floatingFrame, !frame.isMainFrame { frames.insert(frame, at: 0) }
        if let frame = video.frame { frames.append(frame) }
        for frame in frames {
            let answer = try? await view.callAsyncJavaScript("return window.__tuffPiP ? await window.__tuffPiP(mode) : 'none'",
                                                             arguments: ["mode": mode.rawValue], in: frame, contentWorld: PictureInPicture.world)
            if let outcome = (answer as? String).flatMap(PictureInPictureScript.Outcome.init), outcome != .none { return outcome }
        }
        return .none
    }

    /// Behind everything in the window it's in, at the size it has there.
    private func stayBehind() {
        guard let view = loadedWebView, let root = view.window?.rootViewController?.view, view.superview !== root else { return }
        let frame = view.convert(view.bounds, to: root)
        root.insertSubview(view, at: 0)
        view.frame = frame
    }

    /// Out of the window, unless a pane has taken it back.
    func stopStayingBehind(_ view: WKWebView) {
        if let root = view.window?.rootViewController?.view, view.superview === root { view.removeFromSuperview() }
    }
}

extension Browser {
    /// A finger is on its way up from the bottom edge.
    func startedLeaving() {
        guard settings.autoPictureInPicture, let tab = selectedTab, isShowing(tab) else { return }
        tab.floatOnLeaving()
    }

    /// That finger has lifted, or iOS has taken the swipe over. If Tuff is still there after all, the video goes back.
    func mayHaveStayed() {
        Task {
            try? await Task.sleep(for: .seconds(0.6))
            if UIApplication.shared.applicationState == .active { cameBack() }
        }
    }

    func cameBack() {
        if let tab = selectedTab, isShowing(tab) { tab.cameOnScreen() }
    }
}
