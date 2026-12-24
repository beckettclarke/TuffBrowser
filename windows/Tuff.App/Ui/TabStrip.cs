using System.Text.Json.Nodes;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Tuff.Model;

namespace Tuff;

/// <summary>The horizontal layout: tabs along the top of the window, and under them the toolbar and the bookmarks bar.</summary>
public sealed partial class TabStrip : Grid
{
    private readonly MainWindow _window;
    private readonly Browser _browser;
    private readonly Theme _theme;
    private readonly StackPanel _tabs = new() { Orientation = Orientation.Horizontal, Spacing = 2 };
    private readonly PlainButton _space, _add, _menu, _back, _forward, _reload, _star, _downloads;
    private readonly Icon _spaceIcon;
    private readonly TextBlock _spaceName;
    private readonly UrlPill _url;
    private readonly StackPanel _bookmarks = new() { Orientation = Orientation.Horizontal, Spacing = 2 };
    private readonly Border _bookmarksBar;
    private readonly Dictionary<Guid, StripTab> _items = [];
    private Tab? _followed;
    public FrameworkElement DownloadsButton => _downloads;
    public StackPanel Toolbar { get; }

    public TabStrip(MainWindow window)
    {
        (_window, _browser, _theme) = (window, window.Browser, window.Theme);
        _spaceIcon = new Icon("bookmark.fill", 13, _theme.Ink(0.75));
        _spaceName = Views.Text("", 12.5, _theme.Ink(0.75), bold: true);
        _space = new PlainButton { Content = Views.Row(7, _spaceIcon, _spaceName).At(9, 0, 9), Height = 28, CornerRadius = new CornerRadius(8), Hover = _theme.Ink(0.1), AllowFocusOnInteraction = false };
        _space.Click += (_, _) =>
        {
            var menu = new Menu(window);
            if (!_browser.IsPrivate) for (var i = 0; i < _browser.Spaces.Count; i++) { var index = i; menu.Item(_browser.Spaces[i].Name, _browser.Spaces[i].Icon, () => _browser.SwitchSpace(index), App.Shortcuts.Keys($"space{i + 1}"), ticked: i == _browser.CurrentIndex); }
            menu.Line().Item("Edit Space…", "paintpalette", () => SpaceEditor.Show(window, _browser.CurrentSpace)).Command("newSpace").Show(_space);
        };
        _add = Views.IconButton(_theme, "plus", "New Tab", () => window.Run("newTab"), 28, 14);
        // Room is left on the right for Windows' own buttons and somewhere to hold the window by.
        var row = Views.Columns("auto,auto,auto", _space, _tabs, _add);
        row.HorizontalAlignment = HorizontalAlignment.Left;
        row.VerticalAlignment = VerticalAlignment.Center;
        row.ColumnSpacing = 4;
        Children.Add(row);
        SizeChanged += (_, _) => Fit();

        _menu = Views.IconButton(_theme, "line.3.horizontal", "Menu", () => { });
        _menu.Click += (_, _) => AppMenu.Show(window, _menu);
        _back = Views.IconButton(_theme, "arrow.left", "Back", () => window.Run("back"));
        _forward = Views.IconButton(_theme, "arrow.right", "Forward", () => window.Run("forward"));
        _reload = Views.IconButton(_theme, "arrow.clockwise", "Reload", () => window.Run(_browser.SelectedTab?.IsLoading == true ? "stop" : "reload"));
        _star = Views.IconButton(_theme, "star", "Bookmark", () => window.Run("bookmark"));
        _downloads = Views.IconButton(_theme, "arrow.down.to.line", "Downloads", () => DownloadsPopover.Show(window, DownloadsButton));
        _url = new UrlPill(window) { Height = 32 };
        var tools = Views.Columns("auto,auto,auto,*,auto,auto,auto", _back, _forward, _reload, _url.At(6, 0, 6), _star, _downloads, _menu);
        _bookmarksBar = new Border { Child = _bookmarks, Height = 30, Visibility = Visibility.Collapsed };
        Toolbar = Views.Column(2, tools, _bookmarksBar);
        Toolbar.Margin = new Thickness(2, 0, 2, 6);
        App.Core.Event += CoreSays;
        window.Closed += (_, _) => App.Core.Event -= CoreSays;
    }

    public IEnumerable<FrameworkElement> Interactive => [_space, _add, .. _tabs.Children.OfType<FrameworkElement>()];

    private void CoreSays(string name, JsonObject data) { if (name == "data.saved" && data["item"]?.GetValue<string>() == "bookmarks") ShowBookmarks(); }

    public void Refresh()
    {
        if (Visibility != Visibility.Visible) return;
        var space = _browser.CurrentSpace;
        (_spaceIcon.Symbol, _spaceName.Text) = _browser.IsPrivate ? ("eyeglasses", "Incognito") : (space.Icon, space.Name);
        var tabs = _browser.TabsOf(space).ToList();
        _tabs.Children.Clear();
        foreach (var tab in tabs)
        {
            if (!_items.TryGetValue(tab.Id, out var item) || item.Tab != tab) _items[tab.Id] = item = new StripTab(_window, tab);
            item.Refresh(_browser.SelectedTab == tab, _browser.SectionOf(tab) != Section.Tabs);
            _tabs.Children.Add(item);
        }
        foreach (var id in _items.Keys.Where(id => tabs.All(t => t.Id != id)).ToList()) { _items[id].Forget(); _items.Remove(id); }
        Fit();
        if (_followed != _browser.SelectedTab)
        {
            if (_followed is not null) _followed.PropertyChanged -= TabChanged;
            _followed = _browser.SelectedTab;
            if (_followed is not null) _followed.PropertyChanged += TabChanged;
        }
        ShowNavigation();
        _url.Refresh();
        ShowBookmarks();
        _window.DragAreaChanged();
    }

    /// <summary>Shares the width among the tabs, as other browsers do.</summary>
    private void Fit()
    {
        var open = _items.Values.Where(i => !i.IsSmall).ToList();
        if (open.Count == 0) return;
        var room = ActualWidth - 150 - _space.ActualWidth - 44 - 60 - _items.Values.Count(i => i.IsSmall) * 40;
        var width = Math.Clamp(room / open.Count - 2, 44, 220);
        foreach (var item in open) item.Width = width;
        _window.DragAreaChanged();
    }

    private void TabChanged(object? sender, System.ComponentModel.PropertyChangedEventArgs e)
    {
        if (e.PropertyName is nameof(Tab.CanGoBack) or nameof(Tab.CanGoForward) or nameof(Tab.IsLoading)) ShowNavigation();
        if (e.PropertyName is nameof(Tab.Url)) _url.Refresh();
    }

    private void ShowNavigation()
    {
        var tab = _followed;
        void Set(PlainButton button, bool on) { button.IsEnabled = on; ((Icon)button.Content).Brush = _theme.Ink(on ? 0.7 : 0.25); }
        Set(_back, tab?.CanGoBack == true);
        Set(_forward, tab?.CanGoForward == true);
        Set(_reload, tab is { IsBlank: false });
        Set(_star, Addresses.IsWebPage(tab?.Url));
        ((Icon)_reload.Content).Symbol = tab?.IsLoading == true ? "xmark" : "arrow.clockwise";
        ((Icon)_downloads.Content).Brush = App.Downloads.IsBusy ? _theme.Accent() : _theme.Ink(0.7);
        Views.Help(_back, App.Shortcuts.Help("back"));
        Views.Help(_forward, App.Shortcuts.Help("forward"));
        Views.Help(_reload, tab?.IsLoading == true ? "Stop" : App.Shortcuts.Help("reload"));
        Views.Help(_star, App.Shortcuts.Help("bookmark"));
        Views.Help(_add, App.Shortcuts.Help("newTab"));
    }

    private async void ShowBookmarks()
    {
        var shows = App.Settings.Current.Tabs.ShowBookmarksBar && Visibility == Visibility.Visible;
        _bookmarksBar.Visibility = shows ? Visibility.Visible : Visibility.Collapsed;
        if (!shows) return;
        var items = await BookmarkActions.List(_window);
        _bookmarks.Children.Clear();
        if (items.Count == 0) _bookmarks.Children.Add(Views.Text("Bookmarks you add show here.", 12, _theme.Ink(0.45)).At(left: 8));
        foreach (var item in items.OfType<JsonObject>().Take(60))
        {
            string Text(string key) => item[key] is JsonValue v && v.TryGetValue<string>(out var s) ? s : "";
            if (item["separator"] is not null) { _bookmarks.Children.Add(new Border { Width = 1, Height = 16, Background = _theme.Ink(0.15), Margin = new Thickness(4, 0, 4, 0) }); continue; }
            var children = item["children"] as JsonArray;
            var url = Text("url");
            FrameworkElement icon = new Icon("folder", 14, _theme.Ink(0.6));
            if (children is null) { var site = new SiteIcon(_theme, 14); site.Show(Favicons.AddressForHost(url), url); icon = site; }
            var title = Views.Text(Text("title"), 12, _theme.Ink(0.85));
            title.MaxWidth = 150;
            var button = new PlainButton { Content = Views.Row(6, icon, title).At(8, 0, 8), Height = 26, CornerRadius = new CornerRadius(7), Hover = _theme.Ink(0.1), AllowFocusOnInteraction = false };
            if (children is not null) button.Click += (_, _) => Fill(new Menu(_window), children).Show(button);
            else button.Click += (_, _) => { if (Views.IsCtrlDown || _browser.SelectedTab is not { } tab) _browser.NewTab(url, select: !Views.IsCtrlDown); else _window.Navigate(tab, url); };
            button.RightTapped += (_, e) =>
            {
                e.Handled = true;
                var menu = new Menu(_window);
                if (children is null) menu.Item("Open in New Tab", "plus", () => _browser.NewTab(url)); else menu.Item("Open All", "square.on.square", () => _ = BookmarkActions.OpenAll(_window, item));
                menu.Item(children is null ? "Edit…" : "Rename…", "pencil", () => _ = BookmarkActions.Edit(_window, item)).Line()
                    .Item("New Folder…", "folder.badge.plus", () => _ = BookmarkActions.NewFolder(_window)).Line()
                    .Item("Delete", "trash", () => _ = BookmarkActions.Delete(_window, Text("id")), color: Theme.Red).Show(button, e.GetPosition(button));
            };
            Views.Help(button, children is null ? $"{Text("title")}\n{url}" : Text("title"));
            _bookmarks.Children.Add(button);
        }
    }

    private Menu Fill(Menu menu, JsonArray items)
    {
        foreach (var item in items.OfType<JsonObject>())
        {
            string Text(string key) => item[key] is JsonValue v && v.TryGetValue<string>(out var s) ? s : "";
            if (item["separator"] is not null) menu.Line();
            else if (item["children"] is JsonArray children) menu.Sub(Text("title"), "folder", sub => Fill(sub, children));
            else menu.Item(Text("title"), "globe", () => _browser.NewTab(Text("url")));
        }
        if (menu.IsEmpty) menu.Item("Empty", null, () => { }, enabled: false);
        return menu;
    }
}

public sealed partial class StripTab : PlainButton
{
    public Tab Tab { get; }
    public bool IsSmall { get; private set; }
    private readonly MainWindow _window;
    private readonly Theme _theme;
    private readonly SiteIcon _icon;
    private readonly ProgressRing _loading;
    private readonly TextBlock _title;
    private readonly PlainButton _close, _sound;
    private bool _isSelected;

    public StripTab(MainWindow window, Tab tab)
    {
        (_window, _theme, Tab) = (window, window.Theme, tab);
        _icon = new SiteIcon(_theme, 15);
        _loading = new ProgressRing { Width = 14, Height = 14, MinWidth = 0, MinHeight = 0, IsActive = false, Foreground = _theme.Ink(0.7), VerticalAlignment = VerticalAlignment.Center };
        _title = Views.Text("", 12.5, _theme.Ink(0.85));
        _sound = Views.IconButton(_theme, "speaker.wave.2", "Mute Tab", () => (tab.Page as Page)?.SetMuted(!tab.IsMuted), 20, 12);
        _close = Views.IconButton(_theme, "xmark", "Close Tab", () => window.Browser.Close(tab), 20, 10);
        Content = Views.Columns("auto,*,auto,auto", new Grid { Children = { _icon, _loading } }, _title.At(left: 8), _sound, _close);
        (Height, CornerRadius, Padding, AllowFocusOnInteraction) = (28, new CornerRadius(9), new Thickness(10, 0, 5, 0), false);
        Click += (_, _) => window.Browser.Select(tab);
        OverChanged += Draw;
        RightTapped += (_, e) => { Menus.Tab(window, tab).Show(this, e.GetPosition(this)); e.Handled = true; };
        tab.PropertyChanged += Changed;
    }

    protected override void OnPointerPressed(PointerRoutedEventArgs e)
    {
        if (e.GetCurrentPoint(this).Properties.IsMiddleButtonPressed) { e.Handled = true; _window.Browser.Close(Tab); return; }
        base.OnPointerPressed(e);
    }

    public void Forget() => Tab.PropertyChanged -= Changed;
    private void Changed(object? sender, System.ComponentModel.PropertyChangedEventArgs e) => Draw();

    public void Refresh(bool selected, bool small)
    {
        (_isSelected, IsSmall) = (selected, small);
        if (small) Width = 38;
        Rest = selected ? _theme.Ink(0.14) : Theme.Clear;
        Hover = selected ? _theme.Ink(0.16) : _theme.Ink(0.08);
        Draw();
    }

    private void Draw()
    {
        _title.Text = Tab.DisplayTitle;
        _title.Foreground = _theme.Ink(_isSelected ? 1 : 0.75);
        _icon.Show(Tab.FaviconUrl, Tab.Url);
        _icon.Opacity = IsSmall && !Tab.IsAwake ? 0.7 : 1;
        _loading.IsActive = Tab.IsLoading;
        _icon.Visibility = Tab.IsLoading ? Visibility.Collapsed : Visibility.Visible;
        _title.Visibility = IsSmall ? Visibility.Collapsed : Visibility.Visible;
        _sound.Visibility = !IsSmall && (Tab.IsPlaying || Tab.IsMuted) ? Visibility.Visible : Visibility.Collapsed;
        ((Icon)_sound.Content).Symbol = Tab.IsMuted ? "speaker.slash" : "speaker.wave.2";
        _close.Visibility = !IsSmall && (IsOver || _isSelected) && ActualWidth is 0 or > 70 && !IsSmall ? Visibility.Visible : Visibility.Collapsed;
        Views.Help(this, Tab.DisplayTitle);
    }
}
