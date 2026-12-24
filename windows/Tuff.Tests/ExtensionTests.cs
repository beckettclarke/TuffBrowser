using System.IO.Compression;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json.Nodes;
using Tuff.Model;
using Xunit;

namespace Tuff.Tests;

public sealed class ExtensionTests : IDisposable
{
    private readonly string _folder = Directory.CreateTempSubdirectory("tuff-ext").FullName;
    public void Dispose() => Directory.Delete(_folder, true);
    private string At(string name) => Path.Combine(_folder, name);

    private static byte[] Zip(params (string Name, string Text)[] files)
    {
        using var stream = new MemoryStream();
        using (var archive = new ZipArchive(stream, ZipArchiveMode.Create, true))
            foreach (var (name, text) in files) { using var writer = new StreamWriter(archive.CreateEntry(name).Open()); writer.Write(text); }
        return stream.ToArray();
    }

    private static byte[] Field(int number, byte[] bytes)
    {
        List<byte> data = [];
        void Varint(uint v) { while (v > 127) { data.Add((byte)(v | 128)); v >>= 7; } data.Add((byte)v); }
        Varint((uint)number << 3 | 2);
        Varint((uint)bytes.Length);
        return [.. data, .. bytes];
    }

    /// <summary>A package as the store makes them, and its ID.</summary>
    private static (byte[] Data, string Id) Sign(byte[] zip, bool rsaProof = true)
    {
        using var rsa = RSA.Create(2048);
        using var ec = ECDsa.Create(ECCurve.NamedCurves.nistP256);
        var key = rsaProof ? rsa.ExportSubjectPublicKeyInfo() : ec.ExportSubjectPublicKeyInfo();
        var signed = Field(1, SHA256.HashData(key)[..16]);
        byte[] message = [.. "CRX3 SignedData\0"u8, .. BitConverter.GetBytes((uint)signed.Length), .. signed, .. zip];
        var signature = rsaProof ? rsa.SignData(message, HashAlgorithmName.SHA256, RSASignaturePadding.Pkcs1) : ec.SignData(message, HashAlgorithmName.SHA256, DSASignatureFormat.Rfc3279DerSequence);
        byte[] header = [.. Field(rsaProof ? 2 : 3, [.. Field(1, key), .. Field(2, signature)]), .. Field(10000, signed)];
        return ([.. "Cr24"u8, .. BitConverter.GetBytes(3u), .. BitConverter.GetBytes((uint)header.Length), .. header, .. zip], ExtensionPackage.IdOf(Convert.ToBase64String(key)));
    }

    [Theory, InlineData(true), InlineData(false)]
    public void OnlyThePackageItsKeySignedIsTaken(bool rsa)
    {
        var (data, id) = Sign(Zip(("manifest.json", """{"name":"A","version":"1"}""")), rsa);
        Assert.Matches("^[a-p]{32}$", id);
        Assert.NotNull(ExtensionPackage.Signed(data, id).Key);
        Assert.Throws<ExtensionException>(() => ExtensionPackage.Signed(data, new string('a', 32)));
        var changed = data.ToArray();
        changed[^30] ^= 1;
        Assert.Throws<ExtensionException>(() => ExtensionPackage.Signed(changed, id));
        for (var length = 0; length < 200; length += 7) Assert.Throws<ExtensionException>(() => ExtensionPackage.Signed(data[..length], id));
    }

    [Fact]
    public void UnpackingKeepsTheIdAndAddsTheLayer()
    {
        var (data, id) = Sign(Zip(
            ("manifest.json", "\uFEFF" + """
            { // a note
              "name": "__MSG_appName__", "version": "2026.1", "version_name": "1.2", "default_locale": "en", "update_url": "https://x.example",
              "background": { "service_worker": "js/back.js", "type": "module" }, "icons": { "16": "i16.png", "128": "/i128.png" }, "options_ui": { "page": "o.html" }, }
            """),
            ("_metadata/verified_contents.json", "[]"), ("js/back.js", "1"), ("_locales/en/messages.json", """{"APPNAME":{"message":"Näme"}}""")));
        var manifest = ExtensionPackage.Signed(data, id).Unpack(At("a"));
        Assert.Equal(("Näme", "2026.1", "1.2", "i128.png", "o.html"), (manifest.Name, manifest.Version, manifest.VersionName, manifest.Icon, manifest.OptionsPage));
        Assert.Equal(id, ExtensionPackage.IdOf(manifest.Key!));
        Assert.Null(manifest.Json["update_url"]);
        Assert.Equal("js/tuff-worker.js", manifest.Json["background"]!["service_worker"]!.ToString());
        Assert.Equal("import './tuff-layer.js';\nimport \"./back.js\";\n", File.ReadAllText(At("a/js/tuff-worker.js")));
        Assert.True(File.Exists(At("a/tuff.html")) && File.Exists(At("a/js/tuff-layer.js")));
        Assert.False(Directory.Exists(At("a/_metadata")));
    }

    [Fact]
    public void FilesCantLeaveTheFolder()
    {
        Assert.ThrowsAny<Exception>(() => ExtensionPackage.Local(Zip(("../out.txt", "x"), ("manifest.json", "{}"))).Unpack(At("b")));
        Assert.False(File.Exists(At("out.txt")));
        Assert.Throws<ExtensionException>(() => ExtensionPackage.Local(Zip(("readme.txt", "x"))).Unpack(At("c")));
        Assert.Throws<ExtensionException>(() => ExtensionPackage.Local("not one of these at all"u8.ToArray()));
    }

    [Fact]
    public void PermissionsReadAsWords()
    {
        string[] Lines(string json)
        {
            Directory.CreateDirectory(At("p"));
            File.WriteAllText(At("p/manifest.json"), json);
            return [.. new ExtensionManifest(At("p")).Permissions().Select(p => p.Text)];
        }
        Assert.Equal(["Read and change your data on all websites", "Read your browsing history"], Lines("""{"permissions":["tabs","storage","webNavigation"],"host_permissions":["<all_urls>"]}"""));
        Assert.Equal(["Read and change your data on a.example"], Lines("""{"permissions":["*://*.a.example/*"],"content_scripts":[{"matches":["https://a.example/x"]}]}"""));
        Assert.Empty(Lines("""{"permissions":["storage", {"usbDevices": []}]}"""));
    }

    [Fact]
    public void StoresAndVersions()
    {
        const string id = "nngceckbapebfimnlniiiahkandclblb";
        Assert.Equal((ExtensionSource.Chrome, id), ExtensionStores.Find($"https://chromewebstore.google.com/detail/bitwarden/{id}?hl=en"));
        Assert.Equal((ExtensionSource.Edge, id), ExtensionStores.Find($"https://microsoftedge.microsoft.com/addons/detail/bitwarden/{id}"));
        Assert.Equal((ExtensionSource.Chrome, id), ExtensionStores.Find($" {id} "));
        Assert.Null(ExtensionStores.Find($"https://evil.example/detail/{id}"));
        Assert.Null(ExtensionStores.Find("https://chromewebstore.google.com/category/extensions"));
        Assert.Null(ExtensionStores.Find(null));

        Assert.True(ExtensionStores.IsNewer("1.10", "1.9"));
        Assert.False(ExtensionStores.IsNewer("1.0", "1"));
        Assert.Equal("2.1", ExtensionStores.Newer("""<?xml version="1.0"?><updatecheck codebase="x" prodversion="9" version="2.1" status="ok"/>""", "2.0"));
        Assert.Null(ExtensionStores.Newer("""<updatecheck status="noupdate"/>""", "2.0"));
        Assert.Contains("x=id%3D" + id, ExtensionStores.Download(ExtensionSource.Chrome, id, "150.0.0.0", false));
    }

    [Fact]
    public void RecordsReadBack()
    {
        List<ExtensionRecord> list = [new() { Id = "a", Source = ExtensionSource.Edge, Name = "N", Granted = ["x"] }];
        Assert.True(JsonFile.Save(At("e.json"), list, ModelJson.Default.ListExtensionRecord));
        Assert.Contains("\"source\":\"edge\"", File.ReadAllText(At("e.json")));
        var back = JsonFile.Load(At("e.json"), ModelJson.Default.ListExtensionRecord)!;
        Assert.Equal(("a", ExtensionSource.Edge, true), (back[0].Id, back[0].Source, back[0].Enabled));
    }
}
