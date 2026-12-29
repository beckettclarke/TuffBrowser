using Tuff.Model;

namespace Tuff;

/// <summary>Where extensions run and what they may do. The browser takes that from the manifest alone, so a change is a new manifest and the
/// extension starting again (`ExtensionLayer.Limit`).</summary>
public sealed partial class Extensions
{
    // Profiles and spaces

    /// <summary>The links that still name a profile or space. None: it runs everywhere.</summary>
    public static HashSet<Guid> Links(ExtensionRecord record)
    {
        if (record.LinkedTo is not { Count: > 0 } links || App.MainBrowser is not { } browser) return [];
        return [.. links.Intersect(browser.Profiles.Select(p => p.Id).Concat(browser.Spaces.Select(s => s.Id)))];
    }

    private static bool IsLinked(ExtensionRecord record, Browser browser) =>
        browser.IsPrivate || Links(record) is var links && (links.Count == 0 || links.Contains(browser.CurrentSpace.Id) || links.Contains(browser.CurrentProfile.Id));

    /// <summary>The ones a window has.</summary>
    public IEnumerable<ExtensionRecord> Running(Browser browser) => _records.Where(r => r.Enabled && (!browser.IsPrivate || r.AllowIncognito == true) && IsLinked(r, browser));

    /// <summary>Whether it's on in a profile now. One linked to a space is while a window shows that.</summary>
    private static bool Runs(ExtensionRecord record, string profile)
    {
        if (!record.Enabled || App.IsPaused) return false;
        if (profile.EndsWith(" private", StringComparison.Ordinal)) return record.AllowIncognito == true;
        var links = Links(record);
        return links.Count == 0 || links.Any(l => l.ToString("N") == profile) || App.Windows.Any(w => !w.Browser.IsPrivate && ExtensionHost.ProfileName(w.Browser) == profile && links.Contains(w.Browser.CurrentSpace.Id));
    }

    public async Task SetLinks(ExtensionRecord record, IEnumerable<Guid>? links)
    {
        record.LinkedTo = links?.ToList() is { Count: > 0 } some ? some : null;
        Save();
        await LoadAll();
    }

    public Task ToggleLink(ExtensionRecord record, Guid to)
    {
        var links = Links(record);
        if (!links.Remove(to)) links.Add(to);
        return SetLinks(record, links);
    }

    private string _shown = "";
    private int _turn;

    /// <summary>A window may show another space: linked extensions come and go with it, once it's stayed a moment.</summary>
    public async void Look()
    {
        if (_clicked.Count > 0)
            foreach (var tab in _clicked.Values.SelectMany(c => c.Keys).Distinct().Where(t => !App.Windows.Any(w => w.Browser.AllTabs.Contains(t))).ToList()) Left(tab, isGone: true);
        if (!_records.Any(r => r.LinkedTo is { Count: > 0 })) return;
        var shown = string.Join(" ", App.Windows.Select(w => w.Browser.CurrentSpace.Id));
        if (shown == _shown) return;
        var isFirst = _shown.Length == 0;
        _shown = shown;
        if (isFirst) return;
        var turn = ++_turn;
        await Task.Delay(600);
        if (turn != _turn) return;
        await LoadAll();
        Changed?.Invoke();
    }

    // Starting one again

    /// <summary>Something of it is open that starting it again would close.</summary>
    private static bool IsInUse(ExtensionRecord record) =>
        ExtensionPopup.IsOpen(record) || App.Windows.Any(w => w.Panel.Record == record) || App.Pages.Any(p => p.Core?.Source.StartsWith($"chrome-extension://{record.Id}/", StringComparison.Ordinal) == true);

    /// <summary>Starts it again from its folder, in every open profile. What it saved stays.</summary>
    public async Task Restart(ExtensionRecord record)
    {
        App.ExtensionHost.Restarted(record.Id);
        var root = $"chrome-extension://{record.Id}/";
        foreach (var page in Open())
        {
            var (core, name) = (page.Core!, Name(page.Core!));
            try
            {
                var wanted = Runs(record, name);
                var isThere = (await core.Profile.GetBrowserExtensionsAsync()).Any(e => e.Id == record.Id);
                if (!isThere && !wanted) continue;
                // The browser sends its pages away. They come back.
                var pages = App.Pages.Where(p => p.Core is { } c && Name(c) == name && c.Source.StartsWith(root, StringComparison.Ordinal)).Select(p => (Page: p, p.Core!.Source)).ToList();
                CloseBackground((name, record.Id));
                var extension = await core.Profile.AddBrowserExtensionAsync(Folder(record.Id));
                if (extension.IsEnabled != wanted) await extension.EnableAsync(wanted);
                if (!wanted) continue;
                await OpenBackground(record, name, page.Window);
                foreach (var (its, url) in pages) its.Core?.Navigate(url);
            }
            catch (Exception e) { Log.Write($"Extensions: {record.Name} didn’t start again in {name}: {e.Message}"); }
        }
        foreach (var window in App.Windows) if (window.Panel.Record == record) window.Panel.Restart();
        Changed?.Invoke();
    }

    /// <summary>Puts the version that waits in place of the one that runs. False if the browser has its files open: then it's for the next start.</summary>
    private async Task<bool> Swap(ExtensionRecord record)
    {
        var (folder, old) = (Folder(record.Id), Folder(record.Id) + ".old");
        try
        {
            if (Directory.Exists(old)) Directory.Delete(old, true);
            Directory.Move(folder, old);
            try { Directory.Move(Next(record.Id), folder); }
            catch { Directory.Move(old, folder); throw; }
            _manifests.Remove(record.Id);
            Describe(record, ManifestOf(record));
            ExtensionLayer.Limit(folder, record, Granted(record));
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { Log.Write($"Extensions: {record.Name} waits for the next start: {e.Message}"); return false; }
        Save();
        await Restart(record);
        try { await Task.Run(() => Directory.Delete(old, true)); } catch (Exception e) when (e is IOException or UnauthorizedAccessException) { Log.Write($"Extensions: {e.Message}"); }
        return true;
    }

    /// <summary>Changes what it may do, and starts it again if that's something else for the browser.</summary>
    public async Task ChangeAccess(ExtensionRecord record, Action<ExtensionRecord> change)
    {
        change(record);
        Save();
        await Apply(record);
    }

    private async Task<bool> Apply(ExtensionRecord record)
    {
        try { if (!ExtensionLayer.Limit(Folder(record.Id), record, Granted(record))) return false; }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or ExtensionException) { Log.Write($"Extensions: {record.Name}: {e.Message}"); return false; }
        await Restart(record);
        return true;
    }

    // Sites, for a click

    private readonly Dictionary<string, Dictionary<Tab, string>> _clicked = [];
    private IEnumerable<string> Granted(ExtensionRecord record) => _clicked.TryGetValue(record.Id, out var tabs) ? tabs.Values : [];

    /// <summary>Whether it asks for a page at all, whatever it's allowed.</summary>
    public bool AsksFor(ExtensionRecord record, string? url) => ManifestOf(record).Sites.Concat(record.MoreSites ?? []).Any(p => MatchPattern.Parse(p)?.Matches(url) == true);

    public bool MayRead(ExtensionRecord record, Tab tab)
    {
        if (tab.Url is null) return false;
        if (tab.Url.StartsWith($"chrome-extension://{record.Id}/", StringComparison.Ordinal)) return true;
        var limited = ExtensionLayer.Limited(ManifestOf(record).Json, record, [.. Granted(record)]);
        return (limited["host_permissions"] as System.Text.Json.Nodes.JsonArray ?? []).Any(p => MatchPattern.Parse(p?.ToString())?.Matches(tab.Url) == true);
    }

    /// <summary>The user clicked its button, or pressed its shortcut: it may use this page, until the tab goes to another site.</summary>
    public async Task Clicked(ExtensionRecord record, MainWindow window)
    {
        if (window.Browser.SelectedTab is not { } tab || !Addresses.IsWebPage(tab.Url) || MatchPattern.ForSite(tab.Url) is not { } site || MayRead(record, tab)) return;
        var isLimited = record.Access is SiteAccess.OnClick or SiteAccess.Specific && AsksFor(record, tab.Url);
        if (!isLimited && (record.Access == SiteAccess.None || record.DeniedPermissions?.Contains("activeTab") == true || !ManifestOf(record).Named.Contains("activeTab"))) return;
        if (!_clicked.TryGetValue(record.Id, out var tabs)) _clicked[record.Id] = tabs = [];
        tabs[tab] = site;
        if (!await Apply(record) || !isLimited || !ManifestOf(record).HasScripts) return;
        // Its own scripts only come with a page.
        window.Toast("puzzlepiece.extension", $"Reload this page to use {record.Name} on it", "Reload", () => (tab.Page as Page)?.Reload());
    }

    /// <summary>A tab went to another page.</summary>
    public void Left(Tab tab, bool isGone = false)
    {
        foreach (var (id, tabs) in _clicked.ToList())
        {
            if (!tabs.TryGetValue(tab, out var site) || !isGone && MatchPattern.Parse(site)?.Matches(tab.Url) == true) continue;
            tabs.Remove(tab);
            if (tabs.Count == 0) _clicked.Remove(id);
            if (Find(id) is { } record) App.OnUi(() => _ = Apply(record));
        }
    }

    // What it asks for later

    public async Task<bool> RequestMore(ExtensionRecord record, ExtensionManifest manifest, List<string> permissions, List<string> sites, MainWindow? window)
    {
        if (permissions.FirstOrDefault(p => !manifest.Optional.Contains(p) && !manifest.Named.Contains(p)) is { } unknown) throw new ExtensionException($"Only permissions specified in the manifest may be requested: {unknown}.");
        var offered = manifest.OptionalSites.Concat(manifest.Sites).Select(MatchPattern.Parse).OfType<MatchPattern>().ToList();
        if (sites.Any(s => MatchPattern.Parse(s) is not { } wanted || !offered.Any(o => o.And(wanted) == wanted))) throw new ExtensionException("Only permissions specified in the manifest may be requested.");
        permissions = [.. permissions.Where(p => record.DeniedPermissions?.Contains(p) == true || !manifest.Named.Contains(p) && record.MorePermissions?.Contains(p) != true)];
        sites = [.. sites.Where(s => record.Access != SiteAccess.All || !manifest.Sites.Contains(s) && record.MoreSites?.Contains(s) != true)];
        if (permissions.Count == 0 && sites.Count == 0) return true;
        if (window is null) return false;
        var items = ExtensionManifest.Describe(permissions, sites);
        if (items.Count > 0 && !await window.Prompts.Present(new Prompt { Symbol = "puzzlepiece.extension", Title = $"Let “{record.Name}” do more?", Message = "It asks to:", Items = [.. items], Confirm = "Allow", Cancel = "Don’t Allow" })) return false;
        record.DeniedPermissions = record.DeniedPermissions?.Except(permissions).ToList() is { Count: > 0 } denied ? denied : null;
        record.MorePermissions = [.. (record.MorePermissions ?? []).Union(permissions)];
        record.MoreSites = [.. (record.MoreSites ?? []).Union(sites)];
        if (sites.Count > 0 && record.Access is SiteAccess.OnClick or SiteAccess.None) (record.SiteAccess, record.AllowedSites) = (SiteAccess.Specific, []);
        if (sites.Count > 0 && record.Access == SiteAccess.Specific) record.AllowedSites = [.. (record.AllowedSites ?? []).Union(sites)];
        Save();
        Soon(record);
        return true;
    }

    public bool GiveUp(ExtensionRecord record, List<string> permissions, List<string> sites)
    {
        var (had, hadSites) = (record.MorePermissions?.Count ?? 0, record.MoreSites?.Count ?? 0);
        record.MorePermissions = [.. (record.MorePermissions ?? []).Except(permissions)];
        record.MoreSites = [.. (record.MoreSites ?? []).Except(sites)];
        if (had == record.MorePermissions.Count && hadSites == record.MoreSites.Count) return false;
        Save();
        Soon(record);
        return true;
    }

    /// <summary>It gets its answer, and a moment to keep what it was about to do, before it starts again.</summary>
    private async void Soon(ExtensionRecord record)
    {
        await Task.Delay(900);
        if (_records.Contains(record)) await Apply(record);
    }

    // Pages in the background, for those made for Manifest V2 or Firefox

    private readonly Dictionary<(string Profile, string Id), (MainWindow Window, HiddenView View)> _backgrounds = [];
    private readonly Dictionary<(string Profile, string Id), DateTime> _ended = [];

    private async Task OpenBackground(ExtensionRecord record, string profile, MainWindow window)
    {
        var key = (profile, record.Id);
        if (ManifestOf(record).Background is not { } page || _backgrounds.ContainsKey(key)) return;
        var environment = await App.Engine.Environment;
        var its = window.Browser.Profiles.FirstOrDefault(p => p.Id.ToString("N") == profile.Split(' ')[0]) ?? window.Browser.CurrentProfile;
        var view = await HiddenView.Open(window, environment, Engine.Options(environment, its));
        if (!_backgrounds.TryAdd(key, (window, view))) { await view.DisposeAsync(); return; }
        view.Core.NewWindowRequested += (_, e) => { e.Handled = true; if (Addresses.IsWebPage(e.Uri)) window.Browser.NewTab(e.Uri); };
        view.Core.ProcessFailed += (sender, e) =>
        {
            if (Engine.EndsPage(e)) App.OnUi(() =>
            {
                if (!_backgrounds.TryGetValue(key, out var now) || now.View != view) return;
                CloseBackground(key);
                // One that ends again at once would do so forever.
                var isAgain = _ended.TryGetValue(key, out var last) && DateTime.UtcNow - last < TimeSpan.FromMinutes(1);
                _ended[key] = DateTime.UtcNow;
                if (isAgain) Log.Write($"Extensions: {record.Name}’s background page keeps ending in {profile}");
                else if (App.Windows.Contains(window)) _ = OpenBackground(record, profile, window);
            });
        };
        if (!await view.Go($"chrome-extension://{record.Id}/{page}")) Log.Write($"Extensions: {record.Name}’s background page didn’t open in {profile}");
    }

    private void CloseBackground((string, string) key) { if (_backgrounds.Remove(key, out var open)) _ = open.View.DisposeAsync(); }

    /// <summary>They lived in this window: another of the same profile takes them over.</summary>
    public void WindowClosing(MainWindow window)
    {
        foreach (var key in _backgrounds.Where(b => b.Value.Window == window).Select(b => b.Key).ToList())
        {
            CloseBackground(key);
            if (Find(key.Id) is { } record && Runs(record, key.Profile) && Open().FirstOrDefault(p => p.Window != window && Name(p.Core!) == key.Profile) is not null
                && App.Pages.FirstOrDefault(p => p.Window != window && p.Core is { } core && Name(core) == key.Profile) is { } other) _ = OpenBackground(record, key.Profile, other.Window);
        }
    }
}
