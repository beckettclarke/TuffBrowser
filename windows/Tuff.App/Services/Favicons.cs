using System.Security.Cryptography;
using System.Text;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using Windows.Storage.Streams;

namespace Tuff;

/// <summary>Sites' icons, kept on disk by address so a restored sidebar has them at once. Icons come from the browser
/// (`GetFaviconAsync`) as pages load; only ones it never gave us are fetched.</summary>
public static class Favicons
{
    private static readonly Dictionary<string, (Task<byte[]?> Data, DateTime At)> s_data = [];
    /// <summary>One that couldn't be fetched (Tuff was offline, say) is tried again after this long.</summary>
    private static readonly TimeSpan s_again = TimeSpan.FromMinutes(2);
    private static readonly HttpClient s_http = new() { Timeout = TimeSpan.FromSeconds(10), MaxResponseContentBufferSize = 1 << 20 };

    private static string FileFor(string url) =>
        Path.Combine(Paths.Cache, "Favicons", Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(url)))[..32]);

    // Which icon each site has, for lists that know only the site (the History page).
    private static readonly string s_hostsFile = Path.Combine(Paths.Cache, "favicon-hosts.json");
    private static readonly Lazy<Dictionary<string, string>> s_hosts = new(() => Tuff.Model.JsonFile.Load(s_hostsFile, Tuff.Model.ModelJson.Default.DictionaryStringString) ?? []);

    public static void SetHost(string? page, string icon)
    {
        if (!Uri.TryCreate(page, UriKind.Absolute, out var uri) || uri.Host.Length == 0 || icon.StartsWith("data:", StringComparison.Ordinal)) return;
        lock (s_hosts)
        {
            if (s_hosts.Value.GetValueOrDefault(uri.Host) == icon) return;
            s_hosts.Value[uri.Host] = icon;
            Tuff.Model.JsonFile.Save(s_hostsFile, s_hosts.Value, Tuff.Model.ModelJson.Default.DictionaryStringString);
        }
    }

    /// <summary>The icon a page's site had when it was last open.</summary>
    public static string? AddressForHost(string page)
    {
        if (!Uri.TryCreate(page, UriKind.Absolute, out var uri)) return null;
        lock (s_hosts) return s_hosts.Value.GetValueOrDefault(uri.Host);
    }

    /// <summary>A site's icon from disk, whether or not the name has its "www.".</summary>
    public static byte[]? ForHost(string host)
    {
        var bare = host.StartsWith("www.", StringComparison.Ordinal) ? host[4..] : host;
        lock (s_hosts)
            foreach (var name in new[] { host, "www." + bare, bare })
                if (s_hosts.Value.TryGetValue(name, out var url) && File.Exists(FileFor(url)))
                    try { return File.ReadAllBytes(FileFor(url)); } catch (IOException) { }
        return null;
    }

    /// <summary>Icons only Incognito's pages had, which stay off the disk.</summary>
    private static readonly HashSet<string> s_private = [];

    /// <summary>A page has this icon. Before anything keeps it.</summary>
    public static void Seen(string url, bool isPrivate)
    {
        if (!isPrivate) s_private.Remove(url);
        else if (!s_data.ContainsKey(url) && !File.Exists(FileFor(url))) s_private.Add(url);
    }

    /// <summary>What the browser drew for a page's icon, as a PNG.</summary>
    public static void Keep(string url, byte[] png)
    {
        if (png.Length == 0) return;
        s_data[url] = (Task.FromResult<byte[]?>(png), DateTime.UtcNow);
        if (s_private.Contains(url)) return;
        _ = Task.Run(() =>
        {
            try { Directory.CreateDirectory(Path.GetDirectoryName(FileFor(url))!); File.WriteAllBytes(FileFor(url), png); }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
        });
    }

    public static async Task<ImageSource?> Load(string url, int size)
    {
        if (!s_data.TryGetValue(url, out var known) || known.Data is { IsCompleted: true, Result: null } && DateTime.UtcNow - known.At > s_again)
        {
            var isPrivate = s_private.Contains(url);
            s_data[url] = known = (Task.Run(() => Fetch(url, keeps: !isPrivate)), DateTime.UtcNow);
        }
        if (await known.Data is not { Length: > 0 } bytes) return null;
        try
        {
            using var stream = new InMemoryRandomAccessStream();
            await stream.WriteAsync(System.Runtime.InteropServices.WindowsRuntime.WindowsRuntimeBufferExtensions.AsBuffer(bytes));
            stream.Seek(0);
            if (LooksLikeSvg(bytes))
            {
                var svg = new SvgImageSource { RasterizePixelWidth = size, RasterizePixelHeight = size };
                return await svg.SetSourceAsync(stream) == SvgImageSourceLoadStatus.Success ? svg : null;
            }
            var image = new BitmapImage { DecodePixelWidth = size };
            await image.SetSourceAsync(stream);
            return image;
        }
        catch (Exception) { return null; }  // Not a picture Windows can read.
    }

    private static bool LooksLikeSvg(byte[] bytes) => Encoding.UTF8.GetString(bytes, 0, Math.Min(bytes.Length, 400)).Contains("<svg", StringComparison.OrdinalIgnoreCase);

    private static async Task<byte[]?> Fetch(string url, bool keeps)
    {
        try
        {
            if (url.StartsWith("data:", StringComparison.OrdinalIgnoreCase))
            {
                var comma = url.IndexOf(',');
                if (comma < 0) return null;
                return url[..comma].EndsWith(";base64", StringComparison.OrdinalIgnoreCase)
                    ? Convert.FromBase64String(Uri.UnescapeDataString(url[(comma + 1)..])) : Encoding.UTF8.GetBytes(Uri.UnescapeDataString(url[(comma + 1)..]));
            }
            var file = FileFor(url);
            if (File.Exists(file) && await File.ReadAllBytesAsync(file) is { Length: > 0 } kept) return kept;
            if (!Uri.TryCreate(url, UriKind.Absolute, out var uri) || uri.Scheme is not ("http" or "https")) return null;
            var bytes = await s_http.GetByteArrayAsync(uri);
            if (keeps) try { Directory.CreateDirectory(Path.GetDirectoryName(file)!); await File.WriteAllBytesAsync(file, bytes); }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }  // It's fetched again next time.
            return bytes;
        }
        catch (Exception) { return null; }
    }
}
