import WebKit

/// What a page tells macOS about its player through the Media Session API, kept where Tuff can
/// ask for it: the sidebar's media card reads the song's position from it and presses the page's
/// own previous / next track buttons through it.
///
/// Pages can only write these (`setPositionState`, `setActionHandler`), never read them back, so
/// a small script in the page's world wraps those two calls and keeps what they were given. Main
/// frames only, at document start; it adds no listeners and does nothing until the page calls them.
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
      var proto = S.prototype, position = null, handlers = Object.create(null);
      var setAction = proto.setActionHandler, setPosition = proto.setPositionState;
      if (typeof setAction === 'function') {
        proto.setActionHandler = function setActionHandler(action, handler) {
          var result = setAction.apply(this, arguments);
          if (typeof handler === 'function') handlers[action] = handler; else delete handlers[action];
          return result;
        };
      }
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
        // With an action, runs the page's handler for it (true if there was one); without, says
        // where the song is and which actions the page handles.
        value: function (action) {
          if (action) {
            var handler = handlers[action];
            if (!handler) return false;
            var details = { action: action };
            if (action === 'seekbackward' || action === 'seekforward') details.seekOffset = 10;
            try { handler.call(this, details); } catch (e) { console.error(e); }
            return true;
          }
          return {
            progress: position && { duration: position.duration, position: position.position, age: performance.now() - position.at },
            actions: Object.keys(handlers)
          };
        }
      });
    })();
    """
}
