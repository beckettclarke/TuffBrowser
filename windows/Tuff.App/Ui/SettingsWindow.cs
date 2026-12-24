using System.Text.Json.Nodes;
using Microsoft.UI;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Tuff.Model;
using Windows.Graphics;

namespace Tuff;

/// <summary>Settings, in a window of their own: sections down the side, rows of switches and choices.</summary>
public sealed partial class SettingsWindow : Window
{
    private static SettingsWindow? s_open;
    private static readonly (string Id, string Title, string Symbol)[] s_sections =
    [
        ("general", "General", "gearshape"), ("theme", "Appearance", "paintbrush"), ("tabs", "Tabs", "square.on.square"), ("spaces", "Spaces & Profiles", "square.stack.3d.up"),
        ("search", "Search", "magnifyingglass"), ("privacy", "Privacy", "hand.raised"), ("passwords", "Passwords", "key"), ("autofill", "Addresses & Cards", "creditcard"), ("extensions", "Extensions", "puzzlepiece.extension"), ("websites", "Websites", "globe"), ("downloads", "Downloads", "arrow.down.circle"),
        ("import", "Import", "square.and.arrow.down.on.square"), ("sync", "Sync", "arrow.triangle.2.circlepath"), ("backup", "Backup & Restore", "archivebox"), ("shortcuts", "Shortcuts", "keyboard"), ("advanced", "Advanced", "slider.horizontal.3"), ("about", "About", "info.circle"),
    ];

    private readonly Theme _theme = new();
    private readonly StackPanel _sections = new() { Spacing = 2 };
    private readonly StackPanel _page = new() { Spacing = 18, MaxWidth = 620 };
    private readonly ScrollViewer _scroll;
    private string _section = "general";
    private Action<string>? _recording;
    private readonly PromptHost _prompts;

    /// <summary>For debug scripts.</summary>
    public static SettingsWindow? Shown => s_open;

    public static void Open(string? section)
    {
        if (s_open is null) { s_open = new SettingsWindow(); s_open.Closed += (_, _) => s_open = null; }
        s_open.Show(section is null ? s_open._section : s_sections.Any(s => s.Id == section) ? section : "general");
        s_open.Activate();
    }

    private static AppSettings Now => App.Settings.Current;
    private static void Change(Action<AppSettings> change) => App.Settings.Update(change);

    private SettingsWindow()
    {
        Title = "Tuff Settings";
        ExtendsContentIntoTitleBar = true;
        SystemBackdrop = new MicaBackdrop { Kind = Microsoft.UI.Composition.SystemBackdrops.MicaKind.BaseAlt };
        AppWindow.SetIcon(Paths.Beside("Tuff.ico"));
        var scale = App.ActiveWindow is { } window ? window.Content.XamlRoot?.RasterizationScale ?? 1 : 1;
        AppWindow.Resize(new SizeInt32((int)(880 * scale), (int)(660 * scale)));
        if (App.ActiveWindow is { } over)
            AppWindow.Move(new PointInt32(over.AppWindow.Position.X + (over.AppWindow.Size.Width - AppWindow.Size.Width) / 2, over.AppWindow.Position.Y + (over.AppWindow.Size.Height - AppWindow.Size.Height) / 2));

        _scroll = new ScrollViewer { Content = _page, Padding = new Thickness(28, 44, 28, 28), HorizontalScrollMode = ScrollMode.Disabled };
        var side = new Border { Child = _sections, Padding = new Thickness(10, 44, 10, 10) };
        var root = Views.Columns("210,*", side, new Border { Child = _scroll, Background = _theme.Ink(0.04), CornerRadius = new CornerRadius(12, 0, 0, 0) });
        var drag = new Grid { Height = 36, VerticalAlignment = VerticalAlignment.Top, Background = Theme.Clear, HorizontalAlignment = HorizontalAlignment.Stretch };
        _prompts = new PromptHost(_theme, () => { });
        Content = new Grid { Children = { new Border { Background = _theme.TintAt(0.6) }, root, drag, _prompts } };
        SetTitleBar(drag);
        App.Settings.Changed += Restyle;
        Closed += (_, _) => { App.Settings.Changed -= Restyle; StopRecording(); _backup?.Discard(); };
        Restyle();
    }

    private void Restyle()
    {
        _theme.Apply(Rgb.Parse(Now.Theme.UseSpaceColors ? App.MainBrowser.CurrentSpace.Color : Now.Theme.TintHex), true);
        ((Grid)Content).RequestedTheme = _theme.ElementTheme;
        var bar = AppWindow.TitleBar;
        bar.ButtonBackgroundColor = bar.ButtonInactiveBackgroundColor = Colors.Transparent;
        bar.ButtonForegroundColor = bar.ButtonHoverForegroundColor = _theme.InkColor;
        bar.ButtonHoverBackgroundColor = global::Windows.UI.Color.FromArgb(30, _theme.InkColor.R, _theme.InkColor.G, _theme.InkColor.B);
    }

    private void StopRecording()
    {
        _recording = null;
        foreach (var window in App.Windows) window.Recorder = null;
    }

    private void Show(string section)
    {
        StopRecording();
        _section = section;
        var byKeyboard = _sections.Children.OfType<PlainButton>().Any(b => b.FocusState == FocusState.Keyboard);
        _sections.Children.Clear();
        foreach (var (id, title, symbol) in s_sections)
        {
            var button = new PlainButton
            {
                Content = Views.Row(11, new Icon(symbol, 15, _theme.Ink(id == section ? 1 : 0.65)), Views.Text(title, 13.5, _theme.Ink(id == section ? 1 : 0.8))).At(left: 10), Height = 34, CornerRadius = new CornerRadius(9),
                Rest = id == section ? _theme.Ink(0.13) : Theme.Clear, Hover = _theme.Ink(0.08), HorizontalAlignment = HorizontalAlignment.Stretch,
            };
            button.Click += (_, _) => Show(id);
            // The buttons are made anew each time, which would leave the keyboard on the first one.
            if (id == section && !_again) button.Loaded += (_, _) => button.Focus(byKeyboard ? FocusState.Keyboard : FocusState.Pointer);
            _sections.Children.Add(button);
        }
        _page.Children.Clear();
        _page.Children.Add(Views.Text(s_sections.First(s => s.Id == section).Title, 22, _theme.Ink(), bold: true));
        switch (section)
        {
            case "general": General(); break;
            case "theme": Appearance(); break;
            case "tabs": Tabs(); break;
            case "spaces": Spaces(); break;
            case "search": Search(); break;
            case "privacy": Privacy(); break;
            case "passwords": Passwords(); break;
            case "autofill": AddressesAndCards(); break;
            case "extensions": ExtensionList(); break;
            case "websites": Websites(); break;
            case "downloads": DownloadsPage(); break;
            case "import": Import(); break;
            case "sync": Sync(); break;
            case "backup": BackupAndRestore(); break;
            case "shortcuts": Shortcuts(); break;
            case "advanced": Advanced(); break;
            case "about": About(); break;
        }
        _scroll.ChangeView(null, 0, null, true);
    }

    // Pieces

    private void Group(string? title, params FrameworkElement?[] rows)
    {
        var stack = new StackPanel();
        foreach (var row in rows.OfType<FrameworkElement>())
        {
            if (stack.Children.Count > 0) stack.Children.Add(new Border { Height = 1, Background = _theme.Ink(0.07), Margin = new Thickness(14, 0, 14, 0) });
            stack.Children.Add(row);
        }
        var plate = new Border { Child = stack, Background = _theme.Ink(0.05), BorderBrush = _theme.Ink(0.07), BorderThickness = new Thickness(1), CornerRadius = new CornerRadius(12) };
        _page.Children.Add(title is null ? plate : Views.Column(7, Views.Text(title, 12.5, _theme.Ink(0.6), bold: true).At(left: 4), plate));
    }

    private Grid Row(string title, string? help, FrameworkElement control)
    {
        var words = Views.Column(2, Views.Text(title, 13.5, _theme.Ink(), wrap: true));
        if (help is not null) words.Children.Add(Views.Text(help, 12, _theme.Ink(0.55), wrap: true));
        words.VerticalAlignment = VerticalAlignment.Center;
        control.VerticalAlignment = VerticalAlignment.Center;
        var row = Views.Columns("*,auto", words, control.At(left: 16));
        row.Padding = new Thickness(14, 10, 14, 10);
        row.MinHeight = 46;
        return row;
    }

    private Grid Switch(string title, string? help, bool on, Action<AppSettings, bool> set)
    {
        var toggle = new ToggleSwitch { IsOn = on, OnContent = null, OffContent = null, MinWidth = 0 };
        toggle.Toggled += (_, _) => Change(s => set(s, toggle.IsOn));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(toggle, title);
        return Row(title, help, toggle);
    }

    private Grid Choice<T>(string title, string? help, (string Label, T Value)[] options, T now, Action<AppSettings, T> set)
    {
        var box = new ComboBox { MinWidth = 150, FontSize = 13, CornerRadius = new CornerRadius(8) };
        foreach (var (label, _) in options) box.Items.Add(label);
        box.SelectedIndex = Array.FindIndex(options, o => EqualityComparer<T>.Default.Equals(o.Value, now));
        box.SelectionChanged += (_, _) => { if (box.SelectedIndex >= 0) Change(s => set(s, options[box.SelectedIndex].Value)); };
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(box, title);
        return Row(title, help, box);
    }

    /// <summary>A choice other rows depend on: the page is drawn again when it changes, where it was.</summary>
    private Grid Redrawing(Grid row)
    {
        if (row.Children.LastOrDefault() is ComboBox box) box.SelectionChanged += (_, _) => Again();
        else if (row.Children.LastOrDefault() is ToggleSwitch toggle) toggle.Toggled += (_, _) => Again();
        return row;
    }

    private bool _again;
    private void Again()
    {
        var at = _scroll.VerticalOffset;
        _again = true;
        Show(_section);
        _again = false;
        _page.UpdateLayout();
        _scroll.ChangeView(null, at, null, true);
    }

    private Grid Range(string title, string? help, double low, double high, double step, double now, Func<double, string> show, Action<AppSettings, double> set)
    {
        var label = Views.Text(show(now), 12.5, _theme.Ink(0.7));
        label.MinWidth = 40;
        var slider = new Slider { Minimum = low, Maximum = high, StepFrequency = step, Value = now, Width = 170, IsThumbToolTipEnabled = false };
        slider.ValueChanged += (_, e) => { label.Text = show(e.NewValue); Change(s => set(s, e.NewValue)); };
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(slider, title);
        return Row(title, help, Views.Row(10, slider, label));
    }

    private Grid Typed(string title, string? help, string placeholder, string now, Action<AppSettings, string> set)
    {
        var field = Fields.Box(_theme, placeholder, 13, now);
        field.LostFocus += (_, _) => Change(s => set(s, field.Text.Trim()));
        var frame = Fields.Framed(_theme, field);
        frame.Width = 260;
        return Row(title, help, frame);
    }

    private PlainButton Button(string title, Action run, bool danger = false)
    {
        var button = new PlainButton { Content = Views.Text(title, 12.5, danger ? _theme.Fixed(Theme.Red) : _theme.Ink(), bold: true).At(14, 0, 14, 1), Height = 28, CornerRadius = new CornerRadius(14), Rest = _theme.Ink(0.1), Hover = _theme.Ink(0.17) };
        button.Click += (_, _) => run();
        return button;
    }

    // Sections

    private void General()
    {
        Group("When Tuff opens and closes",
            Switch("Reopen tabs from last time", null, Now.General.RestoreSession, (s, on) => s.General.RestoreSession = on),
            Switch("Ask before quitting", null, Now.Behavior.ConfirmQuit, (s, on) => s.Behavior.ConfirmQuit = on),
            Row("Default browser", DefaultBrowser.IsDefault ? "Links from other apps open in Tuff." : "Links from other apps open in another browser. Windows asks you to choose in its own settings.", Button(DefaultBrowser.IsDefault ? "Open Windows Settings" : "Make Default…", () => _ = DefaultBrowser.Choose())));
        Group("Memory",
            Choice("Unload background tabs after", "An unloaded tab stays in the sidebar and loads again when you go to it.", [("5 minutes", 5), ("15 minutes", 15), ("30 minutes", 30), ("1 hour", 60), ("4 hours", 240), ("Never", 0)], Now.General.SleepAfterMinutes, (s, v) => s.General.SleepAfterMinutes = v));
        Group("Animations",
            Switch("Reduce motion", null, Now.General.ReduceMotion, (s, on) => s.General.ReduceMotion = on),
            Choice("Speed", null, [("Relaxed", AnimationSpeed.Relaxed), ("Normal", AnimationSpeed.Normal), ("Snappy", AnimationSpeed.Snappy)], Now.General.AnimationSpeed, (s, v) => s.General.AnimationSpeed = v));
    }

    private void Appearance()
    {
        Group("Window",
            Choice("Background", "Glass and Vibrancy let your desktop show through. Solid uses the least graphics power.", [("Glass", BackgroundStyle.Glass), ("Vibrancy", BackgroundStyle.Vibrancy), ("Solid", BackgroundStyle.Solid), ("Seamless", BackgroundStyle.Seamless)], Now.Theme.Style, (s, v) => s.Theme.Style = v),
            Switch("Use each space’s colour", null, Now.Theme.UseSpaceColors, (s, on) => s.Theme.UseSpaceColors = on),
            Range("Tint strength", null, 0.2, 1, 0.02, Now.Theme.TintOpacity, v => $"{v * 100:0}%", (s, v) => s.Theme.TintOpacity = v),
            Range("Page corners", null, 0, 24, 1, Now.Theme.CardRadius, v => $"{v:0}", (s, v) => s.Theme.CardRadius = v),
            Range("Space around pages", null, 0, 16, 1, Now.Theme.CardInset, v => $"{v:0}", (s, v) => s.Theme.CardInset = v));
        Group("Pages", Choice("Colours websites use", null, [("Same as Windows", AppearanceMode.Auto), ("Light", AppearanceMode.Light), ("Dark", AppearanceMode.Dark)], Now.Theme.Appearance, (s, v) => s.Theme.Appearance = v));
    }

    private void Tabs()
    {
        Group("Layout",
            Choice("Tabs show", null, [("In a sidebar", TabLayout.Vertical), ("Along the top", TabLayout.Horizontal)], Now.Tabs.Layout, (s, v) => s.Tabs.Layout = v),
            Choice("In Incognito windows", null, [("In a sidebar", TabLayout.Vertical), ("Along the top", TabLayout.Horizontal)], Now.Tabs.IncognitoLayout, (s, v) => s.Tabs.IncognitoLayout = v),
            Choice("Sidebar is on the", null, [("Left", SidebarSide.Left), ("Right", SidebarSide.Right)], Now.Tabs.SidebarSide, (s, v) => s.Tabs.SidebarSide = v),
            Range("Sidebar width", null, 200, 420, 4, Now.General.SidebarWidth, v => $"{v:0}", (s, v) => s.General.SidebarWidth = v),
            Switch("Show a hidden sidebar at the window’s edge", null, Now.Behavior.PeekSidebarOnEdge, (s, on) => s.Behavior.PeekSidebarOnEdge = on),
            Switch("Hide the top bar", "It slides in, with the window’s buttons, when you move to the top of the window.", Now.Behavior.HideTopBar, (s, on) => s.Behavior.HideTopBar = on),
            Switch("Compact rows", null, Now.Tabs.CompactRows, (s, on) => s.Tabs.CompactRows = on),
            Switch("Unified tab area", "Folders and tabs mix in one list, without a pinned section.", Now.Tabs.UnifiedTabArea, (s, on) => s.Tabs.UnifiedTabArea = on),
            Switch("Always show close buttons", null, Now.Tabs.AlwaysShowCloseButton, (s, on) => s.Tabs.AlwaysShowCloseButton = on),
            Switch("Bookmarks bar", "Shows with tabs along the top.", Now.Tabs.ShowBookmarksBar, (s, on) => s.Tabs.ShowBookmarksBar = on));
        Group("Tabs along the top",
            Choice("Folders open", "Sideways keeps a folder’s tabs in the strip, beside its name.", [("As a menu", FolderStyle.Dropdown), ("Sideways", FolderStyle.Sideways)], Now.Tabs.HorizontalFolderStyle, (s, v) => s.Tabs.HorizontalFolderStyle = v),
            Choice("When there are too many tabs", null, [("Scroll", TabOverflow.Scroll), ("Shrink", TabOverflow.Shrink)], Now.Tabs.HorizontalTabOverflow, (s, v) => s.Tabs.HorizontalTabOverflow = v));
        Group("Opening and closing",
            Choice("New tabs go", null, [("At the top", NewTabPosition.Top), ("At the bottom", NewTabPosition.Bottom)], Now.Tabs.NewTabPosition, (s, v) => s.Tabs.NewTabPosition = v),
            Choice("Closing a tab shows", null, [("The one below", AfterClose.Below), ("The one above", AfterClose.Above), ("The last one used", AfterClose.Recent)], Now.Tabs.AfterClose, (s, v) => s.Tabs.AfterClose = v),
            Switch("Links opened in a new tab come to the front", null, Now.Tabs.ForegroundLinks, (s, on) => s.Tabs.ForegroundLinks = on),
            Choice("Archive tabs I haven’t viewed in", "Archived tabs are kept on the History page for 30 days.", [("12 hours", 12), ("1 day", 24), ("1 week", 168), ("30 days", 720), ("Never", 0)], Now.Tabs.CloseIdleAfterHours, (s, v) => s.Tabs.CloseIdleAfterHours = v));
    }

    private void Spaces()
    {
        var browser = App.MainBrowser;
        var window = App.Windows.FirstOrDefault(w => w.Browser == browser);
        Group("Spaces", [.. browser.Spaces.Select(space => Row(space.Name, browser.ProfileOf(space).Name, Button("Edit…", () => { if (window is null) return; window.BringForward(); SpaceEditor.Show(window, space); })))]);
        Group("Profiles", [.. browser.Profiles.Select(profile => Row(profile.Name, profile == browser.Profiles[0] ? "The first profile can’t be deleted." : "Its own sign-ins, history and favourites.",
            Views.Row(8, Button("Rename…", async () =>
            {
                if (window is null) return;
                window.BringForward();
                var result = await window.Prompts.Ask(new Prompt { Symbol = "person", Title = "Rename profile", Confirm = "Rename", Fields = [new("Name", profile.Name)] });
                if (result.Confirmed && result.Fields[0].Trim().Length > 0) { profile.Name = result.Fields[0].Trim(); browser.Edited(); Show("spaces"); }
            }), profile == browser.Profiles[0] ? new Border() : Button("Delete…", async () =>
            {
                if (window is null) return;
                window.BringForward();
                if (!await window.Prompts.Present(new Prompt { Symbol = "person", Title = $"Delete “{profile.Name}”?", Message = "Its sign-ins, history and favourites are deleted. Its spaces move to your first profile.", Confirm = "Delete", Destructive = true })) return;
                await App.Core.Try("history.clear", new() { ["profile"] = profile.Id.ToString() });
                App.Core.Tell("sidebar.profileDeleted", new() { ["id"] = profile.Id.ToString() });
                await window.DeleteProfileData(profile);
                browser.Delete(profile);
                Show("spaces");
            }, danger: true))))]);
    }

    private async void Search()
    {
        var engines = await App.Core.Try("search.engines") as JsonArray;
        if (_section != "search") return;
        var options = (engines ?? []).OfType<JsonObject>().Select(e => (e["label"]!.GetValue<string>(), e["id"]!.GetValue<string>())).ToArray();
        Group("Search engine",
            options.Length == 0 ? null : Choice("Search with", null, options, Now.General.SearchEngine, (s, v) => s.General.SearchEngine = v),
            Typed("Custom address", "Used when “Custom” is chosen. Put %s where the words go.", "https://example.com/?q=%s", Now.Search.CustomTemplate, (s, v) => s.Search.CustomTemplate = v),
            Switch("Suggestions from the search engine", "What you type in the command bar is sent to it as you type.", Now.General.SearchSuggestions, (s, on) => s.General.SearchSuggestions = on));
        Group("The command bar also finds",
            Switch("History", null, Now.Search.HistorySuggestions, (s, on) => s.Search.HistorySuggestions = on),
            Switch("Open tabs", null, Now.Search.OpenTabSuggestions, (s, on) => s.Search.OpenTabSuggestions = on),
            Switch("Bookmarks", null, Now.Search.BookmarkSuggestions, (s, on) => s.Search.BookmarkSuggestions = on),
            Switch("Bangs", "Type !w cats to search Wikipedia, !yt for YouTube, and thousands more.", Now.Mods.Bangs, (s, on) => s.Mods.Bangs = on));
    }

    private void Privacy()
    {
        Group("History",
            Switch("Remember pages you visit", null, Now.Privacy.SaveHistory, (s, on) => s.Privacy.SaveHistory = on),
            Switch("Clear history when Tuff quits", "Also closed and archived tabs, and the downloads list.", Now.Privacy.ClearHistoryOnQuit, (s, on) => s.Privacy.ClearHistoryOnQuit = on),
            Row("Clear history", null, Button("Clear…", () => { if (App.ActiveWindow is { } window) { window.BringForward(); window.Run("clearHistory"); } }, danger: true)));
        SiteData();
        Group("Ads and trackers",
            Switch("Block ads and trackers", App.Blocker.Version is { } version ? $"Uses uBlock Origin Lite {version}, by Raymond Hill." : "Uses uBlock Origin Lite, by Raymond Hill, which Tuff downloads.", Now.Privacy.BlockAds, (s, on) => s.Privacy.BlockAds = on),
            Switch("Hide cookie notices", null, Now.Mods.HideCookieBanners, (s, on) => s.Mods.HideCookieBanners = on),
            Row("Sites where ads are allowed", Now.Privacy.AdBlockAllowlist.Count == 0 ? "None. Add one from the Page menu while you’re on it." : string.Join(", ", Now.Privacy.AdBlockAllowlist),
                Now.Privacy.AdBlockAllowlist.Count == 0 ? new Border() : Button("Clear", () => { Change(s => s.Privacy.AdBlockAllowlist.Clear()); Show("privacy"); })));
        Group("Lists for other languages", [.. Blocker.Regions.Select(region => Switch(region.Name, null, Now.Privacy.RegionalFilterLists.Contains(region.Id), (s, on) => { s.Privacy.RegionalFilterLists.Remove(region.Id); if (on) s.Privacy.RegionalFilterLists.Add(region.Id); }))]);
        MyFilterRules();
        Group("Tracking and safety",
            Switch("Block tracking cookies", "Stops known trackers from following you between sites.", Now.Privacy.BlockCrossSiteCookies, (s, on) => s.Privacy.BlockCrossSiteCookies = on),
            Switch("Remove tracking from links", "Takes out the parts of an address that only tell sites where you came from.", Now.Mods.StripTrackingParams, (s, on) => s.Mods.StripTrackingParams = on),
            Switch("Upgrade to HTTPS", "Tries a secure connection first, and uses HTTP if the site has none.", Now.Privacy.UpgradeToHttps, (s, on) => s.Privacy.UpgradeToHttps = on),
            Switch("Always use secure connections", "Warns you before opening a site that has no HTTPS.", Now.Privacy.HttpsOnly, (s, on) => s.Privacy.HttpsOnly = on),
            Switch("Ask sites not to sell or share my data", "Sends the Global Privacy Control signal.", Now.Privacy.GlobalPrivacyControl, (s, on) => s.Privacy.GlobalPrivacyControl = on),
            Switch("Warn about dangerous sites", "Uses Microsoft Defender SmartScreen. Applies to tabs you open from now on.", Now.Privacy.FraudWarnings, (s, on) => s.Privacy.FraudWarnings = on));
        Group("What pages may do",
            Switch("Block pop-ups", null, Now.Privacy.BlockPopups, (s, on) => s.Privacy.BlockPopups = on),
            Switch("Block all location requests", null, Now.Privacy.BlockLocationRequests, (s, on) => s.Privacy.BlockLocationRequests = on),
            Switch("JavaScript", "Most sites need it. Applies to tabs you open from now on.", Now.Privacy.JavaScript, (s, on) => s.Privacy.JavaScript = on));
    }

    private string _search = "";

    private async void Passwords()
    {
        var found = await App.Core.Try("passwords.list") as JsonObject;
        if (_section != "passwords") return;
        Group(null, Switch("Offer to save and fill passwords", "They’re kept on this PC, encrypted, and shared by all your profiles.", Now.Privacy.Passwords, (s, on) => s.Privacy.Passwords = on));
        if (found is null || found["unavailable"]?.GetValue<bool>() == true)
        {
            Group(null, Row("Your passwords can’t be opened", "The key that protects them couldn’t be read. They’re still on this PC.", new Border()));
            return;
        }
        var logins = found["logins"]!.AsArray().OfType<JsonObject>().OrderBy(l => Said(l, "host"), StringComparer.OrdinalIgnoreCase).ToList();
        var list = new StackPanel { Spacing = 0 };
        var field = Fields.Box(_theme, $"Search {logins.Count} {(logins.Count == 1 ? "password" : "passwords")}", 13, _search);
        field.TextChanged += (_, _) => { _search = field.Text; Fill(); };
        _page.Children.Add(Views.Columns("*,auto,auto", Fields.Framed(_theme, field), Button("Add…", () => _ = EditPassword(null)).At(left: 8), Button("Import…", () => Show("import")).At(left: 8)));
        _page.Children.Add(new Border { Child = list, Background = _theme.Ink(0.05), BorderBrush = _theme.Ink(0.07), BorderThickness = new Thickness(1), CornerRadius = new CornerRadius(12) });
        Fill();
        var never = found["never"]?.AsArray().Select(n => n!.GetValue<string>()).ToList() ?? [];
        if (never.Count > 0)
            Group("Never saved for", [.. never.Select(site => Row(Addresses.DisplayHost(site), null, Button("Remove", async () => { await App.Core.Try("passwords.removeNever", new() { ["origin"] = site }); Show("passwords"); })))]);
        if (logins.Count > 0) Group(null, Row("Export", "Makes a file of every password that anyone can read. Delete it once you’ve used it.", Button("Export…", () => _ = ExportPasswords())));

        void Fill()
        {
            list.Children.Clear();
            var shown = logins.Where(l => _search.Length == 0 || Said(l, "host").Contains(_search, StringComparison.OrdinalIgnoreCase) || Said(l, "username").Contains(_search, StringComparison.OrdinalIgnoreCase)).Take(300).ToList();
            foreach (var login in shown)
            {
                if (list.Children.Count > 0) list.Children.Add(new Border { Height = 1, Background = _theme.Ink(0.07), Margin = new Thickness(14, 0, 14, 0) });
                list.Children.Add(Row(Said(login, "host"), Said(login, "username") is { Length: > 0 } name ? name : "No username", Views.Row(6,
                    Button("Copy", async () =>
                    {
                        if (await Reveal(login) is not { } secret) return;
                        PageMenu.Copy(secret["password"]!.GetValue<string>(), isSecret: true);
                        App.ActiveWindow?.Toast("key", "Password copied");
                    }), Button("Edit…", () => _ = EditPassword(login)))));
            }
            if (shown.Count == 0) list.Children.Add(Row(logins.Count == 0 ? "No saved passwords" : "Nothing matches", logins.Count == 0 ? "Sign in to a site and Tuff offers to save it." : null, new Border()));
        }
    }

    private static string Said(JsonObject from, string key) => from[key]?.GetValue<string>() ?? "";

    private async Task<JsonObject?> Reveal(JsonObject login) =>
        await OwnerCheck.Pass(WinRT.Interop.WindowNative.GetWindowHandle(this), $"See the password for {Said(login, "host")}")
            ? await App.Core.Try("passwords.reveal", new() { ["id"] = Said(login, "id") }) as JsonObject : null;

    private async Task EditPassword(JsonObject? login)
    {
        var secret = login is null ? null : await Reveal(login);
        if (login is not null && secret is null) return;
        var result = await _prompts.Ask(new Prompt
        {
            Symbol = "key", Title = login is null ? "Add password" : Said(login, "host"), Confirm = "Save", Alternate = login is null ? null : "Delete",
            Fields = [.. login is null ? [new Prompt.Field("example.com")] : Array.Empty<Prompt.Field>(), new("Username", login is null ? "" : Said(login, "username")), new("Password", secret is null ? "" : Said(secret, "password"), Secure: true),
                new("One-time code key (optional)", secret is null ? "" : Said(secret, "totp"))],
        });
        if (result.Alternate)
        {
            if (await _prompts.Present(new Prompt { Symbol = "key", Title = $"Delete the password for {Said(login!, "host")}?", Message = "It’s also deleted from your other devices if passwords sync.", Confirm = "Delete", Destructive = true }))
                await App.Core.Try("passwords.remove", new() { ["id"] = Said(login!, "id") });
        }
        else if (result.Confirmed)
        {
            var at = login is null ? 1 : 0;
            var (name, password, code) = (result.Fields[at].Trim(), result.Fields[at + 1], result.Fields[at + 2].Trim());
            if (password.Length == 0) return;
            var with = new JsonObject { ["username"] = name, ["password"] = password, ["totp"] = code.Length > 0 ? code : null };
            if (login is not null) { with["id"] = Said(login, "id"); await App.Core.Try("passwords.update", with); }
            else
            {
                var site = result.Fields[0].Trim();
                if (Addresses.Origin(site.Contains("://") ? site : "https://" + site) is not { } origin) return;
                with["origin"] = origin;
                await App.Core.Try("passwords.save", with);
            }
        }
        else return;
        Show("passwords");
    }

    private async Task ExportPasswords()
    {
        if (!await _prompts.Present(new Prompt { Symbol = "key", Title = "Export every password?", Message = "Anyone who opens the file can read them.", Confirm = "Export", Destructive = true })) return;
        if (!await OwnerCheck.Pass(WinRT.Interop.WindowNative.GetWindowHandle(this), "Export your passwords", always: true)) return;
        if (await Pickers.Save(this, "Passwords.csv") is not { } file || await App.Core.Try("passwords.exportCSV") is not { } text) return;
        await File.WriteAllTextAsync(file, text.GetValue<string>());
    }

    private string _syncShown = "";

    /// <summary>Redraws itself while it shows, when something changed: sync goes on in the core.</summary>
    private async void Sync()
    {
        _syncShown = "";
        var place = Views.Column(18);
        _page.Children.Add(place);
        while (_page.Children.Contains(place) && s_open == this)
        {
            var status = await App.Core.Try("sync.status") as JsonObject;
            if (!_page.Children.Contains(place)) return;
            var text = status?.ToJsonString() ?? "none";
            if (text != _syncShown)
            {
                _syncShown = text;
                // Groups go on the page: moved from there to their place.
                var before = _page.Children.Count;
                if (status is null) Group(null, Row("Sync isn’t available", "The part of Tuff that syncs isn’t running. Start Tuff again.", new Border()));
                else SyncGroups(status);
                var made = _page.Children.Skip(before).ToList();
                foreach (var group in made) _page.Children.Remove(group);
                place.Children.Clear();
                foreach (var group in made) place.Children.Add(group);
            }
            await Task.Delay(1000);
        }
    }

    private void SyncGroups(JsonObject status)
    {
        bool On(string key) => status[key]?.GetValue<bool>() == true;
        void Tell(string method, JsonObject? with = null) { App.Core.Tell(method, with); _syncShown = ""; }
        var error = status["error"]?.GetValue<string>();
        if (!On("signedIn"))
        {
            Group("Mozilla account",
                Row(On("finishing") ? "Setting up your account…" : "Sync with Firefox, Zen and Tuff on your other devices", "Sign in on Mozilla’s page, in a new tab. Make an account there if you don’t have one.",
                    On("finishing") ? new Border() : Button("Sign In…", () => { Tell("sync.signIn"); App.Windows.FirstOrDefault(w => w.Browser == App.MainBrowser)?.BringForward(); })),
                error is null ? null : Row("Couldn’t sign in", error, new Border()));
            Group("Tuff on Apple devices", Row("iCloud works only on Apple’s devices", "Sign in to the same Mozilla account in Tuff on your Mac. It can use iCloud at the same time, and passes everything on to your iPhone.", new Border()));
            return;
        }
        var last = status["lastSynced"] is { } time ? $"Last synced {Ago(DateTimeOffset.FromUnixTimeSeconds((long)time.GetValue<double>()))}" : "Not synced yet";
        Group("Mozilla account",
            Row(status["email"]?.GetValue<string>() is { Length: > 0 } email ? email : "Signed in", null, Button("Sign Out…", async () =>
            {
                if (await _prompts.Present(new Prompt { Symbol = "arrow.triangle.2.circlepath", Title = "Sign out of sync?", Message = "What’s on this PC stays here, and stops changing with your other devices.", Confirm = "Sign Out" })) Tell("sync.signOut");
            })),
            Row(On("syncing") ? "Syncing…" : error is null ? "Up to date" : "Couldn’t sync", error ?? last,
                On("needsSignIn") ? Button("Sign In Again…", () => Tell("sync.signIn")) : Button("Sync Now", () => Tell("sync.now"))));
        Group("What to sync", [.. status["kinds"]!.AsArray().OfType<JsonObject>().Select(kind => Told(Said(kind, "title"), null, kind["on"]?.GetValue<bool>() == true, on => Tell("sync.setKind", new() { ["kind"] = Said(kind, "id"), ["on"] = on }))),
            Told("Include open tabs", "Also sync each space’s open tabs, not just pinned tabs and favourites.", On("includesOpenTabs"), on => Tell("sync.setOpenTabs", new() { ["on"] = on }))]);
        var profiles = App.MainBrowser.Profiles;
        if (On("needsProfile") || profiles.Count > 1)
        {
            var box = new ComboBox { MinWidth = 150, FontSize = 13, CornerRadius = new CornerRadius(8), PlaceholderText = "Choose…" };
            foreach (var profile in profiles) box.Items.Add(profile.Name);
            box.SelectedIndex = profiles.FindIndex(p => p.Id.ToString().Equals(status["profile"]?.GetValue<string>(), StringComparison.OrdinalIgnoreCase));
            box.SelectionChanged += (_, _) => { if (box.SelectedIndex >= 0) Tell("sync.setProfile", new() { ["profile"] = profiles[box.SelectedIndex].Id.ToString() }); };
            Group(null, Row("Profile", On("needsProfile") ? "Choose whose bookmarks and history sync. Sync waits until you do." : "Whose bookmarks and history sync. Changing it merges that profile’s with what’s synced.", box));
        }
        var devices = status["devices"]?.AsArray().OfType<JsonObject>().ToList() ?? [];
        if (devices.Count > 0)
            Group("Your other devices", [.. devices.Select(device => { var count = device["tabs"]?.AsArray().Count ?? 0; return Row(Said(device, "name"), count == 1 ? "1 tab open" : $"{count} tabs open", new Border()); })]);
    }

    private Grid Told(string title, string? help, bool on, Action<bool> tell)
    {
        var toggle = new ToggleSwitch { IsOn = on, OnContent = null, OffContent = null, MinWidth = 0 };
        toggle.Toggled += (_, _) => tell(toggle.IsOn);
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(toggle, title);
        return Row(title, help, toggle);
    }

    public static string Ago(DateTimeOffset when) => (DateTimeOffset.UtcNow - when) switch
    {
        { TotalMinutes: < 1 } => "just now", { TotalMinutes: < 2 } => "a minute ago", { TotalHours: < 1 } ago => $"{ago.TotalMinutes:0} minutes ago",
        { TotalHours: < 2 } => "an hour ago", { TotalDays: < 1 } ago => $"{ago.TotalHours:0} hours ago", var ago => $"{Math.Max(1, ago.TotalDays):0} days ago",
    };

    private void MyFilterRules()
    {
        var box = new TextBox
        {
            Text = Blocker.MyRules, AcceptsReturn = true, TextWrapping = TextWrapping.NoWrap, Height = 130, FontFamily = new FontFamily("Cascadia Mono, Consolas"), FontSize = 12.5, IsSpellCheckEnabled = false,
            PlaceholderText = "||ads.example.com^\nexample.com##.banner", CornerRadius = new CornerRadius(9),
        };
        box.LostFocus += (_, _) => { var text = box.Text.ReplaceLineEndings("\n"); if (text != Blocker.MyRules) App.Blocker.SetMyRules(text); };
        var stack = Views.Column(8, Views.Text("One rule on each line, as uBlock Origin writes them.", 12, _theme.Ink(0.55), wrap: true), box);
        stack.Padding = new Thickness(14, 12, 14, 14);
        Group("My filter rules", stack);
    }

    private void Websites()
    {
        var sites = App.Sites.All.OrderBy(s => s.Key).ToList();
        if (sites.Count == 0) { Group(null, Row("No sites here yet", "Sites you zoom, or give a permission to, show here.", new Border())); return; }
        Group(null, [.. sites.Select(site =>
        {
            var says = site.Value.Permissions.Select(p => $"{(p.Value == "allow" ? "May use" : "Can’t use")} {p.Key.Replace("app:", "links to ")}").ToList();
            if (site.Value.Zoom is { } zoom) says.Add($"Zoom {zoom * 100:0}%");
            return Row(Addresses.DisplayHost(site.Key), string.Join(" · ", says), Button("Reset", () => { App.Sites.Remove(site.Key); Show("websites"); }));
        })]);
    }

    private void DownloadsPage()
    {
        Group("Location",
            Row("Save files to", Downloads.Folder, Button("Change…", async () => { if (App.ActiveWindow is { } window && await Pickers.Folder(window) is { } folder) { Change(s => s.Downloads.FolderPath = folder); Show("downloads"); } })),
            Switch("Ask where to save each file", null, Now.Downloads.AskWhereToSave, (s, on) => s.Downloads.AskWhereToSave = on),
            null);
        Group("During and after",
            Switch("Show the downloads list when a download starts", null, Now.Downloads.ShowPanelOnStart, (s, on) => s.Downloads.ShowPanelOnStart = on),
            Switch("Open safe files after downloading", "PDFs, pictures, audio, video and text files.", Now.Downloads.OpenSafeFiles, (s, on) => s.Downloads.OpenSafeFiles = on));
        // Settings belong to the normal windows: Incognito downloads aren't counted here.
        var list = App.Downloads.For(false).ToList();
        var going = list.Count(i => i.State == DownloadState.Running);
        var ended = list.Count(i => i.State is DownloadState.Finished or DownloadState.Failed);
        var clear = Button("Clear Finished", () => { App.Downloads.ClearFinished(false); Show("downloads"); });
        clear.IsEnabled = ended > 0;
        Group("This session", Row("Downloads list", list.Count == 0 ? "Nothing downloaded yet." : $"{going} in progress, {ended} finished", clear));
    }

    private void Shortcuts()
    {
        _page.Children.Add(Views.Text("Click a shortcut, then press the new keys. Backspace removes it and Esc leaves it as it was.", 13, _theme.Ink(0.6), wrap: true));
        foreach (var group in Commands.All.Where(c => !char.IsDigit(c.Id[^1])).GroupBy(c => c.Group))
            Group(group.Key, [.. group.Select(command =>
            {
                var chip = Button(App.Shortcuts.Keys(command.Id) ?? "None", () => { });
                chip.Click += (_, _) => Record(command, chip);
                var row = Row(command.Title.TrimEnd('…'), null, chip);
                if (Now.WindowsShortcuts.ContainsKey(command.Id))
                    ((Grid)row).Children.Add(Aligned(Views.IconButton(_theme, "arrow.uturn.backward", "Back to the usual shortcut", () => { Change(s => s.WindowsShortcuts.Remove(command.Id)); Show("shortcuts"); }, 24, 12)));
                return row;
            })]);

        static FrameworkElement Aligned(PlainButton button) { button.HorizontalAlignment = HorizontalAlignment.Right; button.Margin = new Thickness(0, 0, 4, 0); return button; }
    }

    private void Record(Command command, PlainButton chip)
    {
        StopRecording();
        void Label(string text) => chip.Content = Views.Text(text, 12.5, _theme.Ink(), bold: true).At(14, 0, 14, 1);
        Label("Press keys…");
        // The keyboard hook looks at the active browser window, so every one of them gets the recorder.
        _recording = keys =>
        {
            var key = keys.Split('+')[^1];
            if (keys == "Escape") { StopRecording(); Show("shortcuts"); return; }
            var isRemoval = keys is "Back" or "Delete";
            var usable = keys.Contains("Ctrl+") || keys.Contains("Alt+") || key.Length > 1 && key[0] == 'F';
            if (!isRemoval && !usable) { Label("Use Ctrl or Alt"); return; }
            StopRecording();
            Change(s => s.WindowsShortcuts[command.Id] = isRemoval ? "" : keys);
            Show("shortcuts");
        };
        foreach (var window in App.Windows) window.Recorder = keys => _recording?.Invoke(keys);
    }

    private void Advanced()
    {
        Group("Pages",
            Choice("Zoom", "For sites you haven’t zoomed yourself.", [.. Page.ZoomSteps.Where(z => z is >= 0.5 and <= 2).Select(z => ($"{z * 100:0}%", z))], Now.Advanced.DefaultZoom, (s, v) => s.Advanced.DefaultZoom = v),
            Switch("Swipe to go back and forward", "On a touchscreen. Applies to tabs you open from now on.", Now.Advanced.SwipeNavigation, (s, on) => s.Advanced.SwipeNavigation = on),
            Switch("Show where links go", null, Now.Advanced.LinkPreviews, (s, on) => s.Advanced.LinkPreviews = on),
            Switch("Developer tools", null, Now.Advanced.WebInspector, (s, on) => s.Advanced.WebInspector = on),
            Redrawing(Choice("User agent", "What Tuff tells sites it is. Applies to tabs you open from now on.", [("Tuff’s own", UserAgentMode.Safari), ("Chrome", UserAgentMode.Chrome), ("Firefox", UserAgentMode.Firefox), ("Safari on a Mac", UserAgentMode.MacSafari), ("Custom", UserAgentMode.Custom)], Now.Advanced.UserAgent, (s, v) => s.Advanced.UserAgent = v)),
            Now.Advanced.UserAgent == UserAgentMode.Custom ? Typed("Custom user agent", null, "Mozilla/5.0 …", Now.Advanced.CustomUserAgent, (s, v) => s.Advanced.CustomUserAgent = v) : null);
        Group("Files",
            Row("Tuff’s data", Paths.Data, Button("Show", () => Downloads.Reveal(Path.Combine(Paths.Data, "settings.json")))),
            Row("Log", "What went wrong lately, if anything did.", Button("Show", () => Downloads.Reveal(Paths.Log))));
    }

    private void About()
    {
        // The updater says how far it is while this page shows.
        var status = Row("Software update", App.Updates.Status, Button("Check Now", App.Updates.CheckNow));
        var words = ((StackPanel)status.Children[0]).Children.OfType<TextBlock>().Last();
        void Say() => words.Text = App.Updates.Status;
        status.Loaded += (_, _) => App.Updates.Changed += Say;
        status.Unloaded += (_, _) => App.Updates.Changed -= Say;
        Group(null, status,
            Choice("Channel", "Nightly builds have the newest changes, and the newest bugs.", [("Stable", false), ("Nightly", true)], App.Updates.IsNightly, (_, v) => App.Updates.IsNightly = v),
            Told("Check automatically", "Once a day.", App.Updates.IsAutomatic, on => App.Updates.IsAutomatic = on));
        Group(null,
            Row("Tuff for Windows", $"Version {Updates.Version}, an early build", new Border()),
            Row("WebView2", Engine.InstalledVersion ?? "Not installed", new Border()),
            Row("tuff-core", App.Core.IsRunning ? "Running" : "Not running. Suggestions, history, bookmarks and sync need it.", new Border()));
    }
}
