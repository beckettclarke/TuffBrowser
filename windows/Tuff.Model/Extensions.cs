using System.IO.Compression;
using System.Security.Cryptography;
using System.Text;
using System.Text.Encodings.Web;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;

namespace Tuff.Model;

public enum ExtensionSource { Chrome, Edge, Unpacked }

/// <summary>An extension the user added. The Mac app's fields, where both have them.</summary>
public sealed class ExtensionRecord
{
    public string Id { get; set; } = "";
    public ExtensionSource Source { get; set; }
    public string Name { get; set; } = "";
    /// <summary>The manifest's `version`, which the stores compare.</summary>
    public string Version { get; set; } = "";
    /// <summary>What the extension calls that version, when it says something else.</summary>
    public string? VersionName { get; set; }
    public bool Enabled { get; set; } = true;
    /// <summary>For one loaded from the user's own folder: where that is.</summary>
    public string? Path { get; set; }
    /// <summary>Its button shows beside the address, not only in the menu.</summary>
    public bool? Pinned { get; set; }
    public bool? AllowIncognito { get; set; }
    /// <summary>What the user agreed to, as lines they were shown. An update that asks for more waits for them.</summary>
    public List<string>? Granted { get; set; }
}

/// <summary>Something about an extension that the user can be told.</summary>
public sealed class ExtensionException(string message) : Exception(message);

/// <summary>What an extension's manifest says.</summary>
public sealed partial class ExtensionManifest
{
    public JsonObject Json { get; }
    public string Name { get; }
    public string Version => Text("version") ?? "0";
    public string? VersionName => Text("version_name") is { } name && name != Version ? name : null;
    public string? Key => Text("key");
    /// <summary>The biggest icon, as a path in the extension.</summary>
    public string? Icon { get; }
    public string? OptionsPage => Text("options_page") ?? (Json["options_ui"] as JsonObject)?["page"]?.ToString();

    private static readonly JsonDocumentOptions s_lenient = new() { CommentHandling = JsonCommentHandling.Skip, AllowTrailingCommas = true };

    private string? Text(string key) => Json[key] is JsonValue value && value.TryGetValue<string>(out var text) ? text : null;

    private static JsonObject? Read(string file)
    {
        // Reading as text drops a byte order mark, which some start with.
        try { return JsonNode.Parse(File.ReadAllText(file), documentOptions: s_lenient) as JsonObject; }
        catch (Exception e) when (e is IOException or JsonException or UnauthorizedAccessException) { return null; }
    }

    public ExtensionManifest(string folder)
    {
        Json = Read(System.IO.Path.Combine(folder, "manifest.json")) ?? throw new ExtensionException("There’s no extension in it.");
        Name = Text("name") ?? "Extension";
        if (Message().Match(Name) is { Success: true } match && Text("default_locale") is { } locale && LocaleName().IsMatch(locale)
            && Read(System.IO.Path.Combine(folder, "_locales", locale, "messages.json")) is { } messages
            && messages.FirstOrDefault(m => string.Equals(m.Key, match.Groups[1].Value, StringComparison.OrdinalIgnoreCase)).Value is JsonObject found
            && found["message"] is JsonValue said && said.TryGetValue<string>(out var name)) Name = name;
        if (Json["icons"] is JsonObject icons)
            Icon = icons.Where(i => int.TryParse(i.Key, out _) && i.Value is JsonValue).OrderByDescending(i => int.Parse(i.Key)).Select(i => i.Value!.ToString().TrimStart('/')).FirstOrDefault();
    }

    [GeneratedRegex("^__MSG_(.+)__$")] private static partial Regex Message();
    [GeneratedRegex("^[A-Za-z0-9_-]+$")] private static partial Regex LocaleName();

    private IEnumerable<string> List(string key) => (Json[key] as JsonArray ?? []).OfType<JsonValue>().Select(v => v.TryGetValue<string>(out var text) ? text : "");

    // The Mac's words (`ExtensionPackages.permissionDescriptions`).
    private static readonly (string[] Permissions, string Symbol, string Text)[] s_descriptions =
    [
        (["history", "tabs", "webNavigation", "declarativeNetRequestFeedback"], "clock", "Read your browsing history"),
        (["declarativeNetRequest"], "hand.raised.fill", "Block content on any page"),
        (["bookmarks"], "star", "Read and change your bookmarks"),
        (["readingList"], "eyeglasses", "Read and change your reading list"),
        (["userScripts"], "chevron.left.forwardslash.chevron.right", "Run user scripts on websites"),
        (["downloads"], "arrow.down.circle.fill", "Manage your downloads"),
        (["clipboardRead"], "doc.on.clipboard", "Read data you copy and paste"),
        (["clipboardWrite"], "doc.on.clipboard", "Change data you copy and paste"),
        (["notifications"], "info.circle", "Show notifications"),
        (["nativeMessaging"], "command", "Talk to apps installed on this PC"),
        (["management"], "puzzlepiece.extension", "Manage your other extensions"),
        (["privacy", "contentSettings", "proxy"], "gearshape.fill", "Change your privacy and site settings"),
        (["geolocation"], "globe", "Know your location"),
        (["topSites"], "square.stack.3d.up", "See the sites you visit most"),
        (["tabCapture", "desktopCapture"], "camera", "Capture what’s on your screen"),
        (["debugger"], "hammer", "Inspect and control pages using the debugger"),
        (["cookies"], "lock.open", "Read and change cookies on sites it can access"),
    ];

    /// <summary>What it asks to do, in plain words.</summary>
    public IReadOnlyList<(string Symbol, string Text)> Permissions()
    {
        var wanted = List("permissions").Concat(List("host_permissions")).ToHashSet();
        var patterns = wanted.Concat((Json["content_scripts"] as JsonArray ?? []).OfType<JsonObject>().SelectMany(s => (s["matches"] as JsonArray ?? []).OfType<JsonValue>().Select(m => m.ToString())))
            .Where(p => p == "<all_urls>" || p.Contains("://")).ToList();
        var items = new List<(string, string)>();
        if (patterns.Any(p => p == "<all_urls>" || p.StartsWith("*://*/") || p.StartsWith("http://*/") || p.StartsWith("https://*/"))) items.Add(("globe", "Read and change your data on all websites"));
        else
        {
            var hosts = patterns.Select(p => p[(p.IndexOf("://", StringComparison.Ordinal) + 3)..].Split('/')[0]).Select(h => h.StartsWith("*.") ? h[2..] : h).Where(h => h is not ("" or "*")).Distinct().ToList();
            if (hosts.Count is > 0 and <= 3) items.Add(("globe", $"Read and change your data on {string.Join(", ", hosts)}"));
            else if (hosts.Count > 3) items.Add(("globe", $"Read and change your data on {hosts.Count} websites"));
        }
        foreach (var (permissions, symbol, text) in s_descriptions) if (permissions.Any(wanted.Contains)) items.Add((symbol, text));
        return items;
    }
}

/// <summary>A downloaded extension: a zip with a signed header in front of it.</summary>
public sealed class ExtensionPackage
{
    private readonly ReadOnlyMemory<byte> _zip;
    /// <summary>The extension's public key, which its ID is made from.</summary>
    public byte[]? Key { get; private init; }

    private ExtensionPackage(ReadOnlyMemory<byte> zip) => _zip = zip;

    /// <summary>Checks a package as Chromium does before installing it: the header names the extension's ID, and one of its proofs is
    /// a valid signature by the key that ID is made from. Edge's store hands packages out over plain http, so without this anyone on
    /// the network could swap one.</summary>
    public static ExtensionPackage Signed(byte[] data, string id)
    {
        static ExtensionException Wrong() => new("What the store sent isn’t this extension, so it wasn’t added.");
        try
        {
            if (data.Length < 16 || !data.AsSpan(0, 4).SequenceEqual("Cr24"u8) || BitConverter.ToUInt32(data, 4) != 3) throw Wrong();
            var length = BitConverter.ToUInt32(data, 8);
            if (length == 0 || 12L + length >= data.Length) throw Wrong();
            var zip = data.AsMemory(12 + (int)length);
            // CrxFileHeader: sha256_with_rsa = 2, sha256_with_ecdsa = 3, signed_header_data = 10000. Each proof: key = 1, signature = 2.
            var fields = Fields(data.AsSpan(12, (int)length));
            var signed = fields.First(f => f.Number == 10000).Bytes;
            var crx = Fields(signed).First(f => f.Number == 1).Bytes;
            if (crx.Length != 16 || IdOf(crx) != id) throw Wrong();
            using var hash = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
            hash.AppendData("CRX3 SignedData\0"u8);
            hash.AppendData(BitConverter.GetBytes((uint)signed.Length));
            hash.AppendData(signed);
            hash.AppendData(zip.Span);
            var digest = hash.GetHashAndReset();
            foreach (var (number, bytes) in fields.Where(f => f.Number is 2 or 3))
            {
                var proof = Fields(bytes);
                if (proof.FirstOrDefault(f => f.Number == 1).Bytes is not { } key || proof.FirstOrDefault(f => f.Number == 2).Bytes is not { } signature) continue;
                if (!SHA256.HashData(key).AsSpan(0, 16).SequenceEqual(crx)) continue;
                if (Verifies(number == 2, key, digest, signature)) return new(zip) { Key = key };
            }
        }
        catch (Exception e) when (e is InvalidOperationException or CryptographicException or OverflowException or ArgumentException) { }
        throw Wrong();
    }

    /// <summary>A file the user chose: a zip, or a package from anywhere.</summary>
    public static ExtensionPackage Local(byte[] data)
    {
        if (data.Length > 16 && data.AsSpan(0, 2).SequenceEqual("PK"u8)) return new(data);
        if (data.Length > 16 && data.AsSpan(0, 4).SequenceEqual("Cr24"u8) && BitConverter.ToUInt32(data, 4) == 3 && 12L + BitConverter.ToUInt32(data, 8) < data.Length) return new(data.AsMemory(12 + (int)BitConverter.ToUInt32(data, 8)));
        throw new ExtensionException("This file isn’t an extension.");
    }

    private static bool Verifies(bool isRsa, byte[] key, byte[] digest, byte[] signature)
    {
        if (isRsa)
        {
            using var rsa = RSA.Create();
            rsa.ImportSubjectPublicKeyInfo(key, out _);
            return rsa.VerifyHash(digest, signature, HashAlgorithmName.SHA256, RSASignaturePadding.Pkcs1);
        }
        using var ecdsa = ECDsa.Create();
        ecdsa.ImportSubjectPublicKeyInfo(key, out _);
        return ecdsa.VerifyHash(digest, signature, DSASignatureFormat.Rfc3279DerSequence);
    }

    /// <summary>The first 16 bytes of its key's hash, each hex digit as a letter a–p.</summary>
    private static string IdOf(ReadOnlySpan<byte> bytes)
    {
        var id = new StringBuilder(32);
        foreach (var b in bytes) id.Append((char)('a' + (b >> 4))).Append((char)('a' + (b & 15)));
        return id.ToString();
    }

    /// <summary>The ID Chromium gives an extension with this `key` in its manifest.</summary>
    public static string IdOf(string key) => IdOf(SHA256.HashData(Convert.FromBase64String(key)).AsSpan(0, 16));

    /// <summary>Just enough protobuf for the header: the fields with bytes in them.</summary>
    private static List<(int Number, byte[] Bytes)> Fields(ReadOnlySpan<byte> data)
    {
        var fields = new List<(int, byte[])>();
        var at = 0;
        ulong Varint(ReadOnlySpan<byte> from)
        {
            ulong value = 0;
            for (var shift = 0; ; shift += 7)
            {
                if (at >= from.Length || shift > 63) throw new InvalidOperationException();
                var b = from[at++];
                value |= (ulong)(b & 127) << shift;
                if (b < 128) return value;
            }
        }
        while (at < data.Length)
        {
            var tag = Varint(data);
            switch (tag & 7)
            {
                case 0: Varint(data); break;
                case 1: at += 8; break;
                case 5: at += 4; break;
                case 2:
                    var length = Varint(data);
                    if (length > (ulong)(data.Length - at)) throw new InvalidOperationException();
                    fields.Add(((int)(tag >> 3), data.Slice(at, (int)length).ToArray()));
                    at += (int)length;
                    break;
                default: throw new InvalidOperationException();
            }
        }
        return fields;
    }

    /// <summary>Unpacks it into `folder`, which mustn't be there yet, ready for WebView2 to load.</summary>
    public ExtensionManifest Unpack(string folder)
    {
        try
        {
            using var stream = new MemoryStream(_zip.ToArray());
            using var archive = new ZipArchive(stream);
            // Refuses names that lead out of the folder.
            archive.ExtractToDirectory(folder);
        }
        catch (InvalidDataException) { throw new ExtensionException("The download is damaged. Try again."); }
        // Chromium won't load a folder that has the store's own notes in it.
        if (Directory.Exists(System.IO.Path.Combine(folder, "_metadata"))) Directory.Delete(System.IO.Path.Combine(folder, "_metadata"), true);
        ExtensionLayer.Add(folder, Key);
        return new ExtensionManifest(folder);
    }
}

/// <summary>What Tuff adds to an extension's files. WebView2 has no toolbar, so a click on an extension's button has to reach its
/// background worker another way: a script put ahead of the worker's own.</summary>
public static class ExtensionLayer
{
    public const string Page = "tuff.html";
    private const string Script = "tuff-layer.js", Worker = "tuff-worker.js";

    private const string LayerJs = """
        // Added by Tuff. To the browser each page is alone in a window and always in front, so what the extension asks about the tab in
        // front is answered with the one the user is on (Tuff Shield knows it). Clicks on the extension's button come from Tuff's page in it.
        (() => {
          const put = (on, name, value) => { try { Object.defineProperty(on, name, { value, configurable: true, writable: true }); } catch {} };
          const tabs = globalThis.chrome?.tabs;
          if (tabs?.query) {
            const query = tabs.query.bind(tabs), get = tabs.get.bind(tabs), here = chrome.windows?.WINDOW_ID_CURRENT ?? -2;
            const isCurrent = q => q?.active === true && Object.keys(q).every(key => key === 'active' || (key === 'currentWindow' || key === 'lastFocusedWindow') && q[key] || key === 'windowId' && q[key] === here || key === 'windowType' && q[key] === 'normal');
            const find = async q => {
              if (!isCurrent(q)) return await query(q);
              const id = await chrome.runtime.sendMessage('klionaaimldpejdpfcfjpnpgaphhllom', 'current tab').catch(() => undefined);
              if (typeof id !== 'number') return await query(q);
              return id < 0 ? [] : [{ ...await get(id), active: true, highlighted: true }];
            };
            put(tabs, 'query', (q, back) => { const found = find(q); if (typeof back !== 'function') return found; found.then(back, () => back([])); });
          }
          const event = globalThis.chrome?.action?.onClicked;
          if (!event) return;
          const listeners = new Set();
          const own = { addListener: f => { listeners.add(f); }, removeListener: f => { listeners.delete(f); }, hasListener: f => listeners.has(f), hasListeners: () => listeners.size > 0 };
          for (const name in own) put(event, name, own[name]);
          addEventListener('message', e => {
            if (e.data?.tuff !== 'click' || !e.source?.url?.startsWith(location.origin + '/tuff.html')) return;
            for (const f of [...listeners]) try { f(e.data.tab); } catch (error) { console.error(error); }
          });
        })();

        """;

    private static readonly JsonSerializerOptions s_write = new() { WriteIndented = true, Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping, TypeInfoResolver = ModelJson.Default };

    /// <summary>Puts this Tuff's layer in place of an older one's. True if that changed anything.</summary>
    public static bool Renew(string folder)
    {
        if (new ExtensionManifest(folder).Json["background"]?["service_worker"]?.ToString() is not { } worker || !worker.EndsWith(Worker, StringComparison.Ordinal)) return false;
        var file = System.IO.Path.Combine(folder, worker[..^Worker.Length] + Script);
        if (File.Exists(file) && File.ReadAllText(file) == LayerJs) return false;
        File.WriteAllText(file, LayerJs);
        return true;
    }

    public static void Add(string folder, byte[]? key)
    {
        var manifest = new ExtensionManifest(folder).Json;
        // The same ID as in the store, which other extensions, sites and native apps know it by.
        if (key is not null) manifest["key"] = Convert.ToBase64String(key);
        manifest.Remove("update_url");
        File.WriteAllText(System.IO.Path.Combine(folder, Page), "<!doctype html><meta charset=utf-8><title>Tuff</title>");
        if (manifest["background"] is JsonObject background && background["service_worker"] is JsonValue value && value.TryGetValue<string>(out var worker) && worker.Length > 0)
        {
            // Beside the worker's own file, so the paths it imports by still work.
            worker = worker.TrimStart('/').Replace('\\', '/');
            var slash = worker.LastIndexOf('/') + 1;
            var (place, name) = (worker[..slash], JsonValue.Create("./" + worker[slash..])!.ToJsonString());
            var target = System.IO.Path.GetFullPath(System.IO.Path.Combine(folder, place));
            if (worker[slash..] != Worker && File.Exists(System.IO.Path.Combine(target, worker[slash..])) && target.StartsWith(System.IO.Path.GetFullPath(folder), StringComparison.Ordinal))
            {
                var isModule = background["type"]?.ToString() == "module";
                File.WriteAllText(System.IO.Path.Combine(target, Script), LayerJs);
                File.WriteAllText(System.IO.Path.Combine(target, Worker), isModule ? $"import './{Script}';\nimport {name};\n" : $"importScripts('./{Script}', {name});\n");
                background["service_worker"] = place + Worker;
            }
        }
        File.WriteAllText(System.IO.Path.Combine(folder, "manifest.json"), manifest.ToJsonString(s_write));
    }
}

/// <summary>The stores extensions come from.</summary>
public static partial class ExtensionStores
{
    [GeneratedRegex("^[a-p]{32}$")] private static partial Regex Id();
    [GeneratedRegex("<updatecheck[^>]*>")] private static partial Regex UpdateCheck();
    [GeneratedRegex("\\sversion=\"([^\"]*)\"")] private static partial Regex OfferedVersion();

    /// <summary>The extension a store's page is about, or a bare ID.</summary>
    public static (ExtensionSource Source, string Id)? Find(string? text)
    {
        text = text?.Trim() ?? "";
        if (Id().IsMatch(text)) return (ExtensionSource.Chrome, text);
        if (!Uri.TryCreate(text, UriKind.Absolute, out var url) || url.Scheme != "https") return null;
        ExtensionSource? source = url.Host switch
        {
            "chromewebstore.google.com" => ExtensionSource.Chrome,
            "chrome.google.com" when url.AbsolutePath.StartsWith("/webstore/") => ExtensionSource.Chrome,
            "microsoftedge.microsoft.com" => ExtensionSource.Edge,
            _ => null,
        };
        return source is { } from && url.AbsolutePath.Split('/').LastOrDefault(p => Id().IsMatch(p)) is { } id ? (from, id) : null;
    }

    private static string Ask(ExtensionSource source, string response, string about, string chromium, bool isArm)
    {
        var arch = isArm ? "arm64" : "x86-64";
        return source == ExtensionSource.Edge
            ? $"https://edge.microsoft.com/extensionwebstorebase/v1/crx?response={response}&prod=chromiumcrx&prodchannel=&x={Uri.EscapeDataString(about)}"
            : $"https://clients2.google.com/service/update2/crx?response={response}&os=win&arch={arch}&os_arch={arch}&prod=chromecrx&prodchannel=stable&prodversion={chromium}&lang=en-US&acceptformat=crx3&x={Uri.EscapeDataString(about)}";
    }

    public static string Download(ExtensionSource source, string id, string chromium, bool isArm) => Ask(source, "redirect", $"id={id}&installsource=ondemand&uc", chromium, isArm);
    public static string Check(ExtensionRecord record, string chromium, bool isArm) => Ask(record.Source, "updatecheck", $"id={record.Id}&v={record.Version}&installsource=ondemand&uc", chromium, isArm);

    /// <summary>The newer version a store's answer offers, if it does.</summary>
    public static string? Newer(string answer, string installed) =>
        UpdateCheck().Match(answer) is { Success: true } tag && !tag.Value.Contains("status=\"noupdate\"") && OfferedVersion().Match(tag.Value) is { Success: true } version && IsNewer(version.Groups[1].Value, installed)
            ? version.Groups[1].Value : null;

    /// <summary>Part by part as numbers: "1.10" is newer than "1.9".</summary>
    public static bool IsNewer(string version, string than)
    {
        static long[] Parts(string v) => [.. v.Split('.').Select(p => long.TryParse(p, out var n) ? n : 0)];
        var (a, b) = (Parts(version), Parts(than));
        for (var i = 0; i < Math.Max(a.Length, b.Length); i++)
        {
            var (x, y) = (i < a.Length ? a[i] : 0, i < b.Length ? b[i] : 0);
            if (x != y) return x > y;
        }
        return false;
    }
}
