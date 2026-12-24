using System.Text.Json.Nodes;
using Microsoft.UI.Xaml;
using Tuff.Model;

namespace Tuff;

/// <summary>Writes the main window's tabs down as they change, brings them back, and keeps sync told of them.</summary>
public sealed class SessionKeeper
{
    private readonly Browser _browser;
    private readonly string _file = Path.Combine(Paths.Data, "session.json");
    private readonly DispatcherTimer _wait = new() { Interval = TimeSpan.FromSeconds(1) };
    private int _applied;
    private string _toldSync = "";
    private bool _restored;

    public SessionKeeper(Browser browser)
    {
        _browser = browser;
        _wait.Tick += (_, _) => { _wait.Stop(); Save(); };
        browser.Changed += Changed;
        browser.SelectionChanged += _ => Changed();
    }

    public void Restore()
    {
        if (JsonFile.Load(_file, ModelJson.Default.SessionSnapshot) is { } saved)
        {
            if (!App.Settings.Current.General.RestoreSession) foreach (var space in saved.Spaces) { space.Tabs.Clear(); space.TabItems?.RemoveAll(i => i.Folder is null && i.Tab?.HomeUrl is null); }
            Session.Restore(_browser, saved);
            Placement = saved.WindowPlacement;
        }
        _browser.EnsureSpace();
        _restored = true;
        TellSync();
    }

    /// <summary>Where the window was: "x,y,width,height" and " max" when it filled the screen.</summary>
    public static string? Placement { get; set; }

    private void Changed()
    {
        if (!_restored) return;
        _wait.Stop();
        _wait.Start();
    }

    public void Save()
    {
        if (!_restored) return;
        var session = Session.Take(_browser, App.Settings.Current.General.RestoreSession, keepClosed: !App.Settings.Current.Privacy.ClearHistoryOnQuit);
        session.WindowPlacement = Placement;
        JsonFile.Save(_file, session, ModelJson.Default.SessionSnapshot);
        TellSync();
    }

    public void TellSync()
    {
        if (!_restored) return;
        var sidebar = SyncBridge.Describe(_browser, _applied);
        var text = sidebar.ToJsonString();
        sidebar["changed"] = text != _toldSync;
        _toldSync = text;
        App.Core.Tell("sidebar.update", sidebar);
    }

    public void Apply(JsonObject plan)
    {
        _applied = SyncBridge.Apply(_browser, plan);
        Save();
    }

    /// <summary>Mozilla's sign-in page, in a tab with the ID sync knows it by.</summary>
    public void OpenSignIn(string url, string id)
    {
        SignInTab = _browser.NewTab(url);
        SignInId = id;
    }

    public static async void FinishSignIn(Browser browser, string url)
    {
        var (tab, id) = (SignInTab, SignInId);
        if (tab is null || (await App.Core.Try("sync.redirect", new() { ["url"] = url, ["tab"] = id }))?.GetValue<bool>() != true) return;
        SignInTab = null;
        browser.Close(tab, record: false);
        SettingsWindow.Open("sync");
    }

    public static Tab? SignInTab { get; private set; }
    public static string? SignInId { get; private set; }
}

/// <summary>Things done now and then while Tuff runs: letting idle pages go, archiving idle tabs.</summary>
public static class Housekeeping
{
    private static readonly DispatcherTimer s_clock = new() { Interval = TimeSpan.FromMinutes(1) };

    public static void Start()
    {
        s_clock.Tick += (_, _) => Tick(DateTimeOffset.UtcNow);
        s_clock.Start();
        _ = Devices.Refresh();
    }

    public static void Tick(DateTimeOffset now)
    {
        App.MainBrowser.ArchiveIdleTabs(now);
        _ = App.Extensions.Refresh();
        _ = Devices.Refresh();
        var minutes = App.Settings.Current.General.SleepAfterMinutes;
        if (minutes <= 0) return;
        foreach (var window in App.Windows)
        {
            var showing = window.Browser.VisibleTabs;
            foreach (var tab in window.Browser.AllTabs.ToList())
                if (tab.Page is Page page && !showing.Contains(tab) && !tab.IsPlaying && !tab.IsLoading && !page.IsInternal && !tab.IsFloating && !App.Sites.Allows(tab.Url, "neverSleep") && now - tab.LastActive > TimeSpan.FromMinutes(minutes))
                    window.Sleep(tab);
        }
    }
}
