import AppKit
import WebKit

/// Let the pointer reveal the menu bar over a full-screen video, even on a Mac set to
/// always show it. WebKit gives the page its own window and Space for the duration.
enum FullScreenVideo {
    static func install() {
        // WebKit has made the web view first responder in its new window. AppKit uses
        // the window's menu bar setting as the transition ends, before .inFullscreen.
        NotificationCenter.default.addObserver(
            forName: NSWindow.willEnterFullScreenNotification, object: nil, queue: .main
        ) { note in
            guard let window = note.object as? NSWindow, let view = window.firstResponder as? TuffWebView,
                  view.fullscreenState == .enteringFullscreen,
                  let controller = read(window, "_fullScreenContentController"),
                  read(controller, "hasAlwaysVisibleMenuBar") as? Bool == true,
                  controller.responds(to: NSSelectorFromString("setHasAlwaysVisibleMenuBar:")) else { return }
            if view.tab?.video != nil {
                controller.setValue(false, forKey: "hasAlwaysVisibleMenuBar")
            } else {
                checkPlayer(in: view, frame: nil, controller: controller)
            }
        }
    }

    // AppKit's private full-screen properties can be absent on another macOS version.
    private static func read(_ object: NSObject, _ key: String) -> NSObject? {
        guard object.responds(to: NSSelectorFromString(key)) else { return nil }
        return object.value(forKey: key) as? NSObject
    }

    private static func checkPlayer(in view: WKWebView, frame: WKFrameInfo?, controller: NSObject) {
        view.evaluateJavaScript(playerScript, in: frame, in: WebEngine.scriptWorld) { [weak view, weak controller] result in
            guard let view, let controller, case .success(let kind as String) = result,
                  view.fullscreenState == .enteringFullscreen || view.fullscreenState == .inFullscreen else { return }
            if kind == "video" {
                autoHideMenuBar(controller, state: view.fullscreenState)
            } else if kind == "frame", frame == nil {
                // A cross-origin player can see its own full-screen element even when
                // the main document sees only an iframe.
                view.allFrames { [weak view, weak controller] frames in
                    guard let view, let controller else { return }
                    for child in frames ?? [] where !child.isMainFrame {
                        checkPlayer(in: view, frame: child, controller: controller)
                    }
                }
            }
        }
    }

    // .autoHideMenuBar alone loses to "Always Show". A busy page can answer after AppKit
    // has applied the controller's setting. Only then change the running presentation
    // directly. Doing both can stop the menu bar appearing when the pointer reaches it.
    private static func autoHideMenuBar(_ controller: NSObject, state: WKWebView.FullscreenState) {
        if state == .enteringFullscreen {
            controller.setValue(false, forKey: "hasAlwaysVisibleMenuBar")
            return
        }
        guard let space = read(controller, "space"), let presentation = read(space, "presentationInstance"),
              presentation.responds(to: NSSelectorFromString("setHasAlwaysVisibleMenuBar:")) else { return }
        presentation.setValue(false, forKey: "hasAlwaysVisibleMenuBar")
    }

    // Players like YouTube and Netflix put the controls and video in full screen together.
    // Ignore small or hidden videos elsewhere in a full-screen document.
    static let playerScript = """
    (() => {
      let root = document.fullscreenElement || document.webkitFullscreenElement;
      while (root?.shadowRoot?.fullscreenElement) root = root.shadowRoot.fullscreenElement;
      if (root instanceof HTMLIFrameElement) return 'frame';
      if (root instanceof HTMLVideoElement) return 'video';
      for (const video of (root || document).querySelectorAll('video')) {
        if (!root) {
          if (video.webkitDisplayingFullscreen) return 'video';
          continue;
        }
        const r = video.getBoundingClientRect();
        const w = Math.min(innerWidth, r.right) - Math.max(0, r.left);
        const h = Math.min(innerHeight, r.bottom) - Math.max(0, r.top);
        if (w > 0 && h > 0 && (w >= innerWidth / 2 || h >= innerHeight / 2)
            && video.checkVisibility({ visibilityProperty: true, opacityProperty: true })) return 'video';
      }
      return 'other';
    })()
    """
}
