import WebKit

/// What a page tells macOS about its player through the Media Session API, kept where Tuff can
/// ask for it: the sidebar's media card reads the song's position from it.
///
/// Pages can only write their position (`setPositionState`), never read it back, so a small
/// script in the page's world wraps that call and keeps the last state. Main frames only, at
/// document start; it adds no listeners and does nothing until the page calls these functions.
/// Tuff reaches it through a property whose name changes every launch, so pages can't count on it.
enum MediaSessionHook {
    /// The hidden property on `MediaSession.prototype` that answers Tuff.
    static let key = "__tuffMedia" + String(UInt64.random(in: 0...UInt64.max), radix: 36)

    private static let installedScript = WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page)

    static func install(into controller: WKUserContentController) {
        controller.addUserScript(installedScript)
    }

    private static let script = """
    (function () {
      var S = window.MediaSession;
      if (!S || !S.prototype || S.prototype.hasOwnProperty('\(key)')) return;
      var proto = S.prototype, position = null;
      var setPosition = proto.setPositionState;
      if (typeof setPosition === 'function') {
        proto.setPositionState = function setPositionState(state) {
          var result = setPosition.apply(this, arguments);
          position = state && state.duration > 0 && isFinite(state.duration)
            ? { duration: +state.duration, position: +(state.position || 0), at: performance.now() }
            : null;
          return result;
        };
      }
      Object.defineProperty(proto, '\(key)', {
        value: function () {
          return position && { duration: position.duration, position: position.position, age: performance.now() - position.at };
        }
      });
    })();
    """
}
