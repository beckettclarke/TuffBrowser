using System.Runtime.InteropServices.WindowsRuntime;
using System.Text.Json;
using System.Text.Json.Nodes;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.Web.WebView2.Core;
using Tuff.Model;
using Windows.Storage.Streams;

namespace Tuff;

/// <summary>A tab's web view, and what happens in it. It stays the tab's until the tab closes, sleeps, or goes between a website
/// and one of Tuff's own pages.</summary>
public sealed class Page
{
    public Tab Tab { get; }
    public MainWindow Window { get; }
    public WebView2 View { get; } = new();
    public PageCard Card { get; }
    public PageTranslation Translation { get; }
    public bool IsPrivate => _profile.IsPrivate;
    public CoreWebView2? Core { get; private set; }
    /// <summary>One of Tuff's own pages, which may ask the app things.</summary>
    public bool IsInternal { get; }
    /// <summary>What DevTools, and through it Tuff Shield, calls this page.</summary>
    public string? Target { get; set; }
    /// <summary>The address it failed to load, while its error shows.</summary>
    public string? Failed { get; private set; }

    private readonly Profile _profile;
    public Profile Profile => _profile;
    private readonly TaskCompletionSource<CoreWebView2?> _ready = new();
    private bool _closed;
    private Task<StorePage>? _store;
    private string? _recorded, _zoomScript;
    private double _zoom = 1;

    public Task<CoreWebView2?> Ready => _ready.Task;

    public Page(MainWindow window, Tab tab)
    {
        (Window, Tab, _profile) = (window, tab, window.Browser.ProfileOf(tab));
        IsInternal = InternalPages.Name(tab.Url) is not null;
        View.DefaultBackgroundColor = window.Theme.PageColor;
        Translation = new PageTranslation(this);
        Card = new PageCard(this);
        if (!IsInternal) Card.Wait();
        tab.Page = this;
        tab.IsAwake = true;
        tab.HasCrashed = false;
        tab.Title = tab.Title;
        SayWays();
    }

    /// <summary>Makes the web view, and opens `url` in it unless something else will (a page's `window.open`).</summary>
    public async Task Start(string? url)
    {
        var clock = System.Diagnostics.Stopwatch.StartNew();
        try
        {
            var environment = await App.Engine.Environment;
            if (_closed) return;
            await View.EnsureCoreWebView2Async(environment, Engine.Options(environment, _profile));
            if (_closed || View.CoreWebView2 is not { } core) { _ready.TrySetResult(null); return; }
            Core = core;
            Engine.Configure(core, IsInternal);
            Listen(core);
            var made = clock.ElapsedMilliseconds;
            if (IsInternal) InternalView.Attach(this, core);
            else await Task.WhenAll(core.AddScriptToExecuteOnDocumentCreatedAsync(PageScripts.Keys).AsTask(), core.AddScriptToExecuteOnDocumentCreatedAsync(PageScripts.Capture).AsTask(), core.AddScriptToExecuteOnDocumentCreatedAsync(PageScripts.Paint).AsTask(), core.AddScriptToExecuteOnDocumentCreatedAsync(PageScripts.Typing).AsTask(),
                PageSpeech.Prepare(core, Window, changed: SayMicrophone), App.Settings.Current.Mods.MediaPlayer ? core.AddScriptToExecuteOnDocumentCreatedAsync(NowPlaying.Hook).AsTask() : Task.CompletedTask, SetAutoplay());
            if (!IsInternal) await Task.WhenAll(SessionCookies.Restore(core, _profile), App.Blocker.Prepare(this), App.Shield.Prepare(this), Window.WebApp is { } app ? core.AddScriptToExecuteOnDocumentCreatedAsync(WebApps.PageScript(app)).AsTask() : App.Extensions.Prepare(this));
            if (_closed) return;
            core.IsMuted = Tab.IsMuted;
            Log.Write($"A web view took {made} ms, and what goes in it {clock.ElapsedMilliseconds - made} ms");
            _ready.TrySetResult(core);
            if (url is not null) Navigate(url);
        }
        catch (Exception e)
        {
            Log.Write($"A web view couldn’t start: {e.Message}");
            _ready.TrySetResult(null);
            if (!_closed) Card.ShowError("exclamationmark.triangle", "This page couldn’t open", Engine.InstalledVersion is null
                ? "Tuff needs Microsoft Edge WebView2, which this PC doesn’t have. Get it from Microsoft, then reload." : e.Message, "Try Again", () => Window.Reopen(Tab));
        }
    }

    public void Navigate(string url)
    {
        (_jump, _jumpBy) = (null, null);
        Load(url);
    }

    private void Load(string url)
    {
        if (Core is not { } core) return;
        _jumpBy = null;
        Failed = null;
        Card.HideError();
        try { core.Navigate(url); }
        catch (ArgumentException) { ShowFailure(url, CoreWebView2WebErrorStatus.Unknown); }
    }

    /// <summary>Tuff's own pages for files: Markdown, JSON, text and pictures.</summary>
    public Viewer Viewer => field ??= new(this);

    public async void Reload(bool fromOrigin = false)
    {
        if (Failed is { } failed) { Navigate(failed); return; }
        // Before its first page is there, reloading would load the empty one, and leave that behind it for Back.
        if (!_ready.Task.IsCompleted) return;
        if (Core is { Source: "about:blank" } && Tab is { IsBlank: false, Url: { } first }) { Navigate(first); return; }
        if (Core is not { } core || !fromOrigin && await Viewer.Update() || _closed) return;
        if (fromOrigin) _ = Devtools("Page.reload", "{\"ignoreCache\":true}");
        else core.Reload();
    }

    public void Stop() => Core?.Stop();
    public void Back() => Go(-1);
    public void Forward() => Go(1);
    public void SetMuted(bool muted) { Tab.IsMuted = muted; if (Core is { } core) core.IsMuted = muted; }

    public async Task<string?> Devtools(string method, string parameters = "{}")
    {
        if (Core is not { } core) return null;
        try { return await Engine.Devtools(core, method, parameters); }
        catch (Exception e) { Log.Write($"{method}: {e.Message}"); return null; }
    }

    public async Task<JsonNode?> Run(string script)
    {
        if (Core is not { } core) return null;
        try { return JsonNode.Parse(await core.ExecuteScriptAsync(script)); }
        catch (Exception e) when (e is JsonException or System.Runtime.InteropServices.COMException or InvalidOperationException) { return null; }
    }

    /// <summary>`windowToo`: nothing can go on, because the window it's in is closing as well.</summary>
    public void Close(bool windowToo = false)
    {
        if (_closed) return;
        _closed = true;
        try { PageSpeech.StopAll(Core); }
        catch (System.Runtime.InteropServices.COMException) { }  // The browser has gone.
        _ready.TrySetResult(null);
        Tab.Page = null;
        Tab.History.Rest(Tab.Title);
        SayWays();
        Tab.IsAwake = Tab.IsLoading = Tab.IsPlaying = Tab.IsFloating = Tab.UsesCamera = Tab.UsesMicrophone = Tab.IsCapturePaused = false;
        Tab.Status = null;
        Card.CloseReader();
        Card.Inspector?.Close();
        Card.Leave();
        if (!windowToo && App.Downloads.Needs(this)) FinishDownloads(); else End();
    }

    private void End()
    {
        App.Downloads.Lost(this);
        try { View.Close(); }
        catch (Exception e) { Log.Write($"Closing a web view: {e.Message}"); }
    }

    /// <summary>The browser stops a download when its web view closes, so this one stays out of sight, on an empty page, until they're done.</summary>
    private void FinishDownloads()
    {
        Card.Children.Remove(View);
        (View.Width, View.Height, View.Opacity, View.IsTabStop) = (8, 8, 0, false);
        Window.Backstage.Children.Add(View);
        if (Core is { } core)
        {
            core.IsMuted = true;
            core.Navigate("about:blank");
        }
        App.Downloads.Changed += Check;
        void Check()
        {
            if (App.Downloads.Needs(this)) return;
            App.Downloads.Changed -= Check;
            // Not from inside the download's own event.
            App.OnUi(() => { Window.Backstage.Children.Remove(View); End(); });
        }
    }

    // Back and Forward

    /// <summary>The page of `Tab.History` that's loading, from its address, and the navigation that does it.</summary>
    private int? _jump, _landed;
    private ulong? _jumpBy;
    private bool _isReading, _readsAgain;

    /// <summary>Whether the web view can go there itself. It stays off pages that only send the user on.</summary>
    private bool HasOwn(int way) => Core is { } core && (way < 0 ? core.CanGoBack && !Tab.History.IsAtOwnStart : core.CanGoForward && !Tab.History.IsAtOwnEnd);
    private void SayWays() => (Tab.CanGoBack, Tab.CanGoForward) = (!_closed && HasOwn(-1) || Tab.History.HasBefore, !_closed && HasOwn(1) || Tab.History.HasAfter);

    private void Go(int way)
    {
        if (HasOwn(way)) { if (way < 0) Core!.GoBack(); else Core!.GoForward(); }
        else if (way < 0 ? Tab.History.HasBefore : Tab.History.HasAfter) GoTo(way < 0 ? Tab.History.Before - 1 : Tab.History.Pages.Count - Tab.History.After);
    }

    /// <summary>Goes to a page of `Tab.History`. One from before this web view is loaded anew, and then takes its old place in there.</summary>
    public void GoTo(int index)
    {
        if (Tab.History.Pages.ElementAtOrDefault(index) is not { } page || index == Tab.History.Index) return;
        if (Tab.History.IdAt(index) is { } id) { _ = Devtools("Page.navigateToHistoryEntry", $$"""{"entryId":{{id}}}"""); return; }
        if (Core is null || InternalPages.Name(page.Url) is not null != IsInternal) { Window.Jump(Tab, index); return; }
        (_jump, _jumpBy) = (index, null);
        Load(page.Url);
    }

    /// <summary>Asks the browser where it is, one time after another.</summary>
    public async Task ReadHistory()
    {
        if (_isReading) { _readsAgain = true; return; }
        _isReading = true;
        try { do { _readsAgain = false; await ReadOnce(); } while (_readsAgain && !_closed); }
        finally { _isReading = false; }
    }

    private void HistoryMoved() => _ = ReadHistory();

    private async Task ReadOnce()
    {
        // Asked after the page came, the answer has it.
        var landed = _landed;
        if (JsonNode.Parse(await Devtools("Page.getNavigationHistory") ?? "null") is not JsonObject list || _closed) return;
        var now = list["currentIndex"]!.GetValue<int>();
        var own = list["entries"]!.AsArray().Select(e => (Id: e!["id"]!.GetValue<int>(), Url: e["url"]?.GetValue<string>() ?? "", Title: e["title"]?.GetValue<string>() ?? "")).ToList();
        if (landed is { } index && now >= 0 && now < own.Count)
        {
            _landed = null;
            Tab.History.Land(index, own[now].Id, own[now].Url, own[now].Title);
            await Devtools("Page.resetNavigationHistory");
            if (_closed) return;
            _readsAgain = true;
        }
        else Tab.History.Update(now, own);
        SayWays();
    }

    // What the page does

    private void Listen(CoreWebView2 core)
    {
        core.NavigationStarting += (_, e) => Starting(e);
        core.SourceChanged += (_, e) => SourceChanged(core, e.IsNewDocument);
        core.ContentLoading += (_, e) => { (Dialogs, BlocksDialogs) = (0, false); if (_jump is not null && e.NavigationId == _jumpBy) { (_landed, _jump, _jumpBy) = (_jump, null, null); HistoryMoved(); } if (e.IsErrorPage) _errorPage = e.NavigationId; else Recovered(core); Translation.Moved(); Mod(isStart: true); if (!e.IsErrorPage) _upgraded = null; Card.Progress(0.45); };
        core.DOMContentLoaded += (_, _) =>
        {
            Card.Progress(0.8);
            Mod(isStart: false);
            if (!Card.IsWaiting) Painted();
            // Some sites' files may not run scripts, not even Tuff's own.
            if (!IsInternal && Viewer.IsHidingText) _ = Viewer.Look();
            ReadHeader();
        };
        core.NavigationCompleted += (_, e) => Completed(core, e);
        core.HistoryChanged += (_, _) => { if (_closed) return; SayWays(); HistoryMoved(); };
        core.DocumentTitleChanged += (_, _) =>
        {
            if (_closed || Failed is not null) return;
            Tab.Title = core.DocumentTitle == core.Source ? "" : core.DocumentTitle;
            // The next page can have its title before it has its place in the history.
            if (_recorded is { } url && url == core.Source && !_profile.IsPrivate && Window.WebApp is null) App.Core.Tell("history.title", new() { ["url"] = url, ["title"] = Tab.Title, ["profile"] = _profile.Id.ToString() });
        };
        core.FaviconChanged += async (_, _) => await TakeIcon(core);
        core.StatusBarTextChanged += (_, _) => Tab.Status = App.Settings.Current.Advanced.LinkPreviews ? core.StatusBarText : null;
        core.IsDocumentPlayingAudioChanged += (_, _) => { Tab.IsPlaying = !_closed && core.IsDocumentPlayingAudio; Window.PlaybackChanged(Tab); };
        core.IsMutedChanged += (_, _) => { if (!_closed) Tab.IsMuted = core.IsMuted; };
        core.ContainsFullScreenElementChanged += (_, _) => Window.PageFullScreen(this, core.ContainsFullScreenElement);
        core.WindowCloseRequested += (_, _) => Window.Close(this, record: false);
        core.ProcessFailed += (_, e) => ProcessFailed(e);
        core.NewWindowRequested += (_, e) => NewWindow(e);
        core.ScriptDialogOpening += async (_, e) => await PageDialogs.Script(this, e);
        core.PermissionRequested += async (_, e) => await PageDialogs.Permission(this, e);
        core.BasicAuthenticationRequested += async (_, e) => await PageDialogs.SignIn(this, e);
        core.LaunchingExternalUriScheme += async (_, e) => await PageDialogs.OpenApp(this, e);
        core.ServerCertificateErrorDetected += (_, e) =>
        {
            if (Uri.TryCreate(e.RequestUri, UriKind.Absolute, out var uri) && App.TrustedHosts.Contains(uri.Authority)) e.Action = CoreWebView2ServerCertificateErrorAction.AlwaysAllow;
        };
        core.DownloadStarting += (_, e) => App.Downloads.Take(this, e);
        core.ContextMenuRequested += (_, e) => PageMenu.Show(this, e);
        if (!IsInternal) core.WebMessageReceived += (_, e) => Message(e, null);
        core.FrameCreated += (_, e) => Listen(e.Frame);
    }

    private async void Mod(bool isStart) => await App.SiteMods.Apply(this, isStart);
    /// <summary>It has the user's own CSS or JavaScript in it (`SiteMods`).</summary>
    public bool IsModded { get; set; }

    private readonly List<CoreWebView2Frame> _capturing = [];

    /// <summary>The frames in it, at any depth.</summary>
    public List<CoreWebView2Frame> Frames { get; } = [];

    private void Listen(CoreWebView2Frame frame)
    {
        Frames.Add(frame);
        frame.Destroyed += (_, _) => Frames.Remove(frame);
        frame.WebMessageReceived += (_, e) => Message(e, frame);
        frame.FrameCreated += (_, e) => Listen(e.Frame);
        string? url = null;
        frame.NavigationStarting += (_, e) => url = e.Uri;
        frame.DOMContentLoaded += async (_, _) => await App.SiteMods.Apply(frame, url);
        frame.Destroyed += (_, _) => { if (_capturing.Remove(frame) && _capturing.Count == 0) { (Tab.UsesCamera, _records) = (false, false); SayMicrophone(); } };
    }

    /// <summary>What `PageScripts` says. A page can send these too, so they may only ever be about the page itself.</summary>
    private void Message(CoreWebView2WebMessageReceivedEventArgs e, CoreWebView2Frame? frame)
    {
        if (_closed || JsonNode.Parse(e.WebMessageAsJson) is not JsonObject message || message["tuff"] is not JsonValue kind || !kind.TryGetValue<string>(out var name)) return;
        bool Is(string key) => message[key] is JsonValue value && value.TryGetValue<bool>(out var on) && on;
        switch (name)
        {
            // It only ever answers for a key the user really pressed (`Keyboard`).
            case "key": Keyboard.PageAnswered(Is("taken")); break;
            case "float":
                Tab.IsFloating = Is("on");
                if (!Tab.IsFloating) { if (FloatedItself || !Window.Browser.VisibleTabs.Contains(Tab)) Unfloated(Is("playing")); FloatedItself = false; }
                break;
            case "paint": if (frame is null) Painted(); break;
            case "leave": if (frame is null && Window.WebApp is not null && DateTime.UtcNow - Keyboard.LastInput < TimeSpan.FromSeconds(2) && message["url"] is JsonValue to && to.TryGetValue<string>(out var url) && Addresses.Origin(url) is not null) WebApps.OpenInTuff(url); break;
            case "badge": if (frame is null && Window.WebApp is not null && this == Window.SelectedPage && message["value"] is JsonValue count && count.TryGetValue<double>(out var number)) WebApps.Badge(Window, number); break;
            case "viewer": if (frame is null && Viewer.Kind is not null) _ = Viewer.Hear(message); break;
            case "file": if (frame is null && !IsInternal && message["type"] is JsonValue type && type.TryGetValue<string>(out var mime)) _ = Viewer.Show(mime); break;
            case "capture":
                (Tab.UsesCamera, _records) = (Is("camera"), Is("microphone"));
                SayMicrophone();
                if (frame is null) break;
                _capturing.Remove(frame);
                if (Tab.UsesCamera || _records) { _capturing.Add(frame); if (Tab.IsCapturePaused) TellCapture("pause"); }
                break;
        }
    }

    private bool _records;
    private void SayMicrophone() { if (!_closed) { Tab.UsesMicrophone = _records || PageSpeech.IsListening(Core); if (Tab.CapturesWith is null) Tab.IsCapturePaused = false; } }

    public void StopCapture()
    {
        PageSpeech.StopAll(Core);
        TellCapture("stop");
    }

    /// <summary>Paused, the page goes on with a black picture and silence.</summary>
    public void PauseCapture(bool pause)
    {
        Tab.IsCapturePaused = pause;
        PageSpeech.Pause(Core, pause);
        TellCapture(pause ? "pause" : "resume");
    }

    private void TellCapture(string what)
    {
        var message = $$"""{"tuff":"capture.{{what}}"}""";
        Core?.PostWebMessageAsJson(message);
        foreach (var frame in _capturing.ToList()) if (frame.IsDestroyed() == 0) frame.PostWebMessageAsJson(message);
    }

    private void Starting(CoreWebView2NavigationStartingEventArgs e)
    {
        var last = _navigation;
        _navigation = e.NavigationId;
        // The browser tries a page that failed again by itself, a few times and ever later. What went wrong stays up meanwhile: a try
        // that fails as well ends without a word.
        if (Failed is not null && e.NavigationKind == CoreWebView2NavigationKind.Reload && !e.IsUserInitiated) return;
        if (_closed) return;
        Accept(e);
        // One that goes no further here leaves the one before it, which may still be loading, to end by itself.
        if (e.Cancel && !e.IsRedirected) _navigation = last;
    }

    private void Accept(CoreWebView2NavigationStartingEventArgs e)
    {
        var isInternal = InternalPages.Name(e.Uri) is not null;
        if (isInternal != IsInternal && e.Uri != "about:blank")
        {
            e.Cancel = true;
            // A page of Tuff's opening a website gets a web view without its privileges. A website can't open Tuff's pages.
            if (IsInternal) App.OnUi(() => Window.Navigate(Tab, e.Uri));
            return;
        }
        // Windows has no viewer for office documents that Tuff could use, as the Mac has. The app the user has for them opens it.
        if (Uri.TryCreate(e.Uri, UriKind.Absolute, out var document) && document.IsFile && s_office.Contains(Path.GetExtension(document.LocalPath).ToLowerInvariant()) && File.Exists(document.LocalPath))
        {
            e.Cancel = true;
            var path = document.LocalPath;
            App.OnUi(() =>
            {
                try { System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo(path) { UseShellExecute = true }); }
                catch (System.ComponentModel.Win32Exception) { Window.Toast("doc", $"No app here opens {Path.GetFileName(path)}"); }
                if (Core?.Source is null or "" or "about:blank") Window.Close(this, record: false);
            });
            return;
        }
        // An extension's sign-in ends at an address of its own.
        if (App.ExtensionHost.Finishes(this, e.Uri)) { e.Cancel = true; return; }
        // Mozilla's sign-in ends at an address that's only there to be caught.
        if (Tab == SessionKeeper.SignInTab && e.Uri.StartsWith("https://accounts.firefox.com/oauth/success/", StringComparison.Ordinal))
        {
            e.Cancel = true;
            SessionKeeper.FinishSignIn(Window.Browser, e.Uri);
            return;
        }
        if (_store is null && StorePage.IsStore(e.Uri) && Core is { } core)
        {
            // The page looks at what browser it's in as it loads, so it waits for this.
            e.Cancel = true;
            var url = e.Uri;
            async void OpenStore()
            {
                _store ??= StorePage.Open(this, core);
                await Task.WhenAny(_store, Task.Delay(3000));
                if (!_closed) Load(url);
            }
            App.OnUi(OpenStore);
            return;
        }
        if (Better(e) is { } better)
        {
            e.Cancel = true;
            _sentTo = better;
            App.OnUi(() => { if (!_closed) Load(better); });
            return;
        }
        if (_upgraded is { } upgraded && !e.IsRedirected)
        {
            if (e.Uri == upgraded.To) FallBackSoon(upgraded); else _upgraded = null;
        }
        Failed = null;
        if (_jump is not null && !e.IsRedirected) { if (_jumpBy is null) _jumpBy = e.NavigationId; else if (_jumpBy != e.NavigationId) (_jump, _jumpBy) = (null, null); }
        FollowSite(e.Uri);
        if (!IsInternal && Viewer.Starting(e.Uri, e.NavigationKind == CoreWebView2NavigationKind.Reload) && !Card.IsWaiting) Card.Wait();
        Card.HideError();
        Card.CloseReader();
        Card.CloseSuggestions();
        Tab.IsLoading = true;
        Tab.HasCrashed = Tab.IsFloating = Tab.UsesCamera = _records = false;
        SayMicrophone();
    }

    private static readonly HashSet<string> s_office = [".docx", ".doc", ".docm", ".dotx", ".dot", ".dotm", ".xlsx", ".xls", ".xlsm", ".xlsb", ".xltx", ".xlt", ".pptx", ".ppt", ".pptm", ".ppsx", ".pps", ".ppsm", ".potx", ".pot", ".rtf", ".odt", ".ods", ".odp"];

    /// <summary>What was opened in place of an address, so it isn't changed again.</summary>
    private string? _sentTo;
    private (string From, string To)? _upgraded;

    /// <summary>The address a link should go to instead: without tracking parameters, and over https.</summary>
    private string? Better(CoreWebView2NavigationStartingEventArgs e)
    {
        var sentTo = _sentTo;
        _sentTo = null;
        // A form that's being sent can't be sent again from here.
        if (IsInternal || e.IsRedirected || e.Uri == sentTo || e.NavigationKind != CoreWebView2NavigationKind.NewDocument || e.RequestHeaders.Contains("Content-Type")) return null;
        var privacy = App.Settings.Current.Privacy;
        var url = e.IsUserInitiated && App.Settings.Current.Mods.StripTrackingParams ? App.Cleaner.Clean(e.Uri) : null;
        if (App.SecureLinks.Upgrade(url ?? e.Uri, privacy.UpgradeToHttps, privacy.HttpsOnly) is { } secure)
        {
            _upgraded = (url ?? e.Uri, secure);
            url = secure;
        }
        return url;
    }

    /// <summary>A site that never answers on https shouldn't be waited for as long as one that's only slow.</summary>
    private async void FallBackSoon((string From, string To) upgraded)
    {
        if (App.Settings.Current.Privacy.HttpsOnly) return;
        await Task.Delay(5000);
        if (_upgraded != upgraded || _closed || !Tab.IsLoading) return;
        Core?.Stop();
        FallBack(upgraded.From);
    }

    private void FallBack(string url)
    {
        _upgraded = null;
        App.SecureLinks.HasNone(url);
        Load(url);
    }

    /// <summary>An https address tried in place of an http one didn't work. Says whether that's dealt with.</summary>
    private bool HadNoHttps(CoreWebView2WebErrorStatus status)
    {
        if (_upgraded is not { } upgraded) return false;
        _upgraded = null;
        // Not about https: there's no such site, or no connection.
        if (status is CoreWebView2WebErrorStatus.HostNameNotResolved or CoreWebView2WebErrorStatus.Disconnected) return false;
        if (!App.Settings.Current.Privacy.HttpsOnly) { FallBack(upgraded.From); return true; }
        var host = Addresses.DisplayHost(upgraded.From);
        (Failed, Tab.Url, Tab.Title) = (upgraded.From, upgraded.From, "");
        Card.ShowError("lock.open", $"{host} doesn’t support a secure connection", "Tuff tried to open it over HTTPS and couldn’t. If you continue, anyone on your network could see or change what you send to it, such as passwords or card numbers.",
            "Go Back", () => { if (Tab.CanGoBack) Back(); else Window.Close(this); }, "Continue to Site", () => { App.SecureLinks.Allow(upgraded.From); Navigate(upgraded.From); });
        return true;
    }

    private void SourceChanged(CoreWebView2 core, bool isNewDocument)
    {
        if (_closed || Failed is not null || core.Source is "about:blank" or "") return;
        Tab.Url = core.Source;
        if (isNewDocument) App.ExtensionHost.Navigated(Tab);
        // Pages that change their address without loading (most web apps) are visits as well.
        if (!isNewDocument) Record(core);
        Window.Browser.Edited();
    }

    /// <summary>The last navigation that ended in the browser's error page, and the last that started.</summary>
    private ulong? _errorPage, _navigation;

    private void Completed(CoreWebView2 core, CoreWebView2NavigationCompletedEventArgs e)
    {
        if (_closed) return;
        if (e.NavigationId == _jumpBy) (_jump, _jumpBy) = (null, null);
        // One that was given up for another, which is still on its way, or that Tuff sent elsewhere.
        if (e.NavigationId != _navigation && (Tab.IsLoading || e.WebErrorStatus == CoreWebView2WebErrorStatus.OperationCanceled)) return;
        Tab.IsLoading = false;
        if (!IsInternal) Viewer.Finished();
        Painted();
        ReadHeaderLater();
        if (IsInternal && !e.IsSuccess) Log.Write($"{core.Source} didn’t open: {e.WebErrorStatus} {e.HttpStatusCode}");
        // The status alone doesn't say: a refused connection is "unknown", as is much that isn't an error. The browser's own error page,
        // which is blank here, does. A server's own page about an error isn't one of those.
        if (!e.IsSuccess && (_errorPage == e.NavigationId || e.HttpStatusCode == 0 && e.WebErrorStatus is not (CoreWebView2WebErrorStatus.OperationCanceled or CoreWebView2WebErrorStatus.Unknown or CoreWebView2WebErrorStatus.ConnectionAborted)))
        {
            if (e.HttpStatusCode != 0 || !HadNoHttps(e.WebErrorStatus)) ShowFailure(core.Source, e.WebErrorStatus);
            return;
        }
        _upgraded = null;
        if (e.IsSuccess) { Record(core); Translation.Loaded(); }
        SetZoom(App.Sites.ZoomFor(core.Source, IsPrivate));
        // A page with no icon of its own keeps the last site's otherwise.
        if (string.IsNullOrEmpty(core.FaviconUri)) Tab.FaviconUrl = null;
    }

    private void Record(CoreWebView2 core)
    {
        if (_profile.IsPrivate || Window.WebApp is not null || IsInternal || core.Source is not ("" or null) && !core.Source.StartsWith("http", StringComparison.Ordinal)) return;
        if (_recorded == core.Source) return;
        _recorded = core.Source;
        App.Core.Tell("history.record", new() { ["url"] = core.Source, ["title"] = core.DocumentTitle, ["profile"] = _profile.Id.ToString() });
        App.ExtensionHost.Visited(_profile, core.Source ?? "", core.DocumentTitle);
    }

    private async Task TakeIcon(CoreWebView2 core)
    {
        if (_closed) return;
        var url = core.FaviconUri;
        if (string.IsNullOrEmpty(url)) { Tab.FaviconUrl = null; return; }
        Favicons.Seen(url, IsPrivate);
        try
        {
            using var stream = await core.GetFaviconAsync(CoreWebView2FaviconImageFormat.Png);
            if (stream is { Size: > 0 })
            {
                var buffer = new Windows.Storage.Streams.Buffer((uint)stream.Size);
                await stream.ReadAsync(buffer, (uint)stream.Size, InputStreamOptions.None);
                Favicons.Keep(url, buffer.ToArray());
            }
        }
        catch (Exception e) { Log.Write($"A site’s icon: {e.Message}"); }
        Tab.FaviconUrl = url;
        if (!_profile.IsPrivate) Favicons.SetHost(core.Source, url);
        Window.Browser.Edited();
    }

    // Errors

    private void ShowFailure(string url, CoreWebView2WebErrorStatus status)
    {
        Failed = url;
        Tab.IsLoading = false;
        Tab.Url = url;
        Tab.Title = "";
        var host = Uri.TryCreate(url, UriKind.Absolute, out var uri) ? uri.Host : url;
        var (symbol, title, text) = status switch
        {
            CoreWebView2WebErrorStatus.HostNameNotResolved => ("magnifyingglass", "Can’t find this site", $"There’s no site at {host}. Check the address for a typing mistake."),
            CoreWebView2WebErrorStatus.Disconnected or CoreWebView2WebErrorStatus.ServerUnreachable => ("network", "You’re offline", "Check your internet connection, then try again."),
            CoreWebView2WebErrorStatus.CannotConnect or CoreWebView2WebErrorStatus.ConnectionReset => ("network", "Can’t connect to this site", $"{host} didn’t answer. It may be down for now."),
            CoreWebView2WebErrorStatus.Timeout => ("clock", "This site took too long", $"{host} didn’t answer in time."),
            CoreWebView2WebErrorStatus.RedirectFailed => ("arrow.uturn.backward", "This page goes in circles", $"{host} keeps sending you somewhere else. Clearing its cookies may help."),
            CoreWebView2WebErrorStatus.CertificateCommonNameIsIncorrect or CoreWebView2WebErrorStatus.CertificateExpired or CoreWebView2WebErrorStatus.CertificateIsInvalid
                or CoreWebView2WebErrorStatus.CertificateRevoked or CoreWebView2WebErrorStatus.ClientCertificateContainsErrors =>
                ("lock.open", "This connection isn’t private", status switch
                {
                    CoreWebView2WebErrorStatus.CertificateExpired => $"{host}’s certificate has expired, so Tuff can’t tell if this is really that site.",
                    CoreWebView2WebErrorStatus.CertificateCommonNameIsIncorrect => $"The certificate here belongs to another site, not {host}. Someone may be pretending to be it.",
                    _ => $"{host}’s certificate can’t be trusted. Someone may be trying to read what you send.",
                }),
            _ => ("exclamationmark.triangle", "This page couldn’t load", $"Something went wrong opening {host}."),
        };
        if (symbol == "lock.open" && uri is not null)
            Card.ShowError(symbol, title, text, "Go Back", () => { if (Tab.CanGoBack) Back(); else Window.Close(this); }, "Visit Anyway", () => { App.TrustedHosts.Add(uri.Authority); Navigate(url); });
        else Card.ShowError(symbol, title, text, "Try Again", () => Navigate(url));
    }

    /// <summary>The site answered after all, when the browser tried it again.</summary>
    private void Recovered(CoreWebView2 core)
    {
        if (_closed || Failed is null || core.Source is "about:blank" or "") return;
        Failed = null;
        Tab.Url = core.Source;
        Tab.IsLoading = true;
        Card.HideError();
    }

    private void ProcessFailed(CoreWebView2ProcessFailedEventArgs e)
    {
        Log.Write($"Process failed: {e.ProcessFailedKind} {e.Reason}");
        if (e.ProcessFailedKind == CoreWebView2ProcessFailedKind.RenderProcessUnresponsive)
        {
            // The browser says so again every few seconds.
            if (_isAskingToWait) return;
            _isAskingToWait = true;
            App.OnUi(async () =>
            {
                try
                {
                    if (!_closed && await Window.Prompts.Present(new Prompt { Symbol = "clock", Title = "This page isn’t responding", Message = $"{Tab.DisplayTitle} has stopped answering. You can reload it or keep waiting.", Confirm = "Reload", Cancel = "Wait" }) && !_closed)
                        Window.Reopen(Tab);
                }
                finally { _isAskingToWait = false; }
            });
            return;
        }
        if (e.ProcessFailedKind == CoreWebView2ProcessFailedKind.RenderProcessExited) Crashed();
        // Every page went with it. Those out of sight load again when they're next shown.
        else if (e.ProcessFailedKind == CoreWebView2ProcessFailedKind.BrowserProcessExited) App.OnUi(() =>
        {
            if (_closed) return;
            App.Downloads.Lost(this);
            Viewer.Unsaved = null;
            if (Window.Browser.VisibleTabs.Contains(Tab) || Window.Peeked == this) Crashed(); else Window.Sleep(Tab);
        });
    }

    private bool _isAskingToWait;

    private void Crashed()
    {
        if (_closed) return;
        Tab.HasCrashed = true;
        Tab.IsLoading = Tab.IsPlaying = Tab.IsFloating = Tab.UsesCamera = Tab.UsesMicrophone = _records = false;
        Viewer.Unsaved = null;
        if (Window.IsFullScreen(this)) Window.PageFullScreen(this, false);
        Card.ShowError("exclamationmark.triangle", "This page crashed", "Reload it to carry on.", "Reload", () => Window.Reopen(Tab));
    }

    // What the user typed

    public enum Typed { Nothing, Editor, Fields }

    /// <summary>What's typed in it, in any frame, that nobody sent, and would be lost if the page went. A page that doesn't answer counts as having some.</summary>
    public async Task<Typed> LookForTyped()
    {
        if (Viewer.Unsaved is not null) return Typed.Fields;
        if (_closed || IsInternal || Tab.HasCrashed || Failed is not null || Core is not { } core) return Typed.Nothing;
        async Task<int> Look(Func<Task<string>> run)
        {
            try { return JsonNode.Parse(await run()) is JsonValue value && value.TryGetValue<int>(out var found) ? found : 0; }
            // A frame that went meanwhile.
            catch (Exception e) when (e is JsonException or System.Runtime.InteropServices.COMException or InvalidOperationException or ArgumentException) { return 0; }
        }
        var looks = Frames.Select(f => Look(() => f.ExecuteScriptAsync(PageScripts.Typed).AsTask())).Append(Look(() => core.ExecuteScriptAsync(PageScripts.Typed).AsTask())).ToList();
        var all = Task.WhenAll(looks);
        if (await Task.WhenAny(all, Task.Delay(2000)) != all) return Typed.Fields;
        // The page may be closed next, which it can't be from inside its own answer (`Engine.Devtools`).
        await Task.Yield();
        return (await all).Max() switch { >= 2 => Typed.Fields, 1 => Typed.Editor, _ => Typed.Nothing };
    }

    /// <summary>How many times it has put up an `alert` or the like since it loaded, and whether the user wants no more of them.</summary>
    public int Dialogs { get; set; }
    public bool BlocksDialogs { get; set; }

    /// <summary>Waits till the user can see the page, for a question of its own: over another tab it would seem to be that one's. False when it's gone.</summary>
    public async Task<bool> Shown()
    {
        while (!_closed)
        {
            if (!Window.IsLeaving && (Window.Browser.VisibleTabs.Contains(Tab) || Window.Peeked == this)) return true;
            await Task.Delay(150);
        }
        return false;
    }

    /// <summary>Whether there's a page in it that could want to ask before it goes.</summary>
    public bool HasSay => !_closed && !IsInternal && !Tab.HasCrashed && Failed is null && Core is not null;

    /// <summary>Whether the page, or a frame in it, would ask before it's left. One that doesn't answer has no say.</summary>
    public async Task<bool> Minds()
    {
        if (!HasSay || Core is not { } core) return false;
        async Task<bool> Ask(Func<Task<string>> run)
        {
            try { return JsonNode.Parse(await run()) is JsonValue value && value.TryGetValue<bool>(out var minds) && minds; }
            // A frame that went meanwhile.
            catch (Exception e) when (e is JsonException or System.Runtime.InteropServices.COMException or InvalidOperationException or ArgumentException) { return false; }
        }
        var asked = Frames.Select(f => Ask(() => f.ExecuteScriptAsync(PageScripts.Leaving).AsTask())).Append(Ask(() => core.ExecuteScriptAsync(PageScripts.Leaving).AsTask())).ToList();
        await Task.WhenAny(Task.WhenAll(asked), Task.Delay(600));
        // The page may be closed next, which it can't be from inside its own answer (`Engine.Devtools`).
        await Task.Yield();
        return !_closed && asked.Any(a => a.IsCompletedSuccessfully && a.Result);
    }

    // What it looks like

    /// <summary>The page has drawn something. White behind it from now on, which pages without a colour of their own count on; ones that
    /// say they're dark still are.</summary>
    public void Painted()
    {
        if (_closed || IsInternal || Viewer.IsHidingText) return;
        View.DefaultBackgroundColor = Microsoft.UI.Colors.White;
        Card.StopWaiting();
    }

    /// <summary>The colour along the page's top, for a Seamless window.</summary>
    public Rgb? HeaderColor { get; private set; }

    public async void ReadHeader()
    {
        if (_closed || IsInternal || Failed is not null || !Window.IsSeamless || Window.SelectedPage != this) return;
        if (await Run(PageScripts.TopColor) is not JsonValue value || !value.TryGetValue<string>(out var css) || _closed || Rgb.FromCss(css) is not { } color || color == HeaderColor) return;
        HeaderColor = color;
        Window.HeaderChanged(this);
    }

    /// <summary>Headers often come with a page's scripts, after it has loaded.</summary>
    private async void ReadHeaderLater()
    {
        ReadHeader();
        if (!Window.IsSeamless) return;
        await Task.Delay(800);
        ReadHeader();
        await Task.Delay(1700);
        ReadHeader();
    }

    // What the user chose for its site

    /// <summary>A setting or a site's own choice changed. Most only count from the next page.</summary>
    public void FollowSettings()
    {
        if (_closed || IsInternal) return;
        _ = SetAutoplay();
        if (!Tab.IsLoading) SetZoom(App.Sites.ZoomFor(Tab.Url, IsPrivate));
    }

    private string? _autoplayScript, _ownAgent;
    private string _autoplay = "";

    /// <summary>Which sites may start video and sound by themselves, for the next pages here.</summary>
    public async Task SetAutoplay()
    {
        if (IsInternal || _closed || Core is not { } core) return;
        var script = PageScripts.Autoplay(App.Settings.Current.Privacy.Autoplay, App.Sites.Choices("autoplay", IsPrivate));
        if (script == _autoplay) return;
        _autoplay = script;
        var old = _autoplayScript;
        _autoplayScript = script.Length == 0 ? null : await core.AddScriptToExecuteOnDocumentCreatedAsync(script);
        if (old is not null) core.RemoveScriptToExecuteOnDocumentCreated(old);
    }

    /// <summary>JavaScript and the user agent, set before each page is asked for.</summary>
    private void FollowSite(string url)
    {
        if (IsInternal || Core is not { } core) return;
        var settings = App.Settings.Current;
        core.Settings.IsScriptEnabled = App.Sites.Get(url, "javascript", IsPrivate) is { } javascript ? javascript == "allow" : settings.Privacy.JavaScript;
        _ownAgent ??= Engine.OwnUserAgent ?? core.Settings.UserAgent;
        var (mode, custom) = App.Sites.Get(url, "userAgent", IsPrivate) is { } chosen && Enum.TryParse<UserAgentMode>(chosen, true, out var own) ? (own, App.Sites.Get(url, "customUserAgent", IsPrivate) ?? "") : (settings.Advanced.UserAgent, settings.Advanced.CustomUserAgent);
        var agent = BrowserVersions.UserAgent(mode, custom, DateTime.Now) ?? _ownAgent;
        if (core.Settings.UserAgent != agent) core.Settings.UserAgent = agent;
    }

    // Picture in Picture

    /// <summary>Its video floats because its tab was left, so it stops when the tab is back.</summary>
    public bool FloatedItself { get; private set; }

    public async Task FloatItself()
    {
        FloatedItself = await Evaluate(PageScripts.FloatItself, gesture: true) is JsonValue value && value.TryGetValue<bool>(out var did) && did;
        // The tab may have been gone back to in the meantime.
        if (FloatedItself && Window.Browser.VisibleTabs.Contains(Tab)) await Unfloat();
    }

    public async Task Unfloat()
    {
        FloatedItself = false;
        await Evaluate("document.pictureInPictureElement ? document.exitPictureInPicture().then(() => true) : false", gesture: true);
    }

    /// <summary>The floating window's own button for going back to the page leaves the video playing; closing it pauses.</summary>
    private void Unfloated(bool isPlaying)
    {
        if (!isPlaying || Window.Browser.VisibleTabs.Contains(Tab)) return;
        Window.Browser.Select(Tab);
        Window.BringForward();
    }

    /// <summary>Runs a script as DevTools does: it may stand in for a click, and may wait.</summary>
    public async Task<JsonNode?> Evaluate(string script, bool gesture = false) =>
        await Devtools("Runtime.evaluate", new JsonObject { ["userGesture"] = gesture, ["awaitPromise"] = true, ["returnByValue"] = true, ["expression"] = script }.ToJsonString()) is { } answer
            ? JsonNode.Parse(answer)?["result"]?["value"]?.DeepClone() : null;

    // Zoom

    public static readonly double[] ZoomSteps = [0.25, 0.33, 0.5, 0.67, 0.75, 0.8, 0.9, 1, 1.1, 1.25, 1.5, 1.75, 2, 2.5, 3, 4, 5];

    /// <summary>The next step up (1) or down (-1). It may be between two now.</summary>
    public void ZoomBy(int way) =>
        ChooseZoom(way > 0 ? ZoomSteps.FirstOrDefault(s => s > Tab.Zoom + 0.001, ZoomSteps[^1]) : ZoomSteps.LastOrDefault(s => s < Tab.Zoom - 0.001, ZoomSteps[0]));

    public void ChooseZoom(double zoom)
    {
        App.Sites.SetZoom(Tab.Url, zoom, IsPrivate);
        foreach (var page in App.Pages.Where(p => p.IsPrivate == IsPrivate && Addresses.Origin(p.Tab.Url) == Addresses.Origin(Tab.Url))) page.SetZoom(zoom);
        Card.ShowBubble($"{Math.Round(zoom * 100)}%");
    }

    private async void SetZoom(double zoom)
    {
        Tab.Zoom = zoom;
        if (_zoom == zoom || Core is not { } core || IsInternal) return;
        _zoom = zoom;
        if (_zoomScript is null && await App.Shield.Ask(this, "zoom", new() { ["factor"] = zoom }) is not null) return;
        // Without Tuff Shield, the page is told to draw itself larger.
        var script = PageScripts.Zoom(zoom);
        await core.ExecuteScriptAsync(script);
        if (_zoomScript is { } old) core.RemoveScriptToExecuteOnDocumentCreated(old);
        // For the next pages of this site, before they draw.
        _zoomScript = zoom == 1 ? null : await core.AddScriptToExecuteOnDocumentCreatedAsync(script);
    }

    // Pages it opens

    private async void NewWindow(CoreWebView2NewWindowRequestedEventArgs e)
    {
        if (!e.IsUserInitiated && App.Settings.Current.Privacy.BlockPopups && !App.Sites.Allows(Tab.Url, "popups", IsPrivate))
        {
            e.Handled = true;
            Window.Toast("macwindow", "Pop-up blocked", "Allow", () => { App.Sites.Set(Tab.Url, "popups", "allow", IsPrivate); if (Addresses.IsWebPage(e.Uri)) Window.Browser.NewTab(e.Uri, opener: Tab); });
            return;
        }
        // Shift+click: the link in a card over the page. Not for a jump within this page, nor from the card itself.
        if (e.IsUserInitiated && Views.IsShiftDown && !Views.IsCtrlDown && !Keyboard.MiddleClickedJustNow && !e.WindowFeatures.HasSize && Addresses.IsWebPage(e.Uri) && Window.Peeked != this)
        {
            e.Handled = true;
            var url = e.Uri;
            App.OnUi(() => { if (Addresses.IsSamePage(url, Tab.Url)) Navigate(url); else Window.Peek(url); });
            return;
        }
        var deferral = e.GetDeferral();
        try
        {
            if (Window.WebApp is not null && !await Window.LeavePeek()) { e.Handled = true; return; }
            // A click with Ctrl or the middle button opens behind; with Shift as well, in front.
            var behind = (Views.IsCtrlDown || Keyboard.MiddleClickedJustNow) != App.Settings.Current.Tabs.ForegroundLinks
                ? !Views.IsShiftDown && !e.WindowFeatures.HasSize && (Views.IsCtrlDown || Keyboard.MiddleClickedJustNow) : false;
            var address = e.Uri is "about:blank" or "" ? null : e.Uri;
            // It gets its web view before it's shown, or that would load the address by itself, and the page that opened it would lose touch with it.
            var page = Window.WebApp is not null ? Window.PeekPopup(address) : Window.Wake(Window.Browser.NewTab(address, select: false, opener: Tab), navigate: false);
            if (Window.WebApp is null && !behind) Window.Browser.Select(page.Tab);
            if (await page.Ready is { } core) e.NewWindow = core;
            if (e.Uri is "about:blank" or "") page.Painted();
            e.Handled = true;
        }
        finally { deferral.Complete(); }
    }
}
