using System.Diagnostics;
using System.Security.Cryptography;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;
using Microsoft.UI.Xaml;
using Microsoft.Web.WebView2.Core;
using Tuff.Model;

namespace Tuff;

public enum DownloadState { Running, Paused, Finished, Failed, Queued }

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

    /// <summary>The profile whose cookies it's fetched with.</summary>
    public Guid? Profile { get; set; }
    /// <summary>Tuff's own engine's ranges, when it's the one fetching, to carry on from later.</summary>
    public TransferState? Transfer { get; set; }

    /// <summary>Who's fetching it: Tuff's engine, or the browser.</summary>
    [JsonIgnore] public HttpTransfer? Engine { get; set; }
    [JsonIgnore] public int Connections { get; set; }
    /// <summary>The browser waits for this while the engine shows it can do it. True ends the browser's.</summary>
    [JsonIgnore] internal TaskCompletionSource<bool>? Handoff { get; set; }
    [JsonIgnore] public CoreWebView2DownloadOperation? Operation { get; set; }
    /// <summary>The page it came from. The browser stops it when that web view closes.</summary>
    [JsonIgnore] public Page? Page { get; set; }
    [JsonIgnore] public bool IsPrivate { get; set; }
    /// <summary>The name an extension gave it.</summary>
    [JsonIgnore] public string? Wanted { get; init; }
    [JsonIgnore] public double Speed { get; set; }
    [JsonIgnore] internal long LastReceived { get; set; }

    [JsonIgnore] public string Name => System.IO.Path.GetFileName(Path);
    [JsonIgnore] public double Progress => State == DownloadState.Finished ? 1 : Total > 0 ? (double)Received / Total : 0;
}

[JsonSerializable(typeof(List<DownloadItem>))]
[JsonSerializable(typeof(HttpDownloadSettings))]
[JsonSourceGenerationOptions(PropertyNamingPolicy = JsonKnownNamingPolicy.CamelCase, UseStringEnumConverter = true)]
internal sealed partial class DownloadsJson : JsonSerializerContext;

/// <summary>Files coming down, and those that have. The browser starts them. Tuff's own engine takes over the big ones whose server allows it:
/// it's faster, and can carry on after Tuff has closed. The browser fetches the rest.</summary>
public sealed class Downloads
{
    private readonly string _file = Path.Combine(Paths.Data, "downloads.json");
    private readonly string _settingsFile = Path.Combine(Paths.Data, "http-downloads.json");
    private readonly SharedLimiter _limiter = new();
    private int _ticks;
    public HttpDownloadSettings Http { get; }
    private readonly DispatcherTimer _clock = new() { Interval = TimeSpan.FromSeconds(1) };
    public List<DownloadItem> Items { get; }
    /// <summary>One started, moved on or ended. At most a few times a second.</summary>
    public event Action? Changed;
    public event Action<DownloadItem, MainWindow>? Began;
    public event Action<DownloadItem>? Ended;

    public Downloads()
    {
        Items = JsonFile.Load(_file, DownloadsJson.Default.ListDownloadItem) ?? [];
        Http = JsonFile.Load(_settingsFile, DownloadsJson.Default.HttpDownloadSettings) ?? new();
        _limiter.Limit = Http.SpeedLimit;
        // What was still coming when Tuff was last closed: the browser's can't go on without its page's request.
        foreach (var item in Items.Where(i => i.State is DownloadState.Running or DownloadState.Paused or DownloadState.Queued))
            (item.State, item.Reason) = item.Transfer is null ? (DownloadState.Failed, "Tuff was closed") : (DownloadState.Paused, "Paused when Tuff quit");
        _clock.Tick += (_, _) => Tick();
    }

    public IEnumerable<DownloadItem> For(bool isPrivate) => Items.Where(i => i.IsPrivate == isPrivate);
    /// <summary>Whether a page's web view is still needed for what it's downloading.</summary>
    public bool Needs(Page page) => Items.Any(i => i.Page == page && i.Operation is not null && i.State is DownloadState.Running or DownloadState.Paused);
    public bool IsBusy => Items.Any(i => i.State == DownloadState.Running);

    public static string Folder => App.Settings.Current.Downloads.FolderPath is { Length: > 0 } chosen && Directory.Exists(chosen) ? Path.GetFullPath(chosen)
        : Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "Downloads");

    public void SetHttp(string key, JsonNode? value)
    {
        bool On() => value is JsonValue v && v.TryGetValue<bool>(out var on) && on;
        int Number(int least, int most) => value is JsonValue v && v.TryGetValue<double>(out var n) ? (int)Math.Clamp(n, least, most) : least;
        switch (key)
        {
            case "turbo": Http.Turbo = On(); break;
            case "connections": Http.Connections = Number(1, 32); break;
            case "maxActive": Http.MaxActive = Number(1, 50); break;
            case "speedLimit": Http.SpeedLimit = _limiter.Limit = Number(0, int.MaxValue); break;
            case "openTorrents": Http.OpenTorrents = On(); break;
            case "advanced": Http.Advanced = On(); break;
            default: return;
        }
        JsonFile.Save(_settingsFile, Http, DownloadsJson.Default.HttpDownloadSettings);
        RunQueue();
    }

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
            if (await Follow(e.DownloadOperation, path, page)) e.Cancel = true;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            e.Cancel = true;
            page.Window.Toast("exclamationmark.triangle", $"Couldn’t save the file: {error.Message}");
        }
        finally { deferral.Complete(); }
        // A tab opened only for this download has nothing to show.
        if (page.Tab.HomeUrl is null && page.Core?.Source is null or "" or "about:blank") page.Window.Close(page, record: false);
    }

    /// <summary>Whether Tuff's engine has taken it, so the browser's own has to stop.</summary>
    private async Task<bool> Follow(CoreWebView2DownloadOperation operation, string path, Page page)
    {
        var window = page.Window;
        var isPrivate = window.Browser.IsPrivate;
        var total = Math.Max(0, operation.TotalBytesToReceive);
        var item = new DownloadItem { Url = operation.Uri, Path = path, Total = total, IsPrivate = isPrivate, Profile = isPrivate ? null : page.Profile.Id };
        Items.Insert(0, item);
        Began?.Invoke(item, window);
        if (total >= 2 << 20 && IsWeb(item.Url) && Active < Http.MaxActive)
        {
            item.Handoff = new(TaskCreationOptions.RunContinuationsAsynchronously);
            var state = new TransferState { Url = item.Url, Total = total, Destination = path, PartPath = HttpTransfer.PartFor(path) };
            state.Headers["User-Agent"] = page.Core!.Settings.UserAgent;
            if (HttpTransfer.Referrer(page.Core.Source, item.Url) is { } from) state.Headers["Referer"] = from;
            Start(item, state);
            // The browser holds its own back meanwhile. A server that won't give ranges, or gives something else the second time, leaves it with that.
            if (await Task.WhenAny(item.Handoff.Task, Task.Delay(20_000)) == item.Handoff.Task && await item.Handoff.Task) { item.Handoff = null; return true; }
            item.Engine?.Cancel();
            (item.Handoff, item.Engine, item.Transfer, item.Connections, item.Received) = (null, null, null, 0, 0);
        }
        (item.Operation, item.Page) = (operation, page);
        operation.StateChanged += (_, _) => StateChanged(item);
        _clock.Start();
        Save();
        StateChanged(item);
        return false;
    }

    // Tuff's engine

    private static bool IsWeb(string url) => Uri.TryCreate(url, UriKind.Absolute, out var uri) && uri.Scheme is "http" or "https";
    private int Active => Items.Count(i => i.Engine is not null && i.State == DownloadState.Running);

    /// <summary>Downloads an address with a window's cookies.</summary>
    /// <param name="name">What it's to be called, in the downloads folder; "folder\\name" for a folder in that.</param>
    public DownloadItem Add(string url, MainWindow window, string? referrer = null, string? name = null)
    {
        var browser = window.Browser;
        var state = new TransferState { Url = url };
        if (App.Pages.FirstOrDefault(p => p.Core is not null)?.Core is { } core) state.Headers["User-Agent"] = core.Settings.UserAgent;
        if (HttpTransfer.Referrer(referrer, url) is { } from) state.Headers["Referer"] = from;
        var called = name ?? HttpTransfer.CleanName(Uri.UnescapeDataString(new Uri(url).Segments[^1].Trim('/')) is { Length: > 0 } last ? last : new Uri(url).Host);
        var item = new DownloadItem { Url = url, Path = Path.Combine(Folder, called), Wanted = name, IsPrivate = browser.IsPrivate, Profile = browser.IsPrivate ? null : browser.CurrentProfile.Id };
        Items.Insert(0, item);
        Began?.Invoke(item, window);
        Start(item, state);
        return item;
    }

    private void Start(DownloadItem item, TransferState state)
    {
        (item.Transfer, item.Reason, item.Speed) = (state, null, 0);
        if (Active >= Http.MaxActive) { item.State = DownloadState.Queued; Save(); Changed?.Invoke(); return; }
        HttpTransfer engine = null!;
        engine = new HttpTransfer(state, Http.Turbo ? Http.Connections : 1, _limiter)
        {
            Cookies = address => Cookies(item, address), Decide = (name, type) => Decide(item, name, type), MustConfirm = item.Handoff is not null, Confirmed = () => item.Handoff?.TrySetResult(true),
            Finished = why => { if (item.Engine == engine) EngineEnded(item, why); },
        };
        (item.Engine, item.State, item.LastReceived) = (engine, DownloadState.Running, state.Received);
        engine.Start();
        _clock.Start();
        Save();
        Changed?.Invoke();
    }

    private async Task<string?> Decide(DownloadItem item, string name, string? type)
    {
        if (item.Wanted is { } wanted) name = wanted;
        // "download.php" that brings a PDF, or no ending at all: Windows goes by the ending, so it gets the usual one.
        if (Path.GetExtension(name).ToLowerInvariant() is "" or ".php" or ".aspx" or ".ashx" or ".cgi" && Ending(type) is { } ending) name = Path.ChangeExtension(name, ending);
        var path = Free(Path.Combine(Folder, name), item);
        if (App.Settings.Current.Downloads.AskWhereToSave && (App.ActiveWindow ?? App.Windows.FirstOrDefault()) is { } window)
        {
            if (await Pickers.Save(window, name) is not { } chosen) return null;
            path = chosen;
        }
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        item.Path = path;
        return path;
    }

    private static string? Ending(string? type) => type is null or "application/octet-stream" ? null
        : Microsoft.Win32.Registry.GetValue($@"HKEY_CLASSES_ROOT\MIME\Database\Content Type\{type}", "Extension", null) as string;

    private void EngineEnded(DownloadItem item, string? why)
    {
        if (item.Handoff is { Task.IsCompleted: false } handoff) { handoff.TrySetResult(false); return; }
        var engine = item.Engine!;
        (item.Received, _, _) = engine.Progress;
        (item.Transfer, item.Engine, item.Connections, item.Speed) = (engine.Snapshot(), null, 0, 0);
        if (why is null)
        {
            Mark(item);
            (item.State, item.Finished, item.Transfer) = (DownloadState.Finished, DateTimeOffset.UtcNow, null);
            try { item.Received = item.Total = new FileInfo(item.Path).Length; } catch (IOException) { }
            Done(item);
        }
        else
        {
            (item.State, item.Reason) = (DownloadState.Failed, why);
            if (why == "Stopped") Discard(item);
        }
        Save();
        Changed?.Invoke();
        RunQueue();
    }

    /// <summary>Windows' own note that a file came from the internet, so it's checked before it first opens. Not where from, in Incognito.</summary>
    private static void Mark(DownloadItem item)
    {
        try { File.WriteAllText(item.Path + ":Zone.Identifier", $"[ZoneTransfer]\r\nZoneId=3\r\nHostUrl={(item.IsPrivate ? "about:internet" : item.Url)}\r\n"); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or NotSupportedException) { Log.Write($"Downloads: couldn’t mark a file as downloaded: {e.Message}"); }
    }

    private static readonly HashSet<string> s_safe = [".pdf", ".png", ".jpg", ".jpeg", ".gif", ".heic", ".webp", ".tiff", ".txt", ".rtf", ".csv", ".md", ".mp3", ".m4a", ".wav", ".aac", ".mp4", ".mov", ".m4v"];

    /// <summary>The end of every finished download, whoever fetched it.</summary>
    private void Done(DownloadItem item)
    {
        Ended?.Invoke(item);
        if (Http.OpenTorrents && item.Path.EndsWith(".torrent", StringComparison.OrdinalIgnoreCase) && App.Windows.Where(w => w.Browser.IsPrivate == item.IsPrivate).OrderByDescending(w => w == App.ActiveWindow).FirstOrDefault() is { } window)
            _ = Torrents.Offer(window, "file", item.Path);
        if (App.Settings.Current.Downloads.OpenSafeFiles && s_safe.Contains(Path.GetExtension(item.Path).ToLowerInvariant())) Open(item);
    }

    /// <summary>Lets those that were waiting start, as others finish or pause.</summary>
    private void RunQueue()
    {
        foreach (var item in Items.Where(i => i.State == DownloadState.Queued).Reverse().ToList())
            if (Active < Http.MaxActive && item.Transfer is { } state) Start(item, state);
    }

    private static void Discard(DownloadItem item)
    {
        if (item.Transfer?.PartPath is { } part) try { File.Delete(part); } catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
        item.Transfer = null;
    }

    /// <summary>The cookies an address would get from the item's own profile, never another's. An Incognito one whose window has closed gets none.</summary>
    private static Task<string?> Cookies(DownloadItem item, string url)
    {
        var done = new TaskCompletionSource<string?>(TaskCreationOptions.RunContinuationsAsynchronously);
        App.OnUi(async () =>
        {
            try
            {
                static async Task<string> Ask(CoreWebView2 core, string url) => string.Join("; ", (await core.CookieManager.GetCookiesAsync(url)).Select(c => $"{c.Name}={c.Value}"));
                if (App.Pages.FirstOrDefault(p => p.Core is not null && (item.IsPrivate ? p.Profile.IsPrivate : p.Profile.Id == item.Profile)) is { Core: { } core }) done.TrySetResult(await Ask(core, url));
                else if (!item.IsPrivate && App.Windows.FirstOrDefault() is { } window && App.MainBrowser.Profiles.FirstOrDefault(p => p.Id == item.Profile) is { } profile)
                {
                    var environment = await App.Engine.Environment;
                    await using var view = await HiddenView.Open(window, environment, Engine.Options(environment, profile));
                    done.TrySetResult(await Ask(view.Core, url));
                }
            }
            catch (Exception e) { Log.Write($"Downloads: cookies: {e.Message}"); }
            done.TrySetResult(null);
        });
        return done.Task;
    }

    // The browser's

    private void StateChanged(DownloadItem item)
    {
        if (item.Operation is not { } operation || item.Page is null) return;
        item.Received = operation.BytesReceived;
        switch (operation.State)
        {
            case CoreWebView2DownloadState.Completed:
                (item.State, item.Finished, item.Operation, item.Page, item.Speed) = (DownloadState.Finished, DateTimeOffset.UtcNow, null, null, 0);
                if (item.Total == 0) item.Total = item.Received;
                Done(item);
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

    /// <summary>A page's web view is gone, and with it what the browser was fetching there.</summary>
    public void Lost(Page page)
    {
        var lost = Items.Where(i => i.Page == page).ToList();
        if (lost.Count == 0) return;
        foreach (var item in lost)
        {
            if (item.State is DownloadState.Running or DownloadState.Paused) (item.State, item.Reason) = (DownloadState.Failed, App.Windows.Count == 0 ? "Tuff was closed" : "Its window was closed");
            (item.Operation, item.Page, item.Speed) = (null, null, 0);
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
            if (item.Engine is { } engine) { var (received, total, connections) = engine.Progress; (item.Received, item.Total, item.Connections) = (received, Math.Max(0, total), connections); }
            else if (item.Operation is { } operation) (item.Received, item.Total) = (operation.BytesReceived, Math.Max(item.Total, operation.TotalBytesToReceive));
            var speed = Math.Max(0, item.Received - item.LastReceived);
            item.Speed = item.Speed == 0 ? speed : item.Speed * 0.6 + speed * 0.4;
            item.LastReceived = item.Received;
        }
        if (running.Count == 0) _clock.Stop();
        // Its ranges are worth keeping at any time: they can be carried on from after a crash.
        else if (++_ticks % 5 == 0 && running.Any(i => i is { Engine: not null, IsPrivate: false })) Save();
        Changed?.Invoke();
    }

    /// <summary>The list is kept only while history is. The files stay.</summary>
    private static bool KeepsList => App.Settings.Current.Privacy is { SaveHistory: true, ClearHistoryOnQuit: false };

    /// <summary>A file Tuff made itself, already in its place.</summary>
    public void AddFinished(string path, string from, MainWindow window, Profile profile)
    {
        var size = new FileInfo(path).Length;
        var item = new DownloadItem { Url = from, Path = path, State = DownloadState.Finished, Received = size, Total = size, Finished = DateTimeOffset.UtcNow, Profile = profile.Id, IsPrivate = profile.IsPrivate };
        Items.Insert(0, item);
        Save();
        Changed?.Invoke();
        Began?.Invoke(item, window);
    }

    public void Forget() { try { File.Delete(_file); } catch (Exception e) when (e is IOException or UnauthorizedAccessException) { Log.Write($"Downloads: {e.Message}"); } }

    private void Save()
    {
        foreach (var item in Items) if (item.Engine is { } engine) item.Transfer = engine.Snapshot();
        JsonFile.Save(_file, Items.Where(i => !i.IsPrivate && KeepsList).Take(500).ToList(), DownloadsJson.Default.ListDownloadItem);
    }

    /// <summary>Tuff is quitting: the engine's stop where they are, to be resumed next time if the list is kept.</summary>
    public void Quitting()
    {
        foreach (var item in Items.Where(i => i.Engine is not null).ToList())
        {
            if (item.IsPrivate || !KeepsList) { item.Engine!.Cancel(); item.Engine = null; continue; }
            (item.Transfer, item.Engine, item.State, item.Reason) = (item.Engine!.Pause(), null, DownloadState.Paused, "Paused when Tuff quit");
        }
        Save();
    }

    // What the user does with them

    public void Pause(DownloadItem item)
    {
        if (item.State == DownloadState.Queued) (item.State, item.Reason) = (DownloadState.Paused, null);
        else if (item.State != DownloadState.Running) return;
        else if (item.Engine is { } engine)
        {
            // The browser would otherwise begin again by itself.
            item.Handoff?.TrySetResult(true);
            (item.Transfer, item.Engine, item.State, item.Speed, item.Connections) = (engine.Pause(), null, DownloadState.Paused, 0, 0);
            RunQueue();
        }
        else { item.Operation?.Pause(); return; }
        Save();
        Changed?.Invoke();
    }

    public void Resume(DownloadItem item, MainWindow window)
    {
        if (item.State is DownloadState.Running or DownloadState.Finished or DownloadState.Queued) return;
        if (item.Transfer is { } state) { Start(item, state); return; }
        if (item.Operation is { CanResume: true } operation) { operation.Resume(); return; }
        if (item.State != DownloadState.Failed) return;
        Items.Remove(item);
        window.Download(item.Url);
        Changed?.Invoke();
    }

    /// <summary>Whoever's fetching it stops, and what there was of it goes.</summary>
    private void End(DownloadItem item)
    {
        item.Handoff?.TrySetResult(true);
        if (item.Engine is { } engine) { engine.Cancel(); (item.Engine, item.Transfer) = (null, null); }
        if (item.State is DownloadState.Running or DownloadState.Paused) item.Operation?.Cancel();
        if (item.State != DownloadState.Finished) Discard(item);
        (item.Operation, item.Speed, item.Connections) = (null, 0, 0);
    }

    public void Stop(DownloadItem item)
    {
        End(item);
        (item.State, item.Reason) = (DownloadState.Failed, "Stopped");
        Save();
        Changed?.Invoke();
        RunQueue();
    }

    public void Remove(DownloadItem item)
    {
        End(item);
        Items.Remove(item);
        Save();
        Changed?.Invoke();
        RunQueue();
    }

    public void ClearFinished(bool isPrivate)
    {
        foreach (var item in For(isPrivate).Where(i => i.State is DownloadState.Finished or DownloadState.Failed).ToList()) { End(item); Items.Remove(item); }
        Save();
        Changed?.Invoke();
    }

    /// <summary>Incognito's list goes with its window; the files stay.</summary>
    public void ForgetPrivate()
    {
        foreach (var item in Items.Where(i => i.IsPrivate).ToList()) { End(item); Items.Remove(item); }
        Changed?.Invoke();
    }

    public static void Open(DownloadItem item) => Open(item.Path);
    public static void Open(string path)
    {
        if (!Path.Exists(path)) return;
        try { Process.Start(new ProcessStartInfo(path) { UseShellExecute = true }); }
        catch (System.ComponentModel.Win32Exception) { }  // The user said no to Windows' own warning.
    }

    public static void Reveal(string path)
    {
        if (File.Exists(path)) Process.Start("explorer.exe", $"/select,\"{path}\"");
        else if (Directory.Exists(path)) Process.Start("explorer.exe", $"/select,\"{path}\"");
        else if (Path.GetDirectoryName(path) is { } folder && Directory.Exists(folder)) Process.Start("explorer.exe", $"\"{folder}\"");
    }

    public static bool Recycle(string path)
    {
        try
        {
            if (Directory.Exists(path)) Microsoft.VisualBasic.FileIO.FileSystem.DeleteDirectory(path, Microsoft.VisualBasic.FileIO.UIOption.OnlyErrorDialogs, Microsoft.VisualBasic.FileIO.RecycleOption.SendToRecycleBin);
            else Microsoft.VisualBasic.FileIO.FileSystem.DeleteFile(path, Microsoft.VisualBasic.FileIO.UIOption.OnlyErrorDialogs, Microsoft.VisualBasic.FileIO.RecycleOption.SendToRecycleBin);
            return true;
        }
        catch (Exception e) when (e is IOException or OperationCanceledException or UnauthorizedAccessException) { return false; }
    }

    /// <summary>"photo.jpg", or "photo (1).jpg" when there's one.</summary>
    public static string Free(string path, DownloadItem? but = null)
    {
        // Those on their way hold their names too.
        bool Taken(string name) => File.Exists(name) || App.Downloads.Items.Any(i => i != but && (i.State is DownloadState.Running or DownloadState.Paused or DownloadState.Queued || i.State == DownloadState.Failed && i.Transfer is not null) && name.Equals(i.Path, StringComparison.OrdinalIgnoreCase));
        if (!Taken(path)) return path;
        var (folder, name, type) = (Path.GetDirectoryName(path)!, Path.GetFileNameWithoutExtension(path), Path.GetExtension(path));
        for (var n = 1; ; n++)
            if (Path.Combine(folder, $"{name} ({n}){type}") is var next && !Taken(next)) return next;
    }

    public static string Size(double bytes)
    {
        string[] units = ["bytes", "KB", "MB", "GB", "TB"];
        var unit = 0;
        while (bytes >= 1000 && unit < units.Length - 1) { bytes /= 1024; unit++; }
        return unit == 0 ? $"{bytes:0} bytes" : bytes < 10 ? $"{bytes:0.#} {units[unit]}" : $"{bytes:0} {units[unit]}";
    }
}

/// <summary>What the downloads page asks for (`dl.*`), as the Mac's DownloadsPage answers it.</summary>
public static class DownloadsPage
{
    /// <summary>What was picked in Windows' own pickers: the only places the page can name.</summary>
    private static readonly HashSet<string> s_picked = new(StringComparer.OrdinalIgnoreCase);
    private static string? s_source;

    private static string? Picked(string? path) { if (path is not null) s_picked.Add(path); return path; }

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
                    ["httpSpeed"] = list.Sum(i => i.State == DownloadState.Running ? i.Speed : 0), ["pending"] = new JsonArray(), ["private"] = isPrivate, ["torrentsEnabled"] = !isPrivate && Torrents.Enabled, ["advanced"] = downloads.Http.Advanced,
                };
                if (Guid.TryParse(Text("detail"), out var shown) && list.FirstOrDefault(i => i.Id == shown) is { } detail)
                {
                    var d = Describe(detail);
                    var transfer = detail.Engine?.Snapshot() ?? detail.Transfer;
                    d["url"] = detail.Url;
                    d["engine"] = transfer is null ? "WebView2" : "Multi-connection";
                    d["segments"] = new JsonArray([.. (transfer?.Segments ?? []).Select(s => (JsonNode)new JsonArray(s.Start, s.Pos, s.End == long.MaxValue ? -1 : s.End))]);
                    if (transfer is not null)
                    {
                        d["ranges"] = transfer.AcceptsRanges;
                        if (transfer.ETag is { } tag) d["etag"] = tag;
                        if (transfer.LastModified is { } modified) d["modified"] = modified;
                    }
                    if (detail.State == DownloadState.Finished && File.Exists(detail.Path)) (d["exists"], d["fileSize"]) = (true, new FileInfo(detail.Path).Length);
                    state["detail"] = d;
                }
                else if (!isPrivate && await Torrents.State(Text("detail"), body["files"]?.GetValue<string>()) is { } torrents)
                {
                    foreach (var name in new[] { "torrents", "global", "events", "pending", "detail" })
                        if (torrents[name] is { } value) state[name] = value.DeepClone();
                }
                return state;
            }
            case "dl.torrent": return isPrivate ? throw new CoreException(NoTorrents) : await Torrent(window, Text("action"), Text("id"), body);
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
                {
                    var magnet = line.StartsWith("magnet:", StringComparison.OrdinalIgnoreCase) ? line : line.Length == 40 && line.All(char.IsAsciiHexDigit) ? "magnet:?xt=urn:btih:" + line : null;
                    if (magnet is not null) _ = Torrents.Offer(window, "magnet", magnet);
                    else if (!Uri.TryCreate(line, UriKind.Absolute, out var uri) || uri.Scheme is not ("http" or "https")) continue;
                    // With torrents off it's just a file: once it's here, it asks.
                    else if (uri.AbsolutePath.EndsWith(".torrent", StringComparison.OrdinalIgnoreCase) && downloads.Http.OpenTorrents && Torrents.Enabled) _ = Torrents.Offer(window, "url", line);
                    else window.Download(line);
                    added++;
                }
                return added > 0 ? added : throw new CoreException("That isn’t a web address or magnet link");
            }
            case "dl.openTorrent":
            {
                var chosen = await Pickers.OpenAll(window, ".torrent");
                foreach (var file in chosen) await Torrents.Offer(window, "file", file);
                return chosen.Count;
            }
            case "dl.pending":
                body.Remove("cmd");
                if (isPrivate) throw new CoreException(NoTorrents);
                return await Torrents.Ask("answer", (JsonObject)body.DeepClone());
            case "dl.chooseFolder": return Picked(await Pickers.Folder(window));
            case "dl.chooseSource": return Picked(await Pickers.Folder(window)) is { } folder ? s_source = folder : null;
            case "dl.chooseFile": return Picked(await Pickers.Open(window)) is { } source ? s_source = source : null;
            case "dl.create": return isPrivate ? throw new CoreException(NoTorrents) : await Create(window, body);
            case "dl.settings": return new JsonObject { ["http"] = JsonSerializer.SerializeToNode(downloads.Http, DownloadsJson.Default.HttpDownloadSettings), ["torrent"] = !isPrivate && Torrents.Enabled ? (await Torrents.Ask("settings"))?.DeepClone() : new JsonObject(), ["folder"] = Downloads.Folder };
            case "dl.setting":
                if (Text("scope") == "http") { downloads.SetHttp(Text("key"), body["value"]); return true; }
                if (Text("key") == "folder")
                {
                    if (!s_picked.Contains(Text("value"))) throw new CoreException("Choose a folder with the folder picker");
                    App.Settings.Update(s => s.Downloads.FolderPath = Text("value"));
                    return true;
                }
                if (isPrivate) throw new CoreException(NoTorrents);
                if (Text("key") == "ipFilterPath" && Text("value").Length > 0 && !s_picked.Contains(Text("value"))) throw new CoreException("Choose a filter file with the file picker");
                return (await Torrents.Ask("set", new() { ["values"] = new JsonObject { [Text("key")] = body["value"]?.DeepClone() } }))?.DeepClone();
            case "dl.pauseAll": foreach (var i in downloads.For(isPrivate).ToList()) downloads.Pause(i); return isPrivate || await All("pause", _ => true);
            case "dl.resumeAll": foreach (var i in downloads.For(isPrivate).Where(i => i.State == DownloadState.Paused).ToList()) downloads.Resume(i, window); return isPrivate || await All("resume", state => state == "paused");
            case "dl.clear": downloads.ClearFinished(isPrivate); return true;
            case "dl.torrents":
                if (isPrivate) throw new CoreException(NoTorrents);
                Torrents.SetEnabled(body["enabled"]?.GetValue<bool>() == true);
                return Torrents.Enabled;
            default: throw new CoreException("Unknown command");
        }
    }

    private const string NoTorrents = "Torrents aren’t available in Incognito";

    private static async Task<bool> All(string action, Func<string?, bool> which)
    {
        var all = (await Torrents.State("", null))?["torrents"] as JsonArray ?? [];
        var ids = all.Where(t => which(t?["state"]?.GetValue<string>())).Select(t => t?["id"]?.DeepClone()).ToArray();
        if (ids.Length > 0) await Torrents.Ask("act", new() { ["action"] = action, ["ids"] = new JsonArray(ids) });
        return true;
    }

    private static async Task<JsonNode?> Torrent(MainWindow window, string action, string id, JsonObject body)
    {
        string Text(string name) => body[name] is JsonValue v && v.TryGetValue<string>(out var s) ? s : "";
        async Task<JsonNode?> Ask(string method, JsonObject ask) { ask["id"] = id; return (await Torrents.Ask(method, ask))?.DeepClone(); }
        // Only those of its own torrent's: the page can't name a path.
        async Task<string?> Where() => (await Ask("path", new() { ["file"] = body["file"]?.DeepClone() }))?.GetValue<string>() is { } path ? Path.GetFullPath(path) : null;
        async Task<string> Name() => ((await Torrents.State("", null))?["torrents"] as JsonArray)?.FirstOrDefault(t => t?["id"]?.GetValue<string>() == id)?["name"]?.GetValue<string>() ?? "this torrent";
        switch (action)
        {
            case "removeWithFiles":
            {
                var ids = body["ids"] as JsonArray ?? [id];
                if (!await window.Prompts.Present(new Prompt
                {
                    Symbol = "trash", Title = ids.Count > 1 ? $"Remove {ids.Count} torrents and their files?" : $"Remove “{await Name()}” and its files?",
                    Message = "The downloaded files go to the Recycle Bin.", Confirm = "Remove and Recycle", Destructive = true,
                })) return false;
                return await Ask("act", new() { ["action"] = action, ["ids"] = ids.DeepClone() });
            }
            case "open": if (await Where() is { } whole) Downloads.Open(whole); return true;
            case "openFile":
            case "reveal":
            case "revealFile":
                if (await Where() is not { } path) throw new CoreException("File not found");
                if (action == "openFile" && Path.Exists(path)) Downloads.Open(path); else Downloads.Reveal(path);
                return true;
            case "copyMagnet": PageMenu.Copy((await Torrents.State(id, null))?["detail"]?["magnet"]?.GetValue<string>() ?? ""); return true;
            case "export":
                return await Pickers.Save(window, await Name() + ".torrent") is { } to ? await Ask("export", new() { ["path"] = to }) : false;
            case "rename":
            {
                var name = await Name();
                var result = await window.Prompts.Ask(new Prompt
                {
                    Symbol = "pencil", Title = body["file"] is null ? $"Rename “{name}”" : "Rename file", Message = "The name on disk changes too.", Confirm = "Rename",
                    Fields = [new("Name", body["current"] is null ? name : Text("current"))],
                });
                return result.Confirmed && result.Fields[0].Trim() is { Length: > 0 } next ? await Ask("rename", new() { ["file"] = body["file"]?.DeepClone(), ["name"] = next }) : false;
            }
            case "move": return await Pickers.Folder(window) is { } folder ? await Ask("move", new() { ["path"] = folder }) : false;
            case "limits": return await Ask("limits", new() { ["down"] = body["down"]?.DeepClone(), ["up"] = body["up"]?.DeepClone() });
            case "files": return await Ask("files", new() { ["changes"] = body["changes"]?.DeepClone() });
            case "stream": return await Ask("stream", new() { ["file"] = body["file"]?.DeepClone() });
            case "addTrackers": return await Ask("addTrackers", new() { ["text"] = Text("text") });
            case "removeTracker": return await Ask("removeTracker", new() { ["url"] = Text("url") });
            case "addPeer": return await Ask("addPeer", new() { ["addr"] = Text("addr") });
            default: return await Ask("act", new() { ["action"] = action, ["ids"] = body["ids"]?.DeepClone() ?? new JsonArray(id), ["value"] = body["value"]?.DeepClone() });
        }
    }

    private static async Task<JsonNode?> Create(MainWindow window, JsonObject body)
    {
        if (s_source is not { } source) throw new CoreException("Choose a file or folder first");
        if (body["path"]?.GetValue<string>() is { Length: > 0 } asked && !asked.Equals(source, StringComparison.OrdinalIgnoreCase)) throw new CoreException("Choose a file or folder with the picker first");
        if (await Pickers.Save(window, Path.GetFileName(source) + ".torrent") is not { } to) return false;
        var ask = (JsonObject)body.DeepClone();
        ask.Remove("cmd");
        (ask["path"], ask["to"]) = (source, to);
        // Seeding needs torrents on; otherwise the .torrent is just saved.
        ask["seed"] = Torrents.Enabled && body["seed"]?.GetValue<bool>() != false;
        return (await Torrents.Ask("create", ask))?.DeepClone();
    }

    private static JsonObject Describe(DownloadItem i)
    {
        var d = new JsonObject
        {
            ["id"] = i.Id.ToString(), ["kind"] = "http", ["name"] = i.Name, ["state"] = i.State.ToString().ToLowerInvariant(), ["progress"] = i.Progress, ["done"] = i.Received, ["size"] = i.Total,
            ["speed"] = i.State == DownloadState.Running ? i.Speed : 0, ["connections"] = i.Engine is null && i.State == DownloadState.Running ? 1 : i.Connections, ["url"] = i.Url.StartsWith("http", StringComparison.Ordinal) ? i.Url : "", ["path"] = i.Path,
            ["added"] = i.Started.ToUnixTimeMilliseconds(), ["category"] = Category(i.Name), ["resumable"] = i.Transfer is not null || (i.Operation?.CanResume ?? i.State == DownloadState.Failed), ["turbo"] = i.Transfer is not null,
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
