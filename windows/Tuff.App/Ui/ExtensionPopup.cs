using System.Text.Json;
using System.Text.Json.Nodes;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.Web.WebView2.Core;
using Tuff.Model;

namespace Tuff;

/// <summary>What a click on an extension's button does. WebView2 has no toolbar, so Tuff shows the popup on a card of its own, opens the side panel,
/// or passes the click to the extension's worker.</summary>
public sealed class ExtensionPopup
{
    private static ExtensionPopup? s_open;
    private readonly MainWindow _window;
    private readonly ExtensionRecord _record;
    private readonly WebView2 _view = new() { Width = 360, Height = 200 };
    private Border _card = null!;
    private Action _close = () => { };
    private bool _closed;

    private ExtensionPopup(MainWindow window, ExtensionRecord record) => (_window, _record) = (window, record);

    public static bool IsOpen(ExtensionRecord record) => s_open?._record == record;

    /// <param name="at">Its button. Without one (a shortcut) it's by the address.</param>
    public static async void Click(MainWindow window, ExtensionRecord record, FrameworkElement? at)
    {
        try
        {
            var host = App.ExtensionHost;
            if (host.OpensPanel(window, record)) { window.Panel.Toggle(record); return; }
            if (!App.Extensions.ManifestOf(record).HasButton) { window.Toast("puzzlepiece.extension", $"{record.Name} has no button. It works by itself."); return; }
            if (!host.Look(window, record).IsEnabled) { window.Toast("puzzlepiece.extension", $"{record.Name} has nothing to do on this page"); return; }
            await App.Extensions.Clicked(record, window);
            if (host.PopupUrl(window, record) is { } popup) await new ExtensionPopup(window, record).Open(popup, at is { XamlRoot: not null, ActualWidth: > 0 } ? at : window.AddressAnchor);
            else host.Tell(window, record, "action.onClicked", host.TabFor(window));
        }
        catch (Exception e)
        {
            Log.Write($"Extensions: {record.Name}’s button: {e.Message}");
            window.Toast("exclamationmark.triangle", $"{record.Name} didn’t open");
        }
    }

    /// <summary>For a page of an extension's that isn't in a tab: a popup or a side panel.</summary>
    public static void Prepare(MainWindow window, CoreWebView2 core, ExtensionRecord record, Action? left = null)
    {
        var settings = core.Settings;
        (settings.AreBrowserAcceleratorKeysEnabled, settings.IsStatusBarEnabled, settings.AreDefaultScriptDialogsEnabled, settings.IsZoomControlEnabled) = (false, false, false, false);
        (settings.IsPasswordAutosaveEnabled, settings.IsGeneralAutofillEnabled, settings.AreDevToolsEnabled) = (false, false, App.Settings.Current.Advanced.WebInspector);
        core.NewWindowRequested += (_, e) =>
        {
            e.Handled = true;
            left?.Invoke();
            if (Uri.TryCreate(e.Uri, UriKind.Absolute, out var uri) && (Addresses.IsWebPage(e.Uri) || uri.Scheme == "chrome-extension" && uri.Host == record.Id)) window.Browser.NewTab(e.Uri);
        };
        _ = PageSpeech.Prepare(core, window, record.Name);
        core.ScriptDialogOpening += async (_, e) => await PageDialogs.Script(window, record.Name, null, e);
    }

    private async Task Open(string popup, FrameworkElement at)
    {
        s_open?._close();
        var environment = await App.Engine.Environment;
        _card = _window.ShowPopup(_view, at, Closed, out _close);
        s_open = this;
        _window.Browser.SelectionChanged += Left;
        // Nobody would see that there's still a card.
        try { await Fill(environment, popup); }
        catch (Exception) { if (!_closed) _close(); throw; }
    }

    private async Task Fill(CoreWebView2Environment environment, string popup)
    {
        await _view.EnsureCoreWebView2Async(environment, Engine.Options(environment, _window.Browser.CurrentProfile));
        if (_closed) return;
        var core = _view.CoreWebView2;
        Prepare(_window, core, _record, () => _close());
        core.WindowCloseRequested += (_, _) => _close();
        core.WebMessageReceived += (_, e) => Heard(e.WebMessageAsJson);
        core.ProcessFailed += (_, e) => { if (Engine.EndsPage(e)) App.OnUi(() => _close()); };
        await core.AddScriptToExecuteOnDocumentCreatedAsync(Script);
        if (!_closed && !await Go(core, popup) && !_closed) throw new InvalidOperationException("its popup didn’t open");
        // One that never says how big it is.
        await Task.Delay(600);
        if (!_closed) Show();
    }

    /// <summary>Another tab came to the front, which the popup may have opened itself.</summary>
    private void Left(Tab? previous) { if (_window.Browser.SelectedTab != previous) _close(); }

    private void Closed()
    {
        _closed = true;
        if (s_open == this) s_open = null;
        _window.Browser.SelectionChanged -= Left;
        try { _view.Close(); } catch (Exception e) { Log.Write($"Extensions: closing a popup: {e.Message}"); }
    }

    private void Show()
    {
        if (_card.Opacity == 1) return;
        _card.Opacity = 1;
        _card.IsHitTestVisible = true;
        _view.Focus(FocusState.Programmatic);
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
        try { core.NavigationCompleted -= Completed; } catch (Exception e) when (e is InvalidOperationException or System.Runtime.InteropServices.COMException) { }
        return done.Task is { IsCompletedSuccessfully: true, Result: true };
    }

    /// <summary>Says how big the popup is, and closes it with Escape.</summary>
    private const string Script = """
        (() => {
          if (window !== top || location.protocol !== 'chrome-extension:' || !globalThis.chrome?.webview) return;
          const post = chrome.webview.postMessage.bind(chrome.webview);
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
        })();
        """;
}
