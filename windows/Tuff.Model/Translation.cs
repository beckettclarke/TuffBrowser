using System.Globalization;
using System.Text.Json.Nodes;

namespace Tuff.Model;

/// <summary>Which of Mozilla's translation models (the ones Firefox uses) turn one language into another.</summary>
public sealed class TranslationModels
{
    public sealed record File(string Kind, string Name, string Location, string Hash, long Size);
    /// <summary>One direction, always into or out of English.</summary>
    public sealed record Pack(string From, string To, string Version, File[] Files)
    {
        public string Name => $"{From}-{To}-{Version}";
        public long Size => Files.Sum(f => f.Size);
        public string Precision => Files.First(f => f.Kind == "model").Name.EndsWith("intgemm8.bin") ? "int8shiftAll" : "int8shiftAlphaAll";
    }

    private readonly Dictionary<(string, string), Pack> _packs = [];

    /// <param name="records">The answer of Mozilla's Remote Settings for its `translations-models`.</param>
    public TranslationModels(JsonNode? records)
    {
        static string Text(JsonNode? node, string key) => node?[key] is JsonValue v && v.TryGetValue<string>(out var text) ? text : "";
        var usable = (records?["data"] as JsonArray ?? []).Where(r => IsForUs(Text(r, "filter_expression")) && Order(Text(r, "version")) is { Major: < 3 });
        foreach (var pair in usable.GroupBy(r => (Text(r, "fromLang"), Text(r, "toLang"))))
            foreach (var version in pair.GroupBy(r => Text(r, "version")).OrderByDescending(v => Order(v.Key)))
            {
                var files = version.Select(r => new File(Text(r, "fileType"), Text(r, "name"), Text(r!["attachment"], "location"), Text(r["attachment"], "hash"), r["attachment"]?["size"]?.GetValue<long>() ?? 0)).DistinctBy(f => f.Kind).ToArray();
                var kinds = files.Select(f => f.Kind).ToHashSet();
                if (!kinds.Contains("model") || !(kinds.Contains("vocab") || kinds.Contains("srcvocab") && kinds.Contains("trgvocab"))) continue;
                _packs[pair.Key] = new Pack(pair.Key.Item1, pair.Key.Item2, version.Key, files);
                break;
            }
    }

    /// <summary>Some are only for Firefox's test versions, or for phones.</summary>
    private static bool IsForUs(string filter) => filter.Length == 0 || filter.Contains("OS != 'Android'") && !filter.Contains("channel ==");
    private static Version? Order(string version) => Version.TryParse(version, out var parsed) ? parsed : null;  // "2.0a1" is a test.

    /// <summary>One pack, two by way of English, or none when Mozilla has no model for a language.</summary>
    public Pack[]? Between(string from, string to)
    {
        if (from == "en" || to == "en") return _packs.TryGetValue((from, to), out var one) ? [one] : null;
        return _packs.TryGetValue((from, "en"), out var first) && _packs.TryGetValue(("en", to), out var second) ? [first, second] : null;
    }
}

/// <summary>Languages by the codes the translators use.</summary>
public static class Languages
{
    /// <summary>"pt-BR" → "pt"; Chinese by how it's written, Norwegian as Bokmål.</summary>
    public static string? Code(string? tag)
    {
        if (string.IsNullOrWhiteSpace(tag)) return null;
        var parts = tag.Trim().Replace('_', '-').ToLowerInvariant().Split('-');
        return parts[0] switch
        {
            "zh" => parts.Skip(1).Any(p => p is "hant" or "tw" or "hk" or "mo") ? "zh-Hant" : "zh-Hans",
            "no" => "nb", "iw" => "he", "in" => "id", "fil" => "tl",
            "und" or "" => null,
            var code => code.Length is 2 or 3 && code.All(char.IsAsciiLetterLower) ? code : null,
        };
    }

    /// <summary>"French".</summary>
    public static string Name(string code)
    {
        try { return CultureInfo.GetCultureInfo(code) is { } c ? c.DisplayName.Split(" (")[0] : code; }
        catch (CultureNotFoundException) { return code; }
    }

    public static string Google(string code) => code switch { "zh-Hans" => "zh-CN", "zh-Hant" => "zh-TW", "he" => "iw", "nb" => "no", _ => code };
}
