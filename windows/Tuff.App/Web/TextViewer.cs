using System.Text;
using System.Text.Json.Nodes;
using Microsoft.Web.WebView2.Core;
using Tuff.Model;

namespace Tuff;

/// <summary>Markdown, JSON and text files as the Mac's pages for them (its Web/Viewers, which tuff-core runs). The browser opens the
/// file as it would; once it has it all, the same address is loaded again with that page as the answer. So the address, the history
/// and reloading are the browser's own, and a file from a site isn't asked for twice.</summary>
public sealed class TextViewer(Page page)
{
    private static readonly string[] s_endings = [".md", ".markdown", ".mdown", ".mkd", ".mkdn", ".mdwn", ".json", ".geojson", ".webmanifest", ".txt", ".text", ".log"];
    private string? _answer, _showing;
    private bool _isListening;

    /// <summary>What the page showing was made by (markdown, json or text), or null.</summary>
    public string? Kind { get; private set; }
    /// <summary>The plain text isn't worth a look while its page is on the way.</summary>
    public bool IsHidingText { get; private set; }

    public static string? Symbol(string? url) => Ending(url) switch
    {
        ".md" or ".markdown" or ".mdown" or ".mkd" or ".mkdn" or ".mdwn" or ".txt" or ".text" or ".log" => "doc.text",
        ".json" or ".geojson" or ".webmanifest" => "curlybraces",
        ".pdf" => "doc.richtext",
        _ => null,
    };

    private static string Ending(string? url) => url is not null && Uri.TryCreate(url, UriKind.Absolute, out var uri) ? Path.GetExtension(uri.AbsolutePath).ToLowerInvariant() : "";

    /// <summary>A page starts to load. True when it's likely a text file.</summary>
    public bool Starting(string url)
    {
        if (_answer is not null) return true;
        Kind = null;
        return IsHidingText = s_endings.Contains(Ending(url));
    }

    public void Finished() => IsHidingText = _answer is not null;

    public async Task Look() { if (await page.Run("document.contentType") is JsonValue type && type.GetValue<string>() is var said && !said.StartsWith("text/html")) await Show(said); }

    private bool _isMaking;

    /// <summary>The browser shows a text file, all of it.</summary>
    public async Task Show(string type)
    {
        if (page.Core is not { } core || core.Source is not { } url || _answer is not null || _isMaking) return;
        IsHidingText = _isMaking = true;
        try
        {
            if (await page.Run("(document.querySelector('pre') ?? document.body)?.textContent") is not JsonValue text || core.Source != url) return;
            if (await Make(url, type, text) is not JsonObject made || core.Source != url || page.Core is null) return;
            _answer = made["html"]!.GetValue<string>();
            if (!_isListening)
            {
                _isListening = true;
                core.GetDevToolsProtocolEventReceiver("Fetch.requestPaused").DevToolsProtocolEventReceived += (_, e) => Answer(e.ParameterObjectAsJson);
            }
            var pattern = new StringBuilder();
            foreach (var c in url.Split('#')[0]) { if (c is '*' or '?' or '\\') pattern.Append('\\'); pattern.Append(c); }
            await page.Devtools("Fetch.enable", new JsonObject { ["patterns"] = new JsonArray(new JsonObject { ["urlPattern"] = pattern.ToString(), ["resourceType"] = "Document" }) }.ToJsonString());
            (Kind, _showing) = (made["kind"]!.GetValue<string>(), url);
            await page.Devtools("Page.reload");
        }
        finally
        {
            _isMaking = false;
            if (_answer is null) { IsHidingText = false; page.Painted(); }
        }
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
        if (Kind is null || page.Core is not { } core || core.Source != _showing || !Uri.TryCreate(core.Source, UriKind.Absolute, out var uri) || !uri.IsFile) return false;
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
