using System.Numerics;
using Microsoft.UI.Composition;
using Microsoft.UI.Input;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Hosting;
using Microsoft.UI.Xaml.Input;
using Microsoft.Web.WebView2.Core;
using Tuff.Model;
using Windows.Foundation;

namespace Tuff;

/// <summary>A page's rounded card: the web view, with what shows over it (errors, the find bar, the link under the pointer).</summary>
public sealed partial class PageCard : Grid
{
    private readonly Page _page;
    private readonly Theme _theme;
    private readonly RectangleClip _clip;
    private readonly Border _status, _bubble, _outline;
    private readonly TextBlock _statusText, _bubbleText;
    private readonly DispatcherTimer _bubbleTimer = new() { Interval = TimeSpan.FromSeconds(1.2) };
    private FrameworkElement? _error;
    private FindBar? _find;

    public PageCard(Page page)
    {
        (_page, _theme) = (page, page.Window.Theme);
        Background = _theme.Page;
        Children.Add(page.View);

        _statusText = Views.Text("", 12, _theme.Ink(0.85));
        _status = new Border
        {
            Child = _statusText, Background = _theme.Panel(), CornerRadius = new CornerRadius(7), Padding = new Thickness(9, 4, 9, 5), Margin = new Thickness(8), MaxWidth = 560,
            HorizontalAlignment = HorizontalAlignment.Left, VerticalAlignment = VerticalAlignment.Bottom, Visibility = Visibility.Collapsed, IsHitTestVisible = false,
        };
        _bubbleText = Views.Text("", 13, _theme.Ink(), bold: true);
        _bubble = new Border
        {
            Child = _bubbleText, Background = _theme.Panel(), CornerRadius = new CornerRadius(9), Padding = new Thickness(12, 6, 12, 7), Margin = new Thickness(12),
            HorizontalAlignment = HorizontalAlignment.Right, VerticalAlignment = VerticalAlignment.Top, Visibility = Visibility.Collapsed, IsHitTestVisible = false,
        };
        _bubbleTimer.Tick += (_, _) => { _bubbleTimer.Stop(); _bubble.Visibility = Visibility.Collapsed; };
        // The pane with the keyboard, when pages are side by side.
        _outline = new Border { BorderBrush = _theme.Accent(), BorderThickness = new Thickness(2), IsHitTestVisible = false, Visibility = Visibility.Collapsed };
        Children.Add(_status);
        Children.Add(_bubble);
        Children.Add(_outline);

        var visual = ElementCompositionPreview.GetElementVisual(this);
        _clip = visual.Compositor.CreateRectangleClip();
        visual.Clip = _clip;
        SizeChanged += (_, _) => Trim();
        page.Tab.PropertyChanged += TabChanged;
        page.View.GotFocus += (_, _) => { if (page.Window.Browser.SelectedTab != page.Tab && page.Window.Browser.VisibleTabs.Contains(page.Tab)) page.Window.Browser.Select(page.Tab); };
    }

    /// <summary>Its page is gone. The tab stays, and gets another.</summary>
    public void Leave()
    {
        _page.Tab.PropertyChanged -= TabChanged;
        _bubbleTimer.Stop();
    }

    // Loading (Settings → Animations)

    private LoadingBackdropView? _backdrop;
    private LoadingIndicatorView? _loading;
    private double _progress;

    public bool IsWaiting => _backdrop is not null;

    /// <summary>Until the page draws, the card shows what the user chose to look at.</summary>
    public void Wait()
    {
        var theme = App.Settings.Current.Theme;
        if (theme.LoadingBackdrop == LoadingBackdrop.Blank) return;
        _backdrop = new LoadingBackdropView(_theme, theme.LoadingBackdrop, theme.LoadingColorHex);
        // Where a web view is see-through, what's behind the window shows, not what's under it in there. So this goes over it, with the
        // window's own tint.
        if (theme.LoadingBackdrop != LoadingBackdrop.Color) _backdrop.Children.Insert(0, new Border { Background = _page.Window.SurfaceBrush });
        Children.Insert(Children.IndexOf(_page.View) + 1, _backdrop);
        Background = Theme.Clear;
        _page.View.DefaultBackgroundColor = Microsoft.UI.Colors.Transparent;
    }

    public void StopWaiting()
    {
        if (_backdrop is not { } backdrop) return;
        _backdrop = null;
        Background = _theme.Page;
        backdrop.Leave(() => Children.Remove(backdrop));
    }

    public void Progress(double to)
    {
        _progress = to;
        _backdrop?.Progress(to);
        _loading?.Progress(to);
    }

    private void ShowLoading(bool on)
    {
        if (!on)
        {
            if (_loading is not { } done) return;
            _loading = null;
            done.Leave(() => Children.Remove(done));
            return;
        }
        Progress(0.1);
        // The backdrop already says it.
        var style = App.Settings.Current.Theme.LoadingIndicator;
        if (_loading is not null || _backdrop is not null || style == LoadingIndicator.Spinner || _page.IsInternal) return;
        _loading = new LoadingIndicatorView(_theme, style, _radius);
        Children.Insert(Children.IndexOf(_page.View) + 1, _loading);
        _loading.Progress(_progress);
    }

    private double _radius = 12;
    public double Radius { get => _radius; set { _radius = value; _outline.CornerRadius = new CornerRadius(value); Trim(); } }
    /// <summary>In a Peek card, below its title.</summary>
    public bool IsUnderHeader { get; set { field = value; Trim(); } }
    public bool IsOutlined { set => _outline.Visibility = value ? Visibility.Visible : Visibility.Collapsed; }

    private void Trim()
    {
        (_clip.Left, _clip.Top, _clip.Right, _clip.Bottom) = (0, 0, (float)ActualWidth, (float)ActualHeight);
        _clip.BottomLeftRadius = _clip.BottomRightRadius = new Vector2((float)_radius);
        _clip.TopLeftRadius = _clip.TopRightRadius = new Vector2(IsUnderHeader ? 0 : (float)_radius);
    }

    private void TabChanged(object? sender, System.ComponentModel.PropertyChangedEventArgs e)
    {
        if (e.PropertyName == nameof(Tab.IsLoading)) ShowLoading(_page.Tab.IsLoading);
        if (e.PropertyName != nameof(Tab.Status)) return;
        var text = _page.Tab.Status;
        _status.Visibility = string.IsNullOrEmpty(text) ? Visibility.Collapsed : Visibility.Visible;
        if (!string.IsNullOrEmpty(text)) _statusText.Text = text;
    }

    public void ShowBubble(string text)
    {
        _bubbleText.Text = text;
        _bubble.Visibility = Visibility.Visible;
        _bubbleTimer.Stop();
        _bubbleTimer.Start();
    }

    // Suggestions under a field

    public SuggestionList? Suggestions { get; private set; }

    /// <summary>`rect` is the field in the page's own pixels; without one (a field in a frame) the list is at the top.</summary>
    public void ShowSuggestions(SuggestionList list, System.Text.Json.Nodes.JsonArray? rect)
    {
        CloseSuggestions();
        Suggestions = list;
        var (x, y) = (12.0, 12.0);
        list.Measure(new Size(280, 2000));
        if (rect is { Count: 4 })
        {
            var zoom = _page.Tab.Zoom;
            double At(int i) => rect[i]!.GetValue<double>() * zoom;
            x = Math.Clamp(At(0), 8, Math.Max(8, ActualWidth - 288));
            y = At(1) + At(3) + 6;
            // No room under the field: over it.
            if (y + list.DesiredSize.Height > ActualHeight - 8 && At(1) - list.DesiredSize.Height - 6 > 8) y = At(1) - list.DesiredSize.Height - 6;
        }
        list.Margin = new Thickness(x, y, 0, 0);
        Children.Add(list);
    }

    public void CloseSuggestions()
    {
        if (Suggestions is null) return;
        Children.Remove(Suggestions);
        Suggestions = null;
    }

    // Reader

    public Reader? Reader { get; private set; }

    public void ShowReader(Reader reader)
    {
        CloseFind();
        Reader = reader;
        Children.Insert(Children.IndexOf(_page.View) + 1, reader);
        Views.Appear(reader, fromY: 0, fromScale: 1);
    }

    public void CloseReader()
    {
        if (Reader is not { } reader) return;
        CloseFind();
        Reader = null;
        Children.Remove(reader);
        reader.Close();
        _page.View.Focus(FocusState.Programmatic);
    }

    // Developer tools

    public Inspector? Inspector { get; set; }
    /// <summary>The window its developer tools were given, if they were (it may be gone).</summary>
    public nint DetachedInspector { get; set; }

    /// <summary>Opens the developer tools in the card; `toggle` closes them if they're open.</summary>
    public async void Inspect(bool toggle = false)
    {
        if (Inspector is { } open) { if (toggle) open.Close(); return; }
        if (_page.Core is null) return;
        var inspector = Inspector = new Inspector(_page);
        Children.Add(inspector);
        inspector.Arrange();
        if (!await inspector.Open()) inspector.Close();
    }

    // Find

    public void Find(int move = 0)
    {
        if (_find is null)
        {
            _find = new FindBar(_page);
            Children.Add(_find);
        }
        _find.Open(move);
    }

    public void CloseFind()
    {
        if (_find is null) return;
        _find.Stop();
        Children.Remove(_find);
        _find = null;
        _page.View.Focus(FocusState.Programmatic);
    }

    public bool IsFinding => _find is not null;

    // Errors

    public void ShowError(string symbol, string title, string text, string action, Action run, string? second = null, Action? runSecond = null)
    {
        HideError();
        var ink = _theme.PagesAreDark ? new Rgb(255, 255, 255) : new Rgb(20, 20, 22);
        PlainButton Button(string label, Action go, double opacity)
        {
            var button = new PlainButton
            {
                Content = Views.Text(label, 13, _theme.Fixed(ink), bold: true).At(16, 0, 16, 1), Height = 32, CornerRadius = new CornerRadius(16),
                Rest = _theme.Fixed(ink, opacity), Hover = _theme.Fixed(ink, opacity + 0.08),
            };
            button.Click += (_, _) => go();
            return button;
        }
        var buttons = Views.Row(8, Button(action, run, 0.12));
        buttons.HorizontalAlignment = HorizontalAlignment.Center;
        if (second is not null) buttons.Children.Add(Button(second, runSecond!, 0.04));
        var heading = Views.Text(title, 20, _theme.Fixed(ink), bold: true, wrap: true);
        var body = Views.Text(text, 13.5, _theme.Fixed(ink, 0.65), wrap: true);
        heading.TextAlignment = body.TextAlignment = TextAlignment.Center;
        var column = Views.Column(10, new Icon(symbol, 34, _theme.Fixed(ink, 0.5)) { HorizontalAlignment = HorizontalAlignment.Center }.At(bottom: 4), heading, body, buttons.At(top: 8));
        column.MaxWidth = 420;
        column.VerticalAlignment = VerticalAlignment.Center;
        _error = new Grid { Background = _theme.Page, Padding = new Thickness(24), Children = { column } };
        StopWaiting();
        Children.Insert(Children.IndexOf(_page.View) + 1, _error);
    }

    public void HideError()
    {
        if (_error is null) return;
        Children.Remove(_error);
        _error = null;
    }
}

/// <summary>Where pages show: one, or several side by side. Every awake tab's card stays in here, laid out only while it shows:
/// moving a web view to another parent makes it draw again from nothing.</summary>
public sealed partial class PageArea : Panel
{
    private const double Gap = 8;
    private readonly MainWindow _window;
    private readonly List<Splitter> _splitters = [];
    private List<PageCard> _shown = [];
    private List<double> _weights = [];

    public PageArea(MainWindow window)
    {
        _window = window;
        Background = Theme.Clear;
    }

    public void Add(PageCard card)
    {
        card.Visibility = Visibility.Collapsed;
        Children.Add(card);
    }

    public void Remove(PageCard card)
    {
        Children.Remove(card);
        _shown.Remove(card);
    }

    private PeekCard? _peek;
    private double _radius = 12;

    /// <summary>A page in a card over the others, or none. Its own card stays in here when it goes.</summary>
    public void ShowPeek(PeekCard? peek)
    {
        if (_peek is { } old)
        {
            Children.Remove(old);
            old.Leave();
            SetZIndex(old.Page.Card, 0);
            old.Page.Card.IsUnderHeader = false;
        }
        _peek = peek;
        if (peek is null) return;
        peek.Radius = peek.Page.Card.Radius = Math.Max(10, _radius + 2);
        peek.Page.Card.IsUnderHeader = true;
        peek.Page.Card.Visibility = Visibility.Visible;
        SetZIndex(peek, 10);
        SetZIndex(peek.Page.Card, 11);
        Children.Add(peek);
        InvalidateMeasure();
    }

    private static void SetZIndex(UIElement element, int to) => Canvas.SetZIndex(element, to);

    public void Show(IReadOnlyList<Page> pages, IReadOnlyList<double> weights, double radius)
    {
        var cards = pages.Select(p => p.Card).ToList();
        _radius = radius;
        foreach (var card in Children.OfType<PageCard>())
        {
            if (card == _peek?.Page.Card) continue;
            card.Visibility = cards.Contains(card) ? Visibility.Visible : Visibility.Collapsed;
            card.Radius = radius;
        }
        (_shown, _weights) = (cards, [.. weights]);
        while (_splitters.Count > Math.Max(0, cards.Count - 1)) { Children.Remove(_splitters[^1]); _splitters.RemoveAt(_splitters.Count - 1); }
        while (_splitters.Count < cards.Count - 1)
        {
            var splitter = new Splitter(this, _splitters.Count);
            _splitters.Add(splitter);
            Children.Add(splitter);
        }
        InvalidateMeasure();
        InvalidateArrange();
    }

    /// <summary>Drags the line after pane `index`.</summary>
    private void Resize(int index, double x)
    {
        if (_window.Browser.CurrentSpace.Split is not { } split || index + 1 >= split.Weights.Count) return;
        var width = ActualWidth - Gap * (_shown.Count - 1);
        var before = split.Weights.Take(index).Sum() * width + Gap * index;
        var both = split.Weights[index] + split.Weights[index + 1];
        var least = Math.Min(0.15, both / 2);
        if (width <= 0) return;
        var share = Math.Clamp((x - before) / width, least, both - least);
        (split.Weights[index], split.Weights[index + 1]) = (share, both - share);
        _weights = [.. split.Weights];
        InvalidateArrange();
    }

    protected override Size MeasureOverride(Size available)
    {
        var size = new Size(double.IsInfinity(available.Width) ? 800 : available.Width, double.IsInfinity(available.Height) ? 600 : available.Height);
        foreach (var (card, frame) in Frames(size)) card.Measure(new Size(frame.Width, frame.Height));
        foreach (var splitter in _splitters) splitter.Measure(new Size(Gap, size.Height));
        if (_peek is { } peek)
        {
            var inside = peek.Place(size);
            peek.Measure(size);
            if (!_shown.Contains(peek.Page.Card)) peek.Page.Card.Measure(new Size(inside.Width, inside.Height));
        }
        return size;
    }

    protected override Size ArrangeOverride(Size size)
    {
        var frames = Frames(size).ToList();
        foreach (var (card, frame) in frames) card.Arrange(frame);
        for (var i = 0; i < _splitters.Count && i < frames.Count; i++) _splitters[i].Arrange(new Rect(frames[i].Frame.Right, 0, Gap, size.Height));
        if (_peek is { } peek)
        {
            peek.Arrange(new Rect(0, 0, size.Width, size.Height));
            if (!_shown.Contains(peek.Page.Card)) peek.Page.Card.Arrange(peek.Place(size));
        }
        return size;
    }

    /// <summary>The pane a tab dropped there takes: with one page, the half it would share with it.</summary>
    public (int Pane, Rect Frame) PaneAt(double x)
    {
        var size = new Size(ActualWidth, ActualHeight);
        var frames = Frames(size).Select(f => f.Frame).ToList();
        if (frames.Count < 2) return x < ActualWidth / 2 ? (0, new(0, 0, ActualWidth / 2, ActualHeight)) : (1, new(ActualWidth / 2, 0, ActualWidth / 2, ActualHeight));
        var pane = frames.FindIndex(f => x <= f.Right + Gap / 2);
        return (pane < 0 ? frames.Count - 1 : pane, frames[pane < 0 ? ^1 : pane]);
    }

    private IEnumerable<(PageCard Card, Rect Frame)> Frames(Size size)
    {
        double x = 0, width = Math.Max(0, size.Width - Gap * (_shown.Count - 1)), total = _weights.Sum();
        for (var i = 0; i < _shown.Count; i++)
        {
            var part = Math.Round(width * (total > 0 && i < _weights.Count ? _weights[i] / total : 1.0 / _shown.Count));
            if (i == _shown.Count - 1) part = Math.Max(0, size.Width - x);
            yield return (_shown[i], new Rect(x, 0, part, size.Height));
            x += part + Gap;
        }
    }

    private sealed partial class Splitter : Grid
    {
        public Splitter(PageArea area, int index)
        {
            Background = Theme.Clear;
            ProtectedCursor = InputSystemCursor.Create(InputSystemCursorShape.SizeWestEast);
            PointerPressed += (_, e) => { CapturePointer(e.Pointer); e.Handled = true; };
            PointerMoved += (_, e) => { if (PointerCaptures?.Count > 0) area.Resize(index, e.GetCurrentPoint(area).Position.X); };
            PointerReleased += (_, e) => { ReleasePointerCapture(e.Pointer); area._window.Browser.Edited(); };
            DoubleTapped += (_, _) => { area._window.Browser.CurrentSpace.Split?.EvenOut(); area._window.Browser.Edited(); };
        }
    }
}

/// <summary>Finds text in a page.</summary>
public sealed partial class FindBar : Grid
{
    private readonly Page _page;
    /// <summary>The page's, or its reader's.</summary>
    private readonly CoreWebView2? _core;
    private readonly TextBox _field;
    private readonly TextBlock _count;
    private bool _listening;
    private string _searched = "";

    public FindBar(Page page)
    {
        _page = page;
        _core = page.Card.Reader is { } reader ? reader.Core : page.Core;
        var theme = page.Window.Theme;
        _field = Fields.Box(theme, "Find in page", 13);
        _field.Width = 190;
        _count = Views.Text("", 11.5, theme.Ink(0.55));
        _field.TextChanged += (_, _) => _ = Search();
        _field.PreviewKeyDown += (_, e) =>
        {
            if (e.Key == Windows.System.VirtualKey.Enter) { Move(Views.IsShiftDown ? -1 : 1); e.Handled = true; }
            if (e.Key == Windows.System.VirtualKey.Escape) { Close(); e.Handled = true; }
        };
        var row = Views.Row(4, new Icon("magnifyingglass", 14, theme.Ink(0.5)).At(4, 0, 4), _field, _count.At(right: 4),
            Views.IconButton(theme, "chevron.up", App.Shortcuts.Help("findPrevious"), () => Move(-1), 26, 13),
            Views.IconButton(theme, "chevron.down", App.Shortcuts.Help("findNext"), () => Move(1), 26, 13),
            Views.IconButton(theme, "xmark", "Close (Esc)", Close, 26, 13));
        Children.Add(new Border
        {
            Child = row, Background = theme.Panel(), BorderBrush = theme.Ink(0.14), BorderThickness = new Thickness(1), CornerRadius = new CornerRadius(12), Padding = new Thickness(6, 4, 6, 4),
        });
        HorizontalAlignment = HorizontalAlignment.Right;
        VerticalAlignment = VerticalAlignment.Top;
        Margin = new Thickness(12);
        Views.Appear(this);
    }

    public void Open(int move)
    {
        if (move != 0 && _field.Text.Length > 0) { Move(move); return; }
        _field.Focus(FocusState.Programmatic);
        _field.SelectAll();
    }

    private async Task Search()
    {
        if (_core is not { } core) return;
        var text = _searched = _field.Text;
        if (text.Length == 0) { core.Find.Stop(); _count.Text = ""; return; }
        if (!_listening)
        {
            _listening = true;
            core.Find.MatchCountChanged += (_, _) => Count();
            core.Find.ActiveMatchIndexChanged += (_, _) => Count();
        }
        var options = (await App.Engine.Environment).CreateFindOptions();
        options.FindTerm = text;
        options.ShouldHighlightAllMatches = true;
        options.SuppressDefaultFindDialog = true;
        if (text != _searched) return;
        try { await core.Find.StartAsync(options); }
        catch (Exception e) { Log.Write($"Find: {e.Message}"); }
        Count();
    }

    private void Count()
    {
        if (_core is not { } core) return;
        var total = core.Find.MatchCount;
        _count.Text = _field.Text.Length == 0 ? "" : total <= 0 ? "None" : $"{Math.Max(1, core.Find.ActiveMatchIndex)} of {total}";
    }

    private void Move(int by)
    {
        if (by > 0) _core?.Find.FindNext(); else _core?.Find.FindPrevious();
    }

    /// <summary>What it found isn't marked any more.</summary>
    public void Stop()
    {
        try { _core?.Find.Stop(); }
        catch (System.Runtime.InteropServices.COMException) { }  // The page is gone.
    }

    private void Close() => _page.Card.CloseFind();
}
