using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Tuff.Model;

namespace Tuff;

/// <summary>What's behind the button in the address: what can be done with the page, extensions that aren't pinned, the site's own
/// settings and the zoom. The Mac's Sidebar/PageMenu.swift.</summary>
public sealed class SiteMenu
{
    private const double Inner = 224, Gap = 6;
    private readonly MainWindow _window;
    private readonly Theme _theme;
    private readonly FrameworkElement _at;
    private readonly Tab? _tab;
    private readonly Grid _holder = new() { Width = Inner };
    private Action _close = () => { };

    private SiteMenu(MainWindow window, FrameworkElement at) => (_window, _theme, _at, _tab) = (window, window.Theme, at, window.Browser.SelectedTab);

    public static void Show(MainWindow window, FrameworkElement at)
    {
        var menu = new SiteMenu(window, at);
        menu._holder.Children.Add(menu.Main());
        menu._close = window.ShowPopover(new Border { Child = menu._holder, Padding = new Thickness(12) }, at);
    }

    private Page? Page => _tab?.Page as Page;
    private bool IsWeb => Addresses.IsWebPage(_tab?.Url);
    private string? Host => Addresses.Host(_tab?.Url);

    /// <summary>Another page of the menu comes in from a side: its right, or going back its left.</summary>
    private void Turn(FrameworkElement to, bool isBack = false)
    {
        _holder.Children.Clear();
        _holder.Children.Add(to);
        Motion.Slide(to, new(isBack ? -40 : 40, 0), new(0), 0.3, 0.82, (0, 1));
    }

    private void Then(Action action) { _close(); action(); }

    // The first page

    private FrameworkElement Main()
    {
        var column = Views.Column(14, Actions());
        if (ExtensionStores.Find(_tab?.Url) is { } offered && App.Extensions.Find(offered.Id) is null)
        {
            var add = new PlainButton
            {
                Content = Views.Row(8, new Icon("plus", 13, _theme.Ink()), Views.Text("Add This Extension to Tuff", 12.5, _theme.Ink(), bold: true)).At(left: 12), Height = 34, CornerRadius = new CornerRadius(10),
                Rest = _theme.Accent(0.26), Hover = _theme.Accent(0.36), HorizontalAlignment = HorizontalAlignment.Stretch,
            };
            add.Click += (_, _) => Then(() => _ = App.Extensions.AddFromStore(offered.Source, offered.Id, _window));
            column.Children.Add(add);
        }
        column.Children.Add(Views.Column(8, Heading("Extensions"), ExtensionTiles()));
        column.Children.Add(Footer());
        return column;
    }

    private TextBlock Heading(string text) => Views.Text(text, 12, _theme.Ink(0.55), bold: true).At(left: 2);

    private PlainButton Tile(FrameworkElement content, string help, Action run, double height, bool enabled = true, bool active = false)
    {
        var tile = new PlainButton
        {
            Content = content, Height = height, CornerRadius = new CornerRadius(9), BorderThickness = new Thickness(1), BorderBrush = _theme.Ink(0.06), HorizontalAlignment = HorizontalAlignment.Stretch,
            Rest = active ? _theme.Accent(0.26) : _theme.Ink(0.08), Hover = active ? _theme.Accent(0.34) : _theme.Ink(0.15), IsEnabled = enabled,
        };
        tile.Click += (_, _) => run();
        Views.Help(tile, help);
        return tile;
    }

    private Grid Actions()
    {
        var isAwake = Page?.Core is not null;
        var isReading = Page?.Card.Reader is not null;
        PlainButton Action(string symbol, string help, Action run, bool enabled, bool active = false) =>
            Tile(new Icon(symbol, 17, _theme.Ink(enabled ? 0.88 : 0.28)) { HorizontalAlignment = HorizontalAlignment.Center }, help, run, 36, enabled, active);
        PlainButton Command(string id, string? title, bool enabled, bool active = false) =>
            Action(Commands.Get(id).Symbol, App.Shortcuts.Help(id, title), () => Then(() => _window.Run(id)), enabled, active);

        var tiles = new List<PlainButton>
        {
            Action("camera", App.Shortcuts.Help("screenshot", "Screenshot"), () => Turn(Captures()), isAwake),
            Command("reader", isReading ? "Exit Reader Mode" : "Reader Mode", isAwake && IsWeb, isReading),
            Command("translate", "Translate This Page with Google", IsWeb),
            Action("text.line.2.summary", "Summaries aren’t in Tuff for Windows yet", () => { }, false),
        };
        if (App.Settings.Current.Privacy.BlockAds)
        {
            var isAllowed = App.Settings.Current.Privacy.AllowsAds(Host);
            var shield = Action(isAllowed ? "shield.slash" : "shield", isAllowed ? "Block Ads on This Site" : "Allow Ads on This Site", () => Then(() => _ = _window.ToggleBlocking(_tab!)), IsWeb);
            tiles.Add(shield);
            if (!isAllowed && IsWeb && Page is { } page) _ = ShowCount(shield, page);
        }
        tiles.Add(Command("zap", null, isAwake && IsWeb));
        tiles.Add(Command("pictureInPicture", null, isAwake));
        tiles.Add(Command("share", null, IsWeb));
        return Views.Cells(4, tiles, Gap);
    }

    /// <summary>How many requests the blocker stopped on the page, beside its shield.</summary>
    private async Task ShowCount(PlainButton tile, Page page)
    {
        var count = await App.Blocker.Count(page);
        if (count <= 0) return;
        var icon = tile.Content as FrameworkElement;
        tile.Content = null;
        tile.Content = new Grid
        {
            HorizontalAlignment = HorizontalAlignment.Center,
            Children =
            {
                icon!,
                new Border { Child = new TextBlock { Text = count > 999 ? "999+" : count.ToString(), FontSize = 9.5, FontWeight = Microsoft.UI.Text.FontWeights.Bold, FontFamily = Views.Font, Foreground = _theme.Fixed(new(255, 255, 255)), HorizontalAlignment = HorizontalAlignment.Center },
                    Background = _theme.Accent(), CornerRadius = new CornerRadius(7.5), MinWidth = 16, Height = 15, Padding = new Thickness(4, 0.5, 4, 0), Margin = new Thickness(18, -14, -18, 0), VerticalAlignment = VerticalAlignment.Center, HorizontalAlignment = HorizontalAlignment.Center },
            },
        };
        Views.Help(tile, $"Allow Ads on This Site\n{(count == 1 ? "1 request" : $"{count} requests")} blocked on this page");
    }

    private Grid ExtensionTiles()
    {
        const double size = (Inner - Gap * 5) / 6;
        var tiles = new List<FrameworkElement>();
        foreach (var record in App.Extensions.All.Where(r => r.Enabled && r.Pinned != true && (!_window.Browser.IsPrivate || r.AllowIncognito == true)))
        {
            FrameworkElement picture = App.Extensions.Icon(record) is { } icon
                ? new Image { Source = icon, Width = 16, Height = 16, HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center }
                : new Icon("puzzlepiece.extension", 16, _theme.Ink(0.7)) { HorizontalAlignment = HorizontalAlignment.Center };
            var tile = Tile(picture, record.Name, () => Then(() => ExtensionPopup.Click(_window, record, _at)), size);
            void Pin() { App.Extensions.SetPinned(record, true); _holder.Children.Clear(); _holder.Children.Add(Main()); }
            var pin = new PlainButton
            {
                Width = 18, Height = 18, CornerRadius = new CornerRadius(9), Rest = _theme.Panel(), Hover = _theme.Panel(), BorderBrush = _theme.Ink(0.2), BorderThickness = new Thickness(1), Visibility = Visibility.Collapsed,
                HorizontalAlignment = HorizontalAlignment.Left, VerticalAlignment = VerticalAlignment.Top, Margin = new Thickness(-5, -5, 0, 0), Content = new Icon("pin", 11, _theme.Ink(0.85)) { HorizontalAlignment = HorizontalAlignment.Center },
            };
            pin.Click += (_, _) => Pin();
            Views.Help(pin, "Pin Beside the Address");
            var cell = new Grid { Background = Theme.Clear, Children = { tile, pin } };
            cell.PointerEntered += (_, _) => pin.Visibility = Visibility.Visible;
            cell.PointerExited += (_, _) => pin.Visibility = Visibility.Collapsed;
            cell.RightTapped += (_, e) =>
            {
                e.Handled = true;
                var menu = new Menu(_window).Item("Pin Beside the Address", "pin", Pin);
                if (new ExtensionManifest(Extensions.Folder(record.Id)).OptionsPage is { } options)
                    menu.Item("Options…", "gearshape", () => Then(() => _window.Open($"chrome-extension://{record.Id}/{options.TrimStart('/')}")));
                menu.Line().Item("Manage Extensions…", "puzzlepiece.extension", () => Then(() => _window.Run("extensions"))).Show(tile, e.GetPosition(tile));
            };
            tiles.Add(cell);
        }
        tiles.Add(Tile(new Icon("plus", 15, _theme.Ink(0.65)) { HorizontalAlignment = HorizontalAlignment.Center }, "Add Extensions…", () => Then(() => _window.Run("extensions")), size));
        return Views.Cells(6, tiles, Gap);
    }

    private Grid Footer()
    {
        var isInsecure = Uri.TryCreate(_tab?.Url, UriKind.Absolute, out var uri) && uri.Scheme == "http" && !uri.IsLoopback;
        var words = Views.Row(6, new Icon(isInsecure ? "lock.open" : IsWeb ? "lock" : "info.circle", 14, isInsecure ? _theme.Fixed(Theme.Red) : _theme.Ink(0.7)),
            Views.Text(isInsecure ? "Not Secure" : IsWeb ? "Secure" : "Tuff Page", 12.5, _theme.Ink(0.85), bold: true).At(bottom: 1));
        if (IsWeb) words.Children.Add(new Icon("chevron.right", 10, _theme.Ink(0.4)));
        var site = new PlainButton { Content = words.At(11, 0, 11), Height = 34, CornerRadius = new CornerRadius(10), Rest = _theme.Ink(0.08), Hover = _theme.Ink(0.14), IsEnabled = IsWeb };
        site.Click += (_, _) => Turn(Site());
        if (IsWeb) Views.Help(site, $"Your connection to this site is{(isInsecure ? "n’t" : "")} encrypted. Site settings and permissions");
        var footer = Views.Columns("auto,*,auto", site, new Border());
        if (Page?.Core is null || Page.IsInternal) return footer;

        var label = Views.Text("", 12, _theme.Ink(0.8), bold: true);
        label.HorizontalAlignment = HorizontalAlignment.Center;
        void Say() => label.Text = $"{Math.Round((_tab?.Zoom ?? 1) * 100)}%";
        void Zoom(string id) { _window.Run(id); App.WhenIdle(Say); }
        Say();
        var reset = new PlainButton { Content = label, MinWidth = 42, Height = 26, CornerRadius = new CornerRadius(7), Hover = _theme.Ink(0.1) };
        reset.Click += (_, _) => Zoom("zoomReset");
        Views.Help(reset, App.Shortcuts.Help("zoomReset"));
        var zoom = new Border
        {
            Child = Views.Row(0, Views.IconButton(_theme, "minus", App.Shortcuts.Help("zoomOut"), () => Zoom("zoomOut"), 26, 13), reset, Views.IconButton(_theme, "plus", App.Shortcuts.Help("zoomIn"), () => Zoom("zoomIn"), 26, 13)),
            Height = 34, Padding = new Thickness(3, 4, 3, 4), CornerRadius = new CornerRadius(10), Background = _theme.Ink(0.08),
        };
        Grid.SetColumn(zoom, 2);
        footer.Children.Add(zoom);
        return footer;
    }

    private StackPanel Titled(string title, params UIElement[] rows)
    {
        var top = Views.Row(4, Views.IconButton(_theme, "chevron.left", "Back", () => Turn(Main(), isBack: true), 24, 13), Views.Text(title, 13, _theme.Ink(), bold: true).At(bottom: 1));
        var column = Views.Column(10, top.At(left: -4));
        foreach (var row in rows) column.Children.Add(row);
        return column;
    }

    // Screenshots

    private StackPanel Captures()
    {
        PlainButton Option(string id, string symbol, string title, string text)
        {
            var words = Views.Column(1, Views.Text(title, 13, _theme.Ink(0.92), bold: true), Views.Text(text, 11, _theme.Ink(0.5)));
            words.VerticalAlignment = VerticalAlignment.Center;
            var row = Views.Columns("40,*,auto", new Icon(symbol, 20, _theme.Ink(0.7)), words, new Icon("chevron.right", 11, _theme.Ink(0.3)));
            var button = new PlainButton { Content = row.At(6, 0, 10), Height = 52, CornerRadius = new CornerRadius(12), Rest = _theme.Ink(0.07), Hover = _theme.Ink(0.14), BorderBrush = _theme.Ink(0.06), BorderThickness = new Thickness(1), HorizontalAlignment = HorizontalAlignment.Stretch };
            button.Click += (_, _) => Then(() => _window.Run(id));
            return button;
        }
        return Titled("Screenshot",
            Views.Column(6, Option("screenshotArea", "crop", "Area", "Drag over what you want"), Option("screenshotVisible", "macwindow", "Visible Page", "What’s on screen now"), Option("screenshot", "arrow.up.and.down", "Full Page", "Top to bottom")),
            Views.Text("Copied, and saved to Downloads.", 11, _theme.Ink(0.45)).At(left: 2));
    }

    // The site's own settings

    private static readonly (string Key, string Symbol, string Title)[] s_permissions =
    [
        ("camera", "video", "Camera"), ("microphone", "mic", "Microphone"), ("geolocation", "location", "Location"), ("notifications", "bell", "Notifications"), ("popups", "macwindow.on.rectangle", "Pop-ups"),
        ("javascript", "curlybraces", "JavaScript"), ("autoplay", "play.rectangle", "Autoplay"), ("userAgent", "desktopcomputer", "User Agent"), ("neverSleep", "moon.zzz", "Unloading"),
    ];

    private StackPanel Site()
    {
        var url = _tab?.Url;
        var column = Views.Column(4);
        foreach (var (key, symbol, title) in s_permissions)
        {
            var choice = new PlainButton { Height = 26, CornerRadius = new CornerRadius(8), Rest = _theme.Ink(0.08), Hover = _theme.Ink(0.15) };
            var usual = App.Settings.Current.Privacy;
            string Usual(bool allows) => $"Default ({(allows ? "Allow" : "Block")})";
            (string? Value, string Label)[] options = key switch
            {
                "popups" => [(null, Usual(!usual.BlockPopups)), ("allow", "Allow"), ("block", "Block")],
                "javascript" => [(null, Usual(usual.JavaScript)), ("allow", "Allow"), ("block", "Block")],
                "autoplay" => [(null, $"Default ({(usual.Autoplay switch { AutoplayPolicy.Muted => "Muted only", AutoplayPolicy.Never => "Never", _ => "Allow" })})"), ("allow", "Allow"), ("muted", "Muted only"), ("never", "Never")],
                "userAgent" => [(null, "Default"), ("safari", "Tuff’s own"), ("chrome", "Chrome"), ("firefox", "Firefox"), ("macSafari", "Safari on a Mac")],
                "neverSleep" => [(null, "Default"), ("allow", "Never")],
                _ => [(null, "Ask"), ("allow", "Allow"), ("block", "Block")],
            };
            void Say() => choice.Content = Views.Row(4, Views.Text(options.FirstOrDefault(o => o.Value == App.Sites.Get(url, key), options[0]).Label, 12, _theme.Ink(0.85), bold: true), new Icon("chevron.down", 10, _theme.Ink(0.5))).At(9, 0, 7);
            Say();
            choice.Click += (_, _) =>
            {
                var menu = new Menu(_window);
                foreach (var (value, label) in options) menu.Item(label, null, () => { App.Sites.Set(url, key, value); Say(); }, ticked: App.Sites.Get(url, key) == value);
                menu.Show(choice);
            };
            Views.Help(choice, title);
            var row = Views.Columns("24,*,auto", new Icon(symbol, 15, _theme.Ink(0.7)) { HorizontalAlignment = HorizontalAlignment.Left }, Views.Text(title, 13, _theme.Ink(0.9)), choice);
            row.Height = 32;
            column.Children.Add(row);
        }
        var name = Addresses.DisplayHost(url ?? "");
        PlainButton Wide(string title, Action run)
        {
            var button = new PlainButton { Content = Views.Text(title, 12.5, _theme.Ink(0.9), bold: true).At(11, 0, 11, 1), Height = 30, CornerRadius = new CornerRadius(9), Rest = _theme.Ink(0.08), Hover = _theme.Ink(0.15), HorizontalAlignment = HorizontalAlignment.Stretch };
            button.Click += (_, _) => Then(run);
            return button;
        }
        return Titled(name, column.At(left: 2), Views.Text("Reload the page for a change to count.", 11, _theme.Ink(0.45), wrap: true).At(left: 2),
            Views.Column(6, Wide("Clear Website Data…", () => _ = ClearData(url, name)), Wide("All Settings for This Site…", () => SettingsWindow.Open("websites/" + Addresses.Origin(url)))));
    }

    private async Task ClearData(string? url, string name)
    {
        if (await WebsiteData.SiteOf(url) is not { } site) return;
        if (!await _window.Prompts.Present(new Prompt { Symbol = "trash", IconUrl = _tab?.FaviconUrl, Title = $"Clear {site}’s website data?", Message = $"Its cookies and site storage are removed in every profile. You may be signed out of {site}.", Confirm = "Clear", Destructive = true })) return;
        await WebsiteData.Remove(site);
        _window.Toast("trash", $"Cleared {name}’s data");
    }
}
