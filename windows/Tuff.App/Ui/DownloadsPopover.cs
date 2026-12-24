using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Tuff;

/// <summary>The short downloads list by its button: what's coming, how fast, and the last ones that came. The page has the rest.</summary>
public sealed class DownloadsPopover : StackPanel
{
    private readonly MainWindow _window;
    private readonly StackPanel _rows = Views.Column(2);
    private readonly TextBlock _speed, _none;
    private readonly PlainButton _clear;
    private readonly Dictionary<Guid, DownloadRow> _shown = [];

    /// <summary>Opens it by a button, or does nothing when it's open already.</summary>
    public static void Show(MainWindow window, FrameworkElement at)
    {
        if (window.HasDownloadsOpen) return;
        window.HasDownloadsOpen = true;
        var list = new DownloadsPopover(window);
        void Update() => list.Update();
        App.Downloads.Changed += Update;
        window.CloseDownloads = list.Close = window.ShowPopover(list, at, () => { (window.HasDownloadsOpen, window.CloseDownloads) = (false, null); App.Downloads.Changed -= Update; });
    }

    private Action Close { get; set; } = () => { };

    private DownloadsPopover(MainWindow window)
    {
        _window = window;
        var theme = window.Theme;
        Width = 320;
        _speed = Views.Text("", 11.5, theme.Ink(0.55));
        _none = Views.Text("Nothing downloaded yet", 12.5, theme.Ink(0.55));
        (_none.HorizontalAlignment, _none.Margin) = (HorizontalAlignment.Center, new Thickness(0, 26, 0, 26));
        PlainButton Word(string text, Action action)
        {
            var button = new PlainButton { Content = Views.Text(text, 12.5, theme.Ink(0.65)), Padding = new Thickness(6, 3, 6, 3), CornerRadius = new CornerRadius(6) };
            button.Click += (_, _) => action();
            return button;
        }
        _clear = Word("Clear", () => App.Downloads.ClearFinished(window.Browser.IsPrivate));
        var top = Views.Columns("auto,*,auto,auto", Views.Text("Downloads", 13.5, theme.Ink(), bold: true), _speed.At(left: 8), _clear, Word("Show All", () => { Close(); window.OpenOwn("downloads"); }));
        foreach (var child in top.Children.OfType<FrameworkElement>()) child.VerticalAlignment = VerticalAlignment.Center;
        top.Padding = new Thickness(14, 8, 8, 8);
        Children.Add(top);
        Children.Add(new Border { Height = 1, Background = theme.Ink(0.09) });
        Children.Add(_none);
        _rows.Padding = new Thickness(6);
        Children.Add(new ScrollViewer { Content = _rows, MaxHeight = 280, VerticalScrollBarVisibility = ScrollBarVisibility.Auto });
        Update();
    }

    private void Update()
    {
        var items = App.Downloads.For(_window.Browser.IsPrivate).Take(50).ToList();
        foreach (var (id, row) in _shown.ToList())
            if (items.All(i => i.Id != id)) { _rows.Children.Remove(row); _shown.Remove(id); }
        for (var i = 0; i < items.Count; i++)
        {
            if (!_shown.TryGetValue(items[i].Id, out var row))
            {
                _shown[items[i].Id] = row = new DownloadRow(_window, items[i]);
                _rows.Children.Insert(Math.Min(i, _rows.Children.Count), row);
            }
            row.Update();
        }
        _none.Visibility = items.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
        _rows.Visibility = items.Count == 0 ? Visibility.Collapsed : Visibility.Visible;
        _clear.Visibility = items.Any(i => i.State is DownloadState.Finished or DownloadState.Failed) ? Visibility.Visible : Visibility.Collapsed;
        var speed = items.Sum(i => i.State == DownloadState.Running ? i.Speed : 0);
        _speed.Text = speed > 0 ? Downloads.Size(speed) + "/s" : "";
    }
}

public sealed class DownloadRow : Grid
{
    private readonly MainWindow _window;
    private readonly DownloadItem _item;
    private readonly Icon _icon;
    private readonly TextBlock _name, _left, _right;
    private readonly ProgressBar _bar;
    private readonly PlainButton _action;
    private DownloadState? _state;

    public DownloadRow(MainWindow window, DownloadItem item)
    {
        (_window, _item) = (window, item);
        var theme = window.Theme;
        _icon = new Icon("arrow.down.circle", 17, theme.Ink(0.6));
        _name = Views.Text("", 12.5, theme.Ink());
        _bar = new ProgressBar { Foreground = theme.Accent(), Background = theme.Ink(0.12), MinHeight = 3, Margin = new Thickness(0, 4, 0, 2) };
        (_left, _right) = (Views.Text("", 11, theme.Ink(0.55)), Views.Text("", 11, theme.Ink(0.55)));
        _action = Views.IconButton(theme, "xmark", "Stop", Act, 24, 12);
        var words = Views.Column(1, _name, _bar, Views.Columns("*,auto", _left, _right));
        Padding = new Thickness(8, 7, 6, 7);
        ColumnSpacing = 10;
        CornerRadius = new CornerRadius(8);
        foreach (var width in new[] { GridLength.Auto, new GridLength(1, GridUnitType.Star), GridLength.Auto }) ColumnDefinitions.Add(new ColumnDefinition { Width = width });
        SetColumn(words, 1);
        SetColumn(_action, 2);
        Children.Add(_icon);
        Children.Add(words);
        Children.Add(_action);
        Background = theme.Ink(0);
        PointerEntered += (_, _) => Background = theme.Ink(0.06);
        PointerExited += (_, _) => Background = theme.Ink(0);
        DoubleTapped += (_, _) => { if (_item.State == DownloadState.Finished) Downloads.Open(_item); };
    }

    private void Act()
    {
        switch (_item.State)
        {
            case DownloadState.Running or DownloadState.Queued: App.Downloads.Stop(_item); break;
            case DownloadState.Finished: Downloads.Reveal(_item.Path); break;
            default: App.Downloads.Resume(_item, _window); break;
        }
    }

    public void Update()
    {
        var theme = _window.Theme;
        _name.Text = _item.Name;
        if (_state != _item.State)
        {
            _state = _item.State;
            _icon.Symbol = _item.State switch { DownloadState.Finished => "doc.fill", DownloadState.Failed => "exclamationmark.triangle", _ => "arrow.down.circle" };
            var (symbol, help) = _item.State switch
            {
                DownloadState.Running or DownloadState.Queued => ("xmark", "Stop"), DownloadState.Finished => ("magnifyingglass", "Show in File Explorer"),
                DownloadState.Paused => ("arrow.clockwise", "Resume"), _ => ("arrow.clockwise", _item.Transfer is null ? "Try Again" : "Resume"),
            };
            ((Icon)_action.Content).Symbol = symbol;
            Views.Help(_action, help);
            _bar.Visibility = _item.State == DownloadState.Running ? Visibility.Visible : Visibility.Collapsed;
            _left.Foreground = _item.State == DownloadState.Failed ? theme.Fixed(Theme.Red) : theme.Ink(0.55);
        }
        (_bar.IsIndeterminate, _bar.Value) = (_item.Total == 0, _item.Progress * 100);
        (_left.Text, _right.Text) = _item.State switch
        {
            DownloadState.Running => (_item.Total > 0 ? $"{Downloads.Size(_item.Received)} of {Downloads.Size(_item.Total)}" : Downloads.Size(_item.Received), Rate()),
            DownloadState.Finished => (Summary(), ""),
            DownloadState.Queued => ("Waiting its turn", ""),
            DownloadState.Paused => (_item.Reason ?? "Paused", _item.Total > 0 ? $"{Downloads.Size(_item.Received)} of {Downloads.Size(_item.Total)}" : ""),
            _ => (_item.Reason ?? "It didn’t finish", ""),
        };
    }

    private string Rate() => _item.Speed < 1 ? "" : $"{Downloads.Size(_item.Speed)}/s" + (_item.Total > 0 ? $" · {Time((_item.Total - _item.Received) / _item.Speed)} left" : "");

    /// <summary>"45.6 MB · 12s · 3.8 MB/s".</summary>
    private string Summary()
    {
        List<string> parts = [Downloads.Size(_item.Total)];
        if (_item.Finished is { } end && (end - _item.Started).TotalSeconds is var took)
        {
            parts.Add(Time(took));
            if (took > 0.5 && _item.Total > 0) parts.Add(Downloads.Size(_item.Total / took) + "/s");
        }
        return string.Join(" · ", parts);
    }

    private static string Time(double seconds) => TimeSpan.FromSeconds(Math.Clamp(Math.Round(seconds), 1, 359999)) is var t && t.TotalHours >= 1 ? $"{(int)t.TotalHours}h {t.Minutes}m" : t.TotalMinutes >= 1 ? $"{t.Minutes}m {t.Seconds}s" : $"{t.Seconds}s";
}
