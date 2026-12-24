using System.ComponentModel;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Tuff.Model;

namespace Tuff;

/// <summary>A web app's title bar: its menu, Back, Forward and Reload, the page's title (and the site, while the window is away on another one,
/// such as a sign-in page), and Open in Tuff. The Mac's WebAppTitleBar.</summary>
public sealed partial class AppBar : Grid
{
    /// <summary>Windows' own three buttons are to the right of it.</summary>
    private const double WindowButtons = 142;

    private readonly MainWindow _window;
    private readonly WebApp _app;
    private readonly PlainButton _back, _forward, _reload;
    private readonly TextBlock _title, _host;
    private readonly StackPanel _where;
    private readonly Icon _lock;
    private Tab? _tab;

    public FrameworkElement[] Buttons { get; }

    public AppBar(MainWindow window, WebApp app)
    {
        (_window, _app) = (window, app);
        var theme = window.Theme;
        PlainButton Button(string symbol, string help, Action run, double icon = 14) => Views.IconButton(theme, symbol, help, run, 28, icon);
        string Help(string title, string id) => App.Shortcuts.Keys(id) is { } keys ? $"{title} ({keys})" : title;
        PlainButton menu = null!;
        menu = Button("line.3.horizontal", "Menu", () => ShowMenu(window, app, menu));
        _back = Button("chevron.left", Help("Back", "back"), () => window.Run("back"));
        _forward = Button("chevron.right", Help("Forward", "forward"), () => window.Run("forward"));
        _reload = Button("arrow.clockwise", Help("Reload", "reload"), () => window.Run(_tab?.IsLoading == true ? "stop" : "reload"));
        var open = Button("arrow.up.forward.square", $"Open in Tuff ({OpenKeys})", () => Leave(window));
        Buttons = [menu, _back, _forward, _reload, open];

        _title = Views.Text("", 12, theme.Ink(0.86), bold: true);
        _title.HorizontalAlignment = HorizontalAlignment.Center;
        _host = Views.Text("", 10, theme.Ink(0.55));
        _lock = new Icon("lock.fill", 8, theme.Ink(0.55));
        _where = Views.Row(3, _lock, _host);
        _where.HorizontalAlignment = HorizontalAlignment.Center;
        var titles = Views.Column(-1, _title, _where);
        titles.VerticalAlignment = VerticalAlignment.Center;
        titles.IsHitTestVisible = false;
        // In the middle of the window, however many buttons are on either side.
        titles.Margin = new Thickness(WindowButtons + 34, 0, WindowButtons + 34, 0);
        var left = Views.Row(2, menu, _back, _forward, _reload).At(left: 6);
        left.HorizontalAlignment = HorizontalAlignment.Left;
        open.HorizontalAlignment = HorizontalAlignment.Right;
        Children.Add(titles);
        Children.Add(left);
        Children.Add(open.At(right: WindowButtons));
        Follow(window.Browser.SelectedTab);
    }

    public void Follow(Tab? tab)
    {
        if (_tab is not null) _tab.PropertyChanged -= Changed;
        _tab = tab;
        if (_tab is not null) _tab.PropertyChanged += Changed;
        Show();
    }

    private void Changed(object? sender, PropertyChangedEventArgs e)
    {
        if (e.PropertyName is nameof(Tab.DisplayTitle) or nameof(Tab.Url) or nameof(Tab.CanGoBack) or nameof(Tab.CanGoForward) or nameof(Tab.IsLoading)) Show();
    }

    private void Show()
    {
        _title.Text = _tab is { Title.Length: > 0 } ? _tab.DisplayTitle : _app.Name;
        var isAway = !_app.Keeps(_tab?.Url);
        _where.Visibility = isAway ? Visibility.Visible : Visibility.Collapsed;
        if (isAway) { _host.Text = Addresses.DisplayHost(_tab!.Url!); _lock.Visibility = _tab.Url!.StartsWith("https:", StringComparison.Ordinal) ? Visibility.Visible : Visibility.Collapsed; }
        (_back.IsEnabled, _forward.IsEnabled) = (_tab?.CanGoBack == true, _tab?.CanGoForward == true);
        (_back.Opacity, _forward.Opacity) = (_back.IsEnabled ? 1 : 0.4, _forward.IsEnabled ? 1 : 0.4);
        ((Icon)_reload.Content).Symbol = _tab?.IsLoading == true ? "xmark" : "arrow.clockwise";
    }

    // Its commands

    public const string OpenKeys = "Ctrl+Shift+O", HomeKeys = "Alt+Home";

    /// <summary>What an app's one page can do. The rest of Tuff's commands are about tabs, and leave their keys to the page.</summary>
    private static readonly HashSet<string> s_commands = ["closeTab", "closeWindow", "quit", "savePage", "share", "print", "find", "findNext", "findPrevious", "copyLink", "copyCleanLink", "copyMarkdown", "reload", "reloadHard", "stop",
        "zoomReset", "zoomIn", "zoomOut", "fullScreen", "screenshot", "screenshotVisible", "screenshotArea", "translate", "pictureInPicture", "devTools", "back", "forward", "minimize", "maximize", "mute", "downloads", "reader", "taskManager", "peekClose", "peekKeep"];
    public static bool Allows(string id) => s_commands.Contains(id);

    public static void Leave(MainWindow window) { if (window.FrontPage?.Tab.Url is { } url) WebApps.OpenInTuff(url); }
    public static void Home(MainWindow window, WebApp app) => window.SelectedPage?.Navigate(app.StartUrl);

    public static void ShowMenu(MainWindow window, WebApp app, FrameworkElement at) => new Menu(window)
        .Item("Open Tuff", "macwindow", () => App.TuffWindow().BringForward()).Item("Open Page in Tuff", "arrow.up.forward.square", () => Leave(window), OpenKeys).Line()
        .Command("copyLink").Command("share").Line()
        .Item("Home", "house", () => Home(window, app), HomeKeys).Command("reload").Line()
        .Command("find").Command("print").Command("savePage").Command("screenshot").Command("translate", window.SelectedPage?.Translation.Title).Command("pictureInPicture").Line()
        .Command("zoomIn").Command("zoomOut").Command("zoomReset").Command("fullScreen").Line()
        .Command("devTools", enabled: App.Settings.Current.Advanced.WebInspector)
        .Item($"Uninstall {Menu.Short(app.Name)}…", "trash", () => _ = WebApps.Uninstall(app, window.Prompts)).Line()
        .Command("closeWindow")
        .Show(at);
}
