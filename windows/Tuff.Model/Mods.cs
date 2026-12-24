using System.Text.Json.Serialization;
using System.Text.RegularExpressions;

namespace Tuff.Model;

/// <summary>The user's own CSS and JavaScript for a site and the sites under it, and the elements they hid there. The Mac's `SiteMod`, in the
/// same file (site-mods.json).</summary>
public sealed record SiteMod
{
    public Guid Id { get; init; } = Guid.NewGuid();
    public string Host { get; init; } = "";
    public string Css { get; init; } = "";
    public string Js { get; init; } = "";
    public List<string> ZappedSelectors { get; init; } = [];
    public bool Enabled { get; init; } = true;

    [JsonIgnore] public bool HasContent => Css.Trim().Length > 0 || Js.Trim().Length > 0 || ZappedSelectors.Count > 0;
    public bool Covers(string host) => host == Host || host.EndsWith("." + Host, StringComparison.Ordinal);

    /// <summary>What it adds to a page's style. Each hidden element has a rule of its own: a selector that's no good leaves the others.</summary>
    [JsonIgnore] public string Style => string.Join('\n', ZappedSelectors.Select(s => s + " { display: none !important; }").Append(Css.Trim()).Where(s => s.Length > 0));

    /// <summary>"https://www.Example.com/page" and "*.example.com" are both example.com.</summary>
    public static string? Normalize(string text)
    {
        text = text.Trim().ToLowerInvariant();
        if (text.Contains("://") && Uri.TryCreate(text, UriKind.Absolute, out var uri) && uri.Host.Length > 0) text = uri.Host;
        else if (text.IndexOf('/') is >= 0 and var slash) text = text[..slash];
        if (text.StartsWith("www.")) text = text[4..];
        text = text.Trim('.', '*', ' ');
        return text.Length == 0 || text.Any(char.IsWhiteSpace) ? null : text;
    }
}

/// <summary>Sends links from an app, or to a site, into a space. The Mac's `LinkRouteRule`, in the same file (link-routes.json).</summary>
public sealed record LinkRoute
{
    public Guid Id { get; init; } = Guid.NewGuid();
    /// <summary>An app's name, or part of it. Empty is any app.</summary>
    public string SourceApp { get; init; } = "";
    /// <summary>"figma.com" (and what's under it), "*.figma.com", "github.com/org/*". Empty is any link.</summary>
    public string HostPattern { get; init; } = "";
    [JsonPropertyName("spaceID")] public Guid SpaceId { get; init; }
    public bool Enabled { get; init; } = true;

    [JsonIgnore] public bool IsEmpty => SourceApp.Trim().Length == 0 && HostPattern.Trim().Length == 0;

    /// <summary>The first rule for a link, from an app known by any of `names`.</summary>
    public static LinkRoute? For(IEnumerable<LinkRoute> rules, string url, params string?[] names) => rules.FirstOrDefault(r => r.Enabled && !r.IsEmpty &&
        (r.SourceApp.Trim() is not { Length: > 0 } app || names.Any(n => n?.Contains(app, StringComparison.OrdinalIgnoreCase) == true)) && (r.HostPattern.Trim() is not { Length: > 0 } pattern || Matches(pattern, url)));

    public static bool Matches(string pattern, string url)
    {
        pattern = pattern.Trim().ToLowerInvariant();
        if (pattern.IndexOf("://", StringComparison.Ordinal) is >= 0 and var scheme) pattern = pattern[(scheme + 3)..];
        if (!Uri.TryCreate(url, UriKind.Absolute, out var uri) || uri.Host.Length == 0) return false;
        var host = uri.Host.ToLowerInvariant();
        var parts = pattern.Split('/', 2);
        if (parts[0].StartsWith("*.")) parts[0] = parts[0][2..];
        if (parts[0].Contains('*') ? !Glob(parts[0], host) : host != parts[0] && !host.EndsWith("." + parts[0], StringComparison.Ordinal)) return false;
        if (parts.Length < 2 || parts[1] is "" or "*") return true;
        var (wanted, path) = ("/" + parts[1], Uri.UnescapeDataString(uri.AbsolutePath).ToLowerInvariant());
        if (wanted.Contains('*') || wanted.Contains('?')) return Glob(wanted, path);
        wanted = wanted.TrimEnd('/');
        return path == wanted || path.StartsWith(wanted + "/", StringComparison.Ordinal);
    }

    private static bool Glob(string pattern, string text) => Regex.IsMatch(text, "^" + Regex.Escape(pattern).Replace(@"\*", ".*").Replace(@"\?", ".") + "$", RegexOptions.CultureInvariant, TimeSpan.FromSeconds(1));
}
