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
        "back", "forward", "reload", "print", "copyLinkLocation", "copyLinkToHighlight", "reopenInIEMode", "openImageInNewTab"];

    private static readonly Dictionary<string, string> s_symbols = new()
    {
        ["cut"] = "scissors", ["copy"] = "doc.on.doc", ["paste"] = "doc.on.clipboard", ["pasteAndMatchStyle"] = "doc.on.clipboard", ["undo"] = "arrow.uturn.backward",
        ["selectAll"] = "textformat", ["saveAs"] = "square.and.arrow.down", ["saveImageAs"] = "square.and.arrow.down", ["copyImage"] = "photo", ["copyImageLocation"] = "link",
        ["saveLinkAs"] = "square.and.arrow.down", ["saveMediaAs"] = "square.and.arrow.down", ["pictureInPicture"] = "pip", ["emoji"] = "sparkles",
    };

    public static async void Show(Page page, CoreWebView2ContextMenuRequestedEventArgs e)
    {
        e.Handled = true;
        var deferral = e.GetDeferral();
        var window = page.Window;
        var target = e.ContextMenuTarget;
        var browser = window.Browser;
        var menu = new Menu(window);
        var chosen = -1;
        var closed = new TaskCompletionSource();

        if (target.HasLinkUri && target.LinkUri is { Length: > 0 } link)
        {
            menu.Item("Open Link in New Tab", "plus", () => browser.NewTab(link, select: App.Settings.Current.Tabs.ForegroundLinks, opener: page.Tab))
                .Item("Open Link in Split View", "rectangle.split.2x1", () => window.OpenBeside(link))
                .Item("Open Link in Peek", "eye", () => window.Peek(link), enabled: window.Peeked != page && Addresses.IsWebPage(link))
                .Item("Open Link in New Window", "macwindow.badge.plus", () => App.NewWindow(browser.IsPrivate).Open(link))
                .Item("Open Link in Incognito Window", "eyeglasses", () => App.NewWindow(isPrivate: true).Open(link), enabled: !browser.IsPrivate || true)
                .Line()
                .Item("Copy Link", "link", () => Copy(link));
            if (App.Cleaner.Clean(link) is { } clean) menu.Item("Copy Clean Link", "link", () => Copy(clean));
            if (target.HasLinkText && target.LinkText is { Length: > 0 } words) menu.Item("Copy Link Text", "textformat", () => Copy(words));
            menu.Line();
        }
        if (target.Kind == CoreWebView2ContextMenuTargetKind.Image && target.HasSourceUri)
        {
            var source = target.SourceUri;
            menu.Item("Open Image in New Tab", "photo", () => browser.NewTab(source, opener: page.Tab));
        }
        if (target.HasSelection && target.SelectionText.Trim() is { Length: > 0 } text)
        {
            var shown = text.Length > 24 ? text[..24].TrimEnd() + "…" : text;
            menu.Item($"Search for “{shown.ReplaceLineEndings(" ")}”", "magnifyingglass", async () =>
            {
                var url = await App.Core.Try("search.url", new() { ["engine"] = App.Settings.Current.General.SearchEngine, ["template"] = App.Settings.Current.Search.CustomTemplate, ["query"] = text });
                if (url?.GetValue<string>() is { } address) browser.NewTab(address, opener: page.Tab);
            });
        }
        if (target.Kind == CoreWebView2ContextMenuTargetKind.Page && !target.HasLinkUri && !target.HasSelection && !target.IsEditable)
        {
            menu.Command("back", enabled: page.Tab.CanGoBack).Command("forward", enabled: page.Tab.CanGoForward).Command("reload").Line();
        }
        foreach (var item in e.MenuItems) Add(menu, item, id => chosen = id);
        if (target.Kind == CoreWebView2ContextMenuTargetKind.Page && !target.HasSelection && !target.IsEditable && !page.IsInternal)
            menu.Line().Command("bookmark").Command("copyLink").Command("print").Command("viewSource");
        if (App.Settings.Current.Advanced.WebInspector) menu.Line().Item("Inspect", "hammer", () => page.Core?.OpenDevToolsWindow());

        menu.Closed += () => App.OnUi(() => closed.TrySetResult());
        // The page may have moved on while this was put together.
        menu.Show(page.View, new(e.Location.X, e.Location.Y));
        await closed.Task;
        if (chosen >= 0) e.SelectedCommandId = chosen;
        deferral.Complete();
    }

    private static void Add(Menu menu, CoreWebView2ContextMenuItem item, Action<int> choose)
    {
        if (item.Kind == CoreWebView2ContextMenuItemKind.Separator) { menu.Line(); return; }
        if (s_left.Contains(item.Name)) return;
        // Windows menus mark the underlined letter with "&".
        var label = item.Label.Replace("&&", "\u0001").Replace("&", "").Replace('\u0001', '&');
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
        Clipboard.SetContentWithOptions(data, new ClipboardContentOptions { IsAllowedInHistory = !isSecret, IsRoamable = !isSecret });
    }
}
