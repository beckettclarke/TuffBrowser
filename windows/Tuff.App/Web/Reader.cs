using System.Net;
using System.Text;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Shapes;
using Microsoft.Web.WebView2.Core;
using Tuff.Model;
using Windows.Media.Core;
using Windows.Media.Playback;
using Windows.Media.SpeechSynthesis;
using Windows.Storage.Streams;

namespace Tuff;

/// <summary>Reader mode: a page's article in a web view of its own, over the page. Finding the article and the page made of it are
/// the core's, the same as in the other apps. No scripts run there, and nothing but images, video and Tuff's own styles gets in.</summary>
public sealed partial class Reader : Grid
{
    private const string Address = "tuff://reader/";
    private static readonly string s_file = System.IO.Path.Combine(Paths.Data, "reader.json");
    private static ReaderLook s_look = JsonFile.Load(s_file, ModelJson.Default.ReaderLook) ?? new();

    private readonly Page _page;
    private readonly string _url;
    private readonly WebView2 _view = new();
    private readonly Border _bar;
    private readonly StackPanel _tools = new() { Orientation = Orientation.Horizontal, Spacing = 2 };
    private readonly ReaderVoice _voice;
    private byte[] _html = [];
    private bool _closed;

    public CoreWebView2? Core => _view.CoreWebView2;

    /// <summary>Opens the reader over a page, or says there's nothing to read.</summary>
    public static async Task Open(Page page)
    {
        if (page.IsInternal || page.Core is not { } core || page.Card.Reader is not null) return;
        var url = core.Source;
        if (await App.Core.Try("reader.script") is not JsonValue script || await Find(page, script.GetValue<string>()) is not { } article)
        {
            page.Window.Toast("doc.plaintext", App.Core.IsRunning ? "There’s no article to read on this page" : "Reader mode isn’t available: part of Tuff isn’t running");
            return;
        }
        var html = await App.Core.Try("reader.page", new() { ["article"] = article.DeepClone(), ["theme"] = s_look.Theme, ["font"] = s_look.Font, ["size"] = s_look.Size });
        // It may have gone somewhere else in the meantime.
        if (html is null || page.Core?.Source != url || page.Card.Reader is not null) return;
        var reader = new Reader(page, url, Encoding.UTF8.GetBytes(html.GetValue<string>()), article["html"]!.GetValue<string>());
        page.Card.ShowReader(reader);
        await reader.Start();
    }

    /// <summary>Runs in a world of its own, where the page can't have changed what the script calls.</summary>
    private static async Task<JsonObject?> Find(Page page, string script)
    {
        try
        {
            if (JsonNode.Parse(await page.Devtools("Page.getFrameTree") ?? "null")?["frameTree"]?["frame"]?["id"]?.GetValue<string>() is not { } frame) return null;
            var world = JsonNode.Parse(await page.Devtools("Page.createIsolatedWorld", new JsonObject { ["frameId"] = frame, ["worldName"] = "Tuff Reader" }.ToJsonString()) ?? "null")?["executionContextId"];
            if (world is null) return null;
            var answer = JsonNode.Parse(await page.Devtools("Runtime.evaluate", new JsonObject
            {
                ["expression"] = "(async () => {\n" + script + "\n})()", ["contextId"] = world.DeepClone(), ["awaitPromise"] = true, ["returnByValue"] = true,
            }.ToJsonString()) ?? "null");
            if (answer?["exceptionDetails"] is { } error) Log.Write($"Reader: {error.ToJsonString()}");
            return answer?["result"]?["value"] is JsonObject found && found["html"] is JsonValue html && html.TryGetValue<string>(out var text) && text.Length > 0 ? found : null;
        }
        catch (System.Text.Json.JsonException) { return null; }
    }

    private Reader(Page page, string url, byte[] html, string article)
    {
        (_page, _url, _html) = (page, url, html);
        _voice = new ReaderVoice(article);
        _voice.Changed += () => App.OnUi(() => { if (!_closed) ShowTools(); });
        var theme = page.Window.Theme;
        Children.Add(_view);
        _bar = new Border
        {
            Child = _tools, Background = theme.Panel(), BorderBrush = theme.Ink(0.14), BorderThickness = new Thickness(1), CornerRadius = new CornerRadius(12), Padding = new Thickness(5, 4, 5, 4), Margin = new Thickness(10),
            HorizontalAlignment = HorizontalAlignment.Right, VerticalAlignment = VerticalAlignment.Top,
        };
        Children.Add(_bar);
        Paint();
        ShowTools();
    }

    private async Task Start()
    {
        try
        {
            var environment = await App.Engine.Environment;
            // The page's own profile, so images load with its cookies and Incognito stays off the disk.
            await _view.EnsureCoreWebView2Async(environment, Engine.Options(environment, _page.Window.Browser.ProfileOf(_page.Tab)));
            if (_closed) return;
            var core = _view.CoreWebView2;
            Engine.Configure(core, isInternal: true);
            core.Settings.IsScriptEnabled = false;
            core.AddWebResourceRequestedFilter(Address + "*", CoreWebView2WebResourceContext.All);
            core.WebResourceRequested += (_, e) => e.Response = environment.CreateWebResourceResponse(new MemoryStream(_html).AsRandomAccessStream(), 200, "OK", "Content-Type: text/html; charset=utf-8\nCache-Control: no-store");
            core.NavigationStarting += (_, e) =>
            {
                if (e.Uri.StartsWith(Address, StringComparison.Ordinal)) return;
                e.Cancel = true;
                if (Addresses.IsWebPage(e.Uri)) App.OnUi(() => { _page.Card.CloseReader(); _page.Navigate(e.Uri); });
            };
            core.NewWindowRequested += (_, e) => { e.Handled = true; if (Addresses.IsWebPage(e.Uri)) _page.Window.Browser.NewTab(e.Uri, opener: _page.Tab); };
            core.ContextMenuRequested += (_, e) => ShowMenu(e);
            core.ProcessFailed += (_, e) => { if (Engine.EndsPage(e)) App.OnUi(() => { if (!_closed) _page.Card.CloseReader(); }); };
            core.Navigate(Address);
            _view.Focus(FocusState.Programmatic);
        }
        catch (Exception e)
        {
            Log.Write($"Reader: {e.Message}");
            if (!_closed) _page.Card.CloseReader();
        }
    }

    public void Close()
    {
        _closed = true;
        _voice.Stop();
        try { _view.Close(); } catch (Exception e) { Log.Write($"Reader: {e.Message}"); }
    }

    private void ShowMenu(CoreWebView2ContextMenuRequestedEventArgs e)
    {
        e.Handled = true;
        var menu = new Menu(_page.Window);
        var target = e.ContextMenuTarget;
        if (target.HasLinkUri && target.LinkUri is { } link && Addresses.IsWebPage(link))
            menu.Item("Open Link in New Tab", "plus", () => _page.Window.Browser.NewTab(link, select: App.Settings.Current.Tabs.ForegroundLinks, opener: _page.Tab)).Item("Copy Link", "link", () => PageMenu.Copy(link)).Line();
        if (target.HasSelection && target.SelectionText is { Length: > 0 } text) menu.Item("Copy", "doc.on.doc", () => PageMenu.Copy(text)).Line();
        menu.Command("reader", "Exit Reader Mode").Command("print").Show(_view, new(e.Location.X, e.Location.Y));
    }

    // Look

    private bool IsDark => s_look.Theme == "dark" || s_look.Theme == "auto" && Application.Current.RequestedTheme == ApplicationTheme.Dark;
    private static Rgb Paper(string theme, bool isDark) => theme switch { "sepia" => new(244, 236, 220), "dark" => new(28, 28, 30), "light" => new(251, 250, 248), _ => isDark ? new(28, 28, 30) : new(251, 250, 248) };

    private void Paint()
    {
        var paper = Paper(s_look.Theme, IsDark);
        _view.DefaultBackgroundColor = Windows.UI.Color.FromArgb(255, paper.R, paper.G, paper.B);
        Background = _page.Window.Theme.Fixed(paper);
    }

    /// <summary>Puts a change into every reader that's open, and keeps it for the next.</summary>
    private static void Change(ReaderLook look)
    {
        s_look = look;
        JsonFile.Save(s_file, look, ModelJson.Default.ReaderLook);
        foreach (var reader in App.Pages.Select(p => p.Card.Reader).OfType<Reader>())
        {
            reader.Paint();
            reader.ShowTools();
            _ = reader.Core?.ExecuteScriptAsync($"(r => {{ r.dataset.theme = '{look.Theme}'; r.dataset.font = '{look.Font}'; r.style.setProperty('--size', '{look.Pixels}px'); }})(document.documentElement)");
        }
    }

    /// <summary>What Zoom In and Out do here.</summary>
    public static void Resize(int by) => Change(s_look with { Size = by == 0 ? ReaderLook.DefaultSize : Math.Clamp(s_look.Size + by, 0, ReaderLook.Sizes.Length - 1) });

    private void ShowTools()
    {
        var theme = _page.Window.Theme;
        _tools.Children.Clear();
        Border Divider() => new() { Width = 1, Height = 16, Background = theme.Ink(0.12), Margin = new Thickness(4, 0, 4, 0) };
        PlainButton Letter(string text, double size, string help, Action run, bool on = true, string? font = null, bool selected = false)
        {
            var label = Views.Text(text, size, theme.Ink(on ? 0.85 : 0.3), bold: true);
            if (font is not null) label.FontFamily = new(font);
            label.HorizontalAlignment = HorizontalAlignment.Center;
            var button = new PlainButton { Content = label, Width = 30, Height = 26, CornerRadius = new CornerRadius(7), Rest = selected ? theme.Ink(0.13) : Theme.Clear, Hover = theme.Ink(0.1), IsEnabled = on, AllowFocusOnInteraction = false };
            button.Click += (_, _) => run();
            Views.Help(button, help);
            return button;
        }
        _tools.Children.Add(Letter("A", 11, App.Shortcuts.Help("zoomOut", "Smaller Text"), () => Resize(-1), s_look.Size > 0));
        _tools.Children.Add(Letter("A", 16, App.Shortcuts.Help("zoomIn", "Bigger Text"), () => Resize(1), s_look.Size < ReaderLook.Sizes.Length - 1));
        _tools.Children.Add(Divider());
        _tools.Children.Add(Letter("Aa", 13, "Serif", () => Change(s_look with { Font = "serif" }), font: "Georgia", selected: s_look.Font == "serif"));
        _tools.Children.Add(Letter("Aa", 13, "Sans Serif", () => Change(s_look with { Font = "sans" }), selected: s_look.Font == "sans"));
        _tools.Children.Add(Divider());
        foreach (var (id, label) in new[] { ("auto", "Match System"), ("light", "Light"), ("sepia", "Sepia"), ("dark", "Dark") })
        {
            var dot = new Ellipse { Width = 18, Height = 18, Fill = theme.Fixed(Paper(id, IsDark)), Stroke = s_look.Theme == id ? theme.Accent() : theme.Ink(0.25), StrokeThickness = s_look.Theme == id ? 2 : 1 };
            var button = new PlainButton { Content = dot, Width = 26, Height = 26, CornerRadius = new CornerRadius(13), Hover = theme.Ink(0.1), AllowFocusOnInteraction = false };
            button.Click += (_, _) => Change(s_look with { Theme = id });
            Views.Help(button, label);
            _tools.Children.Add(button);
        }
        _tools.Children.Add(Divider());
        _tools.Children.Add(Views.IconButton(theme, _voice.IsTalking ? "pause.fill" : "speaker.wave.2", _voice.IsTalking ? "Pause Listening" : "Listen to Page", _voice.Toggle, 26, 14));
        if (_voice.IsOn)
        {
            _tools.Children.Add(Letter(_voice.SpeedLabel, 11, "Reading Speed", _voice.NextSpeed));
            _tools.Children.Add(Views.IconButton(theme, "stop.fill", "Stop Listening", _voice.Stop, 26, 12));
        }
        _tools.Children.Add(Divider());
        _tools.Children.Add(Views.IconButton(theme, "xmark", App.Shortcuts.Help("reader", "Exit Reader Mode"), _page.Card.CloseReader, 26, 13));
    }
}

/// <summary>Reads an article aloud with Windows' voices, a paragraph at a time.</summary>
public sealed partial class ReaderVoice(string html)
{
    private static readonly double[] s_speeds = [1, 1.25, 1.5, 1.75, 2, 0.75];
    private static int s_speed;
    private readonly List<string> _parts = Paragraphs(html);
    private SpeechSynthesizer? _voice;
    private MediaPlayer? _player;
    private int _at, _turn;

    public event Action? Changed;
    public bool IsOn => _player is not null;
    public bool IsTalking { get; private set; }
    public string SpeedLabel => s_speeds[s_speed].ToString("0.##", System.Globalization.CultureInfo.InvariantCulture) + "×";

    [GeneratedRegex("<(style|script|figure|pre|table)\\b.*?</\\1>", RegexOptions.Singleline | RegexOptions.IgnoreCase)] private static partial Regex Unspoken();
    [GeneratedRegex("</(p|h[1-6]|li|blockquote|div|dd|dt)>|<br\\b[^>]*>", RegexOptions.IgnoreCase)] private static partial Regex Ends();
    [GeneratedRegex("<[^>]+>")] private static partial Regex Tags();
    [GeneratedRegex("\\s+")] private static partial Regex Spaces();

    private static List<string> Paragraphs(string html) => [.. Tags().Replace(Ends().Replace(Unspoken().Replace(html, " "), "\u0001"), "").Split('\u0001')
        .Select(p => Spaces().Replace(WebUtility.HtmlDecode(p), " ").Trim()).Where(p => p.Any(char.IsLetterOrDigit))];

    public void Toggle()
    {
        if (_player is null)
        {
            if (_parts.Count == 0) return;
            (_voice, _player, _at) = (new SpeechSynthesizer(), new MediaPlayer { AudioCategory = MediaPlayerAudioCategory.Speech }, 0);
            _player.MediaEnded += (_, _) => App.OnUi(() => { _at++; Say(); });
            _player.MediaFailed += (_, e) => { Log.Write($"Listening: {e.ErrorMessage}"); App.OnUi(Stop); };
            IsTalking = true;
            Say();
        }
        else if (IsTalking) { _player.Pause(); IsTalking = false; }
        else { _player.Play(); IsTalking = true; }
        Changed?.Invoke();
    }

    private async void Say()
    {
        if (_voice is not { } voice || _player is not { } player) return;
        if (_at >= _parts.Count) { Stop(); return; }
        var turn = ++_turn;
        try
        {
            voice.Options.SpeakingRate = s_speeds[s_speed];
            var stream = await voice.SynthesizeTextToStreamAsync(_parts[_at]);
            if (turn != _turn || player != _player) return;
            player.Source = MediaSource.CreateFromStream(stream, stream.ContentType);
            if (IsTalking) player.Play();
        }
        catch (Exception e) { Log.Write($"Listening: {e.Message}"); Stop(); }
    }

    /// <summary>The paragraph starts again at the new speed.</summary>
    public void NextSpeed()
    {
        s_speed = (s_speed + 1) % s_speeds.Length;
        Say();
        Changed?.Invoke();
    }

    public void Stop()
    {
        if (_player is null) return;
        _turn++;
        _player.Dispose();
        _voice?.Dispose();
        (_player, _voice, IsTalking) = (null, null, false);
        Changed?.Invoke();
    }
}
