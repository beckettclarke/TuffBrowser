using System.ComponentModel;
using System.Runtime.CompilerServices;

namespace Tuff.Model;

/// <summary>Something views show, which says when a property of it changes.</summary>
public abstract class Observable : INotifyPropertyChanged
{
    public event PropertyChangedEventHandler? PropertyChanged;

    protected bool Set<T>(ref T field, T value, [CallerMemberName] string name = "")
    {
        if (EqualityComparer<T>.Default.Equals(field, value)) return false;
        field = value;
        Raise(name);
        return true;
    }

    protected void Raise(string name) => PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(name));
}

/// <summary>An entry of a space's pinned section: a tab or a folder.</summary>
public abstract class PinnedItem : Observable
{
    public Guid Id { get; init; } = Guid.NewGuid();
}

/// <summary>A tab, awake or not. The app keeps its web view (`Page`), if it has one now.</summary>
public sealed class Tab : PinnedItem
{
    private string? _url;
    private string _title = "";
    private string? _customTitle, _faviconUrl, _status;
    private bool _isLoading, _canGoBack, _canGoForward, _isPlaying, _isMuted, _isAwake, _hasCrashed, _isFloating, _usesCamera, _usesMicrophone, _isCapturePaused;
    private double _zoom = 1;

    /// <summary>The page's address; null for an empty tab.</summary>
    public string? Url { get => _url; set { if (Set(ref _url, value)) { Raise(nameof(DisplayTitle)); Raise(nameof(IsBlank)); Raise(nameof(HasLeftHome)); } } }
    public string Title { get => _title; set { if (Set(ref _title, value)) Raise(nameof(DisplayTitle)); } }
    /// <summary>The user's own name for it.</summary>
    public string? CustomTitle { get => _customTitle; set { if (Set(ref _customTitle, string.IsNullOrWhiteSpace(value) ? null : value.Trim())) Raise(nameof(DisplayTitle)); } }
    /// <summary>Where a pinned tab or favourite goes back to.</summary>
    public string? HomeUrl { get; set; }
    public string? FaviconUrl { get => _faviconUrl; set => Set(ref _faviconUrl, value); }
    public DateTimeOffset LastActive { get; set; } = DateTimeOffset.UtcNow;

    public bool IsLoading { get => _isLoading; set => Set(ref _isLoading, value); }
    public bool CanGoBack { get => _canGoBack; set => Set(ref _canGoBack, value); }
    public bool CanGoForward { get => _canGoForward; set => Set(ref _canGoForward, value); }
    public bool IsPlaying { get => _isPlaying; set => Set(ref _isPlaying, value); }
    public bool IsMuted { get => _isMuted; set => Set(ref _isMuted, value); }
    /// <summary>It has a web view.</summary>
    public bool IsAwake { get => _isAwake; set => Set(ref _isAwake, value); }
    /// <summary>A video of it is in picture in picture.</summary>
    public bool IsFloating { get => _isFloating; set => Set(ref _isFloating, value); }
    public bool UsesCamera { get => _usesCamera; set => Set(ref _usesCamera, value); }
    public bool UsesMicrophone { get => _usesMicrophone; set => Set(ref _usesMicrophone, value); }
    /// <summary>The user paused the camera and microphone.</summary>
    public bool IsCapturePaused { get => _isCapturePaused; set => Set(ref _isCapturePaused, value); }
    /// <summary>Doing something that unloading or closing it out of sight would cut short.</summary>
    public bool IsBusy => IsPlaying || IsLoading || IsFloating || UsesCamera || UsesMicrophone;
    /// <summary>What it records with, for buttons and menus.</summary>
    public string? CapturesWith => (UsesCamera, UsesMicrophone) switch { (true, true) => "Camera and Microphone", (true, _) => "Camera", (_, true) => "Microphone", _ => null };
    public bool HasCrashed { get => _hasCrashed; set => Set(ref _hasCrashed, value); }
    public double Zoom { get => _zoom; set => Set(ref _zoom, value); }
    /// <summary>The link under the pointer.</summary>
    public string? Status { get => _status; set => Set(ref _status, value); }

    /// <summary>Its Back and Forward list, which outlasts its web views.</summary>
    public TabHistory History { get; } = new();
    /// <summary>The app's web view for it (`Tuff.Page`).</summary>
    public object? Page { get; set; }
    /// <summary>The tab a link in it was opened from, to go back to when it closes.</summary>
    public Tab? Opener { get; set; }

    public bool IsBlank => string.IsNullOrEmpty(Url) || Url == "about:blank";
    public bool HasLeftHome => HomeUrl is { } home && Url is { } url && !SameAddress(home, url);

    public string DisplayTitle
    {
        get
        {
            if (CustomTitle is { } custom) return custom;
            if (!string.IsNullOrWhiteSpace(Title)) return Title;
            return IsBlank ? "New Tab" : Addresses.DisplayHost(Url!);
        }
    }

    private static bool SameAddress(string a, string b) => a.TrimEnd('/') == b.TrimEnd('/');
}

public sealed class Folder : PinnedItem
{
    private string _name = "New Folder";
    private string? _icon, _color;
    private bool _isOpen = true;

    public string Name { get => _name; set => Set(ref _name, value); }
    /// <summary>An SF Symbol's name, as the Mac app keeps it (`Symbols` has the glyph).</summary>
    public string? Icon { get => _icon; set => Set(ref _icon, value); }
    /// <summary>One of `FolderColors`, by name.</summary>
    public string? Color { get => _color; set => Set(ref _color, value); }
    public bool IsOpen { get => _isOpen; set => Set(ref _isOpen, value); }
    public List<PinnedItem> Items { get; } = [];

    public IEnumerable<Tab> AllTabs => Items.SelectMany(PinnedItems.Tabs);
    public IEnumerable<Folder> AllFolders => Items.OfType<Folder>().SelectMany(f => f.AllFolders.Prepend(f));
}

public static class PinnedItems
{
    public static IEnumerable<Tab> Tabs(PinnedItem item) => item switch
    {
        Tab tab => [tab],
        Folder folder => folder.AllTabs,
        _ => [],
    };
}

/// <summary>Two or more tabs of a space side by side.</summary>
public sealed class Split
{
    public List<Guid> Tabs { get; init; } = [];
    /// <summary>Each pane's share of the width; they add up to 1.</summary>
    public List<double> Weights { get; init; } = [];

    public static Split Of(params Guid[] tabs) => new() { Tabs = [.. tabs], Weights = [.. tabs.Select(_ => 1.0 / tabs.Length)] };

    public void EvenOut()
    {
        Weights.Clear();
        Weights.AddRange(Tabs.Select(_ => 1.0 / Tabs.Count));
    }
}

public sealed class Space : Observable
{
    private string _name = "Space", _icon = "bookmark.fill", _color = "#0E1A1C";

    public Guid Id { get; init; } = Guid.NewGuid();
    public string Name { get => _name; set => Set(ref _name, value); }
    public string Icon { get => _icon; set => Set(ref _icon, value); }
    public string Color { get => _color; set => Set(ref _color, value); }
    public Guid ProfileId { get; set; }
    public List<PinnedItem> Pinned { get; } = [];
    /// <summary>What isn't pinned, as the sidebar lists it: only tabs, or with the unified tab area folders too, and tabs that have a home.</summary>
    public List<PinnedItem> TabItems { get; } = [];
    /// <summary>Those tabs, with the ones in folders.</summary>
    public IReadOnlyList<Tab> Tabs => [.. TabItems.SelectMany(PinnedItems.Tabs)];
    /// <summary>The tab showing while this space is: one of its own, or a favourite of its profile.</summary>
    public Guid? SelectedId { get; set; }
    public Split? Split { get; set; }

    public IEnumerable<Tab> PinnedTabs => Pinned.SelectMany(PinnedItems.Tabs);
    public IEnumerable<Tab> AllTabs => PinnedTabs.Concat(Tabs);
    public IEnumerable<Folder> AllFolders => Pinned.Concat(TabItems).OfType<Folder>().SelectMany(f => f.AllFolders.Prepend(f));
    /// <summary>A folder's name with those of the ones it's in, for menus.</summary>
    public string PathOf(Folder folder) => Find(folder)?.Folder is { } outer ? $"{PathOf(outer)} › {folder.Name}" : folder.Name;
    /// <summary>Among the open tabs, not the pinned ones.</summary>
    public bool IsTabFolder(Folder folder) => TabItems.OfType<Folder>().Any(f => f == folder || f.AllFolders.Contains(folder));

    /// <summary>The list something is in, its place there and the folder that list is of.</summary>
    public (List<PinnedItem> List, int Index, Folder? Folder)? Find(PinnedItem item)
    {
        foreach (var list in new[] { Pinned, TabItems }) if (list.IndexOf(item) is >= 0 and var at) return (list, at, null);
        foreach (var folder in AllFolders) if (folder.Items.IndexOf(item) is >= 0 and var at) return (folder.Items, at, folder);
        return null;
    }

    /// <summary>What sync and the usual two sections make of it: folders, and tabs that have a home, are pinned.</summary>
    public (List<PinnedItem> Pinned, List<PinnedItem> Tabs) Sections => ([.. Pinned, .. TabItems.Where(i => i is Folder or Tab { HomeUrl: not null })], [.. TabItems.Where(i => i is Tab { HomeUrl: null })]);

    /// <summary>Moves what's pinned in among the open tabs, or out again. A tab keeps its home, so turning this off brings its pin back.</summary>
    public void Unify(bool unified)
    {
        if (unified) { TabItems.InsertRange(0, Pinned); Pinned.Clear(); return; }
        var (pinned, tabs) = Sections;
        if (pinned.Count == Pinned.Count) return;
        foreach (var tab in TabItems.OfType<Folder>().SelectMany(f => f.AllTabs)) tab.HomeUrl ??= tab.Url;
        Pinned.Clear();
        TabItems.Clear();
        Pinned.AddRange(pinned);
        TabItems.AddRange(tabs);
    }
}

public sealed class Profile : Observable
{
    private string _name = "Personal", _icon = "person.fill";

    public Guid Id { get; init; } = Guid.NewGuid();
    public string Name { get => _name; set => Set(ref _name, value); }
    public string Icon { get => _icon; set => Set(ref _icon, value); }
    public bool IsPrivate { get; init; }
    public List<Tab> Favorites { get; } = [];
}

/// <summary>A tab that was closed, by the user or for being left unviewed.</summary>
public sealed record ClosedTab
{
    public Guid Id { get; set; } = Guid.NewGuid();
    public string? Url { get; set; }
    public string Title { get; set; } = "";
    public string? CustomTitle { get; set; }
    public Guid SpaceId { get; set; }
    public Guid? ProfileId { get; set; }
    public int Index { get; set; }
    public DateTimeOffset ClosedAt { get; set; } = DateTimeOffset.UtcNow;
    public HistorySnapshot? History { get; set; }
}

/// <summary>What the user chose for one site (Settings → Websites).</summary>
public sealed record SiteOptions
{
    public double? Zoom { get; set; }
    /// <summary>"allow" or "block", by permission ("camera", "microphone", "geolocation", "notifications"…).</summary>
    public Dictionary<string, string> Permissions { get; set; } = [];
}

public static class Addresses
{
    /// <summary>The host without "www.", for lists and titles; the address itself when it has none.</summary>
    public static string? Host(string? url) => Uri.TryCreate(url, UriKind.Absolute, out var uri) && uri.Host.Length > 0 ? uri.Host.ToLowerInvariant() : null;
    public static string DisplayHost(string url)
    {
        if (!Uri.TryCreate(url, UriKind.Absolute, out var uri)) return url;
        if (uri.Scheme == "file") return Path.GetFileName(Uri.UnescapeDataString(uri.AbsolutePath)) is { Length: > 0 } name ? name : url;
        if (uri.Scheme == InternalPages.Scheme) return InternalPages.Title(url) ?? url;
        if (string.IsNullOrEmpty(uri.Host)) return url;
        var host = uri.IdnHost.Length == uri.Host.Length ? uri.Host : uri.Host;
        return host.StartsWith("www.", StringComparison.OrdinalIgnoreCase) && host.Count(c => c == '.') > 1 ? host[4..] : host;
    }

    public static string? Origin(string? url) =>
        Uri.TryCreate(url, UriKind.Absolute, out var uri) && uri.Scheme is "http" or "https" ? uri.GetLeftPart(UriPartial.Authority) : null;

    /// <summary>Whether `url` is `current` apart from its fragment (a link to a heading on the page).</summary>
    public static bool IsSamePage(string url, string? current) => current is not null && url.Contains('#') && url.Split('#')[0] == current.Split('#')[0];

    /// <summary>A page history keeps and bookmarks can hold.</summary>
    public static bool IsWebPage(string? url) => Uri.TryCreate(url, UriKind.Absolute, out var uri) && uri.Scheme is "http" or "https" or "file";
}

/// <summary>Tuff's own pages, at tuff://.</summary>
public static class InternalPages
{
    public const string Scheme = "tuff";
    public static readonly (string Name, string Title, string Symbol)[] All =
    [
        ("history", "History", "clock"), ("bookmarks", "Bookmarks", "star"), ("downloads", "Downloads", "arrow.down.circle"),
        ("settings", "Settings", "gearshape"),
    ];

    public static string Url(string name) => $"{Scheme}://{name}";
    public static string? Name(string? url) =>
        Uri.TryCreate(url, UriKind.Absolute, out var uri) && uri.Scheme == Scheme ? uri.Host.ToLowerInvariant() : null;
    public static string? Title(string? url) => Name(url) is { } name ? All.FirstOrDefault(p => p.Name == name).Title : null;
}
