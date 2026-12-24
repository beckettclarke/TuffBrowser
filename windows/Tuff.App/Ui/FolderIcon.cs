using System.Numerics;
using System.Runtime.InteropServices.WindowsRuntime;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using Tuff.Model;
using Windows.UI;

namespace Tuff;

/// <summary>A folder whose back and front pivot apart as it opens, with its symbol on the front: the Mac's Window/FolderIcon.swift.
/// The front hides the back without a colour of its own (the window behind can show through both), which XAML's shapes can't do, so
/// it's painted here point by point, at the screen's own size.</summary>
public sealed partial class FolderIcon : Canvas
{
    private readonly Theme _theme;
    private readonly double _size;
    private readonly Image _image = new() { Stretch = Stretch.Fill };
    private readonly Icon _badge;
    private readonly Spring _open;
    private WriteableBitmap? _bitmap;
    private (double, Color, Color, bool, bool, double) _drawn;
    private Rgb? _tint;
    private bool _hasIcon, _isSet;

    public FolderIcon(Theme theme, double size)
    {
        (_theme, _size) = (theme, size);
        Width = Height = size;
        IsHitTestVisible = false;
        VerticalAlignment = VerticalAlignment.Center;
        var badge = Math.Round(size * 0.58, 1);
        _badge = new Icon("star.fill", badge, theme.Ink(0.9)) { Visibility = Visibility.Collapsed, RenderTransformOrigin = new(0.5, 0.5), RenderTransform = new MatrixTransform() };
        SetLeft(_badge, (size - badge) / 2);
        SetTop(_badge, (size - badge) / 2);
        Children.Add(_image);
        Children.Add(_badge);
        _open = new Spring(0.28, 0.76, _ => Draw());
        Loaded += (_, _) => Draw();
    }

    public void Show(bool isOpen, Rgb? tint, string? icon)
    {
        (_tint, _hasIcon) = (tint, icon is not null);
        _badge.Visibility = _hasIcon ? Visibility.Visible : Visibility.Collapsed;
        if (icon is not null) _badge.Symbol = icon;
        _badge.Brush = tint is { } color ? _theme.Fixed(color) : _theme.Ink(0.9);
        if (_isSet && IsLoaded) _open.Go(isOpen ? 1 : 0); else _open.Jump(isOpen ? 1 : 0);
        _isSet = true;
        Draw();
    }

    private void Draw()
    {
        if (XamlRoot is not { } root) return;
        var (t, scale, isDark) = (Math.Max(0, _open.Value), root.RasterizationScale, _theme.IsDark);
        var line = _tint is { } c ? Theme.Of(c) : _theme.Ink(0.82).Color;
        var state = (t, line, _theme.InkColor, _hasIcon, isDark, scale);
        if (_drawn == state) return;
        _drawn = state;

        // Bigger than the space it takes, for the covers leaning out; and in the middle of it to the pixel.
        var place = (int)Math.Round(_size * scale);
        int width = (int)Math.Ceiling(_size * scale * 1.5), height = (int)Math.Ceiling(_size * scale * 1.3);
        width += (width - place) & 1;
        height += (height - place) & 1;
        if (_bitmap is null || _bitmap.PixelWidth != width || _bitmap.PixelHeight != height)
        {
            _image.Source = _bitmap = new WriteableBitmap(width, height);
            (_image.Width, _image.Height) = (width / scale, height / scale);
            SetLeft(_image, (place - width) / 2 / scale);
            SetTop(_image, (place - height) / 2 / scale);
        }

        double w = _size * 0.87 * scale, h = _size * 0.85 * scale, half = Math.Max(1.2, _size * 0.095) * scale / 2;
        double x = width / 2.0, bottom = height / 2.0 + h * (0.50 - 0.04 * t);
        double across = 1 - 0.22 * t, backUp = 1 - 0.13 * t, frontUp = 1 - 0.21 * t;
        Vector2[] Placed(Vector2[] unit, double lean, double up) =>
            [.. unit.Select(p => new Vector2((float)(x + p.X * w * across + p.Y * lean * t * h * up), (float)(bottom + p.Y * h * up)))];
        var back = Placed(s_back, 0.27, backUp);
        var front = Placed(s_front, -0.35, frontUp);

        var tinted = _tint is not null;
        var backFill = (isDark ? 0.24 : 0.18) + 0.04 * Math.Min(1, t);
        if (tinted) backFill = Math.Min(0.55, backFill + 0.16);
        var (cover, coverAlpha) = tinted
            ? (line, isDark ? (_hasIcon ? 0.14 : 0.34) : _hasIcon ? 0.12 : 0.26)
            : isDark ? (Color.FromArgb(255, 0, 0, 0), _hasIcon ? 0.78 : 0.55) : (Color.FromArgb(255, 255, 255, 255), _hasIcon ? 0.85 : 0.65);
        var under = isDark ? Color.FromArgb(255, 0, 0, 0) : Color.FromArgb(255, 255, 255, 255);

        var pixels = new byte[width * height * 4];
        for (var row = 0; row < height; row++)
            for (var column = 0; column < width; column++)
            {
                var at = new Vector2(column + 0.5f, row + 0.5f);
                double toBack = Distance(back, at), toFront = Distance(front, at);
                static double Covered(double distance) => Math.Clamp(0.5 - distance, 0, 1);
                var ink = new Ink();
                ink.Over(line, Covered(toBack) * backFill);
                ink.Over(line, Covered(Math.Abs(toBack) - half));
                ink.Erase(Covered(toFront - half));
                if (_hasIcon && tinted) ink.Over(under, Covered(toFront) * (isDark ? 0.65 : 0.78));
                ink.Over(cover, Covered(toFront) * coverAlpha);
                ink.Over(line, Covered(Math.Abs(toFront) - half));
                ink.Write(pixels, (row * width + column) * 4);
            }
        using (var stream = _bitmap.PixelBuffer.AsStream()) stream.Write(pixels);
        _bitmap.Invalidate();
        // The symbol leans with the front it's on.
        ((MatrixTransform)_badge.RenderTransform).Matrix = new Matrix(across, 0, -0.35 * t * frontUp, frontUp, 0.35 * 0.375 * t * h * frontUp / scale, (bottom - 0.375 * h * frontUp - height / 2.0) / scale);
    }

    /// <summary>A pixel's colour so far, multiplied by its alpha.</summary>
    private struct Ink
    {
        private double _r, _g, _b, _a;
        public void Over(Color color, double alpha)
        {
            alpha *= color.A / 255.0;
            (_r, _g, _b, _a) = (color.R * alpha + _r * (1 - alpha), color.G * alpha + _g * (1 - alpha), color.B * alpha + _b * (1 - alpha), alpha + _a * (1 - alpha));
        }
        public void Erase(double part) => (_r, _g, _b, _a) = (_r * (1 - part), _g * (1 - part), _b * (1 - part), _a * (1 - part));
        public readonly void Write(byte[] to, int at) => (to[at], to[at + 1], to[at + 2], to[at + 3]) = ((byte)Math.Round(_b), (byte)Math.Round(_g), (byte)Math.Round(_r), (byte)Math.Round(_a * 255));
    }

    /// <summary>From a point to a shape's edge: less than nothing inside it.</summary>
    private static double Distance(Vector2[] shape, Vector2 p)
    {
        var (nearest, inside) = (float.MaxValue, false);
        for (int i = 0, j = shape.Length - 1; i < shape.Length; j = i++)
        {
            Vector2 a = shape[j], b = shape[i], along = b - a;
            var length = along.LengthSquared();
            var part = length == 0 ? 0 : Math.Clamp(Vector2.Dot(p - a, along) / length, 0, 1);
            nearest = Math.Min(nearest, Vector2.DistanceSquared(p, a + along * part));
            if (a.Y > p.Y != b.Y > p.Y && p.X < (b.X - a.X) * (p.Y - a.Y) / (b.Y - a.Y) + a.X) inside = !inside;
        }
        return inside ? -Math.Sqrt(nearest) : Math.Sqrt(nearest);
    }

    // The two covers, 1 wide, standing on y = 0.

    private static readonly Vector2[] s_back = Shape(line =>
    {
        line.From(-0.5f, -0.84f).Curve(-0.5f, -1, -0.34f, -1).To(-0.14f, -1);
        line.Curve(-0.05f, -1, -0.04f, -0.84f, 0.04f, -0.84f).To(0.34f, -0.84f).Curve(0.5f, -0.84f, 0.5f, -0.68f);
        line.To(0.5f, -0.18f).Curve(0.5f, 0, 0.32f, 0).To(-0.32f, 0).Curve(-0.5f, 0, -0.5f, -0.18f);
    });
    private static readonly Vector2[] s_front = Shape(line =>
        line.From(-0.5f, -0.58f).Curve(-0.5f, -0.75f, -0.33f, -0.75f).To(0.33f, -0.75f).Curve(0.5f, -0.75f, 0.5f, -0.58f)
            .To(0.5f, -0.18f).Curve(0.5f, 0, 0.32f, 0).To(-0.32f, 0).Curve(-0.5f, 0, -0.5f, -0.18f));

    private static Vector2[] Shape(Action<Outline> draw)
    {
        var outline = new Outline();
        draw(outline);
        return [.. outline.Points];
    }

    private sealed class Outline
    {
        private const int Steps = 6;
        public readonly List<Vector2> Points = [];
        public Outline From(float x, float y) => To(x, y);
        public Outline To(float x, float y) { Points.Add(new(x, y)); return this; }
        public Outline Curve(float cx, float cy, float x, float y)
        {
            Vector2 a = Points[^1], c = new(cx, cy), b = new(x, y);
            for (var i = 1; i <= Steps; i++) Points.Add(Vector2.Lerp(Vector2.Lerp(a, c, i / (float)Steps), Vector2.Lerp(c, b, i / (float)Steps), i / (float)Steps));
            return this;
        }
        public Outline Curve(float cx, float cy, float dx, float dy, float x, float y)
        {
            Vector2 a = Points[^1], c = new(cx, cy), d = new(dx, dy), b = new(x, y);
            for (var i = 1; i <= Steps; i++)
            {
                var t = i / (float)Steps;
                Vector2 p = Vector2.Lerp(a, c, t), q = Vector2.Lerp(c, d, t), r = Vector2.Lerp(d, b, t);
                Points.Add(Vector2.Lerp(Vector2.Lerp(p, q, t), Vector2.Lerp(q, r, t), t));
            }
            return this;
        }
    }
}

/// <summary>The folder's symbols in a grid, by its row: the Mac's FolderIconPicker.</summary>
public static class FolderIconPicker
{
    public static void Show(MainWindow window, Folder folder, FrameworkElement at)
    {
        var (theme, browser) = (window.Theme, window.Browser);
        var tint = Look.FolderColors.FirstOrDefault(c => c.Name == folder.Color) is { Name: not null } color ? color.Color : (Rgb?)null;
        var heading = new FolderIcon(theme, 15);
        var plain = new FolderIcon(theme, 15) { HorizontalAlignment = HorizontalAlignment.Center };
        plain.Show(false, tint, null);
        List<(string? Icon, PlainButton Tile)> tiles = [];
        var reset = new PlainButton { Content = Views.Text("Reset", 11.5, theme.Ink(0.6)).At(6, 2, 6, 3), CornerRadius = new CornerRadius(6), Hover = theme.Ink(0.1) };
        reset.Click += (_, _) => Choose(null);

        void Add(string? icon, FrameworkElement content, string name)
        {
            var tile = new PlainButton { Width = 30, Height = 30, CornerRadius = new CornerRadius(8), BorderThickness = new Thickness(1), Content = content };
            tile.Click += (_, _) => Choose(icon);
            Views.Help(tile, name);
            tiles.Add((icon, tile));
        }
        Add(null, plain, "Default Folder");
        foreach (var icon in Look.FolderIcons)
            Add(icon, new Icon(icon, 16, tint is { } c ? theme.Fixed(c) : theme.Ink(0.9)) { HorizontalAlignment = HorizontalAlignment.Center }, Title(icon));
        void Choose(string? icon) { folder.Icon = icon; browser.Edited(); Mark(); }
        void Mark()
        {
            heading.Show(false, tint, folder.Icon);
            reset.Visibility = folder.Icon is null ? Visibility.Collapsed : Visibility.Visible;
            foreach (var (icon, tile) in tiles)
            {
                var isChosen = icon == folder.Icon;
                (tile.Rest, tile.Hover, tile.BorderBrush) = (theme.Ink(isChosen ? 0.16 : 0.05), theme.Ink(isChosen ? 0.2 : 0.12), isChosen ? theme.Ink(0.25) : Theme.Clear);
            }
        }
        Mark();
        var top = Views.Columns("auto,*,auto", heading, Views.Text("Folder Icon", 11.5, theme.Ink(0.6), bold: true).At(left: 8), reset);
        top.Height = 20;
        var content = Views.Column(10, top, Views.Cells(6, tiles.Select(t => t.Tile)));
        content.Width = 6 * 30 + 5 * 6;
        window.ShowPopover(content.At(14, 14, 14, 14), at);
    }

    /// <summary>"cup.and.saucer.fill" → "Cup and saucer".</summary>
    private static string Title(string symbol)
    {
        var words = symbol.Replace(".fill", "").Replace('.', ' ');
        return char.ToUpperInvariant(words[0]) + words[1..];
    }
}
