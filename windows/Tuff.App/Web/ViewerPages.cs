using System.Runtime.InteropServices.WindowsRuntime;
using System.Security.Cryptography;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;
using Tuff.Model;
using Windows.ApplicationModel.DataTransfer;
using Windows.Globalization;
using Windows.Graphics.Imaging;
using Windows.Media.Ocr;
using Windows.Storage.Streams;

namespace Tuff;

/// <summary>Tuff's image viewer (Pages/viewers), and what it asks the app to do.</summary>
public static partial class ViewerPages
{
    private static readonly Dictionary<string, string> s_files = [];

    private static string Read(string name) => s_files.TryGetValue(name, out var text) ? text : s_files[name] = File.ReadAllText(Paths.Beside(Path.Combine("Pages", "viewers", name)));

    [GeneratedRegex("""data-i="([^"]+)"|(?:icon\(|symbol: |dataset\.i = playing \? )'([^']+)'(?: : '([^']+)')?""")]
    private static partial Regex Icons();

    /// <summary>The viewer for the file at `url`. A file of this PC goes in the page: it couldn't read it itself.</summary>
    public static async Task<string?> Html(Page page, string viewer, string url, string type)
    {
        if (!Uri.TryCreate(url, UriKind.Absolute, out var uri)) return null;
        byte[]? data = null;
        if (uri.IsFile)
        {
            try
            {
                if (new FileInfo(uri.LocalPath).Length > 150_000_000) return null;
                data = await File.ReadAllBytesAsync(uri.LocalPath);
            }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException) { return null; }
        }
        var name = Uri.UnescapeDataString(uri.Segments.LastOrDefault()?.Trim('/') ?? "");
        if (name.Length == 0) name = uri.Host;
        if (!Path.HasExtension(name)) name += "." + type.Split('/')[^1].Replace("jpeg", "jpg").Replace("vnd.microsoft.icon", "ico").Replace("x-", "");
        var (html, css, js) = (Read(viewer + ".html"), Read("viewer.css"), Read("viewer.js"));
        var icons = Shapes(Icons().Matches(html + js).SelectMany(m => m.Groups.Values.Skip(1)).Where(g => g.Success).Select(g => g.Value).Append("play"));
        var file = new JsonObject { ["name"] = name, ["type"] = type, ["data"] = data is null ? null : Convert.ToBase64String(data), ["path"] = uri.IsFile ? uri.LocalPath : null };
        var kept = App.Settings.Current.Viewers;
        return html.Replace("{{css}}", Colors(page.Window.Theme) + css).Replace("{{js}}", js)
            .Replace("{{title}}", System.Net.WebUtility.HtmlEncode(name)).Replace("{{nonce}}", Convert.ToBase64String(RandomNumberGenerator.GetBytes(16)))
            .Replace("{{data}}", $"const ICONS = {Js(icons)}, FILE = {Js(file)}, KEPT = {Js(new JsonObject { ["info"] = kept.ImageInfo, ["grid"] = kept.TransparencyGrid })};");
    }

    // "</" would end the script.
    private static string Js(JsonNode node) => node.ToJsonString().Replace("</", "<\\/");

    private static JsonObject Shapes(IEnumerable<string> symbols)
    {
        var icons = new JsonObject();
        foreach (var symbol in symbols.Distinct()) if (IconData.All.TryGetValue(symbol, out var shape)) icons[symbol] = new JsonArray(shape.Size, shape.Path);
        return icons;
    }

    /// <summary>The page that draws on a picture (`PictureEditor`). It gets the picture by message.</summary>
    public static string Editor(Theme theme)
    {
        var (html, css, js) = (Read("editor.html"), Read("viewer.css"), Read("viewer.js"));
        var icons = Shapes(EditorIcons().Matches(html).Select(m => m.Groups[1].Value));
        var accent = theme.Tint.Accent();
        var look = $":root {{ color-scheme: {(theme.IsDark ? "dark" : "light")} !important; --line: {accent}; --onAccent: {(accent.Luminance > 0.45 ? "rgb(0 0 0 / .85)" : "#fff")}; }}\n";
        return html.Replace("{{back}}", Back(theme).ToString()).Replace("{{css}}", Colors(theme) + css + look).Replace("{{js}}", js)
            .Replace("{{nonce}}", Convert.ToBase64String(RandomNumberGenerator.GetBytes(16))).Replace("{{data}}", $"const ICONS = {Js(icons)};");
    }

    /// <summary>Behind the editor, on its page and its card.</summary>
    public static Rgb Back(Theme theme) => theme.IsDark ? theme.Tint.Mix(new(0, 0, 0), 0.18).Mix(new(255, 255, 255), 0.05) : theme.Tint.Mix(new(255, 255, 255), 0.82);

    [GeneratedRegex("""["']([a-z0-9]+(?:\.[a-z0-9]+)*)["']""")]
    private static partial Regex EditorIcons();

    /// <summary>The Mac's PDFPalette: the window's tint, darker or paler.</summary>
    private static string Colors(Theme theme)
    {
        var (tint, black, white) = (theme.Tint, new Rgb(0, 0, 0), new Rgb(255, 255, 255));
        string Both(Rgb light, Rgb dark) => $"light-dark({light}, {dark})";
        return $$"""
            :root { --accent: {{theme.Tint.Accent()}}; --chrome: {{Both(tint.Mix(white, 0.62), tint.Mix(black, 0.28))}}; --side: {{Both(tint.Mix(white, 0.48), tint.Mix(black, 0.38))}};
              --menu: {{Both(tint.Mix(white, 0.82), tint.Mix(black, 0.18).Mix(white, 0.05))}}; --canvas: {{Both(tint.Mix(new(184, 184, 184), 0.62), tint.Mix(black, 0.56))}}; }

            """;
    }

    /// <summary>What a viewer asks for. Only one that Tuff made is listened to (`Page.Message`), and it only ever acts on its own file.</summary>
    public static async Task Answer(Page page, JsonObject message)
    {
        string Text(string key) => message[key] is JsonValue value && value.TryGetValue<string>(out var text) ? text : "";
        var url = page.Core?.Source ?? "";
        var path = Uri.TryCreate(url, UriKind.Absolute, out var uri) && uri.IsFile ? uri.LocalPath : null;
        var window = page.Window;
        switch (Text("do"))
        {
            case "toast": window.Toast(Text("symbol"), Text("text")); break;
            case "copyText": PageMenu.Copy(Text("text")); break;
            case "copy": await CopyPicture(Convert.FromBase64String(Text("png"))); window.Toast("photo.on.rectangle", "Copied image"); break;
            case "gif": await SaveCopy(page, await Encode(Convert.FromBase64String(Text("png")), BitmapEncoder.GifEncoderId), Text("name")); break;
            case "markup":
                var decoded = Convert.FromBase64String(Text("png"));
                window.EditPicture(new(decoded, 1, "Markup – " + Text("name"), Text("name"), Text("name")));
                break;
            case "openApp": if (path is not null) await Windows.System.Launcher.LaunchFileAsync(await Windows.Storage.StorageFile.GetFileFromPathAsync(path), new() { DisplayApplicationPicker = true }); break;
            case "reveal": if (path is not null) Downloads.Reveal(path); break;
            case "lens": await SearchImage(page, url); break;
            case "map":
                if (message["lat"] is JsonValue lat && message["lon"] is JsonValue lon) window.Browser.NewTab(FormattableString.Invariant($"https://www.openstreetmap.org/?mlat={lat.GetValue<double>()}&mlon={lon.GetValue<double>()}#map=15/{lat.GetValue<double>()}/{lon.GetValue<double>()}"), opener: page.Tab);
                break;
            case "keep":
                App.Settings.Update(s =>
                {
                    if (message["info"] is JsonValue info) s.Viewers.ImageInfo = info.GetValue<bool>();
                    if (message["grid"] is JsonValue grid) s.Viewers.TransparencyGrid = grid.GetValue<bool>();
                });
                break;
            case "text":
                var answer = new JsonObject { ["viewer"] = "text", ["ask"] = message["ask"]?.DeepClone() };
                try { answer["lines"] = await ReadText(Convert.FromBase64String(Text("png"))); }
                catch (Exception e) { Log.Write($"Reading a picture: {e.Message}"); answer["failed"] = e is InvalidOperationException ? e.Message : "Windows couldn’t read this picture"; }
                try { page.Core?.PostWebMessageAsJson(answer.ToJsonString()); }
                catch (Exception) { }  // It closed in the meantime.
                break;
        }
    }

    /// <summary>Google is handed the picture's address, never the file, and only when asked. Incognito checks first.</summary>
    public static async Task SearchImage(Page page, string url)
    {
        if (Addresses.Origin(url) is null || url.StartsWith("file", StringComparison.Ordinal)) return;
        var window = page.Window;
        if (window.Browser.IsPrivate && !await window.Prompts.Present(new Prompt
        {
            Symbol = "magnifyingglass", Title = "Search with Google Lens?", Confirm = "Search",
            Message = "Google will be sent this image’s address and can fetch the image. This window is Incognito, so Tuff asks first.",
        })) return;
        window.Browser.NewTab("https://lens.google.com/uploadbyurl?url=" + Uri.EscapeDataString(url), opener: page.Tab);
    }

    /// <summary>The words in a picture, by lines, each with its place in parts of the picture's width. Windows reads them on this PC.</summary>
    private static async Task<JsonArray> ReadText(byte[] png)
    {
        var engine = OcrEngine.TryCreateFromUserProfileLanguages() ?? (OcrEngine.AvailableRecognizerLanguages.FirstOrDefault() is Language any ? OcrEngine.TryCreateFromLanguage(any) : null)
            ?? throw new InvalidOperationException("Windows has no text recognition for your languages");
        var decoder = await Decoder(png);
        var scale = Math.Min(1, (double)OcrEngine.MaxImageDimension / Math.Max(decoder.PixelWidth, decoder.PixelHeight));
        var (width, height) = ((uint)(decoder.PixelWidth * scale), (uint)(decoder.PixelHeight * scale));
        using var bitmap = await decoder.GetSoftwareBitmapAsync(BitmapPixelFormat.Bgra8, BitmapAlphaMode.Premultiplied, new BitmapTransform { ScaledWidth = width, ScaledHeight = height, InterpolationMode = BitmapInterpolationMode.Fant },
            ExifOrientationMode.IgnoreExifOrientation, ColorManagementMode.DoNotColorManage);
        var found = await engine.RecognizeAsync(bitmap);
        return [.. found.Lines.Select(line => new JsonArray([.. line.Words.Select(w => new JsonArray(w.Text, w.BoundingRect.X / width, w.BoundingRect.Y / width, w.BoundingRect.Width / width, w.BoundingRect.Height / width))]))];
    }

    private static async Task<BitmapDecoder> Decoder(byte[] picture)
    {
        var from = new InMemoryRandomAccessStream();
        await from.WriteAsync(picture.AsBuffer());
        return await BitmapDecoder.CreateAsync(from);
    }

    /// <summary>A picture in one of the formats Windows writes (not WebP).</summary>
    public static async Task<byte[]> Encode(byte[] picture, Guid format)
    {
        var decoder = await Decoder(picture);
        using var bitmap = await decoder.GetSoftwareBitmapAsync(BitmapPixelFormat.Bgra8, format == BitmapEncoder.JpegEncoderId ? BitmapAlphaMode.Ignore : BitmapAlphaMode.Premultiplied);
        using var to = new InMemoryRandomAccessStream();
        var encoder = await BitmapEncoder.CreateAsync(format, to);
        encoder.SetSoftwareBitmap(bitmap);
        await encoder.FlushAsync();
        to.Seek(0);
        var bytes = new byte[to.Size];
        await to.AsStreamForRead().ReadExactlyAsync(bytes);
        return bytes;
    }

    public static async Task CopyPicture(byte[] png)
    {
        var picture = new InMemoryRandomAccessStream();
        await picture.WriteAsync(png.AsBuffer());
        var data = new DataPackage();
        data.SetBitmap(RandomAccessStreamReference.CreateFromStream(picture));
        Clipboard.SetContent(data);
    }

    /// <summary>A file made here, in the downloads folder and list.</summary>
    public static async Task SaveCopy(Page page, byte[] data, string name)
    {
        var file = Downloads.Free(Path.Combine(Downloads.Folder, string.Concat(name.Split(Path.GetInvalidFileNameChars()))));
        await File.WriteAllBytesAsync(file, data);
        App.Downloads.AddFinished(file, page.Tab.Url ?? "", page.Window, page.Profile);
    }
}
