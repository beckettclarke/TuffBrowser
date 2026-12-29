using System.Text.Json.Nodes;
using Microsoft.Web.WebView2.Core;
using Tuff.Model;

namespace Tuff;

/// <summary>The browser process every tab shares, and how web views are set up. One WebView2 profile per Tuff profile.</summary>
public sealed class Engine
{
    private Task<CoreWebView2Environment>? _environment;

    /// <summary>The browser process went away, and every page with it.</summary>
    public event Action? Lost;

    /// <summary>One that couldn't be made is tried again: the last Tuff's browser may still have had the folder, or WebView2 has been installed since.</summary>
    public Task<CoreWebView2Environment> Environment => _environment is { IsFaulted: false, IsCanceled: false } made ? made : _environment = Create();

    public static string? InstalledVersion
    {
        get
        {
            try { return CoreWebView2Environment.GetAvailableBrowserVersionString(); }
            catch (Exception) { return null; }  // WebView2 isn't installed.
        }
    }

    private async Task<CoreWebView2Environment> Create()
    {
        var options = new CoreWebView2EnvironmentOptions { AreBrowserExtensionsEnabled = true, ExclusiveUserDataFolderAccess = true };
        // Tuff's own pages. Only the views made for them answer it (`InternalView`), so a website that tries gets nothing.
        // The list has to be set: reading it gives a copy, and adding to that does nothing.
        options.CustomSchemeRegistrations = [new CoreWebView2CustomSchemeRegistration(InternalPages.Scheme) { HasAuthorityComponent = true, TreatAsSecure = 1 }];
        if (App.Settings.Current.Privacy.Autoplay == AutoplayPolicy.Allow) options.AdditionalBrowserArguments = "--autoplay-policy=no-user-gesture-required";
        if (System.Environment.GetEnvironmentVariable("TUFF_BROWSER_ARGS") is { Length: > 0 } more) options.AdditionalBrowserArguments += " " + more;
        var environment = await CoreWebView2Environment.CreateWithOptionsAsync(null, Paths.Browser, options);
        environment.BrowserProcessExited += (_, e) =>
        {
            Log.Write($"The browser process left: {e.BrowserProcessExitKind}");
            _environment = null;
            SessionCookies.Reset();
            if (e.BrowserProcessExitKind == CoreWebView2BrowserProcessExitKind.Failed) Lost?.Invoke();
        };
        Log.Write($"WebView2 {environment.BrowserVersionString}");
        return environment;
    }

    /// <summary>A web view's page is gone, with its own process or the browser's. The others (the graphics', a frame's) come back by themselves.</summary>
    public static bool EndsPage(CoreWebView2ProcessFailedEventArgs e) => e.ProcessFailedKind is CoreWebView2ProcessFailedKind.RenderProcessExited or CoreWebView2ProcessFailedKind.BrowserProcessExited;

    /// <summary>Calls DevTools. What waits for this goes on only after WebView2 is done with the answer: it hands answers out from the
    /// middle of its list of calls, and crashes if the view is closed there, which .NET would otherwise do on the spot.</summary>
    public static async Task<string> Devtools(CoreWebView2 core, string method, string parameters = "{}")
    {
        try { return await core.CallDevToolsProtocolMethodAsync(method, parameters); }
        finally { await Task.Yield(); }
    }

    /// <summary>Runs the body of an async function in a world of the app's own, which the page can't see or change. It answers with text.</summary>
    public static async Task<string?> Run(CoreWebView2 core, string world, string code)
    {
        var frame = JsonNode.Parse(await Devtools(core, "Page.getFrameTree"))!["frameTree"]!["frame"]!["id"]!.GetValue<string>();
        var id = JsonNode.Parse(await Devtools(core, "Page.createIsolatedWorld", new JsonObject { ["frameId"] = frame, ["worldName"] = world }.ToJsonString()))!["executionContextId"]!.GetValue<int>();
        var answer = JsonNode.Parse(await Devtools(core, "Runtime.evaluate", new JsonObject { ["expression"] = $"(async () => {{ {code}\n }})()", ["contextId"] = id, ["awaitPromise"] = true, ["returnByValue"] = true }.ToJsonString()));
        if (answer?["exceptionDetails"] is { } wrong) throw new IOException(wrong["exception"]?["description"]?.GetValue<string>() ?? wrong["text"]?.GetValue<string>() ?? "It failed.");
        return answer?["result"]?["value"] is JsonValue value && value.TryGetValue<string>(out var said) ? said : null;
    }

    /// <summary>`ProfileName` is the profile's ID, so renaming one keeps its cookies.</summary>
    public static CoreWebView2ControllerOptions Options(CoreWebView2Environment environment, Profile profile)
    {
        var options = environment.CreateCoreWebView2ControllerOptions();
        options.ProfileName = profile.Id.ToString("N");
        options.IsInPrivateModeEnabled = profile.IsPrivate;
        // Keys reach this app's message loop before the page (`Keyboard`), or shortcuts would stop working in pages.
        options.AllowHostInputProcessing = true;
        return options;
    }

    /// <summary>What the browser calls itself when it isn't told otherwise.</summary>
    public static string? OwnUserAgent { get; private set; }

    public static void Configure(CoreWebView2 core, bool isInternal)
    {
        var settings = App.Settings.Current;
        var s = core.Settings;
        s.AreBrowserAcceleratorKeysEnabled = false;
        s.AreDefaultScriptDialogsEnabled = false;
        s.IsStatusBarEnabled = false;
        s.IsBuiltInErrorPageEnabled = false;
        s.IsPasswordAutosaveEnabled = false;
        s.IsGeneralAutofillEnabled = false;
        s.AreHostObjectsAllowed = false;
        s.IsSwipeNavigationEnabled = settings.Advanced.SwipeNavigation && !isInternal;
        s.AreDevToolsEnabled = settings.Advanced.WebInspector;
        s.IsScriptEnabled = settings.Privacy.JavaScript || isInternal;
        s.IsReputationCheckingRequired = settings.Privacy.FraudWarnings;
        OwnUserAgent ??= s.UserAgent;
        if (BrowserVersions.UserAgent(settings.Advanced.UserAgent, settings.Advanced.CustomUserAgent, DateTime.Now) is { } agent) s.UserAgent = agent;
        Style(core);
    }

    /// <summary>Settings that belong to the profile, and can change while pages are open.</summary>
    public static void Style(CoreWebView2 core)
    {
        var settings = App.Settings.Current;
        core.Profile.PreferredColorScheme = settings.Theme.PageAppearance switch
        {
            AppearanceMode.Light => CoreWebView2PreferredColorScheme.Light,
            AppearanceMode.Dark => CoreWebView2PreferredColorScheme.Dark,
            _ => CoreWebView2PreferredColorScheme.Auto,
        };
        core.Profile.PreferredTrackingPreventionLevel = settings.Privacy.BlockCrossSiteCookies
            ? CoreWebView2TrackingPreventionLevel.Balanced : CoreWebView2TrackingPreventionLevel.None;
    }
}
