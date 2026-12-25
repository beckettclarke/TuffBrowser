using System.Diagnostics;
using System.Runtime.InteropServices;
using Microsoft.UI.Input;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Windows.Foundation;

namespace Tuff;

/// <summary>The developer tools, in the page's card beside or under the page. WebView2 only opens them as a window of their own, so
/// that window is made a child of Tuff's and kept over this panel. A child window is above everything XAML draws: it hides while
/// something of Tuff's own is over the page.</summary>
public sealed partial class Inspector : Grid
{
    private const double Bar = 34, Inset = 4, Smallest = 180;

    private readonly Page _page;
    private readonly Border _place = new();
    private readonly Grip _grip;
    private readonly PlainButton _side;
    private readonly DispatcherTimer _timer = new() { Interval = TimeSpan.FromMilliseconds(150) };
    /// <summary>`_host` is Tuff's, and cuts off the title bar that the tools draw at the top of their own window, `_tools`.</summary>
    private nint _host, _tools;
    private (int X, int Y, int Width, int Height, int Side, int Top, bool Shows) _placed;
    private bool _closed;

    public Inspector(Page page)
    {
        _page = page;
        var theme = page.Window.Theme;
        Background = theme.Panel();
        RowDefinitions.Add(new RowDefinition { Height = new GridLength(Bar) });
        RowDefinitions.Add(new RowDefinition());
        _side = Views.IconButton(theme, "rectangle.split.1x2", "", Turn, 26, 14);
        var buttons = Views.Row(2, _side, Views.IconButton(theme, "arrow.up.forward.app", "Open in a separate window", Detach, 26, 14), Views.IconButton(theme, "xmark", "Close", Close, 26, 13));
        buttons.HorizontalAlignment = HorizontalAlignment.Right;
        buttons.VerticalAlignment = VerticalAlignment.Center;
        Children.Add(Views.Text("Developer Tools", 12, theme.Ink(0.7), bold: true).At(left: 12));
        Children.Add(buttons.At(right: 6));
        _place.Margin = new Thickness(Inset, 0, Inset, Inset);
        SetRow(_place, 1);
        Children.Add(_place);
        _grip = new Grip(this);
        SetRowSpan(_grip, 2);
        Children.Add(_grip);
        LayoutUpdated += (_, _) => Place();
        _timer.Tick += (_, _) => { if (_tools != 0 && !IsWindow(_tools)) Close(); else Place(); };
        page.Card.SizeChanged += CardSized;
    }

    private static bool IsBelow => App.Settings.Current.Advanced.InspectorBelow;
    private double _share = App.Settings.Current.Advanced.InspectorShare;

    /// <summary>Gives the panel its part of the card, whose other contents stay in the first cell.</summary>
    public void Arrange()
    {
        var card = _page.Card;
        card.ColumnDefinitions.Clear();
        card.RowDefinitions.Clear();
        SetRow(this, IsBelow ? 1 : 0);
        SetColumn(this, IsBelow ? 0 : 1);
        if (!_closed)
        {
            var (all, size) = (IsBelow ? card.ActualHeight : card.ActualWidth, 0.0);
            size = Math.Clamp(all * _share, Math.Min(Smallest, all / 2), Math.Max(all / 2, all - Smallest));
            if (IsBelow) { card.RowDefinitions.Add(new RowDefinition()); card.RowDefinitions.Add(new RowDefinition { Height = new GridLength(size) }); }
            else { card.ColumnDefinitions.Add(new ColumnDefinition()); card.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(size) }); }
        }
        _grip.Lie(IsBelow);
        ((Icon)_side.Content).Symbol = IsBelow ? "rectangle.split.2x1" : "rectangle.split.1x2";
        Views.Help(_side, IsBelow ? "Show beside the page" : "Show under the page");
    }

    private void CardSized(object sender, SizeChangedEventArgs e) => Arrange();

    public void Turn()
    {
        App.Settings.Update(s => s.Advanced.InspectorBelow = !s.Advanced.InspectorBelow);
        Arrange();
    }

    /// <summary>Opens the tools and takes their window. False when it doesn't come, and then it's best left where it is.</summary>
    public async Task<bool> Open()
    {
        if (_page.Core is not { } core) return false;
        var process = core.BrowserProcessId;
        var before = Windows(process);
        // The page's tools are open in a window of their own: they come back.
        var found = _page.Card.DetachedInspector is var detached && before.Contains(detached) ? detached : 0;
        _page.Card.DetachedInspector = 0;
        if (found == 0) core.OpenDevToolsWindow();
        var clock = Stopwatch.StartNew();
        while (found == 0 && clock.Elapsed < TimeSpan.FromSeconds(8))
        {
            await Task.Delay(5);
            if (_closed) break;
            found = Windows(process).Except(before).FirstOrDefault();
        }
        if (found == 0) return false;
        if (_closed) { PostMessage(found, WM_CLOSE, 0, 0); return true; }
        // Not hidden on the way: tools that are hidden while they start may never draw.
        _tools = found;
        _host = CreateWindowEx(0, "Static", "", WS_CHILD | WS_CLIPCHILDREN | WS_CLIPSIBLINGS, 0, 0, 10, 10, _page.Window.Handle, 0, 0, 0);
        _style = GetWindowLongPtr(found, GWL_STYLE);
        SetWindowLongPtr(found, GWL_STYLE, (nint)(_style & ~(long)(WS_POPUP | WS_CAPTION | WS_THICKFRAME | WS_SYSMENU | WS_MINIMIZEBOX | WS_MAXIMIZEBOX) | WS_CHILD));
        SetParent(found, _host);
        _timer.Start();
        Place();
        SetFocus(found);
        return true;
    }

    private nint _style;

    /// <summary>Puts the window over the panel, or away.</summary>
    private void Place()
    {
        if (_host == 0 || _closed) return;
        var shows = XamlRoot is not null && _place.ActualWidth > 1 && _place.ActualHeight > 1 && _page.Card.Visibility == Visibility.Visible && !_page.Window.IsCovered(_page);
        var placed = _placed with { Shows = false };
        if (shows)
        {
            var scale = XamlRoot!.RasterizationScale;
            var (side, top) = Frame((int)(80 * scale));
            var at = _place.TransformToVisual(null).TransformBounds(new Rect(0, 0, _place.ActualWidth, _place.ActualHeight));
            placed = ((int)Math.Round(at.X * scale), (int)Math.Round(at.Y * scale), (int)Math.Round(at.Width * scale), (int)Math.Round(at.Height * scale), side, top, true);
        }
        if (placed == _placed) return;
        _placed = placed;
        if (!shows) { ShowWindow(_host, SW_HIDE); return; }
        SetWindowPos(_host, 0, placed.X, placed.Y, placed.Width, placed.Height, SWP_NOACTIVATE | SWP_SHOWWINDOW);
        SetWindowPos(_tools, 0, -placed.Side, -placed.Top, placed.Width + 2 * placed.Side, placed.Height + placed.Top + placed.Side, SWP_NOACTIVATE | SWP_NOZORDER | SWP_ASYNCWINDOWPOS | SWP_FRAMECHANGED);
    }

    /// <summary>How far in the tools' page is in their window: the browser draws a title bar and edges around it, also in a child.</summary>
    private (int Side, int Top) Frame(int most)
    {
        var page = FindWindowEx(_tools, 0, "Chrome_RenderWidgetHostHWND", null);
        if (page == 0 || !GetWindowRect(page, out var inner) || !GetWindowRect(_tools, out var outer)) return (_placed.Side, _placed.Top);
        var (side, top) = (inner.Left - outer.Left, inner.Top - outer.Top);
        return side >= 0 && side < most && top >= 0 && top < most ? (side, top) : (_placed.Side, _placed.Top);
    }

    /// <summary>Gives the tools their own window back.</summary>
    public void Detach()
    {
        if (_tools == 0) return;
        var tools = _tools;
        _tools = 0;
        SetParent(tools, 0);
        SetWindowLongPtr(tools, GWL_STYLE, _style);
        var scale = XamlRoot?.RasterizationScale ?? 1;
        var at = _page.Window.AppWindow.Position;
        SetWindowPos(tools, 0, at.X + (int)(60 * scale), at.Y + (int)(60 * scale), (int)(1000 * scale), (int)(700 * scale), SWP_SHOWWINDOW | SWP_FRAMECHANGED);
        SetForegroundWindow(tools);
        _page.Card.DetachedInspector = tools;
        Close();
    }

    public void Close()
    {
        if (_closed) return;
        _closed = true;
        _timer.Stop();
        _page.Card.SizeChanged -= CardSized;
        _page.Card.Inspector = null;
        _page.Card.Children.Remove(this);
        Arrange();
        var (host, tools) = (_host, _tools);
        (_host, _tools) = (0, 0);
        if (host == 0) return;
        ShowWindow(host, SW_HIDE);
        if (tools != 0 && IsWindow(tools)) PostMessage(tools, WM_CLOSE, 0, 0);
        _ = Finish();
        // The tools close in their own time, in the browser's process, and go before what they're in.
        async Task Finish()
        {
            for (var i = 0; i < 100 && tools != 0 && IsWindow(tools); i++) await Task.Delay(20);
            DestroyWindow(host);
        }
    }

    /// <summary>The line between the page and the tools, to drag.</summary>
    private sealed partial class Grip : Grid
    {
        private bool _isBelow;

        public Grip(Inspector inspector)
        {
            Background = Theme.Clear;
            PointerPressed += (_, e) => { CapturePointer(e.Pointer); e.Handled = true; };
            PointerMoved += (_, e) =>
            {
                if (!(PointerCaptures?.Count > 0)) return;
                var (card, at) = (inspector._page.Card, e.GetCurrentPoint(inspector._page.Card).Position);
                inspector._share = Math.Clamp(1 - (_isBelow ? at.Y / card.ActualHeight : at.X / card.ActualWidth), 0.1, 0.9);
                inspector.Arrange();
            };
            PointerReleased += (_, e) => { ReleasePointerCapture(e.Pointer); App.Settings.Update(s => s.Advanced.InspectorShare = inspector._share); };
        }

        public void Lie(bool isBelow)
        {
            _isBelow = isBelow;
            ProtectedCursor = InputSystemCursor.Create(isBelow ? InputSystemCursorShape.SizeNorthSouth : InputSystemCursorShape.SizeWestEast);
            (Width, Height) = isBelow ? (double.NaN, 6.0) : (6.0, double.NaN);
            HorizontalAlignment = isBelow ? HorizontalAlignment.Stretch : HorizontalAlignment.Left;
            VerticalAlignment = isBelow ? VerticalAlignment.Top : VerticalAlignment.Stretch;
        }
    }

    // Windows

    private static List<nint> Windows(uint process)
    {
        var found = new List<nint>();
        for (var window = FindWindowEx(0, 0, "Chrome_WidgetWin_1", null); window != 0; window = FindWindowEx(0, window, "Chrome_WidgetWin_1", null))
        {
            GetWindowThreadProcessId(window, out var its);
            if (its == process && IsWindowVisible(window)) found.Add(window);
        }
        return found;
    }

    private const uint WS_POPUP = 0x80000000, WS_CHILD = 0x40000000, WS_CLIPSIBLINGS = 0x04000000, WS_CLIPCHILDREN = 0x02000000, WS_CAPTION = 0xC00000,
        WS_SYSMENU = 0x80000, WS_THICKFRAME = 0x40000, WS_MINIMIZEBOX = 0x20000, WS_MAXIMIZEBOX = 0x10000;
    private const int GWL_STYLE = -16, SW_HIDE = 0;
    private const uint WM_CLOSE = 0x10, SWP_NOZORDER = 4, SWP_NOACTIVATE = 0x10, SWP_FRAMECHANGED = 0x20, SWP_SHOWWINDOW = 0x40, SWP_ASYNCWINDOWPOS = 0x4000;

    [LibraryImport("user32.dll", EntryPoint = "FindWindowExW", StringMarshalling = StringMarshalling.Utf16)] private static partial nint FindWindowEx(nint parent, nint after, string kind, string? title);
    [LibraryImport("user32.dll", EntryPoint = "CreateWindowExW", StringMarshalling = StringMarshalling.Utf16)]
    private static partial nint CreateWindowEx(uint extended, string kind, string title, uint style, int x, int y, int width, int height, nint parent, nint menu, nint module, nint more);
    [LibraryImport("user32.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static partial bool DestroyWindow(nint window);
    [LibraryImport("user32.dll")] private static partial uint GetWindowThreadProcessId(nint window, out uint process);
    [LibraryImport("user32.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static partial bool IsWindow(nint window);
    [LibraryImport("user32.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static partial bool IsWindowVisible(nint window);
    [LibraryImport("user32.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static partial bool ShowWindow(nint window, int how);
    [LibraryImport("user32.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static partial bool SetForegroundWindow(nint window);
    [StructLayout(LayoutKind.Sequential)] private struct Edges { public int Left, Top, Right, Bottom; }
    [LibraryImport("user32.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static partial bool GetWindowRect(nint window, out Edges edges);
    [LibraryImport("user32.dll")] private static partial nint SetFocus(nint window);
    [LibraryImport("user32.dll")] private static partial nint SetParent(nint window, nint parent);
    [LibraryImport("user32.dll", EntryPoint = "GetWindowLongPtrW")] private static partial nint GetWindowLongPtr(nint window, int what);
    [LibraryImport("user32.dll", EntryPoint = "SetWindowLongPtrW")] private static partial nint SetWindowLongPtr(nint window, int what, nint to);
    [LibraryImport("user32.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static partial bool SetWindowPos(nint window, nint after, int x, int y, int width, int height, uint how);
    [LibraryImport("user32.dll", EntryPoint = "PostMessageW")] [return: MarshalAs(UnmanagedType.Bool)] private static partial bool PostMessage(nint window, uint message, nint w, nint l);
}
