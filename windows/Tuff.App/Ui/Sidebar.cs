using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Tuff.Model;
using Windows.Foundation;

namespace Tuff;

/// <summary>The vertical layout's sidebar: the address, favourites, the space's pinned and open tabs, and the spaces.</summary>
public sealed partial class Sidebar : Grid
{
    private readonly MainWindow _window;
    private readonly Browser _browser;
    private readonly Theme _theme;
    private readonly PlainButton _menu, _toggle, _back, _forward, _reload;
    private readonly UrlPill _url;
    public FrameworkElement Address => _url;
    private readonly FavoritesGrid _favorites;
    private readonly Grid _pager = new();
    // One space's, made anew for each (`MakeSpace`).
    private Grid _spaceView, _divider;
    private PlainButton _spaceHeader, _newTab;
    private Icon _spaceIcon;
    private TextBlock _spaceName, _profileName;
    private StackPanel _list;
    private Canvas _leaving;
    private readonly StackPanel _spaces = new() { Orientation = Orientation.Horizontal, Spacing = 2, HorizontalAlignment = HorizontalAlignment.Center };
    private readonly PlainButton _downloads;
    private readonly Dictionary<Guid, TabRow> _tabRows = [];
    private readonly Dictionary<Guid, FolderRow> _folderRows = [];
    private SplitRow _split;
    private Tab? _followed;

    public Sidebar(MainWindow window)
    {
        (_window, _browser, _theme) = (window, window.Browser, window.Theme);
        Padding = new Thickness(8, 0, 8, 6);
        Background = Theme.Clear;
        foreach (var height in new[] { "40", "auto", "auto", "auto", "*", "auto", "36" })
            RowDefinitions.Add(new RowDefinition { Height = height switch { "auto" => GridLength.Auto, "*" => new GridLength(1, GridUnitType.Star), _ => new GridLength(double.Parse(height)) } });

        _menu = Views.IconButton(_theme, "line.3.horizontal", "Menu", () => { });
        _menu.Click += (_, _) => AppMenu.Show(window, _menu);
        _toggle = Views.IconButton(_theme, "sidebar.left", "Hide Sidebar", () => window.Run("toggleSidebar"));
        _back = Views.IconButton(_theme, "arrow.left", "Back", () => window.Run("back"));
        _forward = Views.IconButton(_theme, "arrow.right", "Forward", () => window.Run("forward"));
        BackList.Add(window, _back, -1);
        BackList.Add(window, _forward, 1);
        _reload = Views.IconButton(_theme, "arrow.clockwise", "Reload", () => window.Run(_browser.SelectedTab?.IsLoading == true ? "stop" : "reload"));
        var top = Views.Columns("auto,auto,*,auto,auto,auto", _menu, _toggle, new Border(), _back, _forward, _reload);
        top.VerticalAlignment = VerticalAlignment.Center;
        Children.Add(top);

        _url = new UrlPill(window);
        SetRow(_url, 1);
        Children.Add(_url);

        _favorites = new FavoritesGrid(window);
        SetRow(_favorites, 2);
        Children.Add(_favorites.At(top: 8));

        // The space showing, over the sidebar's whole width, so that another can push it out to the side.
        SetRow(_pager, 3);
        SetRowSpan(_pager, 2);
        Children.Add(_pager.At(-8, 8, -8, 0));
        var visual = Microsoft.UI.Xaml.Hosting.ElementCompositionPreview.GetElementVisual(_pager);
        visual.Clip = visual.Compositor.CreateInsetClip();
        MakeSpace();

        _downloads = Views.IconButton(_theme, "arrow.down.to.line", "Downloads", () => DownloadsPopover.Show(window, DownloadsButton));
        var add = Views.IconButton(_theme, "plus", "New…", () => { });
        add.Click += (_, _) => new Menu(window).Command("newTab").Command("newFolder").Command("newSpace").Line().Command("newWindow").Command("newIncognito").Line().Command("extensions").Command("settings").Show(add);
        var bottom = Views.Columns("auto,*,auto", _downloads, _spaces, add);
        bottom.VerticalAlignment = VerticalAlignment.Bottom;
        SetRow(bottom, 6);
        Children.Add(bottom);
        Media = new MediaCard(window);
        Media.Resized += PlaceMedia;
        Children.Add(Media);

        PointerWheelChanged += (_, e) =>
        {
            var wheel = e.GetCurrentPoint(this).Properties;
            if (!wheel.IsHorizontalMouseWheel) return;
            e.Handled = true;
            Swipe(wheel.MouseWheelDelta);
        };
        _swipeEnd.Tick += (_, _) => EndSwipe();
        App.Downloads.Changed += ShowDownloads;
        window.Closed += (_, _) =>
        {
            App.Downloads.Changed -= ShowDownloads;
            // The main window's tabs stay when it closes while others are open.
            foreach (var row in _tabRows.Values) row.Forget();
            _favorites.Forget();
            if (_followed is not null) _followed.PropertyChanged -= TabChanged;
        };
    }

    /// <summary>The views of one space: its name and the list of its tabs.</summary>
    [System.Diagnostics.CodeAnalysis.MemberNotNull(nameof(_spaceView), nameof(_spaceHeader), nameof(_spaceIcon), nameof(_spaceName), nameof(_profileName), nameof(_list), nameof(_leaving), nameof(_divider), nameof(_newTab), nameof(_split))]
    private void MakeSpace()
    {
        var window = _window;
        _spaceIcon = new Icon("bookmark.fill", 13, _theme.Ink(0.6));
        _spaceName = Views.Text("", 13, _theme.Ink(0.6), bold: true);
        _profileName = Views.Text("", 11, _theme.Ink(0.4));
        _spaceHeader = new PlainButton { Content = Views.Columns("auto,auto,auto", _spaceIcon.At(9), _spaceName.At(9), _profileName.At(8)), Height = 32, CornerRadius = new CornerRadius(10), Hover = _theme.Ink(0.05), HorizontalAlignment = HorizontalAlignment.Stretch };
        _spaceHeader.Click += (_, _) => Menus.Space(window, _browser.CurrentSpace).Show(_spaceHeader);
        _spaceHeader.RightTapped += (_, e) => { Menus.Space(window, _browser.CurrentSpace).Show(_spaceHeader, e.GetPosition(_spaceHeader)); e.Handled = true; };

        var line = new Border { Height = 1, Background = _theme.Ink(0.1), VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(8, 0, 8, 0) };
        var clear = new PlainButton { Content = Views.Text("Clear", 11.5, _theme.Ink(0.55), bold: true).At(7, 0, 7), Height = 18, CornerRadius = new CornerRadius(6), Hover = _theme.Ink(0.1), Visibility = Visibility.Collapsed };
        clear.Click += (_, _) => _browser.ClearTabs(_browser.CurrentSpace);
        Views.Help(clear, "Close the open tabs in this space");
        _divider = Views.Columns("*,auto", line, clear);
        _divider.Height = 20;
        _divider.Background = Theme.Clear;
        _divider.PointerEntered += (_, _) => clear.Visibility = _browser.CurrentSpace.Tabs.Count > 1 ? Visibility.Visible : Visibility.Collapsed;
        _divider.PointerExited += (_, _) => clear.Visibility = Visibility.Collapsed;

        _newTab = new PlainButton { Content = Views.Row(11, new Icon("plus", 15, _theme.Ink(0.6)), Views.Text("New Tab", 13.5, _theme.Ink(0.6))).At(left: 10), Height = 36, CornerRadius = new CornerRadius(10), Hover = _theme.Ink(0.07), HorizontalAlignment = HorizontalAlignment.Stretch };
        _newTab.Click += (_, _) => window.Run("newTab");

        _split = new SplitRow(_theme);
        _list = new StackPanel { Spacing = 2 };
        _leaving = new Canvas { IsHitTestVisible = false };
        var scroll = new ScrollViewer { Content = new Grid { Children = { _leaving, _list } }, VerticalScrollBarVisibility = ScrollBarVisibility.Auto, HorizontalScrollMode = ScrollMode.Disabled, Margin = new Thickness(0, 2, 0, 0), Padding = new Thickness(8, 0, 8, 0), Background = Theme.Clear };
        scroll.RightTapped += (_, e) => { if (!e.Handled) { Menus.Empty(window).Show(scroll, e.GetPosition(scroll)); e.Handled = true; } };
        _spaceView = Views.Rows("auto,*", _spaceHeader.At(8, 0, 8), scroll);
        _pager.Children.Add(_spaceView);
    }

    /// <summary>Puts a space's views in place of the last one's, which leave to the side.</summary>
    private void TurnTo(Space space)
    {
        var last = _shown;
        _shown = space;
        if (last is null || last == space) return;
        var (old, width) = (_spaceView, (float)_pager.ActualWidth);
        var from = _browser.Spaces.IndexOf(last);
        var way = from >= 0 && _browser.Spaces.IndexOf(space) < from ? -1 : 1;
        foreach (var gone in _pager.Children.Where(c => c != old).ToList()) _pager.Children.Remove(gone);
        // The rows go with it: a tab that's in both (moved along) gets a new one.
        foreach (var row in _tabRows.Values) row.Forget();
        _tabRows.Clear();
        _folderRows.Clear();
        MakeSpace();
        if (width == 0 || Motion.IsReduced) { _pager.Children.Remove(old); return; }
        old.IsHitTestVisible = false;
        // From where the fingers left it, if a swipe did this.
        var moved = way == Math.Sign(_swipe) ? (float)_swipe : 0;
        _swipe = 0;
        Motion.Slide(old, new(-moved, 0), new(-way * width, 0), 0.42, 0.88, done: () => _pager.Children.Remove(old));
        Motion.Slide(_spaceView, new(way * width - moved, 0), new(0), 0.42, 0.88);
    }

    // Swiping between spaces

    /// <summary>How far to the next space two fingers on the touchpad have pulled, as they do on the Mac.</summary>
    private double _swipe;
    private DateTime _swiped;
    /// <summary>What's beside this space while it's pulled, and which way.</summary>
    private FrameworkElement? _beside;
    private int _besideWay;
    /// <summary>Windows doesn't say when fingers lift, only that nothing more comes.</summary>
    private readonly DispatcherTimer _swipeEnd = new() { Interval = TimeSpan.FromMilliseconds(110) };

    public void Swipe(double delta)
    {
        // What's left of the push that got here isn't the next one.
        if (_browser.IsPrivate || _browser.Spaces.Count < 2 || DateTime.UtcNow - _swiped < TimeSpan.FromMilliseconds(420)) return;
        var width = _pager.ActualWidth;
        if (width == 0) return;
        _swipe = Math.Clamp(_swipe + delta, -width, width);
        var way = Math.Sign(_swipe);
        var next = way == 0 ? null : _browser.Spaces.ElementAtOrDefault(_browser.CurrentIndex + way);
        if (Motion.IsReduced) { if (Math.Abs(_swipe) >= 120) EndSwipe(); return; }
        if (_besideWay != way || _beside is null && next is not null)
        {
            if (_beside is not null) _pager.Children.Remove(_beside);
            (_beside, _besideWay) = (next is null ? null : Preview(next), way);
            if (_beside is not null) _pager.Children.Add(_beside);
        }
        // Past the last space it gives a little.
        if (next is null) _swipe = Math.Clamp(_swipe, -width * 0.6, width * 0.6);
        var x = (float)(next is null ? _swipe * 0.25 : _swipe);
        Motion.Put(_spaceView, new(-x, 0));
        if (_beside is { } beside) Motion.Put(beside, new((float)(way * width) - x, 0));
        _swipeEnd.Stop();
        if (next is not null && Math.Abs(_swipe) >= width) EndSwipe(); else _swipeEnd.Start();
    }

    private void EndSwipe()
    {
        _swipeEnd.Stop();
        var (way, width, beside, x) = (Math.Sign(_swipe), (float)_pager.ActualWidth, _beside, (float)_swipe);
        (_beside, _besideWay) = (null, 0);
        if (way != 0 && _browser.Spaces.ElementAtOrDefault(_browser.CurrentIndex + way) is not null && Math.Abs(_swipe) > Math.Min(100, width * 0.4))
        {
            _swiped = DateTime.UtcNow;
            _browser.SwitchSpaceBy(way);
            App.WhenIdle(() => _swipe = 0);
            return;
        }
        _swipe = 0;
        Motion.Slide(_spaceView, new(beside is null ? -x * 0.25f : -x, 0), new(0), 0.3, 0.86);
        if (beside is not null) Motion.Slide(beside, new(way * width - x, 0), new(way * width, 0), 0.3, 0.86, done: () => _pager.Children.Remove(beside));
    }

    /// <summary>A space as it's about to be, to look at while it comes in: its rows only become real ones when it's there.</summary>
    private Grid Preview(Space space)
    {
        var tabs = App.Settings.Current.Tabs;
        double height = tabs.CompactRows ? 30 : 36;
        var list = new StackPanel { Spacing = 2, Margin = new Thickness(8, 0, 8, 0) };
        void Add(FrameworkElement icon, string title, int depth, bool chosen = false, bool bold = false) => list.Children.Add(new Border
        {
            Height = height, CornerRadius = new CornerRadius(10), Padding = new Thickness(10 + depth * 14, 0, 6, 0), Background = chosen ? _theme.Ink(0.13) : null,
            Child = Views.Columns("16,*", icon, Views.Text(title, 13.5, _theme.Ink(0.85), bold: bold).At(left: 10)),
        });
        void Items(IEnumerable<PinnedItem> items, int depth)
        {
            foreach (var item in items)
            {
                if (list.Children.Count > 40) return;
                if (item is Tab tab)
                {
                    var icon = new SiteIcon(_theme, 16);
                    icon.Show(tab.FaviconUrl, tab.Url);
                    Add(icon, tab.DisplayTitle, depth, tab.Id == space.SelectedId);
                    continue;
                }
                var folder = (Folder)item;
                var color = Look.FolderColors.FirstOrDefault(c => c.Name == folder.Color);
                var picture = new FolderIcon(_theme, 16);
                picture.Show(folder.IsOpen, color.Name is null ? null : color.Color, folder.Icon);
                Add(picture, folder.Name, depth, bold: true);
                if (folder.IsOpen) Items(folder.Items, depth + 1);
            }
        }
        if (!tabs.UnifiedTabArea)
        {
            Items(space.Pinned, 0);
            list.Children.Add(new Border { Height = 20, Child = new Border { Height = 1, Background = _theme.Ink(0.1), VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(8, 0, 8, 0) } });
        }
        Add(new Icon("plus", 15, _theme.Ink(0.6)), "New Tab", 0);
        Items(space.TabItems, 0);
        var name = Views.Columns("auto,auto", new Icon(space.Icon, 13, _theme.Ink(0.6)).At(9), Views.Text(space.Name, 13, _theme.Ink(0.6), bold: true).At(9));
        name.Height = 32;
        var view = Views.Rows("auto,*", name.At(8, 0, 8), list.At(8, 2, 8));
        view.IsHitTestVisible = false;
        return view;
    }

    /// <summary>Puts rows in the list, and lets the ones that stay slide to their new places: a folder opens, a tab closes.</summary>
    private void Arrange(List<UIElement> rows)
    {
        if (_list.Children.SequenceEqual(rows)) return;
        var isMoving = !Motion.IsReduced && _list.Children.Count > 0 && _list.ActualHeight > 0;
        var before = isMoving ? _list.Children.ToDictionary(row => row, row => row.ActualOffset.Y) : [];
        for (var i = 0; i < rows.Count; i++)
        {
            if (i < _list.Children.Count && _list.Children[i] == rows[i]) continue;
            _list.Children.Remove(rows[i]);
            _list.Children.Insert(i, rows[i]);
        }
        while (_list.Children.Count > rows.Count) _list.Children.RemoveAt(_list.Children.Count - 1);
        if (!isMoving) return;

        foreach (var (row, y) in before)
        {
            if (rows.Contains(row) || row is not FrameworkElement gone) continue;
            gone.Width = _list.ActualWidth;
            Canvas.SetTop(gone, y);
            _leaving.Children.Add(gone);
            var layer = _leaving;
            Motion.Slide(gone, new(0), new(0, -8), 0.2, 1, (1, 0), () => layer.Children.Remove(gone));
        }
        _list.UpdateLayout();
        foreach (var row in rows.OfType<FrameworkElement>())
        {
            if (!before.TryGetValue(row, out var y)) Motion.Slide(row, new(0, -10), new(0), 0.3, 0.82, (0, 1));
            else if (Math.Abs(y - row.ActualOffset.Y) > 0.5) Motion.Slide(row, new(0, y - row.ActualOffset.Y), new(0), 0.3, 0.82);
        }
    }

    private Space? _shown;

    public MediaCard Media { get; }
    public void OpenPageMenu() => _url.OpenMenu();
    public IEnumerable<FrameworkElement> TopButtons => [_menu, _toggle, _back, _forward, _reload];

    public FrameworkElement DownloadsButton => _downloads;
    private void ShowDownloads() => ((Icon)_downloads.Content).Brush = App.Downloads.IsBusy ? _theme.Accent() : _theme.Ink(0.7);

    // Drawing

    /// <summary>The media card is under the list, or as glass over the end of it, which then scrolls past it.</summary>
    private void PlaceMedia()
    {
        var isGlass = App.Settings.Current.Mods.MediaPlayerGlass;
        SetRow(Media, isGlass ? 4 : 5);
        var room = isGlass && Media.Visibility == Visibility.Visible ? Media.ActualHeight + 8 : 0;
        if (_list.Margin.Bottom != room) _list.Margin = new Thickness(0, 0, 0, room);
    }

    public void Refresh()
    {
        Media.Refresh();
        PlaceMedia();
        var space = _browser.CurrentSpace;
        TurnTo(space);
        (_spaceIcon.Symbol, _spaceName.Text) = (_browser.IsPrivate ? "eyeglasses" : space.Icon, _browser.IsPrivate ? "Incognito" : space.Name);
        _profileName.Text = _browser.Profiles.Count > 1 ? _browser.CurrentProfile.Name : "";
        Views.Help(_toggle, App.Shortcuts.Help("toggleSidebar", _browser.SidebarVisible ? "Hide Sidebar" : "Show Sidebar"));
        Views.Help(_back, App.Shortcuts.Help("back"));
        Views.Help(_forward, App.Shortcuts.Help("forward"));
        Views.Help(_newTab, App.Shortcuts.Help("newTab"));
        Views.Help(_downloads, "Downloads");

        Follow(_browser.SelectedTab);
        _url.Refresh();
        _favorites.Refresh();

        var rows = new List<UIElement>();
        HashSet<Guid> used = [];
        var split = space.Split;
        _split.Children.Clear();
        TabRow Row(Tab tab, int depth, bool isHalf = false)
        {
            if (!_tabRows.TryGetValue(tab.Id, out var row) || row.Tab != tab) _tabRows[tab.Id] = row = new TabRow(_window, tab);
            row.Refresh(_browser.SelectedTab == tab, _browser.VisibleTabs.Contains(tab), depth, isHalf);
            used.Add(tab.Id);
            return row;
        }
        void AddItems(IReadOnlyList<PinnedItem> items, int depth)
        {
            // A split's tabs share a row, where the first of them is, when they're all in the same list.
            var halves = split?.Tabs.Select(id => items.OfType<Tab>().FirstOrDefault(t => t.Id == id)).OfType<Tab>().ToList() ?? [];
            if (halves.Count < 2 || halves.Count != split!.Tabs.Count) halves = [];
            var hasRow = false;
            foreach (var item in items)
            {
                if (item is Tab tab && halves.Contains(tab))
                {
                    // (`Parent` says nothing while the sidebar isn't in the window.)
                    if (!hasRow) { foreach (var half in halves) if (_tabRows.TryGetValue(half.Id, out var row)) _list.Children.Remove(row); _split.Show([.. halves.Select(t => Row(t, 0, isHalf: true))], depth, halves.Contains(_browser.SelectedTab!)); rows.Add(_split); }
                    hasRow = true;
                }
                else AddItem(item, depth);
            }
        }
        void AddItem(PinnedItem item, int depth)
        {
            if (item is Tab tab) { rows.Add(Row(tab, depth)); return; }
            var folder = (Folder)item;
            if (!_folderRows.TryGetValue(folder.Id, out var row) || row.Folder != folder) _folderRows[folder.Id] = row = new FolderRow(_window, folder);
            row.Refresh(depth);
            used.Add(folder.Id);
            rows.Add(row);
            if (folder.IsOpen) AddItems(folder.Items, depth + 1);
            // The page showing stays in sight in a closed folder.
            else foreach (var shown in folder.AllTabs.Where(_browser.VisibleTabs.Contains)) rows.Add(Row(shown, depth + 1));
        }
        if (!App.Settings.Current.Tabs.UnifiedTabArea)
        {
            AddItems(space.Pinned, 0);
            rows.Add(_divider);
        }
        rows.Add(_newTab);
        AddItems(space.TabItems, 0);

        Arrange(rows);
        foreach (var id in _tabRows.Keys.Where(id => !used.Contains(id)).ToList()) { _tabRows[id].Forget(); _tabRows.Remove(id); }
        foreach (var id in _folderRows.Keys.Where(id => !used.Contains(id)).ToList()) _folderRows.Remove(id);

        _spaces.Children.Clear();
        if (!_browser.IsPrivate)
            for (var i = 0; i < _browser.Spaces.Count; i++)
            {
                var (index, other) = (i, _browser.Spaces[i]);
                var button = Views.IconButton(_theme, other.Icon, other.Name + (App.Shortcuts.Keys($"space{i + 1}") is { } keys && i < 9 ? $" ({keys})" : ""), () => _browser.SwitchSpace(index), 28, 14, index == _browser.CurrentIndex ? 1 : 0.4);
                button.RightTapped += (_, e) => { Menus.Space(_window, other).Show(button, e.GetPosition(button)); e.Handled = true; };
                _spaces.Children.Add(button);
            }
    }

    private void Follow(Tab? tab)
    {
        if (_followed != tab)
        {
            if (_followed is not null) _followed.PropertyChanged -= TabChanged;
            _followed = tab;
            if (tab is not null) tab.PropertyChanged += TabChanged;
        }
        ShowNavigation();
    }

    private void TabChanged(object? sender, System.ComponentModel.PropertyChangedEventArgs e)
    {
        if (e.PropertyName is nameof(Tab.CanGoBack) or nameof(Tab.CanGoForward) or nameof(Tab.IsLoading)) ShowNavigation();
        if (e.PropertyName is nameof(Tab.Url) or nameof(Tab.Title)) _url.Refresh();
    }

    private void ShowNavigation()
    {
        var tab = _followed;
        void Set(PlainButton button, bool on) { button.IsEnabled = on; ((Icon)button.Content).Brush = _theme.Ink(on ? 0.7 : 0.25); }
        Set(_back, tab?.CanGoBack == true);
        Set(_forward, tab?.CanGoForward == true);
        Set(_reload, tab is { IsBlank: false });
        ((Icon)_reload.Content).Symbol = tab?.IsLoading == true ? "xmark" : "arrow.clockwise";
        Views.Help(_reload, tab?.IsLoading == true ? "Stop" : App.Shortcuts.Help("reload"));
    }

    public void Rename(Tab tab) { if (_tabRows.TryGetValue(tab.Id, out var row)) row.StartRename(); }
    public void Rename(Folder folder) { if (_folderRows.TryGetValue(folder.Id, out var row)) row.StartRename(); }

    // Dragging

    /// <summary>Where something dropped at a point of the window would go. `item` is null for files and links.</summary>
    public Spot? SpotAt(PinnedItem? item, Point at)
    {
        var space = _browser.CurrentSpace;
        var side = _window.FrameOf(this);
        var unified = App.Settings.Current.Tabs.UnifiedTabArea;
        Rect Line(double y, double indent = 0) => new(side.X + 8 + indent, y - 1, Math.Max(0, side.Width - 24 - indent), 2);

        if (item is not Folder && _favorites.Place(new(at.X - side.X, at.Y - side.Y), this, out var index, out var tile))
            return new Spot(tile is { } t ? new(t.X + side.X, t.Y + side.Y, t.Width, t.Height) : Line(side.Y + 84), true, Section.Favorites, null, index);
        if (at.Y > _window.FrameOf(_pager).Bottom) return null;

        foreach (var child in _list.Children.OfType<FrameworkElement>())
        {
            if (child is not (FolderRow or TabRow or SplitRow)) continue;
            var frame = _window.FrameOf(child);
            if (at.Y < frame.Top - 1 || at.Y >= frame.Bottom + 1) continue;
            var part = (at.Y - frame.Top) / frame.Height;
            if (child is FolderRow { Folder: var folder } folderRow)
            {
                if (folder == item || item is Folder dragged && dragged.AllFolders.Contains(folder)) return null;
                if (part is > 0.25 and < 0.75 || part >= 0.75 && folder.IsOpen)
                    return new Spot(frame, false, space.IsTabFolder(folder) ? Section.Tabs : Section.Pinned, folder, folder.IsOpen ? 0 : int.MaxValue) { Opens = folder.IsOpen ? null : folder };
                return Beside(folder, part > 0.5, frame, folderRow.Indent);
            }
            if (child is SplitRow split)
            {
                if (split.Rows.Any(r => r.Tab == item)) return null;
                var inOrder = split.Rows.Select(r => r.Tab).OrderBy(t => space.Find(t)?.Index).ToList();
                return Beside(part > 0.5 ? inOrder[^1] : inOrder[0], part > 0.5, frame, split.Margin.Left);
            }
            var row = (TabRow)child;
            if (row.Tab == item) return null;
            if (part is > 0.3 and < 0.7 && item is Tab tab && _browser.CanPair(tab, row.Tab)) return new Spot(frame, false) { Beside = row.Tab };
            return Beside(row.Tab, part > 0.5, frame, row.Indent);
        }
        var add = _window.FrameOf(_newTab);
        if (!unified && at.Y < _window.FrameOf(_divider).Bottom) return new Spot(Line(_window.FrameOf(_divider).Top), true, Section.Pinned);
        if (item is Folder && !unified) return null;
        return at.Y < add.Bottom ? new Spot(Line(add.Bottom + 1), true, Section.Tabs, null, 0)
            : new Spot(Line(_window.FrameOf((FrameworkElement)_list.Children[^1]).Bottom + 1), true, Section.Tabs);

        Spot? Beside(PinnedItem target, bool isBelow, Rect frame, double indent)
        {
            if (space.Find(target) is not var (list, place, folder)) return null;
            var section = list == space.TabItems || folder is not null && space.IsTabFolder(folder) ? Section.Tabs : Section.Pinned;
            if (item is Folder moved && (section == Section.Tabs && !unified || folder is not null && (folder == moved || moved.AllFolders.Contains(folder)))) return null;
            return new Spot(Line(isBelow ? frame.Bottom + 1 : frame.Top - 1, indent), true, section, folder, isBelow ? place + 1 : place);
        }
    }
}

/// <summary>The tabs of a split, side by side in one row.</summary>
public sealed partial class SplitRow : Grid
{
    private readonly Theme _theme;
    public List<TabRow> Rows { get; private set; } = [];

    public SplitRow(Theme theme)
    {
        _theme = theme;
        CornerRadius = new CornerRadius(10);
        BorderThickness = new Thickness(0.5);
        BorderBrush = theme.Ink(0.06);
    }

    public void Show(List<TabRow> rows, int depth, bool showing)
    {
        Rows = rows;
        Margin = new Thickness(depth * 14, 0, 0, 0);
        Background = _theme.Ink(showing ? 0.08 : 0.04);
        Children.Clear();
        ColumnDefinitions.Clear();
        for (var i = 0; i < rows.Count; i++)
        {
            ColumnDefinitions.Add(new ColumnDefinition());
            SetColumn(rows[i], i);
            Children.Add(rows[i]);
            if (i == 0) continue;
            var line = new Border { Width = 1, Height = 16, Background = _theme.Ink(0.14), HorizontalAlignment = HorizontalAlignment.Left };
            SetColumn(line, i);
            Children.Add(line);
        }
    }
}

public sealed partial class TabRow : DragRow
{
    public Tab Tab { get; }
    private readonly MainWindow _window;
    private readonly Theme _theme;
    private readonly SiteIcon _icon;
    private readonly ProgressRing _loading;
    private readonly TextBlock _title;
    private readonly Grid _titleHolder = new();
    private readonly PlainButton _sound, _capture, _close;
    private bool _isSelected;
    public override PinnedItem Item => Tab;

    public TabRow(MainWindow window, Tab tab) : base(window)
    {
        (_window, _theme, Tab) = (window, window.Theme, tab);
        _icon = new SiteIcon(_theme, 16);
        _loading = new ProgressRing { Width = 15, Height = 15, MinWidth = 0, MinHeight = 0, IsActive = false, Foreground = _theme.Ink(0.7), VerticalAlignment = VerticalAlignment.Center };
        _title = Views.Text("", 13.5, _theme.Ink(0.85));
        _titleHolder.Children.Add(_title);
        _sound = Views.IconButton(_theme, "speaker.wave.2", "Mute Tab", () => { (tab.Page as Page)?.SetMuted(!tab.IsMuted); }, 22, 13);
        _close = Views.IconButton(_theme, "xmark", "Close Tab", CloseIt, 22, 11);
        _capture = Menus.CaptureButton(window, tab, 22);
        Content = Views.Columns("16,*,auto,auto,auto", new Grid { Children = { _icon, _loading } }, _titleHolder.At(left: 10), _sound, _capture, _close);
        CornerRadius = new CornerRadius(10);
        tab.PropertyChanged += Changed;
        OverChanged += ShowButtons;
        RightTapped += (_, e) => { Menus.Tab(window, tab).Show(this, e.GetPosition(this)); e.Handled = true; };
        DoubleTapped += (_, e) => { StartRename(); e.Handled = true; };
    }

    public void Forget() => Tab.PropertyChanged -= Changed;

    private void CloseIt() => _window.Browser.Close(Tab);
    protected override void Chosen() => _window.Browser.Click(Tab, Views.IsCtrlDown, Views.IsShiftDown);
    protected override void MiddleClicked() => CloseIt();

    public void StartRename() => Edit(_titleHolder, _theme, Tab.DisplayTitle, text =>
    {
        if (text is null) return;
        Tab.CustomTitle = text == Tab.Title ? null : text;
        _window.Browser.Edited();
    });

    public void Refresh(bool selected, bool showing, int depth, bool isHalf)
    {
        _isSelected = selected;
        var isMarked = _window.Browser.IsMarked(Tab) && !selected;
        Indent = depth * 14;
        Height = App.Settings.Current.Tabs.CompactRows ? 30 : 36;
        BorderThickness = new Thickness(isMarked ? 1 : 0);
        BorderBrush = _theme.Accent(0.6);
        Padding = new Thickness((isHalf ? 9 : 10) + Indent - BorderThickness.Left, 0, 6 - BorderThickness.Left, 0);
        Rest = selected ? _theme.Ink(0.13) : isMarked ? _theme.Ink(0.12) : showing && !isHalf ? _theme.Ink(0.06) : Theme.Clear;
        Hover = selected || isMarked ? _theme.Ink(0.15) : _theme.Ink(0.07);
        Draw();
    }

    private void Changed(object? sender, System.ComponentModel.PropertyChangedEventArgs e)
    {
        if (e.PropertyName is nameof(Tab.DisplayTitle) or nameof(Tab.FaviconUrl) or nameof(Tab.IsLoading) or nameof(Tab.IsPlaying) or nameof(Tab.IsMuted) or nameof(Tab.IsAwake) or nameof(Tab.HasLeftHome) or nameof(Tab.UsesCamera) or nameof(Tab.UsesMicrophone) or nameof(Tab.IsCapturePaused)) Draw();
    }

    private void Draw()
    {
        _title.Text = Tab.DisplayTitle;
        // A pinned tab that's asleep is dimmer: it's a place, not an open page.
        var isPlace = Tab.HomeUrl is not null && !Tab.IsAwake;
        _title.Foreground = _theme.Ink(_isSelected ? 1 : isPlace ? 0.6 : 0.85);
        _icon.Opacity = isPlace ? 0.75 : 1;
        _icon.Show(Tab.FaviconUrl, Tab.Url);
        _loading.IsActive = Tab.IsLoading;
        _icon.Visibility = Tab.IsLoading ? Visibility.Collapsed : Visibility.Visible;
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(this, Tab.DisplayTitle);
        ToolTipService.SetToolTip(this, Tab.IsBlank ? null : $"{Tab.DisplayTitle}\n{Addresses.DisplayHost(Tab.Url!)}");
        ((Icon)_sound.Content).Symbol = Tab.IsMuted ? "speaker.slash" : "speaker.wave.2";
        Views.Help(_sound, Tab.IsMuted ? "Unmute Tab" : "Mute Tab");
        ShowButtons();
    }

    private void ShowButtons()
    {
        _capture.Visibility = Tab.CapturesWith is null ? Visibility.Collapsed : Visibility.Visible;
        Menus.ShowCapture(_theme, _capture, Tab);
        _sound.Visibility = Tab.IsPlaying || Tab.IsMuted ? Visibility.Visible : Visibility.Collapsed;
        _close.Visibility = (IsOver || App.Settings.Current.Tabs.AlwaysShowCloseButton) && (Tab.HomeUrl is null || Tab.IsAwake) ? Visibility.Visible : Visibility.Collapsed;
        ((Icon)_close.Content).Symbol = Tab.HomeUrl is null ? "xmark" : "minus";
        Views.Help(_close, Tab.HomeUrl is null ? App.Shortcuts.Help("closeTab") : "Close, and keep it pinned");
    }
}

public sealed partial class FolderRow : DragRow
{
    public Folder Folder { get; }
    private readonly MainWindow _window;
    private readonly Theme _theme;
    private readonly FolderIcon _icon;
    private readonly TextBlock _name, _count;
    private readonly Grid _nameHolder = new();
    public override PinnedItem Item => Folder;

    public FolderRow(MainWindow window, Folder folder) : base(window)
    {
        (_window, _theme, Folder) = (window, window.Theme, folder);
        _icon = new FolderIcon(_theme, 16);
        _name = Views.Text("", 13.5, _theme.Ink(0.85), bold: true);
        _nameHolder.Children.Add(_name);
        _count = Views.Text("", 11, _theme.Ink(0.4), bold: true);
        Content = Views.Columns("16,*,auto", _icon, _nameHolder.At(left: 10), _count.At(right: 6));
        CornerRadius = new CornerRadius(10);
        Hover = _theme.Ink(0.07);
        RightTapped += (_, e) => { Menus.Folder(window, folder, this).Show(this, e.GetPosition(this)); e.Handled = true; };
    }

    protected override void Chosen() { Folder.IsOpen = !Folder.IsOpen; _window.Browser.Edited(); }

    public void StartRename() => Edit(_nameHolder, _theme, Folder.Name, text =>
    {
        if (string.IsNullOrWhiteSpace(text)) return;
        Folder.Name = text.Trim();
        _window.Browser.Edited();
    });

    public void Refresh(int depth)
    {
        Indent = depth * 14;
        Height = App.Settings.Current.Tabs.CompactRows ? 30 : 36;
        Padding = new Thickness(10 + Indent, 0, 6, 0);
        var color = Look.FolderColors.FirstOrDefault(c => c.Name == Folder.Color);
        _icon.Show(Folder.IsOpen, color.Name is null ? null : color.Color, Folder.Icon);
        _name.Text = Folder.Name;
        _count.Text = Folder.IsOpen ? "" : Folder.AllTabs.Count().ToString();
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(this, $"{Folder.Name}, folder");
    }
}

/// <summary>A profile's favourites, as tiles in rows of three.</summary>
public sealed partial class FavoritesGrid : Grid
{
    private const int Columns = 3;
    private const double Gap = 6, TileHeight = 44;
    private readonly MainWindow _window;
    private readonly Dictionary<Guid, FavoriteTile> _tiles = [];

    public FavoritesGrid(MainWindow window)
    {
        _window = window;
        ColumnSpacing = RowSpacing = Gap;
        for (var i = 0; i < Columns; i++) ColumnDefinitions.Add(new ColumnDefinition());
    }

    public void Refresh()
    {
        var tabs = _window.Browser.CurrentProfile.Favorites;
        Visibility = tabs.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
        var rows = (tabs.Count + Columns - 1) / Columns;
        while (RowDefinitions.Count < rows) RowDefinitions.Add(new RowDefinition { Height = new GridLength(TileHeight) });
        while (RowDefinitions.Count > rows) RowDefinitions.RemoveAt(RowDefinitions.Count - 1);
        Children.Clear();
        for (var i = 0; i < tabs.Count; i++)
        {
            var tab = tabs[i];
            if (!_tiles.TryGetValue(tab.Id, out var tile) || tile.Tab != tab) _tiles[tab.Id] = tile = new FavoriteTile(_window, tab);
            tile.Refresh(_window.Browser.SelectedTab == tab);
            SetRow(tile, i / Columns);
            SetColumn(tile, i % Columns);
            Children.Add(tile);
        }
        foreach (var id in _tiles.Keys.Where(id => tabs.All(t => t.Id != id)).ToList()) { _tiles[id].Forget(); _tiles.Remove(id); }
    }

    public void Forget() { foreach (var tile in _tiles.Values) tile.Forget(); }

    /// <summary>The place a tab dropped at a point of the sidebar would take. With no favourites yet, just above the space's name.</summary>
    public bool Place(Point at, Sidebar sidebar, out int index, out Rect? line)
    {
        (index, line) = (0, null);
        if (Visibility == Visibility.Collapsed) return at.Y is > 76 and < 92;
        var frame = TransformToVisual(sidebar).TransformBounds(new Rect(0, 0, ActualWidth, ActualHeight));
        if (at.Y < frame.Top - 4 || at.Y > frame.Bottom + 6) return false;
        var column = (int)Math.Clamp(Math.Round((at.X - frame.X) / (frame.Width / Columns)), 0, Columns);
        var row = Math.Max(0, (int)((at.Y - frame.Top) / (TileHeight + Gap)));
        index = row * Columns + column;
        line = new(frame.X + column * (frame.Width + Gap) / Columns - Gap / 2 - 1, frame.Y + row * (TileHeight + Gap) + 4, 2, TileHeight - 8);
        return true;
    }
}

public sealed partial class FavoriteTile : DragRow
{
    public Tab Tab { get; }
    private readonly MainWindow _window;
    private readonly SiteIcon _icon;
    private readonly ProgressRing _loading;
    public override PinnedItem Item => Tab;

    public FavoriteTile(MainWindow window, Tab tab) : base(window)
    {
        (_window, Tab) = (window, tab);
        _icon = new SiteIcon(window.Theme, 18) { HorizontalAlignment = HorizontalAlignment.Center };
        _loading = new ProgressRing { Width = 16, Height = 16, MinWidth = 0, MinHeight = 0, IsActive = false, Foreground = window.Theme.Ink(0.7) };
        Content = new Grid { Children = { _icon, _loading } };
        VerticalAlignment = VerticalAlignment.Stretch;
        CornerRadius = new CornerRadius(12);
        BorderThickness = new Thickness(1.5);
        tab.PropertyChanged += Changed;
        RightTapped += (_, e) => { Menus.Tab(window, tab).Show(this, e.GetPosition(this)); e.Handled = true; };
    }

    public void Forget() => Tab.PropertyChanged -= Changed;
    protected override void Chosen() => _window.Browser.Select(Tab);
    protected override void MiddleClicked() => _window.Browser.Close(Tab);

    public void Refresh(bool selected)
    {
        var theme = _window.Theme;
        Rest = selected ? theme.Accent(0.22) : theme.Ink(0.08);
        Hover = selected ? theme.Accent(0.28) : theme.Ink(0.13);
        BorderBrush = selected ? theme.Accent(0.8) : Theme.Clear;
        Draw();
    }

    private void Changed(object? sender, System.ComponentModel.PropertyChangedEventArgs e)
    {
        if (e.PropertyName is nameof(Tab.DisplayTitle) or nameof(Tab.FaviconUrl) or nameof(Tab.IsLoading) or nameof(Tab.IsAwake)) Draw();
    }

    private void Draw()
    {
        _icon.Show(Tab.FaviconUrl, Tab.HomeUrl ?? Tab.Url);
        _icon.Opacity = Tab.IsAwake ? 1 : 0.75;
        _loading.IsActive = Tab.IsLoading;
        _icon.Visibility = Tab.IsLoading ? Visibility.Collapsed : Visibility.Visible;
        Views.Help(this, Tab.DisplayTitle);
    }
}

/// <summary>The address of the page showing. A click opens the command bar to change it.</summary>
public sealed partial class UrlPill : PlainButton
{
    private readonly MainWindow _window;
    private readonly TextBlock _text;
    private readonly PlainButton _copy;
    private readonly Icon _warning;
    private readonly StackPanel _extensions = new() { Orientation = Orientation.Horizontal };
    private readonly PlainButton _page;
    private string _shownExtensions = "";

    public UrlPill(MainWindow window)
    {
        _window = window;
        var theme = window.Theme;
        _text = Views.Text("", 13.5, theme.Ink());
        _warning = new Icon("lock.open", 13, theme.Fixed(new(245, 143, 56)));
        _copy = Views.IconButton(theme, "link", "Copy Link", () => window.Run("copyLink"), 26, 14);
        _page = Views.IconButton(theme, "slider.horizontal.3", "Page Menu", OpenMenu, 26, 14);
        Content = Views.Columns("auto,*,auto,auto,auto", _warning.At(right: 6), _text.At(bottom: 1), _copy, _extensions, _page);
        App.Extensions.Changed += ShowExtensions;
        App.ExtensionHost.Changed += ShowExtensions;
        window.Closed += (_, _) => { App.Extensions.Changed -= ShowExtensions; App.ExtensionHost.Changed -= ShowExtensions; };
        Height = 36;
        Padding = new Thickness(12, 0, 5, 0);
        CornerRadius = new CornerRadius(11);
        Rest = theme.Ink(0.08);
        Hover = theme.Ink(0.12);
        HorizontalAlignment = HorizontalAlignment.Stretch;
        AllowFocusOnInteraction = false;
        Click += (_, _) => window.Run("openLocation");
        OverChanged += () => _copy.Visibility = IsOver && Addresses.IsWebPage(window.Browser.SelectedTab?.Url) ? Visibility.Visible : Visibility.Collapsed;
        RightTapped += (_, e) =>
        {
            Menus.Address(window).Show(this, e.GetPosition(this));
            e.Handled = true;
        };
        _copy.Visibility = Visibility.Collapsed;
        Views.Help(this, "Address");
    }

    /// <summary>In the sidebar it lines up with the address, which is hardly wider.</summary>
    public void OpenMenu() => SiteMenu.Show(_window, ActualWidth < 480 ? this : _page);

    /// <summary>The buttons of the pinned ones, then the page's menu, which has the others. In a store, the menu's button stands out.</summary>
    private void ShowExtensions()
    {
        var window = _window;
        var isOffered = ExtensionStores.Find(window.Browser.SelectedTab?.Url) is { } offered && App.Extensions.FromStore(offered.Source, offered.Id) is null;
        ((Icon)_page.Content).Brush = isOffered ? window.Theme.Accent() : window.Theme.Ink(0.7);
        Views.Help(_page, isOffered ? "Add This Extension to Tuff" : "Page Menu");
        var pinned = App.Extensions.Running(window.Browser).Where(r => r.Pinned == true).ToList();
        var shown = string.Join(" ", pinned.Select(r => ExtensionButtons.Stamp(window, r)));
        if (shown == _shownExtensions) return;
        _shownExtensions = shown;
        _extensions.Children.Clear();
        foreach (var record in pinned)
        {
            var button = Views.IconButton(window.Theme, "puzzlepiece.extension", ExtensionButtons.Title(window, record), () => { }, 26, 14);
            button.Content = ExtensionButtons.Face(window, record);
            button.Click += (_, _) => ExtensionPopup.Click(window, record, button);
            button.RightTapped += (_, e) =>
            {
                e.Handled = true;
                ExtensionButtons.Menu(window, record).Show(button, e.GetPosition(button));
            };
            _extensions.Children.Add(button);
        }
    }

    public void Refresh()
    {
        ShowExtensions();
        var tab = _window.Browser.SelectedTab;
        var url = tab?.Url;
        _text.Text = tab is null || tab.IsBlank ? "Search or enter address…" : Addresses.DisplayHost(url!);
        _text.Foreground = _window.Theme.Ink(tab is null || tab.IsBlank ? 0.45 : 0.9);
        var insecure = Uri.TryCreate(url, UriKind.Absolute, out var uri) && uri.Scheme == "http" && !uri.IsLoopback;
        _warning.Visibility = insecure ? Visibility.Visible : Visibility.Collapsed;
        Views.Help(this, insecure ? "Not secure: others on the network can see this page. Click to change the address." : url is null ? App.Shortcuts.Help("openLocation") : url);
    }
}
