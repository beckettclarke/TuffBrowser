using System.Text.Json.Nodes;

namespace Tuff.Model;

/// <summary>Takes tracking parameters (utm_source, fbclid…) out of addresses. Which ones is the shared code's list, from
/// tuff-core (`links.tracking`); until it answers, nothing is taken out.</summary>
public sealed class LinkCleaner
{
    private string[] _prefixes = [];
    private HashSet<string> _names = [];
    private (string Host, HashSet<string> Names)[] _hosts = [];

    public void Load(JsonObject list)
    {
        static IEnumerable<string> Words(JsonNode? from) => (from as JsonArray ?? []).Select(w => w!.GetValue<string>().ToLowerInvariant());
        _prefixes = [.. Words(list["prefixes"])];
        _names = [.. Words(list["names"])];
        _hosts = [.. (list["hosts"] as JsonArray ?? []).OfType<JsonObject>().Select(h => (h["host"]!.GetValue<string>(), Words(h["names"]).ToHashSet()))];
    }

    /// <summary>The address without them, or null when it has none.</summary>
    public string? Clean(string url)
    {
        if (!Uri.TryCreate(url, UriKind.Absolute, out var uri) || uri.Scheme is not ("http" or "https")) return null;
        var hash = url.IndexOf('#');
        var (address, fragment) = hash < 0 ? (url, "") : (url[..hash], url[hash..]);
        var question = address.IndexOf('?');
        if (question < 0) return null;
        var host = uri.Host.ToLowerInvariant();
        var own = _hosts.Where(h => host == h.Host || host.EndsWith("." + h.Host, StringComparison.Ordinal)).Select(h => h.Names).ToList();
        var items = address[(question + 1)..].Split('&');
        var kept = items.Where(item =>
        {
            var name = Uri.UnescapeDataString(item.Split('=', 2)[0]).ToLowerInvariant();
            return !_names.Contains(name) && !own.Any(n => n.Contains(name)) && !_prefixes.Any(p => name.StartsWith(p, StringComparison.Ordinal));
        }).ToList();
        if (kept.Count == items.Length) return null;
        return address[..question] + (kept.Count == 0 ? "" : "?" + string.Join('&', kept)) + fragment;
    }
}

/// <summary>Https for every site: tried first, with http for a site that turns out not to have it, or, when the user wants only
/// secure connections, a warning they can go past.</summary>
public sealed class SecureLinks
{
    /// <summary>Found to have no https, until Tuff quits.</summary>
    private readonly HashSet<string> _without = [];
    /// <summary>Let through by the user, until Tuff quits.</summary>
    private readonly HashSet<string> _allowed = [];

    /// <summary>The https address to try in place of an http one, or null to leave it.</summary>
    public string? Upgrade(string url, bool upgrades, bool only)
    {
        if (!(upgrades || only) || !Uri.TryCreate(url, UriKind.Absolute, out var uri) || uri.Scheme != "http" || !uri.IsDefaultPort || IsExempt(uri.Host)) return null;
        var host = uri.Host.ToLowerInvariant();
        if (_allowed.Contains(host) || !only && _without.Contains(host)) return null;
        return "https" + url[4..];
    }

    public void HasNone(string url) { if (Uri.TryCreate(url, UriKind.Absolute, out var uri)) _without.Add(uri.Host.ToLowerInvariant()); }
    public void Allow(string url) { if (Uri.TryCreate(url, UriKind.Absolute, out var uri)) _allowed.Add(uri.Host.ToLowerInvariant()); }

    /// <summary>Names no public authority gives a certificate: a local server, a router, an intranet.</summary>
    public static bool IsExempt(string host)
    {
        host = host.ToLowerInvariant().Trim('[', ']', '.');
        if (host.Contains(':') || !host.Contains('.') || host.Split('.').All(part => int.TryParse(part, out _))) return true;
        return new[] { ".localhost", ".local", ".internal", ".lan", ".home.arpa", ".test" }.Any(end => host.EndsWith(end, StringComparison.Ordinal));
    }
}
