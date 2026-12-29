using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.Json.Serialization.Metadata;

namespace Tuff.Model;

/// <summary>Dates as Swift's Codable writes them: seconds since 1 January 2001, UTC.</summary>
public sealed class AppleDateConverter : JsonConverter<DateTimeOffset>
{
    private static readonly DateTimeOffset Reference = new(2001, 1, 1, 0, 0, 0, TimeSpan.Zero);
    private static readonly double Earliest = (DateTimeOffset.MinValue - Reference).TotalSeconds, Latest = (DateTimeOffset.MaxValue - Reference).TotalSeconds - 1;
    /// <summary>Swift's "distant past" is two days before the first date there is here.</summary>
    public override DateTimeOffset Read(ref Utf8JsonReader reader, Type type, JsonSerializerOptions options) => Reference.AddSeconds(Math.Clamp(reader.GetDouble(), Earliest, Latest));
    /// <summary>To the millisecond, so a date reads back and saves again as the same number.</summary>
    public override void Write(Utf8JsonWriter writer, DateTimeOffset value, JsonSerializerOptions options) =>
        writer.WriteNumberValue(Math.Round((value - Reference).TotalSeconds, 3));
}

/// <summary>IDs in capitals, as Swift writes them.</summary>
public sealed class UpperGuidConverter : JsonConverter<Guid>
{
    public override Guid Read(ref Utf8JsonReader reader, Type type, JsonSerializerOptions options) =>
        Guid.TryParse(reader.GetString(), out var id) ? id : throw new JsonException("Not an ID");
    public override void Write(Utf8JsonWriter writer, Guid value, JsonSerializerOptions options) => writer.WriteStringValue(value.ToString("D").ToUpperInvariant());
}

/// <summary>Enums by their names in lower camel case. One this version doesn't know becomes the first, instead of
/// losing the whole file.</summary>
public sealed class LenientEnumConverter<T> : JsonConverter<T> where T : struct, Enum
{
    public override T Read(ref Utf8JsonReader reader, Type type, JsonSerializerOptions options) =>
        reader.TokenType == JsonTokenType.String && Enum.TryParse<T>(reader.GetString(), ignoreCase: true, out var value) ? value : default;
    public override void Write(Utf8JsonWriter writer, T value, JsonSerializerOptions options) =>
        writer.WriteStringValue(JsonNamingPolicy.CamelCase.ConvertName(value.ToString()));
}

/// <summary>The Mac's names. Tuff for Windows once wrote "slow" and "fast".</summary>
public sealed class AnimationSpeedConverter : JsonConverter<AnimationSpeed>
{
    public override AnimationSpeed Read(ref Utf8JsonReader reader, Type type, JsonSerializerOptions options) =>
        (reader.TokenType == JsonTokenType.String ? reader.GetString() : null) switch { "relaxed" or "slow" => AnimationSpeed.Relaxed, "snappy" or "fast" => AnimationSpeed.Snappy, _ => AnimationSpeed.Normal };
    public override void Write(Utf8JsonWriter writer, AnimationSpeed value, JsonSerializerOptions options) => writer.WriteStringValue(value.ToString().ToLowerInvariant());
}

[JsonSourceGenerationOptions(
    PropertyNamingPolicy = JsonKnownNamingPolicy.CamelCase, DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull,
    WriteIndented = false, AllowTrailingCommas = true,
    Converters = [typeof(AppleDateConverter), typeof(UpperGuidConverter),
        typeof(LenientEnumConverter<BackgroundStyle>), typeof(LenientEnumConverter<TabLayout>), typeof(LenientEnumConverter<SidebarSide>),
        typeof(LenientEnumConverter<AppearanceMode>), typeof(LenientEnumConverter<NewTabPosition>), typeof(LenientEnumConverter<AfterClose>),
        typeof(LenientEnumConverter<AutoplayPolicy>), typeof(AnimationSpeedConverter), typeof(LenientEnumConverter<AnimationBounce>), typeof(LenientEnumConverter<UserAgentMode>),
        typeof(LenientEnumConverter<FolderStyle>), typeof(LenientEnumConverter<TabOverflow>), typeof(LenientEnumConverter<LoadingBackdrop>), typeof(LenientEnumConverter<LoadingIndicator>), typeof(LenientEnumConverter<TranslationFallback>), typeof(LenientEnumConverter<ExtensionSource>)])]
[JsonSerializable(typeof(AppSettings))]
[JsonSerializable(typeof(SessionSnapshot))]
[JsonSerializable(typeof(Dictionary<string, string>))]
[JsonSerializable(typeof(List<ExtensionRecord>))]
[JsonSerializable(typeof(ReaderLook))]
[JsonSerializable(typeof(WebApp))]
[JsonSerializable(typeof(List<SiteMod>))]
[JsonSerializable(typeof(List<LinkRoute>))]
[JsonSerializable(typeof(Dictionary<string, SiteOptions>))]
public sealed partial class ModelJson : JsonSerializerContext;

/// <summary>What went wrong with one of Tuff's files, and when that's over.</summary>
public enum FileTrouble { Damaged, NotSaved, SavedAgain }

public static class JsonFile
{
    private static readonly Lock s_lock = new();
    /// <summary>Files that are there and couldn't be read or set aside: nothing may be saved over them.</summary>
    private static readonly HashSet<string> s_unread = [];
    private static readonly HashSet<string> s_unsaved = [];
    private static readonly List<(FileTrouble, string)> s_untold = [];
    private static Action<FileTrouble, string>? s_tell;

    /// <summary>Who hears of trouble with a file, by its path and on any thread. Files are read before there's anyone to tell, so that comes first.</summary>
    public static void Report(Action<FileTrouble, string>? to)
    {
        List<(FileTrouble, string)> untold;
        lock (s_lock) { s_tell = to; if (to is null) return; untold = [.. s_untold]; s_untold.Clear(); }
        foreach (var (trouble, path) in untold) to(trouble, path);
    }

    private static void Tell(FileTrouble trouble, string path)
    {
        Action<FileTrouble, string>? tell;
        lock (s_lock) { tell = s_tell; if (tell is null) s_untold.Add((trouble, path)); }
        tell?.Invoke(trouble, path);
    }

    /// <summary>Null when the file isn't there. A damaged one is set aside, so the next save can't overwrite it.</summary>
    public static T? Load<T>(string path, JsonTypeInfo<T> type) where T : class
    {
        if (Read(path) is not { } data) return null;
        try { return JsonSerializer.Deserialize(data, type); }
        catch (Exception e) when (e is JsonException or NotSupportedException or FormatException or InvalidOperationException or ArgumentException)
        {
            Damaged(path);
            return null;
        }
    }

    /// <summary>Another program (one that checks for viruses, or makes backups) may have the file for a moment.</summary>
    private static byte[]? Read(string path)
    {
        for (var tries = 0; ; tries++)
        {
            try { return File.ReadAllBytes(path); }
            catch (Exception e) when (e is FileNotFoundException or DirectoryNotFoundException) { return null; }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException) { if (tries < 5) { Thread.Sleep(50); continue; } }
            if (File.Exists(path)) Damaged(path);
            return null;
        }
    }

    private static void Damaged(string path)
    {
        if (!SetAside(path)) lock (s_lock) s_unread.Add(path);
        Tell(FileTrouble.Damaged, path);
    }

    private static bool SetAside(string path)
    {
        var name = $"{Path.GetFileNameWithoutExtension(path)}-unreadable-{DateTime.Now:yyyy-MM-dd-HHmmss}{Path.GetExtension(path)}";
        try { File.Move(path, Path.Combine(Path.GetDirectoryName(path)!, name), overwrite: true); return true; }
        catch (FileNotFoundException) { return true; }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { return false; }
    }

    /// <summary>Written beside the file first, then put in its place, so a crash leaves the old one or the new one.</summary>
    public static bool Save<T>(string path, T value, JsonTypeInfo<T> type) => Write(path, JsonSerializer.SerializeToUtf8Bytes(value, type));
    public static bool SaveText(string path, string text) => Write(path, System.Text.Encoding.UTF8.GetBytes(text));

    private static bool Write(string path, byte[] bytes)
    {
        bool saved = Put(path, bytes), isNews;
        lock (s_lock) isNews = saved ? s_unsaved.Remove(path) : s_unsaved.Add(path);
        // Once until it works again, however often it's tried.
        if (isNews) Tell(saved ? FileTrouble.SavedAgain : FileTrouble.NotSaved, path);
        return saved;
    }

    private static bool Put(string path, byte[] bytes)
    {
        bool isUnread;
        lock (s_lock) isUnread = s_unread.Contains(path);
        if (isUnread && !SetAside(path)) return false;
        if (isUnread) lock (s_lock) s_unread.Remove(path);
        for (var tries = 0; ; tries++)
        {
            try
            {
                Directory.CreateDirectory(Path.GetDirectoryName(path)!);
                var temporary = path + ".new";
                File.WriteAllBytes(temporary, bytes);
                File.Move(temporary, path, overwrite: true);
                return true;
            }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException) { if (tries >= 2) return false; }
            Thread.Sleep(20);
        }
    }
}
