using System.Globalization;
using Tuff.Model;

namespace Tuff;

/// <summary>What Tuff adds to every page. It runs in the page's own world, so nothing here may know or do anything a page
/// mustn't: what needs that goes in Tuff Shield.</summary>
public static class PageScripts
{
    /// <summary>Says whether the page used a key that's also one of Tuff's shortcuts (`Keyboard`): stopped it, or edited text with
    /// it, as Ctrl+B does in an editor. It hears the key first, as a page may keep it from everybody else, and looks once the page has had its turn.</summary>
    public const string Keys = """
        (() => {
          const post = window.chrome?.webview?.postMessage?.bind(window.chrome.webview);
          if (!post) return;
          const later = window.setTimeout.bind(window), listen = window.addEventListener.bind(window), unlisten = window.removeEventListener.bind(window);
          listen('keydown', e => {
            if (!e.isTrusted || !(e.ctrlKey || e.altKey || /^(F\d+|Escape)$/.test(e.key))) return;
            let edited = false;
            const edit = () => { edited = true; };
            listen('beforeinput', edit, true);
            later(() => { unlisten('beforeinput', edit, true); post({ tuff: 'key', taken: e.defaultPrevented || edited }); });
          }, true);
        })();
        """;

    /// <summary>Says when the page uses the camera or microphone, or floats a video, and can pause and stop the first two. While they're
    /// paused, the page's own switch for a track is only remembered.</summary>
    public const string Capture = """
        (() => {
          const view = window.chrome?.webview, media = window.MediaDevices?.prototype;
          if (!view?.postMessage) return;
          const post = view.postMessage.bind(view);
          const float = on => post({ tuff: 'float', on });
          document.addEventListener('enterpictureinpicture', () => float(true), true);
          document.addEventListener('leavepictureinpicture', e => setTimeout(() => post({ tuff: 'float', on: false, playing: !e.target.paused })), true);
          if (!media?.getUserMedia) return;
          const live = new Set(), wanted = new Map();
          const tracks = MediaStreamTrack.prototype, enabled = Object.getOwnPropertyDescriptor(tracks, 'enabled');
          let paused = false;
          Object.defineProperty(tracks, 'enabled', { ...enabled, get: new Proxy(enabled.get, { apply: (target, self, args) => wanted.has(self) ? wanted.get(self) : Reflect.apply(target, self, args) }),
            set: new Proxy(enabled.set, { apply(target, self, args) { if (wanted.has(self)) wanted.set(self, !!args[0]); else Reflect.apply(target, self, args); } }) });
          const pause = track => { if (!wanted.has(track)) { wanted.set(track, enabled.get.call(track)); enabled.set.call(track, false); } };
          const resume = () => { for (const [track, on] of wanted) enabled.set.call(track, on); wanted.clear(); };
          const add = track => { live.add(track); track.addEventListener('ended', say); if (paused) pause(track); };
          // A copy records as well.
          tracks.clone = new Proxy(tracks.clone, { apply(target, self, args) {
            const copy = Reflect.apply(target, self, args);
            if (live.has(self)) { if (wanted.has(self)) enabled.set.call(copy, wanted.get(self)); add(copy); }
            return copy;
          } });
          MediaStream.prototype.clone = new Proxy(MediaStream.prototype.clone, { apply(target, self, args) {
            return self.getTracks().some(t => live.has(t)) ? new MediaStream(self.getTracks().map(t => t.clone())) : Reflect.apply(target, self, args);
          } });
          const say = () => {
            for (const track of live) if (track.readyState === 'ended') { live.delete(track); wanted.delete(track); }
            if (!live.size) paused = false;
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
              stream.getTracks().forEach(add);
              say();
            }, () => {});
            return asked;
          } });
          view.addEventListener('message', e => {
            if (e.data?.tuff === 'capture.pause') { paused = live.size > 0; if (paused) live.forEach(pause); return; }
            if (e.data?.tuff === 'capture.resume') { paused = false; resume(); return; }
            if (e.data?.tuff !== 'capture.stop') return;
            for (const track of live) { stop.call(track); track.dispatchEvent(new Event('ended')); }
            say();
          });
        })();
        """;

    /// <summary>Says when a page has drawn something, once.</summary>
    public const string Paint = """
        (() => {
          const view = window.chrome?.webview;
          if (window !== top || !view?.postMessage) return;
          const post = view.postMessage.bind(view);
          try { new PerformanceObserver((_, o) => { o.disconnect(); post({ tuff: 'paint' }); }).observe({ type: 'paint', buffered: true }); } catch {}
          // A file the browser shows by itself: Tuff has pages for those (`Viewer`).
          if (/^text\/(?!html|xml|css|javascript)|^image\/(?!svg)|^application\/pdf|json|markdown/.test(document.contentType)) addEventListener('DOMContentLoaded', () => post({ tuff: 'file', type: document.contentType }));
        })();
        """;

    /// <summary>Whether the page would ask before it's left (`beforeunload`). The browser only asks a page that goes elsewhere, not one that's closed. As
    /// in the browser itself, a page the user has done nothing in has no say.</summary>
    public const string Leaving = """
        (() => {
          if (!navigator.userActivation?.hasBeenActive) return false;
          const e = document.createEvent('BeforeUnloadEvent');
          e.initEvent('beforeunload', false, true);
          EventTarget.prototype.dispatchEvent.call(window, e);
          return e.defaultPrevented || e.returnValue !== '';
        })()
        """;

    /// <summary>Remembers which text editors the user has changed, for `Typed`. The Mac's `contentEditableTrackingSource` (Model/Tab.swift): nothing here
    /// may ask how the page is laid out while the user types.</summary>
    public const string Typing = """
        (() => {
          const initial = new WeakMap(), dirty = new WeakSet();
          const clean = text => (text || '').replace(/[\u200B-\u200D\uFEFF]/g, '').trim();
          const editor = target => {
            if (!(target instanceof Element) || target instanceof HTMLInputElement || target instanceof HTMLTextAreaElement) return null;
            if (document.designMode === 'on') return document.body;
            if (!target.closest('[contenteditable]')) return null;
            let el = target;
            while (el && !el.isContentEditable) el = el.parentElement;
            return el;
          };
          const remember = e => { const el = editor(e.target); if (el && !initial.has(el)) initial.set(el, clean(el.textContent)); };
          document.addEventListener('focusin', remember, true);
          document.addEventListener('beforeinput', remember, true);
          document.addEventListener('input', e => { const el = editor(e.target); if (el) dirty.add(el); }, true);
          // One that was emptied (a message that was sent) has nothing to lose, whatever markup it's left with.
          Object.defineProperty(window, '__tuffChanged', { value: el => {
            if (!dirty.has(el)) return false;
            const now = clean(el.textContent);
            return now.length > 0 && !(initial.has(el) && now === initial.get(el)) && clean(el.innerText || el.textContent).length > 0;
          } });
        })();
        """;

    /// <summary>Whether a frame has something typed in it that nobody sent: 2 in a field, 1 in a text editor, 0 for nothing. The Mac's `unsavedInputScript`.</summary>
    public const string Typed = """
        (() => {
          const skip = new Set(['hidden', 'submit', 'button', 'reset', 'image', 'file', 'checkbox', 'radio', 'range', 'color', 'search']);
          for (const el of document.querySelectorAll('textarea, input')) {
            if (skip.has((el.type || '').toLowerCase()) || el.disabled || el.readOnly) continue;
            const role = (el.getAttribute('role') || '').toLowerCase();
            if (role === 'searchbox' || role === 'combobox' || el.closest('[role="search"]')) continue;
            if (el.value && el.value.trim().length > 0 && el.value !== el.defaultValue) return 2;
          }
          const changed = window.__tuffChanged;
          if (!changed) return 0;
          for (const el of document.querySelectorAll('[contenteditable]')) if (el.isContentEditable && changed(el)) return 1;
          // A frame in design mode (older editors) is one editor.
          return document.designMode === 'on' && document.body && changed(document.body) ? 1 : 0;
        })()
        """;

    /// <summary>Holds back video and sound that start by themselves. `sites` have their own choice, by origin. Nothing at all where every
    /// site may. The browser's own rule can't be changed once it runs, nor for one site.</summary>
    public static string Autoplay(AutoplayPolicy policy, IReadOnlyDictionary<string, string> sites) => policy == AutoplayPolicy.Allow && sites.Count == 0 ? "" : $$"""
        ((usual, sites) => {
          const above = location.ancestorOrigins, site = above?.length ? above[above.length - 1] : location.origin;
          const policy = sites[site] ?? usual;
          if (policy === 'allow') return;
          const started = new WeakSet();
          const may = el => {
            if (started.has(el)) return true;
            if (navigator.userActivation?.isActive) { started.add(el); return true; }
            return policy === 'muted' && (el.muted || el.volume === 0);
          };
          const media = HTMLMediaElement.prototype, pause = media.pause;
          media.play = new Proxy(media.play, { apply: (play, el, args) => el instanceof HTMLMediaElement && !may(el)
            ? Promise.reject(new DOMException('play() failed because the user didn\'t interact with the document first.', 'NotAllowedError')) : Reflect.apply(play, el, args) });
          const check = e => { if (e.target instanceof HTMLMediaElement && !e.target.paused && !may(e.target)) pause.call(e.target); };
          document.addEventListener('play', check, true);
          document.addEventListener('volumechange', check, true);
        })('{{policy.ToString().ToLowerInvariant()}}', {{System.Text.Json.JsonSerializer.Serialize(new Dictionary<string, string>(sites), ModelJson.Default.DictionaryStringString)}});
        """;

    /// <summary>Floats what the user was watching, not something small or silent.</summary>
    public const string FloatItself = """
        (async () => {
          if (document.pictureInPictureElement || document.fullscreenElement) return false;
          const v = [...document.querySelectorAll('video')].filter(v => v.readyState > 0 && !v.paused && !v.ended && !v.muted && v.volume > 0 && v.clientWidth * v.clientHeight >= 200 * 120)
            .sort((a, b) => b.clientWidth * b.clientHeight - a.clientWidth * a.clientHeight)[0];
          if (!v) return false;
          if (v.disablePictureInPicture) v.disablePictureInPicture = false;
          await v.requestPictureInPicture();
          return true;
        })()
        """;

    /// <summary>The colour of what's painted along the page's top: the Mac's `headerColorScript` (Web/Tab+Web.swift).</summary>
    public const string HeaderColor = """
        (() => {
          const solid = (c) => {
            const m = /^rgba?\(([^)]+)\)$/.exec(c || '');
            if (!m) return false;
            const p = m[1].split(/[\s,\/]+/).filter(Boolean).map(Number);
            return p.length < 4 || p[3] >= 0.6;
          };
          const loadingBar = (el) => {
            for (; el && el.getBoundingClientRect().height <= 6; el = el.parentElement) {
              if (/^(fixed|absolute)$/.test(getComputedStyle(el).position)) return true;
            }
            return false;
          };
          const paint = (el) => {
            for (; el && el.nodeType === 1; el = el.parentElement) {
              const cs = getComputedStyle(el);
              if (solid(cs.backgroundColor)) return cs.backgroundColor;
              if (cs.backgroundImage && cs.backgroundImage !== 'none' && el !== document.body && el !== document.documentElement) return '';
            }
            return null;
          };
          const w = innerWidth;
          const seen = [];
          for (const x of [w * 0.5, w * 0.2, w * 0.8]) {
            const c = paint(document.elementsFromPoint(x, 1).find((el) => !loadingBar(el)));
            if (c === '') return '';
            if (c) seen.push(c);
          }
          if (seen.length) {
            const counts = {};
            for (const c of seen) counts[c] = (counts[c] || 0) + 1;
            return Object.keys(counts).sort((a, b) => counts[b] - counts[a])[0];
          }
          for (const el of [document.body, document.documentElement]) {
            if (el && solid(getComputedStyle(el).backgroundColor)) return getComputedStyle(el).backgroundColor;
          }
          return '';
        })()
        """;

    /// <summary>The same, or without a colour there the page's `theme-color`, or what an empty page looks like.</summary>
    public const string TopColor = $$"""
        (() => {
          const painted = {{HeaderColor}}
          if (painted) return painted;
          const named = [...document.querySelectorAll('meta[name="theme-color"]')].find(m => m.content && (!m.media || matchMedia(m.media).matches));
          if (named) {
            const brush = new OffscreenCanvas(1, 1).getContext('2d');
            brush.fillStyle = named.content;
            if (/^#[0-9a-f]{6}$/.test(brush.fillStyle)) return brush.fillStyle;
          }
          const scheme = getComputedStyle(document.documentElement).colorScheme;
          return scheme.includes('dark') && matchMedia('(prefers-color-scheme: dark)').matches ? 'rgb(18, 18, 18)' : 'rgb(255, 255, 255)';
        })()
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
