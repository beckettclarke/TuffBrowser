using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Tuff.Model;

namespace Tuff;

/// <summary>Settings → Extensions, and each one's own page there (the Mac's Settings/ExtensionDetailSettings.swift).</summary>
public sealed partial class SettingsWindow
{
    private static MainWindow? Front(bool bring = true)
    {
        var window = App.ActiveWindow ?? App.Windows.FirstOrDefault();
        if (bring) window?.BringForward();
        return window;
    }

    private static string Describe(ExtensionRecord record)
    {
        var from = record.Source switch { ExtensionSource.Chrome => "Chrome Web Store", ExtensionSource.Edge => "Edge Add-ons", ExtensionSource.Firefox => "Firefox Add-ons", _ => "Added by you" };
        return $"Version {record.VersionName ?? record.Version} · {from}{(App.Extensions.HasUpdate(record) ? " · Updates when Tuff next starts" : "")}";
    }

    private void ExtensionList()
    {
        var field = Fields.Box(_theme, "Address in the store", 13);
        var frame = Fields.Framed(_theme, field);
        frame.Width = 220;
        async void Add()
        {
            if (ExtensionStores.Find(field.Text) is not { } found) { await _prompts.Present(new Prompt { Symbol = "puzzlepiece.extension", Title = "That isn’t an extension’s page", Message = "Copy the address of the extension’s own page in the Chrome Web Store, Edge Add-ons or Firefox Add-ons.", Confirm = "OK", Cancel = null }); return; }
            if (Front() is { } window) await App.Extensions.AddFromStore(found.Source, found.Id, window);
        }
        void Visit(string url) => Front()?.Open(url);
        async void Load(Func<Window, Task<string?>> pick)
        {
            if (await pick(this) is { } path && Front() is { } window) await App.Extensions.AddLocal(path, window);
        }
        Group("Add extensions",
            Row("Get extensions", "Open one’s page in a store and add it with the button there, or from the page menu.", Views.Row(6, Button("Chrome", () => Visit("https://chromewebstore.google.com/category/extensions")), Button("Edge", () => Visit("https://microsoftedge.microsoft.com/addons")), Button("Firefox", () => Visit("https://addons.mozilla.org/firefox/extensions/")))),
            Row("Add by address", null, Views.Row(6, frame, Button("Add", Add))),
            Row("Add your own", "A folder with an extension you’re making, or a CRX, XPI or ZIP file.", Views.Row(6, Button("Folder…", () => Load(Pickers.Folder)), Button("File…", () => Load(w => Pickers.Open(w, ".crx", ".xpi", ".zip"))))));

        var all = App.Extensions.All;
        if (all.Count == 0) Group("Installed", Row("No extensions yet", "Ad blocking, passwords and translation are already part of Tuff.", new Border()));
        else Group("Installed", [.. all.Select(ExtensionRow)]);
        if (all.Any(r => r.Source != ExtensionSource.Unpacked))
            Group(null, Switch("Update extensions by themselves", "An update that asks for more access waits until you add the extension again.", Now.General.AutoUpdateExtensions, (s, value) => s.General.AutoUpdateExtensions = value),
                Row("Check for updates", null, Button("Check Now", async () =>
                {
                    var count = await App.Extensions.Refresh(force: true);
                    if (_section == "extensions") Again();
                    Front(false)?.Toast("puzzlepiece.extension", count == 0 ? "Your extensions are up to date" : count == 1 ? "1 extension updated" : $"{count} extensions updated");
                })));
    }

    private Grid ExtensionRow(ExtensionRecord record)
    {
        FrameworkElement icon = App.Extensions.Icon(record) is { } image ? new Image { Source = image, Width = 24, Height = 24, HorizontalAlignment = HorizontalAlignment.Left } : new Icon("puzzlepiece.extension", 20, _theme.Ink(0.6)) { HorizontalAlignment = HorizontalAlignment.Left };
        var words = Views.Column(2, Views.Text(record.Name, 13.5, _theme.Ink(0.92), bold: true), Views.Text(Describe(record), 12, _theme.Ink(0.55), wrap: true));
        words.VerticalAlignment = VerticalAlignment.Center;
        var open = new PlainButton { Content = Views.Columns("36,*,auto", icon, words, new Icon("chevron.right", 10, _theme.Ink(0.4)).At(left: 12)).At(14, 10, 14, 10), Hover = _theme.Ink(0.05), HorizontalAlignment = HorizontalAlignment.Stretch };
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(open, record.Name);
        open.Click += (_, _) => Show("extensions/" + record.Id);
        var toggle = new ToggleSwitch { IsOn = record.Enabled, OnContent = null, OffContent = null, MinWidth = 0, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(0, 0, 14, 0) };
        toggle.Toggled += (_, _) => _ = App.Extensions.SetEnabled(record, toggle.IsOn);
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(toggle, record.Name);
        var row = Views.Columns("*,auto", open, toggle);
        row.Tag = record.Name;
        return row;
    }

    private void ExtensionPage(string id)
    {
        if (App.Extensions.Find(id) is not { } record) { Show("extensions"); return; }
        var extensions = App.Extensions;
        var manifest = extensions.ManifestOf(record);
        void Allow(Action<ExtensionRecord> change, bool redraws = false) { _ = extensions.ChangeAccess(record, change); if (redraws) Again(); }
        Within("extensions", record.Name, Describe(record));
        Group(null,
            Told("Enabled", null, record.Enabled, on => _ = extensions.SetEnabled(record, on)),
            Told("Show beside the address", "Otherwise its button stays in the page menu.", record.Pinned == true, on => extensions.SetPinned(record, on)),
            Told("Allow in Incognito", "Off by default so Incognito windows stay private. When on, it can run in Incognito windows, with separate private data.", record.AllowIncognito == true, on => _ = extensions.SetIncognito(record, on)),
            Told("Allow access to file URLs", "Let it read and change pages opened from your PC.", record.FileAccess != false, on => Allow(r => r.FileAccess = on ? null : false)));

        // Where
        var sites = manifest.Sites.Concat(record.MoreSites ?? []).Distinct().ToList();
        (string Label, SiteAccess Value)[] places = [("All sites", SiteAccess.All), ("Specific sites", SiteAccess.Specific), ("When clicked", SiteAccess.OnClick), ("No sites", SiteAccess.None)];
        var rows = new List<FrameworkElement>
        {
            Pick("This extension can read and change", [.. places.Select(p => p.Label)], Array.FindIndex(places, p => p.Value == record.Access), i => Allow(r => r.SiteAccess = places[i].Value == SiteAccess.All ? null : places[i].Value, redraws: true),
                sites.Count == 0 ? "It asks for no sites in its manifest." : null),
        };
        if (record.Access == SiteAccess.Specific)
        {
            foreach (var site in record.AllowedSites ?? []) rows.Add(Row(site, null, Button("Remove", () => Allow(r => r.AllowedSites?.Remove(site), redraws: true))));
            var box = Fields.Box(_theme, "https://example.com/* or *://*.example.com/*", 13);
            var frame = Fields.Framed(_theme, box);
            void Add()
            {
                if (MatchPattern.ForSite(box.Text) is not { } site) { frame.BorderBrush = _theme.Fixed(Theme.Red); return; }
                Allow(r => r.AllowedSites = [.. (r.AllowedSites ?? []).Union([site])], redraws: true);
            }
            box.KeyDown += (_, e) => { if (e.Key == global::Windows.System.VirtualKey.Enter) { e.Handled = true; Add(); } };
            var add = Views.Columns("*,auto", frame, Button("Add", Add).At(left: 8));
            add.Padding = new Thickness(14, 10, 14, 10);
            rows.Add(add);
        }
        Group("Site access", [.. rows]);
        var asks = sites.Count == 0 ? "" : $"It asks for: {string.Join(", ", sites.Take(4))}{(sites.Count > 4 ? $" and {sites.Count - 4} more" : "")}. ";
        var how = record.Access switch
        {
            SiteAccess.Specific => "Use match patterns such as https://*.example.com/*.",
            SiteAccess.OnClick => "It runs on a site only after you click its button or press its shortcut there, until the tab goes to another site.",
            _ => "",
        };
        if ((asks + how).Trim() is { Length: > 0 } footer) Footer(footer);

        // What
        var named = manifest.Named.Concat(manifest.Optional).Where(p => !p.Contains("://") && p != "<all_urls>").Distinct().ToList();
        if (named.Count > 0)
        {
            Group("Permissions", [.. named.Select(name =>
            {
                var (title, help, symbol) = ExtensionManifest.About(name);
                // What it may still ask for is off until it has.
                var isAsked = manifest.Named.Contains(name) || record.MorePermissions?.Contains(name) == true;
                var toggle = new ToggleSwitch { IsOn = isAsked && record.DeniedPermissions?.Contains(name) != true, OnContent = null, OffContent = null, MinWidth = 0 };
                toggle.Toggled += (_, _) => Allow(r =>
                {
                    var denied = (r.DeniedPermissions ?? []).Where(p => p != name).ToList();
                    if (!toggle.IsOn) denied.Add(name);
                    else if (!manifest.Named.Contains(name)) r.MorePermissions = [.. (r.MorePermissions ?? []).Union([name])];
                    r.DeniedPermissions = denied.Count > 0 ? [.. denied.Order()] : null;
                });
                Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(toggle, title);
                return (FrameworkElement)Row(title, help, toggle, symbol);
            })]);
            Footer("Switching one off starts the extension again without it. Extensions can stop working when a permission they rely on is off.");
        }

        if (ExtensionHost.CommandsOf(record).ToList() is { Count: > 0 } commands)
            Group("Shortcuts", [.. commands.Select(command =>
            {
                var chip = Button(command.Keys.Length > 0 ? command.Keys : "None", () => { });
                chip.Click += (_, _) => Record(chip, keys => { (record.Shortcuts ??= [])[command.Name] = keys; extensions.ShortcutsChanged(); });
                return Row(command.Description, command.Keys.Length > 0 && App.Shortcuts.Find(command.Keys) is { } taken ? $"Tuff uses these keys for {taken.Title.TrimEnd('…')}." : null, chip);
            })]);

        Group("Manage",
            manifest.OptionsPage is { } options ? Row("Options", null, Button("Open", () => Front()?.Open($"chrome-extension://{record.Id}/{options.TrimStart('/')}")), "slider.horizontal.3") : null,
            Row("Reload", record.Source == ExtensionSource.Unpacked && record.Path is not null ? "Takes what’s in its folder now, and starts it again." : "Starts the extension again and refreshes its open pages.", Button("Reload", async () =>
            {
                if (record.Source == ExtensionSource.Unpacked && record.Path is { } path && (Directory.Exists(path) || File.Exists(path)) && Front(false) is { } window) await extensions.AddLocal(path, window);
                else await extensions.Restart(record);
                if (_section == "extensions/" + id) Again();
            }), "arrow.clockwise"),
            record.Source == ExtensionSource.Unpacked ? null : Row("Update", null, Button("Check for Update", async () =>
            {
                var count = await extensions.Refresh(force: true, only: record);
                if (_section == "extensions/" + id) Again();
                Front(false)?.Toast("puzzlepiece.extension", count == 0 ? $"{record.Name} is up to date" : extensions.HasUpdate(record) ? $"{record.Name} updates when Tuff next starts" : $"{record.Name} is now {record.VersionName ?? record.Version}");
            }), "arrow.down.circle"),
            Row("Files", Extensions.Folder(record.Id), Button("Show", () => Downloads.Reveal(Path.Combine(Extensions.Folder(record.Id), "manifest.json"))), "folder"),
            Row("ID", record.Id, new Border(), "number"),
            Row("Remove", "Deletes the extension and its settings.", Button("Remove…", async () => { if (await extensions.AskToRemove(record, _prompts)) Show("extensions"); }, danger: true), "trash"));
    }
}
