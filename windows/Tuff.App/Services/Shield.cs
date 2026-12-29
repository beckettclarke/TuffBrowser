using System.Text.Json;
using System.Text.Json.Nodes;
using Microsoft.Web.WebView2.Core;
using Tuff.Model;

namespace Tuff;

/// <summary>Tuff's own extension (windows/Shield): its scripts run in pages where pages can't reach them, and it sets request rules
/// and zoom. The app talks to it through one page of the extension's, kept open unseen in every profile.</summary>
public sealed class Shield
{
    /// <summary>Follows from the key in its manifest.</summary>
    public const string Id = "klionaaimldpejdpfcfjpnpgaphhllom";
    private static string Folder => Paths.Beside("Shield");

    /// <summary>What a script in a page said. `Origin` and `Document` come from the browser, not the page.</summary>
    public sealed record Message(Page Page, string Kind, JsonObject Body, string Origin, string? Document, bool IsMainFrame);
    public event Action<Message>? Said;

    private sealed class Profile
    {
        public required string Name;
        public required MainWindow Window;
        public required Task<bool> Opened;
        public HiddenView? View;
        public string Rules = "";
        public double FontSize;
        public readonly Dictionary<int, TaskCompletionSource<JsonNode?>> Asked = [];
    }

    private readonly Dictionary<string, Profile> _profiles = [];
    private readonly Dictionary<string, WeakReference<Page>> _targets = [];
    private int _last;
    private DateTime _reopened;

    public Shield() => App.Settings.Changed += () => { foreach (var profile in _profiles.Values.ToList()) _ = SetRules(profile); };

    private static string Name(CoreWebView2 core) => core.Profile.ProfileName + (core.Profile.IsInPrivateModeEnabled ? " private" : "");

    /// <summary>Before a page's first load. One that takes long doesn't hold the page up.</summary>
    public async Task Prepare(Page page)
    {
        if (page.Core is not { } core) return;
        try
        {
            if (page.Target is null && JsonNode.Parse(await page.Devtools("Target.getTargetInfo") ?? "null")?["targetInfo"]?["targetId"]?.GetValue<string>() is { } target)
            {
                page.Target = target;
                foreach (var gone in _targets.Where(t => !t.Value.TryGetTarget(out var old) || old.Tab.Page != old).Select(t => t.Key).ToList()) _targets.Remove(gone);
                _targets[target] = new(page);
            }
        }
        catch (JsonException) { }
        await Task.WhenAny(Open(core, page.Window), Task.Delay(3000));
    }

    /// <summary>A web view of a profile's that's always there while one of its pages is.</summary>
    public CoreWebView2? CoreOf(Tuff.Model.Profile profile) => _profiles.GetValueOrDefault(profile.Id.ToString("N") + (profile.IsPrivate ? " private" : ""))?.View?.Core;

    public Page? PageOf(string target) => _targets.TryGetValue(target, out var reference) && reference.TryGetTarget(out var page) && page.Core is not null ? page : null;

    private Task<bool> Open(CoreWebView2 core, MainWindow window)
    {
        var name = Name(core);
        if (_profiles.TryGetValue(name, out var open)) return open.Opened;
        var profile = _profiles[name] = new Profile { Name = name, Window = window, Opened = Task.FromResult(false) };
        return profile.Opened = Start(profile, core, name);
    }

    private async Task<bool> Start(Profile profile, CoreWebView2 core, string name)
    {
        try
        {
            var extension = (await core.Profile.GetBrowserExtensionsAsync()).FirstOrDefault(e => e.Id == Id);
            // Chromium keeps the folder it was added from, which is another one after Tuff moves or updates.
            var stamp = Folder + "|" + File.GetLastWriteTimeUtc(Path.Combine(Folder, "manifest.json")).Ticks + "|" + typeof(App).Assembly.ManifestModule.ModuleVersionId;
            var stampFile = Path.Combine(core.Profile.ProfilePath, "tuff-shield");
            if (extension is not null && !(File.Exists(stampFile) && File.ReadAllText(stampFile) == stamp)) { await extension.RemoveAsync(); extension = null; }
            if (extension is null)
            {
                extension = await core.Profile.AddBrowserExtensionAsync(Folder);
                try { File.WriteAllText(stampFile, stamp); } catch (IOException) { }
            }
            if (!extension.IsEnabled) await extension.EnableAsync(true);
            var options = core.Environment.CreateCoreWebView2ControllerOptions();
            (options.ProfileName, options.IsInPrivateModeEnabled) = (core.Profile.ProfileName, core.Profile.IsInPrivateModeEnabled);
            var view = profile.View = await HiddenView.Open(profile.Window, core.Environment, options);
            view.Core.WebMessageReceived += (_, e) => Heard(profile, e.WebMessageAsJson);
            view.Core.ProcessFailed += (sender, e) =>
            {
                if (e.ProcessFailedKind is not (CoreWebView2ProcessFailedKind.RenderProcessExited or CoreWebView2ProcessFailedKind.BrowserProcessExited)) return;
                Log.Write($"Shield: its page went in {name}: {e.ProcessFailedKind}");
                App.OnUi(() =>
                {
                    if (_profiles.GetValueOrDefault(name) != profile) return;
                    Lost(name);
                    // The pages that are open still need it, unless it keeps going.
                    if (e.ProcessFailedKind != CoreWebView2ProcessFailedKind.RenderProcessExited || DateTime.UtcNow - _reopened < TimeSpan.FromMinutes(1)) return;
                    _reopened = DateTime.UtcNow;
                    if (App.Pages.FirstOrDefault(p => p.Core is { } core && !p.Tab.HasCrashed && Name(core) == name) is { } page) _ = Prepare(page);
                });
            };
            if (!await view.Go($"chrome-extension://{Id}/app.html")) { Log.Write($"Shield: its page didn’t open in {name}"); return false; }
            await SetRules(profile);
            Log.Write($"Shield: on in {name}");
            return true;
        }
        catch (Exception e) { Log.Write($"Shield: couldn’t start in {name}: {e.Message}"); return false; }
    }

    private void Lost(string name)
    {
        if (!_profiles.Remove(name, out var profile)) return;
        foreach (var asked in profile.Asked.Values) asked.TrySetResult(null);
        _ = profile.View?.DisposeAsync();
    }

    /// <summary>Its page lived in this window: another window of the same profile takes it over.</summary>
    public void WindowClosing(MainWindow window)
    {
        foreach (var name in _profiles.Where(p => p.Value.Window == window).Select(p => p.Key).ToList())
        {
            Lost(name);
            if (App.Pages.FirstOrDefault(p => p.Window != window && p.Core is { } core && Name(core) == name) is { } other) _ = Prepare(other);
        }
    }

    /// <summary>The browser process went, and its pages with it.</summary>
    public void Reset() { foreach (var name in _profiles.Keys.ToList()) Lost(name); }

    private void Heard(Profile profile, string json)
    {
        try
        {
            if (JsonNode.Parse(json) is not JsonObject message) return;
            if (message["answer"] is JsonValue id)
            {
                if (message["error"]?.GetValue<string>() is { } error) Log.Write($"Shield: {error}");
                if (profile.Asked.Remove(id.GetValue<int>(), out var asked)) asked.TrySetResult(message["value"]?.DeepClone());
                return;
            }
            if (message["extension"]?.GetValue<string>() is { } extension)
            {
                Asked(profile, extension, message["call"]!.GetValue<int>(), message["name"]?.GetValue<string>() ?? "", message["args"] as JsonArray ?? [], message["ids"] as JsonObject ?? []);
                return;
            }
            if (message["kind"]?.GetValue<string>() is not { } kind || message["body"] is not JsonObject body || message["origin"]?.GetValue<string>() is not { } origin) return;
            if (message["target"]?.GetValue<string>() is not { } target || !_targets.TryGetValue(target, out var reference) || !reference.TryGetTarget(out var page) || page.Core is null) return;
            if (!origin.StartsWith("https://") && !origin.StartsWith("http://")) return;
            Said?.Invoke(new(page, kind, body, origin, message["document"]?.GetValue<string>(), message["frame"]?.GetValue<int>() == 0));
        }
        catch (Exception e) when (e is JsonException or InvalidOperationException or FormatException) { Log.Write($"Shield: {e.Message}"); }
    }

    /// <summary>Another extension asks something of Tuff (`ExtensionHost`). Which one is the browser's word.</summary>
    private async void Asked(Profile profile, string extension, int call, string name, JsonArray args, JsonObject ids)
    {
        var answer = new JsonObject { ["call"] = call };
        try { answer["value"] = (await App.ExtensionHost.Answer(profile.Name, extension, name, args, ids))?.DeepClone(); }
        catch (Exception e)
        {
            if (e is not ExtensionException) Log.Write($"Extensions: {extension} {name}: {e}");
            answer["error"] = e.Message;
        }
        await Ask(profile, "answer", answer);
    }

    /// <summary>Tells an extension of something, in one profile or all that are open.</summary>
    public void Tell(string? profile, string extension, string name, JsonArray list, int? suggest)
    {
        foreach (var each in _profiles.Values.Where(p => profile is null || p.Name == profile).ToList())
            _ = Ask(each, "tell", new() { ["id"] = extension, ["name"] = name, ["list"] = list.DeepClone(), ["suggest"] = suggest });
    }

    private async Task<JsonNode?> Ask(Profile profile, string call, JsonObject with)
    {
        if (profile.View is not { } view) return null;
        var id = ++_last;
        var answer = profile.Asked[id] = new();
        try { view.Core.PostWebMessageAsJson(new JsonObject { ["id"] = id, ["call"] = call, ["with"] = with }.ToJsonString()); }
        catch (Exception e) { Log.Write($"Shield: {e.Message}"); answer.TrySetResult(null); }
        await Task.WhenAny(answer.Task, Task.Delay(8000));
        profile.Asked.Remove(id);
        return answer.Task.IsCompletedSuccessfully ? answer.Task.Result : null;
    }

    public async Task<JsonNode?> Ask(Page page, string call, JsonObject with)
    {
        if (page.Core is not { } core || page.Target is not { } target || !await Open(core, page.Window)) return null;
        with["target"] = target;
        return await Ask(_profiles[Name(core)], call, with);
    }

    /// <summary>Calls one of its scripts in the document that asked.</summary>
    public Task<JsonNode?> Call(Message from, string on, string call, params JsonNode?[] arguments) =>
        Ask(from.Page, "page", new() { ["document"] = from.Document, ["on"] = on, ["call"] = call, ["arguments"] = new JsonArray(arguments) });

    public sealed record Frame(string Document, int Id, string Origin);

    /// <summary>The documents in a page's frames, by the address each was loaded from.</summary>
    public async Task<Frame[]> Frames(Page page) => [.. ((await Ask(page, "frames", [])) as JsonArray ?? []).OfType<JsonObject>()
        .Select(f => (Document: f["document"]?.GetValue<string>(), Id: f["frame"]?.GetValue<int>() ?? 0, Origin: Addresses.Origin(f["url"]?.GetValue<string>())))
        .Where(f => f is { Document: not null, Origin: not null }).Select(f => new Frame(f.Document!, f.Id, f.Origin!))];

    /// <summary>Calls one of its scripts in a frame, if the document there is still that one and really is of that origin.</summary>
    public Task<JsonNode?> Call(Page page, string document, string origin, string on, string call, params JsonNode?[] arguments) =>
        Ask(page, "page", new() { ["document"] = document, ["origin"] = origin, ["on"] = on, ["call"] = call, ["arguments"] = new JsonArray(arguments) });

    public Task<JsonNode?> Call(Page page, string on, string call) => Ask(page, "page", new() { ["on"] = on, ["call"] = call, ["arguments"] = new JsonArray() });

    // Request rules

    private async Task SetRules(Profile profile)
    {
        var size = App.Settings.Current.Advanced.MinimumFontSize;
        if (profile.View is not null && profile.FontSize != size && await Ask(profile, "fonts", new() { ["size"] = size }) is not null) profile.FontSize = size;
        var rules = Rules();
        var gpc = App.Settings.Current.Privacy.GlobalPrivacyControl;
        var wanted = rules.ToJsonString();
        if (profile.View is null || profile.Rules == wanted) return;
        if (await Ask(profile, "rules", new() { ["rules"] = rules }) is null) return;
        await Ask(profile, "scripts", new() { ["names"] = gpc ? new JsonArray("gpc") : [] });
        profile.Rules = wanted;
    }

    private static JsonArray Rules()
    {
        var privacy = App.Settings.Current.Privacy;
        var rules = new JsonArray();
        if (privacy.GlobalPrivacyControl)
            rules.Add(new JsonObject
            {
                ["id"] = 1, ["priority"] = 1,
                ["action"] = new JsonObject { ["type"] = "modifyHeaders", ["requestHeaders"] = new JsonArray(new JsonObject { ["header"] = "Sec-GPC", ["operation"] = "set", ["value"] = "1" }) },
                // Left out, the kinds of request are all but the page itself.
                ["condition"] = new JsonObject { ["urlFilter"] = "|http", ["resourceTypes"] = new JsonArray("main_frame", "sub_frame", "stylesheet", "script", "image", "font", "object", "xmlhttprequest", "ping", "media", "websocket", "other") },
            });
        return rules;
    }
}
