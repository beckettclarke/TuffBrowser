using System.Runtime.InteropServices.WindowsRuntime;
using System.Text.Json.Nodes;
using Microsoft.Web.WebView2.Core;
using Tuff.Model;
using Windows.Security.Cryptography.DataProtection;

namespace Tuff;

/// <summary>Cookies with no date to end on, which many sites sign in with. The browser forgets them when it closes, so with "Reopen tabs" on Tuff keeps them,
/// locked with the user's Windows account, and puts them back before a profile's first page loads. The Mac's Web/SessionCookies.swift.</summary>
public static class SessionCookies
{
    private static readonly string s_file = Path.Combine(Paths.Data, "session-cookies.sealed");
    private static readonly Dictionary<Guid, JsonArray> s_kept = [];
    private static readonly Dictionary<Guid, Task> s_restoring = [];
    /// <summary>The profiles that have theirs back. What the browser has in another isn't all there is.</summary>
    private static readonly HashSet<Guid> s_restored = [];
    private static Task s_loaded = Task.CompletedTask, s_saving = Task.CompletedTask;
    private static string _written = "";

    private static bool IsOn => App.Settings.Current.General.RestoreSession;

    public static void Start() => s_loaded = Load();

    private static async Task Load()
    {
        if (!IsOn) { Forget(); return; }
        try
        {
            if (!File.Exists(s_file)) return;
            var open = await new DataProtectionProvider().UnprotectAsync((await File.ReadAllBytesAsync(s_file)).AsBuffer());
            _written = System.Text.Encoding.UTF8.GetString(open.ToArray());
            foreach (var (id, list) in JsonNode.Parse(_written)!.AsObject()) if (Guid.TryParse(id, out var profile) && list is JsonArray cookies) s_kept.TryAdd(profile, (JsonArray)cookies.DeepClone());
        }
        // Copied from another PC, say, or cut short. The user signs in again.
        catch (Exception e) { Log.Write($"Session cookies can’t be opened: {e.Message}"); }
    }

    /// <summary>The browser process ended, and what it had in memory with it.</summary>
    public static void Reset() { s_restoring.Clear(); s_restored.Clear(); }

    /// <summary>Before a profile's first page asks for anything. One that takes long doesn't hold the page up.</summary>
    public static Task Restore(CoreWebView2 core, Profile profile)
    {
        if (profile.IsPrivate || s_restored.Contains(profile.Id)) return Task.CompletedTask;
        if (!s_restoring.TryGetValue(profile.Id, out var task) || task.IsCompleted) s_restoring[profile.Id] = task = Put(core, profile.Id);
        return Task.WhenAny(task, Task.Delay(3000));
    }

    private static async Task Put(CoreWebView2 core, Guid profile)
    {
        try
        {
            await s_loaded;
            if (s_kept.TryGetValue(profile, out var kept) && kept.Count > 0)
            {
                // A newer one that's there already stays.
                static (string?, string?, string?, string?) Key(JsonNode? c) => ((string?)c?["name"], (string?)c?["domain"] ?? new Uri((string)c!["url"]!).Host, (string?)c?["path"], c?["partitionKey"]?.ToJsonString());
                var there = (await All(core)).Select(Key).ToHashSet();
                var missing = kept.Where(c => !there.Contains(Key(c))).ToList();
                try { await Set(core, missing); }
                catch (Exception)
                {
                    // One the browser won't have keeps it from taking any.
                    foreach (var cookie in missing) try { await Set(core, [cookie]); } catch (Exception) { }
                    await All(core);
                }
                Log.Write($"Session cookies: {missing.Count} put back");
            }
            s_restored.Add(profile);
        }
        // Its web view closed meanwhile. The next one tries again.
        catch (Exception e) { Log.Write($"Session cookies weren’t put back: {e.Message}"); }
    }

    private static Task Set(CoreWebView2 core, IEnumerable<JsonNode?> cookies) =>
        Engine.Devtools(core, "Network.setCookies", new JsonObject { ["cookies"] = new JsonArray([.. cookies.Select(c => c!.DeepClone())]) }.ToJsonString());

    private static async Task<List<JsonObject>> All(CoreWebView2 core) => [.. JsonNode.Parse(await Engine.Devtools(core, "Storage.getCookies"))!["cookies"]!.AsArray().OfType<JsonObject>()];

    /// <summary>One as `Network.setCookies` takes it. An address in place of a domain keeps it to that host alone.</summary>
    private static JsonObject Kept(JsonObject cookie)
    {
        var (domain, path) = ((string)cookie["domain"]!, (string)cookie["path"]!);
        var isSecure = (bool)cookie["secure"]! || (string?)cookie["sourceScheme"] == "Secure";
        var kept = new JsonObject { ["url"] = $"{(isSecure ? "https" : "http")}://{domain.TrimStart('.')}{path}" };
        foreach (var name in new[] { "name", "value", "path", "secure", "httpOnly", "sameSite", "priority", "sourceScheme", "sourcePort", "partitionKey" }) if (cookie[name] is { } value) kept[name] = value.DeepClone();
        if (domain.StartsWith('.')) kept["domain"] = domain;
        return kept;
    }

    /// <summary>What a profile has now, for the next `Save`.</summary>
    public static async Task Keep(CoreWebView2 core, Profile profile)
    {
        if (IsOn && !profile.IsPrivate && s_restored.Contains(profile.Id)) s_kept[profile.Id] = [.. (await All(core)).Where(c => (bool?)c["session"] == true).Select(Kept)];
    }

    /// <summary>Once a minute, and before the last window closes. Doesn't take longer than two seconds.</summary>
    public static Task Save()
    {
        if (s_saving.IsCompleted) s_saving = Write();
        return Task.WhenAny(s_saving, Task.Delay(2000));
    }

    private static async Task Write()
    {
        try
        {
            await s_loaded;
            if (!IsOn) { Forget(); return; }
            // An installed app has a profile of its own, which only its window knows.
            foreach (var profile in App.MainBrowser.Profiles.Concat(App.Windows.Where(w => w.WebApp is not null).Select(w => w.Browser.CurrentProfile)).ToList())
                if ((App.Pages.FirstOrDefault(p => p.Core is not null && p.Profile.Id == profile.Id)?.Core ?? App.Shield.CoreOf(profile)) is { } core)
                    try { await Keep(core, profile); }
                    catch (Exception e) { Log.Write($"Session cookies of a profile couldn’t be read: {e.Message}"); }  // They stay as they were last.
            var others = s_kept.Keys.Where(id => App.MainBrowser.Profiles.All(p => p.Id != id)).ToList();
            if (others.Count > 0) foreach (var gone in others.Except(WebApps.Installed().Select(a => a.Id))) s_kept.Remove(gone);
            var text = new JsonObject(s_kept.Where(k => k.Value.Count > 0).Select(k => KeyValuePair.Create(k.Key.ToString(), (JsonNode?)k.Value.DeepClone()))).ToJsonString();
            if (text == _written) return;
            var locked = await new DataProtectionProvider("LOCAL=user").ProtectAsync(System.Text.Encoding.UTF8.GetBytes(text).AsBuffer());
            await File.WriteAllBytesAsync(s_file + ".new", locked.ToArray());
            File.Move(s_file + ".new", s_file, overwrite: true);
            _written = text;
        }
        catch (Exception e) { Log.Write($"Session cookies couldn’t be saved: {e.Message}"); }
    }

    private static void Forget()
    {
        s_kept.Clear();
        _written = "";
        try { File.Delete(s_file); } catch (Exception e) when (e is IOException or UnauthorizedAccessException) { Log.Write($"Session cookies: {e.Message}"); }
    }
}
