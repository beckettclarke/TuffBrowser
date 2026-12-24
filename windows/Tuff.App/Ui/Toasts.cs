using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Tuff;

/// <summary>Short notes at the bottom of the window, which leave by themselves.</summary>
public sealed partial class Toasts : StackPanel
{
    private readonly Theme _theme;

    public Toasts(Theme theme)
    {
        _theme = theme;
        Spacing = 8;
        HorizontalAlignment = HorizontalAlignment.Center;
        VerticalAlignment = VerticalAlignment.Bottom;
        Margin = new Thickness(0, 0, 0, 28);
    }

    public void Show(string symbol, string text, string? action, Action? run)
    {
        var row = Views.Row(9, new Icon(symbol, 15, _theme.Ink(0.8)), Views.Text(text, 13, _theme.Ink()));
        ((TextBlock)row.Children[1]).MaxWidth = 460;
        var toast = new Border
        {
            Tag = text, Child = row, Background = _theme.Panel(), BorderBrush = _theme.Ink(0.14), BorderThickness = new Thickness(1), CornerRadius = new CornerRadius(18),
            Padding = new Thickness(14, 0, action is null ? 16 : 5, 0), Height = 36, HorizontalAlignment = HorizontalAlignment.Center,
        };
        if (action is not null)
        {
            var button = new PlainButton { Content = Views.Text(action, 12.5, _theme.Ink(), bold: true).At(12, 0, 12, 1), Height = 26, CornerRadius = new CornerRadius(13), Rest = _theme.Ink(0.1), Hover = _theme.Ink(0.18) };
            button.Click += (_, _) => { Children.Remove(toast); run?.Invoke(); };
            row.Children.Add(button.At(left: 4));
        }
        // Said again, it takes the old one's place.
        if (Children.OfType<Border>().FirstOrDefault(t => (string)t.Tag == text) is { } same) Children.Remove(same);
        while (Children.Count >= 3) Children.RemoveAt(0);
        Children.Add(toast);
        Views.Appear(toast, fromY: 10);
        var timer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(action is null ? 3 : 6) };
        timer.Tick += (_, _) => { timer.Stop(); Children.Remove(toast); };
        timer.Start();
    }
}
