using Tuff.Model;

namespace Tuff.Tests;

public class WindowTests
{
    private static (Browser Browser, Profile Second, SessionSnapshot Saved) Two()
    {
        var browser = new Browser(() => new AppSettings());
        var second = browser.AddProfile("Work");
        var work = browser.AddSpace("Work", second.Id);
        browser.NewTab("https://one.example/", space: browser.Spaces[0]);
        browser.NewTab("https://two.example/", space: work);
        return (browser, second, Session.Take(browser, keepOpenTabs: true));
    }

    [Fact]
    public void AClosedWindowLosesAClearedProfile()
    {
        var (_, second, saved) = Two();
        var left = saved.Without(second.Id, null)!;
        Assert.Single(left.Spaces);
        Assert.Equal("https://one.example/", left.Spaces[0].Tabs.Single().Url);
        Assert.Null(left.Without(saved.Profiles![0].Id, null));
    }

    [Fact]
    public void ADeletedProfilesSpacesMove()
    {
        var (browser, second, saved) = Two();
        var left = saved.Without(second.Id, browser.Profiles[0].Id)!;
        Assert.Equal(2, left.Spaces.Count);
        Assert.All(left.Spaces, s => Assert.Equal(browser.Profiles[0].Id, s.Profile));
        Assert.Single(left.Profiles!);
    }

    [Fact]
    public void AWindowOpensAgainWithTodaysProfiles()
    {
        var (browser, second, saved) = Two();
        var again = new Browser(() => new AppSettings());
        Session.Restore(again, saved);
        second.Name = "Office";
        again.Adopt([second]);
        Assert.Equal("Office", again.Profiles.Single().Name);
        Assert.All(again.Spaces, s => Assert.Equal(second.Id, s.ProfileId));
        Assert.Equal(browser.WindowId, again.WindowId);
        Assert.Equal(2, again.AllTabs.Count(t => !t.IsBlank));
    }

    [Theory]
    [InlineData("settings: password", true, "passwords")]
    [InlineData("settings theme", false, "theme")]
    [InlineData("passwor", false, "passwords")]
    public void TheBarFindsSettings(string typed, bool isFirst, string page)
    {
        var browser = new Browser(() => new AppSettings());
        var core = (System.Text.Json.Nodes.JsonObject)System.Text.Json.Nodes.JsonNode.Parse($$"""{"query":"{{typed}}","first":1,"items":[{"kind":"search","id":"s","title":"x","subtitle":"Search"}]}""")!;
        var found = SuggestionMixer.Mix(core, typed, BarMode.NewTab, browser, new AppSettings(), new Shortcuts());
        var setting = found.Items.First(i => i.Kind == SuggestionKind.Setting);
        Assert.Equal(page, setting.Value);
        Assert.Equal(isFirst, found.Items[0] == setting);
    }
}
