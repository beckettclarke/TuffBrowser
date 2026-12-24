using System.Text.Json.Nodes;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Animation;
using Tuff.Model;
using Windows.System;

namespace Tuff;

/// <summary>What Tuff remembers about its first start: whether setup was finished, and which version ran last.</summary>
public static class Setup
{
    private static readonly string s_file = Path.Combine(Paths.Data, "setup.json");
    private static readonly JsonObject s_kept = Read();
    private static JsonObject Read()
    {
        try { return File.Exists(s_file) ? JsonNode.Parse(File.ReadAllText(s_file)) as JsonObject ?? [] : []; }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or System.Text.Json.JsonException) { return []; }
    }

    private static void Keep(string key, JsonNode value) { s_kept[key] = value; JsonFile.SaveText(s_file, s_kept.ToJsonString()); }

    /// <summary>Shows the welcome card to a new profile, or What's New once to one that ran an older version. A quit in the middle of setup
    /// leaves tabs behind, so that is remembered too. True when a card is shown.</summary>
    public static bool Greet(MainWindow window, bool isFresh)
    {
        // Test folders are always new.
        if (Environment.GetEnvironmentVariable("TUFF_DATA_DIR") is { Length: > 0 }) return false;
        var last = s_kept["lastVersion"]?.GetValue<string>();
        if (last != Updates.Version) Keep("lastVersion", Updates.Version);
        if (s_kept["done"] is null && (isFresh || s_kept["started"] is not null))
        {
            Keep("started", true);
            new Onboarding(window, isFirst: true).Show();
            return true;
        }
        if (!isFresh && last is not null && WhatsNew.IsNews(last, Updates.Version)) { new WhatsNew(window, last).Show(); return true; }
        return false;
    }

    /// <summary>The welcome card is up, and hasn't been answered.</summary>
    public static bool IsUnfinished => s_kept["started"] is not null && s_kept["done"] is null;

    public static void Done()
    {
        if (Environment.GetEnvironmentVariable("TUFF_DATA_DIR") is not { Length: > 0 }) Keep("done", true);
        UsageStats.Start();
    }
}

/// <summary>A big card over the whole window, which nothing behind it can be used through.</summary>
public abstract partial class Overlay : Grid
{
    protected readonly MainWindow _window;
    protected readonly Theme _theme;
    public Border Card { get; }

    protected Overlay(MainWindow window, double width, double height)
    {
        (_window, _theme) = (window, window.Theme);
        Background = _theme.Fixed(default, 0.3);
        Card = new Border
        {
            MaxWidth = width, MaxHeight = height, Margin = new Thickness(16, 12, 16, 12), CornerRadius = new CornerRadius(22), Background = _theme.Panel(), BorderBrush = _theme.Ink(0.14), BorderThickness = new Thickness(1),
        };
        Children.Add(Card);
        TabFocusNavigation = KeyboardNavigationMode.Cycle;
        PointerPressed += (_, e) => e.Handled = true;
        PreviewKeyDown += (_, e) =>
        {
            // A list that's open has its own use for these.
            if (e.OriginalSource is ComboBoxItem or ComboBox { IsDropDownOpen: true }) return;
            if (e.Key == VirtualKey.Escape) { e.Handled = true; Cancel(); }
            if (e.Key == VirtualKey.Enter) { e.Handled = true; Go(); }
        };
    }

    /// <summary>Enter, and the main button.</summary>
    protected abstract void Go();
    /// <summary>Esc.</summary>
    protected abstract void Cancel();
    public void Show() { _window.CloseBar(); _window.ShowOverlay(this); Views.Appear(Card, fromY: 8, fromScale: 0.96, milliseconds: 300); }

    protected PlainButton Main(string title, Action run)
    {
        var button = new PlainButton
        {
            Content = Views.Row(9, Views.Text(title, 13.5, _theme.Fixed(new(255, 255, 255)), bold: true).At(bottom: 1), Views.KeyHint("Enter", _theme.Fixed(new(255, 255, 255)), _theme.Fixed(new(255, 255, 255), 0.2))).At(18, 0, 10),
            Height = 36, CornerRadius = new CornerRadius(18), Rest = _theme.Fixed(new(38, 112, 233)), Hover = _theme.Fixed(new(58, 128, 245)),
        };
        AutomationProperties.SetName(button, title);
        button.Click += (_, _) => run();
        return button;
    }

    protected static LinearGradientBrush Shaded(Rgb color) => new()
    {
        StartPoint = new(0, 0), EndPoint = new(0, 1),
        GradientStops = { new GradientStop { Offset = 0, Color = Theme.Of(color.Mix(new(255, 255, 255), 0.18)) }, new GradientStop { Offset = 1, Color = Theme.Of(color) } },
    };
}

/// <summary>The welcome card of a new profile: the Mac's Window/Onboarding.swift. Every choice is the real setting, changed at once.</summary>
public sealed partial class Onboarding : Overlay
{
    private enum Step { Welcome, Import, Tabs, Spaces, Appearance, Search, Privacy, Passwords, Extensions, Sync, Finish }

    private readonly Grid _pages = new();
    private readonly Grid _footer = new();
    private List<Step> _steps = [.. Enum.GetValues<Step>().Where(s => s is not Step.Import and not Step.Sync)];
    private Step _step = Step.Welcome;
    private Importer.Source[] _browsers = [];
    private bool _signIn, _sawPrivacy;

    private static AppSettings Now => App.Settings.Current;
    private static void Change(Action<AppSettings> change) => App.Settings.Update(change);

    public Onboarding(MainWindow window, bool isFirst = false) : base(window, 600, 500)
    {
        _sawPrivacy = !isFirst;
        Card.Child = Views.Rows("*,auto", _pages, _footer);
        _pages.SizeChanged += (_, e) => _pages.Clip = new RectangleGeometry { Rect = new(0, 0, e.NewSize.Width, e.NewSize.Height) };
        Draw();
        Look();
    }

    private async void Look()
    {
        _browsers = await Importer.Sources();
        var isSignedIn = (await App.Core.Try("sync.status") as JsonObject)?["signedIn"]?.GetValue<bool>() == true;
        _steps = [.. Enum.GetValues<Step>().Where(s => s switch { Step.Import => _browsers.Length > 0, Step.Sync => !isSignedIn && _browsers.Any(IsFirefox), _ => true })];
        Footer();
    }

    /// <summary>Firefox and those made from it, which sync with a Mozilla account.</summary>
    private static bool IsFirefox(Importer.Source source) => source.Family is "firefox" or "zen" or "floorp" or "librewolf" or "waterfox";

    protected override void Go()
    {
        if (_step == Step.Finish) { End(); return; }
        GoTo(_steps[_steps.IndexOf(_step) + 1]);
    }

    protected override void Cancel() => End();

    private void GoTo(Step step)
    {
        if (step == _step) return;
        var isForward = step > _step;
        _step = step;
        Draw(isForward ? 44 : -44);
    }

    private void End()
    {
        // They never got to say whether they want to share these.
        if (!_sawPrivacy) Change(s => s.Privacy.ShareUsageStats = false);
        Setup.Done();
        _window.CloseOverlay(this);
        if (_signIn) App.Core.Tell("sync.signIn");
        else if (_window.Browser.AllTabs.All(t => t.IsBlank)) _window.Run("newTab");
    }

    /// <summary>For debug scripts: a step by its name.</summary>
    public void Try(string step) { if (Enum.TryParse<Step>(step, true, out var found)) GoTo(found); else if (step == "end") End(); else Go(); }

    // The card

    private void Draw(double from = 0)
    {
        _pages.Children.Clear();
        if (_step == Step.Privacy) _sawPrivacy = true;
        FrameworkElement page = _step == Step.Welcome ? Welcome() : new ScrollViewer
        {
            Content = Views.Column(18, Views.Text(Title(_step), 24, _theme.Ink(), bold: true), _content = Views.Column(16)).At(32, 28, 32, 20), VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
        };
        if (_step != Step.Welcome) Fill();
        _pages.Children.Add(page);
        if (from != 0) Motion.Slide(page, new((float)from, 0), default, 0.35, 0.9, (0, 1));
        Footer();
    }

    private StackPanel _content = new();
    /// <summary>The step's choices as they are now.</summary>
    private void Fill()
    {
        _content.Children.Clear();
        switch (_step)
        {
            case Step.Import: Import(); break;
            case Step.Tabs: Tabs(); break;
            case Step.Spaces: Spaces(); break;
            case Step.Appearance: Appearance(); break;
            case Step.Search: Search(); break;
            case Step.Privacy: Privacy(); break;
            case Step.Passwords: Passwords(); break;
            case Step.Extensions: Extensions(); break;
            case Step.Sync: Sync(); break;
            case Step.Finish: Finish(); break;
        }
    }

    private void Add(params FrameworkElement[] parts) { foreach (var part in parts) _content.Children.Add(part); }
    private Border Plate(params FrameworkElement?[] rows) => Pieces.Plate(_theme, rows);
    private StackPanel Titled(string title, FrameworkElement plate) => Views.Column(7, Views.Text(title, 12.5, _theme.Ink(0.6), bold: true).At(left: 4), plate);
    private TextBlock Small(string text) => Views.Text(text, 11.5, _theme.Ink(0.5), wrap: true).At(4, 0, 4);
    private TextBlock Words(string text) => Views.Text(text, 13, _theme.Ink(0.65), wrap: true);
    private Grid Switch(string title, string symbol, bool on, Action<AppSettings, bool> set, string? help = null) => Pieces.Switch(_theme, title, help, on, value => { Change(s => set(s, value)); }, symbol);

    private static string Title(Step step) => step switch
    {
        Step.Import => "Bring Your Things Over", Step.Search => "Search Engine", Step.Passwords => "Passwords & Autofill", Step.Finish => "You’re All Set", _ => $"{step}",
    };

    private void Footer()
    {
        _footer.Children.Clear();
        if (_step == Step.Welcome) return;
        var at = _steps.IndexOf(_step);
        var dots = Views.Row(6);
        (dots.HorizontalAlignment, dots.VerticalAlignment) = (HorizontalAlignment.Center, VerticalAlignment.Center);
        for (var i = 0; i < _steps.Count; i++)
        {
            var step = _steps[i];
            var dot = new PlainButton { Width = i == at ? 18 : 6, Height = 6, CornerRadius = new CornerRadius(3), Rest = _theme.Ink(i == at ? 0.8 : i < at ? 0.4 : 0.2), Hover = _theme.Ink(0.6), IsTabStop = false };
            Views.Help(dot, step == Step.Welcome ? "Welcome to Tuff" : Title(step));
            dot.Click += (_, _) => GoTo(step);
            dots.Children.Add(dot);
        }
        var back = Quiet(Views.Row(6, new Icon("chevron.left", 10, _theme.Ink(0.7)), Views.Text("Back", 13, _theme.Ink(0.7)).At(bottom: 1)), "Back", () => GoTo(_steps[at - 1]));
        var left = Views.Row(4, back);
        if (_step != Step.Finish) left.Children.Add(Skip());
        var next = Main(_step == Step.Finish ? "Start Browsing" : "Continue", Go);
        foreach (var part in new FrameworkElement[] { left, next }) part.VerticalAlignment = VerticalAlignment.Center;
        var row = new Grid { Height = 66, Padding = new Thickness(20, 0, 20, 0), BorderBrush = _theme.Ink(0.08), BorderThickness = new Thickness(0, 1, 0, 0), Children = { left, dots, next } };
        next.HorizontalAlignment = HorizontalAlignment.Right;
        _footer.Children.Add(row);
        next.Loaded += (_, _) => next.Focus(FocusState.Programmatic);
    }

    private PlainButton Quiet(FrameworkElement content, string name, Action run)
    {
        var button = new PlainButton { Content = content.At(12, 0, 12), Height = 32, CornerRadius = new CornerRadius(16), Hover = _theme.Ink(0.08) };
        AutomationProperties.SetName(button, name);
        button.Click += (_, _) => run();
        return button;
    }

    private PlainButton Skip()
    {
        var button = Quiet(Views.Row(7, Views.Text("Skip", 13, _theme.Ink(0.6)).At(bottom: 1), Views.KeyHint("Esc", _theme.Ink(0.6), _theme.Ink(0.1))), "Skip", End);
        Views.Help(button, "Skip the rest of setup. Everything can be changed later in Settings.");
        return button;
    }

    // Steps

    private StackPanel Welcome()
    {
        var start = Main("Get Started", Go);
        start.HorizontalAlignment = HorizontalAlignment.Center;
        start.Loaded += (_, _) => start.Focus(FocusState.Programmatic);
        var title = Views.Text("Welcome to Tuff", 30, _theme.Ink(), bold: true);
        title.HorizontalAlignment = HorizontalAlignment.Center;
        var skip = Skip();
        skip.HorizontalAlignment = HorizontalAlignment.Center;
        var column = Views.Column(0, new LogoTile(112), title.At(top: 24), start.At(top: 26), skip.At(top: 10));
        column.VerticalAlignment = VerticalAlignment.Center;
        return column;
    }

    private Importer.Source? _source;
    private string? _from;
    private readonly HashSet<string> _off = [];
    private readonly Dictionary<string, Importer.Outcome> _outcomes = [];
    private bool _isImporting;

    private void Import()
    {
        var source = _source ??= _browsers[0];
        _from ??= source.Profiles.FirstOrDefault().Id;
        Add(Words("Bookmarks, history, passwords, sign-ins and spaces from the browser you use now. Tuff reads a copy and never changes it."));
        Add(Views.Cells(5, _browsers.Select(b => Choice(b == source, Views.Column(7, Centred(Mark($"{b.Id}.png", b.Name, 40)), Centred(Views.Text(b.Name, 11.5, _theme.Ink(0.85)))).At(4, 11, 4, 9), b.Name + (_outcomes.GetValueOrDefault(b.Id)?.Worked == true ? ", imported" : ""),
            () => { if (_isImporting) return; (_source, _from) = (b, b.Profiles.FirstOrDefault().Id); Fill(); })), 8));
        var chips = Views.Cells(4, source.Kinds.Select(k => (FrameworkElement)Chip(Short(k), !_off.Contains(k.Id), () => { if (!_off.Remove(k.Id)) _off.Add(k.Id); Fill(); })), 7).At(12, 12, 12, 12);
        var done = _outcomes.GetValueOrDefault(source.Id);
        var import = Pieces.Button(_theme, _isImporting ? "Importing…" : done?.Worked == true ? "Import Again" : "Import", Run);
        import.IsEnabled = !_isImporting && source.Kinds.Any(k => !_off.Contains(k.Id));
        Add(Plate(source.Profiles.Length > 1 ? Pieces.Pick(_theme, "Profile", [.. source.Profiles.Select(p => p.Name)], Math.Max(0, Array.FindIndex(source.Profiles, p => p.Id == _from)), i => _from = source.Profiles[i].Id, symbol: "person.crop.circle") : null,
            chips, Pieces.Row(_theme, done is null ? $"From {source.Name}" : done.Worked ? "Imported" : "Couldn’t import", done?.Text, import, done is null ? null : done.Worked ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")));
        if (!IsFirefox(source) && source.Kinds.Any(k => k.Id == "passwords"))
            Add(Small("Newer versions of Chrome and Edge keep passwords and sign-ins locked to themselves. Export the passwords as a file there, and choose it on the Passwords step."));

        async void Run()
        {
            _isImporting = true;
            Fill();
            try { _outcomes[source.Id] = await Importer.Run(source, _from ?? "", [.. source.Kinds.Select(k => k.Id).Where(k => !_off.Contains(k))], App.MainBrowser.CurrentProfile, _window.Prompts); }
            finally { _isImporting = false; }
            if (_step == Step.Import) Fill();
        }

        static string Short(Importer.Kind kind) => kind.Id switch { "cookies" => "Sign-ins", "autofill" => "Autofill", "tabs" => "Tabs", "spaces" => "Spaces", _ => kind.Title };
    }

    private void Tabs()
    {
        var tabs = Now.Tabs;
        void Set(Action<AppSettings> change) { Change(change); Fill(); }
        Add(Views.Cells(2, new[] { (TabLayout.Vertical, "Vertical", "sidebar.left"), (TabLayout.Horizontal, "Horizontal", "rectangle.topthird.inset.filled") }.Select(l =>
            Choice(tabs.Layout == l.Item1, Views.Column(9, MiniBrowser(l.Item1), Centred(Views.Row(7, new Icon(l.Item3, 14, _theme.Ink(0.8)), Views.Text(l.Item2, 13, _theme.Ink(), bold: true)))).At(9, 9, 9, 10), l.Item2, () => Set(s => s.Tabs.Layout = l.Item1))), 12));
        Add(Views.Cells(2, new[] { (false, "Sectioned", "Pins, Favourites and Tabs", "Arc", "Zen", "rectangle.split.1x2"), (true, "Unified", "Pins and Tabs", "Chrome", "Firefox", "rectangle.stack") }.Select(a =>
            Choice(tabs.UnifiedTabArea == a.Item1, Views.Columns("26,*,auto", new Icon(a.Item6, 16, _theme.Ink(0.75)) { HorizontalAlignment = HorizontalAlignment.Left }, Views.Column(1, Views.Text(a.Item2, 13, _theme.Ink(), bold: true), Views.Text(a.Item3, 11, _theme.Ink(0.55))),
                Views.Row(4, Views.Text("Like", 11, _theme.Ink(0.5)), Mark($"{a.Item4.ToLowerInvariant()}.png", a.Item4, 18), Mark($"{a.Item5.ToLowerInvariant()}.png", a.Item5, 18))).At(12, 9, 10, 10), $"{a.Item2}: {a.Item3}, like {a.Item4} and {a.Item5}", () => Set(s => s.Tabs.UnifiedTabArea = a.Item1))), 12));
        (string, int)[] idle = [("Never", 0), ("12 hours", 12), ("1 day", 24), ("1 week", 168), ("30 days", 720)];
        var close = Pieces.Pick(_theme, "Close tabs I haven’t viewed in", [.. idle.Select(i => i.Item1)], Math.Max(0, Array.FindIndex(idle, i => i.Item2 == tabs.CloseIdleAfterHours)), i => Change(s => s.Tabs.CloseIdleAfterHours = idle[i].Item2), symbol: "archivebox");
        Add(tabs.Layout == TabLayout.Vertical
            ? Plate(Pieces.Row(_theme, "Sidebar on the", null, Pieces.Segments(_theme, "Sidebar on the", [("Left", SidebarSide.Left), ("Right", SidebarSide.Right)], tabs.SidebarSide, v => Change(s => s.Tabs.SidebarSide = v)), "sidebar.left"), close)
            : Plate(Pieces.Row(_theme, "Folders open", null, Pieces.Segments(_theme, "Folders open", [("As a menu", FolderStyle.Dropdown), ("Sideways", FolderStyle.Sideways)], tabs.HorizontalFolderStyle, v => Change(s => s.Tabs.HorizontalFolderStyle = v)), "folder"),
                Switch("Show the bookmarks bar", "bookmark", tabs.ShowBookmarksBar, (s, on) => s.Tabs.ShowBookmarksBar = on), close));
    }

    /// <summary>A browser in miniature, with its tabs at the side or on top.</summary>
    private Border MiniBrowser(TabLayout layout)
    {
        var ink = Rgb.Parse(App.MainBrowser.CurrentSpace.Color);
        var light = ink.IsDark ? new Rgb(255, 255, 255) : new Rgb(20, 20, 22);
        FrameworkElement Line(double width, double height, double alpha) => new Border { Width = width, Height = height, CornerRadius = new CornerRadius(height / 2), Background = _theme.Fixed(light, alpha), HorizontalAlignment = HorizontalAlignment.Left };
        var lines = Views.Column(6);
        foreach (var width in new double[] { 90, 130, 116, 60 }) lines.Children.Add(new Border { Width = width, Height = 5, CornerRadius = new CornerRadius(2.5), Background = _theme.Fixed(new(120, 124, 134), 0.35), HorizontalAlignment = HorizontalAlignment.Left });
        var page = new Border { Background = _theme.Fixed(new(246, 246, 248)), CornerRadius = new CornerRadius(5), Child = lines.At(12, 12, 8) };
        Border Tab(double width, bool isOn) => new() { Height = 14, CornerRadius = new CornerRadius(4), Background = _theme.Fixed(light, isOn ? 0.2 : 0), Child = Views.Row(4, new Border { Width = 6, Height = 6, CornerRadius = new CornerRadius(2), Background = _theme.Fixed(light, 0.6) }, Line(width, 4, isOn ? 0.75 : 0.35)).At(5, 0, 5) };
        FrameworkElement body;
        if (layout == TabLayout.Vertical)
        {
            var side = Views.Column(3, Views.Row(3, Line(5, 5, 0.35), Line(5, 5, 0.35)).At(4, 2, 0, 5));
            var n = 0;
            foreach (var width in new double[] { 34, 26, 38, 22, 30 }) side.Children.Add(Tab(width, n++ == 1));
            body = Views.Columns("68,*", side.At(5, 5, 5), page.At(0, 5, 5, 5));
        }
        else
        {
            var strip = Views.Row(3);
            var n = 0;
            foreach (var width in new double[] { 30, 24, 32 }) strip.Children.Add(Tab(width, n++ == 1));
            body = Views.Rows("22,*", strip.At(6, 5, 6), page.At(5, 2, 5, 5));
        }
        return new Border { Child = body, Height = 112, CornerRadius = new CornerRadius(9), Background = _theme.Fixed(ink) };
    }

    private static readonly (string Name, string Icon, string Color)[] s_presets =
    [
        ("Work", "briefcase.fill", "#0B2233"), ("School", "graduationcap.fill", "#2E1A3A"), ("Personal", "heart.fill", "#2A1020"), ("Projects", "hammer.fill", "#163028"), ("Reading", "book.fill", "#2D2416"), ("Hobbies", "paintbrush.fill", "#1F2A44"),
    ];
    private readonly Dictionary<string, Space> _added = [];

    private void Spaces()
    {
        var browser = _window.Browser;
        var keys = App.Shortcuts.Keys("nextSpace") is { } next ? $" with {next}" : "";
        Add(Words($"Keep work, school and the rest apart. Each space has its own tabs, pinned tabs and colour; switch between them{keys}. Add more any time."));
        var pills = Views.Row(7);
        foreach (var space in browser.Spaces.Take(6))
            pills.Children.Add(new Border { Height = 26, CornerRadius = new CornerRadius(13), Background = _theme.Fixed(Rgb.Parse(space.Color)), BorderBrush = _theme.Fixed(new(255, 255, 255), 0.2), BorderThickness = new Thickness(1), Child = Views.Row(6, new Icon(space.Icon, 11, On(space.Color)), Views.Text(space.Name, 12, On(space.Color))).At(10, 0, 10) });
        if (browser.Spaces.Count > 6) pills.Children.Add(Views.Text($"+{browser.Spaces.Count - 6}", 12, _theme.Ink(0.6)));
        Add(pills);
        Add(Views.Cells(3, s_presets.Select(p =>
        {
            var there = browser.Spaces.FirstOrDefault(s => s.Name.Equals(p.Name, StringComparison.OrdinalIgnoreCase));
            return Choice(there is not null, Views.Columns("auto,*,auto", new Border { Width = 32, Height = 32, CornerRadius = new CornerRadius(9), Background = Shaded(Rgb.Parse(p.Color)), Child = new Icon(p.Icon, 15, On(p.Color)) { HorizontalAlignment = HorizontalAlignment.Center } },
                Views.Text(p.Name, 13, _theme.Ink(), bold: true).At(left: 10), new Icon(there is null ? "plus" : "checkmark", 12, _theme.Ink(0.6))).At(11, 11, 13, 11), p.Name + (there is null ? "" : ", added"), () =>
            {
                if (there is null)
                {
                    var current = browser.CurrentSpace;
                    var space = browser.AddSpace(p.Name);
                    (space.Icon, space.Color) = (p.Icon, p.Color);
                    _added[p.Name] = space;
                    // The one they're in stays the one in front.
                    browser.SwitchSpace(browser.Spaces.IndexOf(current));
                    browser.Edited();
                }
                // Only what was added here goes again, never a space with something in it.
                else if (_added.GetValueOrDefault(p.Name) == there && there.AllTabs.All(t => t.IsBlank)) browser.Delete(there);
                Fill();
            });
        }), 10));
    }

    private SolidColorBrush On(string color) => _theme.Fixed(Rgb.Parse(color).IsDark ? new(255, 255, 255) : new(20, 20, 22));

    private void Appearance()
    {
        var theme = Now.Theme;
        var space = _window.Browser.CurrentSpace;
        var color = theme.UseSpaceColors ? space.Color : theme.TintHex;
        var tint = Rgb.Parse(color);
        (BackgroundStyle Style, string Name, string Summary)[] styles =
        [
            (BackgroundStyle.Glass, "Glass", "See-through: the desktop shows blurred behind the tint."), (BackgroundStyle.Vibrancy, "Vibrancy", "The system’s frosted material, lightly tinted."),
            (BackgroundStyle.Solid, "Solid", "A flat, opaque colour. Nothing shows through."), (BackgroundStyle.Seamless, "Seamless", "The window takes on the colour of the page’s header, so the tabs and the page run together, as in Safari."),
        ];
        Add(Titled("Background", Plate(Views.Cells(4, styles.Select(s => Pieces.Tile(_theme, Pieces.WindowSketch(_theme, s.Style, tint), s.Name, theme.Style == s.Style, 74, () => { Change(x => x.Theme.Style = s.Style); Fill(); })), 4).At(8, 8, 8, 8))), Small(styles.First(s => s.Style == theme.Style).Summary));
        var (dark, light) = (Tuff.Model.Look.SpaceColors[..8], Tuff.Model.Look.SpaceColors[^6..]);
        var isDark = tint.IsDark;
        var swatches = Views.Row(0);
        foreach (var each in isDark ? dark : light) swatches.Children.Add(TintPicker.Swatch(_theme, each, each.Equals(color, StringComparison.OrdinalIgnoreCase), 20, () => Set(each)));
        Add(Plate(Pieces.Row(_theme, "Light or dark", null, Pieces.Segments(_theme, "Light or dark", [("Light", false), ("Dark", true)], isDark, on =>
            {
                // The same place in the other set.
                var (from, to) = on ? (light, dark) : (dark, light);
                Set(to[Math.Clamp(Array.FindIndex(from, c => c.Equals(color, StringComparison.OrdinalIgnoreCase)), 0, to.Length - 1)]);
            })), Pieces.Row(_theme, "Colour", null, swatches)));

        void Set(string hex)
        {
            // The text follows the colour, so the two always go together.
            Change(s => { s.Theme.Appearance = AppearanceMode.Auto; if (!s.Theme.UseSpaceColors) s.Theme.TintHex = hex; });
            if (theme.UseSpaceColors) { space.Color = hex; _window.Browser.Edited(); }
            Fill();
        }
    }

    private static readonly Dictionary<string, Rgb> s_engines = new()
    {
        ["google"] = new(66, 133, 244), ["duckduckgo"] = new(222, 88, 51), ["bing"] = new(12, 132, 157), ["brave"] = new(251, 84, 43), ["ecosia"] = new(36, 120, 88), ["startpage"] = new(101, 115, 255), ["kagi"] = new(200, 145, 20), ["yahoo"] = new(96, 1, 210), ["perplexity"] = new(32, 128, 141), ["qwant"] = new(90, 90, 100),
    };

    private async void Search()
    {
        var engines = (await App.Core.Try("search.engines") as JsonArray ?? []).OfType<JsonObject>().Select(e => (Id: e["id"]?.GetValue<string>() ?? "", Name: e["label"]?.GetValue<string>() ?? "")).Where(e => e.Id != "custom").ToArray();
        if (_step != Step.Search || engines.Length == 0) return;
        _content.Children.Clear();
        var now = engines.FirstOrDefault(e => e.Id == Now.General.SearchEngine, engines[0]);
        Add(new Border { Height = 44, CornerRadius = new CornerRadius(22), Background = _theme.Ink(0.07), BorderBrush = _theme.Ink(0.1), BorderThickness = new Thickness(1), Child = Views.Row(10, new Icon("magnifyingglass", 15, _theme.Ink(0.55)), Views.Text($"Search with {now.Name}", 14, _theme.Ink(0.55))).At(16) });
        Add(Views.Cells(4, engines.Select(e => Choice(e.Id == now.Id, Views.Column(8, Centred(Badge(e.Name, s_engines.GetValueOrDefault(e.Id, new(96, 100, 112)), 36)), Centred(Views.Text(e.Name, 12, _theme.Ink(0.9)))).At(6, 13, 6, 11), e.Name, () => { Change(s => s.General.SearchEngine = e.Id); Fill(); })), 9));
    }

    private void Privacy()
    {
        var sketch = new Border { Height = 98, CornerRadius = new CornerRadius(12), Background = _theme.Fixed(new(246, 246, 248)) };
        Sketch();
        Add(sketch, Plate(
            Switch("Block ads and trackers", "shield", Now.Privacy.BlockAds, (s, on) => { s.Privacy.BlockAds = on; App.WhenIdle(Sketch); }),
            Switch("Hide cookie banners", "list.bullet.rectangle", Now.Mods.HideCookieBanners, (s, on) => { s.Mods.HideCookieBanners = on; App.WhenIdle(Sketch); }),
            Switch("Ask sites not to sell or share my data", "hand.raised", Now.Privacy.GlobalPrivacyControl, (s, on) => s.Privacy.GlobalPrivacyControl = on),
            Switch("Clear history when Tuff quits", "clock.arrow.circlepath", Now.Privacy.ClearHistoryOnQuit, (s, on) => s.Privacy.ClearHistoryOnQuit = on),
            Statistics()));

        Grid Statistics()
        {
            var row = Switch("Share anonymous usage statistics", "chart.bar", Now.Privacy.ShareUsageStats, (s, on) => s.Privacy.ShareUsageStats = on);
            ToolTipService.SetToolTip(row, "Helps improve Tuff. No browsing history, addresses, or personal data are ever sent.");
            return row;
        }

        // A news page in miniature: its adverts go while blocking is on, and its cookie banner while those are hidden.
        void Sketch()
        {
            var (blocks, hides) = (Now.Privacy.BlockAds, Now.Mods.HideCookieBanners);
            Border Line(double width, double alpha = 0.3, double height = 6) => new() { Width = width, Height = height, CornerRadius = new CornerRadius(3), Background = _theme.Fixed(new(90, 94, 106), alpha), HorizontalAlignment = HorizontalAlignment.Left };
            Border Advert(double width, double height) => new() { Width = width, Height = height, CornerRadius = new CornerRadius(5), Background = Shaded(new(240, 150, 60)), HorizontalAlignment = HorizontalAlignment.Left, Child = Centred(Views.Text("Ad", 10, _theme.Fixed(new(255, 255, 255)), bold: true)) };
            var story = Views.Column(7, Line(170, 0.6, 9));
            if (!blocks) story.Children.Add(Advert(300, 22));
            foreach (var width in new double[] { 310, 280, 296, 210 }) story.Children.Add(Line(width));
            if (blocks) foreach (var width in new double[] { 300, 180 }) story.Children.Add(Line(width));
            var side = blocks ? Views.Column(7, new Border { Width = 130, Height = 46, CornerRadius = new CornerRadius(5), Background = _theme.Fixed(new(90, 94, 106), 0.16) }, Line(120), Line(90)) : Views.Column(7, Advert(130, 88));
            var page = new Grid { Children = { Views.Columns("*,auto", story, side).At(16, 14, 16) } };
            if (!hides) page.Children.Add(new Border
            {
                Height = 34, VerticalAlignment = VerticalAlignment.Bottom, Margin = new Thickness(10), CornerRadius = new CornerRadius(8), Background = _theme.Fixed(new(255, 255, 255)), BorderBrush = _theme.Fixed(default, 0.14), BorderThickness = new Thickness(1),
                Child = Views.Columns("*,auto", Views.Row(8, new Icon("circle.hexagongrid", 14, _theme.Fixed(new(90, 94, 106))), Line(150)), new Border { Height = 20, CornerRadius = new CornerRadius(5), Background = _theme.Fixed(new(38, 112, 233)), Child = Views.Text("Accept all", 10, _theme.Fixed(new(255, 255, 255)), bold: true).At(8, 0, 8) }).At(10, 0, 8),
            });
            sketch.Child = page;
            Views.Appear(page, fromY: 0, fromScale: 1, milliseconds: 260);
        }
    }

    private string? _csv;
    private void Passwords()
    {
        Add(Views.Column(7, Plate(
            Switch("Save and fill passwords", "key.fill", Now.Privacy.Passwords, (s, on) => s.Privacy.Passwords = on),
            Pieces.Row(_theme, "Import passwords from a file", _csv ?? "A CSV export from another browser, 1Password or Bitwarden.", Pieces.Button(_theme, "Choose File…", async () =>
            {
                if (await Pickers.Open(_window, ".csv") is not { } file) return;
                _csv = (await Importer.RunFile(file, App.MainBrowser.CurrentProfile)).Text;
                if (_step == Step.Passwords) Fill();
            }), _csv is null ? "square.and.arrow.down" : "checkmark.circle.fill"),
            Switch("Fill in addresses", "person.crop.circle", Now.Privacy.ContactAutofill, (s, on) => s.Privacy.ContactAutofill = on, "Your name, email, phone and address in forms, from the ones you save.")),
            Small("Saved passwords, addresses and cards are encrypted on this PC. Cards are filled only after Windows Hello, and never their security code.")));
        Add(Titled("Use a password manager?", Plate(Views.Cells(3, new[] { ("1Password", "aeblfdkhhhdcdjpifhhbdiojplfjncoa", "1password"), ("Bitwarden", "nngceckbapebfimnlniiiahkandclblb", "bitwarden"), ("Proton Pass", "ghmbeldphafepmbegfdlkpapadhbakde", "protonpass") }.Select(o => Offer(o.Item1, o.Item2, o.Item3, null)), 8).At(8, 8, 8, 8))));
    }

    private void Extensions()
    {
        Add(Words("Tuff runs extensions from the Chrome Web Store, Edge Add-ons and Firefox Add-ons. A few favourites to start with; the rest are a click away in Settings › Extensions."));
        Add(Views.Cells(2, new[]
        {
            ("Dark Reader", "eimadpbcbfnmbkopoojfekhnkhdbieeh", "darkreader", "A dark theme for every site"), ("Grammarly", "kbfnbcaeplbcioakkpcpgfkobkghlhen", "grammarly", "Checks your writing as you type"),
            ("SponsorBlock", "mnjggcdmjocbbbhaepdhchncahnbgone", "sponsorblock", "Skips sponsor segments on YouTube"), ("YouTube Dislikes", "gebbhagfogifgggkldgodflihgfeippi", "ytdislikes", "Brings back dislike counts"),
            ("Refined GitHub", "hlepfoohegkhhmjieoechaddaejaokhf", "refinedgithub", "Small improvements all over GitHub"), ("Wayback Machine", "fpnmgdkabkmnadcjpehmlllkndpkmiak", "wayback", "Saved copies of pages that are gone"),
        }.Select(o => Offer(o.Item1, o.Item2, o.Item3, o.Item4)), 9));
    }

    private readonly HashSet<string> _adding = [];
    private Border Offer(string name, string id, string picture, string? detail)
    {
        var isThere = App.Extensions.Find(id) is not null;
        var words = Views.Column(1, Views.Text(name, 13, _theme.Ink(), bold: true));
        if (detail is not null) words.Children.Add(Views.Text(detail, 11, _theme.Ink(0.55), wrap: true));
        words.VerticalAlignment = VerticalAlignment.Center;
        var add = Pieces.Button(_theme, isThere ? "Added" : _adding.Contains(id) ? "Adding…" : "Add", async () =>
        {
            if (!_adding.Add(id)) return;
            Fill();
            try { await App.Extensions.AddFromStore(ExtensionSource.Chrome, id, _window); }
            finally { _adding.Remove(id); }
            if (_step is Step.Extensions or Step.Passwords) Fill();
        });
        add.IsEnabled = !isThere && _adding.Count == 0;
        AutomationProperties.SetName(add, $"Add {name}");
        add.VerticalAlignment = VerticalAlignment.Center;
        var logo = Mark($"{picture}.png", name, 30);
        // Three beside each other have no room for all of it in a row.
        FrameworkElement content = detail is null ? Views.Column(8, Centred(logo), Centred(words), Centred(add)).At(8, 12, 8, 10) : Views.Columns("auto,*,auto", logo, words.At(10, 0, 6), add).At(11, 9, 9, 9);
        return new Border { Child = content, MinHeight = 56, CornerRadius = new CornerRadius(11), Background = _theme.Ink(0.05) };
    }

    private void Sync()
    {
        var names = _browsers.Where(IsFirefox).Select(b => b.Name).ToArray();
        Add(Views.Columns("auto,*", new Border { Width = 52, Height = 52, CornerRadius = new CornerRadius(13), Background = Shaded(Theme.Orange), Child = new Icon("arrow.triangle.2.circlepath", 24, _theme.Fixed(new(255, 255, 255))) { HorizontalAlignment = HorizontalAlignment.Center } },
            Views.Column(3, Views.Text($"Keep Tuff and {string.Join(" and ", names)} in step", 15, _theme.Ink(), bold: true, wrap: true), Views.Text("Sign in with a Mozilla account and the same things show up in both, and on your other computers. It’s end-to-end encrypted: Mozilla can’t read it.", 12, _theme.Ink(0.55), wrap: true)).At(left: 14)));
        List<(string, string)> kinds = [("Bookmarks", "bookmark"), ("History", "clock"), ("Passwords", "key.fill"), ("Tabs", "macwindow")];
        // Spaces are Zen's sidebar; Firefox has none.
        if (names.Contains("Zen")) kinds.Add(("Spaces", "square.stack.3d.up"));
        Add(Views.Cells(3, kinds.Select(k => new Border { Height = 34, CornerRadius = new CornerRadius(9), Background = _theme.Ink(0.045), Child = Views.Row(8, new Icon(k.Item2, 13, _theme.Ink(0.7)), Views.Text(k.Item1, 12.5, _theme.Ink(0.75))).At(12) }), 8));
        Add(Views.Column(7, Plate(Pieces.Switch(_theme, "Sign in when setup is done", null, _signIn, on => _signIn = on, "person.crop.circle")), Small("Mozilla’s sign-in page opens in a tab when you finish. Make an account there if you don’t have one.")));
    }

    private void Finish()
    {
        var isDefault = DefaultBrowser.IsDefault;
        Add(Plate(Pieces.Row(_theme, "Default browser", isDefault ? null : "Windows asks you to choose in its own settings.", isDefault ? Views.Text("Tuff", 12.5, _theme.Ink(0.5)) : Pieces.Button(_theme, "Make Default…", () => _ = DefaultBrowser.Choose()), isDefault ? "checkmark.circle.fill" : "globe")));
        Add(Titled("Good to know", Plate(Views.Cells(2, new[]
        {
            ("magnifyingglass", "Command bar", App.Shortcuts.Keys("newTab"), "Search, go to a page, find an open tab or run a command, all from one box."), ("macwindow.on.rectangle", "Peek", null, "Shift-click a link to see it in a card over the page. Esc puts it away."),
            ("rectangle.split.2x1", "Split view", App.Shortcuts.Keys("split"), "Two to four pages side by side, in one tab."), ("app.badge", "Web apps", App.Shortcuts.Keys("installApp"), "Page › Install Page as App gives a site its own window and place in the Start menu."),
        }.Select(t =>
        {
            var top = Views.Columns("22,*,auto", new Icon(t.Item1, 15, _theme.Ink(0.75)) { HorizontalAlignment = HorizontalAlignment.Left }, Views.Text(t.Item2, 13, _theme.Ink(), bold: true));
            if (t.Item3 is { } keys) { var hint = Views.KeyHint(keys, _theme.Ink(0.65), _theme.Ink(0.09)); Grid.SetColumn(hint, 2); top.Children.Add(hint); }
            return new Border { CornerRadius = new CornerRadius(9), Background = _theme.Ink(0.04), Child = Views.Column(5, top, Views.Text(t.Item4, 11.5, _theme.Ink(0.6), wrap: true)).At(11, 10, 11, 11) };
        }), 8).At(8, 8, 8, 8))));
    }

    // Pieces

    private static FrameworkElement Centred(FrameworkElement element) { element.HorizontalAlignment = HorizontalAlignment.Center; return element; }

    /// <summary>Something to choose, ringed when it's the one.</summary>
    private PlainButton Choice(bool isOn, FrameworkElement content, string name, Action pick)
    {
        var button = new PlainButton
        {
            Content = content, CornerRadius = new CornerRadius(12), BorderThickness = new Thickness(isOn ? 2 : 1), BorderBrush = _theme.Ink(isOn ? 0.8 : 0.1), Padding = new Thickness(isOn ? 0 : 1), Rest = _theme.Ink(isOn ? 0.09 : 0.04), Hover = _theme.Ink(0.1),
            HorizontalAlignment = HorizontalAlignment.Stretch,
        };
        AutomationProperties.SetName(button, name + (isOn ? ", chosen" : ""));
        button.Click += (_, _) => pick();
        return button;
    }

    private PlainButton Chip(string title, bool isOn, Action pick)
    {
        var button = new PlainButton { Height = 28, CornerRadius = new CornerRadius(14), Rest = _theme.Ink(isOn ? 0.16 : 0.05), Hover = _theme.Ink(isOn ? 0.2 : 0.1), HorizontalAlignment = HorizontalAlignment.Stretch };
        button.Content = Centred(Views.Row(6, new Icon(isOn ? "checkmark" : "plus", 9, _theme.Ink(isOn ? 0.9 : 0.5)), Views.Text(title, 12, _theme.Ink(isOn ? 1 : 0.55)).At(bottom: 1)));
        AutomationProperties.SetName(button, title + (isOn ? ", chosen" : ""));
        button.Click += (_, _) => pick();
        return button;
    }

    /// <summary>A browser's or extension's icon, or its first letter.</summary>
    private FrameworkElement Mark(string file, string name, double size)
    {
        var path = Paths.Beside(Path.Combine("Logos", file));
        FrameworkElement mark = File.Exists(path) ? Views.Picture(path, size) : Badge(name, new(96, 100, 112), size);
        mark.VerticalAlignment = VerticalAlignment.Center;
        Views.Help(mark, name);
        return mark;
    }

    private Border Badge(string name, Rgb color, double size) => new()
    {
        Width = size, Height = size, CornerRadius = new CornerRadius(size * 0.26), Background = Shaded(color), Child = Centred(Views.Text(name[..1].ToUpperInvariant(), size * 0.5, _theme.Fixed(new(255, 255, 255)), bold: true)),
    };
}

/// <summary>Tuff's icon drawing itself: the tile lands, a line goes round the mark, it fills and a light passes over.</summary>
public sealed partial class LogoTile : Grid
{
    public LogoTile(double size)
    {
        (Width, Height, HorizontalAlignment) = (size, size, HorizontalAlignment.Center);
        IsHitTestVisible = false;
        var white = new SolidColorBrush(Microsoft.UI.Colors.White);
        var (mark, line) = (Logo.Path(), Logo.Path());
        mark.Fill = white;
        const double thick = 4;
        (line.Stroke, line.StrokeThickness, line.StrokeLineJoin, line.StrokeDashArray) = (white, thick, PenLineJoin.Round, [Logo.Around / thick, Logo.Around / thick]);
        var light = new TranslateTransform { X = -1.4 };
        var shine = new Border
        {
            CornerRadius = new CornerRadius(size * 0.225),
            Background = new LinearGradientBrush
            {
                StartPoint = new(0, 0.3), EndPoint = new(1, 0.7), RelativeTransform = light,
                GradientStops = { new GradientStop { Offset = 0.3, Color = Windows.UI.Color.FromArgb(0, 255, 255, 255) }, new GradientStop { Offset = 0.5, Color = Windows.UI.Color.FromArgb(70, 255, 255, 255) }, new GradientStop { Offset = 0.7, Color = Windows.UI.Color.FromArgb(0, 255, 255, 255) } },
            },
        };
        Children.Add(new Border
        {
            CornerRadius = new CornerRadius(size * 0.225), BorderBrush = new SolidColorBrush(Windows.UI.Color.FromArgb(40, 255, 255, 255)), BorderThickness = new Thickness(1),
            Background = new LinearGradientBrush { StartPoint = new(0, 0), EndPoint = new(0, 1), GradientStops = { new GradientStop { Offset = 0, Color = Windows.UI.Color.FromArgb(255, 44, 62, 66) }, new GradientStop { Offset = 1, Color = Windows.UI.Color.FromArgb(255, 14, 26, 28) } } },
        });
        Children.Add(Logo.Sized(size * 0.54, mark, line));
        Children.Add(shine);
        if (Motion.IsReduced) { line.Opacity = 0; return; }
        Views.Appear(this, fromY: 10, fromScale: 0.7, milliseconds: 420);
        mark.Opacity = 0;
        var board = new Storyboard();
        void Move(DependencyObject target, string property, double from, double to, double begin, double seconds)
        {
            var move = new DoubleAnimation { From = from, To = to, BeginTime = TimeSpan.FromSeconds(begin), Duration = TimeSpan.FromSeconds(seconds), EnableDependentAnimation = true, EasingFunction = new CubicEase { EasingMode = EasingMode.EaseInOut } };
            Storyboard.SetTarget(move, target);
            Storyboard.SetTargetProperty(move, property);
            board.Children.Add(move);
        }
        Move(line, "StrokeDashOffset", Logo.Around / thick, 0, 0.15, 0.95);
        Move(mark, "Opacity", 0, 1, 0.95, 0.35);
        Move(line, "Opacity", 1, 0, 1.2, 0.3);
        Move(light, "X", -1.4, 1.4, 1.25, 0.9);
        Loaded += (_, _) => board.Begin();
    }
}
