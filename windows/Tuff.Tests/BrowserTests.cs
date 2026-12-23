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
        Assert.True(_browser.SplitWith(b, 1));
        Assert.Equal([c, b, a], _browser.VisibleTabs);
        Assert.Equal(1, _browser.CurrentSpace.Split!.Weights.Sum(), 6);
        _browser.Close(c);
        Assert.Equal([b, a], _browser.VisibleTabs);
        _browser.FocusOtherPane();
        Assert.Equal(a, _browser.SelectedTab);
        _browser.LeaveSplit(a);
        Assert.Null(_browser.CurrentSpace.Split);
        Assert.Equal([b], _browser.VisibleTabs);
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
        Assert.Equal(0, _browser.ArchiveIdleTabs(DateTimeOffset.UtcNow));
        Assert.Equal(1, _browser.ArchiveIdleTabs(DateTimeOffset.UtcNow.AddHours(13)));
        Assert.Equal([b], _browser.CurrentSpace.Tabs);
        Assert.Empty(_browser.ClosedTabs);
        _browser.ReopenArchived(_browser.ArchivedTabs[0]);
        Assert.Equal(a.Url, _browser.SelectedTab!.Url);
        Assert.Empty(_browser.ArchivedTabs);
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
}
