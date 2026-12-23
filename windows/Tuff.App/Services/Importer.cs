using System.IO.Compression;
using System.Text.Json.Nodes;
using Microsoft.Web.WebView2.Core;
using Tuff.Model;

namespace Tuff;

/// <summary>Brings another browser's data over: tuff-core reads it and keeps history, bookmarks and passwords; tabs, spaces and
/// cookies are put in place here.</summary>
public static class Importer
{
    public sealed record Kind(string Id, string Title);
    public sealed record Source(string Id, string Name, string Family, Kind[] Kinds, (string Id, string Name)[] Profiles);
    public sealed record Outcome(bool Worked, string Text);

    public static async Task<Source[]> Sources() => [.. (await App.Core.Try("import.sources") as JsonArray ?? []).OfType<JsonObject>().Select(s => new Source(
        Said(s, "id"), Said(s, "name"), Said(s, "family"),
        [.. Each(s["kinds"]).Select(k => new Kind(Said(k, "id"), Said(k, "title")))], [.. Each(s["profiles"]).Select(p => (Said(p, "id"), Said(p, "name")))]))];

    public static async Task<Outcome> Run(Source source, string from, IReadOnlyCollection<string> kinds, Profile into, PromptHost prompts)
    {
        try
        {
            JsonObject Asked(IEnumerable<string> wanted, string? password) => new()
            {
                ["source"] = source.Id, ["from"] = from, ["kinds"] = new JsonArray([.. wanted.Select(k => (JsonNode)k)]),
                ["profile"] = into.Id.ToString(), ["primaryPassword"] = password,
            };
            var read = (await App.Core.Ask("import.run", Asked(kinds, null)))!.AsObject();
            var (counts, problems) = (Counts(read), Problems(read));
            var wrong = false;
            while (read["locked"] is not null)
            {
                var answer = await prompts.Ask(new Prompt
                {
                    Symbol = "lock.fill", Title = wrong ? $"That isn’t {source.Name}’s Primary Password" : $"{source.Name} has a Primary Password",
                    Message = wrong ? "Try again, or skip passwords: everything else is imported either way." : "Enter it to import your saved passwords. Tuff uses it only to read them, and doesn’t keep it.",
                    Confirm = "Unlock", Cancel = "Skip Passwords", Fields = [new("Primary Password", Secure: true)],
                });
                if (!answer.Confirmed || answer.Fields[0].Length == 0) { problems.Add($"Passwords skipped: {source.Name}’s Primary Password wasn’t entered."); break; }
                var again = (await App.Core.Ask("import.run", Asked(["passwords"], answer.Fields[0])))!.AsObject();
                problems.AddRange(Problems(again));
                foreach (var (name, count) in Counts(again)) counts[name] = count?.DeepClone();
                if (again["locked"] is null) break;
                wrong = true;
            }
            return await Finish(read, counts, problems, into);
        }
        catch (CoreException e) { return new Outcome(false, Sentence(e.Message)); }
    }

    /// <summary>A file another browser exported: a passwords CSV, bookmarks HTML, or Safari's or Chrome's ZIP.</summary>
    public static async Task<Outcome> RunFile(string file, Profile into)
    {
        string? unpacked = null;
        try
        {
            if (Path.GetExtension(file).Equals(".zip", StringComparison.OrdinalIgnoreCase))
            {
                var folder = unpacked = Path.Combine(Path.GetTempPath(), "TuffImport-" + Guid.NewGuid().ToString("N"));
                await Task.Run(() => ZipFile.ExtractToDirectory(file, folder));
            }
            var read = (await App.Core.Ask("import.file", new() { ["path"] = unpacked ?? file, ["profile"] = into.Id.ToString() }))!.AsObject();
            var counts = Counts(read);
            if (counts.Count == 0 && read["cookies"] is null)
                return new Outcome(false, $"“{Path.GetFileName(file)}” has nothing Tuff can import. Choose a passwords CSV, a bookmarks HTML file, or the ZIP Safari exports.");
            return await Finish(read, counts, [], into);
        }
        catch (CoreException e) { return new Outcome(false, Sentence(e.Message)); }
        catch (Exception e) when (e is IOException or InvalidDataException or UnauthorizedAccessException) { return new Outcome(false, $"Couldn’t open “{Path.GetFileName(file)}”."); }
        finally
        {
            // It may hold passwords in plain text.
            if (unpacked is not null) try { Directory.Delete(unpacked, true); } catch (IOException) { }
        }
    }

    private static async Task<Outcome> Finish(JsonObject read, JsonObject counts, List<string> problems, Profile into)
    {
        // It may have been deleted while the core was reading.
        if (!App.MainBrowser.Profiles.Contains(into)) return new Outcome(false, "Import stopped because the profile it was for is gone. Choose another and try again.");
        foreach (var (name, count) in Importing.Add(App.MainBrowser, into, read, App.Settings.Current.Tabs.NewTabPosition)) counts[name] = count?.DeepClone();
        var cookies = Each(read["cookies"]).ToList();
        if (cookies.Count > 0) counts["cookies"] = await AddCookies(cookies, into);
        var summary = await App.Core.Try("import.summary", counts) as JsonObject;
        var isEmpty = summary?["isEmpty"]?.GetValue<bool>() ?? true;
        if (problems.Count > 0 && isEmpty) return new Outcome(false, string.Join(" ", problems));
        return new Outcome(true, string.Join(" ", problems.Prepend(summary is null ? "Imported." : Said(summary, "text"))));
    }

    /// <summary>The profile's cookies are its web views', so one nobody sees takes them in.</summary>
    private static async Task<int> AddCookies(List<JsonObject> cookies, Profile into)
    {
        if ((App.Windows.FirstOrDefault(w => w.Browser == App.MainBrowser) ?? App.Windows.FirstOrDefault()) is not { } window) return 0;
        var added = 0;
        try
        {
            var environment = await App.Engine.Environment;
            await using var view = await HiddenView.Open(window, environment, Engine.Options(environment, into));
            var jar = view.Core.CookieManager;
            foreach (var read in cookies)
            {
                try
                {
                    var cookie = jar.CreateCookie(Said(read, "name"), Said(read, "value"), Said(read, "domain"), Said(read, "path"));
                    cookie.IsSecure = read["secure"]!.GetValue<bool>();
                    cookie.IsHttpOnly = read["httpOnly"]!.GetValue<bool>();
                    if (read["expires"] is { } expires) cookie.Expires = expires.GetValue<double>();
                    cookie.SameSite = Said(read, "sameSite") switch { "strict" => CoreWebView2CookieSameSiteKind.Strict, "lax" => CoreWebView2CookieSameSiteKind.Lax, _ => CoreWebView2CookieSameSiteKind.None };
                    jar.AddOrUpdateCookie(cookie);
                    added++;
                }
                catch (Exception e) when (e is ArgumentException or System.Runtime.InteropServices.COMException) { /* one the engine won't have */ }
            }
            // They're handed over one by one; reading them back waits for the last.
            await jar.GetCookiesAsync("");
        }
        catch (Exception e) { Log.Write($"Import: cookies: {e.Message}"); }
        return added;
    }

    private static JsonObject Counts(JsonObject read) => read["counts"]!.DeepClone().AsObject();
    private static List<string> Problems(JsonObject read) => [.. (read["problems"] as JsonArray ?? []).Select(p => p!.GetValue<string>())];
    private static IEnumerable<JsonObject> Each(JsonNode? list) => (list as JsonArray)?.OfType<JsonObject>() ?? [];
    private static string Said(JsonObject from, string key) => from[key]?.GetValue<string>() ?? "";
    private static string Sentence(string text) => text.EndsWith('.') ? text : text + ".";
}
