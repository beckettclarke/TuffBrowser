using System.Text.Json;
using System.Text.Json.Nodes;

namespace Tuff.Model;

/// <summary>A site installed as an app: a window of its own with one page, and sign-ins of its own. Kept as `Web Apps/{id}/app.json`,
/// with its icon beside it. The Mac's is WebApps/WebAppConfig.swift.</summary>
public sealed record WebApp
{
    /// <summary>Its WebView2 profile's too.</summary>
    public Guid Id { get; init; } = Guid.NewGuid();
    public string Name { get; init; } = "";
    public string StartUrl { get; init; } = "";
    /// <summary>Pages under this address belong to the app; links elsewhere open in Tuff.</summary>
    public string Scope { get; init; } = "";
    /// <summary>`#RRGGBB`, the window's colour until the page has painted.</summary>
    public string? ThemeColor { get; init; }
    /// <summary>The Tuff profile it was installed from, whose saved addresses and cards it uses.</summary>
    public Guid? ProfileId { get; init; }
    /// <summary>The Tuff.exe its shortcut starts.</summary>
    public string? Program { get; init; }
    public string? Shortcut { get; init; }
    public string? Window { get; init; }

    public bool Contains(string? url) => Contains(Scope, url);

    /// <summary>Whether a page goes in the app's window rather than in Tuff. Only websites can be somewhere else.</summary>
    public bool Keeps(string? url) => Addresses.Origin(url) is null || Contains(url);

    /// <summary>The manifest's rule: same origin, and the path starts with the scope's path.</summary>
    public static bool Contains(string scope, string? url) =>
        Uri.TryCreate(scope, UriKind.Absolute, out var a) && Uri.TryCreate(url, UriKind.Absolute, out var b) && Addresses.Origin(scope) is { } origin && origin == Addresses.Origin(url)
        && b.AbsolutePath.StartsWith(a.AbsolutePath, StringComparison.Ordinal);

    /// <summary>"mail.example.com/mail/": the scope without the scheme.</summary>
    public string Label => Uri.TryCreate(Scope, UriKind.Absolute, out var uri) ? uri.Host + (uri.AbsolutePath == "/" ? "" : uri.AbsolutePath) : Scope;
}

/// <summary>What installing a page would make: its name, pages, colour and the icons to try, best first. The browser has read the
/// manifest (`Page.getAppManifest`); this chooses from it as the Mac's WebAppPlan does.</summary>
public sealed record WebAppPlan(string Name, string StartUrl, string Scope, string? ThemeColor, string? BackgroundColor, WebAppPlan.Icon[] Icons)
{
    /// <param name="FillsTile">Drawn to the edges of its square (a maskable or Apple touch icon), so it fills the tile.</param>
    public sealed record Icon(string Url, bool FillsTile);

    /// <param name="page">What the page says of itself (`WebApps.PageInfo`).</param>
    /// <param name="answer">DevTools' answer; without a manifest it's only addresses made up from the page's.</param>
    public static WebAppPlan Make(string url, JsonObject? page, JsonObject? answer)
    {
        string? Text(JsonObject? from, string key) => from?[key] is JsonValue value && value.TryGetValue<string>(out var text) && text.Trim() is { Length: > 0 } trimmed ? trimmed : null;
        var manifest = Text(answer, "url") is null ? null : answer!["manifest"] as JsonObject;
        JsonObject? raw = null;
        try { if (manifest is not null && Text(answer, "data") is { } data) raw = JsonNode.Parse(data) as JsonObject; }
        catch (JsonException) { }

        List<(string Url, int Size, bool IsMaskable, bool IsMono)> icons = [];
        foreach (var entry in (raw?["icons"] as JsonArray ?? []).OfType<JsonObject>())
        {
            // An address is relative to the manifest's.
            if (Text(entry, "src") is not { } source || !Uri.TryCreate(new Uri(Text(answer, "url")!), source, out var full) || full.Scheme is not ("http" or "https" or "data")) continue;
            var purposes = (Text(entry, "purpose") ?? "any").ToLowerInvariant().Split(' ', StringSplitOptions.RemoveEmptyEntries);
            var isDrawing = Text(entry, "type")?.ToLowerInvariant() == "image/svg+xml" || full.AbsolutePath.EndsWith(".svg", StringComparison.OrdinalIgnoreCase);
            // A drawing is as sharp as any picture.
            icons.Add((full.AbsoluteUri, isDrawing ? 512 : LargestSide(Text(entry, "sizes")), purposes.Contains("maskable"), purposes is ["monochrome"]));
        }
        IEnumerable<Icon> Of(string key, bool fills) => (page?[key] as JsonArray ?? []).OfType<JsonObject>()
            .Select(l => (Url: Text(l, "url"), Size: l["size"] is JsonValue value && value.TryGetValue<double>(out var size) ? size : 0))
            .Where(l => l.Url is not null).OrderByDescending(l => l.Size).Select(l => new Icon(l.Url!, fills));
        var usable = icons.Where(i => !i.IsMono).OrderByDescending(i => i.Size).ToList();
        // Maskable icons are made to be cropped to a shape, so they come first, and Apple's are opaque squares made to be rounded.
        Icon[] all =
        [
            .. usable.Where(i => i.IsMaskable && i.Size >= 180).Select(i => new Icon(i.Url, true)), .. usable.Where(i => !i.IsMaskable && i.Size >= 180).Select(i => new Icon(i.Url, false)),
            .. Of("touchIcons", true), .. usable.Where(i => i.Size < 180).Select(i => new Icon(i.Url, i.IsMaskable)), .. Of("icons", false),
        ];

        var host = Addresses.Host(url) is { } h ? h.StartsWith("www.") ? h[4..] : h : "Web App";
        var name = Text(manifest, "name") ?? Text(raw, "name") ?? Text(manifest, "shortName") ?? Text(raw, "short_name") ?? Text(page, "appName") ?? ShortTitle(Text(page, "title")) ?? host;
        var here = url.Split('#')[0];
        // It must be on the page's own site, and in its own scope.
        var start = Text(manifest, "startUrl") is { } asked && Addresses.Origin(asked) == Addresses.Origin(url) ? asked.Split('#')[0] : here;
        var scope = Text(manifest, "scope")?.Split('?', '#')[0];
        if (manifest is null) scope = new Uri(new Uri(url), "/").AbsoluteUri;
        else if (scope is null || !WebApp.Contains(scope, start)) scope = new Uri(new Uri(start.Split('?')[0]), ".").AbsoluteUri;
        return new(name.Length > 60 ? name[..60] : name, start, scope, Color(raw, "theme_color") ?? Color(page, "themeColor"), Color(raw, "background_color"), [.. all.DistinctBy(i => i.Url)]);

        string? Color(JsonObject? from, string key) => Text(from, key) is { } css ? HexColor(css) : null;
    }

    /// <summary>"192x192 512x512" → 512; "any" → 0.</summary>
    public static int LargestSide(string? sizes) => (sizes ?? "").ToLowerInvariant().Split(' ', StringSplitOptions.RemoveEmptyEntries)
        .Select(s => s.Split('x') is [var w, var h] && int.TryParse(w, out var width) && int.TryParse(h, out var height) ? Math.Min(width, height) : 0).DefaultIfEmpty(0).Max();

    /// <summary>`#abc`, `#aabbcc`, `#aabbccdd` or `rgb(…)` as `#AABBCC`. Other names for colours are left out: the page's own takes over
    /// as soon as it has painted.</summary>
    public static string? HexColor(string css)
    {
        var text = css.Trim().ToLowerInvariant();
        if (text is "white" or "black") return text == "white" ? "#FFFFFF" : "#000000";
        if (!text.StartsWith('#')) return Rgb.FromCss(text)?.ToString();
        var hex = text[1..];
        if (!hex.All(char.IsAsciiHexDigit)) return null;
        if (hex.Length is 3 or 4) hex = string.Concat(hex[..3].Select(c => $"{c}{c}"));
        return hex.Length is 6 or 8 ? "#" + hex[..6].ToUpperInvariant() : null;
    }

    /// <summary>"Inbox (3) - Example Mail" → "Example Mail": a title's last part is usually the site's name.</summary>
    public static string? ShortTitle(string? title)
    {
        if (title is null) return null;
        foreach (var separator in new[] { " | ", " – ", " — ", " - ", " · " })
            if (title.Split(separator) is { Length: > 1 } parts && parts[^1].Trim() is { Length: >= 2 } last) return last;
        return title.Length <= 40 ? title : null;
    }
}
