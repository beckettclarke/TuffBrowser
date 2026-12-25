import Foundation

/// The page's side of picture in picture, in both apps: a small script in every frame, in Tuff's content world. It posts
/// `{ playing: true }` when a video starts, and `{ pip, playing }` when one enters or leaves picture in picture;
/// `__tuffPiP(mode)` does the entering and leaving, and answers with an `Outcome`.
enum PictureInPictureScript {
    static let handlerName = "tuffPiP"

    /// What the page script did when asked.
    enum Outcome: String {
        case entered, exited, none, failed
    }

    enum Mode: String {
        /// Leave PiP if a video is in it, else put the best video on the page into it.
        case toggle
        /// Only a video that is playing with sound, and is big enough to be the point of the page.
        case auto
        case exit
        /// Play on a video that WebKit paused as it left PiP (see `exitPaused` in the script).
        case resume
    }

    /// Actions the macOS custom Picture in Picture panel can ask the active PiP video to perform.
    enum ControlAction: String {
        case state
        case seek
        case skip
        case mute
        case volume
        case rate
        case play
        case pause
        case toggle
    }

    /// Snapshot of the PiP video's playback state, parsed from `__tuffPiPControl`.
    struct PlaybackSnapshot: Equatable {
        var currentTime: Double
        var duration: Double
        var paused: Bool
        var muted: Bool
        var volume: Double
        var playbackRate: Double
        var isLive: Bool

        init(
            currentTime: Double = 0,
            duration: Double = 0,
            paused: Bool = false,
            muted: Bool = false,
            volume: Double = 1,
            playbackRate: Double = 1,
            isLive: Bool = false
        ) {
            self.currentTime = currentTime
            self.duration = duration
            self.paused = paused
            self.muted = muted
            self.volume = volume
            self.playbackRate = playbackRate
            self.isLive = isLive
        }

        init?(dictionary: [String: Any]) {
            guard let currentTime = dictionary["currentTime"] as? Double,
                  let duration = dictionary["duration"] as? Double else { return nil }
            self.currentTime = max(0, currentTime.isFinite ? currentTime : 0)
            self.duration = max(0, duration.isFinite ? duration : 0)
            self.paused = (dictionary["paused"] as? Bool) ?? false
            self.muted = (dictionary["muted"] as? Bool) ?? false
            let vol = (dictionary["volume"] as? Double) ?? 1
            self.volume = min(1, max(0, vol.isFinite ? vol : 1))
            let rate = (dictionary["playbackRate"] as? Double) ?? 1
            self.playbackRate = min(4, max(0.25, rate.isFinite ? rate : 1))
            self.isLive = (dictionary["live"] as? Bool) ?? false
        }
    }

    static let source = #"""
    (function () {
      if (window.__tuffPiP) return;
      var bridge = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.tuffPiP;
      if (!bridge) return;

      function post(message) { try { bridge.postMessage(message); } catch (e) {} }

      function pipVideo() {
        var el = document.pictureInPictureElement;
        if (el) return el;
        var videos = document.getElementsByTagName('video');
        for (var i = 0; i < videos.length; i++) {
          if (videos[i].webkitPresentationMode === 'picture-in-picture') return videos[i];
        }
        return null;
      }

      // A video in a tab that isn't on screen is paused by WebKit as it leaves PiP, whichever way
      // it leaves (the window's "back to tab" button included). That pause comes with the video
      // already out of PiP mode, unlike one the user makes with the PiP window's own controls
      // (its close button pauses first), so it is remembered here: the video was still playing.
      var exitPaused = null;

      // On leaving PiP no video is in it any more, so `playing` comes from the event's video.
      function report(e) {
        var v = pipVideo();
        var subject = v || (e && e.target && e.target.tagName === 'VIDEO' ? e.target : null);
        post({ pip: !!v, playing: !!subject && (!subject.paused || subject === exitPaused) });
      }

      // `disablePictureInPicture` is ignored: sites (Netflix among them) set it to hide the
      // browser's own PiP button, but this only runs when the user asked for PiP.
      function canPiP(v) {
        if (v.readyState < 1 || !v.videoWidth) return false;
        return v.webkitSupportsPresentationMode ? v.webkitSupportsPresentationMode('picture-in-picture') : true;
      }

      function area(v) {
        var r = v.getBoundingClientRect();
        return Math.max(0, r.width) * Math.max(0, r.height);
      }

      // The video PiP should take: one that is playing beats one that isn't, then the biggest.
      function best(mode) {
        var videos = document.getElementsByTagName('video');
        var pick = null, pickScore = -1;
        for (var i = 0; i < videos.length; i++) {
          var v = videos[i];
          if (!canPiP(v)) continue;
          var playing = !v.paused && !v.ended;
          var size = area(v);
          if (mode === 'auto') {
            // Muted autoplay loops are decoration, not something you were watching.
            if (!playing || v.muted || v.volume === 0 || size < 200 * 120) continue;
          }
          var score = size + (playing ? 1e9 : 0);
          if (score > pickScore) { pick = v; pickScore = score; }
        }
        return pick;
      }

      // requestPictureInPicture() rejects while the flag is set, so it is cleared first (and left
      // cleared: setting it again on a video in PiP takes it out).
      async function enter(v) {
        if (v.disablePictureInPicture) v.disablePictureInPicture = false;
        if (v.requestPictureInPicture) {
          try { await v.requestPictureInPicture(); return; } catch (e) { if (!v.webkitSetPresentationMode) throw e; }
        }
        v.webkitSetPresentationMode('picture-in-picture');
      }

      async function exit(v) {
        if (document.pictureInPictureElement && document.exitPictureInPicture) await document.exitPictureInPicture();
        else v.webkitSetPresentationMode('inline');
      }

      window.__tuffPiP = async function (mode) {
        try {
          if (mode === 'resume') {
            var paused = exitPaused;
            exitPaused = null;
            if (!paused || !paused.paused) return 'none';
            await paused.play();
            return 'entered';
          }
          var current = pipVideo();
          if (current) {
            if (mode === 'auto') return 'none';
            await exit(current);
            return 'exited';
          }
          if (mode === 'exit') return 'none';
          if (mode === 'auto' && document.fullscreenElement) return 'none';
          var v = best(mode);
          if (!v) return 'none';
          await enter(v);
          return 'entered';
        } catch (e) {
          return 'failed';
        }
      };

      function snapshot(v) {
        var dur = v.duration;
        var live = !isFinite(dur) || dur <= 0;
        return {
          currentTime: isFinite(v.currentTime) ? v.currentTime : 0,
          duration: live ? 0 : dur,
          paused: !!v.paused,
          muted: !!v.muted || v.volume === 0,
          volume: isFinite(v.volume) ? v.volume : 1,
          playbackRate: isFinite(v.playbackRate) ? v.playbackRate : 1,
          live: live
        };
      }

      window.__tuffPiPControl = function (action, value) {
        var v = pipVideo();
        if (!v) return null;
        try {
          if (action === 'seek' && typeof value === 'number' && isFinite(value)) {
            var maxT = isFinite(v.duration) && v.duration > 0 ? v.duration : value;
            v.currentTime = Math.max(0, Math.min(maxT, value));
          } else if (action === 'skip' && typeof value === 'number' && isFinite(value)) {
            var base = isFinite(v.currentTime) ? v.currentTime : 0;
            var cap = isFinite(v.duration) && v.duration > 0 ? v.duration : 1e9;
            v.currentTime = Math.max(0, Math.min(cap, base + value));
          } else if (action === 'mute') {
            if (typeof value === 'boolean') v.muted = value;
            else v.muted = !v.muted;
            if (!v.muted && v.volume === 0) v.volume = 0.5;
          } else if (action === 'volume' && typeof value === 'number' && isFinite(value)) {
            var clamped = Math.max(0, Math.min(1, value));
            v.volume = clamped;
            v.muted = clamped === 0;
          } else if (action === 'rate' && typeof value === 'number' && isFinite(value)) {
            v.playbackRate = Math.max(0.25, Math.min(4, value));
          } else if (action === 'play') {
            var p = v.play();
            if (p && p.catch) p.catch(function () {});
          } else if (action === 'pause') {
            v.pause();
          } else if (action === 'toggle') {
            if (v.paused) {
              var p2 = v.play();
              if (p2 && p2.catch) p2.catch(function () {});
            } else {
              v.pause();
            }
          }
        } catch (e) {}
        return snapshot(v);
      };

      ['enterpictureinpicture', 'leavepictureinpicture', 'webkitpresentationmodechanged'].forEach(function (type) {
        document.addEventListener(type, function (e) { setTimeout(function () { report(e); }, 0); }, true);
      });
      document.addEventListener('pause', function (e) {
        var v = e.target;
        if (v.tagName === 'VIDEO' && v === document.pictureInPictureElement && v.webkitPresentationMode !== 'picture-in-picture') exitPaused = v;
      }, true);
      document.addEventListener('play', function (e) { if (e.target === exitPaused) exitPaused = null; }, true);
      // Lets the app know there's a video, and find one that plays in a subframe (an embedded player).
      document.addEventListener('play', function (e) {
        if (e.target && e.target.tagName === 'VIDEO') post({ playing: true });
      }, true);
    })();
    """#
}
