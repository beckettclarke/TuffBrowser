using System.IO.Compression;
using System.Net.Http.Headers;
using System.Text.Json;
using System.Text.Json.Nodes;
using Microsoft.UI.Xaml.Controls;
using Microsoft.Web.WebView2.Core;
using Tuff.Model;

namespace Tuff;

/// <summary>Ad and tracker blocking: uBlock Origin Lite, whose scriptlets and hiding rules the Mac app uses too. It's fetched from
/// its own releases as it is, added to every profile, and told what Tuff's settings say through a page of its own.
/// Chromium blocks the requests itself, so nothing here runs for each one.</summary>
public sealed partial class Blocker
{
    private const string Latest = "https://api.github.com/repos/uBlockOrigin/uBOL-home/releases/latest";
    private static readonly TimeSpan s_refresh = TimeSpan.FromHours(12);

    private static string Root => Path.Combine(Paths.Data, "Extensions");
    private static string Folder => Path.Combine(Root, "ublock-lite");
    /// <summary>A newer one, for the next start: Chromium reads the files of the one in use.</summary>
    private static string Next => Path.Combine(Root, "ublock-lite.next");
    private static string Manifest(string folder) => Path.Combine(folder, "manifest.json");

    private readonly HttpClient _http = new() { Timeout = TimeSpan.FromMinutes(2) };
    private readonly Dictionary<string, Task> _profiles = [];
    private readonly Dictionary<string, string> _versions;
    private readonly string _versionsFile = Path.Combine(Paths.Data, "blocker.json");
    private string _applied = "";
    private bool _fetching;
    private DateTime _tried;

    public bool IsReady { get; private set; }
    public string? Version { get; private set; }

    /// <summary>Tuff's names for the regional lists (they sync and are in backups) and uBlock Origin Lite's.</summary>
    public static readonly (string Id, string Name, string List)[] Regions =
    [
        ("de", "German", "deu-0"), ("fr", "French", "fra-0"), ("es", "Spanish", "spa-0"), ("es-pt", "Spanish and Portuguese", "spa-1"), ("it", "Italian", "ita-0"), ("nl", "Dutch", "nld-0"),
        ("pl", "Polish", "pol-0"), ("cs", "Czech and Slovak", "cze-0"), ("nordic", "Norwegian, Danish and Icelandic", "nor-0"), ("sv", "Swedish", "swe-1"), ("ru", "Russian", "rus-0"),
        ("uk", "Ukrainian", "ukr-0"), ("tr", "Turkish", "tur-0"), ("zh", "Chinese", "chn-0"), ("ja", "Japanese", "jpn-1"), ("ko", "Korean", "kor-1"),
    ];

    public Blocker()
    {
        _versions = JsonFile.Load(_versionsFile, ModelJson.Default.DictionaryStringString) ?? [];
        // GitHub turns away requests that don't say what they are.
        _http.DefaultRequestHeaders.UserAgent.Add(new ProductInfoHeaderValue("Tuff", null));
    }

    /// <summary>Before the browser starts, while nothing has the files open.</summary>
    public void Start()
    {
        try
        {
            if (File.Exists(Manifest(Next)))
            {
                if (Directory.Exists(Folder)) Directory.Delete(Folder, true);
                Directory.Move(Next, Folder);
            }
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { Log.Write($"Blocker: {e.Message}"); }
        AddCount(Folder);
        ReadVersion();
        _applied = Wanted();
        App.Settings.Changed += SettingsChanged;
        _ = Refresh();
    }

    /// <summary>Chromium counts what was blocked in each tab, and only tells the extension that did it. A line added to the blocker's own script passes
    /// it on to Tuff's (Shield/app.js), when the page menu asks.</summary>
    private static void AddCount(string folder)
    {
        try
        {
            if (!File.Exists(Manifest(folder)) || JsonNode.Parse(File.ReadAllText(Manifest(folder))) is not JsonObject manifest || manifest["permissions"] is not JsonArray permissions) return;
            const string permission = "declarativeNetRequestFeedback";
            if (permissions.Any(p => p?.GetValue<string>() == permission) || manifest["background"]?["service_worker"]?.GetValue<string>() is not { } script) return;
            var file = Path.Combine(folder, script.TrimStart('/').Replace('/', '\\'));
            File.WriteAllText(file, $$"""
                chrome.runtime.onMessageExternal.addListener((message, sender, reply) => {
                    if (sender.id !== '{{Shield.Id}}' || message?.what !== 'blocked count') return;
                    chrome.declarativeNetRequest.setExtensionActionOptions({ displayActionCountAsBadgeText: true })
                        .then(() => chrome.action.getBadgeText({ tabId: message.tab })).then(reply, () => reply(''));
                    return true;
                });

                """ + File.ReadAllText(file));
            permissions.Add(permission);
            File.WriteAllText(Manifest(folder), manifest.ToJsonString());
        }
        catch (Exception e) when (e is IOException or JsonException or InvalidOperationException or UnauthorizedAccessException) { Log.Write($"Blocker: {e.Message}"); }
    }

    /// <summary>How many requests it stopped on a page.</summary>
    public async Task<int> Count(Page page)
    {
        if (!IsReady || page.Core is not { } core || Find(await core.Profile.GetBrowserExtensionsAsync()) is not { IsEnabled: true } extension) return 0;
        return await App.Shield.Ask(page, "blocked", new() { ["blocker"] = extension.Id }) is JsonValue value && value.TryGetValue<string>(out var text) && int.TryParse(text, out var count) ? count : 0;
    }

    /// <summary>The blocker's files with Tuff's line in them: a profile that had them without gets them anew.</summary>
    private string Stamp => Version + " counted";

    private void ReadVersion()
    {
        try { Version = JsonNode.Parse(File.ReadAllText(Manifest(Folder)))?["version"]?.GetValue<string>(); }
        catch (Exception e) when (e is IOException or JsonException) { Version = null; }
        IsReady = Version is not null;
    }

    /// <summary>The first download failed, as when the PC wasn't online yet, and nothing is blocked till there is one.</summary>
    public void TryAgain() { if (!IsReady && DateTime.UtcNow - _tried > TimeSpan.FromMinutes(5)) _ = Refresh(); }

    /// <summary>Gets a newer release if there is one. The first ever goes to work at once; later ones wait for the next start.</summary>
    public async Task Refresh(bool force = false)
    {
        if (_fetching || !App.Settings.Current.Privacy.BlockAds) return;
        if (!force && IsReady && DateTime.UtcNow - Directory.GetLastWriteTimeUtc(Folder) < s_refresh) return;
        _fetching = true;
        _tried = DateTime.UtcNow;
        try
        {
            var release = JsonNode.Parse(await _http.GetStringAsync(Latest));
            var tag = release?["tag_name"]?.GetValue<string>();
            var asset = release?["assets"]?.AsArray().FirstOrDefault(a => a?["name"]?.GetValue<string>().EndsWith(".chromium.zip") == true)?["browser_download_url"]?.GetValue<string>();
            if (tag is null || asset is null) return;
            if (tag == Version) { Directory.SetLastWriteTimeUtc(Folder, DateTime.UtcNow); return; }
            var file = Path.Combine(Root, "ublock-lite.zip");
            Directory.CreateDirectory(Root);
            await using (var to = File.Create(file))
            await using (var from = await _http.GetStreamAsync(asset)) await from.CopyToAsync(to);
            var unpacked = Path.Combine(Root, "ublock-lite.unpacking");
            await Task.Run(() =>
            {
                if (Directory.Exists(unpacked)) Directory.Delete(unpacked, true);
                ZipFile.ExtractToDirectory(file, unpacked);
                File.Delete(file);
                if (!File.Exists(Manifest(unpacked))) throw new IOException("the download isn’t an extension");
                var place = IsReady ? Next : Folder;
                if (Directory.Exists(place)) Directory.Delete(place, true);
                Directory.Move(unpacked, place);
            });
            Log.Write($"Blocker: got {tag}");
            AddCount(Folder);
            if (IsReady) { Directory.SetLastWriteTimeUtc(Folder, DateTime.UtcNow); return; }
            ReadVersion();
            _profiles.Clear();
            // Pages opened in the meantime are blocked from their next load.
            foreach (var page in App.Pages.Where(p => p is { Core: not null, IsInternal: false }).DistinctBy(p => p.Core!.Profile.ProfileName).ToList()) _ = Prepare(page);
        }
        catch (Exception e) when (e is HttpRequestException or TaskCanceledException or IOException or JsonException or InvalidDataException or UnauthorizedAccessException) { Log.Write($"Blocker: couldn’t update: {e.Message}"); }
        finally { _fetching = false; }
    }

    /// <summary>Makes sure the blocker is in the page's profile, before its first page loads. A blocker that won't load doesn't keep
    /// the page from opening for long.</summary>
    public Task Prepare(Page page)
    {
        if (!IsReady || page.Core is not { } core) return Task.CompletedTask;
        var name = core.Profile.ProfileName + (core.Profile.IsInPrivateModeEnabled ? " private" : "");
        if (!_profiles.TryGetValue(name, out var task)) _profiles[name] = task = Add(core, name, page.Window);
        return task.IsCompleted ? task : Task.WhenAny(task, Task.Delay(4000));
    }

    /// <summary>What the browser calls it, once it's been seen.</summary>
    public string? ExtensionId { get; private set; }

    private static CoreWebView2BrowserExtension? Find(IEnumerable<CoreWebView2BrowserExtension> extensions) => extensions.FirstOrDefault(e => e.Name.StartsWith("uBlock Origin Lite", StringComparison.Ordinal) || e.Name.StartsWith("uBO Lite", StringComparison.Ordinal));

    private async Task Add(CoreWebView2 core, string name, MainWindow window)
    {
        try
        {
            var blocks = App.Settings.Current.Privacy.BlockAds;
            var extension = Find(await core.Profile.GetBrowserExtensionsAsync());
            ExtensionId = extension?.Id ?? ExtensionId;
            if (extension is not null && _versions.GetValueOrDefault(name) != Stamp) { await extension.RemoveAsync(); extension = null; }
            var isNew = extension is null;
            if (extension is null)
            {
                if (!blocks) return;
                extension = await core.Profile.AddBrowserExtensionAsync(Folder);
                (_versions[name], ExtensionId) = (Stamp, extension.Id);
                JsonFile.Save(_versionsFile, _versions, ModelJson.Default.DictionaryStringString);
            }
            if (extension.IsEnabled != blocks) await extension.EnableAsync(blocks);
            Log.Write($"Blocker: {extension.Name} {Version} in {name}, {(blocks ? "on" : "off")}{(isNew ? ", new" : "")}");
            if (!blocks) return;
            var key = name + " settings";
            // It remembers what it was told.
            if (!isNew && _versions.GetValueOrDefault(key) == Wanted()) return;
            if (await Tell(core.Environment, core.Profile, extension.Id, window))
            {
                _versions[key] = Wanted();
                JsonFile.Save(_versionsFile, _versions, ModelJson.Default.DictionaryStringString);
            }
        }
        catch (Exception e) { Log.Write($"Blocker: couldn’t load it in {name}: {e.Message}"); }
    }

    private void SettingsChanged()
    {
        if (_applied == Wanted()) return;
        _applied = Wanted();
        _profiles.Clear();
        if (!IsReady) { _ = Refresh(); return; }
        foreach (var page in App.Pages.Where(p => p is { Core: not null, IsInternal: false }).DistinctBy(p => (p.Core!.Profile.ProfileName, p.Core.Profile.IsInPrivateModeEnabled)).ToList()) _ = Prepare(page);
    }

    // What it's told

    private static string Wanted()
    {
        var privacy = App.Settings.Current.Privacy;
        return new JsonObject
        {
            ["on"] = privacy.BlockAds,
            ["allowed"] = new JsonArray([.. privacy.AdBlockAllowlist.Order().Select(h => (JsonNode)h)]),
            ["lists"] = new JsonArray([.. Regions.Where(r => privacy.RegionalFilterLists.Contains(r.Id)).Select(r => (JsonNode)r.List), .. App.Settings.Current.Mods.HideCookieBanners ? [(JsonNode)"annoyances-cookies"] : Array.Empty<JsonNode>()]),
            ["mine"] = MyRules,
            // Rules that hide an element are told apart too: from the text, the blocker only takes them where extensions may run
            // scripts of the user's, which WebView2 has no switch for.
            ["hidden"] = new JsonArray([.. MyRules.Split('\n').Select(line => HidingRule().Match(line.Trim())).Where(m => m.Success).DistinctBy(m => m.Value)
                .GroupBy(m => m.Groups[1].Value).Select(site => (JsonNode)new JsonArray(site.Key, new JsonArray([.. site.Select(m => (JsonNode)m.Groups[2].Value)])))]),
        }.ToJsonString();
    }

    /// <summary>site##selector, with a selector of CSS's own.</summary>
    [System.Text.RegularExpressions.GeneratedRegex(@"^([a-z0-9-]+(?:\.[a-z0-9-]+)+)##(?![+^])((?!.*:(?:has-text|upward|xpath|style|remove|matches-|min-text|others|watch-attr)).+)$")]
    private static partial System.Text.RegularExpressions.Regex HidingRule();

    private static string RulesFile => Path.Combine(Paths.Data, "my-filters.txt");
    /// <summary>The user's own rules (Settings → Privacy).</summary>
    public static string MyRules
    {
        get { try { return File.Exists(RulesFile) ? File.ReadAllText(RulesFile) : ""; } catch (IOException) { return ""; } }
    }

    public void SetMyRules(string text)
    {
        JsonFile.SaveText(RulesFile, text);
        SettingsChanged();
    }

    /// <summary>Tells the blocker through an empty page of its own, in a web view nobody sees.</summary>
    private static async Task<bool> Tell(CoreWebView2Environment environment, CoreWebView2Profile profile, string id, MainWindow window)
    {
        var options = environment.CreateCoreWebView2ControllerOptions();
        (options.ProfileName, options.IsInPrivateModeEnabled) = (profile.ProfileName, profile.IsInPrivateModeEnabled);
        await using var view = await HiddenView.Open(window, environment, options);
        if (!await view.Go($"chrome-extension://{id}/web_accessible_resources/noop.html")) { Log.Write("Blocker: its page didn’t open"); return false; }
        var result = await view.Ask($$"""
            (async want => {
                const say = message => chrome.runtime.sendMessage(message);
                const { rulesets } = await say({ what: 'getDefaultConfig' });
                await say({ what: 'setAutoReload', state: false });
                await say({ what: 'setShowBlockedCount', state: false });
                await say({ what: 'setStrictBlockMode', state: false });
                await say({ what: 'setFilteringModeDetails', modes: { none: want.allowed, basic: [], optimal: [], complete: ['all-urls'] } });
                const lists = [...new Set([...rulesets, ...want.lists])], now = await say({ what: 'getEnabledRulesets' });
                if (lists.length !== now.length || lists.some(id => !now.includes(id))) await say({ what: 'applyRulesets', enabledRulesets: lists });
                const mine = await say({ what: 'getSandboxFilters' }) ?? '';
                if (mine !== want.mine) await say({ what: 'setSandboxFilters', text: want.mine });
                const before = new Map(await say({ what: 'getAllCustomFilters' }) ?? []), hidden = new Map(want.hidden);
                for (const [hostname, selectors] of before) {
                    const gone = selectors.filter(s => !hidden.get(hostname)?.includes(s));
                    if (gone.length) await say({ what: 'removeCustomFilters', hostname, selectors: gone });
                }
                if (hidden.size) await say({ what: 'addManyCustomFilters', entries: want.hidden });
                const modes = await say({ what: 'getFilteringModeDetails' });
                return { lists: await say({ what: 'getEnabledRulesets' }), broad: await say({ what: 'hasBroadHostPermissions' }), modes };
            })({{Wanted()}})
            """);
        Log.Write($"Blocker: {result?.ToJsonString() ?? "didn’t answer"}");
        return result is not null;
    }
}

/// <summary>A web view nobody sees, for asking an extension's own page something.</summary>
public sealed class HiddenView : IAsyncDisposable
{
    private readonly WebView2 _view = new() { Width = 8, Height = 8, Opacity = 0, IsHitTestVisible = false, IsTabStop = false };
    private readonly MainWindow _window;
    public CoreWebView2 Core => _view.CoreWebView2;

    private HiddenView(MainWindow window) => _window = window;

    public static async Task<HiddenView> Open(MainWindow window, CoreWebView2Environment environment, CoreWebView2ControllerOptions options)
    {
        var hidden = new HiddenView(window);
        window.Backstage.Children.Add(hidden._view);
        try { await hidden._view.EnsureCoreWebView2Async(environment, options); }
        catch (Exception) { await hidden.DisposeAsync(); throw; }
        return hidden;
    }

    public async Task<bool> Go(string url)
    {
        // Asynchronously, or what comes next would run inside the event, and may close the view.
        var done = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        void Completed(CoreWebView2 sender, CoreWebView2NavigationCompletedEventArgs e) => done.TrySetResult(e.IsSuccess);
        var core = Core;
        core.NavigationCompleted += Completed;
        core.Navigate(url);
        await Task.WhenAny(done.Task, Task.Delay(10_000));
        try { core.NavigationCompleted -= Completed; } catch (Exception e) when (e is InvalidOperationException or System.Runtime.InteropServices.COMException) { }  // It closed meanwhile.
        return done.Task is { IsCompletedSuccessfully: true, Result: true };
    }

    /// <summary>What a script's promise comes to.</summary>
    public async Task<JsonNode?> Ask(string script, TimeSpan? limit = null)
    {
        var answer = Engine.Devtools(Core, "Runtime.evaluate", new JsonObject { ["expression"] = script, ["awaitPromise"] = true, ["returnByValue"] = true }.ToJsonString());
        if (await Task.WhenAny(answer, Task.Delay(limit ?? TimeSpan.FromSeconds(30))) != answer) return null;
        var result = JsonNode.Parse(await answer);
        if (result?["exceptionDetails"] is { } error) { Log.Write($"Hidden page: {error.ToJsonString()}"); return null; }
        return result?["result"]?["value"];
    }

    public async ValueTask DisposeAsync()
    {
        // What it was last asked, such as for its cookies, may have been answered just now, with this running inside the answer.
        // WebView2 crashes if the view is closed there (`Engine.Devtools`), so let it finish first.
        await Task.Yield();
        try { _window.Backstage.Children.Remove(_view); } catch (Exception e) { Log.Write($"Hidden page: {e.Message}"); }  // Its window closed meanwhile.
        try { _view.Close(); } catch (Exception e) { Log.Write($"Hidden page: {e.Message}"); }
    }
}
