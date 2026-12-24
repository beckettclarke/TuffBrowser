using System.Text.Json;
using System.Text.Json.Nodes;
using Tuff.Model;

namespace Tuff;

/// <summary>Hides an element the user points at, for good: it becomes one of their own filter rules (Settings → Privacy). The picking is
/// the Mac's (Web/SiteMods.swift).</summary>
public static class Zapper
{
    public static async Task Start(Page page)
    {
        if (page.Core is not { } core || Addresses.Host(page.Tab.Url) is not { } host) return;
        page.View.Focus(Microsoft.UI.Xaml.FocusState.Programmatic);
        string answer;
        try { answer = await Engine.Devtools(core, "Runtime.evaluate", new JsonObject { ["expression"] = Script, ["awaitPromise"] = true, ["returnByValue"] = true }.ToJsonString()); }
        // The page went away in the meantime.
        catch (Exception e) { Log.Write($"Zapper: {e.Message}"); return; }
        var selector = JsonNode.Parse(answer)?["result"]?["value"] is JsonValue value && value.GetValueKind() == JsonValueKind.String ? value.GetValue<string>().Trim() : "";
        // It comes from the page, and must stay the one plain rule it's meant to be.
        if (selector.Length is 0 or > 500 || selector.Any(char.IsControl) || selector.Contains("##") || selector.Contains(":has-text") || selector.Contains("+js")) return;
        var site = host.StartsWith("www.") ? host[4..] : host;
        var rule = $"{site}##{selector}";
        var before = Blocker.MyRules;
        if (!before.Split('\n').Contains(rule)) App.Blocker.SetMyRules((before.Length == 0 || before.EndsWith('\n') ? before : before + "\n") + rule + "\n");
        page.Window.Toast("dot.circle.and.pointer.arrow", App.Settings.Current.Privacy.BlockAds ? $"Hidden on {site}" : "Hidden for now. It stays hidden while Tuff blocks ads.", "Undo", () =>
        {
            App.Blocker.SetMyRules(string.Join('\n', Blocker.MyRules.Split('\n').Where(line => line != rule)));
            page.Reload();
        });
    }

    private const string Script = """
        new Promise(done => {
          if (window.__tuffZapperCancel) { window.__tuffZapperCancel(); return done(null); }
          const box = document.createElement('div'), banner = document.createElement('div');
          box.style.cssText = 'all:initial;position:fixed;pointer-events:none;z-index:2147483646;border:2px solid #ff453a;background:rgba(255,69,58,0.16);border-radius:4px;display:none;box-sizing:border-box';
          banner.textContent = 'Click an element to hide it · Esc to cancel';
          banner.style.cssText = 'all:initial;position:fixed;top:14px;left:50%;transform:translateX(-50%);z-index:2147483647;background:rgba(24,24,28,0.94);color:#fff;font:500 13px "Segoe UI Variable Text","Segoe UI",sans-serif;padding:8px 15px;border-radius:999px;box-shadow:0 4px 16px rgba(0,0,0,0.3);pointer-events:none';
          document.documentElement.append(box, banner);
          let current = null;
          const isPage = el => !el || el === document.documentElement || el === document.body;
          const one = selector => { try { return document.querySelectorAll(selector).length === 1; } catch { return false; } };
          function selectorFor(el) {
            const parts = [];
            for (let node = el; node && node !== document.documentElement && parts.length < 5; node = node.parentElement) {
              if (node.id && one('#' + CSS.escape(node.id))) { parts.unshift('#' + CSS.escape(node.id)); break; }
              let part = node.localName;
              const names = [...node.classList].filter(c => c.length < 40 && !/^\d/.test(c)).slice(0, 2);
              if (names.length) part += '.' + names.map(c => CSS.escape(c)).join('.');
              const alike = [...node.parentElement?.children ?? []].filter(c => c.localName === node.localName);
              if (alike.length > 1) part += `:nth-of-type(${alike.indexOf(node) + 1})`;
              parts.unshift(part);
              if (one(parts.join(' > '))) break;
            }
            return parts.join(' > ');
          }
          function move(e) {
            const el = document.elementFromPoint(e.clientX, e.clientY);
            current = isPage(el) ? null : el;
            box.style.display = current ? 'block' : 'none';
            if (!current) return;
            const r = current.getBoundingClientRect();
            Object.assign(box.style, { left: r.left + 'px', top: r.top + 'px', width: r.width + 'px', height: r.height + 'px' });
          }
          function stop(e) { e.preventDefault(); e.stopImmediatePropagation(); }
          function click(e) {
            stop(e);
            const el = current;
            const selector = el && selectorFor(el);
            end(selector || null);
            if (el) el.style.setProperty('display', 'none', 'important');
          }
          function key(e) { if (e.key === 'Escape') { stop(e); end(null); } }
          const all = [['mousemove', move], ['pointerdown', stop], ['mousedown', stop], ['pointerup', stop], ['mouseup', stop], ['click', click], ['keydown', key]];
          function end(result) {
            for (const [name, run] of all) window.removeEventListener(name, run, true);
            box.remove(); banner.remove();
            delete window.__tuffZapperCancel;
            done(result);
          }
          for (const [name, run] of all) window.addEventListener(name, run, true);
          window.__tuffZapperCancel = () => end(null);
        })
        """;
}
