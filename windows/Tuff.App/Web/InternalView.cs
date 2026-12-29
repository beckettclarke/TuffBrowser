using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using Microsoft.Web.WebView2.Core;
using Tuff.Model;
using Windows.Storage.Streams;

namespace Tuff;

/// <summary>Tuff's own pages (tuff://history and the rest): serves them, and answers what they ask the app. Only web views made for
/// them get this (`Page.IsInternal`), and those never show a website.</summary>
public static class InternalView
{
    /// <summary>The pages were written for WebKit's message handlers; this gives them the same function over WebView2's.</summary>
    private const string Bridge = """
        (() => {
          if (location.protocol !== 'tuff:' || window !== top) return;
          const waiting = new Map(); let next = 0;
          const web = window.chrome.webview;
          web.addEventListener('message', e => {
            const w = waiting.get(e.data.id); if (!w) return;
            waiting.delete(e.data.id);
            e.data.error == null ? w[0](e.data.result) : w[1](new Error(e.data.error));
          });
          window.webkit = { messageHandlers: { tuff: { postMessage: body => new Promise((ok, no) => {
            const id = ++next; waiting.set(id, [ok, no]); web.postMessage({ id, body });
          }) } } };
          // Only the app can be told where a dropped file is.
          window.tuffDropped = files => web.postMessageWithAdditionalObjects({ dropped: true }, files);
        })();
        """;

    private static readonly Dictionary<string, string> s_pages = [];

    public static async void Attach(Page page, CoreWebView2 core)
    {
        core.AddWebResourceRequestedFilter("tuff://*", CoreWebView2WebResourceContext.All);
        core.WebResourceRequested += (_, e) => Serve(page, core, e);
        core.WebMessageReceived += async (_, e) =>
        {
            // The page asking is what counts, not what the view shows by now.
            if (InternalPages.Name(e.Source) is not { } name || JsonNode.Parse(e.WebMessageAsJson) is not JsonObject message) return;
            if (message["dropped"] is not null)
            {
                var opened = e.AdditionalObjects.OfType<CoreWebView2File>().Select(f => f.Path).ToList().Count(path => Torrents.Open(page.Window, path));
                if (opened == 0) page.Window.Toast("doc", "Only torrent files can be dropped here");
                return;
            }
            if (message["body"] is not JsonObject body) return;
            var answer = new JsonObject { ["id"] = message["id"]?.DeepClone() };
            try { answer["result"] = (await Answer(page, body["cmd"]?.GetValue<string>() ?? "", body))?.DeepClone(); }
            catch (Exception error)
            {
                // Whatever it is, the page waits for an answer.
                if (error is not CoreException) Log.Write($"{name}: {error}");
                answer["error"] = error.Message;
            }
            try { core.PostWebMessageAsJson(answer.ToJsonString()); }
            catch (Exception) { }  // The tab closed while it waited.
        };
        await core.AddScriptToExecuteOnDocumentCreatedAsync(Bridge);
    }

    // Serving

    private static void Serve(Page page, CoreWebView2 core, CoreWebView2WebResourceRequestedEventArgs e)
    {
        var environment = core.Environment;
        void Respond(byte[] data, string type, int status = 200, bool cached = false) =>
            e.Response = environment.CreateWebResourceResponse(Stream(data), status, status == 200 ? "OK" : "Not Found",
                $"Content-Type: {type}\nCache-Control: {(cached ? "max-age=3600" : "no-store")}"
                + (type.StartsWith("text/html") ? "\nContent-Security-Policy: default-src 'none'; img-src tuff: data:; style-src 'unsafe-inline'; script-src 'unsafe-inline'" : ""));

        if (!Uri.TryCreate(e.Request.Uri, UriKind.Absolute, out var uri)) return;
        if (uri.Host == "favicon")
        {
            var host = System.Web.HttpUtility.ParseQueryString(uri.Query)["host"] ?? "";
            if (Favicons.ForHost(host) is { } icon) Respond(icon, "image/png", cached: true); else Respond([], "image/png", 404);
            return;
        }
        if (Html(uri.Host, page.Window.Theme) is { } html) Respond(Encoding.UTF8.GetBytes(html), "text/html; charset=utf-8");
        else Respond(Encoding.UTF8.GetBytes("<!doctype html><title>Not found</title><p style='font:14px system-ui;padding:24px'>Tuff has no page here."), "text/html; charset=utf-8", 404);
    }

    private static IRandomAccessStream Stream(byte[] data) => new MemoryStream(data).AsRandomAccessStream();

    private static string? Html(string name, Theme theme)
    {
        if (!s_pages.TryGetValue(name, out var html))
        {
            var file = Paths.Beside(Path.Combine("Pages", name + ".html"));
            if (name.Any(c => !char.IsAsciiLetter(c)) || !File.Exists(file)) return null;
            s_pages[name] = html = File.ReadAllText(file)
                // The pages ask for Apple's fonts first; Windows' are named here.
                .Replace("-apple-system, ", "'Segoe UI Variable Text', 'Segoe UI', ").Replace("ui-rounded, ", "'Segoe UI Variable Display', ").Replace("ui-monospace, ", "'Cascadia Mono', Consolas, ")
                .Replace("⌘-click", "Ctrl-click").Replace("⌘click", "Ctrl-click").Replace("Show in Finder", "Show in Folder").Replace("Move to Trash", "Move to Recycle Bin")
                .Replace("the Trash", "the Recycle Bin").Replace("Apps & Disk Images", "Apps & Installers")
                .Replace("toast('Use Open Torrent File… to pick torrent files from Finder')", "window.tuffDropped([...e.dataTransfer.files])")
                .Replace("from Finder", "from File Explorer").Replace("Like en0 or utun3;", "Like Ethernet or Wi-Fi;").Replace("'WebKit downloads", "'The browser downloads");
        }
        var keys = App.Shortcuts.Keys("bookmark") is { } bookmark ? new JsonObject { ["bookmark"] = bookmark } : [];
        return html.Replace("__ACCENT__", theme.Tint.Accent().ToString()).Replace("__KEYS__", keys.ToJsonString().Replace("</", "<\\/"));
    }

    // Answers

    private static string Text(JsonObject body, string name) => body[name] is JsonValue v && v.TryGetValue<string>(out var s) ? s : "";
    private static double? Number(JsonNode? node) => node is JsonValue v && v.TryGetValue<double>(out var n) ? n : null;
    private static double Now(DateTimeOffset at) => at.ToUnixTimeMilliseconds();

    private static Task<JsonNode?> Answer(Page page, string command, JsonObject body)
    {
        var profile = page.Window.Browser.ProfileOf(page.Tab).Id;
        return command.StartsWith("dl.", StringComparison.Ordinal) ? DownloadsPage.Answer(page, command, body)
            : command.StartsWith("bm.", StringComparison.Ordinal) ? BookmarkActions.Answer(page, command, body)
            : History(page, profile.ToString(), command, body);
    }

    private static string IconHost(string url) => Uri.TryCreate(url, UriKind.Absolute, out var uri) ? uri.Host.ToLowerInvariant() : "";

    private static async Task<JsonNode?> History(Page page, string profile, string command, JsonObject body)
    {
        var core = App.Core;
        var window = page.Window;
        var saving = App.Settings.Current.Privacy.SaveHistory;
        // Pages count in milliseconds, the core in seconds.
        double? Seconds(string name) => Number(body[name]) / 1000;
        switch (command)
        {
            case "history.list":
            {
                var host = Text(body, "host");
                var ask = new JsonObject { ["profile"] = profile, ["query"] = Text(body, "query"), ["offset"] = (int)(Number(body["offset"]) ?? 0), ["limit"] = (int)Math.Min(500, Number(body["limit"]) ?? 200) };
                if (host.Length > 0) ask["host"] = host.ToLowerInvariant();
                if (Seconds("start") is { } start) ask["start"] = start;
                if (Seconds("end") is { } end) ask["end"] = end;
                var found = await core.Ask("history.browse", ask) as JsonObject ?? [];
                foreach (var item in (found["items"] as JsonArray ?? []).OfType<JsonObject>())
                {
                    item["time"] = Number(item["time"]) * 1000;
                    item["iconHost"] = IconHost(Text(item, "url"));
                }
                found["saving"] = saving;
                return found;
            }
            case "history.overview":
            {
                var ranges = new JsonArray();
                foreach (var (name, value) in body["ranges"] as JsonObject ?? [])
                    if (value is JsonArray { Count: 2 } pair) ranges.Add(new JsonObject { ["name"] = name, ["start"] = Number(pair[0]) / 1000, ["end"] = Number(pair[1]) / 1000 });
                var found = await core.Ask("history.overview", new() { ["profile"] = profile, ["ranges"] = ranges, ["sites"] = (int)Math.Min(200, Number(body["sites"]) ?? 12) }) as JsonObject ?? [];
                found["archived"] = App.MainBrowser.ArchivedTabs.Count(t => t.ProfileId?.ToString() == profile);
                found["saving"] = saving;
                return found;
            }
            case "history.archived":
            {
                var query = Text(body, "query");
                var items = App.MainBrowser.ArchivedTabs.AsEnumerable().Reverse().Where(t => t.Url is not null && t.ProfileId?.ToString() == profile
                    && (query.Length == 0 || t.Title.Contains(query, StringComparison.CurrentCultureIgnoreCase) || t.Url.Contains(query, StringComparison.OrdinalIgnoreCase)))
                    .Select(t => (JsonNode)new JsonObject { ["id"] = t.Id.ToString(), ["url"] = t.Url, ["title"] = t.Title, ["host"] = Addresses.DisplayHost(t.Url!), ["iconHost"] = IconHost(t.Url!), ["time"] = Now(t.ClosedAt) }).ToArray();
                return new JsonObject { ["total"] = items.Length, ["items"] = new JsonArray(items), ["saving"] = true };
            }
            case "history.restoreArchived" or "history.forgetArchived":
            {
                var entry = Guid.TryParse(Text(body, "id"), out var id) ? App.MainBrowser.ArchivedTabs.FirstOrDefault(t => t.Id == id) : null;
                if (entry is null) return false;
                if (command == "history.restoreArchived") App.MainBrowser.ReopenArchived(entry);
                else { App.MainBrowser.ArchivedTabs.Remove(entry); App.MainBrowser.Edited(); }
                return true;
            }
            case "history.delete":
            {
                var urls = body["urls"] as JsonArray ?? [];
                var times = body["times"] as JsonArray ?? [];
                if (times.Count == urls.Count)
                    for (var i = 0; i < urls.Count; i++) await core.Ask("history.deleteVisit", new() { ["profile"] = profile, ["url"] = urls[i]?.DeepClone(), ["time"] = Number(times[i]) });
                else await core.Ask("history.delete", new() { ["profile"] = profile, ["urls"] = urls.DeepClone() });
                return true;
            }
            case "history.deleteRange":
            {
                if (Seconds("start") is not { } start || Seconds("end") is not { } end) return false;
                var label = Text(body, "label") is { Length: > 0 } l ? l : "this day";
                var when = label.ToLowerInvariant() is "today" or "yesterday" ? label.ToLowerInvariant() : "on " + label;
                if (!await window.Prompts.Present(new Prompt { Symbol = "calendar", Title = $"Remove {label}’s history?", Message = $"Every page you visited {when} is removed from your history. This can’t be undone.", Confirm = "Remove", Destructive = true })) return false;
                await core.Ask("history.deleteRange", new() { ["profile"] = profile, ["start"] = start, ["end"] = end });
                return true;
            }
            case "history.deleteHost":
            {
                var host = Text(body, "host").ToLowerInvariant();
                if (host.Length == 0) return false;
                var count = (int)(Number((await core.Ask("history.browse", new() { ["profile"] = profile, ["host"] = host, ["limit"] = 0 }))?["total"]) ?? 0);
                if (!await window.Prompts.Present(new Prompt { Symbol = "globe", Title = $"Remove {host} from history?", Subtitle = count == 1 ? "1 visit" : $"{count:N0} visits", Message = $"Every page you visited on {host} is removed from your history. This can’t be undone.", Confirm = "Remove", Destructive = true })) return false;
                await core.Ask("history.deleteHost", new() { ["profile"] = profile, ["host"] = host });
                return true;
            }
            case "history.clear": return await window.ClearHistory(profile);
            case "import": window.OpenSettings("import"); return true;
            case "settings": window.OpenSettings("privacy"); return true;
            case "tabSettings": window.OpenSettings("tabs"); return true;
            default: throw new CoreException("Unknown command");
        }
    }
}
