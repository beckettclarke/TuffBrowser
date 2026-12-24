using System.Text.Encodings.Web;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;

namespace Tuff.Model;

/// <summary>What Tuff adds to an extension's files: a script ahead of its own in its worker and pages (Layer/layer.js), and the manifest the
/// browser reads, made from the extension's and what the user lets it do. WebView2 has no way to give or take a permission while an extension
/// runs, but adding one again from the same folder starts it with the new manifest and keeps its data.</summary>
public static partial class ExtensionLayer
{
    /// <summary>The manifest before the user's choices.</summary>
    public const string Original = "tuff-manifest.json";
    private const string Script = "tuff-layer.js", Compat = "tuff-compat.js", Worker = "tuff-worker.js", Shield = "klionaaimldpejdpfcfjpnpgaphhllom";

    private static string Source(string name)
    {
        using var reader = new StreamReader(typeof(ExtensionLayer).Assembly.GetManifestResourceStream(name) ?? throw new FileNotFoundException(name));
        return reader.ReadToEnd();
    }
    private static readonly Lazy<string> s_layer = new(() => Source("layer.js")), s_compat = new(() => Source("compat.js"));

    private static readonly JsonSerializerOptions s_write = new() { WriteIndented = true, Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping, TypeInfoResolver = ModelJson.Default };
    private static void Write(string file, JsonObject json) => File.WriteAllText(file, json.ToJsonString(s_write));

    [GeneratedRegex(@"<head\b[^>]*>|<html\b[^>]*>(?!\s*<head)|<!doctype[^>]*>(?!\s*(<!--.*?-->\s*)*<(html|head)\b)", RegexOptions.IgnoreCase | RegexOptions.Singleline)] private static partial Regex Start();

    /// <summary>Puts this Tuff's layer in place of an older one's. True if that changed anything.</summary>
    public static bool Renew(string folder)
    {
        var manifest = new ExtensionManifest(folder).Json;
        // One from before the manifest was kept apart.
        if (!File.Exists(Path.Combine(folder, Original))) { Add(folder, null); return true; }
        var changed = false;
        foreach (var (file, text) in Files(manifest))
        {
            var path = Path.Combine(folder, file);
            if (File.Exists(path) && File.ReadAllText(path) == text) continue;
            File.WriteAllText(path, text);
            changed = true;
        }
        return changed;
    }

    private static IEnumerable<(string File, string Text)> Files(JsonObject manifest)
    {
        yield return (Script, s_layer.Value);
        if (IsConverted(manifest)) yield return (Compat, s_compat.Value);
        // Beside the worker's own file, so the paths it imports by still work.
        if (WorkerOf(manifest) is { } worker && worker.EndsWith("/" + Worker, StringComparison.Ordinal)) yield return (worker[..^Worker.Length] + Script, s_layer.Value);
    }

    private static bool IsConverted(JsonObject manifest) => manifest["tuff"]?["converted"] is not null;
    private static string? WorkerOf(JsonObject manifest) => (manifest["background"] as JsonObject)?["service_worker"]?.ToString();

    public static void Add(string folder, byte[]? key)
    {
        var manifest = new ExtensionManifest(folder).Json;
        // The same ID as in the store, which other extensions, sites and native apps know it by.
        if (key is not null) manifest["key"] = Convert.ToBase64String(key);
        manifest.Remove("update_url");
        if (ExtensionConversion.IsNeeded(manifest)) ExtensionConversion.Convert(folder, manifest);

        if (WorkerOf(manifest) is { Length: > 0 } worker && !worker.EndsWith(Worker, StringComparison.Ordinal))
        {
            worker = worker.TrimStart('/').Replace('\\', '/');
            var slash = worker.LastIndexOf('/') + 1;
            var (place, name) = (worker[..slash], JsonValue.Create("./" + worker[slash..])!.ToJsonString());
            var target = Path.GetFullPath(Path.Combine(folder, place));
            if (File.Exists(Path.Combine(target, worker[slash..])) && target.StartsWith(Path.GetFullPath(folder), StringComparison.Ordinal))
            {
                var background = (JsonObject)manifest["background"]!;
                var isModule = background["type"]?.ToString() == "module";
                File.WriteAllText(Path.Combine(target, Worker), isModule ? $"import './{Script}';\nimport {name};\n" : $"importScripts('./{Script}', {name});\n");
                background["service_worker"] = place + Worker;
            }
        }
        // One that lists who may message it has to list Tuff.
        if (manifest["externally_connectable"] is JsonObject connectable)
        {
            var ids = connectable["ids"] as JsonArray ?? [];
            if (!ids.Any(i => i?.ToString() is Shield or "*")) connectable["ids"] = new JsonArray([.. ids.Select(i => i?.DeepClone()), JsonValue.Create(Shield)]);
        }
        foreach (var (file, text) in Files(manifest)) File.WriteAllText(Path.Combine(folder, file), text);
        AddToPages(folder, IsConverted(manifest));
        Write(Path.Combine(folder, Original), manifest);
        Write(Path.Combine(folder, "manifest.json"), manifest);
    }

    /// <summary>The layer goes first in every page of the extension's, wherever that's shown.</summary>
    private static void AddToPages(string folder, bool converted)
    {
        var tags = $"<script src=\"/{Script}\"></script>" + (converted ? $"<script src=\"/{Compat}\"></script>" : "");
        foreach (var file in Directory.EnumerateFiles(folder, "*.htm*", SearchOption.AllDirectories))
        {
            var text = File.ReadAllText(file);
            if (text.Contains($"src=\"/{Script}\"")) continue;
            var at = Start().Match(text) is { Success: true } m ? m.Index + m.Length : 0;
            File.WriteAllText(file, text.Insert(at, tags));
        }
    }

    /// <summary>Writes the manifest the browser reads. True if it isn't the one that was there.</summary>
    /// <param name="clicked">Patterns for the sites the user clicked its button on, for now.</param>
    public static bool Limit(string folder, ExtensionRecord record, IEnumerable<string> clicked)
    {
        var limited = Limited(new ExtensionManifest(folder).Json, record, [.. clicked]).ToJsonString(s_write);
        var file = Path.Combine(folder, "manifest.json");
        if (File.Exists(file) && File.ReadAllText(file) == limited) return false;
        File.WriteAllText(file, limited);
        return true;
    }

    public static JsonObject Limited(JsonObject original, ExtensionRecord record, IReadOnlyList<string> clicked)
    {
        var manifest = (JsonObject)original.DeepClone();
        static List<string> Texts(JsonNode? list) => [.. (list as JsonArray ?? []).OfType<JsonValue>().Select(v => v.ToString())];
        void Put(string key, IEnumerable<string> list) { var all = list.Distinct().ToList(); if (all.Count > 0) manifest[key] = new JsonArray([.. all.Select(v => (JsonNode)JsonValue.Create(v)!)]); else manifest.Remove(key); }

        var denied = record.DeniedPermissions ?? [];
        var optional = Texts(original["optional_permissions"]);
        var more = (record.MorePermissions ?? []).Where(optional.Contains).ToList();
        Put("permissions", Texts(original["permissions"]).Concat(more).Where(p => !denied.Contains(p)));
        Put("optional_permissions", optional.Where(p => !more.Contains(p) && !denied.Contains(p)));

        var asked = Texts(original["host_permissions"]);
        var later = (record.MoreSites ?? []).ToList();
        var allowed = record.Access switch
        {
            SiteAccess.Specific => record.AllowedSites ?? [],
            SiteAccess.All => null,
            _ => (IEnumerable<string>)[],
        };
        // Only what it asks for, or was given for a click, whatever the user allows.
        var isLimited = allowed is not null;
        var limits = (allowed ?? []).Concat(record.Access == SiteAccess.None ? [] : clicked).ToList();
        Put("host_permissions", isLimited ? Within(asked.Concat(later), limits) : asked.Concat(later).Concat(Texts(original["permissions"]).Contains("activeTab") ? clicked : []));
        // With no file access, no pattern may stand for files.
        if (manifest["content_scripts"] is JsonArray scripts && (isLimited || record.FileAccess == false))
        {
            var kept = new JsonArray();
            foreach (var script in scripts.OfType<JsonObject>())
            {
                var matches = Texts(script["matches"]);
                var within = isLimited ? Within(matches, limits) : [.. matches.SelectMany(m => m == "<all_urls>" ? ["http://*/*", "https://*/*"] : m.StartsWith("file:") ? Array.Empty<string>() : [m])];
                if (within.Count == 0) continue;
                var copy = (JsonObject)script.DeepClone();
                copy["matches"] = new JsonArray([.. within.Select(v => (JsonNode)JsonValue.Create(v)!)]);
                kept.Add((JsonNode)copy);
            }
            if (kept.Count > 0) manifest["content_scripts"] = kept; else manifest.Remove("content_scripts");
        }
        if (record.FileAccess == false && !isLimited && Texts(manifest["host_permissions"]) is { Count: > 0 } hosts)
            Put("host_permissions", hosts.SelectMany(h => h == "<all_urls>" ? ["http://*/*", "https://*/*"] : h.StartsWith("file:") ? Array.Empty<string>() : [h]));
        return manifest;
    }

    private static List<string> Within(IEnumerable<string> patterns, IReadOnlyList<string> limits) =>
        [.. patterns.SelectMany(p => limits.Select(l => MatchPattern.Parse(p) is { } a && MatchPattern.Parse(l) is { } b ? a.And(b)?.ToString() : null)).OfType<string>().Distinct()];
}

/// <summary>Turns an extension made for Manifest V2, or for Firefox, into one the browser runs. Its background scripts go in a page of their own that
/// Tuff keeps open, as they had, and Layer/compat.js gives them the names they know. What can't be had is blocking requests from a script.</summary>
public static class ExtensionConversion
{
    public static bool IsNeeded(JsonObject manifest) => manifest["tuff"] is null && (manifest["manifest_version"]?.ToString() != "3" || manifest["browser_specific_settings"] is not null || (manifest["background"] as JsonObject)?["service_worker"] is null && manifest["background"] is JsonObject);

    /// <summary>What it did that it can't do here, if it asked for that.</summary>
    public static bool Blocks(ExtensionManifest manifest) => (manifest.Json["tuff"] as JsonObject)?["blocks"] is not null;

    public static void Convert(string folder, JsonObject m)
    {
        if (m["theme"] is not null && m["background"] is null && m["content_scripts"] is null) throw new ExtensionException("This is a Firefox theme. Tuff’s colours are in Settings → Theme.");
        var own = new JsonObject { ["converted"] = m["browser_specific_settings"] is not null || m["applications"] is not null ? "firefox" : "2" };
        static List<string> Texts(JsonNode? list) => [.. (list as JsonArray ?? []).OfType<JsonValue>().Select(v => v.ToString())];
        static JsonArray List(IEnumerable<string> all) => new([.. all.Distinct().Select(v => (JsonNode)JsonValue.Create(v)!)]);
        static bool IsSite(string p) => p == "<all_urls>" || p.Contains("://");

        var isOld = m["manifest_version"]?.ToString() != "3";
        m["manifest_version"] = 3;
        var permissions = Texts(m["permissions"]);
        if (permissions.Contains("webRequestBlocking")) own["blocks"] = true;
        var sites = permissions.Where(IsSite).Concat(Texts(m["host_permissions"])).ToList();
        permissions = [.. permissions.Where(p => !IsSite(p) && p is not ("webRequestBlocking" or "contextualIdentities" or "theme" or "tabHide" or "dns" or "geckoProfiler" or "menus.overrideContext" or "browserSettings" or "captivePortal" or "pkcs11"))
            .Select(p => p == "menus" ? "contextMenus" : p)];
        if (sites.Count > 0 || permissions.Contains("activeTab") || isOld) permissions.Add("scripting");
        if (m["sidebar_action"] is JsonObject sidebar)
        {
            if (sidebar["default_panel"]?.ToString() is { Length: > 0 } panel) m["side_panel"] = new JsonObject { ["default_path"] = panel };
            permissions.Add("sidePanel");
            m.Remove("sidebar_action");
        }
        m["permissions"] = List(permissions);
        if (sites.Count > 0) m["host_permissions"] = List(sites);
        var optional = Texts(m["optional_permissions"]);
        if (optional.Count > 0)
        {
            m["optional_permissions"] = List(optional.Where(p => !IsSite(p) && p != "webRequestBlocking"));
            var more = optional.Where(IsSite).Concat(Texts(m["optional_host_permissions"])).ToList();
            if (more.Count > 0) m["optional_host_permissions"] = List(more);
        }

        if ((m["browser_action"] ?? m["page_action"] ?? m["action"])?.DeepClone() is JsonObject action)
        {
            foreach (var key in new[] { "browser_style", "default_area", "theme_icons", "show_matches", "hide_matches", "pinned" }) action.Remove(key);
            if (action["default_icon"] is { } icon && !IsPicture(icon)) action.Remove("default_icon");
            m["action"] = action;
        }
        m.Remove("browser_action");
        m.Remove("page_action");

        // The biggest icon, for Tuff, which draws SVG; the browser won't load one.
        if (m["icons"] is JsonObject icons)
        {
            if (icons.OrderByDescending(i => int.TryParse(i.Key, out var n) ? n : 0).FirstOrDefault().Value?.ToString() is { Length: > 0 } biggest) own["icon"] = biggest.TrimStart('/');
            foreach (var (size, file) in icons.ToList()) if (file is null || !IsPicture(file) || !int.TryParse(size, out _)) icons.Remove(size);
            if (icons.Count == 0) m.Remove("icons");
        }

        if (m["background"] is JsonObject background && background["service_worker"] is null)
        {
            var page = background["page"]?.ToString();
            if (page is null && Texts(background["scripts"]) is { Count: > 0 } scripts)
            {
                page = "tuff-background.html";
                var kind = background["type"]?.ToString() == "module" ? " type=\"module\"" : "";
                static string Path(string file) => System.Net.WebUtility.HtmlEncode("/" + file.TrimStart('/'));
                File.WriteAllText(System.IO.Path.Combine(folder, page), "<!doctype html><html><head><meta charset=\"utf-8\"></head><body>" + string.Concat(scripts.Select(s => $"<script{kind} src=\"{Path(s)}\"></script>")) + "</body></html>");
            }
            if (page is not null) own["background"] = page.TrimStart('/');
            m.Remove("background");
        }

        if (m["web_accessible_resources"] is JsonArray resources && resources.Any(r => r is JsonValue))
            m["web_accessible_resources"] = new JsonArray(new JsonObject { ["resources"] = List(Texts(resources)), ["matches"] = List(["<all_urls>"]) });
        if (m["content_security_policy"] is JsonValue || m["content_security_policy"] is JsonObject) m.Remove("content_security_policy");
        if (m["content_scripts"] is JsonArray scripted)
            foreach (var script in scripted.OfType<JsonObject>())
            {
                script.Remove("match_origin_as_fallback");
                if (script["js"] is JsonArray js && script["world"]?.ToString() != "MAIN") js.Insert(0, "tuff-compat.js");
            }
        if (m["commands"] is JsonObject commands)
        {
            foreach (var old in new[] { "_execute_browser_action", "_execute_page_action" })
                if (commands[old]?.DeepClone() is { } command) { commands.Remove(old); commands["_execute_action"] ??= command; }
            if (commands["_execute_sidebar_action"] is not null) commands.Remove("_execute_sidebar_action");
            own["commands"] = commands.DeepClone();
            // The browser refuses more than four suggestions, or keys it doesn't know. Tuff sees to them itself.
            foreach (var command in commands.Select(c => c.Value).OfType<JsonObject>()) command.Remove("suggested_key");
        }
        if (m["options_ui"] is JsonObject options) { options.Remove("browser_style"); options.Remove("chrome_style"); }
        foreach (var key in new[] { "applications", "browser_specific_settings", "minimum_chrome_version", "developer", "l10n_resources", "protocol_handlers", "user_scripts", "experiment_apis", "converted_from_user_script", "incognito", "theme" }) m.Remove(key);
        if (m["author"] is not JsonObject) m.Remove("author");
        m["tuff"] = own;

        static bool IsPicture(JsonNode icon) => icon switch
        {
            JsonValue file => !file.ToString().Split('?')[0].EndsWith(".svg", StringComparison.OrdinalIgnoreCase),
            JsonObject sizes => sizes.Count > 0 && sizes.All(s => int.TryParse(s.Key, out _) && s.Value is JsonValue file && IsPicture(file)),
            _ => false,
        };
    }
}
