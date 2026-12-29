using Microsoft.UI;
using Microsoft.UI.Composition.SystemBackdrops;
using Microsoft.UI.Input;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Tuff.Model;
using Windows.Foundation;
using Windows.Graphics;

namespace Tuff;

/// <summary>A browser window: the sidebar (or tab strip), the pages, and what opens over them.</summary>
public sealed partial class MainWindow : Window
{
    public const double StripHeight = 36;

    public Browser Browser { get; }
    /// <summary>The app this window is, if it is one: no tabs, one page (`WebApps`).</summary>
    public WebApp? WebApp { get; }
    private readonly AppBar? _appBar;
    public Theme Theme { get; } = new();
    public PromptHost Prompts { get; }
    public nint Handle { get; }
    public Microsoft.UI.Xaml.Controls.Primitives.FlyoutBase? OpenMenu { get; set; }
    /// <summary>Set while Settings → Shortcuts waits for the user to press keys: gets them in place of the commands.</summary>
    public Action<string>? Recorder { get; set; }

    /// <summary>Web views that work without being seen. Behind everything, but in the window, or they wouldn't run.</summary>
    public Grid Backstage { get; } = new() { IsHitTestVisible = false, HorizontalAlignment = HorizontalAlignment.Left, VerticalAlignment = VerticalAlignment.Top };
    private readonly Grid _root = new(), _content = new(), _strip = new(), _drag = new();
    private readonly WindowSurface _surface = new();
    private readonly Border _peekPlate = new(), _edge = new();
    private readonly PageArea _pages;
    private readonly Sidebar _sidebar;
    private readonly TabStrip _tabs;
    private readonly CommandBar _bar;
    private readonly Toasts _toasts;
    public SidePanel Panel { get; }
    /// <summary>What a card about the page hangs from when nothing of its own was clicked.</summary>
    public FrameworkElement AddressAnchor => IsHorizontal ? _tabs.Address : Browser.SidebarVisible ? _sidebar.Address : _strip;
    private readonly PlainButton _stripTitle;
    private readonly SiteIcon _stripIcon;
    private readonly TextBlock _stripText;
    private readonly PlainButton _showSidebar;
    private readonly FrameworkElement _empty;
    private Page? _fullScreen;
    private bool _peeking, _refreshing, _isClosed;

    public MainWindow(Browser browser, WebApp? app = null)
    {
        (Browser, WebApp) = (browser, app);
        Handle = WinRT.Interop.WindowNative.GetWindowHandle(this);
        Title = "Tuff";
        ExtendsContentIntoTitleBar = true;
        if (app is null) AppWindow.SetIcon(Paths.Beside("Tuff.ico")); else WebApps.Dress(this, app);

        Prompts = new PromptHost(Theme, FocusPage);
        _pages = new PageArea(this);
        _sidebar = new Sidebar(this);
        _tabs = new TabStrip(this);
        _bar = new CommandBar(this);
        _toasts = new Toasts(Theme);
        Panel = new SidePanel(this);
        Panel.Changed += PlacePanel;

        _stripIcon = new SiteIcon(Theme, 13);
        _stripText = Views.Text("", 12, Theme.Ink(0.6));
        _stripTitle = new PlainButton { Content = Views.Row(6, _stripIcon, _stripText), HorizontalAlignment = HorizontalAlignment.Center, IsHitTestVisible = false, IsTabStop = false, MaxWidth = 460 };
        _showSidebar = Views.IconButton(Theme, "sidebar.left", "Show Sidebar", () => Run("toggleSidebar"));
        _showSidebar.HorizontalAlignment = HorizontalAlignment.Left;
        if (app is not null) _strip.Children.Add(_appBar = new AppBar(this, app));
        else foreach (var part in new FrameworkElement[] { _stripTitle, _showSidebar.At(left: 4), _tabs }) _strip.Children.Add(part);

        _empty = app is null ? Empty() : new Border();
        MakeHeader();
        _content.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        _content.RowDefinitions.Add(new RowDefinition());
        var area = new Grid { Children = { _empty, _pages, Panel.Card } };
        Grid.SetRow(area, 1);
        Grid.SetRowSpan(_topEdge, 2);
        _content.Children.Add(area);
        _content.Children.Add(_topEdge);
        _content.Children.Add(_header);

        _drag.Height = StripHeight;
        _drag.VerticalAlignment = VerticalAlignment.Top;
        _drag.Background = Theme.Clear;
        _peekPlate.Visibility = Visibility.Collapsed;
        _peekPlate.CornerRadius = new CornerRadius(12);
        _peekPlate.Background = Theme.Panel();
        _peekPlate.BorderBrush = Theme.Ink(0.14);
        _peekPlate.BorderThickness = new Thickness(1);
        _peekPlate.PointerExited += (_, e) => { if (e.GetCurrentPoint(_peekPlate).Position is var p && (p.X > _peekPlate.ActualWidth || p.X < -40 || p.Y < 0 || p.Y > _peekPlate.ActualHeight)) PeekSidebar(false); };
        _edge.Width = 6;
        _edge.Background = Theme.Clear;
        _edge.PointerEntered += (_, _) => { if (WebApp is null && App.Settings.Current.Behavior.PeekSidebarOnEdge) PeekSidebar(true); };

        foreach (var child in new FrameworkElement[] { Backstage, _surface, _drag, _content, _edge, _sidebar, _peekPlate, _bar, _toasts, Prompts, _dragLayer }) _root.Children.Add(child);
        Content = _root;
        TakeDrops(_sidebar);
        TakeDrops(_strip);
        SetTitleBar(_drag);
        _root.SizeChanged += (_, _) => PlaceDragArea();
        _root.Loaded += (_, _) => PlaceDragArea();

        Place();
        App.Windows.Add(this);
        App.ActiveWindow ??= this;
        Browser.Changed += Refresh;
        Browser.SelectionChanged += Selected;
        Browser.Released += Release;
        Browser.MayClose = MayClose;
        Activated += (_, e) =>
        {
            if (e.WindowActivationState == WindowActivationState.Deactivated) return;
            App.ActiveWindow = this;
            App.ExtensionHost.Look();
            App.Core.Tell("app.active", new() { ["on"] = true });
            UsageStats.Daily();
        };
        Closed += (_, _) => WindowClosed();
        AppWindow.Closing += Closing;
        App.Downloads.Began += DownloadBegan;
        Prompts.RegisterPropertyChangedCallback(UIElement.VisibilityProperty, (_, _) => PlaceDragArea());
        SettingsChanged();
        Selected(null);
    }

    // Look

    public void SettingsChanged()
    {
        ApplyTheme();
        ArrangeChrome();
        _sidebar.Refresh();
        _tabs.Refresh();
        ShowPages();
    }

    private ThemeSettings Look => WebApp is null ? App.Settings.Current.Theme.ForWindow(Browser.IsPrivate) : App.Settings.Current.Theme with { Style = BackgroundStyle.Seamless };

    /// <summary>A page's top has another colour, which a Seamless window takes on.</summary>
    public void HeaderChanged(Page page) { if (page == SelectedPage && Look.Style == BackgroundStyle.Seamless) ApplyTheme(); }
    /// <summary>The window's tint, as see-through as it is.</summary>
    public SolidColorBrush SurfaceBrush { get; private set; } = Theme.Clear;
    public bool IsSeamless => Look.Style == BackgroundStyle.Seamless;

    private void ApplyTheme()
    {
        var theme = Look;
        var tint = theme.Style == BackgroundStyle.Seamless && SelectedPage?.HeaderColor is { } header ? header : WebApp?.ThemeColor is { } own ? Rgb.Parse(own, new(14, 26, 28)) : Browser.IsPrivate ? new Rgb(24, 20, 32) : Rgb.Parse(theme.UseSpaceColors ? Browser.CurrentSpace.Color : theme.TintHex, new(14, 26, 28));
        var pagesDark = theme.PageAppearance switch { AppearanceMode.Dark => true, AppearanceMode.Light => false, _ => Application.Current.RequestedTheme == ApplicationTheme.Dark };
        Theme.Apply(tint, pagesDark, theme.IsDark(tint));
        _root.RequestedTheme = Theme.ElementTheme;
        var isClear = theme.Style is BackgroundStyle.Glass or BackgroundStyle.Vibrancy;
        // Windows draws these itself; a window with neither costs nothing extra to draw.
        if (theme.Style == BackgroundStyle.Glass) { if (SystemBackdrop is not DesktopAcrylicBackdrop) SystemBackdrop = new DesktopAcrylicBackdrop(); }
        else if (theme.Style == BackgroundStyle.Vibrancy) { if (SystemBackdrop is not MicaBackdrop) SystemBackdrop = new MicaBackdrop { Kind = MicaKind.BaseAlt }; }
        else SystemBackdrop = null;
        SurfaceBrush = Theme.TintAt(isClear ? theme.TintOpacity : 1);
        _surface.Show(theme, tint, SurfaceBrush.Color, fades: true);
        var bar = AppWindow.TitleBar;
        bar.ButtonBackgroundColor = bar.ButtonInactiveBackgroundColor = Colors.Transparent;
        bar.ButtonForegroundColor = Theme.InkColor;
        bar.ButtonInactiveForegroundColor = global::Windows.UI.Color.FromArgb(140, Theme.InkColor.R, Theme.InkColor.G, Theme.InkColor.B);
        bar.ButtonHoverForegroundColor = Theme.InkColor;
        bar.ButtonHoverBackgroundColor = global::Windows.UI.Color.FromArgb(30, Theme.InkColor.R, Theme.InkColor.G, Theme.InkColor.B);
        bar.ButtonPressedBackgroundColor = global::Windows.UI.Color.FromArgb(50, Theme.InkColor.R, Theme.InkColor.G, Theme.InkColor.B);
        bar.ButtonPressedForegroundColor = Theme.InkColor;
    }

    public bool IsHorizontal => WebApp is null && (Browser.IsPrivate ? App.Settings.Current.Tabs.IncognitoLayout : App.Settings.Current.Tabs.Layout) == TabLayout.Horizontal;
    private static bool OnRight => App.Settings.Current.Tabs.SidebarSide == SidebarSide.Right;
    private static double SidebarWidth => Math.Clamp(App.Settings.Current.General.SidebarWidth, 200, 420);

    /// <summary>Puts the sidebar and the pages where settings, full screen and peeking say.</summary>
    private void ArrangeChrome(bool animated = false)
    {
        var theme = Look;
        var isFull = _fullScreen is not null;
        var hasSidebar = !IsHorizontal && Browser.SidebarVisible && !isFull;
        var inset = isFull || theme.Style == BackgroundStyle.Seamless ? 0 : theme.CardInset;
        var beside = hasSidebar ? SidebarWidth : inset;
        var margin = OnRight ? new Thickness(inset, 0, beside, inset) : new Thickness(beside, 0, inset, inset);
        var moves = animated && !Motion.IsReduced && _content.Margin != margin;
        if (!moves) { _arranging++; _content.Margin = margin; Motion.Rest(_content); Motion.Rest(_sidebar); }
        ArrangeHeader(isFull, inset);
        _tabs.Visibility = IsHorizontal && !isFull ? Visibility.Visible : Visibility.Collapsed;
        _tabs.Toolbar.Visibility = _tabs.Visibility;
        _stripTitle.Visibility = IsHorizontal ? Visibility.Collapsed : Visibility.Visible;
        _showSidebar.Visibility = !IsHorizontal && !hasSidebar ? Visibility.Visible : Visibility.Collapsed;

        if (hasSidebar) _peeking = false;
        // The same sidebar shows in its place or, hidden, on a card over the page.
        var inRoot = _root.Children.IndexOf(_sidebar) >= 0;
        if (inRoot && !hasSidebar && !moves) _root.Children.Remove(_sidebar);
        if (!_peeking) _peekPlate.Child = null;
        _sidebar.Width = SidebarWidth;
        _peekPlate.Visibility = _peeking ? Visibility.Visible : Visibility.Collapsed;
        var side = OnRight ? HorizontalAlignment.Right : HorizontalAlignment.Left;
        _sidebar.HorizontalAlignment = _peekPlate.HorizontalAlignment = _edge.HorizontalAlignment = side;
        if (_peeking) { _peekPlate.Child = _sidebar; _peekPlate.Margin = new Thickness(6); }
        else if (hasSidebar && !inRoot) _root.Children.Insert(_root.Children.IndexOf(_peekPlate), _sidebar);
        _edge.Visibility = !IsHorizontal && !hasSidebar && !isFull ? Visibility.Visible : Visibility.Collapsed;
        if (moves) SlideSidebar(hasSidebar, margin, (float)(OnRight ? -(SidebarWidth - inset) : SidebarWidth - inset));
        PlaceDragArea();
    }

    private int _arranging;

    /// <summary>The sidebar comes or goes, and pushes the pages along. A page is laid out only once for it, with the room it has
    /// while the sidebar isn't there: at every step of the way would be far too slow.</summary>
    private void SlideSidebar(bool isComing, Thickness margin, float by)
    {
        var turn = ++_arranging;
        var away = new System.Numerics.Vector2(OnRight ? (float)SidebarWidth : -(float)SidebarWidth, 0);
        if (!isComing) _content.Margin = margin;
        Motion.Slide(_sidebar, isComing ? away : default, isComing ? default : away);
        Motion.Slide(_content, new(isComing ? 0 : by, 0), new(isComing ? by : 0, 0), done: () =>
        {
            // Something else was arranged in the meantime.
            if (turn != _arranging) return;
            ArrangeChrome();
        });
    }

    private void PeekSidebar(bool on)
    {
        if (_peeking == on || on && Browser.SidebarVisible) return;
        _peeking = on;
        ArrangeChrome();
        if (on) Motion.Slide(_peekPlate, new(OnRight ? (float)SidebarWidth : -(float)SidebarWidth, 0), new(0));
    }

    /// <summary>Tells Windows which parts of the top of the window are buttons, not somewhere to drag it by.</summary>
    private void PlaceDragArea() => App.WhenIdle(() =>
    {
        if (_isClosed || _root.XamlRoot is not { } root) return;
        var scale = root.RasterizationScale;
        var rects = new List<RectInt32>();
        void Add(FrameworkElement element)
        {
            if (element.Visibility != Visibility.Visible || element.ActualWidth == 0 || element.XamlRoot is null) return;
            try
            {
                var r = element.TransformToVisual(_root).TransformBounds(new Rect(0, 0, element.ActualWidth, element.ActualHeight));
                rects.Add(new RectInt32((int)(r.X * scale), (int)(r.Y * scale), (int)(r.Width * scale), (int)(r.Height * scale)));
            }
            catch (ArgumentException) { }  // Not in the window at the moment.
        }
        if (Prompts.Visibility == Visibility.Visible || _bar.Visibility == Visibility.Visible || Editor is not null) Add(_root);
        // The window can still be moved by what the card leaves of its top.
        else if (Overlay is not null) { Add(Overlay.Card); Add(_windowButtons); }
        else
        {
            var hasTop = _header.Visibility == Visibility.Visible;
            if (_appBar is not null) foreach (var button in _appBar.Buttons) Add(button);
            if (hasTop) { Add(_showSidebar); Add(_windowButtons); }
            if (_sidebar.XamlRoot is not null) foreach (var button in _sidebar.TopButtons) Add(button);
            if (hasTop && _tabs.Visibility == Visibility.Visible) foreach (var element in _tabs.Interactive) Add(element);
        }
        InputNonClientPointerSource.GetForWindowId(AppWindow.Id).SetRegionRects(NonClientRegionKind.Passthrough, [.. rects]);
    });

    public void PlaybackChanged(Tab tab) => _sidebar.Media.PlaybackChanged(tab);
    public void TryMedia(string what) => _sidebar.Media.Try(what);
    public void OpenPageMenu() => _sidebar.OpenPageMenu();
    public void Swipe(double delta) => _sidebar.Swipe(delta);
    public string BarSays => _bar.Says;
    public void CloseBar() => _bar.Close();
    public void DragAreaChanged() => PlaceDragArea();

    private void Place()
    {
        var area = DisplayArea.GetFromWindowId(AppWindow.Id, DisplayAreaFallback.Nearest).WorkArea;
        var parts = (Browser.WindowPlacement ?? "").Split(' ');
        var numbers = parts[0].Split(',').Select(p => int.TryParse(p, out var n) ? n : int.MinValue).ToArray();
        if (numbers.Length == 4 && !numbers.Contains(int.MinValue) && numbers[2] >= 400 && numbers[3] >= 300)
        {
            var saved = new RectInt32(numbers[0], numbers[1], numbers[2], numbers[3]);
            // A screen it was on may be gone.
            var on = DisplayArea.GetFromRect(saved, DisplayAreaFallback.Nearest).WorkArea;
            saved.Width = Math.Min(saved.Width, on.Width);
            saved.Height = Math.Min(saved.Height, on.Height);
            saved.X = Math.Clamp(saved.X, on.X, on.X + on.Width - saved.Width);
            saved.Y = Math.Clamp(saved.Y, on.Y, on.Y + on.Height - saved.Height);
            AppWindow.MoveAndResize(saved);
            if (parts.Length > 1 && AppWindow.Presenter is OverlappedPresenter p) p.Maximize();
        }
        else
        {
            int width = Math.Min(area.Width * 5 / 6, 2200), height = area.Height * 5 / 6;
            if (WebApp is not null && GetDpiForWindow(Handle) / 96.0 is var scale) (width, height) = (Math.Min(width, (int)(1180 * scale)), Math.Min(height, (int)(820 * scale)));
            AppWindow.MoveAndResize(new RectInt32(area.X + (area.Width - width) / 2, area.Y + (area.Height - height) / 2, width, height));
        }
        if (AppWindow.Presenter is OverlappedPresenter presenter) (presenter.PreferredMinimumWidth, presenter.PreferredMinimumHeight) = (560, 400);
        AppWindow.Changed += (_, e) =>
        {
            if (!e.DidPositionChange && !e.DidSizeChange && !e.DidPresenterChange || AppWindow.Presenter is not OverlappedPresenter now || now.State == OverlappedPresenterState.Minimized) return;
            if (now.State == OverlappedPresenterState.Maximized) Browser.WindowPlacement = (Browser.WindowPlacement ?? "").Split(' ')[0] + " max";
            else Browser.WindowPlacement = $"{AppWindow.Position.X},{AppWindow.Position.Y},{AppWindow.Size.Width},{AppWindow.Size.Height}";
        };
    }

    [System.Runtime.InteropServices.LibraryImport("user32.dll")] private static partial uint GetDpiForWindow(nint window);

    private FrameworkElement Empty()
    {
        var button = new PlainButton { Content = Logo.Faded(Theme), Rest = Theme.Ink(0.05), Hover = Theme.Ink(0.05), HorizontalAlignment = HorizontalAlignment.Stretch, VerticalAlignment = VerticalAlignment.Stretch, CornerRadius = new CornerRadius(12) };
        button.Click += (_, _) => Run("newTab");
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(button, "New Tab");
        return button;
    }

    // Tabs

    /// <summary>Redraws what the browser changed, once for any number of changes in a row.</summary>
    public void Refresh()
    {
        if (_refreshing) return;
        _refreshing = true;
        App.OnUi(() =>
        {
            _refreshing = false;
            if (_isClosed) return;
            ApplyTheme();
            _sidebar.Refresh();
            _tabs.Refresh();
            ShowPages();
            App.ExtensionHost.Look();
            App.Extensions.Look();
        });
    }

    /// <summary>A video playing with sound goes on in a window of its own when its tab is left, and comes back with it.</summary>
    private void FloatVideo(Tab? previous)
    {
        if (SelectedPage is { FloatedItself: true } back) _ = back.Unfloat();
        if (App.Settings.Current.Tabs.AutoPictureInPicture && previous?.Page is Page { FloatedItself: false } left && !Browser.VisibleTabs.Contains(previous) && previous is { IsPlaying: true, IsMuted: false, IsFloating: false }) _ = left.FloatItself();
    }

    private Tab? _titled;

    private void Selected(Tab? previous)
    {
        // Another tab coming to the front (a link in the card that opens one) ends the peek. A PDF with changes nobody saved goes on as a tab.
        if (Browser.SelectedTab != previous)
        {
            if (Peeked is { Viewer.Unsaved: not null } && WebApp is null && TakePeek() is { Tab: var kept }) Browser.Insert(kept, previous);
            else DropPeek();
        }
        // A page leaves full screen with its tab.
        if (_fullScreen is { } full && !Browser.VisibleTabs.Contains(full.Tab) && full != Peeked) LeaveFullScreen(full);
        if (Browser.SelectedTab is { } tab && tab.Page is null && !tab.IsBlank) Wake(tab);
        if (previous?.Page is Page { Card.IsFinding: true } old && !Browser.VisibleTabs.Contains(previous)) old.Card.CloseFind();
        if (_titled is not null) _titled.PropertyChanged -= TitleChanged;
        _titled = Browser.SelectedTab;
        if (_titled is not null) _titled.PropertyChanged += TitleChanged;
        ShowTitle();
        ShowPages();
        FloatVideo(previous);
        SelectedPage?.ReadHeader();
        Refresh();
        Panel.Follow();
        // A page that opened by itself (a link from another program) isn't left under the bar.
        if (_bar.Visibility == Visibility.Visible && Browser.SelectedTab is { IsBlank: false }) _bar.Close();
        else if (_bar.Visibility != Visibility.Visible) FocusPage();
    }

    private void TitleChanged(object? sender, System.ComponentModel.PropertyChangedEventArgs e)
    {
        if (e.PropertyName is nameof(Tab.DisplayTitle) or nameof(Tab.FaviconUrl)) ShowTitle();
    }

    private void ShowTitle()
    {
        var tab = Browser.SelectedTab;
        _appBar?.Follow(tab);
        if (WebApp is not null) { Title = tab is { Title.Length: > 0 } ? tab.DisplayTitle : WebApp.Name; return; }
        Title = tab is null ? "Tuff" : $"{tab.DisplayTitle} – Tuff";
        _stripText.Text = tab?.DisplayTitle ?? "";
        _stripIcon.Visibility = tab is null ? Visibility.Collapsed : Visibility.Visible;
        _stripIcon.Show(tab?.FaviconUrl, tab?.Url);
    }

    private void ShowPages()
    {
        var visible = Browser.VisibleTabs.Where(t => !t.IsBlank || t.Page is not null).ToList();
        foreach (var tab in visible) if (tab.Page is null) Wake(tab);
        var pages = visible.Select(t => t.Page).OfType<Page>().ToList();
        if (_fullScreen is { } full) pages = [full];
        var split = Browser.CurrentSpace.Split;
        var theme = Look;
        _pages.Show(pages, pages.Count > 1 && split is not null ? split.Weights : [1], _fullScreen is not null || theme.Style == BackgroundStyle.Seamless ? 0 : theme.CardRadius);
        foreach (var page in pages) page.Card.IsOutlined = pages.Count > 1 && page.Tab == Browser.SelectedTab;
        Panel.Radius = theme.Style == BackgroundStyle.Seamless ? 0 : theme.CardRadius;
        PlacePanel();
        _empty.Visibility = pages.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
    }

    /// <summary>The pages make room for an extension's panel.</summary>
    private void PlacePanel()
    {
        Panel.Card.Opacity = _fullScreen is null ? 1 : 0;
        var room = new Thickness(0, 0, Panel.IsShown && _fullScreen is null ? Panel.Card.Width + 8 : 0, 0);
        if (_pages.Margin != room) _pages.Margin = _empty.Margin = room;
    }

    /// <summary>Gives a tab its web view.</summary>
    public Page Wake(Tab tab, bool navigate = true)
    {
        if (tab.Page is Page known) return known;
        var page = new Page(this, tab);
        _pages.Add(page.Card);
        _ = page.Start(navigate ? tab.Url : null);
        return page;
    }

    private void Release(Tab tab)
    {
        if (tab.Page is Page peeked && peeked == Peeked) { DropPeek(); return; }
        if (tab.Page is not Page page) return;
        if (_fullScreen == page) PageFullScreen(page, false);
        page.Close();
        _pages.Remove(page.Card);
    }

    /// <summary>The user wants a tab's page gone from memory.</summary>
    public async Task AskToSleep(Tab tab) { if (tab.Page is Page page && await page.Viewer.MayGo("unload the tab") && tab.Page == page) Sleep(tab); }

    /// <summary>Lets a tab's page go to free its memory. The tab stays, and loads again when it's next shown.</summary>
    public void Sleep(Tab tab)
    {
        if (tab.Page is Page { Failed: { } failed }) tab.Url = failed;
        Release(tab);
        Refresh();
    }

    /// <summary>Starts a tab's page again in a new web view, after a crash or when the old one can't show what's next.</summary>
    public void Reopen(Tab tab)
    {
        if (tab.Page is Page peeked && peeked == Peeked) { DropPeek(); if (tab.Url is { } url) Peek(url); return; }
        Release(tab);
        Wake(tab);
        ShowPages();
    }

    /// <summary>Goes Back or Forward to a page that needs another web view than the one there is.</summary>
    public void Jump(Tab tab, int index)
    {
        if (tab.History.GoTo(index) is not { } page) return;
        (tab.Url, tab.Title, tab.FaviconUrl) = (page.Url, page.Title, null);
        Reopen(tab);
    }

    public void Navigate(Tab tab, string url)
    {
        var page = tab.Page as Page;
        if (page is not null && page.Core is not null && page.IsInternal == InternalPages.Name(url) is not null) { page.Navigate(url); }
        else { tab.History.Leave(); tab.Url = url; tab.Title = ""; tab.FaviconUrl = null; Reopen(tab); }
        if (Browser.VisibleTabs.Contains(tab)) (tab.Page as Page)?.View.Focus(FocusState.Programmatic);
    }

    /// <summary>Opens an address in a new tab in front.</summary>
    public void Open(string url) => Browser.NewTab(url);

    public void OpenBeside(string url)
    {
        var tab = Browser.NewTab(url, select: false, opener: Browser.SelectedTab);
        if (!Browser.SplitWith(tab)) Browser.Select(tab);
    }

    /// <summary>Links and files given to Tuff from outside.</summary>
    /// <summary>Fetches an address as a file. A tab that turns out to be a download closes itself (`Downloads.Take`).</summary>
    public void Download(string url)
    {
        if (Addresses.Origin(url) is not null) App.Downloads.Add(url, this); else Wake(Browser.NewTab(url, select: false));
    }

    /// <summary>Something of Tuff's own is over the page, which its developer tools would be on top of.</summary>
    public bool IsCovered(Page page) => _bar.Visibility == Visibility.Visible || Prompts.Visibility == Visibility.Visible || Overlay is not null || Editor is not null || _peeking ||
        Peeked is { } peeked && peeked != page;

    public Page? SelectedPage => Browser.SelectedTab?.Page as Page;

    /// <summary>The page that has the keyboard, if one does.</summary>
    public Page? FocusedPage =>
        _root.XamlRoot is { } root && FocusManager.GetFocusedElement(root) is WebView2 view ? Browser.VisibleTabs.Select(t => t.Page).OfType<Page>().Append(Peeked).FirstOrDefault(p => p?.View == view) : null;

    /// <summary>The picture being drawn on, over everything else.</summary>
    public PictureEditor? Editor { get; private set; }

    public void EditPicture(EditedPicture picture)
    {
        Editor?.Close();
        Editor = new PictureEditor(this, picture);
        _root.Children.Insert(_root.Children.IndexOf(_toasts), Editor);
        PlaceDragArea();
    }

    public void PictureEditorClosed(PictureEditor editor)
    {
        _root.Children.Remove(editor);
        if (Editor == editor) Editor = null;
        PlaceDragArea();
        FocusPage();
    }

    public void FocusPage()
    {
        if (_bar.Visibility == Visibility.Visible || Prompts.Visibility == Visibility.Visible || Editor is not null) return;
        FrontPage?.View.Focus(FocusState.Programmatic);
    }

    public bool IsFullScreen(Page page) => _fullScreen == page;
    private bool _wasFullScreen;

    /// <summary>Tells the page as well.</summary>
    private void LeaveFullScreen(Page page)
    {
        _ = page.Run("document.exitFullscreen?.(), 0");
        PageFullScreen(page, false);
    }

    /// <summary>The window's own, unless a page has the screen: then it gives that up.</summary>
    private void ToggleFullScreen()
    {
        if (_fullScreen is { } page) { LeaveFullScreen(page); return; }
        AppWindow.SetPresenter(AppWindow.Presenter.Kind == AppWindowPresenterKind.FullScreen ? AppWindowPresenterKind.Overlapped : AppWindowPresenterKind.FullScreen);
    }

    public void PageFullScreen(Page page, bool on)
    {
        if (on ? _fullScreen is not null : _fullScreen != page) return;
        if (on) _wasFullScreen = AppWindow.Presenter.Kind == AppWindowPresenterKind.FullScreen;
        _fullScreen = on ? page : null;
        AppWindow.SetPresenter(on || _wasFullScreen ? AppWindowPresenterKind.FullScreen : AppWindowPresenterKind.Overlapped);
        ArrangeChrome();
        ShowPages();
        if (on) Toast("arrow.up.left.and.arrow.down.right", $"{Addresses.DisplayHost(page.Tab.Url ?? "")} is full screen. Press Esc to leave.");
    }

    // The window

    public void BringForward()
    {
        if (AppWindow.Presenter is OverlappedPresenter { State: OverlappedPresenterState.Minimized } presenter) presenter.Restore();
        Activate();
        SetForegroundWindow(Handle);
    }

    [System.Runtime.InteropServices.LibraryImport("user32.dll")]
    [return: System.Runtime.InteropServices.MarshalAs(System.Runtime.InteropServices.UnmanagedType.Bool)]
    private static partial bool SetForegroundWindow(nint window);

    private bool _mayClose;

    /// <summary>The window's own close button. `Close()` doesn't come by here, so the commands use `AskToClose`.</summary>
    private void Closing(AppWindow sender, AppWindowClosingEventArgs e)
    {
        if (_mayClose) return;
        // The last one to close takes the browser with it, which has something to be kept first.
        if (App.Windows.Count > 1 && Question(false) is null && !HasUnsaved(false)) return;
        e.Cancel = true;
        _ = AskToClose("its close button");
    }

    /// <summary>Closes this window, or all of them, once the user has agreed to what that stops.</summary>
    /// <param name="ready">Runs once nothing is in the way any more. False keeps Tuff open.</param>
    public async Task<bool> AskToClose(string why, bool quit = false, Func<bool>? ready = null)
    {
        if (_isLeaving) return false;
        _isLeaving = true;
        _isQuitting = quit;
        try
        {
            // A page that puts up one after another could keep its window open for ever.
            foreach (var window in App.Windows.Where(w => w.IsLeaving).ToList()) window.Prompts.DismissPages();
            if (!await KeepChanges(quit)) return false;
            if (Question(quit || App.Windows.Count == 1, confirms: ready is null) is { } question && (Prompts.Current is not null || !await Prompts.Present(question))) return false;
            if (_isClosed || ready?.Invoke() == false) return false;
            if (quit || App.Windows.Count == 1) await SessionCookies.Save();
            if (quit) { App.CloseEverything(why); return true; }
            if (_isClosed) return true;
            Log.Write($"Closing a window: {why}");
            CloseNow();
            return true;
        }
        finally { _isLeaving = _isQuitting = false; }
    }

    private bool _isLeaving, _isQuitting;
    /// <summary>It's about to close, by itself or as Tuff quits. Pages' questions wait till it's clear whether it does.</summary>
    public bool IsLeaving => _isLeaving || App.Windows.Any(w => w._isQuitting);

    /// <summary>PDFs with changes nobody saved, here or in every window.</summary>
    private IEnumerable<Page> Unsaved(bool everywhere) => App.Windows.Where(w => everywhere || w == this).SelectMany(w => w.Browser.AllTabs.Select(t => t.Page as Page).Append(w.Peeked)).OfType<Page>().Where(p => p.Viewer.Unsaved is not null);
    private bool HasUnsaved(bool everywhere) => Unsaved(everywhere).Any();

    private async Task<bool> KeepChanges(bool isQuitting)
    {
        foreach (var page in Unsaved(isQuitting).ToList())
        {
            if (page != page.Window.Peeked) page.Window.Browser.Select(page.Tab);
            if (page.Window != this) page.Window.BringForward();
            if (!await page.Viewer.MayGo(isQuitting || App.Windows.Count == 1 ? "quit" : "close the window")) return false;
        }
        return true;
    }

    /// <summary>Before `tabs` lose their pages (`doing`: "delete the folder"…): asks about each PDF with changes nobody saved. True when they may go.</summary>
    public async Task<bool> KeepChanges(IEnumerable<Tab> tabs, string doing)
    {
        foreach (var tab in tabs.ToList())
        {
            if (tab.Page is not Page { Viewer.Unsaved: not null } page) continue;
            BringForward();
            if (!Browser.VisibleTabs.Contains(tab)) Browser.Select(tab);
            if (!await page.Viewer.MayGo(doing) || _isClosed) return false;
        }
        return true;
    }

    /// <summary>In a space of another profile pages load again, with its cookies.</summary>
    public async void MoveToSpace(IReadOnlyList<Tab> tabs, Space space, Action move)
    {
        if (tabs.All(t => Browser.ProfileOf(t).Id == space.ProfileId) || await KeepChanges(tabs, "move it to another profile")) move();
    }

    /// <summary>Tabs whose pages are being asked whether they may close, and what's then done.</summary>
    private readonly HashSet<Tab> _asked = [];
    private readonly List<(Tab Tab, Page Page, Action GoOn)> _toAsk = [];

    /// <summary>`Browser` asks before it closes a tab. A PDF's changes are always asked about; the page itself (`beforeunload`) only when it's the user closing it.</summary>
    private bool MayClose(Tab tab, CloseReason how, Action goOn)
    {
        if (tab.Page is not Page page || page.Viewer.Unsaved is null && (how != CloseReason.ByUser || !page.HasSay)) return true;
        if (how == CloseReason.Idle || !_asked.Add(tab)) return false;
        _toAsk.Add((tab, page, goOn));
        if (_toAsk.Count == 1) _ = AskToCloseTabs();
        return false;
    }

    private async Task AskToCloseTabs()
    {
        // All that are closing together are asked together.
        await Task.Yield();
        var tabs = _toAsk.ToList();
        _toAsk.Clear();
        bool IsStill(Tab tab, Page page) => !_isClosed && tab.Page == page;
        try
        {
            var minds = await Task.WhenAll(tabs.Select(async t => t.Page.Viewer.Unsaved is not null || await t.Page.Minds()));
            Browser.Batch(() => { foreach (var (t, asks) in tabs.Zip(minds)) if (!asks && IsStill(t.Tab, t.Page)) t.GoOn(); });
            foreach (var ((tab, page, goOn), asks) in tabs.Zip(minds))
            {
                if (!asks || !IsStill(tab, page)) continue;
                // The question is about what the user sees.
                if (!Browser.VisibleTabs.Contains(tab)) Browser.Select(tab);
                if (await (page.Viewer.Unsaved is not null ? page.Viewer.MayGo("close the tab") : PageDialogs.MayLeave(page)) && IsStill(tab, page)) goOn();
            }
        }
        finally { foreach (var (tab, _, _) in tabs) _asked.Remove(tab); }
    }

    public void CloseNow() { _mayClose = true; Close(); }

    private Prompt? Question(bool isQuitting, bool confirms = true)
    {
        // The browser's stop with the window they were started in. Tuff's own go on till it quits.
        string Stops(string does, string what) => isQuitting ? $"Quitting stops {what}. Next time, Resume in the downloads list carries on from there, if the site allows it." : $"{does} stops {what}.";
        var count = App.Downloads.Items.Count(i => i.State == DownloadState.Running && (isQuitting || i.Page?.Window == this));
        var (doing, does) = isQuitting ? ("Quit", "Quitting") : ("Close", "Closing this window");
        if (count > 0) return new Prompt { Symbol = "arrow.down.circle", Title = $"{doing} while downloading?", Message = count == 1 ? $"A download is still going. {Stops(does, "it")}" : $"{count} downloads are still going. {Stops(does, "them")}", Confirm = doing, Destructive = true };
        if (!isQuitting || !confirms || WebApp is not null || !App.Settings.Current.Behavior.ConfirmQuit) return null;
        return new Prompt { Symbol = "power", Title = "Quit Tuff?", Message = App.Settings.Current.General.RestoreSession ? "Your tabs come back next time." : "Your open tabs will close.", Confirm = "Quit" };
    }

    private void WindowClosed()
    {
        _isClosed = true;
        App.Windows.Remove(this);
        if (WebApp is null) App.WindowClosing(Browser); else WebApps.WindowClosing(this);
        App.Shield.WindowClosing(this);
        App.Extensions.WindowClosing(this);
        App.ExtensionHost.Look();
        App.Downloads.Began -= DownloadBegan;
        Browser.Changed -= Refresh;
        Browser.SelectionChanged -= Selected;
        Browser.Released -= Release;
        if (Browser.MayClose == MayClose) Browser.MayClose = null;
        if (_titled is not null) _titled.PropertyChanged -= TitleChanged;
        Peeked?.Close(windowToo: true);
        foreach (var tab in Browser.AllTabs.ToList()) (tab.Page as Page)?.Close(windowToo: true);
        if (App.ActiveWindow == this) App.ActiveWindow = App.Windows.FirstOrDefault();
        if (Browser.IsPrivate && !App.Windows.Any(w => w.Browser.IsPrivate)) { App.Downloads.ForgetPrivate(); App.Sites.ForgetPrivate(); }
        if (App.Windows.Count == 0) App.Quit();
    }

    private void DownloadBegan(DownloadItem item, MainWindow window)
    {
        if (window != this || !App.Settings.Current.Downloads.ShowPanelOnStart || InternalPages.Name(Browser.SelectedTab?.Url) == "downloads") return;
        // The list, when its button is there to show it by.
        if (DownloadsButton is { ActualWidth: > 0 } button && Prompts.Current is null) DownloadsPopover.Show(this, button);
        else Toast("arrow.down.to.line", $"Downloading {item.Name}", "Show", () => Run("downloads"));
    }

    public bool HasDownloadsOpen { get; set; }
    public Action? CloseDownloads { get; set; }
    private FrameworkElement? DownloadsButton => IsHorizontal ? _tabs.DownloadsButton : Browser.SidebarVisible ? _sidebar.DownloadsButton : null;

    public void Toast(string symbol, string text, string? action = null, Action? run = null) => _toasts.Show(symbol, text, action, run);
}
