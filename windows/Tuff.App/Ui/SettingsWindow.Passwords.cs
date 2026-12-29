using System.Text.Json.Nodes;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Tuff.Model;

namespace Tuff;

/// <summary>Settings → Passwords.</summary>
public sealed partial class SettingsWindow
{
    private string _search = "";
    private bool _onlyIssues;

    private async void Passwords()
    {
        var drawn = _drawn;
        var found = await App.Core.Try("passwords.list") as JsonObject;
        if (_drawn != drawn) return;
        Group(null, Switch("Save and fill passwords", "They’re kept on this PC, encrypted, and shared by all your profiles.", Now.Privacy.Passwords, (s, on) => s.Privacy.Passwords = on));
        if (found is null || found["unavailable"]?.GetValue<bool>() == true)
        {
            Group(null, Row("Your passwords can’t be opened", "The key that protects them couldn’t be read. They’re still on this PC.", new Border()));
            return;
        }
        var logins = found["logins"]!.AsArray().OfType<JsonObject>().OrderBy(l => Said(l, "host"), StringComparer.OrdinalIgnoreCase).ToList();
        var health = await App.Core.Try("passwords.health") as JsonObject;
        if (_drawn != drawn) return;
        var issues = health?["issues"] as JsonObject ?? [];
        // Looked at on this PC only.
        if (logins.Count > 0 && health is not null)
        {
            int Count(string key) => health[key]?.GetValue<int>() ?? 0;
            string[] parts = [.. new[] { (Count("weak"), "weak"), (Count("reused"), "reused"), (Count("insecure"), "on HTTP") }.Where(p => p.Item1 > 0).Select(p => $"{p.Item1} {p.Item2}")];
            Group("Password health", Row(issues.Count == 0 ? "No issues found" : $"{issues.Count} {(issues.Count == 1 ? "login needs" : "logins need")} attention",
                issues.Count == 0 ? $"All {logins.Count} saved passwords look strong and unique." : string.Join(" · ", parts),
                issues.Count == 0 ? new Border() : Button(_onlyIssues ? "Show All" : "Show At-Risk", () => { _onlyIssues = !_onlyIssues; Again(); }), issues.Count == 0 ? "checkmark.shield" : "exclamationmark.shield"));
            Footer("Checked on this PC. No passwords or hashes are sent to any server.");
        }
        if (issues.Count == 0) _onlyIssues = false;
        var list = new StackPanel { Spacing = 0 };
        var field = Fields.Box(_theme, $"Search {logins.Count} {(logins.Count == 1 ? "password" : "passwords")}", 13, _search);
        field.TextChanged += (_, _) => { _search = field.Text; Fill(); };
        _page.Children.Add(Views.Columns("*,auto,auto", Fields.Framed(_theme, field), Button("Add…", () => _ = EditPassword(null)).At(left: 8), Button("Import…", () => Show("import")).At(left: 8)));
        _page.Children.Add(new Border { Child = list, Background = _theme.Ink(0.05), BorderBrush = _theme.Ink(0.07), BorderThickness = new Thickness(1), CornerRadius = new CornerRadius(12) });
        Fill();
        var never = found["never"]?.AsArray().Select(n => n!.GetValue<string>()).ToList() ?? [];
        if (never.Count > 0)
            Group("Never saved for", [.. never.Select(site => Row(Addresses.DisplayHost(site), null, Button("Remove", async () => { await App.Core.Try("passwords.removeNever", new() { ["origin"] = site }); Show("passwords"); })))]);
        if (logins.Count > 0) Group(null, Row("Export passwords", "Makes a file of every password that anyone can read. Delete it once you’ve used it.", Button("Export…", () => _ = ExportPasswords())));

        void Fill()
        {
            list.Children.Clear();
            var shown = logins.Where(l => !_onlyIssues || issues.ContainsKey(Said(l, "id"))).Where(l => _search.Length == 0 || Said(l, "host").Contains(_search, StringComparison.OrdinalIgnoreCase) || Said(l, "username").Contains(_search, StringComparison.OrdinalIgnoreCase)).Take(300).ToList();
            foreach (var login in shown)
            {
                if (list.Children.Count > 0) list.Children.Add(new Border { Height = 1, Background = _theme.Ink(0.07), Margin = new Thickness(14, 0, 14, 0) });
                list.Children.Add(Row(Said(login, "host"), (Said(login, "username") is { Length: > 0 } name ? name : "No username") + (issues[Said(login, "id")] is JsonArray wrong ? " · " + string.Join(", ", wrong.Select(w => w!.GetValue<string>())) : ""), Views.Row(6,
                    Button("Copy", async () =>
                    {
                        if (await Reveal(login) is not { } secret) return;
                        PageMenu.Copy(secret["password"]!.GetValue<string>(), isSecret: true);
                        App.ActiveWindow?.Toast("key", "Password copied");
                    }), Button("Edit…", () => _ = EditPassword(login)))));
            }
            if (shown.Count == 0) list.Children.Add(Row(logins.Count == 0 ? "No saved passwords" : "Nothing matches", logins.Count == 0 ? "Sign in to a site and Tuff offers to save it." : null, new Border()));
        }
    }

    private static string Said(JsonObject from, string key) => from[key]?.GetValue<string>() ?? "";

    private async Task<JsonObject?> Reveal(JsonObject login) =>
        await OwnerCheck.Pass(WinRT.Interop.WindowNative.GetWindowHandle(this), $"See the password for {Said(login, "host")}")
            ? await App.Core.Try("passwords.reveal", new() { ["id"] = Said(login, "id") }) as JsonObject : null;

    private async Task EditPassword(JsonObject? login)
    {
        var secret = login is null ? null : await Reveal(login);
        if (login is not null && secret is null) return;
        var result = await _prompts.Ask(new Prompt
        {
            Symbol = "key", Title = login is null ? "Add password" : Said(login, "host"), Confirm = "Save", Alternate = login is null ? null : "Delete",
            Fields = [.. login is null ? [new Prompt.Field("example.com")] : Array.Empty<Prompt.Field>(), new("Username", login is null ? "" : Said(login, "username")), new("Password", secret is null ? "" : Said(secret, "password"), Secure: true),
                new("One-time code key (optional)", secret is null ? "" : Said(secret, "totp"))],
        });
        if (result.Alternate)
        {
            if (await _prompts.Present(new Prompt { Symbol = "key", Title = $"Delete the password for {Said(login!, "host")}?", Message = "It’s also deleted from your other devices if passwords sync.", Confirm = "Delete", Destructive = true }))
                await App.Core.Try("passwords.remove", new() { ["id"] = Said(login!, "id") });
        }
        else if (result.Confirmed)
        {
            var at = login is null ? 1 : 0;
            var (name, password, code) = (result.Fields[at].Trim(), result.Fields[at + 1], result.Fields[at + 2].Trim());
            if (password.Length == 0) { await Say("Nothing was saved", "A login needs a password."); return; }
            var with = new JsonObject { ["username"] = name, ["password"] = password, ["totp"] = code.Length > 0 ? code : null };
            if (login is not null) { with["id"] = Said(login, "id"); await App.Core.Try("passwords.update", with); }
            else
            {
                var site = result.Fields[0].Trim();
                if (Addresses.Origin(site.Contains("://") ? site : "https://" + site) is not { } origin) { await Say("Nothing was saved", site.Length == 0 ? "A login needs the address of its website." : $"“{site}” isn’t the address of a website."); return; }
                with["origin"] = origin;
                if (await App.Core.Try("passwords.save", with) is null) await Say("Nothing was saved", "Your passwords couldn’t be changed. Start Tuff again, then try once more.");
            }
        }
        else return;
        Show("passwords");
    }

    private async Task ExportPasswords()
    {
        if (!await _prompts.Present(new Prompt { Symbol = "key", Title = "Export every password?", Message = "Anyone who opens the file can read them.", Confirm = "Export", Destructive = true })) return;
        if (!await OwnerCheck.Pass(WinRT.Interop.WindowNative.GetWindowHandle(this), "Export your passwords", always: true)) return;
        if (await Pickers.Save(this, "Passwords.csv") is not { } file) return;
        if (await App.Core.Try("passwords.exportCSV") is { } text) await Write(file, text.GetValue<string>()); else await Say("Couldn’t export your passwords", "They couldn’t be read. Start Tuff again, then try once more.");
    }
}
