using System.Text.Json.Nodes;
using Microsoft.Web.WebView2.Core;
using Windows.Graphics.Imaging;

namespace Tuff;

/// <summary>"Download Image" in another format, the Mac's Downloads/ImageConversion.swift. Chromium decodes the picture and writes WebP;
/// Windows writes GIF, which Chromium can't.</summary>
public static class ImageConversion
{
    /// <summary>A format's name in the menu, its file ending and its type.</summary>
    public static readonly (string Title, string Ending, string Type)[] Formats = [("JPEG", "jpg", "image/jpeg"), ("PNG", "png", "image/png"), ("WEBP", "webp", "image/webp"), ("GIF", "gif", "image/gif")];

    public static async Task Save(Page page, string url, string ending)
    {
        var window = page.Window;
        try
        {
            if (page.Core is not { } core) return;
            var data = await Read(core, url) ?? throw new IOException("The page hasn’t got the picture.");
            var type = Formats.First(f => f.Ending == ending).Type;
            // One that's in the format already stays as it is, so an animation keeps moving.
            if (TypeOf(data) != type)
            {
                data = await Convert(core, url, data, ending == "gif" ? "image/png" : type) ?? throw new IOException("Chromium can’t read the picture.");
                if (ending == "gif") data = await ViewerPages.Encode(data, BitmapEncoder.GifEncoderId);
            }
            await ViewerPages.SaveCopy(page, data, Path.ChangeExtension(NameOf(url), ending));
        }
        catch (Exception e) when (e is IOException or System.Runtime.InteropServices.COMException or ArgumentException or FormatException or UnauthorizedAccessException)
        {
            Log.Write($"Image conversion: {e.Message}");
            window.Toast("exclamationmark.triangle", "Couldn’t convert the image");
        }
    }

    private static string NameOf(string url)
    {
        var name = Uri.TryCreate(url, UriKind.Absolute, out var uri) && uri.Scheme is "http" or "https" or "file" ? Uri.UnescapeDataString(uri!.Segments.LastOrDefault()?.Trim('/') ?? "") : "";
        return name.Length is > 0 and < 120 ? name : "image";
    }

    /// <summary>The ending of the picture as it is, when its address says: "Original (.png)".</summary>
    public static string? EndingOf(string url)
    {
        if (url.StartsWith("data:image/", StringComparison.OrdinalIgnoreCase))
        {
            var type = url[11..].Split(';', ',', '+')[0].ToLowerInvariant();
            return type == "jpeg" ? "jpg" : type;
        }
        var ending = Path.GetExtension(NameOf(url)).TrimStart('.').ToLowerInvariant();
        return ending is "jpg" or "jpeg" or "png" or "gif" or "webp" or "avif" or "svg" or "bmp" or "ico" ? ending : null;
    }

    private static string? TypeOf(byte[] data) => data switch
    {
        [0xFF, 0xD8, 0xFF, ..] => "image/jpeg",
        [0x89, 0x50, 0x4E, 0x47, ..] => "image/png",
        [0x47, 0x49, 0x46, 0x38, ..] => "image/gif",
        [0x52, 0x49, 0x46, 0x46, _, _, _, _, 0x57, 0x45, 0x42, 0x50, ..] => "image/webp",
        _ => null,
    };

    /// <summary>The picture as the page got it, without asking the site again.</summary>
    private static async Task<byte[]?> Read(CoreWebView2 core, string url)
    {
        if (url.StartsWith("data:", StringComparison.OrdinalIgnoreCase) && url.IndexOf(',') is > 0 and var comma)
            return url[..comma].EndsWith(";base64", StringComparison.OrdinalIgnoreCase) ? System.Convert.FromBase64String(Uri.UnescapeDataString(url[(comma + 1)..])) : System.Text.Encoding.UTF8.GetBytes(Uri.UnescapeDataString(url[(comma + 1)..]));
        await Engine.Devtools(core, "Page.enable");
        var tree = JsonNode.Parse(await Engine.Devtools(core, "Page.getResourceTree"))?["frameTree"];
        foreach (var frame in Frames(tree))
        {
            if (!(frame["resources"]?.AsArray().Any(r => r?["url"]?.GetValue<string>() == url) ?? false)) continue;
            var got = JsonNode.Parse(await Engine.Devtools(core, "Page.getResourceContent", new JsonObject { ["frameId"] = frame["frame"]!["id"]!.GetValue<string>(), ["url"] = url }.ToJsonString()));
            var content = got?["content"]?.GetValue<string>() ?? "";
            return got?["base64Encoded"]?.GetValue<bool>() == true ? System.Convert.FromBase64String(content) : System.Text.Encoding.UTF8.GetBytes(content);
        }
        // One in a frame of another site, or a blob: the page fetches it again, from its cache.
        return await Run(core, $"const r = await fetch({JsonValue.Create(url)!.ToJsonString()}, {{ cache: 'force-cache' }}); if (!r.ok) return null; return to(await r.blob());") is { } fetched ? System.Convert.FromBase64String(fetched) : null;
    }

    private static IEnumerable<JsonNode> Frames(JsonNode? tree) => tree is null ? [] : new[] { tree }.Concat(tree["childFrames"]?.AsArray().SelectMany(Frames) ?? []);

    private static async Task<byte[]?> Convert(CoreWebView2 core, string url, byte[] data, string type)
    {
        // Nothing shows through a JPEG: what did goes white, as on the Mac. A quality of 1 makes a WebP without loss.
        var made = await Run(core, $$"""
            const data = new Blob([Uint8Array.from(atob('{{System.Convert.ToBase64String(data)}}'), c => c.charCodeAt(0))]);
            let picture = await createImageBitmap(data).catch(() => null);
            // A drawing (SVG): the page's own, as its rules may keep it from loading another.
            picture ??= [...document.images].find(i => i.currentSrc === {{JsonValue.Create(url)!.ToJsonString()}} && i.naturalWidth);
            if (!picture) { const i = new Image(); i.src = URL.createObjectURL(new Blob([data], { type: 'image/svg+xml' })); await i.decode(); picture = i; }
            const w = picture.naturalWidth || picture.width || 512, h = picture.naturalHeight || picture.height || 512, c = new OffscreenCanvas(w, h), g = c.getContext('2d');
            if ('{{type}}' === 'image/jpeg') { g.fillStyle = '#fff'; g.fillRect(0, 0, w, h); }
            g.drawImage(picture, 0, 0, w, h);
            return to(await c.convertToBlob({ type: '{{type}}', quality: '{{type}}' === 'image/webp' ? 1 : .92 }));
            """);
        return made is null ? null : System.Convert.FromBase64String(made);
    }

    /// <summary>Runs code in a world of the app's own, which the page can't see or change. It answers with text.</summary>
    private static async Task<string?> Run(CoreWebView2 core, string code)
    {
        var frame = JsonNode.Parse(await Engine.Devtools(core, "Page.getFrameTree"))!["frameTree"]!["frame"]!["id"]!.GetValue<string>();
        var world = JsonNode.Parse(await Engine.Devtools(core, "Page.createIsolatedWorld", new JsonObject { ["frameId"] = frame, ["worldName"] = "tuff-pictures" }.ToJsonString()))!["executionContextId"]!.GetValue<int>();
        var whole = $$"""(async () => { const to = b => new Promise((done, no) => { const r = new FileReader(); r.onload = () => done(r.result.slice(r.result.indexOf(',') + 1)); r.onerror = no; r.readAsDataURL(b); }); {{code}} })()""";
        var answer = JsonNode.Parse(await Engine.Devtools(core, "Runtime.evaluate", new JsonObject { ["expression"] = whole, ["contextId"] = world, ["awaitPromise"] = true, ["returnByValue"] = true }.ToJsonString()));
        if (answer?["exceptionDetails"] is { } wrong) throw new IOException(wrong["exception"]?["description"]?.GetValue<string>() ?? wrong["text"]?.GetValue<string>() ?? "It failed.");
        return answer?["result"]?["value"]?.GetValue<string>();
    }
}
