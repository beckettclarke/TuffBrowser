using System.Text.Json.Nodes;
using Tuff.Model;

namespace Tuff;

/// <summary>The user's other devices, as sync last saw them. Menus open at once, so they show what's kept here.</summary>
public static class Devices
{
    public sealed record OpenTab(string Title, string Url);
    public sealed record Device(string Id, string Name, string Symbol, IReadOnlyList<OpenTab> Tabs);

    /// <summary>With the pages open on them.</summary>
    public static IReadOnlyList<Device> Others { get; private set; } = [];
    /// <summary>The ones a page can be sent to.</summary>
    public static IReadOnlyList<Device> Targets { get; private set; } = [];
    public static bool IsSignedIn { get; private set; }

    public static async Task Refresh()
    {
        if (await App.Core.Try("sync.status") is not JsonObject status) return;
        static string Text(JsonNode? node) => node is JsonValue value && value.TryGetValue<string>(out var text) ? text : "";
        static IReadOnlyList<Device> Read(JsonNode? list) => [.. (list as JsonArray ?? []).OfType<JsonObject>().Select(d => new Device(Text(d["id"]), Text(d["name"]),
            Text(d["type"]) switch { "phone" or "mobile" => "iphone", "tablet" => "ipad", _ => "desktopcomputer" },
            [.. (d["tabs"] as JsonArray ?? []).OfType<JsonObject>().Select(t => new OpenTab(Text(t["title"]), Text(t["url"]))).Where(t => Addresses.IsWebPage(t.Url))]))];
        IsSignedIn = status["signedIn"] is JsonValue on && on.TryGetValue<bool>(out var signedIn) && signedIn;
        (Others, Targets) = (Read(status["devices"]), Read(status["targets"]));
    }

    public static void Send(Tab tab, Device to) => App.Core.Tell("sync.send", new() { ["target"] = to.Id, ["url"] = tab.Url, ["title"] = tab.DisplayTitle });
}
