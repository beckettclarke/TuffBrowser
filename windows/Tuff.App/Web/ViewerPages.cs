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

/// <summary>Tuff's image and PDF viewers (Pages/viewers), and what they ask the app to do.</summary>
public static partial class ViewerPages
{
    private static readonly Dictionary<string, string> s_files = [];

    private static string Read(string name) => s_files.TryGetValue(name, out var text) ? text : s_files[name] = File.ReadAllText(Paths.Beside(Path.Combine("Pages", "viewers", name)));

    /// <summary>Every quoted word that could be an icon's name; <see cref="Shapes"/> keeps those that are.</summary>
    [GeneratedRegex("""["']([a-z0-9.]+)["']""")]
    private static partial Regex Icons();

    /// <summary>The viewer for the file at `url`. A file of this PC goes in the page: it couldn't read it itself.</summary>
    /// <param name="key">What it signs its messages with (`Viewer.Hear`).</param>
    public static async Task<string?> Html(Page page, string viewer, string url, string type, string key)
    {
        if (!Uri.TryCreate(url, UriKind.Absolute, out var uri) || viewer == "pdf" && !File.Exists(Part("pdf.min.mjs"))) return null;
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
        var icons = Shapes(Icons().Matches(html + js).Select(m => m.Groups[1].Value));
        var file = new JsonObject { ["name"] = name, ["type"] = type, ["data"] = data is null ? null : Convert.ToBase64String(data), ["path"] = uri.IsFile ? uri.LocalPath : null, ["private"] = page.Window.Browser.IsPrivate, ["key"] = key };
        var kept = App.Settings.Current.Viewers;
        var remembered = new JsonObject { ["info"] = kept.ImageInfo, ["grid"] = kept.TransparencyGrid };
        if (viewer == "pdf")
        {
            var (style, color) = (kept.MarkupStyle is "Underline" or "StrikeOut" ? kept.MarkupStyle : "Highlight", kept.MarkupColor is "green" or "blue" or "pink" or "purple" ? kept.MarkupColor : "yellow");
            remembered = new JsonObject { ["sidebar"] = kept.PdfSidebar, ["style"] = style, ["color"] = color };
            html = html.Replace("{{pdfjs}}", Read("pdfjs/pdf.min.mjs")).Replace("{{pdfviewer}}", Read("pdfjs/pdf_viewer.mjs")).Replace("{{pdfcss}}", Read("pdfjs/pdf_viewer.css"));
        }
        return html.Replace("{{css}}", Colors(page.Window.Theme) + css).Replace("{{js}}", js)
            .Replace("{{title}}", System.Net.WebUtility.HtmlEncode(name)).Replace("{{nonce}}", Convert.ToBase64String(RandomNumberGenerator.GetBytes(16)))
            .Replace("{{data}}", $"const ICONS = {Js(icons)}, FILE = {Js(file)}, KEPT = {Js(remembered)};");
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
        var look = $":root {{ color-scheme: {(theme.IsDark ? "dark" : "light")} !important; --line: {accent}; }}\n";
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
        var accent = tint.Accent();
        return $$"""
            :root { --accent: {{accent}}; --onAccent: {{(accent.Luminance > 0.45 ? "rgb(0 0 0 / .85)" : "#fff")}}; --chrome: {{Both(tint.Mix(white, 0.62), tint.Mix(black, 0.28))}}; --side: {{Both(tint.Mix(white, 0.48), tint.Mix(black, 0.38))}};
              --menu: {{Both(tint.Mix(white, 0.82), tint.Mix(black, 0.18).Mix(white, 0.05))}}; --canvas: {{Both(tint.Mix(new(184, 184, 184), 0.62), tint.Mix(black, 0.56))}}; }

            """;
    }

    /// <summary>What a viewer asks for. Only one that Tuff made is listened to (`Viewer.Hear`), and it only ever acts on its own file.</summary>
    public static async Task Answer(Page page, JsonObject message)
    {
        string Text(string key) => message[key] is JsonValue value && value.TryGetValue<string>(out var text) ? text : "";
        var url = page.Core?.Source ?? "";
        var path = Uri.TryCreate(url, UriKind.Absolute, out var uri) && uri.IsFile ? uri.LocalPath : null;
        var window = page.Window;
        void Reply(JsonObject answer)
        {
            (answer["viewer"], answer["ask"]) = ("reply", message["ask"]?.DeepClone());
            try { page.Core?.PostWebMessageAsJson(answer.ToJsonString()); }
            catch (Exception) { }  // It closed in the meantime.
        }
        switch (Text("do"))
        {
            // Pieces of pdf.js. Only by their names, and only from its own folder.
            case "file":
                var part = Part(Path.GetFileName(Text("name")));
                Reply(new() { ["data"] = File.Exists(part) ? Convert.ToBase64String(await File.ReadAllBytesAsync(part)) : null });
                break;
            case "ask":
                var fields = (message["fields"] as JsonArray ?? []).Select(f => new Prompt.Field(f!["placeholder"]?.GetValue<string>() ?? "", f["text"]?.GetValue<string>() ?? "", f["secure"]?.GetValue<bool>() ?? false)).ToArray();
                var asked = await window.Prompts.Ask(new Prompt
                {
                    Symbol = Text("symbol"), Title = Text("title"), Subtitle = Text("subtitle") is { Length: > 0 } sub ? sub : null, Message = Text("message") is { Length: > 0 } says ? says : null, Confirm = Text("confirm"),
                    Cancel = message.ContainsKey("cancel") ? null : "Cancel", Alternate = Text("alternate") is { Length: > 0 } other ? other : null, Destructive = message["destructive"]?.GetValue<bool>() ?? false, Fields = fields,
                    Items = [.. (message["items"] as JsonArray ?? []).Select(i => (i!["symbol"]!.GetValue<string>(), i["text"]!.GetValue<string>()))],
                });
                Reply(new() { ["confirmed"] = asked.Confirmed, ["alternate"] = asked.Alternate, ["fields"] = new JsonArray([.. asked.Fields.Select(f => (JsonNode)f)]) });
                break;
            case "dirty": page.Viewer.Unsaved = message["on"]?.GetValue<bool>() == true ? Text("name") : null; break;
            case "saved": page.Viewer.Saved(message["ok"]?.GetValue<bool>() == true); break;
            case "plain": page.Viewer.LeaveAlone(); break;
            case "print": page.Core?.ShowPrintUI(Microsoft.Web.WebView2.Core.CoreWebView2PrintDialogKind.Browser); break;
            // Only once its menu opens, so it isn't in every PDF's page.
            case "signed": Reply(new() { ["png"] = await Signature() is { } kept ? Convert.ToBase64String(kept) : null }); break;
            case "signature": await KeepSignature(Text("png") is { Length: > 0 } drawn ? Convert.FromBase64String(drawn) : null); break;
            case "copyOut": Reply(new() { ["ok"] = await Try(window, Text("name"), () => SaveCopy(page, Convert.FromBase64String(Text("data")), Text("name"))) }); break;
            case "write":
                Reply(new() { ["ok"] = path is not null && await Try(window, Path.GetFileName(path), async () =>
                {
                    // Written beside the file, then swapped in for it in one step.
                    var written = path + ".tuff-new";
                    try
                    {
                        await File.WriteAllBytesAsync(written, Convert.FromBase64String(Text("data")));
                        File.Replace(written, path, null, ignoreMetadataErrors: true);
                    }
                    finally { File.Delete(written); }
                    window.Toast("checkmark.circle", $"Saved “{Path.GetFileName(path)}”");
                }) });
                break;
            case "export":
                if (await Pickers.Save(window, Text("name")) is { } to && await Try(window, Path.GetFileName(to), () => File.WriteAllBytesAsync(to, Convert.FromBase64String(Text("data"))))) window.Toast("checkmark.circle", Text("text"), "Show", () => Downloads.Reveal(to));
                break;
            case "toast": window.Toast(Text("symbol"), Text("text")); break;
            case "copyText": PageMenu.Copy(Text("text")); break;
            case "copy": await CopyPicture(Convert.FromBase64String(Text("png"))); window.Toast("photo.on.rectangle", "Copied image"); break;
            case "gif": await SaveCopy(page, await Encode(Convert.FromBase64String(Text("png")), BitmapEncoder.GifEncoderId), Text("name")); break;
            case "markup":
                var decoded = Convert.FromBase64String(Text("png"));
                window.EditPicture(new(decoded, 1, "Markup – " + Text("name"), Text("name"), Text("name")));
                break;
            case "openApp" when Text("data") is { Length: > 0 } now:
                // One from the web, or with changes that aren't saved: a copy, in a folder that goes when Tuff next starts.
                var folder = Directory.CreateDirectory(Path.Combine(Paths.Opened, Guid.NewGuid().ToString("N")));
                var copy = Path.Combine(folder.FullName, FileName(Text("name")));
                await File.WriteAllBytesAsync(copy, Convert.FromBase64String(now));
                await Windows.System.Launcher.LaunchFileAsync(await Windows.Storage.StorageFile.GetFileFromPathAsync(copy), new() { DisplayApplicationPicker = true });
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
                    if (message["sidebar"] is JsonValue sidebar) s.Viewers.PdfSidebar = sidebar.GetValue<bool>();
                    if (message["style"] is JsonValue) s.Viewers.MarkupStyle = Text("style");
                    if (message["color"] is JsonValue) s.Viewers.MarkupColor = Text("color");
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

    private static string Part(string name) => Paths.Beside(Path.Combine("Pages", "viewers", "pdfjs", name));
    private static string FileName(string name) => string.Concat(name.Split(Path.GetInvalidFileNameChars())).Trim() is { Length: > 0 } clean ? clean : "File";

    private static async Task<bool> Try(MainWindow window, string name, Func<Task> save)
    {
        try { await save(); return true; }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            Log.Write($"Saving a file from a viewer: {e.Message}");
            window.Toast("exclamationmark.triangle", $"Couldn’t save “{name}”");
            return false;
        }
    }

    // The user's handwritten signature: a picture only this Windows user can open. It isn't in backups.

    private static string SignatureFile => Path.Combine(Paths.Data, "signature.sealed");

    private static async Task<byte[]?> Signature()
    {
        if (!File.Exists(SignatureFile)) return null;
        try { return (await new Windows.Security.Cryptography.DataProtection.DataProtectionProvider().UnprotectAsync((await File.ReadAllBytesAsync(SignatureFile)).AsBuffer())).ToArray(); }
        catch (Exception e) { Log.Write($"The signature can’t be opened: {e.Message}"); return null; }
    }

    private static async Task KeepSignature(byte[]? png)
    {
        if (png is null) { File.Delete(SignatureFile); return; }
        var locked = await new Windows.Security.Cryptography.DataProtection.DataProtectionProvider("LOCAL=user").ProtectAsync(png.AsBuffer());
        await File.WriteAllBytesAsync(SignatureFile, locked.ToArray());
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
        PageMenu.Put(() => Clipboard.SetContent(data));
    }

    /// <summary>A file made here, in the downloads folder and list.</summary>
    public static async Task SaveCopy(Page page, byte[] data, string name)
    {
        var file = Downloads.Free(Path.Combine(Downloads.Folder, FileName(name)));
        await File.WriteAllBytesAsync(file, data);
        App.Downloads.AddFinished(file, page.Tab.Url ?? "", page.Window, page.Profile);
    }
}
