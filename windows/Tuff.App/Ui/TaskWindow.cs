using System.Runtime.InteropServices;
using Microsoft.UI;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Tuff.Model;
using Windows.Graphics;
using Windows.System;

namespace Tuff;

/// <summary>Tuff's own task manager: the memory and processor time of every tab, extension and part of Tuff (the Mac's TaskManagerWindow).</summary>
public sealed partial class TaskWindow : Window
{
    private static TaskWindow? s_open;
    /// <summary>For debug scripts.</summary>
    public static TaskWindow? Shown => s_open;

    private const string Widths = "*,auto,104,64,64";
    private static readonly Rgb s_orange = new(255, 149, 0);

    private readonly Theme _theme = new();
    private readonly WindowSurface _surface = new();
    private readonly Tasks _tasks = new();
    private readonly DispatcherTimer _clock = new() { Interval = TimeSpan.FromSeconds(1.5) };
    private readonly StackPanel _list = Views.Column(1), _kinds = Views.Row(2), _actions = Views.Row(8);
    private readonly Grid _heads = Views.Columns(Widths), _gauge = new() { Width = 120, Height = 6, CornerRadius = new CornerRadius(3), VerticalAlignment = VerticalAlignment.Center };
    private readonly TextBlock _used, _of, _cpu, _count, _none;
    private readonly TextBox _query;
    private readonly Dictionary<string, TaskRow> _rows = [];
    private List<TaskEntry> _all = [];
    private TaskKind? _kind;
    private (TaskColumn Column, bool Ascending) _sort = (TaskColumn.Memory, false);
    private string? _selected;
    private bool _isLooking, _isClosed;

    public static void Open()
    {
        if (s_open is null) { s_open = new TaskWindow(); s_open.Closed += (_, _) => s_open = null; }
        s_open.Activate();
    }

    public static new void Close() => (s_open as Window)?.Close();

    private TaskWindow()
    {
        Title = "Task Manager";
        ExtendsContentIntoTitleBar = true;
        SystemBackdrop = new MicaBackdrop { Kind = Microsoft.UI.Composition.SystemBackdrops.MicaKind.BaseAlt };
        AppWindow.SetIcon(Paths.Beside("Tuff.ico"));
        var scale = App.ActiveWindow?.Content.XamlRoot?.RasterizationScale ?? 1;
        AppWindow.Resize(new SizeInt32((int)(860 * scale), (int)(600 * scale)));
        if (AppWindow.Presenter is OverlappedPresenter presenter) (presenter.PreferredMinimumWidth, presenter.PreferredMinimumHeight) = ((int)(720 * scale), (int)(400 * scale));
        if (App.ActiveWindow is { } over)
            AppWindow.Move(new PointInt32(over.AppWindow.Position.X + (over.AppWindow.Size.Width - AppWindow.Size.Width) / 2, over.AppWindow.Position.Y + (over.AppWindow.Size.Height - AppWindow.Size.Height) / 2));

        TextBlock Words(double opacity) => Views.Text("", 12, _theme.Ink(opacity));
        (_used, _of, _cpu, _count) = (Words(0.85), Words(0.5), Words(0.85), Words(0.85));
        _none = Views.Text("", 12.5, _theme.Ink(0.5));
        (_none.HorizontalAlignment, _none.Margin) = (HorizontalAlignment.Center, new Thickness(0, 70, 0, 0));
        var top = Views.Columns("*,auto,auto,auto,auto,auto", Views.Text("Task Manager", 13, _theme.Ink(0.85), bold: true), _gauge, _used.At(left: 10), _of.At(left: 4), _cpu.At(left: 16), _count.At(left: 16));
        // The window's own buttons take the corner.
        (top.Height, top.Padding) = (46, new Thickness(18, 0, 150, 0));

        _query = Fields.Box(_theme, "Filter", 12.5);
        _query.TextChanged += (_, _) => Draw();
        _query.KeyDown += (_, e) => { if (e.Key == VirtualKey.Escape && _query.Text.Length > 0) { _query.Text = ""; e.Handled = true; } };
        var search = Fields.Framed(_theme, Views.Columns("20,*", new Icon("magnifyingglass", 12, _theme.Ink(0.4)) { HorizontalAlignment = HorizontalAlignment.Left }, _query), 30);
        search.Width = 190;
        var kinds = new Border { Child = _kinds, Background = _theme.Ink(0.07), CornerRadius = new CornerRadius(10), Padding = new Thickness(3), HorizontalAlignment = HorizontalAlignment.Left };
        var bar = Views.Columns("*,auto", kinds, search);
        bar.Margin = new Thickness(12, 12, 12, 8);
        (_heads.Height, _heads.Padding) = (26, new Thickness(20, 0, 22, 0));
        var scroll = new ScrollViewer { Content = new Grid { Children = { _list, _none }, Padding = new Thickness(8, 6, 8, 6) }, HorizontalScrollMode = ScrollMode.Disabled };
        var sleep = Pieces.Button(_theme, "Unload Background Tabs", SleepAll);
        ToolTipService.SetToolTip(sleep, "Put every tab you can’t see to sleep. They reload when you open them.");
        var foot = Views.Columns("auto,*,auto", sleep, new Border(), _actions);
        (foot.Height, foot.Padding) = (46, new Thickness(10, 0, 10, 0));
        Border Line() => new() { Height = 1, Background = _theme.Ink(0.07) };
        var card = new Border
        {
            Child = Views.Rows("auto,auto,auto,*,auto,auto", bar, _heads, Line(), scroll, Line(), foot),
            Margin = new Thickness(8, 0, 8, 8), CornerRadius = new CornerRadius(12), Background = _theme.Ink(0.04), BorderBrush = _theme.Ink(0.08), BorderThickness = new Thickness(1),
        };
        var drag = new Grid { Height = 46, VerticalAlignment = VerticalAlignment.Top, Background = Theme.Clear };
        var root = new Grid { Children = { _surface, Views.Rows("auto,*", top, card), drag } };
        root.KeyDown += (_, e) =>
        {
            if (e.Key == VirtualKey.Escape) { e.Handled = true; Close(); }
            if (e.Key == VirtualKey.Delete && e.OriginalSource is not TextBox && Selected is { } gone) { e.Handled = true; CloseTab(gone); }
        };
        Content = root;
        SetTitleBar(drag);
        App.Settings.Changed += Restyle;
        _clock.Tick += (_, _) => Look();
        // Nothing is measured while nobody can see it.
        VisibilityChanged += (_, e) => { if (e.Visible) { Look(); _clock.Start(); } else _clock.Stop(); };
        Closed += (_, _) => { _isClosed = true; _clock.Stop(); App.Settings.Changed -= Restyle; };
        Restyle();
        Kinds();
        Heads();
        Foot();
    }

    private void Restyle()
    {
        var theme = App.Settings.Current.Theme;
        var tint = Rgb.Parse(theme.UseSpaceColors ? App.MainBrowser.CurrentSpace.Color : theme.TintHex);
        _theme.Apply(tint, true, theme.IsDark(tint));
        _surface.Show(theme, tint, _theme.TintAt(theme.Style is BackgroundStyle.Glass or BackgroundStyle.Vibrancy ? Math.Max(0.6, theme.TintOpacity) : 1).Color, fades: false);
        ((Grid)Content).RequestedTheme = _theme.ElementTheme;
        var bar = AppWindow.TitleBar;
        bar.ButtonBackgroundColor = bar.ButtonInactiveBackgroundColor = Colors.Transparent;
        bar.ButtonForegroundColor = bar.ButtonHoverForegroundColor = _theme.InkColor;
        bar.ButtonHoverBackgroundColor = global::Windows.UI.Color.FromArgb(30, _theme.InkColor.R, _theme.InkColor.G, _theme.InkColor.B);
    }

    private TaskEntry? Selected => _all.FirstOrDefault(t => t.Id == _selected);

    private async void Look()
    {
        if (_isLooking) return;
        _isLooking = true;
        try { _all = await _tasks.Look(); }
        catch (Exception e) when (e is COMException or InvalidOperationException) { Log.Write($"Task manager: {e.Message}"); }
        finally { _isLooking = false; }
        if (!_isClosed) Draw();
    }

    // Drawing

    private void Draw()
    {
        if (_all.Count == 0) return;
        var total = TaskList.Memory(_all);
        (_used.Text, _of.Text) = (TaskList.Size(total), $"of {Math.Round(Tasks.PcMemory / 1073741824.0)} GB");
        _used.Foreground = (double)total / Tasks.PcMemory > 0.65 ? _theme.Fixed(s_orange) : _theme.Ink(0.85);
        var count = _all.Select(t => t.Pid).Distinct().Count();
        (_cpu.Text, _count.Text) = ($"{TaskList.Cpu(_all):0.0}% CPU", $"{count} {(count == 1 ? "process" : "processes")}");
        Gauge();
        Kinds();
        if (_selected is not null && Selected is null) { _selected = null; Foot(); }

        var shown = TaskList.Show(_all, _kind, _query.Text, _sort.Column, _sort.Ascending);
        var largest = Math.Max(1, shown.Select(t => t.Memory).DefaultIfEmpty().Max());
        foreach (var gone in _rows.Keys.Except(_all.Select(t => t.Id)).ToList()) _rows.Remove(gone);
        List<UIElement> rows = [];
        foreach (var entry in shown)
        {
            if (!_rows.TryGetValue(entry.Id, out var row)) _rows[entry.Id] = row = new TaskRow(this, _theme);
            row.Show(entry, (double)entry.Memory / largest, entry.Id == _selected);
            rows.Add(row);
        }
        if (!_list.Children.SequenceEqual(rows))
        {
            _list.Children.Clear();
            foreach (var row in rows) _list.Children.Add(row);
        }
        _none.Text = rows.Count > 0 ? "" : _query.Text.Length == 0 ? "Nothing running here" : $"No tasks match “{_query.Text}”";
    }

    /// <summary>A track the size of the PC's memory, filled by tabs, extensions and the browser in turn.</summary>
    private void Gauge()
    {
        _gauge.Children.Clear();
        _gauge.Background = _theme.Ink(0.1);
        var parts = Views.Row(1);
        (TaskKind Kind, string Name, Brush Color)[] kinds = [(TaskKind.Tab, "Tabs", _theme.Accent()), (TaskKind.Extension, "Extensions", _theme.Accent(0.5)), (TaskKind.Browser, "Browser", _theme.Ink(0.4))];
        foreach (var (kind, _, color) in kinds)
            if (_gauge.Width * TaskList.Memory(_all, kind) / Tasks.PcMemory is >= 0.5 and var width) parts.Children.Add(new Border { Width = Math.Max(2, width), Height = 6, Background = color });
        _gauge.Children.Add(parts);
        Views.Help(_gauge, string.Join("\n", kinds.Select(k => $"{k.Name}: {TaskList.Size(TaskList.Memory(_all, k.Kind))}")));
    }

    private void Kinds()
    {
        (string Name, TaskKind? Kind)[] kinds = [("All", null), ("Tabs", TaskKind.Tab), ("Extensions", TaskKind.Extension), ("Browser", TaskKind.Browser)];
        for (var i = 0; i < kinds.Length; i++)
        {
            var (name, kind) = kinds[i];
            var isOn = kind == _kind;
            if (_kinds.Children.Count <= i)
            {
                var made = new PlainButton { Height = 24, CornerRadius = new CornerRadius(7), Content = Views.Row(5, Views.Text(name, 12, _theme.Ink(), bold: true), Views.Text("", 10.5, _theme.Ink())).At(10, 0, 10, 1) };
                made.Click += (_, _) => { _kind = kind; Draw(); };
                _kinds.Children.Add(made);
            }
            var button = (PlainButton)_kinds.Children[i];
            (button.Rest, button.Hover) = (isOn ? _theme.Ink(0.16) : Theme.Clear, _theme.Ink(isOn ? 0.16 : 0.07));
            var words = ((StackPanel)button.Content).Children.OfType<TextBlock>().ToList();
            var many = _all.Count(t => kind is null || t.Kind == kind);
            (words[0].Foreground, words[1].Text, words[1].Foreground) = (_theme.Ink(isOn ? 0.95 : 0.55), many.ToString(), _theme.Ink(isOn ? 0.6 : 0.4));
            AutomationProperties.SetName(button, $"{name}, {many}{(isOn ? ", chosen" : "")}");
        }
    }

    private void Heads()
    {
        _heads.Children.Clear();
        (string Name, TaskColumn By, int At)[] all = [("Task", TaskColumn.Name, 0), ("Memory", TaskColumn.Memory, 2), ("CPU", TaskColumn.Cpu, 3), ("PID", TaskColumn.Pid, 4)];
        foreach (var (name, by, at) in all)
        {
            var isOn = _sort.Column == by;
            var words = Views.Row(3, Views.Text(name, 11, _theme.Ink(isOn ? 0.8 : 0.5), bold: true));
            if (isOn) words.Children.Add(new Icon(_sort.Ascending ? "chevron.up" : "chevron.down", 9, _theme.Ink(0.8)));
            var button = new PlainButton { Content = words, HorizontalAlignment = at == 0 ? HorizontalAlignment.Left : HorizontalAlignment.Right, VerticalAlignment = VerticalAlignment.Center };
            AutomationProperties.SetName(button, $"Sort by {name}");
            button.Click += (_, _) => { _sort = isOn ? (by, !_sort.Ascending) : (by, by == TaskColumn.Name); Heads(); Draw(); };
            Grid.SetColumn(button, at);
            _heads.Children.Add(button);
        }
    }

    private void Foot()
    {
        _actions.Children.Clear();
        void Hint(string text) => _actions.Children.Add(Views.Text(text, 11.5, _theme.Ink(0.5)).At(right: 4));
        void Act(string title, Action run) => _actions.Children.Add(Pieces.Button(_theme, title, run));
        if (Selected is not { } entry) Hint("Double-click a tab to switch to it");
        else if (TabOf(entry) is not null)
        {
            Act("Close Tab", () => CloseTab(entry));
            Act("Switch to Tab", () => Go(entry));
            Act("Unload Tab", () => Free(entry));
        }
        else if (entry.Kind == TaskKind.Extension)
        {
            Act("Manage…", () => Go(entry));
            if (ExtensionOf(entry) is not null) Act("Restart Extension", () => Free(entry));
        }
        else Hint(entry.Kind == TaskKind.Tab ? "It goes with its tab" : "Tuff needs this process to run");
    }

    // Doing

    private void Select(TaskEntry entry)
    {
        if (_selected == entry.Id) return;
        _selected = entry.Id;
        Draw();
        Foot();
    }

    private (MainWindow Window, Tab Tab)? TabOf(TaskEntry entry) => _tasks.Tabs.TryGetValue(entry.Id, out var its) && its.Window.Browser.AllTabs.Contains(its.Tab) ? its : null;
    private static ExtensionRecord? ExtensionOf(TaskEntry entry) => entry.Id.Split(':') is ["ext", _, var id] ? App.Extensions.Find(id) : null;

    private void Go(TaskEntry entry)
    {
        if (TabOf(entry) is var (window, tab)) { window.Browser.Select(tab); window.BringForward(); }
        else if (entry.Kind == TaskKind.Extension) SettingsWindow.Open(ExtensionOf(entry) is { } record ? "extensions/" + record.Id : "extensions");
    }

    /// <summary>Unloads a tab, or starts an extension again.</summary>
    private async void Free(TaskEntry entry)
    {
        if (TabOf(entry) is var (window, tab)) { if (tab.Page is Page { Viewer.Unsaved: not null }) window.BringForward(); await window.AskToSleep(tab); }
        else if (ExtensionOf(entry) is { } record) { await App.Extensions.SetEnabled(record, false); await App.Extensions.SetEnabled(record, true); }
        Soon();
    }

    private void CloseTab(TaskEntry entry) { if (TabOf(entry) is var (window, tab)) { window.Browser.Close(tab); Soon(); } }

    private void SleepAll()
    {
        foreach (var window in App.Windows) foreach (var tab in Housekeeping.Idle(window)) window.Sleep(tab);
        Soon();
    }

    private async void Soon() { await Task.Delay(350); if (!_isClosed) Look(); }

    /// <summary>A task: its icon, what it is, and how much it uses. It stays the same one as its numbers change, so the pointer keeps its place.</summary>
    private sealed partial class TaskRow : Grid
    {
        private readonly TaskWindow _window;
        private readonly Theme _theme;
        private readonly SiteIcon _icon;
        private readonly TextBlock _title, _about, _memory, _cpu, _pid;
        private readonly StackPanel _badges = Views.Row(4), _buttons = Views.Row(4);
        private readonly Border _bar;
        private TaskEntry _entry = null!;
        private bool _isOver, _isSelected;
        private string? _made;

        public TaskRow(TaskWindow window, Theme theme)
        {
            (_window, _theme, Height, CornerRadius, Padding) = (window, theme, 48, new CornerRadius(9), new Thickness(12, 0, 14, 0));
            foreach (var column in Views.Columns(Widths).ColumnDefinitions) ColumnDefinitions.Add(new ColumnDefinition { Width = column.Width });
            _icon = new SiteIcon(theme, 18) { HorizontalAlignment = HorizontalAlignment.Center };
            (_title, _about) = (Views.Text("", 13, theme.Ink(0.92)), Views.Text("", 11.5, theme.Ink(0.5)));
            (_memory, _cpu, _pid) = (Number(12.5), Number(12.5), Number(12));
            _pid.Foreground = theme.Ink(0.4);
            _bar = new Border { Height = 3, CornerRadius = new CornerRadius(1.5), HorizontalAlignment = HorizontalAlignment.Left };

            var plate = new Border { Width = 30, Height = 30, CornerRadius = new CornerRadius(8), Background = theme.Ink(0.07), Child = _icon };
            var words = Views.Column(1, Views.Columns("auto,*", _title, _badges.At(left: 6)), _about);
            var memory = Views.Column(4, _memory, new Border { Child = _bar, Width = 56, Height = 3, CornerRadius = new CornerRadius(1.5), Background = theme.Ink(0.08), HorizontalAlignment = HorizontalAlignment.Right });
            words.VerticalAlignment = memory.VerticalAlignment = VerticalAlignment.Center;
            FrameworkElement[] cells = [Views.Columns("40,*", plate.At(right: 10), words), _buttons.At(6, 0, 6), memory, _cpu, _pid];
            for (var i = 0; i < cells.Length; i++) { SetColumn(cells[i], i); Children.Add(cells[i]); }
            PointerEntered += (_, _) => { _isOver = true; Paint(); };
            PointerExited += (_, _) => { _isOver = false; Paint(); };
            Tapped += (_, _) => _window.Select(_entry);
            DoubleTapped += (_, _) => _window.Go(_entry);
            RightTapped += (_, e) => { _window.Select(_entry); Menu(e); };
        }

        private TextBlock Number(double size)
        {
            var text = Views.Text("", size, _theme.Ink(0.85));
            text.HorizontalAlignment = HorizontalAlignment.Right;
            Microsoft.UI.Xaml.Documents.Typography.SetNumeralAlignment(text, FontNumeralAlignment.Tabular);
            return text;
        }

        private void Menu(RightTappedRoutedEventArgs e)
        {
            var menu = new Menu(_theme);
            if (_window.TabOf(_entry) is not null)
                menu.Item("Switch to Tab", "arrow.right", () => _window.Go(_entry)).Item("Unload to Save Memory", "moon.zzz", () => _window.Free(_entry)).Line().Item("Close Tab", "xmark", () => _window.CloseTab(_entry));
            else if (_entry.Kind == TaskKind.Extension)
            {
                if (ExtensionOf(_entry) is not null) menu.Item("Restart Extension", "arrow.clockwise", () => _window.Free(_entry));
                menu.Item("Manage Extensions…", "puzzlepiece.extension", () => _window.Go(_entry));
            }
            else return;
            menu.Show(this, e.GetPosition(this));
        }

        public void Show(TaskEntry entry, double share, bool isSelected)
        {
            (_entry, _isSelected) = (entry, isSelected);
            if (ExtensionOf(entry) is { } record && App.Extensions.Icon(record) is { } picture) _icon.Show(picture);
            else _icon.Show(entry.IconUrl, null, entry.Symbol);
            (_title.Text, _about.Text) = (entry.Title, entry.Subtitle);
            var mb = entry.Memory / 1048576;
            var color = mb >= 1024 ? _theme.Fixed(Theme.Red) : mb >= 512 ? _theme.Fixed(s_orange) : _theme.Accent();
            (_memory.Text, _memory.Foreground) = (TaskList.Size(entry.Memory), mb >= 512 ? color : _theme.Ink(0.88));
            (_bar.Width, _bar.Background) = (Math.Max(3, 56 * share), color);
            // Orange from a quarter of one processor, as on the Mac: what a stuck page uses up is one of them, however many there are.
            (_cpu.Text, _cpu.Foreground) = ($"{entry.Cpu:0.0}%", entry.Cpu < 0.05 ? _theme.Ink(0.4) : entry.Cpu * Environment.ProcessorCount >= 25 ? _theme.Fixed(s_orange) : _theme.Ink(0.75));
            _pid.Text = entry.Pid.ToString();
            AutomationProperties.SetName(this, $"{entry.Title}, {entry.Subtitle}, {_memory.Text}, {_cpu.Text}");
            var made = $"{entry.IsPrivate} {entry.IsShared} {_window.TabOf(entry) is not null}";
            if (_made != made) { _made = made; Make(); }
            Paint();
        }

        private void Make()
        {
            _badges.Children.Clear();
            _buttons.Children.Clear();
            void Badge(string text, string? help = null)
            {
                var badge = new Border { Child = Views.Text(text, 10, _theme.Ink(0.6), bold: true), Height = 16, Padding = new Thickness(6, 0, 6, 1), CornerRadius = new CornerRadius(8), Background = _theme.Ink(0.08), VerticalAlignment = VerticalAlignment.Center };
                if (help is not null) Views.Help(badge, help);
                _badges.Children.Add(badge);
            }
            if (_entry.IsPrivate) Badge("Incognito");
            if (_entry.IsShared) Badge("Shared", "This tab shares a process with other tabs, so its memory is counted once.");
            void Button(string symbol, string help, Action run) => _buttons.Children.Add(Views.IconButton(_theme, symbol, help, run, 24, 11));
            if (_window.TabOf(_entry) is not null)
            {
                Button("moon.zzz", "Unload tab to save memory", () => _window.Free(_entry));
                Button("xmark", "Close tab", () => _window.CloseTab(_entry));
            }
            else if (ExtensionOf(_entry) is not null) Button("arrow.clockwise", "Restart extension", () => _window.Free(_entry));
        }

        private void Paint()
        {
            Background = _isSelected ? _theme.Accent(0.2) : _isOver ? _theme.Ink(0.05) : Theme.Clear;
            _buttons.Opacity = _isOver || _isSelected ? 1 : 0;
        }
    }
}
