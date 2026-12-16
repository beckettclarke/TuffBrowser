import AppKit
import SwiftUI
import WebKit

/// A web app's title bar: the traffic lights, Back / Forward / Reload, the page's title (and
/// the site, while the window is away on another one, such as a sign-in page), and Open in Tuff.
/// It takes the page's colour, as the Seamless background does in Tuff.
struct WebAppTitleBar: View {
    @Environment(BrowserState.self) private var state
    static let height: CGFloat = 38

    var body: some View {
        let tab = state.selectedTab
        let url = tab?.url
        let away = url.map { !WebAppMode.keeps($0) } ?? false
        ZStack {
            VStack(spacing: 0) {
                Text(tab.map { $0.displayTitle.isEmpty ? (WebAppMode.current?.name ?? "") : $0.displayTitle } ?? WebAppMode.current?.name ?? "")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.primary.opacity(0.86))
                    .lineLimit(1)
                if away, let host = url?.displayHost {
                    HStack(spacing: 3) {
                        if url?.scheme == "https" {
                            Image(systemName: "lock.fill").font(.system(size: 8, weight: .semibold))
                        }
                        Text(host).font(.system(size: 10.5, weight: .medium))
                    }
                    .foregroundStyle(.primary.opacity(0.55))
                    .lineLimit(1)
                }
            }
            .padding(.horizontal, 150)
            .allowsHitTesting(false)

            HStack(spacing: 2) {
                // Room for the traffic lights, which the window controller centres in this bar.
                Color.clear.frame(width: state.isFullscreen ? 4 : 72, height: 1)
                IconButton(symbol: "chevron.left", size: 12, weight: .semibold, side: 26, help: MenuShortcuts.help("Back", #selector(AppDelegate.goBack(_:))),
                           disabled: !(tab?.canGoBack ?? false)) { tab?.goBack() }
                IconButton(symbol: "chevron.right", size: 12, weight: .semibold, side: 26, help: MenuShortcuts.help("Forward", #selector(AppDelegate.goForward(_:))),
                           disabled: !(tab?.canGoForward ?? false)) { tab?.goForward() }
                if tab?.isLoading == true {
                    IconButton(symbol: "xmark", size: 11, weight: .semibold, side: 26, help: MenuShortcuts.help("Stop", #selector(AppDelegate.stopLoading(_:)))) { tab?.stop() }
                } else {
                    IconButton(symbol: "arrow.clockwise", size: 11.5, weight: .semibold, side: 26, help: MenuShortcuts.help("Reload", #selector(AppDelegate.reload(_:))),
                               disabled: url == nil) { tab?.reload() }
                }
                Spacer(minLength: 0)
                IconButton(symbol: "arrow.up.forward.square", size: 12.5, weight: .medium, side: 26, help: "Open in Tuff",
                           disabled: url == nil) {
                    if let url { WebAppMode.openInBrowser([url]) }
                }
                .padding(.trailing, 8)
            }
        }
        .frame(height: Self.height)
        .background(WindowDragArea())
    }
}

/// `navigator.setAppBadge()` / `clearAppBadge()` for a web app's pages: the count goes on its
/// Dock icon. Only web apps get the script; Tuff's own tabs have no icon of their own to badge.
enum WebAppBadge {
    static let handlerName = "tuffAppBadge"

    private static let installedScript = WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page)

    static func install(into controller: WKUserContentController) {
        guard WebAppMode.isActive else { return }
        controller.addUserScript(installedScript)
        controller.add(Handler(), contentWorld: .page, name: handlerName)
    }

    private final class Handler: NSObject, WKScriptMessageHandler {
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.frameInfo.isMainFrame, let value = (message.body as? NSNumber)?.intValue else { return }
            MainActor.assumeIsolated { WebAppMode.setBadge(value) }
        }
    }

    private static let script = #"""
    (function () {
      var bridge = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.tuffAppBadge;
      if (!bridge || typeof Navigator === 'undefined') return;
      function post(value) { try { bridge.postMessage(value); } catch (e) {} return Promise.resolve(); }
      function define(name, fn) {
        Object.defineProperty(Navigator.prototype, name, { configurable: true, writable: true, value: fn });
      }
      define('setAppBadge', function setAppBadge(contents) {
        if (contents === undefined) return post(-1);
        var n = Number(contents);
        if (!isFinite(n) || n < 0) return Promise.reject(new TypeError('The badge must be a number of 0 or more.'));
        return post(Math.min(Math.floor(n), 2147483647));
      });
      define('clearAppBadge', function clearAppBadge() { return post(0); });
    })();
    """#
}
