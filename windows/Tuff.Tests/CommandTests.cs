using System.Text.Json.Nodes;

public class CommandTests
{
    [Fact]
    public void NoTwoCommandsShareAnIdOrKeys()
    {
        Assert.Equal(Commands.All.Length, Commands.All.Select(c => c.Id).Distinct().Count());
        var keys = Commands.All.SelectMany(c => (c.Also ?? []).Prepend(c.Keys)).Where(k => k.Length > 0).Select(Shortcuts.Normalize).ToList();
        Assert.Equal(keys.Count, keys.Distinct().Count());
        // Ctrl+Alt is AltGr on many keyboards, and types characters.
        Assert.DoesNotContain(keys, k => k.Contains("Ctrl+Alt"));
    }

    [Fact]
    public void KeysFindTheirCommand()
    {
        var shortcuts = new Shortcuts();
        Assert.Equal("reopenTab", shortcuts.Find("Shift+Ctrl+T")!.Id);
        Assert.Equal("zoomIn", shortcuts.Find("Ctrl++")!.Id);
        Assert.Equal("reload", shortcuts.Find("F5")!.Id);
        Assert.Equal("Reload Page (Ctrl+R)", shortcuts.Help("reload"));
        Assert.Null(shortcuts.Find("Ctrl+Y"));
    }

    [Fact]
    public void TheUsersKeysTakeOverFromTheDefaults()
    {
        var shortcuts = new Shortcuts(new Dictionary<string, string> { ["split"] = "Ctrl+T", ["reload"] = "", ["gone"] = "Ctrl+Q" });
        Assert.Equal("split", shortcuts.Find("Ctrl+T")!.Id);
        Assert.Null(shortcuts.Keys("newTab"));
        Assert.Null(shortcuts.Find("F5"));
        Assert.Null(shortcuts.Find("Ctrl+Q"));
    }

    private static Suggestions Mix(string json, string typed, Browser browser, BarMode mode = BarMode.NewTab) =>
        SuggestionMixer.Mix((JsonObject)JsonNode.Parse(json)!, typed, mode, browser, new AppSettings(), new Shortcuts());

    [Fact]
    public void SuggestionsComeInTheMacsOrder()
    {
        var browser = new Browser(() => new AppSettings());
        browser.NewTab("https://news.example/").Title = "Reader news";
        browser.NewTab("https://b.example/");
        var mixed = Mix("""
            {"query":"reader","first":1,"items":[{"kind":"search","id":"search:reader","title":"reader","subtitle":"Search Google"},
             {"kind":"history","id":"history:1","title":"Readers","subtitle":"r.example","url":"https://r.example/"},
             {"kind":"history","id":"history:2","title":"Open","subtitle":"","url":"https://news.example/"}]}
            """, "reader", browser);
        Assert.Equal([SuggestionKind.Search, SuggestionKind.Command, SuggestionKind.Tab, SuggestionKind.History], mixed.Items.Select(i => i.Kind));
        // Named in full, the command is first.
        Assert.Equal(SuggestionKind.Command, Mix("""{"query":"reader mode","first":0,"items":[]}""", "reader mode", browser).Items[0].Kind);
        // Nothing typed: recent tabs, then top sites that aren't open.
        var empty = Mix("""{"query":"","items":[{"kind":"history","id":"history:2","title":"Open","subtitle":"","url":"https://news.example/"}]}""", "", browser);
        Assert.Equal([SuggestionKind.Tab], empty.Items.Select(i => i.Kind));
    }

    [Fact]
    public void RemoteSuggestionsAreAddedOnce()
    {
        var remote = SuggestionMixer.ParseRemote("""["tuff", ["tuff", "tuff browser", "tuff gong", 3], [], {}]""");
        var items = SuggestionMixer.WithRemote([new(SuggestionKind.Search, "search:tuff", "tuff", "", "")], remote, "tuff", "Google");
        Assert.Equal(["tuff", "tuff browser", "tuff gong"], items.Select(i => i.Title));
        Assert.Empty(SuggestionMixer.ParseRemote("<html>"));
    }
}

public class SyncBridgeTests
{
    [Fact]
    public void WhatSyncSendsBackUnchangedChangesNothing()
    {
        var browser = new Browser(() => new AppSettings());
        var a = browser.NewTab("https://a.example/"); var b = browser.NewTab("https://b.example/"); browser.NewTab(null);
        browser.TogglePin(a);
        browser.AddFolder(name: "F", tabs: [b]).Color = "red";
        var released = new List<Tab>();
        browser.Released += released.Add;
        var plan = SyncBridge.Describe(browser, 0);
        var before = plan.ToJsonString();
        plan["includesTabs"] = true;
        plan["revision"] = 4;
        Assert.Equal(4, SyncBridge.Apply(browser, plan));
        Assert.Equal(before, SyncBridge.Describe(browser, 0).ToJsonString());
        Assert.Empty(released);
        Assert.Contains(browser.CurrentSpace.Tabs, t => t.IsBlank);
    }

    [Fact]
    public void AnotherDevicesChangesAreTaken()
    {
        var browser = new Browser(() => new AppSettings());
        var a = browser.NewTab("https://a.example/"); var open = browser.NewTab("https://open.example/");
        browser.TogglePin(a);
        browser.Select(a);
        var released = new List<Tab>();
        browser.Released += released.Add;
        var plan = SyncBridge.Describe(browser, 0);
        plan["includesTabs"] = false;
        var space = plan["spaces"]![0]!;
        space["name"] = "Renamed";
        space["pinned"] = JsonNode.Parse("""[{"id":"AAAAAAAA-0000-0000-0000-000000000001","url":"https://new.example/","title":"New"}]""");
        SyncBridge.Apply(browser, plan);
        Assert.Equal("Renamed", browser.CurrentSpace.Name);
        Assert.Equal("https://new.example/", browser.CurrentSpace.PinnedTabs.Single().HomeUrl);
        Assert.Equal([a], released);
        Assert.Equal([open], browser.CurrentSpace.Tabs);
        Assert.Null(browser.SelectedTab);
    }

    [Fact]
    public void WhatWasOpenedSinceSyncWasToldStays()
    {
        var browser = new Browser(() => new AppSettings());
        var a = browser.NewTab("https://a.example/"); var gone = browser.NewTab("https://gone.example/"); var pinned = browser.NewTab("https://pinned.example/"); var starred = browser.NewTab("https://starred.example/");
        var told = SyncBridge.Describe(browser, 0);
        var plan = (JsonObject)told.DeepClone();
        plan["includesTabs"] = true;
        // Another device closed all but two.
        plan["spaces"]![0]!["tabs"] = new JsonArray([.. told["spaces"]![0]!["tabs"]!.AsArray().Where(t => (string?)t!["url"] is "https://a.example/" or "https://starred.example/").Select(t => t!.DeepClone())]);
        var fresh = browser.NewTab("https://new.example/");
        browser.Move(pinned, Section.Pinned);
        browser.Move(starred, Section.Favorites);
        plan["before"] = told;
        SyncBridge.Apply(browser, plan);
        Assert.Contains(fresh, browser.CurrentSpace.Tabs);
        Assert.Contains(a, browser.CurrentSpace.Tabs);
        Assert.DoesNotContain(gone, browser.AllTabs);
        Assert.Equal([pinned], browser.CurrentSpace.PinnedTabs);
        Assert.Equal([starred], browser.CurrentProfile.Favorites);
        Assert.Equal("https://starred.example/", starred.HomeUrl);
    }

    [Fact]
    public void APlanWithNoSpacesChangesNothing()
    {
        var browser = new Browser(() => new AppSettings());
        browser.Move(browser.NewTab("https://a.example/"), Section.Favorites);
        browser.Move(browser.NewTab("https://b.example/"), Section.Pinned);
        var before = SyncBridge.Describe(browser, 0).ToJsonString();
        var plan = SyncBridge.Describe(browser, 0);
        (plan["spaces"], plan["revision"]) = (new JsonArray(), 7);
        plan["profiles"]![0]!["favorites"] = new JsonArray();
        Assert.Equal(7, SyncBridge.Apply(browser, plan));
        Assert.Equal(before, SyncBridge.Describe(browser, 0).ToJsonString());
    }
}
