using System.Net.Http.Headers;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text.Json;
using System.Text.Json.Nodes;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using Microsoft.Web.WebView2.Core;
using Tuff.Model;

namespace Tuff;

/// <summary>The extensions the user added. Each is unpacked into a folder of Tuff's, with Tuff's layer in it (`ExtensionLayer`), and
/// loaded into every profile from there. Taking an extension out would delete what it has saved, but adding one again from the same folder starts
/// it anew with what's there now and keeps its data: that's how an update, and a change to what it may do, take effect (ExtensionAccess.cs).</summary>
public sealed partial class Extensions
{
    private static string Root => Path.Combine(Paths.Data, "Extensions");
    private static string List => Path.Combine(Paths.Data, "extensions.json");
    private static readonly TimeSpan s_refresh = TimeSpan.FromHours(6);
    private static bool IsArm => RuntimeInformation.OSArchitecture == Architecture.Arm64;
    /// <summary>The stores only offer what works in the asking browser's version.</summary>
    private static string Chromium => (Engine.InstalledVersion?.Split('.')[0] ?? "140") + ".0.0.0";

    private readonly HttpClient _http = new() { Timeout = TimeSpan.FromMinutes(3) };
    private readonly Dictionary<string, Task> _profiles = [];
    private readonly Dictionary<string, ExtensionManifest> _manifests = [];
    private readonly Dictionary<string, ImageSource?> _icons = [];
    private readonly List<ExtensionRecord> _records;
    private DateTime _checked;
    /// <summary>One is added, or all are updated, at a time.</summary>
    private readonly SemaphoreSlim _one = new(1, 1);
    private readonly HashSet<string> _adding = [];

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

    /// <summary>What it came with, read once.</summary>
    public ExtensionManifest ManifestOf(ExtensionRecord record) => _manifests.TryGetValue(record.Id, out var known) ? known : _manifests[record.Id] = new(Folder(record.Id));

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
                    if (Directory.Exists(Folder(record.Id))) { ExtensionLayer.Renew(Folder(record.Id)); ExtensionLayer.Limit(Folder(record.Id), record, []); }
                    continue;
                }
                if (Directory.Exists(Folder(record.Id))) Directory.Delete(Folder(record.Id), true);
                Directory.Move(Next(record.Id), Folder(record.Id));
                Describe(record, new ExtensionManifest(Folder(record.Id)));
                ExtensionLayer.Limit(Folder(record.Id), record, []);
                Log.Write($"Extensions: {record.Name} is now {record.Version}");
            }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException or ExtensionException) { Log.Write($"Extensions: {record.Name} couldn’t be updated: {e.Message}"); }
        if (_records.Count > 0) Save();
    }

    private static void Describe(ExtensionRecord record, ExtensionManifest manifest) => (record.Name, record.Version, record.VersionName) = (manifest.Name, manifest.Version, manifest.VersionName);

    public ImageSource? Icon(ExtensionRecord record)
    {
        var key = record.Id + record.Version;
        if (_icons.TryGetValue(key, out var image)) return image;
        try
        {
            if (ManifestOf(record).Icon is { } icon) image = Picture(record, icon);
        }
        catch (Exception e) when (e is ExtensionException or UriFormatException or ArgumentException) { }
        return _icons[key] = image;
    }

    /// <summary>A picture of the extension's: a file of its own, or one it drew.</summary>
    public ImageSource? Picture(ExtensionRecord record, string from)
    {
        if (from.StartsWith("data:", StringComparison.Ordinal)) return from.IndexOf(',') is > 0 and var comma && from.Length < 2_000_000 ? Drawn(Convert.FromBase64String(from[(comma + 1)..])) : null;
        var folder = Path.GetFullPath(Folder(record.Id)) + Path.DirectorySeparatorChar;
        var file = Path.GetFullPath(folder + Uri.UnescapeDataString(from).TrimStart('/').Replace('/', '\\'));
        if (!file.StartsWith(folder, StringComparison.OrdinalIgnoreCase) || !File.Exists(file)) return null;
        return file.EndsWith(".svg", StringComparison.OrdinalIgnoreCase) ? new SvgImageSource(new Uri(file)) { RasterizePixelWidth = 48, RasterizePixelHeight = 48 } : new BitmapImage(new Uri(file)) { DecodePixelWidth = 48 };
    }

    private static BitmapImage Drawn(byte[] data)
    {
        var image = new BitmapImage { DecodePixelWidth = 48 };
        _ = image.SetSourceAsync(new MemoryStream(data).AsRandomAccessStream());
        return image;
    }

    // In the browser

    private static string Name(CoreWebView2 core) => core.Profile.ProfileName + (core.Profile.IsInPrivateModeEnabled ? " private" : "");

    /// <summary>Makes sure the page's profile has them, before its first page loads. One that takes long doesn't hold the page up.</summary>
    public Task Prepare(Page page)
    {
        if (page.Core is not { } core) return Task.CompletedTask;
        var name = Name(core);
        if (!_profiles.TryGetValue(name, out var task)) _profiles[name] = task = Load(core, name, page.Window);
        return task.IsCompleted ? task : Task.WhenAny(task, Task.Delay(4000));
    }

    /// <summary>The browser process went, and everything in it.</summary>
    public void Reset()
    {
        _profiles.Clear();
        foreach (var key in _backgrounds.Keys.ToList()) CloseBackground(key);
    }

    private async Task Load(CoreWebView2 core, string name, MainWindow window)
    {
        try
        {
            var loaded = (await core.Profile.GetBrowserExtensionsAsync()).ToDictionary(e => e.Id);
            foreach (var record in _records.ToList())
            {
                try
                {
                    var wanted = Runs(record, name);
                    if (!loaded.TryGetValue(record.Id, out var extension))
                    {
                        if (!wanted) continue;
                        extension = await core.Profile.AddBrowserExtensionAsync(Folder(record.Id));
                        Log.Write($"Extensions: {record.Name} {record.Version} added to {name} as {extension.Id}");
                    }
                    if (extension.IsEnabled != wanted) await extension.EnableAsync(wanted);
                    if (wanted) await OpenBackground(record, name, window); else CloseBackground((name, record.Id));
                }
                catch (Exception e) { Log.Write($"Extensions: {record.Name} didn’t load in {name}: {e.Message}"); }
            }
        }
        catch (Exception e) { Log.Write($"Extensions: {name}: {e.Message}"); }
    }

    /// <summary>One web view of every profile that's open: a profile can only be reached through one.</summary>
    private static List<Page> Open() => [.. App.Pages.Where(p => p is { Core: not null, IsInternal: false }).DistinctBy(p => Name(p.Core!))];

    private async Task LoadAll()
    {
        _profiles.Clear();
        foreach (var page in Open()) await (_profiles[Name(page.Core!)] = Load(page.Core!, Name(page.Core!), page.Window));
        App.ExtensionHost.Watch();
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
        // It was clicked twice.
        if (!_adding.Add(id)) return;
        window.Toast("arrow.down.to.line", "Getting the extension…");
        await _one.WaitAsync();
        try
        {
            if (source == ExtensionSource.Firefox) { await AddFromFirefox(id, window); return; }
            var data = await Fetch(ExtensionStores.Download(source, id, Chromium, IsArm));
            await Add(folder => ExtensionPackage.Signed(data, id).Unpack(folder), id, source, null, window);
        }
        catch (HttpRequestException e)
        {
            Log.Write($"Extensions: {id}: {e.Message}");
            window.Toast("exclamationmark.triangle", e.StatusCode is null ? "The store didn’t answer. Check your connection." : "The store doesn’t have this extension for Tuff");
        }
        catch (TaskCanceledException) { window.Toast("exclamationmark.triangle", "The store took too long to answer"); }
        catch (Exception e) { Failed(e, window); }
        finally { _one.Release(); _adding.Remove(id); }
    }

    /// <summary>Closing the window it's asked in is a no: nobody would ever answer.</summary>
    private static async Task<bool> Agreed(MainWindow window, Prompt prompt)
    {
        var closed = new TaskCompletionSource<bool>();
        void Closed(object sender, Microsoft.UI.Xaml.WindowEventArgs e) => closed.TrySetResult(false);
        window.Closed += Closed;
        try { return await await Task.WhenAny(window.Prompts.Present(prompt), closed.Task); }
        finally { window.Closed -= Closed; }
    }

    private static void Failed(Exception e, MainWindow window)
    {
        Log.Write($"Extensions: {e}");
        window.Toast("exclamationmark.triangle", e is ExtensionException or IOException or UnauthorizedAccessException ? e.Message : "Tuff can’t read this extension");
    }

    /// <summary>The ones from a Mac's backup that aren't here, from their stores.</summary>
    public async Task AddAgain(IEnumerable<ExtensionRecord> wanted, MainWindow window)
    {
        foreach (var record in wanted)
            if (record.Source == ExtensionSource.Firefox) { if (record.StoreId is { } name && FromStore(ExtensionSource.Firefox, name) is null) await AddFromStore(record.Source, name, window); }
            else if (record.Source != ExtensionSource.Unpacked && record.Id.Length == 32 && Find(record.Id) is null) await AddFromStore(record.Source, record.Id, window);
    }

    /// <summary>A file the user chose, or a folder with an extension they're making.</summary>
    public async Task AddLocal(string path, MainWindow window)
    {
        await _one.WaitAsync();
        try
        {
            var known = _records.FirstOrDefault(r => r.Source == ExtensionSource.Unpacked && string.Equals(r.Path, path, StringComparison.OrdinalIgnoreCase));
            ExtensionManifest Unpack(string folder)
            {
                if (Directory.Exists(path)) Copy(path, folder);
                else ExtensionPackage.Local(File.ReadAllBytes(path)).Unpack(folder);
                ExtensionLayer.Add(folder, new ExtensionManifest(folder).Key is null ? KeyFor(known) : null);
                return new ExtensionManifest(folder);
            }
            await Add(Unpack, null, ExtensionSource.Unpacked, path, window);
        }
        catch (Exception e) { Failed(e, window); }
        finally { _one.Release(); }
    }

    /// <summary>Chromium names an extension after its key. One that has none gets one, and keeps it.</summary>
    private static byte[] KeyFor(ExtensionRecord? known)
    {
        if (known is not null) return Convert.FromBase64String(new ExtensionManifest(Folder(known.Id)).Key!);
        using var rsa = RSA.Create(2048);
        return rsa.ExportSubjectPublicKeyInfo();
    }

    /// <summary>The one from a store's page.</summary>
    public ExtensionRecord? FromStore(ExtensionSource source, string id) => source == ExtensionSource.Firefox ? _records.FirstOrDefault(r => r.Source == source && string.Equals(r.StoreId, id, StringComparison.OrdinalIgnoreCase)) : Find(id);

    /// <summary>Firefox's store says what it has, with a hash of the file, over https.</summary>
    private async Task<(string Version, byte[] Data)?> FromFirefox(string name, string? newerThan)
    {
        var about = JsonNode.Parse(await _http.GetStringAsync($"https://addons.mozilla.org/api/v5/addons/addon/{Uri.EscapeDataString(name)}/"));
        var (version, file) = (about?["current_version"]?["version"]?.ToString() ?? "0", about?["current_version"]?["file"]);
        if (newerThan is not null && !ExtensionStores.IsNewer(version, newerThan)) return null;
        if (about?["type"]?.ToString() is "statictheme") throw new ExtensionException("This is a Firefox theme. Tuff’s colours are in Settings → Theme.");
        if (file?["url"]?.ToString() is not { } url || !url.StartsWith("https://addons.mozilla.org/", StringComparison.Ordinal)) throw new ExtensionException("The store doesn’t have this add-on for Tuff");
        var data = await Fetch(url);
        if (file["hash"]?.ToString() != "sha256:" + Convert.ToHexStringLower(SHA256.HashData(data))) throw new ExtensionException("What the store sent isn’t this extension, so it wasn’t added.");
        return (version, data);
    }

    private static ExtensionManifest UnpackFirefox(byte[] data, string folder, ExtensionRecord? known)
    {
        ExtensionPackage.Local(data).Unpack(folder);
        ExtensionLayer.Add(folder, KeyFor(known));
        return new ExtensionManifest(folder);
    }

    private async Task AddFromFirefox(string name, MainWindow window)
    {
        var known = FromStore(ExtensionSource.Firefox, name);
        if (await FromFirefox(name, null) is not { } got) return;
        await Add(folder => UnpackFirefox(got.Data, folder, known), null, ExtensionSource.Firefox, null, window, name);
    }

    private static void Copy(string from, string to)
    {
        Directory.CreateDirectory(to);
        foreach (var file in Directory.EnumerateFiles(from)) File.Copy(file, Path.Combine(to, Path.GetFileName(file)));
        foreach (var folder in Directory.EnumerateDirectories(from).Where(f => Path.GetFileName(f) is not (".git" or "node_modules" or "_metadata"))) Copy(folder, Path.Combine(to, Path.GetFileName(folder)));
    }

    private async Task Add(Func<string, ExtensionManifest> unpack, string? id, ExtensionSource source, string? path, MainWindow window, string? storeId = null)
    {
        var folder = Path.Combine(Root, "adding-" + Guid.NewGuid().ToString("N"));
        try
        {
            Directory.CreateDirectory(Root);
            var manifest = await Task.Run(() => unpack(folder));
            id ??= ExtensionPackage.IdOf(manifest.Key!);
            var record = Find(id);
            var permissions = manifest.Permissions();
            if (record is null || permissions.Any(p => record.Granted?.Contains(p.Text) != true))
            {
                if (!await Agreed(window, new Prompt
                {
                    Symbol = "puzzlepiece.extension", Title = $"Add “{manifest.Name}” to Tuff?", Items = [.. permissions], Confirm = "Add Extension",
                    Message = permissions.Count == 0 ? "It doesn’t ask for any special access." : "It will be able to:", Note = ExtensionConversion.Blocks(manifest) ? "It’s made to hold up what pages load, which it can’t do in Tuff. Some of it may not work." : source == ExtensionSource.Unpacked ? "It isn’t from a store, so nobody has checked it." : null,
                })) return;
            }
            if (record is null)
            {
                if (Directory.Exists(Folder(id))) await Task.Run(() => Directory.Delete(Folder(id), true));
                Directory.Move(folder, Folder(id));
                _records.Add(record = new ExtensionRecord { Id = id, Source = source, Path = path, StoreId = storeId });
                Describe(record, manifest);
                record.Granted = [.. permissions.Select(p => p.Text)];
                _manifests.Remove(id);
                ExtensionLayer.Limit(Folder(id), record, []);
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
                window.Toast("puzzlepiece.extension", await Swap(record) ? $"{record.Name} is up to date" : $"{record.Name} updates when Tuff next starts");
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

    public void ShortcutsChanged() => Save();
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
        _manifests.Remove(record.Id);
        _clicked.Remove(record.Id);
        foreach (var key in _backgrounds.Keys.Where(k => k.Id == record.Id).ToList()) CloseBackground(key);
        var bye = App.ExtensionHost.Removed(record.Id);
        foreach (var window in App.Windows) if (window.Panel.Record == record) window.Panel.Close();
        Save();
        // A profile that isn't open loses it when it next is: its files are gone.
        foreach (var core in Open().Select(p => p.Core!))
            try { if ((await core.Profile.GetBrowserExtensionsAsync()).FirstOrDefault(e => e.Id == record.Id) is { } extension) await extension.RemoveAsync(); }
            catch (Exception e) { Log.Write($"Extensions: removing {record.Name}: {e.Message}"); }
        foreach (var folder in new[] { Folder(record.Id), Next(record.Id) })
            try { if (Directory.Exists(folder)) await Task.Run(() => Directory.Delete(folder, true)); }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException) { Log.Write($"Extensions: {e.Message}"); }
        // Extensions may ask why.
        if (bye is not null) App.ActiveWindow?.Open(bye);
    }

    /// <summary>Fetches newer versions. One that asks for more than the user agreed to waits until they add it again.</summary>
    public async Task<int> Refresh(bool force = false, ExtensionRecord? only = null)
    {
        if (!force && (!App.Settings.Current.General.AutoUpdateExtensions || DateTime.UtcNow - _checked < s_refresh)) return 0;
        if (force) await _one.WaitAsync(); else if (!_one.Wait(0)) return 0;
        _checked = DateTime.UtcNow;
        var count = 0;
        try
        {
            foreach (var record in _records.Where(r => r.Source != ExtensionSource.Unpacked && (only is null || r == only)).ToList())
            {
                var folder = Path.Combine(Root, "adding-" + Guid.NewGuid().ToString("N"));
                try
                {
                    var now = HasUpdate(record) ? new ExtensionManifest(Next(record.Id)).Version : record.Version;
                    ExtensionManifest manifest;
                    if (record.Source == ExtensionSource.Firefox)
                    {
                        if (record.StoreId is null || await FromFirefox(record.StoreId, now) is not { } got) continue;
                        manifest = await Task.Run(() => UnpackFirefox(got.Data, folder, record));
                    }
                    else
                    {
                    if (ExtensionStores.Newer(await _http.GetStringAsync(ExtensionStores.Check(record, Chromium, IsArm)), now) is null) continue;
                    var data = await Fetch(ExtensionStores.Download(record.Source, record.Id, Chromium, IsArm));
                    manifest = await Task.Run(() => ExtensionPackage.Signed(data, record.Id).Unpack(folder));
                    }
                    if (!ExtensionStores.IsNewer(manifest.Version, now)) continue;
                    if (manifest.Permissions().FirstOrDefault(p => record.Granted?.Contains(p.Text) != true).Text is { } more)
                    {
                        Log.Write($"Extensions: {record.Name} {manifest.Version} also wants to: {more}");
                        continue;
                    }
                    if (Directory.Exists(Next(record.Id))) Directory.Delete(Next(record.Id), true);
                    Directory.Move(folder, Next(record.Id));
                    count++;
                    var isOn = (force || !IsInUse(record)) && await Swap(record);
                    Log.Write($"Extensions: {record.Name} {manifest.Version} is {(isOn ? "on" : "ready for the next start")}");
                }
                catch (Exception e) when (e is HttpRequestException or TaskCanceledException or IOException or UnauthorizedAccessException or ExtensionException or JsonException) { Log.Write($"Extensions: updating {record.Name}: {e.Message}"); }
                finally { try { if (Directory.Exists(folder)) Directory.Delete(folder, true); } catch (Exception e) when (e is IOException or UnauthorizedAccessException) { } }
            }
        }
        finally { _one.Release(); }
        if (count > 0) Changed?.Invoke();
        return count;
    }
}
