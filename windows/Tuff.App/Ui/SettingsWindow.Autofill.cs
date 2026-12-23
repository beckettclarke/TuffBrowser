using System.Text.Json.Nodes;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Tuff.Model;

namespace Tuff;

/// <summary>Settings → Addresses & Cards.</summary>
public sealed partial class SettingsWindow
{
    private Guid? _autofillProfile;

    private async void AddressesAndCards()
    {
        var profiles = App.MainBrowser.Profiles;
        var profile = profiles.FirstOrDefault(p => p.Id == _autofillProfile) ?? App.MainBrowser.CurrentProfile;
        JsonObject Ask() => new() { ["profile"] = profile.Id.ToString() };
        var addresses = await App.Core.Try("contacts.list", Ask()) as JsonArray ?? [];
        var cards = await App.Core.Try("cards.list", Ask()) as JsonArray ?? [];
        if (_section != "autofill" || _page.Children.Count > 1) return;

        Group(null,
            Switch("Offer to fill addresses", "Under name, email, phone and address fields. Tuff fills a form only when you choose an address.", Now.Privacy.ContactAutofill, (s, on) => s.Privacy.ContactAutofill = on),
            profiles.Count > 1 ? Pick("Profile", [.. profiles.Select(p => p.Name)], profiles.IndexOf(profile), i => { _autofillProfile = profiles[i].Id; Show("autofill"); }) : null);
        Group("Addresses", [.. addresses.OfType<JsonObject>().Select(a => Row(Said(a, "title"), Said(a, "detail") is { Length: > 0 } detail ? detail : null, Button("Edit…", () => _ = EditAddress(profile, a)))),
            Row(addresses.Count == 0 ? "No saved addresses" : "", null, Button("Add…", () => _ = EditAddress(profile, null)))]);
        Group("Cards", [.. cards.OfType<JsonObject>().Select(c => Row(Said(c, "label"), (c["isExpired"]!.GetValue<bool>() ? "Expired " : "Expires ") + Said(c, "expiry") + (Said(c, "name") is { Length: > 0 } name ? " · " + name : ""), Button("Edit…", () => _ = EditCard(profile, c)))),
            Row(cards.Count == 0 ? "No saved cards" : "", null, Button("Add…", () => _ = EditCard(profile, null)))]);
        Group(null, Row("Kept on this PC, encrypted", "Windows Hello is asked for before a card is filled in or shown. Tuff never saves a card’s security code. Addresses and cards don’t sync.", new Border()));
    }

    private static readonly (string Key, string Label)[] s_addressFields =
        [("name", "Full name"), ("organization", "Company"), ("line1", "Address"), ("line2", "Apartment, suite…"), ("city", "City"), ("state", "Province or state"), ("postalCode", "Postal code"), ("country", "Country"), ("phone", "Phone"), ("email", "Email")];

    private async Task EditAddress(Profile profile, JsonObject? address)
    {
        var result = await _prompts.Ask(new Prompt
        {
            Symbol = "house.fill", Title = address is null ? "Add address" : Said(address, "title"), Confirm = "Save", Alternate = address is null ? null : "Delete",
            Fields = [.. s_addressFields.Select(f => new Prompt.Field(f.Label, address is null ? "" : Said(address, f.Key)))],
        });
        if (result.Alternate)
        {
            if (await _prompts.Present(new Prompt { Symbol = "house.fill", Title = $"Delete “{Said(address!, "title")}”?", Message = "Tuff won’t offer it any more.", Confirm = "Delete", Destructive = true }))
                await App.Core.Try("contacts.remove", new() { ["id"] = Said(address!, "id") });
        }
        else if (result.Confirmed)
        {
            var with = new JsonObject { ["profile"] = profile.Id.ToString(), ["id"] = address is null ? null : Said(address, "id") };
            for (var i = 0; i < s_addressFields.Length; i++) with[s_addressFields[i].Key] = result.Fields[i].Trim();
            await App.Core.Try("contacts.save", with);
        }
        else return;
        Show("autofill");
    }

    private async Task EditCard(Profile profile, JsonObject? card)
    {
        var number = "";
        if (card is not null)
        {
            if (!await OwnerCheck.Pass(WinRT.Interop.WindowNative.GetWindowHandle(this), $"See your card {Said(card, "label")}", always: true)) return;
            number = (await App.Core.Try("cards.reveal", new() { ["id"] = Said(card, "id") }) as JsonObject)?["number"]?.GetValue<string>() ?? "";
        }
        string[] now = [number, card is null ? "" : Said(card, "expiry"), card is null ? "" : Said(card, "name"), card is null ? "" : Said(card, "nickname")];
        string? wrong = null;
        while (true)
        {
            var result = await _prompts.Ask(new Prompt
            {
                Symbol = "creditcard.fill", Title = card is null ? "Add card" : Said(card, "label"), Message = wrong, Confirm = "Save", Alternate = card is null ? null : "Delete",
                Fields = [new("Card number", now[0]), new("Expiry date (MM/YY)", now[1]), new("Name on card", now[2]), new("Nickname (optional)", now[3])],
            });
            if (result.Alternate)
            {
                if (await _prompts.Present(new Prompt { Symbol = "creditcard.fill", Title = $"Delete {Said(card!, "label")}?", Message = "Tuff won’t offer it any more.", Confirm = "Delete", Destructive = true }))
                    await App.Core.Try("cards.remove", new() { ["id"] = Said(card!, "id") });
                break;
            }
            if (!result.Confirmed) return;
            now = result.Fields;
            try
            {
                await App.Core.Ask("cards.save", new() { ["profile"] = profile.Id.ToString(), ["id"] = card is null ? null : Said(card, "id"), ["number"] = now[0], ["expiry"] = now[1], ["name"] = now[2], ["nickname"] = now[3] });
                break;
            }
            catch (CoreException e) { wrong = e.Message; }
        }
        Show("autofill");
    }
}
