using System.Globalization;

namespace Tuff.Model;

/// <summary>Colours and icons spaces and folders can have: the same as the other apps' (shared/TuffKit/Model/SpaceLook.swift,
/// FolderLook.swift), since they sync by name.</summary>
public static class Look
{
    public static readonly string[] SpaceIcons =
    [
        "bookmark.fill", "flask.fill", "book.fill", "house.fill", "briefcase.fill", "gamecontroller.fill",
        "music.note", "star.fill", "heart.fill", "graduationcap.fill", "cart.fill", "paintbrush.fill",
        "hammer.fill", "globe", "leaf.fill", "moon.fill", "bolt.fill", "film.fill",
        "terminal.fill", "airplane", "camera.fill", "cup.and.saucer.fill", "dumbbell.fill", "sparkles",
    ];

    public static readonly string[] SpaceColors =
    [
        "#0E1A1C", "#111827", "#1C1329", "#26140F", "#0F2417", "#1A1A1D",
        "#2A1020", "#0B2233", "#1F2A44", "#2D2416", "#163028", "#2E1A3A",
        "#3E5266", "#4E6151", "#6B4E71", "#8A5A44", "#3F6663", "#76705F",
        "#E9E1D2", "#D3E4F0", "#F1D9DC", "#DDEBD8", "#E6DDF3", "#F3E7C9",
    ];

    public static readonly (string Name, string Label, Rgb Color)[] FolderColors =
    [
        ("grey", "Grey", new(143, 148, 158)), ("blue", "Blue", new(64, 143, 250)), ("red", "Red", new(240, 87, 87)),
        ("yellow", "Yellow", new(242, 194, 56)), ("green", "Green", new(61, 194, 112)), ("pink", "Pink", new(240, 112, 173)),
        ("purple", "Purple", new(173, 112, 245)), ("cyan", "Cyan", new(51, 189, 219)), ("orange", "Orange", new(245, 143, 56)),
    ];

    public static readonly string[] FolderIcons =
    [
        "star.fill", "heart.fill", "bookmark.fill", "bolt.fill", "sparkles", "flame.fill",
        "house.fill", "briefcase.fill", "graduationcap.fill", "book.fill", "doc.fill", "tray.fill",
        "terminal.fill", "hammer.fill", "wrench.and.screwdriver.fill", "flask.fill", "lightbulb.fill", "paintbrush.fill",
        "globe", "envelope.fill", "bubble.left.fill", "person.2.fill", "newspaper.fill", "calendar",
        "cart.fill", "creditcard.fill", "airplane", "map.fill", "cup.and.saucer.fill", "leaf.fill",
        "music.note", "film.fill", "camera.fill", "gamecontroller.fill", "lock.fill",
    ];
}

public readonly record struct Rgb(byte R, byte G, byte B)
{
    public static Rgb Parse(string? hex, Rgb fallback = default)
    {
        var text = hex?.TrimStart('#');
        return text?.Length == 6 && int.TryParse(text, NumberStyles.HexNumber, CultureInfo.InvariantCulture, out var n)
            ? new((byte)(n >> 16), (byte)(n >> 8), (byte)n) : fallback;
    }

    /// <summary>CSS's "rgb(r, g, b)" or "rgba(r, g, b, a)", as pages give computed colours, or "#rrggbb". Null for anything else.</summary>
    public static Rgb? FromCss(string css)
    {
        if (css is ['#', _, _, _, _, _, _]) return Parse(css);
        var parts = css.StartsWith("rgb", StringComparison.Ordinal) && css.Contains('(') ? css[(css.IndexOf('(') + 1)..].TrimEnd(')').Split([',', ' ', '/'], StringSplitOptions.RemoveEmptyEntries) : [];
        return parts.Length >= 3 && parts.Take(3).All(p => double.TryParse(p, CultureInfo.InvariantCulture, out _))
            ? new(Part(parts[0]), Part(parts[1]), Part(parts[2])) : null;
        static byte Part(string text) => (byte)Math.Clamp(Math.Round(double.Parse(text, CultureInfo.InvariantCulture)), 0, 255);
    }

    public override string ToString() => $"#{R:X2}{G:X2}{B:X2}";
    /// <summary>As the Mac app weighs a tint when it picks light or dark text.</summary>
    public double Luminance => (0.2126 * R + 0.7152 * G + 0.0722 * B) / 255;
    public bool IsDark => Luminance < 0.55;

    public Rgb Mix(Rgb other, double amount) => new(Part(R, other.R, amount), Part(G, other.G, amount), Part(B, other.B, amount));
    private static byte Part(byte a, byte b, double t) => (byte)Math.Round(a + (b - a) * Math.Clamp(t, 0, 1));

    /// <summary>A highlight colour in this tint's hue, bright enough to stand out on it.</summary>
    public Rgb Accent()
    {
        var (h, s, _) = ToHsl();
        // A grey has no hue of its own to use.
        if (s < 0.08) (h, s) = (245, 0.5);
        return FromHsl(h, Math.Clamp(s * 0.9, 0.35, 0.7), IsDark ? 0.62 : 0.42);
    }

    public (double H, double S, double L) ToHsl()
    {
        double r = R / 255.0, g = G / 255.0, b = B / 255.0, max = Math.Max(r, Math.Max(g, b)), min = Math.Min(r, Math.Min(g, b));
        double l = (max + min) / 2, d = max - min;
        if (d == 0) return (0, 0, l);
        var s = l > 0.5 ? d / (2 - max - min) : d / (max + min);
        var h = max == r ? (g - b) / d + (g < b ? 6 : 0) : max == g ? (b - r) / d + 2 : (r - g) / d + 4;
        return (h * 60, s, l);
    }

    public static Rgb FromHsl(double h, double s, double l)
    {
        double c = (1 - Math.Abs(2 * l - 1)) * s, x = c * (1 - Math.Abs(h / 60 % 2 - 1)), m = l - c / 2;
        var (r, g, b) = (int)(h / 60) switch { 0 => (c, x, 0.0), 1 => (x, c, 0.0), 2 => (0.0, c, x), 3 => (0.0, x, c), 4 => (x, 0.0, c), _ => (c, 0.0, x) };
        return new((byte)Math.Round((r + m) * 255), (byte)Math.Round((g + m) * 255), (byte)Math.Round((b + m) * 255));
    }
}

/// <summary>How reader mode looks: the names and sizes the other apps use (`ReaderPreferences`).</summary>
public sealed record ReaderLook
{
    public static readonly int[] Sizes = [13, 14, 15, 16, 17, 18, 20, 22, 24, 27, 30, 34];
    public const int DefaultSize = 6;

    private readonly string _theme = "auto", _font = "serif";
    private readonly int _size = DefaultSize;
    public string Theme { get => _theme; init => _theme = value is "light" or "sepia" or "dark" ? value : "auto"; }
    public string Font { get => _font; init => _font = value == "sans" ? value : "serif"; }
    /// <summary>A place in `Sizes`.</summary>
    public int Size { get => _size; init => _size = Math.Clamp(value, 0, Sizes.Length - 1); }
    [System.Text.Json.Serialization.JsonIgnore] public int Pixels => Sizes[Size];
}
