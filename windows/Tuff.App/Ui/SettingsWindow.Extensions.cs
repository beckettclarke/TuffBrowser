using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Tuff.Model;

namespace Tuff;

/// <summary>Settings → Extensions.</summary>
public sealed partial class SettingsWindow
{
    private static MainWindow? Front(bool bring = true)
    {
        var window = App.ActiveWindow ?? App.Windows.FirstOrDefault();
        if (bring) window?.BringForward();
        return window;
    }

    private void ExtensionList()
    {
        var field = Fields.Box(_theme, "Address in the store", 13);
        var frame = Fields.Framed(_theme, field);
        frame.Width = 220;
        async void Add()
        {
            if (ExtensionStores.Find(field.Text) is not { } found) { await _prompts.Present(new Prompt { Symbol = "puzzlepiece.extension", Title = "That isn’t an extension’s page", Message = "Copy the address of the extension’s own page in the Chrome Web Store or Edge Add-ons.", Confirm = "OK", Cancel = null }); return; }
            if (Front() is { } window) await App.Extensions.AddFromStore(found.Source, found.Id, window);
        }
        void Visit(string url) => Front()?.Open(url);
        async void Load(Func<Window, Task<string?>> pick)
        {
            if (await pick(this) is { } path && Front() is { } window) await App.Extensions.AddLocal(path, window);
        }
        Group(null,
            Row("Get extensions", "Open one’s page in a store, then use the puzzle piece beside the address.", Views.Row(6, Button("Chrome Web Store", () => Visit("https://chromewebstore.google.com/category/extensions")), Button("Edge Add-ons", () => Visit("https://microsoftedge.microsoft.com/addons")))),
            Row("Add by address", null, Views.Row(6, frame, Button("Add", Add))),
            Row("Add your own", "A folder with an extension you’re making, or a CRX or ZIP file.", Views.Row(6, Button("Folder…", () => Load(Pickers.Folder)), Button("File…", () => Load(w => Pickers.Open(w, ".crx", ".zip"))))));

        var all = App.Extensions.All;
        if (all.Count == 0) Group(null, Row("No extensions yet", "Ad blocking, passwords and translation are already part of Tuff.", new Border()));
        foreach (var record in all)
        {
            var on = new ToggleSwitch { IsOn = record.Enabled, OnContent = null, OffContent = null, MinWidth = 0 };
            on.Toggled += (_, _) => _ = App.Extensions.SetEnabled(record, on.IsOn);
            Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(on, record.Name);
            var more = Views.IconButton(_theme, "ellipsis", $"More for {record.Name}", () => { });
            more.Click += (_, _) => More(record, more);
            var icon = App.Extensions.Icon(record) is { } image ? (UIElement)new Image { Source = image, Width = 22, Height = 22 } : new Icon("puzzlepiece.extension", 18, _theme.Ink(0.6));
            var from = record.Source switch { ExtensionSource.Chrome => "Chrome Web Store", ExtensionSource.Edge => "Edge Add-ons", _ => "Added by you" };
            Group(null, Row(record.Name, $"Version {record.VersionName ?? record.Version} · {from}{(App.Extensions.HasUpdate(record) ? " · Updates when Tuff next starts" : "")}", Views.Row(8, icon, on, more)));
        }
        if (all.Any(r => r.Source != ExtensionSource.Unpacked))
            Group(null, Switch("Update extensions by themselves", "An update that asks for more access waits until you add the extension again.", Now.General.AutoUpdateExtensions, (s, value) => s.General.AutoUpdateExtensions = value),
                Row("Check for updates", null, Button("Check Now", async () =>
                {
                    var count = await App.Extensions.Refresh(force: true);
                    if (_section != "extensions") return;
                    Show("extensions");
                    Front(false)?.Toast("puzzlepiece.extension", count == 0 ? "Your extensions are up to date" : "Updates are ready for when Tuff next starts");
                })));
    }

    private void More(ExtensionRecord record, FrameworkElement at)
    {
        if (Front(false) is not { } window) return;
        void Again() { if (_section == "extensions") Show("extensions"); }
        var menu = new Menu(window);
        menu.Item("Show Beside the Address", "pin", () => { App.Extensions.SetPinned(record, record.Pinned != true); Again(); }, ticked: record.Pinned == true)
            .Item("Allow in Incognito", "eyeglasses", () => _ = App.Extensions.SetIncognito(record, record.AllowIncognito != true), ticked: record.AllowIncognito == true);
        try
        {
            if (record.Enabled && new ExtensionManifest(Extensions.Folder(record.Id)).OptionsPage is { } options)
                menu.Item("Options…", "gearshape.fill", () => Front()?.Open($"chrome-extension://{record.Id}/{options.TrimStart('/')}"));
        }
        catch (ExtensionException) { }
        if (record.Source == ExtensionSource.Unpacked && record.Path is { } path) menu.Item("Load Again", "arrow.clockwise", async () => { if (Front() is { } front) await App.Extensions.AddLocal(path, front); Again(); });
        menu.Line().Item("Remove…", "trash", async () =>
        {
            if (!await _prompts.Present(new Prompt { Symbol = "puzzlepiece.extension.fill", Title = $"Remove “{record.Name}”?", Message = "What it saved on this PC is deleted too.", Confirm = "Remove", Destructive = true })) return;
            await App.Extensions.Remove(record);
            Again();
        }, color: Theme.Red);
        menu.Show(at);
    }
}
