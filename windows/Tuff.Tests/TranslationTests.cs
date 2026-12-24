using System.Text.Json.Nodes;
using Tuff.Model;
using Xunit;

namespace Tuff.Tests;

public class TranslationTests
{
    private static JsonNode Record(string from, string to, string version, string kind, string filter = "") => new JsonObject
    {
        ["fromLang"] = from, ["toLang"] = to, ["version"] = version, ["fileType"] = kind, ["name"] = $"{kind}.{from}{to}.intgemm.alphas.bin", ["filter_expression"] = filter,
        ["attachment"] = new JsonObject { ["location"] = $"{from}{to}{version}/{kind}", ["hash"] = "00", ["size"] = 1000 },
    };

    private static TranslationModels Models(params JsonNode[] records) => new(JsonNode.Parse(new JsonObject { ["data"] = new JsonArray([.. records]) }.ToJsonString()));

    [Fact]
    public void TakesTheNewestThatIsForEveryone()
    {
        var models = Models(Record("fr", "en", "1.0", "model"), Record("fr", "en", "1.0", "vocab"), Record("fr", "en", "2.1", "model"), Record("fr", "en", "2.1", "vocab"), Record("fr", "en", "2.1", "lex"),
            Record("fr", "en", "2.2a1", "model"), Record("fr", "en", "2.2a1", "vocab"), Record("fr", "en", "2.3", "model", "env.appinfo.OS == 'Android' "), Record("fr", "en", "2.3", "vocab", "env.appinfo.OS == 'Android' "),
            Record("fr", "en", "2.4", "model"));  // Without its vocabulary.
        var pack = Assert.Single(models.Between("fr", "en")!);
        Assert.Equal("2.1", pack.Version);
        Assert.Equal(3000, pack.Size);
        Assert.Null(models.Between("en", "fr"));
    }

    [Fact]
    public void GoesByWayOfEnglish()
    {
        var models = Models(Record("ja", "en", "2.0", "model", "env.appinfo.OS != 'Android' || env.channel != 'release'"), Record("ja", "en", "2.0", "srcvocab", "env.appinfo.OS != 'Android' || env.channel != 'release'"),
            Record("ja", "en", "2.0", "trgvocab", "env.appinfo.OS != 'Android' || env.channel != 'release'"), Record("en", "de", "2.0", "model"), Record("en", "de", "2.0", "vocab"));
        Assert.Equal(["ja-en-2.0", "en-de-2.0"], models.Between("ja", "de")!.Select(p => p.Name));
        Assert.Null(models.Between("de", "ja"));
    }

    [Theory]
    [InlineData("pt-BR", "pt")]
    [InlineData("zh-TW", "zh-Hant")]
    [InlineData("zh", "zh-Hans")]
    [InlineData("no", "nb")]
    [InlineData("iw", "he")]
    [InlineData("und", null)]
    [InlineData("", null)]
    public void ReadsLanguageTags(string tag, string? code) => Assert.Equal(code, Languages.Code(tag));
}
