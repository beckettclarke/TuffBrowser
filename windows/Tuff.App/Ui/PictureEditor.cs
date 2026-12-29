using System.Text.Json.Nodes;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Tuff.Model;

namespace Tuff;

/// <summary>A picture to draw on, crop, copy and save: a screenshot, or one from the image viewer (then `Name` is its file's).
/// `Scale` is how many of its pixels go in a point.</summary>
public sealed record EditedPicture(byte[] Png, double Scale, string Heading, string? Name, string Title, int? Trimmed = null)
{
    private readonly DateTime _made = DateTime.Now;

    /// <summary>"Screenshot – Page Title – 2026-11-12 at 10.42.13.png"</summary>
    public string FileName
    {
        get
        {
            static string Clean(string name) => string.Join(' ', name.Split(Path.GetInvalidFileNameChars())).Trim();
            if (Name is not null) return $"{(Path.GetFileNameWithoutExtension(Clean(Name)) is { Length: > 0 } own ? own : "Image")} (edited).png";
            var title = Clean(Title);
            return $"Screenshot – {(title.Length == 0 ? "" : (title.Length > 60 ? title[..60].TrimEnd() : title) + " – ")}{_made:yyyy-MM-dd 'at' HH.mm.ss}.png";
        }
    }
}

/// <summary>The Mac's screenshot editor, on a card over the whole window. Its page is Pages/viewers/editor.html.</summary>
public sealed partial class PictureEditor : Grid
{
    private readonly MainWindow _window;
    private readonly EditedPicture _picture;
    private readonly WebView2 _view = new() { DefaultBackgroundColor = Microsoft.UI.Colors.Transparent };
    private readonly Border _card;

    public PictureEditor(MainWindow window, EditedPicture picture)
    {
        (_window, _picture) = (window, picture);
        Background = window.Theme.Fixed(default, 0.45);
        // A web view’s corners can’t be rounded over another one, so it’s set in by enough to be inside the card’s.
        _view.Margin = new Thickness(6);
        _card = new Border
        {
            Child = _view, CornerRadius = new CornerRadius(20), BorderThickness = new Thickness(1), BorderBrush = window.Theme.Ink(0.14), Background = window.Theme.Fixed(ViewerPages.Back(window.Theme)),
            Margin = new Thickness(48, 36, 48, 36), MaxWidth = 1240, MaxHeight = 980,
        };
        _card.PointerPressed += (_, e) => e.Handled = true;
        PointerPressed += (_, e) => { e.Handled = true; Close(); };
        // Until its page has the keyboard.
        PreviewKeyDown += (_, e) => { if (e.Key == global::Windows.System.VirtualKey.Escape && !ReferenceEquals(e.OriginalSource, _view)) { e.Handled = true; Close(); } };
        Children.Add(_card);
        Loaded += async (_, _) =>
        {
            Views.Appear(_card, fromY: 6, fromScale: 0.97);
            try { await Start(); }
            catch (Exception e) { Log.Write($"The picture editor: {e.Message}"); Close(); window.Toast("exclamationmark.triangle", "The picture couldn’t be opened"); }
        };
    }

    public bool IsClosed { get; private set; }

    /// <summary>For the debug script.</summary>
    public async Task<string> Run(string script) => IsClosed || _view.CoreWebView2 is not { } core ? "" : await core.ExecuteScriptAsync(script);

    private async Task Start()
    {
        var environment = await App.Engine.Environment;
        await _view.EnsureCoreWebView2Async(environment, Engine.Options(environment, _window.Browser.CurrentProfile));
        if (IsClosed) return;
        var core = _view.CoreWebView2;
        var settings = core.Settings;
        (settings.AreBrowserAcceleratorKeysEnabled, settings.IsStatusBarEnabled, settings.AreDefaultContextMenusEnabled, settings.IsZoomControlEnabled, settings.AreDevToolsEnabled) = (false, false, false, false, false);
        core.NewWindowRequested += (_, e) => e.Handled = true;
        core.NavigationStarting += (_, e) => { if (!e.Uri.StartsWith("data:text/html", StringComparison.Ordinal)) e.Cancel = true; };
        core.ProcessFailed += (_, e) => { if (Engine.EndsPage(e)) App.OnUi(() => { if (IsClosed) return; Close(); _window.Toast("exclamationmark.triangle", "The picture editor stopped working"); }); };
        core.WebMessageReceived += async (_, e) =>
        {
            try { if (JsonNode.Parse(e.WebMessageAsJson) is JsonObject message) await Heard(message); }
            catch (Exception error) { Log.Write($"The picture editor: {error}"); _window.Toast("exclamationmark.triangle", _picture.Name is null ? "Couldn’t save the screenshot" : "Couldn’t save the picture"); }
        };
        core.NavigateToString(ViewerPages.Editor(_window.Theme));
    }

    private async Task Heard(JsonObject message)
    {
        if (IsClosed) return;
        byte[] Png() => Convert.FromBase64String(message["png"]!.GetValue<string>());
        switch (message["do"]?.GetValue<string>())
        {
            case "ready":
                _view.CoreWebView2.PostWebMessageAsJson(new JsonObject
                {
                    ["viewer"] = "edit", ["png"] = Convert.ToBase64String(_picture.Png), ["scale"] = _picture.Scale, ["heading"] = _picture.Heading, ["name"] = _picture.Name, ["trimmed"] = _picture.Trimmed,
                }.ToJsonString());
                _view.Focus(FocusState.Programmatic);
                break;
            case "close": Close(); break;
            case "toast": _window.Toast(message["symbol"]!.GetValue<string>(), message["text"]!.GetValue<string>()); break;
            case "copy":
                await ViewerPages.CopyPicture(Png());
                Close();
                _window.Toast("doc.on.doc", _picture.Name is null ? "Copied screenshot" : "Copied image");
                break;
            case "save":
                var file = Downloads.Free(Path.Combine(Downloads.Folder, _picture.FileName));
                await File.WriteAllBytesAsync(file, Png());
                Close();
                _window.Toast("arrow.down.circle", $"Saved to {Path.GetFileName(Path.TrimEndingDirectorySeparator(Downloads.Folder))}", "Show", () => Downloads.Reveal(file));
                break;
        }
    }

    public void Close()
    {
        if (IsClosed) return;
        IsClosed = true;
        try { _view.Close(); } catch (Exception e) { Log.Write($"The picture editor: closing: {e.Message}"); }
        _window.PictureEditorClosed(this);
    }
}
