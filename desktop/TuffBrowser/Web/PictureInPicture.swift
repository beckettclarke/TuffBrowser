import AppKit
import WebKit

/// Picture in picture for page video.
///
/// WebKit ships with PiP switched off for every app but Safari: the preference behind it,
/// `allowsPictureInPictureMediaPlayback`, is private and defaults to false, which leaves sites'
/// own PiP buttons, the video context menu's "Enter Picture in Picture" and
/// `requestPictureInPicture()` all dead. `enable(_:)` turns it on.
///
/// A small script in every frame (`PictureInPictureScript`, in Tuff's content world, out of the page's reach) tells the
/// tab when one of its videos enters or leaves PiP, and does the entering and leaving when the
/// app asks: the menu command, the sidebar button, and popping a playing video out when you
/// switch away from its tab. Calls from the app count as a user gesture, which PiP requires.
enum PictureInPicture {
    static let handlerName = PictureInPictureScript.handlerName
    static let world = WebEngine.scriptWorld
    private static let handler = PictureInPictureMessageHandler()
    private static let installedScript = ExtensionContentScripts.makeScript(
        source: PictureInPictureScript.source, time: .atDocumentStart, mainFrameOnly: false,
        include: WebEngine.webAndFileURLPatterns, exclude: [], world: world
    )

    typealias Outcome = PictureInPictureScript.Outcome
    typealias Mode = PictureInPictureScript.Mode

    static func enable(_ preferences: WKPreferences) {
        guard preferences.responds(to: NSSelectorFromString("_setAllowsPictureInPictureMediaPlayback:")) else { return }
        preferences.setValue(true, forKey: "allowsPictureInPictureMediaPlayback")
        PictureInPicturePanel.install()
    }

    static func install(into controller: WKUserContentController) {
        controller.addUserScript(installedScript)
        controller.add(handler, contentWorld: world, name: handlerName)
    }

    /// Runs the page script in one frame (nil = the main frame).
    static func run(_ mode: Mode, in webView: WKWebView, frame: WKFrameInfo?, completion: @escaping (Outcome) -> Void) {
        webView.callAsyncJavaScript(
            "return window.__tuffPiP ? await window.__tuffPiP(mode) : 'none'",
            arguments: ["mode": mode.rawValue], in: frame, in: world
        ) { result in
            switch result {
            case .success(let value): completion((value as? String).flatMap(Outcome.init) ?? .none)
            case .failure(let error):
                ExtensionManager.shared.trace("pip \(mode.rawValue) script failed: \(error.localizedDescription)")
                completion(.none)
            }
        }
    }

    /// Runs a playback control or state query against the active PiP video in one frame.
    static func control(
        _ action: PictureInPictureScript.ControlAction,
        value: Any? = nil,
        in webView: WKWebView,
        frame: WKFrameInfo?,
        completion: @escaping (PictureInPictureScript.PlaybackSnapshot?) -> Void
    ) {
        var args: [String: Any] = ["action": action.rawValue]
        if let value { args["value"] = value }
        webView.callAsyncJavaScript(
            "return window.__tuffPiPControl ? window.__tuffPiPControl(action, typeof value === 'undefined' ? null : value) : null",
            arguments: args, in: frame, in: world
        ) { result in
            switch result {
            case .success(let raw):
                let snapshot = (raw as? [String: Any]).flatMap(PictureInPictureScript.PlaybackSnapshot.init)
                completion(snapshot)
            case .failure:
                completion(nil)
            }
        }
    }
}

final class PictureInPictureMessageHandler: NSObject, WKScriptMessageHandler {
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let tab = (message.webView as? TuffWebView)?.tab,
              let body = message.body as? [String: Any] else { return }
        let playing = (body["playing"] as? Bool) ?? false
        if let pip = body["pip"] as? Bool {
            tab.pictureInPictureDidChange(active: pip, playing: playing, frame: message.frameInfo)
        } else if playing, !message.frameInfo.isMainFrame {
            tab.mediaFrame = message.frameInfo
        }
    }
}

// MARK: - Tab

extension Tab {
    /// Puts the page's video into PiP, or takes it out. Calls back with what happened.
    func togglePictureInPicture(completion: ((PictureInPicture.Outcome) -> Void)? = nil) {
        runPictureInPicture(.toggle) { [weak self] outcome in
            if outcome == .entered { self?.enteredPictureInPictureAutomatically = false }
            completion?(outcome)
        }
    }

    /// Called when the tab stops being the one on screen: pops a video playing with sound out.
    func enterPictureInPictureAutomatically() {
        guard webView != nil, isPlayingAudio, !isMuted, !isInPictureInPicture else {
            ExtensionManager.shared.trace("pip auto skipped: awake=\(webView != nil) audio=\(isPlayingAudio) muted=\(isMuted) pip=\(isInPictureInPicture)")
            return
        }
        runPictureInPicture(.auto) { [weak self] outcome in
            ExtensionManager.shared.trace("pip auto: \(outcome.rawValue)")
            if outcome == .entered { self?.enteredPictureInPictureAutomatically = true }
        }
    }

    /// Called when the tab is back on screen: returns a video that went into PiP on its own.
    func leaveAutomaticPictureInPicture() {
        guard isInPictureInPicture, enteredPictureInPictureAutomatically else { return }
        enteredPictureInPictureAutomatically = false
        runPictureInPicture(.exit) { _ in }
    }

    /// Tries the main frame, then the frame PiP is in, then the last subframe that played video.
    private func runPictureInPicture(_ mode: PictureInPicture.Mode, completion: @escaping (PictureInPicture.Outcome) -> Void) {
        guard let webView else { completion(.none); return }
        var frames: [WKFrameInfo?] = [nil]
        if let frame = pictureInPictureFrame, !frame.isMainFrame { frames.insert(frame, at: 0) }
        if let frame = mediaFrame, !frame.isMainFrame { frames.append(frame) }

        func attempt(_ index: Int) {
            guard index < frames.count else { completion(.none); return }
            PictureInPicture.run(mode, in: webView, frame: frames[index]) { outcome in
                if outcome == .none { attempt(index + 1) } else { completion(outcome) }
            }
        }
        attempt(0)
    }

    /// Called synchronously from WebKit's `_webViewFullscreenMayReturnToInline:` when the user
    /// clicks the Picture in Picture window's "Back to Tab" button. Brings this tab and its
    /// window onto screen immediately so WebKit has an attached web view to return the video to.
    func returnFromPictureInPicture(webView: WKWebView) {
        enteredPictureInPictureAutomatically = false
        guard let browser else { return }
        if browser.commandBar != nil { browser.closeCommandBar() }
        if !browser.isOnScreen(self) {
            browser.select(self)
        }
        if let window = browser.window {
            if window.isMiniaturized { window.deminiaturize(nil) }
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
            window.contentView?.layoutSubtreeIfNeeded()
            WebStackView.showImmediately(webView, in: window)
        }
    }

    func pictureInPictureDidChange(active: Bool, playing: Bool, frame: WKFrameInfo) {
        if active {
            pictureInPictureFrame = frame
            PictureInPicturePanel.shared.attachTab(self, frame: frame)
        }
        guard active != isInPictureInPicture else { return }
        isInPictureInPicture = active
        guard !active else { return }
        PictureInPicturePanel.shared.detachTab(self)
        pictureInPictureFrame = nil
        enteredPictureInPictureAutomatically = false
        // The PiP window's close button pauses the video; its "back to the page" button leaves it
        // playing (or, in a tab that was in the background, paused by WebKit on the way out: the
        // page script knows). For the second, show the page it went back to, and carry on playing.
        if playing, let browser, !browser.isOnScreen(self) {
            browser.select(self)
            NSApp.activate()
            browser.window?.makeKeyAndOrderFront(nil)
            if let webView {
                PictureInPicture.run(.resume, in: webView, frame: frame) { _ in }
            }
        }
    }
}
