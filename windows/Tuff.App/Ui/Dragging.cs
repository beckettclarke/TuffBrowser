using System.Runtime.InteropServices;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Tuff.Model;
using Windows.ApplicationModel.DataTransfer;
using Windows.Foundation;

namespace Tuff;

/// <summary>Where something dragged would go, and how to show it: a line between two places (`IsLine`) or an outline around one.
/// `Index` is counted before the move, as `Browser.Move` takes it.</summary>
public sealed record Spot(Rect Mark, bool IsLine, Section Section = Section.Tabs, Folder? Folder = null, int Index = int.MaxValue)
{
    /// <summary>Dropped on the middle of a tab: the two side by side.</summary>
    public Tab? Beside { get; init; }
    /// <summary>Dropped on a page: this pane.</summary>
    public int? Pane { get; init; }
    /// <summary>A closed folder that opens if the pointer stays.</summary>
    public Folder? Opens { get; init; }
}

/// <summary>A tab or folder that can be picked up: after a few points' movement the press becomes a drag, and its click doesn't count.</summary>
public abstract partial class DragRow : PlainButton
{
    private readonly MainWindow _from;
    private Point? _pressed;
    private bool _dragging, _releasing;
    public double Indent { get; protected set; }
    public abstract PinnedItem Item { get; }

    protected DragRow(MainWindow window)
    {
        _from = window;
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
        if (!_dragging) { _dragging = true; Opacity = 0.4; TabDrag.Begin(_from, Item); }
        TabDrag.Move(e.GetCurrentPoint(null).Position);
    }

    protected override void OnPointerReleased(PointerRoutedEventArgs e)
    {
        var wasDragging = _dragging;
        _pressed = null;
        // This is where the click comes from, and where the row lets go of the pointer, which isn't losing it.
        _releasing = true;
        base.OnPointerReleased(e);
        _dragging = _releasing = false;
        if (!wasDragging) return;
        Opacity = 1;
        TabDrag.Move(e.GetCurrentPoint(null).Position);
        TabDrag.End(drops: true);
    }

    protected override void OnPointerCaptureLost(PointerRoutedEventArgs e)
    {
        base.OnPointerCaptureLost(e);
        _pressed = null;
        if (!_dragging || _releasing) return;
        Opacity = 1;
        TabDrag.End(drops: false);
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

/// <summary>The drag going on, which may leave the window it began in for another.</summary>
public static partial class TabDrag
{
    private static MainWindow? s_from, s_over;
    private static PinnedItem? s_item;
    private static Spot? s_spot;
    private static readonly List<Folder> s_opened = [];
    private static DispatcherTimer? s_opens;
    private static Folder? s_opening;

    public static void Begin(MainWindow from, PinnedItem item) => (s_from, s_item, s_spot) = (from, item, null);

    /// <summary>`at` is in the window it began in.</summary>
    public static void Move(Point at)
    {
        if (s_from is not { } from || s_item is not { } item) return;
        var over = from;
        if (!from.IsInside(at) && GetCursorPos(out var screen) && GetAncestor(WindowFromPoint(screen), 2) is var root)
        {
            over = App.BrowserWindows.FirstOrDefault(w => w.Handle == root);
            if (over is not null && over != from && ScreenToClient(over.Handle, ref screen)) at = new Point(screen.X / over.Scale, screen.Y / over.Scale);
        }
        if (over != from && (from.Browser.IsPrivate || over?.Browser.IsPrivate == true || item is Folder)) over = null;
        Show(over, item, at);
    }

    /// <summary>For debug scripts as well, which have no pointer.</summary>
    public static void Show(MainWindow? over, PinnedItem item, Point at)
    {
        if (s_over is not null && s_over != over) s_over.HideDrag();
        s_over = over;
        s_spot = over?.ShowDrag(item, s_from!, at);
        Wait(s_spot?.Opens);
    }

    public static void End(bool drops)
    {
        var (from, over, item, spot) = (s_from, s_over, s_item, s_spot);
        (s_from, s_over, s_item, s_spot) = (null, null, null, null);
        Wait(null);
        over?.HideDrag();
        if (drops && spot is not null && item is not null && over is not null) over.Put(spot, item, from!);
        // Folders that opened for the drag close again, but for the one it was dropped in.
        foreach (var folder in s_opened) if (folder != spot?.Folder && spot?.Folder?.AllFolders.Contains(folder) != true) folder.IsOpen = false;
        if (s_opened.Count > 0) from?.Browser.Edited();
        s_opened.Clear();
    }

    private static void Wait(Folder? folder)
    {
        if (folder == s_opening) return;
        s_opening = folder;
        s_opens ??= Timer();
        s_opens.Stop();
        if (folder is not null) s_opens.Start();
    }

    private static DispatcherTimer Timer()
    {
        var timer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(0.55) };
        timer.Tick += (_, _) =>
        {
            timer.Stop();
            if (s_opening is not { IsOpen: false } folder || s_over is null) return;
            folder.IsOpen = true;
            s_opened.Add(folder);
            s_over.Browser.Edited();
        };
        return timer;
    }

    [StructLayout(LayoutKind.Sequential)] private struct ScreenPoint { public int X, Y; }
    [LibraryImport("user32.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static partial bool GetCursorPos(out ScreenPoint point);
    [LibraryImport("user32.dll")] private static partial nint WindowFromPoint(ScreenPoint point);
    [LibraryImport("user32.dll")] private static partial nint GetAncestor(nint window, uint which);
    [LibraryImport("user32.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static partial bool ScreenToClient(nint window, ref ScreenPoint point);
}

public sealed partial class MainWindow
{
    private readonly Canvas _dragLayer = new() { IsHitTestVisible = false };
    private Border? _ghost, _mark;

    public double Scale => _root.XamlRoot?.RasterizationScale ?? 1;
    public bool IsInside(Point at) => at.X >= 0 && at.Y >= 0 && at.X < _root.ActualWidth && at.Y < _root.ActualHeight;
    /// <summary>Where a view is in the window.</summary>
    public Rect FrameOf(FrameworkElement view) => view.TransformToVisual(_root).TransformBounds(new Rect(0, 0, view.ActualWidth, view.ActualHeight));

    /// <summary>Follows the pointer with what's dragged and shows where it'd go.</summary>
    public Spot? ShowDrag(PinnedItem item, MainWindow from, Point at)
    {
        if (_ghost is null)
        {
            var count = item is Tab t ? from.Browser.Together(t).Count : 1;
            _ghost = new Border { Background = Theme.Panel(), BorderBrush = Theme.Ink(0.2), BorderThickness = new Thickness(1), CornerRadius = new CornerRadius(10), Height = 34, MaxWidth = 220, Padding = new Thickness(12, 0, 12, 0), Opacity = 0.94,
                Child = Views.Text(count > 1 ? $"{count} Tabs" : item is Tab one ? one.DisplayTitle : ((Folder)item).Name, 13, Theme.Ink()) };
            _dragLayer.Children.Add(_ghost);
        }
        Canvas.SetLeft(_ghost, at.X + 10);
        Canvas.SetTop(_ghost, at.Y - 12);
        var spot = SpotAt(item, from, at);
        ShowMark(spot);
        return spot;
    }

    private void ShowMark(Spot? spot)
    {
        if (_mark is not null) _dragLayer.Children.Remove(_mark);
        _mark = null;
        if (spot is not { Mark: { IsEmpty: false } mark }) return;
        var isPane = spot.Pane is not null;
        _mark = new Border
        {
            Width = Math.Max(2, mark.Width), Height = Math.Max(2, mark.Height), CornerRadius = new CornerRadius(spot.IsLine ? 1 : isPane ? Math.Max(8, App.Settings.Current.Theme.CardRadius) : 10),
            Background = spot.IsLine ? Theme.Accent() : Theme.Accent(isPane ? 0.16 : 0.14), BorderBrush = Theme.Accent(0.85), BorderThickness = new Thickness(spot.IsLine ? 0 : isPane ? 2 : 1.5),
        };
        if (isPane)
            _mark.Child = new Border
            {
                Child = Views.Row(7, new Icon("rectangle.split.2x1", 14, Theme.Fixed(new(255, 255, 255))), Views.Text(Browser.VisibleSplit is null ? "Open in Split View" : "Replace this pane", 13, Theme.Fixed(new(255, 255, 255)), bold: true)),
                Background = Theme.Fixed(default, 0.6), CornerRadius = new CornerRadius(17), Padding = new Thickness(14, 8, 14, 8), HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center,
            };
        Canvas.SetLeft(_mark, mark.X);
        Canvas.SetTop(_mark, mark.Y);
        _dragLayer.Children.Insert(0, _mark);
    }

    public void HideDrag()
    {
        _dragLayer.Children.Clear();
        (_ghost, _mark) = (null, null);
    }

    /// <summary>`item` is null for files and links from another program.</summary>
    private Spot? SpotAt(PinnedItem? item, MainWindow? from, Point at)
    {
        if (Prompts.Visibility == Visibility.Visible || _bar.Visibility == Visibility.Visible) return null;
        if (_sidebar.XamlRoot is not null && (!IsHorizontal && Browser.SidebarVisible || _peeking) && FrameOf(_sidebar) is var side && at.X >= side.Left - 8 && at.X <= side.Right + 8) return _sidebar.SpotAt(item, at);
        if (IsHorizontal && _tabs.Visibility == Visibility.Visible && FrameOf(_tabs) is var strip && at.Y < strip.Bottom + 4) return _tabs.SpotAt(item, at);
        // Beside the page showing, or in place of it.
        if (item is not Tab tab || FrameOf(_pages) is var pages && !pages.Contains(at)) return null;
        if (from == this && !Browser.CanPlace(tab) || from != this && Browser.SelectedTab is null) return null;
        var (pane, frame) = _pages.PaneAt(at.X - pages.X);
        return new Spot(new Rect(pages.X + frame.X, pages.Y, frame.Width, frame.Height), false) { Pane = pane };
    }

    /// <summary>Drops what was dragged.</summary>
    public void Put(Spot spot, PinnedItem item, MainWindow from)
    {
        if (item is Folder folder) { Browser.Move(folder, spot.Index, into: spot.Folder); return; }
        var tab = (Tab)item;
        var tabs = from.Browser.Together(tab);
        if (from != this)
        {
            var showing = Browser.SelectedTab;
            Browser.Receive(tabs, from.Browser, spot.Section, spot.Index, spot.Folder);
            if (spot.Pane is not null && showing is not null) Browser.Select(showing);
            BringForward();
        }
        if (spot.Pane is { } pane) Browser.Place(tab, pane);
        else if (spot.Beside is { } beside) Browser.Pair(tab, beside);
        else if (from == this) Browser.Move(tabs, spot.Section, spot.Index, folder: spot.Folder);
    }

    // Files and links from other programs

    private void TakeDrops(FrameworkElement view)
    {
        view.AllowDrop = true;
        view.DragOver += (_, e) =>
        {
            if (!e.DataView.Contains(StandardDataFormats.StorageItems) && !e.DataView.Contains(StandardDataFormats.WebLink)) return;
            e.Handled = true;
            var spot = SpotAt(null, null, e.GetPosition(_root));
            ShowMark(spot);
            e.AcceptedOperation = spot is null ? DataPackageOperation.None : e.DataView.Contains(StandardDataFormats.WebLink) ? DataPackageOperation.Link : DataPackageOperation.Copy;
        };
        view.DragLeave += (_, _) => HideDrag();
        view.Drop += async (_, e) =>
        {
            e.Handled = true;
            var spot = SpotAt(null, null, e.GetPosition(_root));
            HideDrag();
            if (spot is null) return;
            var wait = e.GetDeferral();
            try
            {
                List<string> urls = [];
                if (e.DataView.Contains(StandardDataFormats.StorageItems)) urls.AddRange((await e.DataView.GetStorageItemsAsync()).Where(i => i.Path.Length > 0).Select(i => new Uri(i.Path).AbsoluteUri));
                else if (await e.DataView.GetWebLinkAsync() is { Scheme: "http" or "https" } link) urls.Add(link.AbsoluteUri);
                OpenAt(spot, urls);
            }
            catch (Exception error) { Log.Write($"A drop: {error.Message}"); Toast("exclamationmark.triangle", "Tuff can’t open what was dropped"); }
            finally { wait.Complete(); }
        };
    }

    public void OpenAt(Spot spot, IReadOnlyList<string> urls)
    {
        urls = [.. urls.Where(u => !Torrents.Open(this, u))];
        if (urls.Count == 0) return;
        List<Tab> tabs = [];
        Browser.Batch(() =>
        {
            foreach (var url in urls) tabs.Add(Browser.NewTab(url, select: false));
            Browser.Move(tabs, spot.Section, spot.Index, folder: spot.Folder);
        });
        Browser.Select(tabs[0]);
    }
}
