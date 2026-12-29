using Microsoft.UI;
using Microsoft.UI.Text;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Documents;
using Microsoft.UI.Xaml.Media;
using Tuff.Model;
using Windows.Graphics;
using Windows.System;

namespace Tuff;

/// <summary>The one window updates show: checking, what's new, how far the download is, and restarting. The Mac's is Flint's.</summary>
public sealed partial class UpdateWindow : Window
{
    private static UpdateWindow? s_open;
    private readonly Theme _theme = new();
    private readonly Grid _place = new();
    private UpdatePhase? _shown;
    private TextBlock? _status;
    private ProgressBar? _bar;

    private static Updates Updates => App.Updates;
    /// <summary>For debug scripts.</summary>
    public static UpdateWindow? Shown => s_open;

    public static void Open(bool activate = true)
    {
        s_open ??= new UpdateWindow();
        if (activate) s_open.Activate(); else s_open.AppWindow.Show(activateWindow: false);
    }

    public static new void Close() => (s_open as Window)?.Close();

    private UpdateWindow()
    {
        Title = "Software Update";
        ExtendsContentIntoTitleBar = true;
        SystemBackdrop = new MicaBackdrop { Kind = Microsoft.UI.Composition.SystemBackdrops.MicaKind.BaseAlt };
        AppWindow.SetIcon(Paths.Beside("Tuff.ico"));
        if (AppWindow.Presenter is OverlappedPresenter presenter) (presenter.IsMaximizable, presenter.IsMinimizable, presenter.IsResizable) = (false, false, false);
        _theme.Apply(Rgb.Parse(App.Settings.Current.Theme.UseSpaceColors ? App.MainBrowser.CurrentSpace.Color : App.Settings.Current.Theme.TintHex), true);
        var drag = new Grid { Height = 36, VerticalAlignment = VerticalAlignment.Top, Background = Theme.Clear };
        var root = new Grid { RequestedTheme = _theme.ElementTheme, Children = { new Border { Background = _theme.TintAt(0.6) }, _place, drag } };
        Content = root;
        SetTitleBar(drag);
        var bar = AppWindow.TitleBar;
        bar.ButtonBackgroundColor = bar.ButtonInactiveBackgroundColor = Colors.Transparent;
        bar.ButtonForegroundColor = bar.ButtonHoverForegroundColor = _theme.InkColor;
        bar.ButtonHoverBackgroundColor = global::Windows.UI.Color.FromArgb(30, _theme.InkColor.R, _theme.InkColor.G, _theme.InkColor.B);
        root.KeyDown += (_, e) =>
        {
            if (e.Key == VirtualKey.Escape) { e.Handled = true; if (Updates.Phase == UpdatePhase.Downloading) Updates.CancelDownload(); else Close(); }
        };
        Keyboard.Watch(this);
        Updates.Changed += Draw;
        Closed += (_, _) => { Updates.Changed -= Draw; s_open = null; Updates.WindowClosed(); };
        Draw();
    }

    private void Draw()
    {
        if (_shown == Updates.Phase && _shown == UpdatePhase.Downloading) { Advance(); return; }
        // It's on its way out.
        if (Updates.Phase == UpdatePhase.Idle) return;
        _shown = Updates.Phase;
        _place.Children.Clear();
        var isSmall = Updates.Phase is UpdatePhase.Checking or UpdatePhase.UpToDate or UpdatePhase.Failed;
        _place.Children.Add(isSmall ? Small() : Release());
        Fit(isSmall ? 360 : 580, isSmall ? 300 : 500);
    }

    private void Fit(int width, int height)
    {
        var scale = App.ActiveWindow?.Content.XamlRoot?.RasterizationScale ?? 1;
        var size = new SizeInt32((int)(width * scale), (int)(height * scale));
        if (AppWindow.ClientSize is var now && now.Width == size.Width && now.Height == size.Height) return;
        AppWindow.ResizeClient(size);
        var area = DisplayArea.GetFromWindowId((App.ActiveWindow?.AppWindow ?? AppWindow).Id, DisplayAreaFallback.Nearest).WorkArea;
        AppWindow.Move(new PointInt32(area.X + (area.Width - size.Width) / 2, area.Y + (area.Height - size.Height) / 3));
    }

    private PlainButton Button(string title, string? keys, Action run, bool isMain = false)
    {
        var text = isMain ? _theme.Fixed(new(255, 255, 255)) : _theme.Ink();
        var words = Views.Row(8, Views.Text(title, 13, text, bold: true).At(bottom: 1));
        if (keys is not null) words.Children.Add(Views.KeyHint(keys, text, isMain ? _theme.Fixed(new(255, 255, 255), 0.18) : _theme.Ink(0.12)));
        words.HorizontalAlignment = HorizontalAlignment.Center;
        var button = new PlainButton
        {
            Content = words.At(16, 0, keys is null ? 16 : 6), Height = 30, CornerRadius = new CornerRadius(15),
            Rest = isMain ? _theme.Fixed(_theme.Tint.Accent()) : _theme.Ink(0.1), Hover = isMain ? _theme.Fixed(_theme.Tint.Accent().Mix(new(255, 255, 255), 0.12)) : _theme.Ink(0.16),
        };
        button.Click += (_, _) => run();
        if (isMain) button.Loaded += (_, _) => button.Focus(FocusState.Programmatic);
        return button;
    }

    private StackPanel Small()
    {
        var (title, message) = Updates.Phase switch
        {
            UpdatePhase.Checking => ("Checking for Updates…", "Looking for a newer version of Tuff."),
            UpdatePhase.UpToDate => ("You’re Up to Date", $"Tuff {Updates.Version} is the latest version."),
            _ => (Updates.Title, Updates.Message),
        };
        var words = Views.Text(message, 12, _theme.Ink(0.65), wrap: true);
        (words.TextAlignment, words.MaxLines) = (TextAlignment.Center, 5);
        var column = Views.Column(0, Views.AppIcon(76).At(bottom: 16), Views.Text(title, 15, _theme.Ink(), bold: true), words.At(top: 5));
        foreach (var child in column.Children.OfType<FrameworkElement>()) child.HorizontalAlignment = HorizontalAlignment.Center;
        var buttons = Views.Row(10);
        buttons.HorizontalAlignment = HorizontalAlignment.Center;
        switch (Updates.Phase)
        {
            case UpdatePhase.Checking: column.Children.Add(new ProgressRing { Width = 18, Height = 18, Foreground = _theme.Accent() }.At(top: 14)); buttons.Children.Add(Button("Cancel", "Esc", Close)); break;
            case UpdatePhase.UpToDate: buttons.Children.Add(Button("OK", "Enter", Close, isMain: true)); break;
            default: buttons.Children.Add(Button("Close", "Esc", Close)); buttons.Children.Add(Button("Try Again", "Enter", Updates.CheckNow, isMain: true)); break;
        }
        column.Children.Add(buttons.At(top: 20));
        return column.At(28, 40, 28, 0);
    }

    private Grid Release()
    {
        var release = Updates.Release!;
        var version = release.Version.ToString();
        var isReady = Updates.Phase is UpdatePhase.Ready or UpdatePhase.Installing;
        var pills = Views.Row(6, Pill(version, _theme.Tint.Accent()));
        if (version.Contains("nightly")) pills.Children.Add(Pill("Nightly", new Rgb(255, 159, 10)));
        if (release.Size > 0) pills.Children.Add(Views.Text(Downloads.Size(release.Size), 11, _theme.Ink(0.6)));
        var titles = Views.Column(4, Views.Text(isReady ? $"Tuff {version} Is Ready to Install" : "A new version of Tuff is available", 17, _theme.Ink(), bold: true),
            Views.Text($"Tuff {version} is now available. You have {Updates.Version}.", 12, _theme.Ink(0.65)), pills.At(top: 4));
        titles.VerticalAlignment = VerticalAlignment.Center;
        var notes = new Border
        {
            Child = new ScrollViewer { Content = Notes(release.NotesMarkdown), Padding = new Thickness(18, 14, 18, 18) }, CornerRadius = new CornerRadius(10),
            Background = _theme.Ink(0.05), BorderBrush = _theme.Ink(0.09), BorderThickness = new Thickness(1),
        };
        var grid = Views.Rows("auto,*,auto", Views.Columns("auto,*", Views.AppIcon(68), titles.At(left: 16)).At(bottom: 18), notes, Footer(version).At(top: 14));
        return grid.At(24, 40, 24, 20);
    }

    private Border Pill(string text, Rgb color) => new()
    {
        Child = Views.Text(text, 11, _theme.Fixed(color), bold: true), Background = _theme.Fixed(color, 0.16), CornerRadius = new CornerRadius(9), Padding = new Thickness(7, 1, 7, 2),
    };

    private FrameworkElement Footer(string version)
    {
        switch (Updates.Phase)
        {
            case UpdatePhase.Downloading:
                _bar = new ProgressBar { Foreground = _theme.Accent(), Maximum = 100 };
                _status = Views.Text("", 12, _theme.Ink(0.65));
                Advance();
                return Views.Column(10, _bar, Views.Columns("*,auto", _status, Button("Cancel", "Esc", Updates.CancelDownload)));
            case UpdatePhase.Ready:
                return Views.Columns("*,auto,auto", Views.Row(6, new Icon("checkmark", 12, _theme.Fixed(new(52, 199, 89))), Views.Text("Downloaded and verified", 12, _theme.Ink(0.65))),
                    Button("Install on Quit", "Esc", Updates.InstallLater), Button("Restart Now", "Enter", Updates.RestartNow, isMain: true).At(left: 10));
            case UpdatePhase.Installing:
                return Views.Row(10, new ProgressRing { Width = 16, Height = 16, Foreground = _theme.Accent() }, Views.Text("Installing…", 12, _theme.Ink(0.65)));
        }
        var automatic = new CheckBox { Content = Views.Text("Automatically check for updates", 12, _theme.Ink(0.85)), IsChecked = Updates.IsAutomatic, MinWidth = 0, MinHeight = 0, Padding = new Thickness(6, 0, 0, 0) };
        automatic.Click += (_, _) => Updates.IsAutomatic = automatic.IsChecked == true;
        var page = new PlainButton { Content = Views.Row(4, Views.Text("Release Page", 12, _theme.Accent()), new Icon("arrow.up.right", 9, _theme.Accent())) };
        page.Click += (_, _) => App.Windows.FirstOrDefault(w => !w.Browser.IsPrivate)?.Open($"{Updates.Repository}/releases/tag/v{version}");
        return Views.Column(14, Views.Columns("*,auto", automatic, page),
            Views.Columns("auto,*,auto,auto", Button("Skip This Version", null, Updates.Skip), new Border(), Button("Remind Me Later", "Esc", Close), Button("Install Update", "Enter", Updates.Download, isMain: true).At(left: 10)));
    }

    private void Advance()
    {
        if (_bar is null || _status is null || Updates.Release is not { } release) return;
        _bar.IsIndeterminate = Updates.Progress is 0 or >= 100;
        _bar.Value = Updates.Progress;
        _status.Text = Updates.Progress >= 100 ? "Verifying and preparing update…" : $"Downloading… {Downloads.Size(release.Size * Updates.Progress / 100.0)} of {Downloads.Size(release.Size)}";
    }

    /// <summary>What release notes use of Markdown: headings, lists, bold, code and links.</summary>
    private RichTextBlock Notes(string? markdown)
    {
        var block = new RichTextBlock { FontFamily = Views.Font, FontSize = 13, Foreground = _theme.Ink(0.9), LineHeight = 20 };
        foreach (var raw in (string.IsNullOrWhiteSpace(markdown) ? "No release notes were provided." : markdown).ReplaceLineEndings("\n").Split('\n'))
        {
            var line = raw.Trim();
            if (line.Length == 0 || line.StartsWith("<!--")) continue;
            var paragraph = new Paragraph { Margin = new Thickness(0, 0, 0, 6) };
            if (line[0] == '#')
            {
                (paragraph.FontWeight, paragraph.FontSize, paragraph.Margin) = (FontWeights.SemiBold, line.StartsWith("###") ? 13.5 : 15, new Thickness(0, block.Blocks.Count == 0 ? 0 : 8, 0, 6));
                line = line.TrimStart('#', ' ');
            }
            else if (line.StartsWith("- ") || line.StartsWith("* "))
            {
                (paragraph.Margin, paragraph.TextIndent) = (new Thickness(16 + (raw.Length - raw.TrimStart().Length) * 6, 0, 0, 4), -12);
                line = "•  " + line[2..];
            }
            foreach (System.Text.RegularExpressions.Match part in Parts().Matches(line))
            {
                var text = part.Value;
                if (part.Groups["bold"].Success) paragraph.Inlines.Add(new Run { Text = part.Groups["bold"].Value, FontWeight = FontWeights.SemiBold });
                else if (part.Groups["code"].Success) paragraph.Inlines.Add(new Run { Text = part.Groups["code"].Value, FontFamily = Views.Mono, FontSize = 12 });
                else if (part.Groups["name"].Success && Uri.TryCreate(part.Groups["url"].Value, UriKind.Absolute, out var url) && url.Scheme is "http" or "https")
                {
                    var link = new Hyperlink { UnderlineStyle = UnderlineStyle.None, Foreground = _theme.Accent(), Inlines = { new Run { Text = part.Groups["name"].Value } } };
                    link.Click += (_, _) => App.Windows.FirstOrDefault(w => !w.Browser.IsPrivate)?.Open(url.AbsoluteUri);
                    paragraph.Inlines.Add(link);
                }
                else paragraph.Inlines.Add(new Run { Text = text });
            }
            block.Blocks.Add(paragraph);
        }
        return block;
    }

    [System.Text.RegularExpressions.GeneratedRegex(@"\*\*(?<bold>.+?)\*\*|`(?<code>[^`]+)`|\[(?<name>[^\]]+)\]\((?<url>[^)\s]+)\)|[^*`\[]+|.")]
    private static partial System.Text.RegularExpressions.Regex Parts();
}
