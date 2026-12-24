using Microsoft.UI;
using Microsoft.UI.Input;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Animation;
using Tuff.Model;
using Windows.Graphics;
using Windows.System;

namespace Tuff;

/// <summary>Settings, in a window of their own: pages down the side with a search over them, and rows of switches and choices.
/// What each page holds is in the other parts of this class; what a search finds, in `SettingsIndex`.</summary>
public sealed partial class SettingsWindow : Window
{
    private static SettingsWindow? s_open;

    private readonly Theme _theme = new();
    private readonly WindowSurface _surface = new();
    private readonly StackPanel _sections = new() { Spacing = 2 };
    private readonly StackPanel _page = new() { Spacing = 18, MaxWidth = 620 };
    private readonly ScrollViewer _scroll;
    private readonly TextBox _query;
    private string _section = "general";
    private Action<string>? _recording;
    private readonly PromptHost _prompts;

    /// <summary>For debug scripts.</summary>
    public static SettingsWindow? Shown => s_open;

    /// <summary>`anchor` is a row to go to: its title, or "group:" and a heading.</summary>
    public static void Open(string? section, string? anchor = null)
    {
        if (s_open is null) { s_open = new SettingsWindow(); s_open.Closed += (_, _) => s_open = null; }
        s_open.Show(section is null ? s_open._section : SettingsIndex.Has(section) ? section : "general");
        if (anchor is not null) s_open.GoTo(anchor);
        s_open.Activate();
    }

    private static AppSettings Now => App.Settings.Current;
    private static void Change(Action<AppSettings> change) => App.Settings.Update(change);

    private SettingsWindow()
    {
        Title = "Tuff Settings";
        ExtendsContentIntoTitleBar = true;
        SystemBackdrop = new MicaBackdrop { Kind = Microsoft.UI.Composition.SystemBackdrops.MicaKind.BaseAlt };
        AppWindow.SetIcon(Paths.Beside("Tuff.ico"));
        var scale = App.ActiveWindow is { } window ? window.Content.XamlRoot?.RasterizationScale ?? 1 : 1;
        AppWindow.Resize(new SizeInt32((int)(900 * scale), (int)(680 * scale)));
        if (AppWindow.Presenter is OverlappedPresenter presenter) (presenter.PreferredMinimumWidth, presenter.PreferredMinimumHeight) = ((int)(720 * scale), (int)(460 * scale));
        if (App.ActiveWindow is { } over)
            AppWindow.Move(new PointInt32(over.AppWindow.Position.X + (over.AppWindow.Size.Width - AppWindow.Size.Width) / 2, over.AppWindow.Position.Y + (over.AppWindow.Size.Height - AppWindow.Size.Height) / 2));

        _scroll = new ScrollViewer { Content = _page, Padding = new Thickness(28, 44, 28, 28), HorizontalScrollMode = ScrollMode.Disabled };
        _query = Fields.Box(_theme, "Search", 13);
        _query.TextChanged += (_, _) => Side();
        _query.PreviewKeyDown += (_, e) =>
        {
            if (e.Key == VirtualKey.Escape && _query.Text.Length > 0) { _query.Text = ""; e.Handled = true; }
            if (e.Key == VirtualKey.Enter && SettingsIndex.Best(_query.Text) is { } best) { Go(best.Page, best.Anchor); e.Handled = true; }
        };
        var search = Fields.Framed(_theme, Views.Columns("22,*", new Icon("magnifyingglass", 13, _theme.Ink(0.5)) { HorizontalAlignment = HorizontalAlignment.Left }, _query));
        var pages = new ScrollViewer { Content = _sections, HorizontalScrollMode = ScrollMode.Disabled, VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
        var side = Views.Rows("auto,*", search.At(bottom: 10), pages);
        side.Padding = new Thickness(10, 44, 10, 0);
        var root = Views.Columns("220,*", side, new Border { Child = _scroll, Background = _theme.Ink(0.04), CornerRadius = new CornerRadius(12, 0, 0, 0) });
        var drag = new Grid { Height = 36, VerticalAlignment = VerticalAlignment.Top, Background = Theme.Clear, HorizontalAlignment = HorizontalAlignment.Stretch };
        _prompts = new PromptHost(_theme, () => { });
        var content = new Grid { Children = { _surface, root, drag, _prompts } };
        content.PreviewKeyDown += (_, e) =>
        {
            if (e.Key != VirtualKey.F || !InputKeyboardSource.GetKeyStateForCurrentThread(VirtualKey.Control).HasFlag(global::Windows.UI.Core.CoreVirtualKeyStates.Down)) return;
            _query.Focus(FocusState.Programmatic);
            _query.SelectAll();
            e.Handled = true;
        };
        Content = content;
        SetTitleBar(drag);
        App.Settings.Changed += Restyle;
        Closed += (_, _) => { App.Settings.Changed -= Restyle; StopRecording(); _backup?.Discard(); };
        Restyle();
    }

    private void Restyle()
    {
        var theme = Now.Theme;
        var tint = Rgb.Parse(theme.UseSpaceColors ? App.MainBrowser.CurrentSpace.Color : theme.TintHex);
        _theme.Apply(tint, true, theme.IsDark(tint));
        _surface.Show(theme, tint, _theme.TintAt(theme.Style is BackgroundStyle.Glass or BackgroundStyle.Vibrancy ? Math.Max(0.6, theme.TintOpacity) : 1).Color, fades: false);
        ((Grid)Content).RequestedTheme = _theme.ElementTheme;
        var bar = AppWindow.TitleBar;
        bar.ButtonBackgroundColor = bar.ButtonInactiveBackgroundColor = Colors.Transparent;
        bar.ButtonForegroundColor = bar.ButtonHoverForegroundColor = _theme.InkColor;
        bar.ButtonHoverBackgroundColor = global::Windows.UI.Color.FromArgb(30, _theme.InkColor.R, _theme.InkColor.G, _theme.InkColor.B);
    }

    private void StopRecording()
    {
        _recording = null;
        foreach (var window in App.Windows) window.Recorder = null;
    }

    private void Show(string section)
    {
        StopRecording();
        _section = section;
        Side();
        _page.Children.Clear();
        _footed = null;
        var info = SettingsIndex.Page(section);
        if (section == info.Id) _page.Children.Add(Views.Text(info.Title, 22, _theme.Ink(), bold: true));
        switch (section)
        {
            case "general": General(); break;
            case "theme": ThemePage(); break;
            case "layout": Layout(); break;
            case "animations": Animations(); break;
            case "tabs": Tabs(); break;
            case "spaces": Spaces(); break;
            case "search": Search(); break;
            case "privacy": Privacy(); break;
            case "passwords": Passwords(); break;
            case "autofill": AddressesAndCards(); break;
            case "extensions": ExtensionList(); break;
            case "websites": Websites(); break;
            case "downloads": DownloadsPage(); break;
            case "import": Import(); break;
            case "sync": Sync(); break;
            case "backup": BackupAndRestore(); break;
            case "mods": Mods(); break;
            case "shortcuts": Shortcuts(); break;
            case "advanced": Advanced(); break;
            case "about": About(); break;
            default:
                if (section.StartsWith("mods/", StringComparison.Ordinal)) ModPage(section[5..]);
                else if (section.StartsWith("extensions/", StringComparison.Ordinal)) ExtensionPage(section[11..]);
                else if (section.StartsWith("websites/", StringComparison.Ordinal)) SitePage(section[9..]);
                break;
        }
        _scroll.ChangeView(null, 0, null, true);
    }

    // The side

    private void Side()
    {
        var byKeyboard = _sections.Children.OfType<PlainButton>().Any(b => b.FocusState == FocusState.Keyboard);
        _sections.Children.Clear();
        if (_query.Text.Trim().Length > 0) { Results(); return; }
        var current = SettingsIndex.Page(_section).Id;
        foreach (var (heading, pages) in SettingsIndex.Groups)
        {
            if (_sections.Children.Count > 0) _sections.Children.Add(new Border { Height = heading is null ? 10 : 6 });
            if (heading is not null) _sections.Children.Add(Views.Text(heading, 11, _theme.Ink(0.5), bold: true).At(left: 10, bottom: 2));
            foreach (var page in pages)
            {
                var isOn = page.Id == current;
                var row = Views.Columns("26,*,auto", new Icon(page.Symbol, 15, _theme.Ink(isOn ? 1 : 0.65)) { HorizontalAlignment = HorizontalAlignment.Left }, Views.Text(page.Title, 13.5, _theme.Ink(isOn ? 1 : 0.8)));
                if (page.Id == "extensions" && App.Extensions.All.Count is > 0 and var count)
                {
                    var badge = new Border { Child = Views.Text($"{count}", 10.5, _theme.Ink(0.6), bold: true), Background = _theme.Ink(0.08), CornerRadius = new CornerRadius(8.5), Height = 17, Padding = new Thickness(6, 0, 6, 1) };
                    Grid.SetColumn(badge, 2);
                    row.Children.Add(badge);
                }
                var button = new PlainButton { Content = row.At(10, 0, 8), Height = 32, CornerRadius = new CornerRadius(9), Rest = isOn ? _theme.Ink(0.13) : Theme.Clear, Hover = _theme.Ink(0.08), HorizontalAlignment = HorizontalAlignment.Stretch };
                Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(button, page.Title);
                button.Click += (_, _) => Show(page.Id);
                // The buttons are made anew each time, which would leave the keyboard on the first one.
                if (isOn && !_again && _query.FocusState == FocusState.Unfocused) button.Loaded += (_, _) => button.Focus(byKeyboard ? FocusState.Keyboard : FocusState.Pointer);
                _sections.Children.Add(button);
            }
        }
        _sections.Children.Add(new Border { Height = 10 });
    }

    private void Results()
    {
        var (pages, entries) = (SettingsIndex.FindPages(_query.Text), SettingsIndex.Find(_query.Text));
        foreach (var page in pages) Add(page.Symbol, page.Title, null, () => Go(page.Id, null));
        foreach (var entry in entries.Take(40)) Add(SettingsIndex.Page(entry.Page).Symbol, entry.Title, entry.Location, () => Go(entry.Page, entry.Anchor));
        if (pages.Count + entries.Count == 0) _sections.Children.Add(Views.Text("No settings found", 12.5, _theme.Ink(0.5)).At(left: 10, top: 6));

        void Add(string symbol, string title, string? place, Action run)
        {
            var words = Views.Column(1, Views.Text(title, 13, _theme.Ink(0.9), wrap: true));
            if (place is not null) words.Children.Add(Views.Text(place, 11, _theme.Ink(0.5)));
            words.VerticalAlignment = VerticalAlignment.Center;
            var button = new PlainButton
            {
                Content = Views.Columns("26,*", new Icon(symbol, 14, _theme.Ink(0.5)) { HorizontalAlignment = HorizontalAlignment.Left }, words).At(10, 6, 8, 6), MinHeight = 32, CornerRadius = new CornerRadius(9), Hover = _theme.Ink(0.08), HorizontalAlignment = HorizontalAlignment.Stretch,
            };
            Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(button, title);
            button.Click += (_, _) => run();
            _sections.Children.Add(button);
        }
    }

    private void Go(string page, string? anchor)
    {
        Show(page);
        if (anchor is not null) GoTo(anchor);
    }

    /// <summary>Scrolls to a row and lights it up for a moment. Some pages ask the core first, so it may take a while to be there.</summary>
    private async void GoTo(string anchor)
    {
        var section = _section;
        for (var i = 0; i < 20; i++)
        {
            await Task.Delay(i == 0 ? 60 : 100);
            if (_section != section) return;
            if (Anchored(_page).FirstOrDefault(e => e.Tag as string == anchor) is not { } found) continue;
            var y = found.TransformToVisual(_page).TransformPoint(default).Y;
            _scroll.ChangeView(null, Math.Max(0, y - 90), null, Motion.IsReduced);
            Light(found);
            return;
        }
    }

    private static IEnumerable<FrameworkElement> Anchored(Panel panel) =>
        panel.Children.OfType<FrameworkElement>().SelectMany(child => (IEnumerable<FrameworkElement>)[.. child.Tag is string ? [child] : Array.Empty<FrameworkElement>(),
            .. child is Panel inner ? Anchored(inner) : child is Border { Child: Panel framed } ? Anchored(framed) : []]);

    private void Light(FrameworkElement element)
    {
        if (element is not Panel panel) return;
        var glow = new SolidColorBrush(_theme.Accent(0.3).Color);
        panel.Background = glow;
        var fade = new ColorAnimation { To = Colors.Transparent, BeginTime = TimeSpan.FromSeconds(1.3), Duration = TimeSpan.FromSeconds(0.9), EnableDependentAnimation = true };
        Storyboard.SetTarget(fade, glow);
        Storyboard.SetTargetProperty(fade, "Color");
        new Storyboard { Children = { fade } }.Begin();
    }

    /// <summary>For debug scripts: which search results have no row on their page.</summary>
    public async Task<List<string>> CheckIndex()
    {
        var missing = new List<string>();
        foreach (var page in SettingsIndex.Entries.GroupBy(e => e.Page))
        {
            Show(page.Key);
            await Task.Delay(1500);
            var there = Anchored(_page).Select(e => (string)e.Tag).ToHashSet();
            missing.AddRange(page.Where(e => e.Anchor is not null && !there.Contains(e.Anchor)).Select(e => $"{e.Page}: {e.Anchor}"));
        }
        return missing;
    }

    // Pieces

    private void Group(string? title, params FrameworkElement?[] rows)
    {
        var stack = new StackPanel();
        foreach (var row in rows.OfType<FrameworkElement>())
        {
            if (stack.Children.Count > 0) stack.Children.Add(new Border { Height = 1, Background = _theme.Ink(0.07), Margin = new Thickness(14, 0, 14, 0) });
            stack.Children.Add(row);
        }
        var plate = new Border { Child = stack, Background = _theme.Ink(0.05), BorderBrush = _theme.Ink(0.07), BorderThickness = new Thickness(1), CornerRadius = new CornerRadius(12) };
        _footed = Views.Column(7, plate);
        if (title is not null) { _footed.Children.Insert(0, Views.Text(title, 12.5, _theme.Ink(0.6), bold: true).At(left: 4)); _footed.Tag = "group:" + title; }
        _page.Children.Add(_footed);
    }

    private StackPanel? _footed;
    /// <summary>Small print under the group that was just made.</summary>
    private void Footer(string text) => _footed?.Children.Add(Views.Text(text, 11.5, _theme.Ink(0.5), wrap: true).At(4, 0, 4));

    private void Subtitle(string text)
    {
        var words = Views.Text(text, 13, _theme.Ink(0.6), wrap: true);
        words.Margin = new Thickness(0, -14, 0, 0);
        _page.Children.Add(words);
    }

    /// <summary>A button on its own under the groups, at the side.</summary>
    private void Below(PlainButton button, string? anchor = null)
    {
        button.HorizontalAlignment = HorizontalAlignment.Right;
        _page.Children.Add(new Grid { Children = { button }, Tag = anchor, CornerRadius = new CornerRadius(10) });
    }

    private Grid Row(string title, string? help, FrameworkElement control, string? symbol = null)
    {
        var words = Views.Column(2, Views.Text(title, 13.5, _theme.Ink(), wrap: true));
        if (help is not null) words.Children.Add(Views.Text(help, 12, _theme.Ink(0.55), wrap: true));
        words.VerticalAlignment = VerticalAlignment.Center;
        control.VerticalAlignment = VerticalAlignment.Center;
        var row = Views.Columns("*,auto", symbol is null ? words : words.At(left: 26), control.At(left: 16));
        if (symbol is not null) row.Children.Add(new Icon(symbol, 15, _theme.Ink(0.6)) { HorizontalAlignment = HorizontalAlignment.Left });
        row.Padding = new Thickness(14, 10, 14, 10);
        row.MinHeight = 46;
        row.Tag = title;
        return row;
    }

    private Grid Switch(string title, string? help, bool on, Action<AppSettings, bool> set) => Told(title, help, on, value => Change(s => set(s, value)));

    private Grid Told(string title, string? help, bool on, Action<bool> tell)
    {
        var toggle = new ToggleSwitch { IsOn = on, OnContent = null, OffContent = null, MinWidth = 0 };
        toggle.Toggled += (_, _) => tell(toggle.IsOn);
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(toggle, title);
        return Row(title, help, toggle);
    }

    private Grid Choice<T>(string title, string? help, (string Label, T Value)[] options, T now, Action<AppSettings, T> set)
    {
        // A few short ones are all in sight; more go in a list.
        if (options.Length <= 4 && options.Sum(o => o.Label.Length) <= 30) return Row(title, help, Segments(title, options, now, value => Change(s => set(s, value))));
        var box = new ComboBox { MinWidth = 150, FontSize = 13, CornerRadius = new CornerRadius(8) };
        foreach (var (label, _) in options) box.Items.Add(label);
        box.SelectedIndex = Array.FindIndex(options, o => EqualityComparer<T>.Default.Equals(o.Value, now));
        box.SelectionChanged += (_, _) => { if (box.SelectedIndex >= 0) Change(s => set(s, options[box.SelectedIndex].Value)); };
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(box, title);
        return Row(title, help, box);
    }

    private Border Segments<T>(string title, (string Label, T Value)[] options, T now, Action<T> pick)
    {
        var row = Views.Row(2);
        void Fill()
        {
            row.Children.Clear();
            foreach (var (label, value) in options)
            {
                var isOn = EqualityComparer<T>.Default.Equals(value, now);
                var button = new PlainButton { Content = Views.Text(label, 12.5, _theme.Ink(isOn ? 1 : 0.7), bold: isOn).At(11, 0, 11, 1), Height = 24, CornerRadius = new CornerRadius(7), Rest = isOn ? _theme.Ink(0.17) : Theme.Clear, Hover = _theme.Ink(isOn ? 0.17 : 0.07) };
                Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(button, $"{title}: {label}{(isOn ? ", chosen" : "")}");
                button.Click += (_, _) =>
                {
                    if (EqualityComparer<T>.Default.Equals(value, now)) return;
                    now = value;
                    Fill();
                    (row.Children[Array.FindIndex(options, o => EqualityComparer<T>.Default.Equals(o.Value, value))] as Control)?.Focus(FocusState.Pointer);
                    pick(value);
                };
                row.Children.Add(button);
            }
        }
        Fill();
        return new Border { Child = row, Background = _theme.Ink(0.07), CornerRadius = new CornerRadius(9), Padding = new Thickness(2) };
    }

    private bool _again;
    /// <summary>Draws the page again where it was, when what's on it depends on what was just changed.</summary>
    private void Again()
    {
        var at = _scroll.VerticalOffset;
        _again = true;
        Show(_section);
        _again = false;
        _page.UpdateLayout();
        _scroll.ChangeView(null, at, null, true);
    }

    private Grid Range(string title, string? help, double low, double high, double step, double now, Func<double, string> show, Action<AppSettings, double> set)
    {
        var label = Views.Text(show(now), 12.5, _theme.Ink(0.7));
        label.MinWidth = 40;
        var slider = new Slider { Minimum = low, Maximum = high, StepFrequency = step, Value = now, Width = 170, IsThumbToolTipEnabled = false };
        slider.ValueChanged += (_, e) => { label.Text = show(e.NewValue); Change(s => set(s, e.NewValue)); };
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(slider, title);
        return Row(title, help, Views.Row(10, slider, label));
    }

    private Grid Typed(string title, string? help, string placeholder, string now, Action<AppSettings, string> set)
    {
        var field = Fields.Box(_theme, placeholder, 13, now);
        field.LostFocus += (_, _) => { if (field.Text.Trim() is var text && text != now) { now = text; Change(s => set(s, text)); } };
        var frame = Fields.Framed(_theme, field);
        frame.Width = 260;
        return Row(title, help, frame);
    }

    private PlainButton Button(string title, Action run, bool danger = false)
    {
        var button = new PlainButton { Content = Views.Text(title, 12.5, danger ? _theme.Fixed(Theme.Red) : _theme.Ink(), bold: true).At(14, 0, 14, 1), Height = 28, CornerRadius = new CornerRadius(14), Rest = _theme.Ink(0.1), Hover = _theme.Ink(0.17) };
        button.Click += (_, _) => run();
        return button;
    }

    /// <summary>To another page, and a row on it.</summary>
    private PlainButton Link(string title, string page, string? anchor = null)
    {
        var button = Button(title, () => Go(page, anchor));
        button.Content = Views.Row(5, Views.Text(title, 12.5, _theme.Ink(), bold: true).At(bottom: 1), new Icon("chevron.right", 9, _theme.Ink(0.7))).At(14, 0, 11);
        return button;
    }

    /// <summary>A choice drawn as a picture with its name under it, ringed when it's the one.</summary>
    private PlainButton Tile(FrameworkElement picture, string title, bool isOn, double height, Action pick)
    {
        var frame = new Border { Child = picture, Height = height, CornerRadius = new CornerRadius(9), BorderBrush = _theme.Ink(isOn ? 0.85 : 0.12), BorderThickness = new Thickness(isOn ? 2 : 1) };
        var name = Views.Text(title, 12, _theme.Ink(isOn ? 0.95 : 0.7), bold: isOn);
        name.HorizontalAlignment = HorizontalAlignment.Center;
        var button = new PlainButton { Content = Views.Column(7, frame, name).At(5, 5, 5, 6), CornerRadius = new CornerRadius(12), Hover = _theme.Ink(0.07), HorizontalAlignment = HorizontalAlignment.Stretch };
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(button, title + (isOn ? ", chosen" : ""));
        button.Click += (_, _) => pick();
        return button;
    }

    private static Grid Tiles(int columns, IEnumerable<PlainButton> tiles) => Views.Cells(columns, tiles, 4).At(8, 8, 8, 8);
}
