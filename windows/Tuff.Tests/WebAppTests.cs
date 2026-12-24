using System.Text.Json.Nodes;
using Tuff.Model;

namespace Tuff.Tests;

public sealed class WebAppTests
{
    private static JsonObject Answer(string manifest, string start, string scope) => new()
    {
        ["url"] = "https://app.example.com/static/app.webmanifest", ["data"] = manifest, ["manifest"] = new JsonObject { ["startUrl"] = start, ["scope"] = scope },
    };

    [Fact]
    public void ABigMaskableIconComesFirstAndAddressesAreTheManifests()
    {
        var plan = WebAppPlan.Make("https://app.example.com/mail/inbox#x", new() { ["touchIcons"] = new JsonArray(new JsonObject { ["url"] = "https://app.example.com/touch.png", ["size"] = 180 }) },
            Answer("""{"name":" Mail ","theme_color":"#abc","icons":[{"src":"small.png","sizes":"48x48"},{"src":"big.png","sizes":"192x192 512x512"},{"src":"/mask.png","sizes":"512x512","purpose":"maskable"},{"src":"mono.png","sizes":"512x512","purpose":"monochrome"}]}""",
                "https://app.example.com/mail/?a#b", "https://app.example.com/mail/"));
        Assert.Equal(("Mail", "https://app.example.com/mail/?a", "https://app.example.com/mail/", "#AABBCC"), (plan.Name, plan.StartUrl, plan.Scope, plan.ThemeColor));
        Assert.Equal([new("https://app.example.com/mask.png", true), new("https://app.example.com/static/big.png", false), new("https://app.example.com/touch.png", true), new("https://app.example.com/static/small.png", false)], plan.Icons);
    }

    [Fact]
    public void WithoutAManifestItCoversTheSite()
    {
        var plan = WebAppPlan.Make("https://www.example.com/a/b?c", new() { ["title"] = "Inbox (3) - Example Mail" }, new() { ["url"] = "", ["manifest"] = new JsonObject { ["startUrl"] = "https://www.example.com/a/b?c", ["scope"] = "https://www.example.com/a/" } });
        Assert.Equal(("Example Mail", "https://www.example.com/a/b?c", "https://www.example.com/"), (plan.Name, plan.StartUrl, plan.Scope));
        Assert.Equal("example.com", WebAppPlan.Make("https://www.example.com/", null, null).Name);
    }

    [Fact]
    public void AScopeThatLeavesOutTheStartIsNotUsed() =>
        Assert.Equal("https://app.example.com/two/", WebAppPlan.Make("https://app.example.com/", null, Answer("{}", "https://app.example.com/two/x?y", "https://app.example.com/one/")).Scope);

    [Theory]
    [InlineData("https://a.com/mail/x", true)]
    [InlineData("https://a.com:443/mail/", true)]
    [InlineData("https://a.com/other", false)]
    [InlineData("http://a.com/mail/", false)]
    [InlineData("https://b.a.com/mail/", false)]
    [InlineData("about:blank", true)]
    public void OnlyItsOwnPagesStay(string url, bool stays) => Assert.Equal(stays, new WebApp { Scope = "https://a.com/mail/" }.Keeps(url));

    [Fact]
    public void AnAppsWindowSendsNewTabsElsewhere()
    {
        var browser = new Browser(() => new AppSettings());
        browser.NewTab("https://a.com/");
        string? sent = null;
        browser.Elsewhere = url => { sent = url; return new Tab(); };
        browser.NewTab("https://b.com/");
        Assert.Equal("https://b.com/", sent);
        Assert.Single(browser.AllTabs);
    }
}
