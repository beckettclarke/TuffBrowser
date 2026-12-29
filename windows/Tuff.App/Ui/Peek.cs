using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Tuff.Model;
using Windows.Foundation;

namespace Tuff;

/// <summary>Peek: a link opened in a card over the page (Shift+click, or "Open Link in Peek"), for a quick look without leaving
/// the tab. Esc closes it; it can go on to a tab or to split view, keeping its page and history. The tab isn't in any space until
/// then, so the sidebar and the session don't see it. The Mac's Window/Peek.swift.</summary>
public sealed partial class MainWindow
{
    public Page? Peeked { get; private set; }
    /// <summary>The page the user is looking at: the card's, when there's one.</summary>
    public Page? FrontPage => Peeked ?? SelectedPage;

    public void Peek(string url)
    {
        if (App.Settings.Current.Mods.StripTrackingParams) url = App.Cleaner.Clean(url) ?? url;
        if (Peeked is { } open) { open.Navigate(url); return; }
        var page = new Page(this, new Tab { Url = url, Opener = Browser.SelectedTab });
        Peeked = page;
        _pages.Add(page.Card);
        _pages.ShowPeek(new PeekCard(this, page));
        _ = page.Start(url);
        FocusPage();
        DragAreaChanged();
    }

    /// <summary>A web app's pop-up or sign-in window, which has no tab to go in. The site fills it, and it can talk to the page that opened it.</summary>
    public Page PeekPopup(string? url)
    {
        DropPeek();
        var page = new Page(this, new Tab { Url = url, Opener = Browser.SelectedTab });
        Peeked = page;
        _pages.Add(page.Card);
        _pages.ShowPeek(new PeekCard(this, page));
        _ = page.Start(null);
        DragAreaChanged();
        return page;
    }

    /// <summary>Closes the card, once the user has said what to do with changes to a PDF in it.</summary>
    public void ClosePeek() => _ = LeavePeek();

    /// <summary>False when it stays open.</summary>
    public async Task<bool> LeavePeek()
    {
        if (Peeked is { Viewer.Unsaved: not null } page && (!await page.Viewer.MayGo("close it") || Peeked != page)) return false;
        DropPeek();
        return true;
    }

    /// <summary>Closes the card and throws its page away.</summary>
    private void DropPeek()
    {
        if (TakePeek() is not { } page) return;
        if (_fullScreen == page) PageFullScreen(page, false);
        page.Close();
        _pages.Remove(page.Card);
        FocusPage();
    }

    /// <summary>Keeps the page as a tab after the current one, and shows it, or puts it beside the current tab.</summary>
    public async void KeepPeek(bool split = false)
    {
        if (WebApp is not null)
        {
            if (Peeked?.Tab.Url is { } url && await LeavePeek()) WebApps.OpenInTuff(url);
            return;
        }
        var anchor = Browser.SelectedTab;
        if (TakePeek() is not { Tab: var tab }) return;
        Browser.Insert(tab, anchor);
        if (!split || !Browser.SplitWith(tab)) Browser.Select(tab);
    }

    private Page? TakePeek()
    {
        if (Peeked is not { } page) return null;
        Peeked = null;
        _pages.ShowPeek(null);
        return page;
    }

    /// <summary>Closes a page's tab, or the card it's in.</summary>
    public void Close(Page page, bool record = true)
    {
        if (page == Peeked) ClosePeek(); else Browser.Close(page.Tab, record, record ? CloseReason.ByUser : CloseReason.Unattended);
    }

    /// <summary>Its keys while it's open. Null when `keys` aren't.</summary>
    public Command? PeekCommand(string keys) => Peeked is null || _bar.Visibility == Visibility.Visible ? null : keys switch
    {
        "Escape" => PeekCard.CloseCommand, "Ctrl+Enter" => PeekCard.Keep, "Ctrl+Shift+Enter" => PeekCard.Split, _ => null,
    };
}

/// <summary>The card a link is peeked at in: its page's title and address, and what to do with it, over a shade that closes it. The
/// page itself lies over this one's lower part (`PageArea`), so that it can become a tab without its web view moving.</summary>
public sealed partial class PeekCard : Grid
{
    public static readonly Command CloseCommand = new("peekClose", "Close", ""), Keep = new("peekKeep", "Open as Tab", ""), Split = new("peekSplit", "Split View", "");
    private const double HeaderHeight = 46;

    public Page Page { get; }
    private readonly Border _shade, _plate;
    private readonly SiteIcon _icon;
    private readonly TextBlock _title, _host;

    public PeekCard(MainWindow window, Page page)
    {
        Page = page;
        var theme = window.Theme;
        _shade = new Border { Background = theme.Fixed(default, 0.28) };
        _shade.PointerPressed += (_, e) => { e.Handled = true; window.ClosePeek(); };

        _icon = new SiteIcon(theme, 16) { VerticalAlignment = VerticalAlignment.Center };
        _title = Views.Text("", 13, theme.Ink(), bold: true);
        _host = Views.Text("", 11, theme.Ink(0.6));
        var titles = Views.Column(1, _title, _host);
        titles.VerticalAlignment = VerticalAlignment.Center;

        PlainButton Button(string title, string symbol, string keys, bool isMain, Command command)
        {
            var white = theme.Fixed(new(255, 255, 255));
            var (ink, faint) = isMain ? (white, theme.Fixed(new(255, 255, 255), 0.2)) : (theme.Ink(), theme.Ink(0.1));
            var button = new PlainButton
            {
                Content = Views.Row(6, new Icon(symbol, 13, ink), Views.Text(title, 12, ink, bold: true), Views.KeyHint(keys, ink, faint)).At(10, 0, 5), Height = 28, CornerRadius = new CornerRadius(8),
                Rest = isMain ? theme.Accent() : theme.Ink(0.08), Hover = isMain ? theme.Accent(0.85) : theme.Ink(0.14),
            };
            Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(button, title);
            button.Click += (_, _) => window.Run(command.Id);
            return button;
        }
        var buttons = Views.Row(10, Button(window.WebApp is null ? "Open as Tab" : "Open in Tuff", "arrow.up.right.square", "Ctrl+Enter", true, Keep),
            Views.IconButton(theme, "xmark", "Close (Esc)", window.ClosePeek, 26, 12));
        if (window.WebApp is null) buttons.Children.Insert(0, Button("Split View", "rectangle.split.2x1", "Ctrl+Shift+Enter", false, Split));
        var header = Views.Columns("auto,*,auto", _icon, titles.At(left: 10, right: 8), buttons);
        header.Height = HeaderHeight;
        header.Padding = new Thickness(14, 0, 8, 0);
        header.VerticalAlignment = VerticalAlignment.Top;
        _plate = new Border { Background = theme.Panel(), BorderBrush = theme.Ink(0.14), BorderThickness = new Thickness(1), Child = header };
        _plate.PointerPressed += (_, e) => e.Handled = true;

        Children.Add(_shade);
        Children.Add(_plate);
        page.Tab.PropertyChanged += Changed;
        Tell();
        Loaded += (_, _) => { Views.Appear(_plate, fromY: 12, fromScale: 0.96); Views.Appear(page.Card, fromY: 12, fromScale: 0.96); };
    }

    public void Leave() => Page.Tab.PropertyChanged -= Changed;

    private void Changed(object? sender, System.ComponentModel.PropertyChangedEventArgs e)
    {
        if (e.PropertyName is nameof(Tab.DisplayTitle) or nameof(Tab.FaviconUrl) or nameof(Tab.Url)) Tell();
    }

    private void Tell()
    {
        _title.Text = Page.Tab.DisplayTitle;
        _host.Text = Addresses.DisplayHost(Page.Tab.Url ?? "");
        _icon.Show(Page.Tab.FaviconUrl, Page.Tab.Url);
    }

    public double Radius { set => _plate.CornerRadius = _shade.CornerRadius = new CornerRadius(value); }

    /// <summary>Places the card, and says where in it the page goes.</summary>
    public Rect Place(Size size)
    {
        double width = Math.Max(0, Math.Min(size.Width - 80, 1100)), height = Math.Max(HeaderHeight, size.Height - 70);
        double x = (size.Width - width) / 2, y = (size.Height - height) / 2;
        _plate.Margin = new Thickness(x, y, x, y);
        return new Rect(x + 1, y + HeaderHeight + 1, Math.Max(0, width - 2), Math.Max(0, height - HeaderHeight - 2));
    }
}
