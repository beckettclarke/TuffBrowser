using System.Text.Json.Nodes;

namespace Tuff.Model;

public enum SuggestionKind { Go, Search, History, Bookmark, Tab, Copy, Command, Archived, Space, Setting, Extension }

/// <summary>A row of the command bar.</summary>
public sealed record Suggestion(SuggestionKind Kind, string Id, string Title, string Subtitle, string Symbol)
{
    public string? Url { get; init; }
    public string? Value { get; init; }
    public string? Icon { get; init; }
    public string? Keys { get; init; }
    /// <summary>The row of a Settings page.</summary>
    public string? Anchor { get; init; }
    public Tab? Tab { get; init; }
}

public sealed record Bang(string Trigger, string Name, bool IsTrailing);

/// <summary>What the command bar shows for typed text.</summary>
public sealed record Suggestions(IReadOnlyList<Suggestion> Items, string? Completion, Bang? Bang, string? SuggestUrl, string Query);

public enum BarMode { NewTab, EditCurrent, SplitTab }

/// <summary>Puts together what the core finds (history, bookmarks, searches, sums) and what the app knows (tabs, commands,
/// spaces), in the Mac app's order (`CommandBarView.refresh`).</summary>
public static class SuggestionMixer
{
    public const int Limit = 8;

    public static Suggestions Mix(JsonObject core, string typed, BarMode mode, Browser browser, AppSettings settings, Shortcuts shortcuts)
    {
        var query = Text(core["query"]) ?? typed.Trim();
        var items = (core["items"] as JsonArray ?? []).OfType<JsonObject>().Select(FromCore).ToList();
        var bang = core["bang"] is JsonObject b ? new Bang(Text(b["trigger"]) ?? "", Text(b["name"]) ?? "", b["trailing"]?.GetValue<bool>() ?? false) : null;
        var all = (mode == BarMode.SplitTab ? browser.TabsOf(browser.CurrentSpace) : browser.AllTabs).Where(t => t != browser.SelectedTab && !t.IsBlank).ToList();
        var result = new List<Suggestion>();

        if (query.Length == 0 && bang is null)
        {
            result.AddRange(all.OrderByDescending(t => t.LastActive).Take(mode == BarMode.SplitTab ? Limit : 4).Select(t => TabRow(t, "Recent Tab")));
            var open = result.Select(r => r.Url).ToHashSet();
            result.AddRange(items.Where(i => !open.Contains(i.Url)));
            return new(Trim(result), null, null, null, query);
        }

        if (AsksForSettings(query) is not null) items = [.. items.Take(1)];
        var first = core["first"]?.GetValue<int>() ?? items.Count;
        result.AddRange(items.Take(first));
        if (bang is null)
        {
            if (mode != BarMode.SplitTab)
            {
                var commands = Commands.Matching(query, 3).Select(c => new Suggestion(SuggestionKind.Command, "command:" + c.Id, c.Title.TrimEnd('…'), c.Group, c.Symbol) { Value = c.Id, Keys = shortcuts.Keys(c.Id) }).ToList();
                var spaces = browser.Spaces.Where(s => s != browser.CurrentSpace && query.Length >= 2 && s.Name.StartsWith(query, StringComparison.CurrentCultureIgnoreCase))
                    .Take(2).Select(s => new Suggestion(SuggestionKind.Space, "space:" + s.Id, s.Name, "Space", s.Icon) { Value = s.Id.ToString() });
                commands.AddRange(spaces);
                commands.AddRange(SettingRows(query, 3 - Math.Min(3, commands.Count)));
                // A command named in full comes before the search for its name.
                if (commands.FirstOrDefault() is { } exact && (string.Equals(exact.Title, query, StringComparison.CurrentCultureIgnoreCase) || AsksForSettings(query) is not null && query[8] == ':')) result.InsertRange(0, commands);
                else result.AddRange(commands);
            }
            var openTabs = settings.Search.OpenTabSuggestions || mode == BarMode.SplitTab
                ? all.Where(t => t.DisplayTitle.Contains(query, StringComparison.CurrentCultureIgnoreCase) || t.Url!.Contains(query, StringComparison.OrdinalIgnoreCase)).Take(2).ToList() : [];
            result.AddRange(openTabs.Select(t => TabRow(t, mode == BarMode.SplitTab ? "Open in Split View" : "Switch to Tab")));
            var shown = openTabs.Select(t => t.Url).ToHashSet();
            if (settings.Search.HistorySuggestions && !browser.IsPrivate && query.Length >= 2)
            {
                var open = browser.AllTabs.Select(t => t.Url).ToHashSet();
                foreach (var entry in browser.ArchivedTabs.AsEnumerable().Reverse().Where(t => t.ProfileId == browser.CurrentProfile.Id && !open.Contains(t.Url)
                    && (t.Title.Contains(query, StringComparison.CurrentCultureIgnoreCase) || t.Url!.Contains(query, StringComparison.OrdinalIgnoreCase))).Take(2))
                {
                    shown.Add(entry.Url);
                    result.Add(new(SuggestionKind.Archived, "archived:" + entry.Id, entry.Title, "Archived Tab · " + Addresses.DisplayHost(entry.Url!), "archivebox") { Url = entry.Url, Value = entry.Id.ToString() });
                }
            }
            if (query.Length >= 3)
                result.AddRange(InternalPages.All.Where(p => p.Title.StartsWith(query, StringComparison.CurrentCultureIgnoreCase))
                    .Select(p => new Suggestion(SuggestionKind.Go, "page:" + p.Name, p.Title, "Tuff", p.Symbol) { Url = InternalPages.Url(p.Name) }));
            result.AddRange(items.Skip(first).Where(i => !shown.Contains(i.Url)));
        }
        return new(Trim(result), Text(core["completion"]), bang, settings.General.SearchSuggestions ? Text(core["suggestURL"]) : null, query);
    }

    /// <summary>What "settings: passwords" (or "settings passwords") looks for in Settings; null for any other text.</summary>
    private static string? AsksForSettings(string query) => query.StartsWith("settings", StringComparison.OrdinalIgnoreCase) && query.Length > 8 && query[8] is ':' or ' ' ? query[9..].Trim() : null;

    /// <summary>Pages of Settings that a query names, and down to single settings when it asks for those.</summary>
    private static IEnumerable<Suggestion> SettingRows(string query, int limit)
    {
        static Suggestion Page(SettingsPageInfo p) => new(SuggestionKind.Setting, "settings:" + p.Id, p.Title, "Settings", p.Symbol) { Value = p.Id };
        if (AsksForSettings(query) is { } rest)
        {
            if (rest.Length == 0) return SettingsIndex.Pages.Take(Limit - 1).Select(Page);
            return SettingsIndex.FindPages(rest).Select(Page)
                .Concat(SettingsIndex.Find(rest).Select(e => new Suggestion(SuggestionKind.Setting, $"setting:{e.Page}/{e.Title}", e.Title, "Settings › " + e.Location, SettingsIndex.Page(e.Page).Symbol) { Value = e.Page, Keys = null, Anchor = e.Anchor })).Take(Limit - 1);
        }
        var words = SettingsIndex.Normalize(query).Split(' ', StringSplitOptions.RemoveEmptyEntries);
        if (query.Length < 3 || words.Length == 0) return [];
        return SettingsIndex.Pages.Where(p => words.All(w => $"{p.Title} settings {p.Keywords}".Split(' ').Any(k => SettingsIndex.Normalize(k).StartsWith(w, StringComparison.Ordinal))))
            .OrderByDescending(p => SettingsIndex.Normalize(p.Title).StartsWith(words[0], StringComparison.Ordinal)).Take(limit).Select(Page);
    }

    /// <summary>The search engine's own suggestions go last, without repeating what's there.</summary>
    public static IReadOnlyList<Suggestion> WithRemote(IReadOnlyList<Suggestion> items, IEnumerable<string> remote, string query, string engine) =>
        Trim([.. items, .. remote.Where(r => !string.Equals(r, query, StringComparison.OrdinalIgnoreCase)).Take(5)
            .Select(r => new Suggestion(SuggestionKind.Search, "search:" + r, r, "Search " + engine, "magnifyingglass") { Value = r })]);

    /// <summary>What an OpenSearch endpoint answers: `["query", ["suggestion", …], …]`.</summary>
    public static IReadOnlyList<string> ParseRemote(string json)
    {
        try { return JsonNode.Parse(json) is JsonArray { Count: > 1 } a && a[1] is JsonArray list ? [.. list.Select(Text).OfType<string>()] : []; }
        catch (System.Text.Json.JsonException) { return []; }
    }

    private static List<Suggestion> Trim(IEnumerable<Suggestion> items) => [.. items.DistinctBy(i => i.Id).Take(Limit)];

    private static Suggestion TabRow(Tab tab, string subtitle) =>
        new(SuggestionKind.Tab, "tab:" + tab.Id, tab.DisplayTitle, subtitle, "rectangle.on.rectangle") { Tab = tab, Url = tab.Url, Icon = tab.FaviconUrl };

    private static Suggestion FromCore(JsonObject item)
    {
        var kind = Text(item["kind"]) switch
        {
            "go" => SuggestionKind.Go, "search" => SuggestionKind.Search, "bookmark" => SuggestionKind.Bookmark, "copy" => SuggestionKind.Copy, _ => SuggestionKind.History,
        };
        var symbol = kind switch
        {
            SuggestionKind.Go => "arrow.up.right", SuggestionKind.Search => "magnifyingglass", SuggestionKind.Bookmark => "star",
            SuggestionKind.Copy => "equal.circle", _ => "clock",
        };
        return new(kind, Text(item["id"]) ?? "", Text(item["title"]) ?? "", Text(item["subtitle"]) ?? "", symbol) { Url = Text(item["url"]), Value = Text(item["value"]) };
    }

    private static string? Text(JsonNode? node) => node is JsonValue value && value.TryGetValue<string>(out var text) ? text : null;
}
