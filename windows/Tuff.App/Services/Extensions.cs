using System.Net.Http.Headers;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using Microsoft.UI.Xaml.Media.Imaging;
using Microsoft.Web.WebView2.Core;
using Tuff.Model;

namespace Tuff;

/// <summary>The extensions the user added. Each is unpacked into a folder of Tuff's, with Tuff's layer in it (`ExtensionLayer`), and
/// loaded into every profile from there. An update waits beside it for the next start: Chromium reads the files while it's in use, and
/// taking an extension out to put a newer one in would delete what it has saved.</summary>
public sealed class Extensions
{
    private static string Root => Path.Combine(Paths.Data, "Extensions");
    private static string List => Path.Combine(Paths.Data, "extensions.json");
    private static readonly TimeSpan s_refresh = TimeSpan.FromHours(6);
    private static bool IsArm => RuntimeInformation.OSArchitecture == Architecture.Arm64;
    /// <summary>The stores only offer what works in the asking browser's version.</summary>
    private static string Chromium => (Engine.InstalledVersion?.Split('.')[0] ?? "140") + ".0.0.0";

    private readonly HttpClient _http = new() { Timeout = TimeSpan.FromMinutes(3) };
    private readonly Dictionary<string, Task> _profiles = [];
    private readonly Dictionary<string, BitmapImage?> _icons = [];
    private readonly List<ExtensionRecord> _records;
    private DateTime _checked;
    private bool _busy;

    public IReadOnlyList<ExtensionRecord> All => _records;
    public ExtensionRecord? Find(string id) => _records.FirstOrDefault(r => r.Id == id);
    public event Action? Changed;

    public static string Folder(string id) => Path.Combine(Root, id);
    private static string Next(string id) => Path.Combine(Root, id + ".next");
    private static string Manifest(string folder) => Path.Combine(folder, "manifest.json");
    public bool HasUpdate(ExtensionRecord record) => File.Exists(Manifest(Next(record.Id)));

    public Extensions()
    {
        _records = [.. (JsonFile.Load(List, ModelJson.Default.ListExtensionRecord) ?? []).Where(r => r.Id.Length == 32 && r.Id.All(c => c is >= 'a' and <= 'p')).DistinctBy(r => r.Id)];
        _http.DefaultRequestHeaders.UserAgent.Add(new ProductInfoHeaderValue("Tuff", null));
    }

    private void Save()
    {
        JsonFile.Save(List, _records, ModelJson.Default.ListExtensionRecord);
        Changed?.Invoke();
    }

    /// <summary>Before the browser starts, while nothing has the files open.</summary>
    public void Start()
    {
        foreach (var record in _records)
            try
            {
                if (!HasUpdate(record))
                {
                    if (Directory.Exists(Folder(record.Id))) ExtensionLayer.Renew(Folder(record.Id));
                    continue;
                }
                if (Directory.Exists(Folder(record.Id))) Directory.Delete(Folder(record.Id), true);
                Directory.Move(Next(record.Id), Folder(record.Id));
                Describe(record, new ExtensionManifest(Folder(record.Id)));
                Log.Write($"Extensions: {record.Name} is now {record.Version}");
            }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException or ExtensionException) { Log.Write($"Extensions: {record.Name} couldn’t be updated: {e.Message}"); }
        if (_records.Count > 0) Save();
    }

    private static void Describe(ExtensionRecord record, ExtensionManifest manifest) => (record.Name, record.Version, record.VersionName) = (manifest.Name, manifest.Version, manifest.VersionName);

    public BitmapImage? Icon(ExtensionRecord record)
    {
        var key = record.Id + record.Version;
        if (_icons.TryGetValue(key, out var image)) return image;
        try
        {
            if (new ExtensionManifest(Folder(record.Id)).Icon is { } icon && Path.Combine(Folder(record.Id), icon) is var file && File.Exists(file))
                image = new BitmapImage(new Uri(Path.GetFullPath(file))) { DecodePixelWidth = 48 };
        }
        catch (Exception e) when (e is ExtensionException or UriFormatException or ArgumentException) { }
        return _icons[key] = image;
    }

    // In the browser

    private static string Name(CoreWebView2 core) => core.Profile.ProfileName + (core.Profile.IsInPrivateModeEnabled ? " private" : "");

    /// <summary>Makes sure the page's profile has them, before its first page loads. One that takes long doesn't hold the page up.</summary>
    public Task Prepare(Page page)
    {
        if (page.Core is not { } core) return Task.CompletedTask;
        var name = Name(core);
        if (!_profiles.TryGetValue(name, out var task)) _profiles[name] = task = Load(core, name);
        return task.IsCompleted ? task : Task.WhenAny(task, Task.Delay(4000));
    }

    public void Reset() => _profiles.Clear();

    private async Task Load(CoreWebView2 core, string name)
    {
        try
        {
            var isPrivate = core.Profile.IsInPrivateModeEnabled;
            var loaded = (await core.Profile.GetBrowserExtensionsAsync()).ToDictionary(e => e.Id);
            foreach (var record in _records.ToList())
            {
                try
                {
                    var wanted = record.Enabled && (!isPrivate || record.AllowIncognito == true);
                    if (!loaded.TryGetValue(record.Id, out var extension))
                    {
                        if (!wanted) continue;
                        extension = await core.Profile.AddBrowserExtensionAsync(Folder(record.Id));
                        Log.Write($"Extensions: {record.Name} {record.Version} added to {name} as {extension.Id}");
                    }
                    if (extension.IsEnabled != wanted) await extension.EnableAsync(wanted);
                }
                catch (Exception e) { Log.Write($"Extensions: {record.Name} didn’t load in {name}: {e.Message}"); }
            }
        }
        catch (Exception e) { Log.Write($"Extensions: {name}: {e.Message}"); }
    }

    /// <summary>One web view of every profile that's open: a profile can only be reached through one.</summary>
    private static List<CoreWebView2> Open() => [.. App.Pages.Where(p => p is { Core: not null, IsInternal: false }).DistinctBy(p => Name(p.Core!)).Select(p => p.Core!)];

    private async Task LoadAll()
    {
        _profiles.Clear();
        foreach (var core in Open()) await (_profiles[Name(core)] = Load(core, Name(core)));
    }

    // Adding

    /// <summary>A package. Edge's store sends its on to plain http, which .NET won't follow by itself; `ExtensionPackage.Signed` finds out
    /// if anyone changed it on the way.</summary>
    private async Task<byte[]> Fetch(string url)
    {
        using var first = await _http.GetAsync(url);
        if ((int)first.StatusCode is < 300 or >= 400 || first.Headers.Location is not { } next) return await first.EnsureSuccessStatusCode().Content.ReadAsByteArrayAsync();
        return await _http.GetByteArrayAsync(new Uri(new Uri(url), next));
    }

    public async Task AddFromStore(ExtensionSource source, string id, MainWindow window)
    {
        if (_busy) return;
        _busy = true;
        try
        {
            window.Toast("arrow.down.to.line", "Getting the extension…");
            var data = await Fetch(ExtensionStores.Download(source, id, Chromium, IsArm));
            await Add(folder => ExtensionPackage.Signed(data, id).Unpack(folder), id, source, null, window);
        }
        catch (HttpRequestException e)
        {
            Log.Write($"Extensions: {id}: {e.Message}");
            window.Toast("exclamationmark.triangle", e.StatusCode is null ? "The store didn’t answer. Check your connection." : "The store doesn’t have this extension for Tuff");
        }
        catch (TaskCanceledException) { window.Toast("exclamationmark.triangle", "The store took too long to answer"); }
        catch (Exception e) when (e is ExtensionException or IOException or UnauthorizedAccessException) { window.Toast("exclamationmark.triangle", e.Message); }
        finally { _busy = false; }
    }

    /// <summary>The ones from a Mac's backup that aren't here, from their stores.</summary>
    public async Task AddAgain(IEnumerable<ExtensionRecord> wanted, MainWindow window)
    {
        foreach (var record in wanted)
            if (record.Source != ExtensionSource.Unpacked && record.Id.Length == 32 && Find(record.Id) is null) await AddFromStore(record.Source, record.Id, window);
    }

    /// <summary>A file the user chose, or a folder with an extension they're making.</summary>
    public async Task AddLocal(string path, MainWindow window)
    {
        try
        {
            var known = _records.FirstOrDefault(r => r.Source == ExtensionSource.Unpacked && string.Equals(r.Path, path, StringComparison.OrdinalIgnoreCase));
            // Chromium names an extension after its key. One that has none gets one, and keeps it.
            byte[]? NewKey()
            {
                if (known is not null) return Convert.FromBase64String(new ExtensionManifest(Folder(known.Id)).Key!);
                using var rsa = RSA.Create(2048);
                return rsa.ExportSubjectPublicKeyInfo();
            }
            ExtensionManifest Unpack(string folder)
            {
                if (Directory.Exists(path)) Copy(path, folder);
                else ExtensionPackage.Local(File.ReadAllBytes(path)).Unpack(folder);
                ExtensionLayer.Add(folder, new ExtensionManifest(folder).Key is null ? NewKey() : null);
                return new ExtensionManifest(folder);
            }
            await Add(Unpack, null, ExtensionSource.Unpacked, path, window);
        }
        catch (Exception e) when (e is ExtensionException or IOException or UnauthorizedAccessException or FormatException) { window.Toast("exclamationmark.triangle", e.Message); }
    }

    private static void Copy(string from, string to)
    {
        Directory.CreateDirectory(to);
        foreach (var file in Directory.EnumerateFiles(from)) File.Copy(file, Path.Combine(to, Path.GetFileName(file)));
        foreach (var folder in Directory.EnumerateDirectories(from).Where(f => Path.GetFileName(f) is not (".git" or "node_modules" or "_metadata"))) Copy(folder, Path.Combine(to, Path.GetFileName(folder)));
    }

    private async Task Add(Func<string, ExtensionManifest> unpack, string? id, ExtensionSource source, string? path, MainWindow window)
    {
        var folder = Path.Combine(Root, "adding-" + Guid.NewGuid().ToString("N"));
        try
        {
            Directory.CreateDirectory(Root);
            var manifest = await Task.Run(() => unpack(folder));
            id ??= ExtensionPackage.IdOf(manifest.Key!);
            if (manifest.Json["manifest_version"]?.ToString() != "3") throw new ExtensionException($"{manifest.Name} is made for older browsers and can’t run in Tuff.");
            var record = Find(id);
            var permissions = manifest.Permissions();
            if (record is null || permissions.Any(p => record.Granted?.Contains(p.Text) != true))
            {
                if (!await window.Prompts.Present(new Prompt
                {
                    Symbol = "puzzlepiece.extension", Title = $"Add “{manifest.Name}” to Tuff?", Items = [.. permissions], Confirm = "Add Extension",
                    Message = permissions.Count == 0 ? "It doesn’t ask for any special access." : "It will be able to:", Note = source == ExtensionSource.Unpacked ? "It isn’t from a store, so nobody has checked it." : null,
                })) return;
            }
            if (record is null)
            {
                if (Directory.Exists(Folder(id))) await Task.Run(() => Directory.Delete(Folder(id), true));
                Directory.Move(folder, Folder(id));
                _records.Add(record = new ExtensionRecord { Id = id, Source = source, Path = path });
                Describe(record, manifest);
                record.Granted = [.. permissions.Select(p => p.Text)];
                Save();
                await LoadAll();
                window.Toast("puzzlepiece.extension", $"{record.Name} is ready. Reload open pages to use it there.");
            }
            else
            {
                if (Directory.Exists(Next(id))) Directory.Delete(Next(id), true);
                Directory.Move(folder, Next(id));
                record.Granted = [.. permissions.Select(p => p.Text)];
                Save();
                window.Toast("puzzlepiece.extension", $"{record.Name} updates when Tuff next starts");
            }
        }
        finally
        {
            try { if (Directory.Exists(folder)) Directory.Delete(folder, true); } catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
        }
    }

    // Changing

    public async Task SetEnabled(ExtensionRecord record, bool on)
    {
        record.Enabled = on;
        Save();
        await LoadAll();
    }

    public void SetPinned(ExtensionRecord record, bool on) { record.Pinned = on; Save(); }

    public async Task SetIncognito(ExtensionRecord record, bool on)
    {
        record.AllowIncognito = on;
        Save();
        await LoadAll();
    }

    /// <summary>Removes one if the user says so.</summary>
    public async Task<bool> AskToRemove(ExtensionRecord record, PromptHost prompts)
    {
        if (!await prompts.Present(new Prompt { Symbol = "puzzlepiece.extension", Title = $"Remove “{record.Name}”?", Message = "What it saved on this PC is deleted too.", Confirm = "Remove", Destructive = true })) return false;
        await Remove(record);
        return true;
    }

    public async Task Remove(ExtensionRecord record)
    {
        _records.Remove(record);
        Save();
        // A profile that isn't open loses it when it next is: its files are gone.
        foreach (var core in Open())
            try { if ((await core.Profile.GetBrowserExtensionsAsync()).FirstOrDefault(e => e.Id == record.Id) is { } extension) await extension.RemoveAsync(); }
            catch (Exception e) { Log.Write($"Extensions: removing {record.Name}: {e.Message}"); }
        foreach (var folder in new[] { Folder(record.Id), Next(record.Id) })
            try { if (Directory.Exists(folder)) await Task.Run(() => Directory.Delete(folder, true)); }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException) { Log.Write($"Extensions: {e.Message}"); }
    }

    /// <summary>Fetches newer versions for the next start. One that asks for more than the user agreed to waits until they add it again.</summary>
    public async Task<int> Refresh(bool force = false)
    {
        if (_busy || !force && (!App.Settings.Current.General.AutoUpdateExtensions || DateTime.UtcNow - _checked < s_refresh)) return 0;
        (_busy, _checked) = (true, DateTime.UtcNow);
        var count = 0;
        try
        {
            foreach (var record in _records.Where(r => r.Source != ExtensionSource.Unpacked).ToList())
            {
                var folder = Path.Combine(Root, "adding-" + Guid.NewGuid().ToString("N"));
                try
                {
                    var now = HasUpdate(record) ? new ExtensionManifest(Next(record.Id)).Version : record.Version;
                    if (ExtensionStores.Newer(await _http.GetStringAsync(ExtensionStores.Check(record, Chromium, IsArm)), now) is not { } version) continue;
                    var data = await Fetch(ExtensionStores.Download(record.Source, record.Id, Chromium, IsArm));
                    var manifest = await Task.Run(() => ExtensionPackage.Signed(data, record.Id).Unpack(folder));
                    if (!ExtensionStores.IsNewer(manifest.Version, now)) continue;
                    if (manifest.Permissions().FirstOrDefault(p => record.Granted?.Contains(p.Text) != true).Text is { } more)
                    {
                        Log.Write($"Extensions: {record.Name} {version} also wants to: {more}");
                        continue;
                    }
                    if (Directory.Exists(Next(record.Id))) Directory.Delete(Next(record.Id), true);
                    Directory.Move(folder, Next(record.Id));
                    count++;
                    Log.Write($"Extensions: {record.Name} {version} is ready for the next start");
                }
                catch (Exception e) when (e is HttpRequestException or TaskCanceledException or IOException or UnauthorizedAccessException or ExtensionException) { Log.Write($"Extensions: updating {record.Name}: {e.Message}"); }
                finally { try { if (Directory.Exists(folder)) Directory.Delete(folder, true); } catch (Exception e) when (e is IOException or UnauthorizedAccessException) { } }
            }
        }
        finally { _busy = false; }
        if (count > 0) Changed?.Invoke();
        return count;
    }
}
