import WebKit

/// What a page tells macOS about its player through the Media Session API, kept where Tuff can
/// ask for it: the sidebar's media card reads the song's position from it and presses the page's
/// own previous / next track buttons through it.
///
/// Pages can only write these (`setPositionState`, `setActionHandler`), never read them back, so
/// a small script in the page's world wraps those two calls and keeps what they were given. It
/// also wraps `HTMLMediaElement.play` to remember (weakly) the last few players started: Spotify
/// plays from an `<audio>` that isn't in the document, while the one `<video>` in it is a muted
/// few-second loop behind the cover (its Canvas), whose times the card showed as the song's.
/// Main frames only, at document start; it adds no listeners and does nothing until the page calls
/// these. Tuff reaches it through a property whose name changes every launch.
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
      var proto = S.prototype, position = null, handlers = Object.create(null), started = [];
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
      var M = window.HTMLMediaElement, play = M && M.prototype.play;
      if (typeof play === 'function' && typeof WeakRef === 'function') {
        M.prototype.play = function play_() {
          var element = this;
          if (!started.some(function (ref) { return ref.deref() === element; })) {
            started.push(new WeakRef(element));
            if (started.length > 8) started.shift();
          }
          return play.apply(this, arguments);
        };
        Object.defineProperty(M.prototype.play, 'name', { value: 'play' });
      }
      // The player you'd be hearing: one with sound and a length, playing if one is.
      function player() {
        var list = [];
        started.forEach(function (ref) { var e = ref.deref(); if (e) list.push(e); });
        Array.prototype.forEach.call(document.querySelectorAll('video, audio'), function (e) {
          if (list.indexOf(e) < 0) list.push(e);
        });
        list = list.filter(function (e) { return !e.muted && e.volume > 0 && isFinite(e.duration) && e.duration > 0; });
        return list.filter(function (e) { return !e.paused && !e.ended; })[0]
          || list.filter(function (e) { return e.currentTime > 0; })[0] || null;
      }
      Object.defineProperty(proto, '\(key)', {
        // No command: where the song is and which actions the page handles. 'skip': moves the
        // player by `delta` seconds. Any other: runs the page's handler for that action ('play' /
        // 'pause' without one play or pause the player itself).
        // Both return whether there was something to do it to.
        value: function (command, delta) {
          if (command === 'skip') {
            var target = player();
            if (!target) return false;
            target.currentTime = Math.min(Math.max(target.currentTime + delta, 0), target.duration);
            return true;
          }
          if (command) {
            var handler = handlers[command];
            if (!handler && (command === 'play' || command === 'pause')) {
              var media = player();
              if (!media) return false;
              if (command === 'pause') media.pause(); else media.play().catch(function () {});
              return true;
            }
            if (!handler) return false;
            var details = { action: command };
            if (command === 'seekbackward' || command === 'seekforward') details.seekOffset = 10;
            try { handler.call(this, details); } catch (e) { console.error(e); }
            return true;
          }
          var element = player();
          return {
            progress: position
              ? { duration: position.duration, position: position.position, age: performance.now() - position.at }
              : element && { duration: element.duration, position: element.currentTime, age: 0 },
            actions: Object.keys(handlers),
            seekable: !!element,
            video: !!element && element.tagName === 'VIDEO' && element.isConnected && element.videoWidth > 0 && element.offsetWidth > 0
          };
        }
      });
    })();
    """
}
