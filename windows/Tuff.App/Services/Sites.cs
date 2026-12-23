using Tuff.Model;

namespace Tuff;

/// <summary>What the user chose for each site: zoom and permissions (Settings → Websites), by origin.</summary>
public sealed class Sites
{
    private readonly string _file = Path.Combine(Paths.Data, "sites.json");
    private readonly Dictionary<string, SiteOptions> _sites;

    public Sites() => _sites = JsonFile.Load(_file, ModelJson.Default.DictionaryStringSiteOptions) ?? [];

    public IReadOnlyDictionary<string, SiteOptions> All => _sites;
    public event Action? Changed;

    public string? Get(string? url, string permission) =>
        Addresses.Origin(url) is { } origin && _sites.TryGetValue(origin, out var site) ? site.Permissions.GetValueOrDefault(permission) : null;
    public bool Allows(string? url, string permission) => Get(url, permission) == "allow";

    /// <summary>"allow", "block", or null to ask again.</summary>
    public void Set(string? url, string permission, string? choice) => Edit(url, site =>
    {
        if (choice is null) site.Permissions.Remove(permission); else site.Permissions[permission] = choice;
    });

    public double ZoomFor(string? url) =>
        Addresses.Origin(url) is { } origin && _sites.TryGetValue(origin, out var site) && site.Zoom is { } zoom ? zoom : App.Settings.Current.Advanced.DefaultZoom;

    public void SetZoom(string? url, double zoom) =>
        Edit(url, site => site.Zoom = Math.Abs(zoom - App.Settings.Current.Advanced.DefaultZoom) < 0.001 ? null : zoom);

    public void Remove(string origin) { if (_sites.Remove(origin)) Save(); }

    private void Edit(string? url, Action<SiteOptions> change)
    {
        if (Addresses.Origin(url) is not { } origin) return;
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
