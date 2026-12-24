using System.Globalization;

namespace Tuff;

/// <summary>What Tuff adds to every page. It runs in the page's own world, so nothing here may know or do anything a page
/// mustn't: what needs that goes in Tuff Shield.</summary>
public static class PageScripts
{
    /// <summary>Says whether the page used a key that's also one of Tuff's shortcuts (`Keyboard`). It listens last, so the page
    /// has had its turn.</summary>
    public const string Keys = """
        (() => {
          const post = window.chrome?.webview?.postMessage?.bind(window.chrome.webview);
          if (!post) return;
          addEventListener('keydown', e => {
            if (!e.isTrusted || !(e.ctrlKey || e.altKey || /^F\d+$/.test(e.key))) return;
            post({ tuff: 'key', taken: e.defaultPrevented });
          });
        })();
        """;

    /// <summary>Says when the page uses the camera or microphone, or floats a video, and can stop the first two.</summary>
    public const string Capture = """
        (() => {
          const view = window.chrome?.webview, media = window.MediaDevices?.prototype;
          if (!view?.postMessage) return;
          const post = view.postMessage.bind(view);
          const float = on => post({ tuff: 'float', on });
          document.addEventListener('enterpictureinpicture', () => float(true), true);
          document.addEventListener('leavepictureinpicture', () => float(false), true);
          if (!media?.getUserMedia) return;
          const live = new Set();
          const say = () => {
            for (const track of live) if (track.readyState === 'ended') live.delete(track);
            const kinds = [...live].map(t => t.kind);
            post({ tuff: 'capture', camera: kinds.includes('video'), microphone: kinds.includes('audio') });
          };
          const stop = MediaStreamTrack.prototype.stop;
          MediaStreamTrack.prototype.stop = new Proxy(stop, { apply(target, self, args) {
            Reflect.apply(target, self, args);
            if (live.has(self)) say();
          } });
          media.getUserMedia = new Proxy(media.getUserMedia, { apply(target, self, args) {
            const asked = Reflect.apply(target, self, args);
            asked.then(stream => {
              for (const track of stream.getTracks()) { live.add(track); track.addEventListener('ended', say); }
              say();
            }, () => {});
            return asked;
          } });
          view.addEventListener('message', e => {
            if (e.data?.tuff !== 'capture.stop') return;
            for (const track of live) { stop.call(track); track.dispatchEvent(new Event('ended')); }
            say();
          });
        })();
        """;

    /// <summary>The page's zoom. WebView2's own is out of reach of WinUI's control.</summary>
    public static string Zoom(double zoom) => $$"""
        (z => {
          if (window !== top) return;
          const set = () => { const root = document.documentElement; if (root) root.style.zoom = z === 1 ? '' : z; return root; };
          if (!set()) new MutationObserver((_, o) => { if (set()) o.disconnect(); }).observe(document, { childList: true });
        })({{zoom.ToString(CultureInfo.InvariantCulture)}});
        """;
}
