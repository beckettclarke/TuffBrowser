using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Tuff.Model;

namespace Tuff;

/// <summary>The right-click menus of the sidebar and the tab strip.</summary>
public static class Menus
{
    public static Menu Tab(MainWindow window, Tab tab)
    {
        var browser = window.Browser;
        return browser.Together(tab) is { Count: > 1 } several ? Several(window, several, tab) : One(window, tab);
    }

    /// <summary>The folders a menu offers, with their icons and colours.</summary>
    private static Menu Folders(Menu menu, Space space, IEnumerable<Folder> folders, Action<Folder> run)
    {
        foreach (var folder in folders)
        {
            var color = Look.FolderColors.FirstOrDefault(c => c.Name == folder.Color);
            menu.Item(Menu.Short(space.PathOf(folder)), folder.Icon ?? "folder.fill", () => run(folder), color: color.Name is null ? null : color.Color);
        }
        return menu;
    }

    private static Menu Several(MainWindow window, IReadOnlyList<Tab> tabs, Tab tab)
    {
        var browser = window.Browser;
        var section = browser.SectionOf(tab);
        var count = $"{tabs.Count} Tabs";
        var menu = new Menu(window);
        if (section == Section.Tabs && !App.Settings.Current.Tabs.UnifiedTabArea) menu.Item($"Pin {count}", "pin", () => browser.Move(tabs, Section.Pinned));
        else if (section == Section.Pinned) menu.Item($"Unpin {count}", "pin.slash", () => browser.Move(tabs, Section.Tabs, 0));
        if (section == Section.Favorites) menu.Item($"Remove {count} from Favourites", "star.slash", () => browser.Move(tabs, Section.Tabs, 0));
        else menu.Item($"Add {count} to Favourites", "star", () => browser.Move(tabs, Section.Favorites));
        if (section != Section.Favorites && browser.SpaceOf(tab) is { } space)
        {
            if (browser.Spaces.Count > 1)
                menu.Sub($"Move {count} to Space", "square.stack.3d.up", sub => { foreach (var other in browser.Spaces.Where(s => s != space)) sub.Item(other.Name, other.Icon, () => window.MoveToSpace(tabs, other, () => browser.Move(tabs, section!.Value, 0, other))); });
            menu.Sub($"Add {count} to Folder", "folder", sub => Folders(sub, space, space.AllFolders.Where(f => tabs.Any(t => !f.Items.Contains(t))), folder => browser.Move(tabs, Section.Pinned, folder: folder))
                .Line().Item("New Folder", "folder.badge.plus", () => window.NameNew(browser.AddFolder(space, tabs: tabs))));
        }
        var areMuted = tabs.All(t => t.IsMuted);
        return menu.Line()
            .Item($"Reload {count}", "arrow.clockwise", () => { foreach (var one in tabs) if (one.Page is Page page) page.Reload(); else if (!one.IsBlank) window.Wake(one); })
            .Item(areMuted ? $"Unmute {count}" : $"Mute {count}", areMuted ? "speaker.wave.2" : "speaker.slash", () => { foreach (var one in tabs) Mute(one, !areMuted); })
            .Line()
            .Item(section == Section.Tabs ? $"Close {count}" : $"Unload {count}", section == Section.Tabs ? "xmark" : "minus.circle", () => browser.Close(tabs), App.Shortcuts.Keys("closeTab"));
    }

    private static void Mute(Tab tab, bool on) { if (tab.Page is Page page) page.SetMuted(on); else tab.IsMuted = on; }

    private static Menu One(MainWindow window, Tab tab)
    {
        var browser = window.Browser;
        var section = browser.SectionOf(tab);
        var isWeb = Addresses.IsWebPage(tab.Url);
        var menu = new Menu(window);
        if (section == Section.Tabs && !App.Settings.Current.Tabs.UnifiedTabArea) menu.Item("Pin Tab", "pin", () => browser.Move(tab, Section.Pinned));
        else if (section == Section.Pinned) menu.Item("Unpin Tab", "pin.slash", () => browser.Move(tab, Section.Tabs, 0));
        if (section == Section.Favorites) menu.Item("Remove from Favourites", "star.slash", () => browser.Move(tab, Section.Tabs, 0));
        else menu.Item("Add to Favourites", "star", () => browser.Move(tab, Section.Favorites));

        if (section != Section.Favorites && browser.SpaceOf(tab) is { } space)
        {
            var current = space.Find(tab)?.Folder;
            menu.Sub("Add to Folder", "folder", sub => Folders(sub, space, space.AllFolders.Where(f => f != current), folder => browser.Move(tab, Section.Pinned, folder: folder))
                .Line().Item("New Folder", "folder.badge.plus", () => window.NameNew(browser.AddFolder(space, tabs: [tab]))));
            if (current is not null) menu.Item("Remove from Folder", "folder.badge.minus", () => browser.TakeOut(tab));
            if (browser.Spaces.Count > 1)
                menu.Sub("Move to Space", "square.stack.3d.up", sub => { foreach (var other in browser.Spaces.Where(s => s != space)) sub.Item(other.Name, other.Icon, () => window.MoveToSpace([tab], other, () => browser.Move(tab, section ?? Section.Tabs, 0, other))); });
        }
        if (section != Section.Tabs && tab.HasLeftHome)
            menu.Item("Back to Pinned Page", "arrow.uturn.backward", () => window.Navigate(tab, tab.HomeUrl!)).Item("Pin Current Page Instead", "pin.fill", () => browser.SetHome(tab));
        menu.Line();

        if (browser.VisibleSplit is { } split && split.Tabs.Contains(tab.Id))
        {
            if (split.Tabs.Count > 2) menu.Item("Remove from Split View", "rectangle.badge.minus", () => browser.LeaveSplit(tab));
            menu.Item("Close Split View", "rectangle", browser.CloseSplit).Item(split.Tabs.Count > 2 ? "Rotate Split Panes" : "Swap Split Sides", "arrow.left.arrow.right", browser.SwapSplit);
        }
        else if (browser.CanSplitWith(tab)) menu.Item(browser.VisibleSplit is { Tabs.Count: < Browser.MaxPanes } ? "Add to Split View" : "Open in Split View", "rectangle.split.2x1", () => browser.SplitWith(tab));
        menu.Line().Item("Rename…", "pencil", () => window.Rename(tab));
        if (tab.CustomTitle is not null) menu.Item("Use Page Title", "arrow.uturn.left", () => { tab.CustomTitle = null; browser.Edited(); });
        menu.Item("Reload", "arrow.clockwise", () => { if (tab.Page is Page page) page.Reload(); else window.Wake(tab); }, enabled: !tab.IsBlank)
            .Item("Duplicate", "plus.square.on.square", () => browser.Duplicate(tab), enabled: !tab.IsBlank)
            .Item("Copy Link", "link", () => { PageMenu.Copy(tab.Url ?? ""); window.Toast("link", "Copied link"); }, enabled: isWeb);
        if (isWeb && !browser.IsPrivate) menu.Sub("Send to Device", "paperplane", sub => { foreach (var device in Devices.Targets) sub.Item(device.Name, device.Symbol, () => Devices.Send(tab, device)); });
        menu.Item(tab.IsMuted ? "Unmute" : "Mute", tab.IsMuted ? "speaker.wave.2" : "speaker.slash", () => Mute(tab, !tab.IsMuted));
        if (tab.CapturesWith is not null) Capture(menu, tab);
        if (tab.Page is Page awake && !awake.IsInternal) menu.Item(tab.IsFloating ? "Exit Picture in Picture" : "Picture in Picture", tab.IsFloating ? "pip.exit" : "pip.enter", () => _ = window.Float(awake));
        if (tab.IsAwake && !browser.VisibleTabs.Contains(tab)) menu.Item("Unload to Save Memory", "moon.zzz", () => _ = window.AskToSleep(tab));
        menu.Line();
        if (section != Section.Tabs)
            return menu.Item("Unload Tab", "minus.circle", () => browser.Close(tab), enabled: tab.IsAwake).Item(section == Section.Favorites ? "Delete Favourite" : "Delete Pinned Tab", "trash", () => browser.Remove(tab), color: Theme.Red);

        var tabs = browser.SpaceOf(tab)!.Tabs;
        menu.Item("Close Tab", "xmark", () => browser.Close(tab), App.Shortcuts.Keys("closeTab"))
            .Item(window.IsHorizontal ? "Close Tabs to the Right" : "Close Tabs Below", window.IsHorizontal ? "arrow.right.to.line" : "arrow.down.to.line", () => browser.Close([.. tabs.SkipWhile(t => t != tab).Skip(1)]), enabled: tabs[^1] != tab)
            .Item("Close Other Tabs", "xmark.square", () => { browser.Select(tab); browser.Close([.. tabs.Where(t => t != tab)]); }, enabled: tabs.Count > 1);
        if (browser.SpaceOf(tab) == browser.CurrentSpace) menu.Command("closeDuplicates", enabled: browser.DuplicatesToClose().Count > 0);
        return menu;
    }

    public static Menu Folder(MainWindow window, Folder folder, FrameworkElement at)
    {
        var browser = window.Browser;
        if (browser.SpaceOf(folder) is not { } space || space.Find(folder) is not var (list, index, parent)) return new Menu(window);
        var isInTabs = space.IsTabFolder(folder);
        var color = Look.FolderColors.FirstOrDefault(c => c.Name == folder.Color);
        Rgb? tint = color.Name is null ? null : color.Color;
        var menu = new Menu(window)
            .Item(folder.IsOpen ? "Collapse" : "Expand", folder.IsOpen ? "chevron.up" : "chevron.down", () => { folder.IsOpen = !folder.IsOpen; browser.Edited(); })
            .Item("Rename…", "pencil", () => window.Rename(folder))
            .Item("Change Icon…", folder.Icon ?? "sparkles", () => FolderIconPicker.Show(window, folder, at), color: folder.Icon is null ? null : tint)
            .Sub("Colour", "paintpalette", sub =>
            {
                sub.Item("Default", "circle.slash", () => { folder.Color = null; browser.Edited(); }, ticked: folder.Color is null).Line();
                foreach (var (name, label, rgb) in Look.FolderColors) sub.Item(label, "circle.fill", () => { folder.Color = name; browser.Edited(); }, ticked: folder.Color == name, color: rgb);
            })
            .Line()
            .Item(window.IsHorizontal ? "Move Left" : "Move Up", window.IsHorizontal ? "arrow.left" : "arrow.up", () => browser.MoveBy(folder, -1), enabled: index > 0)
            .Item(window.IsHorizontal ? "Move Right" : "Move Down", window.IsHorizontal ? "arrow.right" : "arrow.down", () => browser.MoveBy(folder, 1), enabled: index < list.Count - 1)
            .Sub("Move to Folder", "folder", sub => Folders(sub, space, space.AllFolders.Where(f => f != folder && f != parent && !folder.AllFolders.Contains(f)), into => browser.Move(folder, int.MaxValue, into: into)));
        if (parent is not null) menu.Item("Remove from Folder", "folder.badge.minus", () => browser.TakeOut(folder));
        if (browser.Spaces.Count > 1)
            menu.Sub("Move to Space", "square.stack.3d.up", sub => { foreach (var other in browser.Spaces.Where(s => s != space)) sub.Item(other.Name, other.Icon, () => window.MoveToSpace([.. folder.AllTabs], other, () => browser.Move(folder, int.MaxValue, other))); });
        menu.Line().Item("New Subfolder", "folder.badge.plus", () => window.NameNew(browser.AddFolder(space, folder)));
        if (isInTabs && folder.AllTabs.Any()) menu.Item("Close Tabs in Folder", "xmark.square", () => browser.CloseTabs(folder), color: Theme.Red);
        return menu.Item("Ungroup Folder", "rectangle.stack.badge.minus", () => browser.Ungroup(folder)).Item("Delete Folder…", "trash", async () =>
        {
            var count = folder.AllTabs.Count();
            if (count == 0 || await window.Prompts.Present(new Prompt { Symbol = "folder", Title = $"Delete “{folder.Name}”?", Message = count == 1 ? "The tab in it is deleted too." : $"The {count} tabs in it are deleted too.", Confirm = "Delete", Destructive = true }) && await window.KeepChanges(folder.AllTabs, "delete the folder"))
                browser.Delete(folder);
        }, color: Theme.Red);
    }

    public static Menu Space(MainWindow window, Space space)
    {
        var browser = window.Browser;
        if (browser.IsPrivate) return Empty(window);
        var index = browser.Spaces.IndexOf(space);
        var menu = new Menu(window)
            .Item("Edit Space…", "paintpalette", () => SpaceEditor.Show(window, space))
            .Sub("Profile", "person", sub =>
            {
                foreach (var profile in browser.Profiles) sub.Item(profile.Name, profile.Icon, async () => { if (space.ProfileId != profile.Id && await window.KeepChanges(space.AllTabs, OtherProfile)) browser.SetProfile(space, profile); }, ticked: space.ProfileId == profile.Id);
                sub.Line().Item("New Profile…", "person.badge.plus", async () =>
                {
                    var result = await window.Prompts.Ask(new Prompt { Symbol = "person", Title = "New profile", Message = "A profile has its own sign-ins, history and favourites. This space will use it.", Confirm = "Create", Fields = [new("Name", "Work")] });
                    if (result.Confirmed && await window.KeepChanges(space.AllTabs, OtherProfile)) browser.SetProfile(space, browser.AddProfile(result.Fields[0].Trim() is { Length: > 0 } name ? name : "New Profile"));
                });
            })
            .Item("New Folder", "folder.badge.plus", () => window.NameNew(browser.AddFolder(space)), App.Shortcuts.Keys("newFolder"))
            .Line()
            .Item("Move Left", "chevron.left", () => browser.MoveSpace(index, index - 1), enabled: index > 0)
            .Item("Move Right", "chevron.right", () => browser.MoveSpace(index, index + 1), enabled: index < browser.Spaces.Count - 1)
            .Line().Command("newSpace")
            .Item("Delete Space…", "trash", async () =>
            {
                if (await window.Prompts.Present(DeletingSpace(space)) && await window.KeepChanges(space.AllTabs, "delete the space")) browser.Delete(space);
            }, enabled: browser.Spaces.Count > 1, color: Theme.Red);
        return menu;
    }

    /// <summary>What's done to a space's tabs, for `MainWindow.KeepChanges`.</summary>
    public const string OtherProfile = "move the space to another profile";

    public static Prompt DeletingSpace(Space space)
    {
        var count = space.AllTabs.Count();
        return new Prompt { Symbol = space.Icon, Title = $"Delete “{space.Name}”?", Message = count == 0 ? "The space is empty." : $"Its {(count == 1 ? "tab closes" : $"{count} tabs close")}. This can’t be undone.", Confirm = "Delete", Destructive = true };
    }

    public static Menu Capture(Menu menu, Tab tab) => menu
        .Item($"{(tab.IsCapturePaused ? "Resume" : "Pause")} {tab.CapturesWith}", tab.IsCapturePaused ? "play" : "pause", () => (tab.Page as Page)?.PauseCapture(!tab.IsCapturePaused))
        .Item($"Stop Using {tab.CapturesWith}", "xmark.circle", () => (tab.Page as Page)?.StopCapture(), color: Theme.Red);

    /// <summary>The button on a tab whose page records: red, or grey while that's paused.</summary>
    public static PlainButton CaptureButton(MainWindow window, Tab tab, double size)
    {
        var button = Views.IconButton(window.Theme, "video", "", () => { }, size, 13);
        button.Click += (_, _) => Capture(new Menu(window), tab).Show(button);
        return button;
    }

    public static void ShowCapture(Theme theme, PlainButton button, Tab tab)
    {
        var icon = (Icon)button.Content;
        icon.Symbol = (tab.UsesCamera ? "video" : "mic") + (tab.IsCapturePaused ? ".slash" : "");
        icon.Brush = tab.IsCapturePaused ? theme.Ink(0.55) : theme.Fixed(Theme.Red);
        var what = tab.CapturesWith?.ToLowerInvariant();
        Views.Help(button, tab.IsCapturePaused ? $"This page’s {what} is paused" : $"This page is using your {what}");
    }

    public static Menu Address(MainWindow window)
    {
        var canPaste = PageMenu.Pasted()?.Contains(Windows.ApplicationModel.DataTransfer.StandardDataFormats.Text) == true;
        var isPage = Addresses.IsWebPage(window.Browser.SelectedTab?.Url);
        return new Menu(window).Command("pasteAndGo", enabled: canPaste).Item("Paste and Go in New Tab", "plus.square.on.square", () => _ = window.PasteAndGo(inNewTab: true), enabled: canPaste).Line()
            .Command("copyLink", enabled: isPage).Command("copyMarkdown", enabled: isPage).Command("openLocation", "Edit Address").Line().Command("bookmark", enabled: isPage);
    }

    public static Menu Empty(MainWindow window) =>
        new Menu(window).Command("newTab").Command("newFolder").Command("reopenTab", enabled: window.Browser.ClosedTabs.Count > 0).Line().Command("closeDuplicates").Line().Command("toggleSidebar", "Hide Sidebar").Command("settings");
}

/// <summary>A space's name, icon and colour, on a card by the sidebar.</summary>
public static class SpaceEditor
{
    public static void Show(MainWindow window, Space space)
    {
        var (theme, browser) = (window.Theme, window.Browser);
        var name = Fields.Box(theme, "Name", 13.5, space.Name);
        name.TextChanged += (_, _) => { space.Name = name.Text.Trim() is { Length: > 0 } text ? text : "Space"; browser.Edited(); };
        var column = Look(theme, browser, space);
        column.Children.Insert(0, Fields.Framed(theme, name, 34));
        window.ShowCard(column);
    }

    /// <summary>Its colour and icon.</summary>
    public static StackPanel Look(Theme theme, Browser browser, Space space)
    {
        var column = Views.Column(12, new TintPicker(theme, space.Color, color => { space.Color = color; browser.Edited(); }), Heading("Icon"), Icons());
        column.Width = 268;
        return column;

        TextBlock Heading(string text) => Views.Text(text, 11, theme.Ink(0.55), bold: true);

        Grid Icons()
        {
            List<PlainButton> all = [];
            void Mark() { for (var i = 0; i < all.Count; i++) all[i].Rest = Tuff.Model.Look.SpaceIcons[i] == space.Icon ? theme.Ink(0.2) : Theme.Clear; }
            foreach (var icon in Tuff.Model.Look.SpaceIcons)
            {
                var button = Views.IconButton(theme, icon, icon.Replace(".fill", "").Replace('.', ' '), () => { space.Icon = icon; browser.Edited(); Mark(); }, 30, 16, 0.85);
                button.HorizontalAlignment = HorizontalAlignment.Center;
                all.Add(button);
            }
            Mark();
            return Views.Cells(8, all);
        }
    }
}

/// <summary>Tuff's one menu, behind the button at the top (and Alt): Windows has no menu bar to put it in.</summary>
public static class AppMenu
{
    private const int RecentLimit = 15;

    public static async void Show(MainWindow window, FrameworkElement at)
    {
        if (window.WebApp is { } app) { AppBar.ShowMenu(window, app, at); return; }
        _ = Devices.Refresh();
        // What the menu lists has to be there before it opens. It opens without if the core is busy.
        var recent = window.Browser.IsPrivate ? Task.FromResult<System.Text.Json.Nodes.JsonNode?>(null)
            : App.Core.Try("history.browse", new() { ["profile"] = window.Browser.CurrentProfile.Id.ToString(), ["limit"] = RecentLimit });
        var bookmarks = BookmarkActions.List(window);
        await Task.WhenAny(Task.WhenAll(recent, bookmarks), Task.Delay(250));
        var visited = recent.IsCompletedSuccessfully ? (recent.Result?["items"] as System.Text.Json.Nodes.JsonArray)?.OfType<System.Text.Json.Nodes.JsonObject>().ToList() ?? [] : [];
        var tab = window.Browser.SelectedTab;
        var isPage = tab is { IsBlank: false };
        new Menu(window)
            .Command("newTab").Command("newWindow").Command("newIncognito").Line()
            .Sub("History", "clock", sub =>
            {
                sub.Command("back", enabled: tab?.CanGoBack == true).Command("forward", enabled: tab?.CanGoForward == true).Line()
                    .Command("reopenTab", enabled: window.Browser.ClosedTabs.Count > 0)
                    .Sub("Recently Closed", "arrow.uturn.backward", old =>
                    {
                        if (!window.Browser.IsPrivate) foreach (var (title, open) in App.ClosedWindows) old.Item(title, "macwindow", open);
                        old.Line();
                        foreach (var closed in window.Browser.ClosedTabs.AsEnumerable().Reverse().Where(t => t.Url is not null).Take(RecentLimit)) old.Page(closed.CustomTitle ?? closed.Title, closed.Url!, () => window.Browser.ReopenClosedTab(closed));
                        if (old.IsEmpty) old.Item("No Recently Closed Tabs", null, () => { }, enabled: false);
                    });
                if (Devices.Others.Any(d => d.Tabs.Count > 0))
                    sub.Sub("Tabs from Other Devices", "desktopcomputer", devices =>
                    {
                        foreach (var device in Devices.Others.Where(d => d.Tabs.Count > 0))
                            devices.Sub(device.Name, device.Symbol, tabs => { foreach (var open in device.Tabs.Take(25)) tabs.Page(open.Title, open.Url, () => window.Browser.NewTab(open.Url)); });
                    });
                sub.Line();
                if (visited.Count > 0) sub.Item("Recently Visited", null, () => { }, enabled: false);
                foreach (var entry in visited)
                {
                    var url = entry["url"]!.GetValue<string>();
                    sub.Page(entry["title"]?.GetValue<string>() ?? "", url, () => BookmarkActions.Open(window, url, Views.IsCtrlDown, select: false));
                }
                sub.Line().Command("history").Command("clearHistory").Command("import", "Import History & Bookmarks…");
            })
            .Sub("Bookmarks", "star", sub =>
            {
                sub.Command("bookmark", enabled: isPage).Command("bookmarks").Command("bookmarksBar", ticked: App.Settings.Current.Tabs.ShowBookmarksBar).Command("newBookmarkFolder").Line()
                    .Command("importBookmarks").Command("exportBookmarks", enabled: bookmarks.IsCompletedSuccessfully && bookmarks.Result.Count > 0).Line();
                if (bookmarks.IsCompletedSuccessfully) BookmarkActions.Fill(window, sub, bookmarks.Result, "No Bookmarks");
            })
            .Command("downloads", "Downloads")
            .Sub("Extensions", "puzzlepiece.extension", sub => Extensions(window, sub, at)).Line()
            .Sub("Page", "doc", sub => sub.Command("reader", enabled: Addresses.IsWebPage(tab?.Url), ticked: (tab?.Page as Page)?.Card.Reader is not null).Command("translate", (tab?.Page as Page)?.Translation.Title, enabled: isPage && Addresses.IsWebPage(tab?.Url)).Line().Command("find", enabled: isPage).Command("print", enabled: isPage).Command("savePage", enabled: isPage).Command("screenshot", enabled: isPage).Command("viewSource", enabled: isPage).Line()
                .Command("zoomIn", enabled: isPage).Command("zoomOut", enabled: isPage).Command("zoomReset", tab is null ? null : $"Actual Size (now {Math.Round(tab.Zoom * 100)}%)", enabled: isPage).Line()
                .Item("Block Ads on This Site", "hand.raised", () => _ = window.ToggleBlocking(tab!), enabled: App.Settings.Current.Privacy.BlockAds && Addresses.IsWebPage(tab?.Url),
                    ticked: App.Settings.Current.Privacy.BlockAds && !App.Settings.Current.Privacy.AllowsAds(Addresses.Host(tab?.Url)))
                .Command("installApp", enabled: Addresses.Origin(tab?.Url) is not null && !window.Browser.IsPrivate).Command("devTools", enabled: isPage))
            .Sub("View", "macwindow", sub => sub.Command("toggleSidebar").Command("toggleTopBar", ticked: App.Settings.Current.Behavior.HideTopBar).Command("toggleLayout", ticked: App.Settings.Current.Tabs.Layout == TabLayout.Horizontal).Command("split", enabled: isPage)
                .Command("splitClose", enabled: window.Browser.CurrentSpace.Split is not null).Line().Command("fullScreen"))
            .Sub("Window", "macwindow.on.rectangle", sub =>
            {
                sub.Command("minimize").Command("maximize").Line().Command("reopenWindow", enabled: !window.Browser.IsPrivate && App.ClosedWindows.Any()).Command("taskManager").Line().Command("allToFront", enabled: App.Windows.Count > 1).Line();
                foreach (var other in App.Windows.ToList()) sub.Item(Menu.Short(other.Title), other.Browser.IsPrivate ? "eyeglasses" : "macwindow", other.BringForward, ticked: other == window);
            })
            .Sub("Help", "questionmark.circle", sub => sub.Command("whatsNew").Command("welcome").Line().Command("shortcuts"))
            .Line().Command("settings").Command("checkUpdates").Command("about").Line().Command("quit")
            .Show(at);
    }

    /// <summary>Clicking one is clicking its button.</summary>
    public static Menu Extensions(MainWindow window, Menu menu, FrameworkElement at)
    {
        if (ExtensionStores.Find(window.Browser.SelectedTab?.Url) is { } offered && App.Extensions.FromStore(offered.Source, offered.Id) is null)
            menu.Item("Add This Extension to Tuff…", "plus", () => _ = App.Extensions.AddFromStore(offered.Source, offered.Id, window)).Line();
        foreach (var record in App.Extensions.Running(window.Browser))
            menu.Item(Menu.Short(record.Name), "puzzlepiece.extension", () => ExtensionPopup.Click(window, record, at), image: App.Extensions.Icon(record));
        return menu.Line().Command("toggleSidePanel", window.Panel.Record is null ? "Open Extension Panel" : "Close Extension Panel").Command("extensions", "Manage Extensions…");
    }

}
