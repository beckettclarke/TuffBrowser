using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Tuff.Model;

namespace Tuff;

/// <summary>The parts Settings and the welcome card are made of.</summary>
public static class Pieces
{
    /// <summary>Rows on one plate, with a line between them.</summary>
    public static Border Plate(Theme theme, params FrameworkElement?[] rows)
    {
        var stack = new StackPanel();
        foreach (var row in rows.OfType<FrameworkElement>())
        {
            if (stack.Children.Count > 0) stack.Children.Add(new Border { Height = 1, Background = theme.Ink(0.07), Margin = new Thickness(14, 0, 14, 0) });
            stack.Children.Add(row);
        }
        return new Border { Child = stack, Background = theme.Ink(0.05), BorderBrush = theme.Ink(0.07), BorderThickness = new Thickness(1), CornerRadius = new CornerRadius(12) };
    }

    public static Grid Row(Theme theme, string title, string? help, FrameworkElement control, string? symbol = null)
    {
        var words = Views.Column(2, Views.Text(title, 13.5, theme.Ink(), wrap: true));
        if (help is not null) words.Children.Add(Views.Text(help, 12, theme.Ink(0.55), wrap: true));
        words.VerticalAlignment = VerticalAlignment.Center;
        control.VerticalAlignment = VerticalAlignment.Center;
        // Windows' switches keep room around them that a row has already.
        control.Margin = control is ToggleSwitch ? new Thickness(16, -7, 0, -7) : new Thickness(16, 0, 0, 0);
        var row = Views.Columns("*,auto", symbol is null ? words : words.At(left: 26), control);
        if (symbol is not null) row.Children.Add(new Icon(symbol, 15, theme.Ink(0.6)) { HorizontalAlignment = HorizontalAlignment.Left });
        row.Padding = new Thickness(14, 10, 14, 10);
        row.MinHeight = 46;
        row.Tag = title;
        return row;
    }

    public static Grid Switch(Theme theme, string title, string? help, bool on, Action<bool> tell, string? symbol = null)
    {
        var toggle = new ToggleSwitch { IsOn = on, OnContent = null, OffContent = null, MinWidth = 0 };
        toggle.Toggled += (_, _) => tell(toggle.IsOn);
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(toggle, title);
        return Row(theme, title, help, toggle, symbol);
    }

    public static Border Segments<T>(Theme theme, string title, (string Label, T Value)[] options, T now, Action<T> pick)
    {
        var row = Views.Row(2);
        void Fill()
        {
            row.Children.Clear();
            foreach (var (label, value) in options)
            {
                var isOn = EqualityComparer<T>.Default.Equals(value, now);
                var button = new PlainButton { Content = Views.Text(label, 12.5, theme.Ink(isOn ? 1 : 0.7), bold: isOn).At(11, 0, 11, 1), Height = 24, CornerRadius = new CornerRadius(7), Rest = isOn ? theme.Ink(0.17) : Theme.Clear, Hover = theme.Ink(isOn ? 0.17 : 0.07) };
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
        return new Border { Child = row, Background = theme.Ink(0.07), CornerRadius = new CornerRadius(9), Padding = new Thickness(2) };
    }

    public static PlainButton Button(Theme theme, string title, Action run, bool danger = false)
    {
        var button = new PlainButton { Content = Views.Text(title, 12.5, danger ? theme.Fixed(Theme.Red) : theme.Ink(), bold: true).At(14, 0, 14, 1), Height = 28, CornerRadius = new CornerRadius(14), Rest = theme.Ink(0.1), Hover = theme.Ink(0.17) };
        button.Click += (_, _) => run();
        return button;
    }

    /// <summary>A choice drawn as a picture with its name under it, ringed when it's the one.</summary>
    public static PlainButton Tile(Theme theme, FrameworkElement picture, string title, bool isOn, double height, Action pick)
    {
        var frame = new Border { Child = picture, Height = height, CornerRadius = new CornerRadius(9), BorderBrush = theme.Ink(isOn ? 0.85 : 0.12), BorderThickness = new Thickness(isOn ? 2 : 1) };
        var name = Views.Text(title, 12, theme.Ink(isOn ? 0.95 : 0.7), bold: isOn);
        name.HorizontalAlignment = HorizontalAlignment.Center;
        var button = new PlainButton { Content = Views.Column(7, frame, name).At(5, 5, 5, 6), CornerRadius = new CornerRadius(12), Hover = theme.Ink(0.07), HorizontalAlignment = HorizontalAlignment.Stretch };
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(button, title + (isOn ? ", chosen" : ""));
        button.Click += (_, _) => pick();
        return button;
    }

    /// <summary>A little window in one of the background styles.</summary>
    public static Grid WindowSketch(Theme theme, BackgroundStyle style, Rgb tint)
    {
        var isPlain = style == BackgroundStyle.Seamless;
        var page = new Rgb(246, 246, 248);
        var behind = new LinearGradientBrush { StartPoint = new(0, 0), EndPoint = new(1, 1) };
        foreach (var (at, color) in new[] { (0.0, new Rgb(92, 134, 214)), (0.5, new Rgb(196, 118, 170)), (1.0, new Rgb(240, 170, 104)) }) behind.GradientStops.Add(new GradientStop { Offset = at, Color = Theme.Of(color) });
        var ink = (isPlain ? page : tint).IsDark ? new Rgb(255, 255, 255) : new Rgb(20, 20, 22);
        var tabs = Views.Column(5);
        for (var i = 0; i < 3; i++) tabs.Children.Add(new Border { Height = 5, CornerRadius = new CornerRadius(2.5), Background = theme.Fixed(ink, i == 0 ? 0.55 : 0.25) });
        var layers = new Grid { Background = behind };
        layers.Children.Add(new Border { Background = theme.Fixed(isPlain ? page : tint, style switch { BackgroundStyle.Glass => 0.6, BackgroundStyle.Vibrancy => 0.82, _ => 1 }) });
        layers.Children.Add(Views.Columns("30*,70*", tabs.At(9, 12, 7), new Border { Background = theme.Fixed(page), CornerRadius = new CornerRadius(isPlain ? 0 : 5), Margin = isPlain ? default : new Thickness(0, 6, 6, 6) }));
        return layers;
    }

    public static Grid Pick(Theme theme, string title, string[] options, int now, Action<int> chosen, string? help = null, string? symbol = null)
    {
        var box = new ComboBox { MinWidth = 150, FontSize = 13, CornerRadius = new CornerRadius(8) };
        foreach (var option in options) box.Items.Add(option);
        box.SelectedIndex = now;
        box.SelectionChanged += (_, _) => { if (box.SelectedIndex >= 0 && box.SelectedIndex != now) { now = box.SelectedIndex; chosen(now); } };
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(box, title);
        return Row(theme, title, help, box, symbol);
    }
}
