using Microsoft.UI.Input;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.Web.WebView2.Core;
using Tuff.Model;

namespace Tuff;

/// <summary>An extension's side panel, on a card to the right of the page, as on the Mac (Window/SidePanelView.swift). One a window, which stays
/// open from tab to tab; where an extension has no panel for a tab it's out of the way until one that has.</summary>
public sealed class SidePanel
{
    private readonly MainWindow _window;
    private WebView2? _view;
    private string _profile = "", _url = "";
    private bool _holds;
    private DateTime _ended;
    private readonly Border _place = new();
    private readonly Border _icon = new() { Width = 16, Height = 16 };
    private readonly TextBlock _title;
    private string? _last;
    private readonly Grid _card;
    private readonly Border _outline = new();
    private readonly Microsoft.UI.Composition.RectangleClip _clip;

    public double Radius { get; set { field = value; Trim(); } }
    private void Trim()
    {
        _outline.CornerRadius = new CornerRadius(Radius);
        (_clip.Right, _clip.Bottom) = ((float)_card.ActualWidth, (float)_card.ActualHeight);
        _clip.TopLeftRadius = _clip.TopRightRadius = _clip.BottomLeftRadius = _clip.BottomRightRadius = new System.Numerics.Vector2((float)Radius);
    }

    public ExtensionRecord? Record { get; private set; }
    public bool IsShown => Card.Visibility == Visibility.Visible;
    public Grid Card { get; }
    /// <summary>It came, went or has another width.</summary>
    public event Action? Changed;

    private sealed partial class Edge : Grid { public Edge() => ProtectedCursor = InputSystemCursor.Create(InputSystemCursorShape.SizeWestEast); }

    public SidePanel(MainWindow window)
    {
        _window = window;
        var theme = window.Theme;
        _title = Views.Text("", 13, theme.Ink(0.85), bold: true);
        var more = Views.IconButton(theme, "ellipsis", "More", () => { }, 26, 14);
        more.Click += (_, _) =>
        {
            if (Record is not { } record) return;
            var menu = new Menu(window).Item("Reload Panel", "arrow.clockwise", () => _view?.CoreWebView2?.Reload());
            foreach (var other in App.Extensions.Running(window.Browser).Where(r => r != record && App.ExtensionHost.PanelUrl(window, r) is not null)) menu.Item($"Show {other.Name}", "sidebar.right", () => Open(other), image: App.Extensions.Icon(other));
            menu.Line().Item("Extension Settings…", "gearshape", () => SettingsWindow.Open("extensions/" + record.Id)).Show(more);
        };
        var close = Views.IconButton(theme, "xmark", App.Shortcuts.Help("toggleSidePanel", "Close Panel"), Close, 26, 11);
        var top = Views.Columns("auto,*,auto,auto", _icon, _title.At(left: 8), more, close);
        (top.Height, top.Padding, top.Background) = (36, new Thickness(11, 0, 5, 0), theme.Panel());
        _card = new Grid { Background = theme.Panel(), Children = { Views.Rows("auto,*", top, _place), _outline } };
        (_outline.BorderBrush, _outline.BorderThickness, _outline.IsHitTestVisible) = (theme.Ink(0.1), new Thickness(1), false);
        var visual = Microsoft.UI.Xaml.Hosting.ElementCompositionPreview.GetElementVisual(_card);
        visual.Clip = _clip = visual.Compositor.CreateRectangleClip();
        _card.SizeChanged += (_, _) => Trim();
        // Its leading edge drags its width.
        var edge = new Edge { Width = 8, Margin = new Thickness(-8, 0, 0, 0), HorizontalAlignment = HorizontalAlignment.Left, Background = Theme.Clear };
        var (from, width) = (0.0, 0.0);
        edge.PointerPressed += (_, e) => { edge.CapturePointer(e.Pointer); (from, width) = (e.GetCurrentPoint(null).Position.X, Card!.Width); };
        edge.PointerMoved += (_, e) =>
        {
            if (edge.PointerCaptures?.Any() != true) return;
            Card!.Width = Math.Clamp(width + from - e.GetCurrentPoint(null).Position.X, 260, 640);
            Changed?.Invoke();
        };
        edge.PointerReleased += (_, e) => { edge.ReleasePointerCapture(e.Pointer); App.Settings.Update(s => s.General.SidePanelWidth = Card!.Width); };
        Card = new Grid { Width = App.Settings.Current.General.SidePanelWidth, HorizontalAlignment = HorizontalAlignment.Right, Visibility = Visibility.Collapsed, Children = { _card, edge } };
        window.Closed += (_, _) => Drop();
    }

    public void Toggle(ExtensionRecord record) { if (Record == record && IsShown) Close(); else Open(record); }

    /// <summary>The one shown last, or the first there is.</summary>
    public void ToggleLast()
    {
        if (Record is not null) { Close(); return; }
        var all = App.Extensions.Running(_window.Browser).Where(r => App.ExtensionHost.PanelUrl(_window, r) is not null).ToList();
        if ((all.FirstOrDefault(r => r.Id == _last) ?? all.FirstOrDefault()) is { } record) Open(record);
        else _window.Toast("sidebar.right", "None of your extensions has a side panel here");
    }

    public void Open(ExtensionRecord record)
    {
        if (Record != record) Drop();
        (Record, _last) = (record, record.Id);
        Follow();
    }

    public void Close()
    {
        Record = null;
        Drop();
        Card.Visibility = Visibility.Collapsed;
        Changed?.Invoke();
        _window.FocusPage();
    }

    /// <summary>An extension brings a tab of another profile to the front itself: its panel, with what it's doing, stays.</summary>
    public void Hold(Action select) { _holds = true; try { select(); } finally { _holds = false; } }

    /// <summary>Another tab, or other options: the panel is the one for now.</summary>
    public async void Follow()
    {
        if (Record is not { } record) return;
        var url = App.ExtensionHost.PanelUrl(_window, record);
        var profile = ExtensionHost.ProfileName(_window.Browser);
        if (url is null)
        {
            if (!App.Extensions.All.Contains(record) || !record.Enabled) { Close(); return; }
            Card.Visibility = Visibility.Collapsed;
            Changed?.Invoke();
            return;
        }
        _title.Text = record.Name;
        _icon.Child = App.Extensions.Icon(record) is { } picture ? new Image { Source = picture } : new Icon("puzzlepiece.extension", 15, _window.Theme.Ink(0.65));
        if (Card.Visibility != Visibility.Visible) { Card.Visibility = Visibility.Visible; Changed?.Invoke(); }
        if (_view is not null && (_profile == profile || _holds))
        {
            if (_url != url) { _url = url; _view.CoreWebView2?.Navigate(url); }
            return;
        }
        Drop();
        (_profile, _url) = (profile, url);
        var view = _view = new WebView2();
        _place.Child = view;
        try
        {
            var environment = await App.Engine.Environment;
            await view.EnsureCoreWebView2Async(environment, Engine.Options(environment, _window.Browser.CurrentProfile));
            if (_view != view) return;
            var core = view.CoreWebView2;
            ExtensionPopup.Prepare(_window, core, record);
            core.ProcessFailed += (_, e) =>
            {
                if (Engine.EndsPage(e)) App.OnUi(() =>
                {
                    if (_view != view) return;
                    // One that ends again at once would do so forever.
                    if (DateTime.UtcNow - _ended < TimeSpan.FromMinutes(1)) { Close(); _window.Toast("exclamationmark.triangle", $"{record.Name}’s panel stopped working"); return; }
                    _ended = DateTime.UtcNow;
                    Restart();
                });
            };
            core.Navigate(_url);
        }
        catch (Exception e) { Log.Write($"Extensions: {record.Name}’s panel: {e.Message}"); }
    }

    /// <summary>The extension started again.</summary>
    public void Restart() { if (Record is null) return; Drop(); Follow(); }

    private void Drop()
    {
        if (_view is not { } view) return;
        (_view, _place.Child) = (null, null);
        try { view.Close(); } catch (Exception e) { Log.Write($"Extensions: closing a panel: {e.Message}"); }
    }
}
