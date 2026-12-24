using System.Text.Json;
using System.Text.Json.Nodes;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.Web.WebView2.Core;
using Tuff.Model;
using Windows.Foundation;

namespace Tuff;

/// <summary>What a click on an extension's button does. WebView2 has no toolbar, so Tuff asks the extension (through its own page in
/// it, `ExtensionLayer.Page`) what the button should do, then shows its popup on a card or passes the click to its worker.</summary>
public sealed class ExtensionPopup
{
    private readonly MainWindow _window;
    private readonly ExtensionRecord _record;
    private readonly WebView2 _view = new() { Width = 360, Height = 200 };
    private Border _card = null!;
    private Action _close = () => { };
    private bool _closed;

    private ExtensionPopup(MainWindow window, ExtensionRecord record) => (_window, _record) = (window, record);

    public static async void Click(MainWindow window, ExtensionRecord record, FrameworkElement at)
    {
        try { await new ExtensionPopup(window, record).Open(at); }
        catch (Exception e)
        {
            Log.Write($"Extensions: {record.Name}’s button: {e.Message}");
            window.Toast("exclamationmark.triangle.fill", $"{record.Name} didn’t open");
        }
    }

    private async Task Open(FrameworkElement at)
    {
        var page = _window.SelectedPage;
        var environment = await App.Engine.Environment;
        // The tab as extensions know it. On Tuff's own pages there's none.
        var tab = page is { IsInternal: false } ? await App.Shield.Ask(page, "tab", []) as JsonObject : null;
        var id = tab?["id"]?.GetValue<int>() ?? -1;

        _card = _window.ShowPopup(_view, at, Closed, out _close);
        await _view.EnsureCoreWebView2Async(environment, Engine.Options(environment, _window.Browser.CurrentProfile));
        if (_closed) return;
        var core = _view.CoreWebView2;
        var settings = core.Settings;
        (settings.AreBrowserAcceleratorKeysEnabled, settings.IsStatusBarEnabled, settings.AreDefaultScriptDialogsEnabled, settings.IsZoomControlEnabled) = (false, false, false, false);
        (settings.IsPasswordAutosaveEnabled, settings.IsGeneralAutofillEnabled) = (false, false);
        core.WindowCloseRequested += (_, _) => _close();
        core.NewWindowRequested += (_, e) => { e.Handled = true; Leave(e.Uri); };
        core.ScriptDialogOpening += async (_, e) => await PageDialogs.Script(_window, _record.Name, null, e);
        core.WebMessageReceived += (_, e) => Heard(e.WebMessageAsJson);
        core.ProcessFailed += (_, _) => App.OnUi(() => _close());

        var root = $"chrome-extension://{_record.Id}/";
        if (!await Go(core, root + ExtensionLayer.Page)) throw new InvalidOperationException("its page didn’t open");
        var button = await Ask(core, $$"""
            (async tab => {
              const about = tab < 0 ? {} : { tabId: tab }, action = chrome.action;
              return action ? { popup: await action.getPopup(about), on: await action.isEnabled(tab < 0 ? undefined : tab) } : null;
            })({{id}})
            """) as JsonObject;
        if (button is null || button["on"]?.GetValue<bool>() == false)
        {
            _close();
            _window.Toast("puzzlepiece.extension", button is null ? $"{_record.Name} has no button. It works by itself." : $"{_record.Name} has nothing to do on this page");
            return;
        }
        if (button["popup"]?.GetValue<string>() is { Length: > 0 } popup && popup.StartsWith(root, StringComparison.Ordinal))
        {
            await core.AddScriptToExecuteOnDocumentCreatedAsync(Script(id));
            if (!_closed && !await Go(core, popup)) throw new InvalidOperationException("its popup didn’t open");
            // One that never says how big it is.
            await Task.Delay(600);
            if (!_closed) Show();
            return;
        }
        await Ask(core, $$"""
            (async tab => {
              const worker = (await navigator.serviceWorker.getRegistration())?.active;
              worker?.postMessage({ tuff: 'click', tab });
              await new Promise(done => setTimeout(done, 300));
              return !!worker;
            })({{(tab ?? new JsonObject()).ToJsonString()}})
            """);
        _close();
    }

    private void Closed()
    {
        _closed = true;
        try { _view.Close(); } catch (Exception e) { Log.Write($"Extensions: closing a popup: {e.Message}"); }
    }

    private void Show()
    {
        if (_card.Opacity == 1) return;
        _card.Opacity = 1;
        _card.IsHitTestVisible = true;
        _view.Focus(FocusState.Programmatic);
    }

    private void Leave(string url)
    {
        _close();
        if (Uri.TryCreate(url, UriKind.Absolute, out var uri) && (Addresses.IsWebPage(url) || uri.Scheme == "chrome-extension" && uri.Host == _record.Id)) _window.Browser.NewTab(url);
    }

    private void Heard(string json)
    {
        try
        {
            if (JsonNode.Parse(json) is not JsonObject message) return;
            switch (message["tuff"]?.GetValue<string>())
            {
                case "size":
                    _view.Width = Math.Clamp(message["width"]!.GetValue<double>(), 25, 800);
                    _view.Height = Math.Clamp(message["height"]!.GetValue<double>(), 25, 600);
                    Show();
                    break;
                case "open": Leave(message["url"]!.GetValue<string>()); break;
                case "close": _close(); break;
            }
        }
        catch (Exception e) when (e is JsonException or InvalidOperationException or FormatException or NullReferenceException) { Log.Write($"Extensions: a popup said something odd: {e.Message}"); }
    }

    private static async Task<bool> Go(CoreWebView2 core, string url)
    {
        var done = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        void Completed(CoreWebView2 sender, CoreWebView2NavigationCompletedEventArgs e) => done.TrySetResult(e.IsSuccess);
        core.NavigationCompleted += Completed;
        core.Navigate(url);
        await Task.WhenAny(done.Task, Task.Delay(8000));
        core.NavigationCompleted -= Completed;
        return done.Task is { IsCompletedSuccessfully: true, Result: true };
    }

    private static async Task<JsonNode?> Ask(CoreWebView2 core, string script)
    {
        var answer = Engine.Devtools(core, "Runtime.evaluate", new JsonObject { ["expression"] = script, ["awaitPromise"] = true, ["returnByValue"] = true, ["userGesture"] = true }.ToJsonString());
        if (await Task.WhenAny(answer, Task.Delay(8000)) != answer) return null;
        var result = JsonNode.Parse(await answer);
        if (result?["exceptionDetails"] is { } error) Log.Write($"Extensions: {error.ToJsonString()}");
        return result?["result"]?["value"];
    }

    /// <summary>To the browser a popup in a web view of ours is a tab, and the tab in front. This makes "the current tab" the page
    /// the user is on, opens what it opens in Tuff, and says how big the popup is.</summary>
    private static string Script(int tab) => $$"""
        (current => {
          if (window !== top || location.protocol !== 'chrome-extension:' || !globalThis.chrome?.webview) return;
          const post = chrome.webview.postMessage.bind(chrome.webview);
          const answer = (promise, back) => { if (typeof back !== 'function') return promise; promise.then(back, () => back()); };
          const put = (on, name, value) => { try { Object.defineProperty(on, name, { value, configurable: true, writable: true }); } catch {} };
          const tabs = chrome.tabs;
          if (tabs) {
            const query = tabs.query.bind(tabs), get = tabs.get.bind(tabs), here = chrome.windows?.WINDOW_ID_CURRENT ?? -2;
            const isCurrent = q => q?.active === true && Object.keys(q).every(key => key === 'active' || (key === 'currentWindow' || key === 'lastFocusedWindow') && q[key] || key === 'windowId' && q[key] === here || key === 'windowType' && q[key] === 'normal');
            put(tabs, 'query', (q, back) => answer(isCurrent(q) ? (current < 0 ? Promise.resolve([]) : get(current).then(tab => [{ ...tab, active: true, highlighted: true }])) : query(q), back));
            put(tabs, 'getCurrent', back => answer(Promise.resolve(undefined), back));
            put(tabs, 'create', (o, back) => {
              const url = new URL(o?.url ?? 'about:blank', location.origin + '/').href;
              post({ tuff: 'open', url });
              return answer(Promise.resolve({ id: -1, index: 0, windowId: here, url, active: true, pinned: false, incognito: false }), back);
            });
          }
          if (chrome.windows) put(chrome.windows, 'create', (o, back) => {
            const url = [o?.url].flat()[0];
            if (url) post({ tuff: 'open', url: new URL(url, location.origin + '/').href });
            return answer(Promise.resolve({ id: -1, focused: true }), back);
          });
          if (chrome.runtime?.getManifest) put(chrome.runtime, 'openOptionsPage', back => {
            const manifest = chrome.runtime.getManifest(), page = manifest.options_ui?.page ?? manifest.options_page;
            if (page) post({ tuff: 'open', url: new URL(page, location.origin + '/').href });
            return answer(Promise.resolve(), back);
          });
          addEventListener('keydown', e => { if (e.key === 'Escape' && !e.defaultPrevented) post({ tuff: 'close' }); });

          let last = '', waiting = 0;
          const measure = () => {
            waiting = 0;
            const root = document.documentElement, body = document.body;
            if (!body) return;
            const was = [root.style.width, root.style.height];
            root.style.width = root.style.height = 'max-content';
            const [a, b] = [root.getBoundingClientRect(), body.getBoundingClientRect()];
            const width = Math.ceil(Math.max(a.width, b.width)), height = Math.ceil(Math.max(a.height, b.height));
            [root.style.width, root.style.height] = was;
            if (width < 1 || height < 1 || last === width + 'x' + height) return;
            last = width + 'x' + height;
            post({ tuff: 'size', width, height });
          };
          const soon = () => { waiting ||= setTimeout(measure, 40); };
          addEventListener('load', () => {
            measure();
            new ResizeObserver(soon).observe(document.body);
            new MutationObserver(soon).observe(document.body, { childList: true, subtree: true });
          });
        })({{tab}});
        """;
}
