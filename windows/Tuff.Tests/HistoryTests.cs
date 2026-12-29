public class HistoryTests : IDisposable
{
    private readonly string _folder = Directory.CreateTempSubdirectory("tuff").FullName;
    public void Dispose() => Directory.Delete(_folder, true);

    private static (int, string, string)[] Own(params (int Id, string Name)[] pages) => [.. pages.Select(p => (p.Id, $"https://{p.Name}.example/", p.Name.ToUpperInvariant()))];
    private static string Shape(TabHistory history) => string.Join(' ', history.Pages.Select((p, i) => i == history.Index ? $"[{Addresses.DisplayHost(p.Url).Replace(".example", "")}]" : Addresses.DisplayHost(p.Url).Replace(".example", "")));

    [Fact]
    public void ANewWebViewKeepsWhatWasOnBothSides()
    {
        var history = new TabHistory();
        history.Update(1, Own((1, "a"), (2, "b"), (3, "c")));
        Assert.Equal((false, false), (history.HasBefore, history.HasAfter));
        history.Rest("Bee");
        Assert.Equal("a [b] c", Shape(history));
        Assert.Equal("Bee", history.Pages[1].Title);
        // The new one starts out empty, then has the page it was given.
        history.Update(0, [(1, "about:blank", "")]);
        Assert.Equal("a [b] c", Shape(history));
        history.Update(0, Own((7, "b")));
        Assert.Equal("a [b] c", Shape(history));
        Assert.Equal((true, true), (history.HasBefore, history.HasAfter));
        Assert.Equal((null, 7, null), (history.IdAt(0), history.IdAt(1), history.IdAt(2)));
        // Another page took its place (a redirect): still nothing new.
        history.Update(0, Own((8, "b2")));
        Assert.Equal("a [b2] c", Shape(history));
        // A link: nothing to go forward to any more, but still back.
        history.Update(1, Own((8, "b2"), (9, "d")));
        Assert.Equal("a b2 [d]", Shape(history));
        history.Update(0, Own((8, "b2"), (9, "d")));
        Assert.Equal("a [b2] d", Shape(history));
    }

    [Fact]
    public void GoingPastTheWebViewsOwnPagesKeepsThemAll()
    {
        var history = new TabHistory();
        history.Update(2, Own((1, "a"), (2, "b"), (3, "c")));
        history.Rest();
        history.Update(0, Own((5, "c"), (6, "d")));
        Assert.Equal("a b [c] d", Shape(history));
        Assert.Equal("https://b.example/", history.GoTo(1)!.Url);
        Assert.Equal("a [b] c d", Shape(history));
        Assert.Null(history.IdAt(1));
        history.Update(0, Own((2, "b")));
        Assert.Equal("https://d.example/", history.GoTo(3)!.Url);
        Assert.Equal("a b c [d]", Shape(history));
        Assert.Null(history.GoTo(4));
        Assert.Null(history.GoTo(-1));
        Assert.Null(history.GoTo(3));
    }

    [Fact]
    public void AnAddressLoadedForAnOlderPageTakesItsPlace()
    {
        var history = new TabHistory();
        history.Update(3, Own((1, "a"), (2, "b"), (3, "c"), (4, "d")));
        history.Rest();
        history.Update(0, Own((7, "d")));
        history.Update(1, Own((7, "d"), (8, "e")));
        Assert.Equal("a b c d [e]", Shape(history));
        // The web view has e behind it now. It's told to forget that, but says so once more before it does.
        history.Land(1, 9, "https://b.example/", "B");
        Assert.Equal("a [b] c d e", Shape(history));
        Assert.Equal((true, true), (history.IsAtOwnStart, history.IsAtOwnEnd));
        history.Update(1, Own((8, "e"), (9, "b")));
        history.Update(0, Own((9, "b")));
        Assert.Equal("a [b] c d e", Shape(history));
        Assert.Equal((null, 9, null), (history.IdAt(0), history.IdAt(1), history.IdAt(2)));
        history.Update(1, Own((9, "b"), (10, "f")));
        Assert.Equal("a b [f]", Shape(history));
        Assert.Equal((false, true), (history.IsAtOwnStart, history.IsAtOwnEnd));
        // The list got shorter in the meantime.
        history.Land(5, 11, "https://x.example/", "");
        Assert.Equal("a b [f]", Shape(history));
    }

    [Fact]
    public void GoingFromAnOlderPageToANewOneDropsWhatCameAfter()
    {
        var history = new TabHistory();
        history.Update(0, Own((1, "a"), (2, "z")));
        history.Rest();
        history.Update(0, Own((1, "a")));
        history.Update(1, Own((1, "a"), (2, "b")));
        history.Rest();
        history.Update(0, Own((1, "b")));
        Assert.Equal("a [b]", Shape(history));
        history.GoTo(0);
        history.Update(0, Own((4, "a")));
        Assert.Equal("[a] b", Shape(history));
        // From the first page elsewhere and back, before anyone looked.
        history.Update(0, Own((4, "a"), (5, "n")));
        Assert.Equal("[a] n", Shape(history));
    }

    [Fact]
    public void ItHasALimitAndSurvivesTheDisk()
    {
        var history = new TabHistory();
        history.Update(0, Own((1, "x")));
        Assert.Null(history.Take());
        history.Update(TabHistory.Limit - 1, Own([.. Enumerable.Range(1, TabHistory.Limit).Select(i => (i, $"p{i}"))]));
        history.Rest();
        history.Update(1, Own((1, "p50"), (2, "q")));
        Assert.Equal(TabHistory.Limit, history.Pages.Count);
        Assert.Equal("https://p2.example/", history.Pages[0].Url);
        Assert.Equal("https://q.example/", history.Pages[history.Index].Url);

        var browser = new Browser(() => new AppSettings());
        var tab = browser.NewTab("https://now.example/");
        tab.History.Update(1, [(1, "data:image/png," + new string('x', 5000), "Picture"), (2, "https://now.example/", "Now"), (3, "https://next.example/", "Next")]);
        var file = Path.Combine(_folder, "session.json");
        JsonFile.Save(file, Session.Take(browser, keepOpenTabs: true), ModelJson.Default.SessionSnapshot);
        var again = new Browser(() => new AppSettings());
        Session.Restore(again, JsonFile.Load(file, ModelJson.Default.SessionSnapshot)!);
        Assert.Equal("[now] next", Shape(again.SelectedTab!.History));
        Assert.Null(Session.Take(browser, keepOpenTabs: true, keepHistory: false).Spaces[0].Tabs[0].BackForward);
        // A closed tab has it too, and so does a copy of one.
        Assert.Equal("[now] next", Shape(again.Duplicate(again.SelectedTab!).History));
        again.Close(again.SelectedTab!);
        Assert.Equal("[now] next", Shape(again.ReopenClosedTab()!.History));
        // Damaged, it's no list at all.
        again.SelectedTab!.History.Restore(new() { Index = 4, Pages = [new("https://a.example/", "")] }, "https://b.example/");
        Assert.Empty(again.SelectedTab!.History.Pages);
    }

    [Fact]
    public void WithoutItsOpenTabsASessionStartsOnThePagesThatWerePinned()
    {
        var browser = new Browser(() => new AppSettings());
        Tab Open(string name) => browser.NewTab($"https://{name}.example/");
        var (star, pin, folded) = (Open("star"), Open("pin"), Open("folded"));
        Open("open");
        browser.Move(star, Section.Favorites);
        browser.Move(pin, Section.Pinned);
        browser.Move(folded, Section.Pinned);
        var folder = browser.AddFolder();
        browser.Move(folded, Section.Pinned, 0, folder: folder);
        foreach (var tab in new[] { star, pin, folded }) { tab.Url += "away"; tab.Title = "Away"; tab.History.Update(1, [(1, tab.HomeUrl!, "Home"), (2, tab.Url, "Away")]); }
        var again = new Browser(() => new AppSettings());
        Session.Restore(again, Session.Take(browser, keepOpenTabs: true).WithoutOpenTabs());
        Assert.Equal(["https://folded.example/", "https://pin.example/", "https://star.example/"], again.AllTabs.Select(t => t.Url).Order());
        Assert.All(again.AllTabs, t => { Assert.Equal(t.HomeUrl, t.Url); Assert.Empty(t.History.Pages); Assert.Equal("", t.Title); });
        Assert.Equal(folded.Id, Assert.Single(again.CurrentSpace.AllFolders).AllTabs.Single().Id);
    }

    [Fact]
    public void AStartThatNeverEndedCountsUntilOneDoes()
    {
        List<(bool, bool)> seen = [];
        for (var i = 0; i < 5; i++)
        {
            var start = new StartupRecovery(_folder);
            start.Begin();
            seen.Add((start.ShouldRecover, start.BypassesSession));
        }
        Assert.Equal([(false, false), (false, false), (true, false), (true, true), (true, true)], seen);
        new StartupRecovery(_folder).Finish();
        var last = new StartupRecovery(_folder);
        last.Begin();
        Assert.Equal(0, last.Interruptions);
    }
}
