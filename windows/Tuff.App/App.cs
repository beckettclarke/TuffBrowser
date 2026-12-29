using System.Text.Json.Nodes;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Markup;
using Microsoft.UI.Xaml.XamlTypeInfo;
using Tuff.Model;

namespace Tuff;

/// <summary>What the windows share: settings, tuff-core, the browser engine, downloads. All of the interface is made in C#, so the
/// app stands in for the type information XAML files would have made.</summary>
public sealed partial class App : Application, IXamlMetadataProvider
{
    // Not before it's asked for: WinUI isn't running yet when the app object is made.
    private XamlControlsXamlMetaDataProvider? _controls;
    private XamlControlsXamlMetaDataProvider _types => _controls ??= new();
    public IXamlType GetXamlType(Type type) => _types.GetXamlType(type);
    public IXamlType GetXamlType(string fullName) => _types.GetXamlType(fullName);
    public XmlnsDefinition[] GetXmlnsDefinitions() => _types.GetXmlnsDefinitions();

    public static SettingsStore Settings { get; } = new(Paths.Data);
    public static CoreClient Core { get; private set; } = null!;
    public static Engine Engine { get; } = new();
    public static Blocker Blocker { get; } = new();
    public static Shield Shield { get; } = new();
    public static Extensions Extensions { get; } = new();
    public static ExtensionHost ExtensionHost { get; } = new();
    public static Sites Sites { get; } = new();
    public static SiteMods SiteMods { get; } = new();
    public static LinkRoutes LinkRoutes { get; } = new();
    public static Downloads Downloads { get; private set; } = null!;
    public static Updates Updates { get; } = new();
    public static AutomaticBackups AutomaticBackups { get; } = new();
    public static Shortcuts Shortcuts { get; private set; } = new(Settings.Current.WindowsShortcuts);
    public static LinkCleaner Cleaner { get; } = new();
    public static SecureLinks SecureLinks { get; } = new();
    /// <summary>Sites whose bad certificate the user let through, until Tuff quits.</summary>
    public static HashSet<string> TrustedHosts { get; } = [];

    public static List<MainWindow> Windows { get; } = [];
    /// <summary>The ones with tabs: not web apps'.</summary>
    public static IEnumerable<MainWindow> BrowserWindows => Windows.Where(w => w.WebApp is null);
    public static MainWindow? ActiveWindow { get; set; }
    /// <summary>The tabs and spaces that are kept: the main window's, whether or not it's open.</summary>
    public static Browser MainBrowser { get; private set; } = null!;
    public static IEnumerable<Page> Pages => Windows.SelectMany(w => w.Browser.AllTabs.Select(t => t.Page).Append(w.Peeked)).OfType<Page>();

    private static DispatcherQueue s_queue = null!;
    private static SessionKeeper s_session = null!;
    private static readonly StartupRecovery s_startup = new(Paths.Data);
    /// <summary>The last starts didn't end well, so extensions and sync wait for one that does.</summary>
    public static bool IsPaused => s_session?.IsPaused == true;

    public static void OnUi(Action action) => s_queue.TryEnqueue(() => Do(action));
    /// <summary>After everything that's waiting to be drawn.</summary>
    public static void WhenIdle(Action action) => s_queue.TryEnqueue(DispatcherQueuePriority.Low, () => Do(action));

    private static bool s_isQuitting;
    /// <summary>What was still waiting when Tuff quits has nothing left to work on, and a mistake then would end it as a crash.</summary>
    private static void Do(Action action)
    {
        if (s_isQuitting) return;
        try { action(); }
        catch (Exception e) { Log.Write($"Unhandled: {e}"); }
    }

    protected override void OnLaunched(Microsoft.UI.Xaml.LaunchActivatedEventArgs args)
    {
        // A mistake somewhere shouldn't take the user's tabs with it, but one while starting leaves nothing to go on with.
        UnhandledException += (_, e) => { Log.Write($"Unhandled: {e.Exception}"); e.Handled = true; };
        try { Launch(); }
        catch (Exception e)
        {
            Log.Write($"Tuff couldn’t start: {e}");
            Environment.Exit(1);
        }
    }

    private void Launch()
    {
        Log.Write($"Tuff {typeof(App).Assembly.GetName().Version?.ToString(3)} on Windows {Environment.OSVersion.Version}");
        var app = WebApps.Asked(Program.Opened);
        if (app is null) s_startup.Begin();
        if (s_startup.ShouldRecover) Log.Write($"The last {s_startup.Interruptions} starts didn’t end well");
        s_queue = DispatcherQueue.GetForCurrentThread();
        Resources.MergedDictionaries.Add(new XamlControlsResources());
        // Web views fill themselves with this until a page draws, which has to let what's behind the window through (`PageCard.Wait`).
        Resources["SolidBackgroundFillColorBase"] = Microsoft.UI.Colors.Transparent;

        _ = Task.Run(() =>
        {
            try { if (Directory.Exists(Paths.Opened)) Directory.Delete(Paths.Opened, recursive: true); }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException) { Log.Write($"Copies opened in other apps: {e.Message}"); }  // One is still open there.
        });
        Core = new CoreClient(Environment.GetEnvironmentVariable("TUFF_CORE") ?? Paths.Beside(@"core\tuff-core.exe"), Paths.Data, Paths.Cache, OnUi);
        Core.Log += line => Log.Write("core: " + line);
        Core.Event += CoreSays;
        Core.Restarted += TellCore;
        if (Core.Start()) { Backups.MoveProfiles(); TellCore(); }
        LoadLinks();
        SessionCookies.Start();

        Blocker.Start();
        Extensions.Start();
        Autofill.Start();
        Engine.Lost += Shield.Reset;
        Engine.Lost += Extensions.Reset;
        Downloads = new Downloads();
        Downloads.Changed += ExtensionHost.DownloadsChanged;
        Torrents.Start();
        MainBrowser = new Browser(() => Settings.Current);
        s_session = new SessionKeeper(MainBrowser);
        s_session.Restore(app is null ? s_startup : null);
        Settings.Changed += SettingsChanged;
        Sites.Changed += () => { foreach (var page in Pages) page.FollowSettings(); };
        Keyboard.Start();
        MainWindow window;
        if (app is var (asked, page)) window = WebApps.Open(asked, page);
        else
        {
            window = new MainWindow(MainBrowser);
            window.Activate();
            if (s_session.Others.Count > 0 && s_session.Recovery is null) OpenOthers(window);
        }
        var isGreeting = app is null && Setup.Greet(window, s_session.IsFresh);
        if (app is null && !CommandLine.Run(window, Program.Opened, LinkRoutes.Sender()) && !isGreeting && MainBrowser.AllTabs.All(t => t.IsBlank)) window.Run("newTab");
        Housekeeping.Start();
        DefaultBrowser.Refresh();
        Updates.Start();
        if (!IsPaused) AutomaticBackups.Start();
        JsonFile.Report((trouble, path) => OnUi(() => Told(trouble, Path.GetFileName(path))));
        if (s_session.Recovery is { } why) TellRecovery(window, why);
        FinishStarting();
        WebApps.Refresh();
        Backups.Finish(window);
        UsageStats.Start();
        if (app is null) CrashReports.CheckAfterLaunch(window);
#if DEBUG
        DebugScript.Start(window);
#endif
    }

    /// <summary>Half a minute in, whatever is going to stop Tuff as it starts has had its chance.</summary>
    private static async void FinishStarting() { await Task.Delay(30_000); if (!s_isQuitting) s_startup.Finish(); }

    private static async void TellRecovery(MainWindow window, string why)
    {
        var result = await window.Prompts.Ask(new Prompt
        {
            Symbol = "arrow.counterclockwise", SymbolColor = Theme.Orange, Title = "Recovery Mode", Message = why + (IsPaused ? " Extensions and sync are paused until you restart Tuff." : ""),
            Note = IsPaused ? "You can review extensions in Settings or restore a backup." : null, Confirm = "Continue", Cancel = null, Alternate = "Backup & Restore",
        });
        if (result.Alternate) SettingsWindow.Open("backup");
    }

    /// <summary>Something is wrong with one of Tuff's files.</summary>
    private static void Told(FileTrouble trouble, string file)
    {
        Log.Write($"{file}: {trouble}");
        if ((ActiveWindow ?? Windows.FirstOrDefault()) is not { } window) return;
        var what = file switch { "session.json" => "your tabs and spaces", "settings.json" => "your settings", "sites.json" => "your choices for websites", "extensions.json" => "your extensions", "downloads.json" => "your downloads list", _ => null };
        if (trouble == FileTrouble.SavedAgain) window.Toast("checkmark.circle", "Your browser data is saving again");
        else if (trouble == FileTrouble.NotSaved) window.Toast("exclamationmark.triangle", $"Couldn’t save {what ?? "some of Tuff’s data"}. Check that the disk isn’t full.");
        else if (file is "settings.json" || file is "session.json" && s_session.Recovery is null)
            _ = window.Prompts.Present(new Prompt
            {
                Symbol = "exclamationmark.triangle", SymbolColor = Theme.Orange, Title = $"Tuff couldn’t read {what}", Confirm = "OK", Cancel = null,
                Message = $"The file is damaged, so Tuff started without it. It’s kept in Tuff’s data folder, marked “unreadable”. If you have a backup, you can restore it in Settings.",
            });
        else if (file is not "session.json") window.Toast("exclamationmark.triangle", $"Part of {what ?? "Tuff’s data"} couldn’t be read. The old file was kept.");
    }

    /// <param name="isEmpty">Something is about to open in it.</param>
    public static MainWindow NewWindow(bool isPrivate = false, bool isEmpty = false)
    {
        // The main window's tabs come back before anything new, if it was closed while another stayed.
        var browser = isPrivate || Windows.Any(w => w.Browser == MainBrowser) ? new Browser(() => Settings.Current, isPrivate) : MainBrowser;
        if (!isPrivate && browser != MainBrowser)
        {
            // Another window of the same profile: signed in to the same sites, with tabs of its own that aren't kept.
            var (profile, space) = (MainBrowser.CurrentProfile, MainBrowser.CurrentSpace);
            browser.Profiles.Clear();
            browser.Profiles.Add(new Profile { Id = profile.Id, Name = profile.Name, Icon = profile.Icon });
            browser.CurrentSpace.ProfileId = profile.Id;
            (browser.CurrentSpace.Name, browser.CurrentSpace.Icon, browser.CurrentSpace.Color) = (space.Name, space.Icon, space.Color);
        }
        var window = Open(browser);
        if (!isEmpty && browser.AllTabs.All(t => t.IsBlank)) window.Run("newTab");
        return window;
    }

    /// <summary>A window with tabs, the one the user had last if there are more. Only web apps may be open, and the main window opens then.</summary>
    /// <param name="isEmpty">Something is about to open in it.</param>
    public static MainWindow TuffWindow(bool isEmpty = false)
    {
        if ((BrowserWindows.FirstOrDefault(w => w == ActiveWindow && !w.Browser.IsPrivate) ?? BrowserWindows.FirstOrDefault(w => !w.Browser.IsPrivate)) is { } open) return open;
        var isFirst = !BrowserWindows.Any();
        var window = NewWindow(isEmpty: isEmpty);
        if (isFirst) { s_session.Return(); OpenOthers(window); }
        return window;
    }

    /// <summary>The windows that were open beside the main one, once its page is on the way: web views made for several windows at once never finish.</summary>
    private static async void OpenOthers(MainWindow window)
    {
        await Shown(window);
        while (!s_isQuitting && s_session.Others.FirstOrDefault() is { } saved)
        {
            s_session.Others.Remove(saved);
            var other = Open(s_session.Reopen(saved));
            await Shown(other);
        }
        if (Windows.Contains(window)) window.BringForward();

        static async Task Shown(MainWindow window) { for (var i = 0; i < 100 && window.Browser.SelectedTab is { IsBlank: false } && window.SelectedPage?.Core is null; i++) await Task.Delay(50); }
    }

    private static MainWindow Open(Browser browser)
    {
        if (!browser.IsPrivate && browser != MainBrowser) s_session.Watch(browser);
        var window = new MainWindow(browser);
        window.Activate();
        return window;
    }

    /// <summary>Windows closed while others stayed, the last one first, and the main one if it's among them.</summary>
    public static IEnumerable<(string Title, Action Open)> ClosedWindows
    {
        get
        {
            if (Windows.All(w => w.Browser != MainBrowser)) yield return ("Main Window", () => NewWindow());
            foreach (var saved in s_session.ClosedWindows.ToList()) yield return (saved.WindowTitle, () => Open(s_session.Reopen(saved)));
        }
    }

    public static void ForgetProfile(Guid profile, Guid? spacesTo = null) => s_session.Forget(profile, spacesTo);
    public static void WindowClosing(Browser browser) => s_session.WindowClosing(browser, s_isClosingAll || !BrowserWindows.Any());
    private static bool s_isClosingAll;

    /// <summary>Tuff was started again while it's running.</summary>
    public static void Reactivate(string[] opened)
    {
        if (WebApps.Asked(opened) is var (app, page)) { WebApps.Open(app, page); return; }
        var window = TuffWindow();
        if (!opened.Any(o => o is "--tabs" or "--new-window" or "--incognito" or "--reload" or "--close" or "--back" or "--forward")) window.BringForward();
        CommandLine.Run(window, opened, LinkRoutes.TakeSender());
    }

    /// <summary>Closes every window without asking, which quits.</summary>
    public static void CloseEverything(string why)
    {
        Log.Write($"Closing every window: {why}");
        SettingsWindow.Shown?.Close();
        UpdateWindow.Close();
        TaskWindow.Close();
        s_isClosingAll = true;
        foreach (var window in Windows.ToList()) window.CloseNow();
    }

    /// <summary>The last window has closed.</summary>
    public static void Quit()
    {
        Log.Write("Quitting: the last window closed");
        s_isQuitting = true;
        s_startup.Finish();
        s_session.Quitting();
        Downloads.Quitting();
        if (Settings.Current.Privacy.ClearHistoryOnQuit) { Core.Tell("history.clear", new() { ["now"] = true }); Downloads.Forget(); }
        Core.Tell("host.save");
        var torrents = Task.Run(Torrents.Quitting);
        Core.Dispose();
        torrents.Wait();
        Updates.Quitting();
        Current.Exit();
    }

    public static void SaveSession() => s_session.Save();

    private static void SettingsChanged()
    {
        Shortcuts = new Shortcuts(Settings.Current.WindowsShortcuts);
        foreach (var page in Pages) if (page.Core is { } core) { Engine.Style(core); page.FollowSettings(); }
        foreach (var browser in Windows.Select(w => w.Browser).Append(MainBrowser).Distinct()) browser.ApplyTabArea();
        foreach (var window in Windows) window.SettingsChanged();
        if (!Settings.Current.Privacy.ShareUsageStats) UsageStats.Forget();
        TellCore();
    }

    // The core

    private static async void LoadLinks() { if (await Core.Try("links.tracking") is JsonObject list) Cleaner.Load(list); }

    private static void TellCore()
    {
        Core.Tell("host.settings", new() { ["savesHistory"] = Settings.Current.Privacy.SaveHistory });
        Core.Tell("search.prepare");
        s_session?.TellSync();
    }

    private static void CoreSays(string name, JsonObject data)
    {
        string Text(string key) => data[key]?.GetValue<string>() ?? "";
        var window = ActiveWindow ?? Windows.FirstOrDefault();
        ExtensionHost.CoreSays(name, data);
        switch (name)
        {
            case "sidebar.apply": s_session.Apply(data); break;
            case "tabs.open": MainBrowser.NewTab(Text("url")); break;
            case "toast": window?.Toast(Text("symbol"), Text("text")); break;
            case "sync.signIn": s_session.OpenSignIn(Text("url"), Text("tab")); break;
            case "data.damaged": window?.Toast("exclamationmark.triangle", $"Part of {Text("title").ToLowerInvariant()} couldn’t be read. The old file was kept."); break;
            case "data.saveFailed": window?.Toast("exclamationmark.triangle", $"Couldn’t save {Text("title").ToLowerInvariant()}: {Text("error")}"); break;
        }
    }
}
