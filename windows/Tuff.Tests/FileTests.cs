using System.Text.Json;
using System.Text.Json.Nodes;

public class FileTests : IDisposable
{
    private readonly string _folder = Directory.CreateTempSubdirectory("tuff").FullName;
    private readonly AppSettings _settings = new();
    public void Dispose() => Directory.Delete(_folder, true);

    /// <summary>A session as the Mac app writes one, down to its dates and capital IDs.</summary>
    private const string MacSession = """
        {"currentSpace":1,"sidebarVisible":true,"profiles":[{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","name":"Me","icon":"person","sharedStore":true,
         "favorites":[{"id":"11111111-1111-1111-1111-111111111111","url":"https:\/\/mail.example\/inbox","title":"Mail","homeURL":"https:\/\/mail.example\/","historyStored":true}]}],
         "spaces":[
          {"id":"22222222-2222-2222-2222-222222222222","name":"Home","icon":"house.fill","colorHex":"#111827","profile":"6F9619FF-8B86-D011-B42D-00C04FC964FF",
           "pinned":[],"tabs":[{"id":"33333333-3333-3333-3333-333333333333","url":"https:\/\/a.example\/","title":"A","lastActive":788918400.5}],
           "pinnedItems":[{"folder":{"id":"44444444-4444-4444-4444-444444444444","name":"Folder","open":false,"color":"blue","tabs":[],
             "items":[{"tab":{"id":"55555555-5555-5555-5555-555555555555","url":"https:\/\/b.example\/","title":"B","homeURL":"https:\/\/b.example\/"}}]}}]},
          {"id":"66666666-6666-6666-6666-666666666666","name":"Work","icon":"briefcase.fill","colorHex":"#1C1329","profile":"6F9619FF-8B86-D011-B42D-00C04FC964FF",
           "pinned":[],"tabs":[{"id":"33333333-3333-3333-3333-333333333333","url":"https:\/\/repeated.example\/","title":"Repeated"}],"selected":"11111111-1111-1111-1111-111111111111"}],
         "windows":[],"frame":[[0,0],[1200,800]]}
        """;

    [Fact]
    public void AMacSessionOpens()
    {
        var browser = new Browser(() => _settings);
        Session.Restore(browser, JsonSerializer.Deserialize(MacSession, ModelJson.Default.SessionSnapshot)!);
        Assert.Equal(["Home", "Work"], browser.Spaces.Select(s => s.Name));
        Assert.Equal("Work", browser.CurrentSpace.Name);
        // The favourite was selected, away from its home page.
        Assert.Equal("Mail", browser.SelectedTab!.Title);
        Assert.True(browser.SelectedTab.HasLeftHome);
        var folder = Assert.IsType<Folder>(browser.Spaces[0].Pinned.Single());
        Assert.Equal("B", folder.AllTabs.Single().Title);
        Assert.False(folder.IsOpen);
        // A repeated ID is one tab.
        Assert.Empty(browser.Spaces[1].Tabs);
        Assert.Equal(2026, browser.Spaces[0].Tabs[0].LastActive.Year);
    }

    [Fact]
    public void ASessionSurvivesSaving()
    {
        var browser = new Browser(() => _settings);
        Session.Restore(browser, JsonSerializer.Deserialize(MacSession, ModelJson.Default.SessionSnapshot)!);
        browser.SwitchSpace(0);
        browser.Close(browser.CurrentSpace.Tabs[0]);
        browser.NewTab("https://c.example/");
        var saved = Session.Take(browser, keepOpenTabs: true);
        var file = Path.Combine(_folder, "session.json");
        Assert.True(JsonFile.Save(file, saved, ModelJson.Default.SessionSnapshot));
        // What the Mac can't do without.
        var written = JsonNode.Parse(File.ReadAllText(file))!;
        Assert.Equal("22222222-2222-2222-2222-222222222222", written["spaces"]![0]!["id"]!.GetValue<string>());
        Assert.Equal("6F9619FF-8B86-D011-B42D-00C04FC964FF", written["profiles"]![0]!["id"]!.GetValue<string>());
        Assert.Equal("https://a.example/", written["closedTabs"]![0]!["url"]!.GetValue<string>());
        Assert.NotNull(written["closedTabs"]![0]!["spaceID"]);
        var again = new Browser(() => _settings);
        Session.Restore(again, JsonFile.Load(file, ModelJson.Default.SessionSnapshot)!);
        Assert.Equal(JsonSerializer.Serialize(saved, ModelJson.Default.SessionSnapshot),
            JsonSerializer.Serialize(Session.Take(again, keepOpenTabs: true), ModelJson.Default.SessionSnapshot));
        Assert.Empty(Session.Take(again, keepOpenTabs: false).Spaces.SelectMany(s => s.Tabs));
    }

    [Fact]
    public void ADamagedFileIsSetAside()
    {
        var file = Path.Combine(_folder, "settings.json");
        File.WriteAllText(file, "{\"theme\": {\"style\": ");
        var store = new SettingsStore(_folder);
        Assert.Equal(BackgroundStyle.Glass, store.Current.Theme.Style);
        Assert.Single(Directory.GetFiles(_folder, "settings-unreadable-*.json"));
        store.Update(s => s.Theme.Style = BackgroundStyle.Solid);
        Assert.Equal(BackgroundStyle.Solid, new SettingsStore(_folder).Current.Theme.Style);
    }

    [Fact]
    public void AFileThatCantBeOpenedIsNeverSavedOver()
    {
        // A folder in its place can't be read or, with something in it, replaced: the same as a file another program won't let go of.
        var file = Path.Combine(_folder, "sites.json");
        File.WriteAllText(file, "[1, 2");
        List<(FileTrouble, string)> heard = [];
        JsonFile.Report((trouble, path) => { if (path == file) heard.Add((trouble, path)); });
        try
        {
            Assert.Null(JsonFile.Load(file, ModelJson.Default.DictionaryStringSiteOptions));
            Assert.True(JsonFile.SaveText(file, "{}"));
            Assert.Equal("[1, 2", File.ReadAllText(Assert.Single(Directory.GetFiles(_folder, "sites-unreadable-*.json"))));
            File.Delete(file);
            Directory.CreateDirectory(Path.Combine(file, "inside"));
            Assert.False(JsonFile.SaveText(file, "{}"));
            Assert.False(JsonFile.SaveText(file, "{}"));
            Directory.Delete(file, true);
            Assert.True(JsonFile.SaveText(file, "{}"));
            Assert.Equal([FileTrouble.Damaged, FileTrouble.NotSaved, FileTrouble.SavedAgain], heard.Select(h => h.Item1));
        }
        finally { JsonFile.Report(null); }
    }

    [Theory, InlineData("-63114076800"), InlineData("64092211200"), InlineData("1e300"), InlineData("-1e300")]
    public void DatesFromFarAwayAreTaken(string seconds)
    {
        var session = JsonSerializer.Deserialize(MacSession.Replace("788918400.5", seconds), ModelJson.Default.SessionSnapshot)!;
        // And go back to disk.
        var again = JsonSerializer.Deserialize(JsonSerializer.Serialize(session, ModelJson.Default.SessionSnapshot), ModelJson.Default.SessionSnapshot)!;
        Assert.Equal(session.Spaces[0].Tabs[0].LastActive, again.Spaces[0].Tabs[0].LastActive);
    }

    [Fact]
    public void SettingsThatMakeNoSenseAreRefused()
    {
        var store = new SettingsStore(_folder);
        Assert.False(store.Import("""{"theme":{"grain":1},"theme":{"grain":0}}"""));
        Assert.False(store.Import("""{"theme":{"grain":"a lot"}}"""));
        Assert.True(store.Import("""{"theme":{"grain":0.5}}"""));
    }

    [Fact]
    public void SettingsFromTheMacAreTaken()
    {
        var store = new SettingsStore(_folder);
        Assert.False(store.Import("[]"));
        Assert.False(store.Import("{\"nothing\": 1}"));
        // A loading backdrop and a user agent only the Mac has, and a style from some later version.
        Assert.True(store.Import("""
            {"theme":{"style":"liquid","tintHex":"#26140F","loadingBackdrop":"clear"},"general":{"searchEngine":"kagi","sleepAfterMinutes":0},
             "advanced":{"userAgent":"safari"},"privacy":{"httpsOnly":true,"upgradeToHTTPS":false},"tabs":{"layout":"horizontal","sidebarSide":"right"},"shortcuts":{"changes":[]}}
            """));
        var now = store.Current;
        Assert.Equal("#26140F", now.Theme.TintHex);
        Assert.Equal("kagi", now.General.SearchEngine);
        Assert.True(now.Privacy.HttpsOnly);
        Assert.False(now.Privacy.UpgradeToHttps);
        Assert.Equal(TabLayout.Horizontal, now.Tabs.Layout);
        Assert.Contains("\"sidebarSide\":\"right\"", store.Export());
    }
}
