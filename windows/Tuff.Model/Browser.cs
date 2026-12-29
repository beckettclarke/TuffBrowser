namespace Tuff.Model;

public enum Section { Favorites, Pinned, Tabs }

/// <summary>Who wants a tab closed: the user, something that acts for them (an extension, a move to another window), or nobody, as it's idle.</summary>
public enum CloseReason { ByUser, Unattended, Idle }

/// <summary>What a window shows: profiles, spaces, tabs and which of them is on screen. The app draws it and keeps the web
/// views; everything here runs on its UI thread.</summary>
public sealed class Browser
{
    public const int MaxPanes = 4;
    public const int ClosedTabLimit = 50;
    public const int ArchiveLimit = 2000;
    public static readonly TimeSpan ArchiveKeptFor = TimeSpan.FromDays(30);

    private readonly Func<AppSettings> _settings;

    public Browser(Func<AppSettings> settings, bool isPrivate = false)
    {
        _settings = settings;
        IsPrivate = isPrivate;
        Profiles.Add(new Profile { Name = isPrivate ? "Incognito" : "Personal", Icon = isPrivate ? "eyeglasses" : "person.fill", IsPrivate = isPrivate });
        EnsureSpace();
    }

    public bool IsPrivate { get; }
    /// <summary>Set for a web app's window, which has one page and no more tabs: opens an address where there are some.</summary>
    public Func<string?, Tab>? Elsewhere { get; set; }
    public List<Profile> Profiles { get; } = [];
    public List<Space> Spaces { get; } = [];
    /// <summary>Oldest first.</summary>
    public List<ClosedTab> ClosedTabs { get; } = [];
    public List<ClosedTab> ArchivedTabs { get; } = [];
    public int CurrentIndex { get; private set; }
    public bool SidebarVisible { get; set; } = true;
    /// <summary>What its window is known by when it's closed, and where it was.</summary>
    public Guid WindowId { get; set; } = Guid.NewGuid();
    public string? WindowPlacement { get; set; }

    /// <summary>Lists, folders, spaces or their order changed.</summary>
    public event Action? Changed;
    /// <summary>Another tab is on screen (or another space): the tab that was, if it's still there.</summary>
    public event Action<Tab?>? SelectionChanged;
    /// <summary>A tab is gone, or should let go of its web view.</summary>
    public event Action<Tab>? Released;

    public Space CurrentSpace => Spaces[CurrentIndex];
    public Profile CurrentProfile => ProfileOf(CurrentSpace);
    public Profile ProfileOf(Space space) => Profiles.FirstOrDefault(p => p.Id == space.ProfileId) ?? Profiles[0];
    public Tab? SelectedTab => Shown(CurrentSpace);
    public IEnumerable<Tab> AllTabs => Profiles.SelectMany(p => p.Favorites).Concat(Spaces.SelectMany(s => s.AllTabs));

    private Tab? Shown(Space space) => space.SelectedId is { } id ? TabsOf(space).FirstOrDefault(t => t.Id == id) : null;
    /// <summary>Everything that can show while `space` does, in the sidebar's order.</summary>
    public IEnumerable<Tab> TabsOf(Space space) => ProfileOf(space).Favorites.Concat(space.PinnedTabs).Concat(space.Tabs);

    /// <summary>The tabs on screen now: the selected one, with the rest of its split.</summary>
    public IReadOnlyList<Tab> VisibleTabs
    {
        get
        {
            if (SelectedTab is not { } selected) return [];
            if (CurrentSpace.Split is not { } split || !split.Tabs.Contains(selected.Id)) return [selected];
            var tabs = TabsOf(CurrentSpace).ToDictionary(t => t.Id);
            return [.. split.Tabs.Where(tabs.ContainsKey).Select(id => tabs[id])];
        }
    }

    public Space? SpaceOf(Tab tab) => Spaces.FirstOrDefault(s => s.AllTabs.Contains(tab));
    public Space? SpaceOf(Folder folder) => Spaces.FirstOrDefault(s => s.AllFolders.Contains(folder));
    public Profile ProfileOf(Tab tab) =>
        Profiles.FirstOrDefault(p => p.Favorites.Contains(tab)) ?? (SpaceOf(tab) is { } space ? ProfileOf(space) : CurrentProfile);

    public Section? SectionOf(Tab tab)
    {
        if (Profiles.Any(p => p.Favorites.Contains(tab))) return Section.Favorites;
        if (Spaces.Any(s => s.Tabs.Contains(tab))) return Section.Tabs;
        return Spaces.Any(s => s.PinnedTabs.Contains(tab)) ? Section.Pinned : null;
    }

    private bool IsUnified => _settings().Tabs.UnifiedTabArea;
    /// <summary>Puts every space the way the settings have it: pinned tabs in a section of their own, or all in one list.</summary>
    public void ApplyTabArea()
    {
        if (IsUnified ? Spaces.All(s => s.Pinned.Count == 0) : Spaces.All(s => s.TabItems.All(i => i is Tab { HomeUrl: null }))) return;
        foreach (var space in Spaces) space.Unify(IsUnified);
        Notify();
    }

    private void Notify() => Changed?.Invoke();

    /// <summary>Runs several changes as one: views hear about it once, after the last.</summary>
    public void Batch(Action body)
    {
        var changed = Changed;
        var any = false;
        Changed = () => any = true;
        try { body(); } finally { Changed = changed; }
        if (any) Notify();
    }

    // MARK: Tabs

    /// <summary>Opens a tab. One opened from another goes right under it.</summary>
    public Tab NewTab(string? url, bool select = true, Tab? opener = null, Space? space = null)
    {
        if (Elsewhere is { } elsewhere) return elsewhere(url);
        space ??= (opener is null ? null : SpaceOf(opener)) ?? CurrentSpace;
        var tab = new Tab { Url = url, Opener = opener };
        Insert(tab, opener, space);
        if (select) Select(tab);
        return tab;
    }

    /// <summary>Puts a tab that's in no space into one: under `opener`, after others it opened.</summary>
    public void Insert(Tab tab, Tab? opener, Space? space = null)
    {
        space ??= (opener is null ? null : SpaceOf(opener)) ?? CurrentSpace;
        if (opener is not null && SectionOf(opener) == Section.Tabs && space.Find(opener) is var (list, at, _)) list.Insert(LastOpenedBy(opener, list, at) + 1, tab);
        else space.TabItems.Insert(_settings().Tabs.NewTabPosition == NewTabPosition.Top ? 0 : space.TabItems.Count, tab);
        Notify();
    }

    /// <summary>Several links opened in the background from one page keep their order.</summary>
    private static int LastOpenedBy(Tab opener, List<PinnedItem> list, int at)
    {
        while (at + 1 < list.Count && list[at + 1] is Tab next && next.Opener == opener) at++;
        return at;
    }

    /// <summary>The tabs on screen were looked at till now, all panes of a split. The selected one counts as the last, for whatever goes by that.</summary>
    private void Looked()
    {
        var now = DateTimeOffset.UtcNow;
        var selected = SelectedTab;
        foreach (var tab in VisibleTabs) tab.LastActive = tab == selected ? now : now.AddMilliseconds(-1);
    }

    public void Select(Tab tab)
    {
        var previous = SelectedTab;
        Looked();
        if (SpaceOf(tab) is { } owner && owner != CurrentSpace) CurrentIndex = Spaces.IndexOf(owner);
        else if (Profiles.FirstOrDefault(p => p.Favorites.Contains(tab)) is { } profile && profile.Id != CurrentSpace.ProfileId
                 && Spaces.FindIndex(s => s.ProfileId == profile.Id) is >= 0 and var index) CurrentIndex = index;
        ClearMarks();
        _markedFrom = tab;
        tab.LastActive = DateTimeOffset.UtcNow;
        CurrentSpace.SelectedId = tab.Id;
        SelectionChanged?.Invoke(previous);
    }

    /// <summary>Says whether a tab may close now. When it says no, it runs the action once the user has agreed (never for an idle one).</summary>
    public Func<Tab, CloseReason, Action, bool>? MayClose { get; set; }

    /// <summary>Closes a tab. A pinned tab or favourite stays, asleep, back at its home page; closing one that's already
    /// asleep does nothing.</summary>
    public void Close(Tab tab, bool record = true, CloseReason how = CloseReason.ByUser)
    {
        if (SectionOf(tab) is not null && MayClose?.Invoke(tab, how, () => CloseNow(tab, record)) != false) CloseNow(tab, record);
    }

    private void CloseNow(Tab tab, bool record)
    {
        if (SectionOf(tab) is not { } section) return;
        var wasSelected = SelectedTab == tab;
        _marked.Remove(tab);
        foreach (var space in Spaces.Where(s => s.SelectedId == tab.Id))
            space.SelectedId = (Partner(space, tab) ?? Neighbour(tab, space))?.Id;
        RemoveFromSplits(tab);
        if (section == Section.Tabs)
        {
            var space = SpaceOf(tab)!;
            var (list, index, folder) = space.Find(tab)!.Value;
            if (folder is not null) index = space.TabItems.FindIndex(i => i is Folder f && (f == folder || f.AllFolders.Contains(folder))) + 1;
            if (record) Record(tab, space, index);
            list.Remove(tab);
            foreach (var other in AllTabs) if (other.Opener == tab) other.Opener = tab.Opener;
        }
        else
        {
            tab.Url = tab.HomeUrl ?? tab.Url;
            tab.History.Clear();
        }
        Released?.Invoke(tab);
        Notify();
        if (wasSelected)
        {
            if (SelectedTab is { } next) next.LastActive = DateTimeOffset.UtcNow;
            SelectionChanged?.Invoke(section == Section.Tabs ? null : tab);
        }
    }

    /// <summary>For Reopen Closed Tab.</summary>
    private void Record(Tab tab, Space space, int index)
    {
        if (tab.IsBlank) return;
        ClosedTabs.Add(new ClosedTab { Url = tab.Url, Title = tab.Title, CustomTitle = tab.CustomTitle, SpaceId = space.Id, ProfileId = space.ProfileId, Index = index, History = tab.History.Take() });
        if (ClosedTabs.Count > ClosedTabLimit) ClosedTabs.RemoveRange(0, ClosedTabs.Count - ClosedTabLimit);
    }

    /// <summary>The tab in the pane after this one's, or before it for the last.</summary>
    private Tab? Partner(Space space, Tab tab)
    {
        if (space.Split is not { } split || split.Tabs.IndexOf(tab.Id) is var at && at < 0) return null;
        var beside = split.Tabs.Skip(at + 1).Concat(split.Tabs.Take(at).Reverse());
        return beside.Select(id => TabsOf(space).FirstOrDefault(t => t.Id == id)).FirstOrDefault(t => t is not null);
    }

    private Tab? Neighbour(Tab tab, Space space)
    {
        var all = TabsOf(space).Where(t => t != tab).ToList();
        var policy = _settings().Tabs.AfterClose;
        if (policy == AfterClose.Recent) return all.Where(t => !t.IsBlank).MaxBy(t => t.LastActive);
        var tabs = space.Tabs.ToList();
        var i = tabs.IndexOf(tab);
        if (i < 0) return all.Where(t => t.IsAwake).MaxBy(t => t.LastActive);
        // Back to the page the link was on, while that's next to it.
        if (tab.Opener is { } opener && i > 0 && tabs[i - 1] == opener) return opener;
        var below = i + 1 < tabs.Count ? tabs[i + 1] : null;
        var above = i > 0 ? tabs[i - 1] : null;
        return policy == AfterClose.Above ? above ?? below : below ?? above;
    }

    /// <summary>A profile's history was cleared, which its closed and archived tabs are part of.</summary>
    public void ForgetClosed(Guid profile)
    {
        if (ClosedTabs.RemoveAll(t => t.ProfileId == profile) + ArchivedTabs.RemoveAll(t => t.ProfileId == profile) > 0) Notify();
    }

    public Tab? ReopenClosedTab()
    {
        if (ClosedTabs.Count == 0) return null;
        return ReopenClosedTab(ClosedTabs[^1]);
    }

    public Tab ReopenClosedTab(ClosedTab closed)
    {
        ClosedTabs.Remove(closed);
        return Reopen(closed);
    }

    public Tab ReopenArchived(ClosedTab archived)
    {
        ArchivedTabs.Remove(archived);
        return Reopen(archived with { Index = 0 });
    }

    private Tab Reopen(ClosedTab closed)
    {
        // Its own space, or one on the profile it was signed in to.
        var space = Spaces.FirstOrDefault(s => s.Id == closed.SpaceId) ?? Spaces.FirstOrDefault(s => s.ProfileId == closed.ProfileId) ?? CurrentSpace;
        var tab = new Tab { Url = closed.Url, Title = closed.Title, CustomTitle = closed.CustomTitle };
        tab.History.Restore(closed.History, closed.Url);
        space.TabItems.Insert(Math.Clamp(closed.Index, 0, space.TabItems.Count), tab);
        Notify();
        Select(tab);
        return tab;
    }

    /// <summary>Another tab at the same address, right under this one.</summary>
    public Tab Duplicate(Tab tab)
    {
        var space = SpaceOf(tab) ?? CurrentSpace;
        var copy = new Tab { Url = tab.Url, Title = tab.Title, CustomTitle = tab.CustomTitle, FaviconUrl = tab.FaviconUrl };
        copy.History.Restore(tab.History.Take(), tab.Url);
        if (SectionOf(tab) == Section.Tabs && space.Find(tab) is var (list, at, _)) list.Insert(at + 1, copy);
        else space.TabItems.Insert(0, copy);
        Notify();
        Select(copy);
        return copy;
    }

    /// <summary>Closes open tabs in the space other than the one showing.</summary>
    public void ClearTabs(Space space) =>
        Batch(() => { foreach (var tab in space.Tabs.Where(t => t.Id != space.SelectedId).ToList()) Close(tab); });

    /// <summary>What two tabs must share to count as duplicates: the whole address, with its fragment only where that looks like
    /// an app's route.</summary>
    public static string DuplicateKey(string url)
    {
        if (!Uri.TryCreate(url, UriKind.Absolute, out var uri)) return url;
        return uri.Fragment.StartsWith("#/") || uri.Fragment.StartsWith("#!") ? uri.AbsoluteUri : uri.GetLeftPart(UriPartial.Query);
    }

    public IReadOnlyList<Tab> DuplicatesToClose()
    {
        var space = CurrentSpace;
        var visible = VisibleTabs;
        var tabs = space.Tabs.ToHashSet();
        return [.. TabsOf(space).Where(t => !t.IsBlank).GroupBy(t => DuplicateKey(t.Url!)).Where(g => g.Count() > 1).SelectMany(g =>
        {
            var keep = g.FirstOrDefault(t => t.Id == space.SelectedId) ?? g.FirstOrDefault(t => !tabs.Contains(t)) ?? g.MaxBy(t => t.LastActive);
            return g.Where(t => t != keep && tabs.Contains(t) && !t.IsPlaying && !visible.Contains(t));
        })];
    }

    public void SelectAdjacent(int offset)
    {
        var tabs = TabsOf(CurrentSpace).ToList();
        if (tabs.Count == 0) return;
        var i = SelectedTab is { } tab ? tabs.IndexOf(tab) : -1;
        Select(tabs[i < 0 ? 0 : ((i + offset) % tabs.Count + tabs.Count) % tabs.Count]);
    }

    /// <summary>Ctrl+1 to 8 by place in the sidebar, Ctrl+9 the last.</summary>
    public void SelectNumber(int n)
    {
        var tabs = TabsOf(CurrentSpace).ToList();
        if (n == 9 ? tabs.LastOrDefault() is { } last : (last = tabs.ElementAtOrDefault(n - 1)!) is not null) Select(last);
    }

    // MARK: Moving

    public void Move(Tab tab, Section section, int index = int.MaxValue, Space? space = null, Folder? folder = null)
    {
        var from = SpaceOf(tab);
        if (section == Section.Pinned && IsUnified) section = Section.Tabs;
        space ??= (folder is null ? null : SpaceOf(folder)) ?? from ?? CurrentSpace;
        if (folder is not null && section != Section.Favorites) section = space.IsTabFolder(folder) ? Section.Tabs : Section.Pinned;
        var was = SectionOf(tab);
        var wasProfile = ProfileOf(tab);
        var list = ListOf(section, space, folder);
        // Taking it out first moves what's after it up one.
        var old = IndexIn(list, tab);
        if (old >= 0 && old < index) index--;
        Detach(tab);
        Insert(list, index, tab);
        if (section == Section.Tabs) { if (!IsUnified || was == Section.Favorites) tab.HomeUrl = null; }
        else tab.HomeUrl ??= tab.Url;
        var destination = ProfileOf(space);
        // Another profile has other cookies, so the page has to load again there.
        if (destination.Id != wasProfile.Id) Released?.Invoke(tab);
        // It may have been showing in a space it isn't in any more: its own, or for a favourite any on its profile.
        var wasShown = false;
        foreach (var other in Spaces.Where(s => s.SelectedId == tab.Id && !TabsOf(s).Contains(tab)).ToList())
        {
            other.SelectedId = Neighbour(tab, other)?.Id;
            wasShown |= other == CurrentSpace;
        }
        PruneSplits();
        Notify();
        if (wasShown) SelectionChanged?.Invoke(null);
    }

    public void Move(Folder folder, int index, Space? space = null, Folder? into = null)
    {
        if (into is not null && (into == folder || folder.AllFolders.Contains(into))) return;
        var from = SpaceOf(folder) ?? CurrentSpace;
        space ??= from;
        var list = into?.Items ?? (IsUnified ? space.TabItems : space.Pinned);
        var old = list.IndexOf(folder);
        if (old >= 0 && old < index) index--;
        Detach(folder, from);
        list.Insert(Math.Clamp(index, 0, list.Count), folder);
        if (!IsUnified) foreach (var tab in folder.AllTabs) tab.HomeUrl ??= tab.Url;
        if (from.ProfileId != space.ProfileId) foreach (var tab in folder.AllTabs) Released?.Invoke(tab);
        var wasShown = from != space && folder.AllTabs.Any(t => t.Id == from.SelectedId);
        if (wasShown) from.SelectedId = from.AllTabs.FirstOrDefault()?.Id;
        PruneSplits();
        Notify();
        if (wasShown && from == CurrentSpace) SelectionChanged?.Invoke(null);
    }

    /// <summary>Up or down among what's beside it.</summary>
    public void MoveBy(Folder folder, int offset)
    {
        if (SpaceOf(folder)?.Find(folder) is not var (list, at, _) || at + offset < 0 || at + offset >= list.Count) return;
        list.RemoveAt(at);
        list.Insert(at + offset, folder);
        Notify();
    }

    /// <summary>Out of the folder it's in, to just below it.</summary>
    public void TakeOut(PinnedItem item)
    {
        if ((item is Tab t ? SpaceOf(t) : SpaceOf((Folder)item)) is not { } space || space.Find(item) is not { Folder: { } parent } || space.Find(parent) is not var (list, at, outer)) return;
        if (item is Tab tab) Move(tab, space.IsTabFolder(parent) ? Section.Tabs : Section.Pinned, at + 1, space, outer);
        else Move((Folder)item, at + 1, space, outer);
    }

    // MARK: Several at once

    private readonly HashSet<Tab> _marked = [];
    private Tab? _markedFrom;
    /// <summary>Picked with Ctrl or Shift, to be moved or closed together.</summary>
    public bool IsMarked(Tab tab) => _marked.Contains(tab);
    public int MarkedCount => _marked.Count;
    public bool ClearMarks()
    {
        if (_marked.Count == 0) return false;
        _marked.Clear();
        Notify();
        return true;
    }

    /// <summary>A click on a tab: with Ctrl it joins those picked or leaves them, with Shift everything from the last one is.</summary>
    public void Click(Tab tab, bool ctrl, bool shift)
    {
        if (ctrl)
        {
            if (_marked.Count == 0 && SelectedTab is { } current) _marked.Add(current);
            if (!_marked.Remove(tab)) _marked.Add(tab);
            _markedFrom = tab;
        }
        else if (shift)
        {
            var all = TabsOf(CurrentSpace).ToList();
            var (a, b) = (all.IndexOf(_markedFrom ?? SelectedTab ?? tab), all.IndexOf(tab));
            if (a < 0) _marked.Add(tab);
            else { _marked.Clear(); _marked.UnionWith(all[Math.Min(a, b)..(Math.Max(a, b) + 1)]); }
        }
        else { Select(tab); return; }
        Notify();
    }

    /// <summary>The ones picked, in the sidebar's order, if this is one of them; otherwise only this.</summary>
    public IReadOnlyList<Tab> Together(Tab tab) => _marked.Count > 1 && _marked.Contains(tab) && TabsOf(CurrentSpace).Where(_marked.Contains).ToList() is { Count: > 0 } all ? all : [tab];

    public void Move(IReadOnlyList<Tab> tabs, Section section, int index = int.MaxValue, Space? space = null, Folder? folder = null) => Batch(() =>
    {
        // One moved from above takes its place away from the ones after it.
        foreach (var tab in tabs)
        {
            Move(tab, section, index, space, folder);
            if (index != int.MaxValue && SpaceOf(tab)?.Find(tab) is var (_, at, _)) index = at + 1;
            else if (index != int.MaxValue && section == Section.Favorites) index = ProfileOf(tab).Favorites.IndexOf(tab) + 1;
        }
        _marked.Clear();
    });

    /// <summary>Takes tabs dragged here from another window. Their pages load again: a web view can't change windows.</summary>
    public void Receive(IReadOnlyList<Tab> tabs, Browser from, Section section, int index = int.MaxValue, Folder? folder = null)
    {
        if (from == this || IsPrivate || from.IsPrivate) return;
        // One with changes nobody saved stays where it is until the user has answered for them, and comes then.
        tabs = [.. tabs.Where(t => from.SectionOf(t) is not null && from.MayClose?.Invoke(t, CloseReason.Unattended, () => Take([t], from, section, index, folder)) != false)];
        from._marked.Clear();
        Take(tabs, from, section, index, folder);
    }

    private void Take(IReadOnlyList<Tab> tabs, Browser from, Section section, int index, Folder? folder)
    {
        tabs = [.. tabs.Where(t => from.SectionOf(t) is not null)];
        if (tabs.Count == 0) return;
        from.Batch(() => { foreach (var tab in tabs) from.RemoveNow(tab, record: false); });
        if (folder is not null && SpaceOf(folder) is null) folder = null;
        Batch(() =>
        {
            foreach (var tab in tabs) (tab.HomeUrl, tab.Opener) = (null, null);
            CurrentSpace.TabItems.AddRange(tabs);
            Move(tabs, section, index, CurrentSpace, folder);
        });
        Select(tabs[0]);
    }

    public void Close(IReadOnlyList<Tab> tabs) => Batch(() =>
    {
        _marked.Clear();
        // The one to show next is chosen first, or each on the way there would load its page.
        if (SelectedTab is { } shown && tabs.Contains(shown) && SectionOf(shown) == Section.Tabs)
        {
            var all = CurrentSpace.Tabs.ToList();
            var at = all.IndexOf(shown);
            if ((all.Skip(at).FirstOrDefault(t => !tabs.Contains(t)) ?? all.Take(at).LastOrDefault(t => !tabs.Contains(t))) is { } next) Select(next);
        }
        foreach (var tab in tabs) Close(tab);
    });

    private object ListOf(Section section, Space space, Folder? folder) => section switch
    {
        Section.Favorites => ProfileOf(space).Favorites,
        Section.Tabs => folder?.Items ?? space.TabItems,
        _ => folder?.Items ?? space.Pinned,
    };

    private static int IndexIn(object list, Tab tab) => list is List<Tab> tabs ? tabs.IndexOf(tab) : ((List<PinnedItem>)list).IndexOf(tab);

    private static void Insert(object list, int index, Tab tab)
    {
        if (list is List<Tab> tabs) tabs.Insert(Math.Clamp(index, 0, tabs.Count), tab);
        else ((List<PinnedItem>)list).Insert(Math.Clamp(index, 0, ((List<PinnedItem>)list).Count), tab);
    }

    private void Detach(Tab tab)
    {
        foreach (var profile in Profiles) profile.Favorites.Remove(tab);
        foreach (var space in Spaces)
        {
            space.TabItems.Remove(tab);
            space.Pinned.Remove(tab);
            foreach (var folder in space.AllFolders.ToList()) folder.Items.Remove(tab);
        }
    }

    private static void Detach(Folder folder, Space space)
    {
        space.Pinned.Remove(folder);
        space.TabItems.Remove(folder);
        foreach (var other in space.AllFolders.ToList()) other.Items.Remove(folder);
    }

    /// <summary>In one list there's nothing to pin to but the favourites.</summary>
    public void TogglePin(Tab tab)
    {
        if (IsUnified) Move(tab, SectionOf(tab) == Section.Favorites ? Section.Tabs : Section.Favorites, SectionOf(tab) == Section.Favorites ? 0 : int.MaxValue);
        else Move(tab, SectionOf(tab) == Section.Tabs ? Section.Pinned : Section.Tabs, SectionOf(tab) == Section.Tabs ? int.MaxValue : 0);
    }

    /// <summary>A pinned tab's page becomes the one it goes back to.</summary>
    public void SetHome(Tab tab) { tab.HomeUrl = tab.Url; Notify(); }

    /// <summary>Unpins and closes a tab wherever it is.</summary>
    public void Remove(Tab tab, bool record = true)
    {
        if (SectionOf(tab) is not null && MayClose?.Invoke(tab, CloseReason.ByUser, () => RemoveNow(tab, record)) != false) RemoveNow(tab, record);
    }

    private void RemoveNow(Tab tab, bool record)
    {
        if (SectionOf(tab) is null) return;
        if (SectionOf(tab) != Section.Tabs)
        {
            var space = SpaceOf(tab) ?? CurrentSpace;
            Detach(tab);
            space.TabItems.Insert(0, tab);
        }
        CloseNow(tab, record);
    }

    // MARK: Folders

    public Folder AddFolder(Space? space = null, Folder? into = null, string name = "New Folder", IEnumerable<Tab>? tabs = null)
    {
        space ??= CurrentSpace;
        var moving = tabs?.ToList() ?? [];
        var names = space.AllFolders.Select(f => f.Name).ToHashSet();
        for (var (n, given) = (2, name); names.Contains(name); n++) name = $"{given} {n}";
        var folder = new Folder { Name = name };
        // One made from tabs takes the first one's place, if that's in the same section.
        var list = into?.Items ?? (IsUnified ? space.TabItems : space.Pinned);
        var place = moving.Count > 0 ? list.FindIndex(i => i == moving[0] || i is Folder f && f.AllTabs.Contains(moving[0])) : -1;
        list.Insert(place < 0 ? list.Count : list[place] is Folder ? place + 1 : place, folder);
        if (moving.Count > 0) Batch(() => Move(moving, Section.Pinned, int.MaxValue, space, folder));
        Notify();
        return folder;
    }

    /// <summary>Closes what's in a folder of open tabs, and takes the folder away.</summary>
    public void CloseTabs(Folder folder) => Batch(() => { Close([.. folder.AllTabs]); Ungroup(folder); });

    /// <summary>Takes the folder away and leaves what was in it where it stood.</summary>
    public void Ungroup(Folder folder)
    {
        if (SpaceOf(folder) is not { } space) return;
        var (list, index, _) = space.Find(folder)!.Value;
        list.RemoveAt(index);
        list.InsertRange(index, folder.Items);
        Notify();
    }

    public void Delete(Folder folder)
    {
        if (SpaceOf(folder) is not { } space) return;
        var previous = SelectedTab;
        var tabs = folder.AllTabs.ToList();
        // Where the folder is, if that's among the open tabs, which is where they'd come back.
        var index = Math.Max(0, space.TabItems.FindIndex(i => i is Folder f && (f == folder || f.AllFolders.Contains(folder))));
        Detach(folder, space);
        // The first one last, so that it's the first to come back.
        foreach (var tab in tabs.AsEnumerable().Reverse()) Record(tab, space, index);
        foreach (var tab in tabs)
        {
            RemoveFromSplits(tab);
            Released?.Invoke(tab);
        }
        if (tabs.Any(t => t.Id == space.SelectedId)) space.SelectedId = space.Tabs.FirstOrDefault()?.Id;
        Notify();
        if (previous is not null && tabs.Contains(previous)) SelectionChanged?.Invoke(null);
    }

    public void Edited() => Notify();

    /// <summary>After sync has changed the lists: lets go of pages that are gone or now belong to another profile, and says so
    /// if another tab is on screen.</summary>
    internal void Settle(IEnumerable<(Tab Tab, Guid Profile)> before, Tab? selected)
    {
        var here = AllTabs.ToHashSet();
        foreach (var space in Spaces) if (space.SelectedId is { } id && TabsOf(space).All(t => t.Id != id)) space.SelectedId = null;
        PruneSplits();
        foreach (var (tab, profile) in before) if (!here.Contains(tab) || ProfileOf(tab).Id != profile) Released?.Invoke(tab);
        SelectionChanged?.Invoke(selected is not null && here.Contains(selected) ? selected : null);
    }

    // MARK: Spaces and profiles

    public void EnsureSpace()
    {
        if (Spaces.Count == 0)
            Spaces.Add(new Space { Name = IsPrivate ? "Incognito" : "Home", Icon = IsPrivate ? "eyeglasses" : "bookmark.fill", ProfileId = Profiles[0].Id, Color = IsPrivate ? "#1A1A1D" : Look.SpaceColors[0] });
        CurrentIndex = Math.Clamp(CurrentIndex, 0, Spaces.Count - 1);
    }

    public void SetCurrentIndex(int index) => CurrentIndex = index;

    public void SwitchSpace(int index)
    {
        if (index < 0 || index >= Spaces.Count || index == CurrentIndex) return;
        var previous = SelectedTab;
        Looked();
        _marked.Clear();
        CurrentIndex = index;
        if (SelectedTab is { } tab) tab.LastActive = DateTimeOffset.UtcNow;
        Notify();
        SelectionChanged?.Invoke(previous);
    }

    public void SwitchSpaceBy(int offset) => SwitchSpace(CurrentIndex + offset);

    public Space AddSpace(string? name = null, Guid? profile = null)
    {
        var used = Spaces.Select(s => s.Color).ToHashSet();
        var icons = Spaces.Select(s => s.Icon).ToHashSet();
        var space = new Space
        {
            Name = name ?? $"Space {Spaces.Count + 1}", ProfileId = profile ?? CurrentSpace.ProfileId,
            Color = Look.SpaceColors.FirstOrDefault(c => !used.Contains(c)) ?? Look.SpaceColors[0],
            Icon = Look.SpaceIcons.FirstOrDefault(i => !icons.Contains(i)) ?? Look.SpaceIcons[0],
        };
        Spaces.Insert(CurrentIndex + 1, space);
        SwitchSpace(CurrentIndex + 1);
        return space;
    }

    public void MoveSpace(int from, int to)
    {
        if (from == to || from < 0 || from >= Spaces.Count || to < 0 || to >= Spaces.Count) return;
        var current = CurrentSpace;
        var space = Spaces[from];
        Spaces.RemoveAt(from);
        Spaces.Insert(to, space);
        CurrentIndex = Spaces.IndexOf(current);
        Notify();
    }

    public bool Delete(Space space)
    {
        if (Spaces.Count < 2) return false;
        var previous = SelectedTab;
        var wasCurrent = space == CurrentSpace;
        var current = CurrentSpace;
        var tabs = space.AllTabs.ToList();
        var index = Spaces.IndexOf(space);
        Spaces.Remove(space);
        CurrentIndex = wasCurrent ? Math.Min(index, Spaces.Count - 1) : Spaces.IndexOf(current);
        foreach (var tab in tabs) Released?.Invoke(tab);
        Notify();
        if (wasCurrent) SelectionChanged?.Invoke(previous is not null && tabs.Contains(previous) ? null : previous);
        return true;
    }

    public Profile AddProfile(string name = "New Profile")
    {
        var profile = new Profile { Name = name, Icon = "person.fill" };
        Profiles.Add(profile);
        Notify();
        return profile;
    }

    public void SetProfile(Space space, Profile profile)
    {
        if (space.ProfileId == profile.Id) return;
        // A favourite of the old profile can't show in it any more, and its pages load again with the new one's cookies.
        if (space.SelectedId is { } id && ProfileOf(space).Favorites.Any(t => t.Id == id)) space.SelectedId = space.Tabs.FirstOrDefault()?.Id;
        space.ProfileId = profile.Id;
        PruneSplits();
        foreach (var tab in space.AllTabs.ToList()) Released?.Invoke(tab);
        Notify();
        if (space == CurrentSpace) SelectionChanged?.Invoke(null);
    }

    /// <summary>A window opened again takes the profiles as they are now: names may have changed, and what one lost goes to the first.</summary>
    public void Adopt(IReadOnlyList<Profile> profiles)
    {
        var old = Profiles.ToList();
        Profiles.Clear();
        foreach (var profile in profiles)
        {
            var mine = new Profile { Id = profile.Id, Name = profile.Name, Icon = profile.Icon };
            if (old.FirstOrDefault(p => p.Id == profile.Id) is { } was) mine.Favorites.AddRange(was.Favorites);
            if (Spaces.Any(s => s.ProfileId == profile.Id)) Profiles.Add(mine);
        }
        if (Profiles.Count == 0) Profiles.Add(new Profile { Id = profiles[0].Id, Name = profiles[0].Name, Icon = profiles[0].Icon });
        foreach (var space in Spaces.Where(s => Profiles.All(p => p.Id != s.ProfileId))) space.ProfileId = Profiles[0].Id;
    }

    /// <summary>Its spaces go to the first of the others.</summary>
    public bool Delete(Profile profile)
    {
        if (Profiles.Count < 2) return false;
        var fallback = Profiles.First(p => p != profile);
        foreach (var space in Spaces.Where(s => s.ProfileId == profile.Id).ToList()) SetProfile(space, fallback);
        Profiles.Remove(profile);
        foreach (var tab in profile.Favorites) Released?.Invoke(tab);
        Notify();
        return true;
    }

    // MARK: Split view

    /// <summary>The split on screen: the selected tab's.</summary>
    public Split? VisibleSplit => CurrentSpace.Split is { } split && CurrentSpace.SelectedId is { } id && split.Tabs.Contains(id) ? split : null;

    public bool CanSplitWith(Tab other) => SelectedTab is { } selected && other != selected && VisibleSplit?.Tabs.Contains(other.Id) != true && TabsOf(CurrentSpace).Contains(other);

    /// <summary>Shows `other` beside the selected tab, in a pane of its own, and gives it the keyboard. With four panes it takes the next one.</summary>
    public bool SplitWith(Tab other)
    {
        if (!CanSplitWith(other)) return false;
        Looked();
        var selected = SelectedTab!;
        var split = VisibleSplit ?? Split.Of(selected.Id);
        var at = split.Tabs.IndexOf(selected.Id) + 1;
        if (split.Tabs.Count >= MaxPanes) split.Tabs[at % split.Tabs.Count] = other.Id;
        else { split.Tabs.Insert(at, other.Id); split.EvenOut(); }
        CurrentSpace.Split = split;
        Notify();
        Select(other);
        return true;
    }

    /// <summary>A tab dropped onto another in the list: the two side by side, the dropped one on the right.</summary>
    public void Pair(Tab dragged, Tab target)
    {
        if (!CanPair(dragged, target)) return;
        Looked();
        CurrentSpace.Split = Split.Of(target.Id, dragged.Id);
        Notify();
        Select(dragged);
    }

    public bool CanPair(Tab dragged, Tab target) => dragged != target && TabsOf(CurrentSpace) is var here && here.Contains(dragged) && here.Contains(target);

    public bool CanPlace(Tab tab) => SelectedTab is { } selected && TabsOf(CurrentSpace).Contains(tab) && (VisibleSplit is not null || tab != selected);

    /// <summary>A tab dropped on a pane takes it, or changes places with the one there. With a single page, it goes on that side of it.</summary>
    public void Place(Tab tab, int pane)
    {
        if (!CanPlace(tab)) return;
        Looked();
        if (VisibleSplit is { } split)
        {
            pane = Math.Clamp(pane, 0, split.Tabs.Count - 1);
            if (split.Tabs.IndexOf(tab.Id) is >= 0 and var at)
            {
                (split.Tabs[at], split.Tabs[pane]) = (split.Tabs[pane], split.Tabs[at]);
                (split.Weights[at], split.Weights[pane]) = (split.Weights[pane], split.Weights[at]);
            }
            else split.Tabs[pane] = tab.Id;
        }
        else CurrentSpace.Split = pane == 0 ? Split.Of(tab.Id, SelectedTab!.Id) : Split.Of(SelectedTab!.Id, tab.Id);
        Notify();
        Select(tab);
    }

    /// <summary>Back to one page: the selected one. The others stay open.</summary>
    public void CloseSplit()
    {
        if (CurrentSpace.Split is null) return;
        Looked();
        CurrentSpace.Split = null;
        Notify();
        SelectionChanged?.Invoke(SelectedTab);
    }

    public void LeaveSplit(Tab tab)
    {
        var selected = SelectedTab;
        Looked();
        if (selected == tab && Partner(CurrentSpace, tab) is { } partner) CurrentSpace.SelectedId = partner.Id;
        RemoveFromSplits(tab);
        Notify();
        SelectionChanged?.Invoke(selected);
    }

    public void SwapSplit()
    {
        if (CurrentSpace.Split is not { } split) return;
        split.Tabs.Reverse();
        split.Weights.Reverse();
        Notify();
        SelectionChanged?.Invoke(SelectedTab);
    }

    public void FocusOtherPane()
    {
        if (CurrentSpace.Split is not { } split || SelectedTab is not { } selected || !split.Tabs.Contains(selected.Id)) return;
        var next = split.Tabs[(split.Tabs.IndexOf(selected.Id) + 1) % split.Tabs.Count];
        if (TabsOf(CurrentSpace).FirstOrDefault(t => t.Id == next) is { } tab) Select(tab);
    }

    private void RemoveFromSplits(Tab tab)
    {
        foreach (var space in Spaces.Where(s => s.Split?.Tabs.Contains(tab.Id) == true))
        {
            var i = space.Split!.Tabs.IndexOf(tab.Id);
            space.Split.Tabs.RemoveAt(i);
            space.Split.EvenOut();
            if (space.Split.Tabs.Count < 2) space.Split = null;
        }
    }

    private void PruneSplits()
    {
        foreach (var space in Spaces.Where(s => s.Split is not null))
        {
            var here = TabsOf(space).Select(t => t.Id).ToHashSet();
            if (space.Split!.Tabs.RemoveAll(id => !here.Contains(id)) == 0) continue;
            space.Split.EvenOut();
            if (space.Split.Tabs.Count < 2) space.Split = null;
        }
    }

    // MARK: Idle tabs

    /// <summary>Background tabs whose web view can go: not looked at for as long as Settings says, and not doing anything.</summary>
    public IReadOnlyList<Tab> TabsToUnload(DateTimeOffset now)
    {
        var minutes = _settings().General.SleepAfterMinutes;
        if (minutes <= 0) return [];
        var visible = VisibleTabs;
        return [.. AllTabs.Where(t => t.IsAwake && !visible.Contains(t) && !t.IsBusy && now - t.LastActive > TimeSpan.FromMinutes(minutes))];
    }

    /// <summary>Whether a tab with a changed text editor in it may be unloaded all the same. Web apps like Google Docs keep theirs changed for ever, and save
    /// it themselves.</summary>
    public bool IsLongIdle(Tab tab, DateTimeOffset now) => now - tab.LastActive > TimeSpan.FromMinutes(Math.Max(_settings().General.SleepAfterMinutes * 2, 120));

    /// <summary>Open tabs left unviewed for as long as Settings says, which aren't doing anything or part of a split.</summary>
    public IReadOnlyList<Tab> TabsToArchive(DateTimeOffset now)
    {
        var hours = _settings().Tabs.CloseIdleAfterHours;
        if (hours <= 0 || IsPrivate) return [];
        var visible = VisibleTabs;
        var split = Spaces.SelectMany(s => s.Split?.Tabs ?? []).ToHashSet();
        return [.. Spaces.SelectMany(s => s.Tabs).Where(t => !visible.Contains(t) && !split.Contains(t.Id) && !t.IsBusy && now - t.LastActive > TimeSpan.FromHours(hours))];
    }

    /// <summary>Closes tabs and puts them in the archive, and drops what's been there 30 days.</summary>
    /// <param name="keeper">Whose archive: the main window's for all, as the history page shows that one.</param>
    public void Archive(IReadOnlyList<Tab> tabs, DateTimeOffset now, Browser? keeper = null)
    {
        keeper ??= this;
        var count = keeper.ArchivedTabs.Count;
        keeper.ArchivedTabs.RemoveAll(t => now - t.ClosedAt > ArchiveKeptFor);
        Batch(() =>
        {
            foreach (var tab in tabs)
            {
                if (SpaceOf(tab) is not { } space) continue;
                var archived = new ClosedTab { Url = tab.Url, Title = tab.DisplayTitle, SpaceId = space.Id, ProfileId = space.ProfileId, ClosedAt = now, History = tab.History.Take() };
                Close(tab, record: false, CloseReason.Idle);
                // Not when something in it kept it open.
                if (SectionOf(tab) is null && !tab.IsBlank) keeper.ArchivedTabs.Add(archived);
            }
        });
        if (keeper.ArchivedTabs.Count > ArchiveLimit) keeper.ArchivedTabs.RemoveRange(0, keeper.ArchivedTabs.Count - ArchiveLimit);
        if (keeper != this && keeper.ArchivedTabs.Count != count) keeper.Notify();
    }
}
