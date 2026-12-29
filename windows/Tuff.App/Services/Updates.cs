using System.Text.Json.Nodes;
using Microsoft.UI.Xaml;
using Tuff.Model;
using Velopack;
using Velopack.Sources;

namespace Tuff;

public enum UpdatePhase { Idle, Checking, UpToDate, Available, Downloading, Ready, Installing, Failed }

/// <summary>Finds, fetches and installs new versions from this repo's releases, through Velopack. It behaves as the Mac's Flint does:
/// a check a day, one window that says what there is, and nothing installed without the user's word.</summary>
public sealed class Updates
{
    /// <summary>The name the installer gives the app's folder. Not "Tuff": that's where the user's data is, and uninstalling deletes this one.</summary>
    public const string Package = "TuffBrowser";
    public const string Repository = "https://github.com/beckettclarke/TuffBrowser";

    private static readonly TimeSpan s_interval = TimeSpan.FromDays(1);
    private readonly string _file = Path.Combine(Paths.Data, "updates.json");
    private readonly JsonObject _kept;
    private readonly DispatcherTimer _clock = new() { Interval = TimeSpan.FromMinutes(30) };
    private UpdateManager? _manager;
    private UpdateInfo? _found;
    private CancellationTokenSource? _work;
    private bool _onQuit;

    public UpdatePhase Phase { get; private set; }
    public string Title { get; private set; } = "";
    public string Message { get; private set; } = "";
    /// <summary>Of the download, 0 to 100.</summary>
    public int Progress { get; private set; }
    public VelopackAsset? Release => _found?.TargetFullRelease;
    public event Action? Changed;

    public Updates() => _kept = Read();

    private JsonObject Read()
    {
        try { return JsonNode.Parse(File.ReadAllText(_file)) as JsonObject ?? []; }
        catch (Exception e) when (e is IOException or System.Text.Json.JsonException or UnauthorizedAccessException) { return []; }
    }

    private T? Kept<T>(string key) => _kept[key] is JsonValue value && value.TryGetValue<T>(out var v) ? v : default;
    private void Keep(string key, JsonNode? value) { _kept[key] = value; JsonFile.SaveText(_file, _kept.ToJsonString()); }

    public static string Version { get; } = (typeof(App).Assembly.GetCustomAttributes(typeof(System.Reflection.AssemblyInformationalVersionAttribute), false)
        .OfType<System.Reflection.AssemblyInformationalVersionAttribute>().FirstOrDefault()?.InformationalVersion ?? "0.0.0").Split('+')[0];

    public bool IsAutomatic { get => !_kept.ContainsKey("automatic") || Kept<bool>("automatic"); set { Keep("automatic", value); Changed?.Invoke(); } }

    /// <summary>Until the user picks one, the channel this build belongs to.</summary>
    public bool IsNightly
    {
        get => _kept.ContainsKey("nightly") ? Kept<bool>("nightly") : Version.Contains("nightly");
        set
        {
            if (value == IsNightly) return;
            Keep("nightly", value);
            Keep("lastCheck", null);
            _manager = null;
            if (_clock.IsEnabled) CheckIfDue();
            Changed?.Invoke();
        }
    }

    public DateTimeOffset? LastCheck => Kept<long>("lastCheck") is > 0 and var at ? DateTimeOffset.FromUnixTimeSeconds(at) : null;

    /// <summary>One feed for each kind of processor. Nightly builds are GitHub's prereleases on the same ones.</summary>
    private static string Channel => System.Runtime.InteropServices.RuntimeInformation.ProcessArchitecture == System.Runtime.InteropServices.Architecture.Arm64 ? "win-arm64" : "win-x64";

    private UpdateManager Manager
    {
        get
        {
            if (_manager is not null) return _manager;
            // Another place to look, for trying the updater without publishing anything.
            var feed = Environment.GetEnvironmentVariable("TUFF_UPDATE_FEED");
            IUpdateSource source = feed is { Length: > 0 } ? feed.StartsWith("http") ? new SimpleWebSource(feed) : new SimpleFileSource(new DirectoryInfo(feed)) : new GithubSource(Repository, null, IsNightly);
            return _manager = new UpdateManager(source, new UpdateOptions { ExplicitChannel = Channel });
        }
    }

    /// <summary>False for a build that wasn't installed: nothing to replace.</summary>
    public bool IsInstalled { get { try { return Manager.IsInstalled; } catch (Exception e) { Log.Write($"Updates: {e.Message}"); return false; } } }

    /// <summary>Checks shortly after launch, then daily.</summary>
    public void Start()
    {
        if (!IsInstalled) return;
        _clock.Tick += (_, _) => CheckIfDue();
        _clock.Start();
        _ = Soon();
        async Task Soon() { await Task.Delay(3000); CheckIfDue(); }
    }

    private void CheckIfDue()
    {
        if (!IsAutomatic || Phase != UpdatePhase.Idle || _onQuit || LastCheck is { } last && DateTimeOffset.UtcNow - last < s_interval) return;
        _ = Check(asked: false);
    }

    /// <summary>What "Check for Updates…" does: always ends with a window that says something.</summary>
    public void CheckNow()
    {
        if (Phase is UpdatePhase.Idle or UpdatePhase.UpToDate or UpdatePhase.Failed)
        {
            if (_onQuit) Set(UpdatePhase.Ready); else _ = Check(asked: true);
        }
        UpdateWindow.Open();
    }

    private void Set(UpdatePhase phase, string title = "", string message = "")
    {
        (Phase, Title, Message) = (phase, title, message);
        Changed?.Invoke();
    }

    private async Task Check(bool asked)
    {
        if (!IsInstalled)
        {
            Set(UpdatePhase.Failed, "This Copy Can’t Update Itself", "It wasn’t installed with Tuff’s installer.");
            return;
        }
        Set(UpdatePhase.Checking);
        try
        {
            var found = await Manager.CheckForUpdatesAsync();
            Keep("lastCheck", DateTimeOffset.UtcNow.ToUnixTimeSeconds());
            if (Phase != UpdatePhase.Checking) return;
            _found = found;
            if (found is not null && (asked || found.TargetFullRelease.Version.ToString() != Kept<string>("skipped")))
            {
                Set(UpdatePhase.Available);
                UpdateWindow.Open(activate: asked);
            }
            else Set(asked ? UpdatePhase.UpToDate : UpdatePhase.Idle);
        }
        catch (Exception e)
        {
            Log.Write($"Updates: {e.Message}");
            if (Phase != UpdatePhase.Checking) return;
            if (asked) Set(UpdatePhase.Failed, "Couldn’t Check for Updates", e.Message); else Set(UpdatePhase.Idle);
        }
    }

    public async void Download()
    {
        if (_found is not { } found) return;
        var work = _work = new CancellationTokenSource();
        Progress = 0;
        Set(UpdatePhase.Downloading);
        try
        {
            await Manager.DownloadUpdatesAsync(found, percent => App.OnUi(() => { if (_work == work) { Progress = percent; Changed?.Invoke(); } }), work.Token);
            if (_work == work) Set(UpdatePhase.Ready);
        }
        catch (OperationCanceledException) { }
        catch (Exception e)
        {
            Log.Write($"Updates: {e}");
            if (_work == work) Set(UpdatePhase.Failed, "Update Failed", e.Message);
        }
    }

    public void CancelDownload()
    {
        _work?.Cancel();
        _work = null;
        Set(UpdatePhase.Available);
    }

    public void Skip()
    {
        if (Release is { } release) Keep("skipped", release.Version.ToString());
        UpdateWindow.Close();
    }

    public async void RestartNow()
    {
        if (Phase != UpdatePhase.Ready || Release is not { } release || (App.ActiveWindow ?? App.Windows.FirstOrDefault()) is not { } window) return;
        // It may ask about downloads and unsaved changes first, over its page.
        window.BringForward();
        await window.AskToClose("to install an update", quit: true, ready: () =>
        {
            Set(UpdatePhase.Installing);
            try
            {
                Manager.WaitExitThenApplyUpdates(release, silent: false, restart: true);
                _onQuit = false;
                return true;
            }
            catch (Exception e) { Log.Write($"Updates: {e}"); Set(UpdatePhase.Failed, "Update Failed", e.Message); return false; }
        });
    }

    public void InstallLater() { _onQuit = true; UpdateWindow.Close(); }

    public void WindowClosed()
    {
        switch (Phase)
        {
            case UpdatePhase.Checking or UpdatePhase.Downloading: _work?.Cancel(); _work = null; break;
            case UpdatePhase.Ready: _onQuit = true; break;
            case UpdatePhase.Installing: return;
        }
        Set(UpdatePhase.Idle);
    }

    /// <summary>Tuff is leaving: what was put off goes in now.</summary>
    public void Quitting()
    {
        if (!_onQuit || Release is not { } release) return;
        try { Manager.WaitExitThenApplyUpdates(release, silent: true, restart: false); }
        catch (Exception e) { Log.Write($"Updates: {e.Message}"); }
    }

    /// <summary>In words, for Settings → About.</summary>
    public string Status => Phase switch
    {
        UpdatePhase.Checking => "Checking…",
        UpdatePhase.UpToDate => "Tuff is up to date.",
        UpdatePhase.Available => $"Version {Release?.Version} is available.",
        UpdatePhase.Downloading => $"Downloading version {Release?.Version}…",
        UpdatePhase.Ready => $"Version {Release?.Version} will install when Tuff restarts.",
        UpdatePhase.Installing => $"Installing version {Release?.Version}…",
        UpdatePhase.Failed => Title,
        _ when _onQuit => $"Version {Release?.Version} will install when Tuff restarts.",
        _ when !IsInstalled => "This copy wasn’t installed with Tuff’s installer, so it can’t update itself.",
        _ => LastCheck is { } at ? $"Last checked {SettingsWindow.Ago(at)}." : "Not checked yet.",
    };
}
