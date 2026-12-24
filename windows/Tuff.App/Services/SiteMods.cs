using System.Text.Json.Nodes;
using Microsoft.Web.WebView2.Core;
using Tuff.Model;

namespace Tuff;

/// <summary>The user's CSS, JavaScript and hidden elements for the sites they chose (Settings → Mods → Per-Site Mods), the Mac's
/// Web/SiteMods.swift. The app puts them in as a page of such a site opens, in a world the page can't see; other pages don't hear of them.</summary>
public sealed class SiteMods
{
    private const string World = "tuff-mods";
    private readonly string _file = Path.Combine(Paths.Data, "site-mods.json");
    private List<SiteMod> _all;

    public SiteMods() => _all = JsonFile.Load(_file, ModelJson.Default.ListSiteMod) ?? [];

    public IReadOnlyList<SiteMod> All => _all;

    public void Upsert(string site, string css, string js, SiteMod? existing = null)
    {
        if (SiteMod.Normalize(site) is not { } host) return;
        var old = _all.FirstOrDefault(m => m.Host == host) ?? existing;
        // Another site's name for it moves it there.
        Put(new SiteMod { Id = old?.Id ?? Guid.NewGuid(), Host = host, Css = css, Js = js, ZappedSelectors = old?.ZappedSelectors ?? [], Enabled = old?.Enabled ?? true }, but: existing);
    }

    public void Hide(string host, string selector)
    {
        if (SiteMod.Normalize(host) is not { } site) return;
        var old = _all.FirstOrDefault(m => m.Host == site) ?? new SiteMod { Host = site };
        Put(old with { Enabled = true, ZappedSelectors = [.. old.ZappedSelectors.Where(s => s != selector), selector] });
    }

    public void Unhide(string host, string selector)
    {
        if (_all.FirstOrDefault(m => m.Host == SiteMod.Normalize(host)) is not { } old) return;
        var left = old with { ZappedSelectors = [.. old.ZappedSelectors.Where(s => s != selector)] };
        if (left.HasContent) Put(left); else Remove(old);
    }

    public void UnhideAll(SiteMod mod) { if ((mod with { ZappedSelectors = [] }) is { HasContent: true } left) Put(left); else Remove(mod); }
    public void Toggle(SiteMod mod) => Put(mod with { Enabled = !mod.Enabled });
    public void Remove(SiteMod mod) { _all = [.. _all.Where(m => m.Id != mod.Id)]; Save(); }

    private void Put(SiteMod mod, SiteMod? but = null) { _all = [.. _all.Where(m => m.Id != mod.Id && m.Host != mod.Host && m.Id != but?.Id).Append(mod).OrderBy(m => m.Host, StringComparer.Ordinal)]; Save(); }

    private void Save()
    {
        JsonFile.Save(_file, _all, ModelJson.Default.ListSiteMod);
        foreach (var page in App.Pages) _ = Apply(page, isStart: true);
    }

    private List<SiteMod> For(string? url) => _all.Count > 0 && Addresses.Host(url) is { } host && url!.StartsWith("http", StringComparison.Ordinal) ? [.. _all.Where(m => m.Enabled && m.HasContent && m.Covers(host))] : [];

    /// <summary>Styles go in as the page starts, so what's hidden doesn't flash, and again with the scripts once it's read.</summary>
    public async Task Apply(Page page, bool isStart)
    {
        if (page.Core is not { } core || page.IsInternal) return;
        var mods = For(core.Source);
        if (mods.Count == 0 && !page.IsModded) return;
        page.IsModded = mods.Count > 0;
        try
        {
            await Engine.Run(core, World, Style(mods));
            if (!isStart) foreach (var mod in mods.Where(m => m.Js.Trim().Length > 0)) await Engine.Run(core, World, Script(mod));
        }
        catch (Exception e) when (e is IOException or System.Runtime.InteropServices.COMException or ObjectDisposedException or InvalidOperationException or ArgumentException) { Log.Write($"Site mods: {e.Message}"); }
    }

    /// <summary>A frame of a site with mods. Its world can't be reached from here, so they go in the page's own.</summary>
    public async Task Apply(CoreWebView2Frame frame, string? url)
    {
        var mods = For(url);
        if (mods.Count == 0 || frame.IsDestroyed() != 0) return;
        try
        {
            await frame.ExecuteScriptAsync($"(() => {{ {Style(mods)} }})()");
            foreach (var mod in mods.Where(m => m.Js.Trim().Length > 0)) await frame.ExecuteScriptAsync(Script(mod));
        }
        catch (Exception e) when (e is System.Runtime.InteropServices.COMException or ObjectDisposedException or InvalidOperationException) { Log.Write($"Site mods: {e.Message}"); }
    }

    // A sheet made by a script isn't held to the page's rules for styles (CSP), as an element would be.
    private static string Style(List<SiteMod> mods) => $$"""
        const sheet = globalThis.__tuffSheet ??= new CSSStyleSheet(); sheet.replaceSync({{JsonValue.Create(string.Join('\n', mods.Select(m => m.Style)))!.ToJsonString()}});
        if (!document.adoptedStyleSheets.includes(sheet)) document.adoptedStyleSheets = [...document.adoptedStyleSheets, sheet];
        """;

    private static string Script(SiteMod mod) => $"(() => {{ try {{\n{mod.Js}\n}} catch (e) {{ console.error('Tuff site mod:', e); }} }})();";
}
