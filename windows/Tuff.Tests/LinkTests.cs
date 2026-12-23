using System.Text.Json.Nodes;
using Tuff.Model;
using Xunit;

namespace Tuff.Tests;

public class LinkTests
{
    [Theory]
    [InlineData("https://a.example/p?utm_source=x&id=2&fbclid=9#top", "https://a.example/p?id=2#top")]
    [InlineData("https://a.example/p?UTM_Medium=x", "https://a.example/p")]
    [InlineData("https://m.video.example/w?v=a%20b&si=t", "https://m.video.example/w?v=a%20b")]
    [InlineData("https://other.example/w?v=1&si=t", null)]
    [InlineData("https://a.example/p#?utm_source=x", null)]
    [InlineData("mailto:me@example.com?utm_source=x", null)]
    public void TrackingParametersGo(string url, string? cleaned)
    {
        var cleaner = new LinkCleaner();
        Assert.Null(cleaner.Clean(url));
        cleaner.Load(JsonNode.Parse("""{"prefixes":["utm_"],"names":["fbclid"],"hosts":[{"host":"video.example","names":["si"]}]}""")!.AsObject());
        Assert.Equal(cleaned, cleaner.Clean(url));
    }

    [Fact]
    public void HttpsIsTriedWhereACertificateIsPossible()
    {
        var links = new SecureLinks();
        Assert.Equal("https://site.example/a?b#c", links.Upgrade("http://site.example/a?b#c", true, false));
        Assert.Null(links.Upgrade("http://site.example/", false, false));
        foreach (var plain in new[] { "https://site.example/", "http://localhost/", "http://192.168.0.1/", "http://[::1]/", "http://printer/", "http://nas.local/", "http://site.example:8080/" })
            Assert.Null(links.Upgrade(plain, true, true));

        links.HasNone("http://old.example/");
        Assert.Null(links.Upgrade("http://old.example/x", true, false));
        Assert.NotNull(links.Upgrade("http://old.example/x", true, true));
        links.Allow("http://old.example/");
        Assert.Null(links.Upgrade("http://old.example/x", true, true));
    }
}
