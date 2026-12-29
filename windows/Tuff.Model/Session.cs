namespace Tuff.Model;

// The session as the Mac app saves it (`BrowserState.SessionSnapshot`), so a backup of either opens in the other. Fields
// this app doesn't use are left out of what it writes; every one the Mac needs is there.

public sealed record TabSnapshot
{
    public Guid Id { get; set; }
    public string? Url { get; set; }
    public string Title { get; set; } = "";
    [System.Text.Json.Serialization.JsonPropertyName("homeURL")] public string? HomeUrl { get; set; }
    public DateTimeOffset? LastActive { get; set; }
    public string? CustomTitle { get; set; }
    /// <summary>Windows only: the icon last seen, to show before the page is awake.</summary>
    public string? Favicon { get; set; }
    /// <summary>Windows only: the pages Back and Forward go to. The Mac's are in a form only its browser reads.</summary>
    public HistorySnapshot? BackForward { get; set; }
}

public sealed record FolderSnapshot
{
    public Guid Id { get; set; }
    public string Name { get; set; } = "";
    public bool Open { get; set; }
    public string? Color { get; set; }
    public string? Icon { get; set; }
    public List<TabSnapshot> Tabs { get; set; } = [];
    public List<PinnedItemSnapshot>? Items { get; set; }
}

public sealed record PinnedItemSnapshot
{
    public TabSnapshot? Tab { get; set; }
    public FolderSnapshot? Folder { get; set; }
}

public sealed record SplitSnapshot
{
    public List<Guid> Tabs { get; set; } = [];
    public List<double> Weights { get; set; } = [];
}

public sealed record SpaceSnapshot
{
    public Guid Id { get; set; }
    public string Name { get; set; } = "";
    public string Icon { get; set; } = "";
    public string ColorHex { get; set; } = "";
    public Guid? Profile { get; set; }
    public List<TabSnapshot> Pinned { get; set; } = [];
    public List<PinnedItemSnapshot>? PinnedItems { get; set; }
    public List<TabSnapshot> Tabs { get; set; } = [];
    /// <summary>With the unified tab area, where folders are among the tabs.</summary>
    public List<PinnedItemSnapshot>? TabItems { get; set; }
    public Guid? Selected { get; set; }
    public SplitSnapshot? Split { get; set; }
}

public sealed record ProfileSnapshot
{
    public Guid Id { get; set; }
    public string Name { get; set; } = "";
    public string Icon { get; set; } = "";
    public List<TabSnapshot> Favorites { get; set; } = [];
}

public sealed record ClosedTabSnapshot
{
    public string? Url { get; set; }
    public string Title { get; set; } = "";
    public string? CustomTitle { get; set; }
    [System.Text.Json.Serialization.JsonPropertyName("spaceID")] public Guid SpaceId { get; set; }
    public int? Index { get; set; }
    public Guid? Id { get; set; }
    public DateTimeOffset? ClosedAt { get; set; }
    [System.Text.Json.Serialization.JsonPropertyName("profileID")] public Guid? ProfileId { get; set; }
    public HistorySnapshot? BackForward { get; set; }
}

public sealed record ArchivedTabSnapshot
{
    public Guid Id { get; set; }
    public string Url { get; set; } = "";
    public string Title { get; set; } = "";
    [System.Text.Json.Serialization.JsonPropertyName("spaceID")] public Guid SpaceId { get; set; }
    public DateTimeOffset ArchivedAt { get; set; }
    [System.Text.Json.Serialization.JsonPropertyName("profileID")] public Guid? ProfileId { get; set; }
    public HistorySnapshot? BackForward { get; set; }
}

public sealed record SessionSnapshot
{
    public List<SpaceSnapshot> Spaces { get; set; } = [];
    public List<ProfileSnapshot>? Profiles { get; set; }
    public int CurrentSpace { get; set; }
    public bool SidebarVisible { get; set; } = true;
    public List<ClosedTabSnapshot>? ClosedTabs { get; set; }
    public List<ArchivedTabSnapshot>? ArchivedTabs { get; set; }
    /// <summary>Windows only: where the window was, as "x,y,width,height" and " max" when it filled the screen.</summary>
    public string? WindowPlacement { get; set; }
    /// <summary>The windows that were open beside the main one.</summary>
    public List<SessionSnapshot>? Windows { get; set; }
    /// <summary>The last one closed first.</summary>
    public List<SessionSnapshot>? ClosedWindows { get; set; }
    [System.Text.Json.Serialization.JsonPropertyName("windowID")] public Guid? WindowId { get; set; }

    private IEnumerable<TabSnapshot> AllTabs => Spaces.SelectMany(s => s.Tabs.Concat(s.Pinned)).Concat((Profiles ?? []).SelectMany(p => p.Favorites));
    [System.Text.Json.Serialization.JsonIgnore] public bool HasPages => AllTabs.Any(t => t.Url is not null);

    /// <summary>What there is to start with when tabs aren't reopened: pinned tabs and favourites, each on the page it was pinned with.</summary>
    public SessionSnapshot WithoutOpenTabs()
    {
        static TabSnapshot Home(TabSnapshot tab) => tab with { Url = tab.HomeUrl ?? tab.Url, BackForward = null, Title = tab.HomeUrl is { } home && home != tab.Url ? "" : tab.Title };
        static FolderSnapshot Folder(FolderSnapshot folder) => folder with { Tabs = [.. folder.Tabs.Select(Home)], Items = folder.Items is { } items ? [.. items.Select(Item)] : null };
        static PinnedItemSnapshot Item(PinnedItemSnapshot item) => new() { Tab = item.Tab is { } tab ? Home(tab) : null, Folder = item.Folder is { } folder ? Folder(folder) : null };
        return this with
        {
            Windows = null, Profiles = Profiles?.Select(p => p with { Favorites = [.. p.Favorites.Select(Home)] }).ToList(),
            Spaces = [.. Spaces.Select(s => s with
            {
                Tabs = [], Pinned = [.. s.Pinned.Select(Home)], PinnedItems = s.PinnedItems is { } pinned ? [.. pinned.Select(Item)] : null,
                TabItems = s.TabItems is { } items ? [.. items.Where(i => i.Folder is not null || i.Tab?.HomeUrl is not null).Select(Item)] : null,
            })],
        };
    }

    /// <summary>What a menu calls it: the site it showed and how many tabs it had.</summary>
    [System.Text.Json.Serialization.JsonIgnore]
    public string WindowTitle
    {
        get
        {
            var space = Spaces.ElementAtOrDefault(CurrentSpace) ?? Spaces.FirstOrDefault();
            var tabs = AllTabs.ToList();
            var shown = tabs.FirstOrDefault(t => t.Id == space?.Selected) ?? tabs.FirstOrDefault();
            return $"{shown?.CustomTitle ?? (shown?.Url is { } url ? Addresses.DisplayHost(url) : space?.Name)} — {tabs.Count} {(tabs.Count == 1 ? "tab" : "tabs")}";
        }
    }

    /// <summary>This window without a profile's part of it, or nothing when no page is left. With `spacesTo` the profile was deleted: its spaces move
    /// there, as in open windows. Without, its history was cleared: they go too.</summary>
    public SessionSnapshot? Without(Guid profile, Guid? spacesTo)
    {
        var owned = Spaces.Where(s => s.Profile == profile).Select(s => s.Id).ToHashSet();
        var current = Spaces.ElementAtOrDefault(CurrentSpace)?.Id;
        List<SpaceSnapshot> spaces = spacesTo is { } to ? [.. Spaces.Select(s => s.Profile == profile ? s with { Profile = to } : s)] : [.. Spaces.Where(s => !owned.Contains(s.Id))];
        bool Goes(Guid? of, Guid space) => of is { } id ? id == profile : spacesTo is null && owned.Contains(space);
        var left = this with
        {
            Spaces = spaces, CurrentSpace = Math.Max(0, spaces.FindIndex(s => s.Id == current)), Profiles = Profiles?.Where(p => p.Id != profile).ToList(),
            ClosedTabs = ClosedTabs?.Where(t => !Goes(t.ProfileId, t.SpaceId)).ToList(), ArchivedTabs = ArchivedTabs?.Where(t => !Goes(t.ProfileId, t.SpaceId)).ToList(),
        };
        return left.Spaces.Count > 0 && left.HasPages ? left : null;
    }
}

public static class Session
{
    /// <param name="keepHistory">Off with "Clear history when Tuff quits": closed and archived tabs, and where Back and Forward go, stay off the disk.</param>
    public static SessionSnapshot Take(Browser browser, bool keepOpenTabs, bool keepHistory = true)
    {
        TabSnapshot Take(Tab tab) => new()
        {
            Id = tab.Id, Url = tab.Url, Title = tab.Title, HomeUrl = tab.HomeUrl, LastActive = tab.LastActive, CustomTitle = tab.CustomTitle,
            Favicon = tab.FaviconUrl, BackForward = keepHistory ? tab.History.Take() : null,
        };
        PinnedItemSnapshot TakeItem(PinnedItem item) => item switch
        {
            Folder folder => new() { Folder = new FolderSnapshot
            {
                Id = folder.Id, Name = folder.Name, Open = folder.IsOpen, Color = folder.Color, Icon = folder.Icon,
                Tabs = [.. folder.AllTabs.Select(Take)], Items = [.. folder.Items.Select(TakeItem)],
            } },
            _ => new() { Tab = Take((Tab)item) },
        };
        return new()
        {
            Spaces = [.. browser.Spaces.Select(space => new SpaceSnapshot
            {
                Id = space.Id, Name = space.Name, Icon = space.Icon, ColorHex = space.Color, Profile = space.ProfileId,
                Pinned = [.. space.PinnedTabs.Select(Take)],
                PinnedItems = [.. space.Pinned.Select(TakeItem)],
                Tabs = [.. OpenItems(space, keepOpenTabs).SelectMany(PinnedItems.Tabs).Select(Take)],
                TabItems = space.TabItems.Any(i => i is Folder or Tab { HomeUrl: not null }) ? [.. OpenItems(space, keepOpenTabs).Select(TakeItem)] : null,
                Selected = space.SelectedId,
                Split = space.Split is { } split ? new SplitSnapshot { Tabs = [.. split.Tabs], Weights = [.. split.Weights] } : null,
            })],
            Profiles = [.. browser.Profiles.Select(p => new ProfileSnapshot { Id = p.Id, Name = p.Name, Icon = p.Icon, Favorites = [.. p.Favorites.Select(Take)] })],
            CurrentSpace = browser.CurrentIndex,
            SidebarVisible = browser.SidebarVisible,
            WindowId = browser.WindowId, WindowPlacement = browser.WindowPlacement,
            ClosedTabs = [.. browser.ClosedTabs.Where(t => keepHistory && t.Url != null).Select(t => new ClosedTabSnapshot
            {
                Url = t.Url, Title = t.Title, CustomTitle = t.CustomTitle, SpaceId = t.SpaceId, Index = t.Index, Id = t.Id, ClosedAt = t.ClosedAt, ProfileId = t.ProfileId, BackForward = t.History,
            })],
            ArchivedTabs = [.. browser.ArchivedTabs.Where(t => keepHistory && t.Url != null).Select(t => new ArchivedTabSnapshot
            {
                Id = t.Id, Url = t.Url!, Title = t.Title, SpaceId = t.SpaceId, ArchivedAt = t.ClosedAt, ProfileId = t.ProfileId, BackForward = t.History,
            })],
        };
    }

    /// <summary>Folders and tabs with a home stay even when open tabs don't.</summary>
    private static IEnumerable<PinnedItem> OpenItems(Space space, bool keepOpenTabs) => space.TabItems.Where(i => i is Folder || i is Tab tab && !tab.IsBlank && (keepOpenTabs || tab.HomeUrl is not null));

    /// <summary>Puts a saved session into an empty browser. Repeated IDs are dropped: two rows with one ID would share a page.</summary>
    public static void Restore(Browser browser, SessionSnapshot saved)
    {
        HashSet<Guid> seen = [];
        browser.Profiles.Clear();
        browser.Spaces.Clear();
        foreach (var p in saved.Profiles ?? [])
        {
            if (!seen.Add(p.Id)) continue;
            var profile = new Profile { Id = p.Id, Name = p.Name, Icon = p.Icon };
            profile.Favorites.AddRange(p.Favorites.Where(t => seen.Add(t.Id)).Select(t => Make(t, pinned: true)));
            browser.Profiles.Add(profile);
        }
        if (browser.Profiles.Count == 0) browser.Profiles.Add(new Profile());
        foreach (var s in saved.Spaces)
        {
            if (!seen.Add(s.Id)) continue;
            var profile = browser.Profiles.FirstOrDefault(p => p.Id == s.Profile) ?? browser.Profiles[0];
            var space = new Space { Id = s.Id, Name = s.Name, Icon = s.Icon, Color = s.ColorHex, ProfileId = profile.Id };
            space.Pinned.AddRange(Make(s.PinnedItems ?? [.. s.Pinned.Select(t => new PinnedItemSnapshot { Tab = t })], seen));
            space.TabItems.AddRange(s.TabItems is { } items ? Make(items, seen, pinned: false) : s.Tabs.Where(t => seen.Add(t.Id)).Select(t => Make(t, pinned: false)));
            var showable = space.AllTabs.Concat(profile.Favorites).Select(t => t.Id).ToHashSet();
            space.SelectedId = s.Selected is { } id && showable.Contains(id) ? id : null;
            if (s.Split is { } split && split.Tabs.Count is >= 2 and <= Browser.MaxPanes && split.Tabs.All(showable.Contains) && split.Weights.Count == split.Tabs.Count)
                space.Split = new Split { Tabs = [.. split.Tabs], Weights = [.. split.Weights] };
            browser.Spaces.Add(space);
        }
        browser.ApplyTabArea();
        browser.EnsureSpace();
        browser.SidebarVisible = saved.SidebarVisible;
        browser.WindowPlacement = saved.WindowPlacement;
        if (saved.WindowId is { } window) browser.WindowId = window;
        browser.ClosedTabs.Clear();
        browser.ClosedTabs.AddRange((saved.ClosedTabs ?? []).Select(t => new ClosedTab
        {
            Id = t.Id ?? Guid.NewGuid(), Url = t.Url, Title = t.Title, CustomTitle = t.CustomTitle, SpaceId = t.SpaceId, ProfileId = t.ProfileId,
            Index = t.Index ?? 0, ClosedAt = t.ClosedAt ?? DateTimeOffset.UtcNow, History = t.BackForward,
        }));
        browser.ArchivedTabs.Clear();
        browser.ArchivedTabs.AddRange((saved.ArchivedTabs ?? []).Select(t => new ClosedTab
        {
            Id = t.Id, Url = t.Url, Title = t.Title, SpaceId = t.SpaceId, ProfileId = t.ProfileId, ClosedAt = t.ArchivedAt, History = t.BackForward,
        }));
        browser.SetCurrentIndex(Math.Clamp(saved.CurrentSpace, 0, browser.Spaces.Count - 1));
    }

    private static Tab Make(TabSnapshot t, bool pinned)
    {
        var tab = new Tab
        {
            Id = t.Id, Url = t.Url, Title = t.Title, HomeUrl = pinned ? t.HomeUrl ?? t.Url : t.HomeUrl,
            CustomTitle = t.CustomTitle, LastActive = t.LastActive ?? DateTimeOffset.UtcNow, FaviconUrl = t.Favicon,
        };
        tab.History.Restore(t.BackForward, t.Url);
        return tab;
    }

    private static IEnumerable<PinnedItem> Make(List<PinnedItemSnapshot> items, HashSet<Guid> seen, bool pinned = true)
    {
        foreach (var item in items)
        {
            if (item.Folder is { } f && seen.Add(f.Id))
            {
                var folder = new Folder { Id = f.Id, Name = f.Name, Icon = f.Icon, Color = f.Color, IsOpen = f.Open };
                folder.Items.AddRange(Make(f.Items ?? [.. f.Tabs.Select(t => new PinnedItemSnapshot { Tab = t })], seen, pinned));
                yield return folder;
            }
            else if (item.Tab is { } t && seen.Add(t.Id)) yield return Make(t, pinned);
        }
    }
}
