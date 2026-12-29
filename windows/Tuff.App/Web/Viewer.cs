using System.Security.Cryptography;
using System.Text;
using System.Text.Json.Nodes;
using Microsoft.Web.WebView2.Core;
using Tuff.Model;

namespace Tuff;

/// <summary>Files in Tuff's own pages: Markdown, JSON and text as on the Mac (its Web/Viewers, which tuff-core runs), pictures and PDFs
/// (`ViewerPages`). The browser opens the file as it would; once it has it all, the same address is loaded again with that page as the answer. So the address, the history
/// and reloading are the browser's own, and a file from a site isn't asked for twice.</summary>
public sealed class Viewer(Page page)
{
    private static readonly string[] s_endings = [".md", ".markdown", ".mdown", ".mkd", ".mkdn", ".mdwn", ".json", ".geojson", ".webmanifest", ".txt", ".text", ".log", ".pdf"];
    private static readonly string[] s_pictures = [".png", ".apng", ".jpg", ".jpeg", ".jpe", ".jfif", ".gif", ".webp", ".avif", ".bmp", ".ico"];
    private string? _answer, _showing;
    /// <summary>What the viewer's page signs its messages with. The website's own page at the same address could send some as well, but doesn't know it.</summary>
    private string? _key;
    private bool _isListening;

    /// <summary>What the page showing was made by (markdown, json, text, image or pdf), or null.</summary>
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
    public bool Starting(string url, bool isReload)
    {
        if (_answer is not null)
        {
            if (isReload || url.Split('#')[0] == _showing?.Split('#')[0]) return true;
            // Somewhere else, before the file was loaded again as its page.
            _answer = null;
            _ = page.Devtools("Fetch.disable");
        }
        (Kind, Unsaved) = (null, null);
        return IsHidingText = Ending(url) is var ending && (s_endings.Contains(ending) || s_pictures.Contains(ending));
    }

    /// <summary>The name of the PDF that has changes nobody saved.</summary>
    public string? Unsaved { get; set; }
    private string? _plain;
    private TaskCompletionSource<bool>? _saved;

    /// <summary>The user would rather have the browser's own viewer for this one.</summary>
    public void LeaveAlone() { _plain = page.Core?.Source; Kind = null; _ = page.Devtools("Page.reload"); }

    /// <summary>Before the page goes (`doing`: "close the tab"…): asks about changes not saved. True when it may go.</summary>
    public async Task<bool> MayGo(string doing)
    {
        if (Unsaved is not { } name) return true;
        if (_saved is not null || page.Window.Prompts.Current is not null) return false;
        _saved = new();
        try
        {
            var isFile = page.Core?.Source.StartsWith("file", StringComparison.Ordinal) == true;
            var result = await page.Window.Prompts.Ask(new Prompt
            {
                Symbol = "highlighter", Title = $"Save the changes to “{name}”?", Confirm = isFile ? "Save" : "Save a Copy", Alternate = "Don’t Save",
                Message = (isFile ? "They’re saved into the file." : "A copy with them is saved to your downloads folder.") + $" If you don’t save, they’re lost when you {doing}.",
            });
            if (!result.Confirmed && !result.Alternate) return false;
            if (result.Confirmed && !result.Alternate)
            {
                _ = page.Run("window.tuffSave?.(0)");
                if (!await _saved.Task) return false;
            }
            Unsaved = null;
            await page.Run("window.tuffForget?.()");
            return true;
        }
        finally { _saved = null; }
    }

    public void Saved(bool worked) => _saved?.TrySetResult(worked);

    public void Finished() => IsHidingText = _answer is not null;

    public async Task Look() { if (await page.Run("document.contentType") is JsonValue type && type.GetValue<string>() is var said && !said.StartsWith("text/html")) await Show(said); }

    private bool _isMaking;

    /// <summary>The browser shows a file, all of it.</summary>
    public async Task Show(string type)
    {
        if (page.Core is not { } core || core.Source is not { } url || _answer is not null || _isMaking || url == _plain) return;
        IsHidingText = _isMaking = true;
        try
        {
            if (type.StartsWith("image/", StringComparison.Ordinal) || type == "application/pdf")
            {
                // The browser's own viewer has to do.
                if (!CanBeAlone(url)) return;
                var viewer = type == "application/pdf" ? "pdf" : "image";
                _key = Convert.ToHexString(RandomNumberGenerator.GetBytes(16));
                if (await ViewerPages.Html(page, viewer, url, type, _key) is not { } picture || core.Source != url || page.Core is null) return;
                await Serve(core, url, viewer, picture);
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

    /// <summary>Whether a viewer at this address can be kept out of the website's reach. It has the website's address, so a page of the site that opened
    /// it could do as it likes in there, and through it with the app. `Cross-Origin-Opener-Policy` parts the two, but not over plain http.</summary>
    private static bool CanBeAlone(string url) => Uri.TryCreate(url, UriKind.Absolute, out var uri) && (uri.IsFile || uri.Scheme == Uri.UriSchemeHttps || uri.IsLoopback || uri.Host.EndsWith(".localhost", StringComparison.OrdinalIgnoreCase));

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
        _showing = url;
        await page.Devtools("Fetch.enable", new JsonObject { ["patterns"] = new JsonArray(new JsonObject { ["urlPattern"] = pattern.ToString(), ["resourceType"] = "Document" }) }.ToJsonString());
        // The user went on in the meantime.
        if (_answer != html || core.Source != url)
        {
            if (_answer != html) return;
            _answer = null;
            await page.Devtools("Fetch.disable");
            return;
        }
        Kind = kind;
        await page.Devtools("Page.reload");
    }

    /// <summary>Whether Ctrl+plus and the like are the viewer's own.</summary>
    public bool Zoom(int way)
    {
        if (Kind is not ("image" or "pdf")) return false;
        _ = page.Run($"window.tuffZoom?.({way})");
        return true;
    }

    /// <summary>Finding and printing, which a PDF does itself. `way`: 0 to open the bar, 1 or -1 for the next or previous.</summary>
    public bool Find(int way) { if (Kind is not "pdf") return false; _ = page.Run($"window.tuffFind?.({way})"); page.View.Focus(Microsoft.UI.Xaml.FocusState.Programmatic); return true; }
    public bool Print() { if (Kind is not "pdf") return false; _ = page.Run("window.tuffPrint?.(), 0"); return true; }
    public bool Save() { if (Kind is not "pdf") return false; _ = page.Run("window.pdfTest?.download(), 0"); return true; }

    public async Task Hear(JsonObject message)
    {
        if (Kind is not ("image" or "pdf") || _key is null || message["key"] is not JsonValue key || !key.TryGetValue<string>(out var said) || said != _key) return;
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
            // Neither a page that opened this one nor one with it in a frame may reach into it.
            ["responseHeaders"] = new JsonArray(Header("Content-Type", "text/html; charset=utf-8"), Header("Cross-Origin-Opener-Policy", "same-origin"), Header("Content-Security-Policy", "frame-ancestors 'none'")),
        }.ToJsonString());
        await page.Devtools("Fetch.disable");

        static JsonObject Header(string name, string value) => new() { ["name"] = name, ["value"] = value };
    }

    private Task<JsonNode?> Make(string url, string type, JsonNode text, bool update = false) =>
        App.Core.Try("viewer.page", new() { ["url"] = url, ["type"] = type, ["text"] = text.DeepClone(), ["accent"] = page.Window.Theme.Tint.Accent().ToString(), ["update"] = update });

    /// <summary>Reloads a file of this PC in its page, which keeps its place. False when that isn't what's showing.</summary>
    public async Task<bool> Update()
    {
        if (Kind is null or "image" or "pdf" || page.Core is not { } core || core.Source != _showing || !Uri.TryCreate(core.Source, UriKind.Absolute, out var uri) || !uri.IsFile) return false;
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
