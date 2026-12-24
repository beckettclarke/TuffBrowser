using System.IO.Compression;
using System.Security.Cryptography;
using System.Text;
using System.Text.Encodings.Web;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;

namespace Tuff.Model;

public enum ExtensionSource { Chrome, Edge, Unpacked, Firefox }

/// <summary>Where an extension may read and change pages. `OnClick`: only a site where the user clicks its button or presses its shortcut, until the
/// tab goes to another.</summary>
public enum SiteAccess { All, Specific, OnClick, None }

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
    /// <summary>A Firefox add-on's name in its store, which its ID isn't.</summary>
    public string? StoreId { get; set; }
    /// <summary>Profiles and spaces it's limited to. None: everywhere.</summary>
    public List<Guid>? LinkedTo { get; set; }
    /// <summary>What the user turned off of what its manifest asks for.</summary>
    public List<string>? DeniedPermissions { get; set; }
    public SiteAccess? SiteAccess { get; set; }
    /// <summary>The patterns for `SiteAccess.Specific`.</summary>
    public List<string>? AllowedSites { get; set; }
    /// <summary>Off only if the user says so.</summary>
    public bool? FileAccess { get; set; }
    /// <summary>What it asked for later, and got.</summary>
    public List<string>? MorePermissions { get; set; }
    public List<string>? MoreSites { get; set; }
    /// <summary>Changes to its shortcuts, by command; "" for none.</summary>
    public Dictionary<string, string>? Shortcuts { get; set; }

    [System.Text.Json.Serialization.JsonIgnore] public SiteAccess Access => SiteAccess ?? Model.SiteAccess.All;
}

/// <summary>Something about an extension that the user can be told.</summary>
public sealed class ExtensionException(string message) : Exception(message);

/// <summary>What an extension's manifest says.</summary>
public sealed partial class ExtensionManifest
{
    /// <summary>What the extension came with, once `ExtensionLayer` has made it fit; the one the browser reads has the user's limits in it.</summary>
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
        Json = Read(System.IO.Path.Combine(folder, ExtensionLayer.Original)) ?? Read(System.IO.Path.Combine(folder, "manifest.json")) ?? throw new ExtensionException("There’s no extension in it.");
        Name = Text("name") ?? "Extension";
        _messages = Text("default_locale") is { } language && LocaleName().IsMatch(language) ? Read(System.IO.Path.Combine(folder, "_locales", language, "messages.json")) : null;
        Name = Say(Name) is { Length: > 0 } name ? name : "Extension";
        if (Json["tuff"]?["icon"] is JsonValue kept) Icon = kept.ToString();
        else if (Json["icons"] is JsonObject icons)
            Icon = icons.Where(i => int.TryParse(i.Key, out _) && i.Value is JsonValue).OrderByDescending(i => int.Parse(i.Key)).Select(i => i.Value!.ToString().TrimStart('/')).FirstOrDefault();
    }

    [GeneratedRegex("^__MSG_(.+)__$")] private static partial Regex Message();
    [GeneratedRegex("^[A-Za-z0-9_-]+$")] private static partial Regex LocaleName();

    /// <summary>Words in the user's language, for "__MSG_name__".</summary>
    public string Say(string? text) => text is not null && Message().Match(text) is { Success: true } match ? _messages?.FirstOrDefault(m => string.Equals(m.Key, match.Groups[1].Value, StringComparison.OrdinalIgnoreCase)).Value?["message"]?.ToString() ?? "" : text ?? "";
    private readonly JsonObject? _messages;

    /// <summary>The permissions its manifest names, without sites.</summary>
    public IReadOnlyList<string> Named => [.. List("permissions").Where(p => p.Length > 0).Distinct()];
    public IReadOnlyList<string> Optional => [.. List("optional_permissions").Where(p => p.Length > 0).Distinct()];
    public IReadOnlyList<string> OptionalSites => [.. List("optional_host_permissions").Where(p => p.Length > 0).Distinct()];
    /// <summary>The sites it asks for, in its scripts too.</summary>
    public IReadOnlyList<string> Sites => [.. List("host_permissions").Concat((Json["content_scripts"] as JsonArray ?? []).OfType<JsonObject>().SelectMany(s => (s["matches"] as JsonArray ?? []).Select(m => m?.ToString() ?? ""))).Where(p => p.Length > 0).Distinct()];
    public bool HasScripts => Json["content_scripts"] is JsonArray { Count: > 0 };
    public string? PanelPage => (Json["side_panel"] as JsonObject)?["default_path"]?.ToString();
    public bool HasPanel => Named.Contains("sidePanel") || PanelPage is not null;
    public bool HasButton => Json["action"] is JsonObject;
    public string? ButtonTitle => (Json["action"] as JsonObject)?["default_title"]?.ToString() is { Length: > 0 } title ? Say(title) : null;
    /// <summary>What starts the command bar's input for it.</summary>
    public string? Keyword => (Json["omnibox"] as JsonObject)?["keyword"]?.ToString();
    /// <summary>A background page Tuff keeps open, for one made for Manifest V2 or Firefox.</summary>
    public string? Background => (Json["tuff"] as JsonObject)?["background"]?.ToString();

    /// <summary>Its commands, with the keys it suggests.</summary>
    public IReadOnlyList<(string Name, string Description, string Keys)> Commands()
    {
        var found = new List<(string, string, string)>();
        foreach (var (name, value) in (Json["tuff"] as JsonObject)?["commands"] as JsonObject ?? Json["commands"] as JsonObject ?? [])
        {
            if (value is not JsonObject command) continue;
            var keys = command["suggested_key"] is JsonObject by ? (by["windows"] ?? by["default"])?.ToString() : command["suggested_key"]?.ToString();
            found.Add((name, Say(command["description"]?.ToString()), Keys(keys)));
        }
        return found;
    }

    /// <summary>Keys as extensions write them, in Tuff's words: "Ctrl+Shift+Comma" is "Ctrl+Shift+,". "" for none, or ones Windows types letters with.</summary>
    public static string Keys(string? keys)
    {
        var parts = (keys ?? "").Split('+', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries).Select(p => p switch
        {
            "Command" or "MacCtrl" => "Ctrl", "Comma" => ",", "Period" => ".", "Space" => "Space", _ => p,
        }).ToList();
        return parts.Count == 0 || parts.Contains("Ctrl") && parts.Contains("Alt") || parts.Count == 1 && !(parts[0].Length > 1 && parts[0][0] == 'F') ? "" : string.Join('+', parts);
    }

    private IEnumerable<string> List(string key) => (Json[key] as JsonArray ?? []).OfType<JsonValue>().Select(v => v.TryGetValue<string>(out var text) ? text : "");

    // The Mac's words (`ExtensionPackages.permissionDescriptions`).
    private static readonly (string[] Permissions, string Symbol, string Text)[] s_descriptions =
    [
        (["history", "tabs", "webNavigation", "declarativeNetRequestFeedback"], "clock", "Read your browsing history"),
        (["declarativeNetRequest"], "hand.raised", "Block content on any page"),
        (["bookmarks"], "star", "Read and change your bookmarks"),
        (["readingList"], "eyeglasses", "Read and change your reading list"),
        (["userScripts"], "chevron.left.forwardslash.chevron.right", "Run user scripts on websites"),
        (["downloads"], "arrow.down.circle", "Manage your downloads"),
        (["clipboardRead"], "doc.on.clipboard", "Read data you copy and paste"),
        (["clipboardWrite"], "doc.on.clipboard", "Change data you copy and paste"),
        (["notifications"], "info.circle", "Show notifications"),
        (["nativeMessaging"], "command", "Talk to apps installed on this PC"),
        (["management"], "puzzlepiece.extension", "Manage your other extensions"),
        (["privacy", "contentSettings", "proxy"], "gearshape", "Change your privacy and site settings"),
        (["geolocation"], "globe", "Know your location"),
        (["topSites"], "square.stack.3d.up", "See the sites you visit most"),
        (["tabCapture", "desktopCapture"], "camera", "Capture what’s on your screen"),
        (["debugger"], "hammer", "Inspect and control pages using the debugger"),
        (["cookies"], "lock.open", "Read and change cookies on sites it can access"),
    ];

    /// <summary>One permission, for its switch: the Mac's words (`ExtensionPermissionText`).</summary>
    public static (string Title, string? Detail, string Symbol) About(string permission) => permission switch
    {
        "activeTab" => ("Active tab", "Work on the page you click it on.", "rectangle.dashed"),
        "tabs" => ("Tabs", "See the addresses and titles of your open tabs.", "square.on.square"),
        "history" => ("History", "Read and change your browsing history.", "clock"),
        "bookmarks" => ("Bookmarks", "Read and change your bookmarks.", "star"),
        "cookies" => ("Cookies", "Read and change cookies.", "circle.hexagongrid"),
        "storage" or "unlimitedStorage" => ("Storage", "Keep its own data.", "externaldrive"),
        "downloads" => ("Downloads", "Start, see and manage downloads.", "arrow.down.circle"),
        "notifications" => ("Notifications", "Show notifications.", "bell"),
        "clipboardRead" => ("Read the clipboard", null, "doc.on.clipboard"),
        "clipboardWrite" => ("Write to the clipboard", null, "doc.on.clipboard"),
        "contextMenus" or "menus" => ("Context menus", "Add items to the right-click menu.", "contextualmenu.and.cursorarrow"),
        "webRequest" or "webRequestBlocking" => ("Network requests", "See, and block or change, requests pages make.", "network"),
        "declarativeNetRequest" or "declarativeNetRequestWithHostAccess" or "declarativeNetRequestFeedback" => ("Block content", "Block or change requests pages make.", "hand.raised"),
        "webNavigation" => ("Page navigation", "See pages as they load.", "arrow.triangle.turn.up.right.diamond"),
        "scripting" or "userScripts" => ("Run scripts", "Add scripts to the pages it can access.", "curlybraces"),
        "alarms" => ("Alarms", "Wake itself up on a schedule.", "alarm"),
        "idle" => ("Idle state", "See when you are away.", "moon"),
        "management" => ("Manage extensions", "See and change other extensions.", "puzzlepiece.extension"),
        "identity" => ("Sign-in", "Sign you in to accounts.", "person.crop.circle"),
        "nativeMessaging" => ("Native apps", "Talk to apps on your PC.", "app.connected.to.app.below.fill"),
        "proxy" => ("Proxy", "Change how Tuff connects.", "network.badge.shield.half.filled"),
        "privacy" => ("Privacy settings", "Change Tuff’s privacy settings.", "lock.shield"),
        "contentSettings" => ("Site settings", "Change per-site settings.", "gearshape"),
        "sidePanel" => ("Side panel", "Show a panel beside pages.", "sidebar.right"),
        "offscreen" => ("Background pages", "Run hidden pages.", "rectangle.dashed"),
        "tts" or "ttsEngine" => ("Speech", "Read text aloud.", "speaker.wave.2"),
        "topSites" => ("Top sites", "See your most visited sites.", "chart.bar"),
        "sessions" => ("Recently closed", "See recently closed tabs.", "arrow.uturn.backward"),
        "search" => ("Search", "Search using your search engines.", "magnifyingglass"),
        "tabGroups" => ("Tab groups", "See and change tab groups.", "square.stack"),
        "webAuthenticationProxy" => ("Passkeys", "Handle passkey requests.", "key"),
        "debugger" => ("Debugger", "Inspect and control pages.", "ladybug"),
        "fontSettings" => ("Fonts", "See and change the fonts pages use.", "textformat"),
        "browsingData" => ("Browsing data", "Clear your history, cookies and cache.", "trash"),
        "pageCapture" or "tabCapture" or "desktopCapture" => ("Capture", "Save or record what a page shows.", "camera"),
        "declarativeContent" => ("Page conditions", "Show its button on certain pages only.", "eye"),
        "readingList" => ("Reading list", "Read and change your reading list.", "eyeglasses"),
        "dns" => ("DNS", "Look up the addresses of sites.", "network"),
        "geolocation" => ("Location", "Know where you are.", "location"),
        _ => (permission, null, "checkmark.shield"),
    };

    /// <summary>What it asks to do, in plain words.</summary>
    public IReadOnlyList<(string Symbol, string Text)> Permissions() => Describe(List("permissions"), Sites.Concat(List("permissions")));

    public static IReadOnlyList<(string Symbol, string Text)> Describe(IEnumerable<string> permissions, IEnumerable<string> sites)
    {
        var wanted = permissions.ToHashSet();
        var patterns = sites.Where(p => p == "<all_urls>" || p.Contains("://")).ToList();
        var items = new List<(string, string)>();
        if (patterns.Any(p => p == "<all_urls>" || p.StartsWith("*://*/") || p.StartsWith("http://*/") || p.StartsWith("https://*/"))) items.Add(("globe", "Read and change your data on all websites"));
        else
        {
            var hosts = patterns.Select(p => p[(p.IndexOf("://", StringComparison.Ordinal) + 3)..].Split('/')[0]).Select(h => h.StartsWith("*.") ? h[2..] : h).Where(h => h is not ("" or "*")).Distinct().ToList();
            if (hosts.Count is > 0 and <= 3) items.Add(("globe", $"Read and change your data on {string.Join(", ", hosts)}"));
            else if (hosts.Count > 3) items.Add(("globe", $"Read and change your data on {hosts.Count} websites"));
        }
        foreach (var (named, symbol, text) in s_descriptions) if (named.Any(wanted.Contains)) items.Add((symbol, text));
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
        // An add-on's name in the address: "/en-US/firefox/addon/name/".
        if (url.Host == "addons.mozilla.org")
            return url.AbsolutePath.Split('/', StringSplitOptions.RemoveEmptyEntries) is var parts && Array.IndexOf(parts, "addon") is >= 0 and var at && at + 1 < parts.Length ? (ExtensionSource.Firefox, Uri.UnescapeDataString(parts[at + 1])) : null;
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
