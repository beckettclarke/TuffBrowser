using System.Runtime.InteropServices;
using System.Text.Json;
using System.Text.Json.Nodes;
using Microsoft.Web.WebView2.Core;
using Tuff.Model;

namespace Tuff;

/// <summary>The extension stores' own buttons, which install into Chrome, Edge or Firefox and fail here, add to Tuff instead. The scripts are the
/// Mac's (windows/scripts/shield.py copies them). Chromium keeps extensions out of its store, Tuff Shield as well, so DevTools puts them
/// in, in a world of their own that the page can't reach.</summary>
public sealed class StorePage
{
    private const string World = "TuffStore", Binding = "tuffStoreSays";
    private const string ChromeHost = "chromewebstore.google.com", EdgeHost = "microsoftedge.microsoft.com", FirefoxHost = "addons.mozilla.org";

    /// <summary>The message handler the scripts have on the Mac, which answers with a promise. The stores change pages without loading.</summary>
    private const string Bridge = """
          const waiting = new Map();
          let last = 0;
          window.__tuffStoreAnswer = (id, value) => { waiting.get(id)?.(value); waiting.delete(id); };
          window.webkit = { messageHandlers: { tuffStore: { postMessage: body => new Promise(done => {
            waiting.set(++last, done);
            tuffStoreSays(JSON.stringify({ ...body, seq: last }));
          }) } } };
          navigation.addEventListener('currententrychange', () => window.__tuffStoreNavigated?.());
        """;

    private readonly Page _page;
    private readonly CoreWebView2 _core;

    public static bool IsStore(string? url) => Host(url) is ChromeHost or EdgeHost or FirefoxHost;
    private static string? Host(string? url) => Uri.TryCreate(url, UriKind.Absolute, out var uri) && uri.Scheme == "https" ? uri.Host : null;

    /// <summary>Keeps what the page asks Edge's store script before the relay is there for it.</summary>
    private const string Early = """
        (() => {
          const early = [], keep = e => early.push(e.detail);
          document.addEventListener('tuff-edge-store', keep);
          document.addEventListener('tuff-edge-ready', () => {
            document.removeEventListener('tuff-edge-store', keep);
            for (const detail of early) document.dispatchEvent(new CustomEvent('tuff-edge-store', { detail }));
          }, { once: true });
        })();
        """;

    private StorePage(Page page, CoreWebView2 core) => (_page, _core) = (page, core);

    /// <summary>For the first store page a web view opens, before it does. It stays for the next ones.</summary>
    public static async Task<StorePage> Open(Page page, CoreWebView2 core)
    {
        var store = new StorePage(page, core);
        core.GetDevToolsProtocolEventReceiver("Runtime.bindingCalled").DevToolsProtocolEventReceived += (_, e) => store.Heard(e.ParameterObjectAsJson);
        core.DOMContentLoaded += (_, _) => store.Loaded();
        await core.AddScriptToExecuteOnDocumentCreatedAsync($"if (window === top && location.origin === 'https://{EdgeHost}') {{\n{Early}\n{Edge()}\n}}");
        return store;
    }

    private static string Edge() => Script("edge").Replace("%MAJOR%", Engine.InstalledVersion?.Split('.')[0] ?? "140")
        .Replace("%ARCH%", RuntimeInformation.OSArchitecture == Architecture.Arm64 ? "arm" : "x86").Replace("'macOS'", "'Windows'");

    private static string Script(string name) => File.ReadAllText(Path.Combine(Paths.Beside("Stores"), name + ".js"));

    private async void Loaded()
    {
        if (Host(_core.Source) is not (ChromeHost or EdgeHost or FirefoxHost) || _page.Target is not { } frame) return;
        try
        {
            // A page's main frame goes by the same name as the page.
            var made = await _page.Devtools("Page.createIsolatedWorld", new JsonObject { ["frameId"] = frame, ["worldName"] = World }.ToJsonString());
            if (JsonNode.Parse(made ?? "null")?["executionContextId"]?.GetValue<int>() is not { } context) return;
            await _page.Devtools("Runtime.addBinding", new JsonObject { ["name"] = Binding, ["executionContextName"] = World }.ToJsonString());
            // It may have gone on to another site since, where these have no business.
            var script = $$"""
                if (['https://{{ChromeHost}}', 'https://{{FirefoxHost}}'].includes(location.origin)) { {{Bridge}}
                {{Script("chrome")}} }
                else if (location.origin === 'https://{{EdgeHost}}') { {{Bridge}}
                {{Script("edge-relay")}} document.dispatchEvent(new CustomEvent('tuff-edge-ready')); }
                """;
            await _page.Devtools("Runtime.evaluate", new JsonObject { ["contextId"] = context, ["expression"] = script }.ToJsonString());
        }
        catch (Exception e) when (e is JsonException or InvalidOperationException or IOException) { Log.Write($"Store: {e.Message}"); }
    }

    private async void Heard(string json)
    {
        try
        {
            if (JsonNode.Parse(json) is not JsonObject call || call["name"]?.GetValue<string>() != Binding || call["executionContextId"]?.GetValue<int>() is not { } context) return;
            if (JsonNode.Parse(call["payload"]?.GetValue<string>() ?? "null") is not JsonObject message || message["seq"]?.GetValue<int>() is not { } seq) return;
            // Not from inside WebView2's event: a prompt may come of it.
            await Task.Yield();
            var answer = await Answer(message);
            await _page.Devtools("Runtime.evaluate", new JsonObject { ["contextId"] = context, ["expression"] = $"__tuffStoreAnswer({seq}, {answer?.ToJsonString() ?? "null"})" }.ToJsonString());
        }
        catch (Exception e) when (e is JsonException or InvalidOperationException or FormatException) { Log.Write($"Store: {e.Message}"); }
    }

    private async Task<JsonNode?> Answer(JsonObject message)
    {
        // Which store it is comes from the browser. On Edge's, the page itself can ask, so nothing is added or removed without the user.
        ExtensionSource? store = Host(_core.Source) switch { ChromeHost => ExtensionSource.Chrome, EdgeHost => ExtensionSource.Edge, FirefoxHost => ExtensionSource.Firefox, _ => null };
        if (store is not { } source) return null;
        var extensions = App.Extensions;
        var action = message["action"]?.GetValue<string>();
        if (action == "list")
            return new JsonArray([.. extensions.All.Where(r => r.Source != ExtensionSource.Unpacked).Select(r => new JsonObject { ["id"] = r.Id, ["enabled"] = r.Enabled })]);
        if (message["id"]?.GetValue<string>() is not { } id || (source == ExtensionSource.Firefox ? id.Length is 0 or > 200 : id.Length != 32 || !id.All(c => c is >= 'a' and <= 'p'))) return null;
        var record = extensions.FromStore(source, id);
        if (action == "install" && record is null) await extensions.AddFromStore(source, id, _page.Window);
        else if (action == "remove" && record is not null) await extensions.AskToRemove(record, _page.Window.Prompts);
        else if (action == "enable" && record is not null && message["enabled"]?.GetValue<bool>() is { } on) await extensions.SetEnabled(record, on);
        return extensions.FromStore(source, id) is null ? "absent" : "installed";
    }
}
