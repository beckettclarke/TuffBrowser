using Tuff.Model;

namespace Tuff;

/// <summary>What the user chose for each site: zoom and permissions (Settings → Websites), by origin.</summary>
public sealed class Sites
{
    private readonly string _file = Path.Combine(Paths.Data, "sites.json");
    private readonly Dictionary<string, SiteOptions> _sites;
    /// <summary>What was chosen in Incognito, which goes before the rest in there and is never saved. "" is the usual again.</summary>
    private readonly Dictionary<string, SiteOptions> _private = [];

    public Sites() => _sites = JsonFile.Load(_file, ModelJson.Default.DictionaryStringSiteOptions) ?? [];

    public IReadOnlyDictionary<string, SiteOptions> All => _sites;
    public event Action? Changed;

    /// <param name="isPrivate">In an Incognito window.</param>
    public string? Get(string? url, string permission, bool isPrivate = false)
    {
        if (Addresses.Origin(url) is not { } origin) return null;
        if (isPrivate && _private.TryGetValue(origin, out var own) && own.Permissions.TryGetValue(permission, out var chosen)) return chosen.Length > 0 ? chosen : null;
        return _sites.TryGetValue(origin, out var site) ? site.Permissions.GetValueOrDefault(permission) : null;
    }

    public bool Allows(string? url, string permission, bool isPrivate = false) => Get(url, permission, isPrivate) == "allow";

    /// <summary>What every site with a choice of its own has for one permission.</summary>
    public Dictionary<string, string> Choices(string permission, bool isPrivate) =>
        _sites.Keys.Concat(isPrivate ? _private.Keys : []).Distinct().Select(origin => (Origin: origin, Choice: Get(origin, permission, isPrivate))).Where(c => c.Choice is not null).ToDictionary(c => c.Origin, c => c.Choice!);

    /// <summary>"allow", "block", or null to ask again.</summary>
    public void Set(string? url, string permission, string? choice, bool isPrivate = false) => Edit(url, isPrivate, site =>
    {
        if (isPrivate) site.Permissions[permission] = choice ?? "";
        else if (choice is null) site.Permissions.Remove(permission);
        else site.Permissions[permission] = choice;
    });

    public double ZoomFor(string? url, bool isPrivate = false) =>
        Addresses.Origin(url) is not { } origin ? App.Settings.Current.Advanced.DefaultZoom
        : (isPrivate ? _private.GetValueOrDefault(origin)?.Zoom : null) ?? _sites.GetValueOrDefault(origin)?.Zoom ?? App.Settings.Current.Advanced.DefaultZoom;

    public void SetZoom(string? url, double zoom, bool isPrivate = false) =>
        Edit(url, isPrivate, site => site.Zoom = !isPrivate && Math.Abs(zoom - App.Settings.Current.Advanced.DefaultZoom) < 0.001 ? null : zoom);

    /// <summary>The last Incognito window closed.</summary>
    public void ForgetPrivate() => _private.Clear();

    public void Remove(string origin) { if (_sites.Remove(origin)) Save(); }

    private void Edit(string? url, bool isPrivate, Action<SiteOptions> change)
    {
        if (Addresses.Origin(url) is not { } origin) return;
        if (isPrivate)
        {
            if (!_private.TryGetValue(origin, out var own)) _private[origin] = own = new SiteOptions();
            change(own);
            Changed?.Invoke();
            return;
        }
        if (!_sites.TryGetValue(origin, out var site)) _sites[origin] = site = new SiteOptions();
        change(site);
        if (site.Zoom is null && site.Permissions.Count == 0) _sites.Remove(origin);
        Save();
    }

    private void Save()
    {
        JsonFile.Save(_file, _sites, ModelJson.Default.DictionaryStringSiteOptions);
        Changed?.Invoke();
    }
}
