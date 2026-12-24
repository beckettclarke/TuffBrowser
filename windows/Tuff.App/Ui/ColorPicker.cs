using Microsoft.UI;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Shapes;
using Tuff.Model;
using Windows.UI;

namespace Tuff;

/// <summary>Picks a tint: a pad of hue across and lightness down, a row of presets in pages, and the colour's own number to type.
/// The Mac's SpaceColorPicker.</summary>
public sealed partial class TintPicker : StackPanel
{
    private const double Saturation = 0.42, Lightest = 0.9, Darkest = 0.085, Curve = 1.25, Inset = 14, PadHeight = 132;
    private readonly Theme _theme;
    private readonly Action<string> _pick;
    private readonly TextBox _number;
    private readonly Grid _pad;
    private readonly Ellipse _handle;
    private readonly Grid _presets = new();
    private readonly TranslateTransform _at = new();
    private string _hex;
    private int _page;
    /// <summary>Where on the pad the colour was picked. A colour's number is coarser than the pad, so read back it could be a little off.</summary>
    private (string Hex, double X, double Y)? _anchor;

    public TintPicker(Theme theme, string hex, Action<string> pick, string title = "Colour")
    {
        (_theme, _hex, _pick) = (theme, hex, pick);
        Spacing = 10;
        _number = Fields.Box(theme, "", 11, hex.ToUpperInvariant());
        (_number.FontFamily, _number.TextAlignment, _number.Width, _number.Opacity) = (Views.Mono, TextAlignment.Right, 72, 0.7);
        _number.KeyDown += (_, e) => { if (e.Key == global::Windows.System.VirtualKey.Enter) { Typed(); e.Handled = true; } };
        _number.LostFocus += (_, _) => Typed();
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(_number, "Colour’s number");
        Children.Add(Views.Columns("*,auto", Views.Text(title, 11, theme.Ink(0.55), bold: true), _number));

        _handle = new Ellipse
        {
            Width = 24, Height = 24, Stroke = new SolidColorBrush(Colors.White), StrokeThickness = 3.5, HorizontalAlignment = HorizontalAlignment.Left, VerticalAlignment = VerticalAlignment.Top,
            RenderTransform = _at, IsHitTestVisible = false,
        };
        _pad = new Grid { Height = PadHeight, CornerRadius = new CornerRadius(14), Background = Theme.Clear };
        Draw();
        _pad.SizeChanged += (_, _) => { Draw(); Place(); };
        _pad.PointerPressed += (_, e) => { _pad.CapturePointer(e.Pointer); PickAt(e); };
        _pad.PointerMoved += (_, e) => { if (_pad.PointerCaptures?.Count > 0) PickAt(e); };
        _pad.PointerReleased += (_, e) => _pad.ReleasePointerCapture(e.Pointer);
        Children.Add(_pad);

        _page = Math.Max(0, Array.FindIndex(Look.SpaceColors, c => c.Equals(hex, StringComparison.OrdinalIgnoreCase)) / 6);
        Children.Add(Views.Columns("20,*,20", Views.IconButton(theme, "chevron.left", "Colours before these", () => Turn(-1), 20, 11), _presets, Views.IconButton(theme, "chevron.right", "More colours", () => Turn(1), 20, 11)));
        ShowPresets();
    }

    private static double LightnessAt(double y) => Darkest + (Lightest - Darkest) * Math.Pow(1 - y, Curve);

    private void Draw()
    {
        _pad.Children.Clear();
        var (width, height) = (Math.Max(1, _pad.ActualWidth), PadHeight);
        static LinearGradientBrush Down() => new() { StartPoint = new(0, 0), EndPoint = new(0, 1) };
        var across = new LinearGradientBrush { StartPoint = new(0, 0), EndPoint = new(1, 0) };
        for (var i = 0; i <= 12; i++)
            across.GradientStops.Add(new GradientStop { Offset = (Inset + i / 12.0 * (width - Inset * 2)) / width, Color = Theme.Of(Rgb.FromHsl(i % 12 * 30, Saturation, 0.5)) });
        // Lightness is a straight mix with white or black, so two layers over the hues give each colour exactly.
        var (white, black) = (Down(), Down());
        for (var y = 0.0; y <= 1.001; y += 0.05)
        {
            var (at, light) = ((Inset + y * (height - Inset * 2)) / height, LightnessAt(y));
            white.GradientStops.Add(new GradientStop { Offset = at, Color = Color.FromArgb((byte)(255 * Math.Max(0, (light - 0.5) / 0.5)), 255, 255, 255) });
            black.GradientStops.Add(new GradientStop { Offset = at, Color = Color.FromArgb((byte)(255 * Math.Max(0, (0.5 - light) / 0.5)), 0, 0, 0) });
        }
        foreach (var fill in new[] { across, white, black }) _pad.Children.Add(new Border { Background = fill, IsHitTestVisible = false });
        _pad.Children.Add(new Border { BorderBrush = _theme.Ink(0.18), BorderThickness = new Thickness(1), CornerRadius = new CornerRadius(14), IsHitTestVisible = false });
        _pad.Children.Add(_handle);
    }

    private void Place()
    {
        double x, y;
        if (_anchor is { } anchor && anchor.Hex.Equals(_hex, StringComparison.OrdinalIgnoreCase)) (x, y) = (anchor.X, anchor.Y);
        else
        {
            var (h, _, l) = Rgb.Parse(_hex).ToHsl();
            (x, y) = (h / 360, 1 - Math.Pow(Math.Clamp((l - Darkest) / (Lightest - Darkest), 0, 1), 1 / Curve));
        }
        _handle.Fill = new SolidColorBrush(Theme.Of(Rgb.Parse(_hex)));
        (_at.X, _at.Y) = (Inset + x * (_pad.ActualWidth - Inset * 2) - 12, Inset + y * (PadHeight - Inset * 2) - 12);
    }

    private void PickAt(PointerRoutedEventArgs e)
    {
        var point = e.GetCurrentPoint(_pad).Position;
        var (x, y) = (Math.Clamp((point.X - Inset) / (_pad.ActualWidth - Inset * 2), 0, 1), Math.Clamp((point.Y - Inset) / (PadHeight - Inset * 2), 0, 1));
        var picked = Rgb.FromHsl(x * 360 % 360, Saturation, LightnessAt(y)).ToString();
        _anchor = (picked, x, y);
        if (picked != _hex) Choose(picked); else Place();
        e.Handled = true;
    }

    private void Choose(string hex)
    {
        _hex = hex;
        _number.Text = hex.ToUpperInvariant();
        Place();
        ShowPresets();
        _pick(hex);
    }

    private void Typed()
    {
        var text = _number.Text.Trim().TrimStart('#').ToUpperInvariant();
        if (text.Length == 3) text = string.Concat(text.Select(c => $"{c}{c}"));
        if (text.Length != 6 || !text.All(char.IsAsciiHexDigit)) { _number.Text = _hex.ToUpperInvariant(); return; }
        if (!("#" + text).Equals(_hex, StringComparison.OrdinalIgnoreCase)) Choose("#" + text);
    }

    private void Turn(int by)
    {
        var count = Look.SpaceColors.Length / 6;
        _page = (_page + by + count) % count;
        ShowPresets();
        Motion.Slide(_presets, new(by * 40, 0), default, 0.3, 0.82, (0, 1));
    }

    private void ShowPresets()
    {
        _presets.Children.Clear();
        _presets.Children.Add(Views.Cells(6, Look.SpaceColors.Skip(_page * 6).Take(6).Select(color => Swatch(_theme, color, color.Equals(_hex, StringComparison.OrdinalIgnoreCase), 24, () => Choose(color))), 0));
    }

    /// <summary>A round colour to pick, ringed when it's the one.</summary>
    public static PlainButton Swatch(Theme theme, string color, bool isPicked, double size, Action pick)
    {
        var dot = new Border { Width = size, Height = size, CornerRadius = new CornerRadius(size / 2), Background = theme.Fixed(Rgb.Parse(color)), BorderBrush = theme.Ink(0.28), BorderThickness = new Thickness(1), HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center };
        var ring = size + 8;
        var button = new PlainButton
        {
            Content = dot, Width = ring, Height = ring, CornerRadius = new CornerRadius(ring / 2), BorderThickness = new Thickness(2), BorderBrush = isPicked ? theme.Ink(0.85) : Theme.Clear, HorizontalAlignment = HorizontalAlignment.Center,
        };
        Views.Help(button, color);
        button.Click += (_, _) => pick();
        return button;
    }

    /// <summary>The first few colours in a row, and a ring of every hue that opens the rest.</summary>
    public static StackPanel Row(Theme theme, string now, Action<string> pick)
    {
        var row = Views.Row(0);
        Show(now);
        return row;

        void Show(string hex)
        {
            row.Children.Clear();
            var colors = Look.SpaceColors.Take(8).ToList();
            foreach (var color in colors) row.Children.Add(Swatch(theme, color, color.Equals(hex, StringComparison.OrdinalIgnoreCase), 18, () => { Show(color); pick(color); }));
            var isOwn = !colors.Contains(hex, StringComparer.OrdinalIgnoreCase);
            var hues = new LinearGradientBrush { StartPoint = new(0, 0), EndPoint = new(1, 1) };
            for (var i = 0; i <= 6; i++) hues.GradientStops.Add(new GradientStop { Offset = i / 6.0, Color = Theme.Of(Rgb.FromHsl(i % 6 * 60, 0.85, 0.55)) });
            var rest = Swatch(theme, isOwn ? hex : "#808080", isOwn, 18, () => { });
            rest.Content = new Border { Width = 18, Height = 18, CornerRadius = new CornerRadius(9), BorderBrush = hues, BorderThickness = new Thickness(3), Background = isOwn ? theme.Fixed(Rgb.Parse(hex)) : null, HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center };
            Views.Help(rest, "More colours");
            rest.Click += (_, _) =>
            {
                var last = hex;
                var picker = new TintPicker(theme, hex, color => { last = color; pick(color); }) { Width = 232 };
                var flyout = Popover.Make(theme, picker);
                flyout.Closed += (_, _) => Show(last);
                flyout.ShowAt(rest);
            };
            row.Children.Add(rest);
        }
    }
}
