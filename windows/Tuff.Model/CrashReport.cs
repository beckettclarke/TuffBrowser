using System.Globalization;
using System.Text.RegularExpressions;
using System.Xml.Linq;

namespace Tuff.Model;

/// <summary>One crash of Tuff, from what Windows wrote about it in its Application log. `Text` is what Tuff shows and shares, as on the Mac
/// (Support/CrashReports.swift): the app, the system, the exception and its stack, with anything that looks like an address or a path in a
/// home folder taken out.</summary>
public sealed partial record CrashReport(DateTimeOffset Date, string Program, string Summary, string Text)
{
    private static readonly XNamespace s_event = "http://schemas.microsoft.com/win/2004/08/events/event";

    private static (DateTimeOffset Date, string[] Data)? Read(string xml)
    {
        try
        {
            var root = XDocument.Parse(xml).Root!;
            var at = root.Element(s_event + "System")?.Element(s_event + "TimeCreated")?.Attribute("SystemTime")?.Value;
            return at is null ? null : (DateTimeOffset.Parse(at, CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal), [.. root.Descendants(s_event + "Data").Select(d => d.Value)]);
        }
        catch (Exception e) when (e is System.Xml.XmlException or FormatException) { return null; }
    }

    /// <summary>What .NET wrote as it stopped.</summary>
    public static (DateTimeOffset Date, string Text)? Runtime(string xml) => Read(xml) is var (date, data) && data.Length > 0 ? (date, data[0]) : null;

    /// <summary>One "Application Error". Null when it isn't about a program in `folder`: another build of Tuff.</summary>
    /// <param name="runtime">.NET's own events, which have the stack.</param>
    public static CrashReport? Parse(string xml, string folder, string system, IEnumerable<(DateTimeOffset Date, string Text)> runtime)
    {
        // The program, its version and build time; the part it stopped in, the same; the exception, where; the process, when; both paths.
        if (Read(xml) is not var (date, data) || data.Length < 12 || !data[10].StartsWith(folder.TrimEnd('\\') + '\\', StringComparison.OrdinalIgnoreCase)) return null;
        var program = Path.GetFileNameWithoutExtension(data[0]);
        var place = $"0x{data[6]} in {data[3]} {data[4]} + 0x{data[7].TrimStart('0')}";
        List<string> lines = [$"{program} {data[1]}, {system}", $"Crashed: {date.ToLocalTime().ToString("yyyy-MM-dd HH:mm:ss zzz", CultureInfo.InvariantCulture)}", $"Exception: {place}"];
        var said = runtime.Where(r => (r.Date - date).Duration() < TimeSpan.FromSeconds(15) && r.Text.StartsWith($"Application: {data[0]}", StringComparison.OrdinalIgnoreCase)).Select(r => r.Text).FirstOrDefault();
        var summary = $"{program} stopped: {place}";
        if (said is not null)
        {
            var parts = said.ReplaceLineEndings("\n").Split('\n').Skip(1).Where(l => l.Trim().Length > 0).ToList();
            lines.Add("");
            lines.AddRange(parts.Take(60));
            if (parts.Count > 60) lines.Add($"… {parts.Count - 60} more");
            if (parts.FirstOrDefault(l => l.StartsWith("Exception Info:", StringComparison.Ordinal)) is { } what) summary = what["Exception Info:".Length..].Trim();
        }
        return new(date, program, Scrub(summary), Scrub(string.Join('\n', lines)));
    }

    /// <summary>Takes out what could say where the user was or who they are.</summary>
    public static string Scrub(string text) => Home().Replace(Host().Replace(Email().Replace(Inline().Replace(Address().Replace(text, "<address>"), "<address>"), "<email>"), "<address>"), "~");

    [GeneratedRegex(@"[A-Za-z][A-Za-z0-9+.\-]*://[^\s""'<>)\]]+")] private static partial Regex Address();
    [GeneratedRegex(@"\b(?:about|blob|data|javascript|mailto|magnet):[^\s""'<>)\]]+")] private static partial Regex Inline();
    [GeneratedRegex(@"[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}")] private static partial Regex Email();
    [GeneratedRegex(@"\b(?:www\.)?(?:[A-Za-z0-9\-]+\.)+(?:com|org|net|edu|gov|io|co|app|dev|ca|uk|de|fr|jp|ru|cn|info|me|tv|ai)\b(?:/[^\s""'<>)\]]*)?")] private static partial Regex Host();
    [GeneratedRegex(@"[A-Za-z]:[\\/]Users[\\/][^\\/\r\n""]+", RegexOptions.IgnoreCase)] private static partial Regex Home();

    /// <summary>A draft on GitHub, filled in. Opening it sends the report in the address; only the user can post it.</summary>
    public string IssueUrl(string repository)
    {
        const int limit = 7000;
        var title = Uri.EscapeDataString("Crash: " + (Summary.Length > 90 ? Summary[..90] : Summary));
        // Shortened until the whole address fits, encoded.
        for (var length = Math.Min(Text.Length, limit); ; length -= Math.Max(1, length / 8))
        {
            if (length > 0 && char.IsHighSurrogate(Text[length - 1])) length--;
            var body = $"**What I was doing:**\n<!-- What were you doing when Tuff quit? Leave out anything private. -->\n\n\n**Crash report:**\n```\n{Text[..length]}{(length < Text.Length ? "\n…" : "")}\n```\n";
            var url = $"{repository}/issues/new?title={title}&body={Uri.EscapeDataString(body)}";
            if (url.Length <= limit || length == 0) return url;
        }
    }
}
