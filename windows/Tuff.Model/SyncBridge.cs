using System.Text.Json.Nodes;

namespace Tuff.Model;

/// <summary>The sidebar as tuff-core's sync has it (core/Sources/Tuff/Host/SyncHandlers.swift): told of every change, and
/// changed by what other devices send.</summary>
public static class SyncBridge
{
    public static JsonObject Describe(Browser browser, int applied) => new()
    {
        ["applied"] = applied,
        ["profiles"] = Array(browser.Profiles.Where(p => !p.IsPrivate).Select(p => new JsonObject
        {
            ["id"] = Id(p.Id), ["name"] = p.Name, ["icon"] = p.Icon, ["favorites"] = Array(p.Favorites.Select(Describe)),
        })),
        ["spaces"] = Array(browser.Spaces.Select(s => new JsonObject
        {
            ["id"] = Id(s.Id), ["name"] = s.Name, ["icon"] = s.Icon, ["color"] = s.Color, ["profile"] = Id(s.ProfileId),
            ["pinned"] = Array(s.Sections.Pinned.Select(Describe)), ["tabs"] = Array(s.Sections.Tabs.OfType<Tab>().Where(t => Addresses.IsWebPage(t.Url)).Select(Describe)),
        })),
        ["lastUsed"] = new JsonObject(browser.AllTabs.Where(t => t.IsAwake || t.HomeUrl is null)
            .Select(t => KeyValuePair.Create<string, JsonNode?>(Id(t.Id), t.LastActive.ToUnixTimeMilliseconds() / 1000.0))),
    };

    private static string Id(Guid id) => id.ToString("D").ToUpperInvariant();
    private static JsonArray Array(IEnumerable<JsonObject> items) => new([.. items]);

    private static JsonObject Describe(PinnedItem item)
    {
        if (item is Folder folder)
        {
            var o = new JsonObject { ["id"] = Id(folder.Id), ["name"] = folder.Name, ["items"] = Array(folder.Items.Select(Describe)) };
            if (folder.Icon is { } icon) o["icon"] = icon;
            if (folder.Color is { } color) o["color"] = color;
            return o;
        }
        var tab = (Tab)item;
        // What a pinned tab stands for is its home page, not where it has wandered to.
        var described = new JsonObject { ["id"] = Id(tab.Id), ["url"] = tab.HomeUrl ?? tab.Url ?? "", ["title"] = tab.Title };
        if (tab.CustomTitle is { } custom) described["customTitle"] = custom;
        return described;
    }

    /// <summary>Makes the browser what sync says. Tabs that stay keep their page; a pinned tab whose address changed goes to the
    /// new one when it next loads. Returns the revision to answer with.</summary>
    public static int Apply(Browser browser, JsonObject plan)
    {
        var revision = plan["revision"]?.GetValue<int>() ?? 0;
        if (!Objects(plan["profiles"]).Any() || !Objects(plan["spaces"]).Any()) return revision;  // Never an empty sidebar.
        // What sync knew when it made the plan. A tab opened or pinned since then isn't in it, which doesn't mean it should go.
        var told = plan["before"] as JsonObject;
        static IEnumerable<Guid> Ids(JsonNode? list) => Objects(list).SelectMany(o => Ids(o["items"]).Prepend(Parse(o["id"])));
        static HashSet<Guid> Pins(JsonObject sidebar) => [.. Objects(sidebar["profiles"]).SelectMany(p => Ids(p["favorites"])), .. Objects(sidebar["spaces"]).SelectMany(s => Ids(s["pinned"]))];
        static IEnumerable<Guid> Open(JsonObject sidebar) => Objects(sidebar["spaces"]).SelectMany(s => Ids(s["tabs"]));
        HashSet<Guid> plannedPins = Pins(plan), planned = [.. plannedPins, .. Open(plan)], toldPins = told is null ? [] : Pins(told), toldTabs = told is null ? [] : [.. toldPins, .. Open(told)];
        bool IsNewTab(Tab tab) => told is not null && !toldTabs.Contains(tab.Id) && !planned.Contains(tab.Id);
        HashSet<Tab> newPins = told is null ? [] : [.. browser.Profiles.SelectMany(p => p.Favorites).Concat(browser.Spaces.SelectMany(s => s.Sections.Pinned.SelectMany(PinnedItems.Tabs))).Where(t => !toldPins.Contains(t.Id) && !plannedPins.Contains(t.Id))];
        var tabs = browser.AllTabs.ToDictionary(t => t.Id);
        var folders = browser.Spaces.SelectMany(s => s.AllFolders).ToDictionary(f => f.Id);
        var includesTabs = plan["includesTabs"]?.GetValue<bool>() ?? false;
        var icons = plan["icons"] as JsonObject;
        var selected = browser.SelectedTab;
        var current = browser.CurrentSpace.Id;
        List<Tab> kept = [];
        List<(Tab Tab, Guid Profile)> homes = [.. browser.AllTabs.Select(t => (t, browser.ProfileOf(t).Id))];

        Tab MakeTab(JsonObject o, bool pinned)
        {
            var id = Parse(o["id"]);
            var url = Text(o["url"]);
            if (tabs.TryGetValue(id, out var tab))
            {
                if (pinned && url is { Length: > 0 } && tab.HomeUrl != url)
                {
                    if (tab.Url == tab.HomeUrl || !tab.IsAwake) tab.Url = url;
                    tab.HomeUrl = url;
                }
                if (!pinned) tab.HomeUrl = null;
            }
            else
            {
                tab = new Tab { Id = id, Url = url, Title = Text(o["title"]) ?? "", HomeUrl = pinned ? url : null };
                if (Text(icons?[Id(id)]) is { } icon) tab.FaviconUrl = icon;
            }
            tab.CustomTitle = Text(o["customTitle"]);
            kept.Add(tab);
            return tab;
        }

        PinnedItem MakeItem(JsonObject o)
        {
            if (o["items"] is not JsonArray children) return MakeTab(o, pinned: true);
            var id = Parse(o["id"]);
            var folder = folders.TryGetValue(id, out var existing) ? existing : new Folder { Id = id, IsOpen = false };
            folder.Name = Text(o["name"]) ?? folder.Name;
            folder.Icon = Text(o["icon"]);
            folder.Color = Text(o["color"]);
            folder.Items.Clear();
            folder.Items.AddRange(children.OfType<JsonObject>().Select(MakeItem));
            return folder;
        }

        browser.Batch(() =>
        {
            var profiles = browser.Profiles.ToDictionary(p => p.Id);
            var newProfiles = Objects(plan["profiles"]).Select(o =>
            {
                var id = Parse(o["id"]);
                var profile = profiles.TryGetValue(id, out var existing) ? existing : new Profile { Id = id };
                profile.Name = Text(o["name"]) ?? profile.Name;
                profile.Icon = Text(o["icon"]) ?? profile.Icon;
                var added = profile.Favorites.Where(newPins.Contains).ToList();
                profile.Favorites.Clear();
                profile.Favorites.AddRange(Objects(o["favorites"]).Select(t => MakeTab(t, pinned: true)));
                profile.Favorites.AddRange(added);
                return profile;
            }).ToList();
            var spaces = browser.Spaces.ToDictionary(s => s.Id);
            var newSpaces = Objects(plan["spaces"]).Select(o =>
            {
                var id = Parse(o["id"]);
                var space = spaces.TryGetValue(id, out var existing) ? existing : new Space { Id = id };
                space.Name = Text(o["name"]) ?? space.Name;
                space.Icon = Text(o["icon"]) ?? space.Icon;
                space.Color = Text(o["color"]) ?? space.Color;
                space.ProfileId = Parse(o["profile"]);
                var open = space.Sections.Tabs;
                var added = space.Sections.Pinned.SelectMany(PinnedItems.Tabs).Where(newPins.Contains).ToList();
                space.Pinned.Clear();
                space.TabItems.Clear();
                space.TabItems.AddRange(open);
                space.Pinned.AddRange(Objects(o["pinned"]).Select(MakeItem));
                space.Pinned.AddRange(added);
                if (includesTabs)
                {
                    // Empty tabs and Tuff's own pages were never sent, so sync can't mean to close them.
                    space.TabItems.RemoveAll(t => t is Tab tab && Addresses.IsWebPage(tab.Url) && !IsNewTab(tab));
                    space.TabItems.AddRange(Objects(o["tabs"]).Where(t => !newPins.Any(p => p.Id == Parse(t["id"]))).Select(t => MakeTab(t, pinned: false)));
                }
                return space;
            }).ToList();
            // A profile sync doesn't know has something of the user's in it, so it stays.
            browser.Profiles.RemoveAll(p => newProfiles.Contains(p));
            browser.Profiles.InsertRange(0, newProfiles);
            foreach (var lost in browser.Spaces.Where(s => !newSpaces.Contains(s))) newSpaces[0].TabItems.AddRange(lost.Sections.Tabs);
            browser.Spaces.Clear();
            browser.Spaces.AddRange(newSpaces);
            browser.SetCurrentIndex(Math.Max(0, newSpaces.FindIndex(s => s.Id == current)));
            browser.ApplyTabArea();
            browser.Edited();
        });
        browser.Settle(homes, selected);
        return revision;
    }

    private static IEnumerable<JsonObject> Objects(JsonNode? node) => (node as JsonArray ?? []).OfType<JsonObject>();
    private static string? Text(JsonNode? node) => node is JsonValue value && value.TryGetValue<string>(out var text) ? text : null;
    private static Guid Parse(JsonNode? node) => Guid.TryParse(Text(node), out var id) ? id : Guid.NewGuid();
}
