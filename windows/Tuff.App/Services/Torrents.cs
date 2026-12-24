using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;
using Tuff.Model;

namespace Tuff;

/// <summary>What Tuff keeps about torrents beside the torrents themselves (`torrents.json`).</summary>
public sealed class TorrentChoices
{
    /// <summary>Tuff downloads torrents itself. Off until someone says so: the first magnet link asks, or the switch on the downloads page.</summary>
    public bool Enabled { get; set; }
    /// <summary>The first magnet link's question has been answered (Tuff or another app).</summary>
    public bool ChoiceMade { get; set; }
    public JsonObject Settings { get; set; } = [];
}

[JsonSourceGenerationOptions(PropertyNamingPolicy = JsonKnownNamingPolicy.CamelCase, WriteIndented = true)]
[JsonSerializable(typeof(TorrentChoices))]
internal sealed partial class TorrentsJson : JsonSerializerContext;

/// <summary>Connects the Mac's torrent client to the rest of Tuff, as its TorrentBridge does. The client runs in a process of its own
/// (`tuff-core --torrents`), started only once torrents are used, so those who never use them pay nothing for it.</summary>
public static partial class Torrents
{
    private static readonly string s_file = Path.Combine(Paths.Data, "torrents.json");
    private static TorrentChoices s_choices = new();
    private static CoreClient? s_client;
    private static string s_folder = "";

    public static bool Enabled => s_choices.Enabled;
    public static int ProcessId => s_client?.ProcessId ?? 0;

    public static void Start()
    {
        s_choices = JsonFile.Load(s_file, TorrentsJson.Default.TorrentChoices) ?? new();
        if (Enabled) _ = Client;
        App.Settings.Changed += () => { if (s_client is not null && s_folder != Downloads.Folder) s_client.Tell("torrents.folder", new() { ["path"] = s_folder = Downloads.Folder }); };
        Microsoft.Windows.System.Power.PowerManager.SystemSuspendStatusChanged += (_, _) =>
        {
            if (Microsoft.Windows.System.Power.PowerManager.SystemSuspendStatus != Microsoft.Windows.System.Power.SystemSuspendStatus.Entering) App.OnUi(() => s_client?.Tell("torrents.woke"));
        };
    }

    private static CoreClient Client
    {
        get
        {
            if (s_client is not null) return s_client;
            s_client = new CoreClient(Environment.GetEnvironmentVariable("TUFF_CORE") ?? Paths.Beside(@"core\tuff-core.exe"), Paths.Data, Paths.Cache, App.OnUi, "--torrents");
            s_client.Log += line => Log.Write("torrents: " + line);
            s_client.Event += Says;
            s_client.Restarted += Tell;
            if (s_client.Start()) Tell();
            return s_client;
        }
    }

    private static void Tell() =>
        s_client!.Tell("torrents.start", new() { ["folder"] = s_folder = Downloads.Folder, ["settings"] = s_choices.Settings.DeepClone(), ["enabled"] = Enabled });

    private static void Save() => JsonFile.Save(s_file, s_choices, TorrentsJson.Default.TorrentChoices);

    private static MainWindow Window => App.TuffWindow();

    private static void Says(string name, JsonObject data)
    {
        string Text(string key) => data[key]?.GetValue<string>() ?? "";
        switch (name)
        {
            case "torrents.settings" when data["settings"] is JsonObject settings: s_choices.Settings = (JsonObject)settings.DeepClone(); Save(); break;
            case "torrents.finished": (App.ActiveWindow ?? App.Windows.FirstOrDefault())?.Toast("checkmark.circle", $"Downloaded {Text("name")}", "Show", () => _ = Reveal(Text("path"))); break;
            case "torrents.trash": var path = Text("path"); _ = Task.Run(() => { if (Path.Exists(path) && !Downloads.Recycle(path)) Log.Write("Torrents: files couldn’t go to the Recycle Bin"); }); break;
        }
    }

    private static Task Reveal(string path) { Downloads.Reveal(path); return Task.CompletedTask; }

    public static void SetEnabled(bool on)
    {
        s_choices.Enabled = on;
        if (on) s_choices.ChoiceMade = true;
        Save();
        if (on || s_client is not null) Client.Tell("torrents.enable", new() { ["on"] = on });
    }

    /// <summary>Asks the client, which starts if it isn't running.</summary>
    public static Task<JsonNode?> Ask(string method, JsonObject? parameters = null) => Client.Ask("torrents." + method, parameters);

    /// <summary>What it shows on the downloads page, or null while torrents have never been used.</summary>
    public static async Task<JsonObject?> State(string detail, string? files)
    {
        if (s_client is null) return null;
        var ask = new JsonObject { ["folder"] = Downloads.Folder, ["detail"] = detail };
        if (files is not null) ask["files"] = files;
        if (await s_client.Try("torrents.state", ask) is not JsonObject state) return null;
        foreach (var one in (state["torrents"] as JsonArray ?? []).Append(state["detail"]).OfType<JsonObject>())
            foreach (var name in new[] { "path", "savePath" })
                if (one[name]?.GetValue<string>() is { } path) one[name] = path.Replace('/', '\\');
        return state;
    }

    /// <summary>What's in memory is written, before a backup reads the files.</summary>
    public static async Task Flush() { if (s_client is not null) await s_client.Try("torrents.save"); }

    /// <summary>Trackers are told, and what's in memory is written.</summary>
    public static void Quitting() => s_client?.Dispose();

    // Magnet links and torrent files

    /// <summary>Whether it's a magnet link or a torrent file, which then goes to the client (or the app chosen for them).</summary>
    public static bool Open(MainWindow window, string word)
    {
        if (word.StartsWith("magnet:", StringComparison.OrdinalIgnoreCase)) { _ = Offer(window, "magnet", word); return true; }
        var file = Uri.TryCreate(word, UriKind.Absolute, out var uri) && uri.IsFile ? uri.LocalPath : word;
        if (!file.EndsWith(".torrent", StringComparison.OrdinalIgnoreCase) || !File.Exists(file)) return false;
        _ = Offer(window, "file", Path.GetFullPath(file));
        return true;
    }

    /// <summary>A `magnet`, `file` or `url` for the add sheet. Straight to Tuff when torrents are on; to the other app once that was chosen;
    /// otherwise a card asks which, the first time.</summary>
    public static async Task Offer(MainWindow window, string kind, string value)
    {
        if (window.Browser.IsPrivate)
        {
            await window.Prompts.Present(new Prompt
            {
                Symbol = "magnet", Title = "Torrents aren’t available in Incognito", Confirm = "OK", Cancel = null,
                Message = "Tuff’s torrent list and resume data are saved on disk. Open this magnet link or torrent file in a regular window instead.",
            });
            return;
        }
        if (!Enabled)
        {
            var other = Other(kind == "magnet" ? "magnet" : ".torrent");
            if (s_choices.ChoiceMade && other is not null) { HandOver(value); return; }
            var result = await window.Prompts.Ask(new Prompt
            {
                Symbol = "arrow.down.circle.fill", Title = "Download torrents in Tuff?", Confirm = "Use Tuff", Alternate = other is null ? null : $"Use {other}",
                Message = "Tuff can download magnet links and torrent files itself, on its downloads page" + (other is null ? ". You can turn this off there at any time." : $", or hand them to {other}. You can change this on the downloads page."),
            });
            if (result.Alternate) { s_choices.ChoiceMade = true; Save(); HandOver(value); }
            if (!result.Confirmed) return;
            SetEnabled(true);
        }
        try
        {
            await Ask("offer", new() { [kind] = value });
            if (App.Windows.Contains(window) && window.WebApp is null) window.OpenOwn("downloads"); else Window.OpenOwn("downloads");
        }
        catch (CoreException e) { window.Toast("exclamationmark.triangle", e.Message); }
    }

    private static void HandOver(string value)
    {
        try { Process.Start(new ProcessStartInfo(value) { UseShellExecute = true }); }
        catch (System.ComponentModel.Win32Exception e) { Log.Write($"Torrents: the other app: {e.Message}"); }
    }

    /// <summary>The app Windows opens these with, if there's one and it isn't Tuff.</summary>
    private static string? Other(string kind)
    {
        // By scheme or file type, and nothing for what Windows only offers its "Open with" list for.
        const uint ignoreUnknown = 0x400, executable = 2, friendlyName = 4;
        string? Get(uint what)
        {
            var length = 1024u;
            var text = new char[length];
            return AssocQueryString(ignoreUnknown, what, kind, null, text, ref length) == 0 && length > 1 ? new string(text, 0, (int)length - 1) : null;
        }
        if (Get(executable) is not { } program || Path.GetFileName(program).StartsWith("Tuff", StringComparison.OrdinalIgnoreCase)) return null;
        // Some add what they are to their names: "qBittorrent - A Bittorrent Client".
        return Get(friendlyName)?.Split(" - ")[0].Trim() is { Length: > 0 } name ? name : Path.GetFileNameWithoutExtension(program);
    }

    [LibraryImport("shlwapi.dll", EntryPoint = "AssocQueryStringW", StringMarshalling = StringMarshalling.Utf16)]
    private static partial int AssocQueryString(uint flags, uint what, string kind, string? extra, [Out] char[] text, ref uint length);
}
