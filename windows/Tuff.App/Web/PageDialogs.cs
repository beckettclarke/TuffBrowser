using Microsoft.Web.WebView2.Core;
using Tuff.Model;

namespace Tuff;

/// <summary>What pages ask the user: `alert` and its kind, sign-ins, permissions, opening other apps. All on Tuff's card.</summary>
public static class PageDialogs
{
    /// <summary>One from a tab out of sight waits till the user goes there. Only leaving the page brings it to the front, as that's something the user just did.</summary>
    public static async Task Script(Page page, CoreWebView2ScriptDialogOpeningEventArgs e)
    {
        // Answered as if cancelled, except that it may be left.
        if (page.BlocksDialogs) { if (e.Kind == CoreWebView2ScriptDialogKind.Beforeunload) e.Accept(); return; }
        var deferral = e.GetDeferral();
        try
        {
            if (e.Kind == CoreWebView2ScriptDialogKind.Beforeunload) { if (page.Window.Peeked != page && !page.Window.Browser.VisibleTabs.Contains(page.Tab)) page.Window.Browser.Select(page.Tab); }
            else if (!await page.Shown() || page.BlocksDialogs) return;
            await Ask(page.Window, Addresses.DisplayHost(e.Uri), page.Tab.FaviconUrl, e, page);
        }
        catch (Exception x) when (IsGone(x)) { }
        finally { Finish(deferral); }
    }

    /// <summary>For a page that isn't a tab's.</summary>
    public static async Task Script(MainWindow window, string who, string? icon, CoreWebView2ScriptDialogOpeningEventArgs e)
    {
        var deferral = e.GetDeferral();
        try { await Ask(window, who, icon, e); }
        catch (Exception x) when (IsGone(x)) { }
        finally { Finish(deferral); }
    }

    /// <summary>The page may have closed while its question waited.</summary>
    private static void Finish(Windows.Foundation.Deferral deferral)
    {
        try { deferral.Complete(); }
        catch (Exception e) when (IsGone(e)) { }
    }

    private static bool IsGone(Exception e) => e is System.Runtime.InteropServices.COMException or InvalidOperationException;

    private static async Task Ask(MainWindow window, string who, string? icon, CoreWebView2ScriptDialogOpeningEventArgs e, Page? page = null)
    {
        var message = e.Message.Length > 3000 ? e.Message[..3000] + "…" : e.Message;
        if (e.Kind == CoreWebView2ScriptDialogKind.Beforeunload)
        {
            if (await window.Prompts.Present(Leave(icon, who))) e.Accept();
            return;
        }
        var result = await window.Prompts.Ask(new Prompt
        {
            IsPageDialog = true, Symbol = "bubble.left", IconUrl = icon, Title = $"{who} says", Message = message, Confirm = "OK",
            Cancel = e.Kind == CoreWebView2ScriptDialogKind.Alert ? null : "Cancel",
            Fields = e.Kind == CoreWebView2ScriptDialogKind.Prompt ? [new("", e.DefaultText)] : [],
            Checkbox = page is not null && ++page.Dialogs > 1 ? "Don’t let this page show more dialogs" : null,
        });
        if (result.Checked && page is not null) page.BlocksDialogs = true;
        if (!result.Confirmed) return;
        if (result.Fields.Length > 0) e.ResultText = result.Fields[0];
        e.Accept();
    }

    private static Prompt Leave(string? icon, string who) => new()
    {
        Symbol = "exclamationmark.triangle", IconUrl = icon, Title = "Leave this page?", Subtitle = who, Message = "Changes you made may not be saved.", Confirm = "Leave", Cancel = "Stay", Destructive = true,
    };

    /// <summary>For a page that's about to be closed.</summary>
    public static Task<bool> MayLeave(Page page) => page.Window.Prompts.Present(Leave(page.Tab.FaviconUrl, Addresses.DisplayHost(page.Tab.Url ?? "")));

    private static (string Key, string Symbol, string Wants)? Describe(CoreWebView2PermissionKind kind) => kind switch
    {
        CoreWebView2PermissionKind.Camera => ("camera", "video", "use your camera"),
        CoreWebView2PermissionKind.Microphone => ("microphone", "mic", "use your microphone"),
        CoreWebView2PermissionKind.Geolocation => ("geolocation", "location", "know your location"),
        CoreWebView2PermissionKind.Notifications => ("notifications", "bell", "send you notifications"),
        CoreWebView2PermissionKind.ClipboardRead => ("clipboard", "doc.on.clipboard", "see what you’ve copied"),
        CoreWebView2PermissionKind.MultipleAutomaticDownloads => ("downloads", "arrow.down.to.line", "download several files"),
        CoreWebView2PermissionKind.FileReadWrite => ("files", "folder", "change files you choose"),
        CoreWebView2PermissionKind.LocalFonts => ("fonts", "textformat", "see your fonts"),
        CoreWebView2PermissionKind.MidiSystemExclusiveMessages => ("midi", "music.note", "control your MIDI devices"),
        CoreWebView2PermissionKind.WindowManagement => ("windows", "macwindow", "place windows on your screens"),
        CoreWebView2PermissionKind.LocalNetwork or CoreWebView2PermissionKind.LoopbackNetwork => ("network", "network", "connect to devices on your network"),
        _ => null,
    };

    public static async Task Permission(Page page, CoreWebView2PermissionRequestedEventArgs e)
    {
        // Tuff keeps the answers itself (`Sites`), so they show in settings and work the same for every kind.
        e.SavesInProfile = false;
        e.Handled = true;
        if (Describe(e.PermissionKind) is not { } wanted) { e.State = CoreWebView2PermissionState.Default; return; }
        var (key, symbol, wants) = wanted;
        if (App.Sites.Get(e.Uri, key, page.IsPrivate) is { } known) { e.State = known == "allow" ? CoreWebView2PermissionState.Allow : CoreWebView2PermissionState.Deny; return; }
        if (key == "geolocation" && App.Settings.Current.Privacy.BlockLocationRequests) { e.State = CoreWebView2PermissionState.Deny; return; }
        var deferral = e.GetDeferral();
        try
        {
            if (!await page.Shown()) return;
            var result = await Ask(page.Window, Addresses.DisplayHost(e.Uri), symbol, wants);
            e.State = result.Confirmed ? CoreWebView2PermissionState.Allow : CoreWebView2PermissionState.Deny;
            // Sites ask for notifications once and then not again, so that answer is always kept.
            if (result.Checked || key == "notifications") App.Sites.Set(e.Uri, key, result.Confirmed ? "allow" : "block", page.IsPrivate);
        }
        finally { Finish(deferral); }
    }

    /// <summary>The same question and answers, for `PageSpeech`.</summary>
    /// <param name="who">Whose page it is, when that's an extension.</param>
    public static async Task<bool> MayUseMicrophone(MainWindow window, string url, string? who)
    {
        var (key, symbol, wants) = Describe(CoreWebView2PermissionKind.Microphone)!.Value;
        if (App.Sites.Get(url, key, window.Browser.IsPrivate) is { } known) return known == "allow";
        var result = await Ask(window, who ?? Addresses.DisplayHost(url), symbol, wants);
        if (result.Checked) App.Sites.Set(url, key, result.Confirmed ? "allow" : "block", window.Browser.IsPrivate);
        return result.Confirmed;
    }

    private static Task<PromptResult> Ask(MainWindow window, string who, string symbol, string wants) => window.Prompts.Ask(new Prompt
    {
        Symbol = symbol, SymbolColor = new(64, 143, 250), Title = $"{who} wants to {wants}", Confirm = "Allow", Cancel = "Don’t Allow",
        Checkbox = window.Browser.IsPrivate ? "Remember while Incognito is open" : "Remember for this site", IsChecked = App.Settings.Current.Privacy.RememberMediaPermissions,
    });

    public static async Task SignIn(Page page, CoreWebView2BasicAuthenticationRequestedEventArgs e)
    {
        var deferral = e.GetDeferral();
        try
        {
            if (!await page.Shown()) { e.Cancel = true; return; }
            var result = await page.Window.Prompts.Ask(new Prompt
            {
                Symbol = "key", Title = $"Sign in to {Addresses.DisplayHost(e.Uri)}", Confirm = "Sign In", Fields = [new("User name"), new("Password", Secure: true)],
                Note = e.Uri.StartsWith("http:", StringComparison.OrdinalIgnoreCase) ? "This connection isn’t encrypted. Others on the network could read your password." : null,
            });
            if (result.Confirmed) (e.Response.UserName, e.Response.Password) = (result.Fields[0], result.Fields[1]);
            else e.Cancel = true;
        }
        finally { Finish(deferral); }
    }

    public static async Task OpenApp(Page page, CoreWebView2LaunchingExternalUriSchemeEventArgs e)
    {
        e.Cancel = true;
        if (!Uri.TryCreate(e.Uri, UriKind.Absolute, out var uri)) return;
        // Nothing starts before its add sheet is answered.
        if (Torrents.Open(page.Window, e.Uri)) return;
        var origin = string.IsNullOrEmpty(e.InitiatingOrigin) ? page.Tab.Url : e.InitiatingOrigin;
        var app = await Windows.System.Launcher.FindUriSchemeHandlersAsync(uri.Scheme) is { Count: > 0 } found ? found[0].DisplayInfo.DisplayName : null;
        if (!App.Sites.Allows(origin, "app:" + uri.Scheme, page.IsPrivate))
        {
            if (!await page.Shown()) return;
            var result = await page.Window.Prompts.Ask(new Prompt
            {
                Symbol = "arrow.up.forward.app", Title = $"Open {app ?? "another app"}?", Message = $"{Addresses.DisplayHost(origin ?? "")} wants to open a “{uri.Scheme}” link.",
                Confirm = "Open", Checkbox = page.IsPrivate ? "Always, while Incognito is open" : "Always for this site",
            });
            if (!result.Confirmed) return;
            if (result.Checked) App.Sites.Set(origin, "app:" + uri.Scheme, "allow", page.IsPrivate);
        }
        await Windows.System.Launcher.LaunchUriAsync(uri);
    }
}
