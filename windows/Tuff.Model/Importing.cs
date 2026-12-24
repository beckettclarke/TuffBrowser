using System.Text.Json.Nodes;

namespace Tuff.Model;

/// <summary>Puts the tabs and spaces tuff-core read from another browser in Tuff's sidebar. The rest of an import (history,
/// bookmarks, passwords) the core keeps itself.</summary>
public static class Importing
{
    /// <summary>What went in, by the names `import.summary` has.</summary>
    public static JsonObject Add(Browser browser, Profile profile, JsonObject read, NewTabPosition position)
    {
        var counts = new JsonObject();
        browser.Batch(() =>
        {
            // Never another profile's space: its tabs would open signed in as someone else. Its layout's spaces come first, so
            // that a profile without one gets those.
            var home = browser.CurrentSpace.ProfileId == profile.Id ? browser.CurrentSpace : browser.Spaces.FirstOrDefault(s => s.ProfileId == profile.Id);
            if (read["layout"] is JsonObject layout) AddLayout(browser, profile, layout, counts);
            if (read["open"] is JsonObject open && Tabs(open["pinned"]).Concat(Tabs(open["tabs"])).Any() | Objects(open["groups"]).Any())
                AddOpen(home ?? browser.Spaces.FirstOrDefault(s => s.ProfileId == profile.Id) ?? NewSpace(browser, profile, profile.Name, null), open, position, counts);
            browser.Edited();
        });
        return counts;
    }

    private static void AddLayout(Browser browser, Profile profile, JsonObject layout, JsonObject counts)
    {
        int spaces = 0, pinned = 0, favorites = 0;
        foreach (var read in Objects(layout["spaces"]))
        {
            var space = NewSpace(browser, profile, Text(read, "name"), Text(read, "color"));
            space.Pinned.AddRange(Objects(read["pinned"]).Select(Item));
            (spaces, pinned) = (spaces + 1, pinned + space.PinnedTabs.Count());
        }
        var present = profile.Favorites.Select(Key).ToHashSet();
        foreach (var tab in Tabs(layout["favorites"]).Where(t => present.Add(Key(t))))
        {
            tab.HomeUrl = tab.Url;
            profile.Favorites.Add(tab);
            favorites++;
        }
        (counts["spaces"], counts["pinnedTabs"], counts["favorites"]) = (spaces, pinned, favorites);
    }

    /// <summary>Each group becomes a folder, pinned tabs stay pinned and the rest join the space's list. A page already there isn't
    /// added again, so importing twice changes nothing.</summary>
    private static void AddOpen(Space space, JsonObject open, NewTabPosition position, JsonObject counts)
    {
        var present = space.AllTabs.Select(Key).ToHashSet();
        int tabs = 0, groups = 0;
        List<Tab> New(JsonNode? from, bool pinned)
        {
            var found = Tabs(from).Where(t => present.Add(Key(t))).ToList();
            if (pinned) foreach (var tab in found) tab.HomeUrl = tab.Url;
            tabs += found.Count;
            return found;
        }
        space.Pinned.AddRange(New(open["pinned"], true));
        foreach (var group in Objects(open["groups"]))
        {
            var fresh = New(group["tabs"], true);
            if (fresh.Count == 0) continue;
            var name = Text(group, "name") is { Length: > 0 } given ? given : "Tab Group";
            var folder = space.Pinned.OfType<Folder>().FirstOrDefault(f => string.Equals(f.Name, name, StringComparison.CurrentCultureIgnoreCase));
            if (folder is null)
            {
                folder = new Folder { Name = name, Color = Text(group, "color") is { Length: > 0 } color ? color : null, IsOpen = group["isOpen"]?.GetValue<bool>() ?? true };
                space.Pinned.Add(folder);
                groups++;
            }
            folder.Items.AddRange(fresh);
        }
        var loose = New(open["tabs"], false);
        space.TabItems.InsertRange(position == NewTabPosition.Top ? 0 : space.TabItems.Count, loose);
        (counts["openTabs"], counts["tabGroups"]) = (tabs, groups);
    }

    /// <summary>At the end of the row, without going to it.</summary>
    private static Space NewSpace(Browser browser, Profile profile, string name, string? color)
    {
        var (names, colors, icons) = (browser.Spaces.Select(s => s.Name).ToHashSet(), browser.Spaces.Select(s => s.Color).ToHashSet(), browser.Spaces.Select(s => s.Icon).ToHashSet());
        var unique = name;
        for (var n = 2; names.Contains(unique); n++) unique = $"{name} {n}";
        var space = new Space
        {
            Name = unique, ProfileId = profile.Id,
            Color = color is { Length: > 0 } ? color : Look.SpaceColors.FirstOrDefault(c => !colors.Contains(c)) ?? Look.SpaceColors[browser.Spaces.Count % Look.SpaceColors.Length],
            Icon = Look.SpaceIcons.FirstOrDefault(i => !icons.Contains(i)) ?? "sparkles",
        };
        browser.Spaces.Add(space);
        return space;
    }

    private static PinnedItem Item(JsonObject read)
    {
        if (read["items"] is null) { var tab = Made(read); tab.HomeUrl = tab.Url; return tab; }
        var folder = new Folder { Name = Text(read, "name") };
        folder.Items.AddRange(Objects(read["items"]).Select(Item));
        return folder;
    }

    private static Tab Made(JsonObject read) => new() { Url = Text(read, "url"), Title = Text(read, "title") };
    private static IEnumerable<Tab> Tabs(JsonNode? list) => Objects(list).Select(Made);
    private static IEnumerable<JsonObject> Objects(JsonNode? list) => (list as JsonArray)?.OfType<JsonObject>() ?? [];
    private static string Text(JsonObject from, string key) => from[key]?.GetValue<string>().Trim() ?? "";
    private static string Key(Tab tab) => tab.Url is { } url ? Browser.DuplicateKey(url) : "";
}
