using System.Text.Json.Nodes;
using System.Text.Json.Serialization;
using System.Text.RegularExpressions;
using Tuff.Model;

namespace Tuff;

[JsonSourceGenerationOptions(PropertyNamingPolicy = JsonKnownNamingPolicy.CamelCase)]
[JsonSerializable(typeof(Dictionary<string, ExtensionHost.Kept>))]
internal sealed partial class TuffJson : JsonSerializerContext;

/// <summary>`chrome.downloads`, on Tuff's own list.</summary>
public sealed partial class ExtensionHost
{
    private readonly Dictionary<Guid, int> _downloadIds = [];
    private readonly Dictionary<int, (string About, bool IsPrivate)> _downloadWas = [];

    private int IdOf(DownloadItem item)
    {
        if (_downloadIds.TryGetValue(item.Id, out var id)) return id;
        return _downloadIds[item.Id] = _downloadIds.Count + 1;
    }

    private JsonObject Json(DownloadItem item) => new()
    {
        ["id"] = IdOf(item), ["url"] = item.Url, ["finalUrl"] = item.Url, ["referrer"] = "", ["filename"] = item.Path, ["mime"] = "", ["danger"] = "safe", ["incognito"] = item.IsPrivate,
        ["state"] = item.State switch { DownloadState.Finished => "complete", DownloadState.Failed => "interrupted", _ => "in_progress" },
        ["paused"] = item.State == DownloadState.Paused, ["canResume"] = item.State == DownloadState.Paused, ["error"] = item.State == DownloadState.Failed ? item.Reason == "Stopped" ? "USER_CANCELED" : "NETWORK_FAILED" : null,
        ["startTime"] = item.Started.UtcDateTime.ToString("o"), ["endTime"] = item.Finished?.UtcDateTime.ToString("o"),
        ["bytesReceived"] = item.Received, ["totalBytes"] = item.Total > 0 ? item.Total : -1, ["fileSize"] = item.Total > 0 ? item.Total : -1, ["exists"] = item.State != DownloadState.Finished || File.Exists(item.Path),
    };

    private DownloadItem ItemOf(Call call) => App.Downloads.For(call.IsPrivate).FirstOrDefault(i => IdOf(i) == call.Number(0)) ?? throw new ExtensionException($"Invalid downloadId parameter: {call.Number(0)}.");

    private static IEnumerable<DownloadItem> Find(IEnumerable<DownloadItem> all, JsonObject q, Func<DownloadItem, JsonObject> json)
    {
        var found = all.Where(item =>
        {
            var about = json(item);
            foreach (var key in new[] { "id", "url", "filename", "state", "paused", "exists" }) if (q[key] is { } wanted && !Same(about[key], wanted)) return false;
            if (Str(q["urlRegex"]) is { } url && !Regex.IsMatch(item.Url, url, RegexOptions.None, TimeSpan.FromSeconds(1))) return false;
            if (Str(q["filenameRegex"]) is { } name && !Regex.IsMatch(item.Path, name, RegexOptions.None, TimeSpan.FromSeconds(1))) return false;
            if (DateTimeOffset.TryParse(Str(q["startedAfter"]), out var after) && item.Started <= after) return false;
            if (DateTimeOffset.TryParse(Str(q["startedBefore"]), out var before) && item.Started >= before) return false;
            return Texts(q["query"]).All(term => term.StartsWith('-') ? !(item.Url + item.Path).Contains(term[1..], StringComparison.OrdinalIgnoreCase) : (item.Url + item.Path).Contains(term, StringComparison.OrdinalIgnoreCase));
        });
        if (Str((q["orderBy"] as JsonArray)?.FirstOrDefault()) is "startTime") found = found.OrderBy(i => i.Started);
        return Int(q["limit"]) is { } most ? most == 0 ? found : found.Take(most) : found.Take(1000);
    }

    private async Task<JsonNode?> DownloadsCall(Call call, string name)
    {
        if (Current(call.Profile) is not { } window) return null;
        switch (name)
        {
            case "download":
            {
                var o = call.Object(0);
                var url = Str(o["url"]) ?? "";
                var wanted = Str(o["filename"]) is { Length: > 0 } given ? given.Replace('/', '\\') : null;
                if (wanted is not null && (Path.IsPathRooted(wanted) || wanted.Split('\\').Any(p => p is ".." or "" or "."))) throw new ExtensionException("Invalid filename.");
                if (wanted is not null) wanted = string.Join('\\', wanted.Split('\\').Select(HttpTransfer.CleanName));
                if (url.StartsWith("data:", StringComparison.OrdinalIgnoreCase))
                {
                    var comma = url.IndexOf(',');
                    if (comma < 0) throw new ExtensionException("Invalid URL.");
                    var bytes = url[..comma].EndsWith(";base64") ? Convert.FromBase64String(Uri.UnescapeDataString(url[(comma + 1)..])) : System.Text.Encoding.UTF8.GetBytes(Uri.UnescapeDataString(url[(comma + 1)..]));
                    var path = Tuff.Downloads.Free(Path.Combine(Tuff.Downloads.Folder, wanted ?? "download"));
                    Directory.CreateDirectory(Path.GetDirectoryName(path)!);
                    await File.WriteAllBytesAsync(path, bytes);
                    App.Downloads.AddFinished(path, call.Record.Name, window, window.Browser.CurrentProfile);
                    return App.Downloads.Items.FirstOrDefault(i => i.Path == path) is { } made ? IdOf(made) : null;
                }
                if (!Addresses.IsWebPage(url)) throw new ExtensionException("Invalid URL.");
                return IdOf(App.Downloads.Add(url, window, name: wanted));
            }
            case "search": return new JsonArray([.. Find(App.Downloads.For(call.IsPrivate), call.Object(0), Json).Select(i => (JsonNode)Json(i))]);
            case "pause": App.Downloads.Pause(ItemOf(call)); return null;
            case "resume": App.Downloads.Resume(ItemOf(call), window); return null;
            case "cancel": if (ItemOf(call) is { State: not (DownloadState.Finished or DownloadState.Failed) } running) App.Downloads.Stop(running); return null;
            case "open": if (ItemOf(call) is { State: DownloadState.Finished } done) Tuff.Downloads.Open(done); return null;
            case "show": if (ItemOf(call) is { } shown && File.Exists(shown.Path)) Tuff.Downloads.Reveal(shown.Path); return File.Exists(ItemOf(call).Path);
            case "showDefaultFolder": Tuff.Downloads.Reveal(Tuff.Downloads.Folder); return null;
            case "removeFile": Tuff.Downloads.Recycle(ItemOf(call).Path); return null;
            case "acceptDanger" or "getFileIcon": return name == "getFileIcon" ? "" : null;
            case "erase":
            {
                var gone = Find(App.Downloads.For(call.IsPrivate).ToList(), call.Object(0), Json).ToList();
                foreach (var item in gone) App.Downloads.Remove(item);
                return new JsonArray([.. gone.Select(i => (JsonNode)IdOf(i))]);
            }
            default: throw new ExtensionException($"Tuff has no downloads.{name}.");
        }
    }

    /// <summary>The list changed: what's new, over or gone, for those that listen.</summary>
    public void DownloadsChanged()
    {
        if (!Hears("downloads.onCreated", "downloads.onChanged", "downloads.onErased")) { _downloadWas.Clear(); return; }
        // Incognito's are for the extensions in there alone.
        void Say(bool isPrivate, string name, JsonNode about)
        {
            foreach (var profile in App.Windows.Where(w => w.Browser.IsPrivate == isPrivate).SelectMany(w => w.Browser.IsPrivate ? [ProfileName(w.Browser)] : w.Browser.Profiles.Select(ProfileName)).Distinct().ToList()) TellAll(profile, name, _ => [about]);
        }
        var isFirst = _downloadWas.Count == 0;
        var here = new HashSet<int>();
        foreach (var item in App.Downloads.Items)
        {
            var id = IdOf(item);
            here.Add(id);
            var about = Json(item);
            var now = new JsonObject { ["state"] = about["state"]!.DeepClone(), ["paused"] = about["paused"]!.DeepClone(), ["filename"] = item.Path, ["fileSize"] = about["fileSize"]!.DeepClone() };
            var text = now.ToJsonString();
            var isKnown = _downloadWas.TryGetValue(id, out var was);
            _downloadWas[id] = (text, item.IsPrivate);
            if (isKnown ? was.About == text : isFirst && item.State is not DownloadState.Running) continue;
            if (!isKnown) { Say(item.IsPrivate, "downloads.onCreated", about); continue; }
            var delta = new JsonObject { ["id"] = id };
            foreach (var (key, value) in (JsonObject)JsonNode.Parse(was.About)!) if (!Same(value, now[key])) delta[key] = new JsonObject { ["previous"] = value?.DeepClone(), ["current"] = now[key]?.DeepClone() };
            Say(item.IsPrivate, "downloads.onChanged", delta);
        }
        foreach (var gone in _downloadWas.Keys.Except(here).ToList()) { _downloadWas.Remove(gone, out var was); Say(was.IsPrivate, "downloads.onErased", gone); }
    }
}
