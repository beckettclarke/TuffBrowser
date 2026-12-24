using System.Diagnostics;
using System.Security.Cryptography;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;
using Microsoft.UI.Xaml;
using Microsoft.Web.WebView2.Core;
using Tuff.Model;

namespace Tuff;

public enum DownloadState { Running, Paused, Finished, Failed }

public sealed class DownloadItem
{
    public Guid Id { get; set; } = Guid.NewGuid();
    public string Url { get; set; } = "";
    public string Path { get; set; } = "";
    public DownloadState State { get; set; }
    public string? Reason { get; set; }
    public long Received { get; set; }
    /// <summary>0 when the site didn't say.</summary>
    public long Total { get; set; }
    public DateTimeOffset Started { get; set; } = DateTimeOffset.UtcNow;
    public DateTimeOffset? Finished { get; set; }

    [JsonIgnore] public CoreWebView2DownloadOperation? Operation { get; set; }
    /// <summary>The page it came from. The browser stops it when that web view closes.</summary>
    [JsonIgnore] public Page? Page { get; set; }
    [JsonIgnore] public bool IsPrivate { get; set; }
    [JsonIgnore] public double Speed { get; set; }
    [JsonIgnore] internal long LastReceived { get; set; }

    [JsonIgnore] public string Name => System.IO.Path.GetFileName(Path);
    [JsonIgnore] public double Progress => State == DownloadState.Finished ? 1 : Total > 0 ? (double)Received / Total : 0;
}

[JsonSerializable(typeof(List<DownloadItem>))]
[JsonSourceGenerationOptions(PropertyNamingPolicy = JsonKnownNamingPolicy.CamelCase, UseStringEnumConverter = true)]
internal sealed partial class DownloadsJson : JsonSerializerContext;

/// <summary>Files coming down, and those that have. The browser fetches them; Tuff names them, keeps the list and shows it.</summary>
public sealed class Downloads
{
    private readonly string _file = Path.Combine(Paths.Data, "downloads.json");
    private readonly DispatcherTimer _clock = new() { Interval = TimeSpan.FromSeconds(1) };
    public List<DownloadItem> Items { get; }
    /// <summary>One started, moved on or ended. At most a few times a second.</summary>
    public event Action? Changed;
    public event Action<DownloadItem, MainWindow>? Began;
    public event Action<DownloadItem>? Ended;

    public Downloads()
    {
        Items = JsonFile.Load(_file, DownloadsJson.Default.ListDownloadItem) ?? [];
        // What was still coming when Tuff was last closed can't go on without its page's request.
        foreach (var item in Items.Where(i => i.State is DownloadState.Running or DownloadState.Paused)) (item.State, item.Reason) = (DownloadState.Failed, "Tuff was closed");
        _clock.Tick += (_, _) => Tick();
    }

    public IEnumerable<DownloadItem> For(bool isPrivate) => Items.Where(i => i.IsPrivate == isPrivate);
    /// <summary>Whether a page's web view is still needed for what it's downloading.</summary>
    public bool Needs(Page page) => Items.Any(i => i.Page == page && i.Operation is not null && i.State is DownloadState.Running or DownloadState.Paused);
    public bool IsBusy => Items.Any(i => i.State == DownloadState.Running);

    public static string Folder => App.Settings.Current.Downloads.FolderPath is { Length: > 0 } chosen && Directory.Exists(chosen) ? chosen
        : Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "Downloads");

    public async void Take(Page page, CoreWebView2DownloadStartingEventArgs e)
    {
        e.Handled = true;  // No bubble of Edge's.
        var deferral = e.GetDeferral();
        try
        {
            var name = Path.GetFileName(e.ResultFilePath);
            var path = Free(Path.Combine(Folder, name));
            if (App.Settings.Current.Downloads.AskWhereToSave)
            {
                if (await Pickers.Save(page.Window, name) is not { } chosen) { e.Cancel = true; return; }
                path = chosen;
            }
            Directory.CreateDirectory(Path.GetDirectoryName(path)!);
            e.ResultFilePath = path;
            Follow(e.DownloadOperation, path, page);
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            e.Cancel = true;
            page.Window.Toast("exclamationmark.triangle", $"Couldn’t save the file: {error.Message}");
        }
        finally { deferral.Complete(); }
        // A tab opened only for this download has nothing to show.
        if (page.Tab.HomeUrl is null && page.Core?.Source is null or "" or "about:blank") page.Window.Browser.Close(page.Tab, record: false);
    }

    private void Follow(CoreWebView2DownloadOperation operation, string path, Page page)
    {
        var window = page.Window;
        var item = new DownloadItem { Page = page, Url = operation.Uri, Path = path, Total = Math.Max(0, operation.TotalBytesToReceive), Operation = operation, IsPrivate = window.Browser.IsPrivate };
        Items.Insert(0, item);
        operation.StateChanged += (_, _) => StateChanged(item);
        _clock.Start();
        Began?.Invoke(item, window);
        Save();
        StateChanged(item);
    }

    private void StateChanged(DownloadItem item)
    {
        if (item.Operation is not { } operation) return;
        item.Received = operation.BytesReceived;
        switch (operation.State)
        {
            case CoreWebView2DownloadState.Completed:
                (item.State, item.Finished, item.Operation, item.Page, item.Speed) = (DownloadState.Finished, DateTimeOffset.UtcNow, null, null, 0);
                if (item.Total == 0) item.Total = item.Received;
                Ended?.Invoke(item);
                break;
            case CoreWebView2DownloadState.Interrupted:
                item.Speed = 0;
                if (operation.InterruptReason == CoreWebView2DownloadInterruptReason.UserPaused) { item.State = DownloadState.Paused; break; }
                (item.State, item.Reason) = (DownloadState.Failed, Why(operation.InterruptReason));
                if (!operation.CanResume) item.Operation = null;
                break;
            default: (item.State, item.Reason) = (DownloadState.Running, null); _clock.Start(); break;
        }
        Save();
        Changed?.Invoke();
    }

    private static string Why(CoreWebView2DownloadInterruptReason reason) => reason switch
    {
        CoreWebView2DownloadInterruptReason.FileNoSpace => "Not enough space on the disk",
        CoreWebView2DownloadInterruptReason.FileAccessDenied => "Windows wouldn’t let Tuff save there",
        CoreWebView2DownloadInterruptReason.FileNameTooLong => "The file’s name is too long",
        CoreWebView2DownloadInterruptReason.FileMalicious or CoreWebView2DownloadInterruptReason.FileBlockedByPolicy or CoreWebView2DownloadInterruptReason.FileSecurityCheckFailed => "Blocked as unsafe",
        CoreWebView2DownloadInterruptReason.UserCanceled => "Stopped",
        CoreWebView2DownloadInterruptReason.ServerForbidden or CoreWebView2DownloadInterruptReason.ServerUnauthorized => "The site wouldn’t give the file",
        CoreWebView2DownloadInterruptReason.NetworkFailed or CoreWebView2DownloadInterruptReason.NetworkDisconnected or CoreWebView2DownloadInterruptReason.NetworkTimeout => "The connection was lost",
        _ => "It didn’t finish",
    };

    private void Tick()
    {
        var running = Items.Where(i => i.State == DownloadState.Running).ToList();
        foreach (var item in running)
        {
            if (item.Operation is { } operation) (item.Received, item.Total) = (operation.BytesReceived, Math.Max(item.Total, operation.TotalBytesToReceive));
            var speed = Math.Max(0, item.Received - item.LastReceived);
            item.Speed = item.Speed == 0 ? speed : item.Speed * 0.6 + speed * 0.4;
            item.LastReceived = item.Received;
        }
        if (running.Count == 0) _clock.Stop();
        Changed?.Invoke();
    }

    /// <summary>The list is kept only while history is. The files stay.</summary>
    private static bool KeepsList => App.Settings.Current.Privacy is { SaveHistory: true, ClearHistoryOnQuit: false };
    public void Forget() { try { File.Delete(_file); } catch (Exception e) when (e is IOException or UnauthorizedAccessException) { Log.Write($"Downloads: {e.Message}"); } }

    private void Save() => JsonFile.Save(_file, Items.Where(i => !i.IsPrivate && KeepsList).Take(500).ToList(), DownloadsJson.Default.ListDownloadItem);

    // What the user does with them

    public void Pause(DownloadItem item) { if (item.State == DownloadState.Running) item.Operation?.Pause(); }

    public void Resume(DownloadItem item, MainWindow window)
    {
        if (item.Operation is { CanResume: true } operation) { operation.Resume(); return; }
        if (item.State != DownloadState.Failed) return;
        Items.Remove(item);
        window.Download(item.Url);
        Changed?.Invoke();
    }

    public void Stop(DownloadItem item)
    {
        item.Operation?.Cancel();
        (item.State, item.Reason, item.Operation, item.Speed) = (DownloadState.Failed, "Stopped", null, 0);
        Save();
        Changed?.Invoke();
    }

    public void Remove(DownloadItem item)
    {
        if (item.State is DownloadState.Running or DownloadState.Paused) item.Operation?.Cancel();
        Items.Remove(item);
        Save();
        Changed?.Invoke();
    }

    public void ClearFinished(bool isPrivate)
    {
        Items.RemoveAll(i => i.IsPrivate == isPrivate && i.State is DownloadState.Finished or DownloadState.Failed && i.IsPrivate == isPrivate);
        Save();
        Changed?.Invoke();
    }

    /// <summary>Incognito's list goes with its window; the files stay.</summary>
    public void ForgetPrivate()
    {
        foreach (var item in Items.Where(i => i.IsPrivate).ToList()) { if (item.State == DownloadState.Running) item.Operation?.Cancel(); Items.Remove(item); }
        Changed?.Invoke();
    }

    public static void Open(DownloadItem item)
    {
        if (!File.Exists(item.Path)) return;
        try { Process.Start(new ProcessStartInfo(item.Path) { UseShellExecute = true }); }
        catch (System.ComponentModel.Win32Exception) { }  // The user said no to Windows' own warning.
    }

    public static void Reveal(string path)
    {
        if (File.Exists(path)) Process.Start("explorer.exe", $"/select,\"{path}\"");
        else if (Path.GetDirectoryName(path) is { } folder && Directory.Exists(folder)) Process.Start("explorer.exe", $"\"{folder}\"");
    }

    public static bool Recycle(string path)
    {
        try { Microsoft.VisualBasic.FileIO.FileSystem.DeleteFile(path, Microsoft.VisualBasic.FileIO.UIOption.OnlyErrorDialogs, Microsoft.VisualBasic.FileIO.RecycleOption.SendToRecycleBin); return true; }
        catch (Exception e) when (e is IOException or OperationCanceledException or UnauthorizedAccessException) { return false; }
    }

    /// <summary>"photo.jpg", or "photo (1).jpg" when there's one.</summary>
    public static string Free(string path)
    {
        if (!File.Exists(path)) return path;
        var (folder, name, type) = (Path.GetDirectoryName(path)!, Path.GetFileNameWithoutExtension(path), Path.GetExtension(path));
        for (var n = 1; ; n++)
            if (Path.Combine(folder, $"{name} ({n}){type}") is var next && !File.Exists(next)) return next;
    }

    public static string Size(double bytes)
    {
        string[] units = ["bytes", "KB", "MB", "GB", "TB"];
        var unit = 0;
        while (bytes >= 1000 && unit < units.Length - 1) { bytes /= 1024; unit++; }
        return unit == 0 ? $"{bytes:0} bytes" : bytes < 10 ? $"{bytes:0.#} {units[unit]}" : $"{bytes:0} {units[unit]}";
    }
}

/// <summary>What the downloads page asks for (`dl.*`), as the Mac's DownloadsPage answers it. Torrents come later, so they're off.</summary>
public static class DownloadsPage
{
    public static async Task<JsonNode?> Answer(Page page, string command, JsonObject body)
    {
        var downloads = App.Downloads;
        var window = page.Window;
        var isPrivate = window.Browser.IsPrivate;
        string Text(string name) => body[name] is JsonValue v && v.TryGetValue<string>(out var s) ? s : "";
        var item = Guid.TryParse(Text("id"), out var id) ? downloads.For(isPrivate).FirstOrDefault(i => i.Id == id) : null;
        switch (command)
        {
            case "dl.state":
            {
                var list = downloads.For(isPrivate).ToList();
                var state = new JsonObject
                {
                    ["http"] = new JsonArray([.. list.Select(i => (JsonNode)Describe(i))]), ["torrents"] = new JsonArray(), ["global"] = new JsonObject(), ["events"] = new JsonArray(),
                    ["httpSpeed"] = list.Sum(i => i.State == DownloadState.Running ? i.Speed : 0), ["pending"] = new JsonArray(), ["private"] = isPrivate, ["torrentsEnabled"] = false, ["advanced"] = false,
                };
                if (Guid.TryParse(Text("detail"), out var shown) && list.FirstOrDefault(i => i.Id == shown) is { } detail)
                {
                    var d = Describe(detail);
                    (d["url"], d["segments"], d["engine"]) = (detail.Url, new JsonArray(), "WebView2");
                    if (detail.State == DownloadState.Finished && File.Exists(detail.Path)) (d["exists"], d["fileSize"]) = (true, new FileInfo(detail.Path).Length);
                    state["detail"] = d;
                }
                return state;
            }
            case "dl.http":
                if (item is null) return false;
                switch (Text("action"))
                {
                    case "pause": downloads.Pause(item); break;
                    case "resume" or "retry": downloads.Resume(item, window); break;
                    case "stop": downloads.Stop(item); break;
                    case "remove": downloads.Remove(item); break;
                    case "removeFile":
                        if (!await window.Prompts.Present(new Prompt { Symbol = "trash", Title = $"Move “{item.Name}” to the Recycle Bin?", Message = "The file goes to the Recycle Bin and leaves the downloads list.", Confirm = "Move to Recycle Bin", Destructive = true })) return false;
                        if (File.Exists(item.Path) && !Downloads.Recycle(item.Path)) throw new CoreException("Couldn’t move the file");
                        downloads.Remove(item);
                        break;
                    case "open": Downloads.Open(item); break;
                    case "reveal": Downloads.Reveal(item.Path); break;
                    case "copy": PageMenu.Copy(item.Url); break;
                    case "again": window.Download(item.Url); break;
                    case "checksum": return await Checksum(item, Text("hash"));
                    default: throw new CoreException("Unknown action");
                }
                return true;
            case "dl.add":
            {
                var added = 0;
                foreach (var line in Text("text").Split('\n', StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries))
                    if (Uri.TryCreate(line, UriKind.Absolute, out var uri) && uri.Scheme is "http" or "https") { window.Download(line); added++; }
                return added > 0 ? added : throw new CoreException("That isn’t a web address");
            }
            case "dl.chooseFolder": return await Pickers.Folder(window);
            case "dl.settings": return new JsonObject { ["http"] = new JsonObject(), ["torrent"] = new JsonObject(), ["folder"] = Downloads.Folder };
            case "dl.setting":
                if (Text("key") != "folder" || !Directory.Exists(Text("value"))) return false;
                App.Settings.Update(s => s.Downloads.FolderPath = Text("value"));
                return true;
            case "dl.pauseAll": foreach (var i in downloads.For(isPrivate).ToList()) downloads.Pause(i); return true;
            case "dl.resumeAll": foreach (var i in downloads.For(isPrivate).Where(i => i.State == DownloadState.Paused).ToList()) downloads.Resume(i, window); return true;
            case "dl.clear": downloads.ClearFinished(isPrivate); return true;
            case "dl.torrents": return false;
            default: throw new CoreException("Torrents aren’t in Tuff for Windows yet");
        }
    }

    private static JsonObject Describe(DownloadItem i)
    {
        var d = new JsonObject
        {
            ["id"] = i.Id.ToString(), ["kind"] = "http", ["name"] = i.Name, ["state"] = i.State.ToString().ToLowerInvariant(), ["progress"] = i.Progress, ["done"] = i.Received, ["size"] = i.Total,
            ["speed"] = i.State == DownloadState.Running ? i.Speed : 0, ["connections"] = 1, ["url"] = i.Url.StartsWith("http", StringComparison.Ordinal) ? i.Url : "", ["path"] = i.Path,
            ["added"] = i.Started.ToUnixTimeMilliseconds(), ["category"] = Category(i.Name), ["resumable"] = i.Operation?.CanResume ?? i.State == DownloadState.Failed, ["turbo"] = false,
        };
        if (i.Reason is not null) d["reason"] = i.Reason;
        if (i.Finished is { } at) d["completed"] = at.ToUnixTimeMilliseconds();
        if (i is { State: DownloadState.Running, Speed: > 0, Total: > 0 }) d["eta"] = (i.Total - i.Received) / i.Speed;
        return d;
    }

    private static string Category(string name) => Path.GetExtension(name).ToLowerInvariant() switch
    {
        ".mp4" or ".mkv" or ".webm" or ".mov" or ".avi" => "video",
        ".mp3" or ".flac" or ".wav" or ".m4a" or ".ogg" => "audio",
        ".jpg" or ".jpeg" or ".png" or ".gif" or ".webp" or ".svg" or ".heic" => "image",
        ".pdf" or ".doc" or ".docx" or ".txt" or ".xlsx" or ".pptx" or ".csv" or ".md" => "document",
        ".zip" or ".7z" or ".rar" or ".gz" or ".tar" => "archive",
        ".exe" or ".msi" or ".msix" or ".iso" => "app",
        _ => "other",
    };

    private static async Task<JsonNode?> Checksum(DownloadItem item, string kind)
    {
        if (item.State != DownloadState.Finished) throw new CoreException("Not downloaded yet");
        await using var file = File.OpenRead(item.Path);
        var hash = kind switch { "md5" => await MD5.HashDataAsync(file), "sha1" => await SHA1.HashDataAsync(file), _ => await SHA256.HashDataAsync(file) };
        return Convert.ToHexStringLower(hash);
    }
}
