using System.Text.Json;
using Tuff.Model;
using Xunit;

namespace Tuff.Tests;

public class ModTests
{
    [Theory]
    [InlineData("https://www.Example.com/a?b", "example.com")]
    [InlineData("*.example.com", "example.com")]
    [InlineData("example.com/path", "example.com")]
    [InlineData("two words", null)]
    [InlineData(" ", null)]
    public void SitesAreNamedAlike(string typed, string? host) => Assert.Equal(host, SiteMod.Normalize(typed));

    [Fact]
    public void AModCoversSitesUnderItsOwn()
    {
        var mod = new SiteMod { Host = "example.com", Css = "a{}", ZappedSelectors = ["#x", ".y"] };
        Assert.True(mod.Covers("example.com"));
        Assert.True(mod.Covers("a.example.com"));
        Assert.False(mod.Covers("notexample.com"));
        Assert.Equal("#x { display: none !important; }\n.y { display: none !important; }\na{}", mod.Style);
    }

    [Theory]
    [InlineData("figma.com", "https://www.figma.com/file/1", true)]
    [InlineData("*.figma.com", "https://figma.com/", true)]
    [InlineData("figma.com", "https://notfigma.com/", false)]
    [InlineData("github.com/org/*", "https://github.com/Org/repo", true)]
    [InlineData("github.com/org", "https://github.com/org/repo", true)]
    [InlineData("github.com/org", "https://github.com/organic", false)]
    [InlineData("https://git*.com", "https://gitlab.com/x", true)]
    [InlineData("figma.com/*", "https://figma.com/", true)]
    public void RoutesMatchLinks(string pattern, string url, bool matches) => Assert.Equal(matches, LinkRoute.Matches(pattern, url));

    [Fact]
    public void TheFirstRouteWins()
    {
        LinkRoute off = new() { HostPattern = "a.example", Enabled = false }, app = new() { SourceApp = "slack" }, site = new() { HostPattern = "a.example" };
        Assert.Same(app, LinkRoute.For([off, app, site], "https://a.example/", "Slack", "slack.exe"));
        Assert.Same(site, LinkRoute.For([off, app, site], "https://a.example/", "Mail"));
        Assert.Null(LinkRoute.For([off, app, new()], "https://b.example/"));
    }

    [Fact]
    public void TheMacsFilesAreRead()
    {
        var routes = JsonSerializer.Deserialize("""[{"id":"0B0E1C1E-5B0A-4B8F-9D52-6A3E4B7E2F10","sourceApp":"Slack","hostPattern":"","spaceID":"1B0E1C1E-5B0A-4B8F-9D52-6A3E4B7E2F10","enabled":true}]""", ModelJson.Default.ListLinkRoute)!;
        Assert.Equal(Guid.Parse("1b0e1c1e-5b0a-4b8f-9d52-6a3e4b7e2f10"), routes[0].SpaceId);
        Assert.Contains("\"spaceID\":\"1B0E1C1E", JsonSerializer.Serialize(routes, ModelJson.Default.ListLinkRoute));
        var mods = JsonSerializer.Deserialize("""[{"id":"0B0E1C1E-5B0A-4B8F-9D52-6A3E4B7E2F10","host":"a.example","css":"x","js":"","zappedSelectors":["#y"],"enabled":false}]""", ModelJson.Default.ListSiteMod)!;
        Assert.Equal((false, "#y"), (mods[0].Enabled, mods[0].ZappedSelectors[0]));
        Assert.DoesNotContain("style", JsonSerializer.Serialize(mods, ModelJson.Default.ListSiteMod));
    }
}
