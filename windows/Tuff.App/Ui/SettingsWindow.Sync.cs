using System.Text.Json.Nodes;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Tuff.Model;

namespace Tuff;

/// <summary>Settings → Sync.</summary>
public sealed partial class SettingsWindow
{
    private string _syncShown = "";

    /// <summary>Redraws itself while it shows, when something changed: sync goes on in the core.</summary>
    private async void Sync()
    {
        _syncShown = "";
        var place = Views.Column(18);
        _page.Children.Add(place);
        while (_page.Children.Contains(place) && s_open == this)
        {
            var status = await App.Core.Try("sync.status") as JsonObject;
            if (!_page.Children.Contains(place)) return;
            var text = status?.ToJsonString() ?? "none";
            if (text != _syncShown)
            {
                _syncShown = text;
                // Groups go on the page: moved from there to their place.
                var before = _page.Children.Count;
                if (status is null) Group(null, Row("Sync isn’t available", "The part of Tuff that syncs isn’t running. Start Tuff again.", new Border()));
                else SyncGroups(status);
                var made = _page.Children.Skip(before).ToList();
                foreach (var group in made) _page.Children.Remove(group);
                place.Children.Clear();
                foreach (var group in made) place.Children.Add(group);
            }
            await Task.Delay(1000);
        }
    }

    private void SyncGroups(JsonObject status)
    {
        bool On(string key) => status[key]?.GetValue<bool>() == true;
        void Tell(string method, JsonObject? with = null) { App.Core.Tell(method, with); _syncShown = ""; }
        var error = status["error"]?.GetValue<string>();
        if (!On("signedIn"))
        {
            Group("Mozilla account",
                Row(On("finishing") ? "Setting up your account…" : "Sync with Firefox, Zen and Tuff on your other devices", "Sign in on Mozilla’s page, in a new tab. Make an account there if you don’t have one.",
                    On("finishing") ? new Border() : Button("Sign In…", () => { Tell("sync.signIn"); App.Windows.FirstOrDefault(w => w.Browser == App.MainBrowser)?.BringForward(); })),
                error is null ? null : Row("Couldn’t sign in", error, new Border()));
            Group("Tuff on Apple devices", Row("iCloud works only on Apple’s devices", "Sign in to the same Mozilla account in Tuff on your Mac. It can use iCloud at the same time, and passes everything on to your iPhone.", new Border()));
            Group("Google account", Row("Bring over what’s in Chrome", null, Link("Import", "import"), "square.and.arrow.down"));
            Footer("Chrome sync only works in Chrome itself: Google doesn’t let other browsers use it. Import brings over Chrome’s bookmarks, history and passwords instead.");
            return;
        }
        var last = status["lastSynced"] is { } time ? $"Last synced {Ago(DateTimeOffset.FromUnixTimeSeconds((long)time.GetValue<double>()))}" : "Not synced yet";
        Group("Mozilla account",
            Row(status["email"]?.GetValue<string>() is { Length: > 0 } email ? email : "Signed in", null, Button("Sign Out…", async () =>
            {
                if (await _prompts.Present(new Prompt { Symbol = "arrow.triangle.2.circlepath", Title = "Sign out of sync?", Message = "What’s on this PC stays here, and stops changing with your other devices.", Confirm = "Sign Out" })) Tell("sync.signOut");
            })),
            Row(On("syncing") ? "Syncing…" : error is null ? "Up to date" : "Couldn’t sync", error ?? last,
                On("needsSignIn") ? Button("Sign In Again…", () => Tell("sync.signIn")) : Button("Sync Now", () => Tell("sync.now"))));
        Group("What to sync", [.. status["kinds"]!.AsArray().OfType<JsonObject>().Select(kind => Told(Said(kind, "title"), null, kind["on"]?.GetValue<bool>() == true, on => Tell("sync.setKind", new() { ["kind"] = Said(kind, "id"), ["on"] = on }))),
            Told("Include open tabs", "Also sync each space’s open tabs, not just pinned tabs and favourites.", On("includesOpenTabs"), on => Tell("sync.setOpenTabs", new() { ["on"] = on }))]);
        Footer("These are this PC’s choices; your other devices keep their own.");
        var profiles = App.MainBrowser.Profiles;
        if (On("needsProfile") || profiles.Count > 1)
        {
            var box = new ComboBox { MinWidth = 150, FontSize = 13, CornerRadius = new CornerRadius(8), PlaceholderText = "Choose…" };
            foreach (var profile in profiles) box.Items.Add(profile.Name);
            box.SelectedIndex = profiles.FindIndex(p => p.Id.ToString().Equals(status["profile"]?.GetValue<string>(), StringComparison.OrdinalIgnoreCase));
            box.SelectionChanged += (_, _) => { if (box.SelectedIndex >= 0) Tell("sync.setProfile", new() { ["profile"] = profiles[box.SelectedIndex].Id.ToString() }); };
            Group(null, Row("Profile", On("needsProfile") ? "Choose whose bookmarks and history sync. Sync waits until you do." : "Whose bookmarks and history sync. Changing it merges that profile’s with what’s synced.", box));
        }
        var devices = status["devices"]?.AsArray().OfType<JsonObject>().ToList() ?? [];
        if (devices.Count > 0)
            Group("Your other devices", [.. devices.Select(device => { var count = device["tabs"]?.AsArray().Count ?? 0; return Row(Said(device, "name"), count == 1 ? "1 tab open" : $"{count} tabs open", new Border()); })]);
    }

    public static string Ago(DateTimeOffset when) => (DateTimeOffset.UtcNow - when) switch
    {
        { TotalMinutes: < 1 } => "just now", { TotalMinutes: < 2 } => "a minute ago", { TotalHours: < 1 } ago => $"{ago.TotalMinutes:0} minutes ago",
        { TotalHours: < 2 } => "an hour ago", { TotalDays: < 1 } ago => $"{ago.TotalHours:0} hours ago", var ago => $"{Math.Max(1, ago.TotalDays):0} days ago",
    };
}
