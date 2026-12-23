using System.Text.Json.Nodes;
using Tuff.Model;
using Xunit;

namespace Tuff.Tests;

public class ImportTests
{
    private static Browser Made()
    {
        var browser = new Browser(() => new AppSettings());
        browser.EnsureSpace();
        return browser;
    }

    private static JsonObject Read(string json) => JsonNode.Parse(json)!.AsObject();

    [Fact]
    public void OpenTabsGoIntoTheSpaceOnce()
    {
        var browser = Made();
        browser.NewTab("https://already.example/");
        var read = Read("""
            {"open":{"pinned":[{"title":"Mail","url":"https://mail.example/"}],"tabs":[{"title":"A","url":"https://a.example/"},{"title":"Here","url":"https://already.example/"}],
             "groups":[{"name":"Research","color":"purple","isOpen":false,"tabs":[{"title":"Doc 1","url":"https://d.example/1"},{"title":"Doc 2","url":"https://d.example/2"}]}]}}
            """);
        var counts = Importing.Add(browser, browser.CurrentProfile, read, NewTabPosition.Bottom);
        var space = browser.CurrentSpace;
        Assert.Equal(4, counts["openTabs"]!.GetValue<int>());
        Assert.Equal(1, counts["tabGroups"]!.GetValue<int>());
        var folder = Assert.Single(space.Pinned.OfType<Folder>());
        Assert.Equal(("Research", "purple", false), (folder.Name, folder.Color, folder.IsOpen));
        Assert.Equal(["Doc 1", "Doc 2"], folder.AllTabs.Select(t => t.Title));
        Assert.Equal("https://mail.example/", space.Pinned.OfType<Tab>().Single().HomeUrl);
        Assert.Equal(["https://already.example/", "https://a.example/"], space.Tabs.Select(t => t.Url));
        Assert.Null(space.Tabs[1].HomeUrl);

        Assert.Equal(0, Importing.Add(browser, browser.CurrentProfile, read, NewTabPosition.Bottom)["openTabs"]!.GetValue<int>());
        Assert.Single(space.Pinned.OfType<Folder>());
    }

    [Fact]
    public void SpacesKeepTheirFoldersAndGoOnTheProfile()
    {
        var browser = Made();
        var work = browser.AddProfile("Work");
        var here = browser.CurrentSpace;
        var counts = Importing.Add(browser, work, Read("""
            {"layout":{"favorites":[{"title":"Mail","url":"https://mail.example/"}],"spaces":[{"name":"Home","color":"#112233","pinned":[
              {"name":"Outer","items":[{"name":"Inner","items":[{"title":"Deep","url":"https://deep.example/"}]}]},{"title":"Top","url":"https://top.example/"}]}]}}
            """), NewTabPosition.Top);
        Assert.Equal((1, 2, 1), (counts["spaces"]!.GetValue<int>(), counts["pinnedTabs"]!.GetValue<int>(), counts["favorites"]!.GetValue<int>()));
        Assert.Same(here, browser.CurrentSpace);
        var space = browser.Spaces[^1];
        Assert.Equal(("Home 2", "#112233", work.Id), (space.Name, space.Color, space.ProfileId));
        Assert.Equal(["Deep", "Top"], space.PinnedTabs.Select(t => t.Title));
        Assert.Equal("Mail", Assert.Single(work.Favorites).Title);
        Assert.Empty(browser.Profiles[0].Favorites);
    }

    [Fact]
    public void AProfileWithNoSpaceGetsOne()
    {
        var browser = Made();
        var work = browser.AddProfile("Work");
        Importing.Add(browser, work, Read("""{"open":{"pinned":[],"groups":[],"tabs":[{"title":"Docs","url":"https://docs.example/"}]}}"""), NewTabPosition.Top);
        Assert.Empty(browser.CurrentSpace.Tabs);
        Assert.Equal("Docs", browser.Spaces.Single(s => s.ProfileId == work.Id).Tabs.Single().Title);
    }
}
