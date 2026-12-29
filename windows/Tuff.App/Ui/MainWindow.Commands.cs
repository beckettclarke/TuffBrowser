using System.Text.Json.Nodes;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Tuff.Model;
using Windows.ApplicationModel.DataTransfer;

namespace Tuff;

/// <summary>What the commands do (`Commands.All`): the menus, shortcuts and command bar all end up here.</summary>
public sealed partial class MainWindow
{
    public async void Run(string id)
    {
        var (browser, tab, page) = (Browser, Browser.SelectedTab, SelectedPage);
        // What's about a page is about the one in the card, when there is one.
        if (Peeked is not null && (id is "reload" or "reloadHard" or "stop" or "back" or "forward" or "find" or "findNext" or "findPrevious" or "print" or "savePage" or "copyLink" or "copyCleanLink" or "copyMarkdown" or "devTools" || id.StartsWith("zoom", StringComparison.Ordinal))) (tab, page) = (FrontPage?.Tab, FrontPage);
        OpenMenu?.Hide();
        if (WebApp is not null)
        {
            if (!AppBar.Allows(id)) return;
            if (id is "quit" || id is "closeTab" && Peeked is null) id = "closeWindow";
        }
        if (id.StartsWith("tab", StringComparison.Ordinal) && int.TryParse(id[3..], out var number)) { browser.SelectNumber(number); return; }
        if (id.StartsWith("space", StringComparison.Ordinal) && int.TryParse(id[5..], out number)) { browser.SwitchSpace(number - 1); return; }
        switch (id)
        {
            case "newTab":
                // An empty tab of its own, if the user likes that in this layout; the bar then fills it.
                var tabs = App.Settings.Current.Tabs;
                if ((IsHorizontal ? tabs.NewTabPageHorizontal : tabs.NewTabPageVertical) && tab is not { IsBlank: true, Page: null }) browser.NewTab(null);
                _bar.Open(BarMode.NewTab);
                break;
            case "openLocation": _bar.Open(tab is null or { IsBlank: true } ? BarMode.NewTab : BarMode.EditCurrent); break;
            case "split": _bar.Open(BarMode.SplitTab); break;
            case "newWindow": App.NewWindow(); break;
            case "newIncognito": App.NewWindow(isPrivate: true); break;
            case "newSpace": SpaceEditor.Show(this, browser.AddSpace()); break;
            case "newFolder": NameNew(browser.AddFolder()); break;
            case "openFile": if (await Pickers.Open(this) is { } file) browser.NewTab(new Uri(file).AbsoluteUri); break;
            case "peekClose": ClosePeek(); break;
            case "peekKeep": KeepPeek(); break;
            case "peekSplit": KeepPeek(split: true); break;
            case "closeTab" when Peeked is not null && _bar.Visibility != Visibility.Visible: ClosePeek(); break;
            case "closeTab":
                if (_bar.Visibility == Visibility.Visible) _bar.Close();
                else if (tab is not null) browser.Close(browser.MarkedCount > 1 ? browser.Together(browser.TabsOf(browser.CurrentSpace).First(browser.IsMarked)) : [tab]);
                // The Mac app stays open without a window. Here one press too many would quit Tuff.
                else if (App.Windows.Count > 1) await AskToClose("closeTab with no tab");
                else Toast("xmark", "No tab to close", "Close Window", () => Run("closeWindow"));
                break;
            case "closeWindow": await AskToClose(id); break;
            case "reopenTab": if (browser.ReopenClosedTab() is null) Toast("arrow.uturn.backward", "No closed tabs to reopen"); break;
            case "reopenWindow": if (App.ClosedWindows.FirstOrDefault() is { Open: { } reopen }) reopen(); else Toast("macwindow", "No closed windows to reopen"); break;
            case "savePage" when page?.Viewer.Save() == true: case "print" when page?.Viewer.Print() == true: break;
            case "find" or "findNext" or "findPrevious" when page?.Viewer.Find(id == "find" ? 0 : id == "findNext" ? 1 : -1) == true: break;
            case "savePage": if (page?.Core is { } saved) await saved.ShowSaveAsUIAsync(); break;
            case "import": OpenSettings("import"); break;
            case "installApp": await WebApps.Install(this); break;
            case "print": (page?.Card.Reader?.Core ?? page?.Core)?.ShowPrintUI(Microsoft.Web.WebView2.Core.CoreWebView2PrintDialogKind.Browser); break;

            case "find": page?.Card.Find(); break;
            case "findNext": page?.Card.Find(1); break;
            case "findPrevious": page?.Card.Find(-1); break;
            case "copyLink": if (tab?.Url is { } link) { PageMenu.Copy(link); Toast("link", "Link copied"); } break;
            case "copyCleanLink": if (tab?.Url is { } full) { PageMenu.Copy(App.Cleaner.Clean(full) ?? full); Toast("link", "Clean link copied"); } break;
            case "copyMarkdown": if (tab?.Url is { } url) { PageMenu.Copy($"[{tab.DisplayTitle.Replace("[", "\\[").Replace("]", "\\]")}]({url})"); Toast("link", "Markdown link copied"); } break;
            case "pasteAndGo": await PasteAndGo(); break;

            case "toggleSidePanel": Panel.ToggleLast(); break;
            case "toggleSidebar":
                if (IsHorizontal) break;
                browser.SidebarVisible = !browser.SidebarVisible;
                _peeking = false;
                ArrangeChrome(animated: true);
                browser.Edited();
                break;
            case "toggleTopBar": App.Settings.Update(s => s.Behavior.HideTopBar = !s.Behavior.HideTopBar); break;
            case "toggleLayout": App.Settings.Update(s => { if (browser.IsPrivate) s.Tabs.IncognitoLayout = Other(s.Tabs.IncognitoLayout); else s.Tabs.Layout = Other(s.Tabs.Layout); }); break;
            case "splitFocus": browser.FocusOtherPane(); break;
            case "splitSwap": browser.SwapSplit(); break;
            case "splitClose": browser.CloseSplit(); break;
            case "reload": if (page is null && tab is { IsBlank: false }) Wake(tab); else page?.Reload(); break;
            case "reloadHard": page?.Reload(fromOrigin: true); break;
            case "stop": page?.Stop(); break;
            case "viewSource": if (Addresses.IsWebPage(tab?.Url)) browser.NewTab("view-source:" + tab!.Url, opener: tab); break;
            case "reader": if (page?.Card.Reader is not null) page.Card.CloseReader(); else if (page is not null) await Reader.Open(page); break;
            case "zoomReset" or "zoomIn" or "zoomOut" when page?.Card.Reader is not null: Reader.Resize(id == "zoomIn" ? 1 : id == "zoomOut" ? -1 : 0); break;
            case "zoomReset" or "zoomIn" or "zoomOut" when page?.Viewer.Zoom(id == "zoomIn" ? 1 : id == "zoomOut" ? -1 : 0) == true: break;
            case "zoomReset": page?.ChooseZoom(App.Settings.Current.Advanced.DefaultZoom); break;
            case "zoomIn": page?.ZoomBy(1); break;
            case "zoomOut": page?.ZoomBy(-1); break;
            case "fullScreen": ToggleFullScreen(); break;
            case "screenshot": case "screenshotVisible": if (page?.Core is not null) await Screenshots.Take(page, isWhole: id == "screenshot"); break;
            case "screenshotArea": if (page?.Core is not null) Screenshots.PickArea(page); break;
            case "translate":
                if (Addresses.IsWebPage(tab?.Url)) page?.Translation.Toggle();
                break;
            case "zap": if (page is not null && Addresses.IsWebPage(tab?.Url)) await Zapper.Start(page); break;
            case "share":
                try { if (Addresses.IsWebPage(tab?.Url)) Sharing.Show(this, tab!); }
                catch (Exception e) { Log.Write($"Sharing: {e}"); Toast("exclamationmark.triangle", "Windows’ share window didn’t open"); }
                break;
            case "pictureInPicture": if (page is not null) await Float(page); break;
            case "devTools": if (App.Settings.Current.Advanced.WebInspector) page?.Card.Inspect(toggle: true); break;

            case "back": page?.Back(); break;
            case "forward": page?.Forward(); break;
            case "history": case "downloads": case "bookmarks": OpenOwn(id); break;
            case "clearHistory": await ClearHistory(browser.CurrentProfile.Id.ToString()); break;
            case "bookmark": await BookmarkActions.BookmarkPage(this); break;
            case "bookmarksBar": App.Settings.Update(s => s.Tabs.ShowBookmarksBar = !s.Tabs.ShowBookmarksBar); break;

            case "newBookmarkFolder": await BookmarkActions.NewFolder(this); break;
            case "importBookmarks": OpenSettings("import"); break;
            case "exportBookmarks": if (await BookmarkActions.Export(this, BookmarkActions.ProfileId(this)) is { } exported) Toast("square.and.arrow.up", exported); break;

            case "minimize": (AppWindow.Presenter as OverlappedPresenter)?.Minimize(); break;
            case "maximize": if (AppWindow.Presenter is OverlappedPresenter frame) { if (frame.State == OverlappedPresenterState.Maximized) frame.Restore(); else frame.Maximize(); } break;
            case "allToFront": foreach (var other in App.Windows.Where(w => w != this).Append(this).ToList()) other.BringForward(); break;
            case "shortcuts": OpenSettings("shortcuts"); break;
            case "whatsNew": new WhatsNew(this).Show(); break;
            case "welcome": new Onboarding(this).Show(); break;

            case "nextTab": browser.SelectAdjacent(1); break;
            case "previousTab": browser.SelectAdjacent(-1); break;
            case "pin": if (tab is not null) browser.TogglePin(tab); break;
            case "favorite": if (tab is not null) browser.Move(tab, Section.Favorites); break;
            case "duplicate": if (tab is { IsBlank: false }) browser.Duplicate(tab); break;
            case "mute": page?.SetMuted(!page.Tab.IsMuted); break;
            case "rename": if (tab is not null) Rename(tab); break;
            case "closeDuplicates": await CloseDuplicates(); break;
            case "nextSpace": browser.SwitchSpaceBy(1); break;
            case "previousSpace": browser.SwitchSpaceBy(-1); break;

            case "settings": OpenSettings(null); break;
            case "extensions": OpenSettings("extensions"); break;
            case "about": OpenSettings("about"); break;
            case "checkUpdates": App.Updates.CheckNow(); break;
            case "taskManager": TaskWindow.Open(); break;
            case "quit": await AskToClose(id, quit: true); break;
            default: Toast("info.circle", $"{Commands.Get(id).Title.TrimEnd('…')} isn’t in Tuff for Windows yet"); break;
        }
    }

    private async Task CloseDuplicates()
    {
        var extra = Browser.DuplicatesToClose();
        if (extra.Count == 0) { Toast("square.on.square", "No duplicate tabs"); return; }
        var typed = await Task.WhenAll(extra.Select(async tab => (Tab: tab, Has: tab.Page is Page page && await page.LookForTyped() != Page.Typed.Nothing)));
        // The user may have gone to one, or closed it, in the meantime.
        var still = Browser.DuplicatesToClose();
        var (closing, kept) = (typed.Where(t => !t.Has && still.Contains(t.Tab)).Select(t => t.Tab).ToList(), typed.Count(t => t.Has));
        Browser.Batch(() => { foreach (var tab in closing) Browser.Close(tab); });
        if (closing.Count > 0) Toast("square.on.square", (closing.Count == 1 ? "Closed 1 duplicate tab" : $"Closed {closing.Count} duplicate tabs") + (kept > 0 ? $" · {kept} with typed text kept" : ""));
        else if (kept > 0) Toast("square.on.square", kept == 1 ? "The duplicate tab has typed text, so it stays open" : "The duplicate tabs have typed text, so they stay open");
    }

    private static TabLayout Other(TabLayout layout) => layout == TabLayout.Vertical ? TabLayout.Horizontal : TabLayout.Vertical;

    /// <summary>Opens one of Tuff's own pages, or goes to it if it's open in this space.</summary>
    public void OpenOwn(string name)
    {
        if (name == "downloads") CloseDownloads?.Invoke();  // The page has the whole list.
        if (Browser.CurrentSpace.Tabs.FirstOrDefault(t => InternalPages.Name(t.Url) == name) is { } open) Browser.Select(open);
        else Browser.NewTab(InternalPages.Url(name));
    }

    public void Rename(Tab tab)
    {
        if (!IsHorizontal && Browser.SidebarVisible && Browser.CurrentSpace.AllTabs.Contains(tab)) { _sidebar.Rename(tab); return; }
        _ = Ask();
        async Task Ask()
        {
            var result = await Prompts.Ask(new Prompt { Symbol = "pencil", IconUrl = tab.FaviconUrl, Title = "Rename tab", Confirm = "Rename", Fields = [new("Name", tab.DisplayTitle)] });
            if (!result.Confirmed) return;
            tab.CustomTitle = result.Fields[0] == tab.Title ? null : result.Fields[0];
            Browser.Edited();
        }
    }

    /// <summary>A folder just made asks for its name.</summary>
    public void NameNew(Folder folder) => App.WhenIdle(() => Rename(folder));

    public void Rename(Folder folder)
    {
        if (!IsHorizontal && Browser.SidebarVisible) { _sidebar.Rename(folder); return; }
        _ = Ask();
        async Task Ask()
        {
            var result = await Prompts.Ask(new Prompt { Symbol = "folder", Title = "Rename folder", Confirm = "Rename", Fields = [new("Name", folder.Name)] });
            if (!result.Confirmed || result.Fields[0].Trim().Length == 0) return;
            folder.Name = result.Fields[0].Trim();
            Browser.Edited();
        }
    }

    public async Task PasteAndGo(bool inNewTab = false)
    {
        if (PageMenu.Pasted() is not { } data || !data.Contains(StandardDataFormats.Text) || (await data.GetTextAsync()).Trim() is not { Length: > 0 } text) return;
        var url = await Resolve(text);
        if (!inNewTab && Browser.SelectedTab is { } tab) Navigate(tab, url); else Open(url);
    }

    /// <summary>The address typed text names, or a search for it.</summary>
    public static async Task<string> Resolve(string text)
    {
        var settings = App.Settings.Current;
        var found = await App.Core.Try("search.resolve", new() { ["text"] = text, ["engine"] = settings.General.SearchEngine, ["template"] = settings.Search.CustomTemplate, ["bangs"] = settings.Mods.Bangs });
        if (found is JsonValue value && value.TryGetValue<string>(out var url)) return url;
        // Without the core, only the plain cases.
        if (Uri.TryCreate(text, UriKind.Absolute, out var uri) && uri.Scheme is "http" or "https" or "file" or "tuff") return uri.AbsoluteUri;
        return !text.Contains(' ') && text.Contains('.') ? "https://" + text : "https://www.google.com/search?q=" + Uri.EscapeDataString(text);
    }

    public async Task<bool> ClearHistory(string profile)
    {
        if (!await Prompts.Present(new Prompt { Symbol = "clock", Title = "Clear all history?", Message = "Every page in this profile’s history is removed, along with recently closed and archived tabs. Your open tabs stay. This can’t be undone.", Confirm = "Clear History", Destructive = true })) return false;
        await App.Core.Try("history.clear", new() { ["profile"] = profile });
        // In every window that's open, and in those that were closed. A private window has a profile of its own.
        var id = Guid.Parse(profile);
        foreach (var browser in App.Windows.Select(w => w.Browser).Append(App.MainBrowser).Distinct()) browser.ForgetClosed(id);
        App.ForgetProfile(id);
        return true;
    }

    public async Task Float(Page page)
    {
        // Playing first, then the biggest: the video someone would mean.
        if (page.Core is not { } core) return;
        var answer = await Engine.Devtools(core, "Runtime.evaluate", new JsonObject
        {
            ["userGesture"] = true, ["awaitPromise"] = true, ["returnByValue"] = true,
            ["expression"] = """
                (async () => {
                  if (document.pictureInPictureElement) { await document.exitPictureInPicture(); return true; }
                  const v = [...document.querySelectorAll('video')].filter(v => v.readyState > 0 && !v.disablePictureInPicture)
                    .sort((a, b) => (a.paused - b.paused) || b.clientWidth * b.clientHeight - a.clientWidth * a.clientHeight)[0];
                  if (v) await v.requestPictureInPicture();
                  return !!v;
                })()
                """,
        }.ToJsonString());
        if (JsonNode.Parse(answer)?["result"]?["value"] is JsonValue found && found.TryGetValue<bool>(out var did) && !did) Toast("pip", "No video to play in Picture in Picture");
    }

    // Cards over the window

    public Overlay? Overlay { get; private set; }

    /// <summary>Under the prompts it may ask with.</summary>
    public void ShowOverlay(Overlay overlay)
    {
        if (Overlay is not null) _root.Children.Remove(Overlay);
        Overlay = overlay;
        _root.Children.Insert(_root.Children.IndexOf(_toasts), overlay);
        overlay.Loaded += (_, _) => DragAreaChanged();
        overlay.Card.SizeChanged += (_, _) => DragAreaChanged();
    }

    public void CloseOverlay(Overlay overlay)
    {
        _root.Children.Remove(overlay);
        if (Overlay == overlay) Overlay = null;
        DragAreaChanged();
        FocusPage();
    }

    /// <summary>Shows something on a card until a click outside it or Esc.</summary>
    public void ShowCard(FrameworkElement content)
    {
        var card = new Border
        {
            Child = content, Background = Theme.Panel(), BorderBrush = Theme.Ink(0.14), BorderThickness = new Thickness(1), CornerRadius = new CornerRadius(16), Padding = new Thickness(16),
            HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center,
        };
        card.PointerPressed += (_, e) => e.Handled = true;
        var scrim = new Grid { Background = Theme.Fixed(default, 0.2), Children = { card } };
        void End() { _root.Children.Remove(scrim); DragAreaChanged(); FocusPage(); }
        scrim.PointerPressed += (_, e) => { e.Handled = true; End(); };
        scrim.PreviewKeyDown += (_, e) => { if (e.Key == global::Windows.System.VirtualKey.Escape) { e.Handled = true; End(); } };
        _root.Children.Insert(_root.Children.IndexOf(_toasts), scrim);
        Views.Appear(card, fromY: 6, fromScale: 0.96);
        if (content is Panel panel) content.Loaded += (_, _) => panel.Children.OfType<Control>().FirstOrDefault()?.Focus(FocusState.Programmatic);
    }

    /// <summary>A card under (or over) what was clicked, for a web view that says itself when it's ready to be seen.</summary>
    public Border ShowPopup(FrameworkElement content, FrameworkElement at, Action closed, out Action close)
    {
        var card = new Border
        {
            Child = content, Background = Theme.Panel(), BorderBrush = Theme.Ink(0.14), BorderThickness = new Thickness(1), CornerRadius = new CornerRadius(12), Opacity = 0, IsHitTestVisible = false,
            HorizontalAlignment = HorizontalAlignment.Left, VerticalAlignment = VerticalAlignment.Top,
        };
        var frame = at.TransformToVisual(_root).TransformBounds(new(0, 0, at.ActualWidth, at.ActualHeight));
        card.PointerPressed += (_, e) => e.Handled = true;
        var scrim = new Grid { Background = Theme.Clear, Children = { card } };
        void Place()
        {
            var (width, height) = (card.ActualWidth, card.ActualHeight);
            var top = frame.Bottom + 6 + height > _root.ActualHeight - 8 && frame.Top - 6 - height > 8 ? frame.Top - 6 - height : Math.Min(frame.Bottom + 6, _root.ActualHeight - 8 - height);
            card.Margin = new Thickness(Math.Clamp(frame.Left, 8, Math.Max(8, _root.ActualWidth - 8 - width)), Math.Max(8, top), 0, 0);
        }
        card.SizeChanged += (_, _) => Place();
        scrim.SizeChanged += (_, _) => Place();
        var isOpen = true;
        void End()
        {
            if (!isOpen) return;
            isOpen = false;
            _root.Children.Remove(scrim);
            closed();
            FocusPage();
        }
        scrim.PointerPressed += (_, e) => { e.Handled = true; End(); };
        _root.Children.Insert(_root.Children.IndexOf(_toasts), scrim);
        close = End;
        return card;
    }

    /// <summary>Something small by what was clicked, until a click elsewhere or Esc.</summary>
    public Action ShowPopover(FrameworkElement content, FrameworkElement at, Action? closed = null)
    {
        var card = ShowPopup(content, at, closed ?? (() => { }), out var close);
        (card.Opacity, card.IsHitTestVisible) = (1, true);
        card.PreviewKeyDown += (_, e) => { if (e.Key == global::Windows.System.VirtualKey.Escape) { e.Handled = true; close(); } };
        content.Loaded += (_, _) => (FocusManager.FindFirstFocusableElement(content) as Control)?.Focus(FocusState.Pointer);
        Views.Appear(card, fromY: -6, fromScale: 0.97);
        return close;
    }

    /// <summary>Lets a site show its ads, or stops it again, and loads the page anew.</summary>
    public async Task ToggleBlocking(Tab tab)
    {
        if (Addresses.Host(tab.Url) is not { } host) return;
        var site = host.StartsWith("www.") ? host[4..] : host;
        var isAllowed = App.Settings.Current.Privacy.AllowsAds(host);
        App.Settings.Update(s => { if (isAllowed) s.Privacy.AdBlockAllowlist.RemoveAll(h => host == h || host.EndsWith("." + h)); else s.Privacy.AdBlockAllowlist.Add(site); });
        if (tab.Page is Page page) { await App.Blocker.Prepare(page); page.Reload(); }
        Toast("hand.raised", isAllowed ? $"Blocking ads on {site}" : $"Ads allowed on {site}");
    }

    /// <summary>Everything a profile's sites left: cookies, storage, files.</summary>
    public async Task DeleteProfileData(Profile profile)
    {
        foreach (var tab in Browser.AllTabs.Where(t => Browser.ProfileOf(t) == profile).ToList()) Release(tab);
        // Only a web view of the profile can reach its data.
        try
        {
            var environment = await App.Engine.Environment;
            await using var view = await HiddenView.Open(this, environment, Engine.Options(environment, profile));
            await view.Core.Profile.ClearBrowsingDataAsync();
            view.Core.Profile.Delete();
        }
        catch (Exception e) { Log.Write($"Deleting a profile: {e.Message}"); }
    }

    public void OpenSettings(string? section) => SettingsWindow.Open(section);
}
