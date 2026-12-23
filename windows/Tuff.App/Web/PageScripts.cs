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

    /// <summary>The page's zoom. WebView2's own is out of reach of WinUI's control.</summary>
    public static string Zoom(double zoom) => $$"""
        (z => {
          if (window !== top) return;
          const set = () => { const root = document.documentElement; if (root) root.style.zoom = z === 1 ? '' : z; return root; };
          if (!set()) new MutationObserver((_, o) => { if (set()) o.disconnect(); }).observe(document, { childList: true });
        })({{zoom.ToString(CultureInfo.InvariantCulture)}});
        """;
}
