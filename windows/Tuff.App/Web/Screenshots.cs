using System.Runtime.InteropServices.WindowsRuntime;
using System.Text.Json.Nodes;
using Microsoft.UI.Input;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Tuff.Model;
using Windows.Foundation;
using Windows.Graphics.Imaging;
using Windows.Storage.Streams;

namespace Tuff;

/// <summary>Pictures of a page: all of it, what's on screen, or a part the user drags over. Each opens in the editor (`PictureEditor`).</summary>
public static class Screenshots
{
    /// <summary>The tallest picture of a whole page, in points, like the Mac's.</summary>
    private const int Tallest = 12_000;

    public static async Task Take(Page page, bool isWhole)
    {
        if (await Picture(page, isWhole) is not { } made) return;
        Edit(page, made.Png, made.Scale, isWhole ? "Full Page Screenshot" : "Visible Screenshot", made.IsTrimmed ? Tallest : null);
    }

    private static void Edit(Page page, byte[] png, double scale, string heading, int? trimmed = null) => page.Window.EditPicture(new(png, scale, heading, null, page.Tab.DisplayTitle, trimmed));

    public static void PickArea(Page page) => page.Card.Children.Add(new AreaPicker(page, (area, of) => Take(page, area, of)));

    /// <summary>`area` of a page that's shown `of` this size.</summary>
    public static async Task Take(Page page, Rect area, Size of)
    {
        if (await Picture(page, isWhole: false) is not { } made) return;
        using var from = new InMemoryRandomAccessStream();
        await from.WriteAsync(made.Png.AsBuffer());
        var decoder = await BitmapDecoder.CreateAsync(from);
        // The picture is in the screen's own pixels.
        var scale = decoder.PixelWidth / of.Width;
        uint x = (uint)Math.Clamp(area.X * scale, 0, decoder.PixelWidth - 1), y = (uint)Math.Clamp(area.Y * scale, 0, decoder.PixelHeight - 1);
        var bounds = new BitmapBounds { X = x, Y = y, Width = Math.Clamp((uint)(area.Width * scale), 1, decoder.PixelWidth - x), Height = Math.Clamp((uint)(area.Height * scale), 1, decoder.PixelHeight - y) };
        var pixels = await decoder.GetPixelDataAsync(BitmapPixelFormat.Bgra8, BitmapAlphaMode.Premultiplied, new BitmapTransform { Bounds = bounds }, ExifOrientationMode.IgnoreExifOrientation, ColorManagementMode.DoNotColorManage);
        using var to = new InMemoryRandomAccessStream();
        var encoder = await BitmapEncoder.CreateAsync(BitmapEncoder.PngEncoderId, to);
        encoder.SetPixelData(BitmapPixelFormat.Bgra8, BitmapAlphaMode.Premultiplied, bounds.Width, bounds.Height, 96, 96, pixels.DetachPixelData());
        await encoder.FlushAsync();
        to.Seek(0);
        var cut = new byte[to.Size];
        await to.AsStreamForRead().ReadExactlyAsync(cut);
        Edit(page, cut, scale, "Area Screenshot");
    }

    /// <summary>A picture of the page, and how many of its pixels go in a point.</summary>
    private static async Task<(byte[] Png, double Scale, bool IsTrimmed)?> Picture(Page page, bool isWhole)
    {
        var (ask, scale, isTrimmed) = ("""{"format":"png"}""", page.Card.XamlRoot?.RasterizationScale ?? 1, false);
        if (isWhole && await page.Devtools("Page.getLayoutMetrics") is { } metrics && JsonNode.Parse(metrics)?["cssContentSize"] is { } size)
        {
            // The page's own pixels: the zoom is in `ratio`.
            var (width, height) = (size["width"]!.GetValue<double>(), size["height"]!.GetValue<double>());
            var ratio = (await page.Run("devicePixelRatio"))?.GetValue<double>() ?? scale;
            (isTrimmed, height) = (height * ratio / scale > Tallest, Math.Min(height, Tallest * scale / ratio));
            // As sharp as the screen, unless that would make an enormous picture, or one too tall for the browser to draw.
            var less = Math.Min(1, Math.Min(16_000 / (height * ratio), Math.Sqrt(60_000_000 / (width * height * ratio * ratio))));
            scale *= less;
            ask = new JsonObject
            {
                ["format"] = "png", ["captureBeyondViewport"] = true, ["clip"] = new JsonObject { ["x"] = 0, ["y"] = 0, ["width"] = width, ["height"] = height, ["scale"] = less },
            }.ToJsonString();
        }
        var answer = await page.Devtools("Page.captureScreenshot", ask);
        if (answer is not null && JsonNode.Parse(answer)?["data"]?.GetValue<string>() is { } data) return (Convert.FromBase64String(data), scale, isTrimmed);
        page.Window.Toast("exclamationmark.triangle", "Couldn’t capture the page");
        return null;
    }

    /// <summary>Dims the page until a part of it is dragged over.</summary>
    private sealed partial class AreaPicker : ContentControl
    {
        private Point? _from;

        public AreaPicker(Page page, Func<Rect, Size, Task> picked)
        {
            var theme = page.Window.Theme;
            HorizontalContentAlignment = HorizontalAlignment.Stretch;
            VerticalContentAlignment = VerticalAlignment.Stretch;
            IsTabStop = true;
            UseSystemFocusVisuals = false;
            ProtectedCursor = InputSystemCursor.Create(InputSystemCursorShape.Cross);
            // Four dark sides around the part that's chosen.
            var dim = theme.Fixed(default, 0.35);
            Border Piece() => new() { HorizontalAlignment = HorizontalAlignment.Left, VerticalAlignment = VerticalAlignment.Top, IsHitTestVisible = false };
            Border[] sides = [Piece(), Piece(), Piece(), Piece()];
            var frame = Piece();
            (frame.BorderBrush, frame.BorderThickness, frame.Visibility) = (theme.Accent(), new Thickness(1.5), Visibility.Collapsed);
            var tip = new Border
            {
                Child = Views.Text("Drag over what you want · Esc to cancel", 13, theme.Ink(), bold: true), Background = theme.Panel(), CornerRadius = new CornerRadius(16), Padding = new Thickness(15, 7, 15, 8), Margin = new Thickness(0, 14, 0, 0),
                HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Top, IsHitTestVisible = false,
            };
            var layer = new Grid { Background = Theme.Clear };
            foreach (var side in sides) { side.Background = dim; layer.Children.Add(side); }
            layer.Children.Add(frame);
            layer.Children.Add(tip);
            Content = layer;

            Rect Area(Point to) => _from is { } from ? new Rect(from, new Point(Math.Clamp(to.X, 0, ActualWidth), Math.Clamp(to.Y, 0, ActualHeight))) : default;
            void Lay(Rect r)
            {
                void Put(Border side, double x, double y, double width, double height) => (side.Margin, side.Width, side.Height) = (new Thickness(x, y, 0, 0), Math.Max(0, width), Math.Max(0, height));
                Put(sides[0], 0, 0, ActualWidth, r.Y);
                Put(sides[1], 0, r.Y + r.Height, ActualWidth, ActualHeight - r.Y - r.Height);
                Put(sides[2], 0, r.Y, r.X, r.Height);
                Put(sides[3], r.X + r.Width, r.Y, ActualWidth - r.X - r.Width, r.Height);
                Put(frame, r.X, r.Y, r.Width, r.Height);
            }
            void End() { page.Card.Children.Remove(this); page.View.Focus(FocusState.Programmatic); }
            SizeChanged += (_, _) => Lay(default);
            Loaded += (_, _) => Focus(FocusState.Programmatic);
            PreviewKeyDown += (_, e) => { if (e.Key == global::Windows.System.VirtualKey.Escape) { e.Handled = true; End(); } };
            PointerPressed += (_, e) =>
            {
                e.Handled = true;
                if (!e.GetCurrentPoint(this).Properties.IsLeftButtonPressed) { End(); return; }
                _from = e.GetCurrentPoint(this).Position;
                CapturePointer(e.Pointer);
                (tip.Visibility, frame.Visibility) = (Visibility.Collapsed, Visibility.Visible);
            };
            PointerMoved += (_, e) => { if (_from is not null) Lay(Area(e.GetCurrentPoint(this).Position)); };
            PointerReleased += async (_, e) =>
            {
                if (_from is null) return;
                var (area, size) = (Area(e.GetCurrentPoint(this).Position), new Size(ActualWidth, ActualHeight));
                End();
                if (area.Width < 4 || area.Height < 4) return;
                try { await picked(area, size); }
                catch (Exception error) { Log.Write($"Screenshot: {error}"); page.Window.Toast("exclamationmark.triangle", "The screenshot couldn’t be made"); }
            };
        }
    }
}
