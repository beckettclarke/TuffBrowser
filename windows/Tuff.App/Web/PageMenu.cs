using System.Runtime.InteropServices;
using Microsoft.Web.WebView2.Core;
using Tuff.Model;
using Windows.ApplicationModel.DataTransfer;

namespace Tuff;

/// <summary>The right-click menu of a page: WebView2's own items, which keep their actions, in Tuff's menu, with Tuff's added.</summary>
public static class PageMenu
{
    // WebView2's names for items Tuff has its own of, or that open something of Edge's.
    private static readonly HashSet<string> s_left = ["openLinkInNewTab", "openLinkInNewWindow", "openLinkInNewInPrivateWindow", "createQrCode", "share", "webCapture", "webSelect", "readAloud",
        "openLinkInSplitWindow", "openLinkAs", "sendTabToSelf", "addPageToCollections", "translate", "other", "searchWebFor", "openLinkInSidebar", "moreTools", "inspectElement",
        "back", "forward", "reload", "print", "copyLinkLocation", "saveAs", "copyLinkToHighlight", "reopenInIEMode", "openImageInNewTab"];

    private static readonly Dictionary<string, string> s_symbols = new()
    {
        ["cut"] = "scissors", ["copy"] = "doc.on.doc", ["paste"] = "doc.on.clipboard", ["pasteAndMatchStyle"] = "doc.on.clipboard", ["undo"] = "arrow.uturn.backward",
        ["selectAll"] = "textformat", ["saveImageAs"] = "square.and.arrow.down", ["copyImage"] = "photo", ["copyImageLocation"] = "link",
        ["saveLinkAs"] = "square.and.arrow.down", ["saveMediaAs"] = "square.and.arrow.down", ["pictureInPicture"] = "pip", ["emoji"] = "sparkles",
    };

    // Its names for them, where Tuff's are others.
    private static readonly Dictionary<string, string> s_titles = new()
    {
        ["saveImageAs"] = "Save Image As…", ["copyImage"] = "Copy Image", ["copyImageLocation"] = "Copy Image Address", ["saveLinkAs"] = "Save Linked File As…", ["saveMediaAs"] = "Save Video As…",
        ["pasteAndMatchStyle"] = "Paste and Match Style", ["selectAll"] = "Select All", ["pictureInPicture"] = "Picture in Picture", ["emoji"] = "Emoji & Symbols",
    };

    public static async void Show(Page page, CoreWebView2ContextMenuRequestedEventArgs e)
    {
        if (App.Settings.Current.Behavior.NativeContextMenu) return;
        e.Handled = true;
        var deferral = e.GetDeferral();
        // Without it, the page would wait for this menu and never ask for another.
        try { await Choose(page, e); }
        catch (Exception error) { Log.Write($"The page’s menu: {error}"); }
        finally { deferral.Complete(); }
    }

    private static async Task Choose(Page page, CoreWebView2ContextMenuRequestedEventArgs e)
    {
        var window = page.Window;
        var target = e.ContextMenuTarget;
        var browser = window.Browser;
        var menu = new Menu(window);
        var chosen = -1;
        var closed = new TaskCompletionSource();

        // As on the Mac, related items are a row of icons at the top.
        var icons = new List<(string, string, Action, string?, bool)>();
        void Command(string id, bool enabled = true) => icons.Add((Commands.Get(id).Title, Commands.Get(id).Symbol!, () => window.Run(id), App.Shortcuts.Keys(id), enabled));
        if (target.Kind == CoreWebView2ContextMenuTargetKind.Page && !target.HasLinkUri && !target.HasSelection && !target.IsEditable)
        {
            Command("back", page.Tab.CanGoBack);
            Command("forward", page.Tab.CanGoForward);
            Command(page.Tab.IsLoading ? "stop" : "reload");
        }
        else
        {
            foreach (var item in e.MenuItems.Where(i => i.Name is "cut" or "copy" or "paste"))
                icons.Add((Label(item), s_symbols[item.Name], () => chosen = item.CommandId, item.ShortcutKeyDescription is { Length: > 0 } keys ? keys : null, item.IsEnabled));
            if (icons.Count < 2) icons.Clear();
        }
        var inIcons = target.IsEditable && icons.Count > 1;
        if (icons.Count > 0) menu.Icons([.. icons]).Line();

        if (target.HasLinkUri && target.LinkUri is { Length: > 0 } link)
        {
            if (window.WebApp is not null) menu.Item("Open Link in Tuff", "arrow.up.forward.square", () => WebApps.OpenInTuff(link)).Item("Open Link in Peek", "eye", () => window.Peek(link), enabled: window.Peeked != page && Addresses.IsWebPage(link));
            else menu.Item("Open Link in New Tab", "plus", () => browser.NewTab(link, select: App.Settings.Current.Tabs.ForegroundLinks, opener: page.Tab))
                .Item("Open Link in Split View", "rectangle.split.2x1", () => window.OpenBeside(link))
                .Item("Open Link in Peek", "eye", () => window.Peek(link), enabled: window.Peeked != page && Addresses.IsWebPage(link))
                .Item("Open Link in New Window", "macwindow.badge.plus", () => App.NewWindow(browser.IsPrivate, isEmpty: true).Open(link))
                .Item("Open Link in Incognito Window", "eyeglasses", () => App.NewWindow(isPrivate: true, isEmpty: true).Open(link));
            if (window.WebApp is null && !browser.IsPrivate && browser.Spaces.Count > 1)
                menu.Sub("Open Link in Space", "square.on.square", sub => { foreach (var space in browser.Spaces) sub.Item(space.Name, space.Icon, () => browser.NewTab(link, select: false, space: space)); });
            menu.Line()
                .Item("Copy Link", "link", () => Copy(link));
            if (App.Cleaner.Clean(link) is { } clean) menu.Item("Copy Clean Link", "link", () => Copy(clean));
            if (target.HasLinkText && target.LinkText is { Length: > 0 } words) menu.Item("Copy Link Text", "textformat", () => Copy(words));
            menu.Line();
        }
        if (target.Kind == CoreWebView2ContextMenuTargetKind.Image && target.HasSourceUri)
        {
            var source = target.SourceUri;
            menu.Item(window.WebApp is null ? "Open Image in New Tab" : "Open Image in Tuff", "photo", () => browser.NewTab(source, opener: page.Tab))
                .Item("Download Image", "square.and.arrow.down", () => window.Download(source))
                .Sub("Download Image As", null, sub =>
                {
                    sub.Item(ImageConversion.EndingOf(source) is { } ending ? $"Original (.{ending})" : "Original", null, () => window.Download(source)).Line();
                    foreach (var (title, to, _) in ImageConversion.Formats) sub.Item(title, null, () => _ = ImageConversion.Save(page, source, to));
                });
        }
        if (target.HasSelection && target.SelectionText.Trim() is { Length: > 0 } text)
        {
            var shown = text.Length > 24 ? text[..24].TrimEnd() + "…" : text;
            menu.Item($"Search for “{shown.ReplaceLineEndings(" ")}”", "magnifyingglass", async () =>
            {
                var url = await App.Core.Try("search.url", new() { ["engine"] = App.Settings.Current.General.SearchEngine, ["template"] = App.Settings.Current.Search.CustomTemplate, ["query"] = text });
                if (url?.GetValue<string>() is { } address) browser.NewTab(address, opener: page.Tab);
            });
            if (Speech.IsSpeaking) menu.Item("Stop Speaking", "speaker.slash", Speech.Stop); else menu.Item("Start Speaking", "speaker.wave.2", () => Speech.Start(text));
        }
        foreach (var item in e.MenuItems) if (!inIcons || item.Name is not ("cut" or "copy" or "paste")) Add(menu, item, id => chosen = id);
        if (target.Kind == CoreWebView2ContextMenuTargetKind.Page && !target.HasLinkUri && !target.HasSelection && !target.IsEditable && !page.IsInternal)
        {
            menu.Command("savePage").Command("print").Command("reader", page.Card.Reader is null ? "Open in Reader Mode" : "Exit Reader Mode").Line();
            if (window.WebApp is not null) menu.Item("Open Page in Tuff", "arrow.up.forward.square", () => AppBar.Leave(window), AppBar.OpenKeys).Command("copyLink"); else menu.Command("bookmark").Command("copyLink").Command("installApp", enabled: !browser.IsPrivate && Addresses.Origin(page.Tab.Url) is not null).Line();
            if (page.Tab.Url is { } here && Addresses.IsWebPage(here) && !browser.IsPrivate && window.WebApp is null) menu.Sub("Send to Device", "paperplane", sub => { foreach (var device in Devices.Targets) sub.Item(device.Name, device.Symbol, () => Devices.Send(page.Tab, device)); });
            if (window.WebApp is null) menu.Line().Command("viewSource");
        }
        if (App.Settings.Current.Advanced.WebInspector) menu.Line().Item("Inspect", "hammer", () => page.Card.Inspect());

        menu.Closed += () => App.OnUi(() => closed.TrySetResult());
        // The page may have moved on while this was put together.
        menu.Show(page.View, new(e.Location.X, e.Location.Y));
        await closed.Task;
        if (chosen >= 0) e.SelectedCommandId = chosen;
    }

    /// <summary>Windows menus mark the underlined letter with "&".</summary>
    private static string Label(CoreWebView2ContextMenuItem item) => s_titles.GetValueOrDefault(item.Name) ?? item.Label.Replace("&&", "\u0001").Replace("&", "").Replace('\u0001', '&');

    private static void Add(Menu menu, CoreWebView2ContextMenuItem item, Action<int> choose)
    {
        if (item.Kind == CoreWebView2ContextMenuItemKind.Separator) { menu.Line(); return; }
        if (s_left.Contains(item.Name)) return;
        var label = Label(item);
        if (item.Kind == CoreWebView2ContextMenuItemKind.Submenu) { menu.Sub(label, null, sub => { foreach (var child in item.Children) Add(sub, child, choose); }); return; }
        var id = item.CommandId;
        var isTicked = item.Kind is CoreWebView2ContextMenuItemKind.CheckBox or CoreWebView2ContextMenuItemKind.Radio && item.IsChecked;
        menu.Item(label, s_symbols.GetValueOrDefault(item.Name), () => choose(id), item.ShortcutKeyDescription is { Length: > 0 } keys ? keys : null, item.IsEnabled, isTicked);
    }

    /// <param name="isSecret">Kept out of Windows' clipboard history and other devices.</param>
    public static void Copy(string text, bool isSecret = false)
    {
        var data = new DataPackage();
        data.SetText(text);
        Put(() => Clipboard.SetContentWithOptions(data, new ClipboardContentOptions { IsAllowedInHistory = !isSecret, IsRoamable = !isSecret }), stays: !isSecret);
    }

    /// <summary>Only one program can have the clipboard at a time, and another may just have it.</summary>
    /// <param name="stays">Also once Tuff has quit.</param>
    public static void Put(Action copy, bool stays = true)
    {
        for (var tries = 0; ; tries++)
            try { copy(); break; }
            catch (COMException) when (tries < 5) { Thread.Sleep(20); }
            // What comes after a copy says that it worked.
            catch (COMException) { App.ActiveWindow?.Toast("exclamationmark.triangle", "Couldn’t copy: another app is using the clipboard"); throw; }
        if (stays) try { Clipboard.Flush(); } catch (Exception e) { Log.Write($"The clipboard: {e.Message}"); }
    }

    /// <summary>What's there to paste, unless another program has the clipboard.</summary>
    public static DataPackageView? Pasted()
    {
        try { return Clipboard.GetContent(); }
        catch (Exception e) when (e is COMException or UnauthorizedAccessException) { Log.Write($"The clipboard: {e.Message}"); return null; }
    }
}
