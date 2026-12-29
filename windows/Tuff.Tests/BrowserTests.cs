public class BrowserTests
{
    private readonly AppSettings _settings = new();
    private readonly Browser _browser;
    private readonly List<Tab> _released = [];

    public BrowserTests()
    {
        _browser = new Browser(() => _settings);
        _browser.Released += _released.Add;
    }

    private Tab Open(string name) { _settings.Tabs.NewTabPosition = NewTabPosition.Bottom; return _browser.NewTab($"https://{name}.example/"); }

    [Fact]
    public void NewTabsGoWhereSettingsSayAndLinksUnderTheirPage()
    {
        var a = Open("a"); var b = Open("b");
        _settings.Tabs.NewTabPosition = NewTabPosition.Top;
        var c = _browser.NewTab("https://c.example/");
        Assert.Equal([c, a, b], _browser.CurrentSpace.Tabs);
        var one = _browser.NewTab("https://one.example/", select: false, opener: a);
        var two = _browser.NewTab("https://two.example/", select: false, opener: a);
        Assert.Equal([c, a, one, two, b], _browser.CurrentSpace.Tabs);
        Assert.Equal(c, _browser.SelectedTab);
    }

    [Theory]
    [InlineData(AfterClose.Below, "c")]
    [InlineData(AfterClose.Above, "a")]
    [InlineData(AfterClose.Recent, "a")]
    public void ClosingShowsTheTabSettingsSay(AfterClose policy, string expected)
    {
        var a = Open("a"); var b = Open("b"); Open("c");
        _browser.Select(a);
        _browser.Select(b);
        _settings.Tabs.AfterClose = policy;
        _browser.Close(b);
        Assert.Equal($"https://{expected}.example/", _browser.SelectedTab!.Url);
        Assert.Contains(b, _released);
    }

    [Fact]
    public void ClosingALinkGoesBackToThePageItWasOn()
    {
        var a = Open("a"); Open("b");
        var link = _browser.NewTab("https://link.example/", opener: a);
        _browser.Close(link);
        Assert.Equal(a, _browser.SelectedTab);
    }

    [Fact]
    public void ClosedTabsComeBackWhereTheyWere()
    {
        var a = Open("a"); var b = Open("b"); var c = Open("c");
        _browser.Close(b);
        var again = _browser.ReopenClosedTab()!;
        Assert.Equal([a, again, c], _browser.CurrentSpace.Tabs);
        Assert.Equal("https://b.example/", again.Url);
        Assert.Null(_browser.ReopenClosedTab());
    }

    [Fact]
    public void ClosingAPinnedTabSendsItHome()
    {
        var a = Open("a"); Open("b");
        _browser.Select(a);
        _browser.TogglePin(a);
        Assert.Equal(Section.Pinned, _browser.SectionOf(a));
        a.Url = "https://a.example/elsewhere";
        Assert.True(a.HasLeftHome);
        _browser.Close(a);
        Assert.Equal(Section.Pinned, _browser.SectionOf(a));
        Assert.Equal("https://a.example/", a.Url);
        Assert.Contains(a, _released);
        Assert.NotEqual(a, _browser.SelectedTab);
    }

    [Fact]
    public void MovingWithinAListCountsPlacesBeforeTheMove()
    {
        var a = Open("a"); var b = Open("b"); var c = Open("c");
        _browser.Move(a, Section.Tabs, 2);
        Assert.Equal([b, a, c], _browser.CurrentSpace.Tabs);
        _browser.Move(c, Section.Tabs, 0);
        Assert.Equal([c, b, a], _browser.CurrentSpace.Tabs);
    }

    [Fact]
    public void FavouritesAndFoldersHoldTabs()
    {
        var a = Open("a"); var b = Open("b"); var c = Open("c");
        _browser.Move(a, Section.Favorites);
        Assert.Equal([a], _browser.CurrentProfile.Favorites);
        var outer = _browser.AddFolder(name: "Outer", tabs: [b]);
        var inner = _browser.AddFolder(into: outer, name: "Inner", tabs: [c]);
        Assert.Empty(_browser.CurrentSpace.Tabs);
        Assert.Equal([b, c], outer.AllTabs);
        // A folder can't go into itself.
        _browser.Move(outer, 0, into: inner);
        Assert.Contains(outer, _browser.CurrentSpace.Pinned);
        _browser.Ungroup(outer);
        Assert.Equal([b, inner], _browser.CurrentSpace.Pinned);
        _browser.Delete(inner);
        Assert.Contains(c, _released);
        Assert.Equal([b], _browser.CurrentSpace.Pinned);
    }

    [Fact]
    public void ATabMovedToAnotherProfileLoadsAgain()
    {
        var a = Open("a"); Open("b");
        var work = _browser.AddProfile("Work");
        var home = _browser.CurrentSpace;
        var space = _browser.AddSpace("Work", work.Id);
        _browser.Move(a, Section.Tabs, 0, space);
        Assert.Contains(a, _released);
        Assert.Equal([a], space.Tabs);
        Assert.Equal(work, _browser.ProfileOf(a));
        Assert.True(_browser.Delete(work));
        Assert.Equal(home.ProfileId, space.ProfileId);
        Assert.False(_browser.Delete(_browser.Profiles[0]));
    }

    [Fact]
    public void SplitsFollowTheirTabs()
    {
        var a = Open("a"); var b = Open("b"); var c = Open("c");
        Assert.True(_browser.SplitWith(a));
        Assert.Equal([c, a], _browser.VisibleTabs);
        Assert.True(_browser.SplitWith(b));
        Assert.Equal([c, a, b], _browser.VisibleTabs);
        Assert.Equal(1, _browser.CurrentSpace.Split!.Weights.Sum(), 6);
        _browser.Close(c);
        Assert.Equal([a, b], _browser.VisibleTabs);
        _browser.FocusOtherPane();
        Assert.Equal(a, _browser.SelectedTab);
        _browser.LeaveSplit(a);
        Assert.Null(_browser.CurrentSpace.Split);
        Assert.Equal([b], _browser.VisibleTabs);
        _browser.Place(a, 0);
        Assert.Equal([a, b], _browser.VisibleTabs);
        _browser.Place(b, 0);
        Assert.Equal([b, a], _browser.VisibleTabs);
        var d = Open("d");
        _browser.Pair(a, d);
        Assert.Equal([d, a], _browser.VisibleTabs);
        Assert.Equal(a, _browser.SelectedTab);
    }

    [Fact]
    public void TabsMoveBetweenWindows()
    {
        var a = Open("a"); var b = Open("b"); var c = Open("c");
        _browser.Move(b, Section.Pinned);
        var other = new Browser(() => _settings);
        var there = other.NewTab("https://there.example/");
        other.Receive([b, c], _browser, Section.Tabs, 0);
        Assert.Equal([a], _browser.CurrentSpace.AllTabs);
        Assert.Equal([b, c, there], other.CurrentSpace.Tabs);
        Assert.Null(b.HomeUrl);
        Assert.Equal("https://b.example/", b.Url);
        Assert.Equal(b, other.SelectedTab);
        Assert.Empty(_browser.ClosedTabs);
        Assert.Contains(c, _released);
    }

    [Fact]
    public void DuplicatesKeepTheOneShowing()
    {
        var a = Open("same"); var b = Open("same"); var other = Open("same");
        other.Url = "https://same.example/#/inbox";
        b.Url = "https://same.example/#part";
        _browser.Select(b);
        Assert.Equal([a], _browser.DuplicatesToClose());
    }

    [Fact]
    public void IdleTabsAreArchivedAndCanComeBack()
    {
        var a = Open("a"); var b = Open("b");
        _settings.Tabs.CloseIdleAfterHours = 12;
        var later = DateTimeOffset.UtcNow.AddHours(13);
        Assert.Empty(_browser.TabsToArchive(DateTimeOffset.UtcNow));
        a.UsesMicrophone = true;
        Assert.Empty(_browser.TabsToArchive(later));
        a.UsesMicrophone = false;
        Assert.Equal([a], _browser.TabsToArchive(later));
        // One that won't close isn't in two places.
        _browser.MayClose = (_, how, _) => how != CloseReason.Idle;
        _browser.Archive([a], later);
        Assert.Empty(_browser.ArchivedTabs);
        Assert.Equal([a, b], _browser.CurrentSpace.Tabs);
        _browser.MayClose = null;
        _browser.Archive([a], later);
        Assert.Equal([b], _browser.CurrentSpace.Tabs);
        Assert.Empty(_browser.ClosedTabs);
        _browser.ReopenArchived(_browser.ArchivedTabs[0]);
        Assert.Equal(a.Url, _browser.SelectedTab!.Url);
        Assert.Empty(_browser.ArchivedTabs);
    }

    [Fact]
    public void AnotherWindowsIdleTabsGoInTheMainOnesArchive()
    {
        var other = new Browser(() => _settings);
        other.Adopt(_browser.Profiles);
        var tab = other.NewTab("https://a.example/");
        var said = 0;
        _browser.Changed += () => said++;
        other.Archive([tab], DateTimeOffset.UtcNow, _browser);
        Assert.Empty(other.AllTabs);
        Assert.Empty(other.ArchivedTabs);
        Assert.Equal(1, said);
        Assert.Equal(tab.Url, _browser.ReopenArchived(_browser.ArchivedTabs[0]).Url);
    }

    [Fact]
    public void TabsBesideAnotherAreNotIdle()
    {
        var a = Open("a"); var b = Open("b"); Open("c");
        _settings.Tabs.CloseIdleAfterHours = 12;
        _browser.Pair(a, b);
        _browser.AddSpace();
        Assert.Equal(["https://c.example/"], _browser.TabsToArchive(DateTimeOffset.UtcNow.AddHours(13)).Select(t => t.Url));
    }

    [Fact]
    public void EveryPaneWasLookedAtTillItWasLeft()
    {
        var a = Open("a"); var b = Open("b"); var c = Open("c");
        _browser.Pair(a, b);
        _settings.General.SleepAfterMinutes = 30;
        // An hour side by side, and then each way of leaving.
        void Check(Action leave, params Tab[] left)
        {
            foreach (var tab in new[] { a, b, c }) (tab.IsAwake, tab.LastActive) = (true, DateTimeOffset.UtcNow.AddHours(-1));
            leave();
            foreach (var tab in left) Assert.DoesNotContain(tab, _browser.TabsToUnload(DateTimeOffset.UtcNow));
        }
        Check(() => _browser.Select(c), a, b);
        _browser.Select(a);
        Check(() => _browser.AddSpace(), a, b);
        _browser.Select(a);
        Check(() => _browser.LeaveSplit(b), b);
        _browser.Pair(a, b);
        Check(() => _browser.Place(c, 0), a);
        _browser.Pair(a, b);
        Check(_browser.CloseSplit, a, b);
    }

    [Fact]
    public void UnloadingWaitsLongerForAChangedEditor()
    {
        var a = Open("a"); Open("b");
        a.IsAwake = true;
        var now = a.LastActive;
        _settings.General.SleepAfterMinutes = 30;
        Assert.Empty(_browser.TabsToUnload(now.AddMinutes(29)));
        Assert.Equal([a], _browser.TabsToUnload(now.AddMinutes(31)));
        Assert.False(_browser.IsLongIdle(a, now.AddMinutes(119)));
        Assert.True(_browser.IsLongIdle(a, now.AddMinutes(121)));
        a.IsPlaying = true;
        Assert.Empty(_browser.TabsToUnload(now.AddMinutes(31)));
    }

    [Fact]
    public void AMovedFavouriteLeavesNoSpaceShowingIt()
    {
        var a = Open("a"); var b = Open("b");
        _browser.Move(a, Section.Favorites);
        _browser.Select(a);
        var second = _browser.AddSpace();
        _browser.Select(a);
        Assert.Equal(a, _browser.SelectedTab);
        b.IsAwake = true;
        _browser.Move(a, Section.Tabs, 0, second);
        Assert.Equal(b.Id, _browser.Spaces[0].SelectedId);
        Assert.Equal(a, _browser.SelectedTab);
    }

    [Fact]
    public void ATabThatMayNotCloseStaysInItsWindow()
    {
        var a = Open("a"); var b = Open("b");
        _browser.Move(a, Section.Pinned);
        Action? goOn = null;
        _browser.MayClose = (tab, _, then) => { if (tab != a) return true; goOn = then; return false; };
        var other = new Browser(() => _settings);
        other.Receive([a, b], _browser, Section.Tabs, 0);
        Assert.Equal(Section.Pinned, _browser.SectionOf(a));
        Assert.DoesNotContain(a, other.AllTabs);
        Assert.Contains(b, other.AllTabs);
        // It moves once the user has answered, and only once.
        goOn!();
        goOn();
        Assert.Null(_browser.SectionOf(a));
        Assert.Equal([a, b], other.CurrentSpace.Tabs);
    }

    [Fact]
    public void ADeletedFoldersTabsCanBeReopened()
    {
        var a = Open("a"); var b = Open("b"); var c = Open("c");
        var folder = _browser.AddFolder(tabs: [a, b]);
        _browser.AddFolder(into: folder, tabs: [c]);
        _browser.Delete(folder);
        Assert.Empty(_browser.CurrentSpace.AllTabs);
        Assert.Equal([a.Url, b.Url, c.Url], Enumerable.Range(0, 3).Select(_ => _browser.ReopenClosedTab()!.Url));
        Assert.Null(_browser.ReopenClosedTab());
    }

    [Fact]
    public void ClearedHistoryTakesItsProfilesClosedTabs()
    {
        var first = _browser.CurrentProfile;
        _browser.Close(Open("a"));
        _browser.Archive([Open("b")], DateTimeOffset.UtcNow);
        _browser.SetProfile(_browser.AddSpace(), _browser.AddProfile("Work"));
        var c = Open("c");
        _browser.Close(c);
        _browser.ForgetClosed(first.Id);
        Assert.Equal([c.Url], _browser.ClosedTabs.Select(t => t.Url));
        Assert.Empty(_browser.ArchivedTabs);
    }

    [Fact]
    public void WhatWasAskedForHappensOnceTheUserHasAgreed()
    {
        var a = Open("a"); var b = Open("b"); var c = Open("c");
        _browser.Move(a, Section.Pinned);
        var goOn = new List<Action>();
        _browser.MayClose = (_, _, then) => { goOn.Add(then); return false; };
        _browser.Remove(a);
        _browser.Close(b, record: false);
        _browser.Close(c);
        Assert.Equal([a, b, c], _browser.CurrentSpace.AllTabs);
        foreach (var then in goOn) then();
        // Deleted, not only put to sleep, and one that wasn't to be recorded isn't.
        Assert.Empty(_browser.CurrentSpace.AllTabs);
        Assert.Equal([a.Url, c.Url], _browser.ClosedTabs.Select(t => t.Url));
    }

    [Fact]
    public void SwitchingSpacesKeepsEachOnesTab()
    {
        var a = Open("a");
        var space = _browser.AddSpace();
        Assert.Null(_browser.SelectedTab);
        var b = Open("b");
        Assert.Equal([b], space.Tabs);
        _browser.SwitchSpaceBy(-1);
        Assert.Equal(a, _browser.SelectedTab);
        _browser.Select(b);
        Assert.Equal(space, _browser.CurrentSpace);
        Assert.True(_browser.Delete(space));
        Assert.Equal(a, _browser.SelectedTab);
        Assert.False(_browser.Delete(_browser.CurrentSpace));
    }

    [Fact]
    public void OneListForEverythingAndBack()
    {
        var a = Open("a"); var b = Open("b"); var c = Open("c"); var d = Open("d");
        var space = _browser.CurrentSpace;
        _browser.TogglePin(a);
        var folder = _browser.AddFolder(tabs: [b]);
        _settings.Tabs.UnifiedTabArea = true;
        _browser.ApplyTabArea();
        Assert.Empty(space.Pinned);
        Assert.Equal([a, folder, c, d], space.TabItems);
        Assert.Equal([a, b, c, d], space.Tabs);
        Assert.Equal(Section.Tabs, _browser.SectionOf(b));
        // A folder made here takes the first tab's place, and tabs move in and out of it.
        var other = _browser.AddFolder(tabs: [c, d]);
        Assert.Equal([a, folder, other], space.TabItems);
        Assert.Equal("New Folder 2", other.Name);
        _browser.TakeOut(c);
        Assert.Equal([a, folder, other, c], space.TabItems);
        _browser.MoveBy(other, -1);
        Assert.Equal([a, other, folder, c], space.TabItems);
        // What's saved opens the same, and a link opens beside its page inside the folder.
        var link = _browser.NewTab("https://link.example/", select: false, opener: d);
        Assert.Equal([d, link], other.Items);
        var again = new Browser(() => _settings);
        Session.Restore(again, Session.Take(_browser, keepOpenTabs: true));
        Assert.Equal(space.Tabs.Select(t => t.Id), again.CurrentSpace.Tabs.Select(t => t.Id));
        Assert.Equal(4, again.CurrentSpace.TabItems.Count);
        Session.Restore(again, Session.Take(_browser, keepOpenTabs: false));
        Assert.Equal([a.Id, other.Id, folder.Id], again.CurrentSpace.TabItems.Select(i => i.Id));
        _settings.Tabs.UnifiedTabArea = false;
        _browser.ApplyTabArea();
        Assert.Equal([a, other, folder], space.Pinned);
        Assert.Equal([c], space.TabItems);
        Assert.Equal((a.Url, d.Url, null), (a.HomeUrl, d.HomeUrl, c.HomeUrl));
    }

    [Fact]
    public void SeveralTabsMoveAndCloseTogether()
    {
        var all = "abcdef".Select(n => Open(n.ToString())).ToArray();
        _browser.Select(all[1]);
        _browser.Click(all[3], ctrl: false, shift: true);
        Assert.Equal(all[1..4], _browser.Together(all[2]));
        Assert.Equal([all[5]], _browser.Together(all[5]));
        _browser.Click(all[2], ctrl: true, shift: false);
        Assert.Equal([all[1], all[3]], _browser.Together(all[1]));
        _browser.Move(_browser.Together(all[1]), Section.Tabs, 5);
        Assert.Equal([all[0], all[2], all[4], all[1], all[3], all[5]], _browser.CurrentSpace.Tabs);
        Assert.Equal(0, _browser.MarkedCount);
        _browser.Click(all[3], ctrl: true, shift: false);
        var woken = 0;
        _browser.SelectionChanged += _ => woken++;
        _browser.Close(_browser.Together(all[1]));
        Assert.Equal([all[0], all[2], all[4], all[5]], _browser.CurrentSpace.Tabs);
        Assert.Equal((all[5], 1), (_browser.SelectedTab, woken));
        _browser.Click(all[4], ctrl: true, shift: false);
        _browser.Move(_browser.Together(all[4]), Section.Favorites);
        Assert.Equal([all[4], all[5]], _browser.CurrentProfile.Favorites);
    }
}
