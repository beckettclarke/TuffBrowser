using System.Text.Json.Nodes;
using Microsoft.UI.Xaml;
using Tuff.Model;

namespace Tuff;

/// <summary>Writes the main window's tabs down as they change, brings them back, and keeps sync told of them.</summary>
public sealed class SessionKeeper
{
    private readonly Browser _browser;
    private readonly string _file = Path.Combine(Paths.Data, "session.json");
    /// <summary>The session as it was when it last read fine, for when that file is damaged.</summary>
    private readonly string _copy = Path.Combine(Paths.Data, "session-backup.json");
    private readonly DispatcherTimer _wait = new() { Interval = TimeSpan.FromSeconds(1) };
    private int _applied;
    private string _toldSync = "";
    private bool _restored;

    public SessionKeeper(Browser browser)
    {
        _browser = browser;
        _wait.Tick += (_, _) => { _wait.Stop(); Save(); };
        Watch(browser);
    }

    // The other windows

    private readonly List<SessionSnapshot> _closed = [], _leaving = [];
    private const int ClosedLimit = 10;

    /// <summary>Another window's tabs are kept too, with the main one's.</summary>
    public void Watch(Browser browser)
    {
        browser.Changed += Changed;
        browser.SelectionChanged += _ => Changed();
    }

    private static SessionSnapshot Take(Browser browser) => Session.Take(browser, keepOpenTabs: true, keepHistory: !App.Settings.Current.Privacy.ClearHistoryOnQuit);

    /// <summary>A window is closing. The last one, and all of them when Tuff quits, open again next time; one that's closed while others stay can be
    /// reopened from the History menu.</summary>
    public void WindowClosing(Browser browser, bool isQuitting)
    {
        if (browser.IsPrivate || browser == _browser || Take(browser) is not { HasPages: true } saved) return;
        if (isQuitting) { _leaving.Add(saved); return; }
        _closed.Insert(0, saved);
        if (_closed.Count > ClosedLimit) _closed.RemoveAt(_closed.Count - 1);
        Changed();
    }

    public IReadOnlyList<SessionSnapshot> ClosedWindows => _closed;

    public Browser Reopen(SessionSnapshot saved)
    {
        _closed.Remove(saved);
        var browser = new Browser(() => App.Settings.Current);
        Session.Restore(browser, saved);
        browser.Adopt(_browser.Profiles);
        return browser;
    }

    /// <summary>The windows that were open beside the main one when Tuff quit, until they're open again.</summary>
    public List<SessionSnapshot> Others { get; private set; } = [];

    /// <summary>Tuff closed while a web app stayed open, and opens again.</summary>
    public void Return() { Others.AddRange(_leaving); _leaving.Clear(); }

    /// <summary>A profile was deleted, and its spaces went to another, or its history was cleared.</summary>
    public void Forget(Guid profile, Guid? spacesTo)
    {
        for (var i = _closed.Count - 1; i >= 0; i--) if (_closed[i].Without(profile, spacesTo) is { } left) _closed[i] = left; else _closed.RemoveAt(i);
        // The copy from when Tuff started still has it all.
        Save();
        Copy();
    }

    private void Copy()
    {
        try { if (File.Exists(_file)) File.Copy(_file, _copy, overwrite: true); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { Log.Write($"The session’s copy: {e.Message}"); }
    }

    /// <summary>Nothing was kept from before.</summary>
    public bool IsFresh { get; private set; }

    /// <summary>Why no tab was opened by itself, for the user.</summary>
    public string? Recovery { get; private set; }
    /// <summary>The last starts didn't end well. Extensions and sync wait for one that does.</summary>
    public bool IsPaused { get; private set; }

    public void Restore(StartupRecovery? startup = null)
    {
        IsFresh = !File.Exists(_file);
        IsPaused = startup?.ShouldRecover == true;
        if (startup?.BypassesSession == true)
        {
            Recovery = "Tuff couldn’t start with your session. Changes to tabs and spaces in this temporary window won’t be saved.";
            _browser.EnsureSpace();
            return;
        }
        if (IsPaused) Recovery = "Tuff paused startup after an interrupted launch or restore. Select a tab to load it.";
        var saved = JsonFile.Load(_file, ModelJson.Default.SessionSnapshot);
        if (saved is { Spaces.Count: > 0 }) { if (!IsPaused) Copy(); }
        else if (!IsFresh && JsonFile.Load(_copy, ModelJson.Default.SessionSnapshot) is { Spaces.Count: > 0 } copy) (saved, Recovery) = (copy, "Tuff recovered an earlier copy of your session. Select a tab to load it.");
        if (saved is not null)
        {
            // A backup brings its open tabs with it, whatever the setting says.
            if (App.Settings.Current.General.RestoreSession || Backups.HasRestored(BackupItem.Tabs)) Others = saved.Windows ?? []; else saved = saved.WithoutOpenTabs();
            Session.Restore(_browser, saved);
            _closed.AddRange(saved.ClosedWindows ?? []);
        }
        _browser.EnsureSpace();
        if (Recovery is not null) foreach (var space in _browser.Spaces) space.SelectedId = null;
        _restored = true;
        TellSync();
    }

    private void Changed()
    {
        if (!_restored) return;
        _wait.Stop();
        _wait.Start();
    }

    public void Save()
    {
        if (!_restored) return;
        var session = Session.Take(_browser, App.Settings.Current.General.RestoreSession, keepHistory: !App.Settings.Current.Privacy.ClearHistoryOnQuit);
        if (App.Settings.Current.General.RestoreSession) session.Windows = [.. Others, .. _leaving, .. App.BrowserWindows.Select(w => w.Browser).Where(b => b != _browser && !b.IsPrivate).Select(Take).Where(s => s.HasPages)];
        if (!App.Settings.Current.Privacy.ClearHistoryOnQuit) session.ClosedWindows = _closed;
        JsonFile.Save(_file, session, ModelJson.Default.SessionSnapshot);
        JumpList.Update(_browser);
        TellSync();
    }

    public void Quitting()
    {
        Save();
        // Nor may the copy say where the user has been.
        if (App.Settings.Current.Privacy.ClearHistoryOnQuit) Copy();
    }

    public void TellSync()
    {
        if (!_restored || IsPaused) return;
        var sidebar = SyncBridge.Describe(_browser, _applied);
        var text = sidebar.ToJsonString();
        sidebar["changed"] = text != _toldSync;
        _toldSync = text;
        App.Core.Tell("sidebar.update", sidebar);
    }

    public void Apply(JsonObject plan)
    {
        if (!_restored || IsPaused) return;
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
        browser.Close(tab, record: false, CloseReason.Unattended);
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
        s_clock.Tick += async (_, _) => await Tick(DateTimeOffset.UtcNow);
        s_clock.Start();
        _ = Devices.Refresh();
    }

    private static bool s_isTicking;

    public static async Task Tick(DateTimeOffset now)
    {
        // Asking pages what's typed in them can take a while.
        if (s_isTicking) return;
        s_isTicking = true;
        try
        {
            App.Blocker.TryAgain();
            _ = App.Extensions.Refresh();
            _ = Devices.Refresh();
            _ = SessionCookies.Save();
            foreach (var browser in App.BrowserWindows.Select(w => w.Browser).Where(b => !b.IsPrivate).Append(App.MainBrowser).Distinct().ToList())
            {
                List<Tab> untouched = [];
                foreach (var tab in browser.TabsToArchive(now)) if (await Typed(tab) == Page.Typed.Nothing) untouched.Add(tab);
                // Something may have started in one, or the user gone to it, while they were asked.
                var still = browser.TabsToArchive(now);
                browser.Archive([.. untouched.Where(still.Contains)], now, App.MainBrowser);
            }
            foreach (var window in App.Windows.ToList())
                foreach (var tab in window.Browser.TabsToUnload(now))
                {
                    if (tab.Page is not Page { IsInternal: false } page || App.Sites.Allows(tab.Url, "neverSleep", window.Browser.IsPrivate)) continue;
                    var typed = await Typed(tab);
                    if (typed == Page.Typed.Fields || typed == Page.Typed.Editor && !window.Browser.IsLongIdle(tab, now)) continue;
                    if (tab.Page == page && window.Browser.TabsToUnload(now).Contains(tab)) window.Sleep(tab);
                }
        }
        finally { s_isTicking = false; }
    }

    private static async Task<Page.Typed> Typed(Tab tab) => tab.Page is Page page ? await page.LookForTyped() : Page.Typed.Nothing;

    /// <summary>Unloads every tab out of sight that has nothing in it to lose.</summary>
    public static async Task SleepAll()
    {
        foreach (var window in App.Windows.ToList())
            foreach (var tab in Idle(window))
                if (await Typed(tab) == Page.Typed.Nothing && Idle(window).Contains(tab)) window.Sleep(tab);
    }

    /// <summary>The tabs out of sight whose pages are doing nothing that unloading them would cut short.</summary>
    public static List<Tab> Idle(MainWindow window)
    {
        var showing = window.Browser.VisibleTabs;
        return [.. window.Browser.AllTabs.Where(tab => tab.Page is Page page && !showing.Contains(tab) && !tab.IsBusy && page.Viewer.Unsaved is null)];
    }
}
