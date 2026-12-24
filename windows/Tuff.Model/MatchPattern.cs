using System.Text.RegularExpressions;

namespace Tuff.Model;

/// <summary>An extension's pattern for addresses, such as "*://*.example.com/*".</summary>
public sealed partial record MatchPattern(string Scheme, string Host, string Path)
{
    [GeneratedRegex(@"^(\*|https?|file|ftp|wss?|chrome-extension)://(\*|(?:\*\.)?[^/*:]+(?::[\d*]+)?|)(/.*)$", RegexOptions.IgnoreCase)] private static partial Regex Form();

    public static MatchPattern? Parse(string? text)
    {
        if (text == "<all_urls>") return new("*", "*", "/*");
        return text is not null && Form().Match(text) is { Success: true } m && (m.Groups[2].Length > 0 || m.Groups[1].Value == "file") ? new(m.Groups[1].Value.ToLowerInvariant(), m.Groups[2].Value.ToLowerInvariant(), m.Groups[3].Value) : null;
    }

    public override string ToString() => $"{Scheme}://{Host}{Path}";

    /// <summary>What someone types for a site: a pattern, an address or a bare host.</summary>
    public static string? ForSite(string? text)
    {
        text = text?.Trim() ?? "";
        if (Parse(text) is not null && text.Contains('*')) return text;
        if (text.StartsWith("*.")) return Parse($"*://{text.TrimEnd('/')}/*")?.ToString();
        if (!text.Contains("://")) text = "https://" + text;
        return Uri.TryCreate(text, UriKind.Absolute, out var url) && url.Scheme is "http" or "https" && url!.Host.Length > 0 && (url.Host.Contains('.') || url.Host == "localhost") ? $"*://{url.Host}/*" : null;
    }

    public bool Matches(string? address)
    {
        if (!Uri.TryCreate(address, UriKind.Absolute, out var url)) return false;
        return (Scheme == "*" ? url.Scheme is "http" or "https" : Scheme == url.Scheme) && Covers(Host, HostOnly(Host) == Host ? url.Host : url.Authority) && Glob(Path, url.PathAndQuery);
    }

    private static string HostOnly(string host) => host.Split(':')[0];

    /// <summary>Whether every host the second stands for is one of the first's.</summary>
    private static bool Covers(string wide, string narrow) =>
        wide == "*" || wide == narrow || wide.StartsWith("*.") && (narrow == wide[2..] || narrow.EndsWith(wide[1..], StringComparison.Ordinal));

    private static bool Glob(string pattern, string text) => pattern == "/*" || Regex.IsMatch(text, "^" + Regex.Escape(pattern).Replace("\\*", ".*") + "$", RegexOptions.CultureInvariant, TimeSpan.FromSeconds(1));

    /// <summary>The addresses both stand for; null when there are none, or when no pattern says it.</summary>
    public MatchPattern? And(MatchPattern other)
    {
        var scheme = Scheme == other.Scheme ? Scheme : Scheme == "*" && other.Scheme is "http" or "https" ? other.Scheme : other.Scheme == "*" && Scheme is "http" or "https" ? Scheme : null;
        var host = Covers(Host, other.Host) ? other.Host : Covers(other.Host, Host) ? Host : null;
        var path = Glob(Path, other.Path) ? other.Path : Glob(other.Path, Path) ? Path : null;
        return scheme is null || host is null || path is null ? null : new(scheme, host, path);
    }
}
