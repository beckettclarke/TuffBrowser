using System.Runtime.CompilerServices;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;
using Microsoft.Web.WebView2.Core;
using Tuff.Model;
using Windows.Storage.Streams;

namespace Tuff;

/// <summary>What extensions ask of Tuff rather than of the browser (Tuff.Model/Layer/layer.js): windows and tabs as they are here, folders as tab
/// groups, bookmarks, history, downloads, their buttons and side panels. Who asks comes from the browser (`Shield`), so what an extension may have
/// is checked here again, whatever its scripts make of the layer.</summary>
public sealed partial class ExtensionHost
{
    /// <summary>What an extension has set on its button, for every tab or one.</summary>
    public sealed class ButtonLook
    {
        public string? Text, Background, Color, Title, Icon, Popup;
        public bool? Enabled;
    }

    /// <summary>One extension in one profile.</summary>
    public sealed class State
    {
        public ButtonLook Button = new();
        public ConditionalWeakTable<Tab, ButtonLook> Buttons = [];
        public (string? Path, bool? Enabled) Panel;
        public ConditionalWeakTable<Tab, StrongBox<(string? Path, bool? Enabled)>> Panels = [];
        public string? Suggestion;
        public Kept Kept = new();
    }

    /// <summary>What Chrome keeps of an extension between starts, when its worker may not run at all.</summary>
    public sealed class Kept
    {
        public HashSet<string> Events { get; set; } = [];
        public List<JsonObject> Menus { get; set; } = [];
        public bool PanelOnClick { get; set; }
        public string? UninstallUrl { get; set; }
    }

    private static string File_ => Path.Combine(Paths.Data, "extension-state.json");
    private readonly Dictionary<(string Profile, string Id), State> _states = [];
    private readonly Dictionary<string, Kept> _kept;
    private readonly ConditionalWeakTable<object, StrongBox<int>> _ids = [];
    private readonly Dictionary<int, WeakReference<Tab>> _asleep = [];
    private readonly Dictionary<int, WeakReference<Tab>> _popups = [];
    private int _lastWindow, _lastGroup, _lastTab = 2_000_000_000, _lastPopup = 900;

    /// <summary>A button, a menu or a panel is different.</summary>
    public event Action? Changed;

    public ExtensionHost()
    {
        try { _kept = File.Exists(File_) ? JsonSerializer.Deserialize(File.ReadAllText(File_), TuffJson.Default.DictionaryStringKept) ?? [] : []; }
        catch (Exception e) when (e is IOException or JsonException or UnauthorizedAccessException) { _kept = []; }
    }

    public State Of(string profile, string id)
    {
        if (_states.TryGetValue((profile, id), out var state)) return state;
        if (!_kept.TryGetValue(id, out var kept)) _kept[id] = kept = new();
        return _states[(profile, id)] = new State { Kept = kept };
    }

    public State Of(Browser browser, string id) => Of(ProfileName(browser), id);
    public static string ProfileName(Browser browser) => browser.CurrentProfile.Id.ToString("N") + (browser.IsPrivate ? " private" : "");
    private static string ProfileName(Profile profile) => profile.Id.ToString("N") + (profile.IsPrivate ? " private" : "");

    private bool _saving;
    private void Save()
    {
        if (_saving) return;
        _saving = true;
        App.WhenIdle(() =>
        {
            _saving = false;
            try { File.WriteAllText(File_, JsonSerializer.Serialize(_kept, TuffJson.Default.DictionaryStringKept)); }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException) { Log.Write($"Extensions: {e.Message}"); }
        });
    }

    /// <summary>Its scripts run again from the start: what they set is gone, as in Chrome.</summary>
    public void Restarted(string id)
    {
        foreach (var key in _states.Keys.Where(k => k.Id == id).ToList()) _states.Remove(key);
        Changed?.Invoke();
    }

    public string? Removed(string id)
    {
        Restarted(id);
        var url = _kept.Remove(id, out var kept) ? kept.UninstallUrl : null;
        Save();
        return url;
    }

    // Names for things: extensions know everything by number

    private int IdOf(object of, ref int last)
    {
        if (_ids.TryGetValue(of, out var box)) return box.Value;
        _ids.Add(of, new(++last));
        return last;
    }

    private int IdOf(MainWindow window) => IdOf(window.Browser, ref _lastWindow);
    private int IdOf(Folder folder) => IdOf(folder, ref _lastGroup);
    private int AsleepId(Tab tab)
    {
        var id = IdOf(tab, ref _lastTab);
        _asleep.TryAdd(id, new(tab));
        return id;
    }

    private sealed record Call(string Profile, string Id, ExtensionRecord Record, ExtensionManifest Manifest, State State, JsonArray Args, JsonObject Ids)
    {
        public bool IsPrivate => Profile.EndsWith(" private");
        public bool Has(string permission) => Manifest.Named.Concat(Record.MorePermissions ?? []).Contains(permission) && Record.DeniedPermissions?.Contains(permission) != true;
        public JsonNode? this[int i] => i < Args.Count ? Args[i] : null;
        public string? Text(int i) => this[i] is JsonValue value && value.TryGetValue<string>(out var text) ? text : null;
        public int? Number(int i) => Int(this[i]);
        public JsonObject Object(int i) => this[i] as JsonObject ?? [];
        public IEnumerable<int> Numbers(int i) => (this[i] as JsonArray ?? []).Select(Int).OfType<int>();
    }

    private static int? Int(JsonNode? node) => node is JsonValue value && value.TryGetValue<double>(out var number) && Math.Abs(number) < int.MaxValue ? (int)number : null;
    private static bool? Bool(JsonNode? node) => node is JsonValue value && value.TryGetValue<bool>(out var on) ? on : null;
    private static string? Str(JsonNode? node) => node is JsonValue value && value.TryGetValue<string>(out var text) ? text : null;

    private static IEnumerable<MainWindow> Windows(string profile) => App.Windows.Where(w => w.Browser.IsPrivate == profile.EndsWith(" private") && (w.Browser.IsPrivate ? ProfileName(w.Browser) == profile : w.Browser.Profiles.Any(p => ProfileName(p) == profile)));
    /// <summary>The window an extension means by the current one.</summary>
    private static MainWindow? Current(string profile) => App.ActiveWindow is { } active && Windows(profile).Contains(active) ? active : Windows(profile).FirstOrDefault();
    private static IEnumerable<Tab> Tabs(MainWindow window, string profile) => window.Browser.AllTabs.Where(t => ProfileName(window.Browser.ProfileOf(t)) == profile);

    private (MainWindow Window, Tab Tab) TabOf(Call call, int? id)
    {
        if (id is { } wanted)
        {
            var tab = Str(call.Ids[wanted.ToString()]) is { } target ? App.Shield.PageOf(target)?.Tab : _asleep.TryGetValue(wanted, out var reference) && reference.TryGetTarget(out var asleep) ? asleep : null;
            if (tab is not null) foreach (var window in Windows(call.Profile)) if (Tabs(window, call.Profile).Contains(tab)) return (window, tab);
        }
        throw new ExtensionException($"No tab with id: {id}.");
    }

    private static JsonNode Id(Tab tab, ExtensionHost host) => tab.Page is Page { IsInternal: false, Target: { } target } ? new JsonObject { ["$id"] = target } : host.AsleepId(tab);

    /// <summary>A tab still opening, whose page the browser is about to have.</summary>
    private async Task<JsonNode?> Opened(MainWindow window, Tab tab)
    {
        if (tab.Page is null && !tab.IsBlank) window.Wake(tab);
        for (var i = 0; i < 60 && tab.Page is Page { IsInternal: false, Target: null }; i++) await Task.Delay(50);
        return tab.Page is Page { IsInternal: false, Target: { } target } ? new JsonObject { ["$new"] = target } : AsleepId(tab);
    }

    private Folder? FolderOf(MainWindow window, Tab tab) => window.Browser.SpaceOf(tab)?.AllFolders.LastOrDefault(f => f.Items.Contains(tab));

    private JsonObject PlaceOf(MainWindow window, Tab tab, int index) => new()
    {
        ["windowId"] = IdOf(window), ["index"] = index, ["active"] = window.Browser.SelectedTab == tab, ["pinned"] = window.Browser.SectionOf(tab) != Section.Tabs,
        ["groupId"] = FolderOf(window, tab) is { } folder ? IdOf(folder) : -1,
    };

    private JsonObject WindowJson(MainWindow window)
    {
        var at = window.AppWindow;
        return new()
        {
            ["id"] = IdOf(window), ["focused"] = App.ActiveWindow == window, ["incognito"] = window.Browser.IsPrivate, ["type"] = "normal", ["alwaysOnTop"] = false,
            ["state"] = at.Presenter is Microsoft.UI.Windowing.OverlappedPresenter { State: var state } ? state switch { Microsoft.UI.Windowing.OverlappedPresenterState.Maximized => "maximized", Microsoft.UI.Windowing.OverlappedPresenterState.Minimized => "minimized", _ => "normal" } : "fullscreen",
            ["left"] = at.Position.X, ["top"] = at.Position.Y, ["width"] = at.Size.Width, ["height"] = at.Size.Height,
        };
    }

    private JsonObject Places(Call call)
    {
        var tabs = new JsonArray();
        foreach (var window in Windows(call.Profile))
        {
            var index = 0;
            foreach (var tab in Tabs(window, call.Profile))
            {
                var place = PlaceOf(window, tab, index++);
                place["id"] = Id(tab, this);
                if (tab.Page is not Page { IsInternal: false, Target: not null })
                {
                    (place["asleep"], place["incognito"]) = (true, call.IsPrivate);
                    var about = new JsonObject();
                    if (tab.Page is not null || tab.IsBlank) (about["discarded"], about["status"]) = (false, "complete");
                    if (call.Has("tabs") || call.Manifest.Sites.Any(s => MatchPattern.Parse(s)?.Matches(tab.Url) == true))
                        (about["url"], about["title"], about["favIconUrl"]) = (tab.Url ?? "", tab.DisplayTitle, tab.FaviconUrl);
                    place["about"] = about;
                }
                tabs.Add(place);
            }
        }
        return new() { ["windows"] = new JsonArray([.. Windows(call.Profile).Select(WindowJson)]), ["tabs"] = tabs, ["current"] = Current(call.Profile) is { } front ? IdOf(front) : -1 };
    }

    // Asked

    public async Task<JsonNode?> Answer(string profile, string id, string name, JsonArray args, JsonObject ids)
    {
        if (App.Extensions.Find(id) is not { } record) throw new ExtensionException("This extension isn’t one of Tuff’s.");
        var call = new Call(profile, id, record, App.Extensions.ManifestOf(record), Of(profile, id), args, ids);
        var dot = name.IndexOf('.');
        var part = dot < 0 ? "" : name[..dot];
        if (part is "bookmarks" or "history" or "downloads" or "sessions" or "topSites" or "tabGroups" or "identity" or "sidePanel" && !call.Has(part)) throw new ExtensionException($"It needs the “{part}” permission.");
        return part switch
        {
            "tabs" => await TabsCall(call, name[(dot + 1)..]),
            "windows" => await WindowsCall(call, name[(dot + 1)..]),
            "tabGroups" => Groups(call, name[(dot + 1)..]),
            "bookmarks" => await App.Core.Ask("extension.bookmarks", new() { ["call"] = name[(dot + 1)..], ["args"] = args.DeepClone(), ["profile"] = ProfileId(profile) }),
            "history" => await History(call, name[(dot + 1)..]),
            "downloads" => await DownloadsCall(call, name[(dot + 1)..]),
            "sessions" => await Sessions(call, name[(dot + 1)..]),
            _ => await Other(call, name),
        };
    }

    private static string ProfileId(string profile) => Guid.ParseExact(profile.Split(' ')[0], "N").ToString();

    private async Task<JsonNode?> Other(Call call, string name)
    {
        switch (name)
        {
            case "places": return Places(call);
            case "listen":
                var added = (call[0] as JsonArray ?? []).Select(Str).OfType<string>().Count(call.State.Kept.Events.Add);
                if (added > 0) { Save(); Watch(); }
                return null;
            case "openOptionsPage":
                if (call.Manifest.OptionsPage is { } options) Current(call.Profile)?.Open($"chrome-extension://{call.Id}/{options.TrimStart('/')}");
                return null;
            case "setUninstallURL":
                call.State.Kept.UninstallUrl = call.Text(0) is { } bye && Addresses.IsWebPage(bye) ? bye : null;
                Save();
                return null;
            case "topSites.get":
                return new JsonArray([.. (await App.Core.Ask("history.topSites", new() { ["limit"] = 12, ["profile"] = ProfileId(call.Profile) }) as JsonArray ?? []).Select(site =>
                    (JsonNode)(site is JsonObject one ? new JsonObject { ["url"] = one["url"]?.DeepClone(), ["title"] = one["title"]?.DeepClone() ?? "" } : new JsonObject { ["url"] = site?.DeepClone(), ["title"] = "" }))]);
            case "management.hidden": return new JsonArray(Shield.Id, App.Blocker.ExtensionId ?? "");
            case "permissions.request": return await App.Extensions.RequestMore(call.Record, call.Manifest, Texts(call[0]), Texts(call[1]), Current(call.Profile));
            case "permissions.remove": return App.Extensions.GiveUp(call.Record, Texts(call[0]), Texts(call[1]));
            case "identity.launchWebAuthFlow": return await SignIn(call, call.Object(0));

            case "action": SetButton(call); return null;
            case "action.getUserSettings": return new JsonObject { ["isOnToolbar"] = call.Record.Pinned == true };
            case "action.openPopup":
                if (Current(call.Profile) is { } window) ExtensionPopup.Click(window, call.Record, null);
                return null;
            case "menus.create":
                if (call[0] is JsonObject made) { call.State.Kept.Menus.RemoveAll(m => Same(m["id"], made["id"])); call.State.Kept.Menus.Add((JsonObject)made.DeepClone()); Save(); }
                return null;
            case "menus.update":
                if (call.State.Kept.Menus.FirstOrDefault(m => Same(m["id"], call[0])) is { } changed) { foreach (var (key, value) in call.Object(1)) changed[key] = value?.DeepClone(); Save(); }
                return null;
            case "menus.remove": call.State.Kept.Menus.RemoveAll(m => Same(m["id"], call[0]) || Same(m["parentId"], call[0])); Save(); return null;
            case "menus.removeAll": call.State.Kept.Menus.Clear(); Save(); return null;
            case "commands.getAll": return new JsonArray([.. CommandsOf(call.Record).Select(c => (JsonNode)new JsonObject { ["name"] = c.Name, ["description"] = c.Description, ["shortcut"] = c.Keys })]);

            case "sidePanel.open":
                var beside = Current(call.Profile);
                if (call.Number(0) is { } at && TabOf(call, at) is var (its, tab)) { beside = its; if (its.Browser.SelectedTab != tab) its.Browser.Select(tab); }
                if (beside is null || PanelUrl(beside, call.Record) is null) throw new ExtensionException("No active side panel for this extension.");
                beside.Panel.Open(call.Record);
                return null;
            case "sidePanel.close": foreach (var w in Windows(call.Profile)) if (w.Panel.Record?.Id == call.Id) w.Panel.Close(); return null;
            case "sidePanel.setOptions": SetPanel(call); return null;
            case "sidePanel.setPanelBehavior":
                if (Bool(call.Object(0)["openPanelOnActionClick"]) is { } onClick) { call.State.Kept.PanelOnClick = onClick; Save(); }
                return null;
            case "omnibox.setDefaultSuggestion": call.State.Suggestion = Plain(call.Text(0) ?? ""); return null;
            case "omnibox.suggest": Suggested(call); return null;
            default: throw new ExtensionException($"Tuff has no {name}.");
        }
    }

    private static bool Same(JsonNode? a, JsonNode? b) => a is not null && b is not null && a.ToString() == b.ToString();
    private static List<string> Texts(JsonNode? list) => [.. (list as JsonArray ?? []).Select(Str).OfType<string>()];

    // Tabs

    private async Task<JsonNode?> TabsCall(Call call, string name)
    {
        switch (name)
        {
            case "create":
            {
                var o = call.Object(0);
                var window = Int(o["windowId"]) is { } where ? Windows(call.Profile).FirstOrDefault(w => IdOf(w) == where) ?? Current(call.Profile) : Current(call.Profile);
                if (window is null) throw new ExtensionException("No current window.");
                var url = Str(o["url"]);
                if (url is not null && !MayOpen(url, call.Id)) throw new ExtensionException($"Tuff doesn’t open {url.Split(':')[0]}: addresses for extensions.");
                var opener = Int(o["openerTabId"]) is { } from ? TabOf(call, from).Tab : null;
                var tab = window.Browser.NewTab(url ?? "about:blank", select: Bool(o["active"]) ?? Bool(o["selected"]) ?? true, opener: opener);
                if (Bool(o["pinned"]) == true) window.Browser.TogglePin(tab);
                if (Int(o["index"]) is { } index) MoveTo(window, tab, index);
                return await Opened(window, tab);
            }
            case "duplicate":
            {
                var (window, tab) = TabOf(call, call.Number(0));
                return await Opened(window, window.Browser.Duplicate(tab));
            }
            case "update":
            {
                var (window, tab) = TabOf(call, call.Number(0));
                var o = call.Object(1);
                if (Bool(o["pinned"]) is { } pinned && pinned != (window.Browser.SectionOf(tab) != Section.Tabs)) window.Browser.TogglePin(tab);
                if (Str(o["url"]) is { } url && MayOpen(url, call.Id)) { window.Navigate(tab, url); }
                if (Bool(o["active"]) == true) window.Panel.Hold(() => window.Browser.Select(tab));
                return null;
            }
            case "remove": foreach (var id in call.Numbers(0)) { var (window, tab) = TabOf(call, id); window.Browser.Close(tab); } return null;
            case "move":
            {
                var (index, to) = (Int(call.Object(1)["index"]) ?? -1, Int(call.Object(1)["windowId"]));
                foreach (var id in call.Numbers(0))
                {
                    var (window, tab) = TabOf(call, id);
                    if (to is { } other && other != IdOf(window) && Windows(call.Profile).FirstOrDefault(w => IdOf(w) == other) is { } there) { there.Browser.Receive([tab], window.Browser, Section.Tabs, index < 0 ? int.MaxValue : index); window = there; }
                    else MoveTo(window, tab, index);
                    if (index >= 0) index++;
                }
                return null;
            }
            case "discard": { var (window, tab) = TabOf(call, call.Number(0)); if (tab.Page is Page { Viewer.Unsaved: not null }) throw new ExtensionException("Cannot discard a PDF with unsaved changes."); if (window.Browser.SelectedTab != tab) window.Sleep(tab); return null; }
            case "group":
            {
                var tabs = call.Numbers(0).Select(id => TabOf(call, id)).ToList();
                if (tabs.Count == 0) throw new ExtensionException("No tabs to group.");
                var window = tabs[0].Window;
                if (call.Number(1) is { } groupId)
                {
                    var (_, folder) = GroupOf(call, groupId);
                    foreach (var (_, tab) in tabs) window.Browser.Move(tab, Section.Pinned, folder: folder, space: window.Browser.SpaceOf(folder));
                    return groupId;
                }
                return IdOf(window.Browser.AddFolder(window.Browser.SpaceOf(tabs[0].Tab), tabs: tabs.Select(t => t.Tab)));
            }
            case "ungroup":
                foreach (var id in call.Numbers(0))
                {
                    var (window, tab) = TabOf(call, id);
                    if (FolderOf(window, tab) is not { } folder) continue;
                    var space = window.Browser.SpaceOf(folder);
                    window.Browser.Move(tab, Section.Tabs, space: space);
                    if (!folder.AllTabs.Any()) window.Browser.Delete(folder);
                }
                return null;
            case "captureVisibleTab":
            {
                var window = Windows(call.Profile).FirstOrDefault(w => IdOf(w) == call.Number(0)) ?? Current(call.Profile);
                if (window?.SelectedPage is not { IsInternal: false, Core: { } core } page) throw new ExtensionException("There’s no page to capture.");
                if (!App.Extensions.MayRead(call.Record, page.Tab)) throw new ExtensionException("Either the '<all_urls>' or 'activeTab' permission is required.");
                using var stream = new InMemoryRandomAccessStream();
                var isJpeg = Str(call.Object(1)["format"]) != "png";
                await core.CapturePreviewAsync(isJpeg ? CoreWebView2CapturePreviewImageFormat.Jpeg : CoreWebView2CapturePreviewImageFormat.Png, stream);
                stream.Seek(0);
                var bytes = new byte[stream.Size];
                await stream.ReadAsync(System.Runtime.InteropServices.WindowsRuntime.WindowsRuntimeBufferExtensions.AsBuffer(bytes), (uint)bytes.Length, InputStreamOptions.None);
                return $"data:image/{(isJpeg ? "jpeg" : "png")};base64,{Convert.ToBase64String(bytes)}";
            }
            case "executeCode":
            {
                var (_, tab) = TabOf(call, call.Number(0));
                if (tab.Page is not Page { Core: { } core } || !App.Extensions.MayRead(call.Record, tab)) throw new ExtensionException("Cannot access contents of the page.");
                return await RunIn(core, $"chrome-extension://{call.Id}", call.Text(1) ?? "");
            }
            default: throw new ExtensionException($"Tuff has no tabs.{name}.");
        }
    }

    private static bool MayOpen(string url, string id) => Addresses.IsWebPage(url) || url is "about:blank" or "chrome://newtab/" || url.StartsWith("data:") || url.StartsWith("blob:chrome-extension://" + id) || url.StartsWith("chrome-extension://");

    /// <summary>Tuff's order is all of a window's tabs, over every space. Within the tab's own section, as near as it gets.</summary>
    private static void MoveTo(MainWindow window, Tab tab, int index)
    {
        var browser = window.Browser;
        var section = browser.SectionOf(tab) ?? Section.Tabs;
        if (section == Section.Favorites) return;
        var space = browser.SpaceOf(tab) ?? browser.CurrentSpace;
        var list = section == Section.Tabs ? space.TabItems : space.Pinned;
        var all = browser.AllTabs.Where(t => t != tab).ToList();
        var before = index < 0 || index >= all.Count ? null : all[index];
        var at = before is null ? -1 : list.FindIndex(i => i == before);
        browser.Move(tab, section, at < 0 ? int.MaxValue : at, space);
    }

    /// <summary>Runs a script's text in an extension's own world of a page, which it no longer can itself.</summary>
    private static async Task<JsonNode?> RunIn(CoreWebView2 core, string origin, string code)
    {
        int? world = null;
        var receiver = core.GetDevToolsProtocolEventReceiver("Runtime.executionContextCreated");
        void Made(object? sender, CoreWebView2DevToolsProtocolEventReceivedEventArgs e)
        {
            var context = JsonNode.Parse(e.ParameterObjectAsJson)?["context"];
            if (Str(context?["origin"]) == origin && Str(context?["auxData"]?["type"]) == "isolated") world ??= Int(context?["id"]);
        }
        receiver.DevToolsProtocolEventReceived += Made;
        try
        {
            await Engine.Devtools(core, "Runtime.enable", "{}");
            if (world is not { } id) throw new ExtensionException("The page isn’t ready.");
            var answer = JsonNode.Parse(await Engine.Devtools(core, "Runtime.evaluate", new JsonObject { ["expression"] = code, ["contextId"] = id, ["returnByValue"] = true, ["awaitPromise"] = true }.ToJsonString()));
            if (answer?["exceptionDetails"] is { } wrong) throw new ExtensionException(Str(wrong["exception"]?["description"]) ?? "The script failed.");
            return answer?["result"]?["value"]?.DeepClone();
        }
        finally
        {
            receiver.DevToolsProtocolEventReceived -= Made;
            await Engine.Devtools(core, "Runtime.disable", "{}");
        }
    }

    // Windows

    private async Task<JsonNode?> WindowsCall(Call call, string name)
    {
        switch (name)
        {
            case "create":
            {
                var o = call.Object(0);
                var urls = Texts(o["url"]).Where(u => MayOpen(u, call.Id)).ToList();
                var moved = Int(o["tabId"]) is { } id ? TabOf(call, id) : default;
                // A small window of an extension's own is a tab here, which goes when the extension closes the window.
                if (Str(o["type"]) is "popup" or "panel" && urls.Count > 0 && Current(call.Profile) is { } host)
                {
                    var tab = host.Browser.NewTab(urls[0]);
                    _popups[++_lastPopup] = new(tab);
                    return new JsonObject { ["id"] = _lastPopup, ["tabs"] = new JsonArray(await Opened(host, tab)) };
                }
                var isPrivate = Bool(o["incognito"]) ?? call.IsPrivate;
                if (isPrivate && call.Record.AllowIncognito != true) throw new ExtensionException("It isn’t allowed in Incognito.");
                var window = App.NewWindow(isPrivate, isEmpty: urls.Count > 0 || moved.Tab is not null);
                if (moved.Tab is not null) window.Browser.Receive([moved.Tab], moved.Window.Browser, Section.Tabs);
                var tabs = urls.Select(u => window.Browser.NewTab(u)).ToList();
                var made = new JsonArray();
                foreach (var tab in tabs) made.Add(await Opened(window, tab));
                return new JsonObject { ["id"] = IdOf(window), ["tabs"] = made };
            }
            case "update":
            {
                if (Popup(call.Number(0)) is { } popup) { if (Bool(call.Object(1)["focused"]) == true) { popup.Window.Browser.Select(popup.Tab); popup.Window.BringForward(); } return null; }
                var window = Windows(call.Profile).FirstOrDefault(w => IdOf(w) == call.Number(0) || call.Number(0) == -2 && w == Current(call.Profile)) ?? throw new ExtensionException($"No window with id: {call.Number(0)}.");
                if (Bool(call.Object(1)["focused"]) == true) window.BringForward();
                if (window.AppWindow.Presenter is Microsoft.UI.Windowing.OverlappedPresenter presenter)
                    switch (Str(call.Object(1)["state"])) { case "maximized": presenter.Maximize(); break; case "minimized": presenter.Minimize(); break; case "normal": presenter.Restore(); break; }
                return null;
            }
            case "remove":
            {
                if (Popup(call.Number(0)) is { } popup) { popup.Window.Browser.Close(popup.Tab, record: false); return null; }
                (Windows(call.Profile).FirstOrDefault(w => IdOf(w) == call.Number(0)) ?? throw new ExtensionException($"No window with id: {call.Number(0)}.")).Close();
                return null;
            }
            default: throw new ExtensionException($"Tuff has no windows.{name}.");
        }
    }

    private (MainWindow Window, Tab Tab)? Popup(int? id) =>
        id is { } wanted && _popups.TryGetValue(wanted, out var reference) && reference.TryGetTarget(out var tab) && App.Windows.FirstOrDefault(w => w.Browser.AllTabs.Contains(tab)) is { } window ? (window, tab) : null;

    // Folders, as tab groups

    private (MainWindow Window, Folder Folder) GroupOf(Call call, int? id)
    {
        foreach (var window in Windows(call.Profile))
            foreach (var folder in window.Browser.Spaces.SelectMany(s => s.AllFolders)) if (IdOf(folder) == id) return (window, folder);
        throw new ExtensionException($"No group with id: {id}.");
    }

    private static readonly string[] s_colors = ["grey", "blue", "red", "yellow", "green", "pink", "purple", "cyan", "orange"];
    private JsonObject GroupJson(MainWindow window, Folder folder) => new() { ["id"] = IdOf(folder), ["title"] = folder.Name, ["collapsed"] = !folder.IsOpen, ["color"] = s_colors.Contains(folder.Color) ? folder.Color : "grey", ["windowId"] = IdOf(window), ["shared"] = false };

    private JsonNode? Groups(Call call, string name)
    {
        switch (name)
        {
            case "get": { var (window, folder) = GroupOf(call, call.Number(0)); return GroupJson(window, folder); }
            case "query":
                var q = call.Object(0);
                return new JsonArray([.. Windows(call.Profile).SelectMany(w => w.Browser.Spaces.Where(s => ProfileName(w.Browser.ProfileOf(s)) == call.Profile).SelectMany(s => s.AllFolders).Select(f => GroupJson(w, f)))
                    .Where(g => q.All(wanted => wanted.Value is null || wanted.Key == "windowId" && Int(wanted.Value) == -2 && Int(g["windowId"]) == (Current(call.Profile) is { } now ? IdOf(now) : -1)
                        || wanted.Key == "title" && Regex.IsMatch(Str(g["title"]) ?? "", "^" + Regex.Escape(wanted.Value.ToString()).Replace("\\*", ".*") + "$") || Same(g[wanted.Key], wanted.Value)))]);
            case "update":
            {
                var (window, folder) = GroupOf(call, call.Number(0));
                var o = call.Object(1);
                if (Str(o["title"]) is { } title) folder.Name = title;
                if (Bool(o["collapsed"]) is { } collapsed) folder.IsOpen = !collapsed;
                if (Str(o["color"]) is { } color && s_colors.Contains(color)) folder.Color = color;
                window.Browser.Edited();
                return GroupJson(window, folder);
            }
            case "move":
            {
                var (window, folder) = GroupOf(call, call.Number(0));
                window.Browser.Move(folder, Int(call.Object(1)["index"]) is { } index && index >= 0 ? index : int.MaxValue);
                return GroupJson(window, folder);
            }
            default: throw new ExtensionException($"Tuff has no tabGroups.{name}.");
        }
    }

    // History and what was closed

    private async Task<JsonNode?> History(Call call, string name)
    {
        var profile = ProfileId(call.Profile);
        if (call.IsPrivate) return name is "search" or "getVisits" ? new JsonArray() : null;
        static double? Ms(JsonNode? node) => node is JsonValue value && value.TryGetValue<double>(out var ms) ? ms / 1000 : null;
        static JsonNode Item(JsonNode? entry) => new JsonObject { ["id"] = entry?["url"]?.DeepClone(), ["url"] = entry?["url"]?.DeepClone(), ["title"] = entry?["title"]?.DeepClone(), ["lastVisitTime"] = (entry?["time"]?.GetValue<double>() ?? 0) * 1000, ["visitCount"] = entry?["visits"]?.DeepClone(), ["typedCount"] = 0 };
        var o = call.Object(0);
        switch (name)
        {
            case "search":
            {
                var start = Ms(o["startTime"]) ?? DateTimeOffset.UtcNow.AddDays(-1).ToUnixTimeSeconds();
                var found = await App.Core.Ask("history.browse", new() { ["query"] = Str(o["text"]) ?? "", ["start"] = start, ["end"] = Ms(o["endTime"]), ["limit"] = Int(o["maxResults"]) is { } most and > 0 ? most : 100, ["profile"] = profile });
                return new JsonArray([.. (found?["items"] as JsonArray ?? []).Select(Item)]);
            }
            case "getVisits":
            {
                var url = Str(o["url"]) ?? "";
                var found = await App.Core.Ask("history.browse", new() { ["query"] = url, ["limit"] = 200, ["profile"] = profile });
                return new JsonArray([.. (found?["items"] as JsonArray ?? []).Where(e => Str(e?["url"]) == url).Select(e => (JsonNode)new JsonObject { ["id"] = url, ["visitId"] = "1", ["referringVisitId"] = "0", ["transition"] = "link", ["isLocal"] = true, ["visitTime"] = (e!["time"]?.GetValue<double>() ?? 0) * 1000 })]);
            }
            case "addUrl": await App.Core.Ask("history.record", new() { ["url"] = Str(o["url"]) ?? "", ["title"] = "", ["profile"] = profile }); return null;
            case "deleteUrl": await App.Core.Ask("history.delete", new() { ["urls"] = new JsonArray(Str(o["url"]) ?? ""), ["profile"] = profile }); return null;
            case "deleteRange": await App.Core.Ask("history.deleteRange", new() { ["start"] = Ms(o["startTime"]) ?? 0, ["end"] = Ms(o["endTime"]), ["profile"] = profile }); return null;
            case "deleteAll": await App.Core.Ask("history.clear", new() { ["profile"] = profile }); return null;
            default: throw new ExtensionException($"Tuff has no history.{name}.");
        }
    }

    private async Task<JsonNode?> Sessions(Call call, string name)
    {
        if (Current(call.Profile) is not { } window) return null;
        var closed = window.Browser.ClosedTabs.Where(t => t.ProfileId is null || t.ProfileId.Value.ToString("N") == call.Profile.Split(' ')[0]).Reverse().ToList();
        JsonObject Json(ClosedTab tab) => new()
        {
            ["lastModified"] = DateTimeOffset.UtcNow.ToUnixTimeSeconds(),
            ["tab"] = new JsonObject { ["sessionId"] = tab.Id.ToString("N"), ["url"] = call.Has("tabs") ? tab.Url : null, ["title"] = call.Has("tabs") ? tab.Title : null, ["index"] = 0, ["windowId"] = IdOf(window), ["active"] = false, ["pinned"] = false, ["incognito"] = call.IsPrivate },
        };
        switch (name)
        {
            case "getRecentlyClosed": return new JsonArray([.. closed.Take(Int(call.Object(0)["maxResults"]) ?? 25).Select(Json)]);
            case "restore":
                if ((call.Text(0) is { } id ? closed.FirstOrDefault(t => t.Id.ToString("N") == id) : closed.FirstOrDefault()) is not { } wanted) throw new ExtensionException("There are no recently closed sessions.");
                var answer = Json(wanted);
                await Opened(window, window.Browser.ReopenClosedTab(wanted));
                return answer;
            default: throw new ExtensionException($"Tuff has no sessions.{name}.");
        }
    }

    // Signing in

    private readonly List<(string Prefix, Tab Tab, TaskCompletionSource<string?> Done)> _signIns = [];

    private async Task<JsonNode?> SignIn(Call call, JsonObject o)
    {
        var prefix = $"https://{call.Id}.chromiumapp.org/";
        if (Str(o["url"]) is not { } url || !Addresses.IsWebPage(url)) throw new ExtensionException("Invalid URL.");
        if (Current(call.Profile) is not { } window) throw new ExtensionException("The user did not approve access.");
        if (Bool(o["interactive"]) != true)
        {
            // Without a word to the user: only if the site sends it on by itself.
            var environment = await App.Engine.Environment;
            var profile = window.Browser.Profiles.First(p => ProfileName(p) == call.Profile);
            await using var hidden = await HiddenView.Open(window, environment, Engine.Options(environment, profile));
            var got = new TaskCompletionSource<string?>(TaskCreationOptions.RunContinuationsAsynchronously);
            hidden.Core.NavigationStarting += (_, e) => { if (e.Uri.StartsWith(prefix)) { e.Cancel = true; got.TrySetResult(e.Uri); } };
            hidden.Core.Navigate(url);
            await Task.WhenAny(got.Task, Task.Delay(Math.Clamp(Int(o["timeoutMsForNonInteractive"]) ?? 10_000, 1000, 60_000)));
            return got.Task.IsCompleted ? got.Task.Result : throw new ExtensionException("User interaction required.");
        }
        var tab = window.Browser.NewTab(url);
        var done = new TaskCompletionSource<string?>(TaskCreationOptions.RunContinuationsAsynchronously);
        _signIns.Add((prefix, tab, done));
        return await done.Task ?? throw new ExtensionException("The user did not approve access.");
    }

    /// <summary>A page is about to go somewhere. True if that was the end of an extension's sign-in, and not for the page.</summary>
    public bool Finishes(Page page, string url)
    {
        var at = _signIns.FindIndex(s => s.Tab == page.Tab && url.StartsWith(s.Prefix, StringComparison.OrdinalIgnoreCase));
        if (at < 0) return false;
        var done = _signIns[at].Done;
        _signIns.RemoveAt(at);
        App.OnUi(() => { page.Window.Browser.Close(page.Tab, record: false); done.TrySetResult(url); });
        return true;
    }

    // The button

    private void SetButton(Call call)
    {
        var look = call.Number(0) is { } id ? call.State.Buttons.GetOrCreateValue(TabOf(call, id).Tab) : call.State.Button;
        var value = call[2];
        switch (call.Text(1))
        {
            case "text": look.Text = Str(value); break;
            case "background": look.Background = Str(value); break;
            case "color": look.Color = Str(value); break;
            case "title": look.Title = Str(value); break;
            case "icon": look.Icon = Str(value); break;
            case "popup": look.Popup = Str(value); break;
            case "enabled": look.Enabled = Bool(value); break;
        }
        ChangedSoon();
    }

    private bool _changing;
    private void ChangedSoon()
    {
        if (_changing) return;
        _changing = true;
        App.OnUi(() => { _changing = false; Changed?.Invoke(); });
    }

    /// <summary>What a button shows for a tab.</summary>
    public (string? Badge, Rgb Background, Rgb Text, string Title, string? Icon, bool IsEnabled) Look(MainWindow window, ExtensionRecord record)
    {
        var state = Of(window.Browser, record.Id);
        var own = window.Browser.SelectedTab is { } tab && state.Buttons.TryGetValue(tab, out var found) ? found : new();
        var all = state.Button;
        var manifest = App.Extensions.ManifestOf(record);
        var background = Rgb.FromCss(own.Background ?? all.Background ?? "") ?? new(92, 95, 99);
        var text = Rgb.FromCss(own.Color ?? all.Color ?? "") ?? (background.Luminance > 0.6 ? new Rgb(0, 0, 0) : new Rgb(255, 255, 255));
        var title = own.Title ?? all.Title ?? manifest.ButtonTitle;
        return ((own.Text ?? all.Text) is { Length: > 0 } badge ? badge.Length > 4 ? badge[..4] : badge : null, background, text, string.IsNullOrWhiteSpace(title) ? record.Name : title, own.Icon ?? all.Icon, own.Enabled ?? all.Enabled ?? true);
    }

    /// <summary>A tab went to another page: what an extension set for the last one is over.</summary>
    public void Navigated(Tab tab)
    {
        var any = false;
        foreach (var state in _states.Values) any |= state.Buttons.Remove(tab);
        if (any) ChangedSoon();
        App.Extensions.Left(tab);
    }

    /// <summary>The extension's own items, for its button's menu.</summary>
    public void AddMenu(Menu menu, MainWindow window, ExtensionRecord record)
    {
        var items = Of(window.Browser, record.Id).Kept.Menus.Where(m => Bool(m["visible"]) != false).ToList();
        void Add(Menu into, JsonNode? parent)
        {
            foreach (var item in items.Where(m => parent is null ? m["parentId"] is null : Same(m["parentId"], parent)))
            {
                var title = Str(item["title"]) ?? "";
                if (Str(item["type"]) == "separator") into.Line();
                else if (items.Any(m => Same(m["parentId"], item["id"]))) into.Sub(title, null, sub => Add(sub, item["id"]));
                else into.Item(title.Replace("&&", "\u0001").Replace("&", "").Replace('\u0001', '&'), null, () => Clicked(item), enabled: Bool(item["enabled"]) != false, ticked: Str(item["type"]) is "checkbox" or "radio" && Bool(item["checked"]) == true);
            }
        }
        async void Clicked(JsonObject item)
        {
            await App.Extensions.Clicked(record, window);
            var info = new JsonObject { ["menuItemId"] = item["id"]?.DeepClone(), ["editable"] = false, ["pageUrl"] = window.Browser.SelectedTab?.Url };
            if (item["parentId"] is { } parent) info["parentMenuItemId"] = parent.DeepClone();
            if (Str(item["type"]) is ("checkbox" or "radio") and var type)
            {
                info["wasChecked"] = Bool(item["checked"]) == true;
                if (type == "radio") foreach (var other in items.Where(m => Str(m["type"]) == "radio" && (Same(m["parentId"], item["parentId"]) || m["parentId"] is null && item["parentId"] is null))) other["checked"] = false;
                item["checked"] = type == "radio" || Bool(item["checked"]) != true;
                info["checked"] = item["checked"]!.DeepClone();
                Save();
            }
            Tell(ProfileName(window.Browser), record.Id, "contextMenus.onClicked", [info, TabFor(window)], always: true);
        }
        if (items.Count == 0) return;
        Add(menu, null);
        menu.Line();
    }

    // Shortcuts

    public sealed record ExtensionCommand(ExtensionRecord Record, string Name, string Description, string Keys);

    /// <summary>An extension's commands with the keys they have now: the user's, or the ones it suggests if nothing else has them.</summary>
    public static IEnumerable<ExtensionCommand> CommandsOf(ExtensionRecord record)
    {
        foreach (var (name, description, suggested) in App.Extensions.ManifestOf(record).Commands())
        {
            var isOwn = record.Shortcuts?.TryGetValue(name, out _) == true;
            var keys = isOwn ? record.Shortcuts![name] : App.Shortcuts.Find(suggested) is null ? suggested : "";
            yield return new(record, name, name == "_execute_action" ? "Click its button" : description.Length > 0 ? description : name, keys);
        }
    }

    /// <summary>Runs the extension command with these keys, if there is one.</summary>
    public bool Press(MainWindow window, string keys)
    {
        var wanted = Shortcuts.Normalize(keys);
        foreach (var record in App.Extensions.Running(window.Browser))
            foreach (var command in CommandsOf(record))
                if (command.Keys.Length > 0 && Shortcuts.Normalize(command.Keys) == wanted)
                {
                    App.OnUi(async () =>
                    {
                        if (command.Name == "_execute_action") { ExtensionPopup.Click(window, record, null); return; }
                        await App.Extensions.Clicked(record, window);
                        Tell(ProfileName(window.Browser), record.Id, "commands.onCommand", [command.Name, TabFor(window)], always: true);
                    });
                    return true;
                }
        return false;
    }

    /// <summary>The tab in front, whole, for an event.</summary>
    public JsonNode? TabFor(MainWindow window)
    {
        if (window.Browser.SelectedTab is not { } tab) return null;
        var place = PlaceOf(window, tab, Math.Max(0, Tabs(window, ProfileName(window.Browser)).ToList().IndexOf(tab)));
        if (tab.Page is Page { IsInternal: false, Target: { } target }) place["$tab"] = target; else place["id"] = AsleepId(tab);
        return place;
    }

    // Side panels

    private void SetPanel(Call call)
    {
        var o = call.Object(1);
        var path = Str(o["path"]);
        if (path is not null && PageOf(call.Id, path) is null) throw new ExtensionException($"Invalid path: {path}.");
        if (call.Number(0) is { } id)
        {
            var box = call.State.Panels.GetOrCreateValue(TabOf(call, id).Tab);
            box.Value = (path ?? box.Value.Path, Bool(o["enabled"]) ?? box.Value.Enabled);
        }
        else call.State.Panel = (path ?? call.State.Panel.Path, Bool(o["enabled"]) ?? call.State.Panel.Enabled);
        foreach (var window in Windows(call.Profile)) window.Panel.Follow();
        ChangedSoon();
    }

    private static string? PageOf(string id, string path) =>
        Uri.TryCreate(new Uri($"https://{id}/"), path, out var url) && url.Host == id ? $"chrome-extension://{id}{url.PathAndQuery}{url.Fragment}" : null;

    /// <summary>What an extension shows beside the tab in front, or null for nothing.</summary>
    public string? PanelUrl(MainWindow window, ExtensionRecord record)
    {
        if (!App.Extensions.Running(window.Browser).Contains(record)) return null;
        var manifest = App.Extensions.ManifestOf(record);
        if (!manifest.HasPanel) return null;
        var state = Of(window.Browser, record.Id);
        var own = window.Browser.SelectedTab is { } tab && state.Panels.TryGetValue(tab, out var box) ? box.Value : default;
        if ((own.Enabled ?? state.Panel.Enabled) == false) return null;
        return (own.Path ?? state.Panel.Path ?? manifest.PanelPage) is { Length: > 0 } path ? PageOf(record.Id, path) : null;
    }

    /// <summary>What its button pops up for the tab in front, or null to be told of the click.</summary>
    public string? PopupUrl(MainWindow window, ExtensionRecord record)
    {
        var state = Of(window.Browser, record.Id);
        var own = window.Browser.SelectedTab is { } tab && state.Buttons.TryGetValue(tab, out var found) ? found.Popup : null;
        return (own ?? state.Button.Popup ?? (App.Extensions.ManifestOf(record).Json["action"] as JsonObject)?["default_popup"]?.ToString()) is { Length: > 0 } path ? PageOf(record.Id, path) : null;
    }

    /// <summary>Whether a click on its button opens the panel.</summary>
    public bool OpensPanel(MainWindow window, ExtensionRecord record) => PanelUrl(window, record) is not null && (Of(window.Browser, record.Id).Kept.PanelOnClick || !App.Extensions.ManifestOf(record).HasButton);

    // The command bar

    private int _lastRequest;
    private (int Id, Action<List<(string Content, string Description)>> Got)? _request;

    /// <summary>An extension whose keyword starts what's typed, and the rest of it.</summary>
    public (ExtensionRecord Record, string Text)? Keyword(MainWindow window, string typed)
    {
        var space = typed.IndexOf(' ');
        if (space < 1) return null;
        var word = typed[..space];
        return App.Extensions.Running(window.Browser).FirstOrDefault(r => string.Equals(App.Extensions.ManifestOf(r).Keyword, word, StringComparison.OrdinalIgnoreCase)) is { } record ? (record, typed[(space + 1)..]) : null;
    }

    public string? Suggestion(MainWindow window, ExtensionRecord record) => Of(window.Browser, record.Id).Suggestion;

    public void Typed(MainWindow window, ExtensionRecord record, string text, Action<List<(string Content, string Description)>> got)
    {
        _request = (++_lastRequest, got);
        Tell(ProfileName(window.Browser), record.Id, "omnibox.onInputChanged", [text], suggest: _lastRequest, always: true);
    }

    public void Tell(MainWindow window, ExtensionRecord record, string name, params JsonNode?[] args) => Tell(ProfileName(window.Browser), record.Id, name, args, always: true);

    private void Suggested(Call call)
    {
        if (_request is not { } request || request.Id != call.Number(0)) return;
        request.Got([.. (call[1] as JsonArray ?? []).OfType<JsonObject>().Where(s => Str(s["content"]) is not null).Select(s => (Str(s["content"])!, Plain(Str(s["description"]) ?? Str(s["content"])!)))]);
    }

    /// <summary>Its suggestions are marked up a little, as XML.</summary>
    private static string Plain(string text) => System.Net.WebUtility.HtmlDecode(Markup().Replace(text, ""));
    [GeneratedRegex("<[^>]+>")] private static partial Regex Markup();

    // Told

    public void Tell(string? profile, string id, string name, IReadOnlyList<JsonNode?> args, int? suggest = null, bool always = false)
    {
        if (!always && !(_kept.TryGetValue(id, out var kept) && kept.Events.Contains(name))) return;
        App.Shield.Tell(profile, id, name, new JsonArray([.. args.Select(a => a?.DeepClone())]), suggest);
    }

    private void TellAll(string? profile, string name, Func<ExtensionRecord, IReadOnlyList<JsonNode?>> args)
    {
        foreach (var record in App.Extensions.All.Where(r => r.Enabled)) if (_kept.TryGetValue(record.Id, out var kept) && kept.Events.Contains(name)) Tell(profile, record.Id, name, args(record));
    }

    private bool Hears(params string[] names) => App.Extensions.All.Any(r => r.Enabled && _kept.TryGetValue(r.Id, out var kept) && names.Any(kept.Events.Contains));

    /// <summary>Whether bookmarks matter to any extension, and whose do: the core compares them on every change only then.</summary>
    public void Watch()
    {
        if (App.Core is null || App.MainBrowser is null) return;
        var on = App.Extensions.All.Any(r => r.Enabled && _kept.TryGetValue(r.Id, out var kept) && kept.Events.Any(e => e.StartsWith("bookmarks.")));
        var now = (on, App.MainBrowser.CurrentProfile.Id);
        if (now == _watched || !on && !_watched.On) return;
        _watched = now;
        App.Core.Tell("extension.watch", new() { ["on"] = on, ["profile"] = now.Id.ToString() });
    }
    private (bool On, Guid Id) _watched;

    public void CoreSays(string name, JsonObject data)
    {
        if (name == "extension.event" && Str(data["name"]) is { } what)
            TellAll(Guid.TryParse(Str(data["profile"]), out var profile) ? profile.ToString("N") : null, what, _ => [.. (data["args"] as JsonArray ?? [])]);
        else if (name == "history.removed") TellAll(null, "history.onVisitRemoved", _ => [new JsonObject { ["allHistory"] = Bool(data["all"]) == true, ["urls"] = data["urls"]?.DeepClone() ?? new JsonArray() }]);
    }

    public void Visited(Profile profile, string url, string title) =>
        TellAll(ProfileName(profile), "history.onVisited", _ => [new JsonObject { ["id"] = url, ["url"] = url, ["title"] = title, ["lastVisitTime"] = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(), ["visitCount"] = 1, ["typedCount"] = 0 }]);

    // Windows, tabs and folders are compared with how they last were, whatever changed them

    private sealed record Seen(Dictionary<MainWindow, (Tab? Selected, List<Tab> Tabs)> Windows, Dictionary<Folder, (MainWindow Window, string Json)> Groups, MainWindow? Front, int Closed);
    private Seen? _seen;
    private bool _comparing;
    private static readonly string[] s_watched = ["tabs.onActivated", "tabs.onHighlighted", "tabs.onMoved", "tabs.onAttached", "tabs.onDetached", "windows.onCreated", "windows.onRemoved", "windows.onFocusChanged",
        "tabGroups.onCreated", "tabGroups.onUpdated", "tabGroups.onMoved", "tabGroups.onRemoved", "sessions.onChanged"];

    /// <summary>Something about a window may have changed. Costs next to nothing while no extension listens.</summary>
    public void Look()
    {
        foreach (var (_, tab, done) in _signIns.Where(s => !App.Windows.Any(w => w.Browser.AllTabs.Contains(s.Tab))).ToList()) { _signIns.RemoveAll(s => s.Tab == tab); done.TrySetResult(null); }
        if (App.Extensions.All.Count == 0 || _comparing) return;
        _comparing = true;
        App.WhenIdle(() => { _comparing = false; Watch(); Compare(); });
    }

    private void Compare()
    {
        if (!Hears(s_watched)) { _seen = null; return; }
        var now = new Seen(App.Windows.ToDictionary(w => w, w => (w.Browser.SelectedTab, w.Browser.AllTabs.ToList())),
            App.Windows.SelectMany(w => w.Browser.Spaces.SelectMany(s => s.AllFolders).Select(f => (Folder: f, Window: w))).DistinctBy(p => p.Folder).ToDictionary(p => p.Folder, p => (p.Window, GroupJson(p.Window, p.Folder).ToJsonString())),
            App.ActiveWindow, App.Windows.Sum(w => w.Browser.ClosedTabs.Count));
        var old = _seen;
        _seen = now;
        if (old is null) return;
        void Say(MainWindow window, string name, params JsonNode?[] args) => TellAll(ProfileName(window.Browser), name, _ => args);

        foreach (var window in now.Windows.Keys.Except(old.Windows.Keys)) Say(window, "windows.onCreated", WindowJson(window));
        foreach (var window in old.Windows.Keys.Except(now.Windows.Keys)) Say(window, "windows.onRemoved", IdOf(window));
        if (now.Front != old.Front && (now.Front ?? old.Front) is { } front) Say(front, "windows.onFocusChanged", now.Front is null ? -1 : IdOf(front));
        foreach (var (window, (selected, tabs)) in now.Windows)
        {
            if (!old.Windows.TryGetValue(window, out var before)) continue;
            if (selected is not null && selected != before.Selected)
            {
                Say(window, "tabs.onActivated", new JsonObject { ["tabId"] = Id(selected, this), ["windowId"] = IdOf(window) });
                Say(window, "tabs.onHighlighted", new JsonObject { ["tabIds"] = new JsonArray(Id(selected, this)), ["windowId"] = IdOf(window) });
            }
            // Only what the others didn't move: with one tab taken out, the rest have new places but weren't moved.
            var (stayed, was) = (tabs.Where(before.Tabs.Contains).ToList(), before.Tabs.Where(tabs.Contains).ToList());
            for (var i = 0; i < stayed.Count; i++)
            {
                if (stayed[i] == was[i]) continue;
                var moved = i + 1 < was.Count && stayed[i] == was[i + 1] ? was[i] : stayed[i];
                Say(window, "tabs.onMoved", Id(moved, this), new JsonObject { ["windowId"] = IdOf(window), ["fromIndex"] = before.Tabs.IndexOf(moved), ["toIndex"] = tabs.IndexOf(moved) });
                break;
            }
            foreach (var tab in tabs.Except(before.Tabs))
                if (old.Windows.FirstOrDefault(o => o.Key != window && o.Value.Tabs.Contains(tab)).Key is { } from)
                {
                    Say(window, "tabs.onDetached", Id(tab, this), new JsonObject { ["oldWindowId"] = IdOf(from), ["oldPosition"] = old.Windows[from].Tabs.IndexOf(tab) });
                    Say(window, "tabs.onAttached", Id(tab, this), new JsonObject { ["newWindowId"] = IdOf(window), ["newPosition"] = tabs.IndexOf(tab) });
                }
        }
        foreach (var (folder, (window, json)) in now.Groups)
            if (!old.Groups.TryGetValue(folder, out var before)) Say(window, "tabGroups.onCreated", JsonNode.Parse(json));
            else if (before.Json != json) Say(window, "tabGroups.onUpdated", JsonNode.Parse(json));
        foreach (var (folder, (window, json)) in old.Groups) if (!now.Groups.ContainsKey(folder)) Say(window, "tabGroups.onRemoved", JsonNode.Parse(json));
        if (now.Closed != old.Closed) TellAll(null, "sessions.onChanged", _ => []);
    }
}
