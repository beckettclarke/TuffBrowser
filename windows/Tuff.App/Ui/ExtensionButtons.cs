using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Tuff.Model;

namespace Tuff;

/// <summary>An extension's button, with the badge and icon it has set for the tab in front, and its right-click menu.</summary>
public static class ExtensionButtons
{
    public static FrameworkElement Face(MainWindow window, ExtensionRecord record, double size = 16)
    {
        var theme = window.Theme;
        var look = App.ExtensionHost.Look(window, record);
        var image = (look.Icon is { } own ? Picture(record, own) : null) ?? App.Extensions.Icon(record);
        FrameworkElement icon = image is not null ? new Image { Source = image, Width = size, Height = size } : new Icon("puzzlepiece.extension", size - 1, theme.Ink(0.7));
        (icon.HorizontalAlignment, icon.VerticalAlignment, icon.Opacity) = (HorizontalAlignment.Center, VerticalAlignment.Center, look.IsEnabled ? 1 : 0.4);
        if (look.Badge is not { } text) return icon;
        var badge = new Border
        {
            Child = new TextBlock { Text = text, FontSize = 8.5, FontWeight = Microsoft.UI.Text.FontWeights.Bold, FontFamily = Views.Font, Foreground = theme.Fixed(look.Text), HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(0, -1, 0, 0) },
            Background = theme.Fixed(look.Background), CornerRadius = new CornerRadius(5), Height = 12, MinWidth = 12, Padding = new Thickness(3, 0, 3, 0), IsHitTestVisible = false,
            HorizontalAlignment = HorizontalAlignment.Right, VerticalAlignment = VerticalAlignment.Bottom,
        };
        return new Grid { Width = size + 10, Height = size + 9, Children = { icon, badge }, HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center };
    }

    private static Microsoft.UI.Xaml.Media.ImageSource? Picture(ExtensionRecord record, string from)
    {
        try { return App.Extensions.Picture(record, from); }
        catch (Exception e) when (e is FormatException or ArgumentException or IOException) { return null; }
    }

    /// <summary>Changes when what `Face` draws does.</summary>
    public static string Stamp(MainWindow window, ExtensionRecord record)
    {
        var look = App.ExtensionHost.Look(window, record);
        return $"{record.Id}{record.Version}{look.Badge}|{look.Background}|{look.Text}|{look.Title}|{look.Icon?.Length}{look.Icon?.GetHashCode()}|{look.IsEnabled}";
    }

    public static string Title(MainWindow window, ExtensionRecord record) => App.ExtensionHost.Look(window, record).Title;

    /// <summary>The menu of its button: its own items, then Tuff's.</summary>
    /// <param name="pin">Pins or unpins it, where there's more to that than the setting.</param>
    public static Menu Menu(MainWindow window, ExtensionRecord record, Action? pin = null)
    {
        var (extensions, host, browser) = (App.Extensions, App.ExtensionHost, window.Browser);
        var menu = new Menu(window);
        host.AddMenu(menu, window, record);
        if (host.PanelUrl(window, record) is not null)
            menu.Item(window.Panel.Record == record ? "Close Side Panel" : "Open Side Panel", "sidebar.right", () => window.Panel.Toggle(record)).Line();
        if (extensions.ManifestOf(record).OptionsPage is { } options)
            menu.Item("Options…", "slider.horizontal.3", () => window.Open($"chrome-extension://{record.Id}/{options.TrimStart('/')}"));
        Access(menu, window, record);
        var links = Extensions.Links(record);
        menu.Sub("Use In", "square.stack", sub =>
        {
            sub.Item("All Spaces", "square.grid.2x2", () => _ = extensions.SetLinks(record, null), ticked: links.Count == 0).Line();
            if (browser.Profiles.Count > 1) foreach (var profile in browser.Profiles) sub.Item(profile.Name, profile.Icon, () => _ = extensions.ToggleLink(record, profile.Id), ticked: links.Contains(profile.Id));
            sub.Line();
            foreach (var space in browser.Spaces) sub.Item(space.Name, space.Icon, () => _ = extensions.ToggleLink(record, space.Id), ticked: links.Contains(space.Id));
        });
        var isPinned = record.Pinned == true;
        menu.Item(isPinned ? "Unpin" : "Pin Beside the Address", isPinned ? "pin.slash" : "pin", pin ?? (() => extensions.SetPinned(record, !isPinned)));
        menu.Item("Manage Extension…", "puzzlepiece.extension", () => SettingsWindow.Open("extensions/" + record.Id)).Line();
        return menu.Item($"Remove “{Tuff.Menu.Short(record.Name)}”…", "trash", () => _ = extensions.AskToRemove(record, window.Prompts), color: Theme.Red);
    }

    /// <summary>Where it may read and change pages, for the site in front: only if it asks for that site.</summary>
    private static void Access(Menu menu, MainWindow window, ExtensionRecord record)
    {
        var extensions = App.Extensions;
        if (window.Browser.SelectedTab?.Url is not { } url || !Addresses.IsWebPage(url) || MatchPattern.ForSite(url) is not { } site || !extensions.AsksFor(record, url)) return;
        var host = Addresses.Host(url)!;
        var isOnSite = record.Access == SiteAccess.Specific && record.AllowedSites?.Contains(site) == true;
        menu.Sub("Site Access", "hand.raised", sub => sub
            .Item("When You Click It", "cursorarrow.click", () => _ = extensions.ChangeAccess(record, r =>
            {
                var sites = (r.AllowedSites ?? []).Where(s => s != site).ToList();
                (r.AllowedSites, r.SiteAccess) = (sites.Count > 0 ? sites : null, r.Access == SiteAccess.Specific && sites.Count > 0 ? SiteAccess.Specific : SiteAccess.OnClick);
            }), ticked: record.Access == SiteAccess.OnClick || record.Access == SiteAccess.Specific && !isOnSite)
            .Item($"On {host}", "globe", () => _ = extensions.ChangeAccess(record, r => (r.AllowedSites, r.SiteAccess) = ([.. (r.Access == SiteAccess.All ? [] : r.AllowedSites ?? []).Union([site])], SiteAccess.Specific)), ticked: isOnSite)
            .Item("On All Sites", "network", () => _ = extensions.ChangeAccess(record, r => r.SiteAccess = null), ticked: record.Access == SiteAccess.All));
    }
}
