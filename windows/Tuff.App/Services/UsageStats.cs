using System.Globalization;
using System.Text;
using System.Text.Json.Nodes;
using Tuff.Model;

namespace Tuff;

/// <summary>Anonymous usage counts, by the same rules as the Mac's Analytics: how many people open Tuff each day, on which version, channel and
/// Windows, which versions they update from and to, and how the main settings are set. Nothing about pages, searches or the person: no
/// addresses, no titles, no account, no hardware IDs. The only ID is a random one made here, which lets a day's opens count as one user;
/// turning the setting off stops sending and forgets it.
///
/// Only the installed app sends: never a Debug build, a build run from its folder, or one on test data.</summary>
public static class UsageStats
{
    /// <summary>The PostHog project the Mac's use too. It's a public, write-only key, made to be shipped in apps.</summary>
    private const string Key = "phc_r0npcFJURhQDqmuHut0uUifgFbigkTfH3j2NM7bGhFT", Host = "https://us.i.posthog.com/i/v0/e/";
    private static readonly string s_file = Path.Combine(Paths.Data, "usage.json");
    private static JsonObject s_kept = [];
    private static bool s_started;

    private static bool IsOn =>
#if DEBUG
        false;
#else
        s_started && App.Settings.Current.Privacy.ShareUsageStats && App.Updates.IsInstalled && !Is("TUFF_DATA_DIR") && !Is("TUFF_UPDATE_FEED");
    private static bool Is(string variable) => Environment.GetEnvironmentVariable(variable) is { Length: > 0 };
#endif

    private static string? Kept(string key) => s_kept[key]?.GetValue<string>();
    private static void Keep(string key, string? value) { if (value is null) s_kept.Remove(key); else s_kept[key] = value; JsonFile.SaveText(s_file, s_kept.ToJsonString()); }

    /// <summary>Sends the launch, and the update if this version is new. Not before the welcome card has been answered.</summary>
    public static void Start()
    {
        if (s_started || Setup.IsUnfinished) return;
        s_started = true;
        try { s_kept = File.Exists(s_file) ? JsonNode.Parse(File.ReadAllText(s_file)) as JsonObject ?? [] : []; }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or System.Text.Json.JsonException) { }
        // Kept whether or not sharing is on, so turning it on later doesn't report an update that didn't just happen.
        var last = Kept("lastVersion");
        if (last != Updates.Version) Keep("lastVersion", Updates.Version);
        if (last is not null && last != Updates.Version) Send("app_updated", new() { ["from_version"] = last, ["to_version"] = Updates.Version });
        Send("app_launched", Choices);
        Daily();
    }

    /// <summary>Whenever Tuff comes forward on a new day: a browser is often left open for weeks.</summary>
    public static void Daily()
    {
        var today = DateTime.UtcNow.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture);
        if (!IsOn || Kept("lastDay") == today) return;
        Keep("lastDay", today);
        Send("daily_active", Choices);
    }

    /// <summary>Forgets the random ID, so turning sharing back on later starts a new one.</summary>
    public static void Forget()
    {
        if (Kept("id") is null && Kept("lastDay") is null) return;
        s_kept.Remove("id");
        Keep("lastDay", null);
    }

    private static JsonObject Choices => UsageProperties.From(JsonNode.Parse(App.Settings.Export()) as JsonObject ?? []);

    private static void Send(string name, JsonObject properties)
    {
        if (!IsOn) return;
        if (Kept("id") is null) Keep("id", Guid.NewGuid().ToString().ToUpperInvariant());
        var version = Environment.OSVersion.Version;
        // The project is shared with the website and the Mac: these tell them apart. No person profiles, and no city or country looked up
        // from the connection's address.
        foreach (var (key, value) in new JsonObject
        {
            ["product"] = "tuff", ["$app_version"] = Updates.Version, ["channel"] = Updates.Version.Contains("nightly") ? "nightly" : "stable", ["update_channel"] = App.Updates.IsNightly ? "nightly" : "stable",
            ["auto_update"] = App.Updates.IsAutomatic, ["$os"] = "Windows", ["$os_version"] = $"{version.Major}.{version.Minor}.{version.Build}", ["$process_person_profile"] = false, ["$geoip_disable"] = true,
        }) if (!properties.ContainsKey(key)) properties[key] = value?.DeepClone();
        var body = new JsonObject { ["api_key"] = Key, ["event"] = name, ["distinct_id"] = Kept("id"), ["properties"] = properties, ["timestamp"] = DateTime.UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ", CultureInfo.InvariantCulture) }.ToJsonString();
        _ = Task.Run(async () =>
        {
            // No cookies, no cache, nothing kept between requests. A lost one isn't worth retrying.
            try
            {
                using var http = new HttpClient(new SocketsHttpHandler { UseCookies = false }) { Timeout = TimeSpan.FromSeconds(30) };
                using var _ = await http.PostAsync(Host, new StringContent(body, Encoding.UTF8, "application/json"));
            }
            catch (Exception e) when (e is HttpRequestException or TaskCanceledException) { }
        });
    }
}
