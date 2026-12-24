using Microsoft.UI;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Media;
using Tuff.Model;
using Windows.UI;

namespace Tuff;

/// <summary>A window's colours. Views take brushes from here once: a change of space or setting changes the brushes' own
/// colours, so everything drawn with them follows without being made again.</summary>
public sealed class Theme
{
    private enum Kind { Ink, Accent, Tint, Panel, Page, Fixed }
    private readonly Dictionary<(Kind, int, Rgb), SolidColorBrush> _brushes = [];

    public Rgb Tint { get; private set; } = Rgb.Parse("#0E1A1C");
    public bool IsDark { get; private set; } = true;
    /// <summary>The page area is dark (Settings → Theme), whatever the tint.</summary>
    public bool PagesAreDark { get; private set; } = true;
    public event Action? Changed;

    /// <summary>Text and icons, and everything drawn in a lighter shade of them.</summary>
    public SolidColorBrush Ink(double opacity = 1) => Brush(Kind.Ink, opacity);
    /// <summary>What's selected or on: the tint's hue, bright enough to stand out.</summary>
    public SolidColorBrush Accent(double opacity = 1) => Brush(Kind.Accent, opacity);
    public SolidColorBrush TintAt(double opacity) => Brush(Kind.Tint, opacity);
    /// <summary>Cards that float over a page.</summary>
    public SolidColorBrush Panel(double opacity = 1) => Brush(Kind.Panel, opacity);
    /// <summary>Behind a page, before it draws.</summary>
    public SolidColorBrush Page => Brush(Kind.Page, 1);
    public SolidColorBrush Fixed(Rgb color, double opacity = 1) => Brush(Kind.Fixed, opacity, color);
    public static readonly Rgb Red = new(240, 87, 87);
    public static readonly Rgb Orange = new(255, 159, 10);

    public ElementTheme ElementTheme => IsDark ? ElementTheme.Dark : ElementTheme.Light;
    public Color InkColor => IsDark ? Colors.White : Color.FromArgb(255, 20, 20, 22);
    public Color PageColor => PagesAreDark ? Color.FromArgb(255, 24, 24, 26) : Colors.White;

    /// <summary>`isDark` is for the user's choice of light or dark text, whatever the tint.</summary>
    public void Apply(Rgb tint, bool pagesAreDark, bool? isDark = null)
    {
        var dark = isDark ?? tint.IsDark;
        if (tint == Tint && dark == IsDark && pagesAreDark == PagesAreDark && _brushes.Count > 0) return;
        (Tint, IsDark, PagesAreDark) = (tint, dark, pagesAreDark);
        foreach (var ((kind, opacity, color), brush) in _brushes) brush.Color = Paint(kind, opacity, color);
        Changed?.Invoke();
    }

    private SolidColorBrush Brush(Kind kind, double opacity, Rgb color = default)
    {
        var key = (kind, (int)Math.Round(opacity * 1000), color);
        if (!_brushes.TryGetValue(key, out var brush)) _brushes[key] = brush = new SolidColorBrush(Paint(kind, key.Item2, color));
        return brush;
    }

    private Color Paint(Kind kind, int opacity, Rgb color)
    {
        var alpha = (byte)Math.Round(opacity * 0.255);
        return kind switch
        {
            Kind.Ink => WithAlpha(InkColor, alpha),
            Kind.Accent => Of(Tint.Accent(), alpha),
            Kind.Tint => Of(Tint, alpha),
            Kind.Panel => Of(Tint.Mix(IsDark ? new(58, 58, 62) : new(255, 255, 255), IsDark ? 0.55 : 0.6), alpha),
            Kind.Page => PageColor,
            _ => Of(color, alpha),
        };
    }

    private static Color WithAlpha(Color c, byte alpha) => Windows.UI.Color.FromArgb(alpha, c.R, c.G, c.B);
    public static Color Of(Rgb c, byte alpha = 255) => Windows.UI.Color.FromArgb(alpha, c.R, c.G, c.B);
    public static SolidColorBrush Clear { get; } = new(Colors.Transparent);
}
