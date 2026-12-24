using System.Text;
using System.Text.Json.Nodes;
using Microsoft.Web.WebView2.Core;
using Tuff.Model;

namespace Tuff;

/// <summary>Files in Tuff's own pages: Markdown, JSON and text as on the Mac (its Web/Viewers, which tuff-core runs), and pictures
/// (`ViewerPages`). The browser opens the
/// file as it would; once it has it all, the same address is loaded again with that page as the answer. So the address, the history
/// and reloading are the browser's own, and a file from a site isn't asked for twice.</summary>
public sealed class Viewer(Page page)
{
    private static readonly string[] s_endings = [".md", ".markdown", ".mdown", ".mkd", ".mkdn", ".mdwn", ".json", ".geojson", ".webmanifest", ".txt", ".text", ".log"];
    private static readonly string[] s_pictures = [".png", ".apng", ".jpg", ".jpeg", ".jpe", ".jfif", ".gif", ".webp", ".avif", ".bmp", ".ico"];
    private string? _answer, _showing;
    private bool _isListening;

    /// <summary>What the page showing was made by (markdown, json, text or image), or null.</summary>
    public string? Kind { get; private set; }
    /// <summary>The plain text isn't worth a look while its page is on the way.</summary>
    public bool IsHidingText { get; private set; }

    public static string? Symbol(string? url) => Ending(url) switch
    {
        ".md" or ".markdown" or ".mdown" or ".mkd" or ".mkdn" or ".mdwn" or ".txt" or ".text" or ".log" => "doc.text",
        ".json" or ".geojson" or ".webmanifest" => "curlybraces",
        ".pdf" => "doc.richtext",
        var other when s_pictures.Contains(other) => "photo",
        _ => null,
    };

    private static string Ending(string? url) => url is not null && Uri.TryCreate(url, UriKind.Absolute, out var uri) ? Path.GetExtension(uri.AbsolutePath).ToLowerInvariant() : "";

    /// <summary>A page starts to load. True when it's likely a file with a page here.</summary>
    public bool Starting(string url)
    {
        if (_answer is not null) return true;
        Kind = null;
        return IsHidingText = Ending(url) is var ending && (s_endings.Contains(ending) || s_pictures.Contains(ending));
    }

    public void Finished() => IsHidingText = _answer is not null;

    public async Task Look() { if (await page.Run("document.contentType") is JsonValue type && type.GetValue<string>() is var said && !said.StartsWith("text/html")) await Show(said); }

    private bool _isMaking;

    /// <summary>The browser shows a file, all of it.</summary>
    public async Task Show(string type)
    {
        if (page.Core is not { } core || core.Source is not { } url || _answer is not null || _isMaking) return;
        IsHidingText = _isMaking = true;
        try
        {
            if (type.StartsWith("image/", StringComparison.Ordinal))
            {
                if (await ViewerPages.Html(page, "image", url, type) is not { } picture || core.Source != url || page.Core is null) return;
                await Serve(core, url, "image", picture);
                return;
            }
            if (await page.Run("(document.querySelector('pre') ?? document.body)?.textContent") is not JsonValue text || core.Source != url) return;
            if (await Make(url, type, text) is not JsonObject made || core.Source != url || page.Core is null) return;
            await Serve(core, url, made["kind"]!.GetValue<string>(), made["html"]!.GetValue<string>());
        }
        finally
        {
            _isMaking = false;
            if (_answer is null) { IsHidingText = false; page.Painted(); }
        }
    }

    private async Task Serve(CoreWebView2 core, string url, string kind, string html)
    {
        _answer = html;
        if (!_isListening)
        {
            _isListening = true;
            core.GetDevToolsProtocolEventReceiver("Fetch.requestPaused").DevToolsProtocolEventReceived += (_, e) => Answer(e.ParameterObjectAsJson);
        }
        var pattern = new StringBuilder();
        foreach (var c in url.Split('#')[0]) { if (c is '*' or '?' or '\\') pattern.Append('\\'); pattern.Append(c); }
        await page.Devtools("Fetch.enable", new JsonObject { ["patterns"] = new JsonArray(new JsonObject { ["urlPattern"] = pattern.ToString(), ["resourceType"] = "Document" }) }.ToJsonString());
        (Kind, _showing) = (kind, url);
        await page.Devtools("Page.reload");
    }

    /// <summary>Whether Ctrl+plus and the like are the viewer's own.</summary>
    public bool Zoom(int way)
    {
        if (Kind is not "image") return false;
        _ = page.Run($"window.tuffZoom?.({way})");
        return true;
    }

    public async Task Hear(JsonObject message)
    {
        if (Kind is not "image") return;
        try { await ViewerPages.Answer(page, message); }
        catch (Exception e) { Log.Write($"The viewer: {e}"); page.Window.Toast("exclamationmark.triangle", "That didn’t work"); }
    }

    private async void Answer(string request)
    {
        var id = JsonNode.Parse(request)!["requestId"]!.GetValue<string>();
        var html = _answer;
        _answer = null;
        IsHidingText = false;
        if (html is null) await page.Devtools("Fetch.continueRequest", new JsonObject { ["requestId"] = id }.ToJsonString());
        else await page.Devtools("Fetch.fulfillRequest", new JsonObject
        {
            ["requestId"] = id, ["responseCode"] = 200, ["body"] = Convert.ToBase64String(Encoding.UTF8.GetBytes(html)),
            ["responseHeaders"] = new JsonArray(new JsonObject { ["name"] = "Content-Type", ["value"] = "text/html; charset=utf-8" }),
        }.ToJsonString());
        await page.Devtools("Fetch.disable");
    }

    private Task<JsonNode?> Make(string url, string type, JsonNode text, bool update = false) =>
        App.Core.Try("viewer.page", new() { ["url"] = url, ["type"] = type, ["text"] = text.DeepClone(), ["accent"] = page.Window.Theme.Tint.Accent().ToString(), ["update"] = update });

    /// <summary>Reloads a file of this PC in its page, which keeps its place. False when that isn't what's showing.</summary>
    public async Task<bool> Update()
    {
        if (Kind is null or "image" || page.Core is not { } core || core.Source != _showing || !Uri.TryCreate(core.Source, UriKind.Absolute, out var uri) || !uri.IsFile) return false;
        try
        {
            var text = await File.ReadAllTextAsync(uri.LocalPath);
            if (await Make(core.Source, "text/plain", JsonValue.Create(text), update: true) is not JsonObject { } made || made["update"] is not { } changes) return false;
            var name = Kind switch { "markdown" => "__tuffMarkdownUpdate", "json" => "__tuffJSONUpdate", _ => "__tuffTextUpdate" };
            return await page.Run($"typeof window.{name} === 'function' && (window.{name}({changes.ToJsonString()}), true)") is JsonValue done && done.TryGetValue<bool>(out var worked) && worked;
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { return false; }
    }
}
