using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Tuff.Model;

namespace Tuff;

/// <summary>What a big release brought: the Mac's Window/WhatsNew.swift. Shown once to someone coming from an older version, and from the Help menu.</summary>
public sealed partial class WhatsNew : Overlay
{
    /// <summary>The release this is about. Raise it, and change what's below, when there is news again.</summary>
    private const string Release = "1.0.0";
    private const string Notes = "https://github.com/beckettclarke/TuffBrowser/releases";

    /// <summary>Whether going from one version to another passes the release this is about.</summary>
    public static bool IsNews(string from, string to) => Parse(from) < Parse(Release) && Parse(to) >= Parse(Release);
    private static Version Parse(string version) => Version.TryParse(version.Split('-')[0], out var parsed) ? parsed : new Version(0, 0);

    private sealed record Feature(string Symbol, Rgb Color, string Title, string Text, string? Page = null);
    private static readonly Feature[] s_features =
    [
        new("music.note", new(236, 72, 128), "Media card", "What’s playing, right in the sidebar: the cover, controls and a little visualizer.", "mods/media"),
        new("square.and.arrow.down", new(38, 112, 233), "Bring everything over", "Bookmarks, history and open tabs from Chrome, Edge, Arc, Firefox and more.", "import"),
        new("macwindow.on.rectangle", new(88, 86, 214), "More than one window", "Drag tabs from one window to another, and reopen the ones you closed."),
        new("app.badge", new(240, 140, 30), "Web apps", "Install any site as an app with its own window and place in the Start menu.", "websites"),
        new("creditcard.fill", new(48, 168, 88), "Addresses & cards", "Fill in a checkout in one go. Saved cards unlock with Windows Hello.", "autofill"),
        new("signature", new(226, 70, 62), "Mark up PDFs", "Highlight, add notes and sign your name, right in the viewer."),
        new("eye", new(32, 160, 168), "Peek", "Shift-click a link to see it in a card over the page. Esc puts it away."),
        new("externaldrive", new(120, 124, 134), "Backup & Restore", "Everything in one file, password-protected if you like, made daily or weekly.", "backup"),
        new("puzzlepiece.extension.fill", new(150, 82, 210), "More extensions", "Install from Chrome’s, Edge’s and Firefox’s stores, and choose which sites each one can see.", "extensions"),
        new("sparkles", new(214, 164, 20), "Animations", "Pick what shows while a page loads, and how fast and bouncy everything moves.", "animations"),
    ];

    private static readonly string[] s_more =
    [
        "Bookmarks page", "Image viewer", "Screenshot cropping", "Your own shortcuts", "Unified tab area", "Tab groups in the tab strip", "Link Routing", "Close Duplicate Tabs", "Your own ad-block rules",
        "Regional filter lists", "Global Privacy Control", "Command-line options", "Jump List", "Horizontal tabs", "Sign-ins kept across a quit",
    ];

    /// <param name="previous">The version they came from, if they did.</param>
    public WhatsNew(MainWindow window, string? previous = null) : base(window, 680, 620)
    {
        var name = previous is null ? Updates.Version : "1.0";
        var pill = new Border
        {
            Height = 24, CornerRadius = new CornerRadius(12), Background = _theme.Ink(0.09), HorizontalAlignment = HorizontalAlignment.Center,
            Child = Views.Row(6, previous is null ? Views.Text("Version", 12, _theme.Ink(0.5)) : Views.Text(previous, 12, _theme.Ink(0.5)), previous is null ? Views.Text(name, 12, _theme.Ink(0.9), bold: true) : Views.Row(6, new Icon("arrow.right", 10, _theme.Ink(0.5)), Views.Text(name, 12, _theme.Ink(0.9), bold: true))).At(11, 0, 11, 1),
        };
        var title = Views.Text(previous is null ? "What’s New in Tuff" : $"Tuff {name} is here", 26, _theme.Ink(), bold: true);
        var line = Views.Text(previous is null ? "Click one to find it in Settings." : "The biggest update yet. Here’s what’s new.", 13.5, _theme.Ink(0.6));
        foreach (var text in new[] { title, line }) text.HorizontalAlignment = HorizontalAlignment.Center;

        var chips = new StackPanel { Spacing = 7 };
        // As many to a row as fit, at about seven units a letter.
        StackPanel? row = null;
        var used = double.MaxValue;
        foreach (var each in s_more)
        {
            var width = each.Length * 6.4 + 24;
            if (used + width > 600) { row = Views.Row(7); chips.Children.Add(row); used = 0; }
            row!.Children.Add(new Border { Height = 26, CornerRadius = new CornerRadius(13), Background = _theme.Ink(0.06), Child = Views.Text(each, 12, _theme.Ink(0.75)).At(11, 0, 11, 1) });
            used += width + 7;
        }
        var content = Views.Column(0, new LogoTile(84), pill.At(top: 16), title.At(top: 10), line.At(top: 4), Views.Cells(2, s_features.Select(Tile), 9).At(top: 22), Views.Text("And lots more", 13, _theme.Ink(0.6), bold: true).At(4, 20, 0, 9), chips);
        var notes = new PlainButton { Content = Views.Row(6, Views.Text("Release Notes", 13, _theme.Ink(0.7)).At(bottom: 1), new Icon("arrow.up.right", 10, _theme.Ink(0.6))).At(12, 0, 12), Height = 32, CornerRadius = new CornerRadius(16), Hover = _theme.Ink(0.08), HorizontalAlignment = HorizontalAlignment.Left };
        AutomationProperties.SetName(notes, "Release Notes");
        notes.Click += (_, _) => { Cancel(); _window.Browser.NewTab(Notes); };
        var start = Main("Start Browsing", Go);
        start.HorizontalAlignment = HorizontalAlignment.Right;
        start.Loaded += (_, _) => start.Focus(FocusState.Programmatic);
        Card.Child = Views.Rows("*,66", new ScrollViewer { Content = content.At(32, 28, 32, 24), VerticalScrollBarVisibility = ScrollBarVisibility.Auto },
            new Grid { Padding = new Thickness(20, 0, 20, 0), BorderBrush = _theme.Ink(0.08), BorderThickness = new Thickness(0, 1, 0, 0), Children = { notes, start } });
    }

    private FrameworkElement Tile(Feature feature)
    {
        var top = Views.Text(feature.Title, 13.5, _theme.Ink(), bold: true);
        var words = Views.Column(2, feature.Page is null ? top : Views.Row(5, top, new Icon("chevron.right", 9, _theme.Ink(0.45))), Views.Text(feature.Text, 12, _theme.Ink(0.6), wrap: true));
        var badge = new Border { Width = 34, Height = 34, CornerRadius = new CornerRadius(9), Background = Shaded(feature.Color), VerticalAlignment = VerticalAlignment.Top, Child = new Icon(feature.Symbol, 17, _theme.Fixed(new(255, 255, 255))) { HorizontalAlignment = HorizontalAlignment.Center } };
        var tile = new PlainButton { Content = Views.Columns("auto,*", badge, words.At(left: 11)).At(11, 11, 11, 12), CornerRadius = new CornerRadius(12), Rest = _theme.Ink(0.04), Hover = _theme.Ink(feature.Page is null ? 0.04 : 0.09), HorizontalAlignment = HorizontalAlignment.Stretch, IsTabStop = feature.Page is not null };
        AutomationProperties.SetName(tile, $"{feature.Title}. {feature.Text}");
        if (feature.Page is not { } page) return tile;
        ToolTipService.SetToolTip(tile, "Open in Settings");
        tile.Click += (_, _) => { Cancel(); _window.OpenSettings(page); };
        return tile;
    }

    protected override void Go() => Cancel();
    protected override void Cancel()
    {
        _window.CloseOverlay(this);
        if (_window.Browser.AllTabs.All(t => t.IsBlank)) _window.Run("newTab");
    }
}
