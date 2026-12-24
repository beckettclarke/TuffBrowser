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
    private readonly Border _dropLine;
    private readonly Canvas _dropLayer = new() { IsHitTestVisible = false };
    private readonly Dictionary<Guid, TabRow> _tabRows = [];
    private readonly Dictionary<Guid, FolderRow> _folderRows = [];
    private Tab? _followed;

    public Sidebar(MainWindow window)
    {
        (_window, _browser, _theme) = (window, window.Browser, window.Theme);
        Padding = new Thickness(8, 0, 8, 6);
        Background = Theme.Clear;
        foreach (var height in new[] { "40", "auto", "auto", "auto", "*", "36" })
            RowDefinitions.Add(new RowDefinition { Height = height switch { "auto" => GridLength.Auto, "*" => new GridLength(1, GridUnitType.Star), _ => new GridLength(double.Parse(height)) } });

        _menu = Views.IconButton(_theme, "line.3.horizontal", "Menu", () => { });
        _menu.Click += (_, _) => AppMenu.Show(window, _menu);
        _toggle = Views.IconButton(_theme, "sidebar.left", "Hide Sidebar", () => window.Run("toggleSidebar"));
        _back = Views.IconButton(_theme, "arrow.left", "Back", () => window.Run("back"));
        _forward = Views.IconButton(_theme, "arrow.right", "Forward", () => window.Run("forward"));
        _reload = Views.IconButton(_theme, "arrow.clockwise", "Reload", () => window.Run(_browser.SelectedTab?.IsLoading == true ? "stop" : "reload"));
        var top = Views.Columns("auto,auto,*,auto,auto,auto", _menu, _toggle, new Border(), _back, _forward, _reload);
        top.VerticalAlignment = VerticalAlignment.Center;
        Children.Add(top);

        _url = new UrlPill(window);
        SetRow(_url, 1);
        Children.Add(_url);

        _favorites = new FavoritesGrid(window, this);
        SetRow(_favorites, 2);
        Children.Add(_favorites.At(top: 8));

        // The space showing, over the sidebar's whole width, so that another can push it out to the side.
        SetRow(_pager, 3);
        SetRowSpan(_pager, 2);
        Children.Add(_pager.At(-8, 8, -8, 0));
        var visual = Microsoft.UI.Xaml.Hosting.ElementCompositionPreview.GetElementVisual(_pager);
        visual.Clip = visual.Compositor.CreateInsetClip();
        MakeSpace();

        _dropLine = new Border { Height = 2, CornerRadius = new CornerRadius(1), Background = _theme.Accent(), Visibility = Visibility.Collapsed };
        _dropLayer.Children.Add(_dropLine);
        SetRowSpan(_dropLayer, 6);
        Children.Add(_dropLayer);

        _downloads = Views.IconButton(_theme, "arrow.down.to.line", "Downloads", () => DownloadsPopover.Show(window, DownloadsButton));
        var add = Views.IconButton(_theme, "plus", "New…", () => { });
        add.Click += (_, _) => new Menu(window).Command("newTab").Command("newFolder").Command("newSpace").Line().Command("newWindow").Command("newIncognito").Show(add);
        var bottom = Views.Columns("auto,*,auto", _downloads, _spaces, add);
        bottom.VerticalAlignment = VerticalAlignment.Bottom;
        SetRow(bottom, 5);
        Children.Add(bottom);

        // A swipe on a touchpad goes to the next space, as on the Mac.
        PointerWheelChanged += (_, e) =>
        {
            var wheel = e.GetCurrentPoint(this).Properties;
            if (!wheel.IsHorizontalMouseWheel) return;
            e.Handled = true;
            if (DateTime.UtcNow - _swiped < TimeSpan.FromMilliseconds(450)) return;
            _swipe += wheel.MouseWheelDelta;
            if (Math.Abs(_swipe) < 120) return;
            _browser.SwitchSpaceBy(Math.Sign(_swipe));
            (_swipe, _swiped) = (0, DateTime.UtcNow);
        };
        App.Downloads.Changed += ShowDownloads;
        window.Closed += (_, _) => App.Downloads.Changed -= ShowDownloads;
    }

    /// <summary>The views of one space: its name and the list of its tabs.</summary>
    [System.Diagnostics.CodeAnalysis.MemberNotNull(nameof(_spaceView), nameof(_spaceHeader), nameof(_spaceIcon), nameof(_spaceName), nameof(_profileName), nameof(_list), nameof(_leaving), nameof(_divider), nameof(_newTab))]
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
        Motion.Slide(old, new(0), new(-way * width, 0), 0.42, 0.88, done: () => _pager.Children.Remove(old));
        Motion.Slide(_spaceView, new(way * width, 0), new(0), 0.42, 0.88);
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
    private double _swipe;
    private DateTime _swiped;

    public void OpenPageMenu() => _url.OpenMenu();
    public IEnumerable<FrameworkElement> TopButtons => [_menu, _toggle, _back, _forward, _reload];

    public FrameworkElement DownloadsButton => _downloads;
    private void ShowDownloads() => ((Icon)_downloads.Content).Brush = App.Downloads.IsBusy ? _theme.Accent() : _theme.Ink(0.7);

    // Drawing

    public void Refresh()
    {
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
        void AddTab(Tab tab, int depth)
        {
            if (!_tabRows.TryGetValue(tab.Id, out var row) || row.Tab != tab) _tabRows[tab.Id] = row = new TabRow(_window, this, tab);
            row.Refresh(_browser.SelectedTab == tab, _browser.VisibleTabs.Contains(tab), depth);
            used.Add(tab.Id);
            rows.Add(row);
        }
        void AddItem(PinnedItem item, int depth)
        {
            if (item is Tab tab) { AddTab(tab, depth); return; }
            var folder = (Folder)item;
            if (!_folderRows.TryGetValue(folder.Id, out var row) || row.Folder != folder) _folderRows[folder.Id] = row = new FolderRow(_window, this, folder);
            row.Refresh(depth);
            used.Add(folder.Id);
            rows.Add(row);
            if (folder.IsOpen) foreach (var child in folder.Items) AddItem(child, depth + 1);
            // The page showing stays in sight in a closed folder.
            else if (folder.AllTabs.FirstOrDefault(t => t == _browser.SelectedTab) is { } shown) AddTab(shown, depth + 1);
        }
        foreach (var item in space.Pinned) AddItem(item, 0);
        rows.Add(_divider);
        rows.Add(_newTab);
        foreach (var tab in space.Tabs) AddTab(tab, 0);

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

    // Dragging rows

    private Border? _ghost;

    /// <summary>Follows the pointer with what's dragged and shows where it'd go. The answer runs when it's let go there.</summary>
    public Action? DragMoved(PinnedItem item, PointerRoutedEventArgs e, bool isDone)
    {
        var at = e.GetCurrentPoint(this).Position;
        if (_ghost is null)
        {
            _ghost = new Border { Background = _theme.Panel(), BorderBrush = _theme.Ink(0.2), BorderThickness = new Thickness(1), CornerRadius = new CornerRadius(10), Height = 34, MaxWidth = 220, Padding = new Thickness(12, 0, 12, 0), Opacity = 0.94,
                Child = Views.Text(item is Tab t ? t.DisplayTitle : ((Folder)item).Name, 13, _theme.Ink()) };
            _dropLayer.Children.Add(_ghost);
        }
        Canvas.SetLeft(_ghost, at.X + 10);
        Canvas.SetTop(_ghost, at.Y - 12);
        var drop = Landing(item, at);
        if (isDone) EndDrag();
        return drop;
    }

    public void EndDrag()
    {
        if (_ghost is not null) _dropLayer.Children.Remove(_ghost);
        _ghost = null;
        _dropLine.Visibility = Visibility.Collapsed;
        foreach (var row in _folderRows.Values) row.IsTarget = false;
    }

    private Rect Frame(FrameworkElement element) => element.TransformToVisual(this).TransformBounds(new Rect(0, 0, element.ActualWidth, element.ActualHeight));

    private void Line(double y, double left = 8)
    {
        _dropLine.Visibility = Visibility.Visible;
        _dropLine.Width = Math.Max(0, ActualWidth - left - 16);
        Canvas.SetLeft(_dropLine, left);
        Canvas.SetTop(_dropLine, y - 1);
    }

    private Action? Landing(PinnedItem item, Point at)
    {
        _dropLine.Visibility = Visibility.Collapsed;
        foreach (var row in _folderRows.Values) row.IsTarget = false;
        // Past the sidebar's edge: beside the page showing.
        if (at.X < -20 || at.X > ActualWidth + 20)
            return item is Tab beside && beside != _browser.SelectedTab && !beside.IsBlank ? () => _browser.SplitWith(beside) : null;
        var space = _browser.CurrentSpace;
        if (item is Tab favorite && _favorites.Place(at, this, out var index)) return () => _browser.Move(favorite, Section.Favorites, index);

        // The list holds places among a folder's or section's own items, counted before the move, as `Browser.Move` takes them.
        var divider = Frame(_divider);
        foreach (var child in _list.Children.OfType<FrameworkElement>())
        {
            var frame = Frame(child);
            if (at.Y < frame.Top - 1 || at.Y >= frame.Bottom + 1) continue;
            var below = at.Y > frame.Top + frame.Height / 2;
            if (child is FolderRow { Folder: var folder } folderRow)
            {
                if (folder == item) return null;
                var part = (at.Y - frame.Top) / frame.Height;
                if (part is > 0.25 and < 0.75 || below && folder.IsOpen)
                {
                    folderRow.IsTarget = true;
                    return () => Move(item, folder, folder.IsOpen ? 0 : int.MaxValue);
                }
                return Beside(folder, below, frame, folderRow.Indent);
            }
            if (child is TabRow { Tab: var tab } tabRow)
            {
                if (tab == item) return null;
                if (space.Tabs.IndexOf(tab) is var open && open >= 0)
                {
                    if (item is not Tab moved) return null;
                    Line(below ? frame.Bottom + 1 : frame.Top - 1);
                    return () => _browser.Move(moved, Section.Tabs, below ? open + 1 : open);
                }
                return Beside(tab, below, frame, tabRow.Indent);
            }
        }
        if (at.Y < divider.Bottom) { Line(divider.Top); return () => Move(item, null, int.MaxValue); }
        if (item is Tab last)
        {
            var isTop = at.Y < Frame(_newTab).Bottom;
            Line(isTop ? Frame(_newTab).Bottom + 1 : _list.Children.Count > 0 ? Frame((FrameworkElement)_list.Children[^1]).Bottom + 1 : divider.Bottom);
            return () => _browser.Move(last, Section.Tabs, isTop ? 0 : int.MaxValue);
        }
        return null;

        Action? Beside(PinnedItem target, bool isBelow, Rect frame, double indent)
        {
            var (folder, place) = Find(space.Pinned, null, target);
            if (place < 0) return null;
            Line(isBelow ? frame.Bottom + 1 : frame.Top - 1, 8 + indent);
            return () => Move(item, folder, isBelow ? place + 1 : place);
        }
    }

    private void Move(PinnedItem item, Folder? into, int index)
    {
        if (item is Tab tab) _browser.Move(tab, Section.Pinned, index, folder: into);
        else _browser.Move((Folder)item, index, into: into);
    }

    private static (Folder? Folder, int Index) Find(IReadOnlyList<PinnedItem> items, Folder? folder, PinnedItem target)
    {
        for (var i = 0; i < items.Count; i++)
        {
            if (items[i] == target) return (folder, i);
            if (items[i] is Folder inner && Find(inner.Items, inner, target) is { Index: >= 0 } found) return found;
        }
        return (null, -1);
    }
}

/// <summary>Lets a row be picked up: after a few points' movement the press becomes a drag, and its click doesn't count.</summary>
public abstract partial class DragRow : PlainButton
{
    protected Sidebar Sidebar { get; }
    private Point? _pressed;
    private bool _dragging;
    public double Indent { get; protected set; }
    protected abstract PinnedItem Dragged { get; }

    protected DragRow(Sidebar sidebar)
    {
        Sidebar = sidebar;
        AllowFocusOnInteraction = false;
        HorizontalAlignment = HorizontalAlignment.Stretch;
        Click += (_, _) => { if (_dragging) _dragging = false; else Chosen(); };
        AddHandler(PointerMovedEvent, new PointerEventHandler(Moved), true);
    }

    protected abstract void Chosen();
    protected virtual void MiddleClicked() { }

    protected override void OnPointerPressed(PointerRoutedEventArgs e)
    {
        var point = e.GetCurrentPoint(this);
        if (point.Properties.IsMiddleButtonPressed) { MiddleClicked(); e.Handled = true; return; }
        _dragging = false;
        if (point.Properties.IsLeftButtonPressed && e.Pointer.PointerDeviceType != Microsoft.UI.Input.PointerDeviceType.Touch) _pressed = point.Position;
        base.OnPointerPressed(e);
    }

    private void Moved(object sender, PointerRoutedEventArgs e)
    {
        if (_pressed is not { } from) return;
        var at = e.GetCurrentPoint(this).Position;
        if (!_dragging && Math.Abs(at.X - from.X) + Math.Abs(at.Y - from.Y) < 7) return;
        if (!_dragging) { _dragging = true; Opacity = 0.4; }
        Sidebar.DragMoved(Dragged, e, isDone: false);
    }

    protected override void OnPointerReleased(PointerRoutedEventArgs e)
    {
        var wasDragging = _dragging;
        _pressed = null;
        base.OnPointerReleased(e);  // This is where the click comes from.
        _dragging = false;
        if (!wasDragging) return;
        Opacity = 1;
        Sidebar.DragMoved(Dragged, e, isDone: true)?.Invoke();
    }

    protected override void OnPointerCaptureLost(PointerRoutedEventArgs e)
    {
        base.OnPointerCaptureLost(e);
        _pressed = null;
        if (!_dragging) return;
        Opacity = 1;
        Sidebar.EndDrag();
    }

    /// <summary>Puts a text field where the title is, until Enter, Esc or a click elsewhere.</summary>
    protected static void Edit(Grid title, Theme theme, string text, Action<string?> done)
    {
        if (title.Children.OfType<TextBox>().Any()) return;
        var box = Fields.Box(theme, "", 13.5, text);
        var label = title.Children[0];
        var ended = false;
        void End(bool keep)
        {
            if (ended) return;
            ended = true;
            title.Children.Remove(box);
            label.Visibility = Visibility.Visible;
            done(keep ? box.Text : null);
        }
        label.Visibility = Visibility.Collapsed;
        title.Children.Add(box);
        box.PreviewKeyDown += (_, e) =>
        {
            if (e.Key is not (Windows.System.VirtualKey.Enter or Windows.System.VirtualKey.Escape)) return;
            e.Handled = true;
            End(e.Key == Windows.System.VirtualKey.Enter);
        };
        box.LostFocus += (_, _) => End(true);
        box.Loaded += (_, _) => { box.Focus(FocusState.Programmatic); box.SelectAll(); };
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
    private readonly PlainButton _sound, _close;
    private bool _isSelected;
    protected override PinnedItem Dragged => Tab;

    public TabRow(MainWindow window, Sidebar sidebar, Tab tab) : base(sidebar)
    {
        (_window, _theme, Tab) = (window, window.Theme, tab);
        _icon = new SiteIcon(_theme, 16);
        _loading = new ProgressRing { Width = 15, Height = 15, MinWidth = 0, MinHeight = 0, IsActive = false, Foreground = _theme.Ink(0.7), VerticalAlignment = VerticalAlignment.Center };
        _title = Views.Text("", 13.5, _theme.Ink(0.85));
        _titleHolder.Children.Add(_title);
        _sound = Views.IconButton(_theme, "speaker.wave.2", "Mute Tab", () => { (tab.Page as Page)?.SetMuted(!tab.IsMuted); }, 22, 13);
        _close = Views.IconButton(_theme, "xmark", "Close Tab", CloseIt, 22, 11);
        Content = Views.Columns("16,*,auto,auto", new Grid { Children = { _icon, _loading } }, _titleHolder.At(left: 10), _sound, _close);
        CornerRadius = new CornerRadius(10);
        tab.PropertyChanged += Changed;
        OverChanged += ShowButtons;
        RightTapped += (_, e) => { Menus.Tab(window, tab).Show(this, e.GetPosition(this)); e.Handled = true; };
        DoubleTapped += (_, e) => { StartRename(); e.Handled = true; };
    }

    public void Forget() => Tab.PropertyChanged -= Changed;

    private void CloseIt() => _window.Browser.Close(Tab);
    protected override void Chosen() => _window.Browser.Select(Tab);
    protected override void MiddleClicked() => CloseIt();

    public void StartRename() => Edit(_titleHolder, _theme, Tab.DisplayTitle, text =>
    {
        if (text is null) return;
        Tab.CustomTitle = text == Tab.Title ? null : text;
        _window.Browser.Edited();
    });

    public void Refresh(bool selected, bool showing, int depth)
    {
        _isSelected = selected;
        Indent = depth * 14;
        Height = App.Settings.Current.Tabs.CompactRows ? 30 : 36;
        Padding = new Thickness(10 + Indent, 0, 6, 0);
        Rest = selected ? _theme.Ink(0.13) : showing ? _theme.Ink(0.06) : Theme.Clear;
        Hover = selected ? _theme.Ink(0.15) : _theme.Ink(0.07);
        Draw();
    }

    private void Changed(object? sender, System.ComponentModel.PropertyChangedEventArgs e)
    {
        if (e.PropertyName is nameof(Tab.DisplayTitle) or nameof(Tab.FaviconUrl) or nameof(Tab.IsLoading) or nameof(Tab.IsPlaying) or nameof(Tab.IsMuted) or nameof(Tab.IsAwake) or nameof(Tab.HasLeftHome)) Draw();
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
    protected override PinnedItem Dragged => Folder;

    public FolderRow(MainWindow window, Sidebar sidebar, Folder folder) : base(sidebar)
    {
        (_window, _theme, Folder) = (window, window.Theme, folder);
        _icon = new FolderIcon(_theme, 16);
        _name = Views.Text("", 13.5, _theme.Ink(0.85), bold: true);
        _nameHolder.Children.Add(_name);
        _count = Views.Text("", 11, _theme.Ink(0.4), bold: true);
        Content = Views.Columns("16,*,auto", _icon, _nameHolder.At(left: 10), _count.At(right: 6));
        CornerRadius = new CornerRadius(10);
        BorderThickness = new Thickness(1.5);
        BorderBrush = Theme.Clear;
        Hover = _theme.Ink(0.07);
        RightTapped += (_, e) => { Menus.Folder(window, folder, this).Show(this, e.GetPosition(this)); e.Handled = true; };
    }

    public bool IsTarget { set => (Rest, BorderBrush) = value ? (_theme.Accent(0.14), _theme.Accent(0.85)) : (Theme.Clear, Theme.Clear); }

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
        Padding = new Thickness(8.5 + Indent, 0, 4.5, 0);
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
    private readonly Sidebar _sidebar;
    private readonly Dictionary<Guid, FavoriteTile> _tiles = [];

    public FavoritesGrid(MainWindow window, Sidebar sidebar)
    {
        (_window, _sidebar) = (window, sidebar);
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
            if (!_tiles.TryGetValue(tab.Id, out var tile) || tile.Tab != tab) _tiles[tab.Id] = tile = new FavoriteTile(_window, _sidebar, tab);
            tile.Refresh(_window.Browser.SelectedTab == tab);
            SetRow(tile, i / Columns);
            SetColumn(tile, i % Columns);
            Children.Add(tile);
        }
        foreach (var id in _tiles.Keys.Where(id => tabs.All(t => t.Id != id)).ToList()) { _tiles[id].Forget(); _tiles.Remove(id); }
    }

    /// <summary>The place a tab dropped at a point of the sidebar would take. With no favourites yet, just above the space's name.</summary>
    public bool Place(Point at, Sidebar sidebar, out int index)
    {
        index = 0;
        if (Visibility == Visibility.Collapsed) return at.Y is > 76 and < 92;
        var frame = TransformToVisual(sidebar).TransformBounds(new Rect(0, 0, ActualWidth, ActualHeight));
        if (at.Y < frame.Top - 4 || at.Y > frame.Bottom + 6) return false;
        var column = (int)Math.Clamp(Math.Round((at.X - frame.X) / (frame.Width / Columns)), 0, Columns);
        index = Math.Max(0, (int)((at.Y - frame.Top) / (TileHeight + Gap))) * Columns + column;
        return true;
    }
}

public sealed partial class FavoriteTile : DragRow
{
    public Tab Tab { get; }
    private readonly MainWindow _window;
    private readonly SiteIcon _icon;
    private readonly ProgressRing _loading;
    protected override PinnedItem Dragged => Tab;

    public FavoriteTile(MainWindow window, Sidebar sidebar, Tab tab) : base(sidebar)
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
        window.Closed += (_, _) => App.Extensions.Changed -= ShowExtensions;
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
            new Menu(window).Command("copyLink").Command("copyMarkdown").Command("pasteAndGo").Line().Command("bookmark").Show(this, e.GetPosition(this));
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
        var all = App.Extensions.All.Where(r => r.Enabled && (!window.Browser.IsPrivate || r.AllowIncognito == true)).ToList();
        var isOffered = ExtensionStores.Find(window.Browser.SelectedTab?.Url) is { } offered && App.Extensions.Find(offered.Id) is null;
        ((Icon)_page.Content).Brush = isOffered ? window.Theme.Accent() : window.Theme.Ink(0.7);
        Views.Help(_page, isOffered ? "Add This Extension to Tuff" : "Page Menu");
        var pinned = all.Where(r => r.Pinned == true).ToList();
        var shown = string.Join(" ", pinned.Select(r => r.Id + r.Version));
        if (shown == _shownExtensions) return;
        _shownExtensions = shown;
        _extensions.Children.Clear();
        foreach (var record in pinned)
        {
            var button = Views.IconButton(window.Theme, "puzzlepiece.extension", record.Name, () => { }, 26, 14);
            if (App.Extensions.Icon(record) is { } icon) button.Content = new Image { Source = icon, Width = 16, Height = 16, HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center };
            button.Click += (_, _) => ExtensionPopup.Click(window, record, button);
            button.RightTapped += (_, e) =>
            {
                e.Handled = true;
                new Menu(window).Item("Unpin", "pin.slash", () => App.Extensions.SetPinned(record, false)).Command("extensions", "Manage Extensions…").Show(button, e.GetPosition(button));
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
