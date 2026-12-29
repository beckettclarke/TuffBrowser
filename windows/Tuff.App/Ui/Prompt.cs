using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Tuff.Model;
using Windows.System;

namespace Tuff;

/// <summary>A question, warning or notice on Tuff's own card, never one of Windows' dialogs. The main button always shows its
/// keys: Ctrl+Enter for what can't be undone, Enter otherwise.</summary>
public sealed record Prompt
{
    public sealed record Field(string Placeholder, string Text = "", bool Secure = false, int Lines = 0);

    public string Symbol { get; init; } = "info.circle";
    public Rgb? SymbolColor { get; init; }
    public string? IconUrl { get; init; }
    /// <summary>A picture's file, in place of the icon on its plate.</summary>
    public string? Picture { get; init; }
    public required string Title { get; init; }
    public string? Subtitle { get; init; }
    public string? Message { get; init; }
    public (string Symbol, string Text)[] Items { get; init; } = [];
    /// <summary>A long text to read and select, which scrolls.</summary>
    public string? Report { get; init; }
    public string? Note { get; init; }
    public Field[] Fields { get; init; } = [];
    public string? Checkbox { get; init; }
    /// <summary>The checkbox starts ticked.</summary>
    public bool IsChecked { get; init; }
    public required string Confirm { get; init; }
    public string? Cancel { get; init; } = "Cancel";
    public string? Alternate { get; init; }
    public bool Destructive { get; init; }
    /// <summary>A page's own (`alert`), which mustn't keep a window from closing.</summary>
    public bool IsPageDialog { get; init; }
}

public sealed record PromptResult(bool Confirmed, bool Alternate, string[] Fields, bool Checked);

/// <summary>Shows prompts over a window, one at a time.</summary>
public sealed partial class PromptHost : Grid
{
    private readonly Theme _theme;
    private readonly Action _closed;
    private readonly Queue<(Prompt Prompt, TaskCompletionSource<PromptResult> Answer)> _waiting = new();
    private (Prompt Prompt, TaskCompletionSource<PromptResult> Answer)? _current;
    private readonly List<FrameworkElement> _fields = [];
    private bool _checked;

    public PromptHost(Theme theme, Action closed)
    {
        (_theme, _closed) = (theme, closed);
        Visibility = Visibility.Collapsed;
        PointerPressed += (_, e) => e.Handled = true;
        PreviewKeyDown += KeyPressed;
        // Tab stays on the card.
        TabFocusNavigation = KeyboardNavigationMode.Cycle;
    }

    public Prompt? Current => _current?.Prompt;

    public async Task<bool> Present(Prompt prompt) => (await Ask(prompt)).Confirmed;

    public Task<PromptResult> Ask(Prompt prompt)
    {
        var answer = new TaskCompletionSource<PromptResult>();
        _waiting.Enqueue((prompt, answer));
        if (_current is null) Next();
        return answer.Task;
    }

    /// <summary>Answers what pages ask as if it was cancelled, on the card and waiting.</summary>
    public void DismissPages()
    {
        var all = _waiting.ToList();
        _waiting.Clear();
        foreach (var one in all) if (!one.Prompt.IsPageDialog) _waiting.Enqueue(one);
        if (_current is { Prompt.IsPageDialog: true } current)
        {
            Next();
            all.Insert(0, current);
        }
        foreach (var one in all) if (one.Prompt.IsPageDialog) one.Answer.TrySetResult(new(false, false, [], false));
    }

    private void Next()
    {
        Children.Clear();
        _fields.Clear();
        _checked = false;
        if (!_waiting.TryDequeue(out var next))
        {
            _current = null;
            Visibility = Visibility.Collapsed;
            _closed();
            return;
        }
        _current = next;
        Background = _theme.Fixed(default, 0.3);
        Visibility = Visibility.Visible;
        var card = Card(next.Prompt);
        Children.Add(card);
        Views.Appear(card, fromY: 6, fromScale: 0.96);
        card.Loaded += (_, _) =>
        {
            var first = _fields.FirstOrDefault() ?? FindConfirm(card);
            (first as Control)?.Focus(FocusState.Programmatic);
            if (first is TextBox box) box.SelectAll();
        };
    }

    private static PlainButton? FindConfirm(Border card) => card.Tag as PlainButton;

    public void Resolve(bool confirmed, bool alternate = false)
    {
        if (_current is not { } current) return;
        var typed = _fields.Select(f => f is PasswordBox secret ? secret.Password : ((TextBox)f).Text.Replace("\r\n", "\n").Replace('\r', '\n')).ToArray();
        var wasChecked = _checked;
        Next();
        current.Answer.TrySetResult(new(confirmed, alternate, typed, wasChecked));
    }

    private void KeyPressed(object sender, KeyRoutedEventArgs e)
    {
        if (_current is not { } current) return;
        if (e.Key == VirtualKey.Escape) { Resolve(false); e.Handled = true; }
        if (e.Key != VirtualKey.Enter) return;
        // A line break in a field of several lines.
        if (!Views.IsCtrlDown && FocusManager.GetFocusedElement(XamlRoot) is TextBox { AcceptsReturn: true }) return;
        // A stray Enter mustn't confirm something that can't be undone.
        e.Handled = true;
        if (!current.Prompt.Destructive || Views.IsCtrlDown) Resolve(true);
    }

    private Border Card(Prompt p)
    {
        var column = new StackPanel { Spacing = 14 };
        var color = p.SymbolColor ?? (p.Destructive ? Theme.Red : null as Rgb?);
        FrameworkElement icon = new Icon(p.Symbol, 21, color is null ? _theme.Ink(0.85) : _theme.Fixed(new(255, 255, 255))) { HorizontalAlignment = HorizontalAlignment.Center };
        if (p.IconUrl is not null)
        {
            var site = new SiteIcon(_theme, 26) { HorizontalAlignment = HorizontalAlignment.Center };
            site.Show(p.IconUrl, null, p.Symbol);
            icon = site;
        }
        var plate = new Border { Width = 42, Height = 42, CornerRadius = new CornerRadius(10), Background = color is { } c ? _theme.Fixed(c) : _theme.Ink(0.08), Child = icon };
        if (p.Picture is not null) plate = new Border { Width = 48, Height = 48, Child = Views.Picture(p.Picture, 48) };
        var titles = Views.Column(2, Views.Text(p.Title, 15, _theme.Ink(), bold: true, wrap: true));
        titles.VerticalAlignment = VerticalAlignment.Center;
        if (p.Subtitle is not null) titles.Children.Add(Views.Text(p.Subtitle, 12, _theme.Ink(0.6), wrap: true));
        column.Children.Add(Views.Columns("auto,*", plate, titles.At(left: 12)));
        if (p.Message is not null) column.Children.Add(Views.Text(p.Message, 13, _theme.Ink(0.8), wrap: true));
        if (p.Items.Length > 0)
        {
            var items = new StackPanel { Spacing = 8 };
            foreach (var (symbol, text) in p.Items) items.Children.Add(Views.Columns("26,*", new Icon(symbol, 14, _theme.Ink(0.65)) { HorizontalAlignment = HorizontalAlignment.Left }, Views.Text(text, 13, _theme.Ink(0.9), wrap: true)));
            column.Children.Add(new Border { Child = items, Padding = new Thickness(12), CornerRadius = new CornerRadius(11), Background = _theme.Ink(0.06) });
        }
        if (p.Report is not null)
        {
            var report = Views.Text(p.Report, 11, _theme.Ink(0.85), wrap: true);
            (report.FontFamily, report.IsTextSelectionEnabled, report.VerticalAlignment) = (Views.Mono, true, VerticalAlignment.Top);
            column.Children.Add(new Border { Child = new ScrollViewer { Content = report.At(10, 10, 10, 10) }, Height = 220, CornerRadius = new CornerRadius(8), Background = _theme.Ink(0.05) });
        }
        foreach (var field in p.Fields)
        {
            FrameworkElement box = field.Secure ? Fields.Secret(_theme, field.Placeholder, 13, field.Text) : Fields.Box(_theme, field.Placeholder, 13, field.Text);
            _fields.Add(box);
            if (field.Lines > 0 && box is TextBox several)
            {
                (several.AcceptsReturn, several.FontFamily, several.FontSize, several.VerticalAlignment, several.Padding) = (true, Views.Mono, 12, VerticalAlignment.Stretch, new Thickness(0, 6, 0, 6));
                ScrollViewer.SetVerticalScrollBarVisibility(several, ScrollBarVisibility.Auto);
            }
            column.Children.Add(Fields.Framed(_theme, box, field.Lines > 0 ? field.Lines * 17 + 14 : 32));
        }
        if (p.Note is not null)
        {
            var yellow = new Rgb(255, 204, 0);
            column.Children.Add(new Border
            {
                Child = Views.Columns("26,*", new Icon("exclamationmark.triangle", 14, _theme.Fixed(yellow)) { HorizontalAlignment = HorizontalAlignment.Left }, Views.Text(p.Note, 12, _theme.Ink(0.85), wrap: true)),
                Padding = new Thickness(12), CornerRadius = new CornerRadius(11), Background = _theme.Fixed(yellow, 0.12), BorderBrush = _theme.Fixed(yellow, 0.28), BorderThickness = new Thickness(1),
            });
        }
        if (p.Checkbox is not null) column.Children.Add(Toggle(p.Checkbox, p.IsChecked));

        var buttons = Views.Row(8);
        buttons.HorizontalAlignment = HorizontalAlignment.Right;
        if (p.Alternate is not null) buttons.Children.Add(Button(p.Alternate, null, _theme.Ink(0.1), _theme.Ink(0.16), _theme.Ink(), () => Resolve(false, alternate: true)));
        if (p.Cancel is not null) buttons.Children.Add(Button(p.Cancel, "Esc", _theme.Ink(0.1), _theme.Ink(0.16), _theme.Ink(), () => Resolve(false)));
        var fill = p.Destructive ? Theme.Red : _theme.Tint.Accent();
        var white = _theme.Fixed(new(255, 255, 255));
        var confirm = Button(p.Confirm, p.Destructive || p.Fields.Any(f => f.Lines > 0) ? "Ctrl+Enter" : "Enter", _theme.Fixed(fill), _theme.Fixed(fill.Mix(new(255, 255, 255), 0.12)), white, () => Resolve(true));
        buttons.Children.Add(confirm);
        column.Children.Add(buttons.At(top: 2));

        return new Border
        {
            Child = column, Width = p.Report is not null || p.Fields.Any(f => f.Lines > 0) ? 560 : 400, Padding = new Thickness(20), CornerRadius = new CornerRadius(18), Background = _theme.Panel(), Tag = confirm,
            BorderBrush = _theme.Ink(0.14), BorderThickness = new Thickness(1), HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center,
        };
    }

    private static PlainButton Button(string title, string? keys, Brush rest, Brush hover, Brush text, Action run)
    {
        var content = Views.Row(8, Views.Text(title, 13, text, bold: true).At(bottom: 1));
        if (keys is not null)
        {
            var color = ((SolidColorBrush)text).Color;
            content.Children.Add(Views.KeyHint(keys, text, new SolidColorBrush(Windows.UI.Color.FromArgb(40, color.R, color.G, color.B))));
        }
        var button = new PlainButton { Content = content.At(16, 0, keys is null ? 16 : 6), Height = 30, CornerRadius = new CornerRadius(15), Rest = rest, Hover = hover };
        button.Click += (_, _) => run();
        return button;
    }

    private PlainButton Toggle(string text, bool on)
    {
        var tick = new Icon("checkmark", 11, _theme.Fixed(new(255, 255, 255))) { HorizontalAlignment = HorizontalAlignment.Center, Visibility = Visibility.Collapsed };
        var box = new Border { Width = 17, Height = 17, CornerRadius = new CornerRadius(5), Background = _theme.Ink(0.1), BorderBrush = _theme.Ink(0.18), BorderThickness = new Thickness(1), Child = tick };
        var button = new PlainButton { Content = Views.Row(8, box, Views.Text(text, 12.5, _theme.Ink(0.85))), HorizontalAlignment = HorizontalAlignment.Left };
        void Set(bool to)
        {
            _checked = to;
            tick.Visibility = _checked ? Visibility.Visible : Visibility.Collapsed;
            box.Background = _checked ? _theme.Accent() : _theme.Ink(0.1);
        }
        button.Click += (_, _) => Set(!_checked);
        Set(on);
        return button;
    }
}
