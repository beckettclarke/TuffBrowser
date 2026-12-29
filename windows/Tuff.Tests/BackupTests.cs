using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using Tuff.Model;

namespace Tuff.Tests;

public sealed class BackupTests : IDisposable
{
    private readonly string _root = Directory.CreateTempSubdirectory("tuff-backup").FullName;
    public void Dispose() => Directory.Delete(_root, true);

    private void Put(string path, string text) { path = Path.Combine(_root, path); Directory.CreateDirectory(Path.GetDirectoryName(path)!); File.WriteAllText(path, text); }
    private string Got(string path) => File.ReadAllText(Path.Combine(_root, path));
    private bool Has(string path) => Path.Exists(Path.Combine(_root, path));

    [Theory]
    [InlineData("relaxed", AnimationSpeed.Relaxed)]
    [InlineData("snappy", AnimationSpeed.Snappy)]
    [InlineData("slow", AnimationSpeed.Relaxed)]
    [InlineData("fast", AnimationSpeed.Snappy)]
    public void TheMacsAnimationSpeedsMeanTheSameHere(string name, AnimationSpeed speed)
    {
        var store = new SettingsStore(_root);
        store.Update(s => { s.Theme.Grain = 0.9; s.WindowsShortcuts["x"] = "Ctrl+Y"; });
        Assert.True(store.Import($$"""{"theme":{"cardRadius":3},"general":{"animationSpeed":"{{name}}"},"shortcuts":{"a":1},"somethingNew":7}"""));
        Assert.Equal(speed, store.Current.General.AnimationSpeed);
        // What the file doesn't say stays; what only a Mac knows goes back with the next export.
        Assert.Equal((3, 0.9, "Ctrl+Y"), (store.Current.Theme.CardRadius, store.Current.Theme.Grain, store.Current.WindowsShortcuts["x"]));
        Assert.Contains("\"somethingNew\":7", store.Export());
        Assert.False(store.Import("[]"));
        Assert.False(store.Import("{}"));
    }

    [Fact]
    public void APasswordSealsABackup()
    {
        var zip = "PK something"u8.ToArray();
        var data = BackupCrypto.Seal(zip, "hünter2");
        Assert.True(BackupCrypto.IsProtected(data));
        Assert.Equal(zip, BackupCrypto.Open(data, "hünter2"));
        Assert.True(Assert.Throws<BackupException>(() => BackupCrypto.Open(data, "hunter2")).IsWrongPassword);
        Assert.False(Assert.Throws<BackupException>(() => BackupCrypto.Open(data[..20], "x")).IsWrongPassword);
    }

    private byte[] Backup(string manifest = """{"format":1,"appVersion":"1","created":"2026-01-02T03:04:05Z","items":["spaces","downloads","later"],"summaries":{},"profiles":[]}""", string? extra = null)
    {
        using var stream = new MemoryStream();
        using (var zip = new System.IO.Compression.ZipArchive(stream, System.IO.Compression.ZipArchiveMode.Create, true))
            foreach (var (name, text) in new[] { ("manifest.json", manifest), ("files/session.json", "{}"), (extra ?? "files/", "") }) { using var writer = new StreamWriter(zip.CreateEntry(name).Open()); writer.Write(text); }
        return stream.ToArray();
    }

    [Fact]
    public void ABackupOpensUnlessItReachesOutsideItself()
    {
        var opened = OpenedBackup.Open(Backup(), null);
        Assert.Equal([BackupItem.Spaces], opened.Manifest.Holds);
        Assert.Equal(2026, opened.Manifest.Date!.Value.Year);
        Assert.True(File.Exists(opened.File("files/session.json")));
        opened.Discard();
        foreach (var bad in new[] { "../out.txt", "files/../../out.txt", "/out.txt", "C:/out.txt", "a\\..\\..\\b" }) Assert.Throws<BackupException>(() => OpenedBackup.Open(Backup(extra: bad), null));
        Assert.Throws<BackupException>(() => OpenedBackup.Open("not a zip"u8.ToArray(), null));
        Assert.Contains("newer", Assert.Throws<BackupException>(() => OpenedBackup.Open(Backup("""{"format":2}"""), null)).Message);
    }

    [Fact]
    public void ASessionWithoutTabsKeepsWhatWasPinned()
    {
        var session = """
        {"closedWindows":[1],"spaces":[{"selected":"A","split":{},"archivedTabs":[1],"pinned":[{"url":"https://a.example/deep","homeURL":"https://a.example/","title":"Deep","sessionState":"x","backForward":{"index":0,"pages":[]}}],
         "tabs":[{"url":"https://open.example/"}],"tabItems":[{"tab":{"url":"https://open.example/"}},{"folder":{"name":"F","items":[{"tab":{"url":"https://p.example/2","homeURL":"https://p.example/"}},{"tab":{"url":"https://o.example/"}}],"tabs":[]}}]}]}
        """;
        var space = JsonNode.Parse(BackupSession.Filter(Encoding.UTF8.GetBytes(session), false, false))!["spaces"]![0]!;
        Assert.Equal("https://a.example/", space["pinned"]![0]!["url"]!.GetValue<string>());
        Assert.Null(space["pinned"]![0]!["sessionState"]);
        Assert.Null(space["pinned"]![0]!["backForward"]);
        Assert.Null(space["selected"]);
        Assert.Equal("https://p.example/", Assert.Single(space["tabs"]!.AsArray())!["url"]!.GetValue<string>());
        Assert.Single(Assert.Single(space["tabItems"]!.AsArray())!["folder"]!["items"]!.AsArray());
        var kept = JsonNode.Parse(BackupSession.Filter(Encoding.UTF8.GetBytes(session), true, false))!;
        Assert.Null(kept["closedWindows"]);
        Assert.Equal(2, kept["spaces"]![0]!["tabItems"]!.AsArray().Count);
        Assert.Equal("A", kept["spaces"]![0]!["selected"]!.GetValue<string>());
    }

    [Fact]
    public void ProfilesWithOneNameInCommonGoTogether()
    {
        BackupProfile here = new(Guid.NewGuid(), "Personal"), there = new(Guid.NewGuid(), "personal"), work = new(Guid.NewGuid(), "Work");
        var manifest = new BackupManifest { Profiles = [there, work] };
        HashSet<BackupItem> items = [BackupItem.Bookmarks];
        var mapping = ProfileMapping.For(manifest, items, [here], new Dictionary<Guid, Guid>())!;
        Assert.False(mapping.IsComplete);
        Assert.Equal(here.Id, mapping.Map[there.Id]);
        Assert.True(ProfileMapping.For(manifest, items, [here], new Dictionary<Guid, Guid> { [work.Id] = here.Id })!.IsComplete);
        items.Add(BackupItem.Spaces);
        mapping = ProfileMapping.For(manifest, items, [here], new Dictionary<Guid, Guid>())!;
        Assert.True(mapping.KeepsLocal);
        Assert.Equal([BackupItem.History, BackupItem.Passwords], mapping.Items);
        Assert.Null(ProfileMapping.For(manifest, new HashSet<BackupItem> { BackupItem.Settings }, [here], new Dictionary<Guid, Guid>()));
    }

    private void Stage(bool started = false, params string[] completed)
    {
        Put("a.json", "old a"); Put("b.json", "old b"); Put("Folder/one", "old one");
        Put("PendingRestore/files/a.json", "new a"); Put("PendingRestore/files/Folder/one", "new one");
        Put("PendingRestore/plan.json", JsonSerializer.Serialize(new RestorePlan { Items = ["bookmarks"], Replace = ["a.json", "b.json", "Folder"], Present = ["a.json", "Folder"], Started = started, Completed = [.. completed] }, BackupJson.Default.RestorePlan));
    }

    [Fact]
    public void ARestoreReplacesFilesAndKeepsTheOldOnes()
    {
        Stage();
        Assert.Equal([BackupItem.Bookmarks], RestoreFiles.Apply(_root));
        Assert.Equal(("new a", "new one"), (Got("a.json"), Got("Folder/one")));
        Assert.False(Has("b.json"));
        Assert.Equal(("old a", "old b", "old one"), (Got("Before Restore/a.json"), Got("Before Restore/b.json"), Got("Before Restore/Folder/one")));
        Assert.False(Has("PendingRestore"));
        Assert.Empty(RestoreFiles.Apply(_root));
    }

    [Fact]
    public void ARestoreGoesOnWhereItStopped()
    {
        Stage(started: true);
        // a.json was put in place just before Tuff died, but not noted.
        Put("Before Restore/a.json", "old a"); File.Delete(Path.Combine(_root, "a.json")); File.Move(Path.Combine(_root, "PendingRestore/files/a.json"), Path.Combine(_root, "a.json"));
        RestoreFiles.Apply(_root);
        Assert.Equal(("new a", "new one", "old a"), (Got("a.json"), Got("Folder/one"), Got("Before Restore/a.json")));
    }

    [Fact]
    public void ACancelledRestorePutsEverythingBack()
    {
        Stage(started: true);
        Put("Before Restore/a.json", "old a"); File.Delete(Path.Combine(_root, "a.json")); File.Move(Path.Combine(_root, "PendingRestore/files/a.json"), Path.Combine(_root, "a.json"));
        Directory.Delete(Path.Combine(_root, "PendingRestore/files/Folder"), true);
        Assert.Throws<BackupException>(() => { Directory.Delete(Path.Combine(_root, "Folder"), true); RestoreFiles.Apply(_root); });
        RestoreFiles.Cancel(_root);
        Assert.Equal(("old a", "old b"), (Got("a.json"), Got("b.json")));
        Assert.False(Has("PendingRestore"));
    }

    [Fact]
    public void SiteAnswersGoToAMacAndBack()
    {
        var site = new SiteOptions { Zoom = 1.25 };
        foreach (var (key, value) in new[] { ("camera", "allow"), ("geolocation", "block"), ("popups", "allow"), ("app:zoommtg", "allow"), ("autoplay", "never") }) site.Permissions[key] = value;
        var files = MacSites.Write(new Dictionary<string, SiteOptions> { ["https://meet.example"] = site });
        Assert.Contains("\"kind\":\"location\"", files["files/site-permissions.json"].ToJsonString());
        Assert.Contains("\"popups\":true", files["files/site-settings.json"].ToJsonString());
        var back = Assert.Single(MacSites.Read(files.GetValueOrDefault));
        Assert.Equal("https://meet.example", back.Key);
        Assert.Equal(1.25, back.Value.Zoom);
        Assert.Equal(site.Permissions.OrderBy(p => p.Key), back.Value.Permissions.OrderBy(p => p.Key));
    }

    [Fact]
    public void AutomaticCopiesAreKeptToSeven()
    {
        var now = DateTimeOffset.UtcNow;
        for (var day = 0; day < 9; day++) Put(AutomaticBackupFiles.Name(now.AddDays(-day)), "x");
        Put("Tuff Auto mine.tuffbackup", "the user's own");
        AutomaticBackupFiles.Prune(_root);
        Assert.Equal(7, AutomaticBackupFiles.Copies(_root).Length);
        Assert.Equal(now.ToUnixTimeSeconds(), AutomaticBackupFiles.Copies(_root)[0].At.ToUnixTimeSeconds());
        Assert.True(Has("Tuff Auto mine.tuffbackup"));
        Assert.True(BackupFrequency.Daily.IsDue(now.AddHours(-25), now));
        Assert.False(BackupFrequency.Weekly.IsDue(now.AddHours(-25), now));
        Assert.False(BackupFrequency.Off.IsDue(null, now));
    }
}
