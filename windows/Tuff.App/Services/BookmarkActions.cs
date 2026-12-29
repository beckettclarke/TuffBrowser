using System.Text.Json.Nodes;
using Tuff.Model;

namespace Tuff;

/// <summary>Adding, editing and opening bookmarks, for the menus, the bar and the page at tuff://bookmarks (`bm.*`). The core
/// keeps them.</summary>
public static class BookmarkActions
{
    private static readonly List<(JsonObject Bookmark, string? Folder, int Index, string Profile)> s_deleted = [];

    /// <summary>Incognito windows show the main window's.</summary>
    public static string ProfileId(MainWindow window) => (window.Browser.IsPrivate ? App.MainBrowser : window.Browser).CurrentProfile.Id.ToString();

    public static async Task<JsonArray> List(MainWindow window) =>
        await App.Core.Try("bookmarks.list", new() { ["profile"] = ProfileId(window) }) as JsonArray ?? [];

    private static string Text(JsonNode? node) => node is JsonValue v && v.TryGetValue<string>(out var s) ? s : "";

    /// <summary>Where a bookmark is: its list, the folder that is, and its place in it.</summary>
    private static (JsonObject Item, string? Folder, int Index)? Find(JsonArray items, string id, string? folder = null)
    {
        for (var i = 0; i < items.Count; i++)
        {
            if (items[i] is not JsonObject item) continue;
            if (string.Equals(Text(item["id"]), id, StringComparison.OrdinalIgnoreCase)) return (item, folder, i);
            if (item["children"] is JsonArray children && Find(children, id, Text(item["id"])) is { } found) return found;
        }
        return null;
    }

    private static IEnumerable<string> Pages(JsonObject item) => item["children"] is JsonArray children
        ? children.OfType<JsonObject>().SelectMany(Pages) : Text(item["url"]) is { Length: > 0 } url ? [url] : [];

    public static bool HasPages(JsonObject item) => Pages(item).Any();

    /// <summary>Bookmarks the page showing, or edits its bookmark.</summary>
    public static async Task BookmarkPage(MainWindow window)
    {
        // The page may go somewhere else while its card is open.
        if (window.Browser.SelectedTab is not { Url: var address } tab || !Addresses.IsWebPage(address)) return;
        var profile = ProfileId(window);
        if (await App.Core.Try("bookmarks.find", new() { ["profile"] = profile, ["url"] = address }) is JsonObject known) { await Edit(window, known); return; }
        var result = await window.Prompts.Ask(new Prompt { Symbol = "star", SymbolColor = new(242, 194, 56), IconUrl = tab.FaviconUrl, Title = "Bookmark this page", Subtitle = Addresses.DisplayHost(address!), Confirm = "Add", Fields = [new("Name", tab.DisplayTitle)] });
        if (!result.Confirmed) return;
        if (await App.Core.Try("bookmarks.add", new() { ["profile"] = profile, ["url"] = address, ["title"] = result.Fields[0] }) is null) window.Toast("exclamationmark.triangle", "Couldn’t save the bookmark");
        else window.Toast("star", "Bookmarked");
    }

    public static async Task Edit(MainWindow window, JsonObject item)
    {
        var (id, url, isFolder) = (Text(item["id"]), Text(item["url"]), item["children"] is JsonArray);
        var result = await window.Prompts.Ask(new Prompt
        {
            Symbol = isFolder ? "folder" : "star", Title = isFolder ? "Rename folder" : "Edit bookmark", Confirm = "Save", Alternate = "Delete",
            Fields = isFolder ? [new("Name", Text(item["title"]))] : [new("Name", Text(item["title"])), new("Address", url)],
        });
        if (result.Alternate) { await Delete(window, id); return; }
        if (!result.Confirmed) return;
        var change = new JsonObject { ["profile"] = ProfileId(window), ["id"] = id, ["title"] = result.Fields[0] };
        if (!isFolder && result.Fields[1].Trim().Length > 0) change["url"] = result.Fields[1].Trim();
        await App.Core.Try("bookmarks.update", change);
    }

    public static async Task<bool> Delete(MainWindow window, string id)
    {
        if (Find(await List(window), id) is not { } found) return false;
        var pages = found.Item["children"] is JsonArray ? Pages(found.Item).Count() : 0;
        if (pages > 0 && !await window.Prompts.Present(new Prompt
            { Symbol = "folder", Title = $"Delete “{Text(found.Item["title"])}”?", Message = pages == 1 ? "The bookmark in it is deleted too." : $"The {pages} bookmarks in it are deleted too.", Confirm = "Delete", Destructive = true })) return false;
        await App.Core.Ask("bookmarks.remove", new() { ["profile"] = ProfileId(window), ["id"] = id });
        s_deleted.Add(((JsonObject)found.Item.DeepClone(), found.Folder, found.Index, ProfileId(window)));
        if (s_deleted.Count > 20) s_deleted.RemoveAt(0);
        return true;
    }

    private static async Task<string> PutBack(JsonObject item, string? folder, int index, string profile)
    {
        var to = new JsonObject { ["profile"] = profile, ["index"] = index };
        if (folder is not null) to["folder"] = folder;
        if (item["children"] is not JsonArray children)
        {
            (to["url"], to["title"]) = (Text(item["url"]), Text(item["title"]));
            return Text((await App.Core.Ask("bookmarks.add", to))?["id"]);
        }
        to["name"] = Text(item["title"]);
        var id = Text((await App.Core.Ask("bookmarks.addFolder", to))?["id"]);
        for (var i = 0; i < children.Count; i++) if (children[i] is JsonObject child) await PutBack(child, id, i, profile);
        return id;
    }

    public static async Task<JsonNode?> Answer(Page page, string command, JsonObject body)
    {
        var window = page.Window;
        var profile = ProfileId(window);
        var id = Text(body["id"]);
        switch (command)
        {
            case "bm.tree": return new JsonObject { ["items"] = new JsonArray([.. (await List(window)).OfType<JsonObject>().Select(i => (JsonNode)ForPage(i))]), ["canUndo"] = s_deleted.LastOrDefault().Profile == profile };
            case "bm.open":
                // Only what the page can't link to itself comes here, like a bookmarklet. It never runs in this page.
                if (Find(await List(window), id) is not { Item: var opened } || Text(opened["url"]) is not { Length: > 0 } address) return false;
                Open(window, address, newTab: true);
                return true;
            case "bm.openAll":
                if (Find(await List(window), id) is not { } folder) return false;
                await OpenAll(window, folder.Item);
                return true;
            case "bm.edit":
                if (Find(await List(window), id) is { } edited) await Edit(window, edited.Item);
                return true;
            case "bm.delete": return await Delete(window, id);
            case "bm.undo":
                if (s_deleted.Count == 0 || s_deleted[^1].Profile != profile) return false;
                var last = s_deleted[^1];
                s_deleted.RemoveAt(s_deleted.Count - 1);
                var stillThere = last.Folder is null || Find(await List(window), last.Folder) is not null;
                return await PutBack(last.Bookmark, stillThere ? last.Folder : null, last.Index, profile);
            case "bm.move":
            {
                var move = new JsonObject { ["profile"] = profile, ["id"] = id };
                if (Text(body["folder"]) is { Length: > 0 } into) move["folder"] = into;
                if (body["index"] is JsonValue at) move["index"] = at.DeepClone();
                await App.Core.Ask("bookmarks.move", move);
                return true;
            }
            case "bm.newFolder": await NewFolder(window, Text(body["folder"])); return true;
            case "bm.importFile" or "bm.importBrowser": window.OpenSettings("import"); return true;
            case "bm.exportFile": window.Run("exportBookmarks"); return true;
            case "bm.bookmarksBar": window.Run("bookmarksBar"); return App.Settings.Current.Tabs.ShowBookmarksBar;
            default: throw new CoreException("Unknown command");
        }
    }

    public static bool IsScript(string? url) => url?.StartsWith("javascript:", StringComparison.OrdinalIgnoreCase) == true;

    /// <summary>Goes to a bookmark in the tab you're on. A bookmarklet runs in the page there, and never in one of Tuff's own.</summary>
    public static void Open(MainWindow window, string url, bool newTab = false, bool select = true)
    {
        if (!IsScript(url))
        {
            if (newTab || window.Browser.SelectedTab is not { } tab) window.Browser.NewTab(url, select); else window.Navigate(tab, url);
            return;
        }
        if (!newTab && window.SelectedPage is { IsInternal: false, Core: not null } page && Addresses.IsWebPage(page.Tab.Url)) _ = page.Evaluate(Uri.UnescapeDataString(url["javascript:".Length..]), gesture: true);
        else window.Toast("star", "Open a page first, then this bookmark: it runs in the page");
    }

    /// <summary>Saves the bookmarks as an HTML file other browsers can import, and says what happened.</summary>
    public static async Task<string?> Export(Microsoft.UI.Xaml.Window window, string profile, string? to = null)
    {
        if ((to ?? await Pickers.Save(window, "Tuff Bookmarks.html")) is not { } file) return null;
        if (await App.Core.Try("bookmarks.export", new() { ["profile"] = profile }) is not JsonObject made) return "Couldn’t read the bookmarks.";
        try { await File.WriteAllTextAsync(file, Text(made["html"])); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { return $"Couldn’t save {Path.GetFileName(file)}."; }
        var count = made["count"]!.GetValue<int>();
        return $"Exported {count:N0} {(count == 1 ? "bookmark" : "bookmarks")} to {Path.GetFileName(file)}.";
    }

    /// <summary>A menu's rows for them, with folders as menus of their own.</summary>
    public static Menu Fill(MainWindow window, Menu menu, JsonArray items, string empty = "Empty Folder")
    {
        foreach (var item in items.OfType<JsonObject>())
        {
            if (item["separator"] is not null) menu.Line();
            else if (item["children"] is JsonArray children)
                menu.Sub(Menu.Short(Text(item["title"])), "folder", sub =>
                {
                    Fill(window, sub, children);
                    if (Pages(item).Count() > 1) sub.Line().Item("Open All in New Tabs", "square.on.square", () => _ = OpenAll(window, item));
                });
            else { var url = Text(item["url"]); menu.Page(Text(item["title"]), url, () => Open(window, url, Views.IsCtrlDown, select: false)); }
        }
        if (items.Count == 0) menu.Item(empty, null, () => { }, enabled: false);
        return menu;
    }

    public static async Task NewFolder(MainWindow window, string? parent = null, int? place = null)
    {
        var result = await window.Prompts.Ask(new Prompt { Symbol = "folder.badge.plus", Title = "New folder", Confirm = "Create", Fields = [new("Name", "New Folder")] });
        if (!result.Confirmed) return;
        var add = new JsonObject { ["profile"] = ProfileId(window), ["name"] = result.Fields[0] };
        if (!string.IsNullOrEmpty(parent)) add["folder"] = parent;
        if (place is { } index) add["index"] = index;
        await App.Core.Try("bookmarks.addFolder", add);
    }

    public static async Task OpenAll(MainWindow window, JsonObject folder)
    {
        var pages = Pages(folder).Where(Addresses.IsWebPage).ToList();
        if (pages.Count > 12 && !await window.Prompts.Present(new Prompt { Symbol = "square.on.square", Title = $"Open {pages.Count} tabs?", Message = "Opening this many at once can slow your PC down for a while.", Confirm = "Open All" })) return;
        window.Browser.Batch(() => { for (var i = 0; i < pages.Count; i++) window.Browser.NewTab(pages[i], select: i == 0); });
    }

    private static JsonObject ForPage(JsonObject item)
    {
        var (url, isSeparator) = (Text(item["url"]), item["separator"] is not null);
        var shown = new JsonObject { ["id"] = Text(item["id"]), ["title"] = Text(item["title"]) };
        if (item["added"] is JsonValue added && added.TryGetValue<double>(out var at)) shown["added"] = at * 1000;
        if (isSeparator) shown["sep"] = true;
        else if (item["children"] is JsonArray children) (shown["folder"], shown["children"]) = (true, new JsonArray([.. children.OfType<JsonObject>().Select(c => (JsonNode)ForPage(c))]));
        else
        {
            Uri.TryCreate(url, UriKind.Absolute, out var uri);
            (shown["url"], shown["host"], shown["iconHost"]) = (url, Addresses.DisplayHost(url), uri?.Host.ToLowerInvariant() ?? "");
            shown["linkable"] = uri?.Scheme is "http" or "https" or "file" or "ftp" or InternalPages.Scheme;
        }
        return shown;
    }
}
