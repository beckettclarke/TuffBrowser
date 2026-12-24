using System.Runtime.InteropServices.WindowsRuntime;
using Microsoft.UI;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using Tuff.Model;
using Windows.Foundation;
using Windows.UI;

namespace Tuff;

/// <summary>What's behind everything in a window: its tint, then a sheen, then film grain. The Mac's `WindowBackground`.</summary>
public sealed partial class WindowSurface : Grid
{
    private readonly Border _tint = new(), _sheen = new();
    private readonly Canvas _grain = new();
    private WriteableBitmap? _noise;
    private double _drawnFor = -1, _amount, _covered;

    public WindowSurface()
    {
        IsHitTestVisible = false;
        Children.Add(_tint);
        Children.Add(_sheen);
        Children.Add(_grain);
        SizeChanged += (_, _) => Tile();
    }

    /// <summary>`color` has the tint's own opacity.</summary>
    public void Show(ThemeSettings theme, Rgb tint, Color color, bool fades)
    {
        // A brush of its own, not the theme's: going to another space fades its colour in.
        if ((_tint.Background as SolidColorBrush)?.Color != color)
        {
            _tint.BackgroundTransition = !fades || Motion.IsReduced ? null : new BrushTransition { Duration = TimeSpan.FromSeconds(0.3 / Motion.Speed) };
            _tint.Background = new SolidColorBrush(color);
        }
        var isPlain = theme.Style == BackgroundStyle.Seamless;
        var sheen = isPlain ? 0 : theme.Sheen;
        if (sheen <= 0) _sheen.Background = null;
        else if (_sheen.Tag as double? != sheen)
        {
            var strength = (byte)Math.Round(25.5 * sheen);
            _sheen.Background = new LinearGradientBrush
            {
                StartPoint = new(0, 0), EndPoint = new(1, 1),
                GradientStops =
                {
                    new GradientStop { Offset = 0, Color = Color.FromArgb(strength, 255, 255, 255) }, new GradientStop { Offset = 0.45, Color = Color.FromArgb(0, 255, 255, 255) },
                    new GradientStop { Offset = 0.45, Color = Color.FromArgb(0, 0, 0, 0) }, new GradientStop { Offset = 1, Color = Color.FromArgb(strength, 0, 0, 0) },
                },
            };
        }
        _sheen.Tag = sheen;
        _amount = isPlain ? 0 : theme.Grain * 0.5;
        // A step at a time, so a colour that fades or slides doesn't draw it again each time.
        Speckle(Math.Round(tint.Luminance * 12) / 12);
        Tile();
    }

    private const int Side = 192;

    /// <summary>The Mac lays its grain over the tint in "overlay" mode, which XAML doesn't have. On one colour that only makes each
    /// speck so much lighter or darker, so the specks are drawn that strong.</summary>
    private void Speckle(double luminance)
    {
        _grain.Opacity = _amount;
        if (_amount <= 0 || _drawnFor == luminance) return;
        _drawnFor = luminance;
        var random = new Random(7);
        var pixels = new byte[Side * Side * 4];
        var under = Math.Clamp(luminance, 0.02, 0.98);
        for (var i = 0; i < pixels.Length; i += 4)
        {
            var (isWhite, alpha) = (random.Next(2) == 0, random.Next(151) / 255.0);
            // Overlay with white or black, as a share of the way there.
            var strength = isWhite ? under < 0.5 ? under / (1 - under) : 1 : under < 0.5 ? 1 : (1 - under) / under;
            var a = (byte)Math.Round(255 * alpha * strength);
            pixels[i + 3] = a;
            if (isWhite) pixels[i] = pixels[i + 1] = pixels[i + 2] = a;
        }
        _noise = new WriteableBitmap(Side, Side);
        pixels.CopyTo(0, _noise.PixelBuffer, 0, pixels.Length);
        _noise.Invalidate();
        _covered = 0;
        _grain.Children.Clear();
    }

    private void Tile()
    {
        var isShown = _amount > 0 && ActualWidth > 0;
        _grain.Visibility = isShown ? Visibility.Visible : Visibility.Collapsed;
        if (!isShown || _noise is null) return;
        _grain.Clip = new RectangleGeometry { Rect = new Rect(0, 0, ActualWidth, ActualHeight) };
        const double size = Side / 2.0;
        // Laid out for the largest the window has been.
        if (ActualWidth * 10_000 + ActualHeight == _covered) return;
        _covered = ActualWidth * 10_000 + ActualHeight;
        var (columns, rows) = ((int)Math.Ceiling(ActualWidth / size), (int)Math.Ceiling(ActualHeight / size));
        while (_grain.Children.Count < columns * rows) _grain.Children.Add(new Image { Source = _noise, Width = size, Height = size, Stretch = Stretch.Fill });
        for (var i = 0; i < _grain.Children.Count; i++)
        {
            var image = (Image)_grain.Children[i];
            image.Visibility = i < columns * rows ? Visibility.Visible : Visibility.Collapsed;
            Canvas.SetLeft(image, i % columns * size);
            Canvas.SetTop(image, i / columns * size);
        }
    }
}
