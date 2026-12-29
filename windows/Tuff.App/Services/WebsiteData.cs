using System.Text;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;
using Microsoft.Web.WebView2.Core;
using Tuff.Model;

namespace Tuff;

/// <summary>Cookies and site storage in every profile, by site: what there is, and removing one site's, what changed lately, or all of it.
/// The Mac's is Web/WebsiteData.swift.</summary>
public static partial class WebsiteData
{
    public sealed record Site(string Name, string[] Kinds);

    /// <summary>"The Last Hour" and the rest, and when each began.</summary>
    public static (string Label, DateTimeOffset Since)[] Ranges =>
    [
        ("The Last Hour", DateTimeOffset.Now.AddHours(-1)), ("Today", new DateTimeOffset(DateTime.Today)), ("The Last 7 Days", DateTimeOffset.Now.AddDays(-7)), ("The Last 4 Weeks", DateTimeOffset.Now.AddDays(-28)),
    ];

    private const CoreWebView2BrowsingDataKinds Everything = CoreWebView2BrowsingDataKinds.AllSite | CoreWebView2BrowsingDataKinds.DiskCache;

    /// <summary>Does something with each profile, through a web view of its own: a profile can't be reached without one.</summary>
    private static Task Each(Func<CoreWebView2, Task> work) => Each((core, _) => work(core));
    public static async Task Each(Func<CoreWebView2, Profile, Task> work)
    {
        if (App.Windows.FirstOrDefault() is not { } window) return;
        var environment = await App.Engine.Environment;
        foreach (var profile in App.MainBrowser.Profiles.ToList())
        {
            try
            {
                await using var view = await HiddenView.Open(window, environment, Engine.Options(environment, profile));
                // What it's signed in with may still be waiting for its first page.
                await SessionCookies.Restore(view.Core, profile);
                await work(view.Core, profile);
                await SessionCookies.Keep(view.Core, profile);
            }
            catch (Exception e) { Log.Write($"Website data: {e.Message}"); }
        }
        await SessionCookies.Save();
    }

    public static Task RemoveAll() => Each(core => core.Profile.ClearBrowsingDataAsync(Everything).AsTask());
    /// <summary>What was stored or changed since then.</summary>
    public static Task Remove(DateTimeOffset since) => Each(core => core.Profile.ClearBrowsingDataAsync(Everything, since.LocalDateTime, DateTime.Now).AsTask());
    public static Task EmptyCache() => Each(core => core.Profile.ClearBrowsingDataAsync(CoreWebView2BrowsingDataKinds.DiskCache | CoreWebView2BrowsingDataKinds.CacheStorage).AsTask());

    // By site

    /// <summary>The hosts that keep something in a profile, and what.</summary>
    private static async Task<List<(string Host, string Kind, string? Origin)>> Hosts(CoreWebView2 core)
    {
        List<(string, string, string?)> found = [];
        foreach (var cookie in await core.CookieManager.GetCookiesAsync("")) found.Add((cookie.Domain.TrimStart('.').ToLowerInvariant(), "Cookies", null));
        var folder = core.Profile.ProfilePath;
        await Task.Run(() =>
        {
            void Add(string scheme, string host, string port, string kind) =>
                found.Add((host.ToLowerInvariant(), kind, $"{scheme}://{host}{(port is "" or "0" ? "" : ":" + port)}"));
            // Chromium has no list to ask for. Databases are a folder for each origin; storage is one database, with each origin's name in it.
            foreach (var path in Folders(Path.Combine(folder, "IndexedDB")))
                if (DatabaseName().Match(Path.GetFileName(path)) is { Success: true } m) Add(m.Groups[1].Value, m.Groups[2].Value, m.Groups[3].Value, "Databases");
            foreach (var (place, kind) in new[] { (@"Local Storage\leveldb", "Site storage"), (@"Service Worker\Database", "Offline data") })
                foreach (var text in Texts(Path.Combine(folder, place)))
                    foreach (Match m in OriginName().Matches(text)) Add(m.Groups[1].Value, m.Groups[2].Value, m.Groups[3].Value, kind);
        });
        return found;
    }

    private static IEnumerable<string> Folders(string path) { try { return Directory.GetDirectories(path); } catch (IOException) { return []; } }

    private static IEnumerable<string> Texts(string folder)
    {
        foreach (var file in Directory.Exists(folder) ? Directory.GetFiles(folder) : [])
        {
            if (Path.GetExtension(file) is not (".log" or ".ldb")) continue;
            string text;
            try
            {
                using var stream = new FileStream(file, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
                using var reader = new StreamReader(stream, Encoding.Latin1);
                text = reader.ReadToEnd();
            }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException) { continue; }  // The browser is changing it.
            yield return text;
        }
    }

    [GeneratedRegex(@"^(https?)_(.+)_(\d+)\.indexeddb")] private static partial Regex DatabaseName();
    // Of a whole host only, with an ending: a name cut short by the database's packing would be another site's.
    [GeneratedRegex(@"(?:META:|_|REG:|INITDATA_UNIQUE_ORIGIN:)(https?)://([a-z0-9.-]+\.[a-z]{2,}|localhost|\d+\.\d+\.\d+\.\d+)(?::(\d+))?(?=[/\x00\x01^]|$)")] private static partial Regex OriginName();

    private static async Task<Dictionary<string, string>> Names(IEnumerable<string> hosts)
    {
        var all = hosts.Distinct().ToList();
        var answer = await App.Core.Try("sites.names", new() { ["hosts"] = new JsonArray([.. all.Select(h => (JsonNode)h)]) }) as JsonObject;
        return all.ToDictionary(h => h, h => answer?[h]?.GetValue<string>() ?? h);
    }

    /// <summary>Every site with data in any profile, by name.</summary>
    public static async Task<List<Site>> Sites()
    {
        List<(string Host, string Kind, string? Origin)> all = [];
        await Each(async core => all.AddRange(await Hosts(core)));
        var names = await Names(all.Select(f => f.Host));
        return [.. all.GroupBy(f => names[f.Host]).Select(g => new Site(g.Key, [.. g.Select(f => f.Kind).Distinct().Order()])).OrderBy(s => s.Name, StringComparer.Ordinal)];
    }

    /// <summary>One site's cookies and storage, from every profile.</summary>
    public static Task Remove(string site) => Each(async core =>
    {
        var hosts = await Hosts(core);
        var names = await Names(hosts.Select(f => f.Host));
        foreach (var cookie in await core.CookieManager.GetCookiesAsync(""))
            if (names.GetValueOrDefault(cookie.Domain.TrimStart('.').ToLowerInvariant()) == site) core.CookieManager.DeleteCookie(cookie);
        var mine = hosts.Where(f => names[f.Host] == site).ToList();
        // A host known only by its cookies may keep storage that wasn't found.
        var origins = mine.Select(f => f.Origin).OfType<string>().Concat(mine.Select(f => f.Host).Append(site).Concat(System.Net.IPAddress.TryParse(site, out _) ? [] : ["www." + site]).SelectMany(h => new[] { "https://" + h, "http://" + h })).Distinct();
        foreach (var origin in origins) await Engine.Devtools(core, "Storage.clearDataForOrigin", new JsonObject { ["origin"] = origin, ["storageTypes"] = "all" }.ToJsonString());
    });

    /// <summary>The site a page's data is filed under.</summary>
    public static async Task<string?> SiteOf(string? url) => Addresses.Host(url) is { } host ? (await Names([host]))[host] : null;
}
