using System.IO.Compression;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;

namespace Tuff.Model;

// Backups the Mac app opens, and the Mac's (desktop/TuffBrowser/Backup): a zip with manifest.json, settings.json, cookies.json and the data files
// under files/, sealed with a password if the user wants. What only Windows can use sits under windows/, which a Mac doesn't look at.

/// <summary>The kinds of data, by the Mac's names.</summary>
public enum BackupItem { Settings, Spaces, Tabs, Bookmarks, History, Passwords, Cookies, Extensions, Sites, Downloads }

public sealed class BackupException(string message) : Exception(message)
{
    public bool IsWrongPassword { get; init; }
    public static BackupException NotABackup => new("That file isn’t a Tuff backup.");
}

public static class BackupItems
{
    public static readonly BackupItem[] All = Enum.GetValues<BackupItem>();
    public static string Id(this BackupItem item) => item.ToString().ToLowerInvariant();
    public static BackupItem? Parse(string? id) => Enum.TryParse<BackupItem>(id, ignoreCase: true, out var item) && Enum.IsDefined(item) ? item : null;
    public static bool IsSensitive(this BackupItem item) => item is BackupItem.Passwords or BackupItem.Cookies;

    public static string Title(this BackupItem item) => item switch
    {
        BackupItem.Settings => "Settings & appearance", BackupItem.Spaces => "Spaces, profiles & pinned tabs", BackupItem.Tabs => "Open tabs", BackupItem.Bookmarks => "Bookmarks",
        BackupItem.History => "History", BackupItem.Passwords => "Passwords", BackupItem.Cookies => "Cookies & logins", BackupItem.Extensions => "Extensions",
        BackupItem.Sites => "Site permissions & settings", _ => "Downloads list",
    };

    public static string Detail(this BackupItem item) => item switch
    {
        BackupItem.Settings => "Every setting, the theme and the layout.",
        BackupItem.Spaces => "Spaces, profiles, favourites, folders and pinned tabs.",
        BackupItem.Tabs => "Each space’s open tabs. Include History to keep closed tabs and the archive.",
        BackupItem.Bookmarks => "Every profile’s bookmarks and folders.",
        BackupItem.History => "Every profile’s browsing history. Closed tabs also require Open tabs.",
        BackupItem.Passwords => "Saved logins, addresses and cards, with the keys that unlock them.",
        BackupItem.Cookies => "Cookies of every profile, so you stay signed in to sites.",
        BackupItem.Extensions => "Installed extensions, not what they store.",
        BackupItem.Sites => "Camera, location and other permissions, zoom levels and per-site settings.",
        _ => "The list of downloads, not the downloaded files.",
    };

    public static string Symbol(this BackupItem item) => item switch
    {
        BackupItem.Settings => "gearshape", BackupItem.Spaces => "square.stack.3d.up", BackupItem.Tabs => "square.on.square", BackupItem.Bookmarks => "bookmark", BackupItem.History => "clock.arrow.circlepath",
        BackupItem.Passwords => "key", BackupItem.Cookies => "lock.open", BackupItem.Extensions => "puzzlepiece.extension", BackupItem.Sites => "hand.raised", _ => "arrow.down.circle",
    };

    /// <summary>Files the Mac has too, by the same names and in the same format.</summary>
    public static string[] Shared(this BackupItem item) => item switch
    {
        BackupItem.Settings => ["custom-bangs.json", "my-filters.txt"], BackupItem.Spaces => ["session.json", "link-routes.json"], BackupItem.Bookmarks => ["bookmarks.json"], BackupItem.History => ["history.json"],
        BackupItem.Passwords => ["passwords.sealed", "passwords.key", "autofill.sealed", "autofill.key"], BackupItem.Sites => ["site-mods.json"], _ => [],
    };

    /// <summary>Files only Tuff for Windows reads.</summary>
    public static string[] Own(this BackupItem item) => item switch
    {
        BackupItem.Settings => ["http-downloads.json", "reader.json"], BackupItem.Sites => ["sites.json"], BackupItem.Downloads => ["downloads.json", "torrents.json", "Torrents"], BackupItem.Extensions => ["extensions.json", "Extensions"], _ => [],
    };

    /// <summary>Each means something on a Mac too. The others would replace the Mac's with nothing, so its list doesn't have them.</summary>
    public static bool IsPortable(this BackupItem item) => item is not (BackupItem.Extensions or BackupItem.Downloads);
}

public sealed record BackupProfile(Guid Id, string Name);

/// <summary>What's inside a backup (`manifest.json`).</summary>
public sealed class BackupManifest
{
    public const int CurrentFormat = 1;
    public int Format { get; set; } = CurrentFormat;
    public string AppVersion { get; set; } = "";
    public string Created { get; set; } = "";
    public List<string> Items { get; set; } = [];
    /// <summary>Those only Windows can restore.</summary>
    public List<string>? WindowsItems { get; set; }
    public Dictionary<string, string> Summaries { get; set; } = [];
    public List<BackupProfile> Profiles { get; set; } = [];
    public List<string>? Files { get; set; }

    [JsonIgnore] public bool IsFromWindows => WindowsItems is not null;
    [JsonIgnore] public DateTimeOffset? Date => DateTimeOffset.TryParse(Created, out var date) ? date : null;
    /// <summary>What can be restored here.</summary>
    [JsonIgnore] public BackupItem[] Holds => [.. BackupItems.All.Where(i => Items.Concat(WindowsItems ?? []).Any(id => BackupItems.Parse(id) == i) && (IsFromWindows || i != BackupItem.Downloads))];
}

public sealed class BackupCookie
{
    public string Name { get; set; } = "";
    public string Value { get; set; } = "";
    public string Domain { get; set; } = "";
    public string Path { get; set; } = "/";
    /// <summary>Seconds since 1970; none for one that lasts as long as the session.</summary>
    public double? Expires { get; set; }
    public bool Secure { get; set; }
    public bool HttpOnly { get; set; }
    public string? SameSite { get; set; }
}

public sealed class BackupCookieSet
{
    public Guid Profile { get; set; }
    public bool Shared { get; set; }
    public List<BackupCookie> Cookies { get; set; } = [];
}

/// <summary>What a restore does as Tuff next starts.</summary>
public sealed class RestorePlan
{
    public List<string> Items { get; set; } = [];
    /// <summary>What it replaces in the data folder, removed if the backup has none.</summary>
    public List<string> Replace { get; set; } = [];
    public List<string> Present { get; set; } = [];
    public bool Started { get; set; }
    public List<string> Completed { get; set; } = [];
}

/// <summary>Data that moves from one profile to another: the exact categories, and from which to which.</summary>
public sealed class ProfileMoves
{
    public List<string> Items { get; set; } = [];
    public Dictionary<string, string> Map { get; set; } = [];
}

[JsonSourceGenerationOptions(PropertyNamingPolicy = JsonKnownNamingPolicy.CamelCase, DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull, WriteIndented = true, Converters = [typeof(UpperGuidConverter)])]
[JsonSerializable(typeof(BackupManifest))]
[JsonSerializable(typeof(List<BackupCookieSet>))]
[JsonSerializable(typeof(RestorePlan))]
[JsonSerializable(typeof(ProfileMoves))]
[JsonSerializable(typeof(List<string>))]
public sealed partial class BackupJson : JsonSerializerContext;

/// <summary>A backup with a password: `TUFFBKUP`, a version, a salt, then the zip sealed with AES-GCM under a key made from the password.</summary>
public static class BackupCrypto
{
    private static readonly byte[] s_magic = "TUFFBKUP"u8.ToArray();
    private const int Salt = 16, Nonce = 12, Tag = 16, Rounds = 250_000;

    public static bool IsProtected(ReadOnlySpan<byte> data) => data.StartsWith(s_magic);

    private static byte[] Key(string password, ReadOnlySpan<byte> salt) => Rfc2898DeriveBytes.Pbkdf2(Encoding.UTF8.GetBytes(password), salt, Rounds, HashAlgorithmName.SHA256, 32);

    public static byte[] Seal(byte[] zip, string password)
    {
        var data = new byte[s_magic.Length + 1 + Salt + Nonce + zip.Length + Tag];
        s_magic.CopyTo(data, 0);
        data[s_magic.Length] = 1;
        var salt = data.AsSpan(s_magic.Length + 1, Salt);
        var nonce = data.AsSpan(s_magic.Length + 1 + Salt, Nonce);
        RandomNumberGenerator.Fill(salt);
        RandomNumberGenerator.Fill(nonce);
        using var aes = new AesGcm(Key(password, salt), Tag);
        aes.Encrypt(nonce, zip, data.AsSpan(s_magic.Length + 1 + Salt + Nonce, zip.Length), data.AsSpan(data.Length - Tag));
        return data;
    }

    public static byte[] Open(byte[] data, string password)
    {
        var header = s_magic.Length + 1 + Salt;
        if (!IsProtected(data) || data.Length <= header + Nonce + Tag) throw BackupException.NotABackup;
        using var aes = new AesGcm(Key(password, data.AsSpan(s_magic.Length + 1, Salt)), Tag);
        var zip = new byte[data.Length - header - Nonce - Tag];
        try { aes.Decrypt(data.AsSpan(header, Nonce), data.AsSpan(header + Nonce, zip.Length), data.AsSpan(data.Length - Tag), zip); }
        catch (AuthenticationTagMismatchException) { throw new BackupException("That password is wrong.") { IsWrongPassword = true }; }
        return zip;
    }
}

/// <summary>An unpacked backup, in a folder of its own.</summary>
public sealed record OpenedBackup(BackupManifest Manifest, string Folder)
{
    public string File(string path) => Path.Combine(Folder, path.Replace('/', Path.DirectorySeparatorChar));
    public void Discard() { try { Directory.Delete(Folder, true); } catch (Exception e) when (e is IOException or UnauthorizedAccessException) { } }

    public static byte[] Pack(string folder)
    {
        using var stream = new MemoryStream();
        using (var zip = new ZipArchive(stream, ZipArchiveMode.Create, leaveOpen: true))
            foreach (var file in Directory.EnumerateFiles(folder, "*", SearchOption.AllDirectories))
                zip.CreateEntryFromFile(file, Path.GetRelativePath(folder, file).Replace('\\', '/'), CompressionLevel.Fastest);
        return stream.ToArray();
    }

    /// <summary>A backup is somebody's file: nothing in it may point outside its folder, or be anything but files.</summary>
    public static OpenedBackup Open(byte[] data, string? password)
    {
        if (BackupCrypto.IsProtected(data)) data = BackupCrypto.Open(data, password ?? "");
        else if (!data.AsSpan().StartsWith("PK"u8)) throw BackupException.NotABackup;
        var folder = Path.Combine(Path.GetTempPath(), $"tuff-restore-{Guid.NewGuid()}");
        Directory.CreateDirectory(folder);
        try
        {
            using (var zip = new ZipArchive(new MemoryStream(data), ZipArchiveMode.Read))
                foreach (var entry in zip.Entries)
                {
                    var kind = entry.ExternalAttributes >> 16 & 0xF000;
                    var parts = entry.FullName.Split('/', '\\');
                    if (kind is not (0 or 0x8000 or 0x4000) || entry.FullName.Contains(':') || parts[0].Length == 0 || parts.Contains("..")) throw BackupException.NotABackup;
                    if (entry.Name.Length == 0 || parts[0] == "__MACOSX") continue;
                    var target = Path.GetFullPath(Path.Combine(folder, Path.Combine(parts)));
                    if (!target.StartsWith(folder + Path.DirectorySeparatorChar, StringComparison.Ordinal)) throw BackupException.NotABackup;
                    Directory.CreateDirectory(Path.GetDirectoryName(target)!);
                    entry.ExtractToFile(target);
                }
            var manifest = JsonSerializer.Deserialize(System.IO.File.ReadAllBytes(Path.Combine(folder, "manifest.json")), BackupJson.Default.BackupManifest) ?? throw BackupException.NotABackup;
            if (manifest.Format > BackupManifest.CurrentFormat) throw new BackupException("This backup was made by a newer Tuff. Update Tuff to open it.");
            if (manifest.Profiles.DistinctBy(p => p.Id).Count() != manifest.Profiles.Count) throw BackupException.NotABackup;
            return new(manifest, folder);
        }
        catch (Exception e)
        {
            try { Directory.Delete(folder, true); } catch (Exception left) when (left is IOException or UnauthorizedAccessException) { }
            if (e is BackupException) throw;
            if (e is IOException or InvalidDataException or JsonException or NotSupportedException or ArgumentException or UnauthorizedAccessException) throw BackupException.NotABackup;
            throw;
        }
    }
}

/// <summary>The tabs in a backup: only what was asked for goes in, and only that comes out.</summary>
public static class BackupSession
{
    private static readonly string[] s_history = ["closedWindows", "closedTabs", "archivedTabs", "history", "historyStored", "sessionState", "homeLanding", "backForward"];

    public static byte[] Filter(byte[] session, bool keepTabs, bool keepHistory)
    {
        if (keepTabs && keepHistory) return session;
        if (JsonNode.Parse(session) is not JsonObject root || root["spaces"] is not JsonArray) throw BackupException.NotABackup;
        Scrub(root, keepTabs);
        return Encoding.UTF8.GetBytes(root.ToJsonString());
    }

    private static bool IsPin(JsonNode? tab) => tab is JsonObject o && o["homeURL"] is JsonValue v && v.TryGetValue<string>(out _);

    private static void Scrub(JsonNode? value, bool keepTabs)
    {
        if (value is JsonArray list) { foreach (var one in list) Scrub(one, keepTabs); return; }
        if (value is not JsonObject o) return;
        foreach (var key in s_history) o.Remove(key);
        if (!keepTabs)
        {
            foreach (var space in (o["spaces"] as JsonArray ?? []).OfType<JsonObject>())
            {
                // Where all tabs share one list, those with a home address and folders of them are setup, not open tabs, and stay.
                List<JsonNode> pins = [], flat = [];
                foreach (var item in (space["tabItems"] as JsonArray ?? []).OfType<JsonObject>())
                    if (item["tab"] is { } tab) { if (IsPin(tab)) { pins.Add(item.DeepClone()); flat.Add(tab.DeepClone()); } }
                    else if (item["folder"] is JsonObject folder && Kept(folder) is var (copy, tabs)) { pins.Add(new JsonObject { ["folder"] = copy }); flat.AddRange(tabs); }
                space["tabs"] = new JsonArray([.. flat]);
                if (pins.Count > 0) space["tabItems"] = new JsonArray([.. pins]); else space.Remove("tabItems");
                space.Remove("selected");
                space.Remove("split");
            }
            // One that's away from its own address goes back to it.
            if (IsPin(o) && o["homeURL"]!.GetValue<string>() is var home && o["url"]?.GetValue<string>() != home) (o["url"], o["title"]) = (home, "");
        }
        foreach (var (_, child) in o) Scrub(child, keepTabs);
    }

    private static (JsonObject Folder, List<JsonNode> Tabs)? Kept(JsonObject folder)
    {
        List<JsonNode> items = [], flat = [];
        if (folder["items"] is JsonArray list)
        {
            foreach (var entry in list.OfType<JsonObject>())
                if (entry["tab"] is { } tab) { if (IsPin(tab)) { items.Add(entry.DeepClone()); flat.Add(tab.DeepClone()); } }
                else if (entry["folder"] is JsonObject inner && Kept(inner) is var (copy, tabs)) { items.Add(new JsonObject { ["folder"] = copy }); flat.AddRange(tabs); }
        }
        else flat.AddRange((folder["tabs"] as JsonArray ?? []).Where(IsPin).Select(t => t!.DeepClone()));
        if (flat.Count == 0) return null;
        var kept = folder.DeepClone().AsObject();
        if (folder["items"] is JsonArray) kept["items"] = new JsonArray([.. items]);
        kept["tabs"] = new JsonArray([.. flat.Select(t => t.DeepClone())]);
        return (kept, flat);
    }
}

/// <summary>Which profile the data of one that won't be there goes to.</summary>
public sealed class ProfileMapping
{
    public static readonly BackupItem[] Movable = [BackupItem.Bookmarks, BackupItem.History, BackupItem.Passwords];

    /// <summary>It's this PC's data that is kept and needs a new home, not the backup's.</summary>
    public bool KeepsLocal { get; init; }
    public required BackupItem[] Items { get; init; }
    public required BackupProfile[] Sources { get; init; }
    public required BackupProfile[] Destinations { get; init; }
    public required Dictionary<Guid, Guid> Map { get; init; }
    public bool IsComplete => Sources.All(s => Map.ContainsKey(s.Id));

    public static string Label(BackupProfile profile, BackupProfile[] among) => among.Any(p => p.Id != profile.Id && p.Name == profile.Name) ? $"{profile.Name} · {profile.Id.ToString().ToUpperInvariant()[..6]}" : profile.Name;
    public string DestinationLabel(Guid? id) => Destinations.FirstOrDefault(p => p.Id == id) is { } profile ? Label(profile, Destinations) : "Choose a profile…";
    public string DataNames => Words([.. Items.Select(i => i == BackupItem.Passwords ? "passwords, cards and addresses" : i.Title().ToLowerInvariant())]);
    public static string Words(string[] names) => names.Length < 2 ? string.Concat(names) : string.Join(", ", names[..^1]) + " and " + names[^1];

    /// <summary>Null when every profile has its place. One with the same name, if there's only one, is suggested; never simply the first.</summary>
    public static ProfileMapping? For(BackupManifest manifest, ISet<BackupItem> items, BackupProfile[] current, IReadOnlyDictionary<Guid, Guid> choices)
    {
        var keeping = items.Contains(BackupItem.Spaces);
        var moving = keeping ? Movable.Where(i => !items.Contains(i)).ToArray() : BackupItems.All.Where(i => items.Contains(i) && (Movable.Contains(i) || i == BackupItem.Cookies)).ToArray();
        if (moving.Length == 0) return null;
        var destinations = keeping ? [.. manifest.Profiles] : current;
        var sources = (keeping ? current : [.. manifest.Profiles]).Where(s => destinations.All(d => d.Id != s.Id)).ToArray();
        if (sources.Length == 0) return null;
        Dictionary<Guid, Guid> map = [];
        foreach (var source in sources)
        {
            bool Same(BackupProfile p) => p.Name.Equals(source.Name, StringComparison.CurrentCultureIgnoreCase);
            if (choices.TryGetValue(source.Id, out var chosen) && destinations.Any(d => d.Id == chosen)) map[source.Id] = chosen;
            else if (destinations.Count(Same) == 1 && sources.Count(Same) == 1) map[source.Id] = destinations.First(Same).Id;
        }
        return new() { KeepsLocal = keeping, Items = moving, Sources = sources, Destinations = destinations, Map = map };
    }
}

/// <summary>A restore is staged in `PendingRestore`, then applied as Tuff starts, before anything has read the files it replaces. What it replaces
/// is kept in `Before Restore` until the next one.</summary>
public static class RestoreFiles
{
    public static string Pending(string root) => Path.Combine(root, "PendingRestore");
    private static string PlanFile(string root) => Path.Combine(Pending(root), "plan.json");
    private static bool Exists(string path) => File.Exists(path) || Directory.Exists(path);
    private static void Move(string from, string to)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(to)!);
        if (Directory.Exists(from)) Directory.Move(from, to); else File.Move(from, to);
    }
    private static void Delete(string path) { if (Directory.Exists(path)) Directory.Delete(path, true); else File.Delete(path); }

    /// <summary>What was restored; none when nothing was waiting. Throws when it can't be done, with everything as it was (`Cancel`).</summary>
    public static BackupItem[] Apply(string root)
    {
        if (!Directory.Exists(Pending(root))) return [];
        // Staging was never finished, or everything is done but the marker.
        if (!File.Exists(PlanFile(root))) { FinishIfDone(root); return []; }
        var plan = JsonSerializer.Deserialize(File.ReadAllBytes(PlanFile(root)), BackupJson.Default.RestorePlan) ?? throw new BackupException("The restore’s plan can’t be read.");
        void Note() => JsonFile.Save(PlanFile(root), plan, BackupJson.Default.RestorePlan);
        string Staged(string path) => Path.Combine(Pending(root), "files", path);
        var before = Path.Combine(root, "Before Restore");
        if (!plan.Started)
        {
            foreach (var path in plan.Present) if (!Exists(Staged(path))) throw new BackupException($"The staged copy of {path} is missing.");
            if (Directory.Exists(before)) Directory.Delete(before, true);
            Directory.CreateDirectory(before);
            plan.Started = true;
            Note();
        }
        foreach (var path in plan.Replace.Where(p => !plan.Completed.Contains(p)).ToList())
        {
            var (current, kept) = (Path.Combine(root, path), Path.Combine(before, path));
            // Stopped between putting it in place and noting it: it's there already.
            if (!plan.Present.Contains(path) || Exists(Staged(path)))
            {
                if (Exists(current)) { if (Exists(kept)) Delete(current); else Move(current, kept); }
                if (Exists(Staged(path))) Move(Staged(path), current);
            }
            else if (!Exists(current)) throw new BackupException($"The staged copy of {path} is missing.");
            plan.Completed.Add(path);
            Note();
        }
        // For the core: what sync remembers of the old files no longer holds.
        JsonFile.Save(Path.Combine(root, "restored-items.json"), plan.Items, BackupJson.Default.ListString);
        if (Directory.Exists(Path.Combine(Pending(root), "files"))) Directory.Delete(Path.Combine(Pending(root), "files"), true);
        File.Delete(PlanFile(root));
        FinishIfDone(root);
        return [.. plan.Items.Select(BackupItems.Parse).OfType<BackupItem>()];
    }

    /// <summary>Puts back what a failed restore had replaced, and sets what it brought aside instead of deleting it.</summary>
    public static void Cancel(string root)
    {
        var plan = File.Exists(PlanFile(root)) ? JsonFile.Load(PlanFile(root), BackupJson.Default.RestorePlan) : null;
        if (plan is { Started: true })
            foreach (var path in Enumerable.Reverse(plan.Replace))
            {
                var (current, kept, staged) = (Path.Combine(root, path), Path.Combine(root, "Before Restore", path), Path.Combine(Pending(root), "files", path));
                if (plan.Present.Contains(path) && !Exists(staged) && Exists(current) && (plan.Completed.Contains(path) || Exists(kept))) Move(current, staged);
                if (Exists(kept) && !Exists(current)) Move(kept, current);
            }
        Directory.Move(Pending(root), Path.Combine(root, $"Cancelled Restore {Guid.NewGuid()}"));
    }

    /// <summary>Cookies and profile moves are done once the app is up, each deleting its file.</summary>
    public static void FinishIfDone(string root)
    {
        if (Directory.Exists(Pending(root)) && !File.Exists(PlanFile(root)) && !File.Exists(Path.Combine(Pending(root), "cookies.json")) && !File.Exists(Path.Combine(Pending(root), "kept-profiles.json"))) Directory.Delete(Pending(root), true);
    }
}

/// <summary>What the user chose for sites, as the Mac's four files have it, and back.</summary>
public static class MacSites
{
    private static readonly (string Mine, string Mac)[] s_kinds = [("camera", "camera"), ("microphone", "microphone"), ("geolocation", "location"), ("notifications", "notifications")];
    private static readonly (string Mine, string Mac)[] s_switches = [("javascript", "javaScript"), ("popups", "popups"), ("sound", "sound"), ("images", "images")];
    private static readonly string[] s_words = ["autoplay", "cookies", "automaticDownloads", "clipboard", "userAgent", "customUserAgent"];

    private static string Host(string origin) => Addresses.Host(origin) is { } host ? host.StartsWith("www.", StringComparison.Ordinal) ? host[4..] : host : origin;
    private static string Mine(string word) => word == "automaticDownloads" ? "downloads" : word;

    public static Dictionary<string, JsonNode> Write(IReadOnlyDictionary<string, SiteOptions> sites)
    {
        JsonArray permissions = [], apps = [];
        JsonObject entries = [], zoom = [];
        foreach (var (origin, site) in sites)
        {
            foreach (var (mine, mac) in s_kinds)
                if (site.Permissions.TryGetValue(mine, out var answer)) permissions.Add((JsonNode)new JsonObject { ["host"] = origin, ["kind"] = mac, ["granted"] = answer == "allow" });
            foreach (var key in site.Permissions.Keys.Where(k => k.StartsWith("app:", StringComparison.Ordinal))) apps.Add((JsonNode)$"{origin}|{key[4..]}");
            if (site.Zoom is { } level) zoom[Host(origin)] = level;
            JsonObject entry = [];
            foreach (var (mine, mac) in s_switches) if (site.Permissions.TryGetValue(mine, out var answer)) entry[mac] = answer == "allow";
            foreach (var word in s_words) if (site.Permissions.TryGetValue(Mine(word), out var answer)) entry[word] = answer;
            if (site.Permissions.GetValueOrDefault("neverSleep") == "allow") entry["neverSleep"] = true;
            if (entry.Count > 0) entries[Host(origin)] = entry;
        }
        return new() { ["files/site-permissions.json"] = permissions, ["files/site-settings.json"] = new JsonObject { ["sites"] = entries }, ["files/site-zoom.json"] = zoom, ["external-app-links.json"] = apps };
    }

    /// <summary>`read`: one of those files, or null when the backup hasn't got it.</summary>
    public static Dictionary<string, SiteOptions> Read(Func<string, JsonNode?> read)
    {
        Dictionary<string, SiteOptions> sites = [];
        SiteOptions At(string origin)
        {
            if (!origin.Contains("://", StringComparison.Ordinal)) origin = "https://" + origin;
            return sites.TryGetValue(origin, out var site) ? site : sites[origin] = new SiteOptions();
        }
        foreach (var one in (read("files/site-permissions.json") as JsonArray ?? []).OfType<JsonObject>())
            if (one["host"]?.GetValue<string>() is { } origin && !origin.Contains('*') && s_kinds.FirstOrDefault(k => k.Mac == one["kind"]?.GetValue<string>()).Mine is { } mine)
                At(origin).Permissions[mine] = one["granted"]?.GetValue<bool>() == true ? "allow" : "block";
        foreach (var (host, value) in read("files/site-settings.json")?["sites"] as JsonObject ?? [])
        {
            if (value is not JsonObject entry || host.Contains('*')) continue;
            foreach (var (mine, mac) in s_switches) if (entry[mac] is JsonValue on) At(host).Permissions[mine] = on.GetValue<bool>() ? "allow" : "block";
            foreach (var word in s_words) if (entry[word] is JsonValue text) At(host).Permissions[Mine(word)] = text.GetValue<string>();
            if (entry["neverSleep"]?.GetValue<bool>() == true) At(host).Permissions["neverSleep"] = "allow";
        }
        foreach (var (host, level) in read("files/site-zoom.json") as JsonObject ?? []) if (!host.EndsWith(':') && level is not null) At(host).Zoom = level.GetValue<double>();
        foreach (var answer in (read("external-app-links.json") as JsonArray ?? []).Select(a => a?.GetValue<string>().Split('|')))
            if (answer is [var origin, var scheme]) At(origin).Permissions["app:" + scheme] = "allow";
        return sites;
    }
}

public enum BackupFrequency { Off, Daily, Weekly }

/// <summary>Which copies the schedule made, by their names, and which of them stay.</summary>
public static class AutomaticBackupFiles
{
    public const int Limit = 7;
    public static bool IsDue(this BackupFrequency often, DateTimeOffset? last, DateTimeOffset now) => often != BackupFrequency.Off && (last is not { } then || (now - then).TotalDays >= (often == BackupFrequency.Daily ? 1 : 7));
    public static string Name(DateTimeOffset at) => $"Tuff Auto {at.ToUnixTimeSeconds()} {Guid.NewGuid().ToString().ToUpperInvariant()}.tuffbackup";

    public static (string Path, DateTimeOffset At)[] Copies(string folder) => !Directory.Exists(folder) ? [] :
        [.. Directory.EnumerateFiles(folder, "Tuff Auto *.tuffbackup")
            .Select(path => (path, Path.GetFileNameWithoutExtension(path).Split(' ')))
            .Where(f => f.Item2 is [_, _, var seconds, var id] && long.TryParse(seconds, out _) && Guid.TryParse(id, out _))
            .Select(f => (f.path, DateTimeOffset.FromUnixTimeSeconds(long.Parse(f.Item2[2])))).OrderByDescending(f => f.Item2)];

    public static void Prune(string folder) { foreach (var (path, _) in Copies(folder).Skip(Limit)) File.Delete(path); }
}
