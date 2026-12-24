using System.Text.Json.Nodes;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Tuff.Model;

namespace Tuff;

/// <summary>Settings → Mods: small extras that change how Tuff works, each with a page of its own. The Mac's Settings/ModsPage.swift.</summary>
public sealed partial class SettingsWindow
{
    private sealed record Mod(string Id, string Title, string Symbol, string Summary, Func<AppSettings, bool>? IsOn = null, Action<AppSettings, bool>? Set = null);

    private static readonly Mod[] s_mods =
    [
        new("bangs", "DuckDuckGo Bangs", "!", "Type !yt, !w, !gh… before or after a search to search that site directly.", s => s.Mods.Bangs, (s, on) => s.Mods.Bangs = on),
        new("tracking", "Strip Tracking Parameters", "sparkles", "Clean tracking query parameters from links as you open or copy them.", s => s.Mods.StripTrackingParams, (s, on) => s.Mods.StripTrackingParams = on),
        new("cookies", "Hide Cookie Banners", "hand.raised", "Hide cookie-consent pop-ups using uBO’s cookie notices filter list.", s => s.Mods.HideCookieBanners, (s, on) => s.Mods.HideCookieBanners = on),
        new("sites", "Per-Site Mods", "paintbrush", "Inject custom CSS or JavaScript on specific sites, or zap page elements."),
        new("links", "Link Routing", "arrow.triangle.branch", "Route links from other apps or matching hosts into a specific space."),
        new("media", "Media Player", "music.note", "A card in the sidebar with the song, the artist and the cover.", s => s.Mods.MediaPlayer, (s, on) => s.Mods.MediaPlayer = on),
    ];

    private void Mods()
    {
        Subtitle("Small extras that change how Tuff works. Click a mod to configure it.");
        Group(null, [.. s_mods.Select(ModRow)]);
    }

    private Grid ModRow(Mod mod)
    {
        var tile = new Border { Width = 34, Height = 34, CornerRadius = new CornerRadius(9), BorderThickness = new Thickness(1), HorizontalAlignment = HorizontalAlignment.Left };
        void Colour(bool isOn)
        {
            (tile.Background, tile.BorderBrush) = isOn ? (_theme.Accent(0.22), _theme.Accent(0.45)) : (_theme.Ink(0.07), _theme.Ink(0.12));
            var brush = isOn ? _theme.Accent() : _theme.Ink(0.5);
            tile.Child = mod.Symbol == "!" ? new TextBlock { Text = "!", FontSize = 18, FontWeight = Microsoft.UI.Text.FontWeights.ExtraBold, Foreground = brush, FontFamily = Views.Font, HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center }
                : new Icon(mod.Symbol, 17, brush) { HorizontalAlignment = HorizontalAlignment.Center };
        }
        Colour(mod.IsOn?.Invoke(Now) ?? true);
        var words = Views.Column(2, Views.Text(mod.Title, 13.5, _theme.Ink(0.92), bold: true), Views.Text(mod.Summary, 12, _theme.Ink(0.55), wrap: true));
        words.VerticalAlignment = VerticalAlignment.Center;
        var open = new PlainButton { Content = Views.Columns("46,*,auto", tile, words, new Icon("chevron.right", 10, _theme.Ink(0.4)).At(left: 12)).At(14, 11, 14, 11), Hover = _theme.Ink(0.05), HorizontalAlignment = HorizontalAlignment.Stretch };
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(open, mod.Title);
        open.Click += (_, _) => Show("mods/" + mod.Id);
        var row = Views.Columns("*,auto", open, new Border());
        row.Tag = mod.Title;
        if (mod.IsOn is null) return row;
        // Beside the button, not in it: a switch in a button would be hard to reach by keyboard.
        var toggle = new ToggleSwitch { IsOn = mod.IsOn(Now), OnContent = null, OffContent = null, MinWidth = 0, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(0, 0, 14, 0) };
        toggle.Toggled += (_, _) => { Change(s => mod.Set!(s, toggle.IsOn)); Colour(toggle.IsOn); };
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(toggle, mod.Title);
        Grid.SetColumn(toggle, 1);
        row.Children.Add(toggle);
        return row;
    }

    private void ModPage(string id)
    {
        if (s_mods.FirstOrDefault(m => m.Id == id) is not { } mod) { Show("mods"); return; }
        Within("mods", mod.Title, mod.Summary);
        Grid Enabled(bool redraws = false) => Told("Enabled", null, mod.IsOn!(Now), on => { Change(s => mod.Set!(s, on)); if (redraws) Again(); });
        switch (id)
        {
            case "sites": SiteModRows(); break;
            case "links": LinkRouteRows(); break;
            case "bangs":
                Group(null, Enabled(redraws: true));
                Footer("Bangs go straight to the site, without a stop at DuckDuckGo. Tuff downloads DuckDuckGo’s list of bangs once a week. Press Backspace at the start of the bar to take a bang back out.");
                if (Now.Mods.Bangs) BangRows();
                break;
            case "media":
                Group(null, Enabled());
                Footer("Shows what’s playing in another tab at the bottom of the sidebar. Hover it for play / pause, previous / next and mute; click it to go to the tab.");
                Group("Options",
                    Told("Show music on its own tab", "Keep the card while you’re on Spotify or another music site. Never for a video you’re watching.", Now.Mods.MediaPlayerOnItsTab, on => Change(s => s.Mods.MediaPlayerOnItsTab = on)),
                    Told("Album colours", "Colour the card with a soft blend of the cover’s main colours.", Now.Mods.MediaPlayerTint, on => Change(s => s.Mods.MediaPlayerTint = on)),
                    Told("Glass", "Float the card over your tabs as frosted glass, so they show through it as you scroll.", Now.Mods.MediaPlayerGlass, on => Change(s => s.Mods.MediaPlayerGlass = on)),
                    Told("Visualizer", "Three bars that bounce while it plays.", Now.Mods.MediaPlayerVisualizer, on => Change(s => s.Mods.MediaPlayerVisualizer = on)),
                    Told("Progress line", "How far through the song it is, along the bottom.", Now.Mods.MediaPlayerProgress, on => Change(s => s.Mods.MediaPlayerProgress = on)));
                break;
            case "tracking":
                Group(null, Enabled());
                Footer("Removes utm_*, fbclid, gclid, msclkid, igshid, and similar tracking parameters from clicked links. You can also use Copy Clean Link, or right-click any link.");
                break;
            case "cookies":
                Group(null, Enabled(), Now.Privacy.BlockAds ? null : Row("Ad blocker is off", "Turn on “Block ads and trackers” in Privacy & Security for this mod to run.", Link("Privacy", "privacy", "Block ads and trackers"), "hand.raised"));
                Footer("Adds uBlock Origin’s Cookie Notices list to Tuff’s built-in blocker. Off by default to keep every page as fast as possible.");
                break;
        }
    }

    private async void BangRows()
    {
        var section = _section;
        App.Core.Tell("search.prepare");
        async Task<JsonObject?> Find(string trigger) => await App.Core.Try("bangs.find", new() { ["trigger"] = trigger }) as JsonObject;
        List<FrameworkElement> examples = [];
        foreach (var trigger in new[] { "g", "yt", "w", "gh", "r", "a" })
            if (await Find(trigger) is { } bang)
                examples.Add(Views.Row(7, Views.KeyHint("!" + trigger, _theme.Ink(0.85), _theme.Ink(0.1)), new Icon("arrow.right", 9, _theme.Ink(0.35)), Views.Text(Said(bang, "name"), 12.5, _theme.Ink(0.85), bold: true)));
        var status = await App.Core.Try("bangs.status") as JsonObject;
        var custom = (await App.Core.Try("bangs.custom") as JsonArray)?.OfType<JsonObject>().ToList() ?? [];
        if (_section != section || _page.Children.Count > 4) return;

        var field = Fields.Box(_theme, "!imdb", 13);
        field.FontFamily = Views.Mono;
        var frame = Fields.Framed(_theme, field);
        frame.Width = 150;
        var lookup = Row("Look up a bang", "See where a bang goes.", frame);
        var words = ((StackPanel)lookup.Children[0]).Children.OfType<TextBlock>().Last();
        field.TextChanged += async (_, _) =>
        {
            var trigger = field.Text.Trim().Trim('!');
            var found = trigger.Length == 0 ? null : await Find(trigger);
            if (trigger != field.Text.Trim().Trim('!')) return;
            words.Text = trigger.Length == 0 ? "See where a bang goes." : found is null ? $"No bang called !{trigger}." : $"!{Said(found, "trigger")} searches {Said(found, "name")} ({Said(found, "domain")}).";
        };

        var tryIt = Views.Column(10, Views.Column(2, Views.Text("Try it", 13.5, _theme.Ink()), Views.Text("Type one of these in the command bar, then a space.", 12, _theme.Ink(0.55))), Views.Cells(3, examples, 8));
        tryIt.Padding = new Thickness(14, 11, 14, 11);
        PlainButton update = null!;
        update = Button("Update Now", async () =>
        {
            update.IsEnabled = false;
            update.Content = Views.Text("Updating…", 12.5, _theme.Ink(0.6), bold: true).At(14, 0, 14, 1);
            await App.Core.Try("bangs.update");
            for (var i = 0; i < 60; i++)
            {
                await Task.Delay(500);
                if (_section != section) return;
                if ((await App.Core.Try("bangs.status") as JsonObject)?["updating"]?.GetValue<bool>() != true) break;
            }
            Again();
        });
        Group("Bangs", tryIt, lookup, Row("Bang list", ListSays(status), update));
        Group("Custom bangs", [
            Row("Your bangs", custom.Count == 0 ? "Define your own !bangs or override built-in ones." : $"{custom.Count} custom {(custom.Count == 1 ? "bang" : "bangs")}.", Button("Add Bang…", () => _ = EditBang(null))),
            .. custom.Select(bang => Row($"!{Said(bang, "trigger")} · {Said(bang, "name")}", Said(bang, "template"), Views.Row(6, Button("Edit…", () => _ = EditBang(bang)), Button("Remove", async () => { await App.Core.Try("bangs.remove", new() { ["trigger"] = Said(bang, "trigger") }); Again(); }, danger: true))))]);

        static string ListSays(JsonObject? status)
        {
            if (status is null) return "Not available: the part of Tuff that knows them isn’t running.";
            if (status["error"] is JsonValue error && error.TryGetValue<string>(out var why)) return $"Couldn’t update: {why}";
            var count = $"{status["count"]?.GetValue<int>() ?? 0:N0}";
            if (status["updated"] is not JsonValue when || !when.TryGetValue<double>(out var seconds)) return status["updating"]?.GetValue<bool>() == true ? "Downloading DuckDuckGo’s list…" : $"{count} built in. DuckDuckGo’s full list hasn’t been downloaded yet.";
            return $"{count} bangs from DuckDuckGo, updated {Ago(DateTimeOffset.FromUnixTimeSeconds((long)seconds))}.";
        }
    }

    private async Task EditBang(JsonObject? bang)
    {
        string Now(string key) => bang is null ? "" : Said(bang, key);
        var result = await _prompts.Ask(new Prompt
        {
            Symbol = "magnifyingglass", Title = bang is null ? "Add Custom Bang" : $"Edit !{Now("trigger")}", Message = "Use %s or {{{s}}} where the search query goes.", Confirm = bang is null ? "Add" : "Save",
            Fields = [new("Trigger (e.g. jira)", Now("trigger")), new("Name (e.g. Jira)", Now("name")), new("Search URL (e.g. https://jira.example.com/search?q=%s)", Now("template"))],
        });
        if (!result.Confirmed) return;
        var saved = await App.Core.Try("bangs.save", new() { ["trigger"] = result.Fields[0], ["name"] = result.Fields[1], ["template"] = result.Fields[2], ["replacing"] = bang is null ? null : Now("trigger") });
        if (saved is null) await _prompts.Present(new Prompt { Symbol = "exclamationmark.triangle", Title = "The bang wasn’t saved", Message = "It needs a trigger without spaces, and an http(s) address with %s in it.", Confirm = "OK", Cancel = null });
        Again();
    }
}
