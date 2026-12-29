using System.Diagnostics;
using System.Text.Json;
using System.Text.Json.Nodes;
using Microsoft.Web.WebView2.Core;
using Tuff.Model;

namespace Tuff;

/// <summary>Making a backup of what Tuff keeps, and putting one back as Tuff next starts. The files' format, and moving them into place,
/// are in Tuff.Model/Backup.cs; the Mac's is Backup/Backup.swift.</summary>
public static class Backups
{
    private static string Root => Paths.Data;
    private static string Pending => RestoreFiles.Pending(Root);
    private static BackupProfile[] Profiles => [.. App.MainBrowser.Profiles.Select(p => new BackupProfile(p.Id, p.Name))];
    private static string Plural(int count, string thing) => count == 1 ? $"1 {thing}" : $"{count:N0} {thing}s";

    // Making one

    public static async Task Create(HashSet<BackupItem> items, string path, string? password)
    {
        var staging = Directory.CreateTempSubdirectory("tuff-backup-").FullName;
        try
        {
            bool Has(BackupItem item) => items.Contains(item);
            string At(string file) { var full = Path.Combine(staging, file); Directory.CreateDirectory(Path.GetDirectoryName(full)!); return full; }
            void Copy(string file, string folder)
            {
                var (from, to) = (Path.Combine(Root, file), At(Path.Combine(folder, file)));
                if (File.Exists(from)) File.Copy(from, to);
                else if (Directory.Exists(from)) foreach (var one in Directory.EnumerateFiles(from, "*", SearchOption.AllDirectories)) File.Copy(one, At(Path.Combine(folder, Path.GetRelativePath(Root, one))));
            }

            App.SaveSession();
            if (Has(BackupItem.Downloads)) await Torrents.Flush();
            var said = await App.Core.Ask("backup.prepare", new() { ["keys"] = Has(BackupItem.Passwords) }) as JsonObject ?? throw new BackupException("The part of Tuff that keeps your data isn’t running. Start Tuff again.");
            var manifest = new BackupManifest
            {
                AppVersion = Updates.Version, Created = DateTimeOffset.UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ"), Profiles = [.. Profiles],
                Items = [.. BackupItems.All.Where(i => Has(i) && i.IsPortable()).Select(i => i.Id())], WindowsItems = [.. BackupItems.All.Where(i => Has(i) && !i.IsPortable()).Select(i => i.Id())],
            };
            void Sum(BackupItem item, string text) { if (Has(item)) manifest.Summaries[item.Id()] = text; }
            foreach (var item in items)
            {
                foreach (var file in item.Shared()) if (file != "session.json") Copy(file, "files");
                foreach (var file in item == BackupItem.Extensions ? ExtensionFiles(Root) : item.Own()) Copy(file, "windows");
            }
            if (Has(BackupItem.Settings)) File.WriteAllText(At("settings.json"), App.Settings.Export());
            if (Has(BackupItem.Spaces)) File.WriteAllBytes(At("files/session.json"), BackupSession.Filter(File.ReadAllBytes(Path.Combine(Root, "session.json")), Has(BackupItem.Tabs), Has(BackupItem.History)));
            if (Has(BackupItem.Passwords))
                foreach (var vault in new[] { "passwords", "autofill" })
                {
                    if (!File.Exists(Path.Combine(Root, vault + ".sealed"))) continue;
                    var key = said[vault + "Key"]?.GetValue<string>() ?? throw new BackupException("The key to your passwords couldn’t be read, so they can’t be backed up. Turn off Passwords to back up the rest.");
                    File.WriteAllBytes(At($"files/{vault}.key"), Convert.FromBase64String(key));
                }
            if (Has(BackupItem.Sites)) foreach (var (file, json) in MacSites.Write(App.Sites.All)) File.WriteAllText(At(file), json.ToJsonString());
            if (Has(BackupItem.Cookies))
            {
                List<BackupCookieSet> sets = [];
                await WebsiteData.Each(async (core, profile) => sets.Add(new() { Profile = profile.Id, Cookies = [.. (await core.CookieManager.GetCookiesAsync("")).Select(Kept)] }));
                if (sets.Count != App.MainBrowser.Profiles.Count) throw new BackupException("The cookies of one of your profiles couldn’t be read.");
                File.WriteAllBytes(At("cookies.json"), JsonSerializer.SerializeToUtf8Bytes(sets, BackupJson.Default.ListBackupCookieSet));
                Sum(BackupItem.Cookies, Plural(sets.Sum(s => s.Cookies.Count), "cookie"));
            }
            Sum(BackupItem.Settings, "Settings and theme");
            Sum(BackupItem.Spaces, $"{Plural(App.MainBrowser.Spaces.Count, "space")}, {Plural(App.MainBrowser.Profiles.Count, "profile")}");
            Sum(BackupItem.Tabs, Plural(App.MainBrowser.Spaces.Sum(s => s.Tabs.Count(t => !t.IsBlank)), "tab"));
            Sum(BackupItem.Bookmarks, Plural(said["bookmarks"]!.GetValue<int>(), "bookmark"));
            Sum(BackupItem.History, Plural(said["history"]!.GetValue<int>(), "page"));
            Sum(BackupItem.Passwords, Plural(said["passwords"]!.GetValue<int>(), "login"));
            Sum(BackupItem.Extensions, Plural(App.Extensions.All.Count, "extension"));
            Sum(BackupItem.Sites, Plural(App.Sites.All.Count, "site"));
            File.WriteAllBytes(At("manifest.json"), JsonSerializer.SerializeToUtf8Bytes(manifest, BackupJson.Default.BackupManifest));
            await Task.Run(() =>
            {
                var data = OpenedBackup.Pack(staging);
                if (password is not null) data = BackupCrypto.Seal(data, password);
                Directory.CreateDirectory(Path.GetDirectoryName(path)!);
                File.WriteAllBytes(path + ".new", data);
                File.Move(path + ".new", path, overwrite: true);
            });
            Log.Write($"Backup: {string.Join(", ", items.Select(i => i.Id()))} saved");
        }
        finally { Directory.Delete(staging, true); }
    }

    /// <summary>Not the ad blocker, which Tuff downloads itself.</summary>
    private static string[] ExtensionFiles(string root) => ["extensions.json", .. Directory.Exists(Path.Combine(root, "Extensions"))
        ? Directory.GetDirectories(Path.Combine(root, "Extensions")).Select(Path.GetFileName).Where(n => !n!.StartsWith("ublock-lite", StringComparison.Ordinal)).Select(n => $"Extensions\\{n}") : []];

    private static BackupCookie Kept(CoreWebView2Cookie c) => new()
    {
        Name = c.Name, Value = c.Value, Domain = c.Domain, Path = c.Path, Expires = c.IsSession ? null : c.Expires, Secure = c.IsSecure, HttpOnly = c.IsHttpOnly,
        SameSite = c.SameSite switch { CoreWebView2CookieSameSiteKind.Lax => "lax", CoreWebView2CookieSameSiteKind.Strict => "strict", _ => null },
    };

    // Putting one back

    public static ProfileMapping? Missing(OpenedBackup backup, HashSet<BackupItem> items, IReadOnlyDictionary<Guid, Guid> choices) => ProfileMapping.For(backup.Manifest, items, Profiles, choices);

    /// <summary>Checks everything, then leaves it in `PendingRestore` for the next start.</summary>
    public static async Task Stage(OpenedBackup backup, HashSet<BackupItem> items, ProfileMapping? mapping)
    {
        if (mapping is { IsComplete: false }) throw new BackupException("Choose where each profile’s data goes.");
        if (Directory.Exists(Pending)) Directory.Delete(Pending, true);
        var files = Path.Combine(Pending, "files");
        Directory.CreateDirectory(files);
        try
        {
            var isMine = backup.Manifest.IsFromWindows;
            RestorePlan plan = new() { Items = [.. BackupItems.All.Where(items.Contains).Select(i => i.Id())] };
            void Put(string path, byte[] data) { File.WriteAllBytes(Path.Combine(files, path), data); plan.Replace.Add(path); plan.Present.Add(path); }
            void Take(string path, string from)
            {
                var source = backup.File($"{from}/{path}");
                if (!Path.Exists(source))
                {
                    if (backup.Manifest.Files?.Contains(path) == true) throw new BackupException("This backup is incomplete: part of it is missing. Nothing was restored.");
                    // One that says all it has replaces what it hasn't, too.
                    if (isMine || backup.Manifest.Files is not null) plan.Replace.Add(path);
                    return;
                }
                if (path.EndsWith(".json", StringComparison.Ordinal)) JsonNode.Parse(File.ReadAllBytes(source));
                Directory.CreateDirectory(Path.GetDirectoryName(Path.Combine(files, path))!);
                if (File.Exists(source)) File.Copy(source, Path.Combine(files, path));
                else
                {
                    // Copied: if something else in the backup is wrong, the user can leave that out and try again.
                    Directory.CreateDirectory(Path.Combine(files, path));
                    foreach (var one in Directory.EnumerateFiles(source, "*", SearchOption.AllDirectories))
                    {
                        var to = Path.Combine(files, path, Path.GetRelativePath(source, one));
                        Directory.CreateDirectory(Path.GetDirectoryName(to)!);
                        File.Copy(one, to);
                    }
                }
                plan.Replace.Add(path);
                plan.Present.Add(path);
            }

            if (items.Contains(BackupItem.Passwords))
            {
                if ((await App.Core.Ask("backup.check", new() { ["folder"] = backup.File("files") }))?.GetValue<bool>() != true) throw new BackupException("The passwords in this backup can’t be opened. Turn off Passwords to restore the rest.");
                // Windows' own copies of the keys, which open only what's replaced.
                plan.Replace.AddRange(["passwords.protected", "autofill.protected"]);
            }
            await Task.Run(() =>
            {
                foreach (var item in items)
                {
                    foreach (var path in item.Shared()) if (path != "session.json") Take(path, "files");
                    if (isMine) foreach (var path in item == BackupItem.Extensions ? ExtensionFiles(backup.File("windows")).Union(ExtensionFiles(Root)) : item.Own()) Take(path, "windows");
                }
            });
            if (items.Contains(BackupItem.Settings))
                Put("settings.json", System.Text.Encoding.UTF8.GetBytes(SettingsStore.Merged(App.Settings.Current, File.ReadAllText(backup.File("settings.json"))) is { } settings ? SettingsStore.Text(settings) : throw new BackupException("The settings in this backup can’t be read.")));
            if (items.Contains(BackupItem.Spaces))
            {
                var session = BackupSession.Filter(File.ReadAllBytes(backup.File("files/session.json")), items.Contains(BackupItem.Tabs), items.Contains(BackupItem.History));
                if (JsonSerializer.Deserialize(session, ModelJson.Default.SessionSnapshot) is not { Spaces.Count: > 0 }) throw new BackupException("The spaces in this backup can’t be read.");
                Put("session.json", session);
            }
            if (items.Contains(BackupItem.Sites) && !isMine)
                Put("sites.json", JsonSerializer.SerializeToUtf8Bytes(MacSites.Read(name => File.Exists(backup.File(name)) ? JsonNode.Parse(File.ReadAllBytes(backup.File(name))) : null), ModelJson.Default.DictionaryStringSiteOptions));
            // A Mac's extensions are other builds of them: Tuff gets them from their stores again.
            if (items.Contains(BackupItem.Extensions) && !isMine && File.Exists(backup.File("files/extensions.json"))) File.Copy(backup.File("files/extensions.json"), Path.Combine(Pending, "extensions.json"));

            var moved = mapping?.Map ?? [];
            if (items.Contains(BackupItem.Cookies))
            {
                var sets = JsonSerializer.Deserialize(File.ReadAllBytes(backup.File("cookies.json")), BackupJson.Default.ListBackupCookieSet) ?? throw new BackupException("The cookies in this backup can’t be read.");
                // Two profiles that become one share what both had; the first says when both have the same cookie.
                var merged = sets.GroupBy(s => mapping is { KeepsLocal: false } && moved.TryGetValue(s.Profile, out var to) ? to : s.Profile)
                    .Select(g => new BackupCookieSet { Profile = g.Key, Shared = g.Any(s => s.Shared), Cookies = [.. g.SelectMany(s => s.Cookies).DistinctBy(c => (c.Name, c.Domain, c.Path))] }).ToList();
                JsonFile.Save(Path.Combine(Pending, "cookies.json"), merged, BackupJson.Default.ListBackupCookieSet);
            }
            if (mapping is not null)
                JsonFile.Save(Path.Combine(Pending, "kept-profiles.json"), new ProfileMoves { Items = [.. mapping.Items.Select(i => i.Id())], Map = moved.ToDictionary(m => m.Key.ToString().ToUpperInvariant(), m => m.Value.ToString().ToUpperInvariant()) }, BackupJson.Default.ProfileMoves);
            // Last: without it, nothing is applied.
            if (!JsonFile.Save(Path.Combine(Pending, "plan.json"), plan, BackupJson.Default.RestorePlan)) throw new BackupException("Tuff couldn’t write to its data folder.");
        }
        catch (Exception e)
        {
            // Without its plan, what's left there is never used.
            try { Directory.Delete(Pending, true); } catch (Exception left) when (left is IOException or UnauthorizedAccessException) { Log.Write($"A restore that wasn’t: {left.Message}"); }
            if (e is JsonException or FileNotFoundException or DirectoryNotFoundException) throw new BackupException("Part of this backup is missing or damaged. Nothing was restored.");
            throw;
        }
    }

    /// <summary>Quits Tuff, then opens it again, which applies what's staged.</summary>
    public static async Task Relaunch(string why)
    {
        if ((App.ActiveWindow ?? App.Windows.FirstOrDefault()) is { } window && !await window.AskToClose(why, quit: true, ready: StartAgain)) window.Toast("arrow.counterclockwise", "The backup is restored when Tuff next starts");
    }

    private static bool StartAgain()
    {
        ProcessStartInfo start = new(Environment.ProcessPath!) { UseShellExecute = false };
        start.ArgumentList.Add("--after");
        start.ArgumentList.Add(Environment.ProcessId.ToString());
#if DEBUG
        // A debug script goes on with its second part, if it has one.
        start.Environment["TUFF_DEBUG_SCRIPT"] = Environment.GetEnvironmentVariable("TUFF_DEBUG_SCRIPT_AFTER");
        start.Environment["TUFF_DEBUG_LOG"] = Environment.GetEnvironmentVariable("TUFF_DEBUG_LOG") + ".after";
#endif
        Process.Start(start);
        return true;
    }

    // As Tuff starts

    private static BackupItem[] s_restored = [];
    public static bool HasRestored(BackupItem item) => s_restored.Contains(item);
    private static string? s_failure;

    /// <summary>Before anything reads the data folder.</summary>
    public static void ApplyPending()
    {
        if (!Directory.Exists(Pending)) return;
        try
        {
            s_restored = RestoreFiles.Apply(Root);
            if (s_restored.Length > 0) Log.Write($"Backup: restored {string.Join(", ", s_restored.Select(i => i.Id()))}");
        }
        catch (Exception e)
        {
            Log.Write($"Backup: the restore failed: {e}");
            s_failure = e.Message;
            try { RestoreFiles.Cancel(Root); }
            catch (Exception again) when (again is IOException or UnauthorizedAccessException) { Log.Write($"Backup: it couldn’t be put back: {again.Message}"); }
        }
    }

    /// <summary>The core's first request, before it syncs or records anything.</summary>
    public static async void MoveProfiles()
    {
        var file = Path.Combine(Pending, "kept-profiles.json");
        if (JsonFile.Load(file, BackupJson.Default.ProfileMoves) is not { } moves) return;
        if ((await App.Core.Try("backup.move", new() { ["items"] = new JsonArray([.. moves.Items.Select(i => (JsonNode)i)]), ["map"] = new JsonObject(moves.Map.Select(m => KeyValuePair.Create(m.Key, (JsonNode?)m.Value))) }))?.GetValue<bool>() != true) return;
        File.Delete(file);
        RestoreFiles.FinishIfDone(Root);
    }

    /// <summary>What needs a window: cookies, a Mac's extensions, and telling the user.</summary>
    public static async void Finish(MainWindow window)
    {
        if (s_failure is { } failure)
        {
            await window.Prompts.Present(new Prompt { Symbol = "exclamationmark.triangle.fill", SymbolColor = Theme.Orange, Title = "The backup wasn’t restored", Message = $"{failure} Everything is as it was before.", Confirm = "OK", Cancel = null });
            return;
        }
        var file = Path.Combine(Pending, "cookies.json");
        if (JsonFile.Load(file, BackupJson.Default.ListBackupCookieSet) is { } sets)
        {
            await WebsiteData.Each(async (core, profile) =>
            {
                var set = sets.FirstOrDefault(s => s.Profile == profile.Id) ?? (profile == App.MainBrowser.Profiles[0] ? sets.FirstOrDefault(s => s.Shared && App.MainBrowser.Profiles.All(p => p.Id != s.Profile)) : null);
                if (set is null) return;
                core.CookieManager.DeleteAllCookies();
                var count = 0;
                foreach (var kept in set.Cookies)
                    try
                    {
                        var cookie = core.CookieManager.CreateCookie(kept.Name, kept.Value, kept.Domain, kept.Path);
                        (cookie.IsSecure, cookie.IsHttpOnly) = (kept.Secure, kept.HttpOnly);
                        if (kept.Expires is { } expires) cookie.Expires = expires;
                        cookie.SameSite = kept.SameSite?.ToLowerInvariant() switch { "lax" => CoreWebView2CookieSameSiteKind.Lax, "strict" => CoreWebView2CookieSameSiteKind.Strict, _ => kept.Secure ? CoreWebView2CookieSameSiteKind.None : CoreWebView2CookieSameSiteKind.Lax };
                        core.CookieManager.AddOrUpdateCookie(cookie);
                        count++;
                    }
                    catch (Exception e) when (e is ArgumentException or System.Runtime.InteropServices.COMException) { }
                // The view must stay until the browser has taken them all.
                await core.CookieManager.GetCookiesAsync("");
                Log.Write($"Backup: restored {count} of {set.Cookies.Count} cookies into a profile");
            });
            File.Delete(file);
            foreach (var page in App.Pages) if (!page.IsInternal) page.Reload();
        }
        file = Path.Combine(Pending, "extensions.json");
        if (JsonFile.Load(file, ModelJson.Default.ListExtensionRecord) is { } wanted)
        {
            File.Delete(file);
            await App.Extensions.AddAgain(wanted, window);
        }
        RestoreFiles.FinishIfDone(Root);
        if (s_restored.Length > 0) window.Toast("arrow.counterclockwise", "Backup restored");
    }
}

/// <summary>Copies made on a schedule while Tuff is open: settings, spaces, open tabs and bookmarks, unencrypted, the latest seven.</summary>
public sealed class AutomaticBackups
{
    // Not in the settings: restoring those would change it.
    private static readonly string s_file = Path.Combine(Paths.Data, "automatic-backups.json");
    public static string Folder { get; } = Path.Combine(Paths.Data, "Automatic Backups");
    private readonly Microsoft.UI.Xaml.DispatcherTimer _clock = new() { Interval = TimeSpan.FromSeconds(45) };
    private BackupFrequency _frequency = Enum.TryParse<BackupFrequency>(JsonFile.Load(s_file, ModelJson.Default.DictionaryStringString)?.GetValueOrDefault("frequency"), out var saved) ? saved : BackupFrequency.Off;

    public bool IsWorking { get; private set; }
    public string? Failure { get; private set; }
    public DateTimeOffset? Last => AutomaticBackupFiles.Copies(Folder) is [var newest, ..] ? newest.At : null;
    public event Action? Changed;

    public BackupFrequency Frequency
    {
        get => _frequency;
        set
        {
            _frequency = value;
            JsonFile.Save(s_file, new() { ["frequency"] = value.ToString() }, ModelJson.Default.DictionaryStringString);
            _ = RunIfDue();
        }
    }

    public void Start()
    {
        _clock.Tick += (_, _) => { _clock.Interval = TimeSpan.FromMinutes(15); _ = RunIfDue(); };
        _clock.Start();
    }

    public async Task RunIfDue()
    {
        if (IsWorking || !Frequency.IsDue(Last, DateTimeOffset.UtcNow)) return;
        IsWorking = true;
        Failure = null;
        Changed?.Invoke();
        try
        {
            await Backups.Create(new HashSet<BackupItem> { BackupItem.Settings, BackupItem.Spaces, BackupItem.Tabs, BackupItem.Bookmarks }, Path.Combine(Folder, AutomaticBackupFiles.Name(DateTimeOffset.UtcNow)), null);
            AutomaticBackupFiles.Prune(Folder);
        }
        catch (Exception e) { Failure = e.Message; Log.Write($"Backup: the automatic one failed: {e}"); }
        IsWorking = false;
        Changed?.Invoke();
    }
}
