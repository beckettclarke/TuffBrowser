using System.Runtime.InteropServices;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Tuff.Model;

namespace Tuff;

/// <summary>The bar at the top (the title or the tabs, and the window's buttons). With Settings → Tabs → "Hide the top bar" pages
/// have its room, and it slides in over them when the pointer goes to the top of the window.</summary>
public sealed partial class MainWindow
{
    private readonly Border _header = new() { VerticalAlignment = VerticalAlignment.Top };
    private readonly Border _topEdge = new() { Height = 6, Background = Theme.Clear, VerticalAlignment = VerticalAlignment.Top, Visibility = Visibility.Collapsed };
    private readonly DispatcherTimer _topTimer = new() { Interval = TimeSpan.FromMilliseconds(100) };
    private StackPanel _windowButtons = null!;
    private TextBlock _maximize = null!;
    private bool _topIsShown;
    private int _topAway;

    /// <summary>For debug scripts, which have no pointer to keep there.</summary>
    public bool StaysOpen { get; set; }

    private bool HidesTop => WebApp is null && App.Settings.Current.Behavior.HideTopBar;

    private void MakeHeader()
    {
        _header.Child = Views.Rows($"{StripHeight},auto", _strip, _tabs.Toolbar);
        // Windows draws its own buttons where they are, and can't slide them: these are for the bar that does.
        PlainButton Button(string glyph, string help, Action run, bool isClose = false)
        {
            var text = new TextBlock { Text = glyph, FontFamily = new FontFamily("Segoe Fluent Icons, Segoe MDL2 Assets"), FontSize = 10, Foreground = Theme.Ink(), HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center };
            var button = new PlainButton { Content = text, Width = 46, Height = StripHeight, Hover = isClose ? Theme.Fixed(new(196, 43, 28)) : Theme.Ink(0.12), AllowFocusOnInteraction = false, IsTabStop = false };
            button.Click += (_, _) => run();
            Views.Help(button, help);
            return button;
        }
        var maximize = Button("", "Maximize", () => { if (AppWindow.Presenter is OverlappedPresenter p) { if (p.State == OverlappedPresenterState.Maximized) p.Restore(); else p.Maximize(); } });
        _maximize = (TextBlock)maximize.Content;
        _windowButtons = Views.Row(0, Button("", "Minimize", () => (AppWindow.Presenter as OverlappedPresenter)?.Minimize()), maximize, Button("", "Close", () => _ = AskToClose("its close button"), isClose: true));
        _windowButtons.HorizontalAlignment = HorizontalAlignment.Right;
        _strip.Children.Add(_windowButtons);

        _topEdge.PointerEntered += (_, _) => ShowTop(true);
        _topTimer.Tick += (_, _) => WatchTop();
        Closed += (_, _) => _topTimer.Stop();
    }

    /// <summary>Puts the bar above the pages, or away over them.</summary>
    private void ArrangeHeader(bool isFull, double inset)
    {
        var hides = HidesTop && !isFull;
        if (!hides) { _topIsShown = false; _topTimer.Stop(); }
        _content.RowDefinitions[0].Height = isFull ? new GridLength(0) : hides ? new GridLength(inset) : GridLength.Auto;
        Grid.SetRowSpan(_header, hides ? 2 : 1);
        // Over a page it's a card of its own, up to the window's edge.
        _header.Margin = new Thickness(0, 0, hides && !(OnRight && _sidebar.Visibility == Visibility.Visible && Browser.SidebarVisible && !IsHorizontal) ? -inset : 0, 0);
        _header.Background = hides ? Theme.Panel() : null;
        _header.BorderBrush = Theme.Ink(0.14);
        _header.BorderThickness = new Thickness(hides ? 1 : 0, 0, 0, hides ? 1 : 0);
        _header.CornerRadius = new CornerRadius(0, 0, 0, hides ? 12 : 0);
        _header.Visibility = isFull || hides && !_topIsShown ? Visibility.Collapsed : Visibility.Visible;
        if (!hides) Motion.Rest(_header);
        _topEdge.Visibility = hides ? Visibility.Visible : Visibility.Collapsed;
        _topEdge.Margin = new Thickness(0, 0, -inset, 0);
        _windowButtons.Visibility = hides ? Visibility.Visible : Visibility.Collapsed;
        var height = HidesTop ? TitleBarHeightOption.Collapsed : TitleBarHeightOption.Standard;
        if (AppWindow.TitleBar.PreferredHeightOption != height) AppWindow.TitleBar.PreferredHeightOption = height;
        PlaceDrag();
    }

    /// <summary>What the window is held by: all of its top, or only the sidebar's while the bar is away. A page has the rest then.</summary>
    private void PlaceDrag()
    {
        var isAway = HidesTop && !_topIsShown;
        var hasSidebar = !IsHorizontal && Browser.SidebarVisible;
        _drag.HorizontalAlignment = !isAway ? HorizontalAlignment.Stretch : OnRight ? HorizontalAlignment.Right : HorizontalAlignment.Left;
        _drag.Width = !isAway ? double.NaN : hasSidebar ? SidebarWidth : 1;
        _drag.Height = isAway && !hasSidebar ? 1 : StripHeight;
    }

    public void ShowTop(bool on)
    {
        if (!HidesTop || _topIsShown == on || _fullScreen is not null) return;
        _topIsShown = on;
        _topAway = 0;
        if (on)
        {
            _maximize.Text = AppWindow.Presenter is OverlappedPresenter { State: OverlappedPresenterState.Maximized } ? "" : "";
            _header.Visibility = Visibility.Visible;
            _header.UpdateLayout();
            if (!StaysOpen) _topTimer.Start();
        }
        else _topTimer.Stop();
        PlaceDrag();
        var up = new System.Numerics.Vector2(0, -(float)_header.ActualHeight - 2);
        Motion.Slide(_header, on ? up : default, on ? default : up, 0.27, 0.95, done: () =>
        {
            if (!_topIsShown && HidesTop) _header.Visibility = Visibility.Collapsed;
            PlaceDragArea();
        });
        PlaceDragArea();
    }

    /// <summary>Over the bar the pointer is Windows' (it's what the window is held by), which tells the app nothing about it leaving.</summary>
    private void WatchTop()
    {
        if (_isClosed || !GetCursorPos(out var at) || _header.XamlRoot is not { } root) { _topTimer.Stop(); return; }
        var origin = new CursorPoint();
        ClientToScreen(Handle, ref origin);
        var (x, y) = ((at.X - origin.X) / root.RasterizationScale, (at.Y - origin.Y) / root.RasterizationScale);
        var frame = _header.TransformToVisual(_root).TransformBounds(new(0, 0, _header.ActualWidth, _header.ActualHeight));
        var isOver = x >= frame.Left - 8 && x <= frame.Right + 8 && y >= -12 && y <= frame.Bottom + 10;
        var isBusy = GetAsyncKeyState(1) < 0 || OpenMenu?.IsOpen == true || Prompts.Visibility == Visibility.Visible;
        // A little patience, for a pointer that slips off the edge.
        _topAway = isOver || isBusy ? 0 : _topAway + 1;
        if (_topAway >= 4) ShowTop(false);
    }

    [StructLayout(LayoutKind.Sequential)] private struct CursorPoint { public int X, Y; }
    [LibraryImport("user32.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static partial bool GetCursorPos(out CursorPoint point);
    [LibraryImport("user32.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static partial bool ClientToScreen(nint window, ref CursorPoint point);
    [LibraryImport("user32.dll")] private static partial short GetAsyncKeyState(int key);
}
