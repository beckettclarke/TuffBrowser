using System.Text.Json.Nodes;
using Microsoft.UI;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Tuff.Model;

namespace Tuff;

/// <summary>The pages of Settings that are mostly switches and choices, in the Mac's words (Settings/SettingsView.swift).
/// `SettingsIndex` finds their rows by title.</summary>
public sealed partial class SettingsWindow
{
    private static string Percent(double value) => $"{value * 100:0}%";
    /// <summary>" (Ctrl+T)", or nothing without a shortcut.</summary>
    private static string Keys(string command) => App.Shortcuts.Keys(command) is { } keys ? $" ({keys})" : "";

    private void General()
    {
        Subtitle("How Tuff starts, quits and moves.");
        Group("Default browser", Row("Default browser", DefaultBrowser.IsDefault ? "Links from other apps open in Tuff." : "Links from other apps open in another browser. Windows asks you to choose in its own settings.",
            Button(DefaultBrowser.IsDefault ? "Open Windows Settings" : "Make Default…", () => _ = DefaultBrowser.Choose())));
        Group("Startup & quitting",
            Switch("Reopen tabs", "Pick up where you left off when Tuff opens. Spaces, pinned tabs and favourites are always kept.", Now.General.RestoreSession, (s, on) => s.General.RestoreSession = on),
            Switch("Ask before quitting", null, Now.Behavior.ConfirmQuit, (s, on) => s.Behavior.ConfirmQuit = on));
        Group("Menus",
            Switch("Native right-click menu", "Use the browser engine’s own menu instead of Tuff’s when you right-click a page.", Now.Behavior.NativeContextMenu, (s, on) => s.Behavior.NativeContextMenu = on));
    }

    // Appearance

    private void ThemePage()
    {
        Subtitle("The window’s background and colour.");
        var theme = Now.Theme;
        var tint = Rgb.Parse(theme.UseSpaceColors ? App.MainBrowser.CurrentSpace.Color : theme.TintHex);
        (BackgroundStyle Style, string Name, string Summary)[] styles =
        [
            (BackgroundStyle.Glass, "Glass", "See-through: the desktop shows blurred behind the tint."), (BackgroundStyle.Vibrancy, "Vibrancy", "The system’s frosted material, lightly tinted."),
            (BackgroundStyle.Solid, "Solid", "A flat, opaque colour. Nothing shows through."), (BackgroundStyle.Seamless, "Seamless", "The window takes on the colour of the page’s header, so the tabs and the page run together, as in Safari."),
        ];
        Group("Background", Tiles(4, styles.Select(s => Tile(WindowSketch(s.Style, tint), s.Name, theme.Style == s.Style, 74, () => { Change(x => x.Theme.Style = s.Style); Again(); }))));
        Footer(styles.First(s => s.Style == theme.Style).Summary);
        var isClear = theme.Style is BackgroundStyle.Glass or BackgroundStyle.Vibrancy;
        var isPlain = theme.Style == BackgroundStyle.Seamless;
        Group("Window",
            isClear ? Range("Transparency", null, 0, 0.8, 0.02, 1 - theme.TintOpacity, Percent, (s, v) => s.Theme.TintOpacity = 1 - v) : null,
            isPlain ? null : Range("Grain", null, 0, 1, 0.02, theme.Grain, Percent, (s, v) => s.Theme.Grain = v),
            isPlain ? null : Range("Sheen", null, 0, 1, 0.02, theme.Sheen, Percent, (s, v) => s.Theme.Sheen = v),
            Switch("Seamless in Incognito windows", "They take on the page’s colour, whatever other windows do.", theme.IncognitoSeamless, (s, on) => s.Theme.IncognitoSeamless = on));
        Group("Colour",
            Told("Each space has its own colour", null, theme.UseSpaceColors, on => { Change(s => s.Theme.UseSpaceColors = on); Again(); }),
            theme.UseSpaceColors
                ? Row($"“{App.MainBrowser.CurrentSpace.Name}” colour", null, TintPicker.Row(_theme, App.MainBrowser.CurrentSpace.Color, hex => { App.MainBrowser.CurrentSpace.Color = hex; App.MainBrowser.Edited(); Restyle(); }))
                : Row("Tint", null, TintPicker.Row(_theme, theme.TintHex, hex => Change(s => s.Theme.TintHex = hex))),
            Choice("Sidebar text", "Match Tint picks light or dark text to suit the colour.", [("Match Tint", AppearanceMode.Auto), ("Light", AppearanceMode.Dark), ("Dark", AppearanceMode.Light)], theme.Appearance, (s, v) => s.Theme.Appearance = v));
        Group("Page",
            Range("Corner radius", null, 0, 24, 1, theme.CardRadius, v => $"{v:0}", (s, v) => s.Theme.CardRadius = v),
            Range("Border gap", null, 0, 20, 1, theme.CardInset, v => $"{v:0}", (s, v) => s.Theme.CardInset = v),
            Choice("Websites use", null, [("Same as Windows", AppearanceMode.Auto), ("Light", AppearanceMode.Light), ("Dark", AppearanceMode.Dark)], theme.PageAppearance, (s, v) => s.Theme.PageAppearance = v));
        Footer("The rounded card the page sits in, and the gap between it and the window’s edge.");
        Below(Button("Reset Theme", () => { Change(s => s.Theme = s.Theme.Fresh()); Again(); }), "Reset Theme");
    }

    private Grid WindowSketch(BackgroundStyle style, Rgb tint) => Pieces.WindowSketch(_theme, style, tint);

    private void Layout()
    {
        Subtitle("Where your tabs go.");
        var tabs = Now.Tabs;
        // What's on the page depends on which layouts are in use.
        Grid Where(string title, TabLayout now, Action<AppSettings, TabLayout> set) =>
            Row(title, null, Segments(title, [("Vertical", TabLayout.Vertical), ("Horizontal", TabLayout.Horizontal)], now, v => { Change(s => set(s, v)); Again(); }));
        Group("Tabs",
            Where("Tabs show", tabs.Layout, (s, v) => s.Tabs.Layout = v),
            Where("Incognito windows", tabs.IncognitoLayout, (s, v) => s.Tabs.IncognitoLayout = v),
            Choice("Tab area", "Sectioned keeps pinned tabs above the rest. Unified mixes folders and tabs in one list.", [("Sectioned", false), ("Unified", true)], tabs.UnifiedTabArea, (s, v) => s.Tabs.UnifiedTabArea = v),
            Switch("Always show close buttons", "Otherwise they appear on hover.", tabs.AlwaysShowCloseButton, (s, on) => s.Tabs.AlwaysShowCloseButton = on),
            Switch("Hide the top bar", "It slides in, with the window’s buttons, when you move to the top of the window.", Now.Behavior.HideTopBar, (s, on) => s.Behavior.HideTopBar = on));
        // Rows for a layout that isn't in use still show, so a search finds them.
        bool Uses(TabLayout layout) => tabs.Layout == layout || tabs.IncognitoLayout == layout;
        var edge = tabs.SidebarSide == SidebarSide.Right ? "right" : "left";
        Group("Sidebar",
            Row("Side", null, Segments("Side", [("Left", SidebarSide.Left), ("Right", SidebarSide.Right)], tabs.SidebarSide, v => { Change(s => s.Tabs.SidebarSide = v); Again(); })),
            Range("Width", null, 200, 420, 4, Now.General.SidebarWidth, v => $"{v:0}", (s, v) => s.General.SidebarWidth = v),
            Switch("Compact rows", "Fit more tabs.", tabs.CompactRows, (s, on) => s.Tabs.CompactRows = on),
            Switch("Show at the edge", $"When hidden{Keys("toggleSidebar")}, point at the window’s {edge} edge to bring it back.", Now.Behavior.PeekSidebarOnEdge, (s, on) => s.Behavior.PeekSidebarOnEdge = on));
        if (!Uses(TabLayout.Vertical)) Footer("For vertical tabs, which no window uses now.");
        Group("Tab strip",
            Choice("Folders open", "Sideways works like Chrome’s tab groups.", [("As a menu", FolderStyle.Dropdown), ("Sideways", FolderStyle.Sideways)], tabs.HorizontalFolderStyle, (s, v) => s.Tabs.HorizontalFolderStyle = v),
            Choice("When tabs fill the bar", "Shrink keeps every tab in view.", [("Scroll", TabOverflow.Scroll), ("Shrink", TabOverflow.Shrink)], tabs.HorizontalTabOverflow, (s, v) => s.Tabs.HorizontalTabOverflow = v),
            Switch("Bookmarks bar", "Under the address bar." + (App.Shortcuts.Keys("bookmarksBar") is { } keys ? $" {keys} shows or hides it." : ""), tabs.ShowBookmarksBar, (s, on) => s.Tabs.ShowBookmarksBar = on));
        if (!Uses(TabLayout.Horizontal)) Footer("For horizontal tabs, which no window uses now.");
    }

    private void Animations()
    {
        Subtitle("What moves while you browse.");
        Group("Motion",
            Told("Reduce animations", "Switch tabs and spaces without springs and fades.", Now.General.ReduceMotion, on => { Change(s => s.General.ReduceMotion = on); Again(); }),
            Now.General.ReduceMotion ? null : Choice("Speed", "How quickly panels, tabs and cards move.", [("Relaxed", AnimationSpeed.Relaxed), ("Normal", AnimationSpeed.Normal), ("Snappy", AnimationSpeed.Snappy)], Now.General.AnimationSpeed, (s, v) => s.General.AnimationSpeed = v),
            Now.General.ReduceMotion ? null : Choice("Bounce", "How much things spring past where they land before settling.", [("Smooth", AnimationBounce.Smooth), ("Normal", AnimationBounce.Normal), ("Bouncy", AnimationBounce.Bouncy)], Now.General.AnimationBounce, (s, v) => s.General.AnimationBounce = v));
        var theme = Now.Theme;
        (LoadingBackdrop Value, string Name)[] backdrops = [(LoadingBackdrop.Blank, "Blank"), (LoadingBackdrop.Clear, "Transparent"), (LoadingBackdrop.Color, "Colour"), (LoadingBackdrop.LogoGlow, "Glow"), (LoadingBackdrop.LogoShimmer, "Shimmer"), (LoadingBackdrop.LogoFill, "Fill"), (LoadingBackdrop.LogoBreathe, "Breathe")];
        Group("While a page loads",
            Tiles(4, backdrops.Select(b => Tile(new LoadingBackdropView(_theme, b.Value, theme.LoadingColorHex, 44, preview: true), b.Name, theme.LoadingBackdrop == b.Value, 74, () => { Change(s => s.Theme.LoadingBackdrop = b.Value); Again(); }))),
            Row("Loading colour", "For the Colour choice.", TintPicker.Row(_theme, theme.LoadingColorHex, hex => Change(s => s.Theme.LoadingColorHex = hex))));
        Footer("What a new or reopened page shows before it has drawn anything.");
        (LoadingIndicator Value, string Name)[] indicators = [(LoadingIndicator.Spinner, "Tab spinner"), (LoadingIndicator.Bar, "Progress bar"), (LoadingIndicator.Edge, "Glowing edge")];
        Group("While a page you’re on loads", Tiles(3, indicators.Select(i => Tile(IndicatorSketch(i.Value), i.Name, theme.LoadingIndicator == i.Value, 74, () => { Change(s => s.Theme.LoadingIndicator = i.Value); Again(); }))));
    }

    private Grid IndicatorSketch(LoadingIndicator style)
    {
        var card = new Grid { Background = _theme.Ink(0.07), CornerRadius = new CornerRadius(7), Margin = new Thickness(12, 10, 12, 10) };
        if (style == LoadingIndicator.Spinner) card.Children.Add(new ProgressRing { Width = 18, Height = 18, Foreground = _theme.Ink(0.7), IsActive = !Motion.IsReduced });
        else card.Children.Add(new LoadingIndicatorView(_theme, style, 7, preview: true));
        return new Grid { Background = _theme.Ink(0.04), Children = { card } };
    }

    // Browsing

    private void Tabs()
    {
        Subtitle("Opening, closing and tidying up.");
        var isHorizontal = Now.Tabs.Layout == TabLayout.Horizontal;
        Group(null, Row("Tab position", isHorizontal ? "Horizontal, across the top of the window." : "Vertical, in the sidebar.", Link("Layout", "layout", "Tabs show")));
        Group("Opening",
            Choice("New tabs go at the", "Links opened from a page go right after it.", [("Top", NewTabPosition.Top), ("Bottom", NewTabPosition.Bottom)], Now.Tabs.NewTabPosition, (s, v) => s.Tabs.NewTabPosition = v),
            Switch("Switch to tabs opened with Ctrl-click", "Hold Shift while clicking to do the opposite.", Now.Tabs.ForegroundLinks, (s, on) => s.Tabs.ForegroundLinks = on),
            Switch("Open a New Tab page", $"{App.Shortcuts.Keys("newTab") ?? "New Tab"} opens an empty tab, then you type where to go. Set separately for each layout; this is the {(isHorizontal ? "horizontal" : "vertical")} one.",
                isHorizontal ? Now.Tabs.NewTabPageHorizontal : Now.Tabs.NewTabPageVertical, (s, on) => { if (isHorizontal) s.Tabs.NewTabPageHorizontal = on; else s.Tabs.NewTabPageVertical = on; }));
        Group("Closing",
            Choice("After closing a tab, show", null, [("Tab below", AfterClose.Below), ("Tab above", AfterClose.Above), ("Last used tab", AfterClose.Recent)], Now.Tabs.AfterClose, (s, v) => s.Tabs.AfterClose = v),
            Choice("Close tabs I haven’t viewed in", "Keeps the sidebar tidy. Closed tabs stay in History › Archived Tabs for 30 days.", [("12 hours", 12), ("1 day", 24), ("1 week", 168), ("30 days", 720), ("Never", 0)], Now.Tabs.CloseIdleAfterHours, (s, v) => s.Tabs.CloseIdleAfterHours = v),
            Row("Archived tabs", null, Button("Show Archive", () => Front()?.Open("tuff://history#archived"))));
        Footer("Pinned tabs and favourites are never closed automatically." + (App.Shortcuts.Keys("reopenTab") is { } keys ? $" {keys} brings a closed tab back." : ""));
        Group("Video", Switch("Picture in Picture when switching tabs", "A video playing with sound keeps playing in a floating window when you leave its tab, and goes back when you return.", Now.Tabs.AutoPictureInPicture, (s, on) => s.Tabs.AutoPictureInPicture = on));
        Footer($"{App.Shortcuts.Keys("pictureInPicture") ?? "Picture in Picture in the menu"} puts the current tab’s video in Picture in Picture, or brings it back.");
        var kept = App.Sites.All.Where(s => s.Value.Permissions.GetValueOrDefault("neverSleep") == "allow").Select(s => s.Key).Order().ToList();
        Group("Memory", [
            Choice("Unload background tabs after", null, [("10 minutes", 10), ("30 minutes", 30), ("1 hour", 60), ("3 hours", 180), ("Never", 0)], Now.General.SleepAfterMinutes, (s, v) => s.General.SleepAfterMinutes = v),
            Row("Sites never unloaded", kept.Count == 0 ? "None. To keep a site’s tabs loaded, set Unloading to Never in its own settings, under Websites." : "Their tabs stay loaded. You can still unload one yourself.", kept.Count == 0 ? Link("Websites", "websites", "group:Sites") : new Border(), "moon.zzz"),
            .. kept.Select(site => Row(Addresses.DisplayHost(site), null, Button("Remove", () => { App.Sites.Set(site, "neverSleep", null); Again(); }), "globe"))]);
        Footer("Unloaded tabs stay in the sidebar and reload where you left off when you click them. Tabs playing audio or a video in Picture in Picture are never unloaded.");
    }

    private async void Spaces()
    {
        var drawn = _drawn;
        Subtitle("Separate sets of tabs, each with its own colour, and who they’re signed in as.");
        var isShared = await App.Core.Try("bookmarks.isShared") is JsonValue known && known.TryGetValue<bool>(out var value) && value;
        if (_drawn != drawn) return;
        var browser = App.MainBrowser;
        Group("Spaces", [.. browser.Spaces.Select((space, index) => SpaceRow(browser, space, index))]);
        Footer($"Switch spaces with {App.Shortcuts.Keys("space1") ?? "the row under the sidebar"}" + (App.Shortcuts.Keys("space1") is null ? "." : " and the numbers after it, or swipe sideways on the sidebar."));
        Below(Button("New Space", () => { var now = browser.CurrentIndex; browser.AddSpace(); browser.SwitchSpace(now); Again(); }));
        Group("Profiles", [.. browser.Profiles.Select(profile => ProfileRow(browser, profile)),
            Told("Same bookmarks in every profile", "Every profile shows and changes one set of bookmarks. Turned off, each profile keeps its own copy.", isShared, on => _ = ShareBookmarks(on))]);
        Footer("Every space belongs to a profile. Spaces on the same profile share cookies, sign-ins, bookmarks and the favourites at the top of the sidebar; each profile signs in to sites separately.");
        Below(Button("New Profile", () => { browser.AddProfile(); Again(); }));
    }

    private Grid SpaceRow(Browser browser, Space space, int index)
    {
        var tint = Rgb.Parse(space.Color);
        var look = new PlainButton
        {
            Content = new Icon(space.Icon, 16, _theme.Fixed(tint.IsDark ? new(255, 255, 255) : new(20, 20, 22))) { HorizontalAlignment = HorizontalAlignment.Center }, Width = 32, Height = 32, CornerRadius = new CornerRadius(9),
            Rest = _theme.Fixed(tint), Hover = _theme.Fixed(tint, 0.85), BorderBrush = _theme.Ink(0.18), BorderThickness = new Thickness(1),
        };
        Views.Help(look, "Change icon and colour");
        look.Click += (_, _) =>
        {
            var card = Popover.Make(_theme, SpaceEditor.Look(_theme, browser, space));
            card.Closed += (_, _) => { Restyle(); if (_section == "spaces") Again(); };
            card.ShowAt(look);
        };
        var name = Fields.Box(_theme, "Space name", 13, space.Name);
        name.LostFocus += (_, _) => { if (name.Text.Trim() is { Length: > 0 } text && text != space.Name) { space.Name = text; browser.Edited(); } };
        var frame = Fields.Framed(_theme, name);
        frame.Width = 150;
        var words = Views.Row(10, look, frame);
        if (space == browser.CurrentSpace) words.Children.Add(new Border { Child = Views.Text("Showing", 11, _theme.Ink(0.5), bold: true), Background = _theme.Ink(0.08), CornerRadius = new CornerRadius(9), Height = 19, Padding = new Thickness(7, 1, 7, 0), VerticalAlignment = VerticalAlignment.Center });
        var count = space.AllTabs.Count();
        var profile = new ComboBox { FontSize = 13, CornerRadius = new CornerRadius(8), MinWidth = 100 };
        foreach (var one in browser.Profiles) profile.Items.Add(one.Name);
        profile.SelectedIndex = browser.Profiles.IndexOf(browser.ProfileOf(space));
        profile.SelectionChanged += async (_, _) =>
        {
            if (profile.SelectedIndex < 0 || browser.Profiles[profile.SelectedIndex] is var chosen && chosen.Id == space.ProfileId) return;
            if (await KeepChanges(browser, space.AllTabs, Menus.OtherProfile)) browser.SetProfile(space, chosen); else Again();
        };
        Views.Help(profile, "Profile");
        PlainButton Move(string symbol, string help, bool enabled, Action run)
        {
            var button = Views.IconButton(_theme, symbol, help, () => { run(); }, 24, 12);
            (button.IsEnabled, button.Opacity) = (enabled, enabled ? 1 : 0.35);
            return button;
        }
        var controls = Views.Row(8, Views.Text(count == 1 ? "1 tab" : $"{count} tabs", 11.5, _theme.Ink(0.45)), profile, Views.Row(0,
            Move("chevron.up", "Move Up", index > 0, () => { browser.MoveSpace(index, index - 1); Again(); }), Move("chevron.down", "Move Down", index < browser.Spaces.Count - 1, () => { browser.MoveSpace(index, index + 1); Again(); }),
            Move("trash", "Delete Space and Its Tabs", browser.Spaces.Count > 1, async () =>
            {
                if (!await _prompts.Present(Menus.DeletingSpace(space)) || !await KeepChanges(browser, space.AllTabs, "delete the space")) return;
                browser.Delete(space);
                Again();
            })));
        var row = Views.Columns("*,auto", words, controls);
        (row.Padding, row.Tag) = (new Thickness(12, 8, 12, 8), space.Name);
        return row;
    }

    /// <summary>The question is asked in the browser's window, where the PDF is.</summary>
    private static async Task<bool> KeepChanges(Browser browser, IEnumerable<Tab> tabs, string doing) =>
        App.Windows.FirstOrDefault(w => w.Browser == browser) is not { } window || await window.KeepChanges(tabs, doing);

    private Grid ProfileRow(Browser browser, Profile profile)
    {
        var isFirst = profile == browser.Profiles[0];
        return Row(profile.Name, isFirst ? "The first profile can’t be deleted." : "Its own sign-ins, history and favourites.", Views.Row(8, Button("Rename…", async () =>
        {
            var result = await _prompts.Ask(new Prompt { Symbol = "person", Title = "Rename profile", Confirm = "Rename", Fields = [new("Name", profile.Name)] });
            if (!result.Confirmed || result.Fields[0].Trim().Length == 0) return;
            profile.Name = result.Fields[0].Trim();
            browser.Edited();
            Again();
        }), isFirst ? new Border() : Button("Delete…", async () =>
        {
            if (App.Windows.FirstOrDefault(w => w.Browser == browser) is not { } window) return;
            if (!await _prompts.Present(new Prompt { Symbol = "person", Title = $"Delete “{profile.Name}”?", Message = "Its sign-ins, history and favourites are deleted. Its spaces move to your first profile.", Confirm = "Delete", Destructive = true })) return;
            if (!await KeepChanges(browser, browser.AllTabs.Where(t => browser.ProfileOf(t) == profile), "delete the profile")) return;
            await App.Core.Try("history.clear", new() { ["profile"] = profile.Id.ToString() });
            App.Core.Tell("sidebar.profileDeleted", new() { ["id"] = profile.Id.ToString() });
            await window.DeleteProfileData(profile);
            browser.Delete(profile);
            App.ForgetProfile(profile.Id, browser.Profiles[0].Id);
            Again();
        }, danger: true)));
    }

    /// <summary>One set of bookmarks for all, or each profile its own again. Asks first when more than one has some: putting them together
    /// can't be undone by turning it off.</summary>
    private async Task ShareBookmarks(bool on)
    {
        var browser = App.MainBrowser;
        // The one in front first, so its bookmarks keep their order at the top.
        var profiles = browser.Profiles.OrderBy(p => p == browser.CurrentProfile ? 0 : 1).ToList();
        if (on)
        {
            var having = 0;
            foreach (var profile in profiles) if (await App.Core.Try("bookmarks.list", new() { ["profile"] = profile.Id.ToString() }) is JsonArray { Count: > 0 }) having++;
            if (having > 1 && !await _prompts.Present(new Prompt
            {
                Symbol = "star", SymbolColor = new(255, 204, 0), Title = "Use the same bookmarks in every profile?", Confirm = "Combine Bookmarks",
                Message = "Every profile’s bookmarks are put together into one set. A page bookmarked in more than one profile is kept once, and folders with the same name are joined. Turning this off later gives each profile a copy of the combined set.",
            })) { Again(); return; }
        }
        await App.Core.Try("bookmarks.setShared", new() { ["on"] = on, ["profiles"] = new JsonArray([.. profiles.Select(p => JsonValue.Create(p.Id.ToString()))]) });
        foreach (var window in App.Windows) window.SettingsChanged();
    }

    private async void Search()
    {
        var drawn = _drawn;
        Subtitle("What happens when you type something that isn’t an address.");
        var engines = await App.Core.Try("search.engines") as JsonArray;
        var template = Now.Search.CustomTemplate;
        var isValid = await App.Core.Try("search.validTemplate", new() { ["template"] = template }) is JsonValue answer && answer.TryGetValue<bool>(out var ok) && ok;
        if (_drawn != drawn) return;
        var options = (engines ?? []).OfType<JsonObject>().Select(e => (Label: Said(e, "label"), Id: Said(e, "id"), Suggests: e["suggests"]?.GetValue<bool>() != false)).ToArray();
        var engine = options.FirstOrDefault(o => o.Id == Now.General.SearchEngine, (Label: "your search engine", Id: "", Suggests: true));
        var custom = Fields.Box(_theme, "https://example.com/search?q=%s", 12.5, template);
        custom.FontFamily = Views.Mono;
        custom.LostFocus += (_, _) => { if (custom.Text.Trim() == template) return; Change(s => s.Search.CustomTemplate = custom.Text.Trim()); Again(); };
        var frame = Fields.Framed(_theme, custom);
        frame.Width = 280;
        Group("Search engine",
            options.Length == 0 ? null : Pick("Search engine", [.. options.Select(o => o.Label)], Array.FindIndex(options, o => o.Id == Now.General.SearchEngine), i => { Change(s => s.General.SearchEngine = options[i].Id); Again(); }),
            engine.Id == "custom" ? Row("Search URL", template.Length == 0 ? "Use %s where the search terms go." : isValid ? "Looks good." : "Needs to be an http(s) address containing %s. Google is used until then.", frame) : null);
        var suggestions = Switch("Search suggestions", $"From {engine.Label}.", Now.General.SearchSuggestions && engine.Suggests, (s, on) => s.General.SearchSuggestions = on);
        (suggestions.Opacity, ((Control)suggestions.Children[1]).IsEnabled) = (engine.Suggests ? 1 : 0.5, engine.Suggests);
        Group("Suggestions in the command bar", suggestions,
            Switch("Pages from your history", null, Now.Search.HistorySuggestions, (s, on) => s.Search.HistorySuggestions = on),
            Switch("Open tabs", "Jump to a tab that’s already open instead of opening it again.", Now.Search.OpenTabSuggestions, (s, on) => s.Search.OpenTabSuggestions = on),
            Switch("Bookmarks", null, Now.Search.BookmarkSuggestions, (s, on) => s.Search.BookmarkSuggestions = on));
        Footer(engine.Suggests ? $"Search suggestions send what you type to {engine.Label} as you type." : $"{engine.Label} doesn’t offer search suggestions.");
        Group("Bangs", Row("DuckDuckGo Bangs", Now.Mods.Bangs ? "On. Type !yt, !w, !gh… to search that site directly." : "Off. Turn on to search sites directly with !yt, !w, !gh…", Link("Mods", "mods/bangs")));
    }

    private void DownloadsPage()
    {
        Subtitle("Where files go and what happens next.");
        Group("Location",
            Row("Save files to", Downloads.Folder, Views.Row(8, Button("Show", () => Downloads.Reveal(Downloads.Folder)), Button("Change…", async () => { if (await Pickers.Folder(this) is { } folder) { Change(s => s.Downloads.FolderPath = folder); Again(); } }))),
            Switch("Ask where to save each file", null, Now.Downloads.AskWhereToSave, (s, on) => s.Downloads.AskWhereToSave = on));
        Group("During and after",
            Switch("Show the downloads list when a download starts", null, Now.Downloads.ShowPanelOnStart, (s, on) => s.Downloads.ShowPanelOnStart = on),
            Switch("Open safe files after downloading", "PDFs, pictures, audio, video and text files.", Now.Downloads.OpenSafeFiles, (s, on) => s.Downloads.OpenSafeFiles = on));
        // Settings belong to the normal windows: Incognito downloads aren't counted here.
        var list = App.Downloads.For(false).ToList();
        var going = list.Count(i => i.State == DownloadState.Running);
        var ended = list.Count(i => i.State is DownloadState.Finished or DownloadState.Failed);
        var clear = Button("Clear Finished", () => { App.Downloads.ClearFinished(false); Again(); });
        clear.IsEnabled = ended > 0;
        Group("This session", Row("Downloads list", list.Count == 0 ? "Nothing downloaded yet." : $"{going} in progress, {ended} finished", clear));
        if (Now.Downloads.FolderPath.Length > 0) Below(Button("Use Downloads Folder", () => { Change(s => s.Downloads.FolderPath = ""); Again(); }));
    }

    // Privacy

    private void Privacy()
    {
        Subtitle("What Tuff remembers, and what it blocks.");
        var profile = App.MainBrowser.CurrentProfile;
        var history = Row("History", $"In {profile.Name}.", Views.Row(8, Button("Show History", () => Front()?.Run("history")), Button("Clear History…", () => Front()?.Run("clearHistory"), danger: true)));
        Group("History",
            Switch("Save browsing history", "Used for suggestions in the command bar.", Now.Privacy.SaveHistory, (s, on) => s.Privacy.SaveHistory = on),
            Switch("Clear history when Tuff quits", "Also closed and archived tabs, and the downloads list.", Now.Privacy.ClearHistoryOnQuit, (s, on) => s.Privacy.ClearHistoryOnQuit = on),
            history);
        SiteData();
        Footer("Removing website data signs you out of most sites, in every profile.");
        var allowed = Now.Privacy.AdBlockAllowlist;
        Group("Content blocking",
            Switch("Block ads and trackers", "Stops ad and tracking requests before they load, and hides empty ad spaces.", Now.Privacy.BlockAds, (s, on) => s.Privacy.BlockAds = on),
            allowed.Count == 0 ? null : Row("Allowed sites", string.Join(", ", allowed), Button("Clear", () => { Change(s => s.Privacy.AdBlockAllowlist.Clear()); Again(); })));
        Footer($"Uses uBlock Origin Lite{(App.Blocker.Version is { } version ? " " + version : "")}, by Raymond Hill, with its own lists. Turn it off for one site from the page menu.");
        Group("Lists for other languages", [.. Blocker.Regions.Select(region => Switch(region.Name, null, Now.Privacy.RegionalFilterLists.Contains(region.Id), (s, on) => { s.Privacy.RegionalFilterLists.Remove(region.Id); if (on) s.Privacy.RegionalFilterLists.Add(region.Id); }))]);
        MyFilterRules();
        Group("Security",
            Switch("Upgrade to HTTPS", "Try a secure connection for every site, and use an insecure one only when the site has nothing else.", Now.Privacy.UpgradeToHttps, (s, on) => s.Privacy.UpgradeToHttps = on),
            Switch("Always use secure connections", "Warn before opening a site that doesn’t support HTTPS.", Now.Privacy.HttpsOnly, (s, on) => s.Privacy.HttpsOnly = on),
            Switch("Warn about fraudulent websites", "Uses Microsoft Defender SmartScreen. Applies to tabs opened from now on.", Now.Privacy.FraudWarnings, (s, on) => s.Privacy.FraudWarnings = on));
        Group("Translation", Choice("When a language isn’t on this PC", "Download it, or translate with Google Translate.", [("Ask", TranslationFallback.Ask), ("Download it", TranslationFallback.Download), ("Use Google Translate", TranslationFallback.Google)], Now.Privacy.TranslationFallback, (s, v) => s.Privacy.TranslationFallback = v));
        Footer("Translating on this PC is private, and works offline once a language is downloaded. Google Translate sends the page’s text to Google. Incognito windows always ask before using it.");
        Group("Tracking", Switch("Ask sites not to sell or share my data", "Sends Global Privacy Control with every request. Where the law backs it, as in California, sites must honour it. Applies to pages loaded from now on.", Now.Privacy.GlobalPrivacyControl, (s, on) => s.Privacy.GlobalPrivacyControl = on));
        Group("Analytics", Switch("Share anonymous usage statistics", null, Now.Privacy.ShareUsageStats, (s, on) => s.Privacy.ShareUsageStats = on));
        Footer("A count of how many people use Tuff each day: the app and Windows version, updates, and how settings like tab layout and search engine are set. Never the pages you visit, what you search for, or anything that identifies you.");
        Group(null, Row("Permissions, pop-ups, JavaScript and zoom", "What each site may do, and how its pages are shown.", Link("Websites", "websites"), "globe"));
    }

    private void MyFilterRules()
    {
        var box = new TextBox
        {
            Text = Blocker.MyRules, AcceptsReturn = true, TextWrapping = TextWrapping.NoWrap, Height = 150, FontFamily = Views.Mono, FontSize = 12.5, IsSpellCheckEnabled = false,
            PlaceholderText = "||ads.example.com^\nexample.com##.sponsored\n@@||cdn.example.net^", CornerRadius = new CornerRadius(9),
        };
        var status = Views.Text("", 11.5, _theme.Ink(0.55), wrap: true);
        var problems = Views.Column(6);
        var (revert, apply) = (Button("Revert", () => { }), Button("Apply", () => { }));
        string Draft() => box.Text.ReplaceLineEndings("\n");
        void Buttons()
        {
            var isChanged = Draft() != Blocker.MyRules;
            revert.Visibility = isChanged ? Visibility.Visible : Visibility.Collapsed;
            (apply.IsEnabled, apply.Opacity) = (isChanged, isChanged ? 1 : 0.5);
        }
        async Task Say(bool isApplied)
        {
            var found = (await App.Core.Try("filters.problems", new() { ["text"] = Blocker.MyRules }) as JsonArray)?.OfType<JsonObject>().ToList() ?? [];
            var count = Blocker.MyRules.Split('\n').Select(l => l.Trim()).Count(l => l.Length > 0 && l[0] is not ('!' or '['));
            status.Text = isApplied ? found.Count == 0 ? "Applied." : "Applied, without the lines below." : count == 0 ? "No rules yet." : count == 1 ? "1 rule." : $"{count} rules.";
            problems.Children.Clear();
            problems.Visibility = found.Count == 0 ? Visibility.Collapsed : Visibility.Visible;
            if (found.Count == 0) return;
            problems.Children.Add(Views.Text(found.Count == 1 ? "1 line wasn’t understood" : $"{found.Count} lines weren’t understood", 11.5, _theme.Fixed(Theme.Orange), bold: true));
            foreach (var problem in found.Take(50))
            {
                var line = Views.Text($"Line {problem["line"]}: {Said(problem, "text")}", 11.5, _theme.Ink(0.85));
                (line.FontFamily, line.TextTrimming) = (Views.Mono, TextTrimming.CharacterEllipsis);
                problems.Children.Add(Views.Column(1, line, Views.Text(Said(problem, "reason"), 11, _theme.Ink(0.5), wrap: true)));
            }
            if (found.Count > 50) problems.Children.Add(Views.Text($"and {found.Count - 50} more", 11, _theme.Ink(0.5)));
        }
        void Apply()
        {
            if (Draft() is var text && text != Blocker.MyRules) { status.Text = "Applying…"; App.Blocker.SetMyRules(text); _ = Say(true); }
            Buttons();
        }
        revert.Click += (_, _) => { box.Text = Blocker.MyRules; Buttons(); };
        apply.Click += (_, _) => Apply();
        box.TextChanged += (_, _) => Buttons();
        // Leaving the page applies what was typed; the buttons are still to be reached.
        box.Unloaded += (_, _) => { if (Draft() != Blocker.MyRules) App.Blocker.SetMyRules(Draft()); };
        Buttons();
        _ = Say(false);
        var stack = Views.Column(10, box, Views.Columns("*,auto", status, Views.Row(8, revert, apply)), problems);
        stack.Padding = new Thickness(14, 12, 14, 12);
        Group("My filter rules", stack);
        Footer("One rule per line, as in uBlock Origin or Adblock Plus: ||ads.example^ blocks a site, example.com##.banner hides something on a page, and @@ or #@# make an exception. Lines starting with ! are comments.");
    }

    // Websites

    private static readonly (string Key, string Symbol, string Title)[] s_kinds = [("camera", "video", "Camera"), ("microphone", "mic", "Microphone"), ("geolocation", "location", "Location"), ("notifications", "bell", "Notifications")];
    private static readonly double[] s_zooms = [0.5, 0.67, 0.75, 0.8, 0.9, 1, 1.1, 1.25, 1.5, 1.75, 2];

    /// <summary>"Camera allowed · Location denied · JavaScript off · Zoom 125%".</summary>
    private static string Summary(SiteOptions site)
    {
        List<string> parts = [];
        foreach (var (key, value) in site.Permissions)
        {
            var isOn = value == "allow";
            if (s_kinds.FirstOrDefault(k => k.Key == key).Title is { } kind) parts.Add($"{kind} {(isOn ? "allowed" : "denied")}");
            else if (key == "javascript") parts.Add($"JavaScript {(isOn ? "on" : "off")}");
            else if (key == "popups") parts.Add($"Pop-ups {(isOn ? "allowed" : "blocked")}");
            else if (key == "autoplay") parts.Add($"Autoplay: {Played(value)}");
            else if (key == "neverSleep") parts.Add("Never unloaded");
            else if (key == "userAgent") parts.Add($"Identifies as {Agent(value)}");
            else if (key.StartsWith("app:", StringComparison.Ordinal)) parts.Add($"“{key[4..]}” links open their app");
            else if (key != "customUserAgent") parts.Add($"{(isOn ? "May use" : "Can’t use")} {key}");
        }
        if (site.Zoom is { } zoom) parts.Add($"Zoom {Percent(zoom)}");
        return string.Join(" · ", parts);
    }

    private static string Played(string? value) => value switch { "muted" => "Muted only", "never" => "Never", _ => "Allow" };
    private static string Agent(string? value) => value switch { "chrome" => "Chrome", "firefox" => "Firefox", "macSafari" => "Safari on a Mac", "custom" => "Custom", _ => "Tuff" };

    private string _siteQuery = "";

    private void Websites()
    {
        Subtitle("What sites may do, and how their pages are shown.");
        Group("Site permissions",
            Switch("Remember my choice by default", "Starts the “Remember for this site” switch on when a site asks.", Now.Privacy.RememberMediaPermissions, (s, on) => s.Privacy.RememberMediaPermissions = on),
            Switch("Block location requests", "Sites asking for your location are refused without a prompt. A site you’ve set to Allow still gets it.", Now.Privacy.BlockLocationRequests, (s, on) => s.Privacy.BlockLocationRequests = on));
        Footer("Camera, microphone, location and notifications.");
        MicrophoneList();
        SiteList();
        Group("Content",
            Switch("Block pop-ups", "Pages can open new tabs only when you click something.", Now.Privacy.BlockPopups, (s, on) => s.Privacy.BlockPopups = on),
            Switch("Block cross-site cookies", "Stops known trackers from following you between sites.", Now.Privacy.BlockCrossSiteCookies, (s, on) => s.Privacy.BlockCrossSiteCookies = on),
            Switch("Allow JavaScript", "Most sites need it. Takes effect on the next page load.", Now.Privacy.JavaScript, (s, on) => s.Privacy.JavaScript = on),
            Choice("Autoplay video and audio", null, [("Allow", AutoplayPolicy.Allow), ("Muted only", AutoplayPolicy.Muted), ("Never", AutoplayPolicy.Never)], Now.Privacy.Autoplay, (s, v) => s.Privacy.Autoplay = v));
        WebAppList();
        Group("Zoom & text",
            Choice("Default zoom", null, [.. s_zooms.Select(z => (Percent(z), z))], Now.Advanced.DefaultZoom, (s, v) => s.Advanced.DefaultZoom = v),
            Choice("Never use font sizes smaller than", null, [("No minimum", 0.0), .. new[] { 9.0, 10, 11, 12, 14, 16, 18, 20, 24 }.Select(f => ($"{f:0} px", f))], Now.Advanced.MinimumFontSize, (s, v) => s.Advanced.MinimumFontSize = v));
        Footer($"Zoom is remembered for each site. Default zoom applies to the rest; {App.Shortcuts.Keys("zoomReset") ?? "Actual Size"} puts a site back to it.");
    }

    /// <summary>The Mac's SpeechMicrophonesGroup: which microphone `PageSpeech` listens with, as an order.</summary>
    private async void MicrophoneList()
    {
        var rows = Views.Column(0);
        Group("Speech to text", rows);
        Footer("When a site or extension turns what you say into text, Tuff listens with the first microphone here that’s connected. It’s done on this PC, so nobody else hears it.");
        var (connected, usual) = ((List<SpeechMicrophone>)[], (string?)null);
        Fill();
        try { (connected, usual) = await Microphones.Connected(); } catch (Exception e) { Log.Write($"Microphones: {e.Message}"); }
        Fill();

        void Save(List<SpeechMicrophone> order) { App.Settings.Update(s => s.Privacy.SpeechMicrophones = order); Fill(); }
        void Fill()
        {
            var list = SpeechMicrophone.Shown(Now.Privacy.SpeechMicrophones, connected);
            var used = list.FirstOrDefault(m => m.IsSystem || connected.Contains(m));
            rows.Children.Clear();
            foreach (var (at, microphone) in list.Index())
            {
                var isHere = microphone.IsSystem || connected.Contains(microphone);
                List<string> about = [];
                if (microphone.IsSystem) about.Add("What Windows uses" + (connected.FirstOrDefault(d => d.Id == usual) is { } now ? $", now {now.Name}" : ""));
                if (!isHere) about.Add("Not connected");
                if (microphone == used) about.Add("In use");
                var buttons = Views.Row(4);
                if (!isHere) buttons.Children.Add(Views.IconButton(_theme, "xmark", "Forget This Microphone", () => Save([.. list.Where(m => m != microphone)]), 24, 10));
                void Move(string symbol, string name, int by)
                {
                    var button = Views.IconButton(_theme, symbol, name, () => { (list[at], list[at + by]) = (list[at + by], list[at]); Save(list); }, 24, 10);
                    button.IsEnabled = at + by >= 0 && at + by < list.Count;
                    if (!button.IsEnabled) button.Opacity = 0.3;
                    buttons.Children.Add(button);
                }
                Move("chevron.up", "Use Before the One Above", -1);
                Move("chevron.down", "Use After the One Below", 1);
                Add(Row(microphone.Name, about.Count > 0 ? string.Join(" · ", about) : null, buttons, microphone.IsSystem ? "gearshape" : "mic"));
            }
            Add(Row("Speech model", Listener.IsHere ? $"On this PC, {Listener.Megabytes} MB" : $"Downloaded the first time a site needs it, {Listener.Megabytes} MB",
                Listener.IsHere ? Button("Remove", async () => { await Listener.Remove(); Fill(); })
                : Button("Download", async () => { if (App.ActiveWindow is { } window) { await PageSpeech.Download(window); Fill(); } }), "waveform"));
        }
        void Add(FrameworkElement row)
        {
            if (rows.Children.Count > 0) rows.Children.Add(new Border { Height = 1, Background = _theme.Ink(0.06), Margin = new Thickness(14, 0, 14, 0) });
            rows.Children.Add(row);
        }
    }

    /// <summary>The Mac's WebAppsGroup: the apps this Tuff installed, to open or remove.</summary>
    private void WebAppList()
    {
        var apps = WebApps.Installed();
        Group("Web apps", apps.Count == 0 ? [Row("No web apps installed", null, new Border(), "app.dashed")] : [.. apps.Select(app =>
        {
            var words = Views.Column(2, Views.Text(app.Name, 13.5, _theme.Ink()), Views.Text(app.Label, 12, _theme.Ink(0.5)));
            words.VerticalAlignment = VerticalAlignment.Center;
            var buttons = Views.Row(8, Views.IconButton(_theme, "folder", "Show in File Explorer", () => WebApps.Reveal(app), 26, 13), Button("Open", () => WebApps.Open(app)),
                Button("Uninstall…", async () => { if (await WebApps.Uninstall(app, _prompts)) Again(); }, danger: true));
            return Views.Columns("auto,*,auto", WebApps.Picture(app, 32), words.At(left: 12, right: 8), buttons).At(14, 9, 14, 9);
        })]);
        Footer("Install a site with the menu’s Page › Install Page as App… It gets a window and a taskbar button of its own, and keeps its own sign-ins and site data. Apps are in the Start menu, under Tuff Apps.");
    }

    private void SiteList()
    {
        var all = App.Sites.All.OrderBy(s => Addresses.DisplayHost(s.Key), StringComparer.OrdinalIgnoreCase).ToList();
        var rows = Views.Column(0);
        void Fill()
        {
            rows.Children.Clear();
            var shown = all.Where(s => s.Key.Contains(_siteQuery, StringComparison.OrdinalIgnoreCase)).ToList();
            if (all.Count == 0) rows.Children.Add(Row("No sites with their own settings", "Sites you allow or deny, or change from the page menu, appear here.", new Border()));
            else if (shown.Count == 0) rows.Children.Add(Row("No sites match", null, new Border()));
            foreach (var (origin, options) in shown)
            {
                var content = Row(Addresses.DisplayHost(origin), Summary(options), new Icon("chevron.right", 10, _theme.Ink(0.4)), "globe");
                var button = new PlainButton { Content = content, HorizontalAlignment = HorizontalAlignment.Stretch, Hover = _theme.Ink(0.05) };
                Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(button, Addresses.DisplayHost(origin));
                button.Click += (_, _) => Show("websites/" + origin);
                rows.Children.Add(button);
            }
        }
        Fill();
        FrameworkElement? search = null;
        if (all.Count > 8)
        {
            var field = Fields.Box(_theme, "Search sites", 13, _siteQuery);
            field.TextChanged += (_, _) => { _siteQuery = field.Text.Trim(); Fill(); };
            search = Fields.Framed(_theme, field).At(14, 8, 14, 8);
        }
        else _siteQuery = "";
        var buttons = Views.Row(8, Button("Add Site…", async () =>
        {
            var result = await _prompts.Ask(new Prompt { Symbol = "globe", Title = "Add a site", Message = "Type the site’s address. You can then choose what it may do.", Confirm = "Add", Fields = [new("example.com")] });
            var text = result.Confirmed ? result.Fields[0].Trim().ToLowerInvariant() : "";
            if (text.Length > 0 && Addresses.Origin(text.Contains("://") ? text : "https://" + text) is { } origin) Show("websites/" + origin);
        }));
        if (all.Count > 0) buttons.Children.Add(Button("Reset All…", async () =>
        {
            if (!await _prompts.Present(new Prompt { Symbol = "arrow.counterclockwise", Title = "Reset all sites?", Message = "Every site asks again for what it wants, and follows your overall settings and zoom.", Confirm = "Reset All", Destructive = true })) return;
            foreach (var (origin, _) in all) App.Sites.Remove(origin);
            Again();
        }, danger: true));
        Group("Sites", search, rows, Row("Add a site", "Choose a site’s permissions before it asks.", buttons));
        Footer("Click a site to set each permission to Ask, Allow or Deny, and to give it its own JavaScript, pop-up, autoplay and zoom settings.");
    }

    /// <summary>The name of a page inside another, with a way back.</summary>
    private void Within(string parent, string title, string? subtitle)
    {
        var back = new PlainButton { Content = Views.Row(4, new Icon("chevron.left", 11, _theme.Ink(0.7)), Views.Text(SettingsIndex.Page(parent).Title, 12.5, _theme.Ink(0.7), bold: true).At(bottom: 1)).At(8, 0, 10), Height = 26, CornerRadius = new CornerRadius(13), Hover = _theme.Ink(0.1), HorizontalAlignment = HorizontalAlignment.Left, Margin = new Thickness(-8, 0, 0, -10) };
        back.Click += (_, _) => Show(parent);
        _page.Children.Add(back);
        _page.Children.Add(Views.Text(title, 22, _theme.Ink(), bold: true));
        if (subtitle is not null) Subtitle(subtitle);
    }

    private void SitePage(string origin)
    {
        var name = Addresses.DisplayHost(origin);
        Within("websites", name, name == origin ? null : origin);
        Grid Setting(string key, string symbol, string title, params (string? Value, string Label)[] options)
        {
            var now = App.Sites.Get(origin, key);
            return Pick(title, [.. options.Select(o => o.Label)], Math.Max(0, Array.FindIndex(options, o => o.Value == now)), i => { App.Sites.Set(origin, key, options[i].Value); if (key == "userAgent") Again(); }, symbol: symbol);
        }
        Group("Permissions", [.. s_kinds.Select(k => Setting(k.Key, k.Symbol, k.Title, (null, "Ask"), ("allow", "Allow"), ("block", "Deny")))]);
        Footer("Ask: the site asks you each time it wants one. Changes apply the next time the site asks, in every profile.");
        var privacy = Now.Privacy;
        static string Usual(bool allows) => $"Default ({(allows ? "Allow" : "Block")})";
        var custom = App.Sites.Get(origin, "userAgent") == "custom" ? Fields.Box(_theme, "Mozilla/5.0 …", 12.5, App.Sites.Get(origin, "customUserAgent") ?? "") : null;
        Border? frame = null;
        if (custom is not null)
        {
            custom.LostFocus += (_, _) => App.Sites.Set(origin, "customUserAgent", custom.Text.Trim() is { Length: > 0 } text ? text : null);
            frame = Fields.Framed(_theme, custom);
            frame.Width = 280;
        }
        Group("Content",
            Setting("javascript", "curlybraces", "JavaScript", (null, Usual(privacy.JavaScript)), ("allow", "Allow"), ("block", "Block")),
            Setting("popups", "macwindow.on.rectangle", "Pop-ups", (null, Usual(!privacy.BlockPopups)), ("allow", "Allow"), ("block", "Block")),
            Setting("autoplay", "play.rectangle", "Autoplay", (null, $"Default ({Played(privacy.Autoplay.ToString().ToLowerInvariant())})"), ("allow", "Allow"), ("muted", "Muted only"), ("never", "Never")),
            Setting("neverSleep", "moon.zzz", "Unloading", (null, "Default"), ("allow", "Never")),
            Setting("userAgent", "desktopcomputer", "User agent", (null, "Default"), ("safari", "Tuff’s own"), ("chrome", "Chrome"), ("firefox", "Firefox"), ("macSafari", "Safari on a Mac"), ("custom", "Custom")),
            frame is null ? null : Row("Custom string", null, frame));
        Footer("Default follows the settings on the Websites page (unloading, the Tabs page). Changes other than unloading apply the next time a page of this site loads.");
        var zoom = App.Sites.All.TryGetValue(origin, out var saved) ? saved.Zoom : null;
        double?[] steps = [null, .. s_zooms.Cast<double?>()];
        if (zoom is not null && !steps.Contains(zoom)) steps = [.. steps, zoom];
        Group("Zoom", Pick("Page zoom", [.. steps.Select(z => z is { } step ? Percent(step) : $"Default ({Percent(Now.Advanced.DefaultZoom)})")], Array.IndexOf(steps, zoom), i => App.Sites.SetZoom(origin, steps[i] ?? Now.Advanced.DefaultZoom), symbol: "plus.magnifyingglass"));
        Group(null,
            Row("Reset permissions", $"Puts every setting for {name} back to Ask or Default.", Button("Reset…", async () =>
            {
                if (!await _prompts.Present(new Prompt { Symbol = "arrow.counterclockwise", Title = $"Reset {name}’s permissions?", Message = "Its permissions go back to Ask, and its JavaScript, pop-ups, autoplay and zoom follow your overall settings again.", Confirm = "Reset", Destructive = true })) return;
                App.Sites.Remove(origin);
                Again();
            }), "arrow.counterclockwise"),
            Row("Clear website data", $"Removes {name}’s cookies and site storage.", Button("Clear…", async () =>
            {
                if (await WebsiteData.SiteOf(origin) is not { } site || (await WebsiteData.Sites()).All(s => s.Name != site)) { await _prompts.Present(new Prompt { Symbol = "checkmark", Title = $"{name} has no data stored", Confirm = "OK", Cancel = null }); return; }
                if (!await _prompts.Present(new Prompt { Symbol = "trash", Title = $"Clear {site}’s website data?", Message = $"Its cookies and site storage are removed in every profile. You may be signed out of {site}.", Confirm = "Clear", Destructive = true })) return;
                await WebsiteData.Remove(site);
            }, danger: true), "trash"));
    }

    // The rest

    private void Shortcuts()
    {
        Subtitle("Click a shortcut, then press the new keys. Backspace removes it and Esc leaves it as it was.");
        Group("Gestures",
            Switch("Swipe between pages", "Swipe on the page to go back and forward, on a touchscreen. Applies to tabs opened from now on.", Now.Advanced.SwipeNavigation, (s, on) => s.Advanced.SwipeNavigation = on),
            Row("Switch spaces", "Swipe sideways with two fingers on the sidebar.", new Border()),
            Row("Show the hidden sidebar", $"Move the pointer to the window’s {(Now.Tabs.SidebarSide == SidebarSide.Right ? "right" : "left")} edge.", Link("Layout", "layout", "Show at the edge")));
        if (Now.WindowsShortcuts.Count > 0) Below(Button("Restore All", () => { Change(s => s.WindowsShortcuts.Clear()); Again(); }));
        foreach (var group in Commands.All.Where(c => !char.IsDigit(c.Id[^1])).GroupBy(c => c.Group))
            Group(group.Key, [.. group.Select(command =>
            {
                var chip = Button(App.Shortcuts.Keys(command.Id) ?? "None", () => { });
                chip.Click += (_, _) => Record(command, chip);
                var row = Row(command.Title.TrimEnd('…'), null, chip);
                if (Now.WindowsShortcuts.ContainsKey(command.Id))
                    row.Children.Add(Aligned(Views.IconButton(_theme, "arrow.uturn.backward", "Restore Default", () => { Change(s => s.WindowsShortcuts.Remove(command.Id)); Again(); }, 24, 12)));
                return row;
            })]);

        static FrameworkElement Aligned(PlainButton button) { button.HorizontalAlignment = HorizontalAlignment.Right; button.Margin = new Thickness(0, 0, 4, 0); return button; }
    }

    private void Record(Command command, PlainButton chip) => Record(chip, keys => Change(s => s.WindowsShortcuts[command.Id] = keys));

    private void Record(PlainButton chip, Action<string> set)
    {
        StopRecording();
        void Label(string text) => chip.Content = Views.Text(text, 12.5, _theme.Ink(), bold: true).At(14, 0, 14, 1);
        Label("Press keys…");
        // The keyboard hook looks at the active browser window, so every one of them gets the recorder.
        _recording = keys =>
        {
            var key = keys.Split('+')[^1];
            if (keys == "Escape") { StopRecording(); Again(); return; }
            var isRemoval = keys is "Back" or "Delete";
            var usable = keys.Contains("Ctrl+") || keys.Contains("Alt+") || key.Length > 1 && key[0] == 'F';
            if (!isRemoval && !usable) { Label("Use Ctrl or Alt"); return; }
            StopRecording();
            set(isRemoval ? "" : keys);
            Again();
        };
        foreach (var window in App.Windows) window.Recorder = keys => _recording?.Invoke(keys);
    }

    private void Advanced()
    {
        Subtitle("For tinkerers.");
        Group("Developer", Switch("Developer tools", $"{App.Shortcuts.Keys("devTools") ?? "Page menu"}, or right-click › Inspect Element.", Now.Advanced.WebInspector, (s, on) => s.Advanced.WebInspector = on));
        (string Label, UserAgentMode Value)[] agents = [("Tuff’s own", UserAgentMode.Safari), ("Chrome", UserAgentMode.Chrome), ("Firefox", UserAgentMode.Firefox), ("Safari on a Mac", UserAgentMode.MacSafari), ("Custom", UserAgentMode.Custom)];
        Group("User agent",
            Pick("Identify as", [.. agents.Select(a => a.Label)], Array.FindIndex(agents, a => a.Value == Now.Advanced.UserAgent), i => { Change(s => s.Advanced.UserAgent = agents[i].Value); Again(); }),
            Now.Advanced.UserAgent == UserAgentMode.Custom ? Typed("Custom string", null, "Mozilla/5.0 …", Now.Advanced.CustomUserAgent, (s, v) => s.Advanced.CustomUserAgent = v) : null);
        Footer("Some sites change what they show depending on the browser they think you use. Tuff’s own, which says Edge, is the best match for its engine.");
        Group("Pages", Switch("Show where links go", "At the bottom of the page, while you point at one.", Now.Advanced.LinkPreviews, (s, on) => s.Advanced.LinkPreviews = on));
        Group("Backup & reset",
            Row("Back up or move your settings", null, Views.Row(8, Button("Import…", ImportSettings), Button("Export…", async () => { if (await Pickers.Save(this, "Tuff Settings.json") is { } path) await Write(path, App.Settings.Export()); }))),
            Row("Back up everything", "Tabs, spaces, profiles, bookmarks, passwords, extensions and more, in one file.", Link("Backup & Restore", "backup")),
            Row("Reset all settings", "Spaces, tabs and extensions are kept.", Button("Reset…", async () =>
            {
                if (!await _prompts.Present(new Prompt { Symbol = "arrow.counterclockwise", Title = "Reset all settings?", Message = "Everything on these pages goes back to how it came, shortcuts too. Spaces, tabs, extensions and each site’s own settings are kept.", Confirm = "Reset", Destructive = true })) return;
                App.Settings.Reset();
                Again();
            }, danger: true)));
        Footer("Exports include appearance and every setting on these pages, but not tabs, history or extensions.");
        Group("Files",
            Row("Tuff’s data", Paths.Data, Button("Show", () => Downloads.Reveal(Path.Combine(Paths.Data, "settings.json")))),
            Row("Log", "What went wrong lately, if anything did.", Button("Show", () => Downloads.Reveal(Paths.Log))));
    }

    private async void ImportSettings()
    {
        if (await Pickers.Open(this, ".json") is not { } path) return;
        var worked = false;
        try { worked = App.Settings.Import(File.ReadAllText(path)); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { await Say("Nothing was imported", e.Message); return; }
        if (worked) Again();
        else await Say("Nothing was imported", "That file isn’t a Tuff settings export.");
    }

    private Task Say(string title, string message) => _prompts.Present(new Prompt { Symbol = "exclamationmark.triangle", Title = title, Message = message, Confirm = "OK", Cancel = null });

    /// <summary>A file the user asked for, where they said.</summary>
    private async Task Write(string file, string text)
    {
        try { await File.WriteAllTextAsync(file, text); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { await Say($"Couldn’t save {Path.GetFileName(file)}", e.Message); }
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
        Group("Crash reports", Row("Looking…", null, new Border()));
        Footer("Crash reports come from Windows and stay on this PC unless you share them. Report Issue opens a draft on GitHub with the report filled in.");
        ShowCrashes(_footed!);
    }

    private async void ShowCrashes(StackPanel group)
    {
        var found = await Task.Run(() => CrashReports.Load(3));
        group.Children[1] = Pieces.Plate(_theme, found.Count == 0 ? [Row("No crashes", "Windows hasn’t kept a report of Tuff crashing.", new Border())]
            : [.. found.Select(report => Row(report.Date.ToLocalTime().ToString("g"), report.Summary, Button("View…", () => CrashReports.Show(report, _prompts))))]);
    }
}
