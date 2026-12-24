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
        var section = browser.SectionOf(tab);
        var isWeb = Addresses.IsWebPage(tab.Url);
        var menu = new Menu(window)
            .Item("Reload", "arrow.clockwise", () => { if (tab.Page is Page page) page.Reload(); else window.Wake(tab); }, enabled: !tab.IsBlank)
            .Item("Duplicate", "plus.square.on.square", () => browser.Duplicate(tab), enabled: !tab.IsBlank)
            .Item("Copy Link", "link", () => PageMenu.Copy(tab.Url ?? ""), enabled: isWeb)
            .Line()
            .Item(section == Section.Pinned ? "Unpin" : "Pin", section == Section.Pinned ? "pin.slash" : "pin", () => browser.TogglePin(tab))
            .Item(section == Section.Favorites ? "Remove from Favourites" : "Add to Favourites", "star", () => browser.Move(tab, section == Section.Favorites ? Section.Tabs : Section.Favorites, section == Section.Favorites ? 0 : int.MaxValue));
        if (section != Section.Tabs && tab.HasLeftHome)
            menu.Item("Back to Pinned Page", "house", () => window.Navigate(tab, tab.HomeUrl!)).Item("Pin This Page Instead", "pin.fill", () => browser.SetHome(tab));
        if (section != Section.Favorites)
        {
            var folders = browser.CurrentSpace.AllFolders.ToList();
            menu.Sub("Move to Folder", "folder", sub =>
            {
                foreach (var folder in folders) sub.Item(folder.Name, "folder.fill", () => browser.Move(tab, Section.Pinned, folder: folder));
                sub.Line().Item("New Folder", "folder.badge.plus", () => browser.AddFolder(tabs: [tab]));
            });
        }
        if (browser.Spaces.Count > 1 && section != Section.Favorites)
            menu.Sub("Move to Space", "square.stack.3d.up", sub => { foreach (var space in browser.Spaces.Where(s => s != browser.SpaceOf(tab))) sub.Item(space.Name, space.Icon, () => browser.Move(tab, section ?? Section.Tabs, 0, space)); });
        if (browser.VisibleTabs.Contains(tab) && browser.CurrentSpace.Split is not null) menu.Item("Take Out of Split View", "rectangle", () => browser.LeaveSplit(tab));
        else if (tab != browser.SelectedTab && !tab.IsBlank && browser.SelectedTab is not null) menu.Item("Open in Split View", "rectangle.split.2x1", () => browser.SplitWith(tab));
        menu.Line()
            .Item("Rename…", "pencil", () => window.Rename(tab));
        if (isWeb && !browser.IsPrivate) menu.Sub("Send to Device", "paperplane", sub => { foreach (var device in Devices.Targets) sub.Item(device.Name, device.Symbol, () => Devices.Send(tab, device)); });
        if (tab.IsPlaying || tab.IsMuted) menu.Item(tab.IsMuted ? "Unmute" : "Mute", tab.IsMuted ? "speaker.wave.2" : "speaker.slash", () => (tab.Page as Page)?.SetMuted(!tab.IsMuted));
        if (tab.IsAwake && tab != browser.SelectedTab) menu.Item("Unload", "moon.zzz", () => window.Sleep(tab));
        menu.Line();
        if (section == Section.Tabs)
        {
            menu.Item("Close", "xmark", () => browser.Close(tab), App.Shortcuts.Keys("closeTab"))
                .Item("Close Others", "xmark.square", () => browser.Batch(() => { foreach (var other in browser.SpaceOf(tab)!.Tabs.Where(t => t != tab).ToList()) browser.Close(other); }), enabled: browser.SpaceOf(tab)?.Tabs.Count > 1);
        }
        else
        {
            menu.Item("Close", "minus", () => browser.Close(tab), enabled: tab.IsAwake)
                .Item(section == Section.Favorites ? "Delete Favourite" : "Delete Pinned Tab", "trash", () => browser.Remove(tab), color: Theme.Red);
        }
        return menu;
    }

    public static Menu Folder(MainWindow window, Folder folder)
    {
        var browser = window.Browser;
        return new Menu(window)
            .Item("Open All", "square.on.square", () => browser.Batch(() => { foreach (var tab in folder.AllTabs) window.Wake(tab); }))
            .Item("New Folder Inside", "folder.badge.plus", () => browser.AddFolder(into: folder))
            .Line()
            .Item("Rename…", "pencil", () => window.Rename(folder))
            .Sub("Colour", "paintpalette", sub =>
            {
                sub.Item("None", "circle", () => { folder.Color = null; browser.Edited(); }, ticked: folder.Color is null);
                foreach (var (name, label, color) in Look.FolderColors) sub.Item(label, "folder.fill", () => { folder.Color = name; browser.Edited(); }, ticked: folder.Color == name, color: color);
            })
            .Sub("Icon", "star", sub =>
            {
                sub.Item("None", "folder.fill", () => { folder.Icon = null; browser.Edited(); }, ticked: folder.Icon is null);
                foreach (var icon in Look.FolderIcons) sub.Item(Title(icon), icon, () => { folder.Icon = icon; browser.Edited(); }, ticked: folder.Icon == icon);
            })
            .Line()
            .Item("Ungroup", "folder", () => browser.Ungroup(folder))
            .Item("Delete Folder", "trash", async () =>
            {
                var count = folder.AllTabs.Count();
                if (count == 0 || await window.Prompts.Present(new Prompt { Symbol = "folder.fill", Title = $"Delete “{folder.Name}”?", Message = count == 1 ? "The tab in it is deleted too." : $"The {count} tabs in it are deleted too.", Confirm = "Delete", Destructive = true }))
                    browser.Delete(folder);
            }, color: Theme.Red);
    }

    /// <summary>"cup.and.saucer.fill" → "Cup and saucer".</summary>
    private static string Title(string symbol)
    {
        var words = symbol.Replace(".fill", "").Replace('.', ' ');
        return char.ToUpperInvariant(words[0]) + words[1..];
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
                foreach (var profile in browser.Profiles) sub.Item(profile.Name, profile.Icon, () => browser.SetProfile(space, profile), ticked: space.ProfileId == profile.Id);
                sub.Line().Item("New Profile…", "person.badge.plus", async () =>
                {
                    var result = await window.Prompts.Ask(new Prompt { Symbol = "person.fill", Title = "New profile", Message = "A profile has its own sign-ins, history and favourites. This space will use it.", Confirm = "Create", Fields = [new("Name", "Work")] });
                    if (result.Confirmed) browser.SetProfile(space, browser.AddProfile(result.Fields[0].Trim() is { Length: > 0 } name ? name : "New Profile"));
                });
            })
            .Item("New Folder", "folder.badge.plus", () => browser.AddFolder(space))
            .Line()
            .Item("Move Left", "chevron.left", () => browser.MoveSpace(index, index - 1), enabled: index > 0)
            .Item("Move Right", "chevron.right", () => browser.MoveSpace(index, index + 1), enabled: index < browser.Spaces.Count - 1)
            .Line().Command("newSpace")
            .Item("Delete Space…", "trash", async () =>
            {
                var count = space.AllTabs.Count();
                if (await window.Prompts.Present(new Prompt { Symbol = space.Icon, Title = $"Delete “{space.Name}”?", Message = count == 0 ? "The space is empty." : $"Its {(count == 1 ? "tab closes" : $"{count} tabs close")}. This can’t be undone.", Confirm = "Delete", Destructive = true }))
                    browser.Delete(space);
            }, enabled: browser.Spaces.Count > 1, color: Theme.Red);
        return menu;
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
        var column = Views.Column(12, Fields.Framed(theme, name, 34), Heading("Colour"), Swatches(), Heading("Icon"), Icons());
        column.Width = 268;
        window.ShowCard(column);

        TextBlock Heading(string text) => Views.Text(text, 11, theme.Ink(0.55), bold: true);

        Grid Cells(int columns, IEnumerable<FrameworkElement> cells)
        {
            var grid = new Grid { ColumnSpacing = 6, RowSpacing = 6 };
            for (var i = 0; i < columns; i++) grid.ColumnDefinitions.Add(new ColumnDefinition());
            var n = 0;
            foreach (var cell in cells)
            {
                if (n % columns == 0) grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
                Grid.SetRow(cell, n / columns);
                Grid.SetColumn(cell, n++ % columns);
                grid.Children.Add(cell);
            }
            return grid;
        }

        Grid Swatches()
        {
            List<PlainButton> all = [];
            void Mark() { for (var i = 0; i < all.Count; i++) all[i].BorderBrush = Look.SpaceColors[i] == space.Color ? theme.Ink() : theme.Ink(0.18); }
            foreach (var color in Look.SpaceColors)
            {
                var fill = theme.Fixed(Rgb.Parse(color));
                var button = new PlainButton { Height = 28, CornerRadius = new CornerRadius(14), Rest = fill, Hover = fill, BorderThickness = new Thickness(2), HorizontalAlignment = HorizontalAlignment.Stretch };
                Views.Help(button, color);
                button.Click += (_, _) => { space.Color = color; browser.Edited(); Mark(); };
                all.Add(button);
            }
            Mark();
            return Cells(6, all);
        }

        Grid Icons()
        {
            List<PlainButton> all = [];
            void Mark() { for (var i = 0; i < all.Count; i++) all[i].Rest = Look.SpaceIcons[i] == space.Icon ? theme.Ink(0.2) : Theme.Clear; }
            foreach (var icon in Look.SpaceIcons)
            {
                var button = Views.IconButton(theme, icon, icon.Replace(".fill", "").Replace('.', ' '), () => { space.Icon = icon; browser.Edited(); Mark(); }, 30, 16, 0.85);
                button.HorizontalAlignment = HorizontalAlignment.Center;
                all.Add(button);
            }
            Mark();
            return Cells(8, all);
        }
    }
}

/// <summary>Tuff's one menu, behind the button at the top (and Alt): Windows has no menu bar to put it in.</summary>
public static class AppMenu
{
    public static void Show(MainWindow window, FrameworkElement at)
    {
        _ = Devices.Refresh();
        var tab = window.Browser.SelectedTab;
        var isPage = tab is { IsBlank: false };
        new Menu(window)
            .Command("newTab").Command("newWindow").Command("newIncognito").Line()
            .Sub("History", "clock", sub =>
            {
                sub.Command("history").Command("reopenTab", enabled: window.Browser.ClosedTabs.Count > 0).Line();
                foreach (var closed in window.Browser.ClosedTabs.AsEnumerable().Reverse().Take(10))
                    sub.Item(Short(closed.CustomTitle ?? (closed.Title.Length > 0 ? closed.Title : closed.Url ?? "")), "globe", () => window.Browser.ReopenClosedTab(closed));
                if (Devices.Others.Any(d => d.Tabs.Count > 0))
                    sub.Line().Sub("Tabs from Other Devices", "desktopcomputer", devices =>
                    {
                        foreach (var device in Devices.Others.Where(d => d.Tabs.Count > 0))
                            devices.Sub(device.Name, device.Symbol, tabs => { foreach (var open in device.Tabs.Take(30)) tabs.Item(Short(open.Title.Length > 0 ? open.Title : open.Url), "globe", () => window.Browser.NewTab(open.Url)); });
                    });
                sub.Line().Command("clearHistory");
            })
            .Sub("Bookmarks", "star", sub => sub.Command("bookmark", enabled: isPage).Command("bookmarks").Command("bookmarksBar", ticked: App.Settings.Current.Tabs.ShowBookmarksBar))
            .Command("downloads", "Downloads")
            .Sub("Extensions", "puzzlepiece.extension", sub => Extensions(window, sub, at)).Line()
            .Sub("Page", "doc", sub => sub.Command("reader", enabled: Addresses.IsWebPage(tab?.Url), ticked: (tab?.Page as Page)?.Card.Reader is not null).Line().Command("find", enabled: isPage).Command("print", enabled: isPage).Command("savePage", enabled: isPage).Command("screenshot", enabled: isPage).Command("viewSource", enabled: isPage).Line()
                .Command("zoomIn", enabled: isPage).Command("zoomOut", enabled: isPage).Command("zoomReset", tab is null ? null : $"Actual Size (now {Math.Round(tab.Zoom * 100)}%)", enabled: isPage).Line()
                .Item("Block Ads on This Site", "hand.raised.fill", () => _ = window.ToggleBlocking(tab!), enabled: App.Settings.Current.Privacy.BlockAds && Addresses.IsWebPage(tab?.Url),
                    ticked: App.Settings.Current.Privacy.BlockAds && !App.Settings.Current.Privacy.AllowsAds(Addresses.Host(tab?.Url)))
                .Command("devTools", enabled: isPage))
            .Sub("View", "macwindow", sub => sub.Command("toggleSidebar").Command("toggleLayout", ticked: App.Settings.Current.Tabs.Layout == TabLayout.Horizontal).Command("split", enabled: isPage)
                .Command("splitClose", enabled: window.Browser.CurrentSpace.Split is not null).Line().Command("fullScreen"))
            .Line().Command("settings").Command("about").Line().Command("quit")
            .Show(at);
    }

    /// <summary>Clicking one is clicking its button.</summary>
    public static Menu Extensions(MainWindow window, Menu menu, FrameworkElement at)
    {
        if (ExtensionStores.Find(window.Browser.SelectedTab?.Url) is { } offered && App.Extensions.Find(offered.Id) is null)
            menu.Item("Add This Extension to Tuff…", "plus", () => _ = App.Extensions.AddFromStore(offered.Source, offered.Id, window)).Line();
        foreach (var record in App.Extensions.All.Where(r => r.Enabled && (!window.Browser.IsPrivate || r.AllowIncognito == true)))
            menu.Item(Short(record.Name), "puzzlepiece.extension", () => ExtensionPopup.Click(window, record, at), image: App.Extensions.Icon(record));
        return menu.Line().Command("extensions", "Manage Extensions…");
    }

    private static string Short(string text) => text.Length > 48 ? text[..47].TrimEnd() + "…" : text;
}
