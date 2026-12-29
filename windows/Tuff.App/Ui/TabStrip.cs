using System.Text.Json.Nodes;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Tuff.Model;
using Windows.Foundation;

namespace Tuff;

/// <summary>The horizontal layout: favourites and tabs along the top of the window, and under them the toolbar and the bookmarks bar.</summary>
public sealed partial class TabStrip : Grid
{
    private readonly MainWindow _window;
    private readonly Browser _browser;
    private readonly Theme _theme;
    // What always shows, and what scrolls when there's no room for all of it.
    private readonly StackPanel _fixed = new() { Orientation = Orientation.Horizontal, Spacing = Gap }, _tabs = new() { Orientation = Orientation.Horizontal, Spacing = Gap };
    private readonly Canvas _lines = new() { IsHitTestVisible = false, VerticalAlignment = VerticalAlignment.Bottom };
    private readonly ScrollViewer _scroll;
    private readonly Border _moreLeft, _moreRight;
    private const double Gap = 5, MinWidthWhenScrolling = 96, MinWidthWhenShrinking = 26, MaxTabWidth = 220;
    private readonly PlainButton _space, _add, _menu, _back, _forward, _reload, _star, _downloads;
    private readonly Icon _spaceIcon;
    private readonly TextBlock _spaceName;
    private readonly UrlPill _url;
    public FrameworkElement Address => _url;
    private readonly StackPanel _bookmarks = new() { Orientation = Orientation.Horizontal, Spacing = 2 };
    private readonly Border _bookmarksBar;
    private readonly Dictionary<Guid, StripTab> _items = [];
    private readonly Dictionary<Guid, StripFolder> _folders = [];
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
        _tabs.VerticalAlignment = VerticalAlignment.Center;
        _scroll = new ScrollViewer
        {
            Content = new Grid { Children = { _tabs, _lines } }, HorizontalScrollMode = ScrollMode.Enabled, HorizontalScrollBarVisibility = ScrollBarVisibility.Hidden,
            VerticalScrollMode = ScrollMode.Disabled, VerticalScrollBarVisibility = ScrollBarVisibility.Disabled, IsTabStop = false,
        };
        Border More(HorizontalAlignment side) => new() { Width = 1.5, Height = 18, CornerRadius = new CornerRadius(1), Background = _theme.Ink(0.35), HorizontalAlignment = side, IsHitTestVisible = false, Visibility = Visibility.Collapsed };
        (_moreLeft, _moreRight) = (More(HorizontalAlignment.Left), More(HorizontalAlignment.Right));
        _scroll.ViewChanged += (_, _) => ShowMore();
        // A mouse's wheel turns up and down, and the tabs only go sideways.
        _scroll.AddHandler(PointerWheelChangedEvent, new PointerEventHandler((_, e) =>
        {
            var wheel = e.GetCurrentPoint(_scroll).Properties;
            if (_scroll.ScrollableWidth <= 0 || wheel.IsHorizontalMouseWheel) return;
            _scroll.ChangeView(_scroll.HorizontalOffset - wheel.MouseWheelDelta, null, null);
            e.Handled = true;
        }), true);
        // Room is left on the right for Windows' own buttons and somewhere to hold the window by.
        var row = Views.Columns("auto,auto,auto,auto", _space, _fixed, new Grid { Children = { _scroll, _moreLeft, _moreRight } }, _add);
        row.HorizontalAlignment = HorizontalAlignment.Left;
        row.VerticalAlignment = VerticalAlignment.Center;
        row.ColumnSpacing = Gap;
        Children.Add(row);
        SizeChanged += (_, _) => Fit();

        _menu = Views.IconButton(_theme, "line.3.horizontal", "Menu", () => { });
        _menu.Click += (_, _) => AppMenu.Show(window, _menu);
        _back = Views.IconButton(_theme, "arrow.left", "Back", () => window.Run("back"));
        _forward = Views.IconButton(_theme, "arrow.right", "Forward", () => window.Run("forward"));
        BackList.Add(window, _back, -1);
        BackList.Add(window, _forward, 1);
        _reload = Views.IconButton(_theme, "arrow.clockwise", "Reload", () => window.Run(_browser.SelectedTab?.IsLoading == true ? "stop" : "reload"));
        _star = Views.IconButton(_theme, "star", "Bookmark", () => window.Run("bookmark"));
        _downloads = Views.IconButton(_theme, "arrow.down.to.line", "Downloads", () => DownloadsPopover.Show(window, DownloadsButton));
        _url = new UrlPill(window) { Height = 32 };
        var tools = Views.Columns("auto,auto,auto,*,auto,auto,auto", _back, _forward, _reload, _url.At(6, 0, 6), _star, _downloads, _menu);
        _bookmarksBar = new Border { Child = _bookmarks, Height = 30, Background = Theme.Clear, Visibility = Visibility.Collapsed };
        _bookmarksBar.RightTapped += (_, e) => { e.Handled = true; BarMenu(new Menu(window)).Show(_bookmarksBar, e.GetPosition(_bookmarksBar)); };
        Toolbar = Views.Column(2, tools, _bookmarksBar);
        Toolbar.Margin = new Thickness(2, 0, 2, 6);
        App.Core.Event += CoreSays;
        window.Closed += (_, _) =>
        {
            App.Core.Event -= CoreSays;
            // The main window's tabs stay when it closes while others are open.
            foreach (var item in _items.Values) item.Forget();
            if (_followed is not null) _followed.PropertyChanged -= TabChanged;
        };
    }

    public IEnumerable<FrameworkElement> Interactive => [_space, _add, _fixed, _scroll];

    private void CoreSays(string name, JsonObject data) { if (name == "data.saved" && data["item"]?.GetValue<string>() == "bookmarks") ShowBookmarks(); }

    public void Refresh()
    {
        if (Visibility != Visibility.Visible) return;
        var space = _browser.CurrentSpace;
        (_spaceIcon.Symbol, _spaceName.Text) = _browser.IsPrivate ? ("eyeglasses", "Incognito") : (space.Icon, space.Name);
        var settings = App.Settings.Current.Tabs;
        var sideways = settings.HorizontalFolderStyle == FolderStyle.Sideways;
        HashSet<Guid> used = [];
        List<UIElement> still = [], moving = [];
        StripTab Item(Tab tab, bool small)
        {
            if (!_items.TryGetValue(tab.Id, out var item) || item.Tab != tab) _items[tab.Id] = item = new StripTab(_window, tab);
            used.Add(tab.Id);
            item.Refresh(_browser.SelectedTab == tab, small, _browser.VisibleTabs.Contains(tab));
            return item;
        }
        void AddFolder(List<UIElement> to, Folder folder)
        {
            if (!_folders.TryGetValue(folder.Id, out var item) || item.Folder != folder) _folders[folder.Id] = item = new StripFolder(_window, folder);
            used.Add(folder.Id);
            var holdsShown = folder.AllTabs.Contains(_browser.SelectedTab!);
            item.Refresh(sideways, holdsShown);
            to.Add(item);
            if (sideways && folder.IsOpen)
                foreach (var child in folder.Items) { if (child is Tab tab) to.Add(Item(tab, false)); else AddFolder(to, (Folder)child); }
            else if (!sideways && holdsShown) to.Add(Item(_browser.SelectedTab!, true));
        }
        void Divide(List<UIElement> list) { if (list.Count > 0 && list[^1] is not Border) list.Add(new Border { Width = 1.5, Height = 16, CornerRadius = new CornerRadius(1), Background = _theme.Ink(0.14), Margin = new Thickness(2, 0, 2, 0) }); }

        foreach (var tab in _browser.CurrentProfile.Favorites) still.Add(Item(tab, true));
        Divide(still);
        if (!settings.UnifiedTabArea)
        {
            var to = sideways ? moving : still;
            foreach (var item in space.Pinned) if (item is Tab tab) to.Add(Item(tab, true)); else AddFolder(to, (Folder)item);
            if (space.TabItems.Count > 0) Divide(to);
        }
        foreach (var item in space.TabItems) if (item is Tab tab) moving.Add(Item(tab, false)); else AddFolder(moving, (Folder)item);

        var before = Motion.IsReduced || _tabs.ActualWidth == 0 ? [] : _fixed.Children.Concat(_tabs.Children).ToDictionary(c => c, c => (Parent: ((FrameworkElement)c).Parent, X: c.ActualOffset.X));
        Fill(_fixed, still, _tabs);
        Fill(_tabs, moving, _fixed);
        foreach (var id in _items.Keys.Where(id => !used.Contains(id)).ToList()) { _items[id].Forget(); _items.Remove(id); }
        foreach (var id in _folders.Keys.Where(id => !used.Contains(id)).ToList()) _folders.Remove(id);
        Fit();
        Slide(before);
        Reveal();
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

    private static void Fill(StackPanel list, List<UIElement> items, StackPanel other)
    {
        if (list.Children.SequenceEqual(items)) return;
        foreach (var item in items) other.Children.Remove(item);
        for (var i = 0; i < items.Count; i++)
        {
            if (i < list.Children.Count && list.Children[i] == items[i]) continue;
            list.Children.Remove(items[i]);
            list.Children.Insert(i, items[i]);
        }
        while (list.Children.Count > items.Count) list.Children.RemoveAt(list.Children.Count - 1);
    }

    /// <summary>What stays slides to its new place, and what's new comes in.</summary>
    private void Slide(Dictionary<UIElement, (DependencyObject Parent, float X)> before)
    {
        if (before.Count == 0) return;
        foreach (var item in _fixed.Children.Concat(_tabs.Children).OfType<PlainButton>())
        {
            if (!before.TryGetValue(item, out var was)) Motion.Slide(item, new(-12, 0), new(0), 0.3, 0.86, (0, 1));
            else if (was.Parent == item.Parent && Math.Abs(was.X - item.ActualOffset.X) > 0.5) Motion.Slide(item, new(was.X - item.ActualOffset.X, 0), new(0), 0.3, 0.86);
        }
    }

    /// <summary>Shares the width among the tabs, as other browsers do. When they'd get too narrow they scroll, or shrink down to their icons.</summary>
    private void Fit()
    {
        if (ActualWidth == 0) return;
        var shrinks = App.Settings.Current.Tabs.HorizontalTabOverflow == TabOverflow.Shrink;
        var open = _tabs.Children.OfType<StripTab>().Where(i => !i.IsSmall).ToList();
        double Width(FrameworkElement e) { e.Measure(new(double.PositiveInfinity, 60)); return e.DesiredSize.Width; }
        var others = _tabs.Children.OfType<FrameworkElement>().Where(c => c is not StripTab { IsSmall: false }).Sum(Width);
        _space.Measure(new(double.PositiveInfinity, 60));
        _fixed.Measure(new(double.PositiveInfinity, 60));
        // Windows' buttons, room to hold the window by, and the "+" with its gaps.
        var room = Math.Max(60, ActualWidth - 138 - 44 - _space.DesiredSize.Width - _fixed.DesiredSize.Width - 28 - Gap * 3);
        var gaps = Math.Max(0, _tabs.Children.Count - 1);
        double Each(double gap) => open.Count == 0 ? MaxTabWidth : (room - others - gap * gaps) / open.Count;
        var gap = Gap;
        // The gaps tighten before the tabs are only icons.
        if (shrinks && Each(Gap) < 64) gap = Math.Round(2 + Math.Clamp((Each(Gap) - 32) / 32, 0, 1) * (Gap - 2));
        _tabs.Spacing = gap;
        var width = Math.Clamp(Math.Floor(Each(gap)), shrinks ? MinWidthWhenShrinking : MinWidthWhenScrolling, MaxTabWidth);
        foreach (var item in open) item.Fit(width);
        _scroll.MaxWidth = room;
        UpdateLayout();
        DrawLines(gap);
        ShowMore();
        _window.DragAreaChanged();
    }

    /// <summary>A line in the folder's colour under everything of an open one.</summary>
    private void DrawLines(double gap)
    {
        _lines.Children.Clear();
        foreach (var header in _tabs.Children.OfType<StripFolder>().Where(f => f.IsSideways && f.Folder.IsOpen && f.Folder.Items.Count > 0))
        {
            var inside = header.Folder.AllFolders.Cast<PinnedItem>().Concat(header.Folder.AllTabs).ToHashSet();
            var last = _tabs.Children.OfType<DragRow>().LastOrDefault(r => inside.Contains(r.Item)) ?? header;
            var isInner = _browser.CurrentSpace.Find(header.Folder)?.Folder is not null;
            var line = new Border { Width = Math.Max(0, last.ActualOffset.X + last.ActualWidth - header.ActualOffset.X), Height = isInner ? 2 : 2.5, CornerRadius = new CornerRadius(1.2), Background = header.LineBrush };
            Canvas.SetLeft(line, header.ActualOffset.X);
            Canvas.SetTop(line, isInner ? -5 : -2.5);
            _lines.Children.Add(line);
        }
    }

    private void ShowMore()
    {
        _moreLeft.Visibility = _scroll.HorizontalOffset > 1 ? Visibility.Visible : Visibility.Collapsed;
        _moreRight.Visibility = _scroll.HorizontalOffset < _scroll.ScrollableWidth - 1 ? Visibility.Visible : Visibility.Collapsed;
    }

    private (Tab? Tab, int Count) _revealed;

    /// <summary>Scrolls the tab showing into sight when it's another, or there are more or fewer.</summary>
    private void Reveal()
    {
        var now = (_browser.SelectedTab, _tabs.Children.Count);
        if (_revealed == now) return;
        _revealed = now;
        if (_tabs.Children.OfType<DragRow>().FirstOrDefault(r => r.Item == now.SelectedTab || r is StripFolder { IsSideways: true, Folder: { IsOpen: false } folder } && folder.AllTabs.Contains(now.SelectedTab!)) is not { } row) return;
        const double Margin = 24;
        var (left, right) = (row.ActualOffset.X - Margin, row.ActualOffset.X + row.ActualWidth + Margin);
        var at = _scroll.HorizontalOffset;
        if (left < at) _scroll.ChangeView(Math.Max(0, left), null, null, Motion.IsReduced);
        else if (right > at + _scroll.ViewportWidth) _scroll.ChangeView(right - _scroll.ViewportWidth, null, null, Motion.IsReduced);
    }

    /// <summary>Where something dropped at a point of the window would go. `item` is null for files and links.</summary>
    public Spot? SpotAt(PinnedItem? item, Point at)
    {
        var space = _browser.CurrentSpace;
        var unified = App.Settings.Current.Tabs.UnifiedTabArea;
        Rect Line(double x, Rect beside) => new(x - 1, beside.Y + 3, 2, Math.Max(10, beside.Height - 6));
        foreach (var row in _fixed.Children.Concat(_tabs.Children).OfType<DragRow>())
        {
            var frame = _window.FrameOf(row);
            if (at.X < frame.Left - 3 || at.X >= frame.Right + 3) continue;
            if (row.Item == item) return null;
            var part = (at.X - frame.Left) / frame.Width;
            if (row.Item is Folder folder)
            {
                if (item is Folder dragged && dragged.AllFolders.Contains(folder)) return null;
                var isOpen = folder.IsOpen && row is StripFolder { IsSideways: true };
                if (part is > 0.25 and < 0.75 || part >= 0.75 && isOpen)
                    return new Spot(frame, false, space.IsTabFolder(folder) ? Section.Tabs : Section.Pinned, folder, isOpen ? 0 : int.MaxValue) { Opens = !folder.IsOpen && row is StripFolder { IsSideways: true } ? folder : null };
            }
            var target = (row.Item as Tab)!;
            if (row.Item is Tab && part is > 0.3 and < 0.7 && item is Tab tab && _browser.CanPair(tab, target)) return new Spot(frame, false) { Beside = target };
            var line = Line(part > 0.5 ? frame.Right + 2.5 : frame.Left - 2.5, frame);
            if (row.Item is Tab && _browser.CurrentProfile.Favorites.IndexOf(target) is >= 0 and var favorite) return item is Folder ? null : new Spot(line, true, Section.Favorites, null, part > 0.5 ? favorite + 1 : favorite);
            if (space.Find(row.Item) is not var (list, place, inside)) return null;
            var section = list == space.TabItems || inside is not null && space.IsTabFolder(inside) ? Section.Tabs : Section.Pinned;
            if (item is Folder moved && (section == Section.Tabs && !unified || inside is not null && (inside == moved || moved.AllFolders.Contains(inside)))) return null;
            return new Spot(line, true, section, inside, part > 0.5 ? place + 1 : place);
        }
        var add = _window.FrameOf(_add);
        if (at.X >= add.Left - 4 && (item is not Folder || unified)) return new Spot(Line(add.Left - 2.5, add), true, Section.Tabs);
        // The space's own button, or a divider: as a favourite, or pinned.
        if (at.X < _window.FrameOf(_space).Right + 4 && item is not Folder && _browser.CurrentProfile.Favorites.Count == 0) return new Spot(Line(_window.FrameOf(_space).Right + 2.5, add), true, Section.Favorites);
        return null;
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

    private Menu BarMenu(Menu menu, int? place = null) => menu
        .Item("New Folder…", "folder.badge.plus", () => _ = BookmarkActions.NewFolder(_window, place: place)).Line()
        .Command("bookmarksBar", "Hide Bookmarks Bar");

    private async void ShowBookmarks()
    {
        var shows = App.Settings.Current.Tabs.ShowBookmarksBar && Visibility == Visibility.Visible;
        _bookmarksBar.Visibility = shows ? Visibility.Visible : Visibility.Collapsed;
        if (!shows) return;
        var items = await BookmarkActions.List(_window);
        _bookmarks.Children.Clear();
        if (items.Count == 0) _bookmarks.Children.Add(Views.Text("Bookmarks you add show here.", 12, _theme.Ink(0.45)).At(left: 8));
        foreach (var (item, place) in items.OfType<JsonObject>().Take(60).Select((item, place) => (item, place)))
        {
            string Text(string key) => item[key] is JsonValue v && v.TryGetValue<string>(out var s) ? s : "";
            if (item["separator"] is not null) 
            {
                var line = new Grid { Width = 9, Height = 26, Background = Theme.Clear, Children = { new Border { Width = 1, Height = 16, Background = _theme.Ink(0.15), HorizontalAlignment = HorizontalAlignment.Center } } };
                line.RightTapped += (_, e) => { e.Handled = true; new Menu(_window).Item("Delete Separator", "trash", () => _ = BookmarkActions.Delete(_window, Text("id")), color: Theme.Red).Show(line, e.GetPosition(line)); };
                _bookmarks.Children.Add(line);
                continue;
            }
            var children = item["children"] as JsonArray;
            var url = Text("url");
            FrameworkElement icon = new Icon("folder", 14, _theme.Ink(0.6));
            if (children is null) { var site = new SiteIcon(_theme, 14); site.Show(Favicons.AddressForHost(url), url); icon = site; }
            var title = Views.Text(Text("title"), 12, _theme.Ink(0.85));
            title.MaxWidth = 150;
            var button = new PlainButton { Content = Views.Row(6, icon, title).At(8, 0, 8), Height = 26, CornerRadius = new CornerRadius(7), Hover = _theme.Ink(0.1), AllowFocusOnInteraction = false };
            if (children is not null) button.Click += (_, _) => BookmarkActions.Fill(_window, new Menu(_window), children).Show(button);
            else button.Click += (_, _) => BookmarkActions.Open(_window, url, Views.IsCtrlDown, select: false);
            button.RightTapped += (_, e) =>
            {
                e.Handled = true;
                var menu = new Menu(_window);
                if (children is not null) menu.Item("Open All in New Tabs", "plus.square.on.square", () => _ = BookmarkActions.OpenAll(_window, item), enabled: BookmarkActions.HasPages(item));
                else
                {
                    menu.Item("Open in New Tab", "arrow.up.right.square", () => BookmarkActions.Open(_window, url, newTab: true));
                    if (_browser.SelectedTab is not null && Addresses.IsWebPage(url)) menu.Item("Open in Split View", "rectangle.split.2x1", () => _window.OpenBeside(url));
                }
                menu.Line().Item(children is null ? "Edit…" : "Rename…", "pencil", () => _ = BookmarkActions.Edit(_window, item));
                if (children is null) menu.Item("Copy Link", "link", () => { PageMenu.Copy(url); _window.Toast("link", "Link copied"); });
                menu.Item(children is null ? "Delete" : "Delete Folder", "trash", () => _ = BookmarkActions.Delete(_window, Text("id")), color: Theme.Red).Line();
                BarMenu(menu, place + 1).Show(button, e.GetPosition(button));
            };
            Views.Help(button, children is null ? $"{Text("title")}\n{url}" : Text("title"));
            _bookmarks.Children.Add(button);
        }
    }

}

/// <summary>A tab in the strip: its icon only for what's pinned, and a title and buttons as far as there's room.</summary>
public sealed partial class StripTab : DragRow
{
    public Tab Tab { get; }
    public override PinnedItem Item => Tab;
    public bool IsSmall { get; private set; }
    private readonly MainWindow _window;
    private readonly Theme _theme;
    private readonly SiteIcon _icon;
    private readonly ProgressRing _loading;
    private readonly TextBlock _title;
    private readonly PlainButton _close, _sound, _capture;
    private readonly Grid _columns;
    private bool _isSelected;
    private double _width;

    public StripTab(MainWindow window, Tab tab) : base(window)
    {
        (_window, _theme, Tab) = (window, window.Theme, tab);
        _icon = new SiteIcon(_theme, 15);
        _loading = new ProgressRing { Width = 14, Height = 14, MinWidth = 0, MinHeight = 0, IsActive = false, Foreground = _theme.Ink(0.7), VerticalAlignment = VerticalAlignment.Center };
        _title = Views.Text("", 12.5, _theme.Ink(0.85));
        _sound = Views.IconButton(_theme, "speaker.wave.2", "Mute Tab", () => (tab.Page as Page)?.SetMuted(!tab.IsMuted), 18, 12);
        _close = Views.IconButton(_theme, "xmark", "Close Tab", () => window.Browser.Close(tab), 18, 10);
        _capture = Menus.CaptureButton(window, tab, 18);
        _columns = Views.Columns("auto,*,auto,auto,auto", new Grid { Children = { _icon, _loading } }, _title.At(left: 7), _sound, _capture, _close);
        Content = _columns;
        (Height, CornerRadius) = (30, new CornerRadius(9));
        OverChanged += Draw;
        RightTapped += (_, e) => { Menus.Tab(window, tab).Show(this, e.GetPosition(this)); e.Handled = true; };
        DoubleTapped += (_, e) => { if (!IsSmall) window.Rename(tab); e.Handled = true; };
        tab.PropertyChanged += Changed;
    }

    private bool OffersReturn => Tab.HasLeftHome && (IsSmall ? _isSelected : IsOver && _window.Browser.SectionOf(Tab) != Section.Tabs);

    protected override void Chosen()
    {
        if (IsSmall && OffersReturn) _window.Navigate(Tab, Tab.HomeUrl!);
        else _window.Browser.Click(Tab, Views.IsCtrlDown, Views.IsShiftDown);
    }

    protected override void MiddleClicked() => _window.Browser.Close(Tab);

    public void Forget() => Tab.PropertyChanged -= Changed;
    private void Changed(object? sender, System.ComponentModel.PropertyChangedEventArgs e)
    {
        if (e.PropertyName is nameof(Tab.DisplayTitle) or nameof(Tab.FaviconUrl) or nameof(Tab.IsLoading) or nameof(Tab.IsPlaying) or nameof(Tab.IsMuted) or nameof(Tab.IsAwake) or nameof(Tab.HasLeftHome) or nameof(Tab.UsesCamera) or nameof(Tab.UsesMicrophone) or nameof(Tab.IsCapturePaused)) Draw();
    }

    public void Refresh(bool selected, bool small, bool showing)
    {
        (_isSelected, IsSmall) = (selected, small);
        var isMarked = _window.Browser.IsMarked(Tab) && !selected;
        if (small) (Width, _width) = (36, 36);
        BorderThickness = new Thickness(isMarked ? 1 : 0);
        BorderBrush = _theme.Accent(0.6);
        Rest = _theme.Ink(selected ? 0.17 : isMarked ? 0.12 : showing ? 0.1 : 0.05);
        Hover = _theme.Ink(selected ? 0.19 : 0.12);
        Draw();
    }

    public void Fit(double width)
    {
        if (_width == width) return;
        Width = _width = width;
        Draw();
    }

    private void Draw()
    {
        var isPinned = Tab.HomeUrl is not null;
        var onlyIcon = IsSmall || _width < 56;
        var tight = _width < 80;
        var close = !IsSmall && (isPinned ? IsOver && Tab.IsAwake : IsOver || _isSelected || App.Settings.Current.Tabs.AlwaysShowCloseButton && _width >= 68) && (!onlyIcon || _isSelected && (_width >= 46 || IsOver));
        // With hardly any room, the button takes the icon's place.
        var icon = !(close && _width < 46);
        _columns.Children[0].Visibility = icon ? Visibility.Visible : Visibility.Collapsed;
        var title = !onlyIcon && (!close || _width >= 68);
        // An icon alone stands in the middle.
        _columns.ColumnDefinitions[0].Width = onlyIcon && !close ? new GridLength(1, GridUnitType.Star) : GridLength.Auto;
        _columns.ColumnDefinitions[1].Width = onlyIcon && !(close && icon) ? new GridLength(0) : new GridLength(1, GridUnitType.Star);
        _columns.ColumnDefinitions[4].Width = close && !icon ? new GridLength(1, GridUnitType.Star) : GridLength.Auto;
        Padding = onlyIcon ? new Thickness(close && icon ? 5 : 0, 0, close && icon ? 5 : 0, 0) : new Thickness(tight ? 7 : 10, 0, close ? tight ? 4 : 6 : tight ? 7 : 10, 0);

        _title.Text = Tab.DisplayTitle;
        _title.Foreground = _theme.Ink(_isSelected ? 0.95 : Tab.IsAwake ? 0.75 : 0.55);
        _title.Visibility = title ? Visibility.Visible : Visibility.Collapsed;
        _icon.Show(OffersReturn && IsOver ? null : Tab.FaviconUrl, Tab.Url, OffersReturn && IsOver ? "arrow.uturn.backward" : "globe");
        _icon.Opacity = Tab.IsAwake || _isSelected ? 1 : 0.7;
        _loading.IsActive = Tab.IsLoading;
        _icon.Visibility = Tab.IsLoading ? Visibility.Collapsed : Visibility.Visible;
        _sound.Visibility = !onlyIcon && (Tab.IsPlaying || Tab.IsMuted) && (!tight || _isSelected) ? Visibility.Visible : Visibility.Collapsed;
        ((Icon)_sound.Content).Symbol = Tab.IsMuted ? "speaker.slash" : "speaker.wave.2";
        Views.Help(_sound, Tab.IsMuted ? "Unmute Tab" : "Mute Tab");
        _capture.Visibility = !onlyIcon && Tab.CapturesWith is not null && (!tight || _isSelected) ? Visibility.Visible : Visibility.Collapsed;
        Menus.ShowCapture(_theme, _capture, Tab);
        _close.Visibility = close ? Visibility.Visible : Visibility.Collapsed;
        ((Icon)_close.Content).Symbol = isPinned ? "minus" : "xmark";
        Views.Help(_close, isPinned ? "Unload Tab" : App.Shortcuts.Help("closeTab"));
        Views.Help(this, IsSmall && OffersReturn ? "Back to Pinned Page" : Tab.DisplayTitle);
    }
}

/// <summary>A folder in the strip. As a dropdown, a click lists its tabs; sideways, it opens them beside it, with a line under all of them.</summary>
public sealed partial class StripFolder : DragRow
{
    public Folder Folder { get; }
    public override PinnedItem Item => Folder;
    public bool IsSideways { get; private set; }
    private readonly MainWindow _window;
    private readonly Theme _theme;
    private readonly FolderIcon _icon;
    private readonly TextBlock _name, _count;
    private readonly Icon _down;
    private Rgb? _tint;

    public Microsoft.UI.Xaml.Media.Brush LineBrush => _tint is { } color ? _theme.Fixed(color) : _theme.Ink(0.32);

    public StripFolder(MainWindow window, Folder folder) : base(window)
    {
        (_window, _theme, Folder) = (window, window.Theme, folder);
        _icon = new FolderIcon(_theme, 14) { VerticalAlignment = VerticalAlignment.Center };
        _name = Views.Text("", 12, _theme.Ink(0.8), bold: true);
        _name.MaxWidth = 100;
        _count = Views.Text("", 10.5, _theme.Ink(0.6), bold: true);
        _down = new Icon("chevron.down", 9, _theme.Ink(0.5));
        Content = Views.Row(6, _icon, _name, _count, _down);
        VerticalAlignment = VerticalAlignment.Center;
        RightTapped += (_, e) => { Menus.Folder(window, folder, this).Show(this, e.GetPosition(this)); e.Handled = true; };
        DoubleTapped += (_, e) => { window.Rename(folder); e.Handled = true; };
    }

    protected override void Chosen()
    {
        if (IsSideways) { Folder.IsOpen = !Folder.IsOpen; _window.Browser.Edited(); return; }
        var menu = new Menu(_window);
        Fill(menu, Folder);
        if (menu.IsEmpty) menu.Item("No tabs in this folder", null, () => { }, enabled: false);
        menu.Show(this);
    }

    private void Fill(Menu menu, Folder folder)
    {
        foreach (var item in folder.Items)
            if (item is Tab tab) menu.Tab(tab, () => _window.Browser.Select(tab), ticked: tab == _window.Browser.SelectedTab);
            else menu.Sub(((Folder)item).Name, "folder", sub => Fill(sub, (Folder)item));
    }

    public void Refresh(bool sideways, bool holdsShown)
    {
        IsSideways = sideways;
        var color = Look.FolderColors.FirstOrDefault(c => c.Name == Folder.Color);
        _tint = color.Name is null ? null : color.Color;
        _name.Text = Folder.Name;
        _down.Visibility = sideways ? Visibility.Collapsed : Visibility.Visible;
        var isClosed = sideways && !Folder.IsOpen;
        _count.Text = Folder.AllTabs.Count().ToString();
        _count.Visibility = isClosed && Folder.Items.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
        // A coloured group is a plate in its colour, and needs no icon to say what it is.
        var plate = sideways ? _tint : null;
        _icon.Visibility = plate is null || Folder.Icon is not null ? Visibility.Visible : Visibility.Collapsed;
        _icon.Show(sideways && Folder.IsOpen, plate is null ? _tint : null, Folder.Icon);
        var ink = plate is { } p ? p.Luminance > 0.6 ? _theme.Fixed(default, 0.84) : _theme.Fixed(new(255, 255, 255)) : _theme.Ink(sideways ? 0.88 : 0.75);
        (_name.Foreground, _count.Foreground) = (ink, ink);
        Height = sideways ? 24 : 30;
        CornerRadius = new CornerRadius(sideways ? 7.5 : 9);
        Padding = new Thickness(sideways ? 9 : 10, 0, sideways ? 9 : 10, 0);
        Rest = plate is { } c ? _theme.Fixed(c, 0.88) : _theme.Ink(sideways ? isClosed && holdsShown ? 0.18 : 0.12 : 0.05);
        Hover = plate is { } d ? _theme.Fixed(d) : _theme.Ink(sideways ? 0.18 : 0.1);
        BorderThickness = new Thickness(isClosed && holdsShown ? 1.2 : 0);
        BorderBrush = plate is null ? _theme.Ink(0.35) : ink;
        Views.Help(this, !sideways ? Folder.Name : Folder.IsOpen ? $"Collapse {Folder.Name}" : $"Expand {Folder.Name}");
    }
}
